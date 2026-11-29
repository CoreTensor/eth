-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_ep_isa_core.vhd
-- Standard: VHDL-2008
-- Testbench for ep_isa_core: EP-ISA execution engine

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.ep_isa_pkg.all;

entity tb_ep_isa_core is
end entity tb_ep_isa_core;

architecture sim of tb_ep_isa_core is

    constant CLK_PERIOD : time := 10 ns;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';

    -- Program memory
    signal prog_addr    : std_logic_vector(8 downto 0);
    signal prog_data    : std_logic_vector(63 downto 0);

    -- Control
    signal start        : std_logic := '0';
    signal done_sig     : std_logic;
    signal action_out   : std_logic_vector(7 downto 0);
    signal error_sig    : std_logic;

    -- Packet data (stub)
    signal pkt_addr     : std_logic_vector(10 downto 0);
    signal pkt_data     : std_logic_vector(7 downto 0) := (others => '0');

    -- Map interface (records)
    signal map_lu_out   : map_lu_req_t;
    signal map_lu_in    : map_lu_rsp_t := MAP_LU_RSP_INIT;
    signal map_upd_out  : map_upd_req_t;
    signal map_upd_in   : map_upd_rsp_t := MAP_UPD_RSP_INIT;
    signal map_del_out  : map_del_req_t;
    signal map_del_in   : map_del_rsp_t := MAP_DEL_RSP_INIT;

    -- Flow lookup interface (records)
    signal flow_lu_out  : flow_lu_req_t;
    signal flow_lu_in   : flow_lu_rsp_t := FLOW_LU_RSP_INIT;

    -- Program memory storage (512 x 64-bit)
    type prog_mem_t is array (0 to 511) of std_logic_vector(63 downto 0);
    signal prog_mem : prog_mem_t := (others => (others => '0'));

    signal sim_done : boolean := false;

    -- Timeout watchdog: maximum cycles before declaring hang
    constant MAX_WAIT_CYCLES : natural := 2000;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not sim_done else '0';

    -- Program memory read (combinational, 1-cycle latency from address)
    prog_data <= prog_mem(to_integer(unsigned(prog_addr)));

    -- DUT instantiation
    u_dut : entity work.ep_isa_core
        port map (
            clk           => clk,
            rst           => rst,
            prog_addr     => prog_addr,
            prog_data     => prog_data,
            start         => start,
            done          => done_sig,
            action_out    => action_out,
            error         => error_sig,
            pkt_addr      => pkt_addr,
            pkt_data      => pkt_data,
            map_lu_out    => map_lu_out,
            map_lu_in     => map_lu_in,
            map_upd_out   => map_upd_out,
            map_upd_in    => map_upd_in,
            map_del_out   => map_del_out,
            map_del_in    => map_del_in,
            flow_lu_out   => flow_lu_out,
            flow_lu_in    => flow_lu_in
        );

    -- Stimulus process
    p_stim : process
        variable wait_cnt : natural;

        -- Helper: wait for done or timeout
        procedure wait_for_done is
        begin
            wait_cnt := 0;
            while done_sig /= '1' loop
                wait until rising_edge(clk);
                wait_cnt := wait_cnt + 1;
                assert wait_cnt < MAX_WAIT_CYCLES
                    report "TIMEOUT: core did not assert done within " &
                           integer'image(MAX_WAIT_CYCLES) & " cycles"
                    severity failure;
            end loop;
        end procedure;

    begin
        -- Reset
        rst   <= '1';
        start <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst   <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: Simple program
        -- LDI r0, 0x01 (ACT_PASS)
        -- ACTION
        -- Expected: done='1', action_out=0x01, error='0'
        ---------------------------------------------------------------
        report "Test 1: Simple program (LDI + ACTION)";

        -- Load program
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 0, 0, 0, x"00000001");
        prog_mem(1) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        wait until rising_edge(clk);

        -- Start execution
        start <= '1';
        wait until rising_edge(clk);
        start <= '0';

        -- Wait for done
        wait_for_done;

        assert done_sig = '1'
            report "Test 1 FAILED: done not asserted"
            severity failure;

        assert error_sig = '0'
            report "Test 1 FAILED: error asserted unexpectedly"
            severity failure;

        assert action_out = x"01"
            report "Test 1 FAILED: action_out expected 0x01, got 0x" &
                   to_hstring(action_out)
            severity failure;

        report "Test 1 PASSED";

        -- Wait for core to return to IDLE
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 2: ALU test
        -- LDI r1, 10
        -- LDI r2, 20
        -- ADD r3, r1, r2
        -- LDI r0, 0x01 (ACT_PASS)
        -- ACTION
        -- Expected: done='1', action_out=0x01, error='0'
        ---------------------------------------------------------------
        report "Test 2: ALU test (LDI + ADD + ACTION)";

        -- Load program
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"0000000A");
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"00000014");
        prog_mem(2) <= ep_make_insn(OP_ADD, 3, 1, 2, x"00000000");
        prog_mem(3) <= ep_make_insn(OP_LDI, 0, 0, 0, x"00000001");
        prog_mem(4) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        wait until rising_edge(clk);

        -- Start execution
        start <= '1';
        wait until rising_edge(clk);
        start <= '0';

        -- Wait for done
        wait_for_done;

        assert done_sig = '1'
            report "Test 2 FAILED: done not asserted"
            severity failure;

        assert error_sig = '0'
            report "Test 2 FAILED: error asserted unexpectedly"
            severity failure;

        assert action_out = x"01"
            report "Test 2 FAILED: action_out expected 0x01, got 0x" &
                   to_hstring(action_out)
            severity failure;

        report "Test 2 PASSED";

        -- Wait for core to return to IDLE
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 3: Branch test
        -- Addr 0: LDI r1, 5
        -- Addr 1: LDI r2, 5
        -- Addr 2: CMP r1, r2          (sets zero flag)
        -- Addr 3: BEQ target=5        (branch to addr 5, skip addr 4)
        -- Addr 4: LDI r0, 0x02        (ACT_DROP -- should be skipped)
        -- Addr 5: LDI r0, 0x01        (ACT_PASS)
        -- Addr 6: ACTION
        -- Expected: action_out=0x01 (DROP was skipped)
        ---------------------------------------------------------------
        report "Test 3: Branch test (CMP + BEQ skip)";

        -- Load program
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000005");
        prog_mem(1) <= ep_make_insn(OP_LDI, 2, 0, 0, x"00000005");
        prog_mem(2) <= ep_make_insn(OP_CMP, 0, 1, 2, x"00000000");
        prog_mem(3) <= ep_make_insn(OP_BEQ, 0, 0, 0, x"00000005");
        prog_mem(4) <= ep_make_insn(OP_LDI, 0, 0, 0, x"00000002");
        prog_mem(5) <= ep_make_insn(OP_LDI, 0, 0, 0, x"00000001");
        prog_mem(6) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        wait until rising_edge(clk);

        -- Start execution
        start <= '1';
        wait until rising_edge(clk);
        start <= '0';

        -- Wait for done
        wait_for_done;

        assert done_sig = '1'
            report "Test 3 FAILED: done not asserted"
            severity failure;

        assert error_sig = '0'
            report "Test 3 FAILED: error asserted unexpectedly"
            severity failure;

        assert action_out = x"01"
            report "Test 3 FAILED: action_out expected 0x01 (PASS), got 0x" &
                   to_hstring(action_out) & " (branch was not taken)"
            severity failure;

        report "Test 3 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_ep_isa_core";
        std.env.stop(0);
        sim_done <= true;
        wait;
    end process;

end architecture sim;
