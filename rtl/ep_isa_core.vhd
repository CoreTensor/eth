-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- ep_isa_core.vhd
-- Standard: VHDL-2008
-- EP-ISA execution core: bounded packet-processing engine
-- Instantiates ep_isa_decode and ep_isa_alu internally.
-- Uses ep_isa_map externally via port interface.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.eth_pkg.all;
use work.ep_isa_pkg.all;
use work.safe_numeric_pkg.all;

entity ep_isa_core is
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        -- Program memory (read-only, external)
        prog_addr    : out std_logic_vector(8 downto 0);   -- up to 512 instructions
        prog_data    : in  std_logic_vector(63 downto 0);  -- instruction word
        -- Control
        start        : in  std_logic;
        done         : out std_logic;
        action_out   : out std_logic_vector(7 downto 0);   -- result action (from r0)
        error        : out std_logic;                       -- execution error
        -- Packet data access (byte-level read)
        pkt_addr     : out std_logic_vector(10 downto 0);  -- up to 2048 bytes
        pkt_data     : in  std_logic_vector(7 downto 0);
        -- Map interface (external ep_isa_map)
        map_lu_out   : out map_lu_req_t;
        map_lu_in    : in  map_lu_rsp_t;
        map_upd_out  : out map_upd_req_t;
        map_upd_in   : in  map_upd_rsp_t;
        map_del_out  : out map_del_req_t;
        map_del_in   : in  map_del_rsp_t;
        -- Flow table lookup interface (external eth_flow_table second port)
        flow_lu_out  : out flow_lu_req_t;
        flow_lu_in   : in  flow_lu_rsp_t
    );
end entity ep_isa_core;

architecture rtl of ep_isa_core is

    -- State machine
    type state_t is (ST_IDLE, ST_FETCH, ST_DECODE, ST_EXECUTE,
                     ST_MAP_WAIT, ST_PKT_WAIT, ST_FLOW_WAIT,
                     ST_DONE, ST_ERROR);
    signal state     : state_t := ST_IDLE;

    -- Register file: 16 x 32-bit
    type regfile_t is array (0 to EP_NUM_REGS - 1) of std_logic_vector(31 downto 0);
    signal regs      : regfile_t := (others => (others => '0'));

    -- Program counter
    signal pc        : unsigned(8 downto 0) := (others => '0');

    -- Budget counters
    signal insn_budget : unsigned(9 downto 0) := to_unsigned(EP_MAX_INSNS, 10);
    signal loop_count  : unsigned(3 downto 0) := (others => '0');
    signal map_budget  : unsigned(3 downto 0) := to_unsigned(EP_MAX_MAP_OPS, 4);

    -- Latched instruction
    signal insn_lat  : std_logic_vector(63 downto 0) := (others => '0');

    -- Condition flags (from CMP)
    signal flags     : std_logic_vector(2 downto 0) := (others => '0');

    -- Decoder outputs
    signal dec_opcode   : std_logic_vector(7 downto 0);
    signal dec_rd       : std_logic_vector(3 downto 0);
    signal dec_rs1      : std_logic_vector(3 downto 0);
    signal dec_rs2      : std_logic_vector(3 downto 0);
    signal dec_imm      : std_logic_vector(31 downto 0);
    signal dec_is_alu   : std_logic;
    signal dec_is_branch: std_logic;
    signal dec_is_pkt   : std_logic;
    signal dec_is_map   : std_logic;
    signal dec_is_action: std_logic;
    signal dec_is_flow  : std_logic;
    signal dec_is_counter: std_logic;
    signal dec_is_meta  : std_logic;
    signal dec_use_imm  : std_logic;
    signal dec_wr_rd    : std_logic;

    -- ALU signals
    signal alu_op_a   : std_logic_vector(31 downto 0);
    signal alu_op_b   : std_logic_vector(31 downto 0);
    signal alu_result : std_logic_vector(31 downto 0);
    signal alu_flags  : std_logic_vector(2 downto 0);

    -- Map operation tracking
    signal map_op_type : std_logic_vector(7 downto 0);
    signal map_dest_rd : std_logic_vector(3 downto 0);

    -- Pkt read tracking
    signal pkt_dest_rd : std_logic_vector(3 downto 0);
    signal pkt_op_type : std_logic_vector(7 downto 0);
    signal pkt_byte_cnt: unsigned(1 downto 0);  -- bytes remaining for 16/32
    signal pkt_accum   : std_logic_vector(31 downto 0);  -- accumulated value
    signal pkt_base_addr : unsigned(10 downto 0);

    -- ACT_PUNT as 8-bit action (action type is in low nibble, extended to 8 bits)
    constant ACT_PUNT_8 : std_logic_vector(7 downto 0) := x"0" & ACT_PUNT;

    -- Internal counter array (8 x 32-bit) for OP_CTR_INC
    type ctr_array_t is array (0 to 7) of unsigned(31 downto 0);
    signal counters : ctr_array_t := (others => (others => '0'));

    -- Flow lookup tracking
    signal flow_dest_rd : std_logic_vector(3 downto 0) := (others => '0');

