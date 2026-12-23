// ==============================================================================
// ECP5 EHXPLLL — MCK Clock Cleaner (Optional, Parameterized Loop Bandwidth)
// SystemVerilog (IEEE 1800-2012) — Yosys/nextpnr compatible.
// Use via `USE_MCK_PLL` parameter in i2s_top.sv.
// ==============================================================================
module pll_mck_clean #(
    parameter int MCK_FREQ_MHZ   = 22_579_200 / 1_000_000,  // Input MCK frequency (MHz)
    parameter int OUT_FREQ_MHZ   = 22_579_200 / 1_000_000,  // Output frequency (MHz)
    parameter int VCO_FREQ_MHZ   = 451_584_000 / 1_000_000, // VCO frequency (MHz, 400-800)
    // Loop bandwidth control via charge pump / LF components
    parameter int ICP_CURRENT    = 3,  // 0-7: charge pump current (lower = narrower BW)
    parameter int LPF_RESISTOR   = 4,  // 0-7: loop filter resistor (higher = narrower BW)
    parameter int LPF_CAPACITOR  = 2   // 0-3: loop filter capacitor
) (
    input  logic clk_i,      // Noisy MCK input
    input  logic rst_i,      // Active-high reset
    output logic clk_o,      // Cleaned MCK output
    output logic lock_o      // PLL lock indicator
);

    localparam int CLKI_DIV  = VCO_FREQ_MHZ / MCK_FREQ_MHZ;
    localparam int CLKFB_DIV = VCO_FREQ_MHZ / OUT_FREQ_MHZ;
    localparam int CLKOP_DIV = CLKFB_DIV;

    // ECP5 EHXPLLL primitive
    EHXPLLL #(
        .CLKI_DIV(CLKI_DIV),
        .CLKFB_DIV(CLKFB_DIV),
        .CLKOP_DIV(CLKOP_DIV),
        .CLKI_FREQ(MCK_FREQ_MHZ),
        .CLKOP_FREQ(OUT_FREQ_MHZ),
        .FEEDBK_PATH("CLKOP"),
        .PLL_LOCK_MODE(1),
        .ICP_CURRENT(ICP_CURRENT),
        .LPF_RESISTOR(LPF_RESISTOR),
        .LPF_CAPACITOR(LPF_CAPACITOR)
    ) pll_inst (
        .CLKI(clk_i),
        .RST(rst_i),
        .CLKFB(clk_o),
        .CLKOP(clk_o),
        .LOCK(lock_o),
        // Unused outputs
        .CLKOS(),
        .CLKOS2(),
        .CLKOS3()
    );

endmodule