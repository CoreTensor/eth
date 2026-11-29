-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_sgmii_if.vhd
-- Standard: VHDL-2008
-- SGMII interface adapter (behavioral PCS for simulation)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_sgmii_if is
    port (
        clk_125       : in  std_logic;
        rst           : in  std_logic;

        -- SGMII serial
        sgmii_txp     : out std_logic;
        sgmii_rxp     : in  std_logic;

        -- Generic PHY interface (internal)
        phy_tx        : in  eth_phy_if_tx_t;
        phy_rx        : out eth_phy_if_rx_t;

        -- Link status
        link_up       : out std_logic;
        link_speed    : out std_logic_vector(1 downto 0)  -- "10" = 1G
    );
end entity eth_sgmii_if;

architecture rtl of eth_sgmii_if is

    ---------------------------------------------------------------------------
    -- Auto-negotiation state machine (simplified for simulation)
    ---------------------------------------------------------------------------
    type an_state_t is (AN_RESET, AN_WAIT, AN_DONE);
    signal an_state     : an_state_t := AN_RESET;
    signal an_timer     : natural range 0 to 31 := 0;
    constant AN_TIMEOUT : natural := 16;  -- cycles after reset

    signal link_up_i    : std_logic := '0';

    ---------------------------------------------------------------------------
    -- TX 8b/10b: simplified behavioral pass-through
    -- In a real design this would be a full 8b/10b encoder with running
    -- disparity. For simulation, we serialize 8 data bits framed by
    -- start='1' and stop='0' over 10 bit-periods, and drive sgmii_txp
    -- at the bit level.
    ---------------------------------------------------------------------------
    signal tx_shift     : std_logic_vector(9 downto 0) := (others => '0');
    signal tx_bit_cnt   : natural range 0 to 9 := 0;
    signal tx_busy      : std_logic := '0';
    signal tx_data_lat  : std_logic_vector(7 downto 0) := (others => '0');
    signal tx_valid_lat : std_logic := '0';

    ---------------------------------------------------------------------------
    -- RX 8b/10b: simplified behavioral deserializer
    -- Looks for start bit = '1', captures 8 data bits, expects stop bit = '0'.
    ---------------------------------------------------------------------------
    type rx_state_t is (RX_IDLE, RX_DATA, RX_STOP);
    signal rx_state     : rx_state_t := RX_IDLE;
    signal rx_shift     : std_logic_vector(7 downto 0) := (others => '0');
    signal rx_bit_cnt   : natural range 0 to 7 := 0;

begin

    ---------------------------------------------------------------------------
    -- Auto-negotiation (simplified)
    ---------------------------------------------------------------------------
    p_autoneg : process(clk_125)
    begin
        if rising_edge(clk_125) then
            if rst = '1' then
                an_state  <= AN_RESET;
                an_timer  <= 0;
                link_up_i <= '0';
            else
                case an_state is
                    when AN_RESET =>
                        an_timer  <= 0;
                        an_state  <= AN_WAIT;
                        link_up_i <= '0';

                    when AN_WAIT =>
                        if an_timer = AN_TIMEOUT then
                            an_state  <= AN_DONE;
                            link_up_i <= '1';
                        else
                            an_timer <= an_timer + 1;
                        end if;

                    when AN_DONE =>
                        link_up_i <= '1';
                end case;
            end if;
        end if;
    end process;

    link_up    <= link_up_i;
    link_speed <= "10";  -- 1G always

    ---------------------------------------------------------------------------
    -- TX path: 8b/10b encode (behavioral framing)
    -- Format: [start=1][D0][D1]...[D7][stop=0]  = 10 bits per byte
    ---------------------------------------------------------------------------
    p_tx : process(clk_125)
    begin
        if rising_edge(clk_125) then
            if rst = '1' then
                sgmii_txp   <= '0';
                tx_shift    <= (others => '0');
                tx_bit_cnt  <= 0;
                tx_busy     <= '0';
                tx_data_lat <= (others => '0');
                tx_valid_lat <= '0';
            else
                -- Latch incoming data
                tx_data_lat  <= phy_tx.data;
                tx_valid_lat <= phy_tx.valid;

                if tx_busy = '1' then
                    -- Shifting out bits
                    sgmii_txp <= tx_shift(9);
                    tx_shift  <= tx_shift(8 downto 0) & '0';
                    if tx_bit_cnt = 0 then
                        tx_busy <= '0';
                    else
                        tx_bit_cnt <= tx_bit_cnt - 1;
                    end if;
                elsif tx_valid_lat = '1' and link_up_i = '1' then
                    -- Load new frame: start(1) + 8 data bits + stop(0)
                    tx_shift   <= '1' & tx_data_lat & '0';
                    tx_bit_cnt <= 9;
                    tx_busy    <= '1';
                    sgmii_txp  <= '0';  -- idle during load; shift handles start bit
                else
                    sgmii_txp <= '0';  -- idle
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- RX path: 8b/10b decode (behavioral de-framing)
    -- Comma detect = rising edge on sgmii_rxp (start bit)
    ---------------------------------------------------------------------------
    p_rx : process(clk_125)
    begin
        if rising_edge(clk_125) then
            if rst = '1' then
                phy_rx.data  <= (others => '0');
                phy_rx.valid <= '0';
                phy_rx.last  <= '0';
                phy_rx.error <= '0';
                rx_state     <= RX_IDLE;
                rx_shift     <= (others => '0');
                rx_bit_cnt   <= 0;
            else
                -- Defaults
                phy_rx.valid <= '0';
                phy_rx.error <= '0';

                case rx_state is
                    when RX_IDLE =>
                        -- Wait for start bit (comma detect)
                        if sgmii_rxp = '1' and link_up_i = '1' then
                            rx_state   <= RX_DATA;
                            rx_bit_cnt <= 7;
                            rx_shift   <= (others => '0');
                        end if;

                    when RX_DATA =>
                        -- Shift in data bits MSB first
                        rx_shift(rx_bit_cnt) <= sgmii_rxp;
                        if rx_bit_cnt = 0 then
                            rx_state <= RX_STOP;
                        else
                            rx_bit_cnt <= rx_bit_cnt - 1;
                        end if;

                    when RX_STOP =>
                        -- Check stop bit (should be '0')
                        if sgmii_rxp = '0' then
                            phy_rx.data  <= rx_shift;
                            phy_rx.valid <= '1';
                            phy_rx.error <= '0';
                        else
                            -- Framing error
                            phy_rx.data  <= rx_shift;
                            phy_rx.valid <= '1';
                            phy_rx.error <= '1';
                        end if;
                        rx_state <= RX_IDLE;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;