begin

    -- Instantiate decoder
    u_decode : entity work.ep_isa_decode
        port map (
            insn       => insn_lat,
            opcode     => dec_opcode,
            rd         => dec_rd,
            rs1        => dec_rs1,
            rs2        => dec_rs2,
            imm        => dec_imm,
            is_alu     => dec_is_alu,
            is_branch  => dec_is_branch,
            is_pkt_acc => dec_is_pkt,
            is_meta    => dec_is_meta,
            is_map_op  => dec_is_map,
            is_action  => dec_is_action,
            is_flow_lu => dec_is_flow,
            is_counter => dec_is_counter,
            use_imm    => dec_use_imm,
            wr_rd      => dec_wr_rd
        );

    -- ALU operand muxing
    alu_op_a <= regs(safe_to_nat(unsigned(dec_rs1)));
    alu_op_b <= dec_imm when dec_use_imm = '1'
                else regs(safe_to_nat(unsigned(dec_rs2)));

    -- Instantiate ALU
    u_alu : entity work.ep_isa_alu
        port map (
            opcode    => dec_opcode,
            operand_a => alu_op_a,
            operand_b => alu_op_b,
            result    => alu_result,
            flags_out => alu_flags
        );

    -- Program address output
    prog_addr <= std_logic_vector(pc);

    -- Main state machine
    p_fsm : process(clk)
        variable branch_taken  : boolean;
        variable branch_target : unsigned(8 downto 0);
        variable rd_idx        : natural range 0 to 15;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state       <= ST_IDLE;
                pc          <= (others => '0');
                insn_budget <= to_unsigned(EP_MAX_INSNS, 10);
                loop_count  <= (others => '0');
                map_budget  <= to_unsigned(EP_MAX_MAP_OPS, 4);
                flags       <= (others => '0');
                done        <= '0';
                error       <= '0';
                action_out  <= (others => '0');
                insn_lat    <= (others => '0');
                regs        <= (others => (others => '0'));
                -- Map outputs
                map_lu_out    <= MAP_LU_REQ_INIT;
                map_upd_out   <= MAP_UPD_REQ_INIT;
                map_del_out   <= MAP_DEL_REQ_INIT;
                -- Pkt outputs
                pkt_addr     <= (others => '0');
                pkt_dest_rd  <= (others => '0');
                pkt_op_type  <= (others => '0');
                pkt_byte_cnt <= (others => '0');
                pkt_accum    <= (others => '0');
                pkt_base_addr <= (others => '0');
                -- Map tracking
                map_op_type   <= (others => '0');
                map_dest_rd   <= (others => '0');
                -- Flow
                flow_lu_out   <= FLOW_LU_REQ_INIT;
                flow_dest_rd  <= (others => '0');
                -- Counters
                counters      <= (others => (others => '0'));
            else
                -- Default: deassert single-cycle strobes
                map_lu_out.valid  <= '0';
                map_upd_out.valid <= '0';
                map_del_out.valid <= '0';
                flow_lu_out.valid <= '0';

                case state is

                    when ST_IDLE =>
                        done  <= '0';
                        error <= '0';
                        if start = '1' then
                            -- Reset execution context
                            pc          <= (others => '0');
                            insn_budget <= to_unsigned(EP_MAX_INSNS, 10);
                            loop_count  <= (others => '0');
                            map_budget  <= to_unsigned(EP_MAX_MAP_OPS, 4);
                            flags       <= (others => '0');
                            regs        <= (others => (others => '0'));
                            state       <= ST_FETCH;
                        end if;

                    when ST_FETCH =>
                        -- prog_addr = pc is already driven combinationally
                        -- Latch instruction on next cycle
                        state <= ST_DECODE;

                    when ST_DECODE =>
                        -- Latch the instruction from program memory
                        insn_lat <= prog_data;
                        state    <= ST_EXECUTE;

                    when ST_EXECUTE =>
                        -- Check instruction budget
                        if insn_budget = 0 then
                            state <= ST_ERROR;
                        else
                            insn_budget <= insn_budget - 1;

                            if dec_is_alu = '1' then
                                -- ALU operation
                                rd_idx := safe_to_nat(unsigned(dec_rd));
                                if dec_wr_rd = '1' then
                                    regs(rd_idx) <= alu_result;
                                end if;
                                -- CMP updates flags but doesn't write rd
                                if dec_opcode = OP_CMP then
                                    flags <= alu_flags;
                                end if;
                                pc    <= pc + 1;
                                state <= ST_FETCH;

                            elsif dec_is_branch = '1' then
                                -- Evaluate branch condition
                                branch_taken := false;
                                branch_target := unsigned(dec_imm(8 downto 0));

                                case dec_opcode is
                                    when OP_BEQ =>
                                        branch_taken := flags(FLAG_ZERO) = '1';
                                    when OP_BNE =>
                                        branch_taken := flags(FLAG_ZERO) = '0';
                                    when OP_BLT =>
                                        branch_taken := flags(FLAG_NEG) = '1';
                                    when OP_BGE =>
                                        branch_taken := flags(FLAG_NEG) = '0';
                                    when OP_JMP =>
                                        branch_taken := true;
                                    when others =>
                                        null;
                                end case;

                                if branch_taken then
                                    -- Check backward branch (loop detection)
                                    if branch_target < pc then
                                        if loop_count >= to_unsigned(EP_MAX_LOOP_ITER, 4) then
                                            state <= ST_ERROR;
                                        else
                                            loop_count <= loop_count + 1;
                                            pc    <= branch_target;
                                            state <= ST_FETCH;
                                        end if;
                                    else
                                        pc    <= branch_target;
                                        state <= ST_FETCH;
                                    end if;
                                else
                                    -- Branch not taken: advance
                                    pc    <= pc + 1;
                                    state <= ST_FETCH;
                                end if;

                            elsif dec_is_pkt = '1' then
                                -- Packet byte read: issue address from rs1
                                pkt_dest_rd   <= dec_rd;
                                pkt_op_type   <= dec_opcode;
                                pkt_base_addr <= unsigned(regs(safe_to_nat(unsigned(dec_rs1)))(10 downto 0));
                                pkt_addr      <= regs(safe_to_nat(unsigned(dec_rs1)))(10 downto 0);
                                pkt_accum     <= (others => '0');

                                case dec_opcode is
                                    when OP_PKT_RD8 =>
                                        pkt_byte_cnt <= "00";  -- 1 byte, 0 remaining after first
                                    when OP_PKT_RD16 =>
                                        pkt_byte_cnt <= "01";  -- 2 bytes
                                    when OP_PKT_RD32 =>
                                        pkt_byte_cnt <= "11";  -- 4 bytes
                                    when others =>
                                        pkt_byte_cnt <= "00";
                                end case;

                                state <= ST_PKT_WAIT;

                            elsif dec_is_map = '1' then
                                -- Check map budget
                                if map_budget = 0 then
                                    state <= ST_ERROR;
                                else
                                    map_budget  <= map_budget - 1;
                                    map_op_type <= dec_opcode;
                                    map_dest_rd <= dec_rd;

                                    case dec_opcode is
                                        when OP_MAP_LOOKUP =>
                                            map_lu_out.valid <= '1';
                                            map_lu_out.key   <= regs(safe_to_nat(unsigned(dec_rs1)));

                                        when OP_MAP_UPDATE =>
                                            map_upd_out.valid <= '1';
                                            map_upd_out.key   <= regs(safe_to_nat(unsigned(dec_rs1)));
                                            map_upd_out.value <= regs(safe_to_nat(unsigned(dec_rs2)));

                                        when OP_MAP_DELETE =>
                                            map_del_out.valid <= '1';
                                            map_del_out.key   <= regs(safe_to_nat(unsigned(dec_rs1)));

                                        when others =>
                                            null;
                                    end case;

                                    state <= ST_MAP_WAIT;
                                end if;

                            elsif dec_is_action = '1' then
                                -- ACTION: halt with r0 as action output
                                action_out <= regs(0)(7 downto 0);
                                state      <= ST_DONE;

                            elsif dec_is_flow = '1' then
                                -- FLOW_LOOKUP: build 96-bit key from regs(rs1) & regs(rs2) & imm
                                flow_lu_out.key <= regs(safe_to_nat(unsigned(dec_rs1)))
                                                 & regs(safe_to_nat(unsigned(dec_rs2)))
                                                 & dec_imm;
                                flow_lu_out.valid <= '1';
                                flow_dest_rd      <= dec_rd;
                                state         <= ST_FLOW_WAIT;

                            elsif dec_is_counter = '1' then
                                -- CTR_INC: counters[imm(2:0)] += regs(rs1)
                                counters(safe_to_nat(unsigned(dec_imm(2 downto 0)))) <=
                                    counters(safe_to_nat(unsigned(dec_imm(2 downto 0)))) +
                                    unsigned(regs(safe_to_nat(unsigned(dec_rs1))));
                                pc    <= pc + 1;
                                state <= ST_FETCH;

                            else
                                -- NOP, META_RD: advance PC (treat as NOP)
                                pc    <= pc + 1;
                                state <= ST_FETCH;
                            end if;
                        end if;

                    when ST_PKT_WAIT =>
                        -- One-cycle read latency assumed.
                        -- On first entry we already set pkt_addr.
                        -- Read pkt_data and accumulate big-endian.
                        if pkt_op_type = OP_PKT_RD8 then
                            -- Single byte
                            regs(safe_to_nat(unsigned(pkt_dest_rd))) <=
                                x"000000" & pkt_data;
                            pc    <= pc + 1;
                            state <= ST_FETCH;
                        else
                            -- Multi-byte: shift accumulator and add byte
                            pkt_accum <= pkt_accum(23 downto 0) & pkt_data;
                            if pkt_byte_cnt = 0 then
                                -- Final byte received
                                if pkt_op_type = OP_PKT_RD16 then
                                    regs(safe_to_nat(unsigned(pkt_dest_rd))) <=
                                        x"0000" & pkt_accum(7 downto 0) & pkt_data;
                                else  -- RD32
                                    regs(safe_to_nat(unsigned(pkt_dest_rd))) <=
                                        pkt_accum(23 downto 0) & pkt_data;
                                end if;
                                pc    <= pc + 1;
                                state <= ST_FETCH;
                            else
                                pkt_byte_cnt  <= pkt_byte_cnt - 1;
                                pkt_base_addr <= pkt_base_addr + 1;
                                pkt_addr      <= std_logic_vector(pkt_base_addr + 1);
                            end if;
                        end if;

                    when ST_MAP_WAIT =>
                        -- Wait for map operation to complete
                        case map_op_type is
                            when OP_MAP_LOOKUP =>
                                if map_lu_in.done = '1' then
                                    rd_idx := safe_to_nat(unsigned(map_dest_rd));
                                    if map_lu_in.hit = '1' then
                                        regs(rd_idx) <= map_lu_in.value;
                                    else
                                        regs(rd_idx) <= (others => '0');
                                    end if;
                                    pc    <= pc + 1;
                                    state <= ST_FETCH;
                                end if;

                            when OP_MAP_UPDATE =>
                                if map_upd_in.done = '1' then
                                    pc    <= pc + 1;
                                    state <= ST_FETCH;
                                end if;

                            when OP_MAP_DELETE =>
                                if map_del_in.done = '1' then
                                    pc    <= pc + 1;
                                    state <= ST_FETCH;
                                end if;

                            when others =>
                                state <= ST_ERROR;
                        end case;

                    when ST_FLOW_WAIT =>
                        -- Wait for flow table lookup to complete
                        if flow_lu_in.done = '1' then
                            rd_idx := safe_to_nat(unsigned(flow_dest_rd));
                            -- Pack result: bit 0 = hit, bits 15:8 = action, bits 31:16 unused
                            regs(rd_idx) <= (others => '0');
                            regs(rd_idx)(0) <= flow_lu_in.hit;
                            regs(rd_idx)(15 downto 8) <= flow_lu_in.action;
                            -- Write param into next register (rd+1 mod 16)
                            if rd_idx < 15 then
                                regs(rd_idx + 1) <= flow_lu_in.param;
                            end if;
                            pc    <= pc + 1;
                            state <= ST_FETCH;
                        end if;

                    when ST_DONE =>
                        done  <= '1';
                        error <= '0';
                        state <= ST_IDLE;

                    when ST_ERROR =>
                        done       <= '1';
                        error      <= '1';
                        action_out <= ACT_PUNT_8;
                        state      <= ST_IDLE;

                end case;
            end if;
        end if;
    end process p_fsm;

end architecture rtl;
