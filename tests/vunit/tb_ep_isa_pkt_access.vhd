-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_ep_isa_pkt_access.vhd
-- Standard: VHDL-2008
-- Tests PKT_RD8/16/32 with real packet data through ep_isa_core

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.ep_isa_pkg.all;

entity tb_ep_isa_pkt_access is
end entity tb_ep_isa_pkt_access;

architecture sim of tb_ep_isa_pkt_access is

    constant CLK_PERIOD : time := 10 ns;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';

    signal prog_addr    : std_logic_vector(8 downto 0);
    signal prog_data    : std_logic_vector(63 downto 0);
    signal start        : std_logic := '0';
    signal done_sig     : std_logic;
    signal action_out   : std_logic_vector(7 downto 0);
    signal error_sig    : std_logic;
    signal pkt_addr     : std_logic_vector(10 downto 0);
    signal pkt_data     : std_logic_vector(7 downto 0);

    signal map_lu_out  : map_lu_req_t;
    signal map_lu_in   : map_lu_rsp_t  := MAP_LU_RSP_INIT;
    signal map_upd_out : map_upd_req_t;
    signal map_upd_in  : map_upd_rsp_t := MAP_UPD_RSP_INIT;
    signal map_del_out : map_del_req_t;
    signal map_del_in  : map_del_rsp_t := MAP_DEL_RSP_INIT;
    signal flow_lu_out : flow_lu_req_t;
    signal flow_lu_in  : flow_lu_rsp_t := FLOW_LU_RSP_INIT;

    type prog_mem_t is array (0 to 511) of std_logic_vector(63 downto 0);
    signal prog_mem : prog_mem_t := (others => (others => '0'));

    -- Preloaded Ethernet frame (64 bytes)
    type pkt_mem_t is array (0 to 63) of std_logic_vector(7 downto 0);
    constant PKT_MEM : pkt_mem_t := (
        -- DST MAC (6 bytes)
        x"DE", x"AD", x"BE", x"EF", x"00", x"01",
        -- SRC MAC (6 bytes)
        x"CA", x"FE", x"BA", x"BE", x"00", x"02",
        -- EtherType: IPv4 (bytes 12-13)
        x"08", x"00",
        -- IPv4: Version=4, IHL=5 => 0x45 (byte 14)
        x"45",
        -- TOS (byte 15)
        x"00",
        -- Total Length = 46 (bytes 16-17)
        x"00", x"2E",
        -- Identification (bytes 18-19)
        x"12", x"34",
        -- Flags + Fragment Offset (bytes 20-21)
        x"00", x"00",
        -- TTL (byte 22)
        x"40",
        -- Protocol: TCP = 6 (byte 23)
        x"06",
        -- Header Checksum (bytes 24-25)
        x"00", x"00",
        -- Src IP: 192.168.1.100 (bytes 26-29)
        x"C0", x"A8", x"01", x"64",
        -- Dst IP: 10.0.0.1 (bytes 30-33)
        x"0A", x"00", x"00", x"01",
        -- TCP Src Port: 12345 (bytes 34-35)
        x"30", x"39",
        -- TCP Dst Port: 80 (bytes 36-37)
        x"00", x"50",
        -- TCP Seq Number (bytes 38-41)
        x"00", x"00", x"00", x"01",
        -- TCP Ack Number (bytes 42-45)
        x"00", x"00", x"00", x"00",
        -- TCP Data Offset=5, Flags=SYN (bytes 46-47)
        x"50", x"02",
        -- TCP Window Size (bytes 48-49)
        x"FF", x"FF",
        -- TCP Checksum (bytes 50-51)
        x"00", x"00",
        -- TCP Urgent Pointer (bytes 52-53)
        x"00", x"00",
        -- Padding (bytes 54-63)
        x"AA", x"BB", x"CC", x"DD",
        x"EE", x"FF", x"11", x"22",
        x"33", x"44"
    );

    signal sim_done : boolean := false;
    constant MAX_WAIT_CYCLES : natural := 2000;

