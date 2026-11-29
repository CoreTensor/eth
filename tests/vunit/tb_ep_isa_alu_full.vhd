-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_ep_isa_alu_full.vhd
-- Standard: VHDL-2008
-- Tests all EP-ISA ALU opcodes through ep_isa_core:
-- SUB, AND, OR, XOR, SHL, SHR, ADDI, BNE, BLT, BGE, JMP, NOP

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.ep_isa_pkg.all;

entity tb_ep_isa_alu_full is
end entity tb_ep_isa_alu_full;

architecture sim of tb_ep_isa_alu_full is

    constant CLK_PERIOD : time := 10 ns;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';

    signal prog_addr    : std_logic_vector(8 downto 0);
    signal prog_data    : std_logic_vector(63 downto 0);
    signal start        : std_logic := '0';
    signal done_sig     : std_logic;
    signal action_out   : std_logic_vector(7 downto 0);
    signal error_sig    : std_logic;
    signal pkt_addr     : std_logic_vector(10 downto 0);
    signal pkt_data     : std_logic_vector(7 downto 0) := (others => '0');

    signal map_lu_out  : map_lu_req_t;
    signal map_lu_in   : map_lu_rsp_t  := MAP_LU_RSP_INIT;
    signal map_upd_out : map_upd_req_t;
    signal map_upd_in  : map_upd_rsp_t := MAP_UPD_RSP_INIT;
    signal map_del_out : map_del_req_t;
    signal map_del_in  : map_del_rsp_t := MAP_DEL_RSP_INIT;
    signal flow_lu_out : flow_lu_req_t;
    signal flow_lu_in  : flow_lu_rsp_t := FLOW_LU_RSP_INIT;

    type prog_mem_t is array (0 to 511) of std_logic_vector(63 downto 0);
    signal prog_mem : prog_mem_t := (others => (others => '0'));

    signal sim_done : boolean := false;
    constant MAX_WAIT_CYCLES : natural := 2000;

