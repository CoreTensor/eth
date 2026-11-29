# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# eth FPGA targets for the Lattice ECP5-5G Evaluation Board.
# Extracted from g6 boards/ecp5/Makefile.inc.  Shared board files
# (constraints, common PLL wrappers, scripts) come from
# $(ECP5_BOARD) = rtl-build/boards/ecp5; this core's tops,
# firmware and PLLs live in $(ECP5) = fpga/ecp5.

ECP5 := fpga/ecp5
include $(RTL_BUILD_DIR)/mk/ecp5.mk

# Ethernet MAC test harnesses (pure RTL, no CPU)
# Usage:
#   make docker-eth-test-ecp5 ETH_TEST=eth_crc_test      — Phase 1: CRC32
#   make docker-eth-test-ecp5 ETH_TEST=eth_tx_test       — Phase 2: MAC TX
#   make docker-eth-test-ecp5 ETH_TEST=eth_loopback_test — Phase 3: Loopback
#   make docker-eth-test-ecp5 ETH_TEST=eth_parser_test   — Phase 4: Parser
#   make docker-eth-test-ecp5 ETH_TEST=eth_megatest      — Phase 5: Megatest
#   make docker-eth-test-ecp5 ETH_TEST=eth_nic_megatest  — Phase 12: Full NIC
#   make docker-eth-test-ecp5 ETH_TEST=eth_stress_test   — Phase 13: Stress/Error/IRQ
#   make docker-eth-test-ecp5 ETH_TEST=eth_episa_test    — Phase 14: EP-ISA standalone
#   make docker-eth-test-ecp5 ETH_TEST=eth_epp_test      — Phase 15: EPP→EP-ISA chain
#   make program-eth-test                                 — Program FPGA
# ---------------------------------------------------------------------------
ETH_TEST ?= eth_crc_test

# Minimal source list per test (build system selects what's needed)
ETH_TEST_SRCS_eth_crc_test := rtl/eth_pkg.vhd rtl/eth_crc32.vhd
ETH_TEST_SRCS_eth_tx_test := rtl/eth_pkg.vhd rtl/eth_crc32.vhd rtl/eth_mac_tx.vhd
ETH_TEST_SRCS_eth_loopback_test := rtl/eth_pkg.vhd rtl/eth_crc32.vhd \
    rtl/eth_mac_tx.vhd rtl/eth_mac_rx.vhd
ETH_TEST_SRCS_eth_parser_test := rtl/eth_pkg.vhd rtl/eth_crc32.vhd \
    rtl/eth_mac_tx.vhd rtl/eth_mac_rx.vhd rtl/eth_parser.vhd
ETH_TEST_SRCS_eth_megatest := rtl/eth_pkg.vhd rtl/eth_crc32.vhd \
    rtl/eth_mac_tx.vhd rtl/eth_mac_rx.vhd rtl/eth_parser.vhd
ETH_TEST_SRCS_eth_leaf_test := rtl/eth_pkg.vhd rtl/eth_rss.vhd \
    rtl/eth_flow_table.vhd rtl/eth_stats.vhd rtl/eth_irq_coal.vhd
ETH_TEST_SRCS_eth_regs_test := rtl/eth_pkg.vhd rtl/eth_regs_pkg.vhd \
    rtl/eth_regs.vhd rtl/eth_mdio.vhd rtl/eth_mailbox.vhd
ETH_TEST_SRCS_eth_dma_test := rtl/eth_pkg.vhd $(COMMON_DIR)/rtl/safe_numeric_pkg.vhd $(COMMON_DIR)/rtl/axi4_pkg.vhd \
    rtl/eth_async_fifo.vhd rtl/eth_axi_mux_2to1.vhd \
    $(COMMON_DIR)/rtl/eth_bram_axi_slave.vhd
ETH_TEST_SRCS_eth_rxpipe_test := rtl/eth_pkg.vhd rtl/eth_crc32.vhd \
    rtl/eth_mac_tx.vhd rtl/eth_mac_rx.vhd rtl/eth_parser.vhd \
    rtl/eth_rss.vhd rtl/eth_flow_table.vhd \
    rtl/eth_pkt_buf_rx.vhd rtl/eth_rx_pipe.vhd
