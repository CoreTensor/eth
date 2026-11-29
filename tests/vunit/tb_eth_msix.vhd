-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- tb_eth_msix.vhd
-- Standard: VHDL-2008
-- Testbench for unified msix_engine with 17 vectors (Ethernet config)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

use work.eth_pkg.all;
use work.axi4lite_pkg.all;

entity tb_eth_msix is
end entity tb_eth_msix;

architecture sim of tb_eth_msix is

    constant CLK_PERIOD : time := 10 ns;
    constant NUM_VEC    : positive := ETH_MSIX_VECTORS;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';
    signal tbl_addr     : std_logic_vector(7 downto 0)  := (others => '0');
    signal tbl_wr_en    : std_logic := '0';
    signal tbl_wr_data  : std_logic_vector(31 downto 0) := (others => '0');
    signal tbl_rd_data  : std_logic_vector(31 downto 0);
    signal pba_rd_data  : std_logic_vector(31 downto 0);
    signal irq_req      : std_logic_vector(NUM_VEC - 1 downto 0) := (others => '0');
    signal irq_ack      : std_logic_vector(NUM_VEC - 1 downto 0);
    signal msix_enable  : std_logic := '0';
    signal msix_func_mask : std_logic := '0';
    signal m_axi_out    : axi4lite_master_out_t;
    signal m_axi_in     : axi4lite_master_in_t := AXIL_MASTER_IN_INIT;

    -- MSI target capture
    signal msi_captured_addr : std_logic_vector(31 downto 0) := (others => '0');
    signal msi_captured_data : std_logic_vector(31 downto 0) := (others => '0');
    signal msi_write_count   : natural := 0;

    signal done : boolean := false;

    -- Helper: write a DWORD to the MSI-X table
    procedure write_table(
        signal addr    : out std_logic_vector(7 downto 0);
        signal wr_en   : out std_logic;
        signal wr_data : out std_logic_vector(31 downto 0);
        constant entry : in  natural;
        constant dword_off : in natural;
        constant value : in  std_logic_vector(31 downto 0);
        signal   clk_i : in  std_logic
    ) is
    begin
        addr    <= std_logic_vector(to_unsigned(entry * 16 + dword_off * 4, 8));
        wr_en   <= '1';
        wr_data <= value;
        wait until rising_edge(clk_i);
        wr_en   <= '0';
        addr    <= (others => '0');
        wr_data <= (others => '0');
    end procedure;

