-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- epp_dmem_pkg.vhd
-- Standard: VHDL-2008
-- EPP DMEM region constants and elaboration-time initialization
-- Pre-populates firmware version string in 16KB DMEM
-- Pattern: npp_dmem_pkg.vhd

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package epp_dmem_pkg is

    constant EPP_DMEM_SIZE_WORDS : positive := 4096;  -- 16KB = 4096 x 32-bit

    -- DMEM region base addresses (32-bit word addresses)
    constant DMEM_FW_VERSION_BASE   : natural := 16#000#;  -- 0x000-0x00F: Firmware version string
    constant DMEM_MBOX_CMD_BASE     : natural := 16#100#;  -- 0x100-0x1FF: Mailbox command buffer
    constant DMEM_MBOX_RSP_BASE     : natural := 16#200#;  -- 0x200-0x2FF: Mailbox response buffer

    type epp_dmem_t is array (0 to EPP_DMEM_SIZE_WORDS-1) of std_logic_vector(31 downto 0);

    constant EPP_DMEM_INIT : epp_dmem_t;

end package epp_dmem_pkg;

package body epp_dmem_pkg is

    function init_epp_dmem return epp_dmem_t is
        variable mem : epp_dmem_t := (others => (others => '0'));
    begin
        -----------------------------------------------------------------------
        -- Firmware version string: "ETH-FW-1.0\0" (ASCII packed into words, LE)
        -- Word 0: 'E'=0x45, 'T'=0x54, 'H'=0x48, '-'=0x2D
        -- Word 1: 'F'=0x46, 'W'=0x57, '-'=0x2D, '1'=0x31
        -- Word 2: '.'=0x2E, '0'=0x30, '\0'=0x00, '\0'=0x00
        -----------------------------------------------------------------------
        mem(DMEM_FW_VERSION_BASE + 0) := x"2D485445";  -- "ETH-" (LE)
        mem(DMEM_FW_VERSION_BASE + 1) := x"312D5746";  -- "FW-1" (LE)
        mem(DMEM_FW_VERSION_BASE + 2) := x"0000302E";  -- ".0\0\0" (LE)

        -- Remaining words in version area (0x003-0x00F) are zero
        -- Mailbox command buffer (0x100-0x1FF) is zero
        -- Mailbox response buffer (0x200-0x2FF) is zero

        return mem;
    end function;

    constant EPP_DMEM_INIT : epp_dmem_t := init_epp_dmem;

end package body epp_dmem_pkg;
