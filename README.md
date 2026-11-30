<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# Gigabit Ethernet controller

This VHDL-2008 NIC connects an Ethernet MAC to host memory for the CoreTensor
open-source PC. The i686 SoC instantiates it as a PCI function behind its
on-chip transaction-level PCIe fabric. The core exposes configuration and BAR
register ports, a 128-bit AXI4 DMA master, and a separate interrupt message
port. A discrete card would need PCIe link and transaction logic around the
core. [i686 SoC integration](https://github.com/CoreTensor/soc/blob/main/rtl/pci_subsystem.vhd)

```mermaid
flowchart TB
    accTitle: Ethernet receive and transmit paths
    accDescr: Receive passes through the MAC, frame buffer and ring to host memory. Transmit moves from host memory through the ring, offloads and MAC to the PHY.
    subgraph RX["Receive"]
        direction LR
        RXPHY["Ethernet PHY"] --> RXB["MAC and frame buffer"] --> RXD["RX ring DMA"] --> RXH["Host memory"]
    end
    subgraph TX["Transmit"]
        direction LR
        TXH["Host memory"] --> TXD["TX ring DMA"] --> TXB["Offloads and MAC"] --> TXPHY["Ethernet PHY"]
    end
    RX ~~~ TX
```

| Feature | Current RTL |
| --- | --- |
| Frame handling | Byte-wide, store-and-forward RX and TX. RX checks FCS and accepts frames up to 2,048 bytes including FCS. TX generates FCS and interframe gap. Sustained RX is limited by the frame buffer's half-rate reads. |
| Host queues | One RX and one TX ring, 16 descriptors each, up to four scatter/gather segments per descriptor. The register map reserves space for eight rings in each direction. |
| Offload | TX can insert a VLAN tag and a descriptor-directed checksum. RX returns VLAN, checksum and hash metadata. The classifier computes a queue and an action, and delivery uses queue 0. |
| Link and policy | RGMII and SGMII adapter models, a Clause 22 MDIO master, and a mailbox to an embedded RV32I-subset processor. Platform integration supplies hardware-qualified PHY I/O. |
| Notifications | RX triggers MSI-X vector 0 or a legacy interrupt. The mailbox has a legacy interrupt path and a known MSI-X vector alias. |

See [DESIGN.md](DESIGN.md) for clocking, buffering, host descriptor ownership,
DMA and completion sequencing, and the design intent behind programmable RX
classification. See [BUGS.md](BUGS.md) for known frame handling and host
interface defects.

## Build and verify

```sh
git clone https://github.com/CoreTensor/eth.git
cd eth
make setup
make check
make unit-test MODULE=eth_parser
```

The GHDL suite includes 44 self-checking testbenches, including descriptor
DMA and integrated RX/TX. The ECP5 harnesses exercise internal loopback
at a 24 MHz target clock. See [verification scope](DESIGN.md#verification-and-fpga-results)
for coverage and measured FPGA results. See [CONTRIBUTING.md](CONTRIBUTING.md)
for the development workflow.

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
