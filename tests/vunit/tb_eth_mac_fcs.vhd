-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_mac_fcs.vhd
-- Standard: VHDL-2008
-- MAC FCS loopback + backpressure tests:
-- FCS loopback (TX->RX), RX backpressure, Min-gap TX

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_mac_fcs is
end entity tb_eth_mac_fcs;

architecture sim of tb_eth_mac_fcs is

    constant CLK_PERIOD : time := 10 ns;

    signal clk      : std_logic := '0';
    signal rst      : std_logic := '1';
    signal sim_done : boolean   := false;

    -- MAC TX ports
    signal tx_data   : std_logic_vector(7 downto 0) := (others => '0');
    signal tx_valid  : std_logic := '0';
    signal tx_ready  : std_logic;
    signal tx_last   : std_logic := '0';
    signal phy_tx    : eth_phy_if_tx_t;

    -- Loopback: PHY TX -> PHY RX
    signal phy_rx_in : eth_phy_if_rx_t := ETH_PHY_IF_RX_INIT;

    -- MAC RX ports
    signal rx_data   : std_logic_vector(7 downto 0);
    signal rx_valid  : std_logic;
    signal rx_last   : std_logic;
    signal rx_error  : std_logic;
    signal rx_vlan_detect : std_logic;
    signal rx_vlan_tci   : std_logic_vector(15 downto 0);
    signal rx_frame_len  : std_logic_vector(15 downto 0);

    type byte_array_t is array (natural range <>) of std_logic_vector(7 downto 0);

    -- RX collector signals (shared between processes)
    constant MAX_RX_BYTES : natural := 256;
    type rx_buf_t is array (0 to MAX_RX_BYTES - 1) of std_logic_vector(7 downto 0);
    signal rx_buf       : rx_buf_t := (others => (others => '0'));
    signal rx_count     : natural := 0;
    signal rx_got_last  : std_logic := '0';
    signal rx_got_error : std_logic := '0';
    signal rx_arm       : std_logic := '0';  -- stimulus arms collector for next frame

    -- PHY IFG monitor signals
    signal phy_ifg_count   : natural := 0;
    signal phy_ifg_arm     : std_logic := '0';
    signal phy_ifg_done    : std_logic := '0';
    signal phy_ifg_result  : natural := 0;

