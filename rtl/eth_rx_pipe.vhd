-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- eth_rx_pipe.vhd
-- Standard: VHDL-2008
-- RX pipeline sequencer: packet buffer -> parser -> RSS -> flow table -> queue selection
-- Instantiates eth_parser and eth_rss internally; flow table is external (ports exposed).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_rx_pipe is
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        -- Input (from packet buffer)
        pkt_data     : in  std_logic_vector(7 downto 0);
        pkt_valid    : in  std_logic;
        pkt_last     : in  std_logic;
        pkt_ready    : out std_logic;
        -- Output (to RX ring)
        out_valid    : out std_logic;
        out_queue    : out std_logic_vector(2 downto 0);   -- target queue 0-7
        out_action   : out std_logic_vector(7 downto 0);   -- resolved action
        out_pkt_len  : out std_logic_vector(15 downto 0);
        out_ack      : in  std_logic;
        -- Parser result (directly available)
        parse_done   : out std_logic;
        parse_result : out parse_result_t;
        -- RSS config inputs
        rss_key      : in  std_logic_vector(319 downto 0);
        rss_indir    : in  std_logic_vector(255 downto 0);
        -- Flow table interface (directly exposed)
        flow_lu_in   : in  flow_lu_rsp_t;
        flow_lu_out  : out flow_lu_req_t;
        -- Parse result forwarding
        out_rss_hash : out std_logic_vector(31 downto 0);
        out_vlan_tci : out std_logic_vector(15 downto 0);
        -- Checksum flags output
        out_csum_flags : out std_logic_vector(7 downto 0);
        -- EP-ISA trigger interface
        episa_start  : out std_logic;
        episa_done   : in  std_logic;
        episa_action : in  std_logic_vector(7 downto 0);
        episa_error  : in  std_logic
    );
end entity eth_rx_pipe;

architecture rtl of eth_rx_pipe is

    type state_t is (
        ST_IDLE,
        ST_RECV,
        ST_PARSE,
        ST_RSS,
        ST_FLOW_LOOKUP,
        ST_RESOLVE,
        ST_WAIT_EPISA,
        ST_OUTPUT
    );

    signal state        : state_t := ST_IDLE;

    -- Internal parser interface
    signal par_din    : eth_phy_if_rx_t := ETH_PHY_IF_RX_INIT;
    signal par_done   : std_logic;
    signal par_result : parse_result_t;

    -- Internal RSS interface
    signal rss_hash_valid   : std_logic := '0';
    signal rss_src_ip       : std_logic_vector(31 downto 0) := (others => '0');
    signal rss_dst_ip       : std_logic_vector(31 downto 0) := (others => '0');
    signal rss_src_port     : std_logic_vector(15 downto 0) := (others => '0');
    signal rss_dst_port     : std_logic_vector(15 downto 0) := (others => '0');
    signal rss_result_valid : std_logic;
    signal rss_hash_out     : std_logic_vector(31 downto 0);
    signal rss_queue_id     : std_logic_vector(2 downto 0);

    -- Latched results
    signal saved_parse   : parse_result_t := PARSE_RESULT_INIT;
    signal saved_queue   : std_logic_vector(2 downto 0) := (others => '0');
    signal saved_action  : std_logic_vector(7 downto 0) := (others => '0');
    signal saved_pkt_len : std_logic_vector(15 downto 0) := (others => '0');

    -- (flow_req_sent removed: valid held until done)

