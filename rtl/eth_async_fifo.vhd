-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_async_fifo.vhd
-- Standard: VHDL-2008
-- Async FIFO for Ethernet clock domain crossing
-- Uses gray-coded pointers for safe CDC

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity eth_async_fifo is
    generic (
        G_DATA_WIDTH : natural := 9;      -- 8 data + 1 tag (byte + SOP/EOP)
        G_DEPTH_LOG2 : natural := 4       -- 16 entries
    );
    port (
        -- Write side
        wr_clk      : in  std_logic;
        wr_rst      : in  std_logic;
        wr_en       : in  std_logic;
        wr_data     : in  std_logic_vector(G_DATA_WIDTH - 1 downto 0);
        wr_full     : out std_logic;

        -- Read side
        rd_clk      : in  std_logic;
        rd_rst      : in  std_logic;
        rd_en       : in  std_logic;
        rd_data     : out std_logic_vector(G_DATA_WIDTH - 1 downto 0);
        rd_valid    : out std_logic;
        rd_empty    : out std_logic
    );
end entity eth_async_fifo;

architecture rtl of eth_async_fifo is

    constant DEPTH : natural := 2 ** G_DEPTH_LOG2;

    -- Memory
    type mem_t is array (0 to DEPTH - 1) of std_logic_vector(G_DATA_WIDTH - 1 downto 0);
    signal mem : mem_t := (others => (others => '0'));

    -- Write pointer (binary and gray)
    signal wr_ptr_bin   : unsigned(G_DEPTH_LOG2 downto 0) := (others => '0');
    signal wr_ptr_gray  : std_logic_vector(G_DEPTH_LOG2 downto 0) := (others => '0');

    -- Read pointer (binary and gray)
    signal rd_ptr_bin   : unsigned(G_DEPTH_LOG2 downto 0) := (others => '0');
    signal rd_ptr_gray  : std_logic_vector(G_DEPTH_LOG2 downto 0) := (others => '0');

    -- Synchronized pointers (2FF CDC)
    signal wr_ptr_gray_rd_sync : std_logic_vector(G_DEPTH_LOG2 downto 0) := (others => '0');
    signal wr_ptr_gray_rd_meta : std_logic_vector(G_DEPTH_LOG2 downto 0) := (others => '0');
    signal rd_ptr_gray_wr_sync : std_logic_vector(G_DEPTH_LOG2 downto 0) := (others => '0');
    signal rd_ptr_gray_wr_meta : std_logic_vector(G_DEPTH_LOG2 downto 0) := (others => '0');

    -- Full/empty flags
    signal full_i  : std_logic := '0';
    signal empty_i : std_logic := '1';

    -- Output register (read clock domain)
    signal rd_data_r  : std_logic_vector(G_DATA_WIDTH - 1 downto 0) := (others => '0');
    signal rd_valid_r : std_logic := '0';

    -- Synthesis attributes for synchronizer registers
    attribute ASYNC_REG : string;
    attribute ASYNC_REG of wr_ptr_gray_rd_meta : signal is "TRUE";
    attribute ASYNC_REG of wr_ptr_gray_rd_sync : signal is "TRUE";
    attribute ASYNC_REG of rd_ptr_gray_wr_meta : signal is "TRUE";
    attribute ASYNC_REG of rd_ptr_gray_wr_sync : signal is "TRUE";

    -- Binary to gray conversion
    function bin_to_gray(b : unsigned) return std_logic_vector is
    begin
        return std_logic_vector(b xor shift_right(b, 1));
    end function;

begin

    wr_full  <= full_i;
    rd_empty <= empty_i;

    -- Write side logic
    process(wr_clk)
    begin
        if rising_edge(wr_clk) then
            if wr_rst = '1' then
                wr_ptr_bin  <= (others => '0');
                wr_ptr_gray <= (others => '0');
            else
                if wr_en = '1' and full_i = '0' then
                    mem(to_integer(wr_ptr_bin(G_DEPTH_LOG2 - 1 downto 0))) <= wr_data;
                    wr_ptr_bin  <= wr_ptr_bin + 1;
                    wr_ptr_gray <= bin_to_gray(wr_ptr_bin + 1);
                end if;
            end if;
        end if;
    end process;

    -- Read side logic
    process(rd_clk)
    begin
        if rising_edge(rd_clk) then
            if rd_rst = '1' then
                rd_ptr_bin  <= (others => '0');
                rd_ptr_gray <= (others => '0');
            else
                if rd_en = '1' and empty_i = '0' then
                    rd_ptr_bin  <= rd_ptr_bin + 1;
                    rd_ptr_gray <= bin_to_gray(rd_ptr_bin + 1);
                end if;
            end if;
        end if;
    end process;

    -- Read data output register (read clock domain, 1 cycle latency)
    process(rd_clk)
    begin
        if rising_edge(rd_clk) then
            if rd_rst = '1' then
                rd_data_r  <= (others => '0');
                rd_valid_r <= '0';
            else
                rd_data_r  <= mem(to_integer(rd_ptr_bin(G_DEPTH_LOG2 - 1 downto 0)));
                rd_valid_r <= rd_en and not empty_i;
            end if;
        end if;
    end process;

    rd_data  <= rd_data_r;
    rd_valid <= rd_valid_r;

    -- Synchronize write pointer to read domain (2FF)
    process(rd_clk)
    begin
        if rising_edge(rd_clk) then
            if rd_rst = '1' then
                wr_ptr_gray_rd_meta <= (others => '0');
                wr_ptr_gray_rd_sync <= (others => '0');
            else
                wr_ptr_gray_rd_meta <= wr_ptr_gray;
                wr_ptr_gray_rd_sync <= wr_ptr_gray_rd_meta;
            end if;
        end if;
    end process;

    -- Synchronize read pointer to write domain (2FF)
    process(wr_clk)
    begin
        if rising_edge(wr_clk) then
            if wr_rst = '1' then
                rd_ptr_gray_wr_meta <= (others => '0');
                rd_ptr_gray_wr_sync <= (others => '0');
            else
                rd_ptr_gray_wr_meta <= rd_ptr_gray;
                rd_ptr_gray_wr_sync <= rd_ptr_gray_wr_meta;
            end if;
        end if;
    end process;

    -- Full detection (write domain): top 2 MSBs individually inverted, rest same
    -- Per Cummings: check each of the top 2 bits separately with scalar /=
    full_i <= '1' when wr_ptr_gray(G_DEPTH_LOG2) /= rd_ptr_gray_wr_sync(G_DEPTH_LOG2) and
                        wr_ptr_gray(G_DEPTH_LOG2 - 1) /= rd_ptr_gray_wr_sync(G_DEPTH_LOG2 - 1) and
                        wr_ptr_gray(G_DEPTH_LOG2 - 2 downto 0) =
                        rd_ptr_gray_wr_sync(G_DEPTH_LOG2 - 2 downto 0)
              else '0';

    -- Empty detection (read domain): pointers equal in gray code
    empty_i <= '1' when rd_ptr_gray = wr_ptr_gray_rd_sync else '0';

end architecture rtl;
