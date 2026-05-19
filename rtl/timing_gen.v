// ==============================================================================
// Local Timing Generator (Clean Domain)
// ==============================================================================
module timing_gen (
    input  wire mck_i,
    input  wire rst_mck_i,
    
    output reg  clean_bck_o,
    output reg  [5:0] clean_bit_cnt_o,
    output reg  clean_lrck_o,
    output reg  clean_lrck_d_o,
    output wire clean_frame_done_o
);

    // --------------------------------------------------------------------------
    // Jitter-free clean_bck from mck_i
    // --------------------------------------------------------------------------
    // Assuming mck_i is 256Fs, we divide by 4 to get 64Fs clean_bck.
    reg [1:0] clean_bck_div = 0;

    always @(posedge mck_i or posedge rst_mck_i) begin
        if (rst_mck_i) begin
            clean_bck_div <= 0;
            clean_bck_o   <= 0;
        end else begin
            // Toggle clean_bck every 2 mck_i cycles (Divide by 4)
            if (clean_bck_div >= 2'd1) begin
                clean_bck_div <= 0;
                clean_bck_o   <= ~clean_bck_o;
            end else begin
                clean_bck_div <= clean_bck_div + 2'd1;
            end
        end
    end

    // --------------------------------------------------------------------------
    // Clean I2S Timing generation (clocked by clean_bck to prevent race conditions)
    // --------------------------------------------------------------------------
    always @(posedge clean_bck_o or posedge rst_mck_i) begin
        if (rst_mck_i) begin
            clean_bit_cnt_o <= 0;
            clean_lrck_o    <= 0;
            clean_lrck_d_o  <= 0;
        end else begin
            clean_lrck_d_o  <= clean_lrck_o;
            clean_bit_cnt_o <= clean_bit_cnt_o + 6'd1;
            
            if (clean_bit_cnt_o == 6'd31) clean_lrck_o <= 1'b1; // Right slot
            if (clean_bit_cnt_o == 6'd63) clean_lrck_o <= 1'b0; // Left slot
        end
    end

    // Pulse at the end of the clean frame (Read trigger for FIFO)
    assign clean_frame_done_o = (clean_bit_cnt_o == 6'd63);

endmodule
