// ==============================================================================
// I2S to Dual PCM56 DAC Serial Converter (Hierarchical Pipelined Top-Level)
// ==============================================================================
module i2s_top #(
    parameter FORMAT_I2S = 1, // 1: I2S (default), 0: Left-Justified (LJ)
    parameter INV_BCK    = 0, // 1: Invert bit clock internally, 0: Normal (default)
    parameter ENABLE_FIFO= 1, // 1: Enable Async BRAM FIFO for Jitter Reduction
`ifdef ENABLE_OS
    parameter ENABLE_OS  = 1
`else
    parameter ENABLE_OS  = 0
`endif
) (
    input wire mck_i,
    input wire rst_ni,
    
    // I2S Input Interface
    input wire lrck_i,
    input wire bck_i,
    input wire data_i,
    
    // Left Channel PCM56 Interface (CH2)
    output wire bck2_o,
    output wire le2_o,
    output wire sdo2_o,
    
    // Right Channel PCM56 Interface (CH3)
    output wire bck3_o,
    output wire le3_o,
    output wire sdo3_o
);

    localparam USE_FIFO = (ENABLE_FIFO != 0);
    localparam USE_OS   = (ENABLE_OS != 0);

    // --------------------------------------------------------------------------
    // 1. Reset & Clock Domain Synchronization
    // --------------------------------------------------------------------------
    wire rst_internal;
    wire rst_mck;
    
    reset_sync reset_gen_inst (
        .bck_i(bck_i),
        .mck_i(mck_i),
        .rst_ni(rst_ni),
        .rst_internal(rst_internal),
        .rst_mck(rst_mck)
    );

    wire lrck_sync1;
    wire data_sync1;
    
    input_sync input_sync_inst (
        .clk_i(bck_i),
        .rst_i(rst_internal),
        .lrck_i(lrck_i),
        .data_i(data_i),
        .lrck_sync_o(lrck_sync1),
        .data_sync_o(data_sync1)
    );

    // --------------------------------------------------------------------------
    // Submodule Interconnect Wires
    // --------------------------------------------------------------------------
    wire [23:0] rx_left_data;
    wire [23:0] rx_right_data;
    wire        rx_frame_done;
    wire [5:0]  rx_bit_cnt;
    wire        rx_lrck_d;

    wire [15:0] dsp_left_data;
    wire [15:0] dsp_right_data;

    // --------------------------------------------------------------------------
    // Module Instantiations
    // --------------------------------------------------------------------------
    // 2. Audio Capture Module (Stage 0 - Parametric 24-bit Capture)
    i2s_receiver #(
        .FORMAT_I2S(FORMAT_I2S),
        .WIDTH(24)
    ) receiver_inst (
        .bck_i(bck_i),
        .rst_i(rst_internal),
        .lrck_i(lrck_sync1),
        .data_i(data_sync1),
        .left_data_o(rx_left_data),
        .right_data_o(rx_right_data),
        .frame_done_o(rx_frame_done),
        .bit_cnt_o(rx_bit_cnt),
        .lrck_d_o(rx_lrck_d)
    );

    // 3. Local Timing Generator (Clean Domain)
    wire       clean_bck;
    wire       clean_bck_pos_ce;
    wire       clean_bck_neg_ce;
    wire [5:0] clean_bit_cnt;
    wire       clean_lrck;
    wire       clean_lrck_d;
    wire       clean_frame_done;

    timing_gen timing_gen_inst (
        .mck_i(mck_i),
        .rst_mck_i(rst_mck),
        .clean_bck_o(clean_bck),
        .clean_bck_pos_ce_o(clean_bck_pos_ce),
        .clean_bck_neg_ce_o(clean_bck_neg_ce),
        .clean_bit_cnt_o(clean_bit_cnt),
        .clean_lrck_o(clean_lrck),
        .clean_lrck_d_o(clean_lrck_d),
        .clean_frame_done_o(clean_frame_done)
    );

    // 4. Asynchronous BRAM FIFO (Elastic Buffer for Jitter Isolation)
    wire [47:0] fifo_din = {rx_left_data, rx_right_data};
    wire [47:0] fifo_dout;
    wire fifo_empty;
    wire fifo_full;
    wire fifo_wr_en = USE_FIFO ? (rx_frame_done && !fifo_full) : 1'b0;
    wire fifo_rd_en = USE_FIFO ? (clean_frame_done && !fifo_empty) : 1'b0;
    reg  fifo_output_valid = 1'b0;

    always @(posedge mck_i or posedge rst_mck) begin
        if (rst_mck) begin
            fifo_output_valid <= 1'b0;
        end else if (clean_frame_done) begin
            fifo_output_valid <= fifo_rd_en;
        end
    end
    
    async_fifo #(
        .DATA_WIDTH(48),
        .ADDR_WIDTH(10) // 1024 depth
    ) jitter_fifo (
        .wr_clk(bck_i),
        .wr_rst(rst_internal),
        .wr_en(fifo_wr_en),
        .din(fifo_din),
        .full(fifo_full),
        
        .rd_clk(mck_i),
        .rd_rst(rst_mck),
        .rd_en(fifo_rd_en),
        .dout(fifo_dout),
        .empty(fifo_empty)
    );

    wire active_rst   = USE_FIFO ? rst_mck : rst_internal;
    wire stage_clk    = USE_FIFO ? mck_i : bck_i;
    wire stage_pos_ce = USE_FIFO ? clean_bck_pos_ce : 1'b1;
    wire stage_neg_ce = USE_FIFO ? clean_bck_neg_ce : 1'b1;
    
    // Mux timing signals based on ENABLE_FIFO
    wire        stage_bck      = USE_FIFO ? clean_bck : bck_i;
    wire        stage_lrck_d   = USE_FIFO ? clean_lrck_d : rx_lrck_d;
    wire [5:0]  stage_bit_cnt  = USE_FIFO ? clean_bit_cnt : rx_bit_cnt;
    wire [23:0] stage_left_in  = USE_FIFO ? fifo_dout[47:24] : rx_left_data;
    wire [23:0] stage_right_in = USE_FIFO ? fifo_dout[23:0]  : rx_right_data;
    wire        stage_frame_done = USE_FIFO ? (clean_frame_done && fifo_output_valid) : rx_frame_done;

    // 5. 2x Oversampling FIR Module (Stage 0.5 - 31-Tap HBF + Inverse Sinc)
    wire [23:0] os_left_data;
    wire [23:0] os_right_data;

    oversampler_fir #(
        .WIDTH(24)
    ) oversampler_inst (
        .clk_i(stage_clk),
        .rst_i(active_rst),
        .clk_en_i(stage_pos_ce),
        .frame_done_i(stage_frame_done),
        .bit_cnt_i(stage_bit_cnt),
        .left_data_i(stage_left_in),
        .right_data_i(stage_right_in),
        .left_data_o(os_left_data),
        .right_data_o(os_right_data)
    );

    // DSP Path Multiplexing
    // dsp_update at bit_cnt==1 (Phase1) and bit_cnt==33 (Phase0) for 2x OS
    wire [23:0] dsp_in_left  = USE_OS ? os_left_data  : stage_left_in;
    wire [23:0] dsp_in_right = USE_OS ? os_right_data : stage_right_in;
    wire        dsp_update   = USE_OS ? (stage_pos_ce && (stage_bit_cnt == 6'd1 || stage_bit_cnt == 6'd33)) : stage_frame_done;

    // 6. Audio DSP Pipeline Core (Stage 1 - Parametric 24-bit to 16-bit)
    audio_dsp #(
        .IN_WIDTH(24),
        .OUT_WIDTH(16)
    ) dsp_inst (
        .clk_i(stage_clk),
        .rst_i(active_rst),
        .dsp_update_i(dsp_update),
        .left_data_i(dsp_in_left),
        .right_data_i(dsp_in_right),
        .left_data_o(dsp_left_data),
        .right_data_o(dsp_right_data)
    );

    // 7. Serial Transmitter Module (Stage 2 - Parametric 16-bit)
    pcm56_transmitter #(
        .FORMAT_I2S(FORMAT_I2S),
        .ENABLE_OS(ENABLE_OS),
        .WIDTH(16),
        .USE_CLOCK_ENABLE(ENABLE_FIFO)
    ) transmitter_inst (
        .clk_i(stage_clk),
        .rst_i(active_rst),
        .shift_ce_i(stage_neg_ce),
        .left_data_i(dsp_left_data),
        .right_data_i(dsp_right_data),
        .bit_cnt_i(stage_bit_cnt),
        .lrck_d_i(stage_lrck_d),
        .sdo2_o(sdo2_o),
        .le2_o(le2_o),
        .sdo3_o(sdo3_o),
        .le3_o(le3_o)
    );

    // --------------------------------------------------------------------------
    // Low-Jitter Output Clock Reclocking via ODDRX1F Primitives
    // --------------------------------------------------------------------------
`ifdef SYNTHESIS
    wire bck_oddr_clk = USE_FIFO ? clean_bck : bck_i;
    wire oddr_d0 = !INV_BCK;
    wire oddr_d1 = INV_BCK;

    ODDRX1F oddr_bck2 (
        .D0(oddr_d0),
        .D1(oddr_d1),
        .SCLK(bck_oddr_clk),
        .RST(active_rst),
        .Q(bck2_o)
    );

    ODDRX1F oddr_bck3 (
        .D0(oddr_d0),
        .D1(oddr_d1),
        .SCLK(bck_oddr_clk),
        .RST(active_rst),
        .Q(bck3_o)
    );
`else
    // Behavioral Model for local iverilog testbench compatibility
    assign bck2_o = (INV_BCK == 1) ? ~stage_bck : stage_bck;
    assign bck3_o = (INV_BCK == 1) ? ~stage_bck : stage_bck;
`endif

endmodule
