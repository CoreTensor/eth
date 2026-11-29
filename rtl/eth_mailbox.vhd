-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_mailbox.vhd
-- Standard: VHDL-2008
-- BAR2 command/response mailbox interface between host and firmware.
-- Host writes commands via BAR2 registers; firmware reads them.
-- Firmware writes responses; host reads them via BAR2 registers.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.eth_pkg.all;

entity eth_mailbox is
    port (
        clk             : in  std_logic;
        rst             : in  std_logic;
        -- AXI4-Lite slave (from host via BAR2)
        -- Simplified: just addr/data/wr/rd interface
        host_addr       : in  std_logic_vector(15 downto 0);  -- BAR2 offset
        host_wr_data    : in  std_logic_vector(31 downto 0);
        host_wr_en      : in  std_logic;
        host_rd_data    : out std_logic_vector(31 downto 0);
        host_rd_en      : in  std_logic;
        -- Firmware interface (to epp_core)
        fw_cmd          : out mbox_cmd_t;       -- Command (valid, opcode, param)
        fw_cmd_ack      : in  std_logic;        -- FW consumed the command
        fw_rsp          : in  mbox_rsp_t;       -- Response (valid, status, data; .ack unused)
        fw_rsp_ack      : out std_logic;        -- Host consumed the response
        -- Interrupt
        irq_pending     : out std_logic         -- Response available for host
    );
end entity eth_mailbox;

architecture rtl of eth_mailbox is

    -- BAR2 register offsets
    constant REG_CMD_OPCODE   : unsigned(15 downto 0) := x"0000";
    constant REG_CMD_PARAM    : unsigned(15 downto 0) := x"0004";
    constant REG_CMD_DOORBELL : unsigned(15 downto 0) := x"0008";
    constant REG_RSP_STATUS   : unsigned(15 downto 0) := x"000C";
    constant REG_RSP_DATA     : unsigned(15 downto 0) := x"0010";
    constant REG_RSP_ACK      : unsigned(15 downto 0) := x"0014";
    constant REG_STATUS       : unsigned(15 downto 0) := x"0018";

    -- Command-side registers
    signal cmd_opcode_r  : std_logic_vector(7 downto 0);
    signal cmd_param_r   : std_logic_vector(31 downto 0);
    signal cmd_valid_r   : std_logic;

    -- Response-side registers
    signal rsp_status_r  : std_logic_vector(7 downto 0);
    signal rsp_data_r    : std_logic_vector(31 downto 0);
    signal rsp_ready_r   : std_logic;
    signal rsp_ack_r     : std_logic;

    -- Host read data register
    signal rd_data_r     : std_logic_vector(31 downto 0);

    signal host_addr_u   : unsigned(15 downto 0);

begin

    host_addr_u  <= unsigned(host_addr);

    fw_cmd.valid  <= cmd_valid_r;
    fw_cmd.opcode <= cmd_opcode_r;
    fw_cmd.param  <= cmd_param_r;
    fw_rsp_ack    <= rsp_ack_r;
    irq_pending   <= rsp_ready_r;
    host_rd_data  <= rd_data_r;

    -- Command-side state machine
    p_cmd : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                cmd_opcode_r <= (others => '0');
                cmd_param_r  <= (others => '0');
                cmd_valid_r  <= '0';
            else
                -- FW acknowledges command: clear valid
                if fw_cmd_ack = '1' then
                    cmd_valid_r <= '0';
                end if;

                -- Host register writes
                if host_wr_en = '1' then
                    if host_addr_u = REG_CMD_OPCODE then
                        cmd_opcode_r <= host_wr_data(7 downto 0);
                    elsif host_addr_u = REG_CMD_PARAM then
                        cmd_param_r <= host_wr_data;
                    elsif host_addr_u = REG_CMD_DOORBELL then
                        cmd_valid_r <= '1';
                    end if;
                end if;
            end if;
        end if;
    end process p_cmd;

    -- Response-side state machine
    p_rsp : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                rsp_status_r <= (others => '0');
                rsp_data_r   <= (others => '0');
                rsp_ready_r  <= '0';
                rsp_ack_r    <= '0';
            else
                -- Default: deassert ack pulse
                rsp_ack_r <= '0';

                -- FW presents response: latch it
                if fw_rsp.valid = '1' then
                    rsp_status_r <= fw_rsp.status;
                    rsp_data_r   <= fw_rsp.data;
                    rsp_ready_r  <= '1';
                end if;

                -- Host acknowledges response
                if host_wr_en = '1' and host_addr_u = REG_RSP_ACK then
                    rsp_ready_r <= '0';
                    rsp_ack_r   <= '1';
                end if;
            end if;
        end if;
    end process p_rsp;

    -- Host read mux
    p_rd : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                rd_data_r <= (others => '0');
            elsif host_rd_en = '1' then
                case host_addr_u is
                    when REG_RSP_STATUS =>
                        rd_data_r <= x"000000" & rsp_status_r;
                    when REG_RSP_DATA =>
                        rd_data_r <= rsp_data_r;
                    when REG_STATUS =>
                        rd_data_r <= (others => '0');
                        rd_data_r(0) <= cmd_valid_r;   -- cmd_busy
                        rd_data_r(1) <= rsp_ready_r;   -- rsp_ready
                    when others =>
                        rd_data_r <= (others => '0');
                end case;
            end if;
        end if;
    end process p_rd;

end architecture rtl;
