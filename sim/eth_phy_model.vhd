-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_phy_model.vhd
-- Standard: VHDL-2008
-- Simulation-only PHY model: byte-level frame injection and capture

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_phy_model is
    generic (
        G_LINK_SPEED : natural := 1000  -- Mbps (1000 = 1G)
    );
    port (
        phy_clk       : out std_logic;
        phy_rst       : in  std_logic;
        link_up       : out std_logic;

        -- RX direction (PHY -> MAC): data injected by testbench
        rx_data       : out std_logic_vector(7 downto 0);
        rx_valid      : out std_logic;
        rx_error      : out std_logic;

        -- TX direction (MAC -> PHY): data captured from MAC
        tx_data       : in  std_logic_vector(7 downto 0);
        tx_valid      : in  std_logic;

        -- Testbench control: frame injection
        inject_frame  : in  std_logic;
        inject_data   : in  std_logic_vector(7 downto 0);
        inject_last   : in  std_logic;
        inject_ready  : out std_logic;

        -- Testbench observation: frame capture
        capture_data  : out std_logic_vector(7 downto 0);
        capture_valid : out std_logic;
        capture_last  : out std_logic
    );
end entity eth_phy_model;

architecture sim of eth_phy_model is

    -- 125 MHz clock for 1G: 8 ns period
    constant CLK_HALF_PERIOD : time := 4 ns;

    signal clk_i    : std_logic := '0';
    signal link_i   : std_logic := '0';

    -- TX capture: idle cycle counter for end-of-frame detection
    constant IDLE_THRESHOLD : natural := 12;
    signal tx_idle_cnt      : natural range 0 to IDLE_THRESHOLD := 0;
    signal tx_was_active    : std_logic := '0';

begin

    ---------------------------------------------------------------------------
    -- Clock generation (125 MHz for 1G)
    ---------------------------------------------------------------------------
    p_clk : process
    begin
        clk_i <= '0';
        wait for CLK_HALF_PERIOD;
        clk_i <= '1';
        wait for CLK_HALF_PERIOD;
    end process;

    phy_clk <= clk_i;

    ---------------------------------------------------------------------------
    -- Link-up: assert 100 ns after reset deasserts
    ---------------------------------------------------------------------------
    p_link : process
    begin
        link_i <= '0';
        wait until phy_rst = '0';
        wait for 100 ns;
        link_i <= '1';
        wait;
    end process;

    link_up <= link_i;

    ---------------------------------------------------------------------------
    -- RX path: forward injected bytes to MAC side
    ---------------------------------------------------------------------------
    p_rx : process(clk_i)
    begin
        if rising_edge(clk_i) then
            if phy_rst = '1' then
                rx_data  <= (others => '0');
                rx_valid <= '0';
                rx_error <= '0';
            elsif inject_frame = '1' then
                rx_data  <= inject_data;
                rx_valid <= '1';
                rx_error <= '0';
            else
                rx_data  <= (others => '0');
                rx_valid <= '0';
                rx_error <= '0';
            end if;
        end if;
    end process;

    -- Ready when link is up and not in reset
    inject_ready <= link_i and not phy_rst;

    ---------------------------------------------------------------------------
    -- TX path: capture MAC output, detect end-of-frame via idle gap
    ---------------------------------------------------------------------------
    p_tx_capture : process(clk_i)
    begin
        if rising_edge(clk_i) then
            if phy_rst = '1' then
                capture_data  <= (others => '0');
                capture_valid <= '0';
                capture_last  <= '0';
                tx_idle_cnt   <= 0;
                tx_was_active <= '0';
            else
                -- Default outputs
                capture_data  <= tx_data;
                capture_valid <= tx_valid;
                capture_last  <= '0';

                if tx_valid = '1' then
                    -- Active byte from MAC
                    tx_idle_cnt   <= 0;
                    tx_was_active <= '1';
                else
                    -- Idle cycle
                    if tx_was_active = '1' then
                        if tx_idle_cnt < IDLE_THRESHOLD then
                            tx_idle_cnt <= tx_idle_cnt + 1;
                        end if;

                        -- Generate capture_last on the first idle after
                        -- the last valid byte (1 cycle after tx_valid drops)
                        if tx_idle_cnt = 0 then
                            capture_last <= '1';
                        end if;

                        -- After idle threshold, frame is fully captured
                        if tx_idle_cnt = IDLE_THRESHOLD - 1 then
                            tx_was_active <= '0';
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process;

end architecture sim;
