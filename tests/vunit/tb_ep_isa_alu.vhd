-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_ep_isa_alu.vhd
-- Standard: VHDL-2008
-- Testbench for ep_isa_alu 32-bit combinational ALU

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.ep_isa_pkg.all;

entity tb_ep_isa_alu is
end entity tb_ep_isa_alu;

architecture sim of tb_ep_isa_alu is

    constant CLK_PERIOD : time := 10 ns;

    signal clk       : std_logic := '0';
    signal opcode    : std_logic_vector(7 downto 0)  := (others => '0');
    signal operand_a : std_logic_vector(31 downto 0) := (others => '0');
    signal operand_b : std_logic_vector(31 downto 0) := (others => '0');
    signal result    : std_logic_vector(31 downto 0);
    signal flags_out : std_logic_vector(2 downto 0);

    signal done : boolean := false;

begin

    -- Clock generation (for sequencing only; ALU is combinational)
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT instantiation
    u_dut : entity work.ep_isa_alu
        port map (
            opcode    => opcode,
            operand_a => operand_a,
            operand_b => operand_b,
            result    => result,
            flags_out => flags_out
        );

    -- Stimulus process
    p_stim : process
    begin
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: ADD 5 + 3 = 8, zero flag must be '0'
        ---------------------------------------------------------------
        report "Test 1: ADD 5 + 3 = 8";
        opcode    <= OP_ADD;
        operand_a <= std_logic_vector(to_unsigned(5, 32));
        operand_b <= std_logic_vector(to_unsigned(3, 32));
        wait until rising_edge(clk);

        assert result = std_logic_vector(to_unsigned(8, 32))
            report "Test 1 FAILED: expected 8, got 0x" & to_hstring(result)
            severity failure;
        assert flags_out(FLAG_ZERO) = '0'
            report "Test 1 FAILED: zero flag should be '0'"
            severity failure;
        report "Test 1 PASSED";

        ---------------------------------------------------------------
        -- Test 2: SUB 5 - 5 = 0, zero flag must be '1'
        ---------------------------------------------------------------
        report "Test 2: SUB 5 - 5 = 0";
        opcode    <= OP_SUB;
        operand_a <= std_logic_vector(to_unsigned(5, 32));
        operand_b <= std_logic_vector(to_unsigned(5, 32));
        wait until rising_edge(clk);

        assert result = x"00000000"
            report "Test 2 FAILED: expected 0, got 0x" & to_hstring(result)
            severity failure;
        assert flags_out(FLAG_ZERO) = '1'
            report "Test 2 FAILED: zero flag should be '1'"
            severity failure;
        report "Test 2 PASSED";

        ---------------------------------------------------------------
        -- Test 3: AND 0xFF00FF00 AND 0x00FF00FF = 0
        ---------------------------------------------------------------
        report "Test 3: AND 0xFF00FF00 AND 0x00FF00FF = 0";
        opcode    <= OP_AND;
        operand_a <= x"FF00FF00";
        operand_b <= x"00FF00FF";
        wait until rising_edge(clk);

        assert result = x"00000000"
            report "Test 3 FAILED: expected 0, got 0x" & to_hstring(result)
            severity failure;
        assert flags_out(FLAG_ZERO) = '1'
            report "Test 3 FAILED: zero flag should be '1'"
            severity failure;
        report "Test 3 PASSED";

        ---------------------------------------------------------------
        -- Test 4: SHL 1 << 4 = 16
        ---------------------------------------------------------------
        report "Test 4: SHL 1 << 4 = 16";
        opcode    <= OP_SHL;
        operand_a <= std_logic_vector(to_unsigned(1, 32));
        operand_b <= std_logic_vector(to_unsigned(4, 32));
        wait until rising_edge(clk);

        assert result = std_logic_vector(to_unsigned(16, 32))
            report "Test 4 FAILED: expected 16, got 0x" & to_hstring(result)
            severity failure;
        report "Test 4 PASSED";

        ---------------------------------------------------------------
        -- Test 5: SHR 0x80000000 >> 1 = 0x40000000
        ---------------------------------------------------------------
        report "Test 5: SHR 0x80000000 >> 1 = 0x40000000";
        opcode    <= OP_SHR;
        operand_a <= x"80000000";
        operand_b <= std_logic_vector(to_unsigned(1, 32));
        wait until rising_edge(clk);

        assert result = x"40000000"
            report "Test 5 FAILED: expected 0x40000000, got 0x" & to_hstring(result)
            severity failure;
        report "Test 5 PASSED";

        ---------------------------------------------------------------
        -- Test 6: CMP 3 - 5 = negative, neg flag must be '1'
        ---------------------------------------------------------------
        report "Test 6: CMP 3 - 5, negative flag";
        opcode    <= OP_CMP;
        operand_a <= std_logic_vector(to_unsigned(3, 32));
        operand_b <= std_logic_vector(to_unsigned(5, 32));
        wait until rising_edge(clk);

        assert flags_out(FLAG_NEG) = '1'
            report "Test 6 FAILED: neg flag should be '1', result=0x" & to_hstring(result)
            severity failure;
        report "Test 6 PASSED";

        ---------------------------------------------------------------
        -- Test 7: LDI load immediate 0xCAFEBABE
        ---------------------------------------------------------------
        report "Test 7: LDI 0xCAFEBABE";
        opcode    <= OP_LDI;
        operand_a <= (others => '0');
        operand_b <= x"CAFEBABE";
        wait until rising_edge(clk);

        assert result = x"CAFEBABE"
            report "Test 7 FAILED: expected 0xCAFEBABE, got 0x" & to_hstring(result)
            severity failure;
        report "Test 7 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_ep_isa_alu";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
