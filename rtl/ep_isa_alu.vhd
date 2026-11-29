-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- ep_isa_alu.vhd
-- Standard: VHDL-2008
-- 32-bit combinational ALU for the EP-ISA processor
-- Reference: design.md section 5 (EP-ISA programmable hook)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.eth_pkg.all;
use work.ep_isa_pkg.all;
use work.safe_numeric_pkg.all;

entity ep_isa_alu is
    port (
        opcode       : in  std_logic_vector(7 downto 0);
        operand_a    : in  std_logic_vector(31 downto 0);
        operand_b    : in  std_logic_vector(31 downto 0);
        result       : out std_logic_vector(31 downto 0);
        flags_out    : out std_logic_vector(2 downto 0)  -- zero, negative, carry
    );
end entity ep_isa_alu;

architecture rtl of ep_isa_alu is

    signal res_i   : std_logic_vector(31 downto 0);
    signal carry_i : std_logic;

begin

    p_alu : process(all)
        variable sum33 : unsigned(32 downto 0);
    begin
        -- Defaults
        res_i   <= (others => '0');
        carry_i <= '0';

        case opcode is
            when OP_ADD | OP_ADDI =>
                sum33   := ('0' & unsigned(operand_a)) + ('0' & unsigned(operand_b));
                res_i   <= std_logic_vector(sum33(31 downto 0));
                carry_i <= sum33(32);

            when OP_SUB | OP_CMP =>
                sum33   := ('0' & unsigned(operand_a)) - ('0' & unsigned(operand_b));
                res_i   <= std_logic_vector(sum33(31 downto 0));
                carry_i <= sum33(32);  -- borrow

            when OP_AND =>
                res_i <= operand_a and operand_b;

            when OP_OR =>
                res_i <= operand_a or operand_b;

            when OP_XOR =>
                res_i <= operand_a xor operand_b;

            when OP_SHL =>
                res_i <= std_logic_vector(
                    shift_left(unsigned(operand_a),
                               safe_to_nat(unsigned(operand_b(4 downto 0)))));

            when OP_SHR =>
                res_i <= std_logic_vector(
                    shift_right(unsigned(operand_a),
                                safe_to_nat(unsigned(operand_b(4 downto 0)))));

            when OP_LDI =>
                res_i <= operand_b;

            when others =>
                res_i   <= (others => '0');
                carry_i <= '0';
        end case;
    end process p_alu;

    -- Output assignments
    result <= res_i;

    -- Flag generation
    flags_out(FLAG_ZERO)  <= '1' when res_i = x"00000000" else '0';
    flags_out(FLAG_NEG)   <= res_i(31);
    flags_out(FLAG_CARRY) <= carry_i;

end architecture rtl;
