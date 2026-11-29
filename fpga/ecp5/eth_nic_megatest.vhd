-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_nic_megatest.vhd
-- Standard: VHDL-2008
-- ECP5 FPGA test: Full NIC integration megatest
-- Phase 12 of Ethernet NIC LED validation
--
-- Instantiates all NIC modules (minus PHY, PCI config, mailbox, MDIO,
-- EP-ISA, MSI-X) plus a BRAM AXI slave for test memory. A test FSM
-- pre-loads BRAM, configures registers, triggers TX+RX data paths,
-- and verifies results via LEDs.
--
-- Tests:
--   1: Register write/read MAC_ADDR_LO = 0xDEADBEEF
--   2: Register write/read RSS_KEY[0] = 0x12345678
--   3: TX+RX path -> TX head_ptr = 0x0001 (TX completed)
--   4: TX cpl status byte at TX_CPL_BASE+6 = 0x00
--   5: RX cpl pkt_len byte at RX_CPL_BASE+4 = 0x3C
--   6: RX data integrity: BRAM at RX_BUF0_BASE+0 = 0x02
--   7: Stats TX_FRAMES counter non-zero
--   8: IRQ coalescing fired at least once
--
-- LED protocol: LED7=heartbeat, LED6:0=test# during run, knight rider=PASS

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.eth_regs_pkg.all;
use work.axi4_pkg.all;

entity eth_nic_megatest is
    port (
        sys_clk  : in  std_logic;
        pll_lock : in  std_logic;
        led_o    : out std_logic_vector(7 downto 0)
    );
end entity eth_nic_megatest;

