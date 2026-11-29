-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_phy_wrap.vhd
-- Standard: VHDL-2008
-- Testbench for eth_phy_wrap PHY wrapper (RGMII mode)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_phy_wrap is
end entity tb_eth_phy_wrap;

architecture sim of tb_eth_phy_wrap is

    constant CLK_PERIOD : time := 8 ns;  -- 125 MHz

    signal clk_125      : std_logic := '0';
    signal rst          : std_logic := '1';

    -- RGMII wire-side
    signal rgmii_tx     : rgmii_pins_tx_t;
    -- RX: use flat signals to avoid multiple-driver issue on the record
    -- (clock driven by concurrent stmt, data/ctl driven by stimulus process,
    --  combined into rgmii_rx_rec by a single concurrent assignment)
    signal rgmii_rxc    : std_logic := '0';
    signal rgmii_rxd    : std_logic_vector(3 downto 0) := (others => '0');
    signal rgmii_rx_ctl : std_logic := '0';
    signal rgmii_rx_rec : rgmii_pins_rx_t;

    -- SGMII (unused, tie off)
    signal sgmii_txp    : std_logic;
    signal sgmii_rxp    : std_logic := '0';

    -- MAC interface (records)
    signal mac_tx       : eth_phy_if_tx_t := ETH_PHY_IF_TX_INIT;
    signal mac_rx       : eth_phy_if_rx_t;
    signal link_up      : std_logic;

    signal done : boolean := false;

begin

    -- System clock
    clk_125 <= not clk_125 after CLK_PERIOD / 2 when not done else '0';

    -- RX clock (simulating PHY-provided clock)
    rgmii_rxc <= not rgmii_rxc after CLK_PERIOD / 2 when not done else '0';

    -- Combine flat RX signals into record (single driver for the record)
    rgmii_rx_rec <= (rxd => rgmii_rxd, rx_ctl => rgmii_rx_ctl, rxc => rgmii_rxc);

    -- DUT: RGMII mode
    u_dut : entity work.eth_phy_wrap
        generic map (
            G_PHY_TYPE => "RGMII"
        )
        port map (
            clk_125       => clk_125,
            rst           => rst,
            rgmii_tx      => rgmii_tx,
            rgmii_rx      => rgmii_rx_rec,
            sgmii_txp     => sgmii_txp,
            sgmii_rxp     => sgmii_rxp,
            mac_tx        => mac_tx,
            mac_rx        => mac_rx,
            link_up       => link_up
        );

    -- Stimulus
    p_stim : process
        variable tx_lo_cap  : std_logic_vector(3 downto 0);
        variable tx_hi_cap  : std_logic_vector(3 downto 0);
        variable got_valid  : boolean;
        variable rx_cap     : std_logic_vector(7 downto 0);
    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk_125);
        wait until rising_edge(clk_125);
        wait until rising_edge(clk_125);
        rst <= '0';
        wait until rising_edge(clk_125);
        wait until rising_edge(clk_125);

        ---------------------------------------------------------------
        -- Test 1: link_up asserted after reset
        ---------------------------------------------------------------
        report "Test 1: Link-up check";

        assert link_up = '1'
            report "Test 1 FAILED: link_up not asserted after reset deassertion"
            severity failure;

        report "Test 1 PASSED";

        ---------------------------------------------------------------
        -- Test 2: RX path through wrapper
        -- Drive RGMII DDR nibbles, verify mac_rx_data via CDC FIFO
        ---------------------------------------------------------------
        report "Test 2: RX path through wrapper (byte 0xD2)";

        -- Drive byte 0xD2: low nibble = 0x2 on rising, high nibble = 0xD on falling
        -- Must set data BEFORE the capture edge (drive after the opposite edge)
        wait until falling_edge(rgmii_rxc);
        rgmii_rxd    <= x"2";
        rgmii_rx_ctl <= '1';

        wait until rising_edge(rgmii_rxc);
        rgmii_rxd    <= x"D";
        rgmii_rx_ctl <= '1';

        -- Wait for data through RGMII + CDC FIFO pipeline
        -- RGMII DDR capture + sys clk register + FIFO write + FIFO read + output reg
        -- Capture data inside the loop (FIFO may advance on subsequent cycles)
        got_valid := false;
        rx_cap    := (others => '0');
        for i in 0 to 15 loop
            wait until rising_edge(clk_125);
            if mac_rx.valid = '1' then
                rx_cap := mac_rx.data;
                got_valid := true;
                exit;
            end if;
        end loop;

        -- Deassert RX
        wait until falling_edge(rgmii_rxc);
        rgmii_rxd    <= (others => '0');
        rgmii_rx_ctl <= '0';

        assert got_valid
            report "Test 2 FAILED: mac_rx.valid not asserted within timeout"
            severity failure;
        assert rx_cap = x"D2"
            report "Test 2 FAILED: expected mac_rx.data=0xD2, got 0x" &
                   to_hstring(rx_cap)
            severity failure;

        report "Test 2 PASSED";

        -- Allow pipeline to drain
        for i in 0 to 5 loop
            wait until rising_edge(clk_125);
        end loop;

        ---------------------------------------------------------------
        -- Test 3: TX path through wrapper
        -- Drive mac_tx_data, verify RGMII TX DDR nibbles
        ---------------------------------------------------------------
        report "Test 3: TX path through wrapper (byte 0x6E)";

        mac_tx.data  <= x"6E";
        mac_tx.valid <= '1';
        wait until rising_edge(clk_125);

        -- Data registered inside RGMII, then DDR output
        -- Wait for the registered data to appear on RGMII pins
        wait until rising_edge(clk_125);

        -- Capture on rising edge of txc: low nibble = 0xE
        wait for 1 ns;
        tx_lo_cap := rgmii_tx.txd;

        wait until falling_edge(clk_125);
        -- Capture on falling edge: high nibble = 0x6
        wait for 1 ns;
        tx_hi_cap := rgmii_tx.txd;

        assert rgmii_tx.tx_ctl = '1'
            report "Test 3 FAILED: rgmii_tx.tx_ctl not asserted"
            severity failure;
        assert tx_lo_cap = x"E"
            report "Test 3 FAILED: low nibble expected 0xE, got 0x" &
                   to_hstring(tx_lo_cap)
            severity failure;
        assert tx_hi_cap = x"6"
            report "Test 3 FAILED: high nibble expected 0x6, got 0x" &
                   to_hstring(tx_hi_cap)
            severity failure;

        mac_tx.valid <= '0';
        mac_tx.data  <= (others => '0');
        wait until rising_edge(clk_125);

        report "Test 3 PASSED";

        ---------------------------------------------------------------
        -- Test 4: SGMII outputs are tied off in RGMII mode
        ---------------------------------------------------------------
        report "Test 4: Unused SGMII output check";

        -- In RGMII mode, sgmii_txp should be '0'
        assert sgmii_txp = '0'
            report "Test 4 FAILED: sgmii_txp should be '0' in RGMII mode"
            severity failure;

        report "Test 4 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_phy_wrap";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
