-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_pkg.vhd
-- Standard: VHDL-2008
-- Testbench for eth_pkg: verify constants, record sizes, action encoding

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;

entity tb_eth_pkg is
end entity tb_eth_pkg;

architecture sim of tb_eth_pkg is
begin

    process
        variable action : std_logic_vector(31 downto 0);
        variable act_t  : std_logic_vector(3 downto 0);
        variable act_p  : std_logic_vector(11 downto 0);
    begin
        -- Check queue/budget constants
        assert ETH_NUM_RXQ = 8
            report "ETH_NUM_RXQ must be 8" severity failure;
        assert ETH_NUM_TXQ = 8
            report "ETH_NUM_TXQ must be 8" severity failure;
        assert ETH_MAX_PKT = 2048
            report "ETH_MAX_PKT must be 2048" severity failure;
        assert ETH_MIN_PKT = 64
            report "ETH_MIN_PKT must be 64" severity failure;
        assert ETH_MAX_SG_SEGS = 4
            report "ETH_MAX_SG_SEGS must be 4" severity failure;
        assert ETH_MSIX_VECTORS = 17
            report "ETH_MSIX_VECTORS must be 17" severity failure;
        assert EP_MAX_INSNS = 512
            report "EP_MAX_INSNS must be 512" severity failure;
        assert EP_MAX_MAP_OPS = 8
            report "EP_MAX_MAP_OPS must be 8" severity failure;
        assert EP_MAX_LOOP_ITER = 8
            report "EP_MAX_LOOP_ITER must be 8" severity failure;
        assert EP_NUM_REGS = 16
            report "EP_NUM_REGS must be 16" severity failure;

        -- Check descriptor sizes
        assert RX_DESC_BYTES = 64
            report "RX_DESC_BYTES must be 64" severity failure;
        assert DMA_CPL_BYTES = 32
            report "DMA_CPL_BYTES must be 32" severity failure;
        assert TX_DESC_BYTES = 64
            report "TX_DESC_BYTES must be 64" severity failure;
        assert DMA_CPL_SHIFT = 5
            report "DMA_CPL_SHIFT must be 5" severity failure;

        -- Test action encoding
        action := make_action(ACT_PASS, x"003");
        act_t := action_type(action);
        act_p := action_param(action);
        assert act_t = ACT_PASS
            report "Action type should be PASS" severity failure;
        assert act_p = x"003"
            report "Action param should be 3" severity failure;

        action := make_action(ACT_DROP, x"000");
        assert action_type(action) = ACT_DROP
            report "Action type should be DROP" severity failure;

        action := make_action(ACT_MARK, x"0FF");
        assert action_type(action) = ACT_MARK
            report "Action type should be MARK" severity failure;
        assert action_param(action) = x"0FF"
            report "Action param should be 0xFF" severity failure;

        action := make_action(ACT_RUN_PROG, x"007");
        assert action_type(action) = ACT_RUN_PROG
            report "Action type should be RUN_PROG" severity failure;
        assert action_param(action) = x"007"
            report "Action param should be 7" severity failure;

        action := make_action(ACT_PUNT, x"000");
        assert action_type(action) = ACT_PUNT
            report "Action type should be PUNT" severity failure;

        -- Test safe_to_int
        assert safe_to_int(to_unsigned(42, 8)) = 42
            report "safe_to_int(42) failed" severity failure;
        assert safe_to_int(to_unsigned(0, 16)) = 0
            report "safe_to_int(0) failed" severity failure;
        assert safe_to_int(to_unsigned(255, 8)) = 255
            report "safe_to_int(255) failed" severity failure;

        -- Test initial values
        assert RX_DESC_INIT.nsegs = x"0000"
            report "RX_DESC_INIT.nsegs not zero" severity failure;
        assert TX_DESC_INIT.nsegs = x"0000"
            report "TX_DESC_INIT.nsegs not zero" severity failure;
        assert PARSE_RESULT_INIT.valid = '0'
            report "PARSE_RESULT_INIT.valid not 0" severity failure;

        report "TEST PASSED: tb_eth_pkg";
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
