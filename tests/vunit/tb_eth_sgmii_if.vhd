-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_sgmii_if.vhd
-- Standard: VHDL-2008
-- Testbench for eth_sgmii_if SGMII interface adapter

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_sgmii_if is
end entity tb_eth_sgmii_if;

architecture sim of tb_eth_sgmii_if is

    constant CLK_PERIOD : time := 8 ns;  -- 125 MHz

    signal clk_125      : std_logic := '0';
    signal rst          : std_logic := '1';

    -- SGMII serial (loopback: txp -> rxp)
    signal sgmii_txp    : std_logic;
    signal sgmii_rxp    : std_logic := '0';

    -- PHY internal interface (records)
    signal phy_tx       : eth_phy_if_tx_t := ETH_PHY_IF_TX_INIT;
    signal phy_rx       : eth_phy_if_rx_t;

    -- Link status
    signal link_up      : std_logic;
    signal link_speed   : std_logic_vector(1 downto 0);

    signal done : boolean := false;

begin

    -- Clock
    clk_125 <= not clk_125 after CLK_PERIOD / 2 when not done else '0';

    -- Loopback: TX serial -> RX serial (1 cycle delay via register)
    p_loopback : process(clk_125)
    begin
        if rising_edge(clk_125) then
            sgmii_rxp <= sgmii_txp;
        end if;
    end process;

    -- DUT
    u_dut : entity work.eth_sgmii_if
        port map (
            clk_125       => clk_125,
            rst           => rst,
            sgmii_txp     => sgmii_txp,
            sgmii_rxp     => sgmii_rxp,
            phy_tx        => phy_tx,
            phy_rx        => phy_rx,
            link_up       => link_up,
            link_speed    => link_speed
        );

    -- Stimulus
    p_stim : process
        variable rx_captured : std_logic_vector(7 downto 0);
        variable got_valid   : boolean;
    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk_125);
        wait until rising_edge(clk_125);
        wait until rising_edge(clk_125);
        rst <= '0';

        ---------------------------------------------------------------
        -- Test 1: Link comes up after auto-negotiation timeout
        ---------------------------------------------------------------
        report "Test 1: Auto-negotiation link-up";

        -- Wait for link_up (AN_TIMEOUT = 16 cycles + a few extra)
        for i in 0 to 24 loop
            wait until rising_edge(clk_125);
        end loop;

        assert link_up = '1'
            report "Test 1 FAILED: link_up not asserted after AN timeout"
            severity failure;
        assert link_speed = "10"
            report "Test 1 FAILED: expected link_speed=""10"" (1G), got """ &
                   to_string(link_speed) & """"
            severity failure;

        report "Test 1 PASSED";

        ---------------------------------------------------------------
        -- Test 2: Loopback data - send 0xA5, receive it back
        ---------------------------------------------------------------
        report "Test 2: Loopback byte 0xA5";

        -- Send a byte
        phy_tx.data  <= x"A5";
        phy_tx.valid <= '1';
        wait until rising_edge(clk_125);
        phy_tx.valid <= '0';
        phy_tx.data  <= (others => '0');

        -- Wait for the byte to serialize, loopback, and deserialize
        -- TX: 1 cycle latch + 10 bit-cycles serialize
        -- Loopback: 1 cycle
        -- RX: 10 bit-cycles deserialize + 1 output
        -- Total ~25 cycles should be enough
        got_valid := false;
        for i in 0 to 30 loop
            wait until rising_edge(clk_125);
            if phy_rx.valid = '1' then
                rx_captured := phy_rx.data;
                got_valid   := true;
                exit;
            end if;
        end loop;

        assert got_valid
            report "Test 2 FAILED: no phy_rx.valid received within timeout"
            severity failure;
        assert rx_captured = x"A5"
            report "Test 2 FAILED: expected 0xA5, got 0x" &
                   to_hstring(rx_captured)
            severity failure;
        assert phy_rx.error = '0'
            report "Test 2 FAILED: unexpected rx error"
            severity failure;

        report "Test 2 PASSED";

        ---------------------------------------------------------------
        -- Test 3: Loopback data - send 0x3C
        ---------------------------------------------------------------
        report "Test 3: Loopback byte 0x3C";

        -- Small gap
        for i in 0 to 4 loop
            wait until rising_edge(clk_125);
        end loop;

        phy_tx.data  <= x"3C";
        phy_tx.valid <= '1';
        wait until rising_edge(clk_125);
        phy_tx.valid <= '0';
        phy_tx.data  <= (others => '0');

        got_valid := false;
        for i in 0 to 30 loop
            wait until rising_edge(clk_125);
            if phy_rx.valid = '1' then
                rx_captured := phy_rx.data;
                got_valid   := true;
                exit;
            end if;
        end loop;

        assert got_valid
            report "Test 3 FAILED: no phy_rx.valid received within timeout"
            severity failure;
        assert rx_captured = x"3C"
            report "Test 3 FAILED: expected 0x3C, got 0x" &
                   to_hstring(rx_captured)
            severity failure;

        report "Test 3 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_sgmii_if";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
