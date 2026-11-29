-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_axi_mux_2to1.vhd
-- Standard: VHDL-2008
-- 2:1 AXI4 multiplexer with round-robin, transaction-level grant.
-- Forwards complete transactions (AR+R beats or AW+W beats+B) before switching.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.axi4_pkg.all;

entity eth_axi_mux_2to1 is
    port (
        clk     : in  std_logic;
        rst     : in  std_logic;
        -- Port A (e.g. TX ring)
        a_m2s   : in  axi4_m2s_t;
        a_s2m   : out axi4_s2m_t;
        -- Port B (e.g. RX ring)
        b_m2s   : in  axi4_m2s_t;
        b_s2m   : out axi4_s2m_t;
        -- Downstream slave
        m_m2s   : out axi4_m2s_t;
        m_s2m   : in  axi4_s2m_t
    );
end entity eth_axi_mux_2to1;

architecture rtl of eth_axi_mux_2to1 is

    type state_t is (ST_IDLE, ST_SERVE_A_RD, ST_SERVE_A_WR,
                     ST_SERVE_B_RD, ST_SERVE_B_WR);
    signal state    : state_t := ST_IDLE;
    signal last_won : std_logic := '0';  -- '0'=A last, '1'=B last (for round-robin)
    signal beat_cnt : unsigned(7 downto 0) := (others => '0');
    signal burst_len: unsigned(7 downto 0) := (others => '0');

begin

    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state    <= ST_IDLE;
                last_won <= '0';
                beat_cnt <= (others => '0');
                burst_len <= (others => '0');
            else
                case state is

                    when ST_IDLE =>
                        -- Round-robin arbitration: prefer opposite of last winner
                        if last_won = '0' then
                            -- B gets priority
                            if b_m2s.arvalid = '1' then
                                burst_len <= unsigned(b_m2s.arlen);
                                beat_cnt  <= (others => '0');
                                state     <= ST_SERVE_B_RD;
                            elsif b_m2s.awvalid = '1' then
                                burst_len <= unsigned(b_m2s.awlen);
                                beat_cnt  <= (others => '0');
                                state     <= ST_SERVE_B_WR;
                            elsif a_m2s.arvalid = '1' then
                                burst_len <= unsigned(a_m2s.arlen);
                                beat_cnt  <= (others => '0');
                                state     <= ST_SERVE_A_RD;
                            elsif a_m2s.awvalid = '1' then
                                burst_len <= unsigned(a_m2s.awlen);
                                beat_cnt  <= (others => '0');
                                state     <= ST_SERVE_A_WR;
                            end if;
                        else
                            -- A gets priority
                            if a_m2s.arvalid = '1' then
                                burst_len <= unsigned(a_m2s.arlen);
                                beat_cnt  <= (others => '0');
                                state     <= ST_SERVE_A_RD;
                            elsif a_m2s.awvalid = '1' then
                                burst_len <= unsigned(a_m2s.awlen);
                                beat_cnt  <= (others => '0');
                                state     <= ST_SERVE_A_WR;
                            elsif b_m2s.arvalid = '1' then
                                burst_len <= unsigned(b_m2s.arlen);
                                beat_cnt  <= (others => '0');
                                state     <= ST_SERVE_B_RD;
                            elsif b_m2s.awvalid = '1' then
                                burst_len <= unsigned(b_m2s.awlen);
                                beat_cnt  <= (others => '0');
                                state     <= ST_SERVE_B_WR;
                            end if;
                        end if;

                    when ST_SERVE_A_RD =>
                        -- Forward read beats until rlast
                        if m_s2m.rvalid = '1' and a_m2s.rready = '1' and m_s2m.rlast = '1' then
                            last_won <= '0';
                            state    <= ST_IDLE;
                        end if;

                    when ST_SERVE_A_WR =>
                        -- Forward write beats until B response
                        if m_s2m.bvalid = '1' and a_m2s.bready = '1' then
                            last_won <= '0';
                            state    <= ST_IDLE;
                        end if;

                    when ST_SERVE_B_RD =>
                        if m_s2m.rvalid = '1' and b_m2s.rready = '1' and m_s2m.rlast = '1' then
                            last_won <= '1';
                            state    <= ST_IDLE;
                        end if;

                    when ST_SERVE_B_WR =>
                        if m_s2m.bvalid = '1' and b_m2s.bready = '1' then
                            last_won <= '1';
                            state    <= ST_IDLE;
                        end if;

                end case;
            end if;
        end if;
    end process;

    -- Combinational mux: forward selected port to downstream
    process(all)
    begin
        -- Defaults: block both ports, idle downstream
        a_s2m <= AXI4_S2M_INIT;
        b_s2m <= AXI4_S2M_INIT;
        m_m2s <= AXI4_M2S_INIT;

        case state is
            when ST_IDLE =>
                -- No active transaction; don't forward anything
                null;

            when ST_SERVE_A_RD | ST_SERVE_A_WR =>
                -- Forward A to downstream
                m_m2s <= a_m2s;
                a_s2m <= m_s2m;
                -- Block B
                b_s2m <= AXI4_S2M_INIT;

            when ST_SERVE_B_RD | ST_SERVE_B_WR =>
                -- Forward B to downstream
                m_m2s <= b_m2s;
                b_s2m <= m_s2m;
                -- Block A
                a_s2m <= AXI4_S2M_INIT;
        end case;
    end process;

end architecture rtl;
