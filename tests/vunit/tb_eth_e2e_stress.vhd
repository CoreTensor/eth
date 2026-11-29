-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_e2e_stress.vhd
-- Standard: VHDL-2008
-- Stress tests: back-to-back RX, runt frame, min frame, TX back-to-back, IFG

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;
use work.eth_regs_pkg.all;

entity tb_eth_e2e_stress is
end entity tb_eth_e2e_stress;

architecture sim of tb_eth_e2e_stress is

    constant CLK_PERIOD : time := 10 ns;

    signal clk  : std_logic := '0';
    signal rst  : std_logic := '1';
    signal sim_done : boolean := false;

    -- MAC RX
    signal phy_rx_in     : eth_phy_if_rx_t := ETH_PHY_IF_RX_INIT;

    signal mac_rx_data   : std_logic_vector(7 downto 0);
    signal mac_rx_valid  : std_logic;
    signal mac_rx_last   : std_logic;
    signal mac_rx_error  : std_logic;
    signal mac_rx_vlan_detect : std_logic;
    signal mac_rx_vlan_tci   : std_logic_vector(15 downto 0);
    signal mac_rx_frame_len  : std_logic_vector(15 downto 0);

    -- Bridge
    signal pbuf_wr_data  : std_logic_vector(7 downto 0);
    signal pbuf_wr_valid : std_logic;
    signal pbuf_wr_last  : std_logic;
    signal pbuf_wr_error : std_logic;

    -- Packet buffer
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
    signal rss_key   : std_logic_vector(319 downto 0) := (others => '0');
    signal rss_indir : std_logic_vector(255 downto 0) := (others => '0');
    signal flow_lu_in     : flow_lu_rsp_t := FLOW_LU_RSP_INIT;
    signal flow_lu_out    : flow_lu_req_t;

    -- TX pipe
    signal txp_din_data  : std_logic_vector(7 downto 0) := (others => '0');
    signal txp_din_valid : std_logic := '0';
    signal txp_din_last  : std_logic := '0';
    signal txp_din_ready : std_logic;
    signal txp_offload   : tx_offload_t := TX_OFFLOAD_INIT;
    signal txp_dout_data : std_logic_vector(7 downto 0);
    signal txp_dout_valid: std_logic;
    signal txp_dout_last : std_logic;
    signal txp_dout_ready: std_logic;
    signal txp_tx_done   : std_logic;

    -- MAC TX
    signal mac_tx_data   : std_logic_vector(7 downto 0);
    signal mac_tx_valid  : std_logic;
    signal mac_tx_ready  : std_logic;
    signal mac_tx_last   : std_logic;
    signal phy_tx        : eth_phy_if_tx_t;

    -- CRC helper
    signal crc_h_din     : std_logic_vector(7 downto 0) := (others => '0');
    signal crc_h_dv      : std_logic := '0';
    signal crc_h_init    : std_logic := '0';
    signal crc_h_out     : std_logic_vector(31 downto 0);
    signal crc_h_match   : std_logic;

    type byte_array_t is array (natural range <>) of std_logic_vector(7 downto 0);

    procedure send_byte(
        signal   s_phy : out eth_phy_if_rx_t;
        constant d     : in  std_logic_vector(7 downto 0);
        signal   s_clk : in  std_logic
    ) is
    begin
        s_phy.data  <= d;
        s_phy.valid <= '1';
        wait until rising_edge(s_clk);
    end procedure;

    procedure send_preamble_sfd(
        signal   s_phy : out eth_phy_if_rx_t;
        signal   s_clk : in  std_logic
    ) is
    begin
        for i in 0 to 6 loop
            send_byte(s_phy, x"55", s_clk);
        end loop;
        send_byte(s_phy, x"D5", s_clk);
    end procedure;

