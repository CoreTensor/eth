-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_regs_pkg.vhd
-- Standard: VHDL-2008
-- Ethernet NIC BAR0/BAR2 register map: offsets, bitfields
-- Reference: design.md Section 1.3

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package eth_regs_pkg is

    ---------------------------------------------------------------------------
    -- BAR0 Memory Map (64 KiB)
    -- 0x0000 - 0x00FF: Global registers
    -- 0x0100 - 0x01FF: RSS registers
    -- 0x0200 - 0x02FF: Flow table registers
    -- 0x0300 - 0x03FF: EP-ISA / program registers
    -- 0x0400 - 0x04FF: Map registers
    -- 0x1000 - 0x11FF: RXQ registers (8 queues * 0x40)
    -- 0x2000 - 0x21FF: TXQ registers (8 queues * 0x40)
    -- 0x4000 - 0x40FF: MSI-X table (17 vectors * 16 bytes)
    -- 0x5000 - 0x50FF: MSI-X PBA
    -- 0x6000 - 0x6FFF: Statistics
    ---------------------------------------------------------------------------

    constant ETH_BAR0_SIZE      : natural := 65536; -- 64KB

    ---------------------------------------------------------------------------
    -- Global Registers (0x0000 - 0x00FF)
    ---------------------------------------------------------------------------
    constant ETH_REG_DEV_ID         : natural := 16#0000#;
    constant ETH_REG_DEV_VER        : natural := 16#0004#;
    constant ETH_REG_DEV_CTRL       : natural := 16#0008#;
    constant ETH_REG_DEV_STATUS     : natural := 16#000C#;
    constant ETH_REG_INT_CTRL       : natural := 16#0010#;
    constant ETH_REG_INT_STATUS     : natural := 16#0014#;
    constant ETH_REG_TIMER_CFG      : natural := 16#0018#;
    constant ETH_REG_MAC_ADDR_LO    : natural := 16#0020#;
    constant ETH_REG_MAC_ADDR_HI    : natural := 16#0024#;

    -- DEV_CTRL bits
    constant DCTRL_RESET        : natural := 0;
    constant DCTRL_ENABLE       : natural := 1;
    constant DCTRL_LOOPBACK     : natural := 2;

    -- DEV_STATUS bits
    constant DSTAT_LINK_UP      : natural := 0;
    constant DSTAT_SPEED_LO     : natural := 1;
    constant DSTAT_SPEED_HI     : natural := 2;
    constant DSTAT_FW_READY     : natural := 3;

    -- INT_CTRL bits
    constant ICTRL_GLOBAL_EN    : natural := 0;

    ---------------------------------------------------------------------------
    -- RSS Registers (0x0100 - 0x01FF)
    ---------------------------------------------------------------------------
    constant ETH_REG_RSS_CTRL       : natural := 16#0100#;
    constant ETH_REG_RSS_KEY_BASE   : natural := 16#0110#;  -- 40 bytes (10 DWORDs)
    constant ETH_REG_RSS_INDIR_BASE : natural := 16#0140#;  -- 32 entries (8 DWORDs, packed)

    -- RSS_CTRL bits
    constant RSS_CTRL_ENABLE    : natural := 0;
    constant RSS_CTRL_IPV4      : natural := 1;
    constant RSS_CTRL_IPV6      : natural := 2;
    constant RSS_CTRL_TCP       : natural := 3;
    constant RSS_CTRL_UDP       : natural := 4;

    ---------------------------------------------------------------------------
    -- Flow Table Registers (0x0200 - 0x02FF)
    ---------------------------------------------------------------------------
    constant ETH_REG_FLOW_CTRL      : natural := 16#0200#;
    constant ETH_REG_FLOW_CMD       : natural := 16#0210#;
    constant ETH_REG_FLOW_STATUS    : natural := 16#0214#;
    constant ETH_REG_FLOW_KV_BASE   : natural := 16#0220#;  -- key/value staging window

    -- FLOW_CTRL bits
    constant FLOW_CTRL_ENABLE       : natural := 0;
    constant FLOW_CTRL_DEF_ACT_LO   : natural := 4;
    constant FLOW_CTRL_DEF_ACT_HI   : natural := 7;

    -- FLOW_CMD fields
    constant FLOW_CMD_OP_LO         : natural := 0;
    constant FLOW_CMD_OP_HI         : natural := 3;
    constant FLOW_CMD_TABLE_LO      : natural := 4;
    constant FLOW_CMD_TABLE_HI      : natural := 7;
    constant FLOW_CMD_GO            : natural := 31;

    -- FLOW_CMD ops
    constant FLOW_OP_ADD            : std_logic_vector(3 downto 0) := x"1";
    constant FLOW_OP_DEL            : std_logic_vector(3 downto 0) := x"2";
    constant FLOW_OP_FLUSH          : std_logic_vector(3 downto 0) := x"3";

    -- FLOW_STATUS bits
    constant FLOW_STATUS_BUSY       : natural := 0;
    constant FLOW_STATUS_ERROR      : natural := 1;

    ---------------------------------------------------------------------------
    -- EP-ISA / Program Registers (0x0300 - 0x03FF)
    ---------------------------------------------------------------------------
    constant ETH_REG_PROG_CTRL      : natural := 16#0300#;
    constant ETH_REG_PROG_STATUS    : natural := 16#0304#;
    constant ETH_REG_PROG_LOAD_ADDR : natural := 16#0310#;
    constant ETH_REG_PROG_LOAD_LEN  : natural := 16#0314#;
    constant ETH_REG_PROG_LOAD_DB   : natural := 16#0318#;  -- doorbell

    -- PROG_CTRL bits
    constant PROG_CTRL_ENABLE       : natural := 0;
    constant PROG_CTRL_MAX_INSNS_LO : natural := 8;
    constant PROG_CTRL_MAX_INSNS_HI : natural := 17;

    ---------------------------------------------------------------------------
    -- Map Registers (0x0400 - 0x04FF)
    ---------------------------------------------------------------------------
    constant ETH_REG_MAP_CTRL       : natural := 16#0400#;
    constant ETH_REG_MAP_CMD        : natural := 16#0410#;
    constant ETH_REG_MAP_STATUS     : natural := 16#0414#;
    constant ETH_REG_MAP_WINDOW     : natural := 16#0420#;

    ---------------------------------------------------------------------------
    -- RXQ Registers (0x1000 + q * 0x40)
    ---------------------------------------------------------------------------
    constant ETH_RXQ_BASE           : natural := 16#1000#;
    constant ETH_RXQ_STRIDE         : natural := 16#0040#;

    constant RXQ_OFF_CTRL           : natural := 16#00#;
    constant RXQ_OFF_RING_BASE_LO   : natural := 16#04#;
    constant RXQ_OFF_RING_BASE_HI   : natural := 16#08#;
    constant RXQ_OFF_RING_SIZE      : natural := 16#0C#;
    constant RXQ_OFF_HEAD           : natural := 16#10#;
    constant RXQ_OFF_TAIL           : natural := 16#14#;
    constant RXQ_OFF_CPL_BASE_LO    : natural := 16#18#;
    constant RXQ_OFF_CPL_BASE_HI    : natural := 16#1C#;
    constant RXQ_OFF_CPL_SIZE       : natural := 16#20#;
    constant RXQ_OFF_CPL_HEAD       : natural := 16#24#;
    constant RXQ_OFF_CPL_TAIL       : natural := 16#28#;
    constant RXQ_OFF_IRQ_COAL       : natural := 16#2C#;

    ---------------------------------------------------------------------------
    -- TXQ Registers (0x2000 + q * 0x40)
    ---------------------------------------------------------------------------
    constant ETH_TXQ_BASE           : natural := 16#2000#;
    constant ETH_TXQ_STRIDE         : natural := 16#0040#;

    constant TXQ_OFF_CTRL           : natural := 16#00#;
    constant TXQ_OFF_RING_BASE_LO   : natural := 16#04#;
    constant TXQ_OFF_RING_BASE_HI   : natural := 16#08#;
    constant TXQ_OFF_RING_SIZE      : natural := 16#0C#;
    constant TXQ_OFF_HEAD           : natural := 16#10#;
    constant TXQ_OFF_TAIL           : natural := 16#14#;
    constant TXQ_OFF_CPL_BASE_LO    : natural := 16#18#;
    constant TXQ_OFF_CPL_BASE_HI    : natural := 16#1C#;
    constant TXQ_OFF_CPL_SIZE       : natural := 16#20#;
    constant TXQ_OFF_CPL_HEAD       : natural := 16#24#;
    constant TXQ_OFF_CPL_TAIL       : natural := 16#28#;
    constant TXQ_OFF_IRQ_COAL       : natural := 16#2C#;

    ---------------------------------------------------------------------------
    -- MSI-X Table and PBA Offsets (BAR0)
    ---------------------------------------------------------------------------
    constant ETH_MSIX_TABLE_OFF     : natural := 16#4000#;
    constant ETH_MSIX_PBA_OFF       : natural := 16#5000#;

    ---------------------------------------------------------------------------
    -- Statistics Registers (0x6000 - 0x6FFF)
    ---------------------------------------------------------------------------
    constant ETH_STATS_BASE         : natural := 16#6000#;
    constant STAT_OFF_TX_FRAMES     : natural := 16#00#;
    constant STAT_OFF_TX_BYTES_LO   : natural := 16#04#;
    constant STAT_OFF_TX_BYTES_HI   : natural := 16#08#;
    constant STAT_OFF_RX_FRAMES     : natural := 16#0C#;
    constant STAT_OFF_RX_BYTES_LO   : natural := 16#10#;
    constant STAT_OFF_RX_BYTES_HI   : natural := 16#14#;
    constant STAT_OFF_RX_ERRORS     : natural := 16#18#;
    constant STAT_OFF_TX_ERRORS     : natural := 16#1C#;
    constant STAT_OFF_RX_DROPS      : natural := 16#20#;
    constant STAT_OFF_RX_MULTICAST  : natural := 16#24#;
    constant STAT_OFF_RX_BROADCAST  : natural := 16#28#;

    ---------------------------------------------------------------------------
    -- BAR2 Memory Map (64 KiB) - Mailbox + Program/Map Upload
    ---------------------------------------------------------------------------
    constant ETH_BAR2_SIZE          : natural := 65536; -- 64KB

    constant ETH_BAR2_MBOX_CMD     : natural := 16#0000#;  -- command ring
    constant ETH_BAR2_MBOX_RESP    : natural := 16#1000#;  -- response ring
    constant ETH_BAR2_MBOX_DB      : natural := 16#2000#;  -- doorbell
    constant ETH_BAR2_PROG_WINDOW  : natural := 16#4000#;  -- program upload
    constant ETH_BAR2_MAP_WINDOW   : natural := 16#8000#;  -- map upload

    ---------------------------------------------------------------------------
    -- Utility Functions
    ---------------------------------------------------------------------------
    function rxq_reg_offset(qid : natural; reg_off : natural) return natural;
    function txq_reg_offset(qid : natural; reg_off : natural) return natural;

    function is_rxq_addr(addr : natural) return boolean;
    function is_txq_addr(addr : natural) return boolean;
    function get_rxq_id(addr : natural) return natural;
    function get_txq_id(addr : natural) return natural;
    function get_rxq_reg(addr : natural) return natural;
    function get_txq_reg(addr : natural) return natural;

    function is_msix_table_addr(addr : natural) return boolean;
    function is_msix_pba_addr(addr : natural) return boolean;
    function is_stats_addr(addr : natural) return boolean;

