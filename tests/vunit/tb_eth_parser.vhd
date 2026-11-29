-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_parser.vhd
-- Standard: VHDL-2008
-- Testbench for eth_parser: streaming L2/L3/L4 packet parser

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_parser is
end entity tb_eth_parser;

architecture sim of tb_eth_parser is

    constant CLK_PERIOD : time := 10 ns;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';

    -- DUT input stream (record)
    signal din          : eth_phy_if_rx_t := ETH_PHY_IF_RX_INIT;

    -- DUT output
    signal done_valid   : std_logic;
    signal result       : parse_result_t;

    signal done         : boolean := false;

    -- Frame buffer type for building test packets
    type byte_array_t is array (natural range <>) of std_logic_vector(7 downto 0);

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT instantiation
    u_dut : entity work.eth_parser
        port map (
            clk        => clk,
            rst        => rst,
            din        => din,
            done_valid => done_valid,
            result     => result
        );

    -- Stimulus process
    p_stim : process

        -- Send a frame byte-by-byte. The last byte gets din.last='1'.
        procedure send_frame(frame : byte_array_t) is
        begin
            for i in frame'range loop
                din.data  <= frame(i);
                din.valid <= '1';
                if i = frame'high then
                    din.last <= '1';
                else
                    din.last <= '0';
                end if;
                din.error <= '0';
                wait until rising_edge(clk);
            end loop;
            din.data  <= (others => '0');
            din.valid <= '0';
            din.last  <= '0';
        end procedure;

        -- Wait for done_valid pulse
        procedure wait_done is
        begin
            wait until rising_edge(clk) and done_valid = '1';
        end procedure;

        -----------------------------------------------------------------------
        -- Frame construction helpers
        -----------------------------------------------------------------------

        -- Build Ethernet header (14 bytes): dst_mac(6) + src_mac(6) + ethertype(2)
        -- Returns 14-byte array
        function make_eth_hdr(
            dst   : std_logic_vector(47 downto 0);
            src   : std_logic_vector(47 downto 0);
            etype : std_logic_vector(15 downto 0)
        ) return byte_array_t is
            variable hdr : byte_array_t(0 to 13);
        begin
            hdr( 0) := dst(47 downto 40);
            hdr( 1) := dst(39 downto 32);
            hdr( 2) := dst(31 downto 24);
            hdr( 3) := dst(23 downto 16);
            hdr( 4) := dst(15 downto  8);
            hdr( 5) := dst( 7 downto  0);
            hdr( 6) := src(47 downto 40);
            hdr( 7) := src(39 downto 32);
            hdr( 8) := src(31 downto 24);
            hdr( 9) := src(23 downto 16);
            hdr(10) := src(15 downto  8);
            hdr(11) := src( 7 downto  0);
            hdr(12) := etype(15 downto 8);
            hdr(13) := etype( 7 downto 0);
            return hdr;
        end function;

        -- Build minimal 20-byte IPv4 header
        -- Fields: version=4, IHL=5, total_len, proto, src_ip, dst_ip
        -- Checksum and other fields set to 0 (parser doesn't validate them)
        function make_ipv4_hdr(
            proto  : std_logic_vector(7 downto 0);
            src_ip : std_logic_vector(31 downto 0);
            dst_ip : std_logic_vector(31 downto 0)
        ) return byte_array_t is
            variable hdr : byte_array_t(0 to 19);
        begin
            hdr := (others => x"00");
            -- Byte 0: version=4, IHL=5 => 0x45
            hdr(0) := x"45";
            -- Byte 1: DSCP/ECN = 0
            -- Bytes 2-3: total length (set to 0, parser doesn't use it)
            -- Bytes 4-5: identification
            -- Bytes 6-7: flags/fragment
            -- Byte 8: TTL
            hdr(8) := x"40";
            -- Byte 9: protocol
            hdr(9) := proto;
            -- Bytes 10-11: header checksum (0, not validated)
            -- Bytes 12-15: source IP
            hdr(12) := src_ip(31 downto 24);
            hdr(13) := src_ip(23 downto 16);
            hdr(14) := src_ip(15 downto  8);
            hdr(15) := src_ip( 7 downto  0);
            -- Bytes 16-19: destination IP
            hdr(16) := dst_ip(31 downto 24);
            hdr(17) := dst_ip(23 downto 16);
            hdr(18) := dst_ip(15 downto  8);
            hdr(19) := dst_ip( 7 downto  0);
            return hdr;
        end function;

        -- Build minimal TCP header (20 bytes, but we only need first 4 for ports)
        -- We send 20 bytes so the frame looks realistic
        function make_tcp_hdr(
            src_port : std_logic_vector(15 downto 0);
            dst_port : std_logic_vector(15 downto 0)
        ) return byte_array_t is
            variable hdr : byte_array_t(0 to 19);
        begin
            hdr := (others => x"00");
            hdr(0) := src_port(15 downto 8);
            hdr(1) := src_port( 7 downto 0);
            hdr(2) := dst_port(15 downto 8);
            hdr(3) := dst_port( 7 downto 0);
            -- Byte 12: data offset = 5 (20 bytes) => 0x50
            hdr(12) := x"50";
            return hdr;
        end function;

        -- Build minimal UDP header (8 bytes)
        function make_udp_hdr(
            src_port : std_logic_vector(15 downto 0);
            dst_port : std_logic_vector(15 downto 0)
        ) return byte_array_t is
            variable hdr : byte_array_t(0 to 7);
        begin
            hdr := (others => x"00");
            hdr(0) := src_port(15 downto 8);
            hdr(1) := src_port( 7 downto 0);
            hdr(2) := dst_port(15 downto 8);
            hdr(3) := dst_port( 7 downto 0);
            -- Bytes 4-5: length (set to 8 for header only)
            hdr(5) := x"08";
            return hdr;
        end function;

        -- Concatenate two byte arrays
        function concat(a : byte_array_t; b : byte_array_t) return byte_array_t is
            variable c : byte_array_t(0 to a'length + b'length - 1);
        begin
            for i in a'range loop
                c(i - a'low) := a(i);
            end loop;
            for i in b'range loop
                c(a'length + i - b'low) := b(i);
            end loop;
            return c;
        end function;

        -- Build padding bytes
        function make_padding(n : natural) return byte_array_t is
            variable pad : byte_array_t(0 to n - 1);
        begin
            pad := (others => x"00");
            return pad;
        end function;

        -- Constants for test frames
        constant DST_BCAST  : std_logic_vector(47 downto 0) := x"FFFFFFFFFFFF";
        constant SRC_MAC    : std_logic_vector(47 downto 0) := x"001122334455";
        constant DST_UCAST  : std_logic_vector(47 downto 0) := x"AABBCCDDEEFF";

        constant IP_SRC_1   : std_logic_vector(31 downto 0) := x"C0A80101"; -- 192.168.1.1
        constant IP_DST_1   : std_logic_vector(31 downto 0) := x"0A000001"; -- 10.0.0.1

        constant IP_SRC_2   : std_logic_vector(31 downto 0) := x"AC100A05"; -- 172.16.10.5
        constant IP_DST_2   : std_logic_vector(31 downto 0) := x"08080808"; -- 8.8.8.8

        constant PROTO_TCP  : std_logic_vector(7 downto 0) := x"06";
        constant PROTO_UDP  : std_logic_vector(7 downto 0) := x"11";

        constant ETYPE_IPV4 : std_logic_vector(15 downto 0) := x"0800";
        constant ETYPE_ARP  : std_logic_vector(15 downto 0) := x"0806";
        constant ETYPE_VLAN : std_logic_vector(15 downto 0) := x"8100";

        -- TCP port 1234 = 0x04D2, port 80 = 0x0050
        constant TCP_SPORT  : std_logic_vector(15 downto 0) := x"04D2";
        constant TCP_DPORT  : std_logic_vector(15 downto 0) := x"0050";

        -- UDP port 5000 = 0x1388, port 53 = 0x0035
        constant UDP_SPORT  : std_logic_vector(15 downto 0) := x"1388";
        constant UDP_DPORT  : std_logic_vector(15 downto 0) := x"0035";

    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -----------------------------------------------------------------------
        -- Test 1: IPv4 TCP frame
        -- Ethernet(14) + IPv4(20) + TCP(20) + padding(6) = 60 bytes
        -----------------------------------------------------------------------
        report "Test 1: IPv4 TCP frame";

        send_frame(concat(
            concat(
                concat(
                    make_eth_hdr(DST_BCAST, SRC_MAC, ETYPE_IPV4),
                    make_ipv4_hdr(PROTO_TCP, IP_SRC_1, IP_DST_1)
                ),
                make_tcp_hdr(TCP_SPORT, TCP_DPORT)
            ),
            make_padding(6)
        ));
        wait_done;

        -- Check all result fields
        assert result.valid = '1'
            report "Test 1 FAILED: valid not set"
            severity failure;
        assert result.error = '0'
            report "Test 1 FAILED: error set unexpectedly"
            severity failure;
        assert result.is_ipv4 = '1'
            report "Test 1 FAILED: is_ipv4 not set"
            severity failure;
        assert result.is_ipv6 = '0'
            report "Test 1 FAILED: is_ipv6 set unexpectedly"
            severity failure;
        assert result.is_tcp = '1'
            report "Test 1 FAILED: is_tcp not set"
            severity failure;
        assert result.is_udp = '0'
            report "Test 1 FAILED: is_udp set unexpectedly"
            severity failure;
        assert result.is_arp = '0'
            report "Test 1 FAILED: is_arp set unexpectedly"
            severity failure;
        assert result.has_vlan = '0'
            report "Test 1 FAILED: has_vlan set unexpectedly"
            severity failure;
        assert result.ethertype = ETYPE_IPV4
            report "Test 1 FAILED: ethertype = 0x" & to_hstring(result.ethertype) &
                   ", expected 0x0800"
            severity failure;
        assert result.dst_mac = DST_BCAST
            report "Test 1 FAILED: dst_mac = 0x" & to_hstring(result.dst_mac) &
                   ", expected 0xFFFFFFFFFFFF"
            severity failure;
        assert result.src_mac = SRC_MAC
            report "Test 1 FAILED: src_mac = 0x" & to_hstring(result.src_mac) &
                   ", expected 0x001122334455"
            severity failure;
        assert result.ip_proto = PROTO_TCP
            report "Test 1 FAILED: ip_proto = 0x" & to_hstring(result.ip_proto) &
                   ", expected 0x06"
            severity failure;
        assert result.src_ip(31 downto 0) = IP_SRC_1
            report "Test 1 FAILED: src_ip = 0x" & to_hstring(result.src_ip(31 downto 0)) &
                   ", expected 0xC0A80101"
            severity failure;
        assert result.dst_ip(31 downto 0) = IP_DST_1
            report "Test 1 FAILED: dst_ip = 0x" & to_hstring(result.dst_ip(31 downto 0)) &
                   ", expected 0x0A000001"
            severity failure;
        assert result.src_port = TCP_SPORT
            report "Test 1 FAILED: src_port = 0x" & to_hstring(result.src_port) &
                   ", expected 0x04D2"
            severity failure;
        assert result.dst_port = TCP_DPORT
            report "Test 1 FAILED: dst_port = 0x" & to_hstring(result.dst_port) &
                   ", expected 0x0050"
            severity failure;

        report "Test 1 PASSED";

        -- Inter-test gap
        for i in 0 to 9 loop
            wait until rising_edge(clk);
        end loop;

        -----------------------------------------------------------------------
        -- Test 2: IPv4 UDP frame
        -- Ethernet(14) + IPv4(20) + UDP(8) + padding(18) = 60 bytes
        -----------------------------------------------------------------------
        report "Test 2: IPv4 UDP frame";

        send_frame(concat(
            concat(
                concat(
                    make_eth_hdr(DST_UCAST, SRC_MAC, ETYPE_IPV4),
                    make_ipv4_hdr(PROTO_UDP, IP_SRC_2, IP_DST_2)
                ),
                make_udp_hdr(UDP_SPORT, UDP_DPORT)
            ),
            make_padding(18)
        ));
        wait_done;

        assert result.valid = '1'
            report "Test 2 FAILED: valid not set"
            severity failure;
        assert result.error = '0'
            report "Test 2 FAILED: error set unexpectedly"
            severity failure;
        assert result.is_ipv4 = '1'
            report "Test 2 FAILED: is_ipv4 not set"
            severity failure;
        assert result.is_udp = '1'
            report "Test 2 FAILED: is_udp not set"
            severity failure;
        assert result.is_tcp = '0'
            report "Test 2 FAILED: is_tcp set unexpectedly"
            severity failure;
        assert result.ethertype = ETYPE_IPV4
            report "Test 2 FAILED: ethertype = 0x" & to_hstring(result.ethertype) &
                   ", expected 0x0800"
            severity failure;
        assert result.dst_mac = DST_UCAST
            report "Test 2 FAILED: dst_mac = 0x" & to_hstring(result.dst_mac) &
                   ", expected 0xAABBCCDDEEFF"
            severity failure;
        assert result.src_mac = SRC_MAC
            report "Test 2 FAILED: src_mac = 0x" & to_hstring(result.src_mac) &
                   ", expected 0x001122334455"
            severity failure;
        assert result.ip_proto = PROTO_UDP
            report "Test 2 FAILED: ip_proto = 0x" & to_hstring(result.ip_proto) &
                   ", expected 0x11"
            severity failure;
        assert result.src_ip(31 downto 0) = IP_SRC_2
            report "Test 2 FAILED: src_ip = 0x" & to_hstring(result.src_ip(31 downto 0)) &
                   ", expected 0xAC100A05"
            severity failure;
        assert result.dst_ip(31 downto 0) = IP_DST_2
            report "Test 2 FAILED: dst_ip = 0x" & to_hstring(result.dst_ip(31 downto 0)) &
                   ", expected 0x08080808"
            severity failure;
        assert result.src_port = UDP_SPORT
            report "Test 2 FAILED: src_port = 0x" & to_hstring(result.src_port) &
                   ", expected 0x1388"
            severity failure;
        assert result.dst_port = UDP_DPORT
            report "Test 2 FAILED: dst_port = 0x" & to_hstring(result.dst_port) &
                   ", expected 0x0035"
            severity failure;

        report "Test 2 PASSED";

        -- Inter-test gap
        for i in 0 to 9 loop
            wait until rising_edge(clk);
        end loop;

        -----------------------------------------------------------------------
        -- Test 3: ARP frame
        -- Ethernet(14) + ARP payload(28) + padding(18) = 60 bytes
        -----------------------------------------------------------------------
        report "Test 3: ARP frame";

        send_frame(concat(
            make_eth_hdr(DST_BCAST, SRC_MAC, ETYPE_ARP),
            make_padding(46)
        ));
        wait_done;

        assert result.valid = '1'
            report "Test 3 FAILED: valid not set"
            severity failure;
        assert result.error = '0'
            report "Test 3 FAILED: error set unexpectedly"
            severity failure;
        assert result.is_arp = '1'
            report "Test 3 FAILED: is_arp not set"
            severity failure;
        assert result.is_ipv4 = '0'
            report "Test 3 FAILED: is_ipv4 set unexpectedly"
            severity failure;
        assert result.is_ipv6 = '0'
            report "Test 3 FAILED: is_ipv6 set unexpectedly"
            severity failure;
        assert result.has_vlan = '0'
            report "Test 3 FAILED: has_vlan set unexpectedly"
            severity failure;
        assert result.ethertype = ETYPE_ARP
            report "Test 3 FAILED: ethertype = 0x" & to_hstring(result.ethertype) &
                   ", expected 0x0806"
            severity failure;
        assert result.dst_mac = DST_BCAST
            report "Test 3 FAILED: dst_mac = 0x" & to_hstring(result.dst_mac)
            severity failure;
        assert result.src_mac = SRC_MAC
            report "Test 3 FAILED: src_mac = 0x" & to_hstring(result.src_mac)
            severity failure;

        report "Test 3 PASSED";

        -- Inter-test gap
        for i in 0 to 9 loop
            wait until rising_edge(clk);
        end loop;

        -----------------------------------------------------------------------
        -- Test 4: VLAN-tagged IPv4 TCP frame
        -- Ethernet(14) with ethertype=0x8100
        --   + VLAN TCI(2) = 0x0064
        --   + inner ethertype(2) = 0x0800
        --   + IPv4(20) + TCP(20) + padding(2) = 60 bytes total
        -- Layout: 6(dst) + 6(src) + 2(0x8100) + 2(TCI) + 2(0x0800)
        --         + 20(IPv4) + 20(TCP) + 2(pad) = 60
        -----------------------------------------------------------------------
        report "Test 4: VLAN-tagged IPv4 TCP frame";

        -- Build VLAN frame: 6(dst) + 6(src) + 2(0x8100) + 2(TCI) + 2(0x0800)
        --                 + 20(IPv4) + 20(TCP) + 2(pad) = 60 bytes
        send_frame((
            -- Destination MAC: FF:FF:FF:FF:FF:FF
            0  => x"FF",  1 => x"FF",  2 => x"FF",  3 => x"FF",  4 => x"FF",  5 => x"FF",
            -- Source MAC: 00:11:22:33:44:55
            6  => x"00",  7 => x"11",  8 => x"22",  9 => x"33", 10 => x"44", 11 => x"55",
            -- Ethertype: 0x8100 (VLAN)
            12 => x"81", 13 => x"00",
            -- VLAN TCI: 0x0064 (priority 0, DEI 0, VID 100)
            14 => x"00", 15 => x"64",
            -- Inner ethertype: 0x0800 (IPv4)
            16 => x"08", 17 => x"00",
            -- IPv4 header (20 bytes) starting at byte 18
            18 => x"45", -- version=4, IHL=5
            19 => x"00", -- DSCP/ECN
            20 => x"00", 21 => x"28", -- total length = 40
            22 => x"00", 23 => x"00", -- identification
            24 => x"00", 25 => x"00", -- flags/fragment
            26 => x"40", -- TTL = 64
            27 => x"06", -- protocol = TCP
            28 => x"00", 29 => x"00", -- checksum
            -- src IP: 192.168.1.1
            30 => x"C0", 31 => x"A8", 32 => x"01", 33 => x"01",
            -- dst IP: 10.0.0.1
            34 => x"0A", 35 => x"00", 36 => x"00", 37 => x"01",
            -- TCP header (20 bytes) starting at byte 38
            -- src port: 1234 = 0x04D2
            38 => x"04", 39 => x"D2",
            -- dst port: 80 = 0x0050
            40 => x"00", 41 => x"50",
            -- seq number
            42 => x"00", 43 => x"00", 44 => x"00", 45 => x"01",
            -- ack number
            46 => x"00", 47 => x"00", 48 => x"00", 49 => x"00",
            -- data offset + flags (SYN)
            50 => x"50", 51 => x"02",
            -- window size
            52 => x"FF", 53 => x"FF",
            -- checksum
            54 => x"00", 55 => x"00",
            -- urgent pointer
            56 => x"00", 57 => x"00",
            -- Padding
            58 => x"00", 59 => x"00"
        ));
        wait_done;

        assert result.valid = '1'
            report "Test 4 FAILED: valid not set"
            severity failure;
        assert result.error = '0'
            report "Test 4 FAILED: error set unexpectedly"
            severity failure;
        assert result.has_vlan = '1'
            report "Test 4 FAILED: has_vlan not set"
            severity failure;
        assert result.vlan_tci = x"0064"
            report "Test 4 FAILED: vlan_tci = 0x" & to_hstring(result.vlan_tci) &
                   ", expected 0x0064"
            severity failure;
        -- After VLAN, real ethertype should be 0x0800
        assert result.ethertype = ETYPE_IPV4
            report "Test 4 FAILED: ethertype = 0x" & to_hstring(result.ethertype) &
                   ", expected 0x0800 (inner)"
            severity failure;
        assert result.is_ipv4 = '1'
            report "Test 4 FAILED: is_ipv4 not set"
            severity failure;
        assert result.is_tcp = '1'
            report "Test 4 FAILED: is_tcp not set"
            severity failure;
        assert result.ip_proto = PROTO_TCP
            report "Test 4 FAILED: ip_proto = 0x" & to_hstring(result.ip_proto) &
                   ", expected 0x06"
            severity failure;
        assert result.src_ip(31 downto 0) = IP_SRC_1
            report "Test 4 FAILED: src_ip = 0x" & to_hstring(result.src_ip(31 downto 0)) &
                   ", expected 0xC0A80101"
            severity failure;
        assert result.dst_ip(31 downto 0) = IP_DST_1
            report "Test 4 FAILED: dst_ip = 0x" & to_hstring(result.dst_ip(31 downto 0)) &
                   ", expected 0x0A000001"
            severity failure;
        assert result.src_port = TCP_SPORT
            report "Test 4 FAILED: src_port = 0x" & to_hstring(result.src_port) &
                   ", expected 0x04D2"
            severity failure;
        assert result.dst_port = TCP_DPORT
            report "Test 4 FAILED: dst_port = 0x" & to_hstring(result.dst_port) &
                   ", expected 0x0050"
            severity failure;
        assert result.dst_mac = DST_BCAST
            report "Test 4 FAILED: dst_mac mismatch"
            severity failure;
        assert result.src_mac = SRC_MAC
            report "Test 4 FAILED: src_mac mismatch"
            severity failure;

        report "Test 4 PASSED";

        -----------------------------------------------------------------------
        report "TEST PASSED: tb_eth_parser";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
