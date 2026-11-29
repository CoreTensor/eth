-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_pkt_buf_rx.vhd
-- Standard: VHDL-2008
-- Ingress store-and-forward SRAM FIFO
-- Stores complete frames before releasing to downstream pipeline.
-- On error: discards the partially written frame.
-- On overflow: drops the incoming frame and increments drop_count.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.safe_numeric_pkg.all;

entity eth_pkt_buf_rx is
    generic (
        G_DEPTH_LOG2 : natural := 11  -- 2048 bytes (one max frame)
    );
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        -- Write side (from MAC RX)
        wr_data      : in  std_logic_vector(7 downto 0);
        wr_valid     : in  std_logic;
        wr_last      : in  std_logic;      -- end of frame
        wr_error     : in  std_logic;      -- frame has error (discard on commit)
        -- Read side (to RX pipeline)
        rd_data      : out std_logic_vector(7 downto 0);
        rd_valid     : out std_logic;
        rd_last      : out std_logic;
        rd_ready     : in  std_logic;
        -- DMA read side (second independent read port)
        dma_rd_data  : out std_logic_vector(7 downto 0);
        dma_rd_valid : out std_logic;
        dma_rd_last  : out std_logic;
        dma_rd_ready : in  std_logic;
        -- Status
        frame_count  : out std_logic_vector(7 downto 0);  -- frames ready to read
        overflow     : out std_logic;                       -- pulse: frame dropped
        drop_count   : out std_logic_vector(15 downto 0)
    );
end entity eth_pkt_buf_rx;

architecture rtl of eth_pkt_buf_rx is

    constant DEPTH : natural := 2 ** G_DEPTH_LOG2;

    -- Dual SRAM copies for BRAM inference (each is 1 write + 1 read port)
    type sram_t is array (0 to DEPTH - 1) of std_logic_vector(7 downto 0);
    signal sram_a : sram_t := (others => (others => '0'));  -- write + rd_port
    signal sram_b : sram_t := (others => (others => '0'));  -- write + dma_rd_port

    -- BRAM write interface (driven by p_write)
    signal bram_wr_en   : std_logic := '0';
    signal bram_wr_addr : unsigned(G_DEPTH_LOG2 - 1 downto 0) := (others => '0');
    signal bram_wr_data : std_logic_vector(7 downto 0) := (others => '0');

    -- BRAM read interface for rd_port (driven by p_read)
    signal rd_bram_addr : unsigned(G_DEPTH_LOG2 - 1 downto 0) := (others => '0');
    signal rd_bram_data : std_logic_vector(7 downto 0);

    -- BRAM read interface for dma_rd_port (driven by p_dma_read)
    signal dma_bram_addr : unsigned(G_DEPTH_LOG2 - 1 downto 0) := (others => '0');
    signal dma_bram_data : std_logic_vector(7 downto 0);

    ---------------------------------------------------------------------------
    -- Metadata FIFO: stores (start_ptr, length) for each committed frame
    ---------------------------------------------------------------------------
    constant META_DEPTH_LOG2 : natural := 5;
    constant META_DEPTH      : natural := 2 ** META_DEPTH_LOG2;

    type meta_entry_t is record
        start_ptr : unsigned(G_DEPTH_LOG2 - 1 downto 0);
        length    : unsigned(G_DEPTH_LOG2 downto 0);  -- up to DEPTH bytes
    end record meta_entry_t;

    type meta_array_t is array (0 to META_DEPTH - 1) of meta_entry_t;
    signal meta_fifo : meta_array_t := (others => (
        start_ptr => (others => '0'),
        length    => (others => '0')
    ));

    signal meta_wr_ptr : unsigned(META_DEPTH_LOG2 - 1 downto 0) := (others => '0');
    signal meta_rd_ptr : unsigned(META_DEPTH_LOG2 - 1 downto 0) := (others => '0');
    signal meta_count  : unsigned(7 downto 0) := (others => '0');

    -- Pulse signals for meta_count management
    signal frame_commit : std_logic := '0';
    signal frame_dequeue : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Write-side pointers
    ---------------------------------------------------------------------------
    signal wr_ptr       : unsigned(G_DEPTH_LOG2 - 1 downto 0) := (others => '0');
    signal frame_start  : unsigned(G_DEPTH_LOG2 - 1 downto 0) := (others => '0');
    signal wr_len       : unsigned(G_DEPTH_LOG2 downto 0) := (others => '0');
    signal committed_wr : unsigned(G_DEPTH_LOG2 - 1 downto 0) := (others => '0');
    signal dropping     : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Read-side pointers
    ---------------------------------------------------------------------------
    signal rd_ptr       : unsigned(G_DEPTH_LOG2 - 1 downto 0) := (others => '0');
    signal rd_remain    : unsigned(G_DEPTH_LOG2 downto 0) := (others => '0');
    signal rd_active    : std_logic := '0';
    signal rd_priming   : std_logic := '0';

    ---------------------------------------------------------------------------
    -- DMA read-side pointers (second independent read port)
    ---------------------------------------------------------------------------
    signal dma_meta_fifo : meta_array_t := (others => (
        start_ptr => (others => '0'),
        length    => (others => '0')
    ));
    signal dma_meta_wr_ptr : unsigned(META_DEPTH_LOG2 - 1 downto 0) := (others => '0');
    signal dma_meta_rd_ptr : unsigned(META_DEPTH_LOG2 - 1 downto 0) := (others => '0');
    signal dma_meta_count  : unsigned(7 downto 0) := (others => '0');
    signal dma_frame_enq   : std_logic := '0';
    signal dma_frame_deq   : std_logic := '0';

    signal dma_rd_ptr      : unsigned(G_DEPTH_LOG2 - 1 downto 0) := (others => '0');
    signal dma_rd_remain   : unsigned(G_DEPTH_LOG2 downto 0) := (others => '0');
    signal dma_rd_active   : std_logic := '0';
    signal dma_rd_priming  : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Read pipeline control signals
    ---------------------------------------------------------------------------
    signal rd_valid_raw     : std_logic := '0';
    signal rd_last_raw      : std_logic := '0';

    signal dma_rd_valid_raw : std_logic := '0';
    signal dma_rd_last_raw  : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Status
    ---------------------------------------------------------------------------
    signal overflow_i   : std_logic := '0';
    signal drop_cnt     : unsigned(15 downto 0) := (others => '0');

