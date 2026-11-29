-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_megatest.vhd
-- Standard: VHDL-2008
-- ECP5 FPGA test: Full Ethernet MAC + Parser megatest
-- Phase 5 of Ethernet MAC LED validation
--
-- Regression of Phase 4 tests + VLAN + checksum:
--   1:  ARP -> is_arp=1, ethertype=0x0806
--   2:  DST MAC = FF:FF:FF:FF:FF:FF
--   3:  SRC MAC = 02:00:00:00:00:01
--   4:  IPv4/UDP -> is_ipv4=1, is_udp=1
--   5:  src_ip = 192.168.0.1
--   6:  dst_ip = 192.168.0.255
--   7:  UDP ports (8080, 53)
--   8:  pkt_len = 60
--   9:  VLAN tagged frame (has_vlan=1, vlan_tci=0x0064)
--   10: VLAN via mac_rx side-channel
--   11: Valid IP checksum -> ip_csum_ok=1
--   12: Invalid IP checksum -> ip_csum_ok=0
--
-- LED protocol: LED7=heartbeat, LED6:0=test# during run, knight rider=PASS

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_megatest is
    port (
        sys_clk  : in  std_logic;
        pll_lock : in  std_logic;
        led_o    : out std_logic_vector(7 downto 0)
    );
end entity eth_megatest;

