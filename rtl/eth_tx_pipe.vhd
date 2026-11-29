-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_tx_pipe.vhd
-- Standard: VHDL-2008
-- TX pipeline sequencer: store-and-forward with optional VLAN insertion
-- and checksum offload. Connects TX DMA -> checksum offload -> MAC TX.
--
-- BRAM inference: pkt_buf (2048 x 8) resides in a dedicated process
-- (p_bram) with unconditional sync read for ECP5 DP16KD inference.
-- Read latency from FSM perspective: 2 clock edges (set bram_rd_addr
-- at edge N, bram_rd_data valid at edge N+2).  ST_CSUM_PRIME and
-- ST_XMIT_PRIME absorb the pipeline delay.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.safe_numeric_pkg.all;

entity eth_tx_pipe is
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        -- Input (from TX DMA - packet data)
        din_data     : in  std_logic_vector(7 downto 0);
        din_valid    : in  std_logic;
        din_last     : in  std_logic;
        din_ready    : out std_logic;
        -- TX offload control
        tx_offload   : in  tx_offload_t;
        -- Output (to MAC TX)
        dout_data    : out std_logic_vector(7 downto 0);
        dout_valid   : out std_logic;
        dout_last    : out std_logic;
        dout_ready   : in  std_logic;
        -- Status
        tx_done      : out std_logic;
        tx_pkt_len   : out std_logic_vector(15 downto 0)
    );
end entity eth_tx_pipe;

architecture rtl of eth_tx_pipe is

    type state_t is (ST_IDLE, ST_RECV,
                     ST_CSUM_INIT, ST_CSUM_PRIME, ST_CSUM_ITER,
                     ST_CSUM_FOLD1, ST_CSUM_FOLD2,
                     ST_XMIT_PRIME, ST_XMIT, ST_DONE);
    signal state : state_t := ST_IDLE;

    -- Packet buffer (store-and-forward) — BRAM-inferred via p_bram
    type pkt_buf_t is array (0 to ETH_MAX_PKT - 1) of std_logic_vector(7 downto 0);
    signal pkt_buf   : pkt_buf_t := (others => (others => '0'));
    signal pkt_len   : unsigned(11 downto 0) := (others => '0');

    -- BRAM read/write interface (set by p_fsm, used by p_bram)
    signal bram_rd_addr : unsigned(10 downto 0) := (others => '0');
    signal bram_rd_data : std_logic_vector(7 downto 0) := (others => '0');
    signal bram_wr_en   : std_logic := '0';
    signal bram_wr_addr : unsigned(10 downto 0) := (others => '0');
    signal bram_wr_data : std_logic_vector(7 downto 0) := (others => '0');

    -- Latched control inputs
    signal csum_en_r   : std_logic := '0';
    signal csum_start_r: unsigned(7 downto 0) := (others => '0');
    signal csum_off_r  : unsigned(7 downto 0) := (others => '0');
    signal vlan_en_r   : std_logic := '0';
    signal vlan_tci_r  : std_logic_vector(15 downto 0) := (others => '0');

    -- Checksum accumulator (32-bit to capture carries)
    signal csum_accum  : unsigned(31 downto 0) := (others => '0');
    signal csum_pos    : unsigned(11 downto 0) := (others => '0');
    signal csum_hi     : unsigned(7 downto 0) := (others => '0');
    signal csum_hi_v   : std_logic := '0';
    signal csum_final  : std_logic_vector(15 downto 0) := (others => '0');

    -- Transmit output position
    signal xmit_pos    : unsigned(11 downto 0) := (others => '0');

    -- Output length after VLAN insertion
    signal out_len     : unsigned(11 downto 0) := (others => '0');

    -- Pre-computed mux select (registered one cycle ahead).
    -- Determines which source drives the output byte.
    type mux_sel_t is (MUX_BUF_DIRECT, MUX_BUF_SHIFTED,
                       MUX_VLAN_TPID_HI, MUX_VLAN_TPID_LO,
                       MUX_VLAN_TCI_HI, MUX_VLAN_TCI_LO,
                       MUX_CSUM_HI, MUX_CSUM_LO);
    signal mux_sel_r   : mux_sel_t := MUX_BUF_DIRECT;

