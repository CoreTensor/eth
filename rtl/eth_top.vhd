-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_top.vhd
-- Standard: VHDL-2008
-- Ethernet NIC top-level integration entity
-- Instantiates all sub-modules and wires them together.
-- v0.1: single RX/TX queue (queue 0)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.eth_pkg.all;
use work.eth_regs_pkg.all;
use work.axi4_pkg.all;
use work.axi4lite_pkg.all;
use work.safe_numeric_pkg.all;

entity eth_top is
    generic (
        G_PHY_TYPE     : string  := "RGMII";  -- "RGMII" or "SGMII"
        G_ENABLE_EPISA : boolean := false      -- Enable EP-ISA subsystem
    );
    port (
        clk             : in    std_logic;
        rst             : in    std_logic;
        -- PCI Configuration
        cfg_addr        : in    std_logic_vector(7 downto 0);
        cfg_wdata       : in    std_logic_vector(31 downto 0);
        cfg_wen         : in    std_logic;
        cfg_ren         : in    std_logic;
        cfg_rdata       : out   std_logic_vector(31 downto 0);
        -- BAR0 Register Access
        reg_addr        : in    std_logic_vector(15 downto 0);
        reg_wdata       : in    std_logic_vector(31 downto 0);
        reg_wen         : in    std_logic;
        reg_ren         : in    std_logic;
        reg_rdata       : out   std_logic_vector(31 downto 0);
        -- BAR2 Mailbox Access
        bar2_addr       : in    std_logic_vector(15 downto 0);
        bar2_wdata      : in    std_logic_vector(31 downto 0);
        bar2_wen        : in    std_logic;
        bar2_ren        : in    std_logic;
        bar2_rdata      : out   std_logic_vector(31 downto 0);
        -- AXI4 Master (DMA - 128-bit, unified axi4_pkg records)
        m_axi_out       : out   axi4_m2s_t;
        m_axi_in        : in    axi4_s2m_t;
        -- AXI4-Lite Master (MSI-X writes)
        msi_axi_out     : out   axi4lite_master_out_t;
        msi_axi_in      : in    axi4lite_master_in_t;
        -- BAR feedback (from pci_eth_cfg)
        bar0_base       : out   std_logic_vector(63 downto 0);
        bar0_enabled    : out   std_logic;
        bar2_base       : out   std_logic_vector(63 downto 0);
        bar2_enabled    : out   std_logic;
        -- Legacy interrupt
        intx_irq        : out   std_logic;
        -- RGMII pins (active when G_PHY_TYPE = "RGMII")
        rgmii_rxc       : in    std_logic;
        rgmii_rxd       : in    std_logic_vector(3 downto 0);
        rgmii_rx_ctl    : in    std_logic;
        rgmii_txc       : out   std_logic;
        rgmii_txd       : out   std_logic_vector(3 downto 0);
        rgmii_tx_ctl    : out   std_logic;
        -- SGMII pins (active when G_PHY_TYPE = "SGMII")
        sgmii_rxp       : in    std_logic;
        sgmii_txp       : out   std_logic;
        -- MDIO pins
        mdc             : out   std_logic;
        mdio_i          : in    std_logic;
        mdio_o          : out   std_logic;
        mdio_oe         : out   std_logic
    );
end entity eth_top;

