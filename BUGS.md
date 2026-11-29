<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# Known bugs

Open bugs only. The commit that fixes a bug deletes its entry; git history
records the fix.

## Confirmed

### RX path

- **RX pipe duplicates the first byte of a queued frame:** `ST_IDLE` in
  `rtl/eth_rx_pipe.vhd:172-190` forwards `pkt_data` to the parser whenever
  `pkt_valid='1'`, without checking `pkt_ready`, which is still '0' on the
  first IDLE cycle after `ST_PARSE` (line 213). When the next frame is
  already waiting in `eth_pkt_buf_rx`, the parser sees its first byte twice:
  every parse field is shifted by one byte and `out_pkt_len` (written to the
  completion) is one too large. Reproduced in simulation with three
  back-to-back 60-byte frames (frames 2 and 3 reported length 61).
- **RX packet buffer reads at half rate:** both read ports of
  `rtl/eth_pkt_buf_rx.vhd` re-enter the priming state after every accepted
  byte (`rd_priming <= '1'`, lines 376 and 440), so each port delivers one
  byte every two clocks; sustained line-rate RX overflows the buffer.
- **RX packet buffer overflow check fails after wrap:** in `p_write`
  (`rtl/eth_pkt_buf_rx.vhd:249-260`) `used` is computed in
  `G_DEPTH_LOG2+1` bits without wrapping, so once `wr_ptr` has wrapped below
  the trailing read pointer `free_space` is always >= 2048 and the writer
  overwrites unread frames. `min_rd` is also the numeric minimum of two
  circular pointers, not the trailing one. Reproduced in simulation: a
  frame that should have been dropped was accepted with `drop_count=0`.
- **RX metadata FIFOs can overflow:** the two metadata FIFOs have 32 entries
  (`META_DEPTH_LOG2 = 5`, `rtl/eth_pkt_buf_rx.vhd:71`) and the commit path
  (lines 291, 298) never checks for full. 34 minimum-size (60-byte) frames
  fit in the 2 KB buffer, so with the readers stalled the oldest metadata
  entries are overwritten.
- **RX frame larger than its descriptor desynchronizes DMA:** when all
  segments are used and `pkt_last` has not been seen, `ST_PKT_B`
  (`rtl/eth_rx_ring.vhd:398`) writes the completion without setting
  `ERR_TRUNC` (never set anywhere) and leaves the rest of the frame in the
  packet buffer's DMA port, so the next frame's DMA starts with the tail of
  this one.
- **Malformed RX descriptor acks a pending RX result:** a descriptor with
  `nsegs` 0 or > 4 (`rtl/eth_rx_ring.vhd:251`) still goes through
  `ST_ADVANCE`, which pulses `pkt_done` (line 462); `eth_top` uses that pulse
  as `rxp_out_ack` (`rtl/eth_top.vhd:459`). If `eth_rx_pipe` is holding a
  result, it is dropped while the frame stays in the DMA port, and later
  completions pair metadata with the wrong frame data.
- **Parser ignores IPv4 IHL:** `ipv4_ihl` is captured
  (`rtl/eth_parser.vhd:330`) but never used; the header always ends at byte
  19 (line 364). With IPv4 options the ports, IP header checksum and L4
  checksum are all computed from the wrong bytes.
- **IPv6 TCP/UDP frames are always flagged L4 checksum bad:** `l4_active` is
  set only on the IPv4 path (`rtl/eth_parser.vhd:388`), so `l4_csum_ok`
  (line 579) stays '0' for IPv6, and `rtl/eth_rx_pipe.vhd:304-305` sets
  `CSUM_L4_BAD` in the completion.

### EP-ISA / EPP

- **EP-ISA packet reads see the wrong bytes:** the shadow buffer
  (`p_shadow_buf`, `rtl/eth_top.vhd:927-951`) is filled from the packet
  buffer's DMA port, which only advances after `eth_rx_pipe` has output its
  result, i.e. after the EP-ISA program has run, so a program reads the
  previous frame. In addition the first byte is never stored (capture starts
  one byte late, so `shadow[0]` holds byte 1), and for frames over 256 bytes
  capture restarts at byte 257 and overwrites the buffer.
- **LOAD_PROG never writes EP-ISA program memory:** the ROM writes only CSR
  0x0A (`rtl/epp_ucode_pkg.vhd:175`), which latches the low word; the write
  strobe is on CSR 0x0B (`rtl/epp_core.vhd:566-567`), which the firmware
  never writes. PROG_ADDR is never set either.
- **RUN_PROG with EP-ISA disabled hangs the RX pipe:** with
  `G_ENABLE_EPISA=false`, `episa_done` is tied '0' (`rtl/eth_top.vhd:956`),
  so a flow hit with `ACT_RUN_PROG` leaves `eth_rx_pipe` in `ST_WAIT_EPISA`
  (`rtl/eth_rx_pipe.vhd:277-285`) forever. Latent today: nothing can insert
  flow entries (see DESIGN.md, Current Limitations).
- **Flow table re-insert does not update an existing key:** insert
  (`rtl/eth_flow_table.vhd:206-227`) does not look for the key, so
  re-inserting it adds a duplicate. Lookup (lines 186-194) returns the
  highest-numbered matching way, so if the new copy lands in a lower way
  (or replaces way 0 of a full set) the old action keeps winning.

### Host interface

- **MSI-X vector 16 table entry is unreachable:** `eth_top` passes only
  `reg_addr(7 downto 0)` to `msix_engine` (`rtl/eth_top.vhd:404`), which
  takes the entry index from `tbl_addr(7 downto 4)`
  (`common/rtl/msix_engine.vhd:123`). BAR0+0x4100..0x410F aliases vector 0,
  vector 16 stays masked, and mailbox MSI-X interrupts are never sent.
- **MSI-X PBA reads as zero:** the BAR0 read mux (`rtl/eth_top.vhd:398-401`)
  has no PBA case; `msix_pba_rd_data` is unconnected.
- **MSI-X above 4 GB:** `msix_engine` (common) sends only the table entry's
  `addr_lo` (`common/rtl/msix_engine.vhd:224`) on a 32-bit AXI4-Lite
  address; the upper 32 bits of MSI-X message addresses are ignored.
- **Bus Master Enable is ignored:** `bus_master_en` from `pci_cfg_msix`
  (`rtl/eth_top.vhd:509`) is not used; the rings issue DMA regardless.
- **INTx ignores Command.INTx Disable:** `intx_disable` is left open
  (`rtl/eth_top.vhd:510`) and `intx_irq` (line 426) does not use it. The RX
  source is also a one-cycle pulse from `eth_irq_coal` with no INT_STATUS
  bit (line 409).

### TX path

- **TX frames over 2048 bytes wrap the TX buffer:** `ST_RECV` writes
  `resize(pkt_len, 11)` (`rtl/eth_tx_pipe.vhd:222`) with no length check
  (`pkt_len` is 12 bits, line 54), and `eth_tx_ring` does not cap the sum of
  segment lengths, so longer frames overwrite their own start.
