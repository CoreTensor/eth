-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_flow_table.vhd
-- Standard: VHDL-2008
-- Hash-based exact-match flow table for packet classification
-- 4-way set-associative with XOR-fold hash, 2-cycle lookup

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.safe_numeric_pkg.all;

entity eth_flow_table is
    generic (
        G_NUM_ENTRIES : natural := 256;
        G_NUM_WAYS    : natural := 4
    );
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        -- Lookup interface
        lu_req       : in  flow_lu_req_t;
        lu_rsp       : out flow_lu_rsp_t;
        -- Insert interface
        ins_req      : in  flow_ins_req_t;
        ins_rsp      : out flow_ins_rsp_t;
        -- Delete interface
        del_req      : in  flow_del_req_t;
        del_rsp      : out flow_del_rsp_t;
        -- Flush
        flush        : in  std_logic;
        -- Second lookup port (for EP-ISA, independent of first)
        lu2_req      : in  flow_lu_req_t;
        lu2_rsp      : out flow_lu_rsp_t
    );
end entity eth_flow_table;

architecture rtl of eth_flow_table is

    constant C_NUM_SETS : natural := G_NUM_ENTRIES / G_NUM_WAYS;

    -- Compute number of index bits needed for C_NUM_SETS
    -- For default 64 sets, this is 6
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

    -- At least 1 bit so hash arithmetic never divides by zero
    constant C_INDEX_BITS : natural := maximum(1, clog2(C_NUM_SETS));

    -- Entry storage type
    type entry_t is record
        valid  : std_logic;
        key    : std_logic_vector(95 downto 0);
        action : std_logic_vector(7 downto 0);
        param  : std_logic_vector(31 downto 0);
    end record entry_t;

    constant ENTRY_INIT : entry_t := (
        valid  => '0',
        key    => (others => '0'),
        action => (others => '0'),
        param  => (others => '0')
    );

    -- Table storage: array of sets, each set has G_NUM_WAYS entries
    type way_array_t is array (0 to G_NUM_WAYS - 1) of entry_t;
    type table_t is array (0 to C_NUM_SETS - 1) of way_array_t;

    signal table : table_t := (others => (others => ENTRY_INIT));

    -- Hash function: XOR-fold 96-bit key to C_INDEX_BITS
    -- Divide key into chunks of C_INDEX_BITS and XOR them together.
    -- Uses ceiling division so no key bits are dropped when 96 is
    -- not evenly divisible by C_INDEX_BITS; the last chunk is zero-padded.
    constant C_NUM_CHUNKS : natural := (96 + C_INDEX_BITS - 1) / C_INDEX_BITS;

    function hash_key(key : std_logic_vector(95 downto 0)) return natural is
        variable h     : unsigned(C_INDEX_BITS - 1 downto 0);
        variable chunk : unsigned(C_INDEX_BITS - 1 downto 0);
        variable lo    : natural;
        variable hi    : natural;
        variable padded : std_logic_vector(C_NUM_CHUNKS * C_INDEX_BITS - 1 downto 0);
    begin
        -- Zero-pad key to an exact multiple of C_INDEX_BITS
        padded := (others => '0');
        padded(95 downto 0) := key;

        h := (others => '0');
        for i in 0 to C_NUM_CHUNKS - 1 loop
            lo := i * C_INDEX_BITS;
            hi := lo + C_INDEX_BITS - 1;
            chunk := unsigned(padded(hi downto lo));
            h := h xor chunk;
        end loop;
        return safe_to_nat(h) mod C_NUM_SETS;
    end function;

    -- Output registers
    signal r_lu_done   : std_logic := '0';
    signal r_lu_hit    : std_logic := '0';
    signal r_lu_action : std_logic_vector(7 downto 0) := (others => '0');
    signal r_lu_param  : std_logic_vector(31 downto 0) := (others => '0');
    signal r_ins_done  : std_logic := '0';
    signal r_ins_ok    : std_logic := '0';
    signal r_del_done  : std_logic := '0';

    -- Second lookup port registers
    signal r_lu2_done   : std_logic := '0';
    signal r_lu2_hit    : std_logic := '0';
    signal r_lu2_action : std_logic_vector(7 downto 0) := (others => '0');
    signal r_lu2_param  : std_logic_vector(31 downto 0) := (others => '0');

    -- 2-cycle lookup pipeline registers
    signal lu_pending    : std_logic := '0';
    signal lu_set_idx_r  : natural range 0 to C_NUM_SETS - 1 := 0;
    signal lu_key_r      : std_logic_vector(95 downto 0) := (others => '0');

    signal lu2_pending   : std_logic := '0';
    signal lu2_set_idx_r : natural range 0 to C_NUM_SETS - 1 := 0;
    signal lu2_key_r     : std_logic_vector(95 downto 0) := (others => '0');

