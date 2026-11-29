-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_e2e_driver.vhd
-- Standard: VHDL-2008
-- Full NIC driver-path E2E test via eth_top
-- Tests: register config -> doorbell -> DMA descriptor fetch ->
--        packet DMA -> completion writeback (the full OS driver path)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;
use work.eth_regs_pkg.all;
use work.axi4_pkg.all;
use work.axi4lite_pkg.all;

entity tb_eth_e2e_driver is
end entity tb_eth_e2e_driver;

architecture sim of tb_eth_e2e_driver is

    constant CLK_PERIOD : time := 10 ns;

    signal clk  : std_logic := '0';
    signal rst  : std_logic := '1';
    signal done : boolean   := false;

    -------------------------------------------------------------------------
    -- eth_top ports
    -------------------------------------------------------------------------
    signal cfg_addr   : std_logic_vector(7 downto 0)  := (others => '0');
    signal cfg_wdata  : std_logic_vector(31 downto 0) := (others => '0');
    signal cfg_wen    : std_logic := '0';
    signal cfg_ren    : std_logic := '0';
    signal cfg_rdata  : std_logic_vector(31 downto 0);

    signal reg_addr   : std_logic_vector(15 downto 0) := (others => '0');
    signal reg_wdata  : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_wen    : std_logic := '0';
    signal reg_ren    : std_logic := '0';
    signal reg_rdata  : std_logic_vector(31 downto 0);

    signal bar2_addr  : std_logic_vector(15 downto 0) := (others => '0');
    signal bar2_wdata : std_logic_vector(31 downto 0) := (others => '0');
    signal bar2_wen   : std_logic := '0';
    signal bar2_ren   : std_logic := '0';
    signal bar2_rdata : std_logic_vector(31 downto 0);

    -- AXI4 Master (DMA)
    signal m_axi_awaddr  : std_logic_vector(63 downto 0);
    signal m_axi_awlen   : std_logic_vector(7 downto 0);
    signal m_axi_awsize  : std_logic_vector(2 downto 0);
    signal m_axi_awburst : std_logic_vector(1 downto 0);
    signal m_axi_awvalid : std_logic;
    signal m_axi_awready : std_logic := '0';
    signal m_axi_wdata   : std_logic_vector(127 downto 0);
    signal m_axi_wstrb   : std_logic_vector(15 downto 0);
    signal m_axi_wlast   : std_logic;
    signal m_axi_wvalid  : std_logic;
    signal m_axi_wready  : std_logic := '0';
    signal m_axi_bresp   : std_logic_vector(1 downto 0) := "00";
    signal m_axi_bvalid  : std_logic := '0';
    signal m_axi_bready  : std_logic;
    signal m_axi_araddr  : std_logic_vector(63 downto 0);
    signal m_axi_arlen   : std_logic_vector(7 downto 0);
    signal m_axi_arsize  : std_logic_vector(2 downto 0);
    signal m_axi_arburst : std_logic_vector(1 downto 0);
    signal m_axi_arvalid : std_logic;
    signal m_axi_arready : std_logic := '0';
    signal m_axi_rdata   : std_logic_vector(127 downto 0) := (others => '0');
    signal m_axi_rresp   : std_logic_vector(1 downto 0) := "00";
    signal m_axi_rlast   : std_logic := '0';
    signal m_axi_rvalid  : std_logic := '0';
    signal m_axi_rready  : std_logic;

    -- DMA record signals (bridged to/from flat m_axi_* for memory model)
    signal dma_out  : axi4_m2s_t;
    signal dma_in   : axi4_s2m_t;

    -- MSI-X AXI (unused)
    signal msi_axi_out : axi4lite_master_out_t;
    signal msi_axi_in  : axi4lite_master_in_t := AXIL_MASTER_IN_INIT;

    signal intx_irq : std_logic;

    -- RGMII
    signal rgmii_rxd    : std_logic_vector(3 downto 0) := (others => '0');
    signal rgmii_rx_ctl : std_logic := '0';
    signal rgmii_txc    : std_logic;
    signal rgmii_txd    : std_logic_vector(3 downto 0);
    signal rgmii_tx_ctl : std_logic;

    -------------------------------------------------------------------------
    -- CRC helper
    -------------------------------------------------------------------------
    signal crc_din   : std_logic_vector(7 downto 0) := (others => '0');
    signal crc_dv    : std_logic := '0';
    signal crc_init  : std_logic := '0';
    signal crc_out   : std_logic_vector(31 downto 0);

    -------------------------------------------------------------------------
    -- AXI4 Memory Model signals
    -------------------------------------------------------------------------
    -- Write channel
    signal aw_latched : std_logic := '0';
    signal aw_addr_r  : unsigned(15 downto 0) := (others => '0');
    -- Read channel
    signal rd_pending   : std_logic := '0';
    signal rd_addr_r    : unsigned(15 downto 0) := (others => '0');
    signal rd_len_r     : unsigned(7 downto 0) := (others => '0');
    signal rd_beat_cnt  : unsigned(7 downto 0) := (others => '0');

    -------------------------------------------------------------------------
    -- Host memory model (64KB, byte-addressable, protected type)
    -------------------------------------------------------------------------
    type host_mem_pt is protected
        procedure wr(addr : natural; data : std_logic_vector(7 downto 0));
        impure function rd(addr : natural) return std_logic_vector;
    end protected host_mem_pt;

    type host_mem_pt is protected body
        type mem_arr_t is array (0 to 65535) of std_logic_vector(7 downto 0);
        variable mem : mem_arr_t := (others => (others => '0'));

        procedure wr(addr : natural; data : std_logic_vector(7 downto 0)) is
        begin
            mem(addr) := data;
        end procedure;

        impure function rd(addr : natural) return std_logic_vector is
        begin
            return mem(addr);
        end function;
    end protected body host_mem_pt;

    shared variable host_mem : host_mem_pt;

    -------------------------------------------------------------------------
    -- Test frame
    -------------------------------------------------------------------------
    type byte_array_t is array (natural range <>) of std_logic_vector(7 downto 0);

    constant FRAME_LEN : natural := 60;

    -------------------------------------------------------------------------
    -- Helper: register write (1 cycle pulse)
    -------------------------------------------------------------------------
    procedure reg_write(
        constant addr  : in  natural;
        constant data  : in  std_logic_vector(31 downto 0);
        signal   ra    : out std_logic_vector(15 downto 0);
        signal   rd    : out std_logic_vector(31 downto 0);
        signal   rw    : out std_logic;
        signal   s_clk : in  std_logic
    ) is
    begin
        ra <= std_logic_vector(to_unsigned(addr, 16));
        rd <= data;
        rw <= '1';
        wait until rising_edge(s_clk);
        rw <= '0';
        wait until rising_edge(s_clk);
    end procedure;

    -------------------------------------------------------------------------
    -- Host memory backdoor helpers
    -------------------------------------------------------------------------
    procedure host_write_byte(
        constant addr : in natural;
        constant data : in std_logic_vector(7 downto 0)
    ) is
    begin
        host_mem.wr(addr, data);
    end procedure;

    procedure host_write_dword(
        constant addr : in natural;
        constant data : in std_logic_vector(31 downto 0)
    ) is
    begin
        host_mem.wr(addr + 0, data(7 downto 0));
        host_mem.wr(addr + 1, data(15 downto 8));
        host_mem.wr(addr + 2, data(23 downto 16));
        host_mem.wr(addr + 3, data(31 downto 24));
    end procedure;

    procedure host_write_qword(
        constant addr : in natural;
        constant data : in std_logic_vector(63 downto 0)
    ) is
    begin
        host_write_dword(addr, data(31 downto 0));
        host_write_dword(addr + 4, data(63 downto 32));
    end procedure;

    impure function host_read_byte(addr : natural) return std_logic_vector is
    begin
        return host_mem.rd(addr);
    end function;

    impure function host_read_dword(addr : natural) return std_logic_vector is
        variable v : std_logic_vector(31 downto 0);
    begin
        v(7 downto 0)   := host_mem.rd(addr + 0);
        v(15 downto 8)  := host_mem.rd(addr + 1);
        v(23 downto 16) := host_mem.rd(addr + 2);
        v(31 downto 24) := host_mem.rd(addr + 3);
        return v;
    end function;

