-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_ep_isa_map.vhd
-- Standard: VHDL-2008
-- Testbench for ep_isa_map: SRAM-backed key-value map storage for EP-ISA

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;
use work.ep_isa_pkg.all;

entity tb_ep_isa_map is
end entity tb_ep_isa_map;

architecture sim of tb_ep_isa_map is

    constant CLK_PERIOD : time := 10 ns;

    -- Use default generics
    constant C_NUM_ENTRIES : natural := 64;

    signal clk       : std_logic := '0';
    signal rst       : std_logic := '1';

    -- Lookup interface (record)
    signal lu_req    : map_lu_req_t := MAP_LU_REQ_INIT;
    signal lu_rsp    : map_lu_rsp_t;

    -- Update interface (record)
    signal upd_req   : map_upd_req_t := MAP_UPD_REQ_INIT;
    signal upd_rsp   : map_upd_rsp_t;
    signal upd_ok    : std_logic;

    -- Delete interface (record)
    signal del_req   : map_del_req_t := MAP_DEL_REQ_INIT;
    signal del_rsp   : map_del_rsp_t;

    -- Clear
    signal clear_sig  : std_logic := '0';

    signal done : boolean := false;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT instantiation
    u_dut : entity work.ep_isa_map
        generic map (
            G_NUM_ENTRIES => C_NUM_ENTRIES
        )
        port map (
            clk       => clk,
            rst       => rst,
            lu_req    => lu_req,
            lu_rsp    => lu_rsp,
            upd_req   => upd_req,
            upd_rsp   => upd_rsp,
            upd_ok    => upd_ok,
            del_req   => del_req,
            del_rsp   => del_rsp,
            clear     => clear_sig
        );

    -- Stimulus process
    p_stim : process
    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: Insert key=0x100, value=0xAA. Lookup, verify hit.
        ---------------------------------------------------------------
        report "Test 1: Insert + lookup hit";

        -- Insert key=0x100, value=0xAA
        upd_req.valid <= '1';
        upd_req.key   <= x"00000100";
        upd_req.value <= x"000000AA";
        wait until rising_edge(clk);
        upd_req.valid <= '0';

        -- Wait for update done
        wait until rising_edge(clk);

        assert upd_rsp.done = '1'
            report "Test 1 FAILED: upd_done not asserted after insert"
            severity failure;

        assert upd_ok = '1'
            report "Test 1 FAILED: upd_ok not asserted"
            severity failure;

        -- Lookup key=0x100
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= x"00000100";
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        -- Wait for lookup done
        wait until rising_edge(clk);

        assert lu_rsp.done = '1'
            report "Test 1 FAILED: lu_done not asserted"
            severity failure;

        assert lu_rsp.hit = '1'
            report "Test 1 FAILED: lu_hit not asserted (expected hit)"
            severity failure;

        assert lu_rsp.value = x"000000AA"
            report "Test 1 FAILED: lu_value mismatch, expected 0x000000AA got 0x" &
                   to_hstring(lu_rsp.value)
            severity failure;

        report "Test 1 PASSED: insert + lookup hit with correct value";

        ---------------------------------------------------------------
        -- Test 2: Lookup miss on key=0x200 (never inserted)
        ---------------------------------------------------------------
        report "Test 2: Lookup miss";

        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= x"00000200";
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        wait until rising_edge(clk);

        assert lu_rsp.done = '1'
            report "Test 2 FAILED: lu_done not asserted"
            severity failure;

        assert lu_rsp.hit = '0'
            report "Test 2 FAILED: lu_hit asserted on non-existent key (expected miss)"
            severity failure;

        report "Test 2 PASSED: lookup miss on non-existent key";

        ---------------------------------------------------------------
        -- Test 3: Update (overwrite) key=0x100 with value=0xBB
        ---------------------------------------------------------------
        report "Test 3: Update (overwrite)";

        wait until rising_edge(clk);

        -- Overwrite key=0x100 with new value
        upd_req.valid <= '1';
        upd_req.key   <= x"00000100";
        upd_req.value <= x"000000BB";
        wait until rising_edge(clk);
        upd_req.valid <= '0';

        wait until rising_edge(clk);

        assert upd_rsp.done = '1'
            report "Test 3 FAILED: upd_done not asserted after overwrite"
            severity failure;

        assert upd_ok = '1'
            report "Test 3 FAILED: upd_ok not asserted after overwrite"
            severity failure;

        -- Lookup key=0x100, verify new value
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= x"00000100";
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        wait until rising_edge(clk);

        assert lu_rsp.done = '1'
            report "Test 3 FAILED: lu_done not asserted"
            severity failure;

        assert lu_rsp.hit = '1'
            report "Test 3 FAILED: lu_hit not asserted (expected hit after overwrite)"
            severity failure;

        assert lu_rsp.value = x"000000BB"
            report "Test 3 FAILED: lu_value mismatch after overwrite, expected 0x000000BB got 0x" &
                   to_hstring(lu_rsp.value)
            severity failure;

        report "Test 3 PASSED: update overwrites value correctly";

        ---------------------------------------------------------------
        -- Test 4: Delete key=0x100, then lookup verify miss
        ---------------------------------------------------------------
        report "Test 4: Delete";

        wait until rising_edge(clk);

        -- Delete key=0x100
        del_req.valid <= '1';
        del_req.key   <= x"00000100";
        wait until rising_edge(clk);
        del_req.valid <= '0';

        wait until rising_edge(clk);

        assert del_rsp.done = '1'
            report "Test 4 FAILED: del_done not asserted"
            severity failure;

        -- Lookup key=0x100: should miss
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= x"00000100";
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        wait until rising_edge(clk);

        assert lu_rsp.done = '1'
            report "Test 4 FAILED: lu_done not asserted after delete"
            severity failure;

        assert lu_rsp.hit = '0'
            report "Test 4 FAILED: lu_hit still asserted after delete (expected miss)"
            severity failure;

        report "Test 4 PASSED: delete removes entry";

        ---------------------------------------------------------------
        -- Test 5: Clear - insert 2 entries, clear, verify both miss
        ---------------------------------------------------------------
        report "Test 5: Clear";

        -- Insert first entry: key=0x300, value=0xCC
        wait until rising_edge(clk);

        upd_req.valid <= '1';
        upd_req.key   <= x"00000300";
        upd_req.value <= x"000000CC";
        wait until rising_edge(clk);
        upd_req.valid <= '0';

        wait until rising_edge(clk);

        assert upd_rsp.done = '1'
            report "Test 5 FAILED: upd_done not asserted for entry 1"
            severity failure;

        -- Insert second entry: key=0x400, value=0xDD
        wait until rising_edge(clk);

        upd_req.valid <= '1';
        upd_req.key   <= x"00000400";
        upd_req.value <= x"000000DD";
        wait until rising_edge(clk);
        upd_req.valid <= '0';

        wait until rising_edge(clk);

        assert upd_rsp.done = '1'
            report "Test 5 FAILED: upd_done not asserted for entry 2"
            severity failure;

        -- Verify both entries are present before clear
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= x"00000300";
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        wait until rising_edge(clk);

        assert lu_rsp.done = '1' and lu_rsp.hit = '1'
            report "Test 5 FAILED: entry 1 not found before clear"
            severity failure;

        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= x"00000400";
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        wait until rising_edge(clk);

        assert lu_rsp.done = '1' and lu_rsp.hit = '1'
            report "Test 5 FAILED: entry 2 not found before clear"
            severity failure;

        -- Clear all entries
        wait until rising_edge(clk);

        clear_sig <= '1';
        wait until rising_edge(clk);
        clear_sig <= '0';

        wait until rising_edge(clk);

        -- Lookup both entries: both should miss
        lu_req.valid <= '1';
        lu_req.key   <= x"00000300";
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        wait until rising_edge(clk);

        assert lu_rsp.done = '1'
            report "Test 5 FAILED: lu_done not asserted after clear (entry 1)"
            severity failure;

        assert lu_rsp.hit = '0'
            report "Test 5 FAILED: entry 1 still present after clear"
            severity failure;

        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= x"00000400";
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        wait until rising_edge(clk);

        assert lu_rsp.done = '1'
            report "Test 5 FAILED: lu_done not asserted after clear (entry 2)"
            severity failure;

        assert lu_rsp.hit = '0'
            report "Test 5 FAILED: entry 2 still present after clear"
            severity failure;

        report "Test 5 PASSED: clear invalidates all entries";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_ep_isa_map";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
