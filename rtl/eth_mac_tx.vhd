-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_mac_tx.vhd
-- Standard: VHDL-2008
-- Ethernet MAC transmit path
-- Preamble/SFD insert, FCS append, IFG enforcement

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_mac_tx is
    port (
        clk         : in  std_logic;
        rst         : in  std_logic;

        -- Frame input from upper layer
        -- Note: ready flows opposite direction, kept as separate port
        tx_data     : in  std_logic_vector(7 downto 0);
        tx_valid    : in  std_logic;
        tx_ready    : out std_logic;
        tx_last     : in  std_logic;

        -- PHY output (byte stream to PHY)
        phy_out     : out eth_phy_if_tx_t
    );
end entity eth_mac_tx;

architecture rtl of eth_mac_tx is

    type state_t is (ST_IDLE, ST_PREAMBLE, ST_SFD, ST_DATA, ST_FCS, ST_IFG);
    signal state        : state_t := ST_IDLE;

    -- Preamble byte counter (7 bytes of 0x55)
    signal preamble_cnt : unsigned(2 downto 0) := (others => '0');

    -- FCS byte counter (4 bytes)
    signal fcs_cnt      : unsigned(1 downto 0) := (others => '0');

    -- IFG counter (12 byte-times)
    signal ifg_cnt      : unsigned(3 downto 0) := (others => '0');

    -- CRC interface
    signal crc_init     : std_logic := '0';
    signal crc_din      : std_logic_vector(7 downto 0) := (others => '0');
    signal crc_dvalid   : std_logic := '0';
    signal crc_out      : std_logic_vector(31 downto 0);
    signal crc_match    : std_logic;

    -- Latched CRC value (complemented) for FCS emission
    signal crc_latched  : std_logic_vector(31 downto 0) := (others => '0');

    -- Last data byte saved for CRC look-ahead computation
    signal last_data_byte : std_logic_vector(7 downto 0) := (others => '0');

    -- Internal output signals
    signal phy_data_i   : std_logic_vector(7 downto 0) := (others => '0');
    signal phy_valid_i  : std_logic := '0';
    signal phy_last_i   : std_logic := '0';
    signal tx_ready_i   : std_logic := '0';

begin

    -- CRC32 instance for FCS generation
    u_crc : entity work.eth_crc32
        port map (
            clk        => clk,
            rst        => rst,
            data_in    => crc_din,
            data_valid => crc_dvalid,
            crc_init   => crc_init,
            crc_out    => crc_out,
            crc_match  => crc_match
        );

    -- Output assignments
    phy_out.data <= phy_data_i;
    phy_out.valid <= phy_valid_i;
    phy_out.last <= phy_last_i;
    tx_ready  <= tx_ready_i;

    -- Main state machine
    process(clk)
        variable crc_final : std_logic_vector(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state        <= ST_IDLE;
                preamble_cnt <= (others => '0');
                fcs_cnt      <= (others => '0');
                ifg_cnt      <= (others => '0');
                crc_init     <= '0';
                crc_din      <= (others => '0');
                crc_dvalid   <= '0';
                crc_latched  <= (others => '0');
                phy_data_i   <= (others => '0');
                phy_valid_i  <= '0';
                phy_last_i   <= '0';
                tx_ready_i   <= '0';
            else
                -- Defaults
                crc_init   <= '0';
                crc_dvalid <= '0';
                phy_valid_i <= '0';
                phy_last_i  <= '0';
                tx_ready_i  <= '0';

                case state is

                    when ST_IDLE =>
                        -- Wait for tx_valid to start a new frame
                        if tx_valid = '1' then
                            preamble_cnt <= to_unsigned(1, 3);
                            phy_data_i   <= ETH_PREAMBLE_BYTE;
                            phy_valid_i  <= '1';
                            -- Init CRC for upcoming data
                            crc_init <= '1';
                            state    <= ST_PREAMBLE;
                        end if;

                    when ST_PREAMBLE =>
                        -- Send 7 preamble bytes (0x55)
                        phy_data_i  <= ETH_PREAMBLE_BYTE;
                        phy_valid_i <= '1';

                        if preamble_cnt = ETH_PREAMBLE_COUNT - 1 then
                            -- All preamble bytes sent, send SFD next
                            state <= ST_SFD;
                        else
                            preamble_cnt <= preamble_cnt + 1;
                        end if;

                    when ST_SFD =>
                        -- Send SFD byte (0xD5)
                        phy_data_i  <= ETH_SFD_BYTE;
                        phy_valid_i <= '1';
                        -- Next cycle we start accepting data
                        tx_ready_i  <= '1';
                        state       <= ST_DATA;

                    when ST_DATA =>
                        -- Forward frame data bytes and feed to CRC
                        if tx_valid = '1' then
                            phy_data_i  <= tx_data;
                            phy_valid_i <= '1';
                            crc_din     <= tx_data;
                            crc_dvalid  <= '1';

                            if tx_last = '1' then
                                -- Save last byte for CRC look-ahead
                                last_data_byte <= tx_data;
                                tx_ready_i <= '0';
                                fcs_cnt    <= (others => '0');
                                state      <= ST_FCS;
                            else
                                tx_ready_i <= '1';
                            end if;
                        else
                            -- Keep ready asserted while waiting
                            tx_ready_i <= '1';
                        end if;

                    when ST_FCS =>
                        -- Append 4 FCS bytes (complemented CRC, little-endian)
                        -- At fcs_cnt=0, crc_out is stale by one byte (the CRC
                        -- module is processing the last data byte this same edge).
                        -- Use combinational look-ahead to get the correct final CRC.
                        if fcs_cnt = 0 then
                            -- crc_out = NOT crc_reg (missing last byte)
                            -- NOT crc_out = crc_reg; apply last byte; complement
                            crc_final   := not crc_next_byte(not crc_out, last_data_byte);
                            crc_latched <= crc_final;
                            phy_data_i  <= crc_final(7 downto 0);
                            phy_valid_i <= '1';
                            fcs_cnt     <= fcs_cnt + 1;
                        elsif fcs_cnt = 1 then
                            phy_data_i  <= crc_latched(15 downto 8);
                            phy_valid_i <= '1';
                            fcs_cnt     <= fcs_cnt + 1;
                        elsif fcs_cnt = 2 then
                            phy_data_i  <= crc_latched(23 downto 16);
                            phy_valid_i <= '1';
                            fcs_cnt     <= fcs_cnt + 1;
                        else
                            phy_data_i  <= crc_latched(31 downto 24);
                            phy_valid_i <= '1';
                            phy_last_i  <= '1';
                            ifg_cnt     <= (others => '0');
                            state       <= ST_IFG;
                        end if;

                    when ST_IFG =>
                        -- Inter-frame gap: 12 byte times of silence
                        phy_valid_i <= '0';
                        phy_data_i  <= (others => '0');

                        if ifg_cnt = ETH_IFG_BYTES - 1 then
                            state <= ST_IDLE;
                        else
                            ifg_cnt <= ifg_cnt + 1;
                        end if;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
