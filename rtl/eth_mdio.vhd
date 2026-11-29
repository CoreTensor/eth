-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_mdio.vhd
-- Standard: VHDL-2008
-- MDIO (Management Data Input/Output) master for IEEE 802.3 clause 22
-- PHY register access via serial management interface

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.eth_pkg.all;

entity eth_mdio is
    generic (
        G_CLK_DIV : positive := 50  -- MDC clock divider (system clk / G_CLK_DIV / 2)
    );
    port (
        clk         : in    std_logic;
        rst         : in    std_logic;
        -- Request interface (from epp_core)
        mdio_in     : in    mdio_req_t;
        mdio_out    : out   mdio_rsp_t;
        -- MDIO pins (directly to PHY)
        mdc         : out   std_logic;   -- Management data clock
        mdio_i      : in    std_logic;   -- MDIO input (directly from pad)
        mdio_o      : out   std_logic;   -- MDIO output (directly to pad)
        mdio_oe     : out   std_logic    -- MDIO output enable (active high, directly to pad)
    );
end entity eth_mdio;

architecture rtl of eth_mdio is

    -- State machine
    type state_t is (ST_IDLE, ST_RUNNING, ST_DONE);
    signal state : state_t := ST_IDLE;

    -- Latched request parameters
    signal wr_r      : std_logic := '0';
    signal phy_addr_r : std_logic_vector(4 downto 0) := (others => '0');
    signal reg_addr_r : std_logic_vector(4 downto 0) := (others => '0');
    signal wr_data_r  : std_logic_vector(15 downto 0) := (others => '0');

    -- MDC clock divider
    signal clk_cnt   : natural range 0 to 65535 := 0;
    signal mdc_r     : std_logic := '0';
    signal mdc_rise  : std_logic := '0';  -- pulse on rising edge of MDC
    signal mdc_fall  : std_logic := '0';  -- pulse on falling edge of MDC

    -- Bit counter: 0 to 63 across the 64-bit frame
    signal bit_cnt   : natural range 0 to 63 := 0;

    -- Read data shift register
    signal rd_shift  : std_logic_vector(15 downto 0) := (others => '0');

    -- MDIO output signals
    signal mdio_o_r  : std_logic := '1';
    signal mdio_oe_r : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Compute the MDIO output bit for a given bit position in the frame
    ---------------------------------------------------------------------------
    -- Frame layout (64 bits total):
    --   Bits  0-31: Preamble (all 1s)
    --   Bits 32-33: Start ("01")
    --   Bits 34-35: Opcode (read="10", write="01")
    --   Bits 36-40: PHY address MSB first
    --   Bits 41-45: REG address MSB first
    --   Bits 46-47: Turnaround
    --   Bits 48-63: Data MSB first
    ---------------------------------------------------------------------------
    function get_tx_bit(
        pos      : natural;
        is_write : std_logic;
        phy_a    : std_logic_vector(4 downto 0);
        reg_a    : std_logic_vector(4 downto 0);
        wr_d     : std_logic_vector(15 downto 0)
    ) return std_logic is
    begin
        if pos <= 31 then
            -- Preamble: all 1s
            return '1';
        elsif pos = 32 then
            -- Start bit 0: '0'
            return '0';
        elsif pos = 33 then
            -- Start bit 1: '1'
            return '1';
        elsif pos = 34 then
            -- Opcode bit 0: read='1', write='0'
            if is_write = '1' then
                return '0';
            else
                return '1';
            end if;
        elsif pos = 35 then
            -- Opcode bit 1: read='0', write='1'
            if is_write = '1' then
                return '1';
            else
                return '0';
            end if;
        elsif pos >= 36 and pos <= 40 then
            -- PHY address MSB first: bit 4 at pos 36, bit 0 at pos 40
            return phy_a(40 - pos);
        elsif pos >= 41 and pos <= 45 then
            -- REG address MSB first: bit 4 at pos 41, bit 0 at pos 45
            return reg_a(45 - pos);
        elsif pos = 46 then
            -- Turnaround bit 0: write='1', read=don't care (released)
            return '1';
        elsif pos = 47 then
            -- Turnaround bit 1: write='0', read=don't care (released)
            return '0';
        elsif pos >= 48 and pos <= 63 then
            -- Data MSB first: bit 15 at pos 48, bit 0 at pos 63
            return wr_d(63 - pos);
        else
            return '1';
        end if;
    end function;

    -- Return whether master should drive MDIO at a given bit position
    function get_tx_oe(
        pos      : natural;
        is_write : std_logic
    ) return std_logic is
    begin
        if pos <= 45 then
            -- Preamble, start, opcode, PHY addr, REG addr: master drives
            return '1';
        elsif pos <= 47 then
            -- Turnaround
            if is_write = '1' then
                return '1';  -- Write: master drives "10"
            else
                return '0';  -- Read: master releases, PHY takes over
            end if;
        elsif pos <= 63 then
            -- Data phase
            if is_write = '1' then
                return '1';  -- Write: master drives data
            else
                return '0';  -- Read: PHY drives data
            end if;
        else
            return '0';
        end if;
    end function;