begin

    -------------------------------------------------------------------------
    -- Clock
    -------------------------------------------------------------------------
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -------------------------------------------------------------------------
    -- DUT: eth_top
    -------------------------------------------------------------------------
    u_dut : entity work.eth_top
        generic map (G_PHY_TYPE => "RGMII")
        port map (
            clk             => clk,
            rst             => rst,
            cfg_addr        => cfg_addr,
            cfg_wdata       => cfg_wdata,
            cfg_wen         => cfg_wen,
            cfg_ren         => cfg_ren,
            cfg_rdata       => cfg_rdata,
            reg_addr        => reg_addr,
            reg_wdata       => reg_wdata,
            reg_wen         => reg_wen,
            reg_ren         => reg_ren,
            reg_rdata       => reg_rdata,
            bar2_addr       => bar2_addr,
            bar2_wdata      => bar2_wdata,
            bar2_wen        => bar2_wen,
            bar2_ren        => bar2_ren,
            bar2_rdata      => bar2_rdata,
            m_axi_out       => dma_out,
            m_axi_in        => dma_in,
            msi_axi_out     => msi_axi_out,
            msi_axi_in      => msi_axi_in,
            intx_irq        => intx_irq,
            rgmii_rxc       => clk,
            rgmii_rxd       => rgmii_rxd,
            rgmii_rx_ctl    => rgmii_rx_ctl,
            rgmii_txc       => rgmii_txc,
            rgmii_txd       => rgmii_txd,
            rgmii_tx_ctl    => rgmii_tx_ctl,
            sgmii_rxp       => '0',
            sgmii_txp       => open,
            mdc             => open,
            mdio_i          => '0',
            mdio_o          => open,
            mdio_oe         => open
        );

    -------------------------------------------------------------------------
    -- CRC helper
    -------------------------------------------------------------------------
    u_crc : entity work.eth_crc32
        port map (
            clk        => clk,
            rst        => rst,
            data_in    => crc_din,
            data_valid => crc_dv,
            crc_init   => crc_init,
            crc_out    => crc_out,
            crc_match  => open
        );

    -------------------------------------------------------------------------
    -- DMA record ↔ flat signal bridge (for memory model compatibility)
    -------------------------------------------------------------------------
    -- DUT → flat (read from dma_out record)
    m_axi_awaddr  <= dma_out.awaddr;
    m_axi_awlen   <= dma_out.awlen;
    m_axi_awsize  <= dma_out.awsize;
    m_axi_awburst <= dma_out.awburst;
    m_axi_awvalid <= dma_out.awvalid;
    m_axi_wdata   <= dma_out.wdata;
    m_axi_wstrb   <= dma_out.wstrb;
    m_axi_wlast   <= dma_out.wlast;
    m_axi_wvalid  <= dma_out.wvalid;
    m_axi_bready  <= dma_out.bready;
    m_axi_araddr  <= dma_out.araddr;
    m_axi_arlen   <= dma_out.arlen;
    m_axi_arsize  <= dma_out.arsize;
    m_axi_arburst <= dma_out.arburst;
    m_axi_arvalid <= dma_out.arvalid;
    m_axi_rready  <= dma_out.rready;

    -- Flat → DUT (drive dma_in record as single concurrent assignment)
    dma_in <= (
        awready => m_axi_awready,
        wready  => m_axi_wready,
        bid     => (others => '0'),
        bresp   => m_axi_bresp,
        bvalid  => m_axi_bvalid,
        arready => m_axi_arready,
        rid     => (others => '0'),
        rdata   => m_axi_rdata,
        rresp   => m_axi_rresp,
        rlast   => m_axi_rlast,
        rvalid  => m_axi_rvalid
    );

    -------------------------------------------------------------------------
    -- AXI4 Memory Model
    -- Full burst support (INCR, 128-bit data bus, 16 bytes/beat).
    -- AW/W: accept AW, then consume awlen+1 W beats, write strobe bytes.
    -- AR/R: accept AR, serve arlen+1 R beats, read 16 bytes per beat.
    -------------------------------------------------------------------------

    m_axi_awready <= not aw_latched;
    m_axi_wready  <= aw_latched;
    m_axi_arready <= not rd_pending;
    m_axi_rresp   <= "00";

    p_axi_wr : process(clk)
    begin
        if rising_edge(clk) then
            -- B consumed
            if m_axi_bvalid = '1' and m_axi_bready = '1' then
                m_axi_bvalid <= '0';
            end if;

            -- AW accept
            if m_axi_awvalid = '1' and aw_latched = '0' then
                aw_addr_r  <= unsigned(m_axi_awaddr(15 downto 0));
                aw_latched <= '1';
            end if;

            -- W beat: write all strobe-asserted bytes
            if aw_latched = '1' and m_axi_wvalid = '1' then
                for i in 0 to 15 loop
                    if m_axi_wstrb(i) = '1' then
                        host_mem.wr(to_integer(aw_addr_r) + i,
                            m_axi_wdata(i * 8 + 7 downto i * 8));
                    end if;
                end loop;
                aw_addr_r <= aw_addr_r + 16;
                if m_axi_wlast = '1' then
                    aw_latched   <= '0';
                    m_axi_bvalid <= '1';
                    m_axi_bresp  <= "00";
                end if;
            end if;
        end if;
    end process;

    p_axi_rd : process(clk)
    begin
        if rising_edge(clk) then
            -- Beat consumed
            if m_axi_rvalid = '1' and m_axi_rready = '1' then
                if m_axi_rlast = '1' then
                    rd_pending   <= '0';
                    m_axi_rvalid <= '0';
                    m_axi_rlast  <= '0';
                else
                    rd_beat_cnt  <= rd_beat_cnt + 1;
                    rd_addr_r    <= rd_addr_r + 16;
                    m_axi_rvalid <= '0';
                end if;
            end if;

            -- AR accept
            if m_axi_arvalid = '1' and rd_pending = '0' then
                rd_addr_r   <= unsigned(m_axi_araddr(15 downto 0));
                rd_len_r    <= unsigned(m_axi_arlen);
                rd_beat_cnt <= (others => '0');
                rd_pending  <= '1';
            end if;

            -- Present read beat
            if rd_pending = '1' and m_axi_rvalid = '0' then
                for i in 0 to 15 loop
                    m_axi_rdata(i * 8 + 7 downto i * 8) <=
                        host_mem.rd(to_integer(rd_addr_r) + i);
                end loop;
                m_axi_rvalid <= '1';
                if rd_beat_cnt = rd_len_r then
                    m_axi_rlast <= '1';
                else
                    m_axi_rlast <= '0';
                end if;
            end if;
        end if;
    end process;

    -------------------------------------------------------------------------
    -- Stimulus
    -------------------------------------------------------------------------
    p_stim : process
        -- Frame: 60-byte IPv4/TCP (same as tb_eth_e2e)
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

        -- Frame B: different src IP (192.168.1.101)
        variable frame_b : byte_array_t(0 to FRAME_LEN - 1) := (
            x"DE", x"AD", x"BE", x"EF", x"00", x"01",
            x"CA", x"FE", x"BA", x"BE", x"00", x"03",
            x"08", x"00",
            x"45", x"00", x"00", x"2E",
            x"12", x"35", x"00", x"00",
            x"40", x"06", x"00", x"00",
            x"C0", x"A8", x"01", x"65",
            x"0A", x"00", x"00", x"01",
            x"30", x"3A", x"00", x"50",
            x"00", x"00", x"00", x"02",
            x"00", x"00", x"00", x"00",
            x"50", x"02", x"FF", x"FF",
            x"00", x"00", x"00", x"00",
            x"11", x"22", x"33", x"44",
            x"55", x"66"
        );

        -- Frame C: yet another src IP (192.168.1.102)
        variable frame_c : byte_array_t(0 to FRAME_LEN - 1) := (
            x"DE", x"AD", x"BE", x"EF", x"00", x"01",
            x"CA", x"FE", x"BA", x"BE", x"00", x"04",
            x"08", x"00",
            x"45", x"00", x"00", x"2E",
            x"12", x"36", x"00", x"00",
            x"40", x"06", x"00", x"00",
            x"C0", x"A8", x"01", x"66",
            x"0A", x"00", x"00", x"01",
            x"30", x"3B", x"00", x"50",
            x"00", x"00", x"00", x"03",
            x"00", x"00", x"00", x"00",
            x"50", x"02", x"FF", x"FF",
            x"00", x"00", x"00", x"00",
            x"77", x"88", x"99", x"AA",
            x"BB", x"CC"
        );

        variable crc_val    : std_logic_vector(31 downto 0);
        variable tmp32     : std_logic_vector(31 downto 0);
        variable tmp16     : std_logic_vector(15 downto 0);
        variable tx_cycles : natural := 0;

        ---------------------------------------------------------------
        -- Compute CRC via eth_crc32 instance
        ---------------------------------------------------------------
        procedure compute_crc(
            variable f   : in byte_array_t;
            variable crc : out std_logic_vector(31 downto 0)
        ) is
        begin
            crc_init <= '1';
            wait until rising_edge(clk);
            crc_init <= '0';
            wait until rising_edge(clk);
            for i in f'range loop
                crc_din <= f(i);
                crc_dv  <= '1';
                wait until rising_edge(clk);
            end loop;
            crc_dv <= '0';
            wait until rising_edge(clk);
            crc := crc_out;
        end procedure;

        ---------------------------------------------------------------
        -- Send one RGMII byte (DDR: lo nibble on rising, hi on falling)
        ---------------------------------------------------------------
        procedure send_rgmii_byte(
            constant b : in std_logic_vector(7 downto 0)
        ) is
        begin
            rgmii_rxd    <= b(3 downto 0);
            rgmii_rx_ctl <= '1';
            wait until rising_edge(clk);
            rgmii_rxd    <= b(7 downto 4);
            wait until falling_edge(clk);
        end procedure;

        ---------------------------------------------------------------
        -- Send preamble + SFD via RGMII
        ---------------------------------------------------------------
        procedure send_rgmii_preamble_sfd is
        begin
            for i in 0 to 6 loop
                send_rgmii_byte(x"55");
            end loop;
            send_rgmii_byte(x"D5");
        end procedure;

        ---------------------------------------------------------------
        -- Inject a full frame via RGMII (preamble+SFD+data+FCS)
        ---------------------------------------------------------------
        procedure inject_frame(variable f : in byte_array_t) is
            variable fcs : std_logic_vector(31 downto 0);
        begin
            compute_crc(f, fcs);
            send_rgmii_preamble_sfd;
            for i in f'range loop
                send_rgmii_byte(f(i));
            end loop;
            send_rgmii_byte(fcs(7 downto 0));
            send_rgmii_byte(fcs(15 downto 8));
            send_rgmii_byte(fcs(23 downto 16));
            send_rgmii_byte(fcs(31 downto 24));
            rgmii_rxd    <= (others => '0');
            rgmii_rx_ctl <= '0';
            wait until rising_edge(clk);
        end procedure;

        ---------------------------------------------------------------
        -- Fill completion area with sentinel 0xFF (call before doorbell)
        ---------------------------------------------------------------
        procedure fill_sentinel(
            constant addr : in natural;
            constant size : in natural
        ) is
        begin
            for i in 0 to size - 1 loop
                host_mem.wr(addr + i, x"FF");
            end loop;
        end procedure;

        ---------------------------------------------------------------
        -- Poll last byte of completion for change from sentinel 0xFF
        ---------------------------------------------------------------
        procedure poll_completion(
            constant addr    : in natural;
            constant size    : in natural;
            constant timeout : in natural
        ) is
        begin
            for i in 0 to timeout - 1 loop
                if host_mem.rd(addr + size - 1) /= x"FF" then
                    return;
                end if;
                wait until rising_edge(clk);
            end loop;
        end procedure;

        ---------------------------------------------------------------
        -- Poll for intx_irq pulse (timeout cycles)
        ---------------------------------------------------------------
        procedure wait_irq(constant timeout : in natural) is
        begin
            for i in 0 to timeout - 1 loop
                if intx_irq = '1' then
                    return;
                end if;
                wait until rising_edge(clk);
            end loop;
        end procedure;

        ---------------------------------------------------------------
        -- Pre-load RX descriptor into host memory
        -- 64 bytes, same layout as TX descriptor:
        --   [15:0] flags, [31:16] rsv, [47:32] nsegs, [63:48] rsv
        --   [95:64] opaque
        --   seg0: [159:96] addr, [175:160] len, [191:176] rsv
        --   (remaining segs zeroed)
        ---------------------------------------------------------------
        procedure load_rx_desc(
            constant desc_addr : in natural;
            constant buf_addr  : in std_logic_vector(63 downto 0);
            constant buf_len   : in std_logic_vector(15 downto 0);
            constant opaque    : in std_logic_vector(31 downto 0)
        ) is
        begin
            -- Zero entire 64-byte descriptor
            for i in 0 to 63 loop
                host_write_byte(desc_addr + i, x"00");
            end loop;
            -- nsegs=1 (bytes 4-5)
            host_write_byte(desc_addr + 4, x"01");
            host_write_byte(desc_addr + 5, x"00");
            -- opaque (bytes 8-11)
            host_write_dword(desc_addr + 8, opaque);
            -- seg0.addr (bytes 12-19)
            host_write_qword(desc_addr + 12, buf_addr);
            -- seg0.len (bytes 20-21)
            host_write_byte(desc_addr + 20, buf_len(7 downto 0));
            host_write_byte(desc_addr + 21, buf_len(15 downto 8));
        end procedure;

        ---------------------------------------------------------------
        -- Pre-load TX descriptor into host memory
        -- 64 bytes at desc_addr
        ---------------------------------------------------------------
        procedure load_tx_desc(
            constant desc_addr  : in natural;
            constant opaque     : in std_logic_vector(31 downto 0);
            constant seg0_addr  : in std_logic_vector(63 downto 0);
            constant seg0_len   : in std_logic_vector(15 downto 0)
        ) is
        begin
            -- Zero entire 64-byte descriptor
            for i in 0 to 63 loop
                host_write_byte(desc_addr + i, x"00");
            end loop;
            -- flags=0, vlan_tci=0 (bytes 0-3)
            -- nsegs=1 (bytes 4-5)
            host_write_byte(desc_addr + 4, x"01");
            host_write_byte(desc_addr + 5, x"00");
            -- csum_start=0, csum_off=0 (bytes 6-7)
            -- opaque (bytes 8-11)
            host_write_dword(desc_addr + 8, opaque);
            -- seg0.addr (bytes 12-19)
            host_write_qword(desc_addr + 12, seg0_addr);
            -- seg0.len (bytes 20-21)
            host_write_byte(desc_addr + 20, seg0_len(7 downto 0));
            host_write_byte(desc_addr + 21, seg0_len(15 downto 8));
        end procedure;

        -- TX completion: ring_base + ring_size*64 + head*32
        -- 0x4000 + 16*64 + 0*32 = 0x4400
        constant TX_CPL_BASE : natural := 16#4400#;

        -- RX completion: ring_base + ring_size*64 + head*32
        -- 0x1000 + 16*64 + head*32 = 0x1400 + head*32
        constant RX_CPL_BASE : natural := 16#1400#;

    begin
        ---------------------------------------------------------------
        -- Reset
        ---------------------------------------------------------------
        rst <= '1';
        wait for CLK_PERIOD * 10;
        wait until rising_edge(clk);
        rst <= '0';
        -- Wait for reset synchronizer in eth_top (3 FF stages)
        for i in 0 to 9 loop
            wait until rising_edge(clk);
        end loop;

        ---------------------------------------------------------------
        -- Register init: enable NIC + configure queues
        ---------------------------------------------------------------
        report "INIT: Configuring NIC registers";

        -- Enable device
        reg_write(ETH_REG_DEV_CTRL, x"00000002",
                  reg_addr, reg_wdata, reg_wen, clk);

        -- RXQ0: ring base = 0x1000
        reg_write(rxq_reg_offset(0, RXQ_OFF_RING_BASE_LO), x"00001000",
                  reg_addr, reg_wdata, reg_wen, clk);
        reg_write(rxq_reg_offset(0, RXQ_OFF_RING_BASE_HI), x"00000000",
                  reg_addr, reg_wdata, reg_wen, clk);

        -- Enable RXQ0
        reg_write(rxq_reg_offset(0, RXQ_OFF_CTRL), x"00000001",
                  reg_addr, reg_wdata, reg_wen, clk);

        -- TXQ0: ring base = 0x4000
        reg_write(txq_reg_offset(0, TXQ_OFF_RING_BASE_LO), x"00004000",
                  reg_addr, reg_wdata, reg_wen, clk);
        reg_write(txq_reg_offset(0, TXQ_OFF_RING_BASE_HI), x"00000000",
                  reg_addr, reg_wdata, reg_wen, clk);

        -- Enable TXQ0
        reg_write(txq_reg_offset(0, TXQ_OFF_CTRL), x"00000001",
                  reg_addr, reg_wdata, reg_wen, clk);

        -- Allow registers to propagate
        for i in 0 to 4 loop
            wait until rising_edge(clk);
        end loop;

        ---------------------------------------------------------------
        -- TEST 1: RX Single Packet (Full Driver Path)
        ---------------------------------------------------------------
        report "TEST 1: RX Single Packet (Full Driver Path)";

        -- Pre-load RX descriptor #0 at 0x1000
        load_rx_desc(16#1000#,
                     x"0000000000002000",  -- buf_addr
                     x"0800",              -- buf_len
                     x"DEAD0001");         -- opaque

        -- Sentinel: pre-fill completion area before doorbell
        fill_sentinel(RX_CPL_BASE, 32);

        -- Doorbell: tell HW that tail=1 (1 descriptor available)
        reg_write(rxq_reg_offset(0, RXQ_OFF_TAIL), x"00000001",
                  reg_addr, reg_wdata, reg_wen, clk);

        -- Allow descriptor fetch to complete
        for i in 0 to 49 loop
            wait until rising_edge(clk);
        end loop;

        -- Inject frame via RGMII
        inject_frame(frame);

        -- Wait for all 32 completion bytes to be written
        poll_completion(RX_CPL_BASE, 32, 5000);

        -- Verify completion: opaque
        tmp32 := host_read_dword(RX_CPL_BASE);
        assert tmp32 = x"DEAD0001"
            report "TEST 1 FAIL: opaque mismatch, got 0x" &
                   to_hstring(tmp32)
            severity failure;

        -- Verify completion: pkt_len (bytes 4-5)
        tmp16 := host_read_dword(RX_CPL_BASE + 4)(15 downto 0);
        assert tmp16 = std_logic_vector(to_unsigned(60, 16))
            report "TEST 1 FAIL: pkt_len mismatch, got " &
                   integer'image(to_integer(unsigned(tmp16)))
            severity failure;

        -- Verify DMA'd packet data at 0x2000
        for i in 0 to FRAME_LEN - 1 loop
            assert host_read_byte(16#2000# + i) = frame(i)
                report "TEST 1 FAIL: DMA data mismatch at byte " &
                       integer'image(i) &
                       " expected 0x" & to_hstring(frame(i)) &
                       " got 0x" & to_hstring(host_read_byte(16#2000# + i))
                severity failure;
        end loop;

        report "TEST 1 PASSED";

        -- Inter-test gap
        for i in 0 to 49 loop
            wait until rising_edge(clk);
        end loop;

        ---------------------------------------------------------------
        -- TEST 2: RX Multi-Packet (2 Frames)
        ---------------------------------------------------------------
        report "TEST 2: RX Multi-Packet (2 Frames)";

        -- Pre-load RX descriptor #1 at 0x1040
        load_rx_desc(16#1040#,
                     x"0000000000002800",
                     x"0800",
                     x"DEAD0002");

        -- Pre-load RX descriptor #2 at 0x1080
        load_rx_desc(16#1080#,
                     x"0000000000003000",
                     x"0800",
                     x"DEAD0003");

        -- Sentinel: pre-fill completion areas before doorbell
        fill_sentinel(RX_CPL_BASE + 32, 32);
        fill_sentinel(RX_CPL_BASE + 64, 32);

        -- Doorbell: tail=3 (head was 1 after test 1)
        reg_write(rxq_reg_offset(0, RXQ_OFF_TAIL), x"00000003",
                  reg_addr, reg_wdata, reg_wen, clk);

        -- Allow descriptor fetch
        for i in 0 to 49 loop
            wait until rising_edge(clk);
        end loop;

        -- Inject frame B
        inject_frame(frame_b);

        -- Wait for completion #1 at RX_CPL_BASE + 1*32 = 0x1120
        poll_completion(RX_CPL_BASE + 32, 32, 5000);

        -- Verify completion #1
        tmp32 := host_read_dword(RX_CPL_BASE + 32);
        assert tmp32 = x"DEAD0002"
            report "TEST 2 FAIL: cpl#1 opaque mismatch, got 0x" &
                   to_hstring(tmp32)
            severity failure;

        -- Verify DMA'd data at 0x2800
        for i in 0 to FRAME_LEN - 1 loop
            assert host_read_byte(16#2800# + i) = frame_b(i)
                report "TEST 2 FAIL: frame B data mismatch at byte " &
                       integer'image(i)
                severity failure;
        end loop;

        -- Inter-frame gap
        for i in 0 to 49 loop
            wait until rising_edge(clk);
        end loop;

        -- Inject frame C
        inject_frame(frame_c);

        -- Wait for completion #2 at RX_CPL_BASE + 2*32 = 0x1140
        poll_completion(RX_CPL_BASE + 64, 32, 5000);

        -- Verify completion #2
        tmp32 := host_read_dword(RX_CPL_BASE + 64);
        assert tmp32 = x"DEAD0003"
            report "TEST 2 FAIL: cpl#2 opaque mismatch, got 0x" &
                   to_hstring(tmp32)
            severity failure;

        -- Verify DMA'd data at 0x3000
        for i in 0 to FRAME_LEN - 1 loop
            assert host_read_byte(16#3000# + i) = frame_c(i)
                report "TEST 2 FAIL: frame C data mismatch at byte " &
                       integer'image(i)
                severity failure;
        end loop;

        report "TEST 2 PASSED";

        -- Inter-test gap
        for i in 0 to 49 loop
            wait until rising_edge(clk);
        end loop;

        ---------------------------------------------------------------
        -- TEST 3: TX Single Packet
        ---------------------------------------------------------------
        report "TEST 3: TX Single Packet";

        -- Pre-load 60-byte TX payload at 0x5000
        for i in 0 to 59 loop
            host_write_byte(16#5000# + i,
                std_logic_vector(to_unsigned(i, 8)));
        end loop;

        -- Pre-load TX descriptor #0 at 0x4000
        load_tx_desc(16#4000#,
                     x"BEEF0001",
                     x"0000000000005000",
                     x"003C");  -- 60 bytes

        -- Sentinel: pre-fill TX completion area
        fill_sentinel(TX_CPL_BASE, 32);

        -- Doorbell: tail=1
        reg_write(txq_reg_offset(0, TXQ_OFF_TAIL), x"00000001",
                  reg_addr, reg_wdata, reg_wen, clk);

        -- Wait for RGMII TX activity
        for i in 0 to 4999 loop
            if rgmii_tx_ctl = '1' then
                exit;
            end if;
            wait until rising_edge(clk);
        end loop;

        assert rgmii_tx_ctl = '1'
            report "TEST 3 FAIL: RGMII TX never started"
            severity failure;

        -- Count TX active cycles
        tx_cycles := 0;
        while rgmii_tx_ctl = '1' loop
            tx_cycles := tx_cycles + 1;
            wait until rising_edge(clk);
        end loop;
        report "TEST 3: TX active cycles = " &
               integer'image(tx_cycles);

        -- Wait for TX completion at TX_CPL_BASE (0x4400)
        poll_completion(TX_CPL_BASE, 32, 5000);

        -- Verify TX completion: opaque
        tmp32 := host_read_dword(TX_CPL_BASE);
        assert tmp32 = x"BEEF0001"
            report "TEST 3 FAIL: TX cpl opaque mismatch, got 0x" &
                   to_hstring(tmp32)
            severity failure;

        -- Verify TX completion: err_flags = 0 (no errors)
        tmp16 := host_read_dword(TX_CPL_BASE + 4)(31 downto 16);
        assert tmp16 = x"0000"
            report "TEST 3 FAIL: TX err_flags not 0, got 0x" &
                   to_hstring(tmp16)
            severity failure;

        report "TEST 3 PASSED";

        ---------------------------------------------------------------
        -- Done
        ---------------------------------------------------------------
        report "ALL TESTS PASSED";
        done <= true;
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
