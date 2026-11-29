-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_mac_tx.vhd
-- Standard: VHDL-2008
-- Testbench for eth_mac_tx: Ethernet MAC transmit path

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_mac_tx is
end entity tb_eth_mac_tx;

architecture sim of tb_eth_mac_tx is

    constant CLK_PERIOD : time := 10 ns;
    constant DATA_LEN   : natural := 60;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';

    -- TX input (frame data to MAC)
    signal tx_data      : std_logic_vector(7 downto 0) := (others => '0');
    signal tx_valid     : std_logic := '0';
    signal tx_ready     : std_logic;
    signal tx_last      : std_logic := '0';

    -- PHY output (record)
    signal phy_out      : eth_phy_if_tx_t;

    signal done         : boolean := false;

    -- Capture buffer for PHY output
    type byte_array_t is array (natural range <>) of std_logic_vector(7 downto 0);
    signal cap_data     : byte_array_t(0 to 255);
    signal cap_valid    : std_logic_vector(0 to 255);
    signal cap_len      : natural := 0;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT
    u_dut : entity work.eth_mac_tx
        port map (
            clk       => clk,
            rst       => rst,
            tx_data   => tx_data,
            tx_valid  => tx_valid,
            tx_ready  => tx_ready,
            tx_last   => tx_last,
            phy_out   => phy_out
        );

    -- Capture PHY output every cycle (both data and valid flag)
    p_capture : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '0' then
                cap_data(cap_len)  <= phy_out.data;
                if phy_out.valid = '1' then
                    cap_valid(cap_len) <= '1';
                else
                    cap_valid(cap_len) <= '0';
                end if;
                cap_len <= cap_len + 1;
            end if;
        end if;
    end process;

    -- Stimulus
    p_stim : process
        variable idx          : natural;
        variable preamble_ok  : boolean;
        variable sfd_ok       : boolean;
        variable data_ok      : boolean;
        variable fcs_present  : boolean;
        variable ifg_ok       : boolean;
        variable valid_cnt    : natural;
        variable ifg_cnt      : natural;
    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -----------------------------------------------------------------------
        -- Test: Send 60 bytes of data (byte value = index)
        -----------------------------------------------------------------------
        report "Test: Send 60-byte frame, verify PHY output";

        -- Assert tx_valid to trigger frame start; present byte 0
        tx_valid <= '1';
        tx_data  <= x"00";  -- byte 0: accepted when tx_ready goes high
        tx_last  <= '0';

        -- Wait for tx_ready (MAC sends preamble/SFD first)
        -- On this edge, MAC enters ST_DATA and accepts tx_data (byte 0)
        wait until rising_edge(clk) and tx_ready = '1';

        -- Byte 0 was accepted. Send remaining bytes 1..59.
        for i in 1 to DATA_LEN - 1 loop
            tx_data <= std_logic_vector(to_unsigned(i, 8));
            if i = DATA_LEN - 1 then
                tx_last <= '1';
            else
                tx_last <= '0';
            end if;
            wait until rising_edge(clk);
        end loop;

        -- De-assert after last byte accepted
        tx_valid <= '0';
        tx_last  <= '0';
        tx_data  <= (others => '0');

        -- Wait for FCS + IFG to complete
        -- FCS = 4 cycles, IFG = 12 cycles, plus margin
        for i in 0 to 24 loop
            wait until rising_edge(clk);
        end loop;

        -----------------------------------------------------------------------
        -- Verify captured PHY output
        -----------------------------------------------------------------------

        -- Find start of valid output
        idx := 0;
        while idx < cap_len and cap_valid(idx) = '0' loop
            idx := idx + 1;
        end loop;

        assert idx < cap_len
            report "FAILED: No valid PHY output captured"
            severity failure;

        -- 1. Check 7 preamble bytes (0x55)
        preamble_ok := true;
        for i in 0 to 6 loop
            if idx + i >= cap_len then
                preamble_ok := false;
            elsif cap_valid(idx + i) /= '1' then
                preamble_ok := false;
            elsif cap_data(idx + i) /= x"55" then
                preamble_ok := false;
                report "Preamble byte " & integer'image(i) &
                       " = 0x" & to_hstring(cap_data(idx + i)) &
                       ", expected 0x55" severity note;
            end if;
        end loop;
        assert preamble_ok
            report "FAILED: Preamble verification failed"
            severity failure;
        report "  Preamble: 7 x 0x55 OK";
        idx := idx + 7;

        -- 2. Check SFD byte (0xD5)
        sfd_ok := (cap_valid(idx) = '1') and (cap_data(idx) = x"D5");
        assert sfd_ok
            report "FAILED: SFD byte = 0x" & to_hstring(cap_data(idx)) &
                   ", expected 0xD5"
            severity failure;
        report "  SFD: 0xD5 OK";
        idx := idx + 1;

        -- 3. Check 60 data bytes match input (byte value = index)
        data_ok := true;
        for i in 0 to DATA_LEN - 1 loop
            if idx + i >= cap_len then
                data_ok := false;
                report "Data premature end at byte " & integer'image(i)
                    severity note;
            elsif cap_valid(idx + i) /= '1' then
                data_ok := false;
                report "Data byte " & integer'image(i) & " not valid"
                    severity note;
            elsif cap_data(idx + i) /=
                  std_logic_vector(to_unsigned(i, 8)) then
                data_ok := false;
                report "Data byte " & integer'image(i) &
                       " = 0x" & to_hstring(cap_data(idx + i)) &
                       ", expected 0x" &
                       to_hstring(std_logic_vector(to_unsigned(i, 8)))
                    severity note;
            end if;
        end loop;
        assert data_ok
            report "FAILED: Data verification failed"
            severity failure;
        report "  Data: 60 bytes OK";
        idx := idx + DATA_LEN;

        -- 4. Check 4 FCS bytes are present (valid high)
        fcs_present := true;
        for i in 0 to 3 loop
            if idx + i >= cap_len then
                fcs_present := false;
            elsif cap_valid(idx + i) /= '1' then
                fcs_present := false;
            end if;
        end loop;
        assert fcs_present
            report "FAILED: FCS bytes not present"
            severity failure;
        report "  FCS: 4 bytes present OK";
        idx := idx + 4;

        -- 5. Check IFG: at least 12 cycles with phy_valid = 0
        ifg_cnt := 0;
        while idx < cap_len and cap_valid(idx) = '0' loop
            ifg_cnt := ifg_cnt + 1;
            idx := idx + 1;
        end loop;
        ifg_ok := (ifg_cnt >= 12);
        assert ifg_ok
            report "FAILED: IFG only " & integer'image(ifg_cnt) &
                   " cycles, expected >= 12"
            severity failure;
        report "  IFG: " & integer'image(ifg_cnt) & " cycles OK";

        -----------------------------------------------------------------------
        report "TEST PASSED: tb_eth_mac_tx";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