begin

    -- BRAM process: separate from FSM for ECP5 DP16KD inference.
    -- Unconditional sync read + conditional sync write each clock edge.
    p_bram : process(clk)
    begin
        if rising_edge(clk) then
            if bram_wr_en = '1' then
                pkt_buf(safe_to_nat(bram_wr_addr)) <= bram_wr_data;
            end if;
            bram_rd_data <= pkt_buf(safe_to_nat(bram_rd_addr));
        end if;
    end process;

    p_fsm : process(clk)
        variable word16   : unsigned(15 downto 0);
        variable folded   : unsigned(31 downto 0);
        variable cur_byte : unsigned(7 downto 0);
        variable skip_b   : boolean;
        variable coff16   : unsigned(11 downto 0);
        variable out_byte : std_logic_vector(7 downto 0);

        -- Pre-compute mux select and BRAM read address for a given
        -- output position.  Also sets bram_rd_addr to prime the
        -- 2-cycle read pipeline.  Called before ST_XMIT_PRIME.
        procedure precompute_mux(pos : unsigned(11 downto 0)) is
            variable coff_out : unsigned(11 downto 0);
        begin
            -- Default: direct buffer read at position
            mux_sel_r    <= MUX_BUF_DIRECT;
            bram_rd_addr <= resize(pos, 11);

            -- VLAN insertion overrides
            if vlan_en_r = '1' then
                if pos < ETH_ETYPE_OFFSET then
                    null;  -- defaults correct
                elsif pos = ETH_ETYPE_OFFSET then
                    mux_sel_r <= MUX_VLAN_TPID_HI;
                elsif pos = ETH_ETYPE_OFFSET + 1 then
                    mux_sel_r <= MUX_VLAN_TPID_LO;
                elsif pos = ETH_VLAN_TCI_OFFSET then
                    mux_sel_r <= MUX_VLAN_TCI_HI;
                elsif pos = ETH_VLAN_TCI_OFFSET + 1 then
                    mux_sel_r <= MUX_VLAN_TCI_LO;
                else
                    mux_sel_r    <= MUX_BUF_SHIFTED;
                    bram_rd_addr <= resize(pos - ETH_VLAN_TAG_BYTES, 11);
                end if;
            end if;

            -- Checksum insert overrides (takes priority)
            if csum_en_r = '1' then
                coff_out := resize(csum_off_r, 12);
                if vlan_en_r = '1' and csum_off_r >= ETH_ETYPE_OFFSET then
                    coff_out := resize(csum_off_r, 12) + ETH_VLAN_TAG_BYTES;
                end if;
                if pos = coff_out then
                    mux_sel_r <= MUX_CSUM_HI;
                elsif pos = coff_out + 1 then
                    mux_sel_r <= MUX_CSUM_LO;
                end if;
            end if;
        end procedure;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state       <= ST_IDLE;
                pkt_len     <= (others => '0');
                csum_en_r   <= '0';
                csum_start_r<= (others => '0');
                csum_off_r  <= (others => '0');
                vlan_en_r   <= '0';
                vlan_tci_r  <= (others => '0');
                csum_accum  <= (others => '0');
                csum_pos    <= (others => '0');
                csum_hi     <= (others => '0');
                csum_hi_v   <= '0';
                csum_final  <= (others => '0');
                xmit_pos    <= (others => '0');
                out_len     <= (others => '0');
                mux_sel_r   <= MUX_BUF_DIRECT;
                bram_rd_addr<= (others => '0');
                bram_wr_en  <= '0';
                bram_wr_addr<= (others => '0');
                bram_wr_data<= (others => '0');
                din_ready   <= '0';
                dout_data   <= (others => '0');
                dout_valid  <= '0';
                dout_last   <= '0';
                tx_done     <= '0';
                tx_pkt_len  <= (others => '0');
            else
                -- Defaults
                tx_done    <= '0';
                dout_valid <= '0';
                dout_last  <= '0';
                bram_wr_en <= '0';

                case state is

                    -----------------------------------------------------------
                    -- ST_IDLE: wait for first input byte, latch controls
                    -----------------------------------------------------------
                    when ST_IDLE =>
                        din_ready <= '1';
                        if din_valid = '1' then
                            csum_en_r    <= tx_offload.csum_en;
                            csum_start_r <= unsigned(tx_offload.csum_start);
                            csum_off_r   <= unsigned(tx_offload.csum_off);
                            vlan_en_r    <= tx_offload.vlan_en;
                            vlan_tci_r   <= tx_offload.vlan_tci;
                            -- Store first byte via BRAM write port
                            bram_wr_en   <= '1';
                            bram_wr_addr <= (others => '0');
                            bram_wr_data <= din_data;
                            pkt_len      <= to_unsigned(1, 12);
                            if din_last = '1' then
                                din_ready <= '0';
                                state     <= ST_CSUM_INIT;
                            else
                                state <= ST_RECV;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- ST_RECV: accept remaining input bytes into buffer
                    -----------------------------------------------------------
                    when ST_RECV =>
                        din_ready <= '1';
                        if din_valid = '1' then
                            bram_wr_en   <= '1';
                            bram_wr_addr <= resize(pkt_len, 11);
                            bram_wr_data <= din_data;
                            pkt_len <= pkt_len + 1;
                            if din_last = '1' then
                                din_ready <= '0';
                                state     <= ST_CSUM_INIT;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- ST_CSUM_INIT: set up checksum iteration or skip
                    -----------------------------------------------------------
                    when ST_CSUM_INIT =>
                        din_ready <= '0';
                        if csum_en_r = '1' then
                            csum_accum <= (others => '0');
                            csum_pos   <= resize(csum_start_r, 12);
                            csum_hi    <= (others => '0');
                            csum_hi_v  <= '0';
                            if resize(csum_start_r, 12) >= pkt_len then
                                -- Nothing to checksum
                                state <= ST_CSUM_FOLD1;
                            else
                                -- Prime BRAM read for first checksum byte
                                bram_rd_addr <= resize(csum_start_r, 11);
                                state <= ST_CSUM_PRIME;
                            end if;
                        else
                            -- No checksum; go to transmit
                            csum_final <= (others => '0');
                            if vlan_en_r = '1' then
                                out_len <= pkt_len + ETH_VLAN_TAG_BYTES;
                            else
                                out_len <= pkt_len;
                            end if;
                            xmit_pos <= (others => '0');
                            precompute_mux(to_unsigned(0, 12));
                            state <= ST_XMIT_PRIME;
                        end if;

                    -----------------------------------------------------------
                    -- ST_CSUM_PRIME: absorb 1 BRAM pipeline cycle.
                    -- BRAM was primed in CSUM_INIT; issue prefetch for the
                    -- next byte so CSUM_ITER runs at 1 byte/cycle.
                    -----------------------------------------------------------
                    when ST_CSUM_PRIME =>
                        if csum_pos + 1 < pkt_len then
                            bram_rd_addr <= resize(csum_pos + 1, 11);
                        end if;
                        state <= ST_CSUM_ITER;

                    -----------------------------------------------------------
                    -- ST_CSUM_ITER: process one buffer byte per cycle.
                    -- bram_rd_data has byte at csum_pos (address was set
                    -- 2 edges ago by CSUM_INIT/CSUM_PRIME or prior ITER).
                    -----------------------------------------------------------
                    when ST_CSUM_ITER =>
                        coff16 := resize(csum_off_r, 12);

                        -- Skip bytes in the checksum insert field
                        skip_b := (csum_pos = coff16) or (csum_pos = coff16 + 1);

                        if skip_b then
                            cur_byte := (others => '0');
                        else
                            cur_byte := unsigned(bram_rd_data);
                        end if;

                        -- Assemble 16-bit words (network byte order)
                        if csum_hi_v = '0' then
                            csum_hi   <= cur_byte;
                            csum_hi_v <= '1';
                        else
                            word16     := csum_hi & cur_byte;
                            csum_accum <= csum_accum + resize(word16, 32);
                            csum_hi_v  <= '0';
                        end if;

                        -- Advance or finish
                        if csum_pos + 1 >= pkt_len then
                            state <= ST_CSUM_FOLD1;
                        else
                            csum_pos <= csum_pos + 1;
                            -- Prefetch byte 2 positions ahead
                            if csum_pos + 2 < pkt_len then
                                bram_rd_addr <= resize(csum_pos + 2, 11);
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- ST_CSUM_FOLD1: handle trailing byte and first fold
                    -----------------------------------------------------------
                    when ST_CSUM_FOLD1 =>
                        if csum_hi_v = '1' then
                            word16     := csum_hi & to_unsigned(0, 8);
                            csum_accum <= csum_accum + resize(word16, 32);
                            csum_hi_v  <= '0';
                            state      <= ST_CSUM_FOLD1;
                        else
                            folded     := resize(csum_accum(15 downto 0), 32) +
                                          resize(csum_accum(31 downto 16), 32);
                            csum_accum <= folded;
                            state      <= ST_CSUM_FOLD2;
                        end if;

                    -----------------------------------------------------------
                    -- ST_CSUM_FOLD2: second fold and complement
                    -----------------------------------------------------------
                    when ST_CSUM_FOLD2 =>
                        folded := resize(csum_accum(15 downto 0), 32) +
                                  resize(csum_accum(31 downto 16), 32);
                        csum_final <= not std_logic_vector(folded(15 downto 0));

                        -- Set up for transmit
                        if vlan_en_r = '1' then
                            out_len <= pkt_len + ETH_VLAN_TAG_BYTES;
                        else
                            out_len <= pkt_len;
                        end if;
                        xmit_pos <= (others => '0');
                        precompute_mux(to_unsigned(0, 12));
                        state <= ST_XMIT_PRIME;

                    -----------------------------------------------------------
                    -- ST_XMIT_PRIME / PRIME2: absorb BRAM read pipeline
                    -- Address was set by precompute_mux in the previous
                    -- state; data will be in bram_rd_data when we enter
                    -- ST_XMIT next cycle.
                    -----------------------------------------------------------
                    when ST_XMIT_PRIME =>
                        din_ready <= '0';
                        state <= ST_XMIT;

                    -----------------------------------------------------------
                    -- ST_XMIT: output one buffered byte.
                    -- Uses pre-computed mux_sel_r and bram_rd_data.
                    -- After byte accepted, primes next read and returns
                    -- to ST_XMIT_PRIME for pipeline absorption.
                    -----------------------------------------------------------
                    when ST_XMIT =>
                        din_ready <= '0';

                        -- Mux: select output byte source
                        case mux_sel_r is
                            when MUX_BUF_DIRECT | MUX_BUF_SHIFTED =>
                                out_byte := bram_rd_data;
                            when MUX_VLAN_TPID_HI =>
                                out_byte := ETYPE_VLAN(15 downto 8);
                            when MUX_VLAN_TPID_LO =>
                                out_byte := ETYPE_VLAN(7 downto 0);
                            when MUX_VLAN_TCI_HI =>
                                out_byte := vlan_tci_r(15 downto 8);
                            when MUX_VLAN_TCI_LO =>
                                out_byte := vlan_tci_r(7 downto 0);
                            when MUX_CSUM_HI =>
                                out_byte := csum_final(15 downto 8);
                            when MUX_CSUM_LO =>
                                out_byte := csum_final(7 downto 0);
                        end case;

                        -- Drive output with backpressure
                        dout_data  <= out_byte;
                        dout_valid <= '1';
                        if xmit_pos = out_len - 1 then
                            dout_last <= '1';
                        else
                            dout_last <= '0';
                        end if;

                        -- Handshake guard: only advance when MAC has
                        -- seen valid='1' (pre-edge dout_valid='1').
                        -- Kill stale valid to prevent double-consumption.
                        if dout_ready = '1' and dout_valid = '1' then
                            dout_valid <= '0';
                            if xmit_pos = out_len - 1 then
                                state <= ST_DONE;
                            else
                                xmit_pos <= xmit_pos + 1;
                                precompute_mux(xmit_pos + 1);
                                state <= ST_XMIT_PRIME;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- ST_DONE: pulse tx_done, return to idle
                    -----------------------------------------------------------
                    when ST_DONE =>
                        din_ready  <= '0';
                        tx_done    <= '1';
                        tx_pkt_len <= std_logic_vector(resize(pkt_len, 16));
                        state      <= ST_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
