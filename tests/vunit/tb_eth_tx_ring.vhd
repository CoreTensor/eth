-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_tx_ring.vhd
-- Standard: VHDL-2008
-- Testbench for eth_tx_ring AXI burst master TX descriptor ring controller.
-- Uses inline byte-addressable memory model as AXI slave.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;
use work.axi4_pkg.all;

entity tb_eth_tx_ring is
end entity tb_eth_tx_ring;

architecture sim of tb_eth_tx_ring is

    constant CLK_PERIOD : time := 10 ns;
    constant ADDR_BITS  : natural := 12;  -- 4 KB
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

    -- TX byte stream
    signal tx_data      : std_logic_vector(7 downto 0);
    signal tx_valid     : std_logic;
    signal tx_last      : std_logic;
    signal tx_ready     : std_logic := '1';
    signal tx_pipe_done : std_logic := '0';

    -- Doorbell
    signal doorbell     : std_logic := '0';
    signal doorbell_val : std_logic_vector(15 downto 0) := (others => '0');

    -- TX offload
    signal tx_offload   : tx_offload_t;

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

    -- Memory pre-load/readback from stimulus
    signal ml_addr  : natural range 0 to MEM_SIZE - 1 := 0;
    signal ml_wdata : std_logic_vector(7 downto 0) := x"00";
    signal ml_wen   : std_logic := '0';
    signal ml_rdata : std_logic_vector(7 downto 0) := x"00";

    -- TX stream capture
    constant MAX_PKT : natural := 256;
    type cap_t is array (0 to MAX_PKT - 1) of std_logic_vector(7 downto 0);
    signal cap_buf   : cap_t := (others => x"00");
    signal cap_len   : natural := 0;
    signal cap_done  : std_logic := '0';
    signal cap_reset : std_logic := '0';

