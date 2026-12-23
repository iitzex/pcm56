# Constrained-random test + coverage

每 config × seed 產生 constrained-random stimulus，iverilog 跑
`stage_probe_tb.sv` dump 每階段中間值，餵同目錄 `stages.py` 軟體模型
逐階段 exact 比對（bit-true，mismatch 0 才 PASS），並從 dump 統計
功能涵蓋 bins。

## 檔案

- `random_test.py` — constrained-random + 功能涵蓋（38 coverpoints）
- `stage_probe_tb.sv` — stage probe testbench
- `stages.py` — 分階段軟體模型（係數從 RTL parse，避免 drift）
- `verify.py` + `dsp_unit_tb.sv` — 逐階段 bit-to-bit 驗證（dsp_unit compensation gain）
- `codecov.py` — Verilator RTL line/branch/toggle coverage

## 如何跑

```sh
# 全部 config x 4 seeds（功能涵蓋 100% 的完整跑法）
python3 sim/random/random_test.py --seeds 4

# 單一 config / seed 快速驗證
python3 sim/random/random_test.py --seeds 1 --only os2_is_hr

# RTL code coverage（需 verilator；ecp5-JTAGG sibling repo，
# 路徑可用環境變數 ECP5_JTAGG 指定，預設 ../../ecp5/ecp5-JTAGG）
python3 sim/random/codecov.py
```

結果寫 `results.json` / `codecov.json`（同目錄，*.json 已 gitignore）；
中間檔在 `runs/`、`covbuild/`，勿 commit。

## 涵蓋率結果（2026-12-23，HEAD 2d00713）

- 功能涵蓋：**38/38 = 100%**，missing=[]
  （模式 OS2/OS4/NOS、inverse-sinc/headroom/dc_block 開關、compensation、
  I2S/LJ、128/256/512Fs、slip/xfade、FIFO repeat/drop、輸入 corner、
  飽和邊界）
- Constrained-random bit-true：16 configs × 4 seeds + dsp_unit，
  compared **1,068,447**，mismatches **0**
- RTL code coverage（Verilator union）：多數模組 line 100%；
  oversampler_fir line 89.6% / branch 95.5% / toggle 100%；
  calib_regs、dc_block、audio_dsp、i2s_top 未滿與 waiver 見
  codecov.py 註解與當日報告。
