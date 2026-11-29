-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_irq_coal.vhd
-- Standard: VHDL-2008
-- Testbench for eth_irq_coal interrupt coalescing module

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

entity tb_eth_irq_coal is
end entity tb_eth_irq_coal;

architecture sim of tb_eth_irq_coal is

    constant CLK_PERIOD : time := 10 ns;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';
    signal pkt_thresh   : std_logic_vector(7 downto 0)  := (others => '0');
    signal timer_thresh : std_logic_vector(15 downto 0) := (others => '0');
    signal enable       : std_logic := '0';
    signal pkt_done     : std_logic := '0';
    signal irq_req      : std_logic;

    signal done : boolean := false;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT instantiation
    u_dut : entity work.eth_irq_coal
        port map (
            clk          => clk,
            rst          => rst,
            pkt_thresh   => pkt_thresh,
            timer_thresh => timer_thresh,
            enable       => enable,
            pkt_done     => pkt_done,
            irq_req      => irq_req
        );

    -- Stimulus process
    p_stim : process
    begin
        -- Reset
        rst    <= '1';
        enable <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst    <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: Packet threshold
        -- Set pkt_thresh=3, send 3 pkt_done pulses, verify irq_req
        ---------------------------------------------------------------
        report "Test 1: Packet threshold trigger";

        enable       <= '1';
        pkt_thresh   <= std_logic_vector(to_unsigned(3, 8));
        timer_thresh <= x"FFFF";  -- high timer so it does not interfere
        wait until rising_edge(clk);

        -- Pulse 1: pkt_done='1' sampled on next edge
        pkt_done <= '1';
        wait until rising_edge(clk);
        -- DUT now sees pkt_done, increments pkt_count to 1
        pkt_done <= '0';
        wait until rising_edge(clk);
        -- One idle cycle; irq_req should reflect previous cycle's output

        assert irq_req = '0'
            report "Test 1 FAILED: irq_req asserted after only 1 packet"
            severity failure;

        -- Pulse 2
        pkt_done <= '1';
        wait until rising_edge(clk);
        -- DUT increments pkt_count to 2
        pkt_done <= '0';
        wait until rising_edge(clk);

        assert irq_req = '0'
            report "Test 1 FAILED: irq_req asserted after only 2 packets"
            severity failure;

        -- Pulse 3: should trigger threshold (pkt_count goes 2->3 >= 3)
        pkt_done <= '1';
        wait until rising_edge(clk);
        -- DUT fires irq_out='1' on this edge (registered)
        pkt_done <= '0';
        -- Wait one cycle so the registered irq_out propagates
        wait until rising_edge(clk);

        assert irq_req = '1'
            report "Test 1 FAILED: irq_req not asserted after 3 packets"
            severity failure;

        -- irq_req should deassert after one more cycle
        wait until rising_edge(clk);

        assert irq_req = '0'
            report "Test 1 FAILED: irq_req did not deassert after trigger"
            severity failure;

        report "Test 1 PASSED";

        ---------------------------------------------------------------
        -- Test 2: Timer threshold
        -- Set pkt_thresh=255 (unreachable), timer_thresh=50
        -- Send 1 pkt_done, wait for timer to expire, verify irq_req
        ---------------------------------------------------------------
        report "Test 2: Timer threshold trigger";

        pkt_thresh   <= std_logic_vector(to_unsigned(255, 8));
        timer_thresh <= std_logic_vector(to_unsigned(50, 16));
        wait until rising_edge(clk);

        -- Send one packet
        pkt_done <= '1';
        wait until rising_edge(clk);
        -- DUT: pkt_count=1, timer_count=0
        pkt_done <= '0';

        -- Timer increments each cycle when pkt_count > 0.
        -- After the pkt_done edge: timer=0.
        -- Edge 1: timer 0->1, check (0+1)>=50? No
        -- Edge 2: timer 1->2, check (1+1)>=50? No
        -- ...
        -- Edge 49: timer 48->49, check (48+1)>=50? No
        -- Edge 50: timer 49->50, check (49+1)>=50? Yes -> irq fires
        -- Edge 51: registered irq_out visible
        for i in 1 to 51 loop
            wait until rising_edge(clk);
        end loop;

        -- irq_req visible now (one cycle after trigger edge)
        assert irq_req = '1'
            report "Test 2 FAILED: irq_req not asserted at timer threshold"
            severity failure;

        wait until rising_edge(clk);

        assert irq_req = '0'
            report "Test 2 FAILED: irq_req did not deassert after timer trigger"
            severity failure;

        report "Test 2 PASSED";

        ---------------------------------------------------------------
        -- Test 3: Disabled -- irq_req must stay '0'
        ---------------------------------------------------------------
        report "Test 3: Disabled mode";

        enable       <= '0';
        pkt_thresh   <= std_logic_vector(to_unsigned(1, 8));
        timer_thresh <= std_logic_vector(to_unsigned(1, 16));
        wait until rising_edge(clk);

        -- Send several pulses
        for i in 0 to 5 loop
            pkt_done <= '1';
            wait until rising_edge(clk);
            pkt_done <= '0';
            wait until rising_edge(clk);
            wait until rising_edge(clk);

            assert irq_req = '0'
                report "Test 3 FAILED: irq_req asserted while disabled (iter " &
                       integer'image(i) & ")"
                severity failure;
        end loop;

        report "Test 3 PASSED";

        ---------------------------------------------------------------
        -- Test 4: Reset behavior
        -- Enable, accumulate packets, then assert rst and verify
        -- counters clear and irq_req stays '0'.
        ---------------------------------------------------------------
        report "Test 4: Reset behavior";

        enable       <= '1';
        pkt_thresh   <= std_logic_vector(to_unsigned(5, 8));
        timer_thresh <= x"FFFF";
        wait until rising_edge(clk);

        -- Send 2 packets (below threshold)
        pkt_done <= '1';
        wait until rising_edge(clk);
        pkt_done <= '0';
        wait until rising_edge(clk);

        pkt_done <= '1';
        wait until rising_edge(clk);
        pkt_done <= '0';
        wait until rising_edge(clk);

        assert irq_req = '0'
            report "Test 4 FAILED: unexpected irq_req before reset"
            severity failure;

        -- Assert reset
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        assert irq_req = '0'
            report "Test 4 FAILED: irq_req asserted after reset"
            severity failure;

        -- Now send exactly 5 packets to confirm counters were truly reset
        -- (if old count of 2 survived, only 3 more would trigger at 5)
        for i in 1 to 4 loop
            pkt_done <= '1';
            wait until rising_edge(clk);
            pkt_done <= '0';
            wait until rising_edge(clk);

            assert irq_req = '0'
                report "Test 4 FAILED: premature irq_req at packet " &
                       integer'image(i) & " (counters not properly reset)"
                severity failure;
        end loop;

        -- 5th packet should trigger
        pkt_done <= '1';
        wait until rising_edge(clk);
        pkt_done <= '0';
        -- Wait one cycle for registered output
        wait until rising_edge(clk);

        assert irq_req = '1'
            report "Test 4 FAILED: irq_req not asserted at threshold after reset"
            severity failure;

        wait until rising_edge(clk);

        report "Test 4 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_irq_coal";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
