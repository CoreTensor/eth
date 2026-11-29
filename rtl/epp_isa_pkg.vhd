-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- epp_isa_pkg.vhd
-- Standard: VHDL-2008
-- EPP (Ethernet Policy Processor) ISA: Ethernet-specific extensions on top of rv32i_base_pkg

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.rv32i_base_pkg.all;
use work.safe_numeric_pkg.all;

package epp_isa_pkg is

    -- Instruction type
    subtype epp_instr_t is std_logic_vector(31 downto 0);

    ---------------------------------------------------------------------------
    -- Ethernet custom instructions (CUSTOM_0 funct3 encoding)
    ---------------------------------------------------------------------------
    constant EPP_F3_CSRS    : std_logic_vector(2 downto 0) := "000"; -- CSR read: rd <- CSR[csr_addr]
    constant EPP_F3_CSRW    : std_logic_vector(2 downto 0) := "001"; -- CSR write: CSR[csr_addr] <- rs2
    constant EPP_F3_MDIO_RD : std_logic_vector(2 downto 0) := "010"; -- MDIO read: rd <- PHY reg (blocking)
    constant EPP_F3_MDIO_WR : std_logic_vector(2 downto 0) := "011"; -- MDIO write: PHY reg <- rs2 (blocking)
    constant EPP_F3_MBOX_RD : std_logic_vector(2 downto 0) := "100"; -- Read mailbox command word
    constant EPP_F3_MBOX_WR : std_logic_vector(2 downto 0) := "101"; -- Write mailbox response word
    constant EPP_F3_DMA_S   : std_logic_vector(2 downto 0) := "110"; -- Start DMA transfer (reserved)
    constant EPP_F3_HALT    : std_logic_vector(2 downto 0) := "111"; -- Halt core

    ---------------------------------------------------------------------------
    -- EPP CSR addresses (6-bit: funct7[0] & rs1[4:0])
    ---------------------------------------------------------------------------
    constant EPP_CSR_LINK_STATUS    : std_logic_vector(5 downto 0) := "000000"; -- 0x00
    constant EPP_CSR_LINK_CTRL      : std_logic_vector(5 downto 0) := "000001"; -- 0x01
    constant EPP_CSR_MAC_ADDR_LO    : std_logic_vector(5 downto 0) := "000010"; -- 0x02
    constant EPP_CSR_MAC_ADDR_HI    : std_logic_vector(5 downto 0) := "000011"; -- 0x03
    constant EPP_CSR_MBOX_CMD_VALID : std_logic_vector(5 downto 0) := "000100"; -- 0x04
    constant EPP_CSR_MBOX_CMD_OPCODE: std_logic_vector(5 downto 0) := "000101"; -- 0x05
    constant EPP_CSR_MBOX_CMD_PARAM : std_logic_vector(5 downto 0) := "000110"; -- 0x06
    constant EPP_CSR_MBOX_RSP_STATUS: std_logic_vector(5 downto 0) := "000111"; -- 0x07
    constant EPP_CSR_FLOW_CTRL      : std_logic_vector(5 downto 0) := "001000"; -- 0x08
    constant EPP_CSR_PROG_ADDR      : std_logic_vector(5 downto 0) := "001001"; -- 0x09
    constant EPP_CSR_PROG_DATA      : std_logic_vector(5 downto 0) := "001010"; -- 0x0A
    constant EPP_CSR_MAP_CTRL       : std_logic_vector(5 downto 0) := "001011"; -- 0x0B
    constant EPP_CSR_IRQ_STATUS     : std_logic_vector(5 downto 0) := "001100"; -- 0x0C
    constant EPP_CSR_IRQ_MASK       : std_logic_vector(5 downto 0) := "001101"; -- 0x0D
    constant EPP_CSR_FW_VERSION     : std_logic_vector(5 downto 0) := "001110"; -- 0x0E
    constant EPP_CSR_SCRATCH        : std_logic_vector(5 downto 0) := "001111"; -- 0x0F

    -- EPP extension instructions
    function epp_csrs(rd : natural; csr_addr : natural) return std_logic_vector;
    function epp_csrw(csr_addr : natural; rs : natural) return std_logic_vector;
    function epp_mdio_rd(rd : natural; phy_addr : natural; reg_addr : natural) return std_logic_vector;
    function epp_mdio_wr(phy_addr : natural; reg_addr : natural; rs : natural) return std_logic_vector;
    function epp_mbox_rd(rd : natural; field : natural) return std_logic_vector;
    function epp_mbox_wr(field : natural; rs : natural) return std_logic_vector;
    function epp_halt return std_logic_vector;

    -- Compound instruction helpers
    -- rv_li_32: returns pair of instructions (LUI + ADDI) for loading 32-bit immediate
    type epp_instr_pair_t is array (0 to 1) of std_logic_vector(31 downto 0);
    function rv_li_32(rd : natural; imm32 : std_logic_vector(31 downto 0)) return epp_instr_pair_t;

