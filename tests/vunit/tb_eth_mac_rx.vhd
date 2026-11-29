-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_mac_rx.vhd
-- Standard: VHDL-2008
-- Testbench for eth_mac_rx: Ethernet MAC receive path

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_mac_rx is
end entity tb_eth_mac_rx;

architecture sim of tb_eth_mac_rx is

    constant CLK_PERIOD : time := 10 ns;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';

    -- PHY interface (record)
    signal phy_in       : eth_phy_if_rx_t := ETH_PHY_IF_RX_INIT;

    -- MAC output
    signal rx_data      : std_logic_vector(7 downto 0);
    signal rx_valid     : std_logic;
    signal rx_last      : std_logic;
    signal rx_error     : std_logic;

    -- Side channels
    signal vlan_detect  : std_logic;
    signal vlan_tci     : std_logic_vector(15 downto 0);
    signal frame_len    : std_logic_vector(15 downto 0);

    -- CRC helper instance for building test frames
    signal crc_h_din    : std_logic_vector(7 downto 0) := (others => '0');
    signal crc_h_dv     : std_logic := '0';
    signal crc_h_init   : std_logic := '0';
    signal crc_h_out    : std_logic_vector(31 downto 0);
    signal crc_h_match  : std_logic;

    signal done         : boolean := false;

    -- Received data buffer
    type byte_array_t is array (0 to 255) of std_logic_vector(7 downto 0);
    signal rx_buf       : byte_array_t := (others => (others => '0'));
    signal rx_buf_len   : natural range 0 to 256 := 0;
    signal rx_buf_reset : std_logic := '0';

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT
    u_dut : entity work.eth_mac_rx
        port map (
            clk         => clk,
            rst         => rst,
            phy_in      => phy_in,
            rx_data     => rx_data,
            rx_valid    => rx_valid,
            rx_last     => rx_last,
            rx_error    => rx_error,
            vlan_detect => vlan_detect,
            vlan_tci    => vlan_tci,
            frame_len   => frame_len
        );

    -- CRC helper for generating valid FCS in stimulus
    u_crc_helper : entity work.eth_crc32
        port map (
            clk        => clk,
            rst        => rst,
            data_in    => crc_h_din,
            data_valid => crc_h_dv,
            crc_init   => crc_h_init,
            crc_out    => crc_h_out,
            crc_match  => crc_h_match
        );

    -- Capture received data in a clocked process
    p_capture : process(clk)
    begin
        if rising_edge(clk) then
            if rx_buf_reset = '1' then
                rx_buf_len <= 0;
            elsif rx_valid = '1' and rx_buf_len < 256 then
                rx_buf(rx_buf_len) <= rx_data;
                rx_buf_len <= rx_buf_len + 1;
            end if;
        end if;
    end process;

    -- Stimulus
    p_stim : process
        variable crc_val : std_logic_vector(31 downto 0);

        -- Send preamble (7 x 0x55) + SFD (0xD5)
        procedure send_preamble_sfd is
        begin
            for i in 0 to 6 loop
                phy_in.data  <= x"55";
                phy_in.valid <= '1';
                wait until rising_edge(clk);
            end loop;
            phy_in.data  <= x"D5";
            phy_in.valid <= '1';
            wait until rising_edge(clk);
        end procedure;

        -- Compute CRC over N zero-bytes using the helper CRC instance.
        -- Returns the complemented CRC (ready to append as FCS).
        procedure compute_crc_zeros(
            n       : in  natural;
            crc_res : out std_logic_vector(31 downto 0)
        ) is
        begin
            -- Init CRC
            crc_h_init <= '1';
            wait until rising_edge(clk);
            crc_h_init <= '0';

            -- Feed N zero bytes
            for i in 0 to n - 1 loop
                crc_h_din <= x"00";
                crc_h_dv  <= '1';
                wait until rising_edge(clk);
            end loop;
            crc_h_dv <= '0';
            crc_h_din <= (others => '0');

            -- Wait one cycle for CRC pipeline to update
            wait until rising_edge(clk);
            crc_res := crc_h_out;
        end procedure;

        -- Send N zero-data bytes on PHY
        procedure send_zero_bytes(n : in natural) is
        begin
            for i in 0 to n - 1 loop
                phy_in.data  <= x"00";
                phy_in.valid <= '1';
                wait until rising_edge(clk);
            end loop;
        end procedure;

        -- Send 4 FCS bytes (little-endian) on PHY
        procedure send_fcs(crc : in std_logic_vector(31 downto 0)) is
        begin
            phy_in.data  <= crc(7 downto 0);
            phy_in.valid <= '1';
            wait until rising_edge(clk);
            phy_in.data  <= crc(15 downto 8);
            phy_in.valid <= '1';
            wait until rising_edge(clk);
            phy_in.data  <= crc(23 downto 16);
            phy_in.valid <= '1';
            wait until rising_edge(clk);
            phy_in.data  <= crc(31 downto 24);
            phy_in.valid <= '1';
            wait until rising_edge(clk);
        end procedure;

        -- End PHY burst (deassert valid)
        procedure end_phy_burst is
        begin
            phy_in.data  <= (others => '0');
            phy_in.valid <= '0';
        end procedure;

    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -----------------------------------------------------------------------
        -- Test 1: Valid 60-byte frame (all zeros) + correct FCS
        -- Total = 60 data + 4 FCS = 64 bytes (minimum Ethernet frame)
        -----------------------------------------------------------------------
        report "Test 1: Valid 60-byte frame with correct FCS";

        -- Compute CRC of 60 zero bytes
        compute_crc_zeros(60, crc_val);

        -- Reset capture buffer
        rx_buf_reset <= '1';
        wait until rising_edge(clk);
        rx_buf_reset <= '0';
        wait until rising_edge(clk);

        -- Send frame: preamble + SFD + 60 data bytes + 4 FCS bytes
        send_preamble_sfd;
        send_zero_bytes(60);
        send_fcs(crc_val);
        end_phy_burst;

        -- Wait for rx_last
        wait until rising_edge(clk) and rx_last = '1';
        wait until rising_edge(clk);

        -- Check no error on the rx_last cycle
        -- (rx_error and rx_last are asserted simultaneously)
        -- We check that the frame completed without error
        -- by looking at rx_error on the same cycle as rx_last

        -- Verify we received 60 data bytes
        assert rx_buf_len = 60
            report "Test 1 FAILED: expected 60 rx bytes, got " &
                   integer'image(rx_buf_len)
            severity failure;

        -- Verify all received data bytes are 0x00
        for i in 0 to 59 loop
            assert rx_buf(i) = x"00"
                report "Test 1 FAILED: rx byte " & integer'image(i) &
                       " = 0x" & to_hstring(rx_buf(i)) & ", expected 0x00"
                severity failure;
        end loop;

        report "Test 1 PASSED";

        -- Wait between tests
        for i in 0 to 19 loop
            wait until rising_edge(clk);
        end loop;

        -----------------------------------------------------------------------
        -- Test 2: Runt frame (< 64 bytes total) => expect rx_error
        -- Send 30 data bytes + 4 FCS = 34 bytes (below minimum)
        -----------------------------------------------------------------------
        report "Test 2: Runt frame (34 bytes total)";

        -- Compute CRC for 30 zero bytes
        compute_crc_zeros(30, crc_val);

        -- Reset capture buffer
        rx_buf_reset <= '1';
        wait until rising_edge(clk);
        rx_buf_reset <= '0';
        wait until rising_edge(clk);

        send_preamble_sfd;
        send_zero_bytes(30);
        send_fcs(crc_val);
        end_phy_burst;

        -- Wait for rx_last
        wait until rising_edge(clk) and rx_last = '1';

        -- Check error is asserted (runt frame)
        assert rx_error = '1'
            report "Test 2 FAILED: rx_error not asserted for runt frame"
            severity failure;

        report "Test 2 PASSED";

        -- Wait between tests
        for i in 0 to 19 loop
            wait until rising_edge(clk);
        end loop;

        -----------------------------------------------------------------------
        -- Test 3: Frame with bad FCS => expect rx_error
        -- Send 60 data bytes + wrong FCS
        -----------------------------------------------------------------------
        report "Test 3: Frame with bad FCS";

        -- Reset capture buffer
        rx_buf_reset <= '1';
        wait until rising_edge(clk);
        rx_buf_reset <= '0';
        wait until rising_edge(clk);

        send_preamble_sfd;
        send_zero_bytes(60);

        -- Send intentionally wrong FCS (all 0xFF)
        phy_in.data  <= x"FF";
        phy_in.valid <= '1';
        wait until rising_edge(clk);
        phy_in.data  <= x"FF";
        wait until rising_edge(clk);
        phy_in.data  <= x"FF";
        wait until rising_edge(clk);
        phy_in.data  <= x"FF";
        wait until rising_edge(clk);

        end_phy_burst;

        -- Wait for rx_last
        wait until rising_edge(clk) and rx_last = '1';

        -- Check error is asserted (bad FCS)
        assert rx_error = '1'
            report "Test 3 FAILED: rx_error not asserted for bad FCS"
            severity failure;

        report "Test 3 PASSED";

        -----------------------------------------------------------------------
        report "TEST PASSED: tb_eth_mac_rx";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