begin

    ---------------------------------------------------------------------------
    -- Parser instance
    ---------------------------------------------------------------------------
    u_parser : entity work.eth_parser
        port map (
            clk        => clk,
            rst        => rst,
            din        => par_din,
            done_valid => par_done,
            result     => par_result
        );

    ---------------------------------------------------------------------------
    -- RSS instance
    ---------------------------------------------------------------------------
    u_rss : entity work.eth_rss
        port map (
            clk          => clk,
            rst          => rst,
            rss_key      => rss_key,
            rss_indir    => rss_indir,
            hash_valid   => rss_hash_valid,
            src_ip       => rss_src_ip,
            dst_ip       => rss_dst_ip,
            src_port     => rss_src_port,
            dst_port     => rss_dst_port,
            result_valid => rss_result_valid,
            hash_out     => rss_hash_out,
            queue_id     => rss_queue_id
        );

    ---------------------------------------------------------------------------
    -- Expose parser result outputs
    ---------------------------------------------------------------------------
    parse_done   <= par_done;
    parse_result <= par_result;

    ---------------------------------------------------------------------------
    -- Main state machine
    ---------------------------------------------------------------------------
    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state        <= ST_IDLE;
                pkt_ready    <= '0';
                out_valid    <= '0';
                out_queue    <= (others => '0');
                out_action   <= (others => '0');
                out_pkt_len  <= (others => '0');
                par_din.data  <= (others => '0');
                par_din.valid <= '0';
                par_din.last  <= '0';
                par_din.error <= '0';
                rss_hash_valid <= '0';
                rss_src_ip    <= (others => '0');
                rss_dst_ip    <= (others => '0');
                rss_src_port  <= (others => '0');
                rss_dst_port  <= (others => '0');
                flow_lu_out   <= FLOW_LU_REQ_INIT;
                saved_parse   <= PARSE_RESULT_INIT;
                saved_queue   <= (others => '0');
                saved_action  <= (others => '0');
                saved_pkt_len <= (others => '0');
                out_rss_hash  <= (others => '0');
                out_vlan_tci  <= (others => '0');
                out_csum_flags <= (others => '0');
                episa_start   <= '0';
            else
                -- Defaults: de-assert single-cycle pulses
                par_din.valid  <= '0';
                par_din.last   <= '0';
                par_din.error  <= '0';
                rss_hash_valid <= '0';
                episa_start    <= '0';

                case state is

                    -----------------------------------------------------------
                    -- IDLE: wait for first valid byte from packet buffer
                    -----------------------------------------------------------
                    when ST_IDLE =>
                        pkt_ready        <= '1';
                        out_valid        <= '0';
                        flow_lu_out.valid <= '0';

                        if pkt_valid = '1' then
                            -- Forward first byte to parser
                            par_din.data  <= pkt_data;
                            par_din.valid <= '1';
                            par_din.last  <= pkt_last;

                            if pkt_last = '1' then
                                -- Single-byte packet: go straight to parse wait
                                pkt_ready <= '0';
                                state     <= ST_PARSE;
                            else
                                state <= ST_RECV;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- RECV: accept remaining bytes, forward to parser
                    -----------------------------------------------------------
                    when ST_RECV =>
                        pkt_ready <= '1';

                        if pkt_valid = '1' then
                            par_din.data  <= pkt_data;
                            par_din.valid <= '1';
                            par_din.last  <= pkt_last;

                            if pkt_last = '1' then
                                pkt_ready <= '0';
                                state     <= ST_PARSE;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    -- PARSE: wait for parser done_valid
                    -----------------------------------------------------------
                    when ST_PARSE =>
                        pkt_ready <= '0';

                        if par_done = '1' then
                            saved_parse  <= par_result;
                            saved_pkt_len <= par_result.pkt_len;

                            -- Feed parser results to RSS
                            rss_hash_valid <= '1';
                            rss_src_ip     <= par_result.src_ip(31 downto 0);
                            rss_dst_ip     <= par_result.dst_ip(31 downto 0);
                            rss_src_port   <= par_result.src_port;
                            rss_dst_port   <= par_result.dst_port;

                            state <= ST_RSS;
                        end if;

                    -----------------------------------------------------------
                    -- RSS: wait for RSS result_valid (1-cycle latency)
                    -----------------------------------------------------------
                    when ST_RSS =>
                        if rss_result_valid = '1' then
                            saved_queue <= rss_queue_id;

                            -- Build flow lookup key: src_ip(32) | dst_ip(32) | src_port(16) | dst_port(16)
                            flow_lu_out.key <= saved_parse.src_ip(31 downto 0)
                                            & saved_parse.dst_ip(31 downto 0)
                                            & saved_parse.src_port
                                            & saved_parse.dst_port;
                            flow_lu_out.valid <= '1';

                            state <= ST_FLOW_LOOKUP;
                        end if;

                    -----------------------------------------------------------
                    -- FLOW_LOOKUP: send key to flow table, wait for result
                    -- Resolve action in same cycle as done (pulse-safe)
                    -----------------------------------------------------------
                    when ST_FLOW_LOOKUP =>
                        if flow_lu_in.done = '1' then
                            flow_lu_out.valid <= '0';

                            if flow_lu_in.hit = '1' then
                                if flow_lu_in.action(3 downto 0) = ACT_RUN_PROG then
                                    episa_start <= '1';
                                    state       <= ST_WAIT_EPISA;
                                else
                                    saved_action <= flow_lu_in.action;
                                    state        <= ST_OUTPUT;
                                end if;
                            else
                                -- No flow match: pass with RSS queue
                                saved_action <= x"0" & ACT_PASS;
                                state        <= ST_OUTPUT;
                            end if;
                        end if;

                    -- ST_RESOLVE removed: logic merged into ST_FLOW_LOOKUP
                    when ST_RESOLVE =>
                        -- Dead state (kept for enumeration completeness)
                        state <= ST_IDLE;

                    -----------------------------------------------------------
                    -- WAIT_EPISA: wait for EP-ISA execution to complete
                    -----------------------------------------------------------
                    when ST_WAIT_EPISA =>
                        if episa_done = '1' then
                            if episa_error = '1' then
                                saved_action <= x"0" & ACT_PUNT;
                            else
                                saved_action <= episa_action;
                            end if;
                            state <= ST_OUTPUT;
                        end if;

                    -----------------------------------------------------------
                    -- OUTPUT: present result, wait for consumer ack
                    -----------------------------------------------------------
                    when ST_OUTPUT =>
                        out_valid    <= '1';
                        out_queue    <= saved_queue;
                        out_action   <= saved_action;
                        out_pkt_len  <= saved_pkt_len;
                        out_rss_hash <= rss_hash_out;
                        out_vlan_tci <= saved_parse.vlan_tci;

                        -- Build checksum flags
                        out_csum_flags <= (others => '0');
                        out_csum_flags(CSUM_IP_OK)  <= saved_parse.ip_csum_ok and saved_parse.is_ipv4;
                        out_csum_flags(CSUM_L4_OK)  <= saved_parse.l4_csum_ok and
                                                       (saved_parse.is_tcp or saved_parse.is_udp);
                        out_csum_flags(CSUM_IP_BAD) <= (not saved_parse.ip_csum_ok) and saved_parse.is_ipv4;
                        out_csum_flags(CSUM_L4_BAD) <= (not saved_parse.l4_csum_ok) and
                                                       (saved_parse.is_tcp or saved_parse.is_udp);

                        if out_ack = '1' then
                            out_valid      <= '0';
                            out_csum_flags <= (others => '0');
                            state          <= ST_IDLE;
                        end if;

                end case;
            end if; -- not rst
        end if; -- rising_edge
    end process;

end architecture rtl;