begin

    clk <= not clk after CLK_PERIOD / 2 when not sim_done else '0';
    prog_data <= prog_mem(to_integer(unsigned(prog_addr)));

    u_dut : entity work.ep_isa_core
        port map (
            clk         => clk,
            rst         => rst,
            prog_addr   => prog_addr,
            prog_data   => prog_data,
            start       => start,
            done        => done_sig,
            action_out  => action_out,
            error       => error_sig,
            pkt_addr    => pkt_addr,
            pkt_data    => pkt_data,
            map_lu_out  => map_lu_out,
            map_lu_in   => map_lu_in,
            map_upd_out => map_upd_out,
            map_upd_in  => map_upd_in,
            map_del_out => map_del_out,
            map_del_in  => map_del_in,
            flow_lu_out => flow_lu_out,
            flow_lu_in  => flow_lu_in
        );

    p_stim : process
        variable wait_cnt : natural;

        procedure wait_for_done is
        begin
            wait_cnt := 0;
            while done_sig /= '1' loop
                wait until rising_edge(clk);
                wait_cnt := wait_cnt + 1;
                assert wait_cnt < MAX_WAIT_CYCLES
                    report "TIMEOUT: core did not assert done"
                    severity failure;
            end loop;
        end procedure;

        procedure run_test is
        begin
            wait until rising_edge(clk);
            start <= '1';
            wait until rising_edge(clk);
            start <= '0';
            wait_for_done;
        end procedure;

        procedure check_action(expected : std_logic_vector(7 downto 0); name : string) is
        begin
            assert error_sig = '0'
                report name & " FAILED: error asserted"
                severity failure;
            assert action_out = expected
                report name & " FAILED: expected 0x" & to_hstring(expected) &
                       ", got 0x" & to_hstring(action_out)
                severity failure;
            report name & " PASSED";
            wait until rising_edge(clk);
            wait until rising_edge(clk);
        end procedure;

    begin
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: SUB (30 - 10 = 20 = 0x14)
        ---------------------------------------------------------------
        report "Test 1: SUB";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"0000001E");  -- r1 = 30
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"0000000A");  -- r2 = 10
        prog_mem(2) <= ep_make_insn(OP_SUB, 0, 1, 2, x"00000000");  -- r0 = r1 - r2 = 20
        prog_mem(3) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"14", "Test 1 (SUB)");

        ---------------------------------------------------------------
        -- Test 2: AND (0xFF & 0x0F = 0x0F)
        ---------------------------------------------------------------
        report "Test 2: AND";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"000000FF");
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"0000000F");
        prog_mem(2) <= ep_make_insn(OP_AND, 0, 1, 2, x"00000000");
        prog_mem(3) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"0F", "Test 2 (AND)");

        ---------------------------------------------------------------
        -- Test 3: OR (0xF0 | 0x0F = 0xFF)
        ---------------------------------------------------------------
        report "Test 3: OR";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"000000F0");
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"0000000F");
        prog_mem(2) <= ep_make_insn(OP_OR, 0, 1, 2, x"00000000");
        prog_mem(3) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"FF", "Test 3 (OR)");

        ---------------------------------------------------------------
        -- Test 4: XOR (0xFF ^ 0xF0 = 0x0F)
        ---------------------------------------------------------------
        report "Test 4: XOR";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"000000FF");
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"000000F0");
        prog_mem(2) <= ep_make_insn(OP_XOR, 0, 1, 2, x"00000000");
        prog_mem(3) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"0F", "Test 4 (XOR)");

        ---------------------------------------------------------------
        -- Test 5: SHL (1 << 4 = 16 = 0x10)
        ---------------------------------------------------------------
        report "Test 5: SHL";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000001");
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"00000004");
        prog_mem(2) <= ep_make_insn(OP_SHL, 0, 1, 2, x"00000000");
        prog_mem(3) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"10", "Test 5 (SHL)");

        ---------------------------------------------------------------
        -- Test 6: SHR (0x80 >> 3 = 0x10)
        ---------------------------------------------------------------
        report "Test 6: SHR";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000080");
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"00000003");
        prog_mem(2) <= ep_make_insn(OP_SHR, 0, 1, 2, x"00000000");
        prog_mem(3) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"10", "Test 6 (SHR)");

        ---------------------------------------------------------------
        -- Test 7: ADDI (10 + 5 = 15 = 0x0F)
        ---------------------------------------------------------------
        report "Test 7: ADDI";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"0000000A");  -- r1 = 10
        prog_mem(1) <= ep_make_insn(OP_ADDI, 0, 1, 0, x"00000005"); -- r0 = r1 + 5
        prog_mem(2) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"0F", "Test 7 (ADDI)");

        ---------------------------------------------------------------
        -- Test 8: BNE taken (5 != 3, skip DROP)
        -- 0: LDI r1, 5
        -- 1: LDI r2, 3
        -- 2: CMP r1, r2 (5-3=2, zero=0)
        -- 3: BNE to 6  (zero=0 -> taken)
        -- 4: LDI r0, 0xBB (FAIL)
        -- 5: ACTION
        -- 6: LDI r0, 0xAA (PASS)
        -- 7: ACTION
        ---------------------------------------------------------------
        report "Test 8: BNE taken";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000005");
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"00000003");
        prog_mem(2) <= ep_make_insn(OP_CMP, 0, 1, 2, x"00000000");
        prog_mem(3) <= ep_make_insn(OP_BNE, 0, 0, 0, x"00000006");
        prog_mem(4) <= ep_make_insn(OP_LDI, 0, 0, 0, x"000000BB");
        prog_mem(5) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        prog_mem(6) <= ep_make_insn(OP_LDI, 0, 0, 0, x"000000AA");
        prog_mem(7) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"AA", "Test 8 (BNE taken)");

        ---------------------------------------------------------------
        -- Test 9: BLT taken (3 < 5, skip DROP)
        -- CMP r1, r2 => 3-5=-2, neg=1 -> BLT taken
        ---------------------------------------------------------------
        report "Test 9: BLT taken";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000003");
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"00000005");
        prog_mem(2) <= ep_make_insn(OP_CMP, 0, 1, 2, x"00000000");
        prog_mem(3) <= ep_make_insn(OP_BLT, 0, 0, 0, x"00000006");
        prog_mem(4) <= ep_make_insn(OP_LDI, 0, 0, 0, x"000000BB");
        prog_mem(5) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        prog_mem(6) <= ep_make_insn(OP_LDI, 0, 0, 0, x"000000AA");
        prog_mem(7) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"AA", "Test 9 (BLT taken)");

        ---------------------------------------------------------------
        -- Test 10: BGE taken (5 >= 3, skip DROP)
        -- CMP r1, r2 => 5-3=2, neg=0 -> BGE taken
        ---------------------------------------------------------------
        report "Test 10: BGE taken";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000005");
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"00000003");
        prog_mem(2) <= ep_make_insn(OP_CMP, 0, 1, 2, x"00000000");
        prog_mem(3) <= ep_make_insn(OP_BGE, 0, 0, 0, x"00000006");
        prog_mem(4) <= ep_make_insn(OP_LDI, 0, 0, 0, x"000000BB");
        prog_mem(5) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        prog_mem(6) <= ep_make_insn(OP_LDI, 0, 0, 0, x"000000AA");
        prog_mem(7) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"AA", "Test 10 (BGE taken)");

        ---------------------------------------------------------------
        -- Test 11: JMP (unconditional, skip DROP)
        -- 0: JMP to 3
        -- 1: LDI r0, 0xBB (FAIL)
        -- 2: ACTION
        -- 3: LDI r0, 0xAA (PASS)
        -- 4: ACTION
        ---------------------------------------------------------------
        report "Test 11: JMP";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_JMP, 0, 0, 0, x"00000003");
        prog_mem(1) <= ep_make_insn(OP_LDI, 0, 0, 0, x"000000BB");
        prog_mem(2) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        prog_mem(3) <= ep_make_insn(OP_LDI, 0, 0, 0, x"000000AA");
        prog_mem(4) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"AA", "Test 11 (JMP)");

        ---------------------------------------------------------------
        -- Test 12: NOP (execute two NOPs, then produce result)
        ---------------------------------------------------------------
        report "Test 12: NOP";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_NOP, 0, 0, 0, x"00000000");
        prog_mem(1) <= ep_make_insn(OP_NOP, 0, 0, 0, x"00000000");
        prog_mem(2) <= ep_make_insn(OP_LDI, 0, 0, 0, x"000000AA");
        prog_mem(3) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"AA", "Test 12 (NOP)");

        ---------------------------------------------------------------
        report "TEST PASSED: tb_ep_isa_alu_full";
        sim_done <= true;
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
