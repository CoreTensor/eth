<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# Ethernet NIC

A gigabit Ethernet NIC in VHDL-2008.  Full RX/TX data path from PHY to
DMA, with hardware packet classification, a programmable policy engine,
and firmware-driven link management.  Targets ECP5 (validated on
ECP5-5G-EVN at 24 MHz sys_clk) but is vendor-neutral RTL.

**Status (v0.1):** single RX/TX queue (queue 0) wired.  Register map
defines 8 RXQ + 8 TXQ; RSS produces a queue ID but multi-queue dispatch
is not yet connected.

## Design Attributes

- **Byte-wide datapath.** The entire MAC/parser/pipe chain is 8 bits
  wide — one byte per clock.  At 125 MHz this saturates gigabit wire
  rate; at the 24 MHz ECP5 constraint, throughput is ~192 Mbit/s.
- **Store-and-forward on both paths.** RX buffers complete frames
  before classification (FCS validation).  TX buffers complete frames
  before MAC (checksum offload, VLAN insertion).  No cut-through.
- **128-bit AXI4 DMA.** Descriptors (64 B = 4 beats), completions
  (32 B = 2 beats), and packet data all use 128-bit burst transfers.
- **2048-byte max frame.** No jumbo frame support; TX and RX BRAM
  buffers are sized to `ETH_MAX_PKT = 2048`.
- **EP-ISA is optional.** Gated by `G_ENABLE_EPISA` (default false).
  When disabled, the EP-ISA core, map table, shadow buffer, and
  program SRAM are eliminated.  Resource numbers below include EP-ISA.
- **BRAM inference patterns.** Separate clocked processes with
  unconditional sync reads for ECP5 DP16KD inference throughout
  (pkt_buf, tx_pipe, EP-ISA IMEM/shadow).

## Architecture

```
                      AXI4 Master (DMA, 128-bit)
                           ^
                           |
              +------------+------------+
              |   eth_axi_mux_2to1     |
              |   (round-robin grant)  |
              +------+----------+------+
                     |          |
              eth_rx_ring   eth_tx_ring
                  ^               |
                  |          eth_tx_pipe
             eth_rx_pipe         ^
             /    |    \         |
        parser  rss  flow    eth_mac_tx
               table           |
                  |        eth_phy_wrap ---- RGMII/SGMII
                  |             |
             eth_mac_rx    eth_async_fifo (CDC)
                  |
            eth_pkt_buf_rx

   Sideband:  epp_core (RV32I) <-> eth_mailbox <-> Host
              ep_isa_core       <-> eth_flow_table (port 2)
              eth_regs          <-> BAR0
              eth_mdio          <-> PHY MDIO bus
              eth_irq_coal      -> MSI-X
              eth_stats         -> BAR0 counters
```

Everything is instantiated and wired in `eth_top.vhd`.

## Data Path

### RX

1. **PHY** byte stream enters `eth_phy_wrap` (RGMII or SGMII, selected by
   `G_PHY_TYPE` generic).  An async FIFO is available for PHY-to-system
   clock domain crossing when the PHY clock differs from sys_clk.

2. **MAC RX** (`eth_mac_rx`) strips preamble/SFD, validates FCS via CRC32,
   detects VLAN tags, and tracks frame length.  A 5-byte pipeline FIFO
   delays output so the FCS bytes are never forwarded.

3. **Packet buffer** (`eth_pkt_buf_rx`) is a 2 KB circular SRAM ring
   buffer with frame-level commit/rollback.  Frames are committed on
   good EOP; errored frames are discarded by reverting the write
   pointer.  A metadata FIFO tracks (start_ptr, length) per frame.
   Dual SRAM copies (for ECP5 DP16KD inference) give independent read
   ports for the RX pipe and DMA engine.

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
     computed IP header checksum + L4 checksum (IPv4 only — IPv6 L4
     checksum is not computed).  Handles single VLAN tags, IPv4
     (variable IHL), and the fixed 40-byte IPv6 header (no extension
     headers).  Latency = frame length + 2 (checksum fold).

   - **RSS** (`eth_rss`): 3-stage pipelined Toeplitz hash over the IPv4
     4-tuple: src_ip[31:0], dst_ip[31:0], src_port, dst_port (96 bits).
     Each stage processes 32 input bits (~10-12 LUT levels).  The
     32-bit hash indexes a 32-entry indirection table to produce a
     3-bit queue ID.  IPv6 addresses are truncated to the low 32 bits.
     Latency = 3 cycles.

   - **Flow table** (`eth_flow_table`): 4-way set-associative exact-match
     table (256 entries default).  XOR-fold hash computes the set index.
     2-cycle pipelined lookup: cycle 1 hashes and registers, cycle 2
     compares all 4 ways.  Eviction on full set: unconditionally
     replaces way 0 (no LRU).  Supports insert, delete, flush, and a
     second independent lookup port for EP-ISA.

   The pipe reads `done` + `hit` + `action` in the same clock edge
   (pulse-safe) so it works with any lookup latency.

