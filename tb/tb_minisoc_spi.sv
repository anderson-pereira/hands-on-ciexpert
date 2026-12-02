//=============================================================================
// Project:     MiniSoC AES — RTL Design Track
// Testbench:   tb_minisoc_spi
// Description: Directed self-checking testbench for Week 5 deliverables:
//              - minisoc_spi (SPI Mode 0, MSB-first, 40-bit Out-of-Frame,
//                toggle CDC spi_sclk <-> 2 GHz always-on clk, full CSR bank)
//              - minisoc_pll_mock (2 GHz ref, /1 /2 /4 /8 dividers, LFSR
//                pseudo-random lock delay, blocked sys_clk while unlocked)
//              - Programming Model Steps 1..11 (Section 9), R/W readback of
//                every CSR, Read-Only write protection, continuous CS_n=0
//                streaming, runt-frame abort, and deselected bus immunity.
//=============================================================================

`timescale 1ns/1ps

module tb_minisoc_spi;
    import minisoc_spi_pkg::*;

    //-------------------------------------------------------------------------
    // Clocks & Reset (2 GHz ref clk, 25 MHz spi_sclk, 200 MHz mem_clk)
    //-------------------------------------------------------------------------
    logic clk      = 1'b0;
    logic rst_n    = 1'b0;
    logic spi_sclk = 1'b0;
    logic spi_cs_n = 1'b1;
    logic spi_mosi = 1'b0;
    wire  spi_miso;

    logic        mem_clk     = 1'b0;
    logic [31:0] mem_i_data  = 32'd0;
    logic        mem_i_wr_en = 1'b0;
    logic [9:0]  mem_i_addr  = 10'd0;
    wire  [31:0] mem_o_data;

    // 2.000 GHz always-on reference clock (T = 0.5 ns = 500 ps)
    always #0.25 clk = ~clk;

    // 200 MHz external MEMORY DATA clock (T = 5.0 ns)
    always #2.5 mem_clk = ~mem_clk;

    //-------------------------------------------------------------------------
    // Interconnect Signals (SPI <-> PLL <-> Memory <-> Mocked AES Status)
    //-------------------------------------------------------------------------
    wire [127:0] cfg_key;
    wire [127:0] cfg_iv;
    wire [63:0]  cfg_counter;
    wire [31:0]  cfg_num_blocks;
    wire [2:0]   cfg_mode;
    wire         cfg_decrypt;
    wire         aes_start;

    logic        aes_busy        = 1'b0;
    logic        aes_done        = 1'b0;
    logic        aes_error       = 1'b0;
    logic [8:0]  aes_blocks_done = 9'd0;

    wire         mem_sel_aes;
    wire         pll_enable;
    wire [1:0]   pll_div_sel;
    wire         pll_locked;
    wire         sys_clk;

    // Simulated AES-side memory port signals (for ownership mux verification)
    logic        aes_mem_wr_en = 1'b0;
    logic [9:0]  aes_mem_addr  = 10'd0;
    logic [31:0] aes_mem_wdata = 32'd0;

    //-------------------------------------------------------------------------
    // Verification Counters & Hardware Monitors
    //-------------------------------------------------------------------------
    int unsigned check_cnt = 0;
    int unsigned err_cnt   = 0;

    task automatic check_eq32(
        input string       tag,
        input logic [31:0] got,
        input logic [31:0] exp
    );
        begin
            check_cnt++;
            if (got !== exp) begin
                err_cnt++;
                $error("[TB FAIL] %s: got 0x%08h, expected 0x%08h", tag, got, exp);
            end
        end
    endtask

    task automatic check_cond(
        input string tag,
        input logic  cond
    );
        begin
            check_cnt++;
            if (cond !== 1'b1) begin
                err_cnt++;
                $error("[TB FAIL] %s", tag);
            end
        end
    endtask

    // Start pulse counter in always-on clk domain (synchronous reset)
    int unsigned start_pulse_cnt;
    always_ff @(posedge clk) begin
        if (!rst_n) start_pulse_cnt <= 32'd0;
        else if (aes_start) start_pulse_cnt <= start_pulse_cnt + 32'd1;
    end

    // Monitor active sys_clk edges & pulse width (glitch/runt detection)
    int unsigned sys_clk_edges = 0;
    realtime     last_sys_rise = 0.0;

    always @(posedge sys_clk) begin
        if (rst_n) begin
            sys_clk_edges <= sys_clk_edges + 32'd1;
            last_sys_rise = $realtime;
            // REQ-PLL-01: sys_clk must never produce a rising edge while unlocked
            if (pll_locked !== 1'b1) begin
                err_cnt++;
                $error("[TB FAIL] sys_clk rising edge detected while pll_locked=%b at %0t!", pll_locked, $realtime);
            end
        end
    end

    always @(negedge sys_clk) begin
        if (rst_n && (last_sys_rise > 0.0)) begin
            if (($realtime - last_sys_rise) < 0.24) begin
                err_cnt++;
                $error("[TB FAIL] Runt/glitch pulse on sys_clk: width=%0.3f ns at %0t!",
                       ($realtime - last_sys_rise), $realtime);
            end
        end
    end

    // Measure reference clk cycles taken by PLL to acquire lock after enable / div change
    logic        prev_pll_en;
    logic [1:0]  prev_div_sel;
    logic        waiting_lock;
    int unsigned lock_wait_cycles;
    int unsigned last_lock_latency;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            prev_pll_en       <= 1'b0;
            prev_div_sel      <= 2'b00;
            waiting_lock      <= 1'b0;
            lock_wait_cycles  <= 32'd0;
            last_lock_latency <= 32'd0;
        end else begin
            prev_pll_en  <= pll_enable;
            prev_div_sel <= pll_div_sel;

            if (!pll_enable) begin
                waiting_lock     <= 1'b0;
                lock_wait_cycles <= 32'd0;
            end else if ((!prev_pll_en && pll_enable) || (pll_div_sel != prev_div_sel)) begin
                waiting_lock     <= 1'b1;
                lock_wait_cycles <= 32'd1;
            end else if (waiting_lock) begin
                if (pll_locked) begin
                    last_lock_latency <= lock_wait_cycles;
                    waiting_lock      <= 1'b0;
                end else begin
                    lock_wait_cycles <= lock_wait_cycles + 32'd1;
                end
            end
        end
    end

    //-------------------------------------------------------------------------
    // DUT Instantiations: SPI + PLL Mock + Shared Memory Mux
    //-------------------------------------------------------------------------
    minisoc_spi u_spi (
        .clk               (clk),
        .rst_n             (rst_n),
        .spi_sclk          (spi_sclk),
        .spi_cs_n          (spi_cs_n),
        .spi_mosi          (spi_mosi),
        .spi_miso          (spi_miso),
        .o_cfg_key         (cfg_key),
        .o_cfg_iv          (cfg_iv),
        .o_cfg_counter     (cfg_counter),
        .o_cfg_num_blocks  (cfg_num_blocks),
        .o_cfg_mode        (cfg_mode),
        .o_cfg_decrypt     (cfg_decrypt),
        .o_aes_start       (aes_start),
        .i_aes_busy        (aes_busy),
        .i_aes_done        (aes_done),
        .i_aes_error       (aes_error),
        .i_aes_blocks_done (aes_blocks_done),
        .o_mem_sel_aes     (mem_sel_aes),
        .o_pll_enable      (pll_enable),
        .o_pll_div_sel     (pll_div_sel),
        .i_pll_locked      (pll_locked)
    );

    minisoc_pll_mock u_pll (
        .i_clk     (clk),
        .i_rst_n   (rst_n),
        .i_enable  (pll_enable),
        .i_div_sel (pll_div_sel),
        .o_sys_clk (sys_clk),
        .o_locked  (pll_locked)
    );

    // Memory ownership mux (Section 7.2: 0 = MEMORY DATA IF, 1 = AES Engine)
    wire        mux_mem_clk   = mem_sel_aes ? sys_clk       : mem_clk;
    wire        mux_mem_wr_en = mem_sel_aes ? aes_mem_wr_en : mem_i_wr_en;
    wire [9:0]  mux_mem_addr  = mem_sel_aes ? aes_mem_addr  : mem_i_addr;
    wire [31:0] mux_mem_wdata = mem_sel_aes ? aes_mem_wdata : mem_i_data;

    minisoc_memory u_mem (
        .i_clk   (mux_mem_clk),
        .i_wr_en (mux_mem_wr_en),
        .i_addr  (mux_mem_addr),
        .i_data  (mux_mem_wdata),
        .o_data  (mem_o_data)
    );

    //-------------------------------------------------------------------------
    // SPI Master BFM Tasks (Mode 0, MSB-first, 25 MHz SCLK -> T = 40 ns)
    //-------------------------------------------------------------------------
    task automatic spi_shift_40b_no_cs(
        input  logic        rwb,
        input  logic [5:0]  addr,
        input  logic [31:0] tx_data,
        output logic [39:0] rx_raw
    );
        logic [39:0] tx_raw;
        begin
            tx_raw = {rwb, addr, 1'b0, tx_data};
            rx_raw = 40'd0;
            for (int b = 39; b >= 0; b--) begin
                spi_mosi = tx_raw[b];
                #20 spi_sclk = 1'b1; // Setup before posedge (25 MHz -> 20 ns half-period)
                rx_raw[b] = spi_miso;
                #20 spi_sclk = 1'b0;
            end
        end
    endtask

    task automatic spi_transfer_frame(
        input  logic        rwb,
        input  logic [5:0]  addr,
        input  logic [31:0] tx_data,
        output logic [39:0] rx_raw
    );
        begin
            spi_sclk = 1'b0;
            #20 spi_cs_n = 1'b0;
            spi_shift_40b_no_cs(rwb, addr, tx_data, rx_raw);
            #20 spi_cs_n = 1'b1;
            spi_mosi = 1'b0;
            #40 begin end // Inter-transaction CS_n high time
        end
    endtask

    // Write CSR: 1 SPI transaction (40 bits)
    task automatic spi_write(input logic [5:0] addr, input logic [31:0] data);
        logic [39:0] unused_rx;
        begin
            spi_transfer_frame(1'b0, addr, data, unused_rx);
        end
    endtask

    // Read CSR: 2 SPI transactions (Transaction 1 = READ req, Transaction 2 = NOP 0x3F)
    task automatic spi_read(input logic [5:0] addr, output logic [31:0] rdata);
        logic [39:0] rx_req, rx_ret;
        begin
            spi_transfer_frame(1'b1, addr,     32'h0000_0000, rx_req);
            spi_transfer_frame(1'b0, ADDR_NOP, 32'h0000_0000, rx_ret);
            check_cond("MISO header [39:32] must be 0x00 during NOP return", rx_ret[39:32] === 8'h00);
            rdata = rx_ret[31:0];
        end
    endtask

    // External MEMORY DATA write/read helpers
    task automatic ext_mem_write(input logic [9:0] addr, input logic [31:0] data);
        begin
            @(negedge mem_clk) begin
                mem_i_wr_en = 1'b1;
                mem_i_addr  = addr;
                mem_i_data  = data;
            end
            @(negedge mem_clk) mem_i_wr_en = 1'b0;
        end
    endtask

    task automatic ext_mem_read(input logic [9:0] addr, output logic [31:0] data);
        begin
            @(negedge mem_clk) begin
                mem_i_wr_en = 1'b0;
                mem_i_addr  = addr;
            end
            @(posedge mem_clk) begin end
            #1 data = mem_o_data;
        end
    endtask

    // Helper: Poll SYSTEM_STATUS via SPI until PLL_LOCKED == 1 (Programming Model Step 9)
    task automatic poll_pll_locked(output int unsigned poll_iters);
        logic [31:0] status_val;
        begin
            poll_iters = 0;
            status_val = 32'd0;
            while ((status_val[0] !== 1'b1) && (poll_iters < 16)) begin
                spi_read(ADDR_SYSTEM_STATUS, status_val);
                poll_iters = poll_iters + 1;
            end
            check_eq32("SYSTEM_STATUS.PLL_LOCKED after enable", status_val, 32'h0000_0001);
        end
    endtask

    // Helper: Measure sys_clk rising edges over exactly 800 rising edges of 2 GHz clk
    task automatic measure_sys_clk_ratio(output int unsigned measured_edges);
        int unsigned e_start;
        begin
            @(posedge clk) begin end
            e_start = sys_clk_edges;
            repeat (800) @(posedge clk) begin end
            measured_edges = sys_clk_edges - e_start;
        end
    endtask

    //-------------------------------------------------------------------------
    // Main Verification Sequence
    //-------------------------------------------------------------------------
    logic [31:0] rdata;
    logic [39:0] pipe_rx;
    int unsigned edges_before;
    int unsigned measured_edges;
    int unsigned poll_cnt;

    initial begin
        rst_n = 1'b0;
        #20 rst_n = 1'b1;
        #20 begin end

        //=====================================================================
        // 1. Bootstrap & Reset Default Readback (PLL OFF, sys_clk Blocked)
        //=====================================================================
        check_cond("PLL starts unlocked (pll_locked == 0)", pll_locked === 1'b0);
        check_cond("sys_clk starts blocked (0 edges)",      sys_clk_edges == 0);
        check_cond("sys_clk held at logic 0 while disabled", sys_clk === 1'b0);

        for (int a = 0; a <= 15; a++) begin
            spi_read(6'(a), rdata);
            if (6'(a) == ADDR_VERSION) begin
                check_eq32("Reset VERSION (0x0D)", rdata, SPI_FRONTEND_VERSION);
            end else begin
                check_eq32($sformatf("Reset CSR[0x%02h]", a), rdata, 32'h0000_0000);
            end
        end
        check_cond("sys_clk remained blocked throughout bootstrap SPI reads", sys_clk_edges == 0);
        $display("[TB] 1. Bootstrap & post-reset SPI readback of all 16 CSRs (0x00..0x0F) verified with PLL OFF!");

        //=====================================================================
        // 2. Full SPI Write & SPI Readback of EVERY R/W Register
        //    (KEY0..3, IV0..3, COUNTER_HI/LO, NUM_BLOCKS, AES_CONTROL, SYSTEM_CONTROL)
        //=====================================================================
        spi_write(ADDR_KEY0, 32'h2B7E_1516);
        spi_write(ADDR_KEY1, 32'h28AE_D2A6);
        spi_write(ADDR_KEY2, 32'hABF7_1588);
        spi_write(ADDR_KEY3, 32'h09CF_4F3C);

        spi_write(ADDR_IV0,  32'h0001_0203);
        spi_write(ADDR_IV1,  32'h0405_0607);
        spi_write(ADDR_IV2,  32'h0809_0A0B);
        spi_write(ADDR_IV3,  32'h0C0D_0E0F);

        spi_write(ADDR_COUNTER_HI, 32'hCAFE_BABE);
        spi_write(ADDR_COUNTER_LO, 32'hDEAD_BEEF);
        spi_write(ADDR_NUM_BLOCKS, 32'd256);

        // Program AES_CONTROL with MODE=CBC (001), DECRYPT=1, START=0, plus upper noise bits
        spi_write(ADDR_AES_CONTROL, 32'hFFFF_FF06);
        // Program SYSTEM_CONTROL with PLL_DIV_SEL=2'b11 (/8), PLL_ENABLE=0, MEM_SEL_AES=0, plus upper noise bits
        spi_write(ADDR_SYSTEM_CONTROL, 32'hFFFF_FF0C);

        // Verify continuous hardware configuration outputs
        check_cond("o_cfg_key matches KEY0..3",        cfg_key === 128'h2B7E1516_28AED2A6_ABF71588_09CF4F3C);
        check_cond("o_cfg_iv matches IV0..3",          cfg_iv  === 128'h00010203_04050607_08090A0B_0C0D0E0F);
        check_cond("o_cfg_counter matches HI/LO",      cfg_counter === 64'hCAFEBABE_DEADBEEF);
        check_eq32("o_cfg_num_blocks matches 256",     cfg_num_blocks, 32'd256);
        check_cond("o_cfg_mode matches CBC (3'b001)",  cfg_mode === 3'b001);
        check_cond("o_cfg_decrypt matches 1'b1",       cfg_decrypt === 1'b1);
        check_cond("START=0 did not pulse o_aes_start", start_pulse_cnt == 0);
        check_cond("o_pll_div_sel matches 2'b11",      pll_div_sel === 2'b11);
        check_cond("o_pll_enable remains 1'b0",        pll_enable === 1'b0);
        check_cond("o_mem_sel_aes remains 1'b0",       mem_sel_aes === 1'b0);

        // Standard 2-transaction SPI Readback (READ + NOP 0x3F) of EVERY R/W CSR
        spi_read(ADDR_KEY0, rdata);           check_eq32("SPI Read KEY0",           rdata, 32'h2B7E_1516);
        spi_read(ADDR_KEY1, rdata);           check_eq32("SPI Read KEY1",           rdata, 32'h28AE_D2A6);
        spi_read(ADDR_KEY2, rdata);           check_eq32("SPI Read KEY2",           rdata, 32'hABF7_1588);
        spi_read(ADDR_KEY3, rdata);           check_eq32("SPI Read KEY3",           rdata, 32'h09CF_4F3C);
        spi_read(ADDR_IV0,  rdata);           check_eq32("SPI Read IV0",            rdata, 32'h0001_0203);
        spi_read(ADDR_IV1,  rdata);           check_eq32("SPI Read IV1",            rdata, 32'h0405_0607);
        spi_read(ADDR_IV2,  rdata);           check_eq32("SPI Read IV2",            rdata, 32'h0809_0A0B);
        spi_read(ADDR_IV3,  rdata);           check_eq32("SPI Read IV3",            rdata, 32'h0C0D_0E0F);
        spi_read(ADDR_COUNTER_HI, rdata);     check_eq32("SPI Read COUNTER_HI",     rdata, 32'hCAFE_BABE);
        spi_read(ADDR_COUNTER_LO, rdata);     check_eq32("SPI Read COUNTER_LO",     rdata, 32'hDEAD_BEEF);
        spi_read(ADDR_NUM_BLOCKS, rdata);     check_eq32("SPI Read NUM_BLOCKS",     rdata, 32'd256);
        spi_read(ADDR_AES_CONTROL, rdata);    check_eq32("SPI Read AES_CONTROL",    rdata, 32'h0000_0006);
        spi_read(ADDR_SYSTEM_CONTROL, rdata); check_eq32("SPI Read SYSTEM_CONTROL", rdata, 32'h0000_000C);

        // Also verify Pipelined Back-to-Back Reads across KEY0..KEY3 + final NOP
        spi_transfer_frame(1'b1, ADDR_KEY0, 32'd0, pipe_rx);
        spi_transfer_frame(1'b1, ADDR_KEY1, 32'd0, pipe_rx);
        check_eq32("Pipelined KEY0", pipe_rx[31:0], 32'h2B7E_1516);
        spi_transfer_frame(1'b1, ADDR_KEY2, 32'd0, pipe_rx);
        check_eq32("Pipelined KEY1", pipe_rx[31:0], 32'h28AE_D2A6);
        spi_transfer_frame(1'b1, ADDR_KEY3, 32'd0, pipe_rx);
        check_eq32("Pipelined KEY2", pipe_rx[31:0], 32'hABF7_1588);
        spi_transfer_frame(1'b0, ADDR_NOP,  32'd0, pipe_rx);
        check_eq32("Pipelined KEY3", pipe_rx[31:0], 32'h09CF_4F3C);

        $display("[TB] 2. All 12 R/W CSRs (KEY0..3, IV0..3, COUNTER_HI/LO, NUM_BLOCKS, AES_CONTROL, SYSTEM_CONTROL) written & read back via SPI!");

        //=====================================================================
        // 3. Read-Only (R) Write-Protection Check on ALL R CSRs
        //    (AES_STATUS 0x0C, VERSION 0x0D, SYSTEM_STATUS 0x0F + NOP 0x3F)
        //=====================================================================
        aes_busy        = 1'b1;
        aes_done        = 1'b0;
        aes_error       = 1'b1;
        aes_blocks_done = 9'd137;

        // Attempt to overwrite all Read-Only registers with all-1s and inverted patterns
        spi_write(ADDR_AES_STATUS,    32'hFFFF_FFFF);
        spi_write(ADDR_VERSION,       32'hFFFF_FFFF);
        spi_write(ADDR_SYSTEM_STATUS, 32'hFFFF_FFFF);
        spi_write(ADDR_NOP,           32'hFFFF_FFFF);
        spi_write(6'h1A,              32'hDEAD_C0DE); // Unmapped CSR address

        spi_read(ADDR_AES_STATUS, rdata);
        check_eq32("RO AES_STATUS unchanged after 0xFFFFFFFF write",
                   rdata, {20'd0, 9'd137, 1'b1, 1'b0, 1'b1});

        spi_read(ADDR_VERSION, rdata);
        check_eq32("RO VERSION unchanged after 0xFFFFFFFF write",
                   rdata, SPI_FRONTEND_VERSION);

        spi_read(ADDR_SYSTEM_STATUS, rdata);
        check_eq32("RO SYSTEM_STATUS unchanged (0) after 0xFFFFFFFF write",
                   rdata, 32'h0000_0000);

        spi_read(6'h1A, rdata);
        check_eq32("Unmapped CSR (0x1A) reads 0", rdata, 32'h0000_0000);

        // Also attempt writing 0x0000_0000 over non-zero RO registers
        spi_write(ADDR_AES_STATUS, 32'h0000_0000);
        spi_write(ADDR_VERSION,    32'h0000_0000);
        spi_read(ADDR_AES_STATUS, rdata);
        check_eq32("RO AES_STATUS unchanged after 0x00000000 write",
                   rdata, {20'd0, 9'd137, 1'b1, 1'b0, 1'b1});
        spi_read(ADDR_VERSION, rdata);
        check_eq32("RO VERSION unchanged after 0x00000000 write",
                   rdata, SPI_FRONTEND_VERSION);

        $display("[TB] 3. Read-Only write protection verified on AES_STATUS, VERSION, SYSTEM_STATUS, NOP, and unmapped addresses!");

        //=====================================================================
        // 4. PLL Mock Lock & Frequency Verification Across ALL 4 Dividers
        //    (/1 = 2 GHz, /2 = 1 GHz, /4 = 500 MHz, /8 = 250 MHz)
        //    (Programming Model Steps 8 & 9, Section 4.1 & Section 9)
        //=====================================================================
        for (int d = 0; d < 4; d++) begin
            int unsigned exp_edges;
            int unsigned freq_mhz;
            case (2'(d))
                PLL_DIV_1: begin exp_edges = 800; freq_mhz = 2000; end
                PLL_DIV_2: begin exp_edges = 400; freq_mhz = 1000; end
                PLL_DIV_4: begin exp_edges = 200; freq_mhz =  500; end
                default:   begin exp_edges = 100; freq_mhz =  250; end
            endcase

            // 4a. Disable PLL (PLL_ENABLE=0, PLL_DIV_SEL=d) and verify unlocked + clock blocked
            spi_write(ADDR_SYSTEM_CONTROL, {28'd0, 2'(d), 1'b0, 1'b0});
            spi_read(ADDR_SYSTEM_CONTROL, rdata);
            check_eq32($sformatf("SYSTEM_CONTROL readback (div=%0d, en=0)", d),
                       rdata, {28'd0, 2'(d), 1'b0, 1'b0});

            spi_read(ADDR_SYSTEM_STATUS, rdata);
            check_eq32($sformatf("SYSTEM_STATUS unlocked when disabled (div=%0d)", d),
                       rdata, 32'h0000_0000);

            edges_before = sys_clk_edges;
            repeat (100) @(posedge clk) begin end
            check_cond($sformatf("sys_clk blocked (0 edges) when disabled (div=%0d)", d),
                       (sys_clk_edges == edges_before) && (sys_clk === 1'b0));

            // 4b. Programming Model Step 8: Program PLL_DIV_SEL=d and write PLL_ENABLE=1
            spi_write(ADDR_SYSTEM_CONTROL, {28'd0, 2'(d), 1'b1, 1'b0});
            spi_read(ADDR_SYSTEM_CONTROL, rdata);
            check_eq32($sformatf("SYSTEM_CONTROL readback (div=%0d, en=1)", d),
                       rdata, {28'd0, 2'(d), 1'b1, 1'b0});

            // 4c. Programming Model Step 9: Read SYSTEM_STATUS until PLL_LOCKED=1
            poll_pll_locked(poll_cnt);

            // Verify pseudo-random LFSR lock latency occurred (>= 16 ref clk cycles)
            check_cond($sformatf("LFSR lock latency in valid range [16..85] for div=%0d (got %0d)",
                       d, last_lock_latency),
                       (last_lock_latency >= 16) && (last_lock_latency <= 85));

            // Verify RO protection of SYSTEM_STATUS while locked (writing 0 must not clear PLL_LOCKED)
            spi_write(ADDR_SYSTEM_STATUS, 32'h0000_0000);
            spi_read(ADDR_SYSTEM_STATUS, rdata);
            check_eq32($sformatf("RO SYSTEM_STATUS stays 1 after write(0) (div=%0d)", d),
                       rdata, 32'h0000_0001);

            // 4d. Measure exact divided clock ratio over 800 cycles of 2 GHz clk
            measure_sys_clk_ratio(measured_edges);
            check_eq32($sformatf("sys_clk edge count per 800 ref cycles (div_sel=%0d -> %0d MHz)", d, freq_mhz),
                       measured_edges, exp_edges);

            $display("     -> PLL_DIV_SEL=%b (/%0d, %4d MHz): locked in %2d ref cycles, measured %3d/%3d sys_clk edges [OK]",
                     2'(d), (1 << d), freq_mhz, last_lock_latency, measured_edges, exp_edges);
        end

        // 4e. Dynamic on-the-fly divider switch while PLL_ENABLE=1 (/8 -> /2)
        spi_write(ADDR_SYSTEM_CONTROL, {28'd0, PLL_DIV_2, 1'b1, 1'b0});
        poll_pll_locked(poll_cnt);
        measure_sys_clk_ratio(measured_edges);
        check_eq32("Dynamic divider switch (/8 -> /2) edge count", measured_edges, 32'd400);
        $display("[TB] 4. PLL lock acquisition, LFSR latency, and glitch-free clock division verified across all 4 dividers (/1, /2, /4, /8)!");

        //=====================================================================
        // 5. Programming Model Handover: External Memory, MEM_SEL_AES & W1P START
        //=====================================================================
        ext_mem_write(10'd0, 32'h0011_2233);
        ext_mem_write(10'd1, 32'h4455_6677);
        ext_mem_write(10'd2, 32'h8899_AABB);
        ext_mem_write(10'd3, 32'hCCDD_EEFF);

        ext_mem_read(10'd0, rdata); check_eq32("External mem[0]", rdata, 32'h0011_2233);
        ext_mem_read(10'd3, rdata); check_eq32("External mem[3]", rdata, 32'hCCDD_EEFF);

        // Step 7: Program MODE = CTR (3'b101), DECRYPT = 0, START = 0 -> 0x14
        spi_write(ADDR_AES_CONTROL, 32'h0000_0014);
        // Step 10: Hand memory to AES (MEM_SEL_AES = 1, PLL_ENABLE = 1, DIV = /2) -> 4'b0111 = 0x7
        spi_write(ADDR_SYSTEM_CONTROL, 32'h0000_0007);
        spi_read(ADDR_SYSTEM_CONTROL, rdata);
        check_eq32("SYSTEM_CONTROL with MEM_SEL_AES=1", rdata, 32'h0000_0007);
        check_cond("o_mem_sel_aes asserted", mem_sel_aes === 1'b1);

        // Step 11: Write START = 1 along with MODE = CTR, DECRYPT = 0 -> 0x15
        spi_write(ADDR_AES_CONTROL, 32'h0000_0015);
        check_eq32("Exactly 1 W1P o_aes_start pulse generated", start_pulse_cnt, 32'd1);

        // START bit must auto-clear to 0 on readback, retaining MODE and DECRYPT (0x14)
        spi_read(ADDR_AES_CONTROL, rdata);
        check_eq32("AES_CONTROL W1P START auto-cleared to 0 on readback", rdata, 32'h0000_0014);

        // Simulate AES completion of 256 blocks
        aes_busy        = 1'b0;
        aes_done        = 1'b1;
        aes_error       = 1'b0;
        aes_blocks_done = 9'd256;

        spi_read(ADDR_AES_STATUS, rdata);
        check_eq32("AES_STATUS DONE=1, BLOCKS_DONE=256", rdata, {20'd0, 9'd256, 1'b0, 1'b1, 1'b0});
        $display("[TB] 5. External MEMORY DATA, MEM_SEL_AES handover, W1P START pulse, and AES_STATUS verified!");

        //=====================================================================
        // 6. Runt-Frame Abort (<40-bit), Continuous CS_n=0 Streaming & CS_n=1 Immunity
        //=====================================================================
        // 6a. Aborted 17-bit runt frame attempting to overwrite KEY0
        spi_cs_n = 1'b0;
        for (int b = 0; b < 17; b++) begin
            spi_mosi = 1'b1;
            #20 spi_sclk = 1'b1;
            #20 spi_sclk = 1'b0;
        end
        #20 spi_cs_n = 1'b1;
        #40 begin end

        spi_read(ADDR_KEY0, rdata);
        check_eq32("KEY0 intact after aborted 17-bit runt frame", rdata, 32'h2B7E_1516);

        // 6b. 80 continuous SCLK pulses with CS_n=0: Frame 1 = READ VERSION, Frame 2 = NOP
        spi_sclk = 1'b0;
        #20 spi_cs_n = 1'b0;
        spi_shift_40b_no_cs(1'b1, ADDR_VERSION, 32'd0, pipe_rx);
        spi_shift_40b_no_cs(1'b0, ADDR_NOP,     32'd0, pipe_rx);
        #20 spi_cs_n = 1'b1;
        spi_mosi = 1'b0;
        #40 begin end
        check_cond("Continuous 80-clk CS_n=0 read of VERSION", pipe_rx === {8'h00, SPI_FRONTEND_VERSION});

        // 6c. 5 continuous 40-bit frames + trailing 13-bit runt frame in one CS_n=0 window
        #20 spi_cs_n = 1'b0;
        spi_shift_40b_no_cs(1'b0, ADDR_COUNTER_HI, 32'h1357_9BDF, pipe_rx);
        spi_shift_40b_no_cs(1'b0, ADDR_COUNTER_LO, 32'h2468_ACE0, pipe_rx);
        spi_shift_40b_no_cs(1'b1, ADDR_COUNTER_HI, 32'd0,         pipe_rx);
        spi_shift_40b_no_cs(1'b1, ADDR_COUNTER_LO, 32'd0,         pipe_rx);
        check_cond("Continuous pipelined COUNTER_HI", pipe_rx === {8'h00, 32'h1357_9BDF});
        spi_shift_40b_no_cs(1'b0, ADDR_NOP,        32'd0,         pipe_rx);
        check_cond("Continuous pipelined COUNTER_LO", pipe_rx === {8'h00, 32'h2468_ACE0});
        for (int b = 0; b < 13; b++) begin
            spi_mosi = (b == 0) ? 1'b0 : 1'b1;
            #20 spi_sclk = 1'b1;
            #20 spi_sclk = 1'b0;
        end
        #20 spi_cs_n = 1'b1;
        spi_mosi = 1'b0;
        #40 begin end
        check_cond("COUNTER intact after trailing 13-bit runt tail", cfg_counter === 64'h13579BDF_2468ACE0);

        // 6d. Deselected Bus Traffic Immunity (spi_cs_n = 1)
        spi_transfer_frame(1'b1, ADDR_KEY0, 32'd0, pipe_rx); // Arm rd_data_hold with KEY0
        spi_cs_n = 1'b1;
        spi_shift_40b_no_cs(1'b0, ADDR_KEY0,    32'hDEAD_DEAD, pipe_rx);
        check_cond("MISO held at 0 while spi_cs_n=1 (write)", pipe_rx === 40'd0);
        spi_shift_40b_no_cs(1'b1, ADDR_VERSION, 32'd0,         pipe_rx);
        check_cond("MISO held at 0 while spi_cs_n=1 (read req)", pipe_rx === 40'd0);
        spi_shift_40b_no_cs(1'b0, ADDR_NOP,     32'd0,         pipe_rx);
        check_cond("MISO held at 0 while spi_cs_n=1 (read ret)", pipe_rx === 40'd0);
        spi_mosi = 1'b0;
        #40 begin end

        spi_transfer_frame(1'b0, ADDR_NOP, 32'd0, pipe_rx);
        check_cond("Armed KEY0 readback preserved across deselected traffic",
                   (pipe_rx === {8'h00, 32'h2B7E_1516}) && (cfg_key[127:96] === 32'h2B7E_1516));
        $display("[TB] 6. Runt-frame abort, continuous CS_n=0 streaming, and deselected CS_n=1 immunity verified!");

        //=====================================================================
        // Final Summary
        //=====================================================================
        if (err_cnt == 0) begin
            $display("=========================================================================");
            $display("PASS: MiniSoC Week 5 (SPI Front-End & PLL Mock) — %0d/%0d checks passed,",
                     check_cnt, check_cnt);
            $display("      0 errors! All R/W CSRs, R protections, and 4 PLL dividers verified.");
            $display("=========================================================================");
        end else begin
            $fatal(1, "FAIL: MiniSoC Week 5 finished with %0d errors out of %0d checks!", err_cnt, check_cnt);
        end
        $finish;
    end

    initial begin
        #2000000 $fatal(1, "[TB TIMEOUT] Simulation exceeded watchdog limit!");
    end

endmodule : tb_minisoc_spi
