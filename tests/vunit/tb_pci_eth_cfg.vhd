-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_pci_eth_cfg.vhd
-- Standard: VHDL-2008
-- Testbench for pci_eth_cfg: PCI config space read/write, BAR sizing, MSI-X

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.pci_eth_pkg.all;

entity tb_pci_eth_cfg is
end entity tb_pci_eth_cfg;

architecture sim of tb_pci_eth_cfg is

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';
    signal cfg_addr     : std_logic_vector(7 downto 0) := (others => '0');
    signal cfg_wdata    : std_logic_vector(31 downto 0) := (others => '0');
    signal cfg_wen      : std_logic := '0';
    signal cfg_be       : std_logic_vector(3 downto 0) := "1111";
    signal cfg_rdata    : std_logic_vector(31 downto 0);
    signal cfg_ren      : std_logic := '0';
    signal bar0_base    : std_logic_vector(63 downto 0);
    signal bar0_enabled : std_logic;
    signal bar2_base    : std_logic_vector(63 downto 0);
    signal bar2_enabled : std_logic;
    signal bus_master_en: std_logic;
    signal msix_enable  : std_logic;
    signal msix_func_mask : std_logic;
    signal irq_pending  : std_logic := '0';

    constant CLK_PERIOD : time := 10 ns;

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

    procedure cfg_write(
        signal addr  : out std_logic_vector(7 downto 0);
        signal wdata : out std_logic_vector(31 downto 0);
        signal wen   : out std_logic;
        signal be    : out std_logic_vector(3 downto 0);
        constant a   : in  natural;
        constant d   : in  std_logic_vector(31 downto 0);
        constant b   : in  std_logic_vector(3 downto 0) := "1111") is
    begin
        addr  <= std_logic_vector(to_unsigned(a, 8));
        wdata <= d;
        be    <= b;
        wen   <= '1';
        wait for CLK_PERIOD;
        wen   <= '0';
        wait for CLK_PERIOD;
    end procedure;

