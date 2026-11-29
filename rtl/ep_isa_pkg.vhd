-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- ep_isa_pkg.vhd
-- Standard: VHDL-2008
-- EP-ISA (Ethernet Processor ISA) package
-- 64-bit fixed-width instruction encoding for programmable packet processing

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.eth_pkg.all;
use work.safe_numeric_pkg.all;

package ep_isa_pkg is

    -- Instruction width
    constant EP_INSN_WIDTH : natural := 64;

    -- Opcode field: bits 63:56 (8 bits)
    -- Register fields: bits 55:52 (rd), 51:48 (rs1), 47:44 (rs2) -- 4 bits each for r0-r15
    -- Immediate field: bits 31:0 (32 bits)

    -- Opcode constants
    constant OP_NOP      : std_logic_vector(7 downto 0) := x"00";
    constant OP_ADD      : std_logic_vector(7 downto 0) := x"01";
    constant OP_SUB      : std_logic_vector(7 downto 0) := x"02";
    constant OP_AND      : std_logic_vector(7 downto 0) := x"03";
    constant OP_OR       : std_logic_vector(7 downto 0) := x"04";
    constant OP_XOR      : std_logic_vector(7 downto 0) := x"05";
    constant OP_SHL      : std_logic_vector(7 downto 0) := x"06";
    constant OP_SHR      : std_logic_vector(7 downto 0) := x"07";
    constant OP_CMP      : std_logic_vector(7 downto 0) := x"08";
    constant OP_ADDI     : std_logic_vector(7 downto 0) := x"09";  -- add immediate
    constant OP_LDI      : std_logic_vector(7 downto 0) := x"0A";  -- load immediate

    -- Branch
    constant OP_BEQ      : std_logic_vector(7 downto 0) := x"10";  -- branch if equal
    constant OP_BNE      : std_logic_vector(7 downto 0) := x"11";  -- branch if not equal
    constant OP_BLT      : std_logic_vector(7 downto 0) := x"12";  -- branch if less
    constant OP_BGE      : std_logic_vector(7 downto 0) := x"13";  -- branch if greater/equal
    constant OP_JMP      : std_logic_vector(7 downto 0) := x"14";  -- unconditional jump (to immediate)

    -- Packet access
    constant OP_PKT_RD8  : std_logic_vector(7 downto 0) := x"20";  -- read byte from packet[rs1]
    constant OP_PKT_RD16 : std_logic_vector(7 downto 0) := x"21";  -- read halfword
    constant OP_PKT_RD32 : std_logic_vector(7 downto 0) := x"22";  -- read word

    -- Meta
    constant OP_META_RD  : std_logic_vector(7 downto 0) := x"30";  -- read metadata (ethertype, proto, etc.)

    -- Map operations
    constant OP_MAP_LOOKUP : std_logic_vector(7 downto 0) := x"40";
    constant OP_MAP_UPDATE : std_logic_vector(7 downto 0) := x"41";
    constant OP_MAP_DELETE : std_logic_vector(7 downto 0) := x"42";

    -- Action
    constant OP_ACTION   : std_logic_vector(7 downto 0) := x"50";  -- set action in r0 and halt

    -- Flow
    constant OP_FLOW_LOOKUP : std_logic_vector(7 downto 0) := x"60";

    -- Counter
    constant OP_CTR_INC  : std_logic_vector(7 downto 0) := x"70";

    -- Condition flags (from CMP)
    constant FLAG_ZERO   : natural := 0;  -- result was zero
    constant FLAG_NEG    : natural := 1;  -- result was negative
    constant FLAG_CARRY  : natural := 2;  -- carry out

    -- Instruction field extraction functions
    function ep_opcode(insn : std_logic_vector(63 downto 0)) return std_logic_vector;   -- bits 63:56
    function ep_rd(insn : std_logic_vector(63 downto 0)) return natural;                 -- bits 55:52
    function ep_rs1(insn : std_logic_vector(63 downto 0)) return natural;                -- bits 51:48
    function ep_rs2(insn : std_logic_vector(63 downto 0)) return natural;                -- bits 47:44
    function ep_imm(insn : std_logic_vector(63 downto 0)) return std_logic_vector;       -- bits 31:0

    -- Instruction builder helper (for testbenches)
    function ep_make_insn(
        opcode : std_logic_vector(7 downto 0);
        rd     : natural;
        rs1    : natural;
        rs2    : natural;
        imm    : std_logic_vector(31 downto 0)
    ) return std_logic_vector;

end package ep_isa_pkg;

package body ep_isa_pkg is

    function ep_opcode(insn : std_logic_vector(63 downto 0)) return std_logic_vector is
    begin
        return insn(63 downto 56);
    end function;

    function ep_rd(insn : std_logic_vector(63 downto 0)) return natural is
    begin
        return safe_to_nat(unsigned(insn(55 downto 52)));
    end function;

    function ep_rs1(insn : std_logic_vector(63 downto 0)) return natural is
    begin
        return safe_to_nat(unsigned(insn(51 downto 48)));
    end function;

    function ep_rs2(insn : std_logic_vector(63 downto 0)) return natural is
    begin
        return safe_to_nat(unsigned(insn(47 downto 44)));
    end function;

    function ep_imm(insn : std_logic_vector(63 downto 0)) return std_logic_vector is
    begin
        return insn(31 downto 0);
    end function;

    function ep_make_insn(
        opcode : std_logic_vector(7 downto 0);
        rd     : natural;
        rs1    : natural;
        rs2    : natural;
        imm    : std_logic_vector(31 downto 0)
    ) return std_logic_vector is
        variable insn : std_logic_vector(63 downto 0) := (others => '0');
    begin
        insn(63 downto 56) := opcode;
        insn(55 downto 52) := std_logic_vector(to_unsigned(rd, 4));
        insn(51 downto 48) := std_logic_vector(to_unsigned(rs1, 4));
        insn(47 downto 44) := std_logic_vector(to_unsigned(rs2, 4));
        insn(31 downto 0)  := imm;
        return insn;
    end function;

end package body ep_isa_pkg;
