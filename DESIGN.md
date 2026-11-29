<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# Ethernet NIC design

A gigabit Ethernet NIC in VHDL-2008.  RX/TX data path from PHY to
DMA, with hardware packet classification, an optional programmable
packet engine (EP-ISA), and an embedded RV32I-subset policy processor
(EPP) behind a mailbox.  The RTL is vendor-neutral; the FPGA test
harnesses target the ECP5-5G-EVN at 24 MHz.

## Design Attributes

- **Single clock.** `eth_top` has one clock input, `clk`; it also
  drives the PHY wrapper's `clk_125` and the RGMII TXC, so it must run
  at 125 MHz for gigabit operation.
- **Byte-wide datapath.** The MAC/parser/pipe chain is 8 bits wide.
  The MAC and TX path move one byte per clock; the two read ports of
  the RX packet buffer deliver one byte every two clocks (see
  [BUGS.md](BUGS.md)).
- **Store-and-forward on both paths.** RX buffers complete frames
  before classification (FCS validation).  TX buffers complete frames
  before MAC (checksum offload, VLAN insertion).  No cut-through.
- **128-bit AXI4 DMA.** Descriptors (64 B = 4 beats), completions
  (32 B = 2 beats), and packet data all use 128-bit burst transfers.
- **2048-byte max frame.** No jumbo frame support; `eth_mac_rx` flags
  frames longer than `ETH_MAX_PKT = 2048` bytes (including FCS) as
  errors, and the RX and TX buffers are 2048 bytes.
- **EP-ISA is optional.** Gated by `G_ENABLE_EPISA` (default false).
  When disabled, the EP-ISA core, map table, shadow buffer, and
  program SRAM are eliminated.
- **BRAM inference patterns.** `eth_pkt_buf_rx` and `eth_tx_pipe` use
  separate clocked processes with unconditional sync reads for ECP5
  DP16KD inference.  The EP-ISA program memory and shadow buffer in
  `eth_top` use asynchronous reads.

## Architecture

```
                     AXI4 Master (DMA, 128-bit)
                               ^
                  +------------+------------+
                  |    eth_axi_mux_2to1     |
                  |   (round-robin grant)   |
                  +-----+-------------+-----+
                        |             |
                  eth_rx_ring     eth_tx_ring
                   ^       ^          |
         DMA port  |       | result   v
                   |  eth_rx_pipe  eth_tx_pipe
                   |  (parser, rss;   |
                   |   eth_flow_table)v
                   |       ^       eth_mac_tx
                  eth_pkt_buf_rx      |
                        ^             |
                   eth_mac_rx         |
                        ^             v
                   eth_phy_wrap (RGMII/SGMII; RX via eth_async_fifo)

   Sideband:  epp_core           <-> eth_mailbox <-> Host (BAR2)
              ep_isa_core        <-> eth_flow_table (port 2), ep_isa_map
              eth_regs           <-> BAR0
              pci_cfg_msix       <-> PCI config space
              eth_mdio           <-> PHY MDIO bus (driven by epp_core)
              eth_irq_coal       -> msix_engine -> AXI4-Lite MSI writes
              eth_stats          -> BAR0 counters
```

Everything is instantiated and wired in `eth_top.vhd`; `eth_parser` and
`eth_rss` are instantiated inside `eth_rx_pipe`.  `pci_cfg_msix` and
`msix_engine` come from the `common` submodule.  MSI-X message writes
leave on a separate AXI4-Lite master port (`msi_axi_out`), not through
the 128-bit DMA mux.

## Data Path

### RX

1. **PHY** byte stream enters `eth_phy_wrap` (RGMII or SGMII, selected by
   `G_PHY_TYPE` generic, default `"RGMII"`).  `eth_rgmii_if` and
   `eth_sgmii_if` are behavioral adapters; `eth_rgmii_if` captures DDR
   data on `rgmii_rxc` and synchronizes it into `clk_125` itself.  The
   RX byte stream then passes through a 16-entry `eth_async_fifo`
   (8 data + 1 error bit) whose two ports are both clocked by `clk_125`.

2. **MAC RX** (`eth_mac_rx`) strips preamble/SFD, validates FCS via CRC32,
   detects VLAN tags, and tracks frame length.  An 8-entry FIFO holds
   back 5 bytes so the FCS bytes are never forwarded.  Bad FCS, runts
   (< 64 bytes including FCS) and frames > 2048 bytes are flagged with
   `rx_error` on the last byte.

