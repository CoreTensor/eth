-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_regs.vhd
-- Standard: VHDL-2008
-- Ethernet NIC BAR0 register file (AXI4-Lite compatible, plain ports)
-- Reference: design.md Section 1.3

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.eth_pkg.all;
use work.eth_regs_pkg.all;

entity eth_regs is
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        -- Simple register interface (AXI4-Lite compatible)
        reg_bus      : in  reg_bus_t;
        reg_bus_rd   : out reg_bus_rd_t;
        reg_rd_valid : out std_logic;
        -- Global control outputs
        dev_ctrl     : out std_logic_vector(31 downto 0);
        mac_addr     : out std_logic_vector(47 downto 0);
        -- Global status inputs
        link_up      : in  std_logic;
        fw_ready     : in  std_logic;
        -- RSS config outputs
        rss_key      : out std_logic_vector(319 downto 0);
        rss_indir    : out std_logic_vector(255 downto 0);
        -- Interrupt control
        int_ctrl     : out std_logic_vector(31 downto 0);
        int_status   : in  std_logic_vector(31 downto 0);
        -- Per-queue RX config (simplified: just queue 0 for now)
        rxq0_ctrl    : out std_logic_vector(31 downto 0);
        rxq0_base_lo : out std_logic_vector(31 downto 0);
        rxq0_base_hi : out std_logic_vector(31 downto 0);
        -- Per-queue TX config (simplified: just queue 0 for now)
        txq0_ctrl    : out std_logic_vector(31 downto 0);
        txq0_base_lo : out std_logic_vector(31 downto 0);
        txq0_base_hi : out std_logic_vector(31 downto 0);
        -- Doorbell outputs (one-cycle pulses on TAIL register writes)
        rxq0_doorbell     : out std_logic;
        rxq0_doorbell_val : out std_logic_vector(15 downto 0);
        txq0_doorbell     : out std_logic;
        txq0_doorbell_val : out std_logic_vector(15 downto 0)
    );
end entity eth_regs;

architecture rtl of eth_regs is

    -- Hardcoded identification
    constant DEV_ID_VALUE  : std_logic_vector(31 downto 0) := x"12340200";
    constant DEV_VER_VALUE : std_logic_vector(31 downto 0) := x"00010000";

    -- R/W register storage
    signal reg_dev_ctrl    : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_int_ctrl    : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_mac_lo      : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_mac_hi      : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_rss_ctrl    : std_logic_vector(31 downto 0) := (others => '0');

    -- RSS key: 10 DWORDs (320 bits)
    type rss_key_array_t is array (0 to 9) of std_logic_vector(31 downto 0);
    signal reg_rss_key     : rss_key_array_t := (others => (others => '0'));

    -- RSS indirection table: 8 DWORDs (256 bits)
    type rss_indir_array_t is array (0 to 7) of std_logic_vector(31 downto 0);
    signal reg_rss_indir   : rss_indir_array_t := (others => (others => '0'));

    -- RXQ0 registers
    signal reg_rxq0_ctrl    : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_rxq0_base_lo : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_rxq0_base_hi : std_logic_vector(31 downto 0) := (others => '0');

    -- TXQ0 registers
    signal reg_txq0_ctrl    : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_txq0_base_lo : std_logic_vector(31 downto 0) := (others => '0');
    signal reg_txq0_base_hi : std_logic_vector(31 downto 0) := (others => '0');

    -- Read pipeline
    signal rd_data_r       : std_logic_vector(31 downto 0) := (others => '0');
    signal rd_valid_r      : std_logic := '0';

    -- Doorbell registers
    signal rxq0_db_r       : std_logic := '0';
    signal rxq0_db_val_r   : std_logic_vector(15 downto 0) := (others => '0');
    signal txq0_db_r       : std_logic := '0';
    signal txq0_db_val_r   : std_logic_vector(15 downto 0) := (others => '0');

