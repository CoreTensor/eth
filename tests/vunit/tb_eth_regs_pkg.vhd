-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_regs_pkg.vhd
-- Standard: VHDL-2008
-- Testbench for eth_regs_pkg: verify register offsets, address decode functions

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_regs_pkg.all;

entity tb_eth_regs_pkg is
end entity tb_eth_regs_pkg;

architecture sim of tb_eth_regs_pkg is
begin

    process
    begin
        -- Check BAR sizes
        assert ETH_BAR0_SIZE = 65536
            report "ETH_BAR0_SIZE must be 64KB" severity failure;
        assert ETH_BAR2_SIZE = 65536
            report "ETH_BAR2_SIZE must be 64KB" severity failure;

        -- Check global register offsets
        assert ETH_REG_DEV_ID = 16#0000#
            report "DEV_ID offset wrong" severity failure;
        assert ETH_REG_DEV_CTRL = 16#0008#
            report "DEV_CTRL offset wrong" severity failure;
        assert ETH_REG_INT_CTRL = 16#0010#
            report "INT_CTRL offset wrong" severity failure;

        -- Check RSS register offsets
        assert ETH_REG_RSS_CTRL = 16#0100#
            report "RSS_CTRL offset wrong" severity failure;
        assert ETH_REG_RSS_KEY_BASE = 16#0110#
            report "RSS_KEY_BASE offset wrong" severity failure;
        assert ETH_REG_RSS_INDIR_BASE = 16#0140#
            report "RSS_INDIR_BASE offset wrong" severity failure;

        -- Check flow table register offsets
        assert ETH_REG_FLOW_CTRL = 16#0200#
            report "FLOW_CTRL offset wrong" severity failure;

        -- Check RXQ register utility functions
        assert rxq_reg_offset(0, RXQ_OFF_CTRL) = 16#1000#
            report "RXQ0 CTRL offset wrong" severity failure;
        assert rxq_reg_offset(1, RXQ_OFF_CTRL) = 16#1040#
            report "RXQ1 CTRL offset wrong" severity failure;
        assert rxq_reg_offset(7, RXQ_OFF_CTRL) = 16#11C0#
            report "RXQ7 CTRL offset wrong" severity failure;
        assert rxq_reg_offset(0, RXQ_OFF_TAIL) = 16#1014#
            report "RXQ0 TAIL offset wrong" severity failure;

        -- Check TXQ register utility functions
        assert txq_reg_offset(0, TXQ_OFF_CTRL) = 16#2000#
            report "TXQ0 CTRL offset wrong" severity failure;
        assert txq_reg_offset(7, TXQ_OFF_CTRL) = 16#21C0#
            report "TXQ7 CTRL offset wrong" severity failure;

        -- Check address range functions
        assert is_rxq_addr(16#1000#) = true
            report "0x1000 should be RXQ addr" severity failure;
        assert is_rxq_addr(16#11FF#) = true
            report "0x11FF should be RXQ addr" severity failure;
        assert is_rxq_addr(16#0FFF#) = false
            report "0x0FFF should not be RXQ addr" severity failure;
        assert is_rxq_addr(16#1200#) = false
            report "0x1200 should not be RXQ addr" severity failure;

        assert is_txq_addr(16#2000#) = true
            report "0x2000 should be TXQ addr" severity failure;
        assert is_txq_addr(16#1FFF#) = false
            report "0x1FFF should not be TXQ addr" severity failure;

        -- Check queue ID extraction
        assert get_rxq_id(16#1000#) = 0
            report "RXQ ID at 0x1000 should be 0" severity failure;
        assert get_rxq_id(16#1040#) = 1
            report "RXQ ID at 0x1040 should be 1" severity failure;
        assert get_rxq_id(16#11C0#) = 7
            report "RXQ ID at 0x11C0 should be 7" severity failure;

        assert get_txq_id(16#2000#) = 0
            report "TXQ ID at 0x2000 should be 0" severity failure;
        assert get_txq_id(16#2040#) = 1
            report "TXQ ID at 0x2040 should be 1" severity failure;

        -- Check register offset extraction
        assert get_rxq_reg(16#1014#) = RXQ_OFF_TAIL
            report "RXQ reg at 0x1014 should be TAIL" severity failure;
        assert get_txq_reg(16#2014#) = TXQ_OFF_TAIL
            report "TXQ reg at 0x2014 should be TAIL" severity failure;

        -- Check MSI-X address ranges
        assert is_msix_table_addr(16#4000#) = true
            report "0x4000 should be MSI-X table" severity failure;
        assert is_msix_table_addr(16#3FFF#) = false
            report "0x3FFF should not be MSI-X table" severity failure;

        assert is_msix_pba_addr(16#5000#) = true
            report "0x5000 should be MSI-X PBA" severity failure;

        -- Check stats address range
        assert is_stats_addr(16#6000#) = true
            report "0x6000 should be stats" severity failure;
        assert is_stats_addr(16#5FFF#) = false
            report "0x5FFF should not be stats" severity failure;

        report "TEST PASSED: tb_eth_regs_pkg";
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