3. **Packet buffer** (`eth_pkt_buf_rx`) is a 2 KB circular SRAM ring
   buffer with frame-level commit/rollback.  Frames are committed on
   good EOP; errored frames are discarded by reverting the write
   pointer.  Two 32-entry metadata FIFOs (one per reader) track
   (start_ptr, length) per frame.  Dual SRAM copies (for ECP5 DP16KD
   inference) give independent read ports for the RX pipe and the RX
   ring's DMA.

4. **RX pipe** (`eth_rx_pipe`) is the classification sequencer.  It feeds
   bytes to the parser, waits for the parse result, kicks RSS, issues a
   flow table lookup, and resolves the final action:

   ```
   IDLE -> RECV -> PARSE -> RSS -> FLOW_LOOKUP -> OUTPUT
                                        |
                                   (optional EP-ISA)
   ```

   - **Parser** (`eth_parser`): streaming L2/L3/L4 extraction.  Outputs
     MAC addresses, ethertype, VLAN TCI, IP src/dst, TCP/UDP ports, and
     IPv4 header checksum and (IPv4 only) TCP/UDP checksum verification
     flags.  Handles a single VLAN tag, the IPv4 header as a fixed 20
     bytes (the IHL field is captured but not used), and the fixed
     40-byte IPv6 header (no extension headers).  The result is emitted
     1 to 4 cycles after the last byte (checksum folds).

   - **RSS** (`eth_rss`): Toeplitz hash over the IPv4 4-tuple:
     src_ip[31:0], dst_ip[31:0], src_port, dst_port (96 bits),
     computed iteratively over three cycles (32 input bits per cycle,
     one hash in flight); `result_valid` follows the request by 4
     cycles.  The low 5 bits of the 32-bit hash index a 32-entry table
     of 8-bit entries; the low 3 bits of the entry are the queue ID.
     IPv6 addresses are truncated to the low 32 bits.  The `RSS_CTRL`
     register is stored but not used.

   - **Flow table** (`eth_flow_table`): 4-way set-associative exact-match
     table (256 entries default, register storage) keyed on the 96-bit
     4-tuple.  XOR-fold hash computes the set index.  2-cycle pipelined
     lookup: cycle 1 hashes and registers, cycle 2 compares all 4 ways.
     Insert fills the first empty way; on a full set it replaces way 0
     (no LRU).  Supports insert, delete, flush, and a second independent
     lookup port for EP-ISA.

   The pipe reads `done` + `hit` + `action` in the same clock edge
   (pulse-safe) so it works with any lookup latency.

5. **RX ring** (`eth_rx_ring`) is an AXI4 burst master that fetches
   64-byte descriptors (4 x 128-bit beats), writes packet data across
   up to 4 scatter-gather segments, and posts 32-byte completions.
   Completions are written at `ring_base + ring_size*64 + head*32`,
   i.e. the completion array follows the descriptor array.

### TX

1. **TX ring** (`eth_tx_ring`) fetches descriptors (up to 4 S/G
   segments), reads packet data via AXI4 burst reads (128-bit beats
   deserialized to bytes), and posts a completion once `eth_tx_pipe`
   signals `tx_done` (last byte handed to the MAC).  One frame is in
   flight at a time.

2. **TX pipe** (`eth_tx_pipe`) is a 2 KB BRAM-based store-and-forward
   stage.  It supports VLAN tag insertion (4-byte inject at ethertype
   offset; descriptor flags bit 2) and one 16-bit one's-complement
   checksum per frame, summed from the descriptor's `csum_start` and
   written at `csum_off` (descriptor flags bit 0).

3. **MAC TX** (`eth_mac_tx`) inserts preamble/SFD, computes and appends
   FCS, and enforces a 12-byte IFG.  It does not pad short frames.

4. Both rings share the AXI4 bus via `eth_axi_mux_2to1` (round-robin,
   transaction-level grant).

## Programmable Engines

### EP-ISA (Ethernet Processor ISA)

A lightweight packet processing core triggered per-packet when a flow
table entry has action `ACT_RUN_PROG`.  Gated by `G_ENABLE_EPISA`
generic (default false).

- 16 x 32-bit registers, 64-bit instructions, 512-entry program memory.
- Arithmetic (ADD, SUB, AND, OR, XOR, SHL, SHR, CMP), branches (BEQ,
  BNE, BLT, BGE, JMP), immediates (LDI, ADDI).
