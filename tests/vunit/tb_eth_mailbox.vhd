-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_mailbox.vhd
-- Standard: VHDL-2008
-- Testbench for eth_mailbox: BAR2 host-to-firmware command/response mailbox

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;
use work.eth_pkg.all;

entity tb_eth_mailbox is
end entity tb_eth_mailbox;

architecture sim of tb_eth_mailbox is

    constant CLK_PERIOD : time := 10 ns;

    -- BAR2 register offsets
    constant REG_CMD_OPCODE   : natural := 16#0000#;
    constant REG_CMD_PARAM    : natural := 16#0004#;
    constant REG_CMD_DOORBELL : natural := 16#0008#;
    constant REG_RSP_STATUS   : natural := 16#000C#;
    constant REG_RSP_DATA     : natural := 16#0010#;
    constant REG_RSP_ACK      : natural := 16#0014#;
    constant REG_STATUS       : natural := 16#0018#;

    signal clk           : std_logic := '0';
    signal rst           : std_logic := '1';

    signal host_addr     : std_logic_vector(15 downto 0) := (others => '0');
    signal host_wr_data  : std_logic_vector(31 downto 0) := (others => '0');
    signal host_wr_en    : std_logic := '0';
    signal host_rd_data  : std_logic_vector(31 downto 0);
    signal host_rd_en    : std_logic := '0';

    -- Firmware command interface (record output from DUT)
    signal fw_cmd        : mbox_cmd_t;
    signal fw_cmd_ack    : std_logic := '0';

    -- Firmware response interface (record input to DUT)
    signal fw_rsp        : mbox_rsp_t := MBOX_RSP_INIT;
    signal fw_rsp_ack    : std_logic;

    signal irq_pending   : std_logic;

    signal done : boolean := false;

    -- Write a BAR2 register: assert wr_en for one cycle
    procedure host_write(
        signal addr  : out std_logic_vector(15 downto 0);
        signal wdata : out std_logic_vector(31 downto 0);
        signal wen   : out std_logic;
        constant a   : in  natural;
        constant d   : in  std_logic_vector(31 downto 0)) is
    begin
        addr  <= std_logic_vector(to_unsigned(a, 16));
        wdata <= d;
        wen   <= '1';
        wait for CLK_PERIOD;
        wen   <= '0';
        wait for CLK_PERIOD;
    end procedure;

    -- Read a BAR2 register: assert rd_en for one cycle, then capture data
    procedure host_read(
        signal addr  : out std_logic_vector(15 downto 0);
        signal ren   : out std_logic;
        signal rdata : in  std_logic_vector(31 downto 0);
        constant a   : in  natural;
        variable d   : out std_logic_vector(31 downto 0)) is
    begin
        addr <= std_logic_vector(to_unsigned(a, 16));
        ren  <= '1';
        wait for CLK_PERIOD;
        -- rd_en was sampled on the rising edge; RTL latches read data.
        ren  <= '0';
        wait for CLK_PERIOD;
        -- Now rd_data_r is stable after the registered output settles.
        d := rdata;
    end procedure;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT instantiation
    u_dut : entity work.eth_mailbox
        port map (
            clk           => clk,
            rst           => rst,
            host_addr     => host_addr,
            host_wr_data  => host_wr_data,
            host_wr_en    => host_wr_en,
            host_rd_data  => host_rd_data,
            host_rd_en    => host_rd_en,
            fw_cmd        => fw_cmd,
            fw_cmd_ack    => fw_cmd_ack,
            fw_rsp        => fw_rsp,
            fw_rsp_ack    => fw_rsp_ack,
            irq_pending   => irq_pending
        );

    -- Stimulus process
    p_stim : process
        variable rd : std_logic_vector(31 downto 0);
    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        ---------------------------------------------------------------
        -- Test 1: Command submission
        -- Host writes opcode, param, then rings doorbell.
        -- Verify fw_cmd.valid/opcode/param, then FW acks.
        ---------------------------------------------------------------
        report "Test 1: Command submission";

        -- Verify initial state: no command pending
        assert fw_cmd.valid = '0'
            report "Test 1 FAIL: fw_cmd.valid not 0 after reset"
            severity failure;

        -- Host writes CMD_OPCODE = 0x02 (GET_LINK)
        host_write(host_addr, host_wr_data, host_wr_en,
                   REG_CMD_OPCODE, x"00000002");

        -- Host writes CMD_PARAM = 0x00000001
        host_write(host_addr, host_wr_data, host_wr_en,
                   REG_CMD_PARAM, x"00000001");

        -- fw_cmd.valid should still be 0 (no doorbell yet)
        assert fw_cmd.valid = '0'
            report "Test 1 FAIL: fw_cmd.valid asserted before doorbell"
            severity failure;

        -- Host writes CMD_DOORBELL = 0x1
        host_write(host_addr, host_wr_data, host_wr_en,
                   REG_CMD_DOORBELL, x"00000001");

        -- After doorbell write + registered cycle, fw_cmd.valid should be 1
        assert fw_cmd.valid = '1'
            report "Test 1 FAIL: fw_cmd.valid not asserted after doorbell"
            severity failure;

        assert fw_cmd.opcode = x"02"
            report "Test 1 FAIL: fw_cmd.opcode expected 0x02, got 0x" &
                   to_hstring(fw_cmd.opcode)
            severity failure;

        assert fw_cmd.param = x"00000001"
            report "Test 1 FAIL: fw_cmd.param expected 0x00000001, got 0x" &
                   to_hstring(fw_cmd.param)
            severity failure;

        -- FW acknowledges the command
        fw_cmd_ack <= '1';
        wait until rising_edge(clk);
        fw_cmd_ack <= '0';
        wait until rising_edge(clk);

        -- fw_cmd.valid should return to 0
        assert fw_cmd.valid = '0'
            report "Test 1 FAIL: fw_cmd.valid not cleared after ack"
            severity failure;

        report "Test 1 PASSED";

        ---------------------------------------------------------------
        -- Test 2: Response delivery
        -- FW sends response, verify irq_pending, host reads and acks.
        ---------------------------------------------------------------
        report "Test 2: Response delivery";

        -- Verify initial state: no interrupt pending
        assert irq_pending = '0'
            report "Test 2 FAIL: irq_pending not 0 before response"
            severity failure;

        -- FW presents response: status=0x00 (OK), data=0xABCD0001
        fw_rsp.status <= x"00";
        fw_rsp.data   <= x"ABCD0001";
        fw_rsp.valid  <= '1';
        wait until rising_edge(clk);
        fw_rsp.valid  <= '0';
        wait until rising_edge(clk);

        -- irq_pending should be asserted (response latched)
        assert irq_pending = '1'
            report "Test 2 FAIL: irq_pending not asserted after response"
            severity failure;

        -- Host reads RSP_STATUS
        host_read(host_addr, host_rd_en, host_rd_data,
                  REG_RSP_STATUS, rd);
        assert rd(7 downto 0) = x"00"
            report "Test 2 FAIL: RSP_STATUS expected 0x00, got 0x" &
                   to_hstring(rd)
            severity failure;

        -- Host reads RSP_DATA
        host_read(host_addr, host_rd_en, host_rd_data,
                  REG_RSP_DATA, rd);
        assert rd = x"ABCD0001"
            report "Test 2 FAIL: RSP_DATA expected 0xABCD0001, got 0x" &
                   to_hstring(rd)
            severity failure;

        -- Host writes RSP_ACK to acknowledge response
        host_write(host_addr, host_wr_data, host_wr_en,
                   REG_RSP_ACK, x"00000001");

        -- irq_pending should be deasserted
        assert irq_pending = '0'
            report "Test 2 FAIL: irq_pending not cleared after RSP_ACK"
            severity failure;

        report "Test 2 PASSED";

        ---------------------------------------------------------------
        -- Test 3: Full round-trip
        -- Host submits command, FW acks, FW responds, host reads+acks.
        -- Verify clean state at the end.
        ---------------------------------------------------------------
        report "Test 3: Full round-trip";

        -- Host submits command: opcode=0x01, param=0x100
        host_write(host_addr, host_wr_data, host_wr_en,
                   REG_CMD_OPCODE, x"00000001");
        host_write(host_addr, host_wr_data, host_wr_en,
                   REG_CMD_PARAM, x"00000100");
        host_write(host_addr, host_wr_data, host_wr_en,
                   REG_CMD_DOORBELL, x"00000001");

        assert fw_cmd.valid = '1'
            report "Test 3 FAIL: fw_cmd.valid not asserted after doorbell"
            severity failure;

        -- FW acknowledges command
        fw_cmd_ack <= '1';
        wait until rising_edge(clk);
        fw_cmd_ack <= '0';
        wait until rising_edge(clk);

        assert fw_cmd.valid = '0'
            report "Test 3 FAIL: fw_cmd.valid not cleared after ack"
            severity failure;

        -- FW sends response: status=0x00, data=0x42
        fw_rsp.status <= x"00";
        fw_rsp.data   <= x"00000042";
        fw_rsp.valid  <= '1';
        wait until rising_edge(clk);
        fw_rsp.valid  <= '0';
        wait until rising_edge(clk);

        assert irq_pending = '1'
            report "Test 3 FAIL: irq_pending not asserted after response"
            severity failure;

        -- Host reads RSP_STATUS
        host_read(host_addr, host_rd_en, host_rd_data,
                  REG_RSP_STATUS, rd);
        assert rd(7 downto 0) = x"00"
            report "Test 3 FAIL: RSP_STATUS expected 0x00, got 0x" &
                   to_hstring(rd)
            severity failure;

        -- Host reads RSP_DATA
        host_read(host_addr, host_rd_en, host_rd_data,
                  REG_RSP_DATA, rd);
        assert rd = x"00000042"
            report "Test 3 FAIL: RSP_DATA expected 0x00000042, got 0x" &
                   to_hstring(rd)
            severity failure;

        -- Host acks response
        host_write(host_addr, host_wr_data, host_wr_en,
                   REG_RSP_ACK, x"00000001");

        assert irq_pending = '0'
            report "Test 3 FAIL: irq_pending not cleared after ack"
            severity failure;

        -- Verify clean state via STATUS register
        host_read(host_addr, host_rd_en, host_rd_data,
                  REG_STATUS, rd);
        assert rd = x"00000000"
            report "Test 3 FAIL: STATUS expected 0x00, got 0x" &
                   to_hstring(rd)
            severity failure;

        report "Test 3 PASSED";

        ---------------------------------------------------------------
        report "TEST PASSED: tb_eth_mailbox";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
