-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_ep_isa_pkg.vhd
-- Standard: VHDL-2008
-- Testbench for ep_isa_pkg: verify instruction encoding, field extraction,
-- and builder helper function

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.ep_isa_pkg.all;

entity tb_ep_isa_pkg is
end entity tb_ep_isa_pkg;

architecture sim of tb_ep_isa_pkg is
    signal clk : std_logic := '0';
begin

    clk <= not clk after 5 ns;  -- 10ns clock

    process
        variable insn    : std_logic_vector(63 downto 0);
        variable opc     : std_logic_vector(7 downto 0);
        variable rd_val  : natural;
        variable rs1_val : natural;
        variable rs2_val : natural;
        variable imm_val : std_logic_vector(31 downto 0);
    begin
        wait until rising_edge(clk);

        -----------------------------------------------------------------------
        -- Test 1: Build ADD instruction (rd=1, rs1=2, rs2=3, imm=0),
        --         extract all fields and verify they match.
        -----------------------------------------------------------------------
        insn := ep_make_insn(OP_ADD, 1, 2, 3, x"00000000");

        opc := ep_opcode(insn);
        assert opc = OP_ADD
            report "Test 1: opcode should be OP_ADD (0x01), got 0x" &
                   to_hstring(opc)
            severity failure;

        rd_val := ep_rd(insn);
        assert rd_val = 1
            report "Test 1: rd should be 1, got " & integer'image(rd_val)
            severity failure;

        rs1_val := ep_rs1(insn);
        assert rs1_val = 2
            report "Test 1: rs1 should be 2, got " & integer'image(rs1_val)
            severity failure;

        rs2_val := ep_rs2(insn);
        assert rs2_val = 3
            report "Test 1: rs2 should be 3, got " & integer'image(rs2_val)
            severity failure;

        imm_val := ep_imm(insn);
        assert imm_val = x"00000000"
            report "Test 1: imm should be 0x00000000, got 0x" &
                   to_hstring(imm_val)
            severity failure;

        wait until rising_edge(clk);

        -----------------------------------------------------------------------
        -- Test 2: Build LDI instruction (rd=5, imm=0xDEADBEEF),
        --         extract opcode and immediate.
        -----------------------------------------------------------------------
        insn := ep_make_insn(OP_LDI, 5, 0, 0, x"DEADBEEF");

        opc := ep_opcode(insn);
        assert opc = OP_LDI
            report "Test 2: opcode should be OP_LDI (0x0A), got 0x" &
                   to_hstring(opc)
            severity failure;

        rd_val := ep_rd(insn);
        assert rd_val = 5
            report "Test 2: rd should be 5, got " & integer'image(rd_val)
            severity failure;

        imm_val := ep_imm(insn);
        assert imm_val = x"DEADBEEF"
            report "Test 2: imm should be 0xDEADBEEF, got 0x" &
                   to_hstring(imm_val)
            severity failure;

        wait until rising_edge(clk);

        -----------------------------------------------------------------------
        -- Test 3: Build BEQ instruction, verify opcode extraction.
        -----------------------------------------------------------------------
        insn := ep_make_insn(OP_BEQ, 0, 7, 8, x"00000010");

        opc := ep_opcode(insn);
        assert opc = OP_BEQ
            report "Test 3: opcode should be OP_BEQ (0x10), got 0x" &
                   to_hstring(opc)
            severity failure;

        rs1_val := ep_rs1(insn);
        assert rs1_val = 7
            report "Test 3: rs1 should be 7, got " & integer'image(rs1_val)
            severity failure;

        rs2_val := ep_rs2(insn);
        assert rs2_val = 8
            report "Test 3: rs2 should be 8, got " & integer'image(rs2_val)
            severity failure;

        imm_val := ep_imm(insn);
        assert imm_val = x"00000010"
            report "Test 3: imm should be 0x00000010, got 0x" &
                   to_hstring(imm_val)
            severity failure;

        report "TEST PASSED: tb_ep_isa_pkg";
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
