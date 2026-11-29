-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_parser.vhd
-- Standard: VHDL-2008
-- Streaming L2/L3/L4 packet parser
-- Processes one byte per clock from MAC RX output stream
-- Extracts: MACs, ethertype, VLAN, IPv4/IPv6 headers, TCP/UDP ports

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.safe_numeric_pkg.all;

entity eth_parser is
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        -- Input stream (from MAC RX)
        din          : in  eth_phy_if_rx_t;
        -- Output: parse result (valid when done_valid='1')
        done_valid   : out std_logic;
        result       : out parse_result_t
    );
end entity eth_parser;

architecture rtl of eth_parser is

    type state_t is (
        ST_IDLE,
        ST_DST_MAC,
        ST_SRC_MAC,
        ST_ETYPE,
        ST_VLAN_TCI,
        ST_VLAN_ETYPE,
        ST_IPV4_HDR,
        ST_IPV6_HDR,
        ST_L4_HDR,
        ST_PAYLOAD,
        ST_CSUM_FOLD1,
        ST_CSUM_FOLD2,
        ST_DONE
    );

    signal state        : state_t := ST_IDLE;
    signal byte_idx     : unsigned(7 downto 0) := (others => '0');

    -- Accumulated parse result
    signal r            : parse_result_t := PARSE_RESULT_INIT;

    -- Total packet byte counter (for pkt_len and offsets)
    signal total_cnt    : unsigned(15 downto 0) := (others => '0');

    -- Track whether din.last was seen (end of frame)
    signal frame_ended  : std_logic := '0';

    -- Saved ethertype high byte (first byte of 2-byte ethertype)
    signal etype_hi     : std_logic_vector(7 downto 0) := (others => '0');

    -- IPv4 header length in bytes (from IHL field)
    signal ipv4_ihl     : unsigned(7 downto 0) := (others => '0');

    -- L4 bytes to capture (4 for src+dst port)
    constant L4_PORT_BYTES : natural := 4;

    -- Checksum accumulator signals
    signal ip_csum_acc  : unsigned(31 downto 0) := (others => '0');
    signal l4_csum_acc  : unsigned(31 downto 0) := (others => '0');
    signal csum_hi      : unsigned(7 downto 0)  := (others => '0');
    signal csum_hi_v    : std_logic := '0';
    signal ip_total_len : unsigned(15 downto 0) := (others => '0');
    signal l4_active    : std_logic := '0';

