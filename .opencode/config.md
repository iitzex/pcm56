# PCM56 FPGA Audio DAC - Jitter Reduction Guidelines

## 當前架構優勢 (已實作)
- ✅ **Async FIFO CDC** — 隔離抖動的 I2S BCK 與乾淨 MCK 域
- ✅ **FIFO 回中機制** — 吸收長期時鐘漂移，無爆音
- ✅ **DCCA on MCK** — 全域時鐘緩衝器用於乾淨域
- ✅ **Gated FIR clock** — MAC 運算透過 DCCA CE 位移離 BCK 邊緣
- ✅ **ODDRX1F + DCCA 輸出 BCK** — DDR IO + 全域緩衝器給 DAC 時鐘

---

## 建議優化 (依影響力排序)

### 1. **用 PLL 取代 DCCA 清理 MCK** (最高影響)
```systemverilog
// 現狀：DCCA 僅緩衝，無抖動衰減
// 建議：加入 ECP5 EHXPLLL 清理 MCK 再送 DCCA
EHXPLLL #(
    .CLKI_DIV(1), .CLKOP_DIV(1), .CLKFB_DIV(1),
    .CLKI_FREQ(22.579), .CLKOP_FREQ(22.579)
) pll_mck (
    .CLKI(mck_i), .CLKO(mck_clean), .RST(1'b0), .LOCK()
);
```
- **原因**：Amanero MCK 約 100-300ps RMS 抖動，ECP5 PLL 可衰減至 20-50ps
- **限制**：鎖定範圍 ±300ppm，確認 Amanero MCK 穩定度

### 2. **用 PLL 產生乾淨 BCK/LRCK** (取代分頻器)
```systemverilog
// timing_gen.sv 目前用觸發器分頻 MCK/4
// 建議：用 PLL CLKOS/CLKOS2 產生 BCK/LRCK，相位對齊
EHXPLLL #(
    .CLKOP_DIV(4),    // BCK = MCK/4
    .CLKOS_DIV(256),  // LRCK = MCK/256
    .CLKOS_PHASE(0)   // BCK↑/LRCK 邊緣對齊
) pll_timing (...);
```
- **原因**：觸發器分頻累積抖動；PLL 輸出相位對齊、低抖動

### 3. **Source-Synchronous FIFO 讀取時鐘** (若 Amanero 支援)
```
Amanero → I2S BCK + LRCK + Data
       → 同時輸出：MCK (乾淨) 或 BCK×N (PLL 參考時鐘)
```
- 若 Amanero 可輸出乾淨 **512×fs** 或 **256×fs** 時鐘，直接餵給 PLL REFCLK，別用它的 MCK

### 4. **收緊 FIFO 水位門檻**
```systemverilog
// async_fifo.sv
parameter int ALMOST_EMPTY_THRESH = 16;  // 原 3  (≈0.3 sample @ 44.1k)
parameter int ALMOST_FULL_THRESH  = 16;  // 原 8
```
- **原因**：預設 3/8 在 1024 深度 = 約 70µs/180µs 反應時間。收緊 = 更快漂移修正，累積抖動較小
- **權衡**：太緊 → 暫態抖動觸發誤觸發 drop/repeat

### 5. **輸出 SDO/LE/BCK 加 IOB 寄存器**
```systemverilog
// i2s_top.sv — 加 IOB 屬性消除 fabric routing 抖動
(* IOB="TRUE", SLEWRATE="FAST" *) OBUF sdo2_obuf (.O(sdo2_pin), .I(sdo2_o));
(* IOB="TRUE", SLEWRATE="FAST" *) OBUF le2_obuf  (.O(le2_pin),  .I(le2_o));
(* IOB="TRUE", SLEWRATE="FAST" *) OBUF bck2_obuf (.O(bck2_pin), .I(bck2_o));
```
- **原因**：IOB 註冊器消除輸出時鐘到輸出的抖動

### 6. **FIR 時鐘用獨立 PLL** (進階)
```systemverilog
// fir_clk 目前從 MCK 經 DCCA CE 閘控
// 建議：獨立 PLL 跑 2×MCK (90° 相位偏移離 BCK 邊緣)
EHXPLLL #(
    .CLKOP_DIV(2), .CLKOP_PHASE(90)  // 45.1584 MHz, 90° offset
) pll_fir (.CLKI(mck_clean), .CLKOP(fir_clk));
```
- **原因**：目前閘控時鐘仍源自 MCK 邊緣。獨立 PLL 經校準相位 = 確定性 MAC 時機

### 7. **PCB 層面** (若可控制硬體)
| 項目 | 建議 |
|------|------|
| **MCK 走線** | 50Ω 阻抗匹配，≤50mm，地平面參考，遠離 BCK/SD |
| **Amanero 供電** | 專用 LDO (LT3042/TPS7A47)，磁珠 + 10µF + 0.1µF 貼 FPGA 腳位 |
| **FPGA VCCIO** | I2S/PCM56 bank 獨立安靜 1.8V/2.5V，與 core 分開 |
| **PCM56 BCK** | FPGA 腳位串聯 33Ω，50Ω 走線到 DAC |

---

## 快速見效項目 (無 PCB 改動)

| 修改 | 工作量 | 預期抖動改善 |
|------|--------|--------------|
| 加 IOB 寄存器於所有 DAC 輸出 | 3 行 | ~50-100ps 輸出抖動 |
| 收緊 FIFO 水位到 16/16 | 1 行 | ~10-20% 漂移免疫力 |
| 加 EHXPLLL 清理 MCK | ~30 行 | **2-5×** (若 MCK 抖動大) |
| 用 PLL 取代 timing_gen 分頻器 | ~40 行 | 消除分頻器累積抖動 |

---

## 建議實作順序
1. **加 IOB 寄存器** 於所有 DAC 輸出 (立即、零風險)
2. **收緊 FIFO 水位** 到 16/16 (測試有無 glitch)
3. **加 EHXPLLL 清理 MCK** (驗證你的 Amanero 能鎖定)
4. **用 PLL 輸出取代 timing_gen 分頻器**
5. **如需要**：獨立 FIR PLL 並校準相位

---

需要我實作哪項？可從 IOB 寄存器 + 水位調整開始，或直接加 PLL 整合。