// ==============================================================================
// I2S to Dual PCM56 DAC Serial Converter (Hierarchical Pipelined Top-Level)
// ==============================================================================
module i2s_top #(
    parameter FORMAT_I2S = 1, // 1: I2S (default), 0: Left-Justified (LJ)
    parameter INV_BCK    = 0, // 1: Invert bit clock internally, 0: Normal (default)
`ifdef ENABLE_OS
    parameter ENABLE_OS  = 1
`else
    parameter ENABLE_OS  = 0
`endif
) (
    input wire mck_i,
    input wire rst_i, // Bypassed internally, kept for port compatibility
    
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

    // Prevent optimization warnings for unused inputs
    wire mck_unused;
    wire rst_unused;
    assign mck_unused = mck_i;
    assign rst_unused = rst_i;

    // --------------------------------------------------------------------------
    // Robust Internal Power-On Reset (POR) Generator
    // --------------------------------------------------------------------------
    reg [1:0] por_counter = 2'd0;
    reg rst_internal = 1'b1;

    always @(posedge bck_i) begin
        if (por_counter < 2'd3) begin
            por_counter  <= por_counter + 2'd1;
            rst_internal <= 1'b1;
        end else begin
            rst_internal <= 1'b0;
        end
    end

    // --------------------------------------------------------------------------
    // Double-Flop Input Synchronizers (Metastability Eradication)
    // --------------------------------------------------------------------------
    reg lrck_sync0 = 1'b0, lrck_sync1 = 1'b0;
    reg data_sync0 = 1'b0, data_sync1 = 1'b0;

    always @(posedge bck_i or posedge rst_internal) begin
        if (rst_internal) begin
            lrck_sync0 <= 1'b0;
            lrck_sync1 <= 1'b0;
            data_sync0 <= 1'b0;
            data_sync1 <= 1'b0;
        end else begin
            lrck_sync0 <= lrck_i;
            lrck_sync1 <= lrck_sync0;
            data_sync0 <= data_i;
            data_sync1 <= data_sync0;
        end
    end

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
    // 1. Audio Capture Module (Stage 0 - Parametric 24-bit Capture)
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

    // 1.5. 2x Oversampling Module (Stage 0.5 - Parametric 24-bit OS)
    wire [23:0] os_left_data;
    wire [23:0] os_right_data;

    oversampler_2x #(
        .WIDTH(24)
    ) oversampler_inst (
        .clk_i(bck_i),
        .rst_i(rst_internal),
        .frame_done_i(rx_frame_done),
        .lrck_d_i(rx_lrck_d),
        .lrck_left_val((FORMAT_I2S == 1) ? 1'b0 : 1'b1),
        .left_data_i(rx_left_data),
        .right_data_i(rx_right_data),
        .left_data_o(os_left_data),
        .right_data_o(os_right_data)
    );

    // DSP Path Multiplexing
    wire [23:0] dsp_in_left  = (ENABLE_OS == 1) ? os_left_data  : rx_left_data;
    wire [23:0] dsp_in_right = (ENABLE_OS == 1) ? os_right_data : rx_right_data;
    wire        dsp_update   = (ENABLE_OS == 1) ? (rx_bit_cnt == 6'd1) : rx_frame_done;

    // 2. Audio DSP Pipeline Core (Stage 1 - Parametric 24-bit to 16-bit)
    audio_dsp #(
        .IN_WIDTH(24),
        .OUT_WIDTH(16)
    ) dsp_inst (
        .clk_i(bck_i),
        .rst_i(rst_internal),
        .dsp_update_i(dsp_update),
        .left_data_i(dsp_in_left),
        .right_data_i(dsp_in_right),
        .left_data_o(dsp_left_data),
        .right_data_o(dsp_right_data)
    );

    // 3. Serial Transmitter Module (Stage 2 - Parametric 16-bit)
    pcm56_transmitter #(
        .FORMAT_I2S(FORMAT_I2S),
        .ENABLE_OS(ENABLE_OS),
        .WIDTH(16)
    ) transmitter_inst (
        .bck_i(bck_i),
        .rst_i(rst_internal),
        .left_data_i(dsp_left_data),
        .right_data_i(dsp_right_data),
        .bit_cnt_i(rx_bit_cnt),
        .lrck_d_i(rx_lrck_d),
        .sdo2_o(sdo2_o),
        .le2_o(le2_o),
        .sdo3_o(sdo3_o),
        .le3_o(le3_o)
    );

    // --------------------------------------------------------------------------
    // Low-Jitter Output Clock Reclocking via ODDRX1F Primitives
    // --------------------------------------------------------------------------
`ifdef SYNTHESIS
    wire oddr_d0 = !INV_BCK;
    wire oddr_d1 = INV_BCK;

    ODDRX1F oddr_bck2 (
        .D0(oddr_d0),
        .D1(oddr_d1),
        .SCLK(bck_i),
        .RST(rst_internal),
        .Q(bck2_o)
    );

    ODDRX1F oddr_bck3 (
        .D0(oddr_d0),
        .D1(oddr_d1),
        .SCLK(bck_i),
        .RST(rst_internal),
        .Q(bck3_o)
    );
`else
    // Behavioral Model for local iverilog testbench compatibility
    assign bck2_o = (INV_BCK == 1) ? ~bck_i : bck_i;
    assign bck3_o = (INV_BCK == 1) ? ~bck_i : bck_i;
`endif

endmodule