end package epp_isa_pkg;

package body epp_isa_pkg is

    ---------------------------------------------------------------------------
    -- EPP extension instructions
    ---------------------------------------------------------------------------

    -- CSRS: rd <- CSR[addr]
    -- 6-bit address: funct7[0] & rs1[4:0]
    function epp_csrs(rd : natural; csr_addr : natural) return std_logic_vector is
        variable f7 : std_logic_vector(6 downto 0);
    begin
        f7 := (others => '0');
        if csr_addr >= 32 then
            f7(0) := '1';
        end if;
        return rv_r_type(RV_OP_CUSTOM_0, rd, EPP_F3_CSRS, csr_addr mod 32, 0, f7);
    end function;

    -- CSRW: CSR[addr] <- rs
    function epp_csrw(csr_addr : natural; rs : natural) return std_logic_vector is
        variable f7 : std_logic_vector(6 downto 0);
    begin
        f7 := (others => '0');
        if csr_addr >= 32 then
            f7(0) := '1';
        end if;
        return rv_r_type(RV_OP_CUSTOM_0, 0, EPP_F3_CSRW, csr_addr mod 32, rs, f7);
    end function;

    -- MDIO_RD: rd <- PHY[phy_addr].reg[reg_addr]
    -- phy_addr in rs1[4:0], reg_addr in rs2[4:0]
    function epp_mdio_rd(rd : natural; phy_addr : natural; reg_addr : natural) return std_logic_vector is
    begin
        return rv_r_type(RV_OP_CUSTOM_0, rd, EPP_F3_MDIO_RD, phy_addr, reg_addr, "0000000");
    end function;

    -- MDIO_WR: PHY[phy_addr].reg[reg_addr] <- rs
    -- phy_addr in rs1[4:0], reg_addr in funct7[4:0] (we reuse rd field for reg_addr)
    function epp_mdio_wr(phy_addr : natural; reg_addr : natural; rs : natural) return std_logic_vector is
    begin
        return rv_r_type(RV_OP_CUSTOM_0, reg_addr, EPP_F3_MDIO_WR, phy_addr, rs, "0000000");
    end function;

    -- MBOX_RD: rd <- mailbox field (field index in rs1)
    function epp_mbox_rd(rd : natural; field : natural) return std_logic_vector is
    begin
        return rv_r_type(RV_OP_CUSTOM_0, rd, EPP_F3_MBOX_RD, field, 0, "0000000");
    end function;

    -- MBOX_WR: mailbox field <- rs (field index in rs1)
    function epp_mbox_wr(field : natural; rs : natural) return std_logic_vector is
    begin
        return rv_r_type(RV_OP_CUSTOM_0, 0, EPP_F3_MBOX_WR, field, rs, "0000000");
    end function;

    -- HALT: halt core
    function epp_halt return std_logic_vector is
    begin
        return rv_r_type(RV_OP_CUSTOM_0, 0, EPP_F3_HALT, 0, 0, "0000000");
    end function;

    ---------------------------------------------------------------------------
    -- Compound instruction helpers
    ---------------------------------------------------------------------------
    function rv_li_32(rd : natural; imm32 : std_logic_vector(31 downto 0)) return epp_instr_pair_t is
        variable result : epp_instr_pair_t;
        variable upper  : natural;
        variable lower  : integer;
    begin
        -- If bit 11 of the lower 12 bits is set, we need to add 1 to the upper
        -- to compensate for sign-extension of ADDI
        lower := to_integer(signed(imm32(11 downto 0)));
        if imm32(11) = '1' then
            upper := safe_to_nat(unsigned(imm32(31 downto 12))) + 1;
        else
            upper := safe_to_nat(unsigned(imm32(31 downto 12)));
        end if;
        result(0) := rv_lui(rd, upper mod (2**20));
        result(1) := rv_i_type(RV_OP_OP_IMM, rd, RV_F3_ADD, rd, lower);
        return result;
    end function;

end package body epp_isa_pkg;
