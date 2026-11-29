-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- epp_ucode_pkg.vhd
-- Standard: VHDL-2008
-- EPP Microcode: RV32I encoded instruction ROM for Ethernet link management
-- Provides EPP_IMEM_INIT for IMEM initialization at elaboration time
-- Pattern: npp_ucode_pkg.vhd

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.epp_isa_pkg.all;
use work.rv32i_base_pkg.all;

package epp_ucode_pkg is

    constant EPP_IMEM_SIZE : positive := 256;
    type epp_imem_t is array (0 to EPP_IMEM_SIZE-1) of std_logic_vector(31 downto 0);

    constant EPP_IMEM_INIT : epp_imem_t;

end package epp_ucode_pkg;

package body epp_ucode_pkg is

    function init_epp_ucode return epp_imem_t is
        -- Register aliases
        constant T0 : natural := RV_REG_T0;
        constant T1 : natural := RV_REG_T1;
        constant T2 : natural := RV_REG_T2;
        constant A0 : natural := RV_REG_A0;
        constant A1 : natural := RV_REG_A1;
        constant A2 : natural := RV_REG_A2;
        constant A3 : natural := RV_REG_A3;

        -- CSR address constants (natural indices)
        constant CSR_LINK_STATUS    : natural := to_integer(unsigned(EPP_CSR_LINK_STATUS));
        constant CSR_LINK_CTRL      : natural := to_integer(unsigned(EPP_CSR_LINK_CTRL));
        constant CSR_MAC_LO         : natural := to_integer(unsigned(EPP_CSR_MAC_ADDR_LO));
        constant CSR_MAC_HI         : natural := to_integer(unsigned(EPP_CSR_MAC_ADDR_HI));
        constant CSR_MBOX_VALID     : natural := to_integer(unsigned(EPP_CSR_MBOX_CMD_VALID));
        constant CSR_MBOX_OPCODE    : natural := to_integer(unsigned(EPP_CSR_MBOX_CMD_OPCODE));
        constant CSR_MBOX_PARAM     : natural := to_integer(unsigned(EPP_CSR_MBOX_CMD_PARAM));
        constant CSR_MBOX_RSP       : natural := to_integer(unsigned(EPP_CSR_MBOX_RSP_STATUS));
        constant CSR_FW_VER         : natural := to_integer(unsigned(EPP_CSR_FW_VERSION));
        constant CSR_PROG_ADDR      : natural := to_integer(unsigned(EPP_CSR_PROG_ADDR));
        constant CSR_PROG_DATA      : natural := to_integer(unsigned(EPP_CSR_PROG_DATA));

        -- Command opcodes
        constant CMD_SET_LINK   : integer := 16#01#;
        constant CMD_GET_LINK   : integer := 16#02#;
        constant CMD_GET_MAC    : integer := 16#03#;
        constant CMD_LOAD_PROG  : integer := 16#04#;
        constant CMD_GET_FW_VER : integer := 16#05#;

        -- Response status codes
        constant RSP_OK    : integer := 0;
        constant RSP_ERROR : integer := 1;

        -- Helper: byte offset for word address in instruction stream
        function woff(word_idx : integer) return integer is
        begin
            return word_idx * 4;
        end function;

        -- Microcode address labels (word addresses)
        constant L_MAIN_LOOP      : natural := 0;   -- Main polling loop
        constant L_HAS_CMD        : natural := 4;   -- Command present, dispatch
        constant L_CMD_SET_LINK   : natural := 21;
        constant L_CMD_GET_LINK   : natural := 30;
        constant L_CMD_GET_MAC    : natural := 40;
        constant L_CMD_LOAD_PROG  : natural := 55;
        constant L_CMD_GET_FW_VER : natural := 70;
        constant L_CMD_DEFAULT    : natural := 80;  -- Unknown command: error
        constant L_RESPOND_OK     : natural := 90;  -- Write OK response + ack + loop
        constant L_RESPOND_ERR    : natural := 100; -- Write error response + ack + loop
        constant L_RESPOND_DATA   : natural := 110; -- Write OK response with data in A2 + ack + loop

        variable rom : epp_imem_t := (others => rv_nop);
    begin

        -----------------------------------------------------------------------
        -- MAIN LOOP (addr 0)
        -- Poll mailbox for pending command
        -----------------------------------------------------------------------
        -- 0: CSRS A0, CSR_MBOX_VALID   -- A0 = mbox_cmd_valid
        rom(L_MAIN_LOOP)     := epp_csrs(A0, CSR_MBOX_VALID);
        -- 1: BNEZ A0, L_HAS_CMD         -- if command pending, go dispatch
        rom(L_MAIN_LOOP + 1) := rv_bnez(A0, woff(L_HAS_CMD - (L_MAIN_LOOP + 1)));
        -- 2: NOP (small delay in polling)
        rom(L_MAIN_LOOP + 2) := rv_nop;
        -- 3: J L_MAIN_LOOP              -- loop back
        rom(L_MAIN_LOOP + 3) := rv_j(woff(L_MAIN_LOOP - (L_MAIN_LOOP + 3)));

        -----------------------------------------------------------------------
        -- HAS_CMD: Read opcode, dispatch (addr 4)
        -----------------------------------------------------------------------
        -- 4: CSRS A1, CSR_MBOX_OPCODE  -- A1 = command opcode
        rom(L_HAS_CMD)       := epp_csrs(A1, CSR_MBOX_OPCODE);

        -- 5: LI T0, CMD_SET_LINK (0x01)
        rom(L_HAS_CMD + 1)   := rv_li(T0, CMD_SET_LINK);
        -- 6: SUB T1, A1, T0
        rom(L_HAS_CMD + 2)   := rv_r_type(RV_OP_OP, T1, RV_FUNCT3_ADD_SUB, A1, T0, RV_FUNCT7_ALT);
        -- 7: BEQZ T1, L_CMD_SET_LINK
        rom(L_HAS_CMD + 3)   := rv_beqz(T1, woff(L_CMD_SET_LINK - (L_HAS_CMD + 3)));

        -- 8: LI T0, CMD_GET_LINK (0x02)
        rom(L_HAS_CMD + 4)   := rv_li(T0, CMD_GET_LINK);
        -- 9: SUB T1, A1, T0
        rom(L_HAS_CMD + 5)   := rv_r_type(RV_OP_OP, T1, RV_FUNCT3_ADD_SUB, A1, T0, RV_FUNCT7_ALT);
        -- 10: BEQZ T1, L_CMD_GET_LINK
        rom(L_HAS_CMD + 6)   := rv_beqz(T1, woff(L_CMD_GET_LINK - (L_HAS_CMD + 6)));

        -- 11: LI T0, CMD_GET_MAC (0x03)
        rom(L_HAS_CMD + 7)   := rv_li(T0, CMD_GET_MAC);
        -- 12: SUB T1, A1, T0
        rom(L_HAS_CMD + 8)   := rv_r_type(RV_OP_OP, T1, RV_FUNCT3_ADD_SUB, A1, T0, RV_FUNCT7_ALT);
        -- 13: BEQZ T1, L_CMD_GET_MAC
        rom(L_HAS_CMD + 9)   := rv_beqz(T1, woff(L_CMD_GET_MAC - (L_HAS_CMD + 9)));

        -- 14: LI T0, CMD_LOAD_PROG (0x04)
        rom(L_HAS_CMD + 10)  := rv_li(T0, CMD_LOAD_PROG);
        -- 15: SUB T1, A1, T0
        rom(L_HAS_CMD + 11)  := rv_r_type(RV_OP_OP, T1, RV_FUNCT3_ADD_SUB, A1, T0, RV_FUNCT7_ALT);
        -- 16: BEQZ T1, L_CMD_LOAD_PROG
        rom(L_HAS_CMD + 12)  := rv_beqz(T1, woff(L_CMD_LOAD_PROG - (L_HAS_CMD + 12)));

        -- 17: LI T0, CMD_GET_FW_VER (0x05)
        rom(L_HAS_CMD + 13)  := rv_li(T0, CMD_GET_FW_VER);
        -- 18: SUB T1, A1, T0
        rom(L_HAS_CMD + 14)  := rv_r_type(RV_OP_OP, T1, RV_FUNCT3_ADD_SUB, A1, T0, RV_FUNCT7_ALT);
        -- 19: BEQZ T1, L_CMD_GET_FW_VER
        rom(L_HAS_CMD + 15)  := rv_beqz(T1, woff(L_CMD_GET_FW_VER - (L_HAS_CMD + 15)));

        -- Default: unknown command
        rom(L_HAS_CMD + 16)  := rv_j(woff(L_CMD_DEFAULT - (L_HAS_CMD + 16)));

        -----------------------------------------------------------------------
        -- CMD_SET_LINK (0x01): Write param to LINK_CTRL CSR (addr 20)
        -----------------------------------------------------------------------
        -- Read command parameter
        rom(L_CMD_SET_LINK)       := epp_csrs(A2, CSR_MBOX_PARAM);
        -- Write to link control CSR
        rom(L_CMD_SET_LINK + 1)   := epp_csrw(CSR_LINK_CTRL, A2);
        -- Jump to respond OK
        rom(L_CMD_SET_LINK + 2)   := rv_j(woff(L_RESPOND_OK - (L_CMD_SET_LINK + 2)));

        -----------------------------------------------------------------------
        -- CMD_GET_LINK (0x02): Read LINK_STATUS CSR, write to response (addr 30)
        -----------------------------------------------------------------------
        -- Read link status
        rom(L_CMD_GET_LINK)       := epp_csrs(A2, CSR_LINK_STATUS);
        -- Jump to respond with data
        rom(L_CMD_GET_LINK + 1)   := rv_j(woff(L_RESPOND_DATA - (L_CMD_GET_LINK + 1)));

        -----------------------------------------------------------------------
        -- CMD_GET_MAC (0x03): Read MAC_ADDR CSRs, write to response (addr 40)
        -- Returns MAC_ADDR_LO in response data
        -----------------------------------------------------------------------
        -- Read MAC address low
        rom(L_CMD_GET_MAC)        := epp_csrs(A2, CSR_MAC_LO);
        -- Jump to respond with data
        rom(L_CMD_GET_MAC + 1)    := rv_j(woff(L_RESPOND_DATA - (L_CMD_GET_MAC + 1)));

        -----------------------------------------------------------------------
        -- CMD_LOAD_PROG (0x04): Copy mailbox data to EP-ISA program space (addr 55)
        -- Param contains the program data word, PROG_ADDR auto-increments
        -----------------------------------------------------------------------
        -- Read command parameter (program data word)
        rom(L_CMD_LOAD_PROG)      := epp_csrs(A2, CSR_MBOX_PARAM);
        -- Write to program data CSR
        rom(L_CMD_LOAD_PROG + 1)  := epp_csrw(CSR_PROG_DATA, A2);
        -- Jump to respond OK
        rom(L_CMD_LOAD_PROG + 2)  := rv_j(woff(L_RESPOND_OK - (L_CMD_LOAD_PROG + 2)));

        -----------------------------------------------------------------------
        -- CMD_GET_FW_VER (0x05): Read FW_VERSION CSR, write to response (addr 70)
        -----------------------------------------------------------------------
        -- Read firmware version
        rom(L_CMD_GET_FW_VER)     := epp_csrs(A2, CSR_FW_VER);
        -- Jump to respond with data
        rom(L_CMD_GET_FW_VER + 1) := rv_j(woff(L_RESPOND_DATA - (L_CMD_GET_FW_VER + 1)));

        -----------------------------------------------------------------------
        -- CMD_DEFAULT: Unknown command, respond with error (addr 80)
        -----------------------------------------------------------------------
        rom(L_CMD_DEFAULT)        := rv_j(woff(L_RESPOND_ERR - L_CMD_DEFAULT));

        -----------------------------------------------------------------------
        -- RESPOND_OK: Write OK status to mailbox response (addr 90)
        -----------------------------------------------------------------------
        -- LI T0, RSP_OK (0)
        rom(L_RESPOND_OK)         := rv_li(T0, RSP_OK);
        -- CSRW CSR_MBOX_RSP, T0
        rom(L_RESPOND_OK + 1)     := epp_csrw(CSR_MBOX_RSP, T0);
        -- Write zero as response data
        rom(L_RESPOND_OK + 2)     := rv_li(T0, 0);
        -- MBOX_WR: write response data (field 0 = status, field 1 = data)
        rom(L_RESPOND_OK + 3)     := epp_mbox_wr(1, T0);
        -- MBOX_WR: ack the command (field 0)
        rom(L_RESPOND_OK + 4)     := epp_mbox_wr(0, T0);
        -- Loop back to main
        rom(L_RESPOND_OK + 5)     := rv_j(woff(L_MAIN_LOOP - (L_RESPOND_OK + 5)));

        -----------------------------------------------------------------------
        -- RESPOND_ERR: Write error status to mailbox response (addr 100)
        -----------------------------------------------------------------------
        -- LI T0, RSP_ERROR (1)
        rom(L_RESPOND_ERR)        := rv_li(T0, RSP_ERROR);
        -- CSRW CSR_MBOX_RSP, T0
        rom(L_RESPOND_ERR + 1)    := epp_csrw(CSR_MBOX_RSP, T0);
        -- Write zero as response data
        rom(L_RESPOND_ERR + 2)    := rv_li(T0, 0);
        -- MBOX_WR: ack the command
        rom(L_RESPOND_ERR + 3)    := epp_mbox_wr(0, T0);
        -- Loop back to main
        rom(L_RESPOND_ERR + 4)    := rv_j(woff(L_MAIN_LOOP - (L_RESPOND_ERR + 4)));

        -----------------------------------------------------------------------
        -- RESPOND_DATA: Write OK status with data in A2 to response (addr 110)
        -----------------------------------------------------------------------
        -- LI T0, RSP_OK (0)
        rom(L_RESPOND_DATA)       := rv_li(T0, RSP_OK);
        -- CSRW CSR_MBOX_RSP, T0
        rom(L_RESPOND_DATA + 1)   := epp_csrw(CSR_MBOX_RSP, T0);
        -- MBOX_WR: write response data (A2)
        rom(L_RESPOND_DATA + 2)   := epp_mbox_wr(1, A2);
        -- MBOX_WR: ack the command
        rom(L_RESPOND_DATA + 3)   := rv_li(T0, 0);
        rom(L_RESPOND_DATA + 4)   := epp_mbox_wr(0, T0);
        -- Loop back to main
        rom(L_RESPOND_DATA + 5)   := rv_j(woff(L_MAIN_LOOP - (L_RESPOND_DATA + 5)));

        return rom;
    end function;

    constant EPP_IMEM_INIT : epp_imem_t := init_epp_ucode;

end package body epp_ucode_pkg;