begin

    -- Output assignments
    dev_ctrl     <= reg_dev_ctrl;
    int_ctrl     <= reg_int_ctrl;
    mac_addr     <= reg_mac_hi(15 downto 0) & reg_mac_lo;
    rxq0_ctrl    <= reg_rxq0_ctrl;
    rxq0_base_lo <= reg_rxq0_base_lo;
    rxq0_base_hi <= reg_rxq0_base_hi;
    txq0_ctrl    <= reg_txq0_ctrl;
    txq0_base_lo <= reg_txq0_base_lo;
    txq0_base_hi <= reg_txq0_base_hi;

    reg_bus_rd.rdata <= rd_data_r;
    reg_rd_valid     <= rd_valid_r;

    rxq0_doorbell     <= rxq0_db_r;
    rxq0_doorbell_val <= rxq0_db_val_r;
    txq0_doorbell     <= txq0_db_r;
    txq0_doorbell_val <= txq0_db_val_r;

    -- Pack RSS key array into output vector
    gen_rss_key: for i in 0 to 9 generate
        rss_key(i * 32 + 31 downto i * 32) <= reg_rss_key(i);
    end generate;

    -- Pack RSS indirection array into output vector
    gen_rss_indir: for i in 0 to 7 generate
        rss_indir(i * 32 + 31 downto i * 32) <= reg_rss_indir(i);
    end generate;

    -- Register read/write process
    process(clk)
        variable addr_v     : natural;
        variable rss_idx    : natural;
        variable indir_idx  : natural;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                reg_dev_ctrl    <= (others => '0');
                reg_int_ctrl    <= (others => '0');
                reg_mac_lo      <= (others => '0');
                reg_mac_hi      <= (others => '0');
                reg_rss_ctrl    <= (others => '0');
                reg_rss_key     <= (others => (others => '0'));
                reg_rss_indir   <= (others => (others => '0'));
                reg_rxq0_ctrl    <= (others => '0');
                reg_rxq0_base_lo <= (others => '0');
                reg_rxq0_base_hi <= (others => '0');
                reg_txq0_ctrl    <= (others => '0');
                reg_txq0_base_lo <= (others => '0');
                reg_txq0_base_hi <= (others => '0');
                rd_data_r       <= (others => '0');
                rd_valid_r      <= '0';
            else
                -- Default: clear read valid and doorbells
                rd_valid_r <= '0';
                rxq0_db_r  <= '0';
                txq0_db_r  <= '0';

                addr_v := to_integer(unsigned(reg_bus.addr));

                --------------------------------------------------------
                -- Write path
                --------------------------------------------------------
                if reg_bus.wen = '1' then
                    -- Check RSS key range: 0x0110..0x0134
                    if addr_v >= ETH_REG_RSS_KEY_BASE and
                       addr_v <= ETH_REG_RSS_KEY_BASE + 9 * 4 then
                        rss_idx := (addr_v - ETH_REG_RSS_KEY_BASE) / 4;
                        if rss_idx <= 9 then
                            reg_rss_key(rss_idx) <= reg_bus.wdata;
                        end if;

                    -- Check RSS indirection range: 0x0140..0x015C
                    elsif addr_v >= ETH_REG_RSS_INDIR_BASE and
                          addr_v <= ETH_REG_RSS_INDIR_BASE + 7 * 4 then
                        indir_idx := (addr_v - ETH_REG_RSS_INDIR_BASE) / 4;
                        if indir_idx <= 7 then
                            reg_rss_indir(indir_idx) <= reg_bus.wdata;
                        end if;

                    else
                        case addr_v is
                            when ETH_REG_DEV_CTRL =>
                                reg_dev_ctrl <= reg_bus.wdata;
                            when ETH_REG_INT_CTRL =>
                                reg_int_ctrl <= reg_bus.wdata;
                            when ETH_REG_MAC_ADDR_LO =>
                                reg_mac_lo <= reg_bus.wdata;
                            when ETH_REG_MAC_ADDR_HI =>
                                reg_mac_hi <= reg_bus.wdata;
                            when ETH_REG_RSS_CTRL =>
                                reg_rss_ctrl <= reg_bus.wdata;

                            -- RXQ0
                            when ETH_RXQ_BASE + RXQ_OFF_CTRL =>
                                reg_rxq0_ctrl <= reg_bus.wdata;
                            when ETH_RXQ_BASE + RXQ_OFF_RING_BASE_LO =>
                                reg_rxq0_base_lo <= reg_bus.wdata;
                            when ETH_RXQ_BASE + RXQ_OFF_RING_BASE_HI =>
                                reg_rxq0_base_hi <= reg_bus.wdata;

                            -- RXQ0 TAIL doorbell
                            when ETH_RXQ_BASE + RXQ_OFF_TAIL =>
                                rxq0_db_r     <= '1';
                                rxq0_db_val_r <= reg_bus.wdata(15 downto 0);

                            -- TXQ0
                            when ETH_TXQ_BASE + TXQ_OFF_CTRL =>
                                reg_txq0_ctrl <= reg_bus.wdata;
                            when ETH_TXQ_BASE + TXQ_OFF_RING_BASE_LO =>
                                reg_txq0_base_lo <= reg_bus.wdata;
                            when ETH_TXQ_BASE + TXQ_OFF_RING_BASE_HI =>
                                reg_txq0_base_hi <= reg_bus.wdata;

                            -- TXQ0 TAIL doorbell
                            when ETH_TXQ_BASE + TXQ_OFF_TAIL =>
                                txq0_db_r     <= '1';
                                txq0_db_val_r <= reg_bus.wdata(15 downto 0);

                            when others =>
                                null; -- Ignore writes to read-only or undefined
                        end case;
                    end if;
                end if;

                --------------------------------------------------------
                -- Read path (one-cycle latency, rd_valid pulses)
                --------------------------------------------------------
                if reg_bus.ren = '1' then
                    rd_valid_r <= '1';

                    -- Check RSS key range
                    if addr_v >= ETH_REG_RSS_KEY_BASE and
                       addr_v <= ETH_REG_RSS_KEY_BASE + 9 * 4 then
                        rss_idx := (addr_v - ETH_REG_RSS_KEY_BASE) / 4;
                        if rss_idx <= 9 then
                            rd_data_r <= reg_rss_key(rss_idx);
                        else
                            rd_data_r <= (others => '0');
                        end if;

                    -- Check RSS indirection range
                    elsif addr_v >= ETH_REG_RSS_INDIR_BASE and
                          addr_v <= ETH_REG_RSS_INDIR_BASE + 7 * 4 then
                        indir_idx := (addr_v - ETH_REG_RSS_INDIR_BASE) / 4;
                        if indir_idx <= 7 then
                            rd_data_r <= reg_rss_indir(indir_idx);
                        else
                            rd_data_r <= (others => '0');
                        end if;

                    else
                        case addr_v is
                            when ETH_REG_DEV_ID =>
                                rd_data_r <= DEV_ID_VALUE;
                            when ETH_REG_DEV_VER =>
                                rd_data_r <= DEV_VER_VALUE;
                            when ETH_REG_DEV_CTRL =>
                                rd_data_r <= reg_dev_ctrl;
                            when ETH_REG_DEV_STATUS =>
                                rd_data_r <= (others => '0');
                                rd_data_r(DSTAT_LINK_UP)  <= link_up;
                                rd_data_r(DSTAT_FW_READY) <= fw_ready;
                            when ETH_REG_INT_CTRL =>
                                rd_data_r <= reg_int_ctrl;
                            when ETH_REG_INT_STATUS =>
                                rd_data_r <= int_status;
                            when ETH_REG_MAC_ADDR_LO =>
                                rd_data_r <= reg_mac_lo;
                            when ETH_REG_MAC_ADDR_HI =>
                                rd_data_r <= reg_mac_hi;
                            when ETH_REG_RSS_CTRL =>
                                rd_data_r <= reg_rss_ctrl;

                            -- RXQ0
                            when ETH_RXQ_BASE + RXQ_OFF_CTRL =>
                                rd_data_r <= reg_rxq0_ctrl;
                            when ETH_RXQ_BASE + RXQ_OFF_RING_BASE_LO =>
                                rd_data_r <= reg_rxq0_base_lo;
                            when ETH_RXQ_BASE + RXQ_OFF_RING_BASE_HI =>
                                rd_data_r <= reg_rxq0_base_hi;

                            -- TXQ0
                            when ETH_TXQ_BASE + TXQ_OFF_CTRL =>
                                rd_data_r <= reg_txq0_ctrl;
                            when ETH_TXQ_BASE + TXQ_OFF_RING_BASE_LO =>
                                rd_data_r <= reg_txq0_base_lo;
                            when ETH_TXQ_BASE + TXQ_OFF_RING_BASE_HI =>
                                rd_data_r <= reg_txq0_base_hi;

                            when others =>
                                rd_data_r <= (others => '0');
                        end case;
                    end if;
                end if;

            end if;
        end if;
    end process;

end architecture rtl;
