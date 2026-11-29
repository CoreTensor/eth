-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_rgmii_if.vhd
-- Standard: VHDL-2008
-- Testbench for eth_rgmii_if RGMII interface adapter

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_rgmii_if is
end entity tb_eth_rgmii_if;

architecture sim of tb_eth_rgmii_if is

    constant CLK_PERIOD : time := 8 ns;  -- 125 MHz

    signal clk_125      : std_logic := '0';
    signal rst          : std_logic := '1';

    -- RGMII wire-side (records)
    signal rgmii_tx     : rgmii_pins_tx_t;

    -- Flat signals driven by testbench processes, combined into record
    signal rgmii_rxd    : std_logic_vector(3 downto 0) := (others => '0');
    signal rgmii_rx_ctl : std_logic := '0';
    signal rgmii_rxc    : std_logic := '0';

    -- Combined RX record for DUT connection
    signal rgmii_rx     : rgmii_pins_rx_t;

    -- PHY internal interface
    signal phy_tx_data  : std_logic_vector(7 downto 0) := (others => '0');
    signal phy_tx_valid : std_logic := '0';
    signal phy_rx_data  : std_logic_vector(7 downto 0);
    signal phy_rx_valid : std_logic;
    signal phy_rx_error : std_logic;

    signal done : boolean := false;

    -- DDR drive control: testbench sets these; dedicated process drives RGMII
    signal ddr_lo_nib   : std_logic_vector(3 downto 0) := (others => '0');
    signal ddr_hi_nib   : std_logic_vector(3 downto 0) := (others => '0');
    signal ddr_ctl_r    : std_logic := '0';
    signal ddr_ctl_f    : std_logic := '0';

