-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_ep_isa_limits.vhd
-- Standard: VHDL-2008
-- Tests EP-ISA budget exhaustion and loop limits:
-- Instruction budget (512), exact budget, loop limit (8), bounded loop, map budget (8)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.ep_isa_pkg.all;

entity tb_ep_isa_limits is
end entity tb_ep_isa_limits;

architecture sim of tb_ep_isa_limits is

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
    constant MAX_WAIT_CYCLES : natural := 10000;

    -- ACT_PUNT extended to 8 bits (error action)
    constant ACT_PUNT_8 : std_logic_vector(7 downto 0) := x"0" & ACT_PUNT;

begin

    clk <= not clk after CLK_PERIOD / 2 when not sim_done else '0';
    prog_data <= prog_mem(to_integer(unsigned(prog_addr)));

    -- Map stub: respond with done after 1 cycle
    p_map_stub : process(clk)
    begin
        if rising_edge(clk) then
            map_lu_in.done <= '0';
            if map_lu_out.valid = '1' then
                map_lu_in.done  <= '1';
                map_lu_in.hit   <= '0';
                map_lu_in.value <= (others => '0');
            end if;
        end if;
    end process;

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

    begin
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: Instruction budget exhaustion (512 NOPs wraps -> error)
        -- All 512 slots filled with NOP. After 512 NOPs, PC wraps to 0,
        -- budget=0 -> error on 513th instruction attempt
        ---------------------------------------------------------------
        report "Test 1: Instruction budget exhaustion";
        for i in 0 to 511 loop
            prog_mem(i) <= ep_make_insn(OP_NOP, 0, 0, 0, x"00000000");
        end loop;
        wait until rising_edge(clk);

        run_test;

        assert error_sig = '1'
            report "Test 1 FAILED: expected error='1'" severity failure;
        assert action_out = ACT_PUNT_8
            report "Test 1 FAILED: expected ACT_PUNT, got 0x" & to_hstring(action_out)
            severity failure;
        report "Test 1 PASSED: budget exhaustion triggers error";
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 2: Exact budget (510 NOPs + LDI + ACTION = 512 insns)
        ---------------------------------------------------------------
        report "Test 2: Exact budget (512 instructions)";
        for i in 0 to 511 loop
            prog_mem(i) <= ep_make_insn(OP_NOP, 0, 0, 0, x"00000000");
        end loop;
        prog_mem(510) <= ep_make_insn(OP_LDI, 0, 0, 0, x"000000AA");
        prog_mem(511) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        wait until rising_edge(clk);

        run_test;

        assert error_sig = '0'
            report "Test 2 FAILED: unexpected error" severity failure;
        assert action_out = x"AA"
            report "Test 2 FAILED: expected 0xAA, got 0x" & to_hstring(action_out)
            severity failure;
        report "Test 2 PASSED: exact budget succeeds";
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 3: Loop limit (infinite JMP loop -> error after 8 backward branches)
        -- addr 0: LDI r1, 0
        -- addr 1: ADDI r1, r1, 1
        -- addr 2: JMP to 1  (backward branch)
        -- 9th backward branch triggers error
        ---------------------------------------------------------------
        report "Test 3: Loop limit exhaustion";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000000");
        prog_mem(1) <= ep_make_insn(OP_ADDI, 1, 1, 0, x"00000001");
        prog_mem(2) <= ep_make_insn(OP_JMP, 0, 0, 0, x"00000001");
        wait until rising_edge(clk);

        run_test;

        assert error_sig = '1'
            report "Test 3 FAILED: expected error='1'" severity failure;
        assert action_out = ACT_PUNT_8
            report "Test 3 FAILED: expected ACT_PUNT" severity failure;
        report "Test 3 PASSED: loop limit triggers error";
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 4: Bounded loop OK (7 iterations, 6 backward branches)
        -- addr 0: LDI r1, 0      (counter)
        -- addr 1: LDI r2, 7      (limit)
        -- addr 2: ADDI r1, r1, 1
        -- addr 3: CMP r1, r2     (r1 - r2: negative while r1 < r2)
        -- addr 4: BLT to 2       (backward branch while r1 < 7)
        -- addr 5: LDI r0, 0xAA
        -- addr 6: ACTION
        ---------------------------------------------------------------
        report "Test 4: Bounded loop (6 backward branches, under limit)";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000000");
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"00000007");
        prog_mem(2) <= ep_make_insn(OP_ADDI, 1, 1, 0, x"00000001");
        prog_mem(3) <= ep_make_insn(OP_CMP, 0, 1, 2, x"00000000");
        prog_mem(4) <= ep_make_insn(OP_BLT, 0, 0, 0, x"00000002");
        prog_mem(5) <= ep_make_insn(OP_LDI, 0, 0, 0, x"000000AA");
        prog_mem(6) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        wait until rising_edge(clk);

        run_test;

        assert error_sig = '0'
            report "Test 4 FAILED: unexpected error" severity failure;
        assert action_out = x"AA"
            report "Test 4 FAILED: expected 0xAA, got 0x" & to_hstring(action_out)
            severity failure;
        report "Test 4 PASSED: bounded loop completes normally";
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 5: Map budget exhaustion (9 MAP_LOOKUPs, budget=8)
        -- addr 0: LDI r1, 0x42   (key)
        -- addr 1-8: MAP_LOOKUP x8 (budget: 8->7->...->0)
        -- addr 9: MAP_LOOKUP      (budget=0 -> error)
        ---------------------------------------------------------------
        report "Test 5: Map budget exhaustion";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000042");
        for i in 1 to 9 loop
            prog_mem(i) <= ep_make_insn(OP_MAP_LOOKUP, 0, 1, 0, x"00000000");
        end loop;
        prog_mem(10) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        wait until rising_edge(clk);

        run_test;

        assert error_sig = '1'
            report "Test 5 FAILED: expected error='1'" severity failure;
        assert action_out = ACT_PUNT_8
            report "Test 5 FAILED: expected ACT_PUNT" severity failure;
        report "Test 5 PASSED: map budget exhaustion triggers error";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_ep_isa_limits";
        sim_done <= true;
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