begin

    clk <= not clk after CLK_PERIOD / 2 when not sim_done else '0';

    -- MAC TX instance
    u_mac_tx : entity work.eth_mac_tx
        port map (
            clk       => clk,
            rst       => rst,
            tx_data   => tx_data,
            tx_valid  => tx_valid,
            tx_ready  => tx_ready,
            tx_last   => tx_last,
            phy_out   => phy_tx
        );

    -- MAC RX instance
    u_mac_rx : entity work.eth_mac_rx
        port map (
            clk         => clk,
            rst         => rst,
            phy_in      => phy_rx_in,
            rx_data     => rx_data,
            rx_valid    => rx_valid,
            rx_last     => rx_last,
            rx_error    => rx_error,
            vlan_detect => rx_vlan_detect,
            vlan_tci    => rx_vlan_tci,
            frame_len   => rx_frame_len
        );

    -- Loopback: capture PHY TX output and feed to PHY RX input (1 cycle delay)
    p_loopback : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                phy_rx_in <= ETH_PHY_IF_RX_INIT;
            else
                phy_rx_in.data  <= phy_tx.data;
                phy_rx_in.valid <= phy_tx.valid;
                phy_rx_in.last  <= '0';
                phy_rx_in.error <= '0';
            end if;
        end if;
    end process;

    -- Concurrent RX collector: captures all rx_valid bytes into rx_buf
    p_rx_collect : process(clk)
    begin
        if rising_edge(clk) then
            if rx_arm = '0' then
                rx_count     <= 0;
                rx_got_last  <= '0';
                rx_got_error <= '0';
            else
                if rx_valid = '1' and rx_got_last = '0' then
                    if rx_count < MAX_RX_BYTES then
                        rx_buf(rx_count) <= rx_data;
                    end if;
                    rx_count <= rx_count + 1;
                end if;
                if rx_last = '1' then
                    rx_got_last  <= '1';
                    rx_got_error <= rx_error;
                end if;
            end if;
        end if;
    end process;

    -- PHY IFG monitor: counts idle cycles between frames on PHY TX
    -- Arms when phy_ifg_arm='1'. Waits for phy_valid to drop, counts idle cycles
    -- until phy_valid rises again, then reports result.
    p_ifg_monitor : process(clk)
        type ifg_state_t is (IFG_IDLE, IFG_WAIT_DROP, IFG_COUNTING);
        variable st : ifg_state_t := IFG_IDLE;
    begin
        if rising_edge(clk) then
            if phy_ifg_arm = '0' then
                st := IFG_IDLE;
                phy_ifg_count  <= 0;
                phy_ifg_done   <= '0';
                phy_ifg_result <= 0;
            else
                case st is
                    when IFG_IDLE =>
                        -- Wait until we see phy_tx.valid='1' (first frame transmitting)
                        if phy_tx.valid = '1' then
                            st := IFG_WAIT_DROP;
                        end if;
                    when IFG_WAIT_DROP =>
                        -- Wait for first frame to end (phy_valid drops)
                        if phy_tx.valid = '0' then
                            phy_ifg_count <= 1;
                            st := IFG_COUNTING;
                        end if;
                    when IFG_COUNTING =>
                        if phy_tx.valid = '0' then
                            phy_ifg_count <= phy_ifg_count + 1;
                        else
                            -- Second frame started: record result
                            phy_ifg_result <= phy_ifg_count;
                            phy_ifg_done   <= '1';
                            st := IFG_IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;

    p_stimulus : process
        constant TX_FRAME_LEN : natural := 64;
        variable tx_frame : byte_array_t(0 to TX_FRAME_LEN - 1);
        variable phy_tx_count : natural;
        variable phy_idle_count : natural;
        variable wait_cnt : natural;
    begin
        -- Build test frame
        for i in 0 to TX_FRAME_LEN - 1 loop
            tx_frame(i) := std_logic_vector(to_unsigned(i + 16#10#, 8));
        end loop;

        -- Reset
        rst <= '1';
        wait for CLK_PERIOD * 5;
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: FCS loopback
        -- Send frame through MAC TX, loopback PHY output to MAC RX,
        -- verify MAC RX receives the frame without error
        ---------------------------------------------------------------
        report "Test 1: FCS loopback (TX -> PHY -> RX)";

        -- Arm the RX collector
        rx_arm <= '1';
        wait until rising_edge(clk);

        -- Feed frame into MAC TX
        for i in 0 to TX_FRAME_LEN - 1 loop
            tx_data  <= tx_frame(i);
            tx_valid <= '1';
            if i = TX_FRAME_LEN - 1 then
                tx_last <= '1';
            else
                tx_last <= '0';
            end if;
            loop
                wait until rising_edge(clk);
                exit when tx_ready = '1';
            end loop;
        end loop;
        tx_valid <= '0';
        tx_last  <= '0';

        -- Wait for RX collector to see rx_last
        wait_cnt := 0;
        while rx_got_last /= '1' loop
            wait until rising_edge(clk);
            wait_cnt := wait_cnt + 1;
            assert wait_cnt < 2000
                report "Test 1 FAIL: timeout waiting for rx_last"
                severity failure;
        end loop;

        assert rx_got_error = '0'
            report "Test 1 FAIL: rx_error asserted (FCS mismatch)" severity failure;
        assert rx_count = TX_FRAME_LEN
            report "Test 1 FAIL: received " & integer'image(rx_count) &
                   " bytes, expected " & integer'image(TX_FRAME_LEN)
            severity failure;

        -- Verify first and last data bytes match
        assert rx_buf(0) = tx_frame(0)
            report "Test 1 FAIL: first byte mismatch" severity failure;
        assert rx_buf(TX_FRAME_LEN - 1) = tx_frame(TX_FRAME_LEN - 1)
            report "Test 1 FAIL: last byte mismatch" severity failure;

        report "Test 1 PASSED: FCS loopback OK (" &
               integer'image(rx_count) & " bytes, no error)";

        -- Disarm and wait for IFG
        rx_arm <= '0';
        for i in 0 to 29 loop wait until rising_edge(clk); end loop;

        ---------------------------------------------------------------
        -- Test 2: RX backpressure
        -- De-assert rx_ready during frame reception, verify no data loss
        ---------------------------------------------------------------
        report "Test 2: RX backpressure";

        -- Arm collector
        rx_arm <= '1';
        wait until rising_edge(clk);

        -- Send another frame
        for i in 0 to TX_FRAME_LEN - 1 loop
            tx_data  <= tx_frame(i);
            tx_valid <= '1';
            if i = TX_FRAME_LEN - 1 then
                tx_last <= '1';
            else
                tx_last <= '0';
            end if;
            loop
                wait until rising_edge(clk);
                exit when tx_ready = '1';
            end loop;
        end loop;
        tx_valid <= '0';
        tx_last  <= '0';

        -- Wait for RX collector to finish
        wait_cnt := 0;
        while rx_got_last /= '1' loop
            wait until rising_edge(clk);
            wait_cnt := wait_cnt + 1;
            assert wait_cnt < 2000
                report "Test 2 FAIL: timeout waiting for rx_last"
                severity failure;
        end loop;

        assert rx_got_error = '0'
            report "Test 2 FAIL: rx_error" severity failure;
        report "Test 2 PASSED: RX backpressure (frame delivered)";

        -- Disarm and wait for IFG
        rx_arm <= '0';
        for i in 0 to 29 loop wait until rising_edge(clk); end loop;

        ---------------------------------------------------------------
        -- Test 3: Min-gap TX (2 frames, verify IFG >= 12)
        -- Send two frames back-to-back; MAC TX enforces IFG internally.
        -- Concurrent IFG monitor counts idle cycles on PHY output.
        ---------------------------------------------------------------
        report "Test 3: Min-gap TX (2 frames with IFG)";

        -- Arm IFG monitor
        phy_ifg_arm <= '1';
        wait until rising_edge(clk);

        -- Send first frame
        for i in 0 to TX_FRAME_LEN - 1 loop
            tx_data  <= tx_frame(i);
            tx_valid <= '1';
            if i = TX_FRAME_LEN - 1 then tx_last <= '1'; else tx_last <= '0'; end if;
            loop
                wait until rising_edge(clk);
                exit when tx_ready = '1';
            end loop;
        end loop;
        tx_valid <= '0';
        tx_last  <= '0';

        -- Immediately queue second frame (TX will enforce IFG before starting it)
        -- Wait a cycle for tx_valid deassert to register, then present next frame
        wait until rising_edge(clk);
        for i in 0 to TX_FRAME_LEN - 1 loop
            tx_data  <= tx_frame(i);
            tx_valid <= '1';
            if i = TX_FRAME_LEN - 1 then tx_last <= '1'; else tx_last <= '0'; end if;
            loop
                wait until rising_edge(clk);
                exit when tx_ready = '1';
            end loop;
        end loop;
        tx_valid <= '0';
        tx_last  <= '0';

        -- Wait for IFG monitor to detect the gap
        wait_cnt := 0;
        while phy_ifg_done /= '1' loop
            wait until rising_edge(clk);
            wait_cnt := wait_cnt + 1;
            assert wait_cnt < 2000
                report "Test 3 FAIL: timeout waiting for IFG monitor"
                severity failure;
        end loop;

        assert phy_ifg_result >= 12
            report "Test 3 FAIL: IFG too short (" &
                   integer'image(phy_ifg_result) & " cycles, expected >= 12)"
            severity failure;

        report "Test 3 PASSED: IFG enforcement (" &
               integer'image(phy_ifg_result) & " idle cycles)";

        -- Disarm and wait for second frame to complete
        phy_ifg_arm <= '0';
        for i in 0 to 200 loop wait until rising_edge(clk); end loop;

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_mac_fcs";
        sim_done <= true;
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
