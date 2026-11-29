-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_mdio.vhd
-- Standard: VHDL-2008
-- Testbench for eth_mdio MDIO clause 22 management interface

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_mdio is
end entity tb_eth_mdio;

architecture sim of tb_eth_mdio is

    constant CLK_PERIOD : time := 10 ns;
    constant CLK_DIV    : positive := 4;  -- Fast simulation

    -- Half-period of MDC in system clocks = CLK_DIV
    -- Full MDC cycle = 2 * CLK_DIV system clocks
    -- One MDIO frame = 64 bits * 2 * CLK_DIV = 512 system clocks

    signal clk      : std_logic := '0';
    signal rst      : std_logic := '1';

    -- Request/response interface (records)
    signal mdio_in  : mdio_req_t := MDIO_REQ_INIT;
    signal mdio_out : mdio_rsp_t;

    -- MDIO pins
    signal mdc      : std_logic;
    signal mdio_i   : std_logic := '1';
    signal mdio_o   : std_logic;
    signal mdio_oe  : std_logic;

    signal sim_done : boolean := false;

    -- PHY responder internal state (shared between processes via signals)
    signal phy_bit_cnt  : natural range 0 to 63 := 0;
    signal phy_in_frame : std_logic := '0';
    signal phy_is_read  : std_logic := '0';
    signal phy_opcode   : std_logic_vector(1 downto 0) := "00";
    signal phy_resp     : std_logic_vector(15 downto 0) := x"A5B6";

    -- Helper: wait for a number of system clock cycles
    procedure wait_clks(signal c : in std_logic; n : positive) is
    begin
        for i in 1 to n loop
            wait until rising_edge(c);
        end loop;
    end procedure;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not sim_done else '0';

    -- DUT instantiation
    u_dut : entity work.eth_mdio
        generic map (
            G_CLK_DIV => CLK_DIV
        )
        port map (
            clk      => clk,
            rst      => rst,
            mdio_in  => mdio_in,
            mdio_out => mdio_out,
            mdc      => mdc,
            mdio_i   => mdio_i,
            mdio_o   => mdio_o,
            mdio_oe  => mdio_oe
        );

    ---------------------------------------------------------------------------
    -- PHY responder process: drives mdio_i for read operations
    -- Uses two sub-processes:
    --   1) Rising MDC: count bits, capture opcode from mdio_o
    --   2) Falling MDC: drive mdio_i so data is stable before next rising edge
    ---------------------------------------------------------------------------

    -- Rising-edge process: track bit position, detect opcode
    p_phy_rise : process
    begin
        loop
            wait until rising_edge(mdc) or sim_done;
            exit when sim_done;

            if phy_in_frame = '1' then
                -- Capture opcode bits from master's output
                if phy_bit_cnt = 34 then
                    phy_opcode(1) <= mdio_o;
                elsif phy_bit_cnt = 35 then
                    phy_opcode(0) <= mdio_o;
                    -- opcode "10" = read, "01" = write
                    if phy_opcode(1) = '1' then
                        phy_is_read <= '1';
                    else
                        phy_is_read <= '0';
                    end if;
                end if;

                if phy_bit_cnt = 63 then
                    phy_in_frame <= '0';
                    phy_bit_cnt  <= 0;
                else
                    phy_bit_cnt <= phy_bit_cnt + 1;
                end if;
            else
                -- Detect start of frame
                if mdio_oe = '1' then
                    phy_in_frame <= '1';
                    phy_bit_cnt  <= 1;  -- We just saw bit 0, next will be 1
                    phy_is_read  <= '0';
                    phy_opcode   <= "00";
                    phy_resp     <= x"A5B6";
                end if;
            end if;
        end loop;
        wait;
    end process;

    -- Falling-edge process: drive mdio_i (setup before next rising edge)
    p_phy_fall : process
    begin
        mdio_i <= '1';  -- Default: idle high (pull-up)

        loop
            wait until falling_edge(mdc) or sim_done;
            exit when sim_done;

            if phy_in_frame = '1' and phy_is_read = '1' then
                -- Drive data for the NEXT rising edge (bit_cnt already advanced)
                if phy_bit_cnt = 47 then
                    -- Turnaround bit 1: PHY drives '0'
                    mdio_i <= '0';
                elsif phy_bit_cnt >= 48 and phy_bit_cnt <= 63 then
                    -- Data: drive phy_resp MSB first
                    mdio_i <= phy_resp(63 - phy_bit_cnt);
                else
                    mdio_i <= '1';
                end if;
            else
                mdio_i <= '1';
            end if;
        end loop;
        wait;
    end process;

    ---------------------------------------------------------------------------
    -- Stimulus process
    ---------------------------------------------------------------------------
    p_stim : process
        -- Captured MDIO output bits for write verification
        type bit_array_t is array(0 to 63) of std_logic;
        variable captured : bit_array_t := (others => '1');
        variable cap_idx  : natural := 0;
        variable expected : std_logic;
    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -----------------------------------------------------------------------
        -- Test 1: MDIO Read
        -- Read from PHY addr 1, reg addr 2
        -- PHY responder will drive 0xA5B6 during data phase
        -----------------------------------------------------------------------
        report "Test 1: MDIO Read from PHY=1, REG=2";

        mdio_in.phy_addr <= "00001";  -- PHY addr 1
        mdio_in.reg_addr <= "00010";  -- REG addr 2
        mdio_in.wr       <= '0';      -- Read
        mdio_in.wr_data  <= x"0000";
        mdio_in.req      <= '1';
        wait until rising_edge(clk);
        mdio_in.req      <= '0';

        -- Wait for done
        wait until mdio_out.done = '1' and rising_edge(clk);

        assert mdio_out.rd_data = x"A5B6"
            report "Test 1 FAILED: expected rd_data=0xA5B6, got 0x" &
                   to_hstring(mdio_out.rd_data)
            severity failure;

        report "Test 1 PASSED";

        -- Wait a few clocks between tests
        wait_clks(clk, 10);

        -----------------------------------------------------------------------
        -- Test 2: MDIO Write
        -- Write to PHY addr 3, reg addr 4, data 0x1234
        -- Capture all 64 MDIO output bits and verify
        -----------------------------------------------------------------------
        report "Test 2: MDIO Write to PHY=3, REG=4, DATA=0x1234";

        mdio_in.phy_addr <= "00011";  -- PHY addr 3
        mdio_in.reg_addr <= "00100";  -- REG addr 4
        mdio_in.wr       <= '1';      -- Write
        mdio_in.wr_data  <= x"1234";
        mdio_in.req      <= '1';
        wait until rising_edge(clk);
        mdio_in.req      <= '0';

        -- Capture MDIO output on each rising MDC edge
        cap_idx := 0;
        for i in 0 to 63 loop
            wait until rising_edge(mdc);
            captured(i) := mdio_o;
        end loop;

        -- Wait for done
        wait until mdio_out.done = '1' and rising_edge(clk);

        -- Verify preamble (bits 0-31): all 1s
        for i in 0 to 31 loop
            assert captured(i) = '1'
                report "Test 2 FAILED: preamble bit " & integer'image(i) &
                       " = " & std_logic'image(captured(i)) & ", expected '1'"
                severity failure;
        end loop;

        -- Verify start (bits 32-33): "01"
        assert captured(32) = '0'
            report "Test 2 FAILED: start bit 0 = '1', expected '0'"
            severity failure;
        assert captured(33) = '1'
            report "Test 2 FAILED: start bit 1 = '0', expected '1'"
            severity failure;

        -- Verify opcode (bits 34-35): write = "01"
        assert captured(34) = '0'
            report "Test 2 FAILED: opcode bit 0 = '1', expected '0' (write)"
            severity failure;
        assert captured(35) = '1'
            report "Test 2 FAILED: opcode bit 1 = '0', expected '1' (write)"
            severity failure;

        -- Verify PHY addr (bits 36-40): "00011" MSB first
        -- PHY addr 3 = "00011", MSB first: 0,0,0,1,1
        assert captured(36) = '0'
            report "Test 2 FAILED: PHY addr bit 4" severity failure;
        assert captured(37) = '0'
            report "Test 2 FAILED: PHY addr bit 3" severity failure;
        assert captured(38) = '0'
            report "Test 2 FAILED: PHY addr bit 2" severity failure;
        assert captured(39) = '1'
            report "Test 2 FAILED: PHY addr bit 1" severity failure;
        assert captured(40) = '1'
            report "Test 2 FAILED: PHY addr bit 0" severity failure;

        -- Verify REG addr (bits 41-45): "00100" MSB first
        -- REG addr 4 = "00100", MSB first: 0,0,1,0,0
        assert captured(41) = '0'
            report "Test 2 FAILED: REG addr bit 4" severity failure;
        assert captured(42) = '0'
            report "Test 2 FAILED: REG addr bit 3" severity failure;
        assert captured(43) = '1'
            report "Test 2 FAILED: REG addr bit 2" severity failure;
        assert captured(44) = '0'
            report "Test 2 FAILED: REG addr bit 1" severity failure;
        assert captured(45) = '0'
            report "Test 2 FAILED: REG addr bit 0" severity failure;

        -- Verify turnaround (bits 46-47): write = "10"
        assert captured(46) = '1'
            report "Test 2 FAILED: TA bit 0 = '0', expected '1'"
            severity failure;
        assert captured(47) = '0'
            report "Test 2 FAILED: TA bit 1 = '1', expected '0'"
            severity failure;

        -- Verify data (bits 48-63): 0x1234 MSB first
        -- 0x1234 = 0001_0010_0011_0100
        expected := '0';
        for i in 0 to 15 loop
            -- Bit 15-i maps to captured(48+i)
            expected := mdio_in.wr_data(15 - i);
            assert captured(48 + i) = expected
                report "Test 2 FAILED: data bit " & integer'image(15 - i) &
                       " at pos " & integer'image(48 + i) &
                       " = " & std_logic'image(captured(48 + i)) &
                       ", expected " & std_logic'image(expected)
                severity failure;
        end loop;

        report "Test 2 PASSED";

        -- Wait between tests
        wait_clks(clk, 10);

        -----------------------------------------------------------------------
        -- Test 3: Back-to-back transactions
        -- Issue a write then immediately a read after done
        -----------------------------------------------------------------------
        report "Test 3: Back-to-back write then read";

        -- First: write to PHY=5, REG=6, DATA=0xBEEF
        mdio_in.phy_addr <= "00101";
        mdio_in.reg_addr <= "00110";
        mdio_in.wr       <= '1';
        mdio_in.wr_data  <= x"BEEF";
        mdio_in.req      <= '1';
        wait until rising_edge(clk);
        mdio_in.req      <= '0';

        -- Wait for first done
        wait until mdio_out.done = '1' and rising_edge(clk);
        report "Test 3: Write done";

        -- Immediately issue a read on the next clock
        mdio_in.phy_addr <= "00001";
        mdio_in.reg_addr <= "00010";
        mdio_in.wr       <= '0';
        mdio_in.wr_data  <= x"0000";
        mdio_in.req      <= '1';
        wait until rising_edge(clk);
        mdio_in.req      <= '0';

        -- Wait for second done
        wait until mdio_out.done = '1' and rising_edge(clk);

        assert mdio_out.rd_data = x"A5B6"
            report "Test 3 FAILED: expected rd_data=0xA5B6 from read, got 0x" &
                   to_hstring(mdio_out.rd_data)
            severity failure;

        report "Test 3 PASSED";

        -----------------------------------------------------------------------
        report "TEST PASSED: tb_eth_mdio";
        std.env.stop(0);
        sim_done <= true;
        wait;
    end process;

end architecture sim;
