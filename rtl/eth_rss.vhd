-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_rss.vhd
-- Standard: VHDL-2008
-- Toeplitz hash for Receive Side Scaling (RSS)
-- Computes hash over IPv4 4-tuple for multi-queue distribution
-- 3-stage pipelined computation, result valid 3 cycles after input

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.safe_numeric_pkg.all;

entity eth_rss is
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        -- Configuration
        rss_key      : in  std_logic_vector(319 downto 0);   -- 40-byte Toeplitz key
        rss_indir    : in  std_logic_vector(255 downto 0);   -- 32 x 8-bit indirection table
        -- Input
        hash_valid   : in  std_logic;
        src_ip       : in  std_logic_vector(31 downto 0);
        dst_ip       : in  std_logic_vector(31 downto 0);
        src_port     : in  std_logic_vector(15 downto 0);
        dst_port     : in  std_logic_vector(15 downto 0);
        -- Output
        result_valid : out std_logic;
        hash_out     : out std_logic_vector(31 downto 0);
        queue_id     : out std_logic_vector(2 downto 0)
    );
end entity eth_rss;

architecture rtl of eth_rss is

    -- Concatenated input: src_ip(31..0) & dst_ip(31..0) & src_port(15..0) & dst_port(15..0)
    -- Total 96 bits, numbered 0..95 from MSB to LSB

    -- Indirection table lookup: extract 8-bit entry from packed vector
    -- rss_indir is packed as 32 entries x 8 bits
    -- Entry 0 is in rss_indir(255 downto 248), entry 31 is in rss_indir(7 downto 0)
    function indir_lookup(
        indir : std_logic_vector(255 downto 0);
        index : std_logic_vector(4 downto 0)
    ) return std_logic_vector is
        variable idx  : natural;
        variable base : natural;
    begin
        idx := safe_to_nat(unsigned(index));
        base := (31 - idx) * 8;
        return indir(base + 7 downto base);
    end function;

    -- Pipeline state: "11" = idle, 0/1/2 = active stages
    signal pipe_stage    : unsigned(1 downto 0) := "11";
    signal partial_hash  : std_logic_vector(31 downto 0) := (others => '0');
    signal latched_input : std_logic_vector(95 downto 0) := (others => '0');
    signal latched_key   : std_logic_vector(319 downto 0) := (others => '0');

    -- Final output registers
    signal hash_computed : std_logic_vector(31 downto 0);
    signal indir_entry   : std_logic_vector(7 downto 0);
    signal valid_out     : std_logic;

begin

    process(clk)
        variable stage_hash : std_logic_vector(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                hash_computed <= (others => '0');
                indir_entry   <= (others => '0');
                valid_out     <= '0';
                pipe_stage    <= "11";
                partial_hash  <= (others => '0');
                latched_input <= (others => '0');
                latched_key   <= (others => '0');
            else
                valid_out <= '0';

                if pipe_stage = "11" then
                    -- Idle: accept new request
                    if hash_valid = '1' then
                        latched_input <= src_ip & dst_ip & src_port & dst_port;
                        latched_key   <= rss_key;
                        partial_hash  <= (others => '0');
                        pipe_stage    <= "00";
                    end if;

                elsif pipe_stage = "00" then
                    -- Stage 0: process bits 95..64 (32 iterations)
                    -- Key offsets: 319-i for i=0..31 → key(319..288) down to key(288..257)
                    stage_hash := partial_hash;
                    for i in 0 to 31 loop
                        if latched_input(95 - i) = '1' then
                            stage_hash := stage_hash xor
                                latched_key(319 - i downto 288 - i);
                        end if;
                    end loop;
                    partial_hash <= stage_hash;
                    pipe_stage   <= "01";

                elsif pipe_stage = "01" then
                    -- Stage 1: process bits 63..32 (32 iterations)
                    -- Key offsets: 319-i for i=32..63 → key(287..256) down to key(256..225)
                    stage_hash := partial_hash;
                    for i in 32 to 63 loop
                        if latched_input(95 - i) = '1' then
                            stage_hash := stage_hash xor
                                latched_key(319 - i downto 288 - i);
                        end if;
                    end loop;
                    partial_hash <= stage_hash;
                    pipe_stage   <= "10";

                elsif pipe_stage = "10" then
                    -- Stage 2: process bits 31..0 (32 iterations)
                    -- Key offsets: 319-i for i=64..95 → key(255..224) down to key(224..193)
                    stage_hash := partial_hash;
                    for i in 64 to 95 loop
                        if latched_input(95 - i) = '1' then
                            stage_hash := stage_hash xor
                                latched_key(319 - i downto 288 - i);
                        end if;
                    end loop;

                    hash_computed <= stage_hash;
                    indir_entry   <= indir_lookup(rss_indir, stage_hash(4 downto 0));
                    valid_out     <= '1';
                    pipe_stage    <= "11";
                end if;

            end if; -- not rst
        end if; -- rising_edge
    end process;

    -- Output assignments
    result_valid <= valid_out;
    hash_out     <= hash_computed;
    queue_id     <= indir_entry(2 downto 0);

end architecture rtl;
