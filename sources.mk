# SPDX-FileCopyrightText: 2026 CoreTensor Inc.
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Ethernet NIC RTL sources
ifndef ETH_SOURCES_MK
ETH_SOURCES_MK := 1
# Self-locating: paths below are relative to this file's directory,
# so an integration repo can include it from a submodule.
ETH_DIR := $(patsubst %/,%,$(dir $(lastword $(MAKEFILE_LIST))))

ETH_PKGS := $(ETH_DIR)/rtl/eth_pkg.vhd \
            $(ETH_DIR)/rtl/eth_regs_pkg.vhd \
            $(ETH_DIR)/rtl/pci_eth_pkg.vhd \
            $(ETH_DIR)/rtl/ep_isa_pkg.vhd \
            $(ETH_DIR)/rtl/epp_isa_pkg.vhd \
            $(ETH_DIR)/rtl/epp_dmem_pkg.vhd \
            $(ETH_DIR)/rtl/epp_ucode_pkg.vhd

ETH_SRCS := $(ETH_DIR)/rtl/eth_crc32.vhd \
            $(ETH_DIR)/rtl/eth_async_fifo.vhd \
            $(ETH_DIR)/rtl/eth_mac_rx.vhd \
            $(ETH_DIR)/rtl/eth_mac_tx.vhd \
            $(ETH_DIR)/rtl/eth_rgmii_if.vhd \
            $(ETH_DIR)/rtl/eth_sgmii_if.vhd \
            $(ETH_DIR)/rtl/eth_phy_wrap.vhd \
            $(ETH_DIR)/rtl/eth_parser.vhd \
            $(ETH_DIR)/rtl/eth_rss.vhd \
            $(ETH_DIR)/rtl/eth_regs.vhd \
            $(ETH_DIR)/rtl/eth_irq_coal.vhd \
            $(ETH_DIR)/rtl/eth_pkt_buf_rx.vhd \
            $(ETH_DIR)/rtl/eth_stats.vhd \
            $(ETH_DIR)/rtl/eth_rx_ring.vhd \
            $(ETH_DIR)/rtl/eth_tx_ring.vhd \
            $(ETH_DIR)/rtl/eth_axi_mux_2to1.vhd \
            $(ETH_DIR)/rtl/eth_flow_table.vhd \
            $(ETH_DIR)/rtl/eth_rx_pipe.vhd \
            $(ETH_DIR)/rtl/eth_tx_pipe.vhd \
            $(ETH_DIR)/rtl/ep_isa_alu.vhd \
            $(ETH_DIR)/rtl/ep_isa_decode.vhd \
            $(ETH_DIR)/rtl/ep_isa_map.vhd \
            $(ETH_DIR)/rtl/ep_isa_core.vhd \
            $(ETH_DIR)/rtl/epp_core.vhd \
            $(ETH_DIR)/rtl/eth_mdio.vhd \
            $(ETH_DIR)/rtl/eth_mailbox.vhd \
            $(ETH_DIR)/rtl/eth_top.vhd
endif
