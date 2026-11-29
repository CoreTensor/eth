-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_epp_mbox_cmds.vhd
-- Standard: VHDL-2008
-- Tests all EPP mailbox command handlers through epp_core with full microcode:
-- SET_LINK, GET_LINK, GET_MAC, GET_FW_VER, Unknown cmd, Sequential, Rapid-fire

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.epp_isa_pkg.all;
use work.epp_ucode_pkg.all;

entity tb_epp_mbox_cmds is
end entity tb_epp_mbox_cmds;

architecture sim of tb_epp_mbox_cmds is

    constant CLK_PERIOD : time := 10 ns;

    signal clk           : std_logic := '0';
    signal rst           : std_logic := '1';
    signal ctrl_enabled  : std_logic := '1';
    signal run           : std_logic := '0';
    signal halted        : std_logic;

    signal imem_wr_en    : std_logic := '0';
    signal imem_wr_addr  : std_logic_vector(7 downto 0) := (others => '0');
    signal imem_wr_data  : std_logic_vector(31 downto 0) := (others => '0');

    -- MDIO interface (records)
    signal mdio_out_sig  : mdio_req_t;
    signal mdio_in_sig   : mdio_rsp_t := MDIO_RSP_INIT;

    -- Mailbox interface (records)
    signal mbox_cmd_in   : mbox_cmd_t := MBOX_CMD_INIT;
    signal mbox_cmd_ack  : std_logic;
    signal mbox_rsp_out  : mbox_rsp_t;

    -- Flow table interface (records)
    signal flow_ins_out  : flow_ins_req_t;
    signal flow_ins_in   : flow_ins_rsp_t := FLOW_INS_RSP_INIT;
    signal flow_del_out  : flow_del_req_t;
    signal flow_del_in   : flow_del_rsp_t := FLOW_DEL_RSP_INIT;
    signal flow_flush    : std_logic;

    -- EP-ISA program loading
    signal ep_prog_wr_en   : std_logic;
    signal ep_prog_wr_addr : std_logic_vector(8 downto 0);
    signal ep_prog_wr_data : std_logic_vector(63 downto 0);

    signal csr_link_status : std_logic_vector(31 downto 0) := (others => '0');
    signal csr_mac_addr_lo : std_logic_vector(31 downto 0) := (others => '0');
    signal csr_mac_addr_hi : std_logic_vector(31 downto 0) := (others => '0');
    signal csr_link_ctrl   : std_logic_vector(31 downto 0);
    signal csr_irq_status  : std_logic_vector(31 downto 0) := (others => '0');
    signal csr_irq_mask    : std_logic_vector(31 downto 0);

    signal sim_done : boolean := false;
    constant MAX_WAIT_CYCLES : natural := 5000;

