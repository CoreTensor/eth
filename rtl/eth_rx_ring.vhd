-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_rx_ring.vhd
-- Standard: VHDL-2008
-- Per-queue RX descriptor ring controller — self-contained AXI4 burst master.
-- Reads 64-byte S/G descriptors (4 x 128-bit beats), assembles 8-bit packet
-- bytes into 128-bit AXI beats for DMA write across scatter segments,
-- writes 32-byte unified completions (2 x 128-bit beats).
--
-- Descriptor layout mirrors TX ring for driver symmetry:
--   [15:0]   flags      [31:16] reserved_vlan
--   [47:32]  nsegs      [63:48] reserved_ext
--   [95:64]  opaque
--   SG seg[i] at bit 96+i*96: addr[63:0], len[15:0], rsv[15:0]

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.axi4_pkg.all;
use work.safe_numeric_pkg.all;

entity eth_rx_ring is
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        -- Configuration
        ring_base    : in  std_logic_vector(63 downto 0);
        ring_size    : in  std_logic_vector(15 downto 0);
        enable       : in  std_logic;
        -- AXI4 burst master interface
        axi_m2s     : out axi4_m2s_t;
        axi_s2m     : in  axi4_s2m_t;
        -- Packet byte stream from pkt_buf_rx DMA port
        pkt_data     : in  std_logic_vector(7 downto 0);
        pkt_valid    : in  std_logic;
        pkt_last     : in  std_logic;
        pkt_ready    : out std_logic;
        -- Packet metadata from RX pipeline
        pkt_avail    : in  std_logic;  -- packet available (= rxp_out_valid)
        pkt_len      : in  std_logic_vector(15 downto 0);
        pkt_status   : in  std_logic_vector(7 downto 0);
        pkt_done     : out std_logic;  -- acknowledge packet consumed
        pkt_rss_hash : in  std_logic_vector(31 downto 0);
        pkt_vlan_tci : in  std_logic_vector(15 downto 0);
        -- Doorbell
        doorbell     : in  std_logic;
        doorbell_val : in  std_logic_vector(15 downto 0);
        -- Status
        head_ptr     : out std_logic_vector(15 downto 0);
        tail_ptr     : out std_logic_vector(15 downto 0);
        ring_empty   : out std_logic
    );
end entity eth_rx_ring;

architecture rtl of eth_rx_ring is

    type state_t is (ST_IDLE,
                     ST_DESC_AR, ST_DESC_RD,
                     ST_PARSE_DESC,
                     ST_WAIT_PKT,
                     ST_PKT_AW, ST_PKT_W,
                     ST_PKT_B,
                     ST_CPL_AW, ST_CPL_W, ST_CPL_B,
                     ST_ADVANCE);
    signal state : state_t := ST_IDLE;

    -- Ring pointers
    signal head_r    : unsigned(15 downto 0) := (others => '0');
    signal tail_r    : unsigned(15 downto 0) := (others => '0');
    signal size_mask : unsigned(15 downto 0);
    signal empty_r   : std_logic := '1';

    -- AXI output register
    signal m2s_r : axi4_m2s_t := AXI4_M2S_INIT;

    -- Descriptor assembly (512 bits = 4 x 128-bit beats)
    signal desc_data : std_logic_vector(511 downto 0) := (others => '0');
    signal desc_beat : unsigned(1 downto 0) := (others => '0');

    -- Parsed descriptor fields
    signal desc_opaque : std_logic_vector(31 downto 0) := (others => '0');
    signal nsegs_r     : unsigned(15 downto 0) := (others => '0');
    signal cur_seg     : unsigned(1 downto 0) := (others => '0');
    signal seg_addr    : std_logic_vector(63 downto 0) := (others => '0');
    signal seg_len     : unsigned(15 downto 0) := (others => '0');

    -- Segment cache: pre-extracted from desc_data in ST_PARSE_DESC
    signal seg_cache : sg_array_t := (others => SG_ENTRY_INIT);

    -- Latched packet info
    signal cur_pkt_len    : unsigned(15 downto 0) := (others => '0');
    signal cur_pkt_status : std_logic_vector(7 downto 0) := (others => '0');
    signal cur_rss_hash   : std_logic_vector(31 downto 0) := (others => '0');
    signal cur_vlan_tci   : std_logic_vector(15 downto 0) := (others => '0');

    -- Packet write: assemble 8-bit bytes -> 128-bit beats
    signal wr_word     : std_logic_vector(127 downto 0) := (others => '0');
    signal wr_strb     : std_logic_vector(15 downto 0) := (others => '0');
    signal wr_byte_idx : unsigned(3 downto 0) := (others => '0');  -- 0..15
    signal wr_bytes_rem: unsigned(15 downto 0) := (others => '0');
    signal wr_beat_cnt : unsigned(7 downto 0) := (others => '0');
    signal wr_burst_len: unsigned(7 downto 0) := (others => '0');

    -- Completion write: 2 beats (256 bits)
    signal cpl_beat    : unsigned(0 downto 0) := (others => '0');
    signal err_flags_r : std_logic_vector(15 downto 0) := (others => '0');

    -- Remaining packet bytes (tracks across segments)
    signal pkt_bytes_rem : unsigned(15 downto 0) := (others => '0');

    signal pkt_done_r     : std_logic := '0';
    signal pkt_ready_r   : std_logic := '0';
    signal pkt_last_seen : std_logic := '0';  -- set when pkt_last seen in ST_PKT_W

