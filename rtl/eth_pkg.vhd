-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_pkg.vhd
-- Standard: VHDL-2008
-- Ethernet NIC core types, constants, and record definitions
-- Reference: design.md Ethernet NIC specification

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.safe_numeric_pkg.all;

package eth_pkg is

    ---------------------------------------------------------------------------
    -- Ethernet Protocol Constants
    ---------------------------------------------------------------------------
    constant ETH_PREAMBLE_BYTE  : std_logic_vector(7 downto 0) := x"55";
    constant ETH_SFD_BYTE       : std_logic_vector(7 downto 0) := x"D5";
    constant ETH_PREAMBLE_COUNT : natural := 7;   -- 7 bytes of 0x55
    constant ETH_FCS_BYTES      : natural := 4;
    constant ETH_IFG_BYTES      : natural := 12;   -- inter-frame gap
    constant ETH_MAC_BYTES      : natural := 6;
    constant ETH_ETYPE_OFFSET   : natural := 12;   -- byte offset of ethertype
    constant ETH_VLAN_TCI_OFFSET : natural := 14;   -- byte offset of VLAN TCI
    constant ETH_VLAN_TAG_BYTES : natural := 4;    -- VLAN tag insertion size

    -- Ethertype values
    constant ETYPE_VLAN         : std_logic_vector(15 downto 0) := x"8100";
    constant ETYPE_IPV4         : std_logic_vector(15 downto 0) := x"0800";
    constant ETYPE_IPV6         : std_logic_vector(15 downto 0) := x"86DD";
    constant ETYPE_ARP          : std_logic_vector(15 downto 0) := x"0806";

    -- IP protocol numbers
    constant IPPROTO_TCP        : std_logic_vector(7 downto 0) := x"06";
    constant IPPROTO_UDP        : std_logic_vector(7 downto 0) := x"11";

    ---------------------------------------------------------------------------
    -- Configuration Constants
    ---------------------------------------------------------------------------
    constant ETH_NUM_RXQ        : natural := 8;
    constant ETH_NUM_TXQ        : natural := 8;
    constant ETH_MAX_PKT        : natural := 2048;
    constant ETH_MIN_PKT        : natural := 64;
    constant ETH_MAX_SG_SEGS    : natural := 4;
    constant ETH_MAX_QUEUES     : natural := 8;
    constant ETH_MSIX_VECTORS   : natural := 17; -- 8 RX + 8 TX + 1 async
    constant ETH_DEFAULT_RING_SIZE : std_logic_vector(15 downto 0) := x"0010"; -- 16 entries
    constant ETH_IRQ_PKT_THRESH : std_logic_vector(7 downto 0)  := x"01";  -- fire after 1 pkt
    constant ETH_IRQ_TIMER_THRESH : std_logic_vector(15 downto 0) := x"FFFF"; -- long timeout

    -- EP-ISA budgets
    constant EP_MAX_INSNS       : natural := 512;
    constant EP_MAX_MAP_OPS     : natural := 8;
    constant EP_MAX_LOOP_ITER   : natural := 8;
    constant EP_NUM_REGS        : natural := 16;

    -- EP-ISA flow control opcodes
    constant EP_FLOW_INSERT     : std_logic_vector(3 downto 0) := x"1";
    constant EP_FLOW_DELETE     : std_logic_vector(3 downto 0) := x"2";
    constant EP_FLOW_FLUSH      : std_logic_vector(3 downto 0) := x"3";

    -- RSS
    constant RSS_KEY_BYTES      : natural := 40;
    constant RSS_INDIR_SIZE     : natural := 32;

    -- Flow table
    constant FLOW_TABLE_WAYS    : natural := 4;
    constant FLOW_TABLE_ENTRIES : natural := 256;

    ---------------------------------------------------------------------------
    -- PHY Streaming Interface Record
    ---------------------------------------------------------------------------
    type eth_phy_if_tx_t is record
        data    : std_logic_vector(7 downto 0);
        valid   : std_logic;
        last    : std_logic;
    end record eth_phy_if_tx_t;

    constant ETH_PHY_IF_TX_INIT : eth_phy_if_tx_t := (
        data  => (others => '0'),
        valid => '0',
        last  => '0'
    );

    type eth_phy_if_rx_t is record
        data    : std_logic_vector(7 downto 0);
        valid   : std_logic;
        last    : std_logic;
        error   : std_logic;
    end record eth_phy_if_rx_t;

    constant ETH_PHY_IF_RX_INIT : eth_phy_if_rx_t := (
        data  => (others => '0'),
        valid => '0',
        last  => '0',
        error => '0'
    );

    ---------------------------------------------------------------------------
    -- MAC Streaming Interface (internal, with ready)
    ---------------------------------------------------------------------------
    type eth_stream_t is record
        data    : std_logic_vector(7 downto 0);
        valid   : std_logic;
        ready   : std_logic;
        last    : std_logic;
        error   : std_logic;
    end record eth_stream_t;

    constant ETH_STREAM_INIT : eth_stream_t := (
        data  => (others => '0'),
        valid => '0',
        ready => '0',
        last  => '0',
        error => '0'
    );

    ---------------------------------------------------------------------------
    -- Scatter/Gather Entry (shared by TX and RX descriptors)
    ---------------------------------------------------------------------------
    type sg_entry_t is record
        addr    : std_logic_vector(63 downto 0);
        len     : std_logic_vector(15 downto 0);
        rsv     : std_logic_vector(15 downto 0);
    end record sg_entry_t;

    constant SG_ENTRY_INIT : sg_entry_t := (
        addr => (others => '0'),
        len  => (others => '0'),
        rsv  => (others => '0')
    );

    type sg_array_t is array (0 to ETH_MAX_SG_SEGS - 1) of sg_entry_t;

    ---------------------------------------------------------------------------
    -- RX Descriptor (64 bytes) - host memory layout, 4 SG segments
    -- Mirrors TX descriptor for driver symmetry.
    -- Byte-offset layout:
    --   Bytes 0-1    flags
    --   Bytes 2-3    reserved_vlan
    --   Bytes 4-5    nsegs
    --   Bytes 6-7    reserved_ext
    --   Bytes 8-11   opaque
    --   Bytes 12-23  seg[0]: addr(8) + len(2) + rsv(2)
    --   Bytes 24-35  seg[1], 36-47 seg[2], 48-59 seg[3]
    --   Bytes 60-63  unused (pad to 64B)
    --
    -- Wire layout (512 bits, little-endian):
    --   [15:0]   flags      [31:16] reserved_vlan
    --   [47:32]  nsegs      [63:48] reserved_ext
    --   [95:64]  opaque
    --   SG seg[i] at bit 96+i*96: addr[63:0], len[15:0], rsv[15:0]
    ---------------------------------------------------------------------------
    type rx_desc_t is record
        flags         : std_logic_vector(15 downto 0);  -- reserved v0.1
        reserved_vlan : std_logic_vector(15 downto 0);
        nsegs         : std_logic_vector(15 downto 0);  -- 1..4
        reserved_ext  : std_logic_vector(15 downto 0);
        opaque        : std_logic_vector(31 downto 0);  -- driver cookie
        segs          : sg_array_t;
    end record rx_desc_t;

    constant RX_DESC_INIT : rx_desc_t := (
        flags         => (others => '0'),
        reserved_vlan => (others => '0'),
        nsegs         => (others => '0'),
        reserved_ext  => (others => '0'),
        opaque        => (others => '0'),
        segs          => (others => SG_ENTRY_INIT)
    );

    constant RX_DESC_BYTES : natural := 64;
    constant RX_DESC_SHIFT : natural := 6;  -- log2(64) for addr computation

    -- RX completion: uses dma_cpl_t (defined above)

    -- Checksum flag bits
    constant CSUM_IP_OK     : natural := 0;
    constant CSUM_L4_OK     : natural := 1;
    constant CSUM_IP_BAD    : natural := 2;
    constant CSUM_L4_BAD    : natural := 3;

    -- Error flag bits (unified for TX and RX completions)
    constant ERR_DMA        : natural := 0;  -- AXI bus error (both)
    constant ERR_TRUNC      : natural := 1;  -- truncation (both)
    constant ERR_PARSE      : natural := 2;  -- parser error (RX)
    constant ERR_PROG       : natural := 3;  -- EP-ISA error (RX)
    constant ERR_MAP        : natural := 4;  -- map error (RX)
    constant ERR_DESC       : natural := 5;  -- malformed descriptor (both)

    ---------------------------------------------------------------------------
    -- Unified DMA Completion (32 bytes) - host memory layout
    -- Cacheline alignment (64-byte lines):
    --   Descriptor = 64B = 1 cacheline (ring_base must be 64B-aligned)
    --   Completion = 32B = 1/2 cacheline (2 per line)
    --   Driver should batch completion reads by pairs for optimal perf
    --
    -- Beat 0 [127:0]:                              TX sets    RX sets
    --   [31:0]    opaque      driver cookie         yes        yes
    --   [47:32]   pkt_len     packet byte count     yes        yes
    --   [63:48]   err_flags   error bits            yes        yes
    --   [79:64]   qid         queue ID              yes        yes
    --   [95:80]   csum_flags  checksum results      0          yes
    --   [127:96]  rss_hash    RSS hash value        0          yes
    --
    -- Beat 1 [127:0]:
    --   [15:0]    vlan_tci    VLAN TCI              0          yes
    --   [31:16]   mark        flow/prog mark        0          yes
    --   [127:32]  reserved    future (timestamp)    0          0
    ---------------------------------------------------------------------------
    type dma_cpl_t is record
        opaque      : std_logic_vector(31 downto 0);
        pkt_len     : std_logic_vector(15 downto 0);
        err_flags   : std_logic_vector(15 downto 0);
        qid         : std_logic_vector(15 downto 0);
        csum_flags  : std_logic_vector(15 downto 0);
        rss_hash    : std_logic_vector(31 downto 0);
        vlan_tci    : std_logic_vector(15 downto 0);
        mark        : std_logic_vector(15 downto 0);
    end record dma_cpl_t;

    constant DMA_CPL_INIT : dma_cpl_t := (
        opaque     => (others => '0'),
        pkt_len    => (others => '0'),
        err_flags  => (others => '0'),
        qid        => (others => '0'),
        csum_flags => (others => '0'),
        rss_hash   => (others => '0'),
        vlan_tci   => (others => '0'),
        mark       => (others => '0')
    );

    constant DMA_CPL_BYTES : natural := 32;
    constant DMA_CPL_SHIFT : natural := 5;  -- log2(32) for addr computation

    ---------------------------------------------------------------------------
    -- TX Descriptor (64 bytes) - host memory layout, 4 SG segments
    -- Byte-offset layout:
    --   Bytes 0-1    flags
    --   Bytes 2-3    vlan_tci (TX) / reserved_vlan (RX)
    --   Bytes 4-5    nsegs
    --   Bytes 6-7    reserved_ext (TX: csum_start/csum_off)
    --   Bytes 8-11   opaque
    --   Bytes 12-23  seg[0]: addr(8) + len(2) + rsv(2)
    --   Bytes 24-35  seg[1], 36-47 seg[2], 48-59 seg[3]
    --   Bytes 60-63  unused (pad to 64B)
    --
    -- Wire layout (512 bits, little-endian):
    --   [15:0]   flags      [31:16] vlan_tci
    --   [47:32]  nsegs      [55:48] csum_start  [63:56] csum_off
    --   [95:64]  opaque
    --   SG seg[i] at bit 96+i*96: addr[63:0], len[15:0], rsv[15:0]
    ---------------------------------------------------------------------------
    type tx_desc_t is record
        flags       : std_logic_vector(15 downto 0);  -- CSUM_IP, CSUM_L4, VLAN_INSERT
        vlan_tci    : std_logic_vector(15 downto 0);  -- valid if VLAN_INSERT
        nsegs       : std_logic_vector(15 downto 0);  -- 1..4
        reserved    : std_logic_vector(15 downto 0);
        opaque      : std_logic_vector(31 downto 0);  -- driver cookie
        segs        : sg_array_t;
    end record tx_desc_t;

    constant TX_DESC_INIT : tx_desc_t := (
        flags    => (others => '0'),
        vlan_tci => (others => '0'),
        nsegs    => (others => '0'),
        reserved => (others => '0'),
        opaque   => (others => '0'),
        segs     => (others => SG_ENTRY_INIT)
    );

    constant TX_DESC_BYTES : natural := 64;
    constant TX_DESC_SHIFT : natural := 6;  -- log2(64) for addr computation

    -- TX descriptor flags
    constant TXF_CSUM_IP    : natural := 0;
    constant TXF_CSUM_L4    : natural := 1;
    constant TXF_VLAN_INSERT: natural := 2;

    -- TX completion: uses dma_cpl_t (defined above)

    ---------------------------------------------------------------------------
    -- Action Encoding (32 bits)
    ---------------------------------------------------------------------------
    -- bits[3:0]   type
    -- bits[15:4]  param (queue/prog/mark)
    -- bits[31:16] reserved
    constant ACT_PASS           : std_logic_vector(3 downto 0) := x"0";
    constant ACT_DROP           : std_logic_vector(3 downto 0) := x"1";
    constant ACT_MARK           : std_logic_vector(3 downto 0) := x"2";
    constant ACT_MIRROR         : std_logic_vector(3 downto 0) := x"3";
    constant ACT_REDIRECT_TXQ   : std_logic_vector(3 downto 0) := x"4";
    constant ACT_RUN_PROG       : std_logic_vector(3 downto 0) := x"5";
    constant ACT_PUNT           : std_logic_vector(3 downto 0) := x"6";

    function make_action(act_type : std_logic_vector(3 downto 0);
                         param    : std_logic_vector(11 downto 0))
        return std_logic_vector;

    function action_type(action : std_logic_vector(31 downto 0))
        return std_logic_vector;

    function action_param(action : std_logic_vector(31 downto 0))
        return std_logic_vector;

    ---------------------------------------------------------------------------
    -- Queue Context Records
    ---------------------------------------------------------------------------
    type rxq_ctx_t is record
        enabled     : std_logic;
        irq_vector  : std_logic_vector(4 downto 0);
        prog_id     : std_logic_vector(7 downto 0);  -- prog_id_on_miss
        ring_base   : std_logic_vector(63 downto 0);
        ring_size   : std_logic_vector(15 downto 0);  -- power of two
        head        : std_logic_vector(15 downto 0);
        tail        : std_logic_vector(15 downto 0);
        cpl_base    : std_logic_vector(63 downto 0);
        cpl_size    : std_logic_vector(15 downto 0);
        cpl_head    : std_logic_vector(15 downto 0);
        cpl_tail    : std_logic_vector(15 downto 0);
        coal_pkts   : std_logic_vector(15 downto 0);
        coal_time   : std_logic_vector(15 downto 0);
    end record rxq_ctx_t;

    type txq_ctx_t is record
        enabled     : std_logic;
        irq_vector  : std_logic_vector(4 downto 0);
        ring_base   : std_logic_vector(63 downto 0);
        ring_size   : std_logic_vector(15 downto 0);
        head        : std_logic_vector(15 downto 0);
        tail        : std_logic_vector(15 downto 0);
        cpl_base    : std_logic_vector(63 downto 0);
        cpl_size    : std_logic_vector(15 downto 0);
        cpl_head    : std_logic_vector(15 downto 0);
        cpl_tail    : std_logic_vector(15 downto 0);
        coal_pkts   : std_logic_vector(15 downto 0);
        coal_time   : std_logic_vector(15 downto 0);
    end record txq_ctx_t;

    type rxq_ctx_array_t is array (0 to ETH_NUM_RXQ - 1) of rxq_ctx_t;
    type txq_ctx_array_t is array (0 to ETH_NUM_TXQ - 1) of txq_ctx_t;

    ---------------------------------------------------------------------------
    -- Parser Output (canonical keys)
    ---------------------------------------------------------------------------
    type parse_result_t is record
        valid       : std_logic;
        has_vlan    : std_logic;
        is_ipv4     : std_logic;
        is_ipv6     : std_logic;
        is_tcp      : std_logic;
        is_udp      : std_logic;
        is_arp      : std_logic;
        dst_mac     : std_logic_vector(47 downto 0);
        src_mac     : std_logic_vector(47 downto 0);
        ethertype   : std_logic_vector(15 downto 0);
        vlan_tci    : std_logic_vector(15 downto 0);
        ip_proto    : std_logic_vector(7 downto 0);
        src_ip      : std_logic_vector(127 downto 0); -- v4 in low 32
        dst_ip      : std_logic_vector(127 downto 0); -- v4 in low 32
        src_port    : std_logic_vector(15 downto 0);
        dst_port    : std_logic_vector(15 downto 0);
        l3_offset   : std_logic_vector(10 downto 0);
        l4_offset   : std_logic_vector(10 downto 0);
        pkt_len     : std_logic_vector(15 downto 0);
        error       : std_logic;
        ip_csum_ok  : std_logic;
        l4_csum_ok  : std_logic;
    end record parse_result_t;

    constant PARSE_RESULT_INIT : parse_result_t := (
        valid     => '0',
        has_vlan  => '0',
        is_ipv4   => '0',
        is_ipv6   => '0',
        is_tcp    => '0',
        is_udp    => '0',
        is_arp    => '0',
        dst_mac   => (others => '0'),
        src_mac   => (others => '0'),
        ethertype => (others => '0'),
        vlan_tci  => (others => '0'),
        ip_proto  => (others => '0'),
        src_ip    => (others => '0'),
        dst_ip    => (others => '0'),
        src_port  => (others => '0'),
        dst_port  => (others => '0'),
        l3_offset => (others => '0'),
        l4_offset => (others => '0'),
        pkt_len   => (others => '0'),
        error     => '0',
        ip_csum_ok => '0',
        l4_csum_ok => '0'
    );

    ---------------------------------------------------------------------------
    -- AXI4-Lite Master Interface (for MSI-X writes)
    ---------------------------------------------------------------------------
    type axi4l_mosi_t is record
        awaddr   : std_logic_vector(63 downto 0);
        awvalid  : std_logic;
        wdata    : std_logic_vector(31 downto 0);
        wstrb    : std_logic_vector(3 downto 0);
        wvalid   : std_logic;
        bready   : std_logic;
    end record axi4l_mosi_t;

    constant AXI4L_MOSI_INIT : axi4l_mosi_t := (
        awaddr  => (others => '0'), awvalid => '0',
        wdata   => (others => '0'), wstrb   => (others => '0'),
        wvalid  => '0', bready  => '0'
    );

    type axi4l_miso_t is record
        awready  : std_logic;
        wready   : std_logic;
        bresp    : std_logic_vector(1 downto 0);
        bvalid   : std_logic;
    end record axi4l_miso_t;

    constant AXI4L_MISO_INIT : axi4l_miso_t := (
        awready => '0', wready => '0',
        bresp   => (others => '0'), bvalid => '0'
    );

    ---------------------------------------------------------------------------
    -- Register Bus Interface
    ---------------------------------------------------------------------------
    type reg_bus_t is record
        addr  : std_logic_vector(15 downto 0);
        wdata : std_logic_vector(31 downto 0);
        wen   : std_logic;
        ren   : std_logic;
    end record reg_bus_t;

    constant REG_BUS_INIT : reg_bus_t := (
        addr  => (others => '0'), wdata => (others => '0'),
        wen   => '0', ren => '0'
    );

    type reg_bus_rd_t is record
        rdata : std_logic_vector(31 downto 0);
    end record reg_bus_rd_t;

    constant REG_BUS_RD_INIT : reg_bus_rd_t := (
        rdata => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Flow Table Lookup Interface
    ---------------------------------------------------------------------------
    type flow_lu_req_t is record
        valid : std_logic;
        key   : std_logic_vector(95 downto 0);
    end record flow_lu_req_t;

    constant FLOW_LU_REQ_INIT : flow_lu_req_t := (
        valid => '0', key => (others => '0')
    );

    type flow_lu_rsp_t is record
        done   : std_logic;
        hit    : std_logic;
        action : std_logic_vector(7 downto 0);
        param  : std_logic_vector(31 downto 0);
    end record flow_lu_rsp_t;

    constant FLOW_LU_RSP_INIT : flow_lu_rsp_t := (
        done => '0', hit => '0',
        action => (others => '0'), param => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Flow Table Insert Interface
    ---------------------------------------------------------------------------
    type flow_ins_req_t is record
        valid  : std_logic;
        key    : std_logic_vector(95 downto 0);
        action : std_logic_vector(7 downto 0);
        param  : std_logic_vector(31 downto 0);
    end record flow_ins_req_t;

    constant FLOW_INS_REQ_INIT : flow_ins_req_t := (
        valid => '0', key => (others => '0'),
        action => (others => '0'), param => (others => '0')
    );

    type flow_ins_rsp_t is record
        done : std_logic;
        ok   : std_logic;
    end record flow_ins_rsp_t;

    constant FLOW_INS_RSP_INIT : flow_ins_rsp_t := (
        done => '0', ok => '0'
    );

    ---------------------------------------------------------------------------
    -- Flow Table Delete Interface
    ---------------------------------------------------------------------------
    type flow_del_req_t is record
        valid : std_logic;
        key   : std_logic_vector(95 downto 0);
    end record flow_del_req_t;

    constant FLOW_DEL_REQ_INIT : flow_del_req_t := (
        valid => '0', key => (others => '0')
    );

    type flow_del_rsp_t is record
        done : std_logic;
    end record flow_del_rsp_t;

    constant FLOW_DEL_RSP_INIT : flow_del_rsp_t := (
        done => '0'
    );

    ---------------------------------------------------------------------------
    -- MDIO Interface
    ---------------------------------------------------------------------------
    type mdio_req_t is record
        req      : std_logic;
        wr       : std_logic;
        phy_addr : std_logic_vector(4 downto 0);
        reg_addr : std_logic_vector(4 downto 0);
        wr_data  : std_logic_vector(15 downto 0);
    end record mdio_req_t;

    constant MDIO_REQ_INIT : mdio_req_t := (
        req => '0', wr => '0',
        phy_addr => (others => '0'), reg_addr => (others => '0'),
        wr_data  => (others => '0')
    );

    type mdio_rsp_t is record
        done    : std_logic;
        rd_data : std_logic_vector(15 downto 0);
    end record mdio_rsp_t;

    constant MDIO_RSP_INIT : mdio_rsp_t := (
        done => '0', rd_data => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Mailbox Command Interface
    ---------------------------------------------------------------------------
    type mbox_cmd_t is record
        valid  : std_logic;
        opcode : std_logic_vector(7 downto 0);
        param  : std_logic_vector(31 downto 0);
    end record mbox_cmd_t;

    constant MBOX_CMD_INIT : mbox_cmd_t := (
        valid => '0', opcode => (others => '0'), param => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Mailbox Response Interface
    ---------------------------------------------------------------------------
    type mbox_rsp_t is record
        valid  : std_logic;
        status : std_logic_vector(7 downto 0);
        data   : std_logic_vector(31 downto 0);
        ack    : std_logic;
    end record mbox_rsp_t;

    constant MBOX_RSP_INIT : mbox_rsp_t := (
        valid => '0', status => (others => '0'),
        data  => (others => '0'), ack => '0'
    );

    ---------------------------------------------------------------------------
    -- EP-ISA Map Lookup Interface
    ---------------------------------------------------------------------------
    type map_lu_req_t is record
        valid : std_logic;
        key   : std_logic_vector(31 downto 0);
    end record map_lu_req_t;

    constant MAP_LU_REQ_INIT : map_lu_req_t := (
        valid => '0', key => (others => '0')
    );

    type map_lu_rsp_t is record
        done  : std_logic;
        hit   : std_logic;
        value : std_logic_vector(31 downto 0);
    end record map_lu_rsp_t;

    constant MAP_LU_RSP_INIT : map_lu_rsp_t := (
        done => '0', hit => '0', value => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- EP-ISA Map Update Interface
    ---------------------------------------------------------------------------
    type map_upd_req_t is record
        valid : std_logic;
        key   : std_logic_vector(31 downto 0);
        value : std_logic_vector(31 downto 0);
    end record map_upd_req_t;

    constant MAP_UPD_REQ_INIT : map_upd_req_t := (
        valid => '0', key => (others => '0'), value => (others => '0')
    );

    type map_upd_rsp_t is record
        done : std_logic;
    end record map_upd_rsp_t;

    constant MAP_UPD_RSP_INIT : map_upd_rsp_t := (
        done => '0'
    );

    ---------------------------------------------------------------------------
    -- EP-ISA Map Delete Interface (same as flow_del but 32-bit key)
    ---------------------------------------------------------------------------
    type map_del_req_t is record
        valid : std_logic;
        key   : std_logic_vector(31 downto 0);
    end record map_del_req_t;

    constant MAP_DEL_REQ_INIT : map_del_req_t := (
        valid => '0', key => (others => '0')
    );

    type map_del_rsp_t is record
        done : std_logic;
    end record map_del_rsp_t;

    constant MAP_DEL_RSP_INIT : map_del_rsp_t := (
        done => '0'
    );

    ---------------------------------------------------------------------------
    -- TX Offload Control
    ---------------------------------------------------------------------------
    type tx_offload_t is record
        csum_en    : std_logic;
        csum_start : std_logic_vector(7 downto 0);
        csum_off   : std_logic_vector(7 downto 0);
        vlan_en    : std_logic;
        vlan_tci   : std_logic_vector(15 downto 0);
    end record tx_offload_t;

    constant TX_OFFLOAD_INIT : tx_offload_t := (
        csum_en => '0', csum_start => (others => '0'),
        csum_off => (others => '0'),
        vlan_en => '0', vlan_tci => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- RGMII Pin Interface
    ---------------------------------------------------------------------------
    type rgmii_pins_tx_t is record
        txd    : std_logic_vector(3 downto 0);
        tx_ctl : std_logic;
        txc    : std_logic;
    end record rgmii_pins_tx_t;

    constant RGMII_PINS_TX_INIT : rgmii_pins_tx_t := (
        txd => (others => '0'), tx_ctl => '0', txc => '0'
    );

    type rgmii_pins_rx_t is record
        rxd    : std_logic_vector(3 downto 0);
        rx_ctl : std_logic;
        rxc    : std_logic;
    end record rgmii_pins_rx_t;

    constant RGMII_PINS_RX_INIT : rgmii_pins_rx_t := (
        rxd => (others => '0'), rx_ctl => '0', rxc => '0'
    );

    ---------------------------------------------------------------------------
    -- CRC-32 IEEE 802.3 (reflected polynomial)
    ---------------------------------------------------------------------------
    constant CRC_POLY : std_logic_vector(31 downto 0) := x"EDB88320";

    -- Compute next CRC for one byte (reflected, LSB-first)
    function crc_next_byte(
        crc  : std_logic_vector(31 downto 0);
        data : std_logic_vector(7 downto 0)
    ) return std_logic_vector;

    ---------------------------------------------------------------------------
    -- RX Packet Metadata Record (bundles RX pipe -> RX ring interface)
    ---------------------------------------------------------------------------
    type rx_pkt_meta_t is record
        pkt_len    : std_logic_vector(15 downto 0);
        csum_flags : std_logic_vector(7 downto 0);
        rss_hash   : std_logic_vector(31 downto 0);
        vlan_tci   : std_logic_vector(15 downto 0);
    end record rx_pkt_meta_t;

    constant RX_PKT_META_INIT : rx_pkt_meta_t := (
        pkt_len    => (others => '0'),
        csum_flags => (others => '0'),
        rss_hash   => (others => '0'),
        vlan_tci   => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- Helper function: compute AXI burst length from byte count
    -- Returns ceil(byte_len / 16) - 1, clamped to 8-bit unsigned
    ---------------------------------------------------------------------------
    function compute_burst_len(byte_len : unsigned) return unsigned;

    ---------------------------------------------------------------------------
    -- Helper function: extract S/G segment from 512-bit descriptor data
    -- seg_idx 0..3; segment starts at bit 96 + seg_idx * 96
    ---------------------------------------------------------------------------
    function get_sg_segment(desc_data : std_logic_vector(511 downto 0);
                            seg_idx  : natural) return sg_entry_t;

    ---------------------------------------------------------------------------
    -- Utility function: safe integer conversion
    ---------------------------------------------------------------------------
    function safe_to_int(v : unsigned) return integer;

end package eth_pkg;

package body eth_pkg is

    function make_action(act_type : std_logic_vector(3 downto 0);
                         param    : std_logic_vector(11 downto 0))
        return std_logic_vector is
    begin
        return x"0000" & param & act_type;
    end function;

    function action_type(action : std_logic_vector(31 downto 0))
        return std_logic_vector is
    begin
        return action(3 downto 0);
    end function;

    function action_param(action : std_logic_vector(31 downto 0))
        return std_logic_vector is
    begin
        return action(15 downto 4);
    end function;

    function crc_next_byte(
        crc  : std_logic_vector(31 downto 0);
        data : std_logic_vector(7 downto 0)
    ) return std_logic_vector is
        variable c : std_logic_vector(31 downto 0);
        variable d : std_logic_vector(7 downto 0);
    begin
        c := crc;
        d := data;
        for i in 0 to 7 loop
            if (c(0) xor d(i)) = '1' then
                c := ('0' & c(31 downto 1)) xor CRC_POLY;
            else
                c := '0' & c(31 downto 1);
            end if;
        end loop;
        return c;
    end function;

    function compute_burst_len(byte_len : unsigned) return unsigned is
    begin
        return resize(shift_right(byte_len + 15, 4) - 1, 8);
    end function;

    function get_sg_segment(desc_data : std_logic_vector(511 downto 0);
                            seg_idx  : natural) return sg_entry_t is
        variable seg : sg_entry_t;
        variable base : natural;
    begin
        base := 96 + seg_idx * 96;
        seg.addr := desc_data(base + 63 downto base);
        seg.len  := desc_data(base + 79 downto base + 64);
        seg.rsv  := desc_data(base + 95 downto base + 80);
        return seg;
    end function;

    function safe_to_int(v : unsigned) return integer is
    begin
        if v'length > 30 then
            return safe_to_nat(v(29 downto 0));
        else
            return safe_to_nat(v);
        end if;
    end function;

end package body eth_pkg;
