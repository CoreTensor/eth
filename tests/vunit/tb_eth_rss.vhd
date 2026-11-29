-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_rss.vhd
-- Standard: VHDL-2008
-- Testbench for eth_rss: Toeplitz hash for Receive Side Scaling

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_rss is
end entity tb_eth_rss;

architecture sim of tb_eth_rss is

    constant CLK_PERIOD : time := 10 ns;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';

    -- Configuration
    signal rss_key      : std_logic_vector(319 downto 0) := (others => '0');
    signal rss_indir    : std_logic_vector(255 downto 0) := (others => '0');

    -- Input
    signal hash_valid   : std_logic := '0';
    signal src_ip       : std_logic_vector(31 downto 0) := (others => '0');
    signal dst_ip       : std_logic_vector(31 downto 0) := (others => '0');
    signal src_port     : std_logic_vector(15 downto 0) := (others => '0');
    signal dst_port     : std_logic_vector(15 downto 0) := (others => '0');

    -- Output
    signal result_valid : std_logic;
    signal hash_out     : std_logic_vector(31 downto 0);
    signal queue_id     : std_logic_vector(2 downto 0);

    signal done : boolean := false;

    -- Microsoft sample RSS key (from NDIS documentation)
    -- 40 bytes = 320 bits
    constant MS_RSS_KEY : std_logic_vector(319 downto 0) :=
        x"6d5a56da255b0ec24167253d43a38fb0" &
        x"d0ca2bcbae7b30b477cb2da38030f20c" &
        x"6a42b73bbeac01fa";

    -- Reference Toeplitz hash function for verification
    -- Mirrors the RTL implementation
    function ref_toeplitz(
        input_data : std_logic_vector(95 downto 0);
        key        : std_logic_vector(319 downto 0)
    ) return std_logic_vector is
        variable hash    : std_logic_vector(31 downto 0);
        variable key_win : std_logic_vector(31 downto 0);
    begin
        hash := (others => '0');
        for i in 0 to 95 loop
            if input_data(95 - i) = '1' then
                key_win := key(319 - i downto 288 - i);
                hash := hash xor key_win;
            end if;
        end loop;
        return hash;
    end function;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT instantiation
    u_dut : entity work.eth_rss
        port map (
            clk          => clk,
            rst          => rst,
            rss_key      => rss_key,
            rss_indir    => rss_indir,
            hash_valid   => hash_valid,
            src_ip       => src_ip,
            dst_ip       => dst_ip,
            src_port     => src_port,
            dst_port     => dst_port,
            result_valid => result_valid,
            hash_out     => hash_out,
            queue_id     => queue_id
        );

    -- Stimulus process
    p_stim : process
        variable input_concat  : std_logic_vector(95 downto 0);
        variable expected_hash : std_logic_vector(31 downto 0);
        variable hash_1        : std_logic_vector(31 downto 0);
        variable hash_2        : std_logic_vector(31 downto 0);
        variable indir_idx     : natural;
        variable expected_qid  : std_logic_vector(2 downto 0);
    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -- Load Microsoft sample RSS key
        rss_key <= MS_RSS_KEY;

        -- Build indirection table: entry i = (i mod 8), packed big-endian
        -- Entry 0 at bits 255..248, entry 1 at bits 247..240, etc.
        for i in 0 to 31 loop
            rss_indir((31 - i) * 8 + 7 downto (31 - i) * 8) <=
                std_logic_vector(to_unsigned(i mod 8, 8));
        end loop;
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: Basic hash - known input, verify deterministic
        -- 4-tuple: 192.168.1.100 -> 10.0.0.1 : 12345 -> 80
        ---------------------------------------------------------------
        report "Test 1: Basic hash - deterministic output";

        src_ip   <= x"C0A80164";   -- 192.168.1.100
        dst_ip   <= x"0A000001";   -- 10.0.0.1
        src_port <= x"3039";       -- 12345
        dst_port <= x"0050";       -- 80

        -- Compute expected hash using reference function
        input_concat := x"C0A80164" & x"0A000001" & x"3039" & x"0050";
        expected_hash := ref_toeplitz(input_concat, MS_RSS_KEY);

        hash_valid <= '1';
        wait until rising_edge(clk);
        hash_valid <= '0';

        -- Poll for result (pipelined, up to 10 cycles)
        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when result_valid = '1';
        end loop;

        assert result_valid = '1'
            report "Test 1 FAILED: result_valid not asserted (timeout)"
            severity failure;

        assert hash_out = expected_hash
            report "Test 1 FAILED: hash mismatch, expected 0x" &
                   to_hstring(expected_hash) & " got 0x" & to_hstring(hash_out)
            severity failure;

        assert hash_out /= x"00000000"
            report "Test 1 FAILED: hash is zero (degenerate)"
            severity failure;

        -- Store for repeatability check
        hash_1 := hash_out;

        -- Wait a cycle, then send same input again
        wait until rising_edge(clk);

        src_ip   <= x"C0A80164";
        dst_ip   <= x"0A000001";
        src_port <= x"3039";
        dst_port <= x"0050";

        hash_valid <= '1';
        wait until rising_edge(clk);
        hash_valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when result_valid = '1';
        end loop;

        assert result_valid = '1'
            report "Test 1 FAILED: result_valid not asserted on repeat (timeout)"
            severity failure;

        assert hash_out = hash_1
            report "Test 1 FAILED: non-deterministic hash, first 0x" &
                   to_hstring(hash_1) & " second 0x" & to_hstring(hash_out)
            severity failure;

        report "Test 1 PASSED: hash = 0x" & to_hstring(hash_1);

        ---------------------------------------------------------------
        -- Test 2: Different inputs produce different hashes
        -- 4-tuple: 10.1.2.3 -> 172.16.0.5 : 443 -> 54321
        ---------------------------------------------------------------
        report "Test 2: Different inputs -> different hashes";

        wait until rising_edge(clk);

        src_ip   <= x"0A010203";   -- 10.1.2.3
        dst_ip   <= x"AC100005";   -- 172.16.0.5
        src_port <= x"01BB";       -- 443
        dst_port <= x"D431";       -- 54321

        hash_valid <= '1';
        wait until rising_edge(clk);
        hash_valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when result_valid = '1';
        end loop;

        assert result_valid = '1'
            report "Test 2 FAILED: result_valid not asserted (timeout)"
            severity failure;

        hash_2 := hash_out;

        -- Verify against reference
        input_concat := x"0A010203" & x"AC100005" & x"01BB" & x"D431";
        expected_hash := ref_toeplitz(input_concat, MS_RSS_KEY);

        assert hash_out = expected_hash
            report "Test 2 FAILED: hash mismatch vs reference, expected 0x" &
                   to_hstring(expected_hash) & " got 0x" & to_hstring(hash_out)
            severity failure;

        assert hash_1 /= hash_2
            report "Test 2 FAILED: two different inputs produced same hash 0x" &
                   to_hstring(hash_1)
            severity failure;

        report "Test 2 PASSED: hash = 0x" & to_hstring(hash_2) &
               " (differs from test 1)";

        ---------------------------------------------------------------
        -- Test 3: Queue selection via indirection table
        -- Verify queue_id matches expected table entry
        ---------------------------------------------------------------
        report "Test 3: Queue selection from indirection table";

        -- From test 1, hash_1 is known. Lower 5 bits index the table.
        indir_idx := to_integer(unsigned(hash_1(4 downto 0)));
        expected_qid := std_logic_vector(to_unsigned(indir_idx mod 8, 3));

        -- Re-send test 1 inputs
        wait until rising_edge(clk);

        src_ip   <= x"C0A80164";
        dst_ip   <= x"0A000001";
        src_port <= x"3039";
        dst_port <= x"0050";

        hash_valid <= '1';
        wait until rising_edge(clk);
        hash_valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when result_valid = '1';
        end loop;

        assert result_valid = '1'
            report "Test 3 FAILED: result_valid not asserted (timeout)"
            severity failure;

        assert queue_id = expected_qid
            report "Test 3 FAILED: queue_id mismatch, expected " &
                   to_hstring(expected_qid) &
                   " got " & to_hstring(queue_id) &
                   " (hash = 0x" & to_hstring(hash_out) &
                   ", index = " & integer'image(indir_idx) & ")"
            severity failure;

        report "Test 3 PASSED: queue_id = " & integer'image(to_integer(unsigned(queue_id))) &
               " (indir index " & integer'image(indir_idx) & ")";

        -- Also verify with a custom indirection table:
        -- Set all entries to queue 5
        for i in 0 to 31 loop
            rss_indir((31 - i) * 8 + 7 downto (31 - i) * 8) <=
                std_logic_vector(to_unsigned(5, 8));
        end loop;
        wait until rising_edge(clk);

        -- Re-send same input
        src_ip   <= x"C0A80164";
        dst_ip   <= x"0A000001";
        src_port <= x"3039";
        dst_port <= x"0050";

        hash_valid <= '1';
        wait until rising_edge(clk);
        hash_valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when result_valid = '1';
        end loop;

        assert result_valid = '1'
            report "Test 3b FAILED: result_valid not asserted (timeout)"
            severity failure;

        assert queue_id = "101"
            report "Test 3b FAILED: expected queue 5, got " &
                   integer'image(to_integer(unsigned(queue_id)))
            severity failure;

        report "Test 3b PASSED: all-5 indirection table -> queue 5";

        ---------------------------------------------------------------
        -- Test 4: Symmetry check
        -- Swapping src/dst should produce a different hash
        -- (Toeplitz is NOT symmetric by default)
        ---------------------------------------------------------------
        report "Test 4: Asymmetry check (swap src/dst)";

        -- Restore original indirection table
        for i in 0 to 31 loop
            rss_indir((31 - i) * 8 + 7 downto (31 - i) * 8) <=
                std_logic_vector(to_unsigned(i mod 8, 8));
        end loop;
        wait until rising_edge(clk);

        -- Send original direction: 192.168.1.100:12345 -> 10.0.0.1:80
        src_ip   <= x"C0A80164";
        dst_ip   <= x"0A000001";
        src_port <= x"3039";
        dst_port <= x"0050";

        hash_valid <= '1';
        wait until rising_edge(clk);
        hash_valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when result_valid = '1';
        end loop;

        assert result_valid = '1'
            report "Test 4 FAILED: result_valid not asserted (timeout)"
            severity failure;

        hash_1 := hash_out;

        -- Send swapped direction: 10.0.0.1:80 -> 192.168.1.100:12345
        wait until rising_edge(clk);

        src_ip   <= x"0A000001";
        dst_ip   <= x"C0A80164";
        src_port <= x"0050";
        dst_port <= x"3039";

        hash_valid <= '1';
        wait until rising_edge(clk);
        hash_valid <= '0';

        for cyc in 0 to 9 loop
            wait until rising_edge(clk);
            exit when result_valid = '1';
        end loop;

        assert result_valid = '1'
            report "Test 4 FAILED: result_valid not asserted for swapped (timeout)"
            severity failure;

        hash_2 := hash_out;

        -- Verify against reference for swapped case
        input_concat := x"0A000001" & x"C0A80164" & x"0050" & x"3039";
        expected_hash := ref_toeplitz(input_concat, MS_RSS_KEY);

        assert hash_2 = expected_hash
            report "Test 4 FAILED: swapped hash mismatch vs reference"
            severity failure;

        assert hash_1 /= hash_2
            report "Test 4 FAILED: swapped src/dst produced same hash 0x" &
                   to_hstring(hash_1) & " - Toeplitz should be asymmetric"
            severity failure;

        report "Test 4 PASSED: forward hash 0x" & to_hstring(hash_1) &
               " /= reverse hash 0x" & to_hstring(hash_2);

        ---------------------------------------------------------------
        -- Test 5: result_valid deasserts when hash_valid is low
        ---------------------------------------------------------------
        report "Test 5: result_valid deasserts after one cycle";

        wait until rising_edge(clk);

        -- No hash_valid asserted, result_valid should be '0'
        assert result_valid = '0'
            report "Test 5 FAILED: result_valid still asserted"
            severity failure;

        report "Test 5 PASSED: result_valid properly deasserted";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_rss";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