architecture rtl of eth_megatest is

    -- Reset
    signal rst_sr : std_logic_vector(3 downto 0) := (others => '1');
    signal rst    : std_logic;

    -- MAC TX interface
    signal tx_data  : std_logic_vector(7 downto 0) := (others => '0');
    signal tx_valid : std_logic := '0';
    signal tx_ready : std_logic;
    signal tx_last  : std_logic := '0';
    signal phy_out  : eth_phy_if_tx_t;

    -- Loopback register
    signal lb_data  : std_logic_vector(7 downto 0) := (others => '0');
    signal lb_valid : std_logic := '0';
    signal phy_in   : eth_phy_if_rx_t;

    -- MAC RX interface
    signal rx_data   : std_logic_vector(7 downto 0);
    signal rx_valid  : std_logic;
    signal rx_last   : std_logic;
    signal rx_error  : std_logic;
    signal vlan_det  : std_logic;
    signal vlan_tci_rx : std_logic_vector(15 downto 0);
    signal frame_len : std_logic_vector(15 downto 0);

    -- Parser interface
    signal parser_din   : eth_phy_if_rx_t;
    signal parser_done  : std_logic;
    signal parser_result : parse_result_t;

    -- Latched results
    signal pr_latched     : std_logic := '0';
    signal pr             : parse_result_t := PARSE_RESULT_INIT;
    signal vlan_det_cap   : std_logic := '0';
    signal vlan_tci_cap   : std_logic_vector(15 downto 0) := (others => '0');
    signal rx_last_seen   : std_logic := '0';
    signal latch_clear    : std_logic := '0';  -- FSM->latch clear pulse

    -- Frame ROMs
    type frame_rom_t is array (natural range <>) of std_logic_vector(7 downto 0);

    -- Frame 1: ARP broadcast (60 bytes) — same as Phase 4
    constant ARP_FRAME : frame_rom_t(0 to 59) := (
        x"FF", x"FF", x"FF", x"FF", x"FF", x"FF",
        x"02", x"00", x"00", x"00", x"00", x"01",
        x"08", x"06",
        x"00", x"01", x"08", x"00", x"06", x"04",
        x"00", x"01",
        x"02", x"00", x"00", x"00", x"00", x"01",
        x"C0", x"A8", x"00", x"01",
        x"00", x"00", x"00", x"00", x"00", x"00",
        x"C0", x"A8", x"00", x"FF",
        x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00"
    );

    -- Frame 2: IPv4/UDP (60 bytes) — same as Phase 4, valid checksum
    constant UDP_FRAME : frame_rom_t(0 to 59) := (
        x"02", x"00", x"00", x"00", x"00", x"02",
        x"02", x"00", x"00", x"00", x"00", x"01",
        x"08", x"00",
        x"45", x"00", x"00", x"2E", x"12", x"34",
        x"40", x"00", x"40", x"11", x"A6", x"3A",
        x"C0", x"A8", x"00", x"01",
        x"C0", x"A8", x"00", x"FF",
        x"1F", x"90", x"00", x"35", x"00", x"1A", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00"
    );

    -- Frame 3: VLAN-tagged IPv4/UDP (64 bytes)
    -- DST=02:00:00:00:00:03, SRC=02:00:00:00:00:01
    -- 802.1Q: TPID=0x8100, TCI=0x0064 (VLAN 100)
    -- EtherType=0x0800, IPv4/UDP with valid checksum
    -- IPv4: total_len=42 (20+8+14 payload), checksum recalculated
    -- IP csum for this frame:
    --   0x4500+0x002A+0x1234+0x4000+0x4011+0x0000+0xC0A8+0x0001+0xC0A8+0x00FF
    --   = same as UDP_FRAME but total_len=0x002A instead of 0x002E
    --   diff = 0x002A - 0x002E = -4, so csum increases by 4: 0xA65A+4=0xA65E
    constant VLAN_FRAME : frame_rom_t(0 to 63) := (
        -- DST MAC
        x"02", x"00", x"00", x"00", x"00", x"03",
        -- SRC MAC
        x"02", x"00", x"00", x"00", x"00", x"01",
        -- 802.1Q TPID
        x"81", x"00",
        -- 802.1Q TCI (priority=0, DEI=0, VID=100=0x0064)
        x"00", x"64",
        -- EtherType (IPv4)
        x"08", x"00",
        -- IPv4 header (20 bytes): total_len=46, same csum as UDP_FRAME
        x"45", x"00", x"00", x"2E", x"12", x"34",
        x"40", x"00", x"40", x"11", x"A6", x"3A",
        x"C0", x"A8", x"00", x"01",
        x"C0", x"A8", x"00", x"FF",
        -- UDP header (8 bytes): len=26
        x"1F", x"90", x"00", x"35", x"00", x"1A", x"00", x"00",
        -- Payload (18 bytes, pad to make 64-byte frame)
        -- 6+6+2+2+2+20+8+18 = 64 body bytes total
        x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00"
    );

    -- Frame 4: IPv4/UDP with INVALID checksum (60 bytes)
    -- Same as UDP_FRAME but checksum byte deliberately wrong
    constant BAD_CSUM_FRAME : frame_rom_t(0 to 59) := (
        x"02", x"00", x"00", x"00", x"00", x"02",
        x"02", x"00", x"00", x"00", x"00", x"01",
        x"08", x"00",
        x"45", x"00", x"00", x"2E", x"12", x"34",
        x"40", x"00", x"40", x"11",
        x"DE", x"AD",       -- WRONG checksum (should be A65A)
        x"C0", x"A8", x"00", x"01",
        x"C0", x"A8", x"00", x"FF",
        x"1F", x"90", x"00", x"35", x"00", x"1A", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00"
    );

    -- Current frame ROM pointer and length
    signal frame_ptr  : natural range 0 to 63 := 0;
    signal frame_len_send : natural range 0 to 64 := 60;

    -- FSM
    type state_t is (
        ST_RESET_WAIT,
        -- ARP tests 1-3
        ST_ARP_SEND, ST_ARP_DATA, ST_ARP_WAIT,
        ST_T1, ST_T2, ST_T3,
        -- UDP tests 4-8
        ST_UDP_SEND, ST_UDP_DATA, ST_UDP_WAIT,
        ST_T4, ST_T5, ST_T6, ST_T7, ST_T8,
        -- VLAN tests 9-10
        ST_VLAN_SEND, ST_VLAN_DATA, ST_VLAN_WAIT,
        ST_T9, ST_T10,
        -- Valid csum test 11
        ST_CSUM_SEND, ST_CSUM_DATA, ST_CSUM_WAIT, ST_T11,
        -- Bad csum test 12
        ST_BADCSUM_SEND, ST_BADCSUM_DATA, ST_BADCSUM_WAIT, ST_T12,
        -- Result
        ST_PASS, ST_FAIL
    );
    signal state : state_t := ST_RESET_WAIT;

    signal byte_cnt  : unsigned(7 downto 0) := (others => '0');
    signal test_num  : unsigned(6 downto 0) := (others => '0');

    -- Heartbeat
    signal hb_cnt : unsigned(24 downto 0) := (others => '0');
    signal hb_led : std_logic := '0';

    -- Knight rider
    signal kr_cnt : unsigned(23 downto 0) := (others => '0');
    signal kr_reg : std_logic_vector(6 downto 0) := "0000001";
    signal kr_dir : std_logic := '0';

    -- Watchdog
    signal wdog_cnt : unsigned(25 downto 0) := (others => '0');
    constant WDOG_MAX : unsigned(25 downto 0) := to_unsigned(50_000_000 - 1, 26);

    signal led_reg : std_logic_vector(7 downto 0) := (others => '1');

    -- Helper: select frame byte from current test's ROM
    signal cur_frame_byte : std_logic_vector(7 downto 0);