begin

    clk <= not clk after CLK_PERIOD / 2;

    uut: entity work.pci_cfg_msix
        generic map (
            G_VENDOR_ID         => x"1234",
            G_DEVICE_ID         => x"0200",
            G_REVISION          => x"01",
            G_CLASS_CODE        => x"020000",
            G_SUBSYS_VENDOR     => x"1234",
            G_SUBSYS_ID         => x"0002",
            G_BAR0_MASK         => x"FFFF0000",
            G_BAR0_IS_64BIT     => true,
            G_BAR2_MASK         => x"FFFF0000",
            G_BAR2_IS_64BIT     => true,
            G_NUM_MSIX_VECTORS  => 17,
            G_MSIX_CAP_OFFSET   => 16#50#,
            G_MSIX_NEXT_CAP     => 16#60#,
            G_MSIX_TABLE_OFFSET => 16#4000#,
            G_MSIX_PBA_OFFSET   => 16#5000#,
            G_HAS_PM_CAP        => true,
            G_PM_CAP_OFFSET     => 16#60#,
            G_CAP_PTR           => 16#50#
        )
        port map (
            clk           => clk,
            rst           => rst,
            cfg_addr      => cfg_addr,
            cfg_wdata     => cfg_wdata,
            cfg_wen       => cfg_wen,
            cfg_ren       => cfg_ren,
            cfg_be        => cfg_be,
            cfg_rdata     => cfg_rdata,
            bar0_base     => bar0_base,
            bar0_enabled  => bar0_enabled,
            bar2_base     => bar2_base,
            bar2_enabled  => bar2_enabled,
            cmd_mem_en    => open,
            bus_master_en => bus_master_en,
            intx_disable  => open,
            msix_enable   => msix_enable,
            msix_func_mask => msix_func_mask,
            irq_pending   => irq_pending
        );

    process
    begin
        -- Release reset
        wait for CLK_PERIOD * 3;
        rst <= '0';
        wait for CLK_PERIOD * 2;

        -- Test 1: Read Vendor/Device ID
        cfg_read(cfg_addr, cfg_ren, PCI_CFG_VENDOR_ID);
        assert cfg_rdata = ETH_DEVICE_ID & ETH_VENDOR_ID
            report "Vendor/Device ID mismatch: got " & to_hstring(cfg_rdata) severity failure;

        -- Test 2: Read Class Code
        cfg_read(cfg_addr, cfg_ren, PCI_CFG_REV_ID);
        assert cfg_rdata = ETH_CLASS_CODE & ETH_REVISION_ID
            report "Class code mismatch: got " & to_hstring(cfg_rdata) severity failure;

        -- Test 3: Read Subsystem IDs
        cfg_read(cfg_addr, cfg_ren, PCI_CFG_SUBSYS_VID);
        assert cfg_rdata = ETH_SUBSYS_ID & ETH_SUBSYS_VENDOR
            report "Subsystem ID mismatch" severity failure;

        -- Test 4: Read Capability Pointer
        cfg_read(cfg_addr, cfg_ren, PCI_CFG_CAP_PTR);
        assert cfg_rdata(7 downto 0) = std_logic_vector(to_unsigned(ETH_MSIX_CAP_OFFSET, 8))
            report "Cap pointer mismatch" severity failure;

        -- Test 5: BAR0 sizing
        cfg_write(cfg_addr, cfg_wdata, cfg_wen, cfg_be, PCI_CFG_BAR0, x"FFFFFFFF");
        cfg_read(cfg_addr, cfg_ren, PCI_CFG_BAR0);
        assert cfg_rdata = (ETH_BAR0_MASK or x"00000004")
            report "BAR0 mask mismatch: got " & to_hstring(cfg_rdata) severity failure;

        -- Test 6: BAR0 address assignment
        cfg_write(cfg_addr, cfg_wdata, cfg_wen, cfg_be, PCI_CFG_BAR0, x"80000000");
        cfg_write(cfg_addr, cfg_wdata, cfg_wen, cfg_be, PCI_CFG_BAR1, x"00000000");

        -- Test 7: BAR2 sizing
        cfg_write(cfg_addr, cfg_wdata, cfg_wen, cfg_be, PCI_CFG_BAR2, x"FFFFFFFF");
        cfg_read(cfg_addr, cfg_ren, PCI_CFG_BAR2);
        assert cfg_rdata = (ETH_BAR2_MASK or x"00000004")
            report "BAR2 mask mismatch: got " & to_hstring(cfg_rdata) severity failure;

        -- Test 8: BAR2 address assignment
        cfg_write(cfg_addr, cfg_wdata, cfg_wen, cfg_be, PCI_CFG_BAR2, x"80010000");
        cfg_write(cfg_addr, cfg_wdata, cfg_wen, cfg_be, PCI_CFG_BAR3, x"00000000");

        -- Test 9: Enable memory space and bus master
        assert bar0_enabled = '0'
            report "BAR0 should be disabled initially" severity failure;
        assert bus_master_en = '0'
            report "Bus master should be disabled initially" severity failure;

        cfg_write(cfg_addr, cfg_wdata, cfg_wen, cfg_be, PCI_CFG_COMMAND, x"00000006");
        wait for CLK_PERIOD;

        assert bar0_enabled = '1'
            report "BAR0 should be enabled after mem enable" severity failure;
        assert bus_master_en = '1'
            report "Bus master should be enabled" severity failure;

        -- Test 10: MSI-X capability
        cfg_read(cfg_addr, cfg_ren, ETH_MSIX_CAP_OFFSET);
        assert cfg_rdata(7 downto 0) = MSIX_CAP_ID
            report "MSI-X cap ID mismatch" severity failure;
        assert cfg_rdata(15 downto 8) = x"60"
            report "MSI-X next pointer mismatch" severity failure;
        -- Table size in bits 26:16 = 16 (17 vectors - 1)
        assert cfg_rdata(26 downto 16) = std_logic_vector(to_unsigned(16, 11))
            report "MSI-X table size mismatch" severity failure;

        -- Test 11: MSI-X Table Offset/BIR
        cfg_read(cfg_addr, cfg_ren, ETH_MSIX_CAP_OFFSET + 4);
        assert cfg_rdata = x"00004000"
            report "MSI-X table offset/BIR mismatch: got " & to_hstring(cfg_rdata) severity failure;

        -- Test 12: MSI-X PBA Offset/BIR
        cfg_read(cfg_addr, cfg_ren, ETH_MSIX_CAP_OFFSET + 8);
        assert cfg_rdata = x"00005000"
            report "MSI-X PBA offset/BIR mismatch: got " & to_hstring(cfg_rdata) severity failure;

        -- Test 13: Enable MSI-X
        assert msix_enable = '0'
            report "MSI-X should be disabled initially" severity failure;
        cfg_write(cfg_addr, cfg_wdata, cfg_wen, cfg_be, ETH_MSIX_CAP_OFFSET, x"80000000");
        wait for CLK_PERIOD;
        assert msix_enable = '1'
            report "MSI-X should be enabled after write" severity failure;

        -- Test 14: PM Capability
        cfg_read(cfg_addr, cfg_ren, ETH_PM_CAP_OFFSET);
        assert cfg_rdata(7 downto 0) = PM_CAP_ID
            report "PM cap ID mismatch" severity failure;
        assert cfg_rdata(15 downto 8) = x"00"
            report "PM next pointer should be 0" severity failure;

        -- Test 15: Interrupt status
        irq_pending <= '1';
        wait for CLK_PERIOD;
        cfg_read(cfg_addr, cfg_ren, PCI_CFG_COMMAND);
        assert cfg_rdata(19) = '1'
            report "IRQ status should reflect irq_pending" severity failure;

        report "TEST PASSED: tb_pci_eth_cfg";
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
