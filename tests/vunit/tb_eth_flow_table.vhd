-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_flow_table.vhd
-- Standard: VHDL-2008
-- Testbench for eth_flow_table: hash-based exact-match flow table

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_flow_table is
end entity tb_eth_flow_table;

architecture sim of tb_eth_flow_table is

    constant CLK_PERIOD : time := 10 ns;

    signal clk       : std_logic := '0';
    signal rst       : std_logic := '1';

    -- Lookup interface (record)
    signal lu_req    : flow_lu_req_t := FLOW_LU_REQ_INIT;
    signal lu_rsp    : flow_lu_rsp_t;

    -- Insert interface (record)
    signal ins_req   : flow_ins_req_t := FLOW_INS_REQ_INIT;
    signal ins_rsp   : flow_ins_rsp_t;

    -- Delete interface (record)
    signal del_req   : flow_del_req_t := FLOW_DEL_REQ_INIT;
    signal del_rsp   : flow_del_rsp_t;

    -- Flush
    signal flush_sig  : std_logic := '0';

    -- Second lookup port (tied off)
    signal lu2_req   : flow_lu_req_t := FLOW_LU_REQ_INIT;
    signal lu2_rsp   : flow_lu_rsp_t;

    signal done : boolean := false;

    -- Test keys: 96-bit flow keys (src_ip[31:0] & dst_ip[31:0] & src_port[15:0] & dst_port[15:0])
    -- Flow 1: 192.168.1.100 -> 10.0.0.1 : 12345 -> 80
    constant KEY_FLOW1 : std_logic_vector(95 downto 0) :=
        x"C0A80164" & x"0A000001" & x"3039" & x"0050";

    -- Flow 2: 10.1.2.3 -> 172.16.0.5 : 443 -> 54321
    constant KEY_FLOW2 : std_logic_vector(95 downto 0) :=
        x"0A010203" & x"AC100005" & x"01BB" & x"D431";

    -- Flow 3: 8.8.8.8 -> 192.168.0.1 : 53 -> 60000
    constant KEY_FLOW3 : std_logic_vector(95 downto 0) :=
        x"08080808" & x"C0A80001" & x"0035" & x"EA60";

    -- A key that will never be inserted (for miss tests)
    constant KEY_MISS  : std_logic_vector(95 downto 0) :=
        x"DEADBEEF" & x"CAFEBABE" & x"1234" & x"5678";

    -- Action constants widened to 8 bits for the port
    constant ACTION_PASS : std_logic_vector(7 downto 0) := x"0" & ACT_PASS;
    constant ACTION_DROP : std_logic_vector(7 downto 0) := x"0" & ACT_DROP;
    constant ACTION_MARK : std_logic_vector(7 downto 0) := x"0" & ACT_MARK;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT instantiation
    u_dut : entity work.eth_flow_table
        generic map (
            G_NUM_ENTRIES => 256,
            G_NUM_WAYS    => 4
        )
        port map (
            clk       => clk,
            rst       => rst,
            lu_req    => lu_req,
            lu_rsp    => lu_rsp,
            ins_req   => ins_req,
            ins_rsp   => ins_rsp,
            del_req   => del_req,
            del_rsp   => del_rsp,
            flush     => flush_sig,
            lu2_req   => lu2_req,
            lu2_rsp   => lu2_rsp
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
        -- Test 1: Insert + lookup hit
        -- Insert flow 1 with ACT_PASS and param=0x00000001
        -- Then lookup same key, verify hit and matching action/param
        ---------------------------------------------------------------
        report "Test 1: Insert + lookup hit";

        -- Insert flow 1
        ins_req.valid  <= '1';
        ins_req.key    <= KEY_FLOW1;
        ins_req.action <= ACTION_PASS;
        ins_req.param  <= x"00000001";
        wait until rising_edge(clk);
        ins_req.valid  <= '0';

        -- Poll for insert done
        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when ins_rsp.done = '1';
        end loop;

        assert ins_rsp.done = '1'
            report "Test 1 FAILED: ins_done not asserted after insert (timeout)"
            severity failure;

        assert ins_rsp.ok = '1'
            report "Test 1 FAILED: ins_ok not asserted (table should have space)"
            severity failure;

        -- Now lookup flow 1
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= KEY_FLOW1;
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        -- Poll for lookup done
        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when lu_rsp.done = '1';
        end loop;

        assert lu_rsp.done = '1'
            report "Test 1 FAILED: lu_done not asserted (timeout)"
            severity failure;

        assert lu_rsp.hit = '1'
            report "Test 1 FAILED: lu_hit not asserted (expected hit)"
            severity failure;

        assert lu_rsp.action = ACTION_PASS
            report "Test 1 FAILED: lu_action mismatch, expected 0x" &
                   to_hstring(ACTION_PASS) & " got 0x" & to_hstring(lu_rsp.action)
            severity failure;

        assert lu_rsp.param = x"00000001"
            report "Test 1 FAILED: lu_param mismatch, expected 0x00000001 got 0x" &
                   to_hstring(lu_rsp.param)
            severity failure;

        report "Test 1 PASSED: insert + lookup hit with correct action/param";

        ---------------------------------------------------------------
        -- Test 2: Lookup miss
        -- Lookup a key that was never inserted
        ---------------------------------------------------------------
        report "Test 2: Lookup miss";

        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= KEY_MISS;
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when lu_rsp.done = '1';
        end loop;

        assert lu_rsp.done = '1'
            report "Test 2 FAILED: lu_done not asserted (timeout)"
            severity failure;

        assert lu_rsp.hit = '0'
            report "Test 2 FAILED: lu_hit asserted on non-existent key (expected miss)"
            severity failure;

        report "Test 2 PASSED: lookup miss on non-existent key";

        ---------------------------------------------------------------
        -- Test 3: Delete
        -- Insert flow 2, verify hit, delete it, verify miss
        ---------------------------------------------------------------
        report "Test 3: Delete";

        -- Insert flow 2
        wait until rising_edge(clk);

        ins_req.valid  <= '1';
        ins_req.key    <= KEY_FLOW2;
        ins_req.action <= ACTION_DROP;
        ins_req.param  <= x"00000002";
        wait until rising_edge(clk);
        ins_req.valid  <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when ins_rsp.done = '1';
        end loop;

        assert ins_rsp.done = '1'
            report "Test 3 FAILED: ins_done not asserted for flow 2 (timeout)"
            severity failure;

        -- Verify flow 2 is present
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= KEY_FLOW2;
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when lu_rsp.done = '1';
        end loop;

        assert lu_rsp.done = '1' and lu_rsp.hit = '1'
            report "Test 3 FAILED: flow 2 not found after insert"
            severity failure;

        assert lu_rsp.action = ACTION_DROP
            report "Test 3 FAILED: flow 2 action mismatch"
            severity failure;

        -- Delete flow 2
        wait until rising_edge(clk);

        del_req.valid <= '1';
        del_req.key   <= KEY_FLOW2;
        wait until rising_edge(clk);
        del_req.valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when del_rsp.done = '1';
        end loop;

        assert del_rsp.done = '1'
            report "Test 3 FAILED: del_done not asserted (timeout)"
            severity failure;

        -- Lookup flow 2 again: should miss
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= KEY_FLOW2;
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when lu_rsp.done = '1';
        end loop;

        assert lu_rsp.done = '1'
            report "Test 3 FAILED: lu_done not asserted after delete (timeout)"
            severity failure;

        assert lu_rsp.hit = '0'
            report "Test 3 FAILED: lu_hit still asserted after delete (expected miss)"
            severity failure;

        -- Verify flow 1 still exists (was not affected by deletion of flow 2)
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= KEY_FLOW1;
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when lu_rsp.done = '1';
        end loop;

        assert lu_rsp.done = '1' and lu_rsp.hit = '1'
            report "Test 3 FAILED: flow 1 disappeared after deleting flow 2"
            severity failure;

        report "Test 3 PASSED: delete removes entry, other entries unaffected";

        ---------------------------------------------------------------
        -- Test 4: Flush
        -- Insert several flows, flush, verify all lookups miss
        ---------------------------------------------------------------
        report "Test 4: Flush";

        -- Insert flow 2 again
        wait until rising_edge(clk);

        ins_req.valid  <= '1';
        ins_req.key    <= KEY_FLOW2;
        ins_req.action <= ACTION_DROP;
        ins_req.param  <= x"AAAAAAAA";
        wait until rising_edge(clk);
        ins_req.valid  <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when ins_rsp.done = '1';
        end loop;

        -- Insert flow 3
        wait until rising_edge(clk);

        ins_req.valid  <= '1';
        ins_req.key    <= KEY_FLOW3;
        ins_req.action <= ACTION_MARK;
        ins_req.param  <= x"BBBBBBBB";
        wait until rising_edge(clk);
        ins_req.valid  <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when ins_rsp.done = '1';
        end loop;

        -- Verify all three flows are present before flush
        -- Check flow 1
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= KEY_FLOW1;
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when lu_rsp.done = '1';
        end loop;

        assert lu_rsp.done = '1' and lu_rsp.hit = '1'
            report "Test 4 FAILED: flow 1 not found before flush"
            severity failure;

        -- Check flow 2
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= KEY_FLOW2;
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when lu_rsp.done = '1';
        end loop;

        assert lu_rsp.done = '1' and lu_rsp.hit = '1'
            report "Test 4 FAILED: flow 2 not found before flush"
            severity failure;

        -- Check flow 3
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= KEY_FLOW3;
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when lu_rsp.done = '1';
        end loop;

        assert lu_rsp.done = '1' and lu_rsp.hit = '1'
            report "Test 4 FAILED: flow 3 not found before flush"
            severity failure;

        -- Flush the table
        wait until rising_edge(clk);

        flush_sig <= '1';
        wait until rising_edge(clk);
        flush_sig <= '0';

        wait until rising_edge(clk);

        -- Lookup all three flows: all should miss
        -- Flow 1
        lu_req.valid <= '1';
        lu_req.key   <= KEY_FLOW1;
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when lu_rsp.done = '1';
        end loop;

        assert lu_rsp.done = '1'
            report "Test 4 FAILED: lu_done not asserted after flush (flow 1, timeout)"
            severity failure;

        assert lu_rsp.hit = '0'
            report "Test 4 FAILED: flow 1 still present after flush"
            severity failure;

        -- Flow 2
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= KEY_FLOW2;
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when lu_rsp.done = '1';
        end loop;

        assert lu_rsp.done = '1'
            report "Test 4 FAILED: lu_done not asserted after flush (flow 2, timeout)"
            severity failure;

        assert lu_rsp.hit = '0'
            report "Test 4 FAILED: flow 2 still present after flush"
            severity failure;

        -- Flow 3
        wait until rising_edge(clk);

        lu_req.valid <= '1';
        lu_req.key   <= KEY_FLOW3;
        wait until rising_edge(clk);
        lu_req.valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when lu_rsp.done = '1';
        end loop;

        assert lu_rsp.done = '1'
            report "Test 4 FAILED: lu_done not asserted after flush (flow 3, timeout)"
            severity failure;

        assert lu_rsp.hit = '0'
            report "Test 4 FAILED: flow 3 still present after flush"
            severity failure;

        report "Test 4 PASSED: flush invalidates all entries";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_flow_table";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
