-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_top.vhd
-- Standard: VHDL-2008
-- Testbench for eth_top: integrated NIC top-level verification
-- Tests: PCI config read, BAR0 register write/read, mailbox command round-trip

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.eth_regs_pkg.all;
use work.pci_eth_pkg.all;
use work.axi4_pkg.all;
use work.axi4lite_pkg.all;

entity tb_eth_top is
end entity tb_eth_top;

architecture sim of tb_eth_top is

    constant CLK_PERIOD : time := 10 ns;

    signal clk           : std_logic := '0';
    signal rst           : std_logic := '1';

    -- PCI Configuration
    signal cfg_addr      : std_logic_vector(7 downto 0) := (others => '0');
    signal cfg_wdata     : std_logic_vector(31 downto 0) := (others => '0');
    signal cfg_wen       : std_logic := '0';
    signal cfg_ren       : std_logic := '0';
    signal cfg_rdata     : std_logic_vector(31 downto 0);

    -- BAR0 Register Access
    signal reg_addr      : std_logic_vector(15 downto 0) := (others => '0');
    signal reg_wdata     : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_wen       : std_logic := '0';
    signal reg_ren       : std_logic := '0';
    signal reg_rdata     : std_logic_vector(31 downto 0);

    -- BAR2 Mailbox Access
    signal bar2_addr     : std_logic_vector(15 downto 0) := (others => '0');
    signal bar2_wdata    : std_logic_vector(31 downto 0) := (others => '0');
    signal bar2_wen      : std_logic := '0';
    signal bar2_ren      : std_logic := '0';
    signal bar2_rdata    : std_logic_vector(31 downto 0);

    -- AXI4 Master (DMA)
    signal m_axi_out   : axi4_m2s_t;
    signal m_axi_in    : axi4_s2m_t := AXI4_S2M_INIT;

    -- AXI4-Lite Master (MSI-X writes)
    signal msi_axi_out : axi4lite_master_out_t;
    signal msi_axi_in  : axi4lite_master_in_t := AXIL_MASTER_IN_INIT;

    -- Legacy interrupt
    signal intx_irq      : std_logic;

    -- RGMII pins
    signal rgmii_rxc     : std_logic := '0';
    signal rgmii_rxd     : std_logic_vector(3 downto 0) := (others => '0');
    signal rgmii_rx_ctl  : std_logic := '0';
    signal rgmii_txc     : std_logic;
    signal rgmii_txd     : std_logic_vector(3 downto 0);
    signal rgmii_tx_ctl  : std_logic;

    -- SGMII pins
    signal sgmii_rxp     : std_logic := '0';
    signal sgmii_txp     : std_logic;

    -- MDIO pins
    signal mdc_out       : std_logic;
    signal mdio_i        : std_logic := '1';
    signal mdio_o        : std_logic;
    signal mdio_oe       : std_logic;

    -- Mailbox register offsets (from eth_mailbox)
    constant MBOX_CMD_OPCODE   : natural := 16#0000#;
    constant MBOX_CMD_PARAM    : natural := 16#0004#;
    constant MBOX_CMD_DOORBELL : natural := 16#0008#;
    constant MBOX_RSP_STATUS   : natural := 16#000C#;
    constant MBOX_RSP_DATA     : natural := 16#0010#;
    constant MBOX_RSP_ACK      : natural := 16#0014#;
    constant MBOX_STATUS       : natural := 16#0018#;

    ---------------------------------------------------------------------------
    -- Helper procedures
    ---------------------------------------------------------------------------

    -- PCI config read: assert ren for 1 cycle, wait for registered output
    procedure cfg_read(
        signal addr : out std_logic_vector(7 downto 0);
        signal ren  : out std_logic;
        constant a  : in  natural) is
    begin
        addr <= std_logic_vector(to_unsigned(a, 8));
        ren  <= '1';
        wait for CLK_PERIOD;
        ren  <= '0';
        wait for CLK_PERIOD;
    end procedure;

    -- BAR0 register write: assert wen for 1 cycle
    procedure bar0_write(
        signal addr  : out std_logic_vector(15 downto 0);
        signal wdata : out std_logic_vector(31 downto 0);
        signal wen   : out std_logic;
        constant a   : in  natural;
        constant d   : in  std_logic_vector(31 downto 0)) is
    begin
        addr  <= std_logic_vector(to_unsigned(a, 16));
        wdata <= d;
        wen   <= '1';
        wait for CLK_PERIOD;
        wen   <= '0';
        wait for CLK_PERIOD;
    end procedure;

    -- BAR0 register read: assert ren for 1 cycle, wait for registered output
    procedure bar0_read(
        signal addr  : out std_logic_vector(15 downto 0);
        signal ren   : out std_logic;
        constant a   : in  natural) is
    begin
        addr <= std_logic_vector(to_unsigned(a, 16));
        ren  <= '1';
        wait for CLK_PERIOD;
        ren  <= '0';
        wait for CLK_PERIOD;
    end procedure;

    -- BAR2 mailbox write
    procedure bar2_write(
        signal addr  : out std_logic_vector(15 downto 0);
        signal wdata : out std_logic_vector(31 downto 0);
        signal wen   : out std_logic;
        constant a   : in  natural;
        constant d   : in  std_logic_vector(31 downto 0)) is
    begin
        addr  <= std_logic_vector(to_unsigned(a, 16));
        wdata <= d;
        wen   <= '1';
        wait for CLK_PERIOD;
        wen   <= '0';
        wait for CLK_PERIOD;
    end procedure;

    -- BAR2 mailbox read
    procedure bar2_read(
        signal addr  : out std_logic_vector(15 downto 0);
        signal ren   : out std_logic;
        constant a   : in  natural) is
    begin
        addr <= std_logic_vector(to_unsigned(a, 16));
        ren  <= '1';
        wait for CLK_PERIOD;
        ren  <= '0';
        wait for CLK_PERIOD;
    end procedure;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2;

    ---------------------------------------------------------------------------
    -- DUT instantiation
    ---------------------------------------------------------------------------
    u_dut : entity work.eth_top
        generic map (
            G_PHY_TYPE => "RGMII"
        )
        port map (
            clk             => clk,
            rst             => rst,
            -- PCI config
            cfg_addr        => cfg_addr,
            cfg_wdata       => cfg_wdata,
            cfg_wen         => cfg_wen,
            cfg_ren         => cfg_ren,
            cfg_rdata       => cfg_rdata,
            -- BAR0
            reg_addr        => reg_addr,
            reg_wdata       => reg_wdata,
            reg_wen         => reg_wen,
            reg_ren         => reg_ren,
            reg_rdata       => reg_rdata,
            -- BAR2
            bar2_addr       => bar2_addr,
            bar2_wdata      => bar2_wdata,
            bar2_wen        => bar2_wen,
            bar2_ren        => bar2_ren,
            bar2_rdata      => bar2_rdata,
            -- AXI4 Master (DMA)
            m_axi_out       => m_axi_out,
            m_axi_in        => m_axi_in,
            -- AXI4-Lite Master (MSI-X)
            msi_axi_out     => msi_axi_out,
            msi_axi_in      => msi_axi_in,
            -- Legacy interrupt
            intx_irq        => intx_irq,
            -- RGMII
            rgmii_rxc       => rgmii_rxc,
            rgmii_rxd       => rgmii_rxd,
            rgmii_rx_ctl    => rgmii_rx_ctl,
            rgmii_txc       => rgmii_txc,
            rgmii_txd       => rgmii_txd,
            rgmii_tx_ctl    => rgmii_tx_ctl,
            -- SGMII
            sgmii_rxp       => sgmii_rxp,
            sgmii_txp       => sgmii_txp,
            -- MDIO
            mdc             => mdc_out,
            mdio_i          => mdio_i,
            mdio_o          => mdio_o,
            mdio_oe         => mdio_oe
        );

    ---------------------------------------------------------------------------
    -- Stimulus
    ---------------------------------------------------------------------------
    p_stim : process
        variable timeout : natural;
    begin
        -- Hold reset for a few cycles, then release
        wait for CLK_PERIOD * 5;
        rst <= '0';
        wait for CLK_PERIOD * 3;

        -------------------------------------------------------------------
        -- Test 1: PCI Config Read (Vendor / Device ID)
        -------------------------------------------------------------------
        report "Test 1: PCI Config Read - Vendor/Device ID";

        cfg_read(cfg_addr, cfg_ren, PCI_CFG_VENDOR_ID);
        assert cfg_rdata = ETH_DEVICE_ID & ETH_VENDOR_ID
            report "Test 1 FAIL: expected 0x" &
                   to_hstring(ETH_DEVICE_ID & ETH_VENDOR_ID) &
                   ", got 0x" & to_hstring(cfg_rdata)
            severity failure;

        report "Test 1 PASSED";

        -------------------------------------------------------------------
        -- Test 2: BAR0 Register Write / Read (DEV_CTRL)
        -------------------------------------------------------------------
        report "Test 2: BAR0 Register Write/Read - DEV_CTRL";

        -- Write DEV_CTRL = 0x0000_0002 (ENABLE bit set)
        bar0_write(reg_addr, reg_wdata, reg_wen,
                   ETH_REG_DEV_CTRL, x"00000002");

        -- Read DEV_CTRL back
        bar0_read(reg_addr, reg_ren, ETH_REG_DEV_CTRL);
        assert reg_rdata = x"00000002"
            report "Test 2 FAIL: DEV_CTRL readback expected 0x00000002, got 0x" &
                   to_hstring(reg_rdata)
            severity failure;

        report "Test 2 PASSED";

        -------------------------------------------------------------------
        -- Test 3: Mailbox Command (CMD_GET_LINK via EPP firmware)
        --
        -- NIC is now enabled (from Test 2), so EPP firmware is running.
        -- Send CMD_GET_LINK (opcode 0x02), EPP reads LINK_STATUS CSR
        -- and responds. We verify the response is received.
        -------------------------------------------------------------------
        report "Test 3: Mailbox Command - CMD_GET_LINK";

        -- Allow EPP firmware to boot and reach its main polling loop.
        -- The EPP starts at PC=0, runs through initialization, then
        -- polls for mailbox commands. Give it enough cycles.
        wait for CLK_PERIOD * 200;

        -- Write CMD_OPCODE = 0x02 (CMD_GET_LINK)
        bar2_write(bar2_addr, bar2_wdata, bar2_wen,
                   MBOX_CMD_OPCODE, x"00000002");

        -- Write CMD_PARAM = 0x00000000
        bar2_write(bar2_addr, bar2_wdata, bar2_wen,
                   MBOX_CMD_PARAM, x"00000000");

        -- Ring the doorbell
        bar2_write(bar2_addr, bar2_wdata, bar2_wen,
                   MBOX_CMD_DOORBELL, x"00000001");

        -- Wait for the EPP firmware to process the command and respond.
        -- Poll the mailbox STATUS register for rsp_ready (bit 1).
        -- The EPP needs multiple instruction cycles to process.
        timeout := 0;
        loop
            wait for CLK_PERIOD * 10;
            bar2_read(bar2_addr, bar2_ren, MBOX_STATUS);
            timeout := timeout + 1;
            exit when bar2_rdata(1) = '1';  -- rsp_ready
            assert timeout < 500
                report "Test 3 FAIL: timeout waiting for mailbox response"
                severity failure;
        end loop;

        -- Read RSP_STATUS - expect 0x00 (RSP_OK)
        bar2_read(bar2_addr, bar2_ren, MBOX_RSP_STATUS);
        assert bar2_rdata(7 downto 0) = x"00"
            report "Test 3 FAIL: RSP_STATUS expected 0x00, got 0x" &
                   to_hstring(bar2_rdata)
            severity failure;

        -- Acknowledge the response
        bar2_write(bar2_addr, bar2_wdata, bar2_wen,
                   MBOX_RSP_ACK, x"00000001");

        -- Verify IRQ cleared
        wait for CLK_PERIOD * 2;
        bar2_read(bar2_addr, bar2_ren, MBOX_STATUS);
        assert bar2_rdata(1) = '0'
            report "Test 3 FAIL: rsp_ready not cleared after ACK, got 0x" &
                   to_hstring(bar2_rdata)
            severity failure;

        report "Test 3 PASSED";

        -------------------------------------------------------------------
        report "TEST PASSED: tb_eth_top";
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
