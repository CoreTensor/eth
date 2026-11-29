-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_tx_ring.vhd
-- Standard: VHDL-2008
-- Per-queue TX descriptor ring controller — self-contained AXI4 burst master.
-- Reads descriptors and packet data via AXI4 bursts, streams bytes to TX pipe,
-- writes 32-byte unified completions via AXI4 bursts (2 x 128-bit beats).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.axi4_pkg.all;
use work.safe_numeric_pkg.all;

entity eth_tx_ring is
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
        -- TX byte stream to tx_pipe
        tx_data      : out std_logic_vector(7 downto 0);
        tx_valid     : out std_logic;
        tx_last      : out std_logic;
        tx_ready     : in  std_logic;
        -- TX pipe done feedback
        tx_pipe_done : in  std_logic;
        -- Doorbell
        doorbell     : in  std_logic;
        doorbell_val : in  std_logic_vector(15 downto 0);
        -- TX offload outputs
        tx_offload   : out tx_offload_t;
        -- Status
        head_ptr     : out std_logic_vector(15 downto 0);
        tail_ptr     : out std_logic_vector(15 downto 0);
        ring_empty   : out std_logic
    );
end entity eth_tx_ring;

architecture rtl of eth_tx_ring is

    type state_t is (ST_IDLE,
                     ST_DESC_AR, ST_DESC_RD,
                     ST_PARSE_DESC,
                     ST_PKT_AR, ST_PKT_RD,
                     ST_WAIT_TX_DONE,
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
    signal desc_opaque   : std_logic_vector(31 downto 0) := (others => '0');
    signal nsegs_r       : unsigned(15 downto 0) := (others => '0');
    signal cur_seg       : unsigned(1 downto 0) := (others => '0');
    signal seg_addr      : std_logic_vector(63 downto 0) := (others => '0');
    signal seg_len       : unsigned(15 downto 0) := (others => '0');

    -- Segment cache: pre-extracted from desc_data in ST_PARSE_DESC
    signal seg_cache : sg_array_t := (others => SG_ENTRY_INIT);

    -- Packet read: deserialize 128-bit beats -> 8-bit bytes
    signal pkt_beat_data : std_logic_vector(127 downto 0) := (others => '0');
    signal pkt_byte_idx  : unsigned(3 downto 0) := (others => '0');  -- 0..15
    signal pkt_bytes_rem : unsigned(15 downto 0) := (others => '0');
    signal pkt_rd_beat   : unsigned(7 downto 0) := (others => '0');  -- current beat index
    signal pkt_rd_len    : unsigned(7 downto 0) := (others => '0');  -- arlen value
    signal pkt_beat_valid: std_logic := '0';  -- beat data available for deserialize

    -- TX stream outputs
    signal tx_data_r  : std_logic_vector(7 downto 0) := (others => '0');
    signal tx_valid_r : std_logic := '0';
    signal tx_last_r  : std_logic := '0';

    -- TX offload registers
    signal csum_en_r    : std_logic := '0';
    signal csum_start_r : std_logic_vector(7 downto 0) := (others => '0');
    signal csum_off_r   : std_logic_vector(7 downto 0) := (others => '0');
    signal vlan_en_r    : std_logic := '0';
    signal vlan_tci_r   : std_logic_vector(15 downto 0) := (others => '0');

    -- Completion write: 2 beats (unified 32B layout)
    signal cpl_beat    : unsigned(0 downto 0) := (others => '0');
    signal err_flags_r : std_logic_vector(15 downto 0) := (others => '0');

    -- Accumulated packet length across segments
    signal cur_pkt_len : unsigned(15 downto 0) := (others => '0');

begin

    size_mask <= unsigned(ring_size) - 1;

    axi_m2s    <= m2s_r;
    head_ptr   <= std_logic_vector(head_r);
    tail_ptr   <= std_logic_vector(tail_r);
    ring_empty <= empty_r;
    tx_data    <= tx_data_r;
    tx_valid   <= tx_valid_r;
    tx_last    <= tx_last_r;
    tx_offload.csum_en    <= csum_en_r;
    tx_offload.csum_start <= csum_start_r;
    tx_offload.csum_off   <= csum_off_r;
    tx_offload.vlan_en    <= vlan_en_r;
    tx_offload.vlan_tci   <= vlan_tci_r;

    process(clk)
        variable burst_len   : unsigned(7 downto 0);
        variable next_seg    : sg_entry_t;
        variable next_head   : unsigned(15 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state         <= ST_IDLE;
                head_r        <= (others => '0');
                tail_r        <= (others => '0');
                empty_r       <= '1';
                m2s_r         <= AXI4_M2S_INIT;
                desc_data     <= (others => '0');
                desc_beat     <= (others => '0');
                desc_opaque   <= (others => '0');
                nsegs_r       <= (others => '0');
                cur_seg       <= (others => '0');
                seg_addr      <= (others => '0');
                seg_len       <= (others => '0');
                seg_cache     <= (others => SG_ENTRY_INIT);
                pkt_beat_data <= (others => '0');
                pkt_byte_idx  <= (others => '0');
                pkt_bytes_rem <= (others => '0');
                pkt_rd_beat   <= (others => '0');
                pkt_rd_len    <= (others => '0');
                pkt_beat_valid<= '0';
                tx_data_r     <= (others => '0');
                tx_valid_r    <= '0';
                tx_last_r     <= '0';
                csum_en_r     <= '0';
                csum_start_r  <= (others => '0');
                csum_off_r    <= (others => '0');
                vlan_en_r     <= '0';
                vlan_tci_r    <= (others => '0');
                cpl_beat      <= (others => '0');
                err_flags_r   <= (others => '0');
                cur_pkt_len   <= (others => '0');
            else
                -- Default: deassert one-shots
                tx_valid_r <= '0';
                tx_last_r  <= '0';

                -- Doorbell: latch tail pointer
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
                        m2s_r <= AXI4_M2S_INIT;
                        if enable = '1' and head_r /= tail_r then
                            -- Issue AR for descriptor: ring_base + head*64, 4 beats
                            m2s_r.araddr  <= std_logic_vector(
                                unsigned(ring_base) +
                                (resize(head_r, 64) sll TX_DESC_SHIFT));
                            m2s_r.arlen   <= AXI_LEN_4;  -- 4 beats
                            m2s_r.arsize  <= AXI_SIZE_16;
                            m2s_r.arburst <= AXI_BURST_INCR;
                            m2s_r.arvalid <= '1';
                            m2s_r.rready  <= '1';
                            desc_beat     <= (others => '0');
                            state         <= ST_DESC_AR;
                        end if;

                    when ST_DESC_AR =>
                        -- Wait for arready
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
                        desc_opaque  <= desc_data(95 downto 64);
                        nsegs_r      <= unsigned(desc_data(47 downto 32));
                        cur_seg      <= (others => '0');
                        csum_en_r    <= desc_data(0);
                        vlan_en_r    <= desc_data(2);
                        vlan_tci_r   <= desc_data(31 downto 16);
                        csum_start_r <= desc_data(55 downto 48);
                        csum_off_r   <= desc_data(63 downto 56);
                        err_flags_r  <= (others => '0');
                        cur_pkt_len  <= (others => '0');

                        -- Pre-cache all 4 segments
                        for i in 0 to 3 loop
                            seg_cache(i) <= get_sg_segment(desc_data, i);
                        end loop;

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
                            state         <= ST_CPL_AW;
                        else
                            -- Load segment 0 and issue AR
                            seg_addr     <= desc_data(159 downto 96);
                            seg_len      <= unsigned(desc_data(175 downto 160));
                            burst_len := compute_burst_len(
                                unsigned(desc_data(175 downto 160)));
                            m2s_r.araddr  <= desc_data(159 downto 96);
                            m2s_r.arlen   <= std_logic_vector(burst_len);
                            m2s_r.arsize  <= AXI_SIZE_16;
                            m2s_r.arburst <= AXI_BURST_INCR;
                            m2s_r.arvalid <= '1';
                            m2s_r.rready  <= '1';
                            pkt_bytes_rem <= unsigned(desc_data(175 downto 160));
                            pkt_rd_beat   <= (others => '0');
                            pkt_rd_len    <= burst_len;
                            pkt_beat_valid <= '0';
                            pkt_byte_idx  <= (others => '0');
                            state         <= ST_PKT_AR;
                        end if;

                    when ST_PKT_AR =>
                        if axi_s2m.arready = '1' then
                            m2s_r.arvalid <= '0';
                            state <= ST_PKT_RD;
                        end if;

                    when ST_PKT_RD =>
                        -- Deserialize 128-bit beats -> 8-bit byte stream
                        m2s_r.rready <= '1';

                        -- If we don't have a beat loaded, wait for one
                        if pkt_beat_valid = '0' then
                            if axi_s2m.rvalid = '1' then
                                pkt_beat_data  <= axi_s2m.rdata;
                                pkt_byte_idx   <= (others => '0');
                                pkt_beat_valid <= '1';
                                pkt_rd_beat    <= pkt_rd_beat + 1;
                                -- Deassert rready until we consume this beat
                                m2s_r.rready <= '0';
                            end if;
                        else
                            -- Serialize bytes from current beat
                            m2s_r.rready <= '0';  -- Don't accept new beat yet
                            case safe_to_nat(pkt_byte_idx) is
                                when 0  => tx_data_r <= pkt_beat_data(  7 downto   0);
                                when 1  => tx_data_r <= pkt_beat_data( 15 downto   8);
                                when 2  => tx_data_r <= pkt_beat_data( 23 downto  16);
                                when 3  => tx_data_r <= pkt_beat_data( 31 downto  24);
                                when 4  => tx_data_r <= pkt_beat_data( 39 downto  32);
                                when 5  => tx_data_r <= pkt_beat_data( 47 downto  40);
                                when 6  => tx_data_r <= pkt_beat_data( 55 downto  48);
                                when 7  => tx_data_r <= pkt_beat_data( 63 downto  56);
                                when 8  => tx_data_r <= pkt_beat_data( 71 downto  64);
                                when 9  => tx_data_r <= pkt_beat_data( 79 downto  72);
                                when 10 => tx_data_r <= pkt_beat_data( 87 downto  80);
                                when 11 => tx_data_r <= pkt_beat_data( 95 downto  88);
                                when 12 => tx_data_r <= pkt_beat_data(103 downto  96);
                                when 13 => tx_data_r <= pkt_beat_data(111 downto 104);
                                when 14 => tx_data_r <= pkt_beat_data(119 downto 112);
                                when 15 => tx_data_r <= pkt_beat_data(127 downto 120);
                                when others => null;
                            end case;
                            tx_valid_r <= '1';

                            if pkt_bytes_rem = 1 then
                                -- Last byte of entire segment
                                tx_last_r <= '1';
                                if cur_seg + 1 < nsegs_r then
                                    tx_last_r <= '0';  -- Not last if more segments
                                end if;
                            end if;

                            if tx_ready = '1' and tx_valid_r = '1' then
                                pkt_bytes_rem <= pkt_bytes_rem - 1;
                                cur_pkt_len   <= cur_pkt_len + 1;
                                -- Pre-assert tx_last when the next presented byte
                                -- will be the final byte of the last segment.
                                if pkt_bytes_rem = 2 and cur_seg + 1 >= nsegs_r then
                                    tx_last_r <= '1';
                                end if;
                                if pkt_bytes_rem = 1 then
                                    -- Segment done
                                    pkt_beat_valid <= '0';
                                    tx_valid_r     <= '0';
                                    if cur_seg + 1 < nsegs_r then
                                        -- More segments: load next from cache
                                        cur_seg  <= cur_seg + 1;
                                        next_seg := seg_cache(safe_to_nat(cur_seg + 1));
                                        seg_addr <= next_seg.addr;
                                        seg_len  <= unsigned(next_seg.len);
                                        burst_len := compute_burst_len(
                                            unsigned(next_seg.len));
                                        pkt_bytes_rem <= unsigned(next_seg.len);
                                        m2s_r.araddr  <= next_seg.addr;
                                        m2s_r.arlen   <= std_logic_vector(burst_len);
                                        m2s_r.arsize  <= AXI_SIZE_16;
                                        m2s_r.arburst <= AXI_BURST_INCR;
                                        m2s_r.arvalid <= '1';
                                        m2s_r.rready  <= '1';
                                        pkt_rd_beat   <= (others => '0');
                                        pkt_beat_valid <= '0';
                                        state         <= ST_PKT_AR;
                                    else
                                        -- All segments done, wait for tx_pipe_done
                                        state <= ST_WAIT_TX_DONE;
                                    end if;
                                elsif pkt_byte_idx = 15 then
                                    -- Beat consumed, need next beat
                                    pkt_beat_valid <= '0';
                                    tx_valid_r     <= '0';
                                    m2s_r.rready   <= '1';
                                else
                                    pkt_byte_idx <= pkt_byte_idx + 1;
                                    -- Pre-load next byte to avoid 1-cycle stale data
                                    case safe_to_nat(pkt_byte_idx) is
                                        when 0  => tx_data_r <= pkt_beat_data( 15 downto   8);
                                        when 1  => tx_data_r <= pkt_beat_data( 23 downto  16);
                                        when 2  => tx_data_r <= pkt_beat_data( 31 downto  24);
                                        when 3  => tx_data_r <= pkt_beat_data( 39 downto  32);
                                        when 4  => tx_data_r <= pkt_beat_data( 47 downto  40);
                                        when 5  => tx_data_r <= pkt_beat_data( 55 downto  48);
                                        when 6  => tx_data_r <= pkt_beat_data( 63 downto  56);
                                        when 7  => tx_data_r <= pkt_beat_data( 71 downto  64);
                                        when 8  => tx_data_r <= pkt_beat_data( 79 downto  72);
                                        when 9  => tx_data_r <= pkt_beat_data( 87 downto  80);
                                        when 10 => tx_data_r <= pkt_beat_data( 95 downto  88);
                                        when 11 => tx_data_r <= pkt_beat_data(103 downto  96);
                                        when 12 => tx_data_r <= pkt_beat_data(111 downto 104);
                                        when 13 => tx_data_r <= pkt_beat_data(119 downto 112);
                                        when 14 => tx_data_r <= pkt_beat_data(127 downto 120);
                                        when others => null;
                                    end case;
                                end if;
                            end if;
                        end if;

                    when ST_WAIT_TX_DONE =>
                        m2s_r <= AXI4_M2S_INIT;
                        if tx_pipe_done = '1' then
                            -- Write 32-byte completion: ring_base + ring_size*64 + head*32
                            m2s_r.awaddr  <= std_logic_vector(
                                unsigned(ring_base) +
                                (resize(unsigned(ring_size), 64) sll 6) +
                                (resize(head_r, 64) sll DMA_CPL_SHIFT));
                            m2s_r.awlen   <= AXI_LEN_2;  -- 2 beats
                            m2s_r.awsize  <= AXI_SIZE_16;
                            m2s_r.awburst <= AXI_BURST_INCR;
                            m2s_r.awvalid <= '1';
                            cpl_beat      <= (others => '0');
                            state <= ST_CPL_AW;
                        end if;

                    when ST_CPL_AW =>
                        if axi_s2m.awready = '1' then
                            m2s_r.awvalid <= '0';
                            -- Beat 0: [31:0] opaque, [47:32] pkt_len, [63:48] err_flags,
                            --         [79:64] qid, [95:80] csum_flags, [127:96] rss_hash
                            m2s_r.wdata  <=
                                x"00000000" &              -- [127:96] rss_hash (0 for TX)
                                x"0000" &                  -- [95:80] csum_flags (0 for TX)
                                x"0000" &                  -- [79:64] qid
                                err_flags_r &              -- [63:48] err_flags
                                std_logic_vector(cur_pkt_len) & -- [47:32] pkt_len
                                desc_opaque;               -- [31:0] opaque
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
                                                x"0000" &  -- mark (0 for TX)
                                                x"0000";   -- vlan_tci (0 for TX)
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
