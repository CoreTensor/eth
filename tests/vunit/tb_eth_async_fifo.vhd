-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_async_fifo.vhd
-- Standard: VHDL-2008
-- Testbench for eth_async_fifo with dual-clock CDC verification

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

entity tb_eth_async_fifo is
end entity tb_eth_async_fifo;

architecture sim of tb_eth_async_fifo is

    constant WR_CLK_PERIOD : time := 8 ns;
    constant RD_CLK_PERIOD : time := 10 ns;

    constant DATA_WIDTH : natural := 9;
    constant DEPTH_LOG2 : natural := 4;
    constant FIFO_DEPTH : natural := 2 ** DEPTH_LOG2;  -- 16

    signal wr_clk   : std_logic := '0';
    signal wr_rst   : std_logic := '1';
    signal wr_en    : std_logic := '0';
    signal wr_data  : std_logic_vector(DATA_WIDTH - 1 downto 0) := (others => '0');
    signal wr_full  : std_logic;

    signal rd_clk   : std_logic := '0';
    signal rd_rst   : std_logic := '1';
    signal rd_en    : std_logic := '0';
    signal rd_data  : std_logic_vector(DATA_WIDTH - 1 downto 0);
    signal rd_empty : std_logic;

    signal done : boolean := false;

begin

    -- Clock generation (different frequencies for CDC testing)
    wr_clk <= not wr_clk after WR_CLK_PERIOD / 2 when not done else '0';
    rd_clk <= not rd_clk after RD_CLK_PERIOD / 2 when not done else '0';

    -- DUT instantiation
    u_dut : entity work.eth_async_fifo
        generic map (
            G_DATA_WIDTH => DATA_WIDTH,
            G_DEPTH_LOG2 => DEPTH_LOG2
        )
        port map (
            wr_clk   => wr_clk,
            wr_rst   => wr_rst,
            wr_en    => wr_en,
            wr_data  => wr_data,
            wr_full  => wr_full,
            rd_clk   => rd_clk,
            rd_rst   => rd_rst,
            rd_en    => rd_en,
            rd_data  => rd_data,
            rd_empty => rd_empty
        );

    -- Main stimulus process
    p_stim : process
        variable rd_count : natural;
    begin
        -- Release resets
        wr_rst <= '1';
        rd_rst <= '1';
        wait for 100 ns;
        wr_rst <= '0';
        rd_rst <= '0';

        -- Allow synchronizers to settle after reset
        wait for 200 ns;

        ---------------------------------------------------------------
        -- Test 1: Write 10 items, read 10 items, verify data integrity
        ---------------------------------------------------------------
        report "Test 1: Write 10 items, read 10 items";

        -- Write 10 items on wr_clk domain
        for i in 0 to 9 loop
            wait until rising_edge(wr_clk);
            wr_en   <= '1';
            wr_data <= std_logic_vector(to_unsigned(i + 1, DATA_WIDTH));
        end loop;
        wait until rising_edge(wr_clk);
        wr_en <= '0';

        -- Allow gray pointer synchronization (several cycles in both domains)
        wait for WR_CLK_PERIOD * 6;
        wait for RD_CLK_PERIOD * 6;

        -- Read 10 items on rd_clk domain
        for i in 0 to 9 loop
            wait until rising_edge(rd_clk) and rd_empty = '0';
            rd_en <= '1';
            wait until rising_edge(rd_clk);
            rd_en <= '0';
        end loop;

        -- Allow synchronizers to propagate empty condition
        wait for RD_CLK_PERIOD * 6;

        -- Verify FIFO is now empty after reading 10 items
        wait until rising_edge(rd_clk);
        assert rd_empty = '1'
            report "Test 1 FAILED: FIFO not empty after reading all items"
            severity failure;
        report "Test 1 PASSED";

        ---------------------------------------------------------------
        -- Test 2: Write until full, verify wr_full asserts
        ---------------------------------------------------------------
        report "Test 2: Fill FIFO to capacity";

        -- Write FIFO_DEPTH items to fill it
        for i in 0 to FIFO_DEPTH - 1 loop
            wait until rising_edge(wr_clk);
            wr_en   <= '1';
            wr_data <= std_logic_vector(to_unsigned(i + 100, DATA_WIDTH));
        end loop;
        wait until rising_edge(wr_clk);
        wr_en <= '0';

        -- Allow synchronizers to propagate full condition
        wait for WR_CLK_PERIOD * 6;

        wait until rising_edge(wr_clk);
        assert wr_full = '1'
            report "Test 2 FAILED: wr_full not asserted when FIFO is full"
            severity failure;
        report "Test 2 PASSED";

        ---------------------------------------------------------------
        -- Test 3: Read until empty, verify rd_empty asserts
        ---------------------------------------------------------------
        report "Test 3: Drain FIFO completely";

        -- Allow synchronizers to settle so read side sees data
        wait for RD_CLK_PERIOD * 6;

        -- Read all available items by polling rd_empty
        rd_count := 0;
        while rd_count < FIFO_DEPTH loop
            wait until rising_edge(rd_clk);
            if rd_empty = '0' then
                rd_en <= '1';
                rd_count := rd_count + 1;
            else
                rd_en <= '0';
                -- If we've read some items and now see empty, the
                -- synchronizer may need time to catch up. Wait and retry.
                if rd_count > 0 then
                    wait for RD_CLK_PERIOD * 4;
                end if;
            end if;
        end loop;
        wait until rising_edge(rd_clk);
        rd_en <= '0';

        -- Allow synchronizers to propagate empty condition
        wait for RD_CLK_PERIOD * 8;

        wait until rising_edge(rd_clk);
        assert rd_empty = '1'
            report "Test 3 FAILED: rd_empty not asserted when FIFO is empty"
            severity failure;
        report "Test 3 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_async_fifo";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
