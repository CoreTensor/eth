-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_regs.vhd
-- Standard: VHDL-2008
-- Testbench for eth_regs: BAR0 register file read/write verification

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.eth_regs_pkg.all;

entity tb_eth_regs is
end entity tb_eth_regs;

architecture sim of tb_eth_regs is

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';

    signal reg_bus      : reg_bus_t := REG_BUS_INIT;
    signal reg_bus_rd   : reg_bus_rd_t := REG_BUS_RD_INIT;
    signal reg_rd_valid : std_logic;

    signal dev_ctrl     : std_logic_vector(31 downto 0);
    signal mac_addr     : std_logic_vector(47 downto 0);

    signal link_up      : std_logic := '0';
    signal fw_ready     : std_logic := '0';

    signal rss_key      : std_logic_vector(319 downto 0);
    signal rss_indir    : std_logic_vector(255 downto 0);

    signal int_ctrl     : std_logic_vector(31 downto 0);
    signal int_status   : std_logic_vector(31 downto 0) := (others => '0');

    signal rxq0_ctrl    : std_logic_vector(31 downto 0);
    signal rxq0_base_lo : std_logic_vector(31 downto 0);
    signal rxq0_base_hi : std_logic_vector(31 downto 0);

    signal txq0_ctrl    : std_logic_vector(31 downto 0);
    signal txq0_base_lo : std_logic_vector(31 downto 0);
    signal txq0_base_hi : std_logic_vector(31 downto 0);

    constant CLK_PERIOD : time := 10 ns;

    -- Write a register: assert wen for one cycle
    procedure reg_write(
        signal bus_o : out reg_bus_t;
        constant a   : in  natural;
        constant d   : in  std_logic_vector(31 downto 0)) is
    begin
        bus_o.addr  <= std_logic_vector(to_unsigned(a, 16));
        bus_o.wdata <= d;
        bus_o.wen   <= '1';
        wait for CLK_PERIOD;
        bus_o.wen   <= '0';
        wait for CLK_PERIOD;
    end procedure;

    -- Read a register: assert ren for one cycle, wait for rd_valid
    procedure reg_read(
        signal bus_o  : out reg_bus_t;
        signal rd_i   : in  reg_bus_rd_t;
        signal rvalid : in  std_logic;
        constant a    : in  natural;
        variable d    : out std_logic_vector(31 downto 0)) is
    begin
        bus_o.addr <= std_logic_vector(to_unsigned(a, 16));
        bus_o.ren  <= '1';
        wait for CLK_PERIOD;
        bus_o.ren  <= '0';
        -- rd_valid pulses on the cycle after rd_en; data is already latched
        d := rd_i.rdata;
        wait for CLK_PERIOD;
    end procedure;

