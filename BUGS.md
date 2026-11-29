<!--
SPDX-FileCopyrightText: 2026 CoreTensor Inc.
SPDX-License-Identifier: CERN-OHL-S-2.0
-->

# Known bugs

Open bugs only. The commit that fixes a bug deletes its entry; git history
records the fix.

## Suspected (found by code reading, not yet confirmed)

- **RUN_PROG with EP-ISA disabled hangs the RX pipe:** with
  `G_ENABLE_EPISA=false`, `episa_done` is tied '0', so a flow entry with
  `ACT_RUN_PROG` leaves `eth_rx_pipe` in `ST_WAIT_EPISA` forever.
- **MSI-X above 4 GB:** `msix_engine` (common) is driven with 32-bit
  addresses; the upper 32 bits of MSI-X message addresses are forced to 0.