begin

    size_mask <= unsigned(ring_size) - 1;

    axi_m2s    <= m2s_r;
    head_ptr   <= std_logic_vector(head_r);
    tail_ptr   <= std_logic_vector(tail_r);
    ring_empty <= empty_r;
    pkt_done   <= pkt_done_r;
    pkt_ready  <= pkt_ready_r;

    process(clk)
        variable burst_len_v : unsigned(7 downto 0);
        variable eff_len_v   : unsigned(15 downto 0);
        variable next_head   : unsigned(15 downto 0);
        variable next_seg    : sg_entry_t;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state          <= ST_IDLE;
                head_r         <= (others => '0');
                tail_r         <= (others => '0');
                empty_r        <= '1';
                m2s_r          <= AXI4_M2S_INIT;
                desc_data      <= (others => '0');
                desc_beat      <= (others => '0');
                desc_opaque    <= (others => '0');
                nsegs_r        <= (others => '0');
                cur_seg        <= (others => '0');
                seg_addr       <= (others => '0');
                seg_len        <= (others => '0');
                seg_cache      <= (others => SG_ENTRY_INIT);
                cur_pkt_len    <= (others => '0');
                cur_pkt_status <= (others => '0');
                cur_rss_hash   <= (others => '0');
                cur_vlan_tci   <= (others => '0');
                wr_word        <= (others => '0');
                wr_strb        <= (others => '0');
                wr_byte_idx    <= (others => '0');
                wr_bytes_rem   <= (others => '0');
                wr_beat_cnt    <= (others => '0');
                wr_burst_len   <= (others => '0');
                pkt_bytes_rem  <= (others => '0');
                cpl_beat       <= (others => '0');
                err_flags_r    <= (others => '0');
                pkt_done_r     <= '0';
                pkt_ready_r    <= '0';
                pkt_last_seen  <= '0';
            else
                -- Default: deassert one-shots
                pkt_done_r  <= '0';

                -- Doorbell
                if doorbell = '1' then
                    tail_r <= unsigned(doorbell_val);
                end if;

                -- Empty flag
                if doorbell = '1' then
                    if head_r = unsigned(doorbell_val) then
                        empty_r <= '1';
                    else
                        empty_r <= '0';
                    end if;
                else
                    if head_r = tail_r then
                        empty_r <= '1';
                    else
                        empty_r <= '0';
                    end if;
                end if;

                case state is

                    when ST_IDLE =>
                        m2s_r       <= AXI4_M2S_INIT;
                        pkt_ready_r <= '0';
                        if enable = '1' and head_r /= tail_r then
                            -- Issue AR for descriptor: ring_base + head*64, 4 beats
                            m2s_r.araddr  <= std_logic_vector(
                                unsigned(ring_base) +
                                (resize(head_r, 64) sll RX_DESC_SHIFT));
                            m2s_r.arlen   <= AXI_LEN_4;  -- 4 beats
                            m2s_r.arsize  <= AXI_SIZE_16;
                            m2s_r.arburst <= AXI_BURST_INCR;
                            m2s_r.arvalid <= '1';
                            m2s_r.rready  <= '1';
                            desc_beat     <= (others => '0');
                            state <= ST_DESC_AR;
                        end if;

                    when ST_DESC_AR =>
                        if axi_s2m.arready = '1' then
                            m2s_r.arvalid <= '0';
                            state <= ST_DESC_RD;
                        end if;

                    when ST_DESC_RD =>
                        -- Collect 4 beats into desc_data
                        m2s_r.rready <= '1';
                        if axi_s2m.rvalid = '1' then
                            case safe_to_nat(desc_beat) is
                                when 0 => desc_data(127 downto 0)   <= axi_s2m.rdata;
                                when 1 => desc_data(255 downto 128) <= axi_s2m.rdata;
                                when 2 => desc_data(383 downto 256) <= axi_s2m.rdata;
                                when 3 => desc_data(511 downto 384) <= axi_s2m.rdata;
                                when others => null;
                            end case;
                            if axi_s2m.rlast = '1' then
                                m2s_r.rready <= '0';
                                state <= ST_PARSE_DESC;
                            else
                                desc_beat <= desc_beat + 1;
                            end if;
                        end if;

                    when ST_PARSE_DESC =>
                        desc_opaque <= desc_data(95 downto 64);
                        nsegs_r     <= unsigned(desc_data(47 downto 32));
                        cur_seg     <= (others => '0');
                        err_flags_r <= (others => '0');

                        -- Pre-cache all 4 segments
                        for i in 0 to 3 loop
                            seg_cache(i) <= get_sg_segment(desc_data, i);
                        end loop;

                        -- Load segment 0
                        seg_addr    <= desc_data(159 downto 96);
                        seg_len     <= unsigned(desc_data(175 downto 160));

                        -- Validate nsegs: must be 1..4
                        if unsigned(desc_data(47 downto 32)) = 0 or
                           unsigned(desc_data(47 downto 32)) > 4 then
                            -- Malformed descriptor: skip to error completion
                            err_flags_r(ERR_DESC) <= '1';
                            m2s_r.awaddr  <= std_logic_vector(
                                unsigned(ring_base) +
                                (resize(unsigned(ring_size), 64) sll 6) +
                                (resize(head_r, 64) sll DMA_CPL_SHIFT));
                            m2s_r.awlen   <= AXI_LEN_2;  -- 2 beats
                            m2s_r.awsize  <= AXI_SIZE_16;
                            m2s_r.awburst <= AXI_BURST_INCR;
                            m2s_r.awvalid <= '1';
                            cpl_beat      <= (others => '0');
                            cur_pkt_len   <= (others => '0');
                            state         <= ST_CPL_AW;
                        else
                            m2s_r       <= AXI4_M2S_INIT;
                            state       <= ST_WAIT_PKT;
                        end if;

                    when ST_WAIT_PKT =>
                        m2s_r <= AXI4_M2S_INIT;
                        if pkt_avail = '1' then
                            -- Latch packet metadata
                            cur_pkt_len    <= unsigned(pkt_len);
                            cur_pkt_status <= pkt_status;
                            cur_rss_hash   <= pkt_rss_hash;
                            cur_vlan_tci   <= pkt_vlan_tci;
                            pkt_last_seen  <= '0';
                            pkt_bytes_rem  <= unsigned(pkt_len);
                            -- Effective length = min(pkt_len, seg_len)
                            if unsigned(pkt_len) < seg_len then
                                eff_len_v := unsigned(pkt_len);
                            else
                                eff_len_v := seg_len;
                            end if;
                            -- Compute burst length
                            burst_len_v := compute_burst_len(eff_len_v);
                            wr_burst_len <= burst_len_v;
                            -- Issue AW for packet write to seg[0]
                            m2s_r.awaddr  <= seg_addr;
                            m2s_r.awlen   <= std_logic_vector(burst_len_v);
                            m2s_r.awsize  <= AXI_SIZE_16;
                            m2s_r.awburst <= AXI_BURST_INCR;
                            m2s_r.awvalid <= '1';
                            wr_byte_idx   <= (others => '0');
                            wr_bytes_rem  <= eff_len_v;
                            wr_beat_cnt   <= (others => '0');
                            wr_word       <= (others => '0');
                            wr_strb       <= (others => '0');
                            state         <= ST_PKT_AW;
                        end if;

                    when ST_PKT_AW =>
                        if axi_s2m.awready = '1' then
                            m2s_r.awvalid <= '0';
                            state <= ST_PKT_W;
                        end if;

                    when ST_PKT_W =>
                        -- Assemble 16 bytes from pkt_data into wr_word, then write beat
                        pkt_ready_r <= '1';

                        if pkt_valid = '1' and pkt_ready_r = '1' then
                            -- Store byte into word (byte-lane loop rather than a
                            -- dynamic slice, which GHDL synthesis rejects)
                            for i in 0 to 15 loop
                                if i = safe_to_nat(wr_byte_idx) then
                                    wr_word(i * 8 + 7 downto i * 8) <= pkt_data;
                                end if;
                            end loop;
                            wr_strb(safe_to_nat(wr_byte_idx)) <= '1';
                            wr_bytes_rem  <= wr_bytes_rem - 1;
                            pkt_bytes_rem <= pkt_bytes_rem - 1;
                            if pkt_last = '1' then
                                pkt_last_seen <= '1';
                            end if;

                            if wr_byte_idx = 15 or wr_bytes_rem = 1 or pkt_last = '1' then
                                -- Beat complete (full, segment end, or pkt end)
                                pkt_ready_r  <= '0';
                                m2s_r.wdata  <= wr_word;
                                for i in 0 to 15 loop
                                    if i = safe_to_nat(wr_byte_idx) then
                                        m2s_r.wdata(i * 8 + 7 downto i * 8) <= pkt_data;
                                    end if;
                                end loop;
                                m2s_r.wstrb  <= wr_strb;
                                m2s_r.wstrb(safe_to_nat(wr_byte_idx)) <= '1';
                                if wr_bytes_rem = 1 or pkt_last = '1' then
                                    m2s_r.wlast <= '1';
                                else
                                    m2s_r.wlast <= '0';
                                end if;
                                m2s_r.wvalid <= '1';
                            else
                                wr_byte_idx <= wr_byte_idx + 1;
                            end if;
                        end if;

                        -- Handle wready handshake
                        if m2s_r.wvalid = '1' and axi_s2m.wready = '1' then
                            m2s_r.wvalid <= '0';
                            wr_beat_cnt  <= wr_beat_cnt + 1;
                            if m2s_r.wlast = '1' then
                                m2s_r.wlast  <= '0';
                                m2s_r.bready <= '1';
                                pkt_ready_r  <= '0';
                                state <= ST_PKT_B;
                            else
                                -- Reset for next beat
                                wr_byte_idx <= (others => '0');
                                wr_word     <= (others => '0');
                                wr_strb     <= (others => '0');
                                pkt_ready_r <= '1';
                            end if;
                        end if;

                    when ST_PKT_B =>
                        m2s_r.bready <= '1';
                        pkt_ready_r  <= '0';
                        if axi_s2m.bvalid = '1' then
                            m2s_r.bready <= '0';
                            -- Check: more segments and pkt not done?
                            if cur_seg + 1 < nsegs_r and pkt_last_seen = '0' then
                                -- Advance to next segment using cache
                                cur_seg  <= cur_seg + 1;
                                next_seg := seg_cache(safe_to_nat(cur_seg + 1));
                                seg_addr <= next_seg.addr;
                                seg_len  <= unsigned(next_seg.len);
                                if pkt_bytes_rem < unsigned(next_seg.len) then
                                    eff_len_v := pkt_bytes_rem;
                                else
                                    eff_len_v := unsigned(next_seg.len);
                                end if;
                                burst_len_v := compute_burst_len(eff_len_v);
                                wr_bytes_rem <= eff_len_v;
                                -- Issue new AW for next segment
                                m2s_r.awaddr  <= next_seg.addr;
                                m2s_r.awlen   <= std_logic_vector(burst_len_v);
                                m2s_r.awsize  <= AXI_SIZE_16;
                                m2s_r.awburst <= AXI_BURST_INCR;
                                m2s_r.awvalid <= '1';
                                wr_byte_idx   <= (others => '0');
                                wr_beat_cnt   <= (others => '0');
                                wr_word       <= (others => '0');
                                wr_strb       <= (others => '0');
                                state         <= ST_PKT_AW;
                            else
                                -- All segments done or pkt done: write completion
                                -- cpl_addr = ring_base + ring_size*64 + head*32
                                m2s_r.awaddr  <= std_logic_vector(
                                    unsigned(ring_base) +
                                    (resize(unsigned(ring_size), 64) sll 6) +
                                    (resize(head_r, 64) sll DMA_CPL_SHIFT));
                                m2s_r.awlen   <= AXI_LEN_2;  -- 2 beats
                                m2s_r.awsize  <= AXI_SIZE_16;
                                m2s_r.awburst <= AXI_BURST_INCR;
                                m2s_r.awvalid <= '1';
                                cpl_beat      <= (others => '0');
                                state         <= ST_CPL_AW;
                            end if;
                        end if;

                    when ST_CPL_AW =>
                        if axi_s2m.awready = '1' then
                            m2s_r.awvalid <= '0';
                            -- Beat 0: [31:0] opaque, [47:32] pkt_len, [63:48] err_flags,
                            --         [79:64] qid, [95:80] csum_flags, [127:96] rss_hash
                            m2s_r.wdata  <=
                                cur_rss_hash &                 -- [127:96] rss_hash
                                x"00" & cur_pkt_status &       -- [95:80] csum_flags
                                x"0000" &                      -- [79:64] qid
                                err_flags_r &                  -- [63:48] err_flags
                                std_logic_vector(cur_pkt_len) &-- [47:32] pkt_len
                                desc_opaque;                   -- [31:0] opaque
                            m2s_r.wstrb  <= AXI_STRB_FULL;
                            m2s_r.wlast  <= '0';
                            m2s_r.wvalid <= '1';
                            cpl_beat     <= (others => '0');
                            state        <= ST_CPL_W;
                        end if;

                    when ST_CPL_W =>
                        if axi_s2m.wready = '1' then
                            if cpl_beat = "0" then
                                -- Beat 1: [15:0] vlan_tci, [31:16] mark, [127:32] reserved
                                m2s_r.wdata  <= x"000000000000000000000000" &
                                                x"0000" &      -- mark
                                                cur_vlan_tci;  -- vlan_tci
                                m2s_r.wstrb  <= AXI_STRB_FULL;
                                m2s_r.wlast  <= '1';
                                m2s_r.wvalid <= '1';
                                cpl_beat     <= "1";
                            else
                                m2s_r.wvalid <= '0';
                                m2s_r.wlast  <= '0';
                                m2s_r.bready <= '1';
                                state        <= ST_CPL_B;
                            end if;
                        end if;

                    when ST_CPL_B =>
                        m2s_r.bready <= '1';
                        if axi_s2m.bvalid = '1' then
                            m2s_r.bready <= '0';
                            state <= ST_ADVANCE;
                        end if;

                    when ST_ADVANCE =>
                        m2s_r <= AXI4_M2S_INIT;
                        next_head := (head_r + 1) and size_mask;
                        head_r    <= next_head;
                        pkt_done_r <= '1';
                        if next_head = tail_r then
                            empty_r <= '1';
                        else
                            empty_r <= '0';
                        end if;
                        state <= ST_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
