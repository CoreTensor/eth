-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_ep_isa_map_integ.vhd
-- Standard: VHDL-2008
-- Tests EP-ISA core + real ep_isa_map integration:
-- Lookup miss, update+lookup, delete+lookup, multiple keys, overwrite

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.ep_isa_pkg.all;

entity tb_ep_isa_map_integ is
end entity tb_ep_isa_map_integ;

architecture sim of tb_ep_isa_map_integ is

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

    -- Map interface wires (core <-> map)
    signal map_lu_out  : map_lu_req_t;
    signal map_lu_in   : map_lu_rsp_t;
    signal map_upd_out : map_upd_req_t;
    signal map_upd_in  : map_upd_rsp_t;
    signal map_upd_ok  : std_logic;
    signal map_del_out : map_del_req_t;
    signal map_del_in  : map_del_rsp_t;
    signal flow_lu_out : flow_lu_req_t;
    signal flow_lu_in  : flow_lu_rsp_t := FLOW_LU_RSP_INIT;
    signal map_clear   : std_logic := '0';

    type prog_mem_t is array (0 to 511) of std_logic_vector(63 downto 0);
    signal prog_mem : prog_mem_t := (others => (others => '0'));

    signal sim_done : boolean := false;
    constant MAX_WAIT_CYCLES : natural := 2000;

begin

    clk <= not clk after CLK_PERIOD / 2 when not sim_done else '0';
    prog_data <= prog_mem(to_integer(unsigned(prog_addr)));

    -- DUT: EP-ISA core
    u_core : entity work.ep_isa_core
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

    -- Real ep_isa_map module
    u_map : entity work.ep_isa_map
        generic map (
            G_NUM_ENTRIES => 64
        )
        port map (
            clk     => clk,
            rst     => rst,
            lu_req  => map_lu_out,
            lu_rsp  => map_lu_in,
            upd_req => map_upd_out,
            upd_rsp => map_upd_in,
            upd_ok  => map_upd_ok,
            del_req => map_del_out,
            del_rsp => map_del_in,
            clear   => map_clear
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
        -- Test 1: Lookup miss (key=0x42 not in map -> r0=0)
        ---------------------------------------------------------------
        report "Test 1: Lookup miss";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000042");       -- r1 = key
        prog_mem(1) <= ep_make_insn(OP_MAP_LOOKUP, 0, 1, 0, x"00000000"); -- r0 = map[0x42]
        prog_mem(2) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"00", "Test 1 (lookup miss)");

        ---------------------------------------------------------------
        -- Test 2: Update + lookup (insert k=0x42,v=0x99; lookup -> 0x99)
        ---------------------------------------------------------------
        report "Test 2: Update + lookup";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000042");       -- r1 = key
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"00000099");       -- r2 = value
        prog_mem(2) <= ep_make_insn(OP_MAP_UPDATE, 0, 1, 2, x"00000000"); -- map[0x42] = 0x99
        prog_mem(3) <= ep_make_insn(OP_MAP_LOOKUP, 0, 1, 0, x"00000000"); -- r0 = map[0x42]
        prog_mem(4) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"99", "Test 2 (update+lookup)");

        -- Clear map between tests
        map_clear <= '1';
        wait until rising_edge(clk);
        map_clear <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 3: Delete + lookup (insert, delete, lookup -> 0)
        ---------------------------------------------------------------
        report "Test 3: Delete + lookup";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000042");       -- r1 = key
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"00000099");       -- r2 = value
        prog_mem(2) <= ep_make_insn(OP_MAP_UPDATE, 0, 1, 2, x"00000000"); -- insert
        prog_mem(3) <= ep_make_insn(OP_MAP_DELETE, 0, 1, 0, x"00000000"); -- delete
        prog_mem(4) <= ep_make_insn(OP_MAP_LOOKUP, 0, 1, 0, x"00000000"); -- lookup -> miss
        prog_mem(5) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"00", "Test 3 (delete+lookup)");

        map_clear <= '1';
        wait until rising_edge(clk);
        map_clear <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 4: Multiple keys (k=1,v=0xAA; k=2,v=0xBB; lookup k=1 -> 0xAA)
        ---------------------------------------------------------------
        report "Test 4: Multiple keys";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000001");       -- r1 = key1
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"000000AA");       -- r2 = val1
        prog_mem(2) <= ep_make_insn(OP_MAP_UPDATE, 0, 1, 2, x"00000000"); -- map[1]=0xAA
        prog_mem(3) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000002");       -- r1 = key2
        prog_mem(4) <= ep_make_insn(OP_LDI, 2, 0, 0, x"000000BB");       -- r2 = val2
        prog_mem(5) <= ep_make_insn(OP_MAP_UPDATE, 0, 1, 2, x"00000000"); -- map[2]=0xBB
        prog_mem(6) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000001");       -- r1 = key1
        prog_mem(7) <= ep_make_insn(OP_MAP_LOOKUP, 0, 1, 0, x"00000000"); -- r0 = map[1]
        prog_mem(8) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"AA", "Test 4 (multiple keys)");

        map_clear <= '1';
        wait until rising_edge(clk);
        map_clear <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 5: Overwrite (k=1,v=0xAA; k=1,v=0xBB; lookup -> 0xBB)
        ---------------------------------------------------------------
        report "Test 5: Overwrite";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000001");       -- r1 = key
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"000000AA");       -- r2 = val1
        prog_mem(2) <= ep_make_insn(OP_MAP_UPDATE, 0, 1, 2, x"00000000"); -- map[1]=0xAA
        prog_mem(3) <= ep_make_insn(OP_LDI, 2, 0, 0, x"000000BB");       -- r2 = val2
        prog_mem(4) <= ep_make_insn(OP_MAP_UPDATE, 0, 1, 2, x"00000000"); -- map[1]=0xBB
        prog_mem(5) <= ep_make_insn(OP_MAP_LOOKUP, 0, 1, 0, x"00000000"); -- r0 = map[1]
        prog_mem(6) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;
        check_action(x"BB", "Test 5 (overwrite)");

        ---------------------------------------------------------------
        report "TEST PASSED: tb_ep_isa_map_integ";
        sim_done <= true;
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
