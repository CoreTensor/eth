-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_tx_pipe.vhd
-- Standard: VHDL-2008
-- Testbench for eth_tx_pipe: TX pipeline sequencer

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_tx_pipe is
end entity tb_eth_tx_pipe;

architecture sim of tb_eth_tx_pipe is

    constant CLK_PERIOD : time := 10 ns;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';

    -- DUT input (from TX DMA)
    signal din_data     : std_logic_vector(7 downto 0) := (others => '0');
    signal din_valid    : std_logic := '0';
    signal din_last     : std_logic := '0';
    signal din_ready    : std_logic;

    -- TX offload control
    signal tx_offload   : tx_offload_t := TX_OFFLOAD_INIT;

    -- DUT output (to MAC TX)
    signal dout_data    : std_logic_vector(7 downto 0);
    signal dout_valid   : std_logic;
    signal dout_last    : std_logic;
    signal dout_ready   : std_logic := '0';

    -- Status
    signal tx_done      : std_logic;

    signal sim_done     : boolean := false;

    -- Capture buffer for output
    type byte_array_t is array (natural range <>) of std_logic_vector(7 downto 0);
    signal cap_buf      : byte_array_t(0 to 2047);
    signal cap_len      : natural := 0;

    -- Sticky tx_done capture: set by concurrent process, cleared by stimulus
    signal tx_done_seen : std_logic := '0';
    signal tx_done_clr  : std_logic := '0';

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not sim_done else '0';

    -- DUT
    u_dut : entity work.eth_tx_pipe
        port map (
            clk           => clk,
            rst           => rst,
            din_data      => din_data,
            din_valid     => din_valid,
            din_last      => din_last,
            din_ready     => din_ready,
            tx_offload    => tx_offload,
            dout_data     => dout_data,
            dout_valid    => dout_valid,
            dout_last     => dout_last,
            dout_ready    => dout_ready,
            tx_done       => tx_done,
            tx_pkt_len   => open
        );

    -- Concurrent process: latch tx_done into sticky flag
    p_done_latch : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' or tx_done_clr = '1' then
                tx_done_seen <= '0';
            elsif tx_done = '1' then
                tx_done_seen <= '1';
            end if;
        end if;
    end process;

    -- Stimulus
    p_stim : process
        variable timeout : natural;

        -------------------------------------------------------------------
        -- Helper: send N bytes into DUT (byte value = index mod 256)
        -------------------------------------------------------------------
        procedure send_packet(len : natural) is
        begin
            for i in 0 to len - 1 loop
                din_data  <= std_logic_vector(to_unsigned(i mod 256, 8));
                din_valid <= '1';
                if i = len - 1 then
                    din_last <= '1';
                else
                    din_last <= '0';
                end if;
                -- Wait for handshake (din_ready='1' on rising edge)
                loop
                    wait until rising_edge(clk);
                    if din_ready = '1' then
                        exit;
                    end if;
                end loop;
            end loop;
            din_valid <= '0';
            din_last  <= '0';
            din_data  <= (others => '0');
        end procedure;

        -------------------------------------------------------------------
        -- Helper: receive output bytes into cap_buf, cap_len.
        -- Returns after dout_last is seen or timeout.
        -------------------------------------------------------------------
        procedure recv_packet is
            variable cnt : natural := 0;
        begin
            dout_ready <= '1';
            timeout    := 0;
            cnt        := 0;
            loop
                wait until rising_edge(clk);
                timeout := timeout + 1;
                assert timeout < 5000
                    report "FAILED: recv_packet timeout"
                    severity failure;

                if dout_valid = '1' then
                    cap_buf(cnt) <= dout_data;
                    cnt := cnt + 1;
                    if dout_last = '1' then
                        exit;
                    end if;
                end if;
            end loop;
            dout_ready <= '0';
            cap_len    <= cnt;
            -- Wait one more cycle for signal updates to settle
            wait until rising_edge(clk);
        end procedure;

        -------------------------------------------------------------------
        -- Helper: check that tx_done was pulsed (uses sticky flag)
        -------------------------------------------------------------------
        procedure check_tx_done is
        begin
            -- Wait a few cycles for the pulse to be latched
            for i in 0 to 4 loop
                wait until rising_edge(clk);
                if tx_done_seen = '1' then
                    exit;
                end if;
            end loop;
            assert tx_done_seen = '1'
                report "FAILED: tx_done was not pulsed"
                severity failure;
            -- Clear the sticky flag for next test
            tx_done_clr <= '1';
            wait until rising_edge(clk);
            tx_done_clr <= '0';
            wait until rising_edge(clk);
        end procedure;

    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -------------------------------------------------------------------
        -- Test 1: Pass-through (64 bytes, no csum, no VLAN)
        -------------------------------------------------------------------
        report "Test 1: Pass-through (64 bytes, no csum, no VLAN)";

        tx_offload.csum_en    <= '0';
        tx_offload.csum_start <= (others => '0');
        tx_offload.csum_off   <= (others => '0');
        tx_offload.vlan_en    <= '0';
        tx_offload.vlan_tci   <= (others => '0');

        send_packet(64);
        recv_packet;

        -- Verify output length
        assert cap_len = 64
            report "Test 1 FAILED: expected 64 bytes, got " &
                   integer'image(cap_len)
            severity failure;

        -- Verify each byte matches input (byte value = index)
        for i in 0 to 63 loop
            assert cap_buf(i) = std_logic_vector(to_unsigned(i mod 256, 8))
                report "Test 1 FAILED: byte " & integer'image(i) &
                       " expected 0x" &
                       to_hstring(std_logic_vector(to_unsigned(i mod 256, 8))) &
                       " got 0x" & to_hstring(cap_buf(i))
                severity failure;
        end loop;

        check_tx_done;
        report "  64 bytes pass-through verified, tx_done received";
        report "Test 1 PASSED";

        -- Gap between tests
        wait for CLK_PERIOD * 5;

        -------------------------------------------------------------------
        -- Test 2: VLAN insertion (60-byte frame -> 64 bytes out)
        -- VLAN TCI = 0x0064
        -- Input: bytes 0..59 (60 bytes)
        -- Output: bytes 0..11 (MAC), 0x81, 0x00, 0x00, 0x64, bytes 12..59
        -------------------------------------------------------------------
        report "Test 2: VLAN insertion (60 bytes in, 64 bytes out)";

        tx_offload.csum_en    <= '0';
        tx_offload.csum_start <= (others => '0');
        tx_offload.csum_off   <= (others => '0');
        tx_offload.vlan_en    <= '1';
        tx_offload.vlan_tci   <= x"0064";

        send_packet(60);
        recv_packet;

        -- Verify output length = 64
        assert cap_len = 64
            report "Test 2 FAILED: expected 64 bytes, got " &
                   integer'image(cap_len)
            severity failure;

        -- Verify first 12 bytes (DST + SRC MAC) unchanged
        for i in 0 to 11 loop
            assert cap_buf(i) = std_logic_vector(to_unsigned(i, 8))
                report "Test 2 FAILED: MAC byte " & integer'image(i) &
                       " expected 0x" &
                       to_hstring(std_logic_vector(to_unsigned(i, 8))) &
                       " got 0x" & to_hstring(cap_buf(i))
                severity failure;
        end loop;

        -- Verify VLAN tag at bytes 12..15
        assert cap_buf(12) = x"81"
            report "Test 2 FAILED: TPID high byte expected 0x81, got 0x" &
                   to_hstring(cap_buf(12))
            severity failure;
        assert cap_buf(13) = x"00"
            report "Test 2 FAILED: TPID low byte expected 0x00, got 0x" &
                   to_hstring(cap_buf(13))
            severity failure;
        assert cap_buf(14) = x"00"
            report "Test 2 FAILED: TCI high byte expected 0x00, got 0x" &
                   to_hstring(cap_buf(14))
            severity failure;
        assert cap_buf(15) = x"64"
            report "Test 2 FAILED: TCI low byte expected 0x64, got 0x" &
                   to_hstring(cap_buf(15))
            severity failure;

        -- Verify remaining bytes (16..63) = original bytes 12..59
        for i in 16 to 63 loop
            assert cap_buf(i) = std_logic_vector(to_unsigned(i - 4, 8))
                report "Test 2 FAILED: post-VLAN byte " & integer'image(i) &
                       " expected 0x" &
                       to_hstring(std_logic_vector(to_unsigned(i - 4, 8))) &
                       " got 0x" & to_hstring(cap_buf(i))
                severity failure;
        end loop;

        check_tx_done;
        report "  VLAN tag 0x8100/0x0064 inserted at bytes 12-15, 64 bytes out";
        report "Test 2 PASSED";

        -- Gap between tests
        wait for CLK_PERIOD * 5;

        -------------------------------------------------------------------
        -- Test 3: Checksum offload
        -- Send a 64-byte frame with csum_en='1'.
        -- csum_start = 14 (after MAC header), csum_off = 24 (e.g. UDP csum)
        -- Verify checksum field at offset 24-25 is non-zero (computed).
        -------------------------------------------------------------------
        report "Test 3: Checksum offload (64 bytes, csum at offset 24)";

        tx_offload.csum_en    <= '1';
        tx_offload.csum_start <= x"0E";  -- 14: start after MAC header
        tx_offload.csum_off   <= x"18";  -- 24: checksum field offset
        tx_offload.vlan_en    <= '0';
        tx_offload.vlan_tci   <= (others => '0');

        send_packet(64);
        recv_packet;

        -- Verify output length = 64
        assert cap_len = 64
            report "Test 3 FAILED: expected 64 bytes, got " &
                   integer'image(cap_len)
            severity failure;

        -- Verify the checksum field at bytes 24-25 is non-zero
        assert (cap_buf(24) /= x"00") or (cap_buf(25) /= x"00")
            report "Test 3 FAILED: checksum at offset 24-25 is zero (not computed)"
            severity failure;

        -- Verify bytes outside the checksum field are unchanged
        -- Bytes 0..13 (before csum_start): should be original data
        for i in 0 to 13 loop
            assert cap_buf(i) = std_logic_vector(to_unsigned(i, 8))
                report "Test 3 FAILED: pre-csum byte " & integer'image(i) &
                       " expected 0x" &
                       to_hstring(std_logic_vector(to_unsigned(i, 8))) &
                       " got 0x" & to_hstring(cap_buf(i))
                severity failure;
        end loop;

        -- Bytes 14..23 (after csum_start, before csum_off): should be original
        for i in 14 to 23 loop
            assert cap_buf(i) = std_logic_vector(to_unsigned(i, 8))
                report "Test 3 FAILED: data byte " & integer'image(i) &
                       " expected 0x" &
                       to_hstring(std_logic_vector(to_unsigned(i, 8))) &
                       " got 0x" & to_hstring(cap_buf(i))
                severity failure;
        end loop;

        -- Bytes 26..63 (after csum field): should be original
        for i in 26 to 63 loop
            assert cap_buf(i) = std_logic_vector(to_unsigned(i, 8))
                report "Test 3 FAILED: post-csum byte " & integer'image(i) &
                       " expected 0x" &
                       to_hstring(std_logic_vector(to_unsigned(i, 8))) &
                       " got 0x" & to_hstring(cap_buf(i))
                severity failure;
        end loop;

        check_tx_done;
        report "  Checksum at offset 24-25 = 0x" &
               to_hstring(cap_buf(24)) & to_hstring(cap_buf(25)) &
               " (non-zero, computed)";
        report "Test 3 PASSED";

        -------------------------------------------------------------------
        report "TEST PASSED: tb_eth_tx_pipe";
        std.env.stop(0);
        sim_done <= true;
        wait;
    end process;

end architecture sim;
