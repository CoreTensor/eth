-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- ep_isa_decode.vhd
-- Standard: VHDL-2008
-- EP-ISA instruction decoder: translates opcodes to control signals
-- Combinational logic only (no clock)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.eth_pkg.all;
use work.ep_isa_pkg.all;

entity ep_isa_decode is
    port (
        insn         : in  std_logic_vector(63 downto 0);
        -- Decoded fields
        opcode       : out std_logic_vector(7 downto 0);
        rd           : out std_logic_vector(3 downto 0);
        rs1          : out std_logic_vector(3 downto 0);
        rs2          : out std_logic_vector(3 downto 0);
        imm          : out std_logic_vector(31 downto 0);
        -- Control signals
        is_alu       : out std_logic;   -- ALU operation
        is_branch    : out std_logic;   -- branch instruction
        is_pkt_acc   : out std_logic;   -- packet access
        is_meta      : out std_logic;   -- metadata read
        is_map_op    : out std_logic;   -- map operation
        is_action    : out std_logic;   -- action/halt
        is_flow_lu   : out std_logic;   -- flow lookup
        is_counter   : out std_logic;   -- counter operation
        use_imm      : out std_logic;   -- use immediate (ADDI, LDI)
        wr_rd        : out std_logic    -- writes to rd register
    );
end entity ep_isa_decode;

architecture rtl of ep_isa_decode is

    signal opc : std_logic_vector(7 downto 0);

begin

    -- Extract instruction fields
    opc    <= ep_opcode(insn);
    opcode <= opc;
    rd     <= insn(55 downto 52);
    rs1    <= insn(51 downto 48);
    rs2    <= insn(47 downto 44);
    imm    <= ep_imm(insn);

    -- Classify opcode into categories
    process(opc)
    begin
        -- Default all control signals to '0'
        is_alu     <= '0';
        is_branch  <= '0';
        is_pkt_acc <= '0';
        is_meta    <= '0';
        is_map_op  <= '0';
        is_action  <= '0';
        is_flow_lu <= '0';
        is_counter <= '0';
        use_imm    <= '0';
        wr_rd      <= '0';

        case opc is
            -- ALU operations: ADD, SUB, AND, OR, XOR, SHL, SHR, CMP
            when OP_ADD | OP_SUB | OP_AND | OP_OR |
                 OP_XOR | OP_SHL | OP_SHR =>
                is_alu <= '1';
                wr_rd  <= '1';

            when OP_CMP =>
                is_alu <= '1';
                wr_rd  <= '0';  -- CMP does not write rd

            -- ALU with immediate
            when OP_ADDI =>
                is_alu  <= '1';
                use_imm <= '1';
                wr_rd   <= '1';

            when OP_LDI =>
                is_alu  <= '1';
                use_imm <= '1';
                wr_rd   <= '1';

            -- Branch
            when OP_BEQ | OP_BNE | OP_BLT | OP_BGE | OP_JMP =>
                is_branch <= '1';

            -- Packet access
            when OP_PKT_RD8 | OP_PKT_RD16 | OP_PKT_RD32 =>
                is_pkt_acc <= '1';
                wr_rd      <= '1';  -- reads write to rd

            -- Metadata
            when OP_META_RD =>
                is_meta <= '1';
                wr_rd   <= '1';

            -- Map operations
            when OP_MAP_LOOKUP =>
                is_map_op <= '1';
                wr_rd     <= '1';  -- lookup writes result to rd

            when OP_MAP_UPDATE | OP_MAP_DELETE =>
                is_map_op <= '1';

            -- Action/halt
            when OP_ACTION =>
                is_action <= '1';

            -- Flow lookup
            when OP_FLOW_LOOKUP =>
                is_flow_lu <= '1';

            -- Counter
            when OP_CTR_INC =>
                is_counter <= '1';

            -- NOP and unknown
            when others =>
                null;  -- all signals remain '0'

        end case;
    end process;

end architecture rtl;