begin

    -- Clock generation
    clk <= not clk after CLK_PERIOD / 2 when not done else '0';

    -- DUT instantiation
    u_dut : entity work.msix_engine
        generic map (
            NUM_VECTORS => NUM_VEC
        )
        port map (
            clk            => clk,
            rst            => rst,
            msix_enable    => msix_enable,
            msix_func_mask => msix_func_mask,
            tbl_addr       => tbl_addr,
            tbl_wr_en      => tbl_wr_en,
            tbl_wr_data    => tbl_wr_data,
            tbl_rd_data    => tbl_rd_data,
            pba_rd_data    => pba_rd_data,
            irq_req        => irq_req,
            irq_ack        => irq_ack,
            m_axi_out      => m_axi_out,
            m_axi_in       => m_axi_in
        );

    -- AXI slave responder: capture writes
    axi_resp : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                m_axi_in.awready <= '0';
                m_axi_in.wready  <= '0';
                m_axi_in.bvalid  <= '0';
            else
                -- AW channel
                if m_axi_out.awvalid = '1' and m_axi_in.awready = '0' then
                    m_axi_in.awready <= '1';
                    msi_captured_addr <= m_axi_out.awaddr;
                else
                    m_axi_in.awready <= '0';
                end if;

                -- W channel
                if m_axi_out.wvalid = '1' and m_axi_in.wready = '0' then
                    m_axi_in.wready <= '1';
                    msi_captured_data <= m_axi_out.wdata;
                else
                    m_axi_in.wready <= '0';
                end if;

                -- B channel
                if m_axi_out.bready = '1' and m_axi_in.bvalid = '0' then
                    m_axi_in.bvalid <= '1';
                    m_axi_in.bresp  <= "00";
                    msi_write_count <= msi_write_count + 1;
                elsif m_axi_in.bvalid = '1' and m_axi_out.bready = '1' then
                    m_axi_in.bvalid <= '0';
                end if;
            end if;
        end if;
    end process;

    -- Stimulus process
    p_stim : process
        variable prev_count : natural;
    begin
        -- Reset
        rst <= '1';
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        rst <= '0';
        wait until rising_edge(clk);

        -------------------------------------------------------------------
        -- Test 1: Write table entry 0, trigger irq, verify AXI write
        -------------------------------------------------------------------
        report "Test 1: Write table entry 0 and trigger irq_req(0)";

        -- Write addr_lo = 0x00000000 (entry 0, DWORD 0)
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 0, 0, x"00000000", clk);
        -- Write addr_hi = 0xFEE00000 (entry 0, DWORD 1)
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 0, 1, x"FEE00000", clk);
        -- Write data = 0x12345678 (entry 0, DWORD 2)
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 0, 2, x"12345678", clk);
        -- Clear mask bit (entry 0, DWORD 3 = vector_ctrl, bit 0 = 0 => unmasked)
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 0, 3, x"00000000", clk);

        -- Verify table read-back: addr_lo
        tbl_addr <= std_logic_vector(to_unsigned(0 * 16 + 0 * 4, 8));
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        assert tbl_rd_data = x"00000000"
            report "Test 1 FAILED: addr_lo readback mismatch, got 0x" &
                   to_hstring(tbl_rd_data)
            severity failure;

        -- Verify table read-back: addr_hi
        tbl_addr <= std_logic_vector(to_unsigned(0 * 16 + 1 * 4, 8));
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        assert tbl_rd_data = x"FEE00000"
            report "Test 1 FAILED: addr_hi readback mismatch, got 0x" &
                   to_hstring(tbl_rd_data)
            severity failure;

        -- Verify table read-back: data
        tbl_addr <= std_logic_vector(to_unsigned(0 * 16 + 2 * 4, 8));
        wait until rising_edge(clk);
        wait until rising_edge(clk);
        assert tbl_rd_data = x"12345678"
            report "Test 1 FAILED: data readback mismatch, got 0x" &
                   to_hstring(tbl_rd_data)
            severity failure;

        -- Enable MSI-X globally
        msix_enable <= '1';
        wait until rising_edge(clk);

        -- Trigger irq_req(0) pulse
        prev_count := msi_write_count;
        irq_req(0) <= '1';
        wait until rising_edge(clk);
        irq_req(0) <= '0';

        -- Wait for AXI transaction to complete
        for i in 1 to 20 loop
            wait until rising_edge(clk);
            exit when msi_write_count > prev_count;
        end loop;

        assert msi_write_count > prev_count
            report "Test 1 FAILED: no MSI-X AXI write generated"
            severity failure;
        assert msi_captured_addr = x"00000000"
            report "Test 1 FAILED: addr mismatch, got 0x" &
                   to_hstring(msi_captured_addr)
            severity failure;
        assert msi_captured_data = x"12345678"
            report "Test 1 FAILED: data mismatch, got 0x" &
                   to_hstring(msi_captured_data)
            severity failure;

        report "Test 1 PASSED";

        -------------------------------------------------------------------
        -- Test 2: Masked vector - PBA bit set, no AXI write
        -------------------------------------------------------------------
        report "Test 2: Masked vector 1";

        -- Program entry 1 with address and data
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 1, 0, x"DEAD0000", clk);
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 1, 1, x"FEE00000", clk);
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 1, 2, x"AABBCCDD", clk);
        -- Leave mask bit set (default is masked='1'; write 1 to keep masked)
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 1, 3, x"00000001", clk);

        wait until rising_edge(clk);

        -- Trigger irq_req(1) pulse
        prev_count := msi_write_count;
        irq_req(1) <= '1';
        wait until rising_edge(clk);
        irq_req(1) <= '0';

        -- Wait several cycles
        for i in 1 to 10 loop
            wait until rising_edge(clk);
        end loop;

        -- No AXI write should have happened (vector is masked)
        assert msi_write_count = prev_count
            report "Test 2 FAILED: AXI write should not happen for masked vector"
            severity failure;

        -- PBA bit 1 should be set
        assert pba_rd_data(1) = '1'
            report "Test 2 FAILED: PBA bit 1 should be set for masked vector"
            severity failure;

        report "Test 2 PASSED";

        -- Clean up: unmask vector 1 so it drains the pending IRQ
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 1, 3, x"00000000", clk);
        for i in 1 to 20 loop
            wait until rising_edge(clk);
        end loop;

        -------------------------------------------------------------------
        -- Test 3: MSI-X disabled - no output
        -------------------------------------------------------------------
        report "Test 3: MSI-X disabled";

        msix_enable <= '0';
        wait until rising_edge(clk);

        -- Trigger irq_req(0) pulse
        prev_count := msi_write_count;
        irq_req(0) <= '1';
        wait until rising_edge(clk);
        irq_req(0) <= '0';

        -- Wait several cycles
        for i in 1 to 10 loop
            wait until rising_edge(clk);
        end loop;

        assert msi_write_count = prev_count
            report "Test 3 FAILED: AXI write should not happen when disabled"
            severity failure;

        -- PBA bit 0 should be set (pending but disabled)
        assert pba_rd_data(0) = '1'
            report "Test 3 FAILED: PBA bit 0 should be set when msix disabled"
            severity failure;

        report "Test 3 PASSED";

        -- Re-enable and drain the pending vector 0
        msix_enable <= '1';
        for i in 1 to 20 loop
            wait until rising_edge(clk);
        end loop;

        -------------------------------------------------------------------
        -- Test 4: Multiple vectors triggered simultaneously
        -------------------------------------------------------------------
        report "Test 4: Multiple simultaneous vectors (0 and 2)";

        -- Program entry 2
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 2, 0, x"CAFE0000", clk);
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 2, 1, x"FEE00000", clk);
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 2, 2, x"11223344", clk);
        write_table(tbl_addr, tbl_wr_en, tbl_wr_data, 2, 3, x"00000000", clk);

        wait until rising_edge(clk);

        -- Trigger both irq_req(0) and irq_req(2) simultaneously
        prev_count := msi_write_count;
        irq_req(0) <= '1';
        irq_req(2) <= '1';
        wait until rising_edge(clk);
        irq_req(0) <= '0';
        irq_req(2) <= '0';

        -- Wait for both AXI transactions to complete
        for i in 1 to 40 loop
            wait until rising_edge(clk);
            exit when msi_write_count >= prev_count + 2;
        end loop;

        assert msi_write_count >= prev_count + 2
            report "Test 4 FAILED: expected 2 MSI-X writes, got " &
                   integer'image(msi_write_count - prev_count)
            severity failure;

        report "Test 4 PASSED";

        -------------------------------------------------------------------
        report "TEST PASSED: tb_eth_msix";
        std.env.stop(0);
        done <= true;
        wait;
    end process;

end architecture sim;