5. **RX ring** (`eth_rx_ring`) is an AXI4 burst master that fetches
   64-byte descriptors (4 x 128-bit beats), writes packet data across
   up to 4 scatter-gather segments, and posts 32-byte completions.

### TX

1. **TX ring** (`eth_tx_ring`) fetches descriptors (up to 4 S/G
   segments), reads packet data via AXI4 burst reads (128-bit beats
   deserialized to bytes), and posts completions after MAC TX finishes.

2. **TX pipe** (`eth_tx_pipe`) is a 2 KB BRAM-based store-and-forward
   stage.  It supports VLAN tag insertion (4-byte inject at ethertype
   offset) and IP/L4 checksum offload (16-bit one's complement
   accumulation with 2-stage fold).

3. **MAC TX** (`eth_mac_tx`) inserts preamble/SFD, computes and appends
   FCS, and enforces 12-byte IFG.

4. Both rings share the AXI4 bus via `eth_axi_mux_2to1` (round-robin,
   transaction-level grant).

## Programmable Engines

### EP-ISA (Ethernet Processor ISA)

A lightweight packet processing core triggered per-packet when a flow
table entry has action `ACT_RUN_PROG`.  Gated by `G_ENABLE_EPISA`
generic (default false).

- 16 x 32-bit registers, 64-bit instructions, 512-entry program memory.
- Arithmetic (ADD, SUB, AND, OR, XOR, shifts, CMP), branches (BEQ, BNE,
  BLT, BGE, JMP), immediates (LDI, ADDI).
- Packet access: `PKT_RD8/16/32` for byte-level reads into registers.
  Limited to the first 256 bytes of each frame (shadow buffer).
- Metadata access: `META_RD` reads parse result fields into registers.
- Map operations: `MAP_LOOKUP/UPDATE/DELETE` against an external hash
  table (`ep_isa_map`).
- Flow table: `FLOW_LOOKUP` via the second lookup port.
- Counter: `CTR_INC` for per-program statistics.
- Action: `ACTION` sets the result action and halts execution.
- Budget enforcement: max 512 instructions, 8 map ops, 8 loop iterations
  per packet.  Exceeding any limit forces `ACT_PUNT`.

### EPP (Ethernet Policy Processor)

An RV32I core for firmware-driven link management.  Runs microcode from a
256-entry ROM (`epp_ucode_pkg`), has 16 KB data memory, and handles host
mailbox commands (SET_LINK, GET_LINK, GET_MAC, LOAD_PROG, GET_FW_VER).
Accesses the PHY via MDIO CSRs.  Also manages flow table entries
(insert/delete/flush) and EP-ISA program loading on behalf of the host.

## Action Vocabulary

Flow table entries and EP-ISA programs resolve to one of:

| Action           | Effect                                      |
|------------------|---------------------------------------------|
| `ACT_PASS`       | Deliver to RSS-selected queue               |
| `ACT_DROP`       | Discard frame silently                      |
| `ACT_MARK`       | Deliver with a mark value in the completion  |
| `ACT_MIRROR`     | Reserved (not yet implemented)              |
| `ACT_REDIRECT_TXQ` | Reserved (not yet implemented)           |
| `ACT_RUN_PROG`   | Invoke EP-ISA program for further classify  |
| `ACT_PUNT`       | Deliver to queue 0 (fallback / budget exceeded) |

## Register Map

**BAR0** (64 KB): device control, MAC address, RSS key/indirection, flow
table management, per-queue RXQ/TXQ config (base, size, head/tail,
completion ring, IRQ coalescing), MSI-X table/PBA, statistics.

**BAR2** (64 KB): mailbox command/response rings, doorbells, EP-ISA
program upload window, map update window.

