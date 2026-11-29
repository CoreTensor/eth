<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# Ethernet NIC design

A gigabit Ethernet NIC in VHDL-2008.  Full RX/TX data path from PHY to
DMA, with hardware packet classification, a programmable policy engine,
and firmware-driven link management.  Targets ECP5 (validated on
ECP5-5G-EVN at 24 MHz sys_clk) but is vendor-neutral RTL.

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
  program SRAM are eliminated.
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
              pci_cfg_msix      <-> PCI config space
              eth_mdio          <-> PHY MDIO bus
              eth_irq_coal      -> msix_engine -> AXI4-Lite MSI writes
              eth_stats         -> BAR0 counters
```

Everything is instantiated and wired in `eth_top.vhd`; `eth_parser` and
`eth_rss` are instantiated inside `eth_rx_pipe`.  `pci_cfg_msix` and
`msix_engine` come from the `common` submodule.  MSI-X message writes
leave on a separate AXI4-Lite master port (`msi_axi_out`), not through
the 128-bit DMA mux.

## Data Path

### RX

1. **PHY** byte stream enters `eth_phy_wrap` (RGMII or SGMII, selected by
   `G_PHY_TYPE` generic).  The RX byte stream always passes through a
   16-entry `eth_async_fifo` (8 data + 1 error bit) inside
   `eth_phy_wrap`; both of its ports are currently clocked by `clk_125`,
   so it is the designated CDC point should the PHY RX clock be
   separated.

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
| `ACT_MIRROR`     | Reserved (no effect)                        |
| `ACT_REDIRECT_TXQ` | Reserved (no effect)                     |
| `ACT_RUN_PROG`   | Invoke EP-ISA program for further classify  |
| `ACT_PUNT`       | Deliver to queue 0 (fallback / budget exceeded) |

## Register Map

**BAR0** (64 KB): device control, MAC address, RSS key/indirection, flow
table management, per-queue RXQ/TXQ config (base, size, head/tail,
completion ring, IRQ coalescing), MSI-X table/PBA, statistics.

**BAR2** (64 KB): mailbox command/response rings, doorbells, EP-ISA
program upload window, map update window.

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
`eth_top`, PHY, PCI config, mailbox, MDIO, EPP, EP-ISA or MSI-X).

| Resource       | Used    | Available | Utilization |
|----------------|---------|-----------|-------------|
| LUT4           | 9,482   | 83,640    | 11%         |
| Flip-flops     | 3,881   | 83,640    | 4%          |
| BRAM (DP16KD)  | 7       | 208       | 3%          |
| PLL (EHXPLLL)  | 1       | 4         | 25%         |

Fmax: 110 MHz routed (24 MHz constraint).

## Current Limitations

- **Single queue.** `eth_top` instantiates one RX ring and one TX ring
  (queue 0).  The register map defines 8 RXQ + 8 TXQ, but only the
  queue 0 control/base registers reach the rings, and ring size is
  fixed at `ETH_DEFAULT_RING_SIZE` (16 entries).
- **RX classification result is not applied.** `eth_rx_pipe` computes
  an RSS queue and a flow/EP-ISA action, but `eth_top` does not consume
  them: every received frame is delivered to RX queue 0, `ACT_DROP` and
  `ACT_PUNT` do not change delivery, and the completion mark field is
  always zero.
- **Interrupts.** Only MSI-X vectors 0 (RX queue 0) and 16 (mailbox)
  are driven.  `eth_irq_coal` thresholds are the constants
  `ETH_IRQ_PKT_THRESH` (1 packet) and `ETH_IRQ_TIMER_THRESH`; the
  per-queue IRQ_COAL registers are not wired.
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

### Simulation (`make check`)

44 self-checking testbenches in `tests/vunit/`, covering every module,
`eth_top`, MSI-X and PCI configuration:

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

All testbenches use poll-based completion checking (tolerant of pipeline
depth changes).

### FPGA Harnesses (`fpga/ecp5/`, `make docker-eth-test-ecp5`)

Self-checking LED harnesses for the ECP5-5G-EVN (24 MHz sys_clk from
`eth_pll_top.v`); harness source lists are in `fpga/ecp5/ecp5.mk`:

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
