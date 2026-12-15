# Commit plan for the 2026-12-15 verification batch (not yet committed)

Suggested split, in order, each leaving `make sim_all` green:

1. `fix(fir): 47-tap half-band coefficients (was factor-of-two cutoff error)`
   rtl/oversampler_fir.sv coeff tables, sim/design_fir_coeffs.py,
   sim/analyze_fir_response.py, README response claims.
2. `fix(fifo): fifo_drop extra-read recentering + sim clock model`
   rtl/i2s_top.sv, rtl/async_fifo.sv, README zero-crossing correction.
3. `fix(tx): LE pulses in both OS windows for LJ format`
   rtl/pcm56_transmitter.sv.
4. `feat(fir): circular BRAM history (4196 -> 793 LUT4) + phase1 bypass`
   rtl/oversampler_fir.sv MAC/history restructure.
5. `feat: MCK ratio, inverse-sinc, FIFO prefill, RX width/slot params,
   clock-loss mute, dbg taps`
   rtl/timing_gen.sv, rtl/i2s_top.sv, rtl/i2s_receiver.sv.
6. `test: bit-true stage comparison environment + drift/clock sweep`
   sim/bittrue/, sim/*_tb.sv, sim/check_coeff_drift.py, Makefile.
7. `test: soak, mutation, reset, clock-loss, lint, CI`
   sim/mutation_test.py, sim/reset_tb.sv, sim/clock_loss_tb.sv,
   .github/workflows/sim.yml, tools/get_toolchain.sh.
8. `feat(hil): ecp5-JTAGG ILA stage capture wrapper + host compare`
   sim/hil/.

Backup snapshot of the uncommitted state:
workspace/pcm56-backups/2026-12-15-2045/ (tracked.patch + untracked.tar.gz).
