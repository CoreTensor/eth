-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_stats.vhd
-- Standard: VHDL-2008
-- Ethernet MIB statistics counters
-- Counts frames, bytes, errors, and drops for RX and TX paths.
-- Read interface returns the selected counter value on the next cycle.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_stats is
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        -- Event inputs (active-high pulses)
        rx_frame     : in  std_logic;     -- received frame
        rx_bytes     : in  std_logic_vector(15 downto 0);  -- byte count of received frame
        rx_error     : in  std_logic;     -- receive error
        rx_drop      : in  std_logic;     -- frame dropped
        tx_frame     : in  std_logic;     -- transmitted frame
        tx_bytes     : in  std_logic_vector(15 downto 0);  -- byte count of transmitted frame
        tx_error     : in  std_logic;     -- transmit error
        -- Read interface
        stat_addr    : in  std_logic_vector(5 downto 0);   -- counter index
        stat_rd_en   : in  std_logic;
        stat_rd_data : out std_logic_vector(31 downto 0);
        stat_rd_valid: out std_logic
    );
end entity eth_stats;

architecture rtl of eth_stats is

    -- Counter registers
    signal rx_frame_count  : unsigned(31 downto 0);
    signal rx_byte_count   : unsigned(63 downto 0);
    signal rx_error_count  : unsigned(31 downto 0);
    signal rx_drop_count   : unsigned(31 downto 0);

    signal tx_frame_count  : unsigned(31 downto 0);
    signal tx_byte_count   : unsigned(63 downto 0);
    signal tx_error_count  : unsigned(31 downto 0);

    -- Read pipeline
    signal rd_data_r       : std_logic_vector(31 downto 0);
    signal rd_valid_r      : std_logic;

begin

    stat_rd_data  <= rd_data_r;
    stat_rd_valid <= rd_valid_r;

    -- Counter update process
    p_count : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                rx_frame_count <= (others => '0');
                rx_byte_count  <= (others => '0');
                rx_error_count <= (others => '0');
                rx_drop_count  <= (others => '0');
                tx_frame_count <= (others => '0');
                tx_byte_count  <= (others => '0');
                tx_error_count <= (others => '0');
            else
                if rx_frame = '1' then
                    rx_frame_count <= rx_frame_count + 1;
                    rx_byte_count  <= rx_byte_count + unsigned(rx_bytes);
                end if;

                if rx_error = '1' then
                    rx_error_count <= rx_error_count + 1;
                end if;

                if rx_drop = '1' then
                    rx_drop_count <= rx_drop_count + 1;
                end if;

                if tx_frame = '1' then
                    tx_frame_count <= tx_frame_count + 1;
                    tx_byte_count  <= tx_byte_count + unsigned(tx_bytes);
                end if;

                if tx_error = '1' then
                    tx_error_count <= tx_error_count + 1;
                end if;
            end if;
        end if;
    end process p_count;

    -- Read mux process: registered output with one-cycle latency
    p_read : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                rd_data_r  <= (others => '0');
                rd_valid_r <= '0';
            else
                rd_valid_r <= '0';

                if stat_rd_en = '1' then
                    rd_valid_r <= '1';

                    case to_integer(unsigned(stat_addr)) is
                        when 0 =>
                            rd_data_r <= std_logic_vector(rx_frame_count);
                        when 1 =>
                            rd_data_r <= std_logic_vector(rx_byte_count(31 downto 0));
                        when 2 =>
                            rd_data_r <= std_logic_vector(rx_byte_count(63 downto 32));
                        when 3 =>
                            rd_data_r <= std_logic_vector(rx_error_count);
                        when 4 =>
                            rd_data_r <= std_logic_vector(rx_drop_count);
                        when 5 =>
                            rd_data_r <= std_logic_vector(tx_frame_count);
                        when 6 =>
                            rd_data_r <= std_logic_vector(tx_byte_count(31 downto 0));
                        when 7 =>
                            rd_data_r <= std_logic_vector(tx_byte_count(63 downto 32));
                        when 8 =>
                            rd_data_r <= std_logic_vector(tx_error_count);
                        when others =>
                            rd_data_r <= (others => '0');
                    end case;
                end if;
            end if;
        end if;
    end process p_read;

end architecture rtl;