architecture rtl of eth_top is

    ---------------------------------------------------------------------------
    -- Reset Synchronizer
    ---------------------------------------------------------------------------
    signal rst_sync_ff1     : std_logic := '1';
    signal rst_sync_ff2     : std_logic := '1';
    signal rst_sync         : std_logic := '1';

    ---------------------------------------------------------------------------
    -- PCI config outputs
    ---------------------------------------------------------------------------
    signal bus_master_en    : std_logic := '0';
    signal msix_enable      : std_logic := '0';
    signal msix_func_mask   : std_logic := '0';
    signal irq_pending      : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Registers outputs
    ---------------------------------------------------------------------------
    signal regs_reg_bus     : reg_bus_t := REG_BUS_INIT;
    signal regs_reg_bus_rd  : reg_bus_rd_t := REG_BUS_RD_INIT;
    signal regs_rd_valid    : std_logic := '0';
    signal dev_ctrl         : std_logic_vector(31 downto 0) := (others => '0');
    signal mac_addr         : std_logic_vector(47 downto 0) := (others => '0');
    signal rss_key          : std_logic_vector(319 downto 0) := (others => '0');
    signal rss_indir        : std_logic_vector(255 downto 0) := (others => '0');
    signal int_ctrl         : std_logic_vector(31 downto 0) := (others => '0');
    signal rxq0_ctrl        : std_logic_vector(31 downto 0) := (others => '0');
    signal rxq0_base_lo     : std_logic_vector(31 downto 0) := (others => '0');
    signal rxq0_base_hi     : std_logic_vector(31 downto 0) := (others => '0');
    signal txq0_ctrl        : std_logic_vector(31 downto 0) := (others => '0');
    signal txq0_base_lo     : std_logic_vector(31 downto 0) := (others => '0');
    signal txq0_base_hi     : std_logic_vector(31 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- PHY interface signals
    ---------------------------------------------------------------------------
    signal phy_link_up      : std_logic := '0';
    signal phy_rx           : eth_phy_if_rx_t := ETH_PHY_IF_RX_INIT;
    signal phy_tx           : eth_phy_if_tx_t := ETH_PHY_IF_TX_INIT;

    -- RGMII pin records for phy_wrap interface
    signal rgmii_tx_rec     : rgmii_pins_tx_t;
    signal rgmii_rx_rec     : rgmii_pins_rx_t;

    ---------------------------------------------------------------------------
    -- MAC RX outputs
    ---------------------------------------------------------------------------
    signal mac_rx_data      : std_logic_vector(7 downto 0) := (others => '0');
    signal mac_rx_valid     : std_logic := '0';
    signal mac_rx_last      : std_logic := '0';
    signal mac_rx_error     : std_logic := '0';

    signal mac_rx_frame_len : std_logic_vector(15 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- MAC TX signals
    ---------------------------------------------------------------------------
    signal mac_tx_data      : std_logic_vector(7 downto 0) := (others => '0');
    signal mac_tx_valid     : std_logic := '0';
    signal mac_tx_ready     : std_logic := '0';
    signal mac_tx_last      : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Packet buffer outputs
    ---------------------------------------------------------------------------
    signal pktbuf_rd_data   : std_logic_vector(7 downto 0) := (others => '0');
    signal pktbuf_rd_valid  : std_logic := '0';
    signal pktbuf_rd_last   : std_logic := '0';
    signal pktbuf_rd_ready  : std_logic := '0';

    signal pktbuf_overflow  : std_logic := '0';


    ---------------------------------------------------------------------------
    -- RX pipe outputs
    ---------------------------------------------------------------------------
    signal rxp_out_valid    : std_logic := '0';
    signal rxp_out_queue    : std_logic_vector(2 downto 0) := (others => '0');
    signal rxp_out_action   : std_logic_vector(7 downto 0) := (others => '0');
    signal rxp_out_pkt_len  : std_logic_vector(15 downto 0) := (others => '0');
    signal rxp_out_ack      : std_logic := '0';
    signal rxp_parse_done   : std_logic := '0';
    signal rxp_parse_result : parse_result_t := PARSE_RESULT_INIT;

    -- Flow table <-> RX pipe (record-based)
    signal flow_lu_req      : flow_lu_req_t := FLOW_LU_REQ_INIT;
    signal flow_lu_rsp      : flow_lu_rsp_t := FLOW_LU_RSP_INIT;

    ---------------------------------------------------------------------------
    -- TX pipe signals
    ---------------------------------------------------------------------------
    signal txp_din_data     : std_logic_vector(7 downto 0) := (others => '0');
    signal txp_din_valid    : std_logic := '0';
    signal txp_din_last     : std_logic := '0';
    signal txp_din_ready    : std_logic := '0';
    signal txp_dout_data    : std_logic_vector(7 downto 0) := (others => '0');
    signal txp_dout_valid   : std_logic := '0';
    signal txp_dout_last    : std_logic := '0';
    signal txp_dout_ready   : std_logic := '0';
    signal txp_tx_done      : std_logic := '0';

    ---------------------------------------------------------------------------
    -- RX ring signals (queue 0)
    ---------------------------------------------------------------------------
    signal rxr_pkt_done     : std_logic := '0';
    signal rxr_head_ptr     : std_logic_vector(15 downto 0) := (others => '0');
    signal rxr_tail_ptr     : std_logic_vector(15 downto 0) := (others => '0');
    signal rxr_ring_empty   : std_logic := '0';

    ---------------------------------------------------------------------------
    -- TX ring signals (queue 0)
    ---------------------------------------------------------------------------
    signal txr_head_ptr     : std_logic_vector(15 downto 0) := (others => '0');
    signal txr_tail_ptr     : std_logic_vector(15 downto 0) := (others => '0');
    signal txr_ring_empty   : std_logic := '0';

    ---------------------------------------------------------------------------
    -- AXI4 mux signals (TX ring + RX ring -> downstream slave)
    ---------------------------------------------------------------------------
    signal tx_axi_m2s : axi4_m2s_t := AXI4_M2S_INIT;
    signal tx_axi_s2m : axi4_s2m_t := AXI4_S2M_INIT;
    signal rx_axi_m2s : axi4_m2s_t := AXI4_M2S_INIT;
    signal rx_axi_s2m : axi4_s2m_t := AXI4_S2M_INIT;

    ---------------------------------------------------------------------------
    -- MSI-X signals
    ---------------------------------------------------------------------------
    signal msix_tbl_addr    : std_logic_vector(7 downto 0) := (others => '0');
    signal msix_tbl_wr_en   : std_logic := '0';
    signal msix_tbl_wr_data : std_logic_vector(31 downto 0) := (others => '0');
    signal msix_tbl_rd_data : std_logic_vector(31 downto 0) := (others => '0');
    signal msix_pba_rd_data : std_logic_vector(31 downto 0) := (others => '0');
    signal msix_irq_req     : std_logic_vector(16 downto 0) := (others => '0');
    signal msi_m_axi_out    : axi4lite_master_out_t;
    signal msi_m_axi_in     : axi4lite_master_in_t := AXIL_MASTER_IN_INIT;

    ---------------------------------------------------------------------------
    -- IRQ coalescing (queue 0 RX)
    ---------------------------------------------------------------------------
    signal irq_coal_req     : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Statistics signals
    ---------------------------------------------------------------------------
    signal stat_rx_frame    : std_logic := '0';
    signal stat_rx_bytes    : std_logic_vector(15 downto 0) := (others => '0');
    signal stat_rx_error    : std_logic := '0';
    signal stat_rx_drop     : std_logic := '0';
    signal stat_tx_frame    : std_logic := '0';
    signal stat_tx_bytes    : std_logic_vector(15 downto 0) := (others => '0');
    signal stat_tx_error    : std_logic := '0';
    signal stat_rd_data     : std_logic_vector(31 downto 0) := (others => '0');
    signal stat_rd_valid    : std_logic := '0';

    ---------------------------------------------------------------------------
    -- EPP core signals (record-based)
    ---------------------------------------------------------------------------
    signal epp_halted       : std_logic := '0';
    signal epp_mdio_out     : mdio_req_t := MDIO_REQ_INIT;
    signal epp_mdio_in      : mdio_rsp_t := MDIO_RSP_INIT;
    signal epp_csr_link_ctrl: std_logic_vector(31 downto 0) := (others => '0');
    signal epp_csr_irq_mask : std_logic_vector(31 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Mailbox signals (record-based)
    ---------------------------------------------------------------------------
    signal mbox_fw_cmd        : mbox_cmd_t := MBOX_CMD_INIT;
    signal mbox_fw_cmd_ack    : std_logic := '0';
    signal mbox_fw_rsp        : mbox_rsp_t := MBOX_RSP_INIT;
    signal mbox_fw_rsp_ack    : std_logic := '0';
    signal mbox_irq_pending   : std_logic := '0';

    ---------------------------------------------------------------------------
    -- EP-ISA core signals (programmable hook)
    ---------------------------------------------------------------------------
    signal episa_prog_addr  : std_logic_vector(8 downto 0) := (others => '0');
    signal episa_prog_data  : std_logic_vector(63 downto 0) := (others => '0');
    signal episa_start      : std_logic := '0';
    signal episa_done       : std_logic := '0';
    signal episa_action     : std_logic_vector(7 downto 0) := (others => '0');
    signal episa_error      : std_logic := '0';
    signal episa_pkt_addr   : std_logic_vector(10 downto 0) := (others => '0');
    signal episa_pkt_data   : std_logic_vector(7 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Doorbell signals (from eth_regs)
    ---------------------------------------------------------------------------
    signal rxq0_doorbell     : std_logic := '0';
    signal rxq0_doorbell_val : std_logic_vector(15 downto 0) := (others => '0');
    signal txq0_doorbell     : std_logic := '0';
    signal txq0_doorbell_val : std_logic_vector(15 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- TX offload signals (from TX ring, record-based)
    ---------------------------------------------------------------------------
    signal txr_offload    : tx_offload_t := TX_OFFLOAD_INIT;

    ---------------------------------------------------------------------------
    -- TX byte count (from TX pipe)
    ---------------------------------------------------------------------------
    signal txp_pkt_len : std_logic_vector(15 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- RX pipe parse result forwarding
    ---------------------------------------------------------------------------
    signal rxp_out_rss_hash  : std_logic_vector(31 downto 0) := (others => '0');
    signal rxp_out_vlan_tci  : std_logic_vector(15 downto 0) := (others => '0');
    signal rxp_out_csum_flags: std_logic_vector(7 downto 0)  := (others => '0');

    ---------------------------------------------------------------------------
    -- Packet buffer DMA read port (consumed by RX ring directly)
    ---------------------------------------------------------------------------
    signal pktbuf_dma_rd_data  : std_logic_vector(7 downto 0) := (others => '0');
    signal pktbuf_dma_rd_valid : std_logic := '0';
    signal pktbuf_dma_rd_last  : std_logic := '0';
    signal pktbuf_dma_rd_ready : std_logic := '0';

    ---------------------------------------------------------------------------
    -- EP-ISA flow table 2nd lookup port (record-based)
    ---------------------------------------------------------------------------
    signal episa_flow_lu_req : flow_lu_req_t := FLOW_LU_REQ_INIT;
    signal episa_flow_lu_rsp : flow_lu_rsp_t := FLOW_LU_RSP_INIT;

    ---------------------------------------------------------------------------
    -- EP-ISA map signals (record-based)
    ---------------------------------------------------------------------------
    signal episa_map_lu_req  : map_lu_req_t := MAP_LU_REQ_INIT;
    signal episa_map_lu_rsp  : map_lu_rsp_t := MAP_LU_RSP_INIT;
    signal episa_map_upd_req : map_upd_req_t := MAP_UPD_REQ_INIT;
    signal episa_map_upd_rsp : map_upd_rsp_t := MAP_UPD_RSP_INIT;
    signal episa_map_del_req : map_del_req_t := MAP_DEL_REQ_INIT;
    signal episa_map_del_rsp : map_del_rsp_t := MAP_DEL_RSP_INIT;

    ---------------------------------------------------------------------------
    -- EPP flow table management (record-based)
    ---------------------------------------------------------------------------
    signal epp_flow_ins_out  : flow_ins_req_t := FLOW_INS_REQ_INIT;
    signal epp_flow_ins_in   : flow_ins_rsp_t := FLOW_INS_RSP_INIT;
    signal epp_flow_del_out  : flow_del_req_t := FLOW_DEL_REQ_INIT;
    signal epp_flow_del_in   : flow_del_rsp_t := FLOW_DEL_RSP_INIT;
    signal epp_flow_flush    : std_logic := '0';

    ---------------------------------------------------------------------------
    -- EPP program loading
    ---------------------------------------------------------------------------
    signal epp_prog_wr_en   : std_logic := '0';
    signal epp_prog_wr_addr : std_logic_vector(8 downto 0) := (others => '0');
    signal epp_prog_wr_data : std_logic_vector(63 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- EP-ISA instruction memory (SRAM)
    ---------------------------------------------------------------------------
    type episa_imem_t is array (0 to 511) of std_logic_vector(63 downto 0);
    signal episa_imem : episa_imem_t := (others => (others => '0'));

    ---------------------------------------------------------------------------
    -- EP-ISA packet shadow buffer (first 256 bytes of each packet)
    ---------------------------------------------------------------------------
    type episa_shadow_t is array (0 to 255) of std_logic_vector(7 downto 0);
    signal episa_shadow      : episa_shadow_t := (others => (others => '0'));
    signal shadow_wptr       : unsigned(7 downto 0) := (others => '0');
    signal shadow_capturing  : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Address decode
    ---------------------------------------------------------------------------
    signal is_bar0_reg      : std_logic := '0';
    signal is_msix_tbl      : std_logic := '0';
    signal is_stats_reg     : std_logic := '0';

    -- Derived control signals
    signal nic_enabled      : std_logic := '0';

    ---------------------------------------------------------------------------
    -- INT_STATUS register (fed to eth_regs)
    ---------------------------------------------------------------------------
    signal int_status       : std_logic_vector(31 downto 0) := (others => '0');

begin

    ---------------------------------------------------------------------------
    -- Reset Synchronizer (async assert, sync deassert)
    ---------------------------------------------------------------------------
    p_rst_sync : process(clk, rst)
    begin
        if rst = '1' then
            rst_sync_ff1 <= '1';
            rst_sync_ff2 <= '1';
            rst_sync     <= '1';
        elsif rising_edge(clk) then
            rst_sync_ff1 <= '0';
            rst_sync_ff2 <= rst_sync_ff1;
            rst_sync     <= rst_sync_ff2;
        end if;
    end process p_rst_sync;

    -- NIC enabled when DEV_CTRL.ENABLE is set
    nic_enabled <= dev_ctrl(DCTRL_ENABLE);

    ---------------------------------------------------------------------------
    -- BAR0 Address Decode
    ---------------------------------------------------------------------------
    is_bar0_reg  <= '1' when unsigned(reg_addr) < ETH_MSIX_TABLE_OFF else '0';
    is_msix_tbl  <= '1' when unsigned(reg_addr) >= ETH_MSIX_TABLE_OFF and
                             unsigned(reg_addr) < ETH_MSIX_PBA_OFF else '0';
    is_stats_reg <= '1' when unsigned(reg_addr) >= ETH_STATS_BASE and
                             unsigned(reg_addr) < (ETH_STATS_BASE + 16#100#) else '0';

    ---------------------------------------------------------------------------
    -- Register bus record (for eth_regs)
    ---------------------------------------------------------------------------
    regs_reg_bus.addr  <= reg_addr;
    regs_reg_bus.wdata <= reg_wdata;
    regs_reg_bus.wen   <= reg_wen and is_bar0_reg;
    regs_reg_bus.ren   <= reg_ren and is_bar0_reg;

    ---------------------------------------------------------------------------
    -- BAR0 Read Mux
    ---------------------------------------------------------------------------
    reg_rdata <= regs_reg_bus_rd.rdata when is_bar0_reg = '1' and is_stats_reg = '0' else
                 stat_rd_data when is_stats_reg = '1' else
                 msix_tbl_rd_data when is_msix_tbl = '1' else
                 (others => '0');

    -- MSI-X table access decode
    msix_tbl_addr    <= reg_addr(7 downto 0);
    msix_tbl_wr_en   <= reg_wen and is_msix_tbl;
    msix_tbl_wr_data <= reg_wdata;

    -- INT_STATUS: bit 0 = mailbox IRQ, other bits reserved
    int_status <= (0 => mbox_irq_pending, others => '0');

    ---------------------------------------------------------------------------
    -- Statistics event generation
    ---------------------------------------------------------------------------
    stat_rx_frame <= mac_rx_last and (not mac_rx_error);
    stat_rx_error <= mac_rx_last and mac_rx_error;
    stat_rx_bytes <= mac_rx_frame_len;
    stat_rx_drop  <= pktbuf_overflow;
    stat_tx_frame <= txp_tx_done;
    stat_tx_error <= '0';
    stat_tx_bytes <= txp_pkt_len;

    ---------------------------------------------------------------------------
    -- Legacy INTx
    ---------------------------------------------------------------------------
    irq_pending <= mbox_irq_pending or irq_coal_req;
    intx_irq    <= irq_pending and not msix_enable;

    ---------------------------------------------------------------------------
    -- IRQ to MSI-X mapping:
    -- Vector 0: RXQ0 coalesced interrupt
    -- Vector 16: Async event (mailbox)
    ---------------------------------------------------------------------------
    msix_irq_req <= (16 => mbox_irq_pending,
                     0  => irq_coal_req,
                     others => '0');

    ---------------------------------------------------------------------------
    -- MSI-X engine AXI4-Lite: direct record passthrough
    ---------------------------------------------------------------------------
    msi_axi_out    <= msi_m_axi_out;
    msi_m_axi_in   <= msi_axi_in;

    ---------------------------------------------------------------------------
    -- AXI4 Mux: TX ring + RX ring -> downstream slave
    ---------------------------------------------------------------------------
    u_axi_mux : entity work.eth_axi_mux_2to1
        port map (
            clk   => clk,
            rst   => rst_sync,
            a_m2s => tx_axi_m2s,
            a_s2m => tx_axi_s2m,
            b_m2s => rx_axi_m2s,
            b_s2m => rx_axi_s2m,
            m_m2s => m_axi_out,
            m_s2m => m_axi_in
        );

    -- RX pipe ack when rx ring consumes the packet
    rxp_out_ack <= rxr_pkt_done;

    -- EP-ISA memory reads: gated by G_ENABLE_EPISA
    gen_episa_mem : if G_ENABLE_EPISA generate
        episa_prog_data <= episa_imem(safe_to_nat(unsigned(episa_prog_addr)));
        episa_pkt_data  <= episa_shadow(safe_to_nat(unsigned(episa_pkt_addr(7 downto 0))));
    end generate;
    gen_no_episa_mem : if not G_ENABLE_EPISA generate
        episa_prog_data <= (others => '0');
        episa_pkt_data  <= (others => '0');
    end generate;

    ---------------------------------------------------------------------------
    -- 1. PCI Configuration Space
    ---------------------------------------------------------------------------
    u_pci_cfg : entity work.pci_cfg_msix
        generic map (
            G_VENDOR_ID         => x"1234",
            G_DEVICE_ID         => x"0200",
            G_REVISION          => x"01",
            G_CLASS_CODE        => x"020000",
            G_SUBSYS_VENDOR     => x"1234",
            G_SUBSYS_ID         => x"0002",
            G_BAR0_MASK         => x"FFFF0000",
            G_BAR0_IS_64BIT     => true,
            G_BAR2_MASK         => x"FFFF0000",
            G_BAR2_IS_64BIT     => true,
            G_NUM_MSIX_VECTORS  => 17,
            G_MSIX_CAP_OFFSET   => 16#50#,
            G_MSIX_NEXT_CAP     => 16#60#,
            G_MSIX_TABLE_OFFSET => 16#4000#,
            G_MSIX_PBA_OFFSET   => 16#5000#,
            G_HAS_PM_CAP        => true,
            G_PM_CAP_OFFSET     => 16#60#,
            G_CAP_PTR           => 16#50#
        )
        port map (
            clk            => clk,
            rst            => rst_sync,
            cfg_addr       => cfg_addr,
            cfg_wdata      => cfg_wdata,
            cfg_wen        => cfg_wen,
            cfg_ren        => cfg_ren,
            cfg_be         => "1111",
            cfg_rdata      => cfg_rdata,
            bar0_base      => bar0_base,
            bar0_enabled   => bar0_enabled,
            bar2_base      => bar2_base,
            bar2_enabled   => bar2_enabled,
            cmd_mem_en     => open,
            bus_master_en  => bus_master_en,
            intx_disable   => open,
            msix_enable    => msix_enable,
            msix_func_mask => msix_func_mask,
            irq_pending    => irq_pending
        );

    ---------------------------------------------------------------------------
    -- 2. BAR0 Registers
    ---------------------------------------------------------------------------
    u_regs : entity work.eth_regs
        port map (
            clk          => clk,
            rst          => rst_sync,
            reg_bus      => regs_reg_bus,
            reg_bus_rd   => regs_reg_bus_rd,
            reg_rd_valid => regs_rd_valid,
            dev_ctrl     => dev_ctrl,
            mac_addr     => mac_addr,
            link_up      => phy_link_up,
            fw_ready     => not epp_halted,
            rss_key      => rss_key,
            rss_indir    => rss_indir,
            int_ctrl     => int_ctrl,
            int_status   => int_status,
            rxq0_ctrl    => rxq0_ctrl,
            rxq0_base_lo => rxq0_base_lo,
            rxq0_base_hi => rxq0_base_hi,
            txq0_ctrl    => txq0_ctrl,
            txq0_base_lo => txq0_base_lo,
            txq0_base_hi => txq0_base_hi,
            rxq0_doorbell     => rxq0_doorbell,
            rxq0_doorbell_val => rxq0_doorbell_val,
            txq0_doorbell     => txq0_doorbell,
            txq0_doorbell_val => txq0_doorbell_val
        );

    ---------------------------------------------------------------------------
    -- 3. BAR2 Mailbox
    ---------------------------------------------------------------------------
    u_mailbox : entity work.eth_mailbox
        port map (
            clk             => clk,
            rst             => rst_sync,
            host_addr       => bar2_addr,
            host_wr_data    => bar2_wdata,
            host_wr_en      => bar2_wen,
            host_rd_data    => bar2_rdata,
            host_rd_en      => bar2_ren,
            fw_cmd          => mbox_fw_cmd,
            fw_cmd_ack      => mbox_fw_cmd_ack,
            fw_rsp          => mbox_fw_rsp,
            fw_rsp_ack      => mbox_fw_rsp_ack,
            irq_pending     => mbox_irq_pending
        );

    ---------------------------------------------------------------------------
    -- 4. PHY Wrapper
    ---------------------------------------------------------------------------
    u_phy : entity work.eth_phy_wrap
        generic map (
            G_PHY_TYPE  => G_PHY_TYPE
        )
        port map (
            clk_125       => clk,
            rst           => rst_sync,
            rgmii_tx      => rgmii_tx_rec,
            rgmii_rx      => rgmii_rx_rec,
            sgmii_txp     => sgmii_txp,
            sgmii_rxp     => sgmii_rxp,
            mac_tx        => phy_tx,
            mac_rx        => phy_rx,
            link_up       => phy_link_up
        );

    -- Bridge RGMII flat ports <-> record signals
    rgmii_txd    <= rgmii_tx_rec.txd;
    rgmii_tx_ctl <= rgmii_tx_rec.tx_ctl;
    rgmii_txc    <= rgmii_tx_rec.txc;
    rgmii_rx_rec <= (rxd => rgmii_rxd, rx_ctl => rgmii_rx_ctl, rxc => rgmii_rxc);

    ---------------------------------------------------------------------------
    -- 5. MAC RX
    ---------------------------------------------------------------------------
    u_mac_rx : entity work.eth_mac_rx
        port map (
            clk         => clk,
            rst         => rst_sync,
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
    -- 6. MAC TX
    ---------------------------------------------------------------------------
    u_mac_tx : entity work.eth_mac_tx
        port map (
            clk         => clk,
            rst         => rst_sync,
            tx_data     => mac_tx_data,
            tx_valid    => mac_tx_valid,
            tx_ready    => mac_tx_ready,
            tx_last     => mac_tx_last,
            phy_out     => phy_tx
        );

    ---------------------------------------------------------------------------
    -- 7. Packet Buffer (RX)
    ---------------------------------------------------------------------------
    u_pkt_buf : entity work.eth_pkt_buf_rx
        port map (
            clk          => clk,
            rst          => rst_sync,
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
            overflow     => pktbuf_overflow,
            drop_count   => open
        );

    ---------------------------------------------------------------------------
    -- 8. RX Pipeline
    ---------------------------------------------------------------------------
    u_rx_pipe : entity work.eth_rx_pipe
        port map (
            clk           => clk,
            rst           => rst_sync,
            pkt_data      => pktbuf_rd_data,
            pkt_valid     => pktbuf_rd_valid,
            pkt_last      => pktbuf_rd_last,
            pkt_ready     => pktbuf_rd_ready,
            out_valid     => rxp_out_valid,
            out_queue     => rxp_out_queue,
            out_action    => rxp_out_action,
            out_pkt_len   => rxp_out_pkt_len,
            out_ack       => rxp_out_ack,
            parse_done    => rxp_parse_done,
            parse_result  => rxp_parse_result,
            rss_key       => rss_key,
            rss_indir     => rss_indir,
            flow_lu_in   => flow_lu_rsp,
            flow_lu_out  => flow_lu_req,
            out_rss_hash  => rxp_out_rss_hash,
            out_vlan_tci  => rxp_out_vlan_tci,
            out_csum_flags => rxp_out_csum_flags,
            episa_start   => episa_start,
            episa_done    => episa_done,
            episa_action  => episa_action,
            episa_error   => episa_error
        );

    ---------------------------------------------------------------------------
    -- 9. TX Pipeline
    ---------------------------------------------------------------------------
    u_tx_pipe : entity work.eth_tx_pipe
        port map (
            clk          => clk,
            rst          => rst_sync,
            din_data     => txp_din_data,
            din_valid    => txp_din_valid,
            din_last     => txp_din_last,
            din_ready    => txp_din_ready,
            tx_offload   => txr_offload,
            dout_data    => mac_tx_data,
            dout_valid   => mac_tx_valid,
            dout_last    => mac_tx_last,
            dout_ready   => mac_tx_ready,
            tx_done      => txp_tx_done,
            tx_pkt_len   => txp_pkt_len
        );

    ---------------------------------------------------------------------------
    -- 10. RX Descriptor Ring (queue 0) — AXI burst master
    ---------------------------------------------------------------------------
    u_rx_ring : entity work.eth_rx_ring
        port map (
            clk          => clk,
            rst          => rst_sync,
            ring_base    => rxq0_base_hi & rxq0_base_lo,
            ring_size    => ETH_DEFAULT_RING_SIZE,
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
            tail_ptr     => rxr_tail_ptr,
            ring_empty   => rxr_ring_empty
        );

    ---------------------------------------------------------------------------
    -- 11. TX Descriptor Ring (queue 0) — AXI burst master
    ---------------------------------------------------------------------------
    u_tx_ring : entity work.eth_tx_ring
        port map (
            clk          => clk,
            rst          => rst_sync,
            ring_base    => txq0_base_hi & txq0_base_lo,
            ring_size    => ETH_DEFAULT_RING_SIZE,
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
            tail_ptr     => txr_tail_ptr,
            ring_empty   => txr_ring_empty
        );

    ---------------------------------------------------------------------------
    -- 15. MSI-X Handler
    ---------------------------------------------------------------------------
    u_msix : entity work.msix_engine
        generic map (
            NUM_VECTORS => ETH_MSIX_VECTORS
        )
        port map (
            clk            => clk,
            rst            => rst_sync,
            msix_enable    => msix_enable,
            msix_func_mask => msix_func_mask,
            tbl_addr       => msix_tbl_addr,
            tbl_wr_en      => msix_tbl_wr_en,
            tbl_wr_data    => msix_tbl_wr_data,
            tbl_rd_data    => msix_tbl_rd_data,
            pba_rd_data    => msix_pba_rd_data,
            irq_req        => msix_irq_req,
            irq_ack        => open,
            m_axi_out      => msi_m_axi_out,
            m_axi_in       => msi_m_axi_in
        );

    ---------------------------------------------------------------------------
    -- 16. IRQ Coalescing (queue 0)
    ---------------------------------------------------------------------------
    u_irq_coal : entity work.eth_irq_coal
        port map (
            clk          => clk,
            rst          => rst_sync,
            pkt_thresh   => ETH_IRQ_PKT_THRESH,
            timer_thresh => ETH_IRQ_TIMER_THRESH,
            enable       => nic_enabled,
            pkt_done     => rxr_pkt_done,
            irq_req      => irq_coal_req
        );

    ---------------------------------------------------------------------------
    -- 17. Statistics Counters
    ---------------------------------------------------------------------------
    u_stats : entity work.eth_stats
        port map (
            clk          => clk,
            rst          => rst_sync,
            rx_frame     => stat_rx_frame,
            rx_bytes     => stat_rx_bytes,
            rx_error     => stat_rx_error,
            rx_drop      => stat_rx_drop,
            tx_frame     => stat_tx_frame,
            tx_bytes     => stat_tx_bytes,
            tx_error     => stat_tx_error,
            stat_addr    => reg_addr(7 downto 2),
            stat_rd_en   => reg_ren and is_stats_reg,
            stat_rd_data => stat_rd_data,
            stat_rd_valid=> stat_rd_valid
        );

    ---------------------------------------------------------------------------
    -- 18. EPP Core (Control Plane Processor)
    ---------------------------------------------------------------------------
    u_epp : entity work.epp_core
        port map (
            clk             => clk,
            rst             => rst_sync,
            ctrl_enabled    => nic_enabled,
            run             => '1',
            halted          => epp_halted,
            imem_wr_en      => '0',
            imem_wr_addr    => (others => '0'),
            imem_wr_data    => (others => '0'),
            mdio_out        => epp_mdio_out,
            mdio_in         => epp_mdio_in,
            mbox_cmd_in     => mbox_fw_cmd,
            mbox_cmd_ack    => mbox_fw_cmd_ack,
            mbox_rsp_out    => mbox_fw_rsp,
            csr_link_status => (0 => phy_link_up, others => '0'),
            csr_mac_addr_lo => mac_addr(31 downto 0),
            csr_mac_addr_hi => x"0000" & mac_addr(47 downto 32),
            csr_link_ctrl   => epp_csr_link_ctrl,
            csr_irq_status  => int_status,
            csr_irq_mask    => epp_csr_irq_mask,
            flow_ins_out    => epp_flow_ins_out,
            flow_ins_in     => epp_flow_ins_in,
            flow_del_out    => epp_flow_del_out,
            flow_del_in     => epp_flow_del_in,
            flow_flush      => epp_flow_flush,
            ep_prog_wr_en   => epp_prog_wr_en,
            ep_prog_wr_addr => epp_prog_wr_addr,
            ep_prog_wr_data => epp_prog_wr_data
        );

    ---------------------------------------------------------------------------
    -- 19. MDIO Master
    ---------------------------------------------------------------------------
    u_mdio : entity work.eth_mdio
        generic map (
            G_CLK_DIV   => 50
        )
        port map (
            clk         => clk,
            rst         => rst_sync,
            mdio_in     => epp_mdio_out,
            mdio_out    => epp_mdio_in,
            mdc         => mdc,
            mdio_i      => mdio_i,
            mdio_o      => mdio_o,
            mdio_oe     => mdio_oe
        );

    ---------------------------------------------------------------------------
    -- 20. Flow Table
    ---------------------------------------------------------------------------
    u_flow_table : entity work.eth_flow_table
        port map (
            clk          => clk,
            rst          => rst_sync,
            lu_req       => flow_lu_req,
            lu_rsp       => flow_lu_rsp,
            ins_req      => epp_flow_ins_out,
            ins_rsp      => epp_flow_ins_in,
            del_req      => epp_flow_del_out,
            del_rsp      => epp_flow_del_in,
            flush        => epp_flow_flush,
            lu2_req      => episa_flow_lu_req,
            lu2_rsp      => episa_flow_lu_rsp
        );

    ---------------------------------------------------------------------------
    -- 21-22. EP-ISA Subsystem (gated by G_ENABLE_EPISA)
    ---------------------------------------------------------------------------
    gen_episa : if G_ENABLE_EPISA generate

        u_ep_isa : entity work.ep_isa_core
            port map (
                clk           => clk,
                rst           => rst_sync,
                prog_addr     => episa_prog_addr,
                prog_data     => episa_prog_data,
                start         => episa_start,
                done          => episa_done,
                action_out    => episa_action,
                error         => episa_error,
                pkt_addr      => episa_pkt_addr,
                pkt_data      => episa_pkt_data,
                map_lu_out    => episa_map_lu_req,
                map_lu_in     => episa_map_lu_rsp,
                map_upd_out   => episa_map_upd_req,
                map_upd_in    => episa_map_upd_rsp,
                map_del_out   => episa_map_del_req,
                map_del_in    => episa_map_del_rsp,
                flow_lu_out   => episa_flow_lu_req,
                flow_lu_in    => episa_flow_lu_rsp
            );

        u_ep_isa_map : entity work.ep_isa_map
            port map (
                clk       => clk,
                rst       => rst_sync,
                lu_req    => episa_map_lu_req,
                lu_rsp    => episa_map_lu_rsp,
                upd_req   => episa_map_upd_req,
                upd_rsp   => episa_map_upd_rsp,
                upd_ok    => open,
                del_req   => episa_map_del_req,
                del_rsp   => episa_map_del_rsp,
                clear     => rst_sync
            );

        p_episa_imem_wr : process(clk)
        begin
            if rising_edge(clk) then
                if epp_prog_wr_en = '1' then
                    episa_imem(safe_to_nat(unsigned(epp_prog_wr_addr))) <= epp_prog_wr_data;
                end if;
            end if;
        end process;

        p_shadow_buf : process(clk)
        begin
            if rising_edge(clk) then
                if rst_sync = '1' then
                    shadow_capturing <= '0';
                    shadow_wptr      <= (others => '0');
                else
                    -- Start capture on first DMA byte of a new packet
                    if pktbuf_dma_rd_valid = '1' and pktbuf_dma_rd_ready = '1' and
                       shadow_capturing = '0' then
                        shadow_capturing <= '1';
                        shadow_wptr      <= (others => '0');
                    end if;
                    if shadow_capturing = '1' and pktbuf_dma_rd_valid = '1' and
                       pktbuf_dma_rd_ready = '1' then
                        episa_shadow(safe_to_nat(shadow_wptr)) <= pktbuf_dma_rd_data;
                        if shadow_wptr = 255 or pktbuf_dma_rd_last = '1' then
                            shadow_capturing <= '0';
                        else
                            shadow_wptr <= shadow_wptr + 1;
                        end if;
                    end if;
                end if;
            end if;
        end process;

    end generate;

    gen_no_episa : if not G_ENABLE_EPISA generate
        episa_done          <= '0';
        episa_action        <= (others => '0');
        episa_error         <= '0';
        episa_flow_lu_req   <= FLOW_LU_REQ_INIT;
        episa_map_lu_req    <= MAP_LU_REQ_INIT;
        episa_map_upd_req   <= MAP_UPD_REQ_INIT;
        episa_map_del_req   <= MAP_DEL_REQ_INIT;
    end generate;

end architecture rtl;
