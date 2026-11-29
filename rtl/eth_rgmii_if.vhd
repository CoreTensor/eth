-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_rgmii_if.vhd
-- Standard: VHDL-2008
-- RGMII interface adapter (behavioral DDR for simulation)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_rgmii_if is
    port (
        clk_125       : in  std_logic;
        rst           : in  std_logic;

        -- RGMII wire-side
        rgmii_tx      : out rgmii_pins_tx_t;
        rgmii_rx      : in  rgmii_pins_rx_t;

        -- Generic PHY interface (internal)
        phy_tx_data   : in  std_logic_vector(7 downto 0);
        phy_tx_valid  : in  std_logic;
        phy_rx_data   : out std_logic_vector(7 downto 0);
        phy_rx_valid  : out std_logic;
        phy_rx_error  : out std_logic
    );
end entity eth_rgmii_if;

architecture rtl of eth_rgmii_if is

    -- TX registered data
    signal tx_data_r  : std_logic_vector(7 downto 0) := (others => '0');
    signal tx_valid_r : std_logic := '0';

    -- RX DDR capture (rgmii_rxc domain)
    signal rx_nib_lo  : std_logic_vector(3 downto 0) := (others => '0');
    signal rx_ctl_lo  : std_logic := '0';

    -- Assembled byte holding register (rgmii_rxc domain, written on falling edge)
    signal rx_byte_r  : std_logic_vector(7 downto 0) := (others => '0');
    signal rx_valid_r : std_logic := '0';
    signal rx_error_r : std_logic := '0';

    -- CDC synchronizer stage 1 (clk_125 domain, first FF — may be metastable)
    signal rx_byte_s1  : std_logic_vector(7 downto 0) := (others => '0');
    signal rx_valid_s1 : std_logic := '0';
    signal rx_error_s1 : std_logic := '0';

begin

    ---------------------------------------------------------------------------
    -- TX Path: split 8-bit data into DDR 4-bit nibbles
    ---------------------------------------------------------------------------

    -- Register TX data on system clock rising edge
    p_tx_reg : process(clk_125)
    begin
        if rising_edge(clk_125) then
            if rst = '1' then
                tx_data_r  <= (others => '0');
                tx_valid_r <= '0';
            else
                tx_data_r  <= phy_tx_data;
                tx_valid_r <= phy_tx_valid;
            end if;
        end if;
    end process;

    -- TX clock mirrors system clock (RGMII spec: TXC aligned with data)
    rgmii_tx.txc <= clk_125;

    -- Behavioral DDR TX: low nibble on rising edge, high nibble on falling edge
    -- In simulation we model DDR by driving from both edges
    p_tx_ddr : process(clk_125)
    begin
        if rising_edge(clk_125) then
            -- Rising edge: drive low nibble (bits 3:0)
            rgmii_tx.txd    <= tx_data_r(3 downto 0);
            rgmii_tx.tx_ctl <= tx_valid_r;
        elsif falling_edge(clk_125) then
            -- Falling edge: drive high nibble (bits 7:4)
            rgmii_tx.txd    <= tx_data_r(7 downto 4);
            -- RGMII tx_ctl falling = valid XOR error; for TX no error, same as valid
            rgmii_tx.tx_ctl <= tx_valid_r;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- RX Path: combine DDR 4-bit nibbles into 8-bit data
    ---------------------------------------------------------------------------

    -- Behavioral DDR RX: sample on both edges of rxc.
    -- Rising edge captures the low nibble + ctl into temporaries.
    -- Falling edge captures the high nibble + ctl and assembles the
    -- full byte into a holding register (rx_byte_r) that is stable
    -- for an entire rgmii_rxc period -- long enough for clk_125 to
    -- sample reliably regardless of phase offset.
    p_rx_ddr : process(rgmii_rx.rxc)
    begin
        if rising_edge(rgmii_rx.rxc) then
            -- Rising edge: capture low nibble + ctl
            rx_nib_lo <= rgmii_rx.rxd;
            rx_ctl_lo <= rgmii_rx.rx_ctl;
        elsif falling_edge(rgmii_rx.rxc) then
            -- Falling edge: capture high nibble, assemble full byte
            rx_byte_r  <= rgmii_rx.rxd & rx_nib_lo;
            -- RGMII: valid = ctl_rising, error = ctl_rising XOR ctl_falling
            rx_valid_r <= rx_ctl_lo;
            rx_error_r <= rx_ctl_lo xor rgmii_rx.rx_ctl;
        end if;
    end process;

    -- 2-stage CDC synchronizer from rgmii_rxc domain into clk_125 domain.
    -- Stage 1 captures the raw crossing signals (may go metastable).
    -- Stage 2 resolves any metastability and drives the PHY outputs.
    p_rx_cdc : process(clk_125)
    begin
        if rising_edge(clk_125) then
            if rst = '1' then
                -- Stage 1
                rx_byte_s1   <= (others => '0');
                rx_valid_s1  <= '0';
                rx_error_s1  <= '0';
                -- Stage 2 (outputs)
                phy_rx_data  <= (others => '0');
                phy_rx_valid <= '0';
                phy_rx_error <= '0';
            else
                -- Stage 1: sample from rgmii_rxc domain (may be metastable)
                rx_byte_s1   <= rx_byte_r;
                rx_valid_s1  <= rx_valid_r;
                rx_error_s1  <= rx_error_r;
                -- Stage 2: resolved — safe for system clock domain use
                phy_rx_data  <= rx_byte_s1;
                phy_rx_valid <= rx_valid_s1;
                phy_rx_error <= rx_error_s1;
            end if;
        end if;
    end process;

end architecture rtl;