begin

    clk <= not clk after CLK_PERIOD / 2;

    uut: entity work.eth_regs
        port map (
            clk          => clk,
            rst          => rst,
            reg_bus      => reg_bus,
            reg_bus_rd   => reg_bus_rd,
            reg_rd_valid => reg_rd_valid,
            dev_ctrl     => dev_ctrl,
            mac_addr     => mac_addr,
            link_up      => link_up,
            fw_ready     => fw_ready,
            rss_key      => rss_key,
            rss_indir    => rss_indir,
            int_ctrl     => int_ctrl,
            int_status   => int_status,
            rxq0_ctrl    => rxq0_ctrl,
            rxq0_base_lo => rxq0_base_lo,
            rxq0_base_hi => rxq0_base_hi,
            txq0_ctrl    => txq0_ctrl,
            txq0_base_lo => txq0_base_lo,
            txq0_base_hi => txq0_base_hi,
            rxq0_doorbell     => open,
            rxq0_doorbell_val => open,
            txq0_doorbell     => open,
            txq0_doorbell_val => open
        );

    process
        variable rd : std_logic_vector(31 downto 0);
    begin
        -- Release reset
        wait for CLK_PERIOD * 3;
        rst <= '0';
        wait for CLK_PERIOD * 2;

        ---------------------------------------------------------------
        -- Test 1: Read DEV_ID, verify 0x12340200
        ---------------------------------------------------------------
        reg_read(reg_bus, reg_bus_rd, reg_rd_valid,
                 ETH_REG_DEV_ID, rd);
        assert rd = x"12340200"
            report "Test 1 FAIL: DEV_ID expected 0x12340200, got 0x" &
                   to_hstring(rd) severity failure;

        ---------------------------------------------------------------
        -- Test 2: Read DEV_STATUS with link_up='1', verify bit 0 set
        ---------------------------------------------------------------
        link_up  <= '1';
        fw_ready <= '0';
        wait for CLK_PERIOD;

        reg_read(reg_bus, reg_bus_rd, reg_rd_valid,
                 ETH_REG_DEV_STATUS, rd);
        assert rd(DSTAT_LINK_UP) = '1'
            report "Test 2 FAIL: DEV_STATUS bit 0 should be 1 when link_up"
            severity failure;
        assert rd(DSTAT_FW_READY) = '0'
            report "Test 2 FAIL: DEV_STATUS bit 3 should be 0 when fw_ready=0"
            severity failure;

        ---------------------------------------------------------------
        -- Test 3: Write/read DEV_CTRL
        ---------------------------------------------------------------
        reg_write(reg_bus,
                  ETH_REG_DEV_CTRL, x"0000_0007");

        reg_read(reg_bus, reg_bus_rd, reg_rd_valid,
                 ETH_REG_DEV_CTRL, rd);
        assert rd = x"00000007"
            report "Test 3 FAIL: DEV_CTRL readback mismatch, got 0x" &
                   to_hstring(rd) severity failure;

        -- Also verify the output port
        assert dev_ctrl = x"00000007"
            report "Test 3 FAIL: dev_ctrl output mismatch" severity failure;

        ---------------------------------------------------------------
        -- Test 4: Write/read MAC_ADDR_LO/HI, verify mac_addr output
        ---------------------------------------------------------------
        reg_write(reg_bus,
                  ETH_REG_MAC_ADDR_LO, x"44332211");
        reg_write(reg_bus,
                  ETH_REG_MAC_ADDR_HI, x"00006655");

        reg_read(reg_bus, reg_bus_rd, reg_rd_valid,
                 ETH_REG_MAC_ADDR_LO, rd);
        assert rd = x"44332211"
            report "Test 4 FAIL: MAC_ADDR_LO readback, got 0x" &
                   to_hstring(rd) severity failure;

        reg_read(reg_bus, reg_bus_rd, reg_rd_valid,
                 ETH_REG_MAC_ADDR_HI, rd);
        assert rd = x"00006655"
            report "Test 4 FAIL: MAC_ADDR_HI readback, got 0x" &
                   to_hstring(rd) severity failure;

        -- Verify concatenated output: HI[15:0] & LO = 6655_44332211
        assert mac_addr = x"665544332211"
            report "Test 4 FAIL: mac_addr output mismatch, got 0x" &
                   to_hstring(mac_addr) severity failure;

        ---------------------------------------------------------------
        -- Test 5: Write/read RXQ0_CTRL, RXQ0_BASE_LO, verify outputs
        ---------------------------------------------------------------
        reg_write(reg_bus,
                  ETH_RXQ_BASE + RXQ_OFF_CTRL, x"00000001");
        reg_write(reg_bus,
                  ETH_RXQ_BASE + RXQ_OFF_RING_BASE_LO, x"DEAD0000");

        reg_read(reg_bus, reg_bus_rd, reg_rd_valid,
                 ETH_RXQ_BASE + RXQ_OFF_CTRL, rd);
        assert rd = x"00000001"
            report "Test 5 FAIL: RXQ0_CTRL readback, got 0x" &
                   to_hstring(rd) severity failure;

        reg_read(reg_bus, reg_bus_rd, reg_rd_valid,
                 ETH_RXQ_BASE + RXQ_OFF_RING_BASE_LO, rd);
        assert rd = x"DEAD0000"
            report "Test 5 FAIL: RXQ0_BASE_LO readback, got 0x" &
                   to_hstring(rd) severity failure;

        -- Verify output ports
        assert rxq0_ctrl = x"00000001"
            report "Test 5 FAIL: rxq0_ctrl output mismatch" severity failure;
        assert rxq0_base_lo = x"DEAD0000"
            report "Test 5 FAIL: rxq0_base_lo output mismatch" severity failure;

        ---------------------------------------------------------------
        -- Test 6: Write RSS_KEY first DWORD, read back
        ---------------------------------------------------------------
        reg_write(reg_bus,
                  ETH_REG_RSS_KEY_BASE, x"CAFEBABE");

        reg_read(reg_bus, reg_bus_rd, reg_rd_valid,
                 ETH_REG_RSS_KEY_BASE, rd);
        assert rd = x"CAFEBABE"
            report "Test 6 FAIL: RSS_KEY[0] readback, got 0x" &
                   to_hstring(rd) severity failure;

        -- Verify it appears in the rss_key output (DWORD 0 = bits 31:0)
        assert rss_key(31 downto 0) = x"CAFEBABE"
            report "Test 6 FAIL: rss_key output bits 31:0 mismatch"
            severity failure;

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_regs";
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