begin

    clk <= not clk after CLK_PERIOD / 2 when not sim_done else '0';
    prog_data <= prog_mem(to_integer(unsigned(prog_addr)));

    -- Packet memory: combinational read
    pkt_data <= PKT_MEM(to_integer(unsigned(pkt_addr(5 downto 0))))
                when to_integer(unsigned(pkt_addr)) < 64
                else x"00";

    u_dut : entity work.ep_isa_core
        port map (
            clk         => clk,
            rst         => rst,
            prog_addr   => prog_addr,
            prog_data   => prog_data,
            start       => start,
            done        => done_sig,
            action_out  => action_out,
            error       => error_sig,
            pkt_addr    => pkt_addr,
            pkt_data    => pkt_data,
            map_lu_out  => map_lu_out,
            map_lu_in   => map_lu_in,
            map_upd_out => map_upd_out,
            map_upd_in  => map_upd_in,
            map_del_out => map_del_out,
            map_del_in  => map_del_in,
            flow_lu_out => flow_lu_out,
            flow_lu_in  => flow_lu_in
        );

    p_stim : process
        variable wait_cnt : natural;

        procedure wait_for_done is
        begin
            wait_cnt := 0;
            while done_sig /= '1' loop
                wait until rising_edge(clk);
                wait_cnt := wait_cnt + 1;
                assert wait_cnt < MAX_WAIT_CYCLES
                    report "TIMEOUT: core did not assert done"
                    severity failure;
            end loop;
        end procedure;

        procedure run_test is
        begin
            wait until rising_edge(clk);
            start <= '1';
            wait until rising_edge(clk);
            start <= '0';
            wait_for_done;
        end procedure;

    begin
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: PKT_RD8 byte 0 (DST MAC first byte = 0xDE)
        ---------------------------------------------------------------
        report "Test 1: PKT_RD8 byte 0";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"00000000");  -- r1 = offset 0
        prog_mem(1) <= ep_make_insn(OP_PKT_RD8, 0, 1, 0, x"00000000");  -- r0 = pkt[0]
        prog_mem(2) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;

        assert error_sig = '0'
            report "Test 1 FAILED: error" severity failure;
        assert action_out = x"DE"
            report "Test 1 FAILED: expected 0xDE, got 0x" & to_hstring(action_out)
            severity failure;
        report "Test 1 PASSED: PKT_RD8 byte 0 = 0xDE";
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 2: PKT_RD8 byte 12 (ethertype hi = 0x08)
        ---------------------------------------------------------------
        report "Test 2: PKT_RD8 byte 12";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"0000000C");  -- r1 = 12
        prog_mem(1) <= ep_make_insn(OP_PKT_RD8, 0, 1, 0, x"00000000");
        prog_mem(2) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;

        assert error_sig = '0'
            report "Test 2 FAILED: error" severity failure;
        assert action_out = x"08"
            report "Test 2 FAILED: expected 0x08, got 0x" & to_hstring(action_out)
            severity failure;
        report "Test 2 PASSED: PKT_RD8 byte 12 = 0x08";
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 3: PKT_RD16 bytes 12-13 (ethertype = 0x0800)
        -- action_out = r0(7:0) = low byte of 0x0800 = 0x00
        -- But we can verify by reading into r3, then extracting low byte
        -- Actually: r0 gets the full 16-bit value 0x0800 as 0x00000800
        -- action_out = r0(7:0) = 0x00. Let's use r3 to hold the value
        -- and shift right to get the high byte into action_out.
        ---------------------------------------------------------------
        report "Test 3: PKT_RD16 bytes 12-13";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"0000000C");  -- r1 = 12
        prog_mem(1) <= ep_make_insn(OP_PKT_RD16, 3, 1, 0, x"00000000");  -- r3 = pkt16[12] = 0x0800
        -- Verify high byte: r0 = r3 >> 8 = 0x08
        prog_mem(2) <= ep_make_insn(OP_LDI, 4, 0, 0, x"00000008");  -- r4 = 8
        prog_mem(3) <= ep_make_insn(OP_SHR, 0, 3, 4, x"00000000");  -- r0 = r3 >> 8 = 0x08
        prog_mem(4) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;

        assert error_sig = '0'
            report "Test 3 FAILED: error" severity failure;
        assert action_out = x"08"
            report "Test 3 FAILED: expected 0x08 (high byte of 0x0800), got 0x" &
                   to_hstring(action_out)
            severity failure;
        report "Test 3 PASSED: PKT_RD16 bytes 12-13 high byte = 0x08";
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 4: PKT_RD32 bytes 26-29 (src IP = 0xC0A80164)
        -- action_out = r0(7:0) = 0x64
        ---------------------------------------------------------------
        report "Test 4: PKT_RD32 bytes 26-29";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"0000001A");  -- r1 = 26
        prog_mem(1) <= ep_make_insn(OP_PKT_RD32, 0, 1, 0, x"00000000");  -- r0 = pkt32[26]
        prog_mem(2) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;

        assert error_sig = '0'
            report "Test 4 FAILED: error" severity failure;
        assert action_out = x"64"
            report "Test 4 FAILED: expected 0x64 (low byte of 0xC0A80164), got 0x" &
                   to_hstring(action_out)
            severity failure;
        report "Test 4 PASSED: PKT_RD32 bytes 26-29 low byte = 0x64";
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 5: Sequential reads - verify PKT_RD32 high byte
        -- Read src IP into r3, shift right 24 to get 0xC0
        ---------------------------------------------------------------
        report "Test 5: Sequential reads (PKT_RD32 verify high byte)";
        prog_mem <= (others => (others => '0'));
        prog_mem(0) <= ep_make_insn(OP_LDI, 1, 0, 0, x"0000001A");  -- r1 = 26
        prog_mem(1) <= ep_make_insn(OP_PKT_RD32, 3, 1, 0, x"00000000");  -- r3 = 0xC0A80164
        prog_mem(2) <= ep_make_insn(OP_LDI, 4, 0, 0, x"00000018");  -- r4 = 24
        prog_mem(3) <= ep_make_insn(OP_SHR, 0, 3, 4, x"00000000");  -- r0 = r3 >> 24 = 0xC0
        prog_mem(4) <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000000");
        run_test;

        assert error_sig = '0'
            report "Test 5 FAILED: error" severity failure;
        assert action_out = x"C0"
            report "Test 5 FAILED: expected 0xC0, got 0x" & to_hstring(action_out)
            severity failure;
        report "Test 5 PASSED: PKT_RD32 high byte = 0xC0";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_ep_isa_pkt_access";
        sim_done <= true;
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
