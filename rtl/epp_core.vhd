-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- epp_core.vhd
-- Standard: VHDL-2008
-- EPP (Ethernet Policy Processor): RV32I subset + Ethernet-specific extensions
-- Pattern: npp_core.vhd (NVMe Policy Processor)
-- Reference: epp_isa_pkg.vhd for instruction encodings

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.eth_pkg.all;
use work.epp_isa_pkg.all;
use work.rv32i_base_pkg.all;
use work.epp_ucode_pkg.all;
use work.epp_dmem_pkg.all;
use work.safe_numeric_pkg.all;

entity epp_core is
    port (
        clk           : in  std_logic;
        rst           : in  std_logic;
        -- Control
        ctrl_enabled  : in  std_logic;
        run           : in  std_logic;
        halted        : out std_logic;
        -- IMEM loading
        imem_wr_en    : in  std_logic;
        imem_wr_addr  : in  std_logic_vector(7 downto 0);
        imem_wr_data  : in  std_logic_vector(31 downto 0);
        -- MDIO interface (directly connected)
        mdio_out      : out mdio_req_t;
        mdio_in       : in  mdio_rsp_t;
        -- Mailbox interface
        mbox_cmd_in   : in  mbox_cmd_t;
        mbox_cmd_ack  : out std_logic;
        mbox_rsp_out  : out mbox_rsp_t;
        -- CSR read/write to ETH registers
        csr_link_status : in  std_logic_vector(31 downto 0);
        csr_mac_addr_lo : in  std_logic_vector(31 downto 0);
        csr_mac_addr_hi : in  std_logic_vector(31 downto 0);
        csr_link_ctrl   : out std_logic_vector(31 downto 0);
        csr_irq_status  : in  std_logic_vector(31 downto 0);
        csr_irq_mask    : out std_logic_vector(31 downto 0);
        -- Flow table management
        flow_ins_out    : out flow_ins_req_t;
        flow_ins_in     : in  flow_ins_rsp_t;
        flow_del_out    : out flow_del_req_t;
        flow_del_in     : in  flow_del_rsp_t;
        flow_flush      : out std_logic;
        -- EP-ISA program loading
        ep_prog_wr_en   : out std_logic;
        ep_prog_wr_addr : out std_logic_vector(8 downto 0);
        ep_prog_wr_data : out std_logic_vector(63 downto 0)
    );
end entity epp_core;