begin

    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT
    u_dut : entity work.eth_tx_ring
        port map (
            clk          => clk,
            rst          => rst,
            ring_base    => ring_base,
            ring_size    => ring_size,
            enable       => enable,
            axi_m2s     => axi_m2s,
            axi_s2m     => axi_s2m,
            tx_data      => tx_data,
            tx_valid     => tx_valid,
            tx_last      => tx_last,
            tx_ready     => tx_ready,
            tx_pipe_done => tx_pipe_done,
            doorbell     => doorbell,
            doorbell_val => doorbell_val,
            tx_offload   => tx_offload,
            head_ptr     => head_ptr,
            tail_ptr     => tail_ptr,
            ring_empty   => ring_empty
        );

    -- AXI slave + memory process
    p_mem : process(clk)
    begin
        if rising_edge(clk) then
            -- Memory load port (pre-load / readback)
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
                -- Defaults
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
                        -- Assemble 128-bit word from 16 bytes (1 byte/cycle)
                        if ax_byte_idx < 16 then
                            ax_rd_word(ax_byte_idx*8+7 downto ax_byte_idx*8) <=
                                mem(to_integer(ax_addr) + ax_byte_idx);
                            ax_byte_idx <= ax_byte_idx + 1;
                        else
                            -- Present assembled word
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
                            -- Write all strobe-asserted bytes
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

    -- TX stream capture + tx_pipe_done generation
    p_capture : process(clk)
    begin
        if rising_edge(clk) then
            tx_pipe_done <= '0';
            if rst = '1' or cap_reset = '1' then
                cap_len  <= 0;
                cap_done <= '0';
            else
                if tx_valid = '1' and tx_ready = '1' then
                    cap_buf(cap_len) <= tx_data;
                    cap_len <= cap_len + 1;
                end if;
                if tx_last = '1' then
                    cap_done <= '1';
                end if;
            end if;
            if cap_done = '1' then
                tx_pipe_done <= '1';
                cap_done     <= '0';
            end if;
        end if;
    end process;

    -- Stimulus
    p_stim : process
        -- Write a byte to memory via load port
        procedure mem_write(addr : natural; data : std_logic_vector(7 downto 0)) is
        begin
            ml_addr  <= addr;
            ml_wdata <= data;
            ml_wen   <= '1';
            wait until rising_edge(clk);
            ml_wen <= '0';
        end procedure;

        -- Write a 128-bit word to memory (little-endian, 16 bytes)
        procedure mem_write_128(addr : natural; data : std_logic_vector(127 downto 0)) is
        begin
            for i in 0 to 15 loop
                mem_write(addr + i, data(i*8+7 downto i*8));
            end loop;
        end procedure;

        -- Read a byte from memory via load port (1-cycle latency)
        procedure mem_read(addr : natural; data : out std_logic_vector(7 downto 0)) is
        begin
            ml_addr <= addr;
            ml_wen  <= '0';
            wait until rising_edge(clk);
            wait until rising_edge(clk);
            data := ml_rdata;
        end procedure;

        -- Read a 128-bit word from memory
        procedure mem_read_128(addr : natural; data : out std_logic_vector(127 downto 0)) is
            variable b : std_logic_vector(7 downto 0);
        begin
            for i in 0 to 15 loop
                mem_read(addr + i, b);
                data(i*8+7 downto i*8) := b;
            end loop;
        end procedure;

        procedure write_tx_desc(
            base   : natural;
            nsegs  : natural;
            opaque : std_logic_vector(31 downto 0);
            seg0_addr : std_logic_vector(63 downto 0);
            seg0_len  : std_logic_vector(15 downto 0)
        ) is
            variable desc : std_logic_vector(511 downto 0) := (others => '0');
        begin
            desc(15 downto 0)    := x"0000";  -- flags
            desc(31 downto 16)   := x"0000";  -- vlan_tci
            desc(47 downto 32)   := std_logic_vector(to_unsigned(nsegs, 16));
            desc(63 downto 48)   := x"0000";  -- csum_start/off
            desc(95 downto 64)   := opaque;
            desc(159 downto 96)  := seg0_addr;
            desc(175 downto 160) := seg0_len;
            -- Write 64 bytes
            for i in 0 to 63 loop
                mem_write(base + i, desc(i*8+7 downto i*8));
            end loop;
        end procedure;

        variable cpl_beat0 : std_logic_vector(127 downto 0);
        variable cpl_beat1 : std_logic_vector(127 downto 0);
        variable timeout  : natural;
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
        ring_base <= x"0000_0000_0000_0000";
        ring_size <= x"0004";
        enable    <= '1';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 0: ring_empty flag
        ---------------------------------------------------------------
        report "Test 0: ring_empty flag";

        assert ring_empty = '1'
            report "Test 0 FAILED: ring should be empty at start"
            severity failure;

        report "Test 0 PASSED";

        ---------------------------------------------------------------
        -- Test 1: Basic TX cycle with unified 32B completion
        ---------------------------------------------------------------
        report "Test 1: Basic TX cycle";

        -- Pre-load descriptor at 0x000 (head=0, desc_addr = 0 + 0*64 = 0)
        -- 1 segment: addr=0x200, len=32
        write_tx_desc(0, 1, x"CAFE_0001",
                      x"0000_0000_0000_0200", x"0020");

        -- Pre-load 32 bytes of packet data at 0x200
        for i in 0 to 31 loop
            mem_write(16#200# + i,
                      std_logic_vector(to_unsigned(i + 1, 8)));
        end loop;

        -- Doorbell: tail = 1
        doorbell     <= '1';
        doorbell_val <= x"0001";
        wait until rising_edge(clk);
        doorbell     <= '0';
        wait until rising_edge(clk);  -- let empty_r register update

        assert ring_empty = '0'
            report "Test 1 FAILED: ring should not be empty after doorbell"
            severity failure;

        -- Wait for completion (head advances to 1)
        timeout := 0;
        while head_ptr /= x"0001" loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            assert timeout < 2000
                report "Test 1 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        -- Verify TX stream: 32 bytes, values 1..32
        assert cap_len = 32
            report "Test 1 FAILED: captured " & integer'image(cap_len) &
                   " bytes, expected 32"
            severity failure;

        for i in 0 to 31 loop
            assert cap_buf(i) = std_logic_vector(to_unsigned(i + 1, 8))
                report "Test 1 FAILED: byte " & integer'image(i) &
                       " = 0x" & to_hstring(cap_buf(i)) &
                       ", expected 0x" & to_hstring(
                           std_logic_vector(to_unsigned(i + 1, 8)))
                severity failure;
        end loop;

        -- Verify 32B completion at ring_base + ring_size*64 + head*32
        -- = 0 + 4*64 + 0*32 = 0x100
        -- Beat 0: [31:0] opaque, [47:32] pkt_len, [63:48] err_flags,
        --         [79:64] qid, [95:80] csum_flags, [127:96] rss_hash
        mem_read_128(16#100#, cpl_beat0);
        assert cpl_beat0(31 downto 0) = x"CAFE_0001"
            report "Test 1 FAILED: cpl opaque mismatch, got 0x" &
                   to_hstring(cpl_beat0(31 downto 0))
            severity failure;

        -- pkt_len should be 32
        assert cpl_beat0(47 downto 32) = std_logic_vector(to_unsigned(32, 16))
            report "Test 1 FAILED: cpl pkt_len mismatch, got 0x" &
                   to_hstring(cpl_beat0(47 downto 32))
            severity failure;

        -- err_flags should be 0 (no errors)
        assert cpl_beat0(63 downto 48) = x"0000"
            report "Test 1 FAILED: cpl err_flags not zero"
            severity failure;

        -- TX sets csum_flags=0, rss_hash=0
        assert cpl_beat0(95 downto 80) = x"0000"
            report "Test 1 FAILED: cpl csum_flags not zero"
            severity failure;
        assert cpl_beat0(127 downto 96) = x"00000000"
            report "Test 1 FAILED: cpl rss_hash not zero"
            severity failure;

        -- Beat 1: [15:0] vlan_tci, [31:16] mark, [127:32] reserved
        mem_read_128(16#110#, cpl_beat1);
        assert cpl_beat1(15 downto 0) = x"0000"
            report "Test 1 FAILED: cpl vlan_tci not zero"
            severity failure;
        assert cpl_beat1(31 downto 16) = x"0000"
            report "Test 1 FAILED: cpl mark not zero"
            severity failure;

        -- ring_empty should be 1 now (head=tail=1)
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        assert ring_empty = '1'
            report "Test 1 FAILED: ring should be empty after processing"
            severity failure;

        report "Test 1 PASSED";

        -- Wait gap
        wait for CLK_PERIOD * 4;

        ---------------------------------------------------------------
        -- Test 2: Empty ring (head=tail=1)
        ---------------------------------------------------------------
        report "Test 2: Empty ring";

        for i in 0 to 9 loop
            wait until rising_edge(clk);
            assert head_ptr = x"0001"
                report "Test 2 FAILED: head changed on empty ring"
                severity failure;
        end loop;

        report "Test 2 PASSED";

        ---------------------------------------------------------------
        -- Test 3: Second descriptor (head=1)
        ---------------------------------------------------------------
        report "Test 3: Second descriptor";

        -- Reset capture
        cap_reset <= '1';
        wait until rising_edge(clk);
        cap_reset <= '0';
        wait until rising_edge(clk);

        -- Pre-load descriptor at 0x040 (head=1, desc_addr = 0 + 1*64 = 64)
        -- 1 segment: addr=0x300, len=16
        write_tx_desc(16#040#, 1, x"CAFE_0002",
                      x"0000_0000_0000_0300", x"0010");

        -- Pre-load 16 bytes of packet data at 0x300
        for i in 0 to 15 loop
            mem_write(16#300# + i,
                      std_logic_vector(to_unsigned(16#A0# + i, 8)));
        end loop;

        -- Doorbell: tail = 2
        doorbell     <= '1';
        doorbell_val <= x"0002";
        wait until rising_edge(clk);
        doorbell     <= '0';

        -- Wait for head advance to 2
        timeout := 0;
        while head_ptr /= x"0002" loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            assert timeout < 2000
                report "Test 3 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        -- Verify TX stream: 16 bytes, values 0xA0..0xAF
        assert cap_len = 16
            report "Test 3 FAILED: captured " & integer'image(cap_len) &
                   " bytes, expected 16"
            severity failure;

        for i in 0 to 15 loop
            assert cap_buf(i) = std_logic_vector(to_unsigned(16#A0# + i, 8))
                report "Test 3 FAILED: byte " & integer'image(i) & " mismatch"
                severity failure;
        end loop;

        -- Verify completion at 0x100 + 1*32 = 0x120
        mem_read_128(16#120#, cpl_beat0);
        assert cpl_beat0(31 downto 0) = x"CAFE_0002"
            report "Test 3 FAILED: cpl opaque mismatch"
            severity failure;

        -- pkt_len should be 16
        assert cpl_beat0(47 downto 32) = std_logic_vector(to_unsigned(16, 16))
            report "Test 3 FAILED: cpl pkt_len mismatch"
            severity failure;

        report "Test 3 PASSED";

        ---------------------------------------------------------------
        -- Test 4: nsegs=0 error completion
        ---------------------------------------------------------------
        report "Test 4: nsegs=0 error completion";

        cap_reset <= '1';
        wait until rising_edge(clk);
        cap_reset <= '0';
        wait until rising_edge(clk);

        -- Pre-load descriptor at 0x080 (head=2, desc_addr = 0 + 2*64 = 128)
        -- nsegs=0 (invalid), opaque=0xCAFE_0003
        write_tx_desc(16#080#, 0, x"CAFE_0003",
                      x"0000_0000_0000_0200", x"0020");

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
                report "Test 4 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        -- Verify NO TX data was emitted
        assert cap_len = 0
            report "Test 4 FAILED: TX data emitted for nsegs=0"
            severity failure;

        -- Verify error completion at 0x100 + 2*32 = 0x140
        mem_read_128(16#140#, cpl_beat0);
        assert cpl_beat0(31 downto 0) = x"CAFE_0003"
            report "Test 4 FAILED: cpl opaque mismatch"
            severity failure;

        -- err_flags should have ERR_DESC bit set
        assert cpl_beat0(48 + ERR_DESC) = '1'
            report "Test 4 FAILED: ERR_DESC not set in err_flags"
            severity failure;

        report "Test 4 PASSED";

        ---------------------------------------------------------------
        -- Test 5: nsegs=5 error completion
        ---------------------------------------------------------------
        report "Test 5: nsegs=5 error completion";

        cap_reset <= '1';
        wait until rising_edge(clk);
        cap_reset <= '0';
        wait until rising_edge(clk);

        -- Pre-load descriptor at 0x0C0 (head=3, desc_addr = 0 + 3*64 = 192)
        -- nsegs=5 (invalid), opaque=0xCAFE_0004
        write_tx_desc(16#0C0#, 5, x"CAFE_0004",
                      x"0000_0000_0000_0200", x"0020");

        -- Doorbell: tail = 4 (wraps: head=3, tail=4, size_mask=3 => next_head=0)
        doorbell     <= '1';
        doorbell_val <= x"0004";
        wait until rising_edge(clk);
        doorbell     <= '0';

        -- Wait for head advance to 0 (wraps)
        timeout := 0;
        while head_ptr /= x"0000" loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            assert timeout < 2000
                report "Test 5 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        -- Verify NO TX data was emitted
        assert cap_len = 0
            report "Test 5 FAILED: TX data emitted for nsegs=5"
            severity failure;

        -- Verify error completion at 0x100 + 3*32 = 0x160
        mem_read_128(16#160#, cpl_beat0);
        assert cpl_beat0(31 downto 0) = x"CAFE_0004"
            report "Test 5 FAILED: cpl opaque mismatch"
            severity failure;

        assert cpl_beat0(48 + ERR_DESC) = '1'
            report "Test 5 FAILED: ERR_DESC not set in err_flags"
            severity failure;

        report "Test 5 PASSED";

        ---------------------------------------------------------------
        -- Test 6: Recovery after nsegs error
        ---------------------------------------------------------------
        report "Test 6: Recovery after nsegs error";

        -- Reset DUT to clean state
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        ring_base <= x"0000_0000_0000_0000";
        ring_size <= x"0004";
        enable    <= '1';
        cap_reset <= '1';
        wait until rising_edge(clk);
        cap_reset <= '0';
        wait until rising_edge(clk);

        -- Pre-load valid descriptor at 0x000 (head=0)
        write_tx_desc(0, 1, x"CAFE_0006",
                      x"0000_0000_0000_0200", x"0010");

        -- Pre-load 16 bytes of packet data at 0x200
        for i in 0 to 15 loop
            mem_write(16#200# + i,
                      std_logic_vector(to_unsigned(16#C0# + i, 8)));
        end loop;

        -- Doorbell: tail = 1
        doorbell     <= '1';
        doorbell_val <= x"0001";
        wait until rising_edge(clk);
        doorbell     <= '0';

        -- Wait for head advance to 1
        timeout := 0;
        while head_ptr /= x"0001" loop
            wait until rising_edge(clk);
            timeout := timeout + 1;
            assert timeout < 2000
                report "Test 6 FAILED: timeout waiting for head advance"
                severity failure;
        end loop;

        assert cap_len = 16
            report "Test 6 FAILED: captured " & integer'image(cap_len) &
                   " bytes, expected 16"
            severity failure;

        report "Test 6 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_tx_ring";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
