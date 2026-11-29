-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_epp_core.vhd
-- Standard: VHDL-2008
-- Testbench for epp_core: Ethernet Policy Processor (RV32I control plane)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.epp_isa_pkg.all;
use work.rv32i_base_pkg.all;
use work.epp_ucode_pkg.all;

entity tb_epp_core is
end entity tb_epp_core;

architecture sim of tb_epp_core is

    constant CLK_PERIOD : time := 10 ns;

    signal clk           : std_logic := '0';
    signal rst           : std_logic := '1';

    -- Control
    signal ctrl_enabled  : std_logic := '1';
    signal run           : std_logic := '0';
    signal halted        : std_logic;

    -- IMEM loading
    signal imem_wr_en    : std_logic := '0';
    signal imem_wr_addr  : std_logic_vector(7 downto 0) := (others => '0');
    signal imem_wr_data  : std_logic_vector(31 downto 0) := (others => '0');

    -- MDIO interface (records)
    signal mdio_out      : mdio_req_t;
    signal mdio_in       : mdio_rsp_t := MDIO_RSP_INIT;

    -- Mailbox interface (records)
    signal mbox_cmd_in   : mbox_cmd_t := MBOX_CMD_INIT;
    signal mbox_cmd_ack  : std_logic;
    signal mbox_rsp_out  : mbox_rsp_t;

    -- CSR read/write
    signal csr_link_status : std_logic_vector(31 downto 0) := (others => '0');
    signal csr_mac_addr_lo : std_logic_vector(31 downto 0) := (others => '0');
    signal csr_mac_addr_hi : std_logic_vector(31 downto 0) := (others => '0');
    signal csr_link_ctrl   : std_logic_vector(31 downto 0);
    signal csr_irq_status  : std_logic_vector(31 downto 0) := (others => '0');
    signal csr_irq_mask    : std_logic_vector(31 downto 0);

    -- Flow table (records)
    signal flow_ins_out  : flow_ins_req_t;
    signal flow_ins_in   : flow_ins_rsp_t := FLOW_INS_RSP_INIT;
    signal flow_del_out  : flow_del_req_t;
    signal flow_del_in   : flow_del_rsp_t := FLOW_DEL_RSP_INIT;
    signal flow_flush    : std_logic;

    -- EP-ISA program loading
    signal ep_prog_wr_en   : std_logic;
    signal ep_prog_wr_addr : std_logic_vector(8 downto 0);
    signal ep_prog_wr_data : std_logic_vector(63 downto 0);

    signal sim_done : boolean := false;

    -- Timeout watchdog: maximum cycles before declaring hang
    constant MAX_WAIT_CYCLES : natural := 5000;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not sim_done else '0';

    -- DUT instantiation
    u_dut : entity work.epp_core
        port map (
            clk             => clk,
            rst             => rst,
            ctrl_enabled    => ctrl_enabled,
            run             => run,
            halted          => halted,
            imem_wr_en      => imem_wr_en,
            imem_wr_addr    => imem_wr_addr,
            imem_wr_data    => imem_wr_data,
            mdio_out        => mdio_out,
            mdio_in         => mdio_in,
            mbox_cmd_in     => mbox_cmd_in,
            mbox_cmd_ack    => mbox_cmd_ack,
            mbox_rsp_out    => mbox_rsp_out,
            csr_link_status => csr_link_status,
            csr_mac_addr_lo => csr_mac_addr_lo,
            csr_mac_addr_hi => csr_mac_addr_hi,
            csr_link_ctrl   => csr_link_ctrl,
            csr_irq_status  => csr_irq_status,
            csr_irq_mask    => csr_irq_mask,
            flow_ins_out    => flow_ins_out,
            flow_ins_in     => flow_ins_in,
            flow_del_out    => flow_del_out,
            flow_del_in     => flow_del_in,
            flow_flush      => flow_flush,
            ep_prog_wr_en   => ep_prog_wr_en,
            ep_prog_wr_addr => ep_prog_wr_addr,
            ep_prog_wr_data => ep_prog_wr_data
        );

    -- Stimulus process
    p_stim : process
        variable wait_cnt : natural;

        -- Helper: load instruction into IMEM via write port
        procedure load_imem(addr : natural; data : std_logic_vector(31 downto 0)) is
        begin
            imem_wr_en   <= '1';
            imem_wr_addr <= std_logic_vector(to_unsigned(addr, 8));
            imem_wr_data <= data;
            wait until rising_edge(clk);
            imem_wr_en   <= '0';
            wait until rising_edge(clk);
        end procedure;

        -- Helper: wait for halted or timeout
        procedure wait_for_halt is
        begin
            wait_cnt := 0;
            while halted /= '1' loop
                wait until rising_edge(clk);
                wait_cnt := wait_cnt + 1;
                assert wait_cnt < MAX_WAIT_CYCLES
                    report "TIMEOUT: core did not halt within " &
                           integer'image(MAX_WAIT_CYCLES) & " cycles"
                    severity failure;
            end loop;
        end procedure;

        -- Helper: wait for mbox_rsp_out.valid or timeout
        procedure wait_for_mbox_rsp is
        begin
            wait_cnt := 0;
            while mbox_rsp_out.valid /= '1' loop
                wait until rising_edge(clk);
                wait_cnt := wait_cnt + 1;
                assert wait_cnt < MAX_WAIT_CYCLES
                    report "TIMEOUT: mailbox response not received within " &
                           integer'image(MAX_WAIT_CYCLES) & " cycles"
                    severity failure;
            end loop;
        end procedure;

    begin
        -- Reset
        rst <= '1';
        run <= '0';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: Basic instruction execution (LUI + ADDI + HALT)
        -- Load: LUI x5, 0xDEADB; ADDI x5, x5, -273 (0xEEF sign-extended)
        -- 0xDEADB << 12 = 0xDEADB000
        -- 0xEEF = -273 in 12-bit signed? No.
        -- We want 0xDEADBEEF.
        -- Lower 12 bits: 0xEEF = 3823 decimal, but as sign-extended:
        -- 0xEEF = 0b111011101111 = -273 (sign bit set)
        -- So LUI needs to be 0xDEADC to compensate:
        -- 0xDEADC000 + 0xFFFFFEEF = 0xDEADBEEF
        -- Use rv_li_32 or encode manually:
        -- LUI x5, 0xDEADC (since 0xEEF has bit 11 set)
        -- ADDI x5, x5, -273
        ---------------------------------------------------------------
        report "Test 1: Basic instruction execution (LUI + ADDI + HALT)";

        -- Load a 3-instruction program
        load_imem(0, rv_lui(5, 16#DEADC#));                         -- LUI x5, 0xDEADC
        load_imem(1, rv_i_type(RV_OP_OP_IMM, 5, RV_F3_ADD, 5, -273)); -- ADDI x5, x5, -273
        load_imem(2, epp_halt);                                     -- HALT

        -- Start execution
        run <= '1';
        wait until rising_edge(clk);
        run <= '0';

        -- Wait for halt
        wait_for_halt;

        report "Test 1 PASSED: Core halted after LUI + ADDI + HALT";

        -- Small gap between tests
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 2: MDIO read
        -- Program:
        --   0: MDIO_RD x5, phy=1, reg=0
        --   1: HALT
        -- Provide mdio_in.rd_data = 0x1234 after a few cycles
        ---------------------------------------------------------------
        report "Test 2: MDIO read";

        -- Load program
        load_imem(0, epp_mdio_rd(5, 1, 0));   -- MDIO_RD x5, phy_addr=1, reg_addr=0
        load_imem(1, epp_halt);                -- HALT
        -- Pad with NOP
        load_imem(2, rv_nop);

        -- Prepare MDIO response
        mdio_in.rd_data <= x"1234";
        mdio_in.done <= '0';

        -- Start execution
        run <= '1';
        wait until rising_edge(clk);
        run <= '0';

        -- Wait for MDIO request
        wait_cnt := 0;
        while mdio_out.req /= '1' loop
            wait until rising_edge(clk);
            wait_cnt := wait_cnt + 1;
            assert wait_cnt < MAX_WAIT_CYCLES
                report "TIMEOUT: mdio_out.req not asserted"
                severity failure;
        end loop;

        -- Verify MDIO request fields
        assert mdio_out.phy_addr = "00001"
            report "Test 2 FAILED: mdio_out.phy_addr expected 00001, got " &
                   to_hstring(mdio_out.phy_addr)
            severity failure;

        assert mdio_out.reg_addr = "00000"
            report "Test 2 FAILED: mdio_out.reg_addr expected 00000, got " &
                   to_hstring(mdio_out.reg_addr)
            severity failure;

        assert mdio_out.wr = '0'
            report "Test 2 FAILED: mdio_out.wr should be 0 for read"
            severity failure;

        -- Simulate MDIO completion after a few cycles
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        mdio_in.done <= '1';
        wait until rising_edge(clk);
        mdio_in.done <= '0';

        -- Wait for halt
        wait_for_halt;

        report "Test 2 PASSED: MDIO read completed correctly";

        -- Small gap
        wait until rising_edge(clk);
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 3: Mailbox command handling
        -- Load the microcode from EPP_IMEM_INIT
        -- Assert mbox_cmd_in.valid with opcode=0x02 (GET_LINK)
        -- csr_link_status=0xABCD0001
        -- Verify mbox_rsp_out.valid fires with correct data
        ---------------------------------------------------------------
        report "Test 3: Mailbox command handling (GET_LINK)";

        -- Load full microcode via IMEM write port
        for i in 0 to EPP_IMEM_SIZE-1 loop
            load_imem(i, EPP_IMEM_INIT(i));
        end loop;

        -- Set up link status for reading
        csr_link_status <= x"ABCD0001";

        -- Start execution (microcode runs polling loop)
        run <= '1';
        wait until rising_edge(clk);
        run <= '0';

        -- Let the polling loop run a few iterations
        for i in 0 to 19 loop
            wait until rising_edge(clk);
        end loop;

        -- Assert mailbox command: GET_LINK (opcode 0x02)
        mbox_cmd_in.valid  <= '1';
        mbox_cmd_in.opcode <= x"02";
        mbox_cmd_in.param  <= x"00000000";

        -- Wait for mailbox response
        wait_for_mbox_rsp;

        -- Check response status (should be OK = 0x00)
        assert mbox_rsp_out.status = x"00"
            report "Test 3 FAILED: mbox_rsp_out.status expected 0x00, got 0x" &
                   to_hstring(mbox_rsp_out.status)
            severity failure;

        -- Check response data (should be link_status = 0xABCD0001)
        assert mbox_rsp_out.data = x"ABCD0001"
            report "Test 3 FAILED: mbox_rsp_out.data expected 0xABCD0001, got 0x" &
                   to_hstring(mbox_rsp_out.data)
            severity failure;

        -- Deassert command after ack
        mbox_cmd_in.valid <= '0';

        report "Test 3 PASSED: Mailbox GET_LINK returned correct link status";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_epp_core";
        std.env.stop(0);
        sim_done <= true;
        wait;
    end process;

end architecture sim;
