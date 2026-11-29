-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_mac_rx.vhd
-- Standard: VHDL-2008
-- Ethernet MAC receive path
-- Preamble/SFD detect, frame extract, FCS check, length validation, VLAN detect

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_mac_rx is
    port (
        clk         : in  std_logic;
        rst         : in  std_logic;

        -- PHY interface (byte stream from PHY)
        phy_in      : in  eth_phy_if_rx_t;

        -- MAC output stream (to upper layers)
        rx_data     : out std_logic_vector(7 downto 0);
        rx_valid    : out std_logic;
        rx_last     : out std_logic;
        rx_error    : out std_logic;

        -- Side-channel outputs
        vlan_detect : out std_logic;
        vlan_tci    : out std_logic_vector(15 downto 0);
        frame_len   : out std_logic_vector(15 downto 0)  -- includes 4-byte FCS
    );
end entity eth_mac_rx;

architecture rtl of eth_mac_rx is

    type state_t is (ST_IDLE, ST_PREAMBLE, ST_DATA, ST_FCS, ST_DONE);
    signal state        : state_t := ST_IDLE;

    -- Preamble byte counter
    signal preamble_cnt : unsigned(2 downto 0) := (others => '0');

    -- Frame byte counter (counts data bytes output, excluding preamble/SFD)
    signal byte_cnt     : unsigned(15 downto 0) := (others => '0');

    -- Error tracking
    signal err_flag     : std_logic := '0';

    -- VLAN detection
    signal vlan_det_r   : std_logic := '0';
    signal vlan_tci_r   : std_logic_vector(15 downto 0) := (others => '0');
    signal etype_byte0  : std_logic_vector(7 downto 0) := (others => '0');

    -- Gap tolerance: tolerate short phy_valid gaps (e.g. BRAM pipeline in loopback)
    signal gap_cnt      : unsigned(2 downto 0) := (others => '0');

    -- CRC interface
    signal crc_init     : std_logic := '0';
    signal crc_din      : std_logic_vector(7 downto 0) := (others => '0');
    signal crc_dvalid   : std_logic := '0';
    signal crc_out      : std_logic_vector(31 downto 0);
    signal crc_match    : std_logic;

    -- Data pipeline: delay output by 5 bytes to strip 4-byte FCS and hold
    -- back the last data byte so it can be emitted with rx_last in ST_DONE.
    type fifo_data_t is array (0 to 7) of std_logic_vector(7 downto 0);
    signal fifo_data    : fifo_data_t := (others => (others => '0'));
    signal fifo_wr      : unsigned(2 downto 0) := (others => '0');
    signal fifo_rd      : unsigned(2 downto 0) := (others => '0');
    signal fifo_count   : unsigned(3 downto 0) := (others => '0');

    -- Internal output staging
    signal rx_data_i    : std_logic_vector(7 downto 0) := (others => '0');
    signal rx_valid_i   : std_logic := '0';
    signal rx_last_i    : std_logic := '0';
    signal rx_error_i   : std_logic := '0';

