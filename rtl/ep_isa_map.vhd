-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- ep_isa_map.vhd
-- Standard: VHDL-2008
-- SRAM-backed key-value map storage for EP-ISA programs
-- Direct-mapped hash table with XOR-fold hash, single-cycle operations

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.eth_pkg.all;
use work.ep_isa_pkg.all;
use work.safe_numeric_pkg.all;

entity ep_isa_map is
    generic (
        G_NUM_ENTRIES : natural := 64
    );
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        -- Lookup
        lu_req       : in  map_lu_req_t;
        lu_rsp       : out map_lu_rsp_t;
        -- Update (insert or overwrite)
        upd_req      : in  map_upd_req_t;
        upd_rsp      : out map_upd_rsp_t;
        upd_ok       : out std_logic;
        -- Delete
        del_req      : in  map_del_req_t;
        del_rsp      : out map_del_rsp_t;
        -- Clear all
        clear        : in  std_logic
    );
end entity ep_isa_map;

architecture rtl of ep_isa_map is

    -- Compute number of index bits needed for G_NUM_ENTRIES
    function clog2(n : natural) return natural is
        variable result : natural := 0;
        variable val    : natural := n - 1;
    begin
        while val > 0 loop
            result := result + 1;
            val    := val / 2;
        end loop;
        return result;
    end function;

    constant C_INDEX_BITS : natural := clog2(G_NUM_ENTRIES);

    -- Fixed key/value widths (matching record types in eth_pkg)
    constant C_KEY_WIDTH   : natural := 32;
    constant C_VALUE_WIDTH : natural := 32;

    -- Entry storage type
    type entry_t is record
        valid : std_logic;
        key   : std_logic_vector(C_KEY_WIDTH - 1 downto 0);
        value : std_logic_vector(C_VALUE_WIDTH - 1 downto 0);
    end record entry_t;

    constant ENTRY_INIT : entry_t := (
        valid => '0',
        key   => (others => '0'),
        value => (others => '0')
    );

    -- Table storage: flat array of entries
    type table_t is array (0 to G_NUM_ENTRIES - 1) of entry_t;

    signal table : table_t := (others => ENTRY_INIT);

    -- Hash function: XOR-fold key to C_INDEX_BITS
    -- Divide key into chunks of C_INDEX_BITS and XOR them together
    function hash_key(key : std_logic_vector(C_KEY_WIDTH - 1 downto 0))
        return natural is
        variable h     : unsigned(C_INDEX_BITS - 1 downto 0);
        variable chunk : unsigned(C_INDEX_BITS - 1 downto 0);
        variable nfull   : natural;
        variable residue : natural;
    begin
        h := (others => '0');
        nfull := C_KEY_WIDTH / C_INDEX_BITS;

        -- XOR full-width chunks
        for i in 0 to nfull - 1 loop
            chunk := unsigned(key(i * C_INDEX_BITS + C_INDEX_BITS - 1
                                  downto i * C_INDEX_BITS));
            h := h xor chunk;
        end loop;

        -- Handle remaining bits (if key width is not a multiple of index bits)
        residue := C_KEY_WIDTH mod C_INDEX_BITS;
        if residue > 0 then
            chunk := (others => '0');
            chunk(residue - 1 downto 0) :=
                unsigned(key(C_KEY_WIDTH - 1 downto nfull * C_INDEX_BITS));
            h := h xor chunk;
        end if;

        return safe_to_nat(h);
    end function;

    -- Output registers
    signal r_lu_done  : std_logic := '0';
    signal r_lu_hit   : std_logic := '0';
    signal r_lu_value : std_logic_vector(31 downto 0) := (others => '0');
    signal r_upd_done : std_logic := '0';
    signal r_upd_ok   : std_logic := '0';
    signal r_del_done : std_logic := '0';

begin

    process(clk)
        variable idx : natural range 0 to G_NUM_ENTRIES - 1;
    begin
        if rising_edge(clk) then
            -- Default: deassert done signals each cycle
            r_lu_done  <= '0';
            r_lu_hit   <= '0';
            r_lu_value <= (others => '0');
            r_upd_done <= '0';
            r_upd_ok   <= '0';
            r_del_done <= '0';

            if rst = '1' then
                -- Reset: invalidate all entries
                for i in 0 to G_NUM_ENTRIES - 1 loop
                    table(i).valid <= '0';
                end loop;

            elsif clear = '1' then
                -- Clear: invalidate all entries
                for i in 0 to G_NUM_ENTRIES - 1 loop
                    table(i).valid <= '0';
                end loop;

            else
                -- Lookup: hash key, check if valid and key matches
                if lu_req.valid = '1' then
                    idx := hash_key(lu_req.key);
                    r_lu_done <= '1';

                    if table(idx).valid = '1' and
                       table(idx).key = lu_req.key then
                        r_lu_hit   <= '1';
                        r_lu_value <= table(idx).value;
                    else
                        r_lu_hit <= '0';
                    end if;
                end if;

                -- Update: hash key, write to slot (overwrite or new)
                if upd_req.valid = '1' then
                    idx := hash_key(upd_req.key);
                    table(idx).valid <= '1';
                    table(idx).key   <= upd_req.key;
                    table(idx).value <= upd_req.value;
                    r_upd_done <= '1';
                    r_upd_ok   <= '1';
                end if;

                -- Delete: hash key, invalidate if matches
                if del_req.valid = '1' then
                    idx := hash_key(del_req.key);
                    r_del_done <= '1';

                    if table(idx).valid = '1' and
                       table(idx).key = del_req.key then
                        table(idx).valid <= '0';
                    end if;
                end if;
            end if;
        end if;
    end process;

    -- Output assignments
    lu_rsp.done  <= r_lu_done;
    lu_rsp.hit   <= r_lu_hit;
    lu_rsp.value <= r_lu_value;
    upd_rsp.done <= r_upd_done;
    upd_ok       <= r_upd_ok;
    del_rsp.done <= r_del_done;

end architecture rtl;
