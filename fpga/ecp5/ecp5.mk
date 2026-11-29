# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# eth FPGA targets for the Lattice ECP5-5G Evaluation Board.
# Device, tool and Docker settings come from rtl-build's mk/ecp5.mk;
# the board constraints (ecp5_evn.lpf) from $(ECP5_BOARD) =
# rtl-build/boards/ecp5.  This core's test harnesses and PLL wrapper
# live in $(ECP5) = fpga/ecp5.

ECP5 := fpga/ecp5
include $(RTL_BUILD_DIR)/mk/ecp5.mk

# Ethernet test harnesses (pure RTL, no CPU)
# Usage:
#   make docker-eth-test-ecp5 ETH_TEST=eth_megatest      — MAC + parser megatest
#   make docker-eth-test-ecp5 ETH_TEST=eth_nic_megatest  — NIC data-path megatest
#   make program-eth-test                                 — Program FPGA
# ---------------------------------------------------------------------------
ETH_TEST ?= eth_megatest

# Source list per harness
ETH_TEST_SRCS_eth_megatest := $(COMMON_DIR)/rtl/safe_numeric_pkg.vhd \
    rtl/eth_pkg.vhd rtl/eth_crc32.vhd \
    rtl/eth_mac_tx.vhd rtl/eth_mac_rx.vhd rtl/eth_parser.vhd
ETH_TEST_SRCS_eth_nic_megatest := rtl/eth_pkg.vhd rtl/eth_regs_pkg.vhd \
    $(COMMON_DIR)/rtl/safe_numeric_pkg.vhd $(COMMON_DIR)/rtl/axi4_pkg.vhd rtl/eth_crc32.vhd \
    rtl/eth_mac_tx.vhd rtl/eth_mac_rx.vhd \
    rtl/eth_parser.vhd rtl/eth_rss.vhd rtl/eth_flow_table.vhd \
    rtl/eth_pkt_buf_rx.vhd rtl/eth_rx_pipe.vhd \
    rtl/eth_tx_ring.vhd rtl/eth_tx_pipe.vhd \
    rtl/eth_rx_ring.vhd rtl/eth_axi_mux_2to1.vhd \
    rtl/eth_regs.vhd rtl/eth_stats.vhd rtl/eth_irq_coal.vhd \
    $(COMMON_DIR)/rtl/eth_bram_axi_slave.vhd

ETH_TEST_SRCS = $(ETH_TEST_SRCS_$(ETH_TEST)) $(ECP5)/$(ETH_TEST).vhd
ETH_TEST_ABS  = $(abspath $(ETH_TEST_SRCS))

eth-test-ecp5: $(ECP5)/eth_test.bit

$(ECP5)/eth_test.json: $(ETH_TEST_SRCS) $(ECP5)/eth_pll_top.v
	cd $(ECP5) && $(ECP5_GHDL_PFX) yosys -m ghdl -p \
	  "ghdl --std=08 $(ETH_TEST_ABS) -e $(ETH_TEST); \
	   rename $(ETH_TEST) eth_ecp5_core; \
	   read_verilog eth_pll_top.v; \
	   hierarchy -top eth_ecp5_top; \
	   synth_ecp5 -top eth_ecp5_top; stat; \
	   write_json eth_test.json"

$(ECP5)/eth_test.config: $(ECP5)/eth_test.json $(ECP5_BOARD)/ecp5_evn.lpf
	nextpnr-ecp5 $(ECP5_DEV) --package $(ECP5_PKG) \
	  --freq 24 --json $< --lpf $(ECP5_BOARD)/ecp5_evn.lpf --textcfg $@ \
	  2>&1 | tee $(ECP5)/eth_test_pnr.log

$(ECP5)/eth_test.bit: $(ECP5)/eth_test.config
	ecppack $< $@

program-eth-test: $(ECP5)/eth_test.bit
	openFPGALoader -b $(ECP5_BRD) $<

docker-eth-test-ecp5:
	$(ECP5_DOCKER_RUN) make eth-test-ecp5 $(ECP5_DOCKER_VARS) ETH_TEST=$(ETH_TEST)

# Convenience: synth + program
eth-test:
	$(MAKE) docker-eth-test-ecp5 ETH_TEST=$(ETH_TEST)
	$(MAKE) program-eth-test
