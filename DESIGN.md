<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# Ethernet controller design

The NIC decouples the PHY's byte stream from host-memory transactions with
store-and-forward buffers in both directions. RX makes a frame visible only
after MAC validation. TX gathers a frame before emission so the NIC can insert
a tag and update a checksum without relying on timely host-memory reads once
transmission starts. Each direction has one descriptor ring and can request
the shared AXI4 master independently.

```mermaid
flowchart TB
    accTitle: Ethernet controller datapath and host interfaces
    subgraph NIC["eth_top"]
        PHYRX["PHY adapter RX"]
        PHYTX["PHY adapter TX"]
        RXMAC["RX MAC and FCS check"]
        BUF["RX frame buffer, two read ports"]
        RXCLASS["Parser, RSS and flow lookup"]
        RXDMA["RX ring"]
        TXDMA["TX ring"]
        TXBUF["TX frame buffer and offloads"]
        TXMAC["TX MAC and FCS generation"]
        MUX["Transaction-level AXI4 arbiter"]
        PCI["PCI config, BAR0 and BAR2"]
        EPP["Mailbox firmware and MDIO"]
        IRQ["RX coalescer and MSI-X"]
        PHYRX --> RXMAC --> BUF
        BUF -->|Frame bytes| RXDMA
        BUF -->|Independent read| RXCLASS
        RXCLASS -->|Length and offload metadata| RXDMA
        RXDMA -->|Acknowledge result| RXCLASS
        TXDMA --> TXBUF --> TXMAC --> PHYTX
        RXDMA & TXDMA <--> MUX
        PCI -->|Ring bases and tail doorbells| RXDMA & TXDMA
        PCI <-->|Mailbox| EPP
        RXDMA -->|Frame completion| IRQ
        EPP -->|Mailbox response| IRQ
    end
    WIREIN["External PHY"] --> PHYRX
    PHYTX --> WIREOUT["External PHY"]
    MUX <-->|128-bit AXI4| MEM["Host memory"]
    IRQ --> HOSTIRQ["AXI4-Lite MSI-X writes or INTx"]
```

## Integration boundary and clocks