begin

    overflow    <= overflow_i;
    drop_count  <= std_logic_vector(drop_cnt);
    frame_count <= std_logic_vector(meta_count);

    ---------------------------------------------------------------------------
    -- BRAM process A: write + rd_port read (infers 1 DP16KD)
    ---------------------------------------------------------------------------
    p_bram_a : process(clk)
    begin
        if rising_edge(clk) then
            if bram_wr_en = '1' then
                sram_a(safe_to_nat(bram_wr_addr)) <= bram_wr_data;
            end if;
            rd_bram_data <= sram_a(safe_to_nat(rd_bram_addr));
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- BRAM process B: write + dma_rd_port read (infers 1 DP16KD)
    ---------------------------------------------------------------------------
    p_bram_b : process(clk)
    begin
        if rising_edge(clk) then
            if bram_wr_en = '1' then
                sram_b(safe_to_nat(bram_wr_addr)) <= bram_wr_data;
            end if;
            dma_bram_data <= sram_b(safe_to_nat(dma_bram_addr));
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- meta_count process: single driver, responds to commit and dequeue pulses
    ---------------------------------------------------------------------------
    p_meta_count : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                meta_count <= (others => '0');
            else
                if frame_commit = '1' and frame_dequeue = '1' then
                    -- Simultaneous commit and dequeue: net zero
                    null;
                elsif frame_commit = '1' then
                    meta_count <= meta_count + 1;
                elsif frame_dequeue = '1' then
                    meta_count <= meta_count - 1;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- DMA meta_count process
    ---------------------------------------------------------------------------
    p_dma_meta_count : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                dma_meta_count <= (others => '0');
            else
                if dma_frame_enq = '1' and dma_frame_deq = '1' then
                    null;
                elsif dma_frame_enq = '1' then
                    dma_meta_count <= dma_meta_count + 1;
                elsif dma_frame_deq = '1' then
                    dma_meta_count <= dma_meta_count - 1;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Write-side process
    ---------------------------------------------------------------------------
    p_write : process(clk)
        variable free_space : unsigned(G_DEPTH_LOG2 downto 0);
        variable used       : unsigned(G_DEPTH_LOG2 downto 0);
        variable min_rd     : unsigned(G_DEPTH_LOG2 - 1 downto 0);
    begin
        if rising_edge(clk) then
            overflow_i    <= '0';  -- default: one-cycle pulse
            frame_commit  <= '0';  -- default: one-cycle pulse
            dma_frame_enq <= '0';  -- default: one-cycle pulse
            bram_wr_en    <= '0';  -- default: no write

            if rst = '1' then
                wr_ptr          <= (others => '0');
                frame_start     <= (others => '0');
                committed_wr    <= (others => '0');
                wr_len          <= (others => '0');
                dropping        <= '0';
                meta_wr_ptr     <= (others => '0');
                dma_meta_wr_ptr <= (others => '0');
                drop_cnt        <= (others => '0');
            else
                if wr_valid = '1' then
                    if dropping = '1' then
                        -- In drop mode: discard incoming bytes
                        if wr_last = '1' then
                            dropping <= '0';
                        end if;
                    else
                        -- Free-space fix: use min(rd_ptr, dma_rd_ptr) as the
                        -- trailing pointer so neither reader is overwritten
                        if rd_ptr <= dma_rd_ptr then
                            min_rd := rd_ptr;
                        else
                            min_rd := dma_rd_ptr;
                        end if;

                        -- Calculate free space in the circular buffer
                        used := resize(wr_ptr, G_DEPTH_LOG2 + 1)
                              - resize(min_rd, G_DEPTH_LOG2 + 1);
                        free_space := to_unsigned(DEPTH, G_DEPTH_LOG2 + 1) - used;

                        if free_space < 2 then
                            -- No room: drop frame, revert pointer
                            wr_ptr     <= frame_start;
                            wr_len     <= (others => '0');
                            overflow_i <= '1';
                            drop_cnt   <= drop_cnt + 1;

                            if wr_last = '1' then
                                dropping <= '0';
                            else
                                dropping <= '1';
                            end if;
                        else
                            -- Write byte to SRAM (via BRAM interface)
                            bram_wr_en   <= '1';
                            bram_wr_addr <= wr_ptr;
                            bram_wr_data <= wr_data;
                            wr_ptr <= wr_ptr + 1;
                            wr_len <= wr_len + 1;

                            if wr_last = '1' then
                                if wr_error = '1' then
                                    -- Error: discard frame, revert
                                    wr_ptr <= frame_start;
                                    wr_len <= (others => '0');
                                else
                                    -- Commit frame
                                    meta_fifo(safe_to_nat(meta_wr_ptr)) <= (
                                        start_ptr => frame_start,
                                        length    => wr_len + 1
                                    );
                                    meta_wr_ptr  <= meta_wr_ptr + 1;
                                    frame_commit <= '1';
                                    -- Also enqueue into DMA metadata FIFO
                                    dma_meta_fifo(safe_to_nat(dma_meta_wr_ptr)) <= (
                                        start_ptr => frame_start,
                                        length    => wr_len + 1
                                    );
                                    dma_meta_wr_ptr <= dma_meta_wr_ptr + 1;
                                    dma_frame_enq   <= '1';
                                    committed_wr <= wr_ptr + 1;
                                    frame_start  <= wr_ptr + 1;
                                    wr_len       <= (others => '0');
                                end if;
                            end if;
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Read-side process: 2-phase PRIME/VALID pipeline for BRAM latency.
    -- PRIME: set rd_bram_addr, wait 1 cycle for BRAM data.
    -- VALID: rd_bram_data is correct (via concurrent output), assert valid.
    -- Output: rd_data <= rd_bram_data (concurrent, sees post-edge BRAM data).
    ---------------------------------------------------------------------------
    p_read : process(clk)
    begin
        if rising_edge(clk) then
            frame_dequeue <= '0';  -- default: one-cycle pulse

            if rst = '1' then
                rd_ptr       <= (others => '0');
                rd_remain    <= (others => '0');
                rd_active    <= '0';
                rd_priming   <= '0';
                rd_valid_raw <= '0';
                rd_last_raw  <= '0';
                meta_rd_ptr  <= (others => '0');
            else
                if rd_active = '0' then
                    -- Not currently outputting a frame
                    rd_valid_raw <= '0';
                    rd_last_raw  <= '0';
                    rd_priming   <= '0';

                    if meta_count > 0 or frame_commit = '1' then
                        -- Start reading next frame from metadata FIFO
                        rd_ptr      <= meta_fifo(safe_to_nat(meta_rd_ptr)).start_ptr;
                        rd_remain   <= meta_fifo(safe_to_nat(meta_rd_ptr)).length;
                        meta_rd_ptr <= meta_rd_ptr + 1;
                        frame_dequeue <= '1';
                        rd_active   <= '1';
                        -- Prime BRAM read for first byte
                        rd_bram_addr <= meta_fifo(safe_to_nat(meta_rd_ptr)).start_ptr;
                        rd_priming   <= '1';
                    end if;

                else
                    -- Currently outputting a frame
                    if rd_priming = '1' then
                        -- BRAM was addressed last cycle; data settles this edge.
                        -- Assert valid so consumer sees data next cycle.
                        rd_priming   <= '0';
                        rd_valid_raw <= '1';
                        if rd_remain = 1 then
                            rd_last_raw <= '1';
                        else
                            rd_last_raw <= '0';
                        end if;

                    elsif rd_valid_raw = '1' and rd_ready = '1' then
                        -- Consumer accepted current byte
                        rd_ptr    <= rd_ptr + 1;
                        rd_remain <= rd_remain - 1;

                        if rd_remain = 1 then
                            -- Last byte was accepted
                            rd_valid_raw <= '0';
                            rd_last_raw  <= '0';
                            rd_active    <= '0';
                        else
                            -- Prime BRAM for next byte
                            rd_bram_addr <= rd_ptr + 1;
                            rd_priming   <= '1';
                            rd_valid_raw <= '0';
                            rd_last_raw  <= '0';
                        end if;
                    end if;
                end if;

            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- DMA read-side process: same 2-phase PRIME/VALID pipeline as p_read.
    ---------------------------------------------------------------------------
    p_dma_read : process(clk)
    begin
        if rising_edge(clk) then
            dma_frame_deq <= '0';

            if rst = '1' then
                dma_rd_ptr       <= (others => '0');
                dma_rd_remain    <= (others => '0');
                dma_rd_active    <= '0';
                dma_rd_priming   <= '0';
                dma_rd_valid_raw <= '0';
                dma_rd_last_raw  <= '0';
                dma_meta_rd_ptr  <= (others => '0');
            else
                if dma_rd_active = '0' then
                    dma_rd_valid_raw <= '0';
                    dma_rd_last_raw  <= '0';
                    dma_rd_priming   <= '0';

                    if dma_meta_count > 0 or dma_frame_enq = '1' then
                        dma_rd_ptr      <= dma_meta_fifo(safe_to_nat(dma_meta_rd_ptr)).start_ptr;
                        dma_rd_remain   <= dma_meta_fifo(safe_to_nat(dma_meta_rd_ptr)).length;
                        dma_meta_rd_ptr <= dma_meta_rd_ptr + 1;
                        dma_frame_deq   <= '1';
                        dma_rd_active   <= '1';
                        -- Prime BRAM read for first byte
                        dma_bram_addr  <= dma_meta_fifo(safe_to_nat(dma_meta_rd_ptr)).start_ptr;
                        dma_rd_priming <= '1';
                    end if;

                else
                    if dma_rd_priming = '1' then
                        dma_rd_priming   <= '0';
                        dma_rd_valid_raw <= '1';
                        if dma_rd_remain = 1 then
                            dma_rd_last_raw <= '1';
                        else
                            dma_rd_last_raw <= '0';
                        end if;

                    elsif dma_rd_valid_raw = '1' and dma_rd_ready = '1' then
                        dma_rd_ptr    <= dma_rd_ptr + 1;
                        dma_rd_remain <= dma_rd_remain - 1;

                        if dma_rd_remain = 1 then
                            dma_rd_valid_raw <= '0';
                            dma_rd_last_raw  <= '0';
                            dma_rd_active    <= '0';
                        else
                            dma_bram_addr    <= dma_rd_ptr + 1;
                            dma_rd_priming   <= '1';
                            dma_rd_valid_raw <= '0';
                            dma_rd_last_raw  <= '0';
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Output assignments: data wired from BRAM, valid/last from FSM
    ---------------------------------------------------------------------------
    rd_data  <= rd_bram_data;
    rd_valid <= rd_valid_raw;
    rd_last  <= rd_last_raw;

    dma_rd_data  <= dma_bram_data;
    dma_rd_valid <= dma_rd_valid_raw;
    dma_rd_last  <= dma_rd_last_raw;

end architecture rtl;