begin

    process(clk)
        variable etype16 : std_logic_vector(15 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state       <= ST_IDLE;
                byte_idx    <= (others => '0');
                r           <= PARSE_RESULT_INIT;
                total_cnt   <= (others => '0');
                frame_ended <= '0';
                etype_hi    <= (others => '0');
                ipv4_ihl    <= (others => '0');
                done_valid  <= '0';
                result      <= PARSE_RESULT_INIT;
                ip_csum_acc  <= (others => '0');
                l4_csum_acc  <= (others => '0');
                csum_hi      <= (others => '0');
                csum_hi_v    <= '0';
                ip_total_len <= (others => '0');
                l4_active    <= '0';
            else
                -- Default: de-assert done pulse
                done_valid <= '0';

                if din.valid = '1' then
                    total_cnt <= total_cnt + 1;

                    case state is

                        -------------------------------------------------------
                        -- IDLE: wait for first byte
                        -------------------------------------------------------
                        when ST_IDLE =>
                            -- First valid byte starts a new frame
                            r           <= PARSE_RESULT_INIT;
                            total_cnt   <= to_unsigned(1, 16);
                            frame_ended <= '0';
                            etype_hi    <= (others => '0');
                            ipv4_ihl    <= (others => '0');
                            ip_csum_acc  <= (others => '0');
                            l4_csum_acc  <= (others => '0');
                            csum_hi      <= (others => '0');
                            csum_hi_v    <= '0';
                            ip_total_len <= (others => '0');
                            l4_active    <= '0';

                            -- First byte is dst_mac(47 downto 40)
                            r.dst_mac(47 downto 40) <= din.data;
                            byte_idx <= to_unsigned(1, 8);
                            state    <= ST_DST_MAC;

                            if din.last = '1' then
                                -- Extremely short frame, emit error
                                r.error <= '1';
                                r.valid <= '1';
                                r.pkt_len <= std_logic_vector(to_unsigned(1, 16));
                                frame_ended <= '1';
                                state <= ST_DONE;
                            end if;

                        -------------------------------------------------------
                        -- DST_MAC: capture bytes 1..5 (byte 0 captured in IDLE)
                        -------------------------------------------------------
                        when ST_DST_MAC =>
                            case safe_to_nat(byte_idx) is
                                when 1 => r.dst_mac(39 downto 32) <= din.data;
                                when 2 => r.dst_mac(31 downto 24) <= din.data;
                                when 3 => r.dst_mac(23 downto 16) <= din.data;
                                when 4 => r.dst_mac(15 downto  8) <= din.data;
                                when 5 => r.dst_mac( 7 downto  0) <= din.data;
                                when others => null;
                            end case;

                            if din.last = '1' then
                                r.error <= '1';
                                r.valid <= '1';
                                r.pkt_len <= std_logic_vector(total_cnt + 1);
                                frame_ended <= '1';
                                state <= ST_DONE;
                            elsif byte_idx = 5 then
                                byte_idx <= (others => '0');
                                state    <= ST_SRC_MAC;
                            else
                                byte_idx <= byte_idx + 1;
                            end if;

                        -------------------------------------------------------
                        -- SRC_MAC: capture 6 bytes
                        -------------------------------------------------------
                        when ST_SRC_MAC =>
                            case safe_to_nat(byte_idx) is
                                when 0 => r.src_mac(47 downto 40) <= din.data;
                                when 1 => r.src_mac(39 downto 32) <= din.data;
                                when 2 => r.src_mac(31 downto 24) <= din.data;
                                when 3 => r.src_mac(23 downto 16) <= din.data;
                                when 4 => r.src_mac(15 downto  8) <= din.data;
                                when 5 => r.src_mac( 7 downto  0) <= din.data;
                                when others => null;
                            end case;

                            if din.last = '1' then
                                r.error <= '1';
                                r.valid <= '1';
                                r.pkt_len <= std_logic_vector(total_cnt + 1);
                                frame_ended <= '1';
                                state <= ST_DONE;
                            elsif byte_idx = 5 then
                                byte_idx <= (others => '0');
                                state    <= ST_ETYPE;
                            else
                                byte_idx <= byte_idx + 1;
                            end if;

                        -------------------------------------------------------
                        -- ETYPE: capture 2-byte ethertype
                        -------------------------------------------------------
                        when ST_ETYPE =>
                            if byte_idx = 0 then
                                etype_hi <= din.data;
                                byte_idx <= to_unsigned(1, 8);

                                if din.last = '1' then
                                    r.error <= '1';
                                    r.valid <= '1';
                                    r.pkt_len <= std_logic_vector(total_cnt + 1);
                                    frame_ended <= '1';
                                    state <= ST_DONE;
                                end if;
                            else
                                -- Second ethertype byte: decode
                                etype16 := etype_hi & din.data;
                                r.ethertype <= etype16;

                                -- Record L3 offset: next byte is start of L3
                                r.l3_offset <= std_logic_vector(total_cnt(10 downto 0) + 1);

                                if etype16 = ETYPE_VLAN then
                                    -- VLAN tagged
                                    r.has_vlan <= '1';
                                    byte_idx   <= (others => '0');
                                    state      <= ST_VLAN_TCI;
                                elsif etype16 = ETYPE_IPV4 then
                                    -- IPv4
                                    r.is_ipv4 <= '1';
                                    byte_idx  <= (others => '0');
                                    state     <= ST_IPV4_HDR;
                                elsif etype16 = ETYPE_IPV6 then
                                    -- IPv6
                                    r.is_ipv6 <= '1';
                                    byte_idx  <= (others => '0');
                                    state     <= ST_IPV6_HDR;
                                elsif etype16 = ETYPE_ARP then
                                    -- ARP
                                    r.is_arp <= '1';
                                    state    <= ST_PAYLOAD;
                                else
                                    -- Unknown ethertype, skip to payload
                                    state <= ST_PAYLOAD;
                                end if;

                                if din.last = '1' then
                                    r.valid <= '1';
                                    r.pkt_len <= std_logic_vector(total_cnt + 1);
                                    frame_ended <= '1';
                                    state <= ST_DONE;
                                end if;
                            end if;

                        -------------------------------------------------------
                        -- VLAN_TCI: capture 2-byte VLAN TCI
                        -------------------------------------------------------
                        when ST_VLAN_TCI =>
                            if byte_idx = 0 then
                                r.vlan_tci(15 downto 8) <= din.data;
                                byte_idx <= to_unsigned(1, 8);

                                if din.last = '1' then
                                    r.error <= '1';
                                    r.valid <= '1';
                                    r.pkt_len <= std_logic_vector(total_cnt + 1);
                                    frame_ended <= '1';
                                    state <= ST_DONE;
                                end if;
                            else
                                r.vlan_tci(7 downto 0) <= din.data;
                                byte_idx <= (others => '0');
                                state    <= ST_VLAN_ETYPE;

                                if din.last = '1' then
                                    r.error <= '1';
                                    r.valid <= '1';
                                    r.pkt_len <= std_logic_vector(total_cnt + 1);
                                    frame_ended <= '1';
                                    state <= ST_DONE;
                                end if;
                            end if;

                        -------------------------------------------------------
                        -- VLAN_ETYPE: capture 2-byte inner ethertype after VLAN
                        -------------------------------------------------------
                        when ST_VLAN_ETYPE =>
                            if byte_idx = 0 then
                                etype_hi <= din.data;
                                byte_idx <= to_unsigned(1, 8);

                                if din.last = '1' then
                                    r.error <= '1';
                                    r.valid <= '1';
                                    r.pkt_len <= std_logic_vector(total_cnt + 1);
                                    frame_ended <= '1';
                                    state <= ST_DONE;
                                end if;
                            else
                                etype16 := etype_hi & din.data;
                                r.ethertype <= etype16;

                                -- Update L3 offset for after VLAN
                                r.l3_offset <= std_logic_vector(total_cnt(10 downto 0) + 1);

                                if etype16 = ETYPE_IPV4 then
                                    r.is_ipv4 <= '1';
                                    byte_idx  <= (others => '0');
                                    state     <= ST_IPV4_HDR;
                                elsif etype16 = ETYPE_IPV6 then
                                    r.is_ipv6 <= '1';
                                    byte_idx  <= (others => '0');
                                    state     <= ST_IPV6_HDR;
                                elsif etype16 = ETYPE_ARP then
                                    r.is_arp <= '1';
                                    state    <= ST_PAYLOAD;
                                else
                                    state <= ST_PAYLOAD;
                                end if;

                                if din.last = '1' then
                                    r.valid <= '1';
                                    r.pkt_len <= std_logic_vector(total_cnt + 1);
                                    frame_ended <= '1';
                                    state <= ST_DONE;
                                end if;
                            end if;

                        -------------------------------------------------------
                        -- IPV4_HDR: parse 20-byte basic IPv4 header
                        -- Byte 0: version(4) + IHL(4)
                        -- Byte 9: protocol
                        -- Bytes 12-15: src IP
                        -- Bytes 16-19: dst IP
                        -------------------------------------------------------
                        when ST_IPV4_HDR =>
                            case safe_to_nat(byte_idx) is
                                when 0 =>
                                    -- IHL is low nibble, in 32-bit words
                                    ipv4_ihl <= unsigned("00" & din.data(3 downto 0) & "00");
                                when 2 => ip_total_len(15 downto 8) <= unsigned(din.data);
                                when 3 => ip_total_len( 7 downto 0) <= unsigned(din.data);
                                when 9 =>
                                    r.ip_proto <= din.data;
                                    if din.data = IPPROTO_TCP then
                                        r.is_tcp <= '1';
                                    elsif din.data = IPPROTO_UDP then
                                        r.is_udp <= '1';
                                    end if;
                                when 12 => r.src_ip(31 downto 24) <= din.data;
                                when 13 => r.src_ip(23 downto 16) <= din.data;
                                when 14 => r.src_ip(15 downto  8) <= din.data;
                                when 15 => r.src_ip( 7 downto  0) <= din.data;
                                when 16 => r.dst_ip(31 downto 24) <= din.data;
                                when 17 => r.dst_ip(23 downto 16) <= din.data;
                                when 18 => r.dst_ip(15 downto  8) <= din.data;
                                when 19 => r.dst_ip( 7 downto  0) <= din.data;
                                when others => null;
                            end case;

                            -- IP header checksum accumulation (even byte=hi, odd byte=form word)
                            if byte_idx(0) = '0' then
                                csum_hi <= unsigned(din.data);
                            else
                                ip_csum_acc <= ip_csum_acc +
                                    resize(csum_hi & unsigned(din.data), 32);
                            end if;

                            if din.last = '1' then
                                r.valid <= '1';
                                r.pkt_len <= std_logic_vector(total_cnt + 1);
                                frame_ended <= '1';
                                state <= ST_CSUM_FOLD1;
                            elsif byte_idx = 19 then
                                -- End of basic 20-byte IPv4 header
                                -- Record L4 offset
                                r.l4_offset <= std_logic_vector(total_cnt(10 downto 0) + 1);

                                -- Pre-load L4 pseudo-header sum:
                                -- src_ip + dst_ip + 0x00||protocol + l4_length
                                -- l4_length = ip_total_len - 20
                                -- Note: src_ip bytes 12-15 just captured, dst_ip byte 19 this cycle
                                -- We build the pseudo-header from the captured r.src_ip/dst_ip fields
                                -- But byte 19 is being captured this cycle, so we use din.data for dst_ip(7:0)
                                l4_csum_acc <=
                                    -- src_ip high word
                                    resize(unsigned(r.src_ip(31 downto 16)), 32) +
                                    -- src_ip low word
                                    resize(unsigned(r.src_ip(15 downto 0)), 32) +
                                    -- dst_ip high word
                                    resize(unsigned(r.dst_ip(31 downto 16)), 32) +
                                    -- dst_ip low word (byte 18 already in r, byte 19 = din.data)
                                    resize(unsigned(r.dst_ip(15 downto 8) & din.data), 32) +
                                    -- 0x00 || protocol
                                    resize(unsigned(x"00" & r.ip_proto), 32) +
                                    -- l4_length = ip_total_len - 20
                                    resize(ip_total_len - 20, 32);
                                l4_active <= '1';
                                csum_hi_v <= '0';

                                if r.is_tcp = '1' or r.is_udp = '1' then
                                    byte_idx <= (others => '0');
                                    state    <= ST_L4_HDR;
                                else
                                    state <= ST_PAYLOAD;
                                end if;
                            else
                                byte_idx <= byte_idx + 1;
                            end if;

                        -------------------------------------------------------
                        -- IPV6_HDR: parse 40-byte fixed IPv6 header
                        -- Byte 6: next header (protocol)
                        -- Bytes 8-23:  src IP (128 bits)
                        -- Bytes 24-39: dst IP (128 bits)
                        -------------------------------------------------------
                        when ST_IPV6_HDR =>
                            case safe_to_nat(byte_idx) is
                                when 6 =>
                                    r.ip_proto <= din.data;
                                    if din.data = IPPROTO_TCP then
                                        r.is_tcp <= '1';
                                    elsif din.data = IPPROTO_UDP then
                                        r.is_udp <= '1';
                                    end if;
                                -- Source IP: bytes 8..23 -> src_ip(127 downto 0)
                                when  8 => r.src_ip(127 downto 120) <= din.data;
                                when  9 => r.src_ip(119 downto 112) <= din.data;
                                when 10 => r.src_ip(111 downto 104) <= din.data;
                                when 11 => r.src_ip(103 downto  96) <= din.data;
                                when 12 => r.src_ip( 95 downto  88) <= din.data;
                                when 13 => r.src_ip( 87 downto  80) <= din.data;
                                when 14 => r.src_ip( 79 downto  72) <= din.data;
                                when 15 => r.src_ip( 71 downto  64) <= din.data;
                                when 16 => r.src_ip( 63 downto  56) <= din.data;
                                when 17 => r.src_ip( 55 downto  48) <= din.data;
                                when 18 => r.src_ip( 47 downto  40) <= din.data;
                                when 19 => r.src_ip( 39 downto  32) <= din.data;
                                when 20 => r.src_ip( 31 downto  24) <= din.data;
                                when 21 => r.src_ip( 23 downto  16) <= din.data;
                                when 22 => r.src_ip( 15 downto   8) <= din.data;
                                when 23 => r.src_ip(  7 downto   0) <= din.data;
                                -- Dest IP: bytes 24..39 -> dst_ip(127 downto 0)
                                when 24 => r.dst_ip(127 downto 120) <= din.data;
                                when 25 => r.dst_ip(119 downto 112) <= din.data;
                                when 26 => r.dst_ip(111 downto 104) <= din.data;
                                when 27 => r.dst_ip(103 downto  96) <= din.data;
                                when 28 => r.dst_ip( 95 downto  88) <= din.data;
                                when 29 => r.dst_ip( 87 downto  80) <= din.data;
                                when 30 => r.dst_ip( 79 downto  72) <= din.data;
                                when 31 => r.dst_ip( 71 downto  64) <= din.data;
                                when 32 => r.dst_ip( 63 downto  56) <= din.data;
                                when 33 => r.dst_ip( 55 downto  48) <= din.data;
                                when 34 => r.dst_ip( 47 downto  40) <= din.data;
                                when 35 => r.dst_ip( 39 downto  32) <= din.data;
                                when 36 => r.dst_ip( 31 downto  24) <= din.data;
                                when 37 => r.dst_ip( 23 downto  16) <= din.data;
                                when 38 => r.dst_ip( 15 downto   8) <= din.data;
                                when 39 => r.dst_ip(  7 downto   0) <= din.data;
                                when others => null;
                            end case;

                            if din.last = '1' then
                                r.valid <= '1';
                                r.pkt_len <= std_logic_vector(total_cnt + 1);
                                frame_ended <= '1';
                                state <= ST_DONE;
                            elsif byte_idx = 39 then
                                -- End of 40-byte IPv6 header
                                r.l4_offset <= std_logic_vector(total_cnt(10 downto 0) + 1);

                                if r.is_tcp = '1' or r.is_udp = '1' then
                                    byte_idx <= (others => '0');
                                    state    <= ST_L4_HDR;
                                else
                                    state <= ST_PAYLOAD;
                                end if;
                            else
                                byte_idx <= byte_idx + 1;
                            end if;

                        -------------------------------------------------------
                        -- L4_HDR: capture src_port (2 bytes) + dst_port (2 bytes)
                        -- Same layout for TCP and UDP first 4 bytes
                        -------------------------------------------------------
                        when ST_L4_HDR =>
                            case safe_to_nat(byte_idx) is
                                when 0 => r.src_port(15 downto 8) <= din.data;
                                when 1 => r.src_port( 7 downto 0) <= din.data;
                                when 2 => r.dst_port(15 downto 8) <= din.data;
                                when 3 => r.dst_port( 7 downto 0) <= din.data;
                                when others => null;
                            end case;

                            -- L4 checksum accumulation
                            if l4_active = '1' then
                                if csum_hi_v = '0' then
                                    csum_hi   <= unsigned(din.data);
                                    csum_hi_v <= '1';
                                else
                                    l4_csum_acc <= l4_csum_acc +
                                        resize(csum_hi & unsigned(din.data), 32);
                                    csum_hi_v <= '0';
                                end if;
                            end if;

                            if din.last = '1' then
                                r.valid <= '1';
                                r.pkt_len <= std_logic_vector(total_cnt + 1);
                                frame_ended <= '1';
                                state <= ST_CSUM_FOLD1;
                            elsif byte_idx = 3 then
                                -- Done parsing L4 header ports
                                state <= ST_PAYLOAD;
                            else
                                byte_idx <= byte_idx + 1;
                            end if;

                        -------------------------------------------------------
                        -- PAYLOAD: skip remaining bytes until din.last
                        -------------------------------------------------------
                        when ST_PAYLOAD =>
                            -- L4 checksum accumulation over payload bytes
                            if l4_active = '1' then
                                if csum_hi_v = '0' then
                                    csum_hi   <= unsigned(din.data);
                                    csum_hi_v <= '1';
                                else
                                    l4_csum_acc <= l4_csum_acc +
                                        resize(csum_hi & unsigned(din.data), 32);
                                    csum_hi_v <= '0';
                                end if;
                            end if;

                            if din.last = '1' then
                                r.valid <= '1';
                                r.pkt_len <= std_logic_vector(total_cnt + 1);
                                frame_ended <= '1';
                                -- Route to fold states if we have checksums to verify
                                if r.is_ipv4 = '1' or r.is_tcp = '1' or r.is_udp = '1' then
                                    state <= ST_CSUM_FOLD1;
                                else
                                    state <= ST_DONE;
                                end if;
                            end if;

                        -------------------------------------------------------
                        -- CSUM_FOLD1/FOLD2 and DONE: handled outside din.valid
                        -------------------------------------------------------
                        when ST_CSUM_FOLD1 | ST_CSUM_FOLD2 | ST_DONE =>
                            null;

                    end case;

                    -- Track din.error at any point during frame
                    if din.error = '1' then
                        r.error <= '1';
                    end if;

                end if; -- din.valid

                -- CSUM_FOLD1: handle trailing odd byte and first fold
                if state = ST_CSUM_FOLD1 and frame_ended = '1' then
                    if csum_hi_v = '1' and l4_active = '1' then
                        -- Trailing odd byte: pad with zero, add to L4 accumulator
                        l4_csum_acc <= l4_csum_acc +
                            resize(csum_hi & to_unsigned(0, 8), 32);
                        csum_hi_v <= '0';
                        -- Re-enter FOLD1 for the actual fold
                    else
                        -- First fold: add upper 16 to lower 16 for both accumulators
                        ip_csum_acc <= resize(ip_csum_acc(15 downto 0), 32) +
                                       resize(ip_csum_acc(31 downto 16), 32);
                        l4_csum_acc <= resize(l4_csum_acc(15 downto 0), 32) +
                                       resize(l4_csum_acc(31 downto 16), 32);
                        state <= ST_CSUM_FOLD2;
                    end if;
                end if;

                -- CSUM_FOLD2: second fold and set result flags
                if state = ST_CSUM_FOLD2 and frame_ended = '1' then
                    -- Second fold (first fold may produce carry)
                    if (ip_csum_acc(15 downto 0) + ip_csum_acc(31 downto 16)) = x"FFFF"
                       and r.is_ipv4 = '1' then
                        r.ip_csum_ok <= '1';
                    end if;
                    if (l4_csum_acc(15 downto 0) + l4_csum_acc(31 downto 16)) = x"FFFF"
                       and (r.is_tcp = '1' or r.is_udp = '1') then
                        r.l4_csum_ok <= '1';
                    end if;
                    state <= ST_DONE;
                end if;

                -- DONE state: emit result on next clock after frame_ended
                if state = ST_DONE and frame_ended = '1' then
                    done_valid  <= '1';
                    result      <= r;
                    -- Reset for next frame
                    state       <= ST_IDLE;
                    frame_ended <= '0';
                    byte_idx    <= (others => '0');
                    total_cnt   <= (others => '0');
                end if;

            end if; -- not rst
        end if; -- rising_edge
    end process;

end architecture rtl;