end package eth_regs_pkg;

package body eth_regs_pkg is

    function rxq_reg_offset(qid : natural; reg_off : natural) return natural is
    begin
        return ETH_RXQ_BASE + (qid * ETH_RXQ_STRIDE) + reg_off;
    end function;

    function txq_reg_offset(qid : natural; reg_off : natural) return natural is
    begin
        return ETH_TXQ_BASE + (qid * ETH_TXQ_STRIDE) + reg_off;
    end function;

    function is_rxq_addr(addr : natural) return boolean is
    begin
        return addr >= ETH_RXQ_BASE and
               addr < (ETH_RXQ_BASE + 8 * ETH_RXQ_STRIDE);
    end function;

    function is_txq_addr(addr : natural) return boolean is
    begin
        return addr >= ETH_TXQ_BASE and
               addr < (ETH_TXQ_BASE + 8 * ETH_TXQ_STRIDE);
    end function;

    function get_rxq_id(addr : natural) return natural is
    begin
        return (addr - ETH_RXQ_BASE) / ETH_RXQ_STRIDE;
    end function;

    function get_txq_id(addr : natural) return natural is
    begin
        return (addr - ETH_TXQ_BASE) / ETH_TXQ_STRIDE;
    end function;

    function get_rxq_reg(addr : natural) return natural is
    begin
        return (addr - ETH_RXQ_BASE) mod ETH_RXQ_STRIDE;
    end function;

    function get_txq_reg(addr : natural) return natural is
    begin
        return (addr - ETH_TXQ_BASE) mod ETH_TXQ_STRIDE;
    end function;

    function is_msix_table_addr(addr : natural) return boolean is
    begin
        return addr >= ETH_MSIX_TABLE_OFF and
               addr < (ETH_MSIX_TABLE_OFF + 17 * 16);
    end function;

    function is_msix_pba_addr(addr : natural) return boolean is
    begin
        return addr >= ETH_MSIX_PBA_OFF and
               addr < (ETH_MSIX_PBA_OFF + 4);
    end function;

    function is_stats_addr(addr : natural) return boolean is
    begin
        return addr >= ETH_STATS_BASE and
               addr < (ETH_STATS_BASE + 16#100#);
    end function;

end package body eth_regs_pkg;
