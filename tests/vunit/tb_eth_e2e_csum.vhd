-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_e2e_csum.vhd
-- Standard: VHDL-2008
-- E2E tests for RX checksum validation: good/bad IP, good/bad TCP/UDP, ARP

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;
use work.eth_regs_pkg.all;

entity tb_eth_e2e_csum is
end entity tb_eth_e2e_csum;

architecture sim of tb_eth_e2e_csum is

    constant CLK_PERIOD : time := 10 ns;

    signal clk  : std_logic := '0';
    signal rst  : std_logic := '1';
    signal done : boolean   := false;

    -- MAC RX ports
    signal phy_rx_in     : eth_phy_if_rx_t := ETH_PHY_IF_RX_INIT;

    signal mac_rx_data   : std_logic_vector(7 downto 0);
    signal mac_rx_valid  : std_logic;
    signal mac_rx_last   : std_logic;
    signal mac_rx_error  : std_logic;
    signal mac_rx_vlan_detect : std_logic;
    signal mac_rx_vlan_tci   : std_logic_vector(15 downto 0);
    signal mac_rx_frame_len  : std_logic_vector(15 downto 0);

    -- Bridge signals
    signal pbuf_wr_data  : std_logic_vector(7 downto 0);
    signal pbuf_wr_valid : std_logic;
    signal pbuf_wr_last  : std_logic;
    signal pbuf_wr_error : std_logic;

    -- Packet buffer RX
    signal pbuf_rd_data  : std_logic_vector(7 downto 0);
    signal pbuf_rd_valid : std_logic;
    signal pbuf_rd_last  : std_logic;
    signal pbuf_rd_ready : std_logic;
    signal pbuf_frame_cnt: std_logic_vector(7 downto 0);
    signal pbuf_overflow : std_logic;
    signal pbuf_drop_cnt : std_logic_vector(15 downto 0);

    -- RX pipe
    signal rxp_out_valid  : std_logic;
    signal rxp_out_queue  : std_logic_vector(2 downto 0);
    signal rxp_out_action : std_logic_vector(7 downto 0);
    signal rxp_out_pkt_len: std_logic_vector(15 downto 0);
    signal rxp_out_ack    : std_logic := '0';
    signal rxp_parse_done : std_logic;
    signal rxp_parse_result : parse_result_t;
    signal rxp_csum_flags : std_logic_vector(7 downto 0);

    signal rss_key   : std_logic_vector(319 downto 0) := (others => '0');
    signal rss_indir : std_logic_vector(255 downto 0) := (others => '0');

    -- Flow table interface
    signal flow_lu_in     : flow_lu_rsp_t := FLOW_LU_RSP_INIT;
    signal flow_lu_out    : flow_lu_req_t;

    -- CRC helper
    signal crc_h_din     : std_logic_vector(7 downto 0) := (others => '0');
    signal crc_h_dv      : std_logic := '0';
    signal crc_h_init    : std_logic := '0';
    signal crc_h_out     : std_logic_vector(31 downto 0);
    signal crc_h_match   : std_logic;

    type byte_array_t is array (natural range <>) of std_logic_vector(7 downto 0);

    procedure send_byte(
        signal   s_phy   : out eth_phy_if_rx_t;
        constant d       : in  std_logic_vector(7 downto 0);
        signal   s_clk   : in  std_logic
    ) is
    begin
        s_phy.data  <= d;
        s_phy.valid <= '1';
        wait until rising_edge(s_clk);
    end procedure;

    procedure send_preamble_sfd(
        signal   s_phy   : out eth_phy_if_rx_t;
        signal   s_clk   : in  std_logic
    ) is
    begin
        for i in 0 to 6 loop
            send_byte(s_phy, x"55", s_clk);
        end loop;
        send_byte(s_phy, x"D5", s_clk);
    end procedure;

    -- Compute ones' complement checksum over a byte array
    function compute_ip_csum(hdr : byte_array_t) return std_logic_vector is
        variable acc : unsigned(31 downto 0) := (others => '0');
        variable fold : unsigned(31 downto 0);
        variable i : natural := 0;
    begin
        while i < hdr'length loop
            if i + 1 < hdr'length then
                acc := acc + resize(unsigned(hdr(hdr'low + i)) & unsigned(hdr(hdr'low + i + 1)), 32);
            else
                acc := acc + resize(unsigned(hdr(hdr'low + i)) & to_unsigned(0, 8), 32);
            end if;
            i := i + 2;
        end loop;
        -- First fold
        fold := resize(acc(15 downto 0), 32) + resize(acc(31 downto 16), 32);
        -- Second fold
        fold := resize(fold(15 downto 0), 32) + resize(fold(31 downto 16), 32);
        return not std_logic_vector(fold(15 downto 0));
    end function;

    -- Compute L4 checksum with pseudo-header
    function compute_l4_csum(
        src_ip   : std_logic_vector(31 downto 0);
        dst_ip   : std_logic_vector(31 downto 0);
        proto    : std_logic_vector(7 downto 0);
        l4_data  : byte_array_t
    ) return std_logic_vector is
        variable acc  : unsigned(31 downto 0) := (others => '0');
        variable fold : unsigned(31 downto 0);
        variable i    : natural := 0;
        variable l4_len : unsigned(15 downto 0);
    begin
        l4_len := to_unsigned(l4_data'length, 16);
        -- Pseudo-header
        acc := acc + resize(unsigned(src_ip(31 downto 16)), 32);
        acc := acc + resize(unsigned(src_ip(15 downto 0)), 32);
        acc := acc + resize(unsigned(dst_ip(31 downto 16)), 32);
        acc := acc + resize(unsigned(dst_ip(15 downto 0)), 32);
        acc := acc + resize(unsigned(proto), 32);
        acc := acc + resize(l4_len, 32);
        -- L4 data
        while i < l4_data'length loop
            if i + 1 < l4_data'length then
                acc := acc + resize(unsigned(l4_data(l4_data'low + i)) &
                                    unsigned(l4_data(l4_data'low + i + 1)), 32);
            else
                acc := acc + resize(unsigned(l4_data(l4_data'low + i)) &
                                    to_unsigned(0, 8), 32);
            end if;
            i := i + 2;
        end loop;
        -- Fold
        fold := resize(acc(15 downto 0), 32) + resize(acc(31 downto 16), 32);
        fold := resize(fold(15 downto 0), 32) + resize(fold(31 downto 16), 32);
        return not std_logic_vector(fold(15 downto 0));
    end function;

begin

    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- MAC RX -> pkt_buf bridge
    -- MAC RX now emits rx_valid + rx_last on the same beat (proper AXI-stream).
    -- Simple 1-cycle register bridge to pkt_buf.
    p_rx_bridge : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                pbuf_wr_data  <= (others => '0');
                pbuf_wr_valid <= '0';
                pbuf_wr_last  <= '0';
                pbuf_wr_error <= '0';
            else
                pbuf_wr_data  <= mac_rx_data;
                pbuf_wr_valid <= mac_rx_valid;
                pbuf_wr_last  <= mac_rx_valid and mac_rx_last;
                pbuf_wr_error <= mac_rx_error;
            end if;
        end if;
    end process;

    -- Flow table stub: always miss
    p_flow_emu : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                flow_lu_in <= FLOW_LU_RSP_INIT;
            else
                if flow_lu_out.valid = '1' then
                    flow_lu_in.done <= '1'; flow_lu_in.hit <= '0';
                    flow_lu_in.action <= (others => '0');
                else
                    flow_lu_in.done <= '0';
                end if;
            end if;
        end if;
    end process;

    -- DUT instances
    u_mac_rx : entity work.eth_mac_rx
        port map (
            clk => clk, rst => rst, phy_in => phy_rx_in,
            rx_data => mac_rx_data, rx_valid => mac_rx_valid,
            rx_last => mac_rx_last,
            rx_error => mac_rx_error, vlan_detect => mac_rx_vlan_detect,
            vlan_tci => mac_rx_vlan_tci, frame_len => mac_rx_frame_len
        );

    u_pkt_buf_rx : entity work.eth_pkt_buf_rx
        generic map (G_DEPTH_LOG2 => 11)
        port map (
            clk => clk, rst => rst,
            wr_data => pbuf_wr_data, wr_valid => pbuf_wr_valid,
            wr_last => pbuf_wr_last, wr_error => pbuf_wr_error,
            rd_data => pbuf_rd_data, rd_valid => pbuf_rd_valid,
            rd_last => pbuf_rd_last, rd_ready => pbuf_rd_ready,
            dma_rd_data => open, dma_rd_valid => open,
            dma_rd_last => open, dma_rd_ready => '1',
            frame_count => pbuf_frame_cnt, overflow => pbuf_overflow,
            drop_count => pbuf_drop_cnt
        );

    u_rx_pipe : entity work.eth_rx_pipe
        port map (
            clk => clk, rst => rst,
            pkt_data => pbuf_rd_data, pkt_valid => pbuf_rd_valid,
            pkt_last => pbuf_rd_last, pkt_ready => pbuf_rd_ready,
            out_valid => rxp_out_valid, out_queue => rxp_out_queue,
            out_action => rxp_out_action, out_pkt_len => rxp_out_pkt_len,
            out_ack => rxp_out_ack, parse_done => rxp_parse_done,
            parse_result => rxp_parse_result,
            rss_key => rss_key, rss_indir => rss_indir,
            flow_lu_in => flow_lu_in, flow_lu_out => flow_lu_out,
            out_rss_hash => open, out_vlan_tci => open,
            out_csum_flags => rxp_csum_flags,
            episa_start => open, episa_done => '0',
            episa_action => (others => '0'), episa_error => '0'
        );

    u_crc_helper : entity work.eth_crc32
        port map (
            clk => clk, rst => rst,
            data_in => crc_h_din, data_valid => crc_h_dv,
            crc_init => crc_h_init, crc_out => crc_h_out,
            crc_match => crc_h_match
        );

    p_stimulus : process

        variable crc_val : std_logic_vector(31 downto 0);

        procedure send_frame_with_fcs(f : byte_array_t) is
        begin
            crc_h_init <= '1';
            wait until rising_edge(clk);
            crc_h_init <= '0';
            wait until rising_edge(clk);
            for i in f'range loop
                crc_h_din <= f(i);
                crc_h_dv  <= '1';
                wait until rising_edge(clk);
            end loop;
            crc_h_dv <= '0';
            wait until rising_edge(clk);
            crc_val := crc_h_out;

            send_preamble_sfd(phy_rx_in, clk);
            for i in f'range loop
                send_byte(phy_rx_in, f(i), clk);
            end loop;
            send_byte(phy_rx_in, crc_val(7 downto 0), clk);
            send_byte(phy_rx_in, crc_val(15 downto 8), clk);
            send_byte(phy_rx_in, crc_val(23 downto 16), clk);
            send_byte(phy_rx_in, crc_val(31 downto 24), clk);
            phy_rx_in.data  <= (others => '0');
            phy_rx_in.valid <= '0';
            wait until rising_edge(clk);
        end procedure;

        procedure wait_rx_output is
        begin
            for i in 0 to 1000 loop
                if rxp_out_valid = '1' then exit; end if;
                wait until rising_edge(clk);
            end loop;
        end procedure;

        procedure ack_rx is
        begin
            rxp_out_ack <= '1';
            wait until rising_edge(clk);
            rxp_out_ack <= '0';
            for i in 0 to 9 loop wait until rising_edge(clk); end loop;
        end procedure;

        -- IP header constants
        constant SRC_IP : std_logic_vector(31 downto 0) := x"C0A80164";
        constant DST_IP : std_logic_vector(31 downto 0) := x"0A000001";

        -- Build a 60-byte IPv4/TCP frame with correct checksums
        -- Eth(14) + IP(20) + TCP(20) + payload(6) = 60
        function make_ipv4_tcp_frame return byte_array_t is
            variable frame : byte_array_t(0 to 59);
            variable ip_hdr : byte_array_t(0 to 19);
            variable tcp_data : byte_array_t(0 to 25); -- TCP hdr(20) + payload(6)
            variable ip_csum : std_logic_vector(15 downto 0);
            variable tcp_csum : std_logic_vector(15 downto 0);
        begin
            -- Ethernet header: dst(6) + src(6) + ethertype(2)
            frame(0)  := x"DE"; frame(1)  := x"AD"; frame(2)  := x"BE";
            frame(3)  := x"EF"; frame(4)  := x"00"; frame(5)  := x"01";
            frame(6)  := x"CA"; frame(7)  := x"FE"; frame(8)  := x"BA";
            frame(9)  := x"BE"; frame(10) := x"00"; frame(11) := x"02";
            frame(12) := x"08"; frame(13) := x"00";

            -- IPv4 header (20 bytes)
            -- Version=4, IHL=5
            ip_hdr(0)  := x"45";
            -- TOS
            ip_hdr(1)  := x"00";
            -- Total length = 46 (20 IP + 20 TCP + 6 payload)
            ip_hdr(2)  := x"00"; ip_hdr(3)  := x"2E";
            -- ID
            ip_hdr(4)  := x"12"; ip_hdr(5)  := x"34";
            -- Flags + Fragment
            ip_hdr(6)  := x"00"; ip_hdr(7)  := x"00";
            -- TTL
            ip_hdr(8)  := x"40";
            -- Protocol = TCP(6)
            ip_hdr(9)  := x"06";
            -- Checksum placeholder (compute later)
            ip_hdr(10) := x"00"; ip_hdr(11) := x"00";
            -- Source IP
            ip_hdr(12) := SRC_IP(31 downto 24); ip_hdr(13) := SRC_IP(23 downto 16);
            ip_hdr(14) := SRC_IP(15 downto 8);  ip_hdr(15) := SRC_IP(7 downto 0);
            -- Dest IP
            ip_hdr(16) := DST_IP(31 downto 24); ip_hdr(17) := DST_IP(23 downto 16);
            ip_hdr(18) := DST_IP(15 downto 8);  ip_hdr(19) := DST_IP(7 downto 0);

            -- Compute IP checksum
            ip_csum := compute_ip_csum(ip_hdr);
            ip_hdr(10) := ip_csum(15 downto 8);
            ip_hdr(11) := ip_csum(7 downto 0);

            -- Copy IP header to frame
            for i in 0 to 19 loop
                frame(14 + i) := ip_hdr(i);
            end loop;

            -- TCP header (20 bytes) + payload (6 bytes)
            -- Src port: 12345
            tcp_data(0)  := x"30"; tcp_data(1)  := x"39";
            -- Dst port: 80
            tcp_data(2)  := x"00"; tcp_data(3)  := x"50";
            -- Seq number
            tcp_data(4)  := x"00"; tcp_data(5)  := x"00";
            tcp_data(6)  := x"00"; tcp_data(7)  := x"01";
            -- Ack number
            tcp_data(8)  := x"00"; tcp_data(9)  := x"00";
            tcp_data(10) := x"00"; tcp_data(11) := x"00";
            -- Data offset=5, flags=SYN
            tcp_data(12) := x"50"; tcp_data(13) := x"02";
            -- Window
            tcp_data(14) := x"FF"; tcp_data(15) := x"FF";
            -- Checksum placeholder
            tcp_data(16) := x"00"; tcp_data(17) := x"00";
            -- Urgent
            tcp_data(18) := x"00"; tcp_data(19) := x"00";
            -- Payload
            tcp_data(20) := x"AA"; tcp_data(21) := x"BB";
            tcp_data(22) := x"CC"; tcp_data(23) := x"DD";
            tcp_data(24) := x"EE"; tcp_data(25) := x"FF";

            -- Compute TCP checksum
            tcp_csum := compute_l4_csum(SRC_IP, DST_IP, x"06", tcp_data);
            tcp_data(16) := tcp_csum(15 downto 8);
            tcp_data(17) := tcp_csum(7 downto 0);

            -- Copy TCP+payload to frame
            for i in 0 to 25 loop
                frame(34 + i) := tcp_data(i);
            end loop;

            return frame;
        end function;

        -- Build a 60-byte IPv4/UDP frame with correct checksums
        -- Eth(14) + IP(20) + UDP(8) + payload(18) = 60
        function make_ipv4_udp_frame return byte_array_t is
            variable frame : byte_array_t(0 to 59);
            variable ip_hdr : byte_array_t(0 to 19);
            variable udp_data : byte_array_t(0 to 25); -- UDP hdr(8) + payload(18)
            variable ip_csum : std_logic_vector(15 downto 0);
            variable udp_csum : std_logic_vector(15 downto 0);
        begin
            -- Ethernet header
            frame(0)  := x"DE"; frame(1)  := x"AD"; frame(2)  := x"BE";
            frame(3)  := x"EF"; frame(4)  := x"00"; frame(5)  := x"01";
            frame(6)  := x"CA"; frame(7)  := x"FE"; frame(8)  := x"BA";
            frame(9)  := x"BE"; frame(10) := x"00"; frame(11) := x"02";
            frame(12) := x"08"; frame(13) := x"00";

            -- IPv4 header
            ip_hdr(0)  := x"45"; ip_hdr(1)  := x"00";
            -- Total length = 46 (20 IP + 26 UDP w/ payload)
            ip_hdr(2)  := x"00"; ip_hdr(3)  := x"2E";
            ip_hdr(4)  := x"56"; ip_hdr(5)  := x"78";
            ip_hdr(6)  := x"00"; ip_hdr(7)  := x"00";
            ip_hdr(8)  := x"40";
            -- Protocol = UDP(17)
            ip_hdr(9)  := x"11";
            ip_hdr(10) := x"00"; ip_hdr(11) := x"00";
            ip_hdr(12) := SRC_IP(31 downto 24); ip_hdr(13) := SRC_IP(23 downto 16);
            ip_hdr(14) := SRC_IP(15 downto 8);  ip_hdr(15) := SRC_IP(7 downto 0);
            ip_hdr(16) := DST_IP(31 downto 24); ip_hdr(17) := DST_IP(23 downto 16);
            ip_hdr(18) := DST_IP(15 downto 8);  ip_hdr(19) := DST_IP(7 downto 0);

            ip_csum := compute_ip_csum(ip_hdr);
            ip_hdr(10) := ip_csum(15 downto 8);
            ip_hdr(11) := ip_csum(7 downto 0);

            for i in 0 to 19 loop
                frame(14 + i) := ip_hdr(i);
            end loop;

            -- UDP header: src_port(2) + dst_port(2) + length(2) + checksum(2) + payload(18)
            udp_data(0)  := x"13"; udp_data(1)  := x"88"; -- src port 5000
            udp_data(2)  := x"00"; udp_data(3)  := x"35"; -- dst port 53
            -- Length = 26 (8 hdr + 18 payload)
            udp_data(4)  := x"00"; udp_data(5)  := x"1A";
            -- Checksum placeholder
            udp_data(6)  := x"00"; udp_data(7)  := x"00";
            -- Payload (18 bytes)
            for i in 0 to 17 loop
                udp_data(8 + i) := std_logic_vector(to_unsigned(i + 16#A0#, 8));
            end loop;

            -- Compute UDP checksum
            udp_csum := compute_l4_csum(SRC_IP, DST_IP, x"11", udp_data);
            udp_data(6) := udp_csum(15 downto 8);
            udp_data(7) := udp_csum(7 downto 0);

            for i in 0 to 25 loop
                frame(34 + i) := udp_data(i);
            end loop;

            return frame;
        end function;

        -- Build a 60-byte ARP frame (non-IP)
        function make_arp_frame return byte_array_t is
            variable frame : byte_array_t(0 to 59);
        begin
            -- Ethernet header
            frame(0)  := x"FF"; frame(1)  := x"FF"; frame(2)  := x"FF";
            frame(3)  := x"FF"; frame(4)  := x"FF"; frame(5)  := x"FF";
            frame(6)  := x"CA"; frame(7)  := x"FE"; frame(8)  := x"BA";
            frame(9)  := x"BE"; frame(10) := x"00"; frame(11) := x"02";
            -- EtherType: ARP (0x0806)
            frame(12) := x"08"; frame(13) := x"06";
            -- ARP request (28 bytes)
            frame(14) := x"00"; frame(15) := x"01"; -- HTYPE: Ethernet
            frame(16) := x"08"; frame(17) := x"00"; -- PTYPE: IPv4
            frame(18) := x"06"; -- HLEN
            frame(19) := x"04"; -- PLEN
            frame(20) := x"00"; frame(21) := x"01"; -- OPER: request
            -- Sender MAC + IP
            frame(22) := x"CA"; frame(23) := x"FE"; frame(24) := x"BA";
            frame(25) := x"BE"; frame(26) := x"00"; frame(27) := x"02";
            frame(28) := x"C0"; frame(29) := x"A8"; frame(30) := x"01";
            frame(31) := x"64";
            -- Target MAC + IP
            frame(32) := x"00"; frame(33) := x"00"; frame(34) := x"00";
            frame(35) := x"00"; frame(36) := x"00"; frame(37) := x"00";
            frame(38) := x"0A"; frame(39) := x"00"; frame(40) := x"00";
            frame(41) := x"01";
            -- Padding to 60 bytes
            for i in 42 to 59 loop
                frame(i) := x"00";
            end loop;
            return frame;
        end function;

        variable tcp_frame : byte_array_t(0 to 59);
        variable udp_frame : byte_array_t(0 to 59);
        variable arp_frame : byte_array_t(0 to 59);
        variable bad_frame : byte_array_t(0 to 59);

    begin
        for i in 0 to 31 loop
            rss_indir((31 - i) * 8 + 7 downto (31 - i) * 8) <= x"05";
        end loop;
        for i in 0 to 9 loop
            rss_key(i * 32 + 31 downto i * 32) <=
                std_logic_vector(to_unsigned(16#6D5A56DA# + i * 16#0101#, 32));
        end loop;

        rst <= '1';
        wait for CLK_PERIOD * 5;
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: Good IP + Good TCP checksums
        ---------------------------------------------------------------
        report "Test 1: Good IP + Good TCP checksums";
        tcp_frame := make_ipv4_tcp_frame;
        send_frame_with_fcs(tcp_frame);

        wait_rx_output;
        assert rxp_out_valid = '1'
            report "Test 1 FAIL: no output" severity failure;
        assert rxp_csum_flags(CSUM_IP_OK) = '1'
            report "Test 1 FAIL: CSUM_IP_OK not set, flags=" &
                   to_hstring(rxp_csum_flags) severity failure;
        assert rxp_csum_flags(CSUM_L4_OK) = '1'
            report "Test 1 FAIL: CSUM_L4_OK not set, flags=" &
                   to_hstring(rxp_csum_flags) severity failure;
        assert rxp_csum_flags(CSUM_IP_BAD) = '0'
            report "Test 1 FAIL: CSUM_IP_BAD set" severity failure;
        assert rxp_csum_flags(CSUM_L4_BAD) = '0'
            report "Test 1 FAIL: CSUM_L4_BAD set" severity failure;
        report "Test 1 PASSED: Good IP + Good TCP";
        ack_rx;

        ---------------------------------------------------------------
        -- Test 2: Bad IP checksum (corrupt one IP header byte)
        ---------------------------------------------------------------
        report "Test 2: Bad IP checksum";
        bad_frame := make_ipv4_tcp_frame;
        -- Corrupt TTL byte (byte 22 = IP hdr byte 8)
        bad_frame(22) := std_logic_vector(unsigned(bad_frame(22)) xor x"FF");
        send_frame_with_fcs(bad_frame);

        wait_rx_output;
        assert rxp_out_valid = '1'
            report "Test 2 FAIL: no output" severity failure;
        assert rxp_csum_flags(CSUM_IP_BAD) = '1'
            report "Test 2 FAIL: CSUM_IP_BAD not set, flags=" &
                   to_hstring(rxp_csum_flags) severity failure;
        assert rxp_csum_flags(CSUM_IP_OK) = '0'
            report "Test 2 FAIL: CSUM_IP_OK should not be set" severity failure;
        report "Test 2 PASSED: Bad IP checksum detected";
        ack_rx;

        ---------------------------------------------------------------
        -- Test 3: Good IP + Bad TCP checksum
        ---------------------------------------------------------------
        report "Test 3: Good IP + Bad TCP checksum";
        bad_frame := make_ipv4_tcp_frame;
        -- Corrupt a TCP payload byte (byte 54 = TCP data)
        bad_frame(54) := std_logic_vector(unsigned(bad_frame(54)) xor x"01");
        send_frame_with_fcs(bad_frame);

        wait_rx_output;
        assert rxp_out_valid = '1'
            report "Test 3 FAIL: no output" severity failure;
        assert rxp_csum_flags(CSUM_IP_OK) = '1'
            report "Test 3 FAIL: CSUM_IP_OK not set" severity failure;
        assert rxp_csum_flags(CSUM_L4_BAD) = '1'
            report "Test 3 FAIL: CSUM_L4_BAD not set, flags=" &
                   to_hstring(rxp_csum_flags) severity failure;
        assert rxp_csum_flags(CSUM_L4_OK) = '0'
            report "Test 3 FAIL: CSUM_L4_OK should not be set" severity failure;
        report "Test 3 PASSED: Good IP + Bad TCP";
        ack_rx;

        ---------------------------------------------------------------
        -- Test 4: Good IP + Good UDP checksums
        ---------------------------------------------------------------
        report "Test 4: Good IP + Good UDP checksums";
        udp_frame := make_ipv4_udp_frame;
        send_frame_with_fcs(udp_frame);

        wait_rx_output;
        assert rxp_out_valid = '1'
            report "Test 4 FAIL: no output" severity failure;
        assert rxp_csum_flags(CSUM_IP_OK) = '1'
            report "Test 4 FAIL: CSUM_IP_OK not set, flags=" &
                   to_hstring(rxp_csum_flags) severity failure;
        assert rxp_csum_flags(CSUM_L4_OK) = '1'
            report "Test 4 FAIL: CSUM_L4_OK not set, flags=" &
                   to_hstring(rxp_csum_flags) severity failure;
        report "Test 4 PASSED: Good IP + Good UDP";
        ack_rx;

        ---------------------------------------------------------------
        -- Test 5: ARP frame (non-IP) - all csum bits = 0
        ---------------------------------------------------------------
        report "Test 5: ARP frame (non-IP)";
        arp_frame := make_arp_frame;
        send_frame_with_fcs(arp_frame);

        wait_rx_output;
        assert rxp_out_valid = '1'
            report "Test 5 FAIL: no output" severity failure;
        assert rxp_csum_flags = x"00"
            report "Test 5 FAIL: csum_flags should be 0x00 for ARP, got " &
                   to_hstring(rxp_csum_flags) severity failure;
        report "Test 5 PASSED: ARP non-IP (all csum bits 0)";
        ack_rx;

        ---------------------------------------------------------------
        report "ALL TESTS PASSED";
        done <= true;
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