ETH_TEST_SRCS_eth_txring_test := rtl/eth_pkg.vhd $(COMMON_DIR)/rtl/safe_numeric_pkg.vhd $(COMMON_DIR)/rtl/axi4_pkg.vhd \
    rtl/eth_crc32.vhd rtl/eth_mac_tx.vhd rtl/eth_mac_rx.vhd \
    rtl/eth_parser.vhd rtl/eth_tx_ring.vhd rtl/eth_tx_pipe.vhd \
    $(COMMON_DIR)/rtl/eth_bram_axi_slave.vhd
ETH_TEST_SRCS_eth_rxring_test := rtl/eth_pkg.vhd $(COMMON_DIR)/rtl/safe_numeric_pkg.vhd $(COMMON_DIR)/rtl/axi4_pkg.vhd \
    rtl/eth_crc32.vhd rtl/eth_mac_tx.vhd rtl/eth_mac_rx.vhd \
    rtl/eth_parser.vhd rtl/eth_rss.vhd rtl/eth_flow_table.vhd \
    rtl/eth_pkt_buf_rx.vhd rtl/eth_rx_pipe.vhd \
    rtl/eth_rx_ring.vhd $(COMMON_DIR)/rtl/eth_bram_axi_slave.vhd
ETH_TEST_SRCS_eth_nic_megatest := rtl/eth_pkg.vhd rtl/eth_regs_pkg.vhd \
    $(COMMON_DIR)/rtl/safe_numeric_pkg.vhd $(COMMON_DIR)/rtl/axi4_pkg.vhd rtl/eth_crc32.vhd \
    rtl/eth_mac_tx.vhd rtl/eth_mac_rx.vhd \
    rtl/eth_parser.vhd rtl/eth_rss.vhd rtl/eth_flow_table.vhd \
    rtl/eth_pkt_buf_rx.vhd rtl/eth_rx_pipe.vhd \
    rtl/eth_tx_ring.vhd rtl/eth_tx_pipe.vhd \
    rtl/eth_rx_ring.vhd rtl/eth_axi_mux_2to1.vhd \
    rtl/eth_regs.vhd rtl/eth_stats.vhd rtl/eth_irq_coal.vhd \
    $(COMMON_DIR)/rtl/eth_bram_axi_slave.vhd
ETH_TEST_SRCS_eth_stress_test := rtl/eth_pkg.vhd rtl/eth_regs_pkg.vhd \
    $(COMMON_DIR)/rtl/safe_numeric_pkg.vhd $(COMMON_DIR)/rtl/axi4_pkg.vhd rtl/eth_crc32.vhd \
    rtl/eth_mac_tx.vhd rtl/eth_mac_rx.vhd \
    rtl/eth_parser.vhd rtl/eth_rss.vhd rtl/eth_flow_table.vhd \
    rtl/eth_pkt_buf_rx.vhd rtl/eth_rx_pipe.vhd \
    rtl/eth_tx_ring.vhd rtl/eth_tx_pipe.vhd \
    rtl/eth_rx_ring.vhd rtl/eth_axi_mux_2to1.vhd \
    rtl/eth_regs.vhd rtl/eth_stats.vhd rtl/eth_irq_coal.vhd \
    $(COMMON_DIR)/rtl/eth_bram_axi_slave.vhd
ETH_TEST_SRCS_eth_episa_test := rtl/eth_pkg.vhd rtl/ep_isa_pkg.vhd \
    rtl/ep_isa_decode.vhd rtl/ep_isa_alu.vhd \
    rtl/ep_isa_core.vhd rtl/ep_isa_map.vhd
ETH_TEST_SRCS_eth_epp_test := rtl/eth_pkg.vhd rtl/ep_isa_pkg.vhd \
    $(COMMON_DIR)/rtl/rv32i_base_pkg.vhd rtl/epp_isa_pkg.vhd \
    rtl/epp_dmem_pkg.vhd rtl/epp_ucode_pkg.vhd \
    rtl/epp_core.vhd rtl/eth_mailbox.vhd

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