begin

    clk <= not clk after CLK_PERIOD / 2 when not sim_done else '0';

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
            mdio_out        => mdio_out_sig,
            mdio_in         => mdio_in_sig,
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

    p_stim : process
        variable wait_cnt : natural;

        procedure load_imem(addr : natural; data : std_logic_vector(31 downto 0)) is
        begin
            imem_wr_en   <= '1';
            imem_wr_addr <= std_logic_vector(to_unsigned(addr, 8));
            imem_wr_data <= data;
            wait until rising_edge(clk);
            imem_wr_en   <= '0';
            wait until rising_edge(clk);
        end procedure;

        procedure wait_for_mbox_rsp is
        begin
            wait_cnt := 0;
            while mbox_rsp_out.valid /= '1' loop
                wait until rising_edge(clk);
                wait_cnt := wait_cnt + 1;
                assert wait_cnt < MAX_WAIT_CYCLES
                    report "TIMEOUT: mailbox response not received"
                    severity failure;
            end loop;
        end procedure;

        procedure send_cmd(opcode : std_logic_vector(7 downto 0);
                           param  : std_logic_vector(31 downto 0)) is
        begin
            mbox_cmd_in.valid  <= '1';
            mbox_cmd_in.opcode <= opcode;
            mbox_cmd_in.param  <= param;
            wait_for_mbox_rsp;
        end procedure;

        procedure deassert_cmd is
        begin
            mbox_cmd_in.valid <= '0';
            -- Wait for ack to propagate and polling loop to restart
            for i in 0 to 49 loop
                wait until rising_edge(clk);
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

        -- Load full microcode
        for i in 0 to EPP_IMEM_SIZE-1 loop
            load_imem(i, EPP_IMEM_INIT(i));
        end loop;

        -- Set up hardware CSR values
        csr_link_status <= x"ABCD0001";
        csr_mac_addr_lo <= x"CAFEBABE";
        csr_mac_addr_hi <= x"00000001";

        -- Start execution (microcode runs polling loop)
        run <= '1';
        wait until rising_edge(clk);
        run <= '0';

        -- Let polling loop stabilize
        for i in 0 to 49 loop
            wait until rising_edge(clk);
        end loop;

        ---------------------------------------------------------------
        -- Test 1: SET_LINK (opcode=0x01, param=0x0000BEEF)
        ---------------------------------------------------------------
        report "Test 1: SET_LINK";
        send_cmd(x"01", x"0000BEEF");

        assert mbox_rsp_out.status = x"00"
            report "Test 1 FAILED: rsp_status expected 0x00, got 0x" &
                   to_hstring(mbox_rsp_out.status)
            severity failure;
        assert csr_link_ctrl = x"0000BEEF"
            report "Test 1 FAILED: csr_link_ctrl expected 0x0000BEEF, got 0x" &
                   to_hstring(csr_link_ctrl)
            severity failure;
        report "Test 1 PASSED: SET_LINK";
        deassert_cmd;

        ---------------------------------------------------------------
        -- Test 2: GET_LINK (opcode=0x02)
        ---------------------------------------------------------------
        report "Test 2: GET_LINK";
        send_cmd(x"02", x"00000000");

        assert mbox_rsp_out.status = x"00"
            report "Test 2 FAILED: rsp_status" severity failure;
        assert mbox_rsp_out.data = x"ABCD0001"
            report "Test 2 FAILED: rsp_data expected 0xABCD0001, got 0x" &
                   to_hstring(mbox_rsp_out.data)
            severity failure;
        report "Test 2 PASSED: GET_LINK";
        deassert_cmd;

        ---------------------------------------------------------------
        -- Test 3: GET_MAC (opcode=0x03)
        ---------------------------------------------------------------
        report "Test 3: GET_MAC";
        send_cmd(x"03", x"00000000");

        assert mbox_rsp_out.status = x"00"
            report "Test 3 FAILED: rsp_status" severity failure;
        assert mbox_rsp_out.data = x"CAFEBABE"
            report "Test 3 FAILED: rsp_data expected 0xCAFEBABE, got 0x" &
                   to_hstring(mbox_rsp_out.data)
            severity failure;
        report "Test 3 PASSED: GET_MAC";
        deassert_cmd;

        ---------------------------------------------------------------
        -- Test 4: GET_FW_VER (opcode=0x05)
        -- FW version from DMEM word 0 = 0x2D485445 ("ETH-" LE)
        ---------------------------------------------------------------
        report "Test 4: GET_FW_VER";
        send_cmd(x"05", x"00000000");

        assert mbox_rsp_out.status = x"00"
            report "Test 4 FAILED: rsp_status" severity failure;
        assert mbox_rsp_out.data = x"2D485445"
            report "Test 4 FAILED: rsp_data expected 0x2D485445, got 0x" &
                   to_hstring(mbox_rsp_out.data)
            severity failure;
        report "Test 4 PASSED: GET_FW_VER";
        deassert_cmd;

        ---------------------------------------------------------------
        -- Test 5: Unknown command (opcode=0xFF -> error status)
        ---------------------------------------------------------------
        report "Test 5: Unknown command";
        send_cmd(x"FF", x"00000000");

        assert mbox_rsp_out.status = x"01"
            report "Test 5 FAILED: rsp_status expected 0x01 (error), got 0x" &
                   to_hstring(mbox_rsp_out.status)
            severity failure;
        report "Test 5 PASSED: Unknown command returns error";
        deassert_cmd;

        ---------------------------------------------------------------
        -- Test 6: Sequential (SET_LINK then GET_LINK returns SET value)
        ---------------------------------------------------------------
        report "Test 6: Sequential SET_LINK then GET_LINK";
        send_cmd(x"01", x"12345678");  -- SET_LINK
        assert mbox_rsp_out.status = x"00"
            report "Test 6a FAILED: SET rsp_status" severity failure;
        assert csr_link_ctrl = x"12345678"
            report "Test 6a FAILED: csr_link_ctrl" severity failure;
        deassert_cmd;

        -- Update link_status to reflect the newly-set value
        csr_link_status <= x"12345678";
        wait until rising_edge(clk);

        send_cmd(x"02", x"00000000");  -- GET_LINK
        assert mbox_rsp_out.status = x"00"
            report "Test 6b FAILED: GET rsp_status" severity failure;
        assert mbox_rsp_out.data = x"12345678"
            report "Test 6b FAILED: GET rsp_data expected 0x12345678, got 0x" &
                   to_hstring(mbox_rsp_out.data)
            severity failure;
        report "Test 6 PASSED: Sequential SET+GET";
        deassert_cmd;

        ---------------------------------------------------------------
        -- Test 7: Rapid-fire (3 commands back-to-back)
        ---------------------------------------------------------------
        report "Test 7: Rapid-fire 3 commands";
        csr_link_status <= x"DEADBEEF";
        csr_mac_addr_lo <= x"C0FFEE00";
        wait until rising_edge(clk);

        -- Command 1: GET_LINK
        send_cmd(x"02", x"00000000");
        assert mbox_rsp_out.status = x"00" and mbox_rsp_out.data = x"DEADBEEF"
            report "Test 7a FAILED: GET_LINK" severity failure;
        deassert_cmd;

        -- Command 2: GET_MAC
        send_cmd(x"03", x"00000000");
        assert mbox_rsp_out.status = x"00" and mbox_rsp_out.data = x"C0FFEE00"
            report "Test 7b FAILED: GET_MAC" severity failure;
        deassert_cmd;

        -- Command 3: GET_FW_VER
        send_cmd(x"05", x"00000000");
        assert mbox_rsp_out.status = x"00" and mbox_rsp_out.data = x"2D485445"
            report "Test 7c FAILED: GET_FW_VER" severity failure;
        deassert_cmd;

        report "Test 7 PASSED: Rapid-fire 3 commands";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_epp_mbox_cmds";
        sim_done <= true;
        std.env.stop(0);
        wait;
    end process;

end architecture sim;