begin

    -- Output assignments
    mdc     <= mdc_r;
    mdio_o  <= mdio_o_r;
    mdio_oe <= mdio_oe_r;

    ---------------------------------------------------------------------------
    -- Main process
    ---------------------------------------------------------------------------
    p_main : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state     <= ST_IDLE;
                mdc_r     <= '0';
                mdc_rise  <= '0';
                mdc_fall  <= '0';
                mdio_o_r  <= '1';
                mdio_oe_r <= '0';
                mdio_out.done    <= '0';
                mdio_out.rd_data <= (others => '0');
                rd_shift  <= (others => '0');
                clk_cnt   <= 0;
                bit_cnt   <= 0;
                wr_r      <= '0';
                phy_addr_r <= (others => '0');
                reg_addr_r <= (others => '0');
                wr_data_r  <= (others => '0');
            else
                -- Default: done is a single-cycle pulse
                mdio_out.done <= '0';
                mdc_rise <= '0';
                mdc_fall <= '0';

                case state is

                    when ST_IDLE =>
                        mdc_r     <= '0';
                        mdio_oe_r <= '0';
                        mdio_o_r  <= '1';

                        if mdio_in.req = '1' then
                            -- Latch parameters
                            wr_r       <= mdio_in.wr;
                            phy_addr_r <= mdio_in.phy_addr;
                            reg_addr_r <= mdio_in.reg_addr;
                            wr_data_r  <= mdio_in.wr_data;
                            bit_cnt    <= 0;
                            clk_cnt    <= 0;
                            rd_shift   <= (others => '0');
                            state      <= ST_RUNNING;

                            -- Set up first bit output immediately
                            mdio_o_r  <= get_tx_bit(0, mdio_in.wr, mdio_in.phy_addr, mdio_in.reg_addr, mdio_in.wr_data);
                            mdio_oe_r <= get_tx_oe(0, mdio_in.wr);
                            mdc_r     <= '0';
                        end if;

                    when ST_RUNNING =>
                        -- MDC clock divider
                        if clk_cnt = G_CLK_DIV - 1 then
                            clk_cnt <= 0;
                            -- Toggle MDC
                            mdc_r <= not mdc_r;

                            if mdc_r = '0' then
                                -- Rising edge of MDC: sample read data
                                mdc_rise <= '1';

                                -- Sample mdio_i during read data phase
                                if wr_r = '0' and bit_cnt >= 48 and bit_cnt <= 63 then
                                    rd_shift <= rd_shift(14 downto 0) & mdio_i;
                                end if;

                                -- Also sample during read turnaround for diagnostics
                                -- (not strictly needed for functionality)

                            else
                                -- Falling edge of MDC: advance to next bit
                                mdc_fall <= '1';

                                if bit_cnt = 63 then
                                    -- Frame complete
                                    state <= ST_DONE;
                                else
                                    bit_cnt <= bit_cnt + 1;

                                    -- Set up next bit on falling edge (setup time)
                                    mdio_o_r  <= get_tx_bit(bit_cnt + 1, wr_r,
                                                            phy_addr_r, reg_addr_r,
                                                            wr_data_r);
                                    mdio_oe_r <= get_tx_oe(bit_cnt + 1, wr_r);
                                end if;
                            end if;
                        else
                            clk_cnt <= clk_cnt + 1;
                        end if;

                    when ST_DONE =>
                        mdio_out.done    <= '1';
                        mdio_out.rd_data <= rd_shift;
                        mdc_r     <= '0';
                        mdio_oe_r <= '0';
                        mdio_o_r  <= '1';
                        state     <= ST_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
