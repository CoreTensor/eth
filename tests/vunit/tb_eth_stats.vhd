-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_stats.vhd
-- Standard: VHDL-2008
-- Testbench for eth_stats Ethernet MIB statistics counters

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

entity tb_eth_stats is
end entity tb_eth_stats;

architecture sim of tb_eth_stats is

    constant CLK_PERIOD : time := 10 ns;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';

    -- Event inputs
    signal rx_frame     : std_logic := '0';
    signal rx_bytes     : std_logic_vector(15 downto 0) := (others => '0');
    signal rx_error     : std_logic := '0';
    signal rx_drop      : std_logic := '0';
    signal tx_frame     : std_logic := '0';
    signal tx_bytes     : std_logic_vector(15 downto 0) := (others => '0');
    signal tx_error     : std_logic := '0';

    -- Read interface
    signal stat_addr    : std_logic_vector(5 downto 0) := (others => '0');
    signal stat_rd_en   : std_logic := '0';
    signal stat_rd_data : std_logic_vector(31 downto 0);
    signal stat_rd_valid: std_logic;

    signal done : boolean := false;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT instantiation
    u_dut : entity work.eth_stats
        port map (
            clk          => clk,
            rst          => rst,
            rx_frame     => rx_frame,
            rx_bytes     => rx_bytes,
            rx_error     => rx_error,
            rx_drop      => rx_drop,
            tx_frame     => tx_frame,
            tx_bytes     => tx_bytes,
            tx_error     => tx_error,
            stat_addr    => stat_addr,
            stat_rd_en   => stat_rd_en,
            stat_rd_data => stat_rd_data,
            stat_rd_valid=> stat_rd_valid
        );

    -- Helper procedure: read a stat counter and wait for result
    p_stim : process

        -- Issue a read and capture the result
        procedure read_stat(
            addr     : in  natural;
            expected : in  std_logic_vector(31 downto 0);
            msg      : in  string
        ) is
        begin
            stat_addr  <= std_logic_vector(to_unsigned(addr, 6));
            stat_rd_en <= '1';
            wait until rising_edge(clk);
            stat_rd_en <= '0';
            -- Wait for registered output
            wait until rising_edge(clk);
            assert stat_rd_valid = '1'
                report msg & ": rd_valid not asserted"
                severity failure;
            assert stat_rd_data = expected
                report msg & ": expected 0x" & to_hstring(expected) &
                       ", got 0x" & to_hstring(stat_rd_data)
                severity failure;
        end procedure;

    begin
        ---------------------------------------------------------------
        -- Reset
        ---------------------------------------------------------------
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: Initial zero - read all counters, verify 0
        ---------------------------------------------------------------
        report "Test 1: Initial zero";

        read_stat(0, x"00000000", "T1 rx_frame_count");
        read_stat(1, x"00000000", "T1 rx_byte_count_lo");
        read_stat(2, x"00000000", "T1 rx_byte_count_hi");
        read_stat(3, x"00000000", "T1 rx_error_count");
        read_stat(4, x"00000000", "T1 rx_drop_count");
        read_stat(5, x"00000000", "T1 tx_frame_count");
        read_stat(6, x"00000000", "T1 tx_byte_count_lo");
        read_stat(7, x"00000000", "T1 tx_byte_count_hi");
        read_stat(8, x"00000000", "T1 tx_error_count");

        report "Test 1 PASSED";

        ---------------------------------------------------------------
        -- Test 2: RX counting
        -- Pulse rx_frame 3 times with rx_bytes = 64, 128, 256
        -- Expected: rx_frame_count=3, rx_byte_count_lo=448
        ---------------------------------------------------------------
        report "Test 2: RX counting";

        -- Frame 1: 64 bytes
        rx_frame <= '1';
        rx_bytes <= std_logic_vector(to_unsigned(64, 16));
        wait until rising_edge(clk);
        rx_frame <= '0';
        rx_bytes <= (others => '0');
        wait until rising_edge(clk);

        -- Frame 2: 128 bytes
        rx_frame <= '1';
        rx_bytes <= std_logic_vector(to_unsigned(128, 16));
        wait until rising_edge(clk);
        rx_frame <= '0';
        rx_bytes <= (others => '0');
        wait until rising_edge(clk);

        -- Frame 3: 256 bytes
        rx_frame <= '1';
        rx_bytes <= std_logic_vector(to_unsigned(256, 16));
        wait until rising_edge(clk);
        rx_frame <= '0';
        rx_bytes <= (others => '0');
        wait until rising_edge(clk);

        -- Read and verify
        read_stat(0, x"00000003", "T2 rx_frame_count");
        read_stat(1, x"000001C0", "T2 rx_byte_count_lo");  -- 64+128+256 = 448 = 0x1C0

        report "Test 2 PASSED";

        ---------------------------------------------------------------
        -- Test 3: TX counting
        -- Pulse tx_frame 2 times with tx_bytes = 100
        -- Expected: tx_frame_count=2, tx_byte_count_lo=200
        ---------------------------------------------------------------
        report "Test 3: TX counting";

        -- Frame 1: 100 bytes
        tx_frame <= '1';
        tx_bytes <= std_logic_vector(to_unsigned(100, 16));
        wait until rising_edge(clk);
        tx_frame <= '0';
        tx_bytes <= (others => '0');
        wait until rising_edge(clk);

        -- Frame 2: 100 bytes
        tx_frame <= '1';
        tx_bytes <= std_logic_vector(to_unsigned(100, 16));
        wait until rising_edge(clk);
        tx_frame <= '0';
        tx_bytes <= (others => '0');
        wait until rising_edge(clk);

        -- Read and verify
        read_stat(5, x"00000002", "T3 tx_frame_count");
        read_stat(6, x"000000C8", "T3 tx_byte_count_lo");  -- 200 = 0xC8

        report "Test 3 PASSED";

        ---------------------------------------------------------------
        -- Test 4: Error counting
        -- Pulse rx_error 5 times, rx_drop 2 times
        ---------------------------------------------------------------
        report "Test 4: Error counting";

        -- 5 rx_error pulses
        for i in 1 to 5 loop
            rx_error <= '1';
            wait until rising_edge(clk);
            rx_error <= '0';
            wait until rising_edge(clk);
        end loop;

        -- 2 rx_drop pulses
        for i in 1 to 2 loop
            rx_drop <= '1';
            wait until rising_edge(clk);
            rx_drop <= '0';
            wait until rising_edge(clk);
        end loop;

        -- Read and verify
        read_stat(3, x"00000005", "T4 rx_error_count");
        read_stat(4, x"00000002", "T4 rx_drop_count");

        report "Test 4 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_stats";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
