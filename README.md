<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# eth

Gigabit Ethernet NIC in VHDL-2008: full RX/TX data path from PHY to host
DMA, hardware packet classification (parser, RSS, flow table), a
programmable packet-processing engine (EP-ISA), and an embedded RV32I
policy processor (EPP) for link management, behind a PCIe function
interface (configuration space, BARs, MSI-X).

Byte-wide datapath, store-and-forward on both paths, 128-bit AXI4 DMA,
2048-byte maximum frame. Status: single RX/TX queue wired; the register map
defines 8+8 queues, and RSS computes a queue ID, but multi-queue dispatch is
not yet connected. Design details: [docs/architecture.md](docs/architecture.md).

## Blocks

| File | Entity / package | Purpose |
|---|---|---|
| `rtl/eth_top.vhd` | `eth_top` | NIC top level: instantiates and wires everything below |
| `rtl/eth_pkg.vhd`, `rtl/eth_regs_pkg.vhd` | packages | Core types/records; BAR0/BAR2 register map |
| `rtl/pci_eth_pkg.vhd` | `pci_eth_pkg` | PCIe IDs, class code, BARs for `pci_cfg_msix` |
| `rtl/eth_regs.vhd` | `eth_regs` | BAR0 register file (AXI4-Lite style ports) |
| `rtl/eth_mailbox.vhd` | `eth_mailbox` | BAR2 host/firmware command-response mailbox |
| `rtl/eth_mac_rx.vhd`, `eth_mac_tx.vhd` | MAC | RX: preamble/SFD detect, FCS check, length/VLAN; TX: preamble/SFD insert, FCS append, IFG |
| `rtl/eth_crc32.vhd` | `eth_crc32` | IEEE 802.3 CRC-32, byte at a time |
| `rtl/eth_phy_wrap.vhd`, `eth_rgmii_if.vhd`, `eth_sgmii_if.vhd` | PHY | RGMII/SGMII selection; behavioral DDR/PCS adapters for simulation |
| `rtl/eth_mdio.vhd` | `eth_mdio` | IEEE 802.3 clause 22 MDIO master |
| `rtl/eth_async_fifo.vhd` | `eth_async_fifo` | Gray-pointer async FIFO for clock-domain crossing |
| `rtl/eth_pkt_buf_rx.vhd` | `eth_pkt_buf_rx` | Ingress store-and-forward frame buffer |
| `rtl/eth_parser.vhd` | `eth_parser` | Streaming L2/L3/L4 parser, one byte per clock |
| `rtl/eth_rss.vhd` | `eth_rss` | Toeplitz hash over the IPv4 4-tuple (receive-side scaling) |
| `rtl/eth_flow_table.vhd` | `eth_flow_table` | 4-way set-associative exact-match flow table, 2-cycle lookup |
| `rtl/eth_rx_pipe.vhd` | `eth_rx_pipe` | RX sequencer: buffer → parser → RSS → flow table → queue select |
| `rtl/eth_tx_pipe.vhd` | `eth_tx_pipe` | TX store-and-forward with VLAN insertion and checksum offload |
| `rtl/eth_rx_ring.vhd`, `eth_tx_ring.vhd` | rings | Per-queue descriptor ring controllers; self-contained AXI4 burst masters |
| `rtl/eth_axi_mux_2to1.vhd` | `eth_axi_mux_2to1` | Transaction-level round-robin AXI4 2:1 mux |
| `rtl/eth_irq_coal.vhd` | `eth_irq_coal` | Per-queue interrupt coalescing |
| `rtl/eth_stats.vhd` | `eth_stats` | MIB statistics counters |
| `rtl/ep_isa_pkg.vhd`, `ep_isa_core.vhd`, `ep_isa_decode.vhd`, `ep_isa_alu.vhd`, `ep_isa_map.vhd` | EP-ISA | Optional (`G_ENABLE_EPISA`) bounded packet-processing engine: 64-bit instructions, decoder, ALU, hash-map storage |
| `rtl/epp_core.vhd`, `epp_isa_pkg.vhd`, `epp_dmem_pkg.vhd`, `epp_ucode_pkg.vhd` | EPP | Ethernet policy processor: RV32I subset + Ethernet extensions, firmware ROM and data memory |
| `sim/eth_phy_model.vhd` | `eth_phy_model` | Simulation-only PHY model: frame injection and capture (not used by the current tests) |
| `fpga/ecp5/eth_megatest.vhd`, `eth_nic_megatest.vhd`, `eth_pll_top.v` | FPGA harnesses | ECP5 LED-validation harnesses (MAC + parser; full NIC) and PLL wrapper |

`sources.mk` exports `ETH_PKGS` and `ETH_SRCS` (compile order, prefixed
with `$(ETH_DIR)`). Dependencies: `common` (AXI packages, MSI-X engine,
`pci_cfg_msix`, `rv32i_base_pkg`).

## Quick start

```sh
git clone https://github.com/CoreTensor/eth.git
cd eth
make setup        # pinned rtl-build and common submodules
make check        # lint (--warn-error) + 44 unit testbenches
make unit-test MODULE=eth_parser
```

Live dependency checkouts: `make check RTL_BUILD=../rtl-build COMMON=../common`.

FPGA (ECP5-5G EVN, Docker): `make docker-eth-test-ecp5 ETH_TEST=<harness>`,
then `make program-eth-test`. See `fpga/ecp5/ecp5.mk` for harness names.

## Tests

44 self-checking testbenches in `tests/vunit/` covering every block and
`eth_top`, plus PCI configuration (`tb_pci_eth_cfg`). Skip lists:
`tests/skip.mk`.

## Validation status

- Simulation (GHDL): all 44 testbenches pass.
- FPGA: the architecture notes record earlier LED validation on the
  ECP5-5G EVN at 24 MHz. **Known issue (inherited from g6):** the current
  FPGA harness targets do not synthesize. The `eth_megatest` source list
  lacks `safe_numeric_pkg`, and GHDL synthesis of `eth_rx_ring.vhd` fails
  for `eth_nic_megatest` ("cannot extract same variable part for dynamic
  slice"). Several harness names in `ecp5.mk` refer to files that no
  longer exist.
- Not silicon-validated.

## License

Copyright 2026 CoreTensor Inc.

This source describes Open Hardware and is licensed under the CERN-OHL-S v2
(CERN Open Hardware Licence Version 2 - Strongly Reciprocal). You may
redistribute and modify this source and make products using it under the
terms of the CERN-OHL-S v2 (https://cern.ch/cern-ohl). This source is
distributed WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF
MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A PARTICULAR PURPOSE.
Please see the CERN-OHL-S v2 for applicable conditions.

Source location: https://github.com/CoreTensor/eth

CoreTensor Inc. also offers alternative commercial licensing for
proprietary integration.

See [LICENSE](LICENSE).
