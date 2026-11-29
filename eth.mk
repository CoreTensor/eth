# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Ethernet NIC build and test rules

CT_GROUP := eth

-include $(COMMON)/sources.mk
include sources.mk
include tests/skip.mk
include tests/tests.mk

ETH_VHDL_ALL := $(COMMON_PKGS) $(PCI_PKGS) $(PCI_RTL) \
                $(ETH_PKGS) $(ETH_SRCS)

$(eval $(call GROUP_RULES,eth,ETH,tests))

include fpga/ecp5/ecp5.mk

check: check-eth
lint: lint-eth
analyze: analyze-eth
unit-tests: unit-tests-eth

clean: clean-work clean-ecp5-board
	rm -f $(ECP5)/eth_test.json $(ECP5)/eth_test.config $(ECP5)/eth_test.bit $(ECP5)/eth_test_pnr.log
	rm -f $(ECP5)/*.cf $(ECP5)/*.o

help::
	@echo "eth targets:"
	@echo "  check                       Lint (--warn-error) + unit tests"
	@echo "  lint                        Lint only"
	@echo "  unit-tests                  Unit tests only"
	@echo "  docker-eth-test-ecp5 ETH_TEST=<harness>   Synthesize an FPGA test harness (Docker)"
	@echo "  program-eth-test            Program the FPGA"
	@echo "  eth-test ETH_TEST=<harness> Synthesize + program"
	@echo ""

.PHONY: check lint analyze unit-tests clean
