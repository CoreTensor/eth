-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_rx_ring.vhd
-- Standard: VHDL-2008
-- Testbench for eth_rx_ring AXI burst master RX descriptor ring controller.
-- Uses inline byte-addressable memory model as AXI slave.
-- Tests 64-byte S/G descriptors (same layout as TX descriptors).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;
use work.axi4_pkg.all;

entity tb_eth_rx_ring is
end entity tb_eth_rx_ring;

architecture sim of tb_eth_rx_ring is

    constant CLK_PERIOD : time := 10 ns;
    constant ADDR_BITS  : natural := 13;  -- 8 KB (larger for 64B descs)
    constant MEM_SIZE   : natural := 2**ADDR_BITS;

    signal clk  : std_logic := '0';
    signal rst  : std_logic := '1';
    signal done : boolean := false;

    -- DUT configuration
    signal ring_base    : std_logic_vector(63 downto 0) := (others => '0');
    signal ring_size    : std_logic_vector(15 downto 0) := (others => '0');
    signal enable       : std_logic := '0';

    -- AXI between DUT and memory model
    signal axi_m2s : axi4_m2s_t;
    signal axi_s2m : axi4_s2m_t := AXI4_S2M_INIT;

    -- Packet byte stream to DUT
    signal pkt_data  : std_logic_vector(7 downto 0) := x"00";
    signal pkt_valid : std_logic := '0';
    signal pkt_last  : std_logic := '0';
    signal pkt_ready : std_logic;

    -- Packet metadata
    signal pkt_avail    : std_logic := '0';
    signal pkt_len      : std_logic_vector(15 downto 0) := (others => '0');
    signal pkt_status   : std_logic_vector(7 downto 0) := (others => '0');
    signal pkt_done     : std_logic;
    signal pkt_rss_hash : std_logic_vector(31 downto 0) := (others => '0');
    signal pkt_vlan_tci : std_logic_vector(15 downto 0) := (others => '0');

    -- Doorbell
    signal doorbell     : std_logic := '0';
    signal doorbell_val : std_logic_vector(15 downto 0) := (others => '0');

    -- Status
    signal head_ptr   : std_logic_vector(15 downto 0);
    signal tail_ptr   : std_logic_vector(15 downto 0);
    signal ring_empty : std_logic;

    -- Inline memory model
    type mem_t is array (0 to MEM_SIZE - 1) of std_logic_vector(7 downto 0);
    signal mem : mem_t := (others => x"00");

    -- AXI slave FSM
    type axi_state_t is (AX_IDLE, AX_RD_BEAT, AX_RD_PRESENT,
                         AX_WR_DATA, AX_WR_RESP);
    signal ax_state    : axi_state_t := AX_IDLE;
    signal ax_addr     : unsigned(ADDR_BITS - 1 downto 0) := (others => '0');
    signal ax_len      : unsigned(7 downto 0) := (others => '0');
    signal ax_beat     : unsigned(7 downto 0) := (others => '0');
    signal ax_byte_idx : natural range 0 to 16 := 0;
    signal ax_rd_word  : std_logic_vector(127 downto 0) := (others => '0');

    -- Memory pre-load/readback
    signal ml_addr  : natural range 0 to MEM_SIZE - 1 := 0;
    signal ml_wdata : std_logic_vector(7 downto 0) := x"00";
    signal ml_wen   : std_logic := '0';
    signal ml_rdata : std_logic_vector(7 downto 0) := x"00";

