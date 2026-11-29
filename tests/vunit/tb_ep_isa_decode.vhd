-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_ep_isa_decode.vhd
-- Standard: VHDL-2008
-- Testbench for EP-ISA instruction decoder

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.ep_isa_pkg.all;

entity tb_ep_isa_decode is
end entity tb_ep_isa_decode;

architecture sim of tb_ep_isa_decode is

    constant CLK_PERIOD : time := 10 ns;

    -- DUT signals
    signal insn       : std_logic_vector(63 downto 0) := (others => '0');
    signal opcode     : std_logic_vector(7 downto 0);
    signal rd         : std_logic_vector(3 downto 0);
    signal rs1        : std_logic_vector(3 downto 0);
    signal rs2        : std_logic_vector(3 downto 0);
    signal imm        : std_logic_vector(31 downto 0);
    signal is_alu     : std_logic;
    signal is_branch  : std_logic;
    signal is_pkt_acc : std_logic;
    signal is_meta    : std_logic;
    signal is_map_op  : std_logic;
    signal is_action  : std_logic;
    signal is_flow_lu : std_logic;
    signal is_counter : std_logic;
    signal use_imm    : std_logic;
    signal wr_rd      : std_logic;

begin

    -- DUT instantiation
    u_dut : entity work.ep_isa_decode
        port map (
            insn       => insn,
            opcode     => opcode,
            rd         => rd,
            rs1        => rs1,
            rs2        => rs2,
            imm        => imm,
            is_alu     => is_alu,
            is_branch  => is_branch,
            is_pkt_acc => is_pkt_acc,
            is_meta    => is_meta,
            is_map_op  => is_map_op,
            is_action  => is_action,
            is_flow_lu => is_flow_lu,
            is_counter => is_counter,
            use_imm    => use_imm,
            wr_rd      => wr_rd
        );

    -- Stimulus process
    p_stim : process
    begin

        ---------------------------------------------------------------
        -- Test 1: Decode ADD r3 = r1 + r2
        -- Expect: is_alu='1', wr_rd='1', is_branch='0'
        -- rd=3, rs1=1, rs2=2
        ---------------------------------------------------------------
        report "Test 1: Decode ADD r3, r1, r2";

        insn <= ep_make_insn(OP_ADD, 3, 1, 2, x"00000000");
        wait for CLK_PERIOD;

        assert opcode = OP_ADD
            report "Test 1 FAILED: opcode mismatch, got 0x" & to_hstring(opcode)
            severity failure;
        assert rd = x"3"
            report "Test 1 FAILED: rd mismatch"
            severity failure;
        assert rs1 = x"1"
            report "Test 1 FAILED: rs1 mismatch"
            severity failure;
        assert rs2 = x"2"
            report "Test 1 FAILED: rs2 mismatch"
            severity failure;
        assert is_alu = '1'
            report "Test 1 FAILED: is_alu should be '1'"
            severity failure;
        assert wr_rd = '1'
            report "Test 1 FAILED: wr_rd should be '1'"
            severity failure;
        assert is_branch = '0'
            report "Test 1 FAILED: is_branch should be '0'"
            severity failure;
        assert use_imm = '0'
            report "Test 1 FAILED: use_imm should be '0'"
            severity failure;
        report "Test 1 PASSED";

        ---------------------------------------------------------------
        -- Test 2: Decode BEQ
        -- Expect: is_branch='1', is_alu='0'
        ---------------------------------------------------------------
        report "Test 2: Decode BEQ";

        insn <= ep_make_insn(OP_BEQ, 0, 5, 6, x"00000010");
        wait for CLK_PERIOD;

        assert opcode = OP_BEQ
            report "Test 2 FAILED: opcode mismatch"
            severity failure;
        assert is_branch = '1'
            report "Test 2 FAILED: is_branch should be '1'"
            severity failure;
        assert is_alu = '0'
            report "Test 2 FAILED: is_alu should be '0'"
            severity failure;
        assert wr_rd = '0'
            report "Test 2 FAILED: wr_rd should be '0' for branch"
            severity failure;
        report "Test 2 PASSED";

        ---------------------------------------------------------------
        -- Test 3: Decode LDI r7, #0xDEADBEEF
        -- Expect: is_alu='1', use_imm='1', wr_rd='1'
        ---------------------------------------------------------------
        report "Test 3: Decode LDI r7, #0xDEADBEEF";

        insn <= ep_make_insn(OP_LDI, 7, 0, 0, x"DEADBEEF");
        wait for CLK_PERIOD;

        assert opcode = OP_LDI
            report "Test 3 FAILED: opcode mismatch"
            severity failure;
        assert rd = x"7"
            report "Test 3 FAILED: rd should be 7"
            severity failure;
        assert is_alu = '1'
            report "Test 3 FAILED: is_alu should be '1'"
            severity failure;
        assert use_imm = '1'
            report "Test 3 FAILED: use_imm should be '1'"
            severity failure;
        assert wr_rd = '1'
            report "Test 3 FAILED: wr_rd should be '1'"
            severity failure;
        assert imm = x"DEADBEEF"
            report "Test 3 FAILED: imm mismatch, got 0x" & to_hstring(imm)
            severity failure;
        report "Test 3 PASSED";

        ---------------------------------------------------------------
        -- Test 4: Decode OP_PKT_RD8
        -- Expect: is_pkt_acc='1', wr_rd='1'
        ---------------------------------------------------------------
        report "Test 4: Decode PKT_RD8";

        insn <= ep_make_insn(OP_PKT_RD8, 4, 2, 0, x"00000000");
        wait for CLK_PERIOD;

        assert opcode = OP_PKT_RD8
            report "Test 4 FAILED: opcode mismatch"
            severity failure;
        assert is_pkt_acc = '1'
            report "Test 4 FAILED: is_pkt_acc should be '1'"
            severity failure;
        assert wr_rd = '1'
            report "Test 4 FAILED: wr_rd should be '1' for PKT_RD"
            severity failure;
        assert is_alu = '0'
            report "Test 4 FAILED: is_alu should be '0'"
            severity failure;
        report "Test 4 PASSED";

        ---------------------------------------------------------------
        -- Test 5: Decode OP_ACTION
        -- Expect: is_action='1'
        ---------------------------------------------------------------
        report "Test 5: Decode ACTION";

        insn <= ep_make_insn(OP_ACTION, 0, 0, 0, x"00000001");
        wait for CLK_PERIOD;

        assert opcode = OP_ACTION
            report "Test 5 FAILED: opcode mismatch"
            severity failure;
        assert is_action = '1'
            report "Test 5 FAILED: is_action should be '1'"
            severity failure;
        assert is_alu = '0'
            report "Test 5 FAILED: is_alu should be '0'"
            severity failure;
        assert is_branch = '0'
            report "Test 5 FAILED: is_branch should be '0'"
            severity failure;
        assert wr_rd = '0'
            report "Test 5 FAILED: wr_rd should be '0' for ACTION"
            severity failure;
        report "Test 5 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_ep_isa_decode";
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
