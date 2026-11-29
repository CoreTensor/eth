-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_rx_pipe.vhd
-- Standard: VHDL-2008
-- Testbench for eth_rx_pipe: RX pipeline sequencer
-- Tests: basic IPv4 packet (flow miss), flow table hit with ACT_DROP

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_rx_pipe is
end entity tb_eth_rx_pipe;

architecture sim of tb_eth_rx_pipe is

    constant CLK_PERIOD : time := 10 ns;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';

    -- Packet buffer interface
    signal pkt_data     : std_logic_vector(7 downto 0) := (others => '0');
    signal pkt_valid    : std_logic := '0';
    signal pkt_last     : std_logic := '0';
    signal pkt_ready    : std_logic;

    -- Output interface
    signal out_valid    : std_logic;
    signal out_queue    : std_logic_vector(2 downto 0);
    signal out_action   : std_logic_vector(7 downto 0);
    signal out_pkt_len  : std_logic_vector(15 downto 0);
    signal out_ack      : std_logic := '0';

    -- Parser result
    signal parse_done   : std_logic;
    signal parse_result : parse_result_t;

    -- RSS config
    signal rss_key      : std_logic_vector(319 downto 0) := (others => '0');
    signal rss_indir    : std_logic_vector(255 downto 0) := (others => '0');

    -- Flow table interface (stubbed in TB)
    signal flow_lu_in     : flow_lu_rsp_t := FLOW_LU_RSP_INIT;
    signal flow_lu_out    : flow_lu_req_t;

    signal done : boolean := false;

    -- Microsoft sample RSS key (40 bytes = 320 bits)
    constant MS_RSS_KEY : std_logic_vector(319 downto 0) :=
        x"6d5a56da255b0ec24167253d43a38fb0" &
        x"d0ca2bcbae7b30b477cb2da38030f20c" &
        x"6a42b73bbeac01fa";

    -- Flow table stub configuration
    signal stub_flow_hit    : std_logic := '0';
    signal stub_flow_action : std_logic_vector(7 downto 0) := (others => '0');
    signal stub_flow_delay  : natural := 1;

    -- Frame buffer type for building test packets
    type byte_array_t is array (natural range <>) of std_logic_vector(7 downto 0);

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT instantiation
    u_dut : entity work.eth_rx_pipe
        port map (
            clk           => clk,
            rst           => rst,
            pkt_data      => pkt_data,
            pkt_valid     => pkt_valid,
            pkt_last      => pkt_last,
            pkt_ready     => pkt_ready,
            out_valid     => out_valid,
            out_queue     => out_queue,
            out_action    => out_action,
            out_pkt_len   => out_pkt_len,
            out_ack       => out_ack,
            parse_done    => parse_done,
            parse_result  => parse_result,
            rss_key       => rss_key,
            rss_indir     => rss_indir,
            flow_lu_in    => flow_lu_in,
            flow_lu_out   => flow_lu_out,
            out_rss_hash  => open,
            out_vlan_tci  => open,
            out_csum_flags => open,
            episa_start   => open,
            episa_done    => '0',
            episa_action  => (others => '0'),
            episa_error   => '0'
        );

    ---------------------------------------------------------------------------
    -- Flow table stub process
    -- Responds to flow_lu_valid with configurable hit/miss after delay
    ---------------------------------------------------------------------------
    p_flow_stub : process(clk)
        variable delay_cnt : natural := 0;
        variable pending   : std_logic := '0';
    begin
        if rising_edge(clk) then
            if rst = '1' then
                flow_lu_in <= FLOW_LU_RSP_INIT;
                delay_cnt  := 0;
                pending    := '0';
            else
                -- De-assert done after one cycle
                flow_lu_in.done <= '0';

                if flow_lu_out.valid = '1' and pending = '0' then
                    -- Start lookup
                    pending := '1';
                    delay_cnt := 0;
                elsif pending = '1' then
                    if delay_cnt >= stub_flow_delay then
                        -- Deliver result
                        flow_lu_in.done   <= '1';
                        flow_lu_in.hit    <= stub_flow_hit;
                        flow_lu_in.action <= stub_flow_action;
                        pending           := '0';
                        delay_cnt         := 0;
                    else
                        delay_cnt := delay_cnt + 1;
                    end if;
                end if;
            end if;
        end if;
    end process;

    -- Stimulus process
    p_stim : process

        -- Send a frame byte-by-byte, respecting pkt_ready handshake.
        -- The last byte gets pkt_last='1'.
        procedure send_frame(frame : byte_array_t) is
        begin
            for i in frame'range loop
                -- Wait until DUT is ready
                if pkt_ready = '0' then
                    wait until rising_edge(clk) and pkt_ready = '1';
                end if;

                pkt_data  <= frame(i);
                pkt_valid <= '1';
                if i = frame'high then
                    pkt_last <= '1';
                else
                    pkt_last <= '0';
                end if;
                wait until rising_edge(clk);
            end loop;
            pkt_data  <= (others => '0');
            pkt_valid <= '0';
            pkt_last  <= '0';
        end procedure;

        -- Wait for out_valid with timeout
        procedure wait_output(timeout_cycles : natural := 200) is
            variable cnt : natural := 0;
        begin
            while out_valid /= '1' loop
                wait until rising_edge(clk);
                cnt := cnt + 1;
                assert cnt < timeout_cycles
                    report "TIMEOUT waiting for out_valid"
                    severity failure;
            end loop;
        end procedure;

        -- Build Ethernet header (14 bytes): dst_mac(6) + src_mac(6) + ethertype(2)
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
        function make_ipv4_hdr(
            proto  : std_logic_vector(7 downto 0);
            src_ip : std_logic_vector(31 downto 0);
            dst_ip : std_logic_vector(31 downto 0)
        ) return byte_array_t is
            variable hdr : byte_array_t(0 to 19);
        begin
            hdr := (others => x"00");
            hdr(0) := x"45";
            hdr(8) := x"40";
            hdr(9) := proto;
            hdr(12) := src_ip(31 downto 24);
            hdr(13) := src_ip(23 downto 16);
            hdr(14) := src_ip(15 downto  8);
            hdr(15) := src_ip( 7 downto  0);
            hdr(16) := dst_ip(31 downto 24);
            hdr(17) := dst_ip(23 downto 16);
            hdr(18) := dst_ip(15 downto  8);
            hdr(19) := dst_ip( 7 downto  0);
            return hdr;
        end function;

        -- Build minimal TCP header (20 bytes)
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
            hdr(12) := x"50";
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
        constant DST_MAC    : std_logic_vector(47 downto 0) := x"FFFFFFFFFFFF";
        constant SRC_MAC    : std_logic_vector(47 downto 0) := x"001122334455";

        constant IP_SRC     : std_logic_vector(31 downto 0) := x"C0A80164"; -- 192.168.1.100
        constant IP_DST     : std_logic_vector(31 downto 0) := x"0A000001"; -- 10.0.0.1

        constant PROTO_TCP  : std_logic_vector(7 downto 0) := x"06";
        constant ETYPE_IPV4 : std_logic_vector(15 downto 0) := x"0800";

        constant TCP_SPORT  : std_logic_vector(15 downto 0) := x"3039"; -- 12345
        constant TCP_DPORT  : std_logic_vector(15 downto 0) := x"0050"; -- 80

        -- Expected ACT_PASS as 8-bit value: upper nibble 0, lower nibble ACT_PASS
        constant ACT_PASS_8 : std_logic_vector(7 downto 0) := x"0" & ACT_PASS;
        -- ACT_DROP as 8-bit for flow table stub
        constant ACT_DROP_8 : std_logic_vector(7 downto 0) := x"0" & ACT_DROP;

    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -- Load RSS key
        rss_key <= MS_RSS_KEY;

        -- Build indirection table: entry i = (i mod 8)
        for i in 0 to 31 loop
            rss_indir((31 - i) * 8 + 7 downto (31 - i) * 8) <=
                std_logic_vector(to_unsigned(i mod 8, 8));
        end loop;
        wait until rising_edge(clk);

        -----------------------------------------------------------------------
        -- Test 1: Basic IPv4/TCP packet, flow table miss
        -- Expect: out_valid with RSS-assigned queue, action=ACT_PASS
        -----------------------------------------------------------------------
        report "Test 1: Basic IPv4/TCP packet, flow table miss";

        -- Configure flow table stub: miss
        stub_flow_hit    <= '0';
        stub_flow_action <= (others => '0');
        stub_flow_delay  <= 1;

        -- Build frame: Ethernet(14) + IPv4(20) + TCP(20) + padding(6) = 60 bytes
        send_frame(concat(
            concat(
                concat(
                    make_eth_hdr(DST_MAC, SRC_MAC, ETYPE_IPV4),
                    make_ipv4_hdr(PROTO_TCP, IP_SRC, IP_DST)
                ),
                make_tcp_hdr(TCP_SPORT, TCP_DPORT)
            ),
            make_padding(6)
        ));

        -- Wait for pipeline output
        wait_output;

        -- Verify action is ACT_PASS (flow miss -> default pass)
        assert out_action = ACT_PASS_8
            report "Test 1 FAILED: out_action = 0x" & to_hstring(out_action) &
                   ", expected ACT_PASS (0x" & to_hstring(ACT_PASS_8) & ")"
            severity failure;

        -- Verify out_queue is in valid range (0-7)
        assert unsigned(out_queue) <= 7
            report "Test 1 FAILED: out_queue out of range: " &
                   integer'image(to_integer(unsigned(out_queue)))
            severity failure;

        -- Verify pkt_len is 60 (0x003C)
        assert out_pkt_len = x"003C"
            report "Test 1 FAILED: out_pkt_len = 0x" & to_hstring(out_pkt_len) &
                   ", expected 0x003C (60)"
            severity failure;

        report "Test 1: out_queue = " &
               integer'image(to_integer(unsigned(out_queue))) &
               ", out_action = 0x" & to_hstring(out_action) &
               ", pkt_len = " & integer'image(to_integer(unsigned(out_pkt_len)));

        -- Acknowledge the output
        out_ack <= '1';
        wait until rising_edge(clk);
        out_ack <= '0';

        -- Wait for DUT to return to idle
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        assert out_valid = '0'
            report "Test 1 FAILED: out_valid still asserted after ack"
            severity failure;

        report "Test 1 PASSED";

        -- Inter-test gap
        for i in 0 to 4 loop
            wait until rising_edge(clk);
        end loop;

        -----------------------------------------------------------------------
        -- Test 2: Flow table hit with ACT_DROP
        -- Same frame, but flow table responds with hit and ACT_DROP
        -----------------------------------------------------------------------
        report "Test 2: Flow table hit with ACT_DROP";

        -- Configure flow table stub: hit, ACT_DROP
        stub_flow_hit    <= '1';
        stub_flow_action <= ACT_DROP_8;
        stub_flow_delay  <= 1;

        -- Send same frame
        send_frame(concat(
            concat(
                concat(
                    make_eth_hdr(DST_MAC, SRC_MAC, ETYPE_IPV4),
                    make_ipv4_hdr(PROTO_TCP, IP_SRC, IP_DST)
                ),
                make_tcp_hdr(TCP_SPORT, TCP_DPORT)
            ),
            make_padding(6)
        ));

        -- Wait for pipeline output
        wait_output;

        -- Verify action is ACT_DROP (flow hit overrides)
        assert out_action = ACT_DROP_8
            report "Test 2 FAILED: out_action = 0x" & to_hstring(out_action) &
                   ", expected ACT_DROP (0x" & to_hstring(ACT_DROP_8) & ")"
            severity failure;

        -- Verify pkt_len
        assert out_pkt_len = x"003C"
            report "Test 2 FAILED: out_pkt_len = 0x" & to_hstring(out_pkt_len) &
                   ", expected 0x003C (60)"
            severity failure;

        report "Test 2: out_queue = " &
               integer'image(to_integer(unsigned(out_queue))) &
               ", out_action = 0x" & to_hstring(out_action) &
               ", pkt_len = " & integer'image(to_integer(unsigned(out_pkt_len)));

        -- Acknowledge
        out_ack <= '1';
        wait until rising_edge(clk);
        out_ack <= '0';

        wait until rising_edge(clk);
        wait until rising_edge(clk);

        assert out_valid = '0'
            report "Test 2 FAILED: out_valid still asserted after ack"
            severity failure;

        report "Test 2 PASSED";

        -----------------------------------------------------------------------
        report "TEST PASSED: tb_eth_rx_pipe";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