begin

    process(clk)
        variable set_idx   : natural range 0 to C_NUM_SETS - 1;
        variable hit_found : boolean;
        variable ins_placed : boolean;
    begin
        if rising_edge(clk) then
            -- Default: deassert done signals each cycle
            r_lu_done  <= '0';
            r_lu_hit   <= '0';
            r_lu_action <= (others => '0');
            r_lu_param  <= (others => '0');
            r_ins_done  <= '0';
            r_ins_ok    <= '0';
            r_del_done  <= '0';
            r_lu2_done  <= '0';
            r_lu2_hit   <= '0';
            r_lu2_action <= (others => '0');
            r_lu2_param  <= (others => '0');

            if rst = '1' then
                -- Reset: invalidate all entries
                for s in 0 to C_NUM_SETS - 1 loop
                    for w in 0 to G_NUM_WAYS - 1 loop
                        table(s)(w).valid <= '0';
                    end loop;
                end loop;
                lu_pending  <= '0';
                lu2_pending <= '0';

            elsif flush = '1' then
                -- Flush: invalidate all entries
                for s in 0 to C_NUM_SETS - 1 loop
                    for w in 0 to G_NUM_WAYS - 1 loop
                        table(s)(w).valid <= '0';
                    end loop;
                end loop;
                lu_pending  <= '0';
                lu2_pending <= '0';

            else
                -- Lookup port 1: 2-cycle pipeline
                -- Cycle 1: compute hash, register set_idx + key
                if lu_req.valid = '1' and lu_pending = '0' then
                    lu_set_idx_r <= hash_key(lu_req.key);
                    lu_key_r     <= lu_req.key;
                    lu_pending   <= '1';
                end if;

                -- Cycle 2: 4-way compare using registered values
                if lu_pending = '1' then
                    hit_found := false;

                    for w in 0 to G_NUM_WAYS - 1 loop
                        if table(lu_set_idx_r)(w).valid = '1' and
                           table(lu_set_idx_r)(w).key = lu_key_r then
                            r_lu_hit    <= '1';
                            r_lu_action <= table(lu_set_idx_r)(w).action;
                            r_lu_param  <= table(lu_set_idx_r)(w).param;
                            hit_found := true;
                        end if;
                    end loop;

                    r_lu_done <= '1';

                    if not hit_found then
                        r_lu_hit <= '0';
                    end if;

                    lu_pending <= '0';
                end if;

                -- Insert: single-cycle (no critical path concern)
                if ins_req.valid = '1' then
                    set_idx := hash_key(ins_req.key);
                    ins_placed := false;

                    -- First pass: find an invalid (empty) way
                    for w in 0 to G_NUM_WAYS - 1 loop
                        if not ins_placed and table(set_idx)(w).valid = '0' then
                            table(set_idx)(w).valid  <= '1';
                            table(set_idx)(w).key    <= ins_req.key;
                            table(set_idx)(w).action <= ins_req.action;
                            table(set_idx)(w).param  <= ins_req.param;
                            ins_placed := true;
                        end if;
                    end loop;

                    -- No empty way: replace way 0
                    if not ins_placed then
                        table(set_idx)(0).valid  <= '1';
                        table(set_idx)(0).key    <= ins_req.key;
                        table(set_idx)(0).action <= ins_req.action;
                        table(set_idx)(0).param  <= ins_req.param;
                    end if;

                    r_ins_done <= '1';
                    r_ins_ok   <= '1';
                end if;

                -- Delete: single-cycle
                if del_req.valid = '1' then
                    set_idx := hash_key(del_req.key);

                    for w in 0 to G_NUM_WAYS - 1 loop
                        if table(set_idx)(w).valid = '1' and
                           table(set_idx)(w).key = del_req.key then
                            table(set_idx)(w).valid <= '0';
                        end if;
                    end loop;

                    r_del_done <= '1';
                end if;

                -- Lookup port 2: 2-cycle pipeline
                -- Cycle 1: compute hash, register set_idx + key
                if lu2_req.valid = '1' and lu2_pending = '0' then
                    lu2_set_idx_r <= hash_key(lu2_req.key);
                    lu2_key_r     <= lu2_req.key;
                    lu2_pending   <= '1';
                end if;

                -- Cycle 2: 4-way compare using registered values
                if lu2_pending = '1' then
                    hit_found := false;

                    for w in 0 to G_NUM_WAYS - 1 loop
                        if table(lu2_set_idx_r)(w).valid = '1' and
                           table(lu2_set_idx_r)(w).key = lu2_key_r then
                            r_lu2_hit    <= '1';
                            r_lu2_action <= table(lu2_set_idx_r)(w).action;
                            r_lu2_param  <= table(lu2_set_idx_r)(w).param;
                            hit_found := true;
                        end if;
                    end loop;

                    r_lu2_done <= '1';

                    if not hit_found then
                        r_lu2_hit <= '0';
                    end if;

                    lu2_pending <= '0';
                end if;
            end if;
        end if;
    end process;

    -- Output assignments
    lu_rsp.done   <= r_lu_done;
    lu_rsp.hit    <= r_lu_hit;
    lu_rsp.action <= r_lu_action;
    lu_rsp.param  <= r_lu_param;
    ins_rsp.done   <= r_ins_done;
    ins_rsp.ok     <= r_ins_ok;
    del_rsp.done   <= r_del_done;
    lu2_rsp.done   <= r_lu2_done;
    lu2_rsp.hit    <= r_lu2_hit;
    lu2_rsp.action <= r_lu2_action;
    lu2_rsp.param  <= r_lu2_param;

end architecture rtl;