17 MSI-X vectors: 0-7 per-queue RX, 8-15 per-queue TX (reserved), 16
async events.  Per-queue coalescing by packet count and timer.  Legacy
INTx fallback when MSI-X is not enabled.

PCIe Type 0 config space via `pci_cfg_msix` with MSI-X capability and
Power Management capability.

## Resource Usage (ECP5-85K, eth_nic_megatest, G_ENABLE_EPISA=true)

| Resource       | Used    | Available | Utilization |
|----------------|---------|-----------|-------------|
| LUT4           | 7,709   | 83,640    | 9%          |
| Flip-flops     | 3,881   | 83,640    | 4%          |
| Carry (CCU2C)  | 714     | 41,820    | 1%          |
| BRAM (DP16KD)  | 7       | 208       | 3%          |
| PLL (EHXPLLL)  | 1       | 4         | 25%         |

Fmax: 65 MHz routed (24 MHz constraint, 2.7x margin).

## Known Limitations

- **Single queue (v0.1).** Only queue 0 is wired in `eth_top`.
- **No jumbo frames.** Max frame = 2048 bytes.
- **IPv6 L4 checksum not computed.** Parser initializes the L4
  pseudo-header accumulator for IPv4 only; `l4_csum_ok` is meaningless
  for IPv6/TCP and IPv6/UDP.
- **No IPv6 extension headers.** Parser handles the fixed 40-byte IPv6
  header only.  Extension headers will cause incorrect L4 offset.
- **RSS is IPv4-only.** IPv6 addresses are truncated to the low 32
  bits, producing poor hash distribution for v6 traffic.
- **EP-ISA shadow buffer is 256 bytes.** Programs cannot read beyond
  byte 255 of a frame.
- **Flow table eviction is degenerate.** Full set → way 0 replaced
  unconditionally.

## Testing

### Simulation (VUnit, `make check-eth`)

~45 testbenches in `tests/vunit/`, covering every module:

| Area            | Key testbenches                                    |
|-----------------|----------------------------------------------------|
| MAC             | tb_eth_crc32, tb_eth_mac_rx, tb_eth_mac_tx         |
| Parsing         | tb_eth_parser (IPv4/IPv6/VLAN/ARP)                 |
| Classification  | tb_eth_rss, tb_eth_flow_table                      |
| DMA             | tb_eth_rx_ring, tb_eth_tx_ring                     |
| EP-ISA          | tb_ep_isa_alu, tb_ep_isa_core, tb_ep_isa_limits    |
| EPP             | tb_epp_csr_rw, tb_epp_mbox_cmds, tb_epp_mdio_rw   |
| Integration     | tb_eth_e2e, tb_eth_e2e_advanced                    |

All testbenches use poll-based completion checking (tolerant of pipeline
depth changes).

### FPGA Harnesses (`boards/ecp5/`, `make docker-eth-test-ecp5`)

Progressive integration tests on ECP5-5G-EVN:

| Phase | Harness            | What it proves                         |
|-------|--------------------|----------------------------------------|
| 1     | eth_crc_test       | CRC32 standalone                       |
| 2     | eth_tx_test        | MAC TX                                 |
| 3     | eth_loopback_test  | MAC RX+TX loopback                     |
| 4     | eth_parser_test    | Parser on real frames                  |
| 5     | eth_megatest       | VLAN + checksum regression             |
| 10    | eth_txring_test    | TX ring DMA                            |
| 11    | eth_rxring_test    | RX ring DMA                            |
| 12    | eth_nic_megatest   | Full NIC: regs, TX+RX, completions, stats, coalescing |
| 13    | eth_stress_test    | Stress, error injection, IRQ           |
| 14    | eth_episa_test     | EP-ISA standalone                      |
| 15    | eth_epp_test       | EPP -> EP-ISA chain                    |

LED protocol: D12 = heartbeat (PLL locked), D11-D5 = test progress.
Knight rider on D11-D5 = all tests passed.

```bash
make docker-eth-test-ecp5 ETH_TEST=eth_nic_megatest
make program-eth-test
```

## Build

```bash
make lint-eth          # Syntax check
make check-eth         # Full simulation suite
make fast              # Quick gate (all groups)
```

Source order is defined in `sources.mk`.  Packages first, then
modules in dependency order, `eth_top.vhd` last.