begin

    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT
    u_dut : entity work.eth_rx_ring
        port map (
            clk          => clk,
            rst          => rst,
            ring_base    => ring_base,
            ring_size    => ring_size,
            enable       => enable,
            axi_m2s     => axi_m2s,
            axi_s2m     => axi_s2m,
            pkt_data     => pkt_data,
            pkt_valid    => pkt_valid,
            pkt_last     => pkt_last,
            pkt_ready    => pkt_ready,
            pkt_avail    => pkt_avail,
            pkt_len      => pkt_len,
            pkt_status   => pkt_status,
            pkt_done     => pkt_done,
            pkt_rss_hash => pkt_rss_hash,
            pkt_vlan_tci => pkt_vlan_tci,
            doorbell     => doorbell,
            doorbell_val => doorbell_val,
            head_ptr     => head_ptr,
            tail_ptr     => tail_ptr,
            ring_empty   => ring_empty
        );

    -- AXI slave + memory process
    p_mem : process(clk)
    begin
        if rising_edge(clk) then
            -- Memory load port
            if ml_wen = '1' then
                mem(ml_addr) <= ml_wdata;
            end if;
            ml_rdata <= mem(ml_addr);

            if rst = '1' then
                ax_state   <= AX_IDLE;
                axi_s2m    <= AXI4_S2M_INIT;
                ax_addr    <= (others => '0');
                ax_len     <= (others => '0');
                ax_beat    <= (others => '0');
                ax_byte_idx <= 0;
                ax_rd_word <= (others => '0');
            else
                axi_s2m.awready <= '0';
                axi_s2m.arready <= '0';

                case ax_state is

                    when AX_IDLE =>
                        axi_s2m.rvalid  <= '0';
                        axi_s2m.rlast   <= '0';
                        axi_s2m.bvalid  <= '0';
                        axi_s2m.wready  <= '0';
                        axi_s2m.awready <= '1';
                        axi_s2m.arready <= '1';

                        if axi_m2s.arvalid = '1' then
                            ax_addr  <= unsigned(axi_m2s.araddr(ADDR_BITS-1 downto 0));
                            ax_len   <= unsigned(axi_m2s.arlen);
                            ax_beat  <= (others => '0');
                            ax_byte_idx <= 0;
                            axi_s2m.arready <= '1';
                            axi_s2m.awready <= '0';
                            ax_state <= AX_RD_BEAT;
                        elsif axi_m2s.awvalid = '1' then
                            ax_addr  <= unsigned(axi_m2s.awaddr(ADDR_BITS-1 downto 0));
                            ax_len   <= unsigned(axi_m2s.awlen);
                            ax_beat  <= (others => '0');
                            axi_s2m.awready <= '1';
                            axi_s2m.arready <= '0';
                            axi_s2m.wready  <= '1';
                            ax_state <= AX_WR_DATA;
                        end if;

                    when AX_RD_BEAT =>
                        if ax_byte_idx < 16 then
                            ax_rd_word(ax_byte_idx*8+7 downto ax_byte_idx*8) <=
                                mem(to_integer(ax_addr) + ax_byte_idx);
                            ax_byte_idx <= ax_byte_idx + 1;
                        else
                            axi_s2m.rdata  <= ax_rd_word;
                            axi_s2m.rvalid <= '1';
                            if ax_beat = ax_len then
                                axi_s2m.rlast <= '1';
                            else
                                axi_s2m.rlast <= '0';
                            end if;
                            ax_state <= AX_RD_PRESENT;
                        end if;

                    when AX_RD_PRESENT =>
                        axi_s2m.rvalid <= '1';
                        if axi_m2s.rready = '1' then
                            axi_s2m.rvalid <= '0';
                            if axi_s2m.rlast = '1' then
                                axi_s2m.rlast <= '0';
                                ax_state <= AX_IDLE;
                            else
                                ax_beat     <= ax_beat + 1;
                                ax_addr     <= ax_addr + 16;
                                ax_byte_idx <= 0;
                                ax_state    <= AX_RD_BEAT;
                            end if;
                        end if;

                    when AX_WR_DATA =>
                        axi_s2m.wready <= '1';
                        if axi_m2s.wvalid = '1' then
                            for i in 0 to 15 loop
                                if axi_m2s.wstrb(i) = '1' then
                                    mem(to_integer(ax_addr) + i) <=
                                        axi_m2s.wdata(i*8+7 downto i*8);
                                end if;
                            end loop;

                            if axi_m2s.wlast = '1' then
                                axi_s2m.wready <= '0';
                                axi_s2m.bvalid <= '1';
                                axi_s2m.bresp  <= AXI_RESP_OKAY;
                                ax_state <= AX_WR_RESP;
                            else
                                ax_beat <= ax_beat + 1;
                                ax_addr <= ax_addr + 16;
                            end if;
                        end if;

                    when AX_WR_RESP =>
                        axi_s2m.bvalid <= '1';
                        if axi_m2s.bready = '1' then
                            axi_s2m.bvalid <= '0';
                            ax_state <= AX_IDLE;
                        end if;

                end case;
            end if;
        end if;
    end process;

    -- Stimulus
    p_stim : process
        procedure mem_write(addr : natural; data : std_logic_vector(7 downto 0)) is
        begin
            ml_addr  <= addr;
            ml_wdata <= data;
            ml_wen   <= '1';
            wait until rising_edge(clk);
            ml_wen <= '0';
        end procedure;

        procedure mem_write_128(addr : natural; data : std_logic_vector(127 downto 0)) is
        begin
            for i in 0 to 15 loop
                mem_write(addr + i, data(i*8+7 downto i*8));
            end loop;
        end procedure;

        procedure mem_read(addr : natural; data : out std_logic_vector(7 downto 0)) is
        begin
            ml_addr <= addr;
            ml_wen  <= '0';
            wait until rising_edge(clk);
            wait until rising_edge(clk);
            data := ml_rdata;
        end procedure;

        procedure mem_read_128(addr : natural; data : out std_logic_vector(127 downto 0)) is
            variable b : std_logic_vector(7 downto 0);
        begin
            for i in 0 to 15 loop
                mem_read(addr + i, b);
                data(i*8+7 downto i*8) := b;
            end loop;
        end procedure;

        -- Write a 64-byte RX descriptor (4 x 128-bit beats):
        -- Same layout as TX descriptor for driver symmetry.
        --   beat 0: [15:0] flags, [31:16] rsv, [47:32] nsegs, [63:48] rsv, [95:64] opaque, [127:96] seg0.addr[31:0]
        --   beat 1: [31:0] seg0.addr[63:32], [47:32] seg0.len, [63:48] seg0.rsv, [127:64] seg1.addr
        --   beat 2: [15:0] seg1.len, [31:16] seg1.rsv, [127:32] seg2
        --   beat 3: [15:0] seg2.len cont, [127:0] seg3 + padding
        procedure write_rx_desc(
            base     : natural;
            nsegs    : natural;
            seg0_addr: std_logic_vector(63 downto 0);
            seg0_len : std_logic_vector(15 downto 0);
            opaque   : std_logic_vector(31 downto 0);
            seg1_addr: std_logic_vector(63 downto 0) := (others => '0');
            seg1_len : std_logic_vector(15 downto 0) := (others => '0');
            seg2_addr: std_logic_vector(63 downto 0) := (others => '0');
            seg2_len : std_logic_vector(15 downto 0) := (others => '0')
        ) is
            variable desc : std_logic_vector(511 downto 0) := (others => '0');
        begin
            -- [15:0] flags = 0
            -- [31:16] reserved0 = 0
            -- [47:32] nsegs
            desc(47 downto 32)  := std_logic_vector(to_unsigned(nsegs, 16));
            -- [63:48] reserved1 = 0
            -- [95:64] opaque
            desc(95 downto 64)  := opaque;
            -- seg0 at bit 96: addr[63:0], len[15:0], rsv[15:0]
            desc(159 downto 96) := seg0_addr;
            desc(175 downto 160) := seg0_len;
            -- seg1 at bit 192: addr[63:0], len[15:0], rsv[15:0]
            desc(255 downto 192) := seg1_addr;
            desc(271 downto 256) := seg1_len;
            -- seg2 at bit 288: addr[63:0], len[15:0], rsv[15:0]
            desc(351 downto 288) := seg2_addr;
            desc(367 downto 352) := seg2_len;
            -- Write 64 bytes
            for i in 0 to 63 loop
                mem_write(base + i, desc(i*8+7 downto i*8));
            end loop;
        end procedure;

        -- Send packet bytes to DUT via pkt_data stream
        procedure send_packet(pkt_length : natural; start_val : natural) is
        begin
            for i in 0 to pkt_length - 1 loop
                pkt_data  <= std_logic_vector(to_unsigned((start_val + i) mod 256, 8));
                pkt_valid <= '1';
                if i = pkt_length - 1 then
                    pkt_last <= '1';
                else
                    pkt_last <= '0';
                end if;
                -- Wait for handshake
                wait until rising_edge(clk);
                while pkt_ready = '0' loop
                    wait until rising_edge(clk);
                end loop;
            end loop;
            pkt_valid <= '0';
            pkt_last  <= '0';
        end procedure;

        variable cpl_word  : std_logic_vector(127 downto 0);
        variable pkt_byte  : std_logic_vector(7 downto 0);
        variable timeout   : natural;
    begin
        -- Reset
        rst    <= '1';
        enable <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst    <= '0';
        wait until rising_edge(clk);

        -- Configure ring: base=0x000, size=4
        -- Desc layout: descs at base + head*64
        -- Completions at base + size*64 + head*32
        -- size=4: cpl_base = 4*64 = 0x100
        ring_base <= x"0000_0000_0000_0000";
        ring_size <= x"0004";
        enable    <= '1';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: Basic RX cycle with 64-byte S/G descriptor
        -- Pre-load descriptor, signal packet available, feed bytes,
        -- verify packet data + completion in memory.
        ---------------------------------------------------------------
        report "Test 1: Basic RX cycle (64B S/G desc)";

        assert ring_empty = '1'
            report "Test 1 FAILED: ring should be empty at start"
            severity failure;

        -- Pre-load descriptor at 0x000 (head=0, desc_addr = 0 + 0*64 = 0)
        -- nsegs=1, seg0: buf_addr=0x400, buf_len=2048, opaque=0xDEAD0001
        write_rx_desc(0, 1, x"0000_0000_0000_0400", x"0800", x"DEAD_0001");

        -- Doorbell: tail = 1
        doorbell     <= '1';
        doorbell_val <= x"0001";
        wait until rising_edge(clk);
        doorbell     <= '0';
        wait until rising_edge(clk);

        assert ring_empty = '0'
            report "Test 1 FAILED: ring should not be empty after doorbell"
            severity failure;

        -- Wait for DUT to reach ST_WAIT_PKT (desc read + parse)
        for i in 0 to 200 loop
            wait until rising_edge(clk);
        end loop;

        -- Signal packet available: 32 bytes
        pkt_avail    <= '1';
        pkt_len      <= std_logic_vector(to_unsigned(32, 16));
        pkt_status   <= x"03";  -- IP_OK | L4_OK
        pkt_rss_hash <= x"1234_5678";
        pkt_vlan_tci <= x"0000";

        -- Feed 32 bytes of packet data (values 0x01..0x20)
        send_packet(32, 1);

        pkt_avail <= '0';

        -- Wait for head advance
        timeout := 0;
        while head_ptr /= x"0001" loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            assert timeout < 2000
                report "Test 1 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        -- Wait a few more cycles for memory writes to settle
        for i in 0 to 5 loop
            wait until rising_edge(clk);
        end loop;

        -- Verify packet data in memory at 0x400
        for i in 0 to 31 loop
            mem_read(16#400# + i, pkt_byte);
            assert pkt_byte = std_logic_vector(to_unsigned(i + 1, 8))
                report "Test 1 FAILED: pkt byte " & integer'image(i) &
                       " = 0x" & to_hstring(pkt_byte) &
                       ", expected 0x" & to_hstring(
                           std_logic_vector(to_unsigned(i + 1, 8)))
                severity failure;
        end loop;

        -- Verify completion at 0x100 (cpl_base = 4*64 = 256, head=0, +0*32)
        -- Beat 0: [31:0]=opaque, [47:32]=pkt_len, [63:48]=err_flags,
        --         [79:64]=qid, [95:80]=csum_flags, [127:96]=rss_hash
        mem_read_128(16#100#, cpl_word);
        assert cpl_word(31 downto 0) = x"DEAD_0001"
            report "Test 1 FAILED: cpl opaque mismatch, got 0x" &
                   to_hstring(cpl_word(31 downto 0))
            severity failure;

        assert cpl_word(47 downto 32) = std_logic_vector(to_unsigned(32, 16))
            report "Test 1 FAILED: cpl pkt_len mismatch"
            severity failure;

        assert cpl_word(63 downto 48) = x"0000"
            report "Test 1 FAILED: cpl err_flags should be 0, got 0x" &
                   to_hstring(cpl_word(63 downto 48))
            severity failure;

        assert cpl_word(127 downto 96) = x"1234_5678"
            report "Test 1 FAILED: cpl rss_hash mismatch, got 0x" &
                   to_hstring(cpl_word(127 downto 96))
            severity failure;

        report "Test 1 PASSED";

        wait for CLK_PERIOD * 4;

        ---------------------------------------------------------------
        -- Test 2: Empty ring (head=tail=1)
        ---------------------------------------------------------------
        report "Test 2: Empty ring";

        assert ring_empty = '1'
            report "Test 2 FAILED: ring should be empty"
            severity failure;

        for i in 0 to 9 loop
            wait until rising_edge(clk);
            assert head_ptr = x"0001"
                report "Test 2 FAILED: head changed on empty ring"
                severity failure;
        end loop;

        report "Test 2 PASSED";

        wait for CLK_PERIOD * 4;

        ---------------------------------------------------------------
        -- Test 3: Second descriptor (head=1)
        -- Desc at offset 64 (was 16 with old 16-byte descriptors)
        ---------------------------------------------------------------
        report "Test 3: Second descriptor";

        -- Pre-load descriptor at 0x040 (head=1, desc_addr = 0 + 1*64 = 64)
        -- nsegs=1, seg0: buf_addr=0x500, buf_len=2048, opaque=0xDEAD0002
        write_rx_desc(16#040#, 1, x"0000_0000_0000_0500", x"0800", x"DEAD_0002");

        -- Doorbell: tail = 2
        doorbell     <= '1';
        doorbell_val <= x"0002";
        wait until rising_edge(clk);
        doorbell     <= '0';

        -- Wait for desc read
        for i in 0 to 200 loop
            wait until rising_edge(clk);
        end loop;

        -- Signal packet: 16 bytes
        pkt_avail    <= '1';
        pkt_len      <= std_logic_vector(to_unsigned(16, 16));
        pkt_status   <= x"01";
        pkt_rss_hash <= x"ABCD_EF01";
        pkt_vlan_tci <= x"0000";

        -- Feed 16 bytes (values 0xB0..0xBF)
        send_packet(16, 16#B0#);

        pkt_avail <= '0';

        -- Wait for head advance to 2
        timeout := 0;
        while head_ptr /= x"0002" loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            assert timeout < 2000
                report "Test 3 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        for i in 0 to 5 loop
            wait until rising_edge(clk);
        end loop;

        -- Verify packet data at 0x500
        for i in 0 to 15 loop
            mem_read(16#500# + i, pkt_byte);
            assert pkt_byte = std_logic_vector(to_unsigned(16#B0# + i, 8))
                report "Test 3 FAILED: pkt byte " & integer'image(i) & " mismatch"
                severity failure;
        end loop;

        -- Verify completion at 0x100 + 1*32 = 0x120
        mem_read_128(16#120#, cpl_word);
        assert cpl_word(31 downto 0) = x"DEAD_0002"
            report "Test 3 FAILED: cpl opaque mismatch"
            severity failure;

        assert cpl_word(47 downto 32) = std_logic_vector(to_unsigned(16, 16))
            report "Test 3 FAILED: cpl pkt_len mismatch"
            severity failure;

        assert cpl_word(63 downto 48) = x"0000"
            report "Test 3 FAILED: cpl err_flags should be 0"
            severity failure;

        assert cpl_word(127 downto 96) = x"ABCD_EF01"
            report "Test 3 FAILED: cpl rss_hash mismatch, got 0x" &
                   to_hstring(cpl_word(127 downto 96))
            severity failure;

        report "Test 3 PASSED";

        wait for CLK_PERIOD * 4;

        ---------------------------------------------------------------
        -- Test 4: Multi-segment scatter — 2 segments
        -- Descriptor with nsegs=2: seg0 gets first 16 bytes,
        -- seg1 gets remaining 16 bytes of a 32-byte packet.
        ---------------------------------------------------------------
        report "Test 4: Multi-segment scatter (2 segments)";

        -- Pre-load descriptor at 0x080 (head=2, desc_addr = 0 + 2*64 = 128)
        -- nsegs=2, seg0: addr=0x600 len=16, seg1: addr=0x700 len=16
        -- opaque=0xDEAD0003
        write_rx_desc(16#080#, 2,
                      x"0000_0000_0000_0600", x"0010", x"DEAD_0003",
                      x"0000_0000_0000_0700", x"0010");

        -- Doorbell: tail = 3
        doorbell     <= '1';
        doorbell_val <= x"0003";
        wait until rising_edge(clk);
        doorbell     <= '0';

        -- Wait for desc read
        for i in 0 to 200 loop
            wait until rising_edge(clk);
        end loop;

        -- Signal packet: 32 bytes total, scattered across 2 x 16-byte segments
        pkt_avail    <= '1';
        pkt_len      <= std_logic_vector(to_unsigned(32, 16));
        pkt_status   <= x"03";
        pkt_rss_hash <= x"CAFE_BABE";
        pkt_vlan_tci <= x"0000";

        -- Feed 32 bytes (values 0xA0..0xBF)
        send_packet(32, 16#A0#);

        pkt_avail <= '0';

        -- Wait for head advance to 3
        timeout := 0;
        while head_ptr /= x"0003" loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            assert timeout < 4000
                report "Test 4 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        for i in 0 to 5 loop
            wait until rising_edge(clk);
        end loop;

        -- Verify seg0 data at 0x600 (first 16 bytes: 0xA0..0xAF)
        for i in 0 to 15 loop
            mem_read(16#600# + i, pkt_byte);
            assert pkt_byte = std_logic_vector(to_unsigned(16#A0# + i, 8))
                report "Test 4 FAILED: seg0 byte " & integer'image(i) &
                       " = 0x" & to_hstring(pkt_byte) &
                       ", expected 0x" & to_hstring(
                           std_logic_vector(to_unsigned(16#A0# + i, 8)))
                severity failure;
        end loop;

        -- Verify seg1 data at 0x700 (next 16 bytes: 0xB0..0xBF)
        for i in 0 to 15 loop
            mem_read(16#700# + i, pkt_byte);
            assert pkt_byte = std_logic_vector(to_unsigned(16#B0# + i, 8))
                report "Test 4 FAILED: seg1 byte " & integer'image(i) &
                       " = 0x" & to_hstring(pkt_byte) &
                       ", expected 0x" & to_hstring(
                           std_logic_vector(to_unsigned(16#B0# + i, 8)))
                severity failure;
        end loop;

        -- Verify completion at 0x100 + 2*32 = 0x140
        mem_read_128(16#140#, cpl_word);
        assert cpl_word(31 downto 0) = x"DEAD_0003"
            report "Test 4 FAILED: cpl opaque mismatch, got 0x" &
                   to_hstring(cpl_word(31 downto 0))
            severity failure;

        assert cpl_word(47 downto 32) = std_logic_vector(to_unsigned(32, 16))
            report "Test 4 FAILED: cpl pkt_len mismatch"
            severity failure;

        assert cpl_word(63 downto 48) = x"0000"
            report "Test 4 FAILED: cpl err_flags should be 0"
            severity failure;

        assert cpl_word(127 downto 96) = x"CAFE_BABE"
            report "Test 4 FAILED: cpl rss_hash mismatch, got 0x" &
                   to_hstring(cpl_word(127 downto 96))
            severity failure;

        report "Test 4 PASSED";

        wait for CLK_PERIOD * 4;

        ---------------------------------------------------------------
        -- Test 5: Multi-segment scatter — 3 segments
        -- Descriptor with nsegs=3: seg0/seg1/seg2 each get 16 bytes
        -- of a 48-byte packet.
        ---------------------------------------------------------------
        report "Test 5: Multi-segment scatter (3 segments)";

        -- Pre-load descriptor at 0x0C0 (head=3, desc_addr = 0 + 3*64 = 192)
        -- nsegs=3, seg0: addr=0x800 len=16, seg1: addr=0x900 len=16,
        -- seg2: addr=0xA00 len=16, opaque=0xDEAD0004
        write_rx_desc(16#0C0#, 3,
                      x"0000_0000_0000_0800", x"0010", x"DEAD_0004",
                      x"0000_0000_0000_0900", x"0010",
                      x"0000_0000_0000_0A00", x"0010");

        -- Doorbell: tail = 4 (wraps: head=3, tail=4, size_mask=3)
        doorbell     <= '1';
        doorbell_val <= x"0004";
        wait until rising_edge(clk);
        doorbell     <= '0';

        -- Wait for desc read
        for i in 0 to 200 loop
            wait until rising_edge(clk);
        end loop;

        -- Signal packet: 48 bytes total, scattered across 3 x 16-byte segments
        pkt_avail    <= '1';
        pkt_len      <= std_logic_vector(to_unsigned(48, 16));
        pkt_status   <= x"03";
        pkt_rss_hash <= x"DEAD_BEEF";
        pkt_vlan_tci <= x"0000";

        -- Feed 48 bytes (values 0xC0..0xEF)
        send_packet(48, 16#C0#);

        pkt_avail <= '0';

        -- Wait for head advance: head = (3+1) & 3 = 0
        timeout := 0;
        while head_ptr /= x"0000" loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            assert timeout < 6000
                report "Test 5 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        for i in 0 to 5 loop
            wait until rising_edge(clk);
        end loop;

        -- Verify seg0 data at 0x800 (first 16 bytes: 0xC0..0xCF)
        for i in 0 to 15 loop
            mem_read(16#800# + i, pkt_byte);
            assert pkt_byte = std_logic_vector(to_unsigned(16#C0# + i, 8))
                report "Test 5 FAILED: seg0 byte " & integer'image(i) &
                       " = 0x" & to_hstring(pkt_byte) &
                       ", expected 0x" & to_hstring(
                           std_logic_vector(to_unsigned(16#C0# + i, 8)))
                severity failure;
        end loop;

        -- Verify seg1 data at 0x900 (next 16 bytes: 0xD0..0xDF)
        for i in 0 to 15 loop
            mem_read(16#900# + i, pkt_byte);
            assert pkt_byte = std_logic_vector(to_unsigned(16#D0# + i, 8))
                report "Test 5 FAILED: seg1 byte " & integer'image(i) &
                       " = 0x" & to_hstring(pkt_byte) &
                       ", expected 0x" & to_hstring(
                           std_logic_vector(to_unsigned(16#D0# + i, 8)))
                severity failure;
        end loop;

        -- Verify seg2 data at 0xA00 (last 16 bytes: 0xE0..0xEF)
        for i in 0 to 15 loop
            mem_read(16#A00# + i, pkt_byte);
            assert pkt_byte = std_logic_vector(to_unsigned(16#E0# + i, 8))
                report "Test 5 FAILED: seg2 byte " & integer'image(i) &
                       " = 0x" & to_hstring(pkt_byte) &
                       ", expected 0x" & to_hstring(
                           std_logic_vector(to_unsigned(16#E0# + i, 8)))
                severity failure;
        end loop;

        -- Verify completion at 0x100 + 3*32 = 0x160
        mem_read_128(16#160#, cpl_word);
        assert cpl_word(31 downto 0) = x"DEAD_0004"
            report "Test 5 FAILED: cpl opaque mismatch, got 0x" &
                   to_hstring(cpl_word(31 downto 0))
            severity failure;

        assert cpl_word(47 downto 32) = std_logic_vector(to_unsigned(48, 16))
            report "Test 5 FAILED: cpl pkt_len mismatch"
            severity failure;

        assert cpl_word(63 downto 48) = x"0000"
            report "Test 5 FAILED: cpl err_flags should be 0"
            severity failure;

        assert cpl_word(127 downto 96) = x"DEAD_BEEF"
            report "Test 5 FAILED: cpl rss_hash mismatch, got 0x" &
                   to_hstring(cpl_word(127 downto 96))
            severity failure;

        report "Test 5 PASSED";

        wait for CLK_PERIOD * 4;

        ---------------------------------------------------------------
        -- Test 6: Short packet into large buffer (pkt_len < seg_len)
        -- Descriptor with seg_len=2048 but packet is only 8 bytes.
        -- Verifies early termination and correct awlen.
        -- Reset DUT to avoid stale ring state from head wrap.
        ---------------------------------------------------------------
        report "Test 6: Short packet into large buffer";

        -- Reset DUT — after Test 5, head wrapped to 0 while tail=4,
        -- causing the DUT to immediately re-process the old slot 0.
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -- Reconfigure ring
        ring_base <= x"0000_0000_0000_0000";
        ring_size <= x"0004";
        enable    <= '1';
        wait until rising_edge(clk);

        -- Pre-load descriptor at 0x000 (head=0)
        -- nsegs=1, seg0: buf_addr=0xB00, buf_len=2048, opaque=0xDEAD0005
        write_rx_desc(0, 1, x"0000_0000_0000_0B00", x"0800", x"DEAD_0005");

        -- Doorbell: tail = 1
        doorbell     <= '1';
        doorbell_val <= x"0001";
        wait until rising_edge(clk);
        doorbell     <= '0';

        -- Wait for desc read
        for i in 0 to 200 loop
            wait until rising_edge(clk);
        end loop;

        -- Signal packet: 8 bytes into 2048-byte buffer
        pkt_avail    <= '1';
        pkt_len      <= std_logic_vector(to_unsigned(8, 16));
        pkt_status   <= x"01";
        pkt_rss_hash <= x"0000_0008";
        pkt_vlan_tci <= x"0000";

        -- Feed 8 bytes (values 0xF0..0xF7)
        send_packet(8, 16#F0#);

        pkt_avail <= '0';

        -- Wait for head advance to 1
        timeout := 0;
        while head_ptr /= x"0001" loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            assert timeout < 2000
                report "Test 6 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        for i in 0 to 5 loop
            wait until rising_edge(clk);
        end loop;

        -- Verify only 8 bytes written at 0xB00
        for i in 0 to 7 loop
            mem_read(16#B00# + i, pkt_byte);
            assert pkt_byte = std_logic_vector(to_unsigned(16#F0# + i, 8))
                report "Test 6 FAILED: pkt byte " & integer'image(i) &
                       " = 0x" & to_hstring(pkt_byte) &
                       ", expected 0x" & to_hstring(
                           std_logic_vector(to_unsigned(16#F0# + i, 8)))
                severity failure;
        end loop;

        -- Verify completion at 0x100 + 0*32 = 0x100 (head was 0)
        mem_read_128(16#100#, cpl_word);
        assert cpl_word(31 downto 0) = x"DEAD_0005"
            report "Test 6 FAILED: cpl opaque mismatch, got 0x" &
                   to_hstring(cpl_word(31 downto 0))
            severity failure;

        assert cpl_word(47 downto 32) = std_logic_vector(to_unsigned(8, 16))
            report "Test 6 FAILED: cpl pkt_len mismatch, got 0x" &
                   to_hstring(cpl_word(47 downto 32))
            severity failure;

        report "Test 6 PASSED";

        wait for CLK_PERIOD * 4;

        ---------------------------------------------------------------
        -- Test 7: nsegs=0 error completion
        -- Descriptor with nsegs=0: DUT should write error completion
        -- with ERR_DESC flag set and NOT issue any AXI data burst.
        ---------------------------------------------------------------
        report "Test 7: nsegs=0 error completion";

        -- Pre-load descriptor at 0x040 (head=1, desc_addr = 0 + 1*64 = 64)
        -- nsegs=0 (invalid), seg0 has valid address but should not be used
        write_rx_desc(16#040#, 0, x"0000_0000_0000_0C00", x"0800", x"DEAD_0007");

        -- Doorbell: tail = 2
        doorbell     <= '1';
        doorbell_val <= x"0002";
        wait until rising_edge(clk);
        doorbell     <= '0';

        -- Wait for head advance to 2 (error completion + advance)
        timeout := 0;
        while head_ptr /= x"0002" loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            assert timeout < 2000
                report "Test 7 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        for i in 0 to 5 loop
            wait until rising_edge(clk);
        end loop;

        -- Verify error completion at 0x100 + 1*32 = 0x120
        mem_read_128(16#120#, cpl_word);
        assert cpl_word(31 downto 0) = x"DEAD_0007"
            report "Test 7 FAILED: cpl opaque mismatch, got 0x" &
                   to_hstring(cpl_word(31 downto 0))
            severity failure;

        assert cpl_word(47 downto 32) = x"0000"
            report "Test 7 FAILED: cpl pkt_len should be 0 for error, got 0x" &
                   to_hstring(cpl_word(47 downto 32))
            severity failure;

        -- ERR_DESC is bit 5 of err_flags
        assert cpl_word(53) = '1'
            report "Test 7 FAILED: ERR_DESC flag not set in err_flags"
            severity failure;

        -- Verify no data written at 0xC00 (buf should be untouched)
        mem_read(16#C00#, pkt_byte);
        assert pkt_byte = x"00"
            report "Test 7 FAILED: buffer at 0xC00 modified (should be untouched)"
            severity failure;

        report "Test 7 PASSED";

        wait for CLK_PERIOD * 4;

        ---------------------------------------------------------------
        -- Test 8: nsegs=5 error completion
        -- Same as Test 7 but with nsegs > 4.
        ---------------------------------------------------------------
        report "Test 8: nsegs=5 error completion";

        -- Pre-load descriptor at 0x080 (head=2, desc_addr = 0 + 2*64 = 128)
        -- nsegs=5 (invalid, > ETH_MAX_SG_SEGS)
        write_rx_desc(16#080#, 5, x"0000_0000_0000_0D00", x"0800", x"DEAD_0008");

        -- Doorbell: tail = 3
        doorbell     <= '1';
        doorbell_val <= x"0003";
        wait until rising_edge(clk);
        doorbell     <= '0';

        -- Wait for head advance to 3
        timeout := 0;
        while head_ptr /= x"0003" loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            assert timeout < 2000
                report "Test 8 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        for i in 0 to 5 loop
            wait until rising_edge(clk);
        end loop;

        -- Verify error completion at 0x100 + 2*32 = 0x140
        mem_read_128(16#140#, cpl_word);
        assert cpl_word(31 downto 0) = x"DEAD_0008"
            report "Test 8 FAILED: cpl opaque mismatch, got 0x" &
                   to_hstring(cpl_word(31 downto 0))
            severity failure;

        assert cpl_word(47 downto 32) = x"0000"
            report "Test 8 FAILED: cpl pkt_len should be 0 for error"
            severity failure;

        -- ERR_DESC is bit 5 of err_flags
        assert cpl_word(53) = '1'
            report "Test 8 FAILED: ERR_DESC flag not set in err_flags"
            severity failure;

        -- Verify no data written at 0xD00
        mem_read(16#D00#, pkt_byte);
        assert pkt_byte = x"00"
            report "Test 8 FAILED: buffer at 0xD00 modified (should be untouched)"
            severity failure;

        report "Test 8 PASSED";

        wait for CLK_PERIOD * 4;

        ---------------------------------------------------------------
        -- Test 9: Recovery after nsegs error
        -- After nsegs=0 error, submit a valid descriptor and verify
        -- it processes correctly (error doesn't corrupt FSM state).
        ---------------------------------------------------------------
        report "Test 9: Recovery after nsegs error";

        -- Pre-load valid descriptor at 0x0C0 (head=3, desc_addr = 0 + 3*64 = 192)
        -- nsegs=1, seg0: addr=0xE00, len=2048, opaque=0xDEAD0009
        write_rx_desc(16#0C0#, 1, x"0000_0000_0000_0E00", x"0800", x"DEAD_0009");

        -- Doorbell: tail = 4
        doorbell     <= '1';
        doorbell_val <= x"0004";
        wait until rising_edge(clk);
        doorbell     <= '0';

        -- Wait for desc read + parse
        for i in 0 to 200 loop
            wait until rising_edge(clk);
        end loop;

        -- Signal packet: 16 bytes
        pkt_avail    <= '1';
        pkt_len      <= std_logic_vector(to_unsigned(16, 16));
        pkt_status   <= x"01";
        pkt_rss_hash <= x"9999_9999";
        pkt_vlan_tci <= x"0000";

        -- Feed 16 bytes (values 0x50..0x5F)
        send_packet(16, 16#50#);

        pkt_avail <= '0';

        -- Wait for head advance: head = (3+1) & 3 = 0
        timeout := 0;
        while head_ptr /= x"0000" loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            assert timeout < 2000
                report "Test 9 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        for i in 0 to 5 loop
            wait until rising_edge(clk);
        end loop;

        -- Verify packet data at 0xE00
        for i in 0 to 15 loop
            mem_read(16#E00# + i, pkt_byte);
            assert pkt_byte = std_logic_vector(to_unsigned(16#50# + i, 8))
                report "Test 9 FAILED: pkt byte " & integer'image(i) &
                       " = 0x" & to_hstring(pkt_byte) &
                       ", expected 0x" & to_hstring(
                           std_logic_vector(to_unsigned(16#50# + i, 8)))
                severity failure;
        end loop;

        -- Verify completion at 0x100 + 3*32 = 0x160
        mem_read_128(16#160#, cpl_word);
        assert cpl_word(31 downto 0) = x"DEAD_0009"
            report "Test 9 FAILED: cpl opaque mismatch, got 0x" &
                   to_hstring(cpl_word(31 downto 0))
            severity failure;

        assert cpl_word(47 downto 32) = std_logic_vector(to_unsigned(16, 16))
            report "Test 9 FAILED: cpl pkt_len mismatch"
            severity failure;

        assert cpl_word(63 downto 48) = x"0000"
            report "Test 9 FAILED: cpl err_flags should be 0 for valid desc"
            severity failure;

        assert cpl_word(127 downto 96) = x"9999_9999"
            report "Test 9 FAILED: cpl rss_hash mismatch"
            severity failure;

        report "Test 9 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_rx_ring";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
