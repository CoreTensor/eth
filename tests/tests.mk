# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Ethernet NIC test discovery
# Auto-discover ETH tests from tests/vunit/

ETH_TESTS_ALL := $(patsubst tests/vunit/tb_%.vhd,%,$(wildcard tests/vunit/tb_*.vhd))
ETH_TESTS_ENABLED := $(filter-out $(BROKEN_ETH) $(QUIRKS_ETH),$(ETH_TESTS_ALL))
