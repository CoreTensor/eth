-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_phy_wrap.vhd
-- Standard: VHDL-2008
-- PHY wrapper: muxes between RGMII and SGMII via generic

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_phy_wrap is
    generic (
        G_PHY_TYPE : string := "RGMII"  -- "RGMII" or "SGMII"
    );
    port (
        clk_125       : in  std_logic;
        rst           : in  std_logic;

        -- RGMII pins (active when G_PHY_TYPE = "RGMII")
        rgmii_tx      : out rgmii_pins_tx_t;
        rgmii_rx      : in  rgmii_pins_rx_t;

        -- SGMII pins (active when G_PHY_TYPE = "SGMII")
        sgmii_txp     : out std_logic;
        sgmii_rxp     : in  std_logic;

        -- Uniform internal interface
        mac_tx        : in  eth_phy_if_tx_t;
        mac_rx        : out eth_phy_if_rx_t;
        link_up       : out std_logic
    );
end entity eth_phy_wrap;

architecture rtl of eth_phy_wrap is

    -- Internal PHY-side signals
    signal phy_rx_data_i  : std_logic_vector(7 downto 0);
    signal phy_rx_valid_i : std_logic;
    signal phy_rx_error_i : std_logic;
    signal phy_rx_rec_i   : eth_phy_if_rx_t;

    -- CDC FIFO signals (RX path)
    signal fifo_wr_data   : std_logic_vector(8 downto 0);  -- 8 data + 1 error
    signal fifo_rd_data   : std_logic_vector(8 downto 0);
    signal fifo_wr_en     : std_logic;
    signal fifo_rd_en     : std_logic;
    signal fifo_rd_valid  : std_logic;
    signal fifo_full      : std_logic;
    signal fifo_empty     : std_logic;

begin

    ---------------------------------------------------------------------------
    -- RGMII PHY instantiation
    ---------------------------------------------------------------------------
    gen_rgmii : if G_PHY_TYPE = "RGMII" generate

        signal rgmii_link : std_logic := '1';

    begin

        u_rgmii : entity work.eth_rgmii_if
            port map (
                clk_125       => clk_125,
                rst           => rst,
                rgmii_tx      => rgmii_tx,
                rgmii_rx      => rgmii_rx,
                phy_tx_data   => mac_tx.data,
                phy_tx_valid  => mac_tx.valid,
                phy_rx_data   => phy_rx_data_i,
                phy_rx_valid  => phy_rx_valid_i,
                phy_rx_error  => phy_rx_error_i
            );

        -- RGMII link: assume up when not in reset (external PHY handles link)
        rgmii_link <= not rst;
        link_up    <= rgmii_link;

        -- Default unused SGMII outputs
        sgmii_txp <= '0';

    end generate gen_rgmii;

    ---------------------------------------------------------------------------
    -- SGMII PHY instantiation
    ---------------------------------------------------------------------------
    gen_sgmii : if G_PHY_TYPE = "SGMII" generate

        signal sgmii_link  : std_logic;
        signal sgmii_speed : std_logic_vector(1 downto 0);

    begin

        u_sgmii : entity work.eth_sgmii_if
            port map (
                clk_125       => clk_125,
                rst           => rst,
                sgmii_txp     => sgmii_txp,
                sgmii_rxp     => sgmii_rxp,
                phy_tx        => mac_tx,
                phy_rx        => phy_rx_rec_i,
                link_up       => sgmii_link,
                link_speed    => sgmii_speed
            );

        -- Unpack SGMII RX record into flat internal signals for CDC FIFO
        phy_rx_data_i  <= phy_rx_rec_i.data;
        phy_rx_valid_i <= phy_rx_rec_i.valid;
        phy_rx_error_i <= phy_rx_rec_i.error;

        link_up <= sgmii_link;

        -- Default unused RGMII outputs
        rgmii_tx <= RGMII_PINS_TX_INIT;

    end generate gen_sgmii;

    ---------------------------------------------------------------------------
    -- CDC FIFO on RX path (PHY rxc domain -> clk_125 domain)
    -- For RGMII the PHY provides rxc which may differ from clk_125.
    -- For SGMII we already run on clk_125, but the FIFO adds tolerance.
    ---------------------------------------------------------------------------
    fifo_wr_data <= phy_rx_error_i & phy_rx_data_i;
    fifo_wr_en   <= phy_rx_valid_i and not fifo_full;

    u_rx_cdc : entity work.eth_async_fifo
        generic map (
            G_DATA_WIDTH => 9,       -- 8 data + 1 error
            G_DEPTH_LOG2 => 4        -- 16 entries
        )
        port map (
            wr_clk  => clk_125,      -- PHY side (for RGMII could be rgmii_rxc)
            wr_rst  => rst,
            wr_en   => fifo_wr_en,
            wr_data => fifo_wr_data,
            wr_full => fifo_full,
            rd_clk  => clk_125,
            rd_rst  => rst,
            rd_en   => fifo_rd_en,
            rd_data => fifo_rd_data,
            rd_valid => fifo_rd_valid,
            rd_empty => fifo_empty
        );

    -- Read from FIFO whenever data is available
    fifo_rd_en <= not fifo_empty;

    -- Drive mac_rx directly from FIFO's registered outputs (rd_data and
    -- rd_valid are already 1-cycle registered inside eth_async_fifo, so
    -- these concurrent assignments are pure wiring -- no extra latency).
    mac_rx.data  <= fifo_rd_data(7 downto 0);
    mac_rx.valid <= fifo_rd_valid;
    mac_rx.last  <= '0';
    mac_rx.error <= fifo_rd_data(8);

end architecture rtl;