architecture rtl of epp_core is

    ---------------------------------------------------------------------------
    -- Pipeline states
    ---------------------------------------------------------------------------
    type state_t is (
        S_IDLE,         -- Waiting for run
        S_FETCH,        -- Fetch instruction from IMEM
        S_DECODE,       -- Decode instruction (combinational, advance)
        S_EXECUTE,      -- Execute ALU/branch/custom ops
        S_MEMORY,       -- Memory access (load/store to DMEM)
        S_WRITEBACK,    -- Write result to GPRs, advance PC
        S_WAIT_MDIO,    -- Wait for mdio_done
        S_WAIT_FLOW,    -- Wait for flow table ins/del
        S_HALT          -- Core halted
    );

    signal state : state_t := S_IDLE;

    ---------------------------------------------------------------------------
    -- Register file
    ---------------------------------------------------------------------------
    type gpr_array_t is array (0 to 31) of std_logic_vector(31 downto 0);
    signal gprs : gpr_array_t := (others => (others => '0'));

    ---------------------------------------------------------------------------
    -- Instruction and data memory
    ---------------------------------------------------------------------------
    constant IMEM_SIZE_WORDS : positive := 256;
    constant DMEM_SIZE_WORDS : positive := 4096;

    type imem_t is array (0 to IMEM_SIZE_WORDS-1) of std_logic_vector(31 downto 0);

    function init_imem return imem_t is
        variable mem : imem_t := (others => rv_nop);
    begin
        for i in EPP_IMEM_INIT'range loop
            mem(i) := EPP_IMEM_INIT(i);
        end loop;
        return mem;
    end function;

    signal imem : imem_t := init_imem;
    signal dmem : epp_dmem_t := EPP_DMEM_INIT;

    ---------------------------------------------------------------------------
    -- Program counter
    ---------------------------------------------------------------------------
    signal pc       : unsigned(31 downto 0) := (others => '0');
    signal pc_next  : unsigned(31 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Current instruction
    ---------------------------------------------------------------------------
    signal instr    : std_logic_vector(31 downto 0) := (others => '0');

    -- Decoded fields (active after S_DECODE)
    signal opcode   : std_logic_vector(6 downto 0) := (others => '0');
    signal rd_addr  : unsigned(4 downto 0) := (others => '0');
    signal funct3   : std_logic_vector(2 downto 0) := (others => '0');
    signal rs1_addr : unsigned(4 downto 0) := (others => '0');
    signal rs2_addr : unsigned(4 downto 0) := (others => '0');
    signal funct7   : std_logic_vector(6 downto 0) := (others => '0');
    signal rs1_data : std_logic_vector(31 downto 0) := (others => '0');
    signal rs2_data : std_logic_vector(31 downto 0) := (others => '0');

    -- Immediates
    signal imm_i    : signed(31 downto 0) := (others => '0');
    signal imm_s    : signed(31 downto 0) := (others => '0');
    signal imm_b    : signed(31 downto 0) := (others => '0');
    signal imm_u    : signed(31 downto 0) := (others => '0');
    signal imm_j    : signed(31 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Writeback
    ---------------------------------------------------------------------------
    signal wb_data  : std_logic_vector(31 downto 0) := (others => '0');
    signal wb_en    : std_logic := '0';

    ---------------------------------------------------------------------------
    -- Memory access
    ---------------------------------------------------------------------------
    signal mem_addr : unsigned(31 downto 0) := (others => '0');
    signal mem_we   : std_logic := '0';

    ---------------------------------------------------------------------------
    -- CSR register file (16 registers, indexed by EPP_CSR_* addresses)
    ---------------------------------------------------------------------------
    type csr_array_t is array (0 to 31) of std_logic_vector(31 downto 0);
    signal csrs_r : csr_array_t := (others => (others => '0'));

    ---------------------------------------------------------------------------
    -- MDIO output registers
    ---------------------------------------------------------------------------
    signal mdio_req_r      : std_logic := '0';
    signal mdio_wr_r       : std_logic := '0';
    signal mdio_phy_addr_r : std_logic_vector(4 downto 0) := (others => '0');
    signal mdio_reg_addr_r : std_logic_vector(4 downto 0) := (others => '0');
    signal mdio_wr_data_r  : std_logic_vector(15 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Mailbox output registers
    ---------------------------------------------------------------------------
    signal mbox_cmd_ack_r  : std_logic := '0';
    signal mbox_rsp_valid_r: std_logic := '0';
    signal mbox_rsp_status_r : std_logic_vector(7 downto 0) := (others => '0');
    signal mbox_rsp_data_r : std_logic_vector(31 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- CSR output registers
    ---------------------------------------------------------------------------
    signal csr_link_ctrl_r : std_logic_vector(31 downto 0) := (others => '0');
    signal csr_irq_mask_r  : std_logic_vector(31 downto 0) := (others => '0');

    ---------------------------------------------------------------------------
    -- Halted flag
    ---------------------------------------------------------------------------
    signal halted_r : std_logic := '1';

    ---------------------------------------------------------------------------
    -- Flow table management registers
    ---------------------------------------------------------------------------
    signal flow_key_r       : std_logic_vector(95 downto 0) := (others => '0');
    signal flow_action_r    : std_logic_vector(7 downto 0) := (others => '0');
    signal flow_param_r     : std_logic_vector(31 downto 0) := (others => '0');
    signal flow_ins_valid_r : std_logic := '0';
    signal flow_del_valid_r : std_logic := '0';
    signal flow_flush_r     : std_logic := '0';
    signal flow_wait_ins    : std_logic := '0';  -- waiting for insert done
    signal flow_wait_del    : std_logic := '0';  -- waiting for delete done

    ---------------------------------------------------------------------------
    -- EP-ISA program loading registers
    ---------------------------------------------------------------------------
    signal prog_addr_r     : unsigned(8 downto 0) := (others => '0');
    signal prog_data_lo_r  : std_logic_vector(31 downto 0) := (others => '0');
    signal prog_wr_en_r    : std_logic := '0';

    ---------------------------------------------------------------------------
    -- ALU temporaries
    ---------------------------------------------------------------------------
    signal alu_eq   : std_logic := '0';
    signal alu_lt   : std_logic := '0';
    signal alu_ltu  : std_logic := '0';

begin

    ---------------------------------------------------------------------------
    -- Output assignments
    ---------------------------------------------------------------------------
    halted        <= halted_r;
    mdio_out.req      <= mdio_req_r;
    mdio_out.wr       <= mdio_wr_r;
    mdio_out.phy_addr <= mdio_phy_addr_r;
    mdio_out.reg_addr <= mdio_reg_addr_r;
    mdio_out.wr_data  <= mdio_wr_data_r;
    mbox_cmd_ack      <= mbox_cmd_ack_r;
    mbox_rsp_out.valid  <= mbox_rsp_valid_r;
    mbox_rsp_out.status <= mbox_rsp_status_r;
    mbox_rsp_out.data   <= mbox_rsp_data_r;
    csr_link_ctrl       <= csr_link_ctrl_r;
    csr_irq_mask        <= csr_irq_mask_r;
    flow_ins_out.valid  <= flow_ins_valid_r;
    flow_ins_out.key    <= flow_key_r;
    flow_ins_out.action <= flow_action_r;
    flow_ins_out.param  <= flow_param_r;
    flow_del_out.valid  <= flow_del_valid_r;
    flow_del_out.key    <= flow_key_r;
    flow_flush          <= flow_flush_r;
    ep_prog_wr_en   <= prog_wr_en_r;
    ep_prog_wr_addr <= std_logic_vector(prog_addr_r);
    ep_prog_wr_data <= rs2_data & prog_data_lo_r;  -- hi & lo

    ---------------------------------------------------------------------------
    -- Combinational decode
    ---------------------------------------------------------------------------
    opcode   <= instr(RV_OPCODE_HI downto RV_OPCODE_LO);
    rd_addr  <= unsigned(instr(RV_RD_HI downto RV_RD_LO));
    funct3   <= instr(RV_FUNCT3_HI downto RV_FUNCT3_LO);
    rs1_addr <= unsigned(instr(RV_RS1_HI downto RV_RS1_LO));
    rs2_addr <= unsigned(instr(RV_RS2_HI downto RV_RS2_LO));
    funct7   <= instr(RV_FUNCT7_HI downto RV_FUNCT7_LO);

    -- Register read (combinational, x0 = 0)
    rs1_data <= (others => '0') when rs1_addr = 0 else gprs(safe_to_nat(rs1_addr));
    rs2_data <= (others => '0') when rs2_addr = 0 else gprs(safe_to_nat(rs2_addr));

    -- Immediate decode (combinational)
    imm_i <= rv_imm_i(instr);
    imm_s <= rv_imm_s(instr);
    imm_b <= rv_imm_b(instr);
    imm_u <= rv_imm_u(instr);
    imm_j <= rv_imm_j(instr);

    -- ALU comparisons (combinational)
    alu_eq  <= '1' when rs1_data = rs2_data else '0';
    alu_lt  <= '1' when signed(rs1_data) < signed(rs2_data) else '0';
    alu_ltu <= '1' when unsigned(rs1_data) < unsigned(rs2_data) else '0';

    ---------------------------------------------------------------------------
    -- Instruction memory write (microcode loading)
    ---------------------------------------------------------------------------
    p_imem_wr : process(clk)
    begin
        if rising_edge(clk) then
            if imem_wr_en = '1' then
                if safe_to_nat(unsigned(imem_wr_addr)) < IMEM_SIZE_WORDS then
                    imem(safe_to_nat(unsigned(imem_wr_addr))) <= imem_wr_data;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Main core FSM
    ---------------------------------------------------------------------------
    p_core : process(clk)
        variable alu_tmp    : signed(32 downto 0);
        variable take_branch: std_logic;
        variable mem_word   : std_logic_vector(31 downto 0);
        variable mem_word_addr : unsigned(11 downto 0);
        variable csr_addr_v : natural;
    begin
        if rising_edge(clk) then
            if rst = '1' or ctrl_enabled = '0' then
                state <= S_IDLE;
                pc <= (others => '0');
                instr <= (others => '0');
                wb_data <= (others => '0');
                wb_en <= '0';
                mem_addr <= (others => '0');
                mem_we <= '0';
                halted_r <= '1';
                mdio_req_r <= '0';
                mdio_wr_r <= '0';
                mdio_phy_addr_r <= (others => '0');
                mdio_reg_addr_r <= (others => '0');
                mdio_wr_data_r <= (others => '0');
                mbox_cmd_ack_r <= '0';
                mbox_rsp_valid_r <= '0';
                mbox_rsp_status_r <= (others => '0');
                mbox_rsp_data_r <= (others => '0');
                csr_link_ctrl_r <= (others => '0');
                csr_irq_mask_r <= (others => '0');
                csrs_r <= (others => (others => '0'));
                flow_ins_valid_r <= '0';
                flow_del_valid_r <= '0';
                flow_flush_r     <= '0';
                flow_key_r       <= (others => '0');
                flow_action_r    <= (others => '0');
                flow_param_r     <= (others => '0');
                flow_wait_ins    <= '0';
                flow_wait_del    <= '0';
                prog_addr_r      <= (others => '0');
                prog_data_lo_r   <= (others => '0');
                prog_wr_en_r     <= '0';
            else
                -- Defaults (pulse signals cleared each cycle)
                wb_en <= '0';
                mem_we <= '0';
                mbox_cmd_ack_r <= '0';
                mbox_rsp_valid_r <= '0';
                flow_ins_valid_r <= '0';
                flow_del_valid_r <= '0';
                flow_flush_r     <= '0';
                prog_wr_en_r     <= '0';

                case state is
                    -------------------------------------------------------
                    -- IDLE: Wait for run signal
                    -------------------------------------------------------
                    when S_IDLE =>
                        halted_r <= '1';
                        mdio_req_r <= '0';

                        if run = '1' then
                            halted_r <= '0';
                            pc <= (others => '0');
                            state <= S_FETCH;
                        end if;

                    -------------------------------------------------------
                    -- FETCH: read instruction from IMEM
                    -------------------------------------------------------
                    when S_FETCH =>
                        if safe_to_nat(pc(9 downto 2)) < IMEM_SIZE_WORDS then
                            instr <= imem(safe_to_nat(pc(9 downto 2)));
                        else
                            instr <= (others => '0'); -- NOP on out-of-bounds
                        end if;
                        state <= S_DECODE;

                    -------------------------------------------------------
                    -- DECODE: fields decoded combinationally, advance
                    -------------------------------------------------------
                    when S_DECODE =>
                        pc_next <= pc + 4;
                        state <= S_EXECUTE;

                    -------------------------------------------------------
                    -- EXECUTE: all instruction logic
                    -------------------------------------------------------
                    when S_EXECUTE =>
                        case opcode is

                            -- LUI
                            when RV_OP_LUI =>
                                wb_data <= std_logic_vector(imm_u);
                                wb_en <= '1';
                                state <= S_WRITEBACK;

                            -- AUIPC
                            when RV_OP_AUIPC =>
                                wb_data <= std_logic_vector(signed(pc) + imm_u);
                                wb_en <= '1';
                                state <= S_WRITEBACK;

                            -- JAL
                            when RV_OP_JAL =>
                                wb_data <= std_logic_vector(pc + 4);
                                pc_next <= unsigned(signed(pc) + imm_j);
                                wb_en <= '1';
                                state <= S_WRITEBACK;

                            -- JALR
                            when RV_OP_JALR =>
                                wb_data <= std_logic_vector(pc + 4);
                                pc_next <= unsigned((signed(rs1_data) + imm_i)) and not to_unsigned(1, 32);
                                wb_en <= '1';
                                state <= S_WRITEBACK;

                            -- BRANCH
                            when RV_OP_BRANCH =>
                                take_branch := '0';
                                case funct3 is
                                    when RV_FUNCT3_BEQ  => take_branch := alu_eq;
                                    when RV_FUNCT3_BNE  => take_branch := not alu_eq;
                                    when RV_FUNCT3_BLT  => take_branch := alu_lt;
                                    when RV_FUNCT3_BGE  => take_branch := not alu_lt;
                                    when RV_FUNCT3_BLTU => take_branch := alu_ltu;
                                    when RV_FUNCT3_BGEU => take_branch := not alu_ltu;
                                    when others => null;
                                end case;
                                if take_branch = '1' then
                                    pc_next <= unsigned(signed(pc) + imm_b);
                                end if;
                                state <= S_WRITEBACK;

                            -- LOAD (word only)
                            when RV_OP_LOAD =>
                                mem_addr <= unsigned(signed(rs1_data) + imm_i);
                                mem_we <= '0';
                                state <= S_MEMORY;

                            -- STORE (word only)
                            when RV_OP_STORE =>
                                mem_addr <= unsigned(signed(rs1_data) + imm_s);
                                mem_we <= '1';
                                state <= S_MEMORY;

                            -- OP-IMM
                            when RV_OP_OP_IMM =>
                                case funct3 is
                                    when RV_FUNCT3_ADD_SUB =>
                                        alu_tmp := resize(signed(rs1_data), 33) + resize(imm_i, 33);
                                        wb_data <= std_logic_vector(alu_tmp(31 downto 0));
                                    when RV_FUNCT3_SLT =>
                                        if signed(rs1_data) < imm_i then
                                            wb_data <= x"00000001";
                                        else
                                            wb_data <= x"00000000";
                                        end if;
                                    when RV_FUNCT3_SLTU =>
                                        if unsigned(rs1_data) < unsigned(std_logic_vector(imm_i)) then
                                            wb_data <= x"00000001";
                                        else
                                            wb_data <= x"00000000";
                                        end if;
                                    when RV_FUNCT3_XOR =>
                                        wb_data <= rs1_data xor std_logic_vector(imm_i);
                                    when RV_FUNCT3_OR =>
                                        wb_data <= rs1_data or std_logic_vector(imm_i);
                                    when RV_FUNCT3_AND =>
                                        wb_data <= rs1_data and std_logic_vector(imm_i);
                                    when RV_FUNCT3_SLL =>
                                        wb_data <= std_logic_vector(
                                            shift_left(unsigned(rs1_data),
                                                       safe_to_nat(unsigned(instr(24 downto 20)))));
                                    when RV_FUNCT3_SRL_SRA =>
                                        if funct7(5) = '1' then
                                            wb_data <= std_logic_vector(
                                                shift_right(signed(rs1_data),
                                                            safe_to_nat(unsigned(instr(24 downto 20)))));
                                        else
                                            wb_data <= std_logic_vector(
                                                shift_right(unsigned(rs1_data),
                                                            safe_to_nat(unsigned(instr(24 downto 20)))));
                                        end if;
                                    when others =>
                                        wb_data <= (others => '0');
                                end case;
                                wb_en <= '1';
                                state <= S_WRITEBACK;

                            -- OP (R-type)
                            when RV_OP_OP =>
                                case funct3 is
                                    when RV_FUNCT3_ADD_SUB =>
                                        if funct7(5) = '1' then
                                            alu_tmp := resize(signed(rs1_data), 33) - resize(signed(rs2_data), 33);
                                        else
                                            alu_tmp := resize(signed(rs1_data), 33) + resize(signed(rs2_data), 33);
                                        end if;
                                        wb_data <= std_logic_vector(alu_tmp(31 downto 0));
                                    when RV_FUNCT3_SLL =>
                                        wb_data <= std_logic_vector(
                                            shift_left(unsigned(rs1_data),
                                                       safe_to_nat(unsigned(rs2_data(4 downto 0)))));
                                    when RV_FUNCT3_SLT =>
                                        if signed(rs1_data) < signed(rs2_data) then
                                            wb_data <= x"00000001";
                                        else
                                            wb_data <= x"00000000";
                                        end if;
                                    when RV_FUNCT3_SLTU =>
                                        if unsigned(rs1_data) < unsigned(rs2_data) then
                                            wb_data <= x"00000001";
                                        else
                                            wb_data <= x"00000000";
                                        end if;
                                    when RV_FUNCT3_XOR =>
                                        wb_data <= rs1_data xor rs2_data;
                                    when RV_FUNCT3_SRL_SRA =>
                                        if funct7(5) = '1' then
                                            wb_data <= std_logic_vector(
                                                shift_right(signed(rs1_data),
                                                            safe_to_nat(unsigned(rs2_data(4 downto 0)))));
                                        else
                                            wb_data <= std_logic_vector(
                                                shift_right(unsigned(rs1_data),
                                                            safe_to_nat(unsigned(rs2_data(4 downto 0)))));
                                        end if;
                                    when RV_FUNCT3_OR =>
                                        wb_data <= rs1_data or rs2_data;
                                    when RV_FUNCT3_AND =>
                                        wb_data <= rs1_data and rs2_data;
                                    when others =>
                                        wb_data <= (others => '0');
                                end case;
                                wb_en <= '1';
                                state <= S_WRITEBACK;

                            -- SYSTEM (EBREAK = halt)
                            when RV_OP_SYSTEM =>
                                state <= S_HALT;

                            -----------------------------------------------
                            -- CUSTOM-0: Ethernet extensions
                            -----------------------------------------------
                            when RV_OP_CUSTOM_0 =>
                                case funct3 is

                                    -- CSRS: rd <- CSR[addr]
                                    -- 6-bit address: funct7[0] & rs1[4:0]
                                    when EPP_F3_CSRS =>
                                        csr_addr_v := safe_to_nat(unsigned(funct7(0) & std_logic_vector(rs1_addr)));
                                        -- Map hardware CSRs
                                        case csr_addr_v is
                                            when 16#00# => wb_data <= csr_link_status;  -- LINK_STATUS (hw read)
                                            when 16#02# => wb_data <= csr_mac_addr_lo;  -- MAC_ADDR_LO (hw read)
                                            when 16#03# => wb_data <= csr_mac_addr_hi;  -- MAC_ADDR_HI (hw read)
                                            when 16#04# =>                              -- MBOX_CMD_VALID (hw read)
                                                wb_data <= (31 downto 1 => '0') & mbox_cmd_in.valid;
                                            when 16#05# =>                              -- MBOX_CMD_OPCODE (hw read)
                                                wb_data <= x"000000" & mbox_cmd_in.opcode;
                                            when 16#06# => wb_data <= mbox_cmd_in.param;   -- MBOX_CMD_PARAM (hw read)
                                            when 16#0C# => wb_data <= csr_irq_status;   -- IRQ_STATUS (hw read)
                                            when 16#0E# =>                              -- FW_VERSION (from DMEM)
                                                wb_data <= dmem(DMEM_FW_VERSION_BASE);
                                            when others =>
                                                if csr_addr_v < 32 then
                                                    wb_data <= csrs_r(csr_addr_v);
                                                else
                                                    wb_data <= (others => '0');
                                                end if;
                                        end case;
                                        wb_en <= '1';
                                        state <= S_WRITEBACK;

                                    -- CSRW: CSR[addr] <- rs2
                                    when EPP_F3_CSRW =>
                                        csr_addr_v := safe_to_nat(unsigned(funct7(0) & std_logic_vector(rs1_addr)));
                                        -- Write to software CSRs
                                        if csr_addr_v < 32 then
                                            csrs_r(csr_addr_v) <= rs2_data;
                                        end if;
                                        -- Side effects on specific CSRs
                                        case csr_addr_v is
                                            when 16#01# => -- LINK_CTRL
                                                csr_link_ctrl_r <= rs2_data;
                                            when 16#07# => -- MBOX_RSP_STATUS
                                                mbox_rsp_status_r <= rs2_data(7 downto 0);
                                            when 16#09# => -- PROG_ADDR
                                                prog_addr_r <= unsigned(rs2_data(8 downto 0));
                                            when 16#0A# => -- PROG_DATA_LO (latched)
                                                prog_data_lo_r <= rs2_data;
                                            when 16#0B# => -- PROG_DATA_HI (triggers write, auto-incr)
                                                prog_wr_en_r <= '1';
                                                prog_addr_r  <= prog_addr_r + 1;
                                            when 16#0D# => -- IRQ_MASK
                                                csr_irq_mask_r <= rs2_data;
                                            -- Flow table CSRs (0x10-0x15)
                                            when 16#10# => -- FLOW_KEY_0 (bits 31:0)
                                                flow_key_r(31 downto 0) <= rs2_data;
                                            when 16#11# => -- FLOW_KEY_1 (bits 63:32)
                                                flow_key_r(63 downto 32) <= rs2_data;
                                            when 16#12# => -- FLOW_KEY_2 (bits 95:64)
                                                flow_key_r(95 downto 64) <= rs2_data;
                                            when 16#13# => -- FLOW_ACTION
                                                flow_action_r <= rs2_data(7 downto 0);
                                            when 16#14# => -- FLOW_PARAM
                                                flow_param_r <= rs2_data;
                                            when 16#15# => -- FLOW_CTRL: decode op
                                                case rs2_data(3 downto 0) is
                                                    when EP_FLOW_INSERT =>
                                                        flow_ins_valid_r <= '1';
                                                        flow_wait_ins    <= '1';
                                                        flow_wait_del    <= '0';
                                                        state <= S_WAIT_FLOW;
                                                    when EP_FLOW_DELETE =>
                                                        flow_del_valid_r <= '1';
                                                        flow_wait_ins    <= '0';
                                                        flow_wait_del    <= '1';
                                                        state <= S_WAIT_FLOW;
                                                    when EP_FLOW_FLUSH =>
                                                        flow_flush_r <= '1';
                                                    when others => null;
                                                end case;
                                            when others => null;
                                        end case;
                                        -- Don't advance to S_WRITEBACK if going to S_WAIT_FLOW
                                        if csr_addr_v /= 16#15# or
                                           (rs2_data(3 downto 0) /= EP_FLOW_INSERT and
                                            rs2_data(3 downto 0) /= EP_FLOW_DELETE) then
                                            state <= S_WRITEBACK;
                                        end if;

                                    -- MDIO_RD: Issue MDIO read, go to S_WAIT_MDIO
                                    -- phy_addr = rs1[4:0], reg_addr = rs2[4:0]
                                    when EPP_F3_MDIO_RD =>
                                        mdio_req_r <= '1';
                                        mdio_wr_r <= '0';
                                        mdio_phy_addr_r <= std_logic_vector(rs1_addr);
                                        mdio_reg_addr_r <= std_logic_vector(rs2_addr);
                                        state <= S_WAIT_MDIO;

                                    -- MDIO_WR: Issue MDIO write, go to S_WAIT_MDIO
                                    -- phy_addr = rs1[4:0], reg_addr = rd[4:0], data = rs2[15:0]
                                    when EPP_F3_MDIO_WR =>
                                        mdio_req_r <= '1';
                                        mdio_wr_r <= '1';
                                        mdio_phy_addr_r <= std_logic_vector(rs1_addr);
                                        mdio_reg_addr_r <= std_logic_vector(rd_addr);
                                        mdio_wr_data_r <= rs2_data(15 downto 0);
                                        state <= S_WAIT_MDIO;

                                    -- MBOX_RD: Read mailbox field -> rd (via CSRs)
                                    -- field index in rs1
                                    when EPP_F3_MBOX_RD =>
                                        case safe_to_nat(rs1_addr) is
                                            when 0 => wb_data <= (31 downto 1 => '0') & mbox_cmd_in.valid;
                                            when 1 => wb_data <= x"000000" & mbox_cmd_in.opcode;
                                            when 2 => wb_data <= mbox_cmd_in.param;
                                            when others => wb_data <= (others => '0');
                                        end case;
                                        wb_en <= '1';
                                        state <= S_WRITEBACK;

                                    -- MBOX_WR: Write mailbox response
                                    -- field index in rs1, data in rs2
                                    when EPP_F3_MBOX_WR =>
                                        case safe_to_nat(rs1_addr) is
                                            when 0 => -- Ack: deassert command, assert response valid
                                                mbox_cmd_ack_r <= '1';
                                                mbox_rsp_valid_r <= '1';
                                            when 1 => -- Response data
                                                mbox_rsp_data_r <= rs2_data;
                                            when others => null;
                                        end case;
                                        state <= S_WRITEBACK;

                                    -- RESERVED: DMA burst instruction, not implemented
                                    when EPP_F3_DMA_S =>
                                        state <= S_WRITEBACK;

                                    -- HALT: Go to S_HALT
                                    when EPP_F3_HALT =>
                                        state <= S_HALT;

                                    when others =>
                                        state <= S_WRITEBACK;
                                end case;

                            -- Unknown opcode
                            when others =>
                                state <= S_WRITEBACK;

                        end case;

                    -------------------------------------------------------
                    -- MEMORY: load/store to DMEM (word only)
                    -------------------------------------------------------
                    when S_MEMORY =>
                        mem_word_addr := mem_addr(13 downto 2);

                        if mem_we = '1' then
                            -- Store word
                            if safe_to_nat(mem_word_addr) < DMEM_SIZE_WORDS then
                                dmem(safe_to_nat(mem_word_addr)) <= rs2_data;
                            end if;
                        else
                            -- Load word
                            if safe_to_nat(mem_word_addr) < DMEM_SIZE_WORDS then
                                mem_word := dmem(safe_to_nat(mem_word_addr));
                            else
                                mem_word := (others => '0');
                            end if;
                            wb_data <= mem_word;
                            wb_en <= '1';
                        end if;
                        state <= S_WRITEBACK;

                    -------------------------------------------------------
                    -- WRITEBACK: update GPRs and PC
                    -------------------------------------------------------
                    when S_WRITEBACK =>
                        if wb_en = '1' and rd_addr /= 0 then
                            gprs(safe_to_nat(rd_addr)) <= wb_data;
                        end if;
                        pc <= pc_next;
                        state <= S_FETCH;

                    -------------------------------------------------------
                    -- WAIT_MDIO: wait for mdio_done
                    -------------------------------------------------------
                    when S_WAIT_MDIO =>
                        if mdio_in.done = '1' then
                            mdio_req_r <= '0';
                            -- If it was a read, capture result to rd
                            if mdio_wr_r = '0' then
                                wb_data <= x"0000" & mdio_in.rd_data;
                                wb_en <= '1';
                            end if;
                            pc <= pc_next;
                            state <= S_WRITEBACK;
                        end if;

                    -------------------------------------------------------
                    -- WAIT_FLOW: wait for flow table insert/delete done
                    -------------------------------------------------------
                    when S_WAIT_FLOW =>
                        if flow_wait_ins = '1' and flow_ins_in.done = '1' then
                            flow_wait_ins <= '0';
                            -- Store ok flag in rd
                            wb_data <= (31 downto 1 => '0') & flow_ins_in.ok;
                            wb_en <= '1';
                            pc <= pc_next;
                            state <= S_WRITEBACK;
                        elsif flow_wait_del = '1' and flow_del_in.done = '1' then
                            flow_wait_del <= '0';
                            pc <= pc_next;
                            state <= S_WRITEBACK;
                        end if;

                    -------------------------------------------------------
                    -- HALT: core stopped
                    -------------------------------------------------------
                    when S_HALT =>
                        halted_r <= '1';
                        mdio_req_r <= '0';
                        state <= S_IDLE;

                    when others =>
                        state <= S_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
