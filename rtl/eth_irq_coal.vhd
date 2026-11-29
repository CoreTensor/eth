-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_irq_coal.vhd
-- Standard: VHDL-2008
-- Per-queue interrupt coalescing
-- Aggregates completion events and triggers interrupt only when a
-- packet-count threshold is reached or a timer expires.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_irq_coal is
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        -- Configuration
        pkt_thresh   : in  std_logic_vector(7 downto 0);   -- packet count threshold
        timer_thresh : in  std_logic_vector(15 downto 0);  -- timer threshold (clock cycles)
        enable       : in  std_logic;
        -- Input: packet completion pulse
        pkt_done     : in  std_logic;
        -- Output: interrupt request
        irq_req      : out std_logic
    );
end entity eth_irq_coal;

architecture rtl of eth_irq_coal is

    signal pkt_count   : unsigned(7 downto 0);
    signal timer_count : unsigned(15 downto 0);
    signal irq_out     : std_logic;

begin

    irq_req <= irq_out;

    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' or enable = '0' then
                pkt_count   <= (others => '0');
                timer_count <= (others => '0');
                irq_out     <= '0';
            else
                -- Default: deassert irq_req after one cycle
                irq_out <= '0';

                -- Check trigger conditions first (before counting new packet)
                -- so that the pulse from a pkt_done that crosses threshold
                -- appears in the same cycle as the threshold crossing.
                if pkt_done = '1' then
                    -- New packet: increment count and reset timer
                    pkt_count   <= pkt_count + 1;
                    timer_count <= (others => '0');

                    -- Threshold check uses the value *after* increment
                    if (pkt_count + 1) >= unsigned(pkt_thresh) then
                        irq_out     <= '1';
                        pkt_count   <= (others => '0');
                        timer_count <= (others => '0');
                    end if;
                elsif pkt_count > 0 then
                    -- Timer increments only when something is pending
                    timer_count <= timer_count + 1;

                    if (timer_count + 1) >= unsigned(timer_thresh) then
                        irq_out     <= '1';
                        pkt_count   <= (others => '0');
                        timer_count <= (others => '0');
                    end if;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