architecture rtl of eth_nic_megatest is

    ---------------------------------------------------------------------------
    -- Types
    ---------------------------------------------------------------------------
    type byte_array_t is array (natural range <>) of std_logic_vector(7 downto 0);

    type cfg_entry_t is record
        addr  : std_logic_vector(15 downto 0);
        wdata : std_logic_vector(31 downto 0);
    end record cfg_entry_t;
    type cfg_table_t is array (natural range <>) of cfg_entry_t;

    ---------------------------------------------------------------------------
    -- BRAM Layout Constants
    -- TX desc: 4 x TX_DESC_BYTES(64) = 256B at 0x000
    -- TX cpl:  4 x DMA_CPL_BYTES(32)  = 128B at 0x100
    -- RX desc: 4 x RX_DESC_BYTES(64) = 256B at 0x200
    -- RX cpl:  4 x DMA_CPL_BYTES(32)  = 128B at 0x300 (= RX_DESC_BASE + 4*64)
    -- Pkt data: 60B at 0x400
    -- RX buf0: 256B at 0x500
    ---------------------------------------------------------------------------
    constant TX_DESC_BASE  : natural := 16#000#;
    constant TX_CPL_BASE   : natural := 16#100#;
    constant RX_DESC_BASE  : natural := 16#200#;
    constant RX_CPL_BASE   : natural := 16#300#;
    constant PKT_DATA_BASE : natural := 16#400#;
    constant RX_BUF0_BASE  : natural := 16#500#;

    ---------------------------------------------------------------------------
    -- TX Descriptor 0 (64 bytes, little-endian)
    ---------------------------------------------------------------------------
    constant TX_DESC0 : byte_array_t(0 to 63) := (
        -- flags lo/hi
        x"00", x"00",
        -- vlan_tci lo/hi
        x"00", x"00",
        -- nsegs lo/hi
        x"01", x"00",
        -- csum_start, csum_off
        x"00", x"00",
        -- opaque [31:0] = 0xDEAD0001
        x"01", x"00", x"AD", x"DE",
        -- seg0.addr [63:0] = 0x0000000000000400
        x"00", x"04", x"00", x"00", x"00", x"00", x"00", x"00",
        -- seg0.len [15:0] = 60
        x"3C", x"00",
        -- seg0.rsv + unused segs (42 bytes)
        x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00", x"00", x"00"
    );

    ---------------------------------------------------------------------------
    -- RX Descriptor 0 (64 bytes, same S/G layout as TX descriptor)
    ---------------------------------------------------------------------------
    constant RX_DESC0 : byte_array_t(0 to 63) := (
        -- flags lo/hi
        x"00", x"00",
        -- reserved0 lo/hi
        x"00", x"00",
        -- nsegs lo/hi = 1
        x"01", x"00",
        -- reserved1 lo/hi
        x"00", x"00",
        -- opaque [31:0] = 0xBEEF0001
        x"01", x"00", x"EF", x"BE",
        -- seg0.addr [63:0] = 0x0000000000000500
        x"00", x"05", x"00", x"00", x"00", x"00", x"00", x"00",
        -- seg0.len [15:0] = 0x0100 = 256
        x"00", x"01",
        -- seg0.rsv + unused segs (42 bytes)
        x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00", x"00", x"00",
        x"00", x"00", x"00", x"00", x"00", x"00", x"00", x"00"
    );

    ---------------------------------------------------------------------------
    -- Packet Data (60 bytes at 0x400)
    ---------------------------------------------------------------------------
    constant PKT_DATA : byte_array_t(0 to 59) := (
        -- dst_mac: 02:00:00:00:00:02
        x"02", x"00", x"00", x"00", x"00", x"02",
        -- src_mac: 02:00:00:00:00:01
        x"02", x"00", x"00", x"00", x"00", x"01",
        -- ethertype: 0x0800 (IPv4)
        x"08", x"00",
        -- IPv4 header (20 bytes)
        x"45", x"00", x"00", x"2E",  -- ver/ihl, dscp, total_len=46
        x"00", x"01", x"00", x"00",  -- ident, flags/frag
        x"40", x"11", x"00", x"00",  -- ttl=64, proto=UDP(17), hdr_csum=0
        x"C0", x"A8", x"01", x"01",  -- src_ip: 192.168.1.1
        x"C0", x"A8", x"01", x"02",  -- dst_ip: 192.168.1.2
        -- UDP header (8 bytes)
        x"13", x"88", x"13", x"89",  -- src_port=5000, dst_port=5001
        x"00", x"1A", x"00", x"00",  -- length=26, checksum=0
        -- Payload (18 bytes)
        x"48", x"65", x"6C", x"6C", x"6F", x"20",
        x"57", x"6F", x"72", x"6C", x"64", x"21",
        x"00", x"00", x"00", x"00", x"00", x"00"
    );

    ---------------------------------------------------------------------------
    -- Configuration Table
    ---------------------------------------------------------------------------
    constant CFG_TABLE : cfg_table_t(0 to 9) := (
        (x"0020", x"DEADBEEF"),     -- MAC_ADDR_LO
        (x"0024", x"0000BEEF"),     -- MAC_ADDR_HI
        (x"0110", x"12345678"),     -- RSS_KEY[0]
        (x"1004", x"00000200"),     -- RXQ0 RING_BASE_LO
        (x"1008", x"00000000"),     -- RXQ0 RING_BASE_HI
        (x"1000", x"00000001"),     -- RXQ0 CTRL (enable)
        (x"2004", x"00000000"),     -- TXQ0 RING_BASE_LO
        (x"2008", x"00000000"),     -- TXQ0 RING_BASE_HI
        (x"2000", x"00000001"),     -- TXQ0 CTRL (enable)
        (x"0008", x"00000002")      -- DEV_CTRL (DCTRL_ENABLE=bit 1)
    );

    ---------------------------------------------------------------------------
    -- FSM States
    ---------------------------------------------------------------------------
    type state_t is (
        ST_RST, ST_LOAD,
        ST_CFG, ST_CFG_WAIT,
        ST_T1_RD, ST_T1_WAIT, ST_T1_CHK,
        ST_T2_RD, ST_T2_WAIT, ST_T2_CHK,
        ST_DB_RXQ, ST_DB_TXQ, ST_WAIT_TXRX,
        ST_T3,
        ST_T4_RD, ST_T4_PRIME, ST_T4_CHK,
        ST_T5_RD, ST_T5_PRIME, ST_T5_CHK,
        ST_T6_RD, ST_T6_PRIME, ST_T6_CHK,
        ST_T7_RD, ST_T7_WAIT, ST_T7_CHK,
        ST_T8,
        ST_PASS, ST_FAIL
    );
    signal state : state_t := ST_RST;

    -- Reset synchronizer (from PLL lock)
    signal rst_sr : std_logic_vector(3 downto 0) := (others => '1');
    signal rst    : std_logic;

    ---------------------------------------------------------------------------
    -- Registers outputs
    ---------------------------------------------------------------------------
    signal dev_ctrl         : std_logic_vector(31 downto 0) := (others => '0');
    signal rss_key          : std_logic_vector(319 downto 0) := (others => '0');
    signal rss_indir        : std_logic_vector(255 downto 0) := (others => '0');
    signal rxq0_ctrl        : std_logic_vector(31 downto 0) := (others => '0');
    signal rxq0_base_lo     : std_logic_vector(31 downto 0) := (others => '0');
    signal rxq0_base_hi     : std_logic_vector(31 downto 0) := (others => '0');
    signal txq0_ctrl        : std_logic_vector(31 downto 0) := (others => '0');
    signal txq0_base_lo     : std_logic_vector(31 downto 0) := (others => '0');
    signal txq0_base_hi     : std_logic_vector(31 downto 0) := (others => '0');
    signal rxq0_doorbell    : std_logic := '0';
    signal rxq0_doorbell_val: std_logic_vector(15 downto 0) := (others => '0');
    signal txq0_doorbell    : std_logic := '0';
    signal txq0_doorbell_val: std_logic_vector(15 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Register bus
    ---------------------------------------------------------------------------
    signal reg_bus_drv     : reg_bus_t := REG_BUS_INIT;
    signal reg_bus_rd_out  : reg_bus_rd_t := REG_BUS_RD_INIT;
    signal reg_rd_valid    : std_logic := '0';

    ---------------------------------------------------------------------------
    -- PHY loopback
    ---------------------------------------------------------------------------
    signal phy_tx : eth_phy_if_tx_t := ETH_PHY_IF_TX_INIT;
    signal phy_rx : eth_phy_if_rx_t := ETH_PHY_IF_RX_INIT;

    ---------------------------------------------------------------------------
    -- MAC
    ---------------------------------------------------------------------------
    signal mac_rx_data      : std_logic_vector(7 downto 0) := (others => '0');
    signal mac_rx_valid     : std_logic := '0';
    signal mac_rx_last      : std_logic := '0';
    signal mac_rx_error     : std_logic := '0';
    signal mac_rx_frame_len : std_logic_vector(15 downto 0) := (others => '0');
    signal mac_tx_data      : std_logic_vector(7 downto 0) := (others => '0');
    signal mac_tx_valid     : std_logic := '0';
    signal mac_tx_ready     : std_logic := '0';
    signal mac_tx_last      : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Packet buffer
    ---------------------------------------------------------------------------
    signal pktbuf_rd_data      : std_logic_vector(7 downto 0) := (others => '0');
    signal pktbuf_rd_valid     : std_logic := '0';
    signal pktbuf_rd_last      : std_logic := '0';
    signal pktbuf_rd_ready     : std_logic := '0';
    signal pktbuf_dma_rd_data  : std_logic_vector(7 downto 0) := (others => '0');
    signal pktbuf_dma_rd_valid : std_logic := '0';
    signal pktbuf_dma_rd_last  : std_logic := '0';
    signal pktbuf_dma_rd_ready : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Flow table
    ---------------------------------------------------------------------------
    signal flow_lu_req : flow_lu_req_t := FLOW_LU_REQ_INIT;
    signal flow_lu_rsp : flow_lu_rsp_t := FLOW_LU_RSP_INIT;

    ---------------------------------------------------------------------------
    -- RX pipe outputs
    ---------------------------------------------------------------------------
    signal rxp_out_valid      : std_logic := '0';
    signal rxp_out_pkt_len    : std_logic_vector(15 downto 0) := (others => '0');
    signal rxp_out_rss_hash   : std_logic_vector(31 downto 0) := (others => '0');
    signal rxp_out_vlan_tci   : std_logic_vector(15 downto 0) := (others => '0');
    signal rxp_out_csum_flags : std_logic_vector(7 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- TX pipe
    ---------------------------------------------------------------------------
    signal txp_din_data  : std_logic_vector(7 downto 0) := (others => '0');
    signal txp_din_valid : std_logic := '0';
    signal txp_din_last  : std_logic := '0';
    signal txp_din_ready : std_logic := '0';
    signal txp_tx_done   : std_logic := '0';
    signal txp_pkt_len   : std_logic_vector(15 downto 0) := (others => '0');
    signal txr_offload   : tx_offload_t := TX_OFFLOAD_INIT;

    ---------------------------------------------------------------------------
    -- TX ring
    ---------------------------------------------------------------------------
    signal txr_head_ptr    : std_logic_vector(15 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- RX ring
    ---------------------------------------------------------------------------
    signal rxr_pkt_done    : std_logic := '0';
    signal rxr_head_ptr    : std_logic_vector(15 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- AXI4 mux signals (TX ring + RX ring -> BRAM slave)
    ---------------------------------------------------------------------------
    signal tx_axi_m2s : axi4_m2s_t := AXI4_M2S_INIT;
    signal tx_axi_s2m : axi4_s2m_t := AXI4_S2M_INIT;
    signal rx_axi_m2s : axi4_m2s_t := AXI4_M2S_INIT;
    signal rx_axi_s2m : axi4_s2m_t := AXI4_S2M_INIT;
    signal mux_m2s    : axi4_m2s_t := AXI4_M2S_INIT;
    signal mux_s2m    : axi4_s2m_t := AXI4_S2M_INIT;

    ---------------------------------------------------------------------------
    -- Stats
    ---------------------------------------------------------------------------
    signal stat_rx_frame : std_logic := '0';
    signal stat_tx_frame : std_logic := '0';
    signal stat_rx_bytes : std_logic_vector(15 downto 0) := (others => '0');
    signal stat_tx_bytes : std_logic_vector(15 downto 0) := (others => '0');
    signal stat_addr     : std_logic_vector(5 downto 0) := (others => '0');
    signal stat_rd_en    : std_logic := '0';
    signal stat_rd_data  : std_logic_vector(31 downto 0) := (others => '0');
    signal stat_rd_valid : std_logic := '0';

    ---------------------------------------------------------------------------
    -- IRQ coalescing
    ---------------------------------------------------------------------------
    signal irq_coal_req : std_logic := '0';

    ---------------------------------------------------------------------------
    -- BRAM direct access
    ---------------------------------------------------------------------------
    signal da_addr  : std_logic_vector(11 downto 0) := (others => '0');
    signal da_wdata : std_logic_vector(7 downto 0) := (others => '0');
    signal da_wen   : std_logic := '0';
    signal da_rdata : std_logic_vector(7 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Test FSM signals
    ---------------------------------------------------------------------------
    signal test_num  : unsigned(3 downto 0) := (others => '0');
    signal fail_test : unsigned(3 downto 0) := (others => '0');
    signal irq_seen  : std_logic := '0';
    signal timeout   : unsigned(23 downto 0) := (others => '0');
    signal load_idx  : natural range 0 to 255 := 0;
    signal cfg_idx   : natural range 0 to 15 := 0;

    ---------------------------------------------------------------------------
    -- LED signals
    ---------------------------------------------------------------------------
    signal hb_cnt    : unsigned(23 downto 0) := (others => '0');
    signal kr_reg    : std_logic_vector(6 downto 0) := "0000001";
    signal kr_dir    : std_logic := '0';
    signal kr_cnt    : unsigned(21 downto 0) := (others => '0');
    signal pass_flag : std_logic := '0';
    signal fail_flag : std_logic := '0';

begin

    -- Reset synchronizer
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            rst_sr <= rst_sr(2 downto 0) & (not pll_lock);
        end if;
    end process;
    rst <= rst_sr(3);

    ---------------------------------------------------------------------------
    -- 1. AXI4 Mux: TX ring + RX ring -> BRAM slave
    ---------------------------------------------------------------------------
    u_axi_mux : entity work.eth_axi_mux_2to1
        port map (
            clk   => sys_clk,
            rst   => rst,
            a_m2s => tx_axi_m2s,
            a_s2m => tx_axi_s2m,
            b_m2s => rx_axi_m2s,
            b_s2m => rx_axi_s2m,
            m_m2s => mux_m2s,
            m_s2m => mux_s2m
        );

    ---------------------------------------------------------------------------
    -- 2. BRAM AXI Slave (4096 bytes)
    ---------------------------------------------------------------------------
    u_bram : entity work.eth_bram_axi_slave
        generic map (G_ADDR_BITS => 12)
        port map (
            clk      => sys_clk,
            rst      => rst,
            axi_in   => mux_m2s,
            axi_out  => mux_s2m,
            da_addr  => da_addr,
            da_wdata => da_wdata,
            da_wen   => da_wen,
            da_rdata => da_rdata
        );

    ---------------------------------------------------------------------------
    -- 3. Registers
    ---------------------------------------------------------------------------
    u_regs : entity work.eth_regs
        port map (
            clk               => sys_clk,
            rst               => rst,
            reg_bus           => reg_bus_drv,
            reg_bus_rd        => reg_bus_rd_out,
            reg_rd_valid      => reg_rd_valid,
            dev_ctrl          => dev_ctrl,
            mac_addr          => open,
            link_up           => '1',
            fw_ready          => '1',
            rss_key           => rss_key,
            rss_indir         => rss_indir,
            int_ctrl          => open,
            int_status        => (others => '0'),
            rxq0_ctrl         => rxq0_ctrl,
            rxq0_base_lo      => rxq0_base_lo,
            rxq0_base_hi      => rxq0_base_hi,
            txq0_ctrl         => txq0_ctrl,
            txq0_base_lo      => txq0_base_lo,
            txq0_base_hi      => txq0_base_hi,
            rxq0_doorbell     => rxq0_doorbell,
            rxq0_doorbell_val => rxq0_doorbell_val,
            txq0_doorbell     => txq0_doorbell,
            txq0_doorbell_val => txq0_doorbell_val
        );

    ---------------------------------------------------------------------------
    -- 4. MAC TX
    ---------------------------------------------------------------------------
    u_mac_tx : entity work.eth_mac_tx
        port map (
            clk      => sys_clk,
            rst      => rst,
            tx_data  => mac_tx_data,
            tx_valid => mac_tx_valid,
            tx_ready => mac_tx_ready,
            tx_last  => mac_tx_last,
            phy_out  => phy_tx
        );

    ---------------------------------------------------------------------------
    -- 12. MAC RX (loopback: phy_tx -> phy_rx)
    ---------------------------------------------------------------------------
    phy_rx.data  <= phy_tx.data;
    phy_rx.valid <= phy_tx.valid;
    phy_rx.last  <= phy_tx.last;
    phy_rx.error <= '0';

    u_mac_rx : entity work.eth_mac_rx
        port map (
            clk         => sys_clk,
            rst         => rst,
            phy_in      => phy_rx,
            rx_data     => mac_rx_data,
            rx_valid    => mac_rx_valid,
            rx_last     => mac_rx_last,
            rx_error    => mac_rx_error,
            vlan_detect => open,
            vlan_tci    => open,
            frame_len   => mac_rx_frame_len
        );

    ---------------------------------------------------------------------------
    -- 13. Packet Buffer RX
    ---------------------------------------------------------------------------
    u_pkt_buf : entity work.eth_pkt_buf_rx
        port map (
            clk          => sys_clk,
            rst          => rst,
            wr_data      => mac_rx_data,
            wr_valid     => mac_rx_valid,
            wr_last      => mac_rx_last,
            wr_error     => mac_rx_error,
            rd_data      => pktbuf_rd_data,
            rd_valid     => pktbuf_rd_valid,
            rd_last      => pktbuf_rd_last,
            rd_ready     => pktbuf_rd_ready,
            dma_rd_data  => pktbuf_dma_rd_data,
            dma_rd_valid => pktbuf_dma_rd_valid,
            dma_rd_last  => pktbuf_dma_rd_last,
            dma_rd_ready => pktbuf_dma_rd_ready,
            frame_count  => open,
            overflow     => open,
            drop_count   => open
        );

    ---------------------------------------------------------------------------
    -- 14. Flow Table (no inserts/deletes)
    ---------------------------------------------------------------------------
    u_flow_table : entity work.eth_flow_table
        generic map (G_NUM_ENTRIES => 4)
        port map (
            clk      => sys_clk,
            rst      => rst,
            lu_req   => flow_lu_req,
            lu_rsp   => flow_lu_rsp,
            ins_req  => FLOW_INS_REQ_INIT,
            ins_rsp  => open,
            del_req  => FLOW_DEL_REQ_INIT,
            del_rsp  => open,
            flush    => '0',
            lu2_req  => FLOW_LU_REQ_INIT,
            lu2_rsp  => open
        );

    ---------------------------------------------------------------------------
    -- 15. RX Pipe
    ---------------------------------------------------------------------------
    u_rx_pipe : entity work.eth_rx_pipe
        port map (
            clk            => sys_clk,
            rst            => rst,
            pkt_data       => pktbuf_rd_data,
            pkt_valid      => pktbuf_rd_valid,
            pkt_last       => pktbuf_rd_last,
            pkt_ready      => pktbuf_rd_ready,
            out_valid      => rxp_out_valid,
            out_queue      => open,
            out_action     => open,
            out_pkt_len    => rxp_out_pkt_len,
            out_ack        => rxr_pkt_done,
            parse_done     => open,
            parse_result   => open,
            rss_key        => rss_key,
            rss_indir      => rss_indir,
            flow_lu_in     => flow_lu_rsp,
            flow_lu_out    => flow_lu_req,
            out_rss_hash   => rxp_out_rss_hash,
            out_vlan_tci   => rxp_out_vlan_tci,
            out_csum_flags => rxp_out_csum_flags,
            episa_start    => open,
            episa_done     => '1',
            episa_action   => x"00",
            episa_error    => '0'
        );

    ---------------------------------------------------------------------------
    -- 16. TX Pipe (output -> mac_tx)
    ---------------------------------------------------------------------------
    u_tx_pipe : entity work.eth_tx_pipe
        port map (
            clk        => sys_clk,
            rst        => rst,
            din_data   => txp_din_data,
            din_valid  => txp_din_valid,
            din_last   => txp_din_last,
            din_ready  => txp_din_ready,
            tx_offload => txr_offload,
            dout_data  => mac_tx_data,
            dout_valid => mac_tx_valid,
            dout_last  => mac_tx_last,
            dout_ready => mac_tx_ready,
            tx_done    => txp_tx_done,
            tx_pkt_len => txp_pkt_len
        );

    ---------------------------------------------------------------------------
    -- 10. TX Ring (AXI burst master)
    ---------------------------------------------------------------------------
    u_tx_ring : entity work.eth_tx_ring
        port map (
            clk          => sys_clk,
            rst          => rst,
            ring_base    => txq0_base_hi & txq0_base_lo,
            ring_size    => x"0004",
            enable       => txq0_ctrl(0),
            axi_m2s     => tx_axi_m2s,
            axi_s2m     => tx_axi_s2m,
            tx_data      => txp_din_data,
            tx_valid     => txp_din_valid,
            tx_last      => txp_din_last,
            tx_ready     => txp_din_ready,
            tx_pipe_done => txp_tx_done,
            doorbell     => txq0_doorbell,
            doorbell_val => txq0_doorbell_val,
            tx_offload   => txr_offload,
            head_ptr     => txr_head_ptr,
            tail_ptr     => open,
            ring_empty   => open
        );

    ---------------------------------------------------------------------------
    -- 11. RX Ring (AXI burst master)
    ---------------------------------------------------------------------------
    u_rx_ring : entity work.eth_rx_ring
        port map (
            clk          => sys_clk,
            rst          => rst,
            ring_base    => rxq0_base_hi & rxq0_base_lo,
            ring_size    => x"0004",
            enable       => rxq0_ctrl(0),
            axi_m2s     => rx_axi_m2s,
            axi_s2m     => rx_axi_s2m,
            pkt_data     => pktbuf_dma_rd_data,
            pkt_valid    => pktbuf_dma_rd_valid,
            pkt_last     => pktbuf_dma_rd_last,
            pkt_ready    => pktbuf_dma_rd_ready,
            pkt_avail    => rxp_out_valid,
            pkt_len      => rxp_out_pkt_len,
            pkt_status   => rxp_out_csum_flags,
            pkt_done     => rxr_pkt_done,
            pkt_rss_hash => rxp_out_rss_hash,
            pkt_vlan_tci => rxp_out_vlan_tci,
            doorbell     => rxq0_doorbell,
            doorbell_val => rxq0_doorbell_val,
            head_ptr     => rxr_head_ptr,
            tail_ptr     => open,
            ring_empty   => open
        );

    ---------------------------------------------------------------------------
    -- 21. Statistics
    ---------------------------------------------------------------------------
    stat_rx_frame <= mac_rx_last and (not mac_rx_error);
    stat_tx_frame <= txp_tx_done;
    stat_rx_bytes <= mac_rx_frame_len;
    stat_tx_bytes <= txp_pkt_len;

    u_stats : entity work.eth_stats
        port map (
            clk          => sys_clk,
            rst          => rst,
            rx_frame     => stat_rx_frame,
            rx_bytes     => stat_rx_bytes,
            rx_error     => '0',
            rx_drop      => '0',
            tx_frame     => stat_tx_frame,
            tx_bytes     => stat_tx_bytes,
            tx_error     => '0',
            stat_addr    => stat_addr,
            stat_rd_en   => stat_rd_en,
            stat_rd_data => stat_rd_data,
            stat_rd_valid=> stat_rd_valid
        );

    ---------------------------------------------------------------------------
    -- 22. IRQ Coalescing
    ---------------------------------------------------------------------------
    u_irq_coal : entity work.eth_irq_coal
        port map (
            clk          => sys_clk,
            rst          => rst,
            pkt_thresh   => x"01",
            timer_thresh => x"FFFF",
            enable       => dev_ctrl(1),
            pkt_done     => rxr_pkt_done,
            irq_req      => irq_coal_req
        );

    ---------------------------------------------------------------------------
    -- IRQ latch
    ---------------------------------------------------------------------------
    p_irq_latch : process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            if rst = '1' then
                irq_seen <= '0';
            elsif irq_coal_req = '1' then
                irq_seen <= '1';
            end if;
        end if;
    end process p_irq_latch;

    ---------------------------------------------------------------------------
    -- Heartbeat counter
    ---------------------------------------------------------------------------
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            hb_cnt <= hb_cnt + 1;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Knight rider sweep
    ---------------------------------------------------------------------------
    process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            if pass_flag = '1' then
                kr_cnt <= kr_cnt + 1;
                if kr_cnt = 0 then
                    if kr_dir = '0' then
                        kr_reg <= kr_reg(5 downto 0) & '0';
                        if kr_reg(5) = '1' then
                            kr_dir <= '1';
                        end if;
                    else
                        kr_reg <= '0' & kr_reg(6 downto 1);
                        if kr_reg(1) = '1' then
                            kr_dir <= '0';
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- LED output
    ---------------------------------------------------------------------------
    -- LEDs are active-low on ECP5-5G-EVN
    led_o(7) <= not hb_cnt(23);
    led_o(6 downto 0) <= not kr_reg when pass_flag = '1'
                          else not std_logic_vector(resize(fail_test, 7)) when fail_flag = '1'
                          else not std_logic_vector(resize(test_num, 7));

    ---------------------------------------------------------------------------
    -- Main Test FSM
    ---------------------------------------------------------------------------
    p_fsm : process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            if rst = '1' then
                state       <= ST_RST;
                test_num    <= (others => '0');
                fail_test   <= (others => '0');
                pass_flag   <= '0';
                fail_flag   <= '0';
                load_idx    <= 0;
                cfg_idx     <= 0;
                timeout     <= (others => '0');
                da_wen      <= '0';
                da_addr     <= (others => '0');
                da_wdata    <= (others => '0');
                reg_bus_drv <= REG_BUS_INIT;
                stat_addr   <= (others => '0');
                stat_rd_en  <= '0';
            else
                -- Default: deassert write enables
                da_wen            <= '0';
                reg_bus_drv.wen   <= '0';
                reg_bus_drv.ren   <= '0';
                stat_rd_en        <= '0';

                case state is

                    -------------------------------------------------------
                    -- Reset wait (1 cycle)
                    -------------------------------------------------------
                    when ST_RST =>
                        state    <= ST_LOAD;
                        load_idx <= 0;

                    -------------------------------------------------------
                    -- Pre-load BRAM: TX desc(64) + RX desc(64) + pkt(60)
                    -------------------------------------------------------
                    when ST_LOAD =>
                        da_wen <= '1';
                        if load_idx < 64 then
                            da_addr  <= std_logic_vector(to_unsigned(TX_DESC_BASE + load_idx, 12));
                            da_wdata <= TX_DESC0(load_idx);
                        elsif load_idx < 128 then
                            da_addr  <= std_logic_vector(to_unsigned(RX_DESC_BASE + (load_idx - 64), 12));
                            da_wdata <= RX_DESC0(load_idx - 64);
                        elsif load_idx < 188 then
                            da_addr  <= std_logic_vector(to_unsigned(PKT_DATA_BASE + (load_idx - 128), 12));
                            da_wdata <= PKT_DATA(load_idx - 128);
                        end if;
                        if load_idx = 187 then
                            da_wen  <= '0';
                            state   <= ST_CFG;
                            cfg_idx <= 0;
                        else
                            load_idx <= load_idx + 1;
                        end if;

                    -------------------------------------------------------
                    -- Register configuration
                    -------------------------------------------------------
                    when ST_CFG =>
                        reg_bus_drv.addr  <= CFG_TABLE(cfg_idx).addr;
                        reg_bus_drv.wdata <= CFG_TABLE(cfg_idx).wdata;
                        reg_bus_drv.wen   <= '1';
                        state             <= ST_CFG_WAIT;

                    when ST_CFG_WAIT =>
                        reg_bus_drv.wen <= '0';
                        if cfg_idx = 9 then
                            state <= ST_T1_RD;
                        else
                            cfg_idx <= cfg_idx + 1;
                            state   <= ST_CFG;
                        end if;

                    -------------------------------------------------------
                    -- Test 1: Read MAC_ADDR_LO
                    -------------------------------------------------------
                    when ST_T1_RD =>
                        test_num          <= x"1";
                        reg_bus_drv.addr  <= x"0020";
                        reg_bus_drv.ren   <= '1';
                        state             <= ST_T1_WAIT;

                    when ST_T1_WAIT =>
                        reg_bus_drv.ren <= '0';
                        if reg_rd_valid = '1' then
                            state <= ST_T1_CHK;
                        end if;

                    when ST_T1_CHK =>
                        if reg_bus_rd_out.rdata = x"DEADBEEF" then
                            state <= ST_T2_RD;
                        else
                            fail_test <= x"1";
                            state     <= ST_FAIL;
                        end if;

                    -------------------------------------------------------
                    -- Test 2: Read RSS_KEY[0]
                    -------------------------------------------------------
                    when ST_T2_RD =>
                        test_num          <= x"2";
                        reg_bus_drv.addr  <= x"0110";
                        reg_bus_drv.ren   <= '1';
                        state             <= ST_T2_WAIT;

                    when ST_T2_WAIT =>
                        reg_bus_drv.ren <= '0';
                        if reg_rd_valid = '1' then
                            state <= ST_T2_CHK;
                        end if;

                    when ST_T2_CHK =>
                        if reg_bus_rd_out.rdata = x"12345678" then
                            state <= ST_DB_RXQ;
                        else
                            fail_test <= x"2";
                            state     <= ST_FAIL;
                        end if;

                    -------------------------------------------------------
                    -- Doorbell RXQ: write TAIL=1
                    -------------------------------------------------------
                    when ST_DB_RXQ =>
                        test_num          <= x"3";
                        reg_bus_drv.addr  <= x"1014";  -- RXQ0_BASE + RXQ_OFF_TAIL
                        reg_bus_drv.wdata <= x"00000001";
                        reg_bus_drv.wen   <= '1';
                        state             <= ST_DB_TXQ;

                    -------------------------------------------------------
                    -- Doorbell TXQ: write TAIL=1
                    -------------------------------------------------------
                    when ST_DB_TXQ =>
                        reg_bus_drv.wen   <= '0';
                        -- One cycle gap, then write TXQ tail
                        reg_bus_drv.addr  <= x"2014";  -- TXQ0_BASE + TXQ_OFF_TAIL
                        reg_bus_drv.wdata <= x"00000001";
                        reg_bus_drv.wen   <= '1';
                        state             <= ST_WAIT_TXRX;

                    -------------------------------------------------------
                    -- Wait for TX+RX to complete
                    -------------------------------------------------------
                    when ST_WAIT_TXRX =>
                        reg_bus_drv.wen <= '0';
                        timeout <= timeout + 1;
                        if txr_head_ptr = x"0001" and rxr_head_ptr = x"0001" then
                            state <= ST_T3;
                        elsif timeout = x"FFFFFF" then
                            fail_test <= x"3";
                            state     <= ST_FAIL;
                        end if;

                    -------------------------------------------------------
                    -- Test 3: TX head = 1 (already verified)
                    -------------------------------------------------------
                    when ST_T3 =>
                        test_num <= x"3";
                        state    <= ST_T4_RD;

                    -------------------------------------------------------
                    -- Test 4: TX cpl status byte at TX_CPL_BASE+6
                    -------------------------------------------------------
                    when ST_T4_RD =>
                        test_num <= x"4";
                        da_addr  <= std_logic_vector(to_unsigned(TX_CPL_BASE + 6, 12));
                        state    <= ST_T4_PRIME;

                    when ST_T4_PRIME =>
                        state <= ST_T4_CHK;

                    when ST_T4_CHK =>
                        if da_rdata = x"00" then
                            state <= ST_T5_RD;
                        else
                            fail_test <= x"4";
                            state     <= ST_FAIL;
                        end if;

                    -------------------------------------------------------
                    -- Test 5: RX cpl pkt_len byte at RX_CPL_BASE+4 = 0x304
                    -------------------------------------------------------
                    when ST_T5_RD =>
                        test_num <= x"5";
                        da_addr  <= std_logic_vector(to_unsigned(RX_CPL_BASE + 4, 12));
                        state    <= ST_T5_PRIME;

                    when ST_T5_PRIME =>
                        state <= ST_T5_CHK;

                    when ST_T5_CHK =>
                        if da_rdata = x"3C" then
                            state <= ST_T6_RD;
                        else
                            fail_test <= x"5";
                            state     <= ST_FAIL;
                        end if;

                    -------------------------------------------------------
                    -- Test 6: RX data integrity at RX_BUF0_BASE
                    -------------------------------------------------------
                    when ST_T6_RD =>
                        test_num <= x"6";
                        da_addr  <= std_logic_vector(to_unsigned(RX_BUF0_BASE, 12));
                        state    <= ST_T6_PRIME;

                    when ST_T6_PRIME =>
                        state <= ST_T6_CHK;

                    when ST_T6_CHK =>
                        if da_rdata = x"02" then
                            state <= ST_T7_RD;
                        else
                            fail_test <= x"6";
                            state     <= ST_FAIL;
                        end if;

                    -------------------------------------------------------
                    -- Test 7: Stats TX_FRAMES
                    -------------------------------------------------------
                    when ST_T7_RD =>
                        test_num   <= x"7";
                        stat_addr  <= "000000";  -- STAT_OFF_TX_FRAMES / 4 = 0
                        stat_rd_en <= '1';
                        state      <= ST_T7_WAIT;

                    when ST_T7_WAIT =>
                        stat_rd_en <= '0';
                        if stat_rd_valid = '1' then
                            state <= ST_T7_CHK;
                        end if;

                    when ST_T7_CHK =>
                        if stat_rd_data /= x"00000000" then
                            state <= ST_T8;
                        else
                            fail_test <= x"7";
                            state     <= ST_FAIL;
                        end if;

                    -------------------------------------------------------
                    -- Test 8: IRQ coalescing fired
                    -------------------------------------------------------
                    when ST_T8 =>
                        test_num <= x"8";
                        if irq_seen = '1' then
                            state <= ST_PASS;
                        else
                            fail_test <= x"8";
                            state     <= ST_FAIL;
                        end if;

                    -------------------------------------------------------
                    -- PASS / FAIL
                    -------------------------------------------------------
                    when ST_PASS =>
                        pass_flag <= '1';

                    when ST_FAIL =>
                        fail_flag <= '1';

                end case;
            end if;
        end if;
    end process p_fsm;

end architecture rtl;