begin

    -- CRC32 instance for FCS validation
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
    rx_data  <= rx_data_i;
    rx_valid <= rx_valid_i;
    rx_last  <= rx_last_i;
    rx_error <= rx_error_i;

    vlan_detect <= vlan_det_r;
    vlan_tci    <= vlan_tci_r;
    frame_len   <= std_logic_vector(byte_cnt);  -- byte_cnt includes 4-byte FCS

    -- Main state machine
    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state       <= ST_IDLE;
                preamble_cnt <= (others => '0');
                byte_cnt    <= (others => '0');
                err_flag    <= '0';
                vlan_det_r  <= '0';
                vlan_tci_r  <= (others => '0');
                etype_byte0 <= (others => '0');
                crc_init    <= '0';
                crc_din     <= (others => '0');
                crc_dvalid  <= '0';
                fifo_wr     <= (others => '0');
                fifo_rd     <= (others => '0');
                fifo_count  <= (others => '0');
                gap_cnt     <= (others => '0');
                rx_data_i   <= (others => '0');
                rx_valid_i  <= '0';
                rx_last_i   <= '0';
                rx_error_i  <= '0';
            else
                -- Default: de-assert one-shot signals
                crc_init   <= '0';
                crc_dvalid <= '0';
                rx_valid_i <= '0';
                rx_last_i  <= '0';
                rx_error_i <= '0';

                case state is

                    when ST_IDLE =>
                        -- Wait for first preamble byte
                        preamble_cnt <= (others => '0');
                        byte_cnt     <= (others => '0');
                        err_flag     <= '0';
                        vlan_det_r   <= '0';
                        vlan_tci_r   <= (others => '0');
                        etype_byte0  <= (others => '0');

                        fifo_wr      <= (others => '0');
                        fifo_rd      <= (others => '0');
                        fifo_count   <= (others => '0');
                        gap_cnt      <= (others => '0');

                        if phy_in.valid = '1' then
                            if phy_in.data = ETH_PREAMBLE_BYTE then
                                preamble_cnt <= to_unsigned(1, 3);
                                state <= ST_PREAMBLE;
                            end if;
                            if phy_in.error = '1' then
                                err_flag <= '1';
                            end if;
                        end if;

                    when ST_PREAMBLE =>
                        -- Count preamble bytes (0x55), need at least a few
                        if phy_in.valid = '1' then
                            if phy_in.error = '1' then
                                err_flag <= '1';
                            end if;
                            if phy_in.data = ETH_PREAMBLE_BYTE then
                                if preamble_cnt < ETH_PREAMBLE_COUNT then
                                    preamble_cnt <= preamble_cnt + 1;
                                end if;
                            elsif phy_in.data = ETH_SFD_BYTE then
                                -- SFD detected; init CRC and go straight to data
                                crc_init <= '1';
                                state    <= ST_DATA;
                            else
                                -- Invalid byte during preamble
                                state <= ST_IDLE;
                            end if;
                        end if;

                    when ST_DATA =>
                        if phy_in.valid = '1' then
                            gap_cnt <= (others => '0');

                            if phy_in.error = '1' then
                                err_flag <= '1';
                            end if;

                            -- Feed byte to CRC engine
                            crc_din    <= phy_in.data;
                            crc_dvalid <= '1';

                            -- Write byte into FCS-stripping FIFO
                            fifo_data(to_integer(fifo_wr)) <= phy_in.data;
                            fifo_wr    <= fifo_wr + 1;
                            fifo_count <= fifo_count + 1;

                            -- Count all bytes (data + FCS) entering
                            byte_cnt <= byte_cnt + 1;

                            -- VLAN detection: check ethertype at byte positions 12-13
                            -- byte_cnt is the index of this byte (0-based, before increment)
                            if byte_cnt = ETH_ETYPE_OFFSET then
                                etype_byte0 <= phy_in.data;
                            end if;
                            if byte_cnt = ETH_ETYPE_OFFSET + 1 then
                                if etype_byte0 = ETYPE_VLAN(15 downto 8) and phy_in.data = ETYPE_VLAN(7 downto 0) then
                                    vlan_det_r <= '1';
                                end if;
                            end if;
                            -- Capture VLAN TCI at byte positions 14-15
                            if byte_cnt = ETH_VLAN_TCI_OFFSET and vlan_det_r = '1' then
                                vlan_tci_r(15 downto 8) <= phy_in.data;
                            end if;
                            if byte_cnt = ETH_VLAN_TCI_OFFSET + 1 and vlan_det_r = '1' then
                                vlan_tci_r(7 downto 0) <= phy_in.data;
                            end if;

                            -- Emit oldest byte when FIFO has 5+ entries.
                            -- This holds back 5 bytes: 4 FCS + 1 last data byte.
                            -- The held-back data byte is emitted in ST_DONE
                            -- with rx_valid + rx_last on the same beat.
                            if fifo_count >= ETH_FCS_BYTES + 1 then
                                rx_data_i  <= fifo_data(to_integer(fifo_rd));
                                rx_valid_i <= '1';
                                fifo_rd    <= fifo_rd + 1;
                                fifo_count <= fifo_count; -- +1 write, -1 read = net 0
                            end if;

                        else
                            -- Tolerate short phy_valid gaps (e.g. BRAM pipeline
                            -- in loopback).  Only declare frame end after 4
                            -- consecutive idle cycles.
                            if gap_cnt >= 3 then
                                state <= ST_FCS;
                            else
                                gap_cnt <= gap_cnt + 1;
                            end if;
                        end if;

                    when ST_FCS =>
                        -- Wait one cycle for CRC pipeline to settle.
                        -- The last byte was fed to the CRC on the previous edge;
                        -- crc_reg (and thus crc_match) updates during this edge.
                        state <= ST_DONE;

                    when ST_DONE =>
                        -- Emit last data byte with rx_valid + rx_last on same beat.
                        -- FIFO has 5 entries: 1 held-back data byte + 4 FCS bytes.
                        -- byte_cnt = total received (data + FCS); minimum 64.
                        rx_data_i  <= fifo_data(to_integer(fifo_rd));
                        rx_valid_i <= '1';
                        rx_last_i  <= '1';

                        if err_flag = '1' then
                            rx_error_i <= '1';
                        elsif crc_match = '0' then
                            rx_error_i <= '1';
                        elsif byte_cnt < ETH_MIN_PKT then
                            rx_error_i <= '1';
                        elsif byte_cnt > ETH_MAX_PKT then
                            rx_error_i <= '1';
                        else
                            rx_error_i <= '0';
                        end if;

                        state <= ST_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
