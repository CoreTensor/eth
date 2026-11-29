<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# CLAUDE.md

## Project Overview

eth: gigabit Ethernet NIC (MAC, parser/RSS/flow table, descriptor-ring DMA,
EP-ISA packet engine, EPP RV32I policy processor, PCIe function). See
README.md and DESIGN.md.

**Language constraint:** VHDL-2008 only (Verilog only for ECP5 PLL wrappers).

## Layout

```
rtl/            synthesizable sources
sim/            simulation-only models
tests/vunit/    tb_<module>.vhd testbenches (auto-discovered), skip lists in tests/skip.mk
fpga/ecp5/      ECP5 test harnesses, PLL wrapper, ecp5.mk targets
DESIGN.md       design notes
sources.mk      compile-order manifest (ETH_PKGS, ETH_SRCS)
eth.mk          project rules; Makefile: thin entry point
rtl-build/ common/   pinned submodules
```

## Build

```bash
make check                          # lint (--warn-error) + unit tests
make unit-test MODULE=eth_mac_rx    # one testbench
make check RTL_BUILD=../rtl-build COMMON=../common   # live dependency checkouts
```

## ECP5 FPGA

Always synthesize in Docker (`make docker-eth-test-ecp5 ETH_TEST=...`);
run long synthesis in the background and poll. After synthesis report
Fmax/LUTs/FFs/BRAMs, the bitstream path and its SHA256. The FPGA harness
targets currently fail to synthesize (see README, Known issue).

## Policies

- Known bugs are listed in BUGS.md. Record a bug you find but do not fix
  there; the commit that fixes a bug deletes its entry.
- If the test is correct, fix the RTL. Run `make check` before committing.
- Generic build changes go to rtl-build; shared packages to common.
- New files carry the SPDX header (copyright CoreTensor Inc.,
  license CERN-OHL-S-2.0).