begin

    -- System clock
    clk_125 <= not clk_125 after CLK_PERIOD / 2 when not done else '0';

    -- Combine flat RX signals into record for DUT
    rgmii_rx.rxd    <= rgmii_rxd;
    rgmii_rx.rx_ctl <= rgmii_rx_ctl;
    rgmii_rx.rxc    <= rgmii_rxc;

    -- RX clock (from PHY, same freq, 2ns phase offset to model real PHY)
    p_rxc : process
    begin
        rgmii_rxc <= '0';
        wait for 2 ns;  -- phase offset so rxc edges differ from clk_125
        loop
            rgmii_rxc <= '1';
            wait for CLK_PERIOD / 2;
            rgmii_rxc <= '0';
            wait for CLK_PERIOD / 2;
            if done then
                wait;
            end if;
        end loop;
    end process;

    -- Continuous DDR data driver:
    -- Drives rgmii_rxd/rgmii_rx_ctl in the middle of each half-period,
    -- so data is stable well before the DUT's capture edge.
    -- Rising-edge data (lo) is set up 1ns after the falling edge of rgmii_rxc.
    -- Falling-edge data (hi) is set up 1ns after the rising edge of rgmii_rxc.
    p_ddr_drive : process
    begin
        loop
            wait until falling_edge(rgmii_rxc);
            -- Set up low nibble for upcoming rising edge
            wait for 1 ns;
            rgmii_rxd    <= ddr_lo_nib;
            rgmii_rx_ctl <= ddr_ctl_r;
            wait until rising_edge(rgmii_rxc);
            -- Set up high nibble for upcoming falling edge
            wait for 1 ns;
            rgmii_rxd    <= ddr_hi_nib;
            rgmii_rx_ctl <= ddr_ctl_f;
        end loop;
    end process;

    -- DUT
    u_dut : entity work.eth_rgmii_if
        port map (
            clk_125       => clk_125,
            rst           => rst,
            rgmii_tx      => rgmii_tx,
            rgmii_rx      => rgmii_rx,
            phy_tx_data   => phy_tx_data,
            phy_tx_valid  => phy_tx_valid,
            phy_rx_data   => phy_rx_data,
            phy_rx_valid  => phy_rx_valid,
            phy_rx_error  => phy_rx_error
        );

    -- Stimulus
    p_stim : process
        variable tx_lo_cap : std_logic_vector(3 downto 0);
        variable tx_hi_cap : std_logic_vector(3 downto 0);
        variable got_valid : boolean;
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
        -- Test 1: RX path - drive DDR nibbles, verify 8-bit output
        ---------------------------------------------------------------
        report "Test 1: RX path DDR reconstruction (byte 0xA5)";

        -- Set DDR pattern: low=0x5 on rising, high=0xA on falling
        ddr_lo_nib <= x"5";
        ddr_hi_nib <= x"A";
        ddr_ctl_r  <= '1';
        ddr_ctl_f  <= '1';  -- same as ctl_r => no error

        -- Wait for data to propagate through DDR capture + register pipeline
        got_valid := false;
        for i in 0 to 9 loop
            wait until rising_edge(clk_125);
            if phy_rx_valid = '1' then
                got_valid := true;
                exit;
            end if;
        end loop;

        assert got_valid
            report "Test 1 FAILED: phy_rx_valid not asserted within timeout"
            severity failure;
        assert phy_rx_data = x"A5"
            report "Test 1 FAILED: expected 0xA5, got 0x" &
                   to_hstring(phy_rx_data)
            severity failure;
        assert phy_rx_error = '0'
            report "Test 1 FAILED: unexpected rx error"
            severity failure;

        -- Deassert
        ddr_lo_nib <= x"0";
        ddr_hi_nib <= x"0";
        ddr_ctl_r  <= '0';
        ddr_ctl_f  <= '0';

        report "Test 1 PASSED";

        -- Allow pipeline to drain
        for i in 0 to 4 loop
            wait until rising_edge(clk_125);
        end loop;

        ---------------------------------------------------------------
        -- Test 2: RX path - second byte 0x3C
        ---------------------------------------------------------------
        report "Test 2: RX path byte 0x3C";

        ddr_lo_nib <= x"C";
        ddr_hi_nib <= x"3";
        ddr_ctl_r  <= '1';
        ddr_ctl_f  <= '1';

        got_valid := false;
        for i in 0 to 9 loop
            wait until rising_edge(clk_125);
            if phy_rx_valid = '1' then
                got_valid := true;
                exit;
            end if;
        end loop;

        assert got_valid
            report "Test 2 FAILED: phy_rx_valid not asserted within timeout"
            severity failure;
        assert phy_rx_data = x"3C"
            report "Test 2 FAILED: expected 0x3C, got 0x" &
                   to_hstring(phy_rx_data)
            severity failure;

        ddr_lo_nib <= x"0";
        ddr_hi_nib <= x"0";
        ddr_ctl_r  <= '0';
        ddr_ctl_f  <= '0';

        report "Test 2 PASSED";

        for i in 0 to 4 loop
            wait until rising_edge(clk_125);
        end loop;

        ---------------------------------------------------------------
        -- Test 3: TX path - drive 8-bit data, verify DDR nibbles
        ---------------------------------------------------------------
        report "Test 3: TX path DDR splitting (byte 0xB7)";

        phy_tx_data  <= x"B7";
        phy_tx_valid <= '1';
        wait until rising_edge(clk_125);

        -- After one clk_125 edge the data is registered in the DUT.
        -- TX DDR: rising edge drives low nibble, falling drives high.
        wait until rising_edge(clk_125);

        -- Just after rising edge, capture low nibble
        wait for 1 ns;
        tx_lo_cap := rgmii_tx.txd;

        wait until falling_edge(clk_125);
        wait for 1 ns;
        tx_hi_cap := rgmii_tx.txd;

        assert rgmii_tx.tx_ctl = '1'
            report "Test 3 FAILED: tx_ctl not asserted"
            severity failure;
        assert tx_lo_cap = x"7"
            report "Test 3 FAILED: low nibble expected 0x7, got 0x" &
                   to_hstring(tx_lo_cap)
            severity failure;
        assert tx_hi_cap = x"B"
            report "Test 3 FAILED: high nibble expected 0xB, got 0x" &
                   to_hstring(tx_hi_cap)
            severity failure;

        phy_tx_valid <= '0';
        phy_tx_data  <= (others => '0');
        wait until rising_edge(clk_125);

        report "Test 3 PASSED";

        ---------------------------------------------------------------
        -- Test 4: RX error detection (ctl_lo XOR ctl_hi)
        ---------------------------------------------------------------
        report "Test 4: RX error detection";

        for i in 0 to 4 loop
            wait until rising_edge(clk_125);
        end loop;

        -- ctl_rising=1, ctl_falling=0 => error = 1 XOR 0 = 1
        ddr_lo_nib <= x"F";
        ddr_hi_nib <= x"0";
        ddr_ctl_r  <= '1';
        ddr_ctl_f  <= '0';

        got_valid := false;
        for i in 0 to 9 loop
            wait until rising_edge(clk_125);
            if phy_rx_valid = '1' then
                got_valid := true;
                exit;
            end if;
        end loop;

        assert got_valid
            report "Test 4 FAILED: phy_rx_valid not asserted"
            severity failure;
        assert phy_rx_error = '1'
            report "Test 4 FAILED: phy_rx_error should be '1'"
            severity failure;

        ddr_lo_nib <= x"0";
        ddr_hi_nib <= x"0";
        ddr_ctl_r  <= '0';
        ddr_ctl_f  <= '0';

        report "Test 4 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_rgmii_if";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
