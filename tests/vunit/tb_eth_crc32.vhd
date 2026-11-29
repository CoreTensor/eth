-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_crc32.vhd
-- Standard: VHDL-2008
-- Testbench for eth_crc32 CRC-32 IEEE 802.3 calculator

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

entity tb_eth_crc32 is
end entity tb_eth_crc32;

architecture sim of tb_eth_crc32 is

    constant CLK_PERIOD : time := 10 ns;

    signal clk        : std_logic := '0';
    signal rst        : std_logic := '1';
    signal data_in    : std_logic_vector(7 downto 0) := (others => '0');
    signal data_valid : std_logic := '0';
    signal crc_init   : std_logic := '0';
    signal crc_out    : std_logic_vector(31 downto 0);
    signal crc_match  : std_logic;

    signal done : boolean := false;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT instantiation
    u_dut : entity work.eth_crc32
        port map (
            clk        => clk,
            rst        => rst,
            data_in    => data_in,
            data_valid => data_valid,
            crc_init   => crc_init,
            crc_out    => crc_out,
            crc_match  => crc_match
        );

    -- Stimulus process
    p_stim : process
        variable crc_captured : std_logic_vector(31 downto 0);
    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: Known vector
        -- CRC32 of bytes [0xDE, 0xAD, 0xBE, 0xEF] = 0x7C9CA35A
        ---------------------------------------------------------------
        report "Test 1: Known vector [DE AD BE EF]";

        -- Assert crc_init for one cycle
        crc_init <= '1';
        wait until rising_edge(clk);
        crc_init <= '0';

        -- Feed 4 bytes, one per clock cycle
        data_in    <= x"DE";
        data_valid <= '1';
        wait until rising_edge(clk);

        data_in    <= x"AD";
        wait until rising_edge(clk);

        data_in    <= x"BE";
        wait until rising_edge(clk);

        data_in    <= x"EF";
        wait until rising_edge(clk);

        data_valid <= '0';
        data_in    <= (others => '0');

        -- CRC register now has the result from the last byte (EF)
        -- crc_out = NOT crc_reg, available combinationally
        -- Wait one more cycle so the last byte's CRC is registered
        wait until rising_edge(clk);

        crc_captured := crc_out;
        assert crc_captured = x"7C9CA35A"
            report "Test 1 FAILED: expected 0x7C9CA35A, got 0x" &
                   to_hstring(crc_captured)
            severity failure;
        report "Test 1 PASSED";

        ---------------------------------------------------------------
        -- Test 2: Self-check (residual verification)
        -- Feed [DE AD BE EF], capture CRC, append CRC bytes LE,
        -- re-compute over all 8 bytes. Residual must be 0x2144DF1C.
        ---------------------------------------------------------------
        report "Test 2: Self-check residual";

        -- Init CRC
        crc_init <= '1';
        wait until rising_edge(clk);
        crc_init <= '0';

        -- Feed original data
        data_in    <= x"DE";
        data_valid <= '1';
        wait until rising_edge(clk);
        data_in    <= x"AD";
        wait until rising_edge(clk);
        data_in    <= x"BE";
        wait until rising_edge(clk);
        data_in    <= x"EF";
        wait until rising_edge(clk);
        data_valid <= '0';
        data_in    <= (others => '0');

        -- Wait for last byte to be processed
        wait until rising_edge(clk);

        -- Capture CRC (complemented output)
        crc_captured := crc_out;

        -- Now init and re-feed data + appended CRC in little-endian order
        crc_init <= '1';
        wait until rising_edge(clk);
        crc_init <= '0';

        -- Feed original data
        data_in    <= x"DE";
        data_valid <= '1';
        wait until rising_edge(clk);
        data_in    <= x"AD";
        wait until rising_edge(clk);
        data_in    <= x"BE";
        wait until rising_edge(clk);
        data_in    <= x"EF";
        wait until rising_edge(clk);

        -- Append CRC bytes: LSB first (little-endian)
        data_in <= crc_captured(7 downto 0);
        wait until rising_edge(clk);
        data_in <= crc_captured(15 downto 8);
        wait until rising_edge(clk);
        data_in <= crc_captured(23 downto 16);
        wait until rising_edge(clk);
        data_in <= crc_captured(31 downto 24);
        wait until rising_edge(clk);

        data_valid <= '0';
        data_in    <= (others => '0');

        -- Wait for last CRC byte to be processed
        wait until rising_edge(clk);

        assert crc_match = '1'
            report "Test 2 FAILED: crc_match not asserted (residual = 0x" &
                   to_hstring(crc_out) & ")"
            severity failure;
        report "Test 2 PASSED";

        ---------------------------------------------------------------
        -- Test 3: Single byte CRC
        -- CRC32 of [0x00] = 0xD202EF8D
        ---------------------------------------------------------------
        report "Test 3: Single byte [00]";

        crc_init <= '1';
        wait until rising_edge(clk);
        crc_init <= '0';

        data_in    <= x"00";
        data_valid <= '1';
        wait until rising_edge(clk);
        data_valid <= '0';
        data_in    <= (others => '0');

        -- Wait for byte to be processed
        wait until rising_edge(clk);

        crc_captured := crc_out;
        assert crc_captured = x"D202EF8D"
            report "Test 3 FAILED: expected 0xD202EF8D, got 0x" &
                   to_hstring(crc_captured)
            severity failure;
        report "Test 3 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_crc32";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