| Boundary | Contract |
| --- | --- |
| PCI configuration | Type 0 config space, BAR bases and enables, MSI-X and power management capabilities. The surrounding fabric drives the config strobes and routes BAR accesses. See the [SoC PCI subsystem](https://github.com/CoreTensor/soc/blob/main/rtl/pci_subsystem.vhd) for an integration example. |
| BAR access | Separate 32-bit data, 16-bit offset, read and write strobe ports for BAR0 and BAR2. |
| Host memory | One AXI4 master with 64-bit addresses and 128-bit data. A round-robin mux arbitrates RX and TX at transaction boundaries. MSI-X messages use a separate AXI4-Lite master. |
| PHY | RGMII DDR or SGMII selected by `G_PHY_TYPE`, with RGMII as the default. The included adapters are behavioral. Clause 22 MDIO has separate input, output and output-enable signals. |

The core has a single system `clk` and an asynchronous-assert,
synchronous-release reset. At one byte per clock, gigabit operation calls
for 125 MHz. This clock drives the wrapper's `clk_125` and RGMII TXC.
The RGMII adapter captures on PHY-supplied RXC and synchronizes into the
system clock. A 16-entry, nine-bit FIFO follows the adapter. Both FIFO ports
run on the system clock. The RGMII link indication follows reset release.

## Receive path

1. The MAC detects preamble and start-of-frame delimiter, then checks CRC-32
   and length. An eight-entry delay FIFO keeps the four FCS bytes out of the
   payload stream. Bad FCS, runts below 64 bytes and frames above 2,048 bytes
   are flagged on the last byte. These length bounds count FCS.
2. The RX buffer writes speculatively into a 2 KiB circular SRAM. Good
   end-of-frame commits a start pointer and length to each reader's
   32-entry metadata FIFO. A frame error rolls the write pointer back.
   Two SRAM copies permit independent classifier and DMA reads. The writer
   must preserve data until both readers have released it.
3. The classifier consumes the frame, parses it, computes a hash and looks
   up a flow. It holds a result valid until the ring acknowledges it. The
   ring consumes the matching payload through the second buffer port and
   writes length, checksum flags, RSS hash and VLAN TCI in the completion.
   The mark and queue fields are zero.
4. The ring can fetch a posted descriptor before a frame is ready. When
   classification completes, it writes the payload to up to four host
   segments. It writes a completion and advances its head, then
   acknowledges the classifier. This acknowledgement couples the metadata
   read to the DMA read and limits how far classification can run ahead.

The synchronous SRAM read ports re-prime after each accepted byte. Each
reader therefore sustains at most one byte every two clocks, or 500 Mb/s of
buffered bytes at 125 MHz before classification and DMA stalls. Because
the wire carries framing overhead as well, this figure describes the
internal read rate. Continuous gigabit ingress can overrun the buffer.
The wrap and metadata-capacity defects, duplicated first byte on queued
frames, and descriptor error paths that can desynchronize the readers are
tracked in [BUGS.md](BUGS.md).

### Classification and programmable policy

The parser extracts MAC addresses, EtherType, one VLAN tag, IP addresses
and TCP or UDP ports. Its IPv4 path assumes a 20-byte header and checks the
IPv4 and supported transport checksums. Its IPv6 path assumes the base
40-byte header and lacks IPv6 transport checksum accumulation. The result
follows the last byte by one to four cycles depending on checksum folding.

RSS computes a Toeplitz hash of a 96-bit tuple with two 32-bit addresses and
two 16-bit ports. It processes 32 tuple bits per cycle and returns a valid
result four cycles after request. The low five hash bits index 32
indirection entries, each yielding a three-bit queue. IPv6 contributes
only the low 32 bits of each address. The flow lookup uses the same tuple,
an XOR-folded set index and four ways compared in parallel. It takes two
cycles, defaults to 256 entries and replaces way 0 on insertion into a
full set. A second lookup port serves EP-ISA.

The action vocabulary reserves PASS for RSS delivery, DROP for discard,
MARK for a completion mark, and PUNT for queue 0 fallback. MIRROR and
REDIRECT_TXQ are reserved. RUN_PROG can invoke the optional packet engine
inside classification. The integrated ring uses queue 0 for all delivery
and ignores the resolved queue and disposition. BAR0 has no flow-programming
decode, and the mailbox ROM lacks flow commands, so the integrated table
stays empty.

EP-ISA is off by default (`G_ENABLE_EPISA`). When enabled it has 16
32-bit registers, 512 64-bit instructions, a 64-entry direct-mapped
key/value store, and a byte-addressed 256-byte packet shadow. The
instruction set includes arithmetic, branches, packet reads, map and flow
operations, eight internal counters and action return. `META_RD` currently
acts as a NOP. Execution is bounded to 512 instructions, eight map operations
and eight taken backward branches. Budget exhaustion yields PUNT.
Shadow-buffer timing and wrap defects prevent reliable reads of the
current frame. See [BUGS.md](BUGS.md).

## Transmit path

The TX ring fetches one descriptor at a time, reads up to four host
segments in 128-bit bursts, and serializes the beats into the 2 KiB TX
buffer. The offload fields select optional insertion of a four-byte VLAN
tag at the EtherType offset and a single one's-complement checksum.
`csum_start` sets the sum's start offset and `csum_off` selects the
writeback offset. The MAC emits preamble and start-of-frame delimiter,
generates FCS and enforces a 12-byte interframe gap. The host supplies any
padding needed for a minimum-length frame. An oversized descriptor can
wrap the staging buffer. See [BUGS.md](BUGS.md).

The ring starts completion when the TX pipe hands its last byte to the
MAC. This indicates completion of buffer handoff. FCS emission and
interframe gap are MAC work that follows.

## Host rings and interrupts

Each ring has a private 64-bit base and 16 entries. Host software writes
the descriptor and buffer contents before advancing the tail doorbell.
The device owns the head and processes descriptors while head and tail
differ and the queue is enabled. Software inspects the matching completion
before reclaiming the descriptor and its buffers.

| Host-memory region | Address for entry `i` | DMA transfer |
| --- | --- | --- |
| Descriptor array | `base + i * 64` | Four 128-bit beats |
| Completion array | `base + 16 * 64 + i * 32` | Two 128-bit beats |

RX uses DMA writes for payload. TX uses DMA reads for payload. Both
directions read descriptors and write completions. See [descriptor and
completion layouts](rtl/eth_pkg.vhd) and the [register definitions](rtl/eth_regs_pkg.vhd)
for bit encodings.

| Window | Current behavior |
| --- | --- |
| BAR0 `0x0000` and `0x0100` | Device control/status, interrupt status, MAC address, RSS key and indirection table. RSS and interrupt control fields are stored without controlling their respective engines. |
| BAR0 `0x0200`–`0x04FF` | Defined flow, program and map windows. The RTL leaves these windows unimplemented. |
| BAR0 `0x1000` and `0x2000` | Queue 0 RX and TX control, ring base and tail doorbell. The address map reserves eight queues per direction at a `0x40` stride. |
| BAR0 `0x4000` and `0x5000` | MSI-X table and pending bit array (PBA) locations. Vector 16 aliases vector 0, and PBA reads return zero. |
| BAR0 `0x6000`–`0x60FF` | Statistics counters. |
| BAR2 `0x0000`–`0x0018` | Mailbox opcode, parameter, doorbell, response status/data, acknowledge and status. Program and map upload windows are reserved. |

RX queue 0 feeds MSI-X vector 0 through a packet-count and timer
coalescer. Its thresholds are constants and the packet threshold is one.
The mailbox drives a request for vector 16, whose table entry is
unreachable. TX has no interrupt request wired to the top level. With
MSI-X disabled, the RX and mailbox sources drive legacy INTx. The current
function ignores PCI Bus Master Enable and INTx Disable and can only issue
MSI-X writes below 4 GiB. See [BUGS.md](BUGS.md).

### Link-management firmware

The Ethernet Policy Processor (EPP) is an RV32I-subset core with a fixed
256-word instruction ROM, 16 KiB of data memory and custom CSR, mailbox
and blocking MDIO operations. Its ROM polls BAR2 and handles SET_LINK,
GET_LINK, GET_MAC (low 32 bits), LOAD_PROG and GET_FW_VER. It leaves
MDIO and the flow-table CSRs unused. SET_LINK writes a CSR whose output
is unconnected at the top level, and LOAD_PROG fails to assert the
program-memory write strobe. See [firmware ROM](rtl/epp_ucode_pkg.vhd)
and [BUGS.md](BUGS.md).

## Verification and FPGA results

Run `make check` for warning-as-error analysis and 44 GHDL testbenches.
`tb_eth_top` and the `tb_eth_e2e*` benches exercise integrated paths.
The parser, rings, coalescer, MSI-X and embedded engines have component
tests. See [tests/vunit](tests/vunit) and [test skips](tests/skip.mk).

| ECP5-5G-EVN harness | Scope | Recorded result |
| --- | --- | --- |
| `eth_megatest` | MAC loopback and parsing, including VLAN and IP checksum cases | 1,454 LUT4, 189 MHz post-route Fmax |
| `eth_nic_megatest` | Internal RX/TX with BRAM-backed host memory, completions, statistics and coalescing. Instantiates the datapath directly with a four-entry flow table. | 9,052 LUT4, 3,881 FF, 7 DP16KD, 1 PLL, 110 MHz post-route Fmax |

Both results use a 24 MHz target. Historical on-board LED loopback
validation predates the repository split. The figures characterize the
harnesses and leave PHY timing, PCIe transport, sustained gigabit ingress
and silicon validation open.

```sh
make docker-eth-test-ecp5 ETH_TEST=eth_nic_megatest
make program-eth-test
```

The RX and TX frame SRAMs use synchronous-read inference patterns for ECP5
block RAM. The EP-ISA program and shadow memories use asynchronous reads.

## RTL entry points

Start at [eth_top](rtl/eth_top.vhd) for integration wiring. Use
[eth_pkg](rtl/eth_pkg.vhd) for the descriptor and completion ABI,
[eth_regs_pkg](rtl/eth_regs_pkg.vhd) for BAR definitions and
[sources.mk](sources.mk) for compile order (`ETH_PKGS`, `ETH_SRCS`).
The pinned [common dependency](common) supplies AXI definitions, PCI
configuration, MSI-X and the shared RV32I package.