- Packet access: `PKT_RD8/16/32` read bytes into registers from a
  256-byte shadow buffer in `eth_top`; addresses wrap modulo 256.
  (The shadow buffer's contents are wrong; see [BUGS.md](BUGS.md).)
- `META_RD` is decoded but executes as a NOP.
- Map operations: `MAP_LOOKUP/UPDATE/DELETE` against `ep_isa_map`
  (64-entry direct-mapped table, 32-bit keys and values).
- Flow table: `FLOW_LOOKUP` via the second lookup port.
- Counter: `CTR_INC` adds a register to one of 8 internal 32-bit
  counters (not readable outside the core).
- Action: `ACTION` sets the result action from r0 and halts.
- Budget enforcement: max 512 instructions, 8 map ops, 8 taken backward
  branches per packet.  Exceeding any limit forces `ACT_PUNT`.

### EPP (Ethernet Policy Processor)

An RV32I-subset core with custom instructions for CSR access, blocking
MDIO read/write, and mailbox access.  It runs from a 256-word
instruction memory initialized from `epp_ucode_pkg` (`eth_top` ties
off its write port) and has 16 KB of data memory.  The ROM firmware
polls the mailbox and handles SET_LINK (writes the LINK_CTRL CSR,
which `eth_top` leaves unconnected), GET_LINK, GET_MAC (low 32 bits),
LOAD_PROG and GET_FW_VER; other opcodes get an error response.  The
core also has CSRs for flow table insert/delete/flush and EP-ISA
program writes; the ROM firmware does not use the flow table CSRs or
MDIO, and its LOAD_PROG never completes a program write (see
[BUGS.md](BUGS.md)).

## Action Vocabulary

Flow table entries and EP-ISA programs resolve to one of the following
(`eth_pkg`, low nibble of the 8-bit action).  The effects are the
intended ones; `eth_top` does not yet apply the resolved action (see
Current Limitations).

| Action           | Effect                                      |
|------------------|---------------------------------------------|
| `ACT_PASS`       | Deliver to RSS-selected queue               |
| `ACT_DROP`       | Discard frame silently                      |
| `ACT_MARK`       | Deliver with a mark value in the completion  |
| `ACT_MIRROR`     | Reserved (no effect)                        |
| `ACT_REDIRECT_TXQ` | Reserved (no effect)                     |
| `ACT_RUN_PROG`   | Invoke EP-ISA program for further classify  |
| `ACT_PUNT`       | Deliver to queue 0 (fallback / EP-ISA error) |

## Register Map

**BAR0** (64 KB).  `eth_regs_pkg` defines global registers (0x0000),
RSS (0x0100), flow table (0x0200), EP-ISA program (0x0300), map
(0x0400), 8 RXQ (0x1000 + q*0x40) and 8 TXQ (0x2000 + q*0x40) register
blocks, the MSI-X table (0x4000), PBA (0x5000) and statistics
(0x6000).  `eth_regs` implements DEV_ID, DEV_VER, DEV_CTRL,
DEV_STATUS (link up, FW ready), INT_CTRL, INT_STATUS (bit 0 =
mailbox), MAC address, RSS_CTRL, RSS key and indirection table, and
for queue 0 only CTRL, RING_BASE_LO/HI and a TAIL write that acts as a
doorbell.  Other offsets read as zero and ignore writes.  `eth_top`
decodes the MSI-X table window and the statistics counters
(0x6000-0x60FF) itself.

**BAR2** (64 KB): `eth_mailbox` decodes a single command/response
mailbox: CMD_OPCODE (0x00), CMD_PARAM (0x04), CMD_DOORBELL (0x08),
RSP_STATUS (0x0C), RSP_DATA (0x10), RSP_ACK (0x14), STATUS (0x18).
The program and map upload windows defined in `eth_regs_pkg` are not
decoded.

17 MSI-X vectors are defined: 0-7 per-queue RX, 8-15 per-queue TX, 16
async events.  `eth_top` drives vector 0 (RX queue 0, from
`eth_irq_coal`) and vector 16 (mailbox).  `eth_irq_coal` coalesces by
packet count and timer.  Legacy INTx (`intx_irq`) is asserted for the
same sources when MSI-X is not enabled.

PCIe Type 0 config space via `common`'s `pci_cfg_msix` with MSI-X
capability (offset 0x50, table at BAR0+0x4000, PBA at BAR0+0x5000) and
Power Management capability (offset 0x60).  `eth_top` passes the IDs,
class code and BAR masks as literal generics; the same values are
defined in `pci_eth_pkg`, which the testbenches use.

## Resource Usage (ECP5-85K, eth_nic_megatest)

`eth_nic_megatest` instantiates the data-path blocks directly (no
`eth_top`, PHY, PCI config, mailbox, MDIO, EPP, EP-ISA or MSI-X), with
a 4-entry flow table.

| Resource       | Used    | Available | Utilization |
|----------------|---------|-----------|-------------|
| LUT4           | 9,052   | 83,640    | 10%         |
| Flip-flops     | 3,881   | 83,640    | 4%          |
| BRAM (DP16KD)  | 7       | 208       | 3%          |
| PLL (EHXPLLL)  | 1       | 4         | 25%         |

Fmax: 110 MHz after routing (24 MHz constraint).

## Current Limitations

- **Single queue.** `eth_top` instantiates one RX ring and one TX ring
  (queue 0).  The register map defines 8 RXQ + 8 TXQ, but only the
  queue 0 CTRL, base and tail-doorbell registers reach the rings, and
  ring size is fixed at `ETH_DEFAULT_RING_SIZE` (16 entries).
- **RX classification result is not applied.** `eth_rx_pipe` computes
  an RSS queue and a flow/EP-ISA action, but `eth_top` does not consume
  them: every received frame is delivered to RX queue 0, `ACT_DROP` and
  `ACT_PUNT` do not change delivery, and the completion mark and queue
  ID fields are always zero.
- **No host path to the flow table.** The BAR0 flow table registers
  are not implemented and the EPP ROM firmware has no flow command, so
  the flow table stays empty.
- **Interrupts.** Only MSI-X vectors 0 (RX queue 0) and 16 (mailbox)
  are driven.  `eth_irq_coal` thresholds are the constants
  `ETH_IRQ_PKT_THRESH` (1 packet) and `ETH_IRQ_TIMER_THRESH`; the
  per-queue IRQ_COAL registers and INT_CTRL are not wired.
- **No jumbo frames.** Max frame = 2048 bytes.
- **IPv6 L4 checksum not computed.** The parser initializes the L4
  pseudo-header accumulator for IPv4 only.
- **No IPv4 options or IPv6 extension headers.** The parser assumes a
  20-byte IPv4 header and the fixed 40-byte IPv6 header; anything else
  gives an incorrect L4 offset.
- **RSS is IPv4-only.** IPv6 addresses are truncated to the low 32
  bits, producing poor hash distribution for v6 traffic.
- **EP-ISA shadow buffer is 256 bytes.** Programs cannot read beyond
  byte 255 of a frame.
- **Flow table eviction is degenerate.** Full set → way 0 replaced
  unconditionally.

## Testing

### Simulation (`make check`)

44 self-checking testbenches in `tests/vunit/`: one per RTL module
except `eth_axi_mux_2to1`, plus packages, `eth_top`, end-to-end paths,
MSI-X and PCI configuration:

| Area            | Key testbenches                                    |
|-----------------|----------------------------------------------------|
| MAC             | tb_eth_crc32, tb_eth_mac_rx, tb_eth_mac_tx         |
| Parsing         | tb_eth_parser (IPv4/IPv6/VLAN/ARP)                 |
| Classification  | tb_eth_rss, tb_eth_flow_table                      |
| DMA             | tb_eth_rx_ring, tb_eth_tx_ring                     |
| EP-ISA          | tb_ep_isa_alu, tb_ep_isa_core, tb_ep_isa_limits    |
| EPP             | tb_epp_csr_rw, tb_epp_mbox_cmds, tb_epp_mdio_rw   |
| Integration     | tb_eth_top, tb_eth_e2e, tb_eth_e2e_advanced, tb_eth_e2e_stress |
| PCIe / IRQ      | tb_pci_eth_cfg, tb_eth_msix, tb_eth_irq_coal       |

### FPGA Harnesses (`fpga/ecp5/`, `make docker-eth-test-ecp5`)

Self-checking LED harnesses for the ECP5-5G-EVN (12 MHz input, 24 MHz
sys_clk from the PLL in `eth_pll_top.v`); harness source lists are in
`fpga/ecp5/ecp5.mk`:

| Harness            | What it checks                                        |
|--------------------|-------------------------------------------------------|
| eth_megatest       | MAC TX -> MAC RX -> parser: ARP, IPv4/UDP fields, VLAN, IP checksum good/bad (12 tests) |
| eth_nic_megatest   | Data path with BRAM-backed AXI memory (`common`'s `eth_bram_axi_slave`): registers, TX+RX rings, completions, RX data, stats, IRQ coalescing (8 tests) |

LED protocol (LEDs active-low): LED7 = heartbeat; LED6:0 = current test
number while running, failing test number on failure, knight rider on
pass.

```bash
make docker-eth-test-ecp5 ETH_TEST=eth_nic_megatest
make program-eth-test
```

## Build

```bash
make lint                           # lint (--warn-error)
make check                          # lint + all unit tests
make unit-test MODULE=eth_parser    # one testbench
```

Source order is defined in `sources.mk` (`ETH_PKGS`, `ETH_SRCS`):
packages first, then modules in dependency order, `eth_top.vhd` last.
Shared packages and `pci_cfg_msix`/`msix_engine` come from
`common/sources.mk`.
