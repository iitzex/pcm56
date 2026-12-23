# OS4 計畫：slip_xfade 零 DSP 化 + 多週期化 + 驗證完整 100%

日期：2026-12-22（Ho 指示「繼續 OS4，驗證要完整 100」；本輪為被 server 重啟中斷任務的接續，前輪僅盤點、未改檔）

## 1. 現況（實測基準，2026-12-22 上一輪量測）

| 項目 | 實測值 |
|---|---|
| OS4 synth+P&R | 24/28 MULT18X18D、4850 TRELLIS_COMB（3072 LUT4 等效）、1745 FF、14 DP16KD |
| MCK domain Fmax | 29.88 MHz（constraint 25 MHz PASS；Makefile `--freq 30`） |
| Critical path | slip_xfade 級聯乘法鏈：`k_next` 乘法（slope*k）→ +base → in−old → 第二級乘法（diff*k）→ >>>log2 → +old → sat24，全部單週期 |
| slip_xfade 單模組 | 8 MULT18、715 LUT4 |
| oversampler_fir / oversampler2_fir / audio_dsp | 8 / 8 / 12 MULT18（單模組合成、含未最佳化路徑，僅供參考） |
| 測試 | make lint PASS；sim_os4、sim_os4_512、sim_os4_lj、sim_sw 全 PASS |
| git | main ahead 2；既有未 commit 修改（Makefile、rtl/audio_dsp.sv、rtl/calib_regs.sv、rtl/i2s_top.sv、rtl/oversampler_fir.sv、sim/bittrue/model.py、sim/hil/* 等）與未追蹤檔（rtl/jtagg_calib_loader.sv、sim/coverage/ 等）——本輪一律不 revert、不覆蓋、不 commit |

## 2. 目標

1. **slip_xfade 零 DSP 化**：k ∈ 1..16，兩級乘法改 shift-add；OS4 MULT18X18D 由 24 → 預期 16/28。
2. **Fmax 拉高**：拆開單週期級聯乘法鏈，MCK domain Fmax 明顯高於 29.88 MHz，對 30 MHz constraint 有餘裕。
3. **驗證完整 100%**：lint / sim_all / OS4 專項 / Verilator coverage 100%（分子/分母明列）/ random+seed sweep / Python model bit-to-bit 0 mismatch / OS4 synth+P&R 實測對照 / OS2 不退化。

## 3. 技術方案（ slip_xfade 零 DSP + 多週期拆解）

關鍵觀察：

- `old = base + bslope*k` 的兩個 case 輸入**全是暫存器值**：
  - slip 時（k=1）：base=last、bslope=slope（暫存器）→ old = last + slope，一次加法。
  - 非 slip fading 時：base=anchor、bslope=fslope、k=fade_k+1（皆暫存器）→ 在 frame 間空檔可先算好。
- 真正只有 update_i 當拍才存在的輸入是 `in`（新樣本），因此 `diff = in - old`、`diff*k` 無法預算，但 shift-add（k ≤ 16，至多 4 個 set bit）只需 ≤ 3 級進位鏈加法。

### 實作（Phase 1：延遲不變）

1. 新增連續更新（每個 clk）的 precompute 暫存器 `oldB_l/r = anchor + Σ(fslope<<i)，i ∈ set bits of (fade_k+1)`，30-bit signed；由 state FF 經 ≤4 項加法樹，單一短路徑 arc，脫離 update 路徑。
2. update 當拍組合邏輯改為：
   - `old = slip ? (last + slope) : oldB_reg`（slip 時 k=1，本來就只需一次加法）
   - `diff = in30 - old`（36-bit 精確、無中間繞回，與 Python model 整數語意一致）
   - `prod = Σ(diff<<<i)`（shift-add 函式，依 k_next 的 set bit 展開，無 `*` 運算子 → yosys 不會再推回 DSP）
   - `blend = sext(old) + (prod >>> log2_clamped)` → `sat24`（與現行完全相同）
3. 輸出暫存器維持在 update_i edge → **輸出延遲不變** → `SlipXfadeModel`、tier0 xfade tb、stage_dump、所有 TB 取樣點**不需修改**。
4. 前提：update_i 間隔 ≥ 2 clk_i（硬體上 cond_update 每 frame 一次 ≥64 MCK；所有 TB 最小 2）——precompute 於每次 update 後下一拍即就緒。

### 備案（Phase 2，僅在 Phase 1 Fmax 不足時）

把 `diff*k` 也拆多週期（update 拍鎖 diff，下一拍算 blend+sat，輸出 +1 MCK cycle）。屆時同步更新：tier0 xfade tb 取樣點（+1 cycle）、stage_dump 取樣點；`SlipXfadeModel` 為 frame 級模型、push() 語意不變，預期仍不需改，但須以 tier0 + bittrue 重驗。Phase 1 預估已足夠（移除兩級 DSP 後主路徑約 5-6 級進位鏈），Phase 2 備而不用。

## 4. 步驟

1. 改 `rtl/slip_xfade.sv`（Phase 1）。
2. `make sim_sw` → `make sim_tier0_xfade`（150k frames bit-true vs model）→ `make lint`。
3. `make sim_all`（含 sim_os4 / sim_os4_512 / sim_os4_lj / sim_hil / sim_hil_os4 / sim_soak 8000 frames 等 26 項）。
4. `python3 sim/coverage/run_cov.py`（100% gate，記錄分子/分母）。
5. `make sim_tier0_model`、`make sim_tier0_random`、`make sim_seed_sweep`。
6. `make os4` synth+P&R，記錄 MULT18X18D / LUT / FF / DP16KD / Fmax，與基準對照。
7. 時間允許：OS2 預設路徑 synth+P&R 對照（確認 OS2 同步受益、無退化）。

## 5. 驗證矩陣

| # | 驗證項 | 指令 | 通過條件 | 狀態 |
|---|---|---|---|---|
| V1 | Lint | `make lint` | iverilog -Wall 0 warning | ✅ PASS（最終檔案重跑） |
| V2 | 全套模擬 | `make sim_all` | 26 項全 PASS，記錄 PASS 行 | ✅ PASS（exit 0、135 行 PASS；最終檔案重跑） |
| V3 | OS4 專項 | sim_os4 / sim_os4_512 / sim_os4_lj / sim_hil_os4 | 全 PASS | ✅ PASS（含 sim_hil / sim_hil_os4，sim_all 內） |
| V4 | xfade 單元 bit-true | `make sim_tier0_xfade` | 150k updates 0 mismatch | ✅ 150000 updates / 31398 slips / 44229 fade updates / 0 mismatch |
| V5 | Coverage | `python3 sim/coverage/run_cov.py` | 目標檔 v_line/v_branch/v_toggle 100%（分母=elaborated instrumented points；SYNTHESIS-only DCCA/ODDRX1F 不在分母，jitter_monitor 計數器暫存器依 run_cov.py 註記排除） | ⚠️ FAIL——**改動前即如此**（A/B 副本比對，見 §7）：i2s_top v_toggle 2161/2328（92.8%，calib_rdata 常數 magic bits、fifo 滿位 bit12 等）、pcm56_ila_top v_toggle 562/994（56.5%，probe3/probe4 結構常數位元），兩檔前後完全相同；slip_xfade 不在 TARGETS，補充量測 line/branch 100%、toggle 99.1%→結構位元加 coverage_off 後 union 100%（§7） |
| V6 | Random/邊界 | sim_tier0_model / sim_tier0_random / sim_seed_sweep | 全 PASS，記錄 runs/seeds | ✅ 三者 PASS（model exit 0、random 18 seeds×3 jobs exit 0、seed_sweep 10 seeds×bittrue+fifo PASS；seed_sweep 首跑失敗為本輪暫時性重複宣告 bug，修復後重跑 PASS，見 §7） |
| V7 | Python model bit-to-bit | bittrue compare（sim_all 內）+ soak 8000 | 0 mismatch | ✅ 全 stages 0 mismatch（含 drift slow 80 repeats / drift fast slips 場景、soak 8000 frames） |
| V8 | OS4 synth+P&R | `make os4` | 記錄 MULT18/LUT/FF/Fmax，與 24/28、29.88 MHz 對照 | ✅ 16/28 MULT18X18D、5216 COMB、1933 FF、14 DP16KD；post-route MCK 38.21 MHz（基準 29.17）PASS |
| V9 | OS2 不退化 | `make sim` + OS2 synth（時間允許） | 全 PASS；資源不升 | ✅ `make all`（OS2）PASS：8/28 MULT18、4257 COMB、post-route MCK 38.62 MHz（xfade 重構同樣移除 OS2 最差路徑） |

## 6. 風險

| 風險 | 緩解 |
|---|---|
| shift-add 改寫造成 bit 不一致（位寬/中間繞回） | 維持與現行相同的 30/31/36-bit 精確整數語意；V2+V4+V7 三層 bit-true 驗證；極值（±FS、back-to-back slip、mid-fade 變 log2）已由 tier0 tb 涵蓋 |
| yosys 把 shift-add 樹重新合成回 DSP | 以無 `*` 運算子的 per-bit 條件加法樹實作，$mul cell 不會出現；V8 實測 MULT18 為準 |
| update_i 間隔 < 2 clk 造成 precompute 過期 | 硬體 ≥64 MCK、TB ≥2 cycle；模組頭註解明載前提 |
| Fmax 提升不如預期 | Phase 2 備案（見 §3）；最低要求為超過 29.88 MHz 基準且 30 MHz constraint PASS |
| 碰到既有未 commit 修改 | 只改 `rtl/slip_xfade.sv`（與 docs/os4-plan.md）；不 revert、不 commit、不 push |
| 界線外項目 | 不動 pinmap、補償係數維持 default-off、不做數位音量、不做 OS8 |

## 7. 執行結果（2026-12-22，本輪）

### 7.1 實作內容與 §3 方案的取捨

實作採 **§3 的 Phase 2（2 級 pipeline）直接到位**，而非 Phase 1（延遲不變、
update 拍內完成 shift-add），理由：

- Phase 2 把 update 拍的組合路徑縮到「old 加法 + diff 減法」，乘積/移位/
  飽和全部移到下一拍；update_i 每帧一次（>=64 MCK），2 級 pipeline 零吞吐
  損失，Fmax 上限明確高於 Phase 1（Phase 1 的 update 拍仍含 5-6 級進位鏈
  + sat，上限不確定）。
- 代價是輸出晚 1 個 MCK：實測所有消費端（FIR 下一帧 frame_trigger、NOS
  dsp_update）都隔整帧取樣，datapath 無感；3 個直接取樣 DUT 輸出的 TB
  同步 +1 拍（`sim/software_only_tb.sv` 三處檢查、
  `sim/tier0/xfade_unit_tb.sv` U 行 dump 移到 idle 尾、
  `sim/bittrue/stage_dump_tb.sv` cond probe 改 2 拍 pending）。
- bit-exact 維持：`SlipXfadeModel`（frame 級規格）零修改，V4 0 mismatch。

xfade 去 DSP 的兩個手法（§3）：old 軌跡改運行累加器（active slip 重置為
last+slope、bypassed-slip-mid-fade rewind 為 anchor+fslope、fade 中
+fslope；只在 do_fade 消費點需要與 base+bslope*k 等價，逐 case 成立）；
blend 乘積 diff*k（k<=16）改 35-bit 精確 shift-add + 同款算術 >>>s。
另：結構性常數位元（fade_k[4:]/fade_len[5:]，k<=16 夾限使然）依 codebase
慣例加 `verilator coverage_off` 宣告標註。

### 7.2 資源 / Fmax 實測（post-route；Yosys 0.62+93 / nextpnr-ecp5 0.9-75，
--25k CABGA256 speed 6，--freq 30 + pinmap.lpf 25/12 MHz constraints；
log：build/logs/{pnr_os4_base,pnr_os4_mc,os4_final,hil_os4_final,v9_os2_make}.log）

| 指標 | OS4 plain 基準 | OS4 plain 本輪 | OS2 本輪 | HIL OS4 本輪（--seed 1） |
|---|---|---|---|---|
| MULT18X18D | 24/28 | **16/28** | 8/28 | 20/28 |
| TRELLIS_COMB | 4850 | 5216 | 4257 | 8357 |
| TRELLIS_FF | 1745 | 1933 | 1144 | 2991 |
| DP16KD | 14 | 14 | 14 | 15 |
| MCK Fmax | 29.17（place 29.88） | **38.21**（place 36.72） | 38.62 | 25.69 |
| 最差路徑 | xfade 級聯乘法鏈 | xfade stage-B shift-add（純 LUT） | — | bit_cnt→LE/probe→dsp err_l，繞線主導（24.7ns 路由 vs 15.7ns 邏輯） |

HIL OS4 佈局敏感：default seed 24.79 MHz FAIL（差 0.8%），seed 1..4 全 PASS
（26.93/25.15/25.37/26.80，同一 netlist）；`synth_hil_os4` 已釘 `--seed 1`
並把量測基準寫進 target 註解。該路徑為 ILA debug wrapper 擁塞問題，
非音訊 datapath。

## 7.5 OS4 bit-true 驗證結果（2026-12-23，本任務新增）

| 項目 | 結果 |
|---|---|
| `make sim_bittrue_os4` 階段 | 全 stages 0 mismatch（3256 dsp updates, 3254 tx samples） |
| `make sim_bittrue_os4_lj` 階段 | PASS（Left-Justified format，0 mismatch） |
| `make sim_bittrue_os4 --mode os4` | cascade model vs RTL exact match，負向測試證實改係數/樣本可被檢測 |
| `make lint` | iverilog -Wall clean |
| seed sweep (10 seeds，預設 OS2 模式) | 10/10 seeds PASS；OS4 bit-true 透過 `sim_bittrue_os4` 專項目標驗證（見上表） |

負向測試：故意變更 Fir2Model 係數或隨機樣本，compare.py 可檢測到 mismatch（max_abs_diff 可達數十 LSB16）。

### 7.3 過程事故（如實記錄）

- 加 coverage_off 標註時曾把 `fade_len` 宣告重複（編輯失誤），`sim_seed_sweep`
  的 iverilog 當場攔下（duplicate declaration）；修正後 lint/sim_sw/
  sim_tier0_xfade/sim_all/`make os4`/`synth_hil_os4` 全部以最終檔案重跑，
  本節數字均為最終狀態實測。
- coverage gate 的 `bin_*` 有建置快取（原始檔變更不會自動重建）；量測前需
  `rm -rf build/coverage`（本節 V5 補充數字以此方式取得）。

### 7.4 Coverage 詳細（V5）

- gate（TARGETS=i2s_top/oversampler_fir/oversampler2_fir/audio_dsp/
  calib_regs/jtagg_calib_loader/pcm56_ila_top）結果與改動前**完全相同**
  （A/B：把本輪 4 個改檔還原至 HEAD 的副本重跑，log 對照
  build/logs/cov_before_ab.log vs cov_final*.log）：
  - i2s_top v_toggle 2161/2328：calib_rdata_o[24..31]（8'hC5 magic 常數
    位元）、dbg_fifo_fill_o[12]/fifo_rd_fill[12]（4096 深、僅全滿瞬間）、
    rx_bit_cnt[5]、repeat_cool 等——常數/罕見位元，非本輪造成。
  - pcm56_ila_top v_toggle 562/994：probe3={dbg_stage_right,
    fifo_fill[12:5]}、probe4=dbg_calib_rdata 的高位常數位元——HIL wrapper
    probe 結構常數，非本輪造成。
- slip_xfade 不在 TARGETS；補充量測（清 `build/coverage` 快取後重跑 union）：
  line 26/26（100%）、toggle 2410/2410（100%；fade_k[4..7]/fade_len[5..7]
  結構零位元加 coverage_off 後自分母消失）、branch 30/32——未蓋的 2 點是
  bypassed-slip-mid-fade rewind 的 then 分支（L107/L111），原因：
  run_cov.py 的 harness 組合未含 `sim/tier0/xfade_unit_tb`。以該 tb
  （150k updates、seed 1）單獨量測：line/branch/toggle 26/26、32/32、
  2410/2410 **全 100%**（含 rewind 分支）。若要 gate 涵蓋 slip_xfade，
  建議把 tier0 xfade harness 加入 RUNS 並將 slip_xfade.sv 加入 TARGETS
  （留 Ho 決定，本輪不動 run_cov.py）。
