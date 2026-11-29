-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_crc32.vhd
-- Standard: VHDL-2008
-- CRC-32 IEEE 802.3 calculator, byte-at-a-time
-- Reflected polynomial 0xEDB88320

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_crc32 is
    port (
        clk         : in  std_logic;
        rst         : in  std_logic;

        -- Data input
        data_in     : in  std_logic_vector(7 downto 0);
        data_valid  : in  std_logic;
        crc_init    : in  std_logic;    -- Reset CRC to all 1s

        -- CRC output
        crc_out     : out std_logic_vector(31 downto 0);
        crc_match   : out std_logic     -- Active when residual = 0x2144DF1C
    );
end entity eth_crc32;

architecture rtl of eth_crc32 is

    -- Magic residual for valid FCS check (complemented output value)
    -- When data+FCS is correct, crc_out = NOT crc_reg = 0x2144DF1C
    -- Therefore crc_reg = NOT 0x2144DF1C = 0xDEBB20E3
    constant RESIDUAL_REG : std_logic_vector(31 downto 0) := x"DEBB20E3";

    -- Internal CRC register
    signal crc_reg : std_logic_vector(31 downto 0) := (others => '1');

begin

    -- CRC output is bitwise complement of internal register
    crc_out <= not crc_reg;

    -- Match when internal register equals the magic residual
    crc_match <= '1' when crc_reg = RESIDUAL_REG else '0';

    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                crc_reg   <= (others => '1');
            elsif crc_init = '1' then
                -- Initialize CRC to all 1s (pre-conditioning)
                crc_reg   <= (others => '1');
            elsif data_valid = '1' then
                crc_reg   <= crc_next_byte(crc_reg, data_in);
            end if;
        end if;
    end process;

end architecture rtl;