begin

    -- MAC TX
    u_mac_tx : entity work.eth_mac_tx
        port map (
            clk      => sys_clk,
            rst      => rst,
            tx_data  => tx_data,
            tx_valid => tx_valid,
            tx_ready => tx_ready,
            tx_last  => tx_last,
            phy_out  => phy_out
        );

    -- 1-cycle loopback
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            if rst = '1' then
                lb_data  <= (others => '0');
                lb_valid <= '0';
            else
                lb_data  <= phy_out.data;
                lb_valid <= phy_out.valid;
            end if;
        end if;
    end process;

    phy_in.data  <= lb_data;
    phy_in.valid <= lb_valid;
    phy_in.last  <= '0';
    phy_in.error <= '0';

    -- MAC RX
    u_mac_rx : entity work.eth_mac_rx
        port map (
            clk         => sys_clk,
            rst         => rst,
            phy_in      => phy_in,
            rx_data     => rx_data,
            rx_valid    => rx_valid,
            rx_last     => rx_last,
            rx_error    => rx_error,
            vlan_detect => vlan_det,
            vlan_tci    => vlan_tci_rx,
            frame_len   => frame_len
        );

    -- Parser
    parser_din.data  <= rx_data;
    parser_din.valid <= rx_valid;
    parser_din.last  <= rx_last;
    parser_din.error <= rx_error;

    u_parser : entity work.eth_parser
        port map (
            clk        => sys_clk,
            rst        => rst,
            din        => parser_din,
            done_valid => parser_done,
            result     => parser_result
        );

    -- Latch parser + MAC RX side-channel results (single driver)
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            if rst = '1' or latch_clear = '1' then
                pr_latched   <= '0';
                pr           <= PARSE_RESULT_INIT;
                vlan_det_cap <= '0';
                vlan_tci_cap <= (others => '0');
                rx_last_seen <= '0';
            else
                if parser_done = '1' then
                    pr_latched <= '1';
                    pr         <= parser_result;
                end if;
                if rx_last = '1' then
                    rx_last_seen   <= '1';
                    vlan_det_cap   <= vlan_det;
                    vlan_tci_cap   <= vlan_tci_rx;
                end if;
            end if;
        end if;
    end process;

    -- Reset synchronizer
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            rst_sr <= rst_sr(2 downto 0) & (not pll_lock);
        end if;
    end process;
    rst <= rst_sr(3);

    -- Heartbeat
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            if rst = '1' then
                hb_cnt <= (others => '0');
                hb_led <= '0';
            else
                if hb_cnt = to_unsigned(16_000_000 - 1, 25) then
                    hb_cnt <= (others => '0');
                    hb_led <= not hb_led;
                else
                    hb_cnt <= hb_cnt + 1;
                end if;
            end if;
        end if;
    end process;

    -- Knight rider
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            if rst = '1' then
                kr_cnt <= (others => '0');
                kr_reg <= "0000001";
                kr_dir <= '0';
            else
                if kr_cnt = to_unsigned(3_000_000 - 1, 24) then
                    kr_cnt <= (others => '0');
                    if kr_dir = '0' then
                        if kr_reg = "1000000" then
                            kr_dir <= '1';
                            kr_reg <= "0100000";
                        else
                            kr_reg <= kr_reg(5 downto 0) & '0';
                        end if;
                    else
                        if kr_reg = "0000001" then
                            kr_dir <= '0';
                            kr_reg <= "0000010";
                        else
                            kr_reg <= '0' & kr_reg(6 downto 1);
                        end if;
                    end if;
                else
                    kr_cnt <= kr_cnt + 1;
                end if;
            end if;
        end if;
    end process;

    -- Main test FSM
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            if rst = '1' then
                state    <= ST_RESET_WAIT;
                test_num <= (others => '0');
                tx_data  <= (others => '0');
                tx_valid <= '0';
                tx_last  <= '0';
                byte_cnt <= (others => '0');
                wdog_cnt <= (others => '0');
                latch_clear <= '0';
            else
                -- Default: de-assert clear pulse
                latch_clear <= '0';

                -- Watchdog
                if state /= ST_PASS and state /= ST_FAIL then
                    if wdog_cnt = WDOG_MAX then
                        state <= ST_FAIL;
                    else
                        wdog_cnt <= wdog_cnt + 1;
                    end if;
                end if;

                case state is

                    when ST_RESET_WAIT =>
                        state <= ST_ARP_SEND;

                    -- =========================================================
                    -- ARP frame -> tests 1-3
                    -- =========================================================
                    when ST_ARP_SEND =>
                        test_num   <= to_unsigned(1, 7);
                        latch_clear <= '1';
                        tx_data  <= ARP_FRAME(0);
                        tx_valid <= '1';
                        tx_last  <= '0';
                        byte_cnt <= to_unsigned(1, 8);
                        state    <= ST_ARP_DATA;

                    when ST_ARP_DATA =>
                        if tx_ready = '1' then
                            tx_data  <= ARP_FRAME(to_integer(byte_cnt));
                            byte_cnt <= byte_cnt + 1;
                            if byte_cnt = 59 then
                                tx_last <= '1';
                            end if;
                            if byte_cnt = 60 then
                                tx_valid <= '0';
                                tx_last  <= '0';
                                state    <= ST_ARP_WAIT;
                            end if;
                        end if;

                    when ST_ARP_WAIT =>
                        if pr_latched = '1' then
                            state <= ST_T1;
                        end if;

                    when ST_T1 =>
                        test_num <= to_unsigned(1, 7);
                        if pr.is_arp = '1' and pr.ethertype = x"0806" then
                            state <= ST_T2;
                        else
                            state <= ST_FAIL;
                        end if;

                    when ST_T2 =>
                        test_num <= to_unsigned(2, 7);
                        if pr.dst_mac = x"FFFFFFFFFFFF" then
                            state <= ST_T3;
                        else
                            state <= ST_FAIL;
                        end if;

                    when ST_T3 =>
                        test_num <= to_unsigned(3, 7);
                        if pr.src_mac = x"020000000001" then
                            state <= ST_UDP_SEND;
                        else
                            state <= ST_FAIL;
                        end if;

                    -- =========================================================
                    -- UDP frame -> tests 4-8
                    -- =========================================================
                    when ST_UDP_SEND =>
                        test_num   <= to_unsigned(4, 7);
                        latch_clear <= '1';
                        tx_data  <= UDP_FRAME(0);
                        tx_valid <= '1';
                        tx_last  <= '0';
                        byte_cnt <= to_unsigned(1, 8);
                        state    <= ST_UDP_DATA;

                    when ST_UDP_DATA =>
                        if tx_ready = '1' then
                            tx_data  <= UDP_FRAME(to_integer(byte_cnt));
                            byte_cnt <= byte_cnt + 1;
                            if byte_cnt = 59 then
                                tx_last <= '1';
                            end if;
                            if byte_cnt = 60 then
                                tx_valid <= '0';
                                tx_last  <= '0';
                                state    <= ST_UDP_WAIT;
                            end if;
                        end if;

                    when ST_UDP_WAIT =>
                        if pr_latched = '1' then
                            state <= ST_T4;
                        end if;

                    when ST_T4 =>
                        test_num <= to_unsigned(4, 7);
                        if pr.is_ipv4 = '1' and pr.is_udp = '1' then
                            state <= ST_T5;
                        else
                            state <= ST_FAIL;
                        end if;

                    when ST_T5 =>
                        test_num <= to_unsigned(5, 7);
                        if pr.src_ip(31 downto 0) = x"C0A80001" then
                            state <= ST_T6;
                        else
                            state <= ST_FAIL;
                        end if;

                    when ST_T6 =>
                        test_num <= to_unsigned(6, 7);
                        if pr.dst_ip(31 downto 0) = x"C0A800FF" then
                            state <= ST_T7;
                        else
                            state <= ST_FAIL;
                        end if;

                    when ST_T7 =>
                        test_num <= to_unsigned(7, 7);
                        if pr.src_port = x"1F90" and pr.dst_port = x"0035" then
                            state <= ST_T8;
                        else
                            state <= ST_FAIL;
                        end if;

                    when ST_T8 =>
                        test_num <= to_unsigned(8, 7);
                        if pr.pkt_len = x"003C" then
                            state <= ST_VLAN_SEND;
                        else
                            state <= ST_FAIL;
                        end if;

                    -- =========================================================
                    -- VLAN frame -> tests 9-10
                    -- =========================================================
                    when ST_VLAN_SEND =>
                        test_num   <= to_unsigned(9, 7);
                        latch_clear <= '1';
                        tx_data  <= VLAN_FRAME(0);
                        tx_valid <= '1';
                        tx_last  <= '0';
                        byte_cnt <= to_unsigned(1, 8);
                        state    <= ST_VLAN_DATA;

                    when ST_VLAN_DATA =>
                        if tx_ready = '1' then
                            tx_data  <= VLAN_FRAME(to_integer(byte_cnt));
                            byte_cnt <= byte_cnt + 1;
                            if byte_cnt = 63 then
                                tx_last <= '1';
                            end if;
                            if byte_cnt = 64 then
                                tx_valid <= '0';
                                tx_last  <= '0';
                                state    <= ST_VLAN_WAIT;
                            end if;
                        end if;

                    when ST_VLAN_WAIT =>
                        if pr_latched = '1' then
                            state <= ST_T9;
                        end if;

                    -- Test 9: Parser detected VLAN
                    when ST_T9 =>
                        test_num <= to_unsigned(9, 7);
                        if pr.has_vlan = '1' and pr.vlan_tci = x"0064" then
                            state <= ST_T10;
                        else
                            state <= ST_FAIL;
                        end if;

                    -- Test 10: MAC RX side-channel VLAN detection
                    when ST_T10 =>
                        test_num <= to_unsigned(10, 7);
                        if vlan_det_cap = '1' and vlan_tci_cap = x"0064" then
                            state <= ST_CSUM_SEND;
                        else
                            state <= ST_FAIL;
                        end if;

                    -- =========================================================
                    -- Valid checksum frame -> test 11
                    -- Reuse UDP_FRAME (known good checksum)
                    -- =========================================================
                    when ST_CSUM_SEND =>
                        test_num   <= to_unsigned(11, 7);
                        latch_clear <= '1';
                        tx_data  <= UDP_FRAME(0);
                        tx_valid <= '1';
                        tx_last  <= '0';
                        byte_cnt <= to_unsigned(1, 8);
                        state    <= ST_CSUM_DATA;

                    when ST_CSUM_DATA =>
                        if tx_ready = '1' then
                            tx_data  <= UDP_FRAME(to_integer(byte_cnt));
                            byte_cnt <= byte_cnt + 1;
                            if byte_cnt = 59 then
                                tx_last <= '1';
                            end if;
                            if byte_cnt = 60 then
                                tx_valid <= '0';
                                tx_last  <= '0';
                                state    <= ST_CSUM_WAIT;
                            end if;
                        end if;

                    when ST_CSUM_WAIT =>
                        if pr_latched = '1' then
                            state <= ST_T11;
                        end if;

                    when ST_T11 =>
                        test_num <= to_unsigned(11, 7);
                        if pr.ip_csum_ok = '1' then
                            state <= ST_BADCSUM_SEND;
                        else
                            state <= ST_FAIL;
                        end if;

                    -- =========================================================
                    -- Bad checksum frame -> test 12
                    -- =========================================================
                    when ST_BADCSUM_SEND =>
                        test_num   <= to_unsigned(12, 7);
                        latch_clear <= '1';
                        tx_data  <= BAD_CSUM_FRAME(0);
                        tx_valid <= '1';
                        tx_last  <= '0';
                        byte_cnt <= to_unsigned(1, 8);
                        state    <= ST_BADCSUM_DATA;

                    when ST_BADCSUM_DATA =>
                        if tx_ready = '1' then
                            tx_data  <= BAD_CSUM_FRAME(to_integer(byte_cnt));
                            byte_cnt <= byte_cnt + 1;
                            if byte_cnt = 59 then
                                tx_last <= '1';
                            end if;
                            if byte_cnt = 60 then
                                tx_valid <= '0';
                                tx_last  <= '0';
                                state    <= ST_BADCSUM_WAIT;
                            end if;
                        end if;

                    when ST_BADCSUM_WAIT =>
                        if pr_latched = '1' then
                            state <= ST_T12;
                        end if;

                    when ST_T12 =>
                        test_num <= to_unsigned(12, 7);
                        if pr.ip_csum_ok = '0' then
                            state <= ST_PASS;
                        else
                            state <= ST_FAIL;
                        end if;

                    when ST_PASS =>
                        null;

                    when ST_FAIL =>
                        null;

                end case;
            end if;
        end if;
    end process;

    -- LED output
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            case state is
                when ST_PASS =>
                    led_reg <= (not hb_led) & (not kr_reg);
                when ST_FAIL =>
                    led_reg <= (not hb_led) & (not std_logic_vector(test_num));
                when others =>
                    led_reg <= (not hb_led) & (not std_logic_vector(test_num));
            end case;
        end if;
    end process;

    led_o <= led_reg;

end architecture rtl;