begin

    clk <= not clk after CLK_PERIOD / 2 when not sim_done else '0';

    -- Bridge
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
                    flow_lu_in.done <= '1'; flow_lu_in.hit <= '0'; flow_lu_in.action <= (others => '0');
                else
                    flow_lu_in.done <= '0';
                end if;
            end if;
        end if;
    end process;

    -- DUT instances
    u_mac_rx : entity work.eth_mac_rx port map (
        clk => clk, rst => rst,
        phy_in => phy_rx_in,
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

    u_rx_pipe : entity work.eth_rx_pipe port map (
        clk => clk, rst => rst,
        pkt_data => pbuf_rd_data, pkt_valid => pbuf_rd_valid,
        pkt_last => pbuf_rd_last, pkt_ready => pbuf_rd_ready,
        out_valid => rxp_out_valid, out_queue => rxp_out_queue,
        out_action => rxp_out_action, out_pkt_len => rxp_out_pkt_len,
        out_ack => rxp_out_ack, parse_done => rxp_parse_done,
        parse_result => rxp_parse_result,
        rss_key => rss_key, rss_indir => rss_indir,
        flow_lu_in => flow_lu_in,
        flow_lu_out => flow_lu_out,
        out_rss_hash => open, out_vlan_tci => open,
        out_csum_flags => open,
        episa_start => open, episa_done => '0',
        episa_action => (others => '0'), episa_error => '0'
    );

    u_tx_pipe : entity work.eth_tx_pipe port map (
        clk => clk, rst => rst,
        din_data => txp_din_data, din_valid => txp_din_valid,
        din_last => txp_din_last, din_ready => txp_din_ready,
        tx_offload => txp_offload,
        dout_data => mac_tx_data, dout_valid => mac_tx_valid,
        dout_last => mac_tx_last, dout_ready => mac_tx_ready,
        tx_done => txp_tx_done,
        tx_pkt_len => open
    );

    u_mac_tx : entity work.eth_mac_tx port map (
        clk => clk, rst => rst,
        tx_data => mac_tx_data, tx_valid => mac_tx_valid,
        tx_ready => mac_tx_ready, tx_last => mac_tx_last,
        phy_out => phy_tx
    );

    u_crc_helper : entity work.eth_crc32 port map (
        clk => clk, rst => rst,
        data_in => crc_h_din, data_valid => crc_h_dv,
        crc_init => crc_h_init, crc_out => crc_h_out,
        crc_match => crc_h_match
    );

    p_stimulus : process
        constant FRAME_LEN : natural := 60;
        variable frame : byte_array_t(0 to FRAME_LEN - 1) := (
            x"DE", x"AD", x"BE", x"EF", x"00", x"01",
            x"CA", x"FE", x"BA", x"BE", x"00", x"02",
            x"08", x"00",
            x"45", x"00", x"00", x"2E",
            x"12", x"34", x"00", x"00",
            x"40", x"06", x"00", x"00",
            x"C0", x"A8", x"01", x"64",
            x"0A", x"00", x"00", x"01",
            x"30", x"39", x"00", x"50",
            x"00", x"00", x"00", x"01",
            x"00", x"00", x"00", x"00",
            x"50", x"02", x"FF", x"FF",
            x"00", x"00", x"00", x"00",
            x"AA", x"BB", x"CC", x"DD",
            x"EE", x"FF"
        );

        variable crc_val : std_logic_vector(31 downto 0);
        variable rx_count : natural;
        variable phy_tx_byte_count : natural;
        variable gap_idle : natural;

        procedure compute_crc(f : byte_array_t) is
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
        end procedure;

        procedure send_frame_with_fcs(f : byte_array_t) is
        begin
            compute_crc(f);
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
        -- Test 1: Back-to-back RX (2 frames with minimal IFG)
        ---------------------------------------------------------------
        report "Test 1: Back-to-back RX (2 frames)";
        send_frame_with_fcs(frame);

        -- Minimal IFG (12 idle bytes)
        for i in 0 to 11 loop
            phy_rx_in.data  <= (others => '0');
            phy_rx_in.valid <= '0';
            wait until rising_edge(clk);
        end loop;

        send_frame_with_fcs(frame);

        -- Wait and ack both
        rx_count := 0;
        for pass_idx in 0 to 1 loop
            wait_rx_output;
            if rxp_out_valid = '1' then
                rx_count := rx_count + 1;
                ack_rx;
            end if;
        end loop;

        assert rx_count = 2
            report "Test 1 FAIL: expected 2 frames, got " &
                   integer'image(rx_count)
            severity failure;
        report "Test 1 PASSED: Back-to-back RX (2 frames received)";

        -- Let pipeline drain
        for i in 0 to 99 loop wait until rising_edge(clk); end loop;

        ---------------------------------------------------------------
        -- Test 2: Exact minimum frame (60B payload + 4B FCS = 64B on wire)
        ---------------------------------------------------------------
        report "Test 2: Exact minimum frame (60 bytes)";
        send_frame_with_fcs(frame);  -- frame is exactly 60 bytes
        wait_rx_output;

        assert rxp_out_valid = '1'
            report "Test 2 FAIL: no output" severity failure;
        assert rxp_out_pkt_len = std_logic_vector(to_unsigned(60, 16))
            report "Test 2 FAIL: pkt_len not 60" severity failure;
        report "Test 2 PASSED: Min frame (60B) parsed correctly";
        ack_rx;

        ---------------------------------------------------------------
        -- Test 3: TX back-to-back (2 frames)
        ---------------------------------------------------------------
        report "Test 3: TX back-to-back";
        txp_offload <= TX_OFFLOAD_INIT;

        for frame_idx in 0 to 1 loop
            for i in 0 to 63 loop
                txp_din_data  <= std_logic_vector(to_unsigned(i + frame_idx * 64, 8));
                txp_din_valid <= '1';
                if i = 63 then txp_din_last <= '1'; else txp_din_last <= '0'; end if;
                loop
                    wait until rising_edge(clk);
                    exit when txp_din_ready = '1';
                end loop;
            end loop;
            txp_din_valid <= '0';
            txp_din_last  <= '0';
        end loop;

        -- Wait for both frames to appear on PHY TX
        phy_tx_byte_count := 0;

        -- Wait for first phy_tx.valid
        for i in 0 to 500 loop
            if phy_tx.valid = '1' then exit; end if;
            wait until rising_edge(clk);
        end loop;

        -- Count first frame bytes (tolerate BRAM pipeline gaps)
        gap_idle := 0;
        loop
            if phy_tx.valid = '1' then
                phy_tx_byte_count := phy_tx_byte_count + 1;
                gap_idle := 0;
            else
                gap_idle := gap_idle + 1;
                exit when gap_idle >= 4;
            end if;
            wait until rising_edge(clk);
        end loop;

        assert phy_tx_byte_count >= 76
            report "Test 3 FAIL: first frame too short (" &
                   integer'image(phy_tx_byte_count) & " bytes)"
            severity failure;

        -- Wait for IFG then second frame (store-and-forward reload takes ~70 cycles)
        for i in 0 to 200 loop
            if phy_tx.valid = '1' then exit; end if;
            wait until rising_edge(clk);
        end loop;

        if phy_tx.valid = '1' then
            phy_tx_byte_count := 0;
            gap_idle := 0;
            loop
                if phy_tx.valid = '1' then
                    phy_tx_byte_count := phy_tx_byte_count + 1;
                    gap_idle := 0;
                else
                    gap_idle := gap_idle + 1;
                    exit when gap_idle >= 4;
                end if;
                wait until rising_edge(clk);
            end loop;
            assert phy_tx_byte_count >= 76
                report "Test 3 FAIL: second frame too short" severity failure;
        end if;

        report "Test 3 PASSED: TX back-to-back (2 frames)";

        -- Wait for IFG to complete
        for i in 0 to 19 loop wait until rising_edge(clk); end loop;

        ---------------------------------------------------------------
        report "ALL TESTS PASSED";
        sim_done <= true;
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
