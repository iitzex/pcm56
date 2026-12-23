#!/usr/bin/env python3
"""pcm56 分階段軟體模型 — 每階段獨立模組，整數運算與 RTL 逐位一致。

階段（對應 RTL）:
  DcBlock        rtl/dc_block.sv        24b -> 24b, estimator Q24.8 (32b)
  SlipXfade      rtl/slip_xfade.sv      24b -> 24b, registered output
  Precomp        rtl/oversampler_fir.sv 15-tap inverse-sinc, Q1.23 coeff,
                                        sat_trunc (acc>>23, sat 24b)
  HalfBand127    rtl/oversampler_fir.sv 127-tap half-band polyphase 2x
  HalfBand23     rtl/oversampler2_fir.sv 23-tap half-band polyphase 2x
  Compensation   rtl/audio_dsp.sv compensate() 25b sign-extended in/out
  Quantizer      rtl/audio_dsp.sv NS2-soft+HPDF (或 legacy TPDF+NS1),
                                        24b -> 16b, 4 Galois LFSR free-run MCK
  Pipeline       上列串接 (OS2/OS4, inverse-sinc 開/關)

係數一律從 RTL 原始碼 parse（source of truth，避免 drift）:
  coeff_p0/coeff_p1/coeff_pre_os2/coeff_pre_os4 (oversampler_fir.sv)
  coeff_p0 (oversampler2_fir.sv, 12 taps)
Repo 路徑: 環境變數 PCM56_REPO，預設本檔上兩層 (sim/random -> repo root)。

每階段介面: push(left, right, ...) -> (left_out, right_out) 或 tuple，
狀態在物件內，可單獨餵入 RTL dump 的中間值逐位比對（見 random_test.py）。
"""
import os
import re
import sys
from pathlib import Path

REPO = Path(os.environ.get(
    "PCM56_REPO", Path(__file__).resolve().parents[2]))
sys.path.insert(0, str(REPO / "sim"))
from gen_fir_vectors import parse_coeffs, parse_precomp, sat_trunc  # noqa: E402

MAX24 = (1 << 23) - 1
MIN24 = -(1 << 23)


def _sat24(v):
    return MAX24 if v > MAX24 else (MIN24 if v < MIN24 else v)


def _wrap24(x):
    return ((x - MIN24) & 0xFFFFFF) + MIN24


# ---------------------------------------------------------------- dc_block
class DcBlock:
    """rtl/dc_block.sv: dc_est += (x<<8 - dc_est) >>> shift; y = sat24(x<<8-dc_est).

    輸出用更新前的 estimator（combinational），push 後 estimator 才更新，
    與 RTL update_i edge 的取樣一致。en=False 為純 bypass（estimator 照常追蹤）。
    shift 預設 12（calib_regs 預設，44.1k 時 fc~1.7Hz）。
    """

    def __init__(self, en=False, shift=12):
        self.en = en
        self.shift = shift
        self.dc_l = 0  # signed 32b, Q24.8
        self.dc_r = 0

    @staticmethod
    def _sat24_q8(v):
        if v > MAX24 << 8:
            return MAX24
        if v < MIN24 << 8:
            return MIN24
        return v >> 8  # RTL v[31:8]，算術位移 floor

    def push(self, left, right):
        xl, xr = left << 8, right << 8
        # RTL 差值為 signed[32:0] (33b): 滿幅反極性 DC 時不 wrap,
        # sat24 正確飽和; estimator 更新 sat32 回 32b。
        dl = xl - self.dc_l
        dr = xr - self.dc_r
        yl = self._sat24_q8(dl) if self.en else left
        yr = self._sat24_q8(dr) if self.en else right
        self.dc_l = self._sat32(self.dc_l + (dl >> self.shift))
        self.dc_r = self._sat32(self.dc_r + (dr >> self.shift))
        return yl, yr

    @staticmethod
    def _sat32(x):
        return max(-(1 << 31), min((1 << 31) - 1, x))


# -------------------------------------------------------------- slip_xfade
class SlipXfade:
    """rtl/slip_xfade.sv 精確鏡像（含 bypass 時狀態機照常推進等 quirk）。

    push(l, r, slip, en, log2_len) = 一次 update_i，回傳 registered output。
    log2 clamp 4；en=0 或 log2=0 bypass（仍 registered、一 frame 延遲）。
    """

    def __init__(self):
        self.last_l = self.last_r = 0
        self.slope_l = self.slope_r = 0
        self.anchor_l = self.anchor_r = 0
        self.fslope_l = self.fslope_r = 0
        self.fade_k = 0
        self.fading = False
        self.out_l = self.out_r = 0

    @staticmethod
    def _blend(base, bslope, x, k, log2c):
        old = base + bslope * k
        return _sat24(old + (((x - old) * k) >> log2c))

    def push(self, left, right, slip=False, en=True, log2_len=2):
        left, right = _wrap24(int(left)), _wrap24(int(right))
        log2c = min(int(log2_len) & 0x7, 4)
        active = bool(en) and log2c != 0
        fade_len = 1 << log2c
        k_next = 1 if slip else self.fade_k + 1
        if slip:
            base_l, base_r = self.last_l, self.last_r
            bslope_l, bslope_r = self.slope_l, self.slope_r
        else:
            base_l, base_r = self.anchor_l, self.anchor_r
            bslope_l, bslope_r = self.fslope_l, self.fslope_r
        do_fade = active and (self.fading or slip)
        if do_fade:
            out_l = self._blend(base_l, bslope_l, left, k_next, log2c)
            out_r = self._blend(base_r, bslope_r, right, k_next, log2c)
        else:
            out_l, out_r = left, right
        pre_last_l, pre_last_r = self.last_l, self.last_r
        pre_slope_l, pre_slope_r = self.slope_l, self.slope_r
        self.out_l, self.out_r = out_l, out_r
        self.slope_l = out_l - pre_last_l
        self.slope_r = out_r - pre_last_r
        self.last_l, self.last_r = out_l, out_r
        if active and slip:
            self.anchor_l, self.anchor_r = pre_last_l, pre_last_r
            self.fslope_l, self.fslope_r = pre_slope_l, pre_slope_r
            self.fading = fade_len > 1
            self.fade_k = 1
        elif self.fading:
            if k_next >= fade_len:
                self.fading = False
                self.fade_k = 0
            else:
                self.fade_k = k_next
        return out_l, out_r


# ----------------------------------------------------------------- precomp
class Precomp:
    """15-tap inverse-sinc 前置補償（oversampler_fir.sv PHASE_PRECOMP）。

    z[m] = sat_trunc(sum_k c[k]*x[m-k])，c 為 Q1.23，零 pre-history。
    RTL 用 quiet window 預算 partial + trigger 時補 c[0]*x[m]；
    整數加法與順序無關、rounding 只在 sat_trunc 一次，故 direct form 逐位相同。
    os4=False 用 OS2 latch-rate 係數組，True 用 OS4 組。en=False 為 bypass。
    """

    def __init__(self, os4=False, en=True, headroom=True):  # default -0.75 dB, matches RTL
        self.en = en
        self.headroom = headroom
        self.coeff = parse_precomp(os4)
        self.hist_l = [0] * 15
        self.hist_r = [0] * 15

    def push(self, left, right):
        if not self.en:
            return left, right
        self.hist_l = [left] + self.hist_l[:-1]
        self.hist_r = [right] + self.hist_r[:-1]
        zl = sat_trunc(sum(c * x for c, x in zip(self.coeff, self.hist_l)))
        zr = sat_trunc(sum(c * x for c, x in zip(self.coeff, self.hist_r)))
        if self.headroom:  # RTL scale_headroom: floor(z*30057/32768), -0.75 dB
            zl = (zl * 30057) >> 15
            zr = (zr * 30057) >> 15
        return zl, zr


# ------------------------------------------------------------- half-band 127
class HalfBand127:
    """127-tap half-band polyphase 2x（oversampler_fir.sv phase0/phase1）。

    push 一個 input frame，回傳 ((ph0_l, ph0_r), (ph1_l, ph1_r))，
    stream order 為 ph0 後 ph1。係數 Q1.23 parse 自 RTL；ph1 實際為
    純延遲 31 sample（center tap=1.0），此處照係數表 MAC，結果相同。
    """

    def __init__(self):
        self.p0, self.p1 = parse_coeffs()
        depth = max(len(self.p0), len(self.p1))
        self.hist_l = [0] * depth
        self.hist_r = [0] * depth

    def push(self, left, right):
        self.hist_l = [left] + self.hist_l[:-1]
        self.hist_r = [right] + self.hist_r[:-1]
        return (
            (sat_trunc(sum(c * x for c, x in zip(self.p0, self.hist_l))),
             sat_trunc(sum(c * x for c, x in zip(self.p0, self.hist_r)))),
            (sat_trunc(sum(c * x for c, x in zip(self.p1, self.hist_l))),
             sat_trunc(sum(c * x for c, x in zip(self.p1, self.hist_r)))),
        )


# -------------------------------------------------------------- half-band 23
def _stage2_coeffs():
    rtl = REPO / "rtl" / "oversampler2_fir.sv"
    body = re.search(r"function automatic logic signed \[24:0\] coeff_p0;"
                     r"(.*?)endfunction", rtl.read_text(), re.S).group(1)
    vals = {}
    for idx, expr in re.findall(r"4'd(\d+):\s*\w+ = ([^;]+);", body):
        expr = expr.strip()
        m = re.fullmatch(r"25'sd0 - 25'sd(\d+)", expr)
        vals[int(idx)] = -int(m.group(1)) if m else \
            int(re.fullmatch(r"25'sd(\d+)", expr).group(1))
    coeffs = [vals[i] for i in sorted(vals)]
    assert len(coeffs) == 12, coeffs
    return coeffs


class HalfBand23:
    """23-tap half-band polyphase 2x（oversampler2_fir.sv，OS4 第二級）。

    push 一個 2Fs sample，回傳 (ph0_l, ph0_r, ph1_l, ph1_r) stream order；
    ph1 = 輸入延遲 5 sample。RTL raw 輸出 register 先呈現 ph1，
    i2s_top mux 回 stream order（驗證時以 dump 對齊處理）。
    """

    def __init__(self):
        self.c2 = _stage2_coeffs()
        self.hist_l = [0] * len(self.c2)
        self.hist_r = [0] * len(self.c2)

    def push(self, left, right):
        self.hist_l = [left] + self.hist_l[:-1]
        self.hist_r = [right] + self.hist_r[:-1]
        return (
            sat_trunc(sum(c * x for c, x in zip(self.c2, self.hist_l))),
            sat_trunc(sum(c * x for c, x in zip(self.c2, self.hist_r))),
            self.hist_l[5], self.hist_r[5],
        )


# ------------------------------------------------------------- compensation
class Compensation:
    """rtl/audio_dsp.sv compensate(): sign-offset + per-half gain + glitch。

    輸入/輸出為 25b sign-extended 24b 值（Python int 不截斷，與 RTL
    signed[24:0] 在正常範圍內一致）。係數 Q8.8 LSB16（數值 = 24b units）。
    預設 neutral（en 全關）= bit-identical bypass。
    prev_sign/prev_big/prev_valid 在每次 push 後更新（dsp_update 語意）。
    """

    def __init__(self, comp_en=False, glitch_en=False,
                 off_l=0, off_r=0, gain_pos_l=0, gain_neg_l=0,
                 gain_pos_r=0, gain_neg_r=0, glitch_l=0, glitch_r=0):
        self.comp_en = comp_en
        self.glitch_en = glitch_en
        self.off = (off_l, off_r)
        self.gain_pos = (gain_pos_l, gain_pos_r)
        self.gain_neg = (gain_neg_l, gain_neg_r)
        self.glitch = (glitch_l, glitch_r)
        self.prev_sign = [False, False]
        self.prev_big = [False, False]
        self.prev_valid = False

    def _channel(self, ch, x):
        if not (self.comp_en or self.glitch_en):
            return x
        off = self.off[ch] if self.comp_en else 0
        gain = (self.gain_neg[ch] if x < 0 else self.gain_pos[ch]) \
            if self.comp_en else 0
        crossing = (self.glitch_en and self.prev_valid and self.prev_big[ch]
                    and (x < 0) != self.prev_sign[ch])
        abs_x = -x if x < 0 else x
        off_factor = min(abs_x >> 4, 256)
        off_eff = (off * off_factor) >> 8
        y = x + ((x * gain) >> 20) - (-off_eff if x < 0 else off_eff)
        if crossing:
            y -= -self.glitch[ch] if x < 0 else self.glitch[ch]
        return y

    def push(self, left, right):
        yl = self._channel(0, left)
        yr = self._channel(1, right)
        self.prev_sign = [left < 0, right < 0]
        self.prev_big = [abs(left) > 512, abs(right) > 512]
        self.prev_valid = True
        return yl, yr


# --------------------------------------------------------------- quantizer
# Galois LFSR: (width, poly, reset seed)，rtl/audio_dsp.sv
LFSRS = {
    "l1": (32, 0x80200003, 0xACE1ACE1),
    "l2": (31, 0x08000001, 0x5A5A5A5A),
    "r1": (29, 0x04000001, 0x12345678),
    "r2": (25, 0x00200001, 0x01ABCDEF),
}
TRUNC_BITS = 8


def _lfsr_step(state, width, poly):
    msb = (state >> (width - 1)) & 1
    return (((state << 1) & ((1 << width) - 1)) ^ (poly if msb else 0))


class Quantizer:
    """audio_dsp 量化段: NS + dither + sat + trunc 24->16。

    ns2_en=True（預設）: soft 2nd-order NS，w = xc - (307*e1 - 77*e2)>>8，
    HPDF dither = ((rpdf - prev_rpdf)*181)>>8 再乘 dither_scale>>8。
    ns2_en=False: legacy TPDF（兩 RPDF 差）+ 1st-order NS（ns_coeff Q8）。
    LFSR 在 MCK free-run：advance(cycles) 以兩次 update 間 MCK 數推進，
    或 set_lfsr_state() 從 RTL dump seed。dither_scale/ns_coeff 預設 256。
    輸入為 compensation 後的 xc（25b 範圍）。
    """

    def __init__(self, ns2_en=True, dither_scale=256, ns_coeff=256):
        self.ns2_en = ns2_en
        self.dither_scale = dither_scale
        self.ns_coeff = ns_coeff
        self.state = {k: seed for k, (_, _, seed) in LFSRS.items()}
        self.err_l = self.err_r = 0
        self.err2_l = self.err2_r = 0
        self.prev_rpdf_l = self.prev_rpdf_r = 0

    def set_lfsr_state(self, l1, l2, r1, r2):
        self.state = {"l1": l1, "l2": l2, "r1": r1, "r2": r2}

    def lfsr_state(self):
        s = self.state
        return s["l1"], s["l2"], s["r1"], s["r2"]

    def advance(self, cycles):
        for _ in range(cycles):
            for k, (width, poly, _) in LFSRS.items():
                self.state[k] = _lfsr_step(self.state[k], width, poly)

    def dither(self):
        mask = (1 << TRUNC_BITS) - 1
        if self.ns2_en:
            dl = (((self.state["l1"] & mask) - self.prev_rpdf_l) * 181) >> 8
            dr = (((self.state["r1"] & mask) - self.prev_rpdf_r) * 181) >> 8
        else:
            dl = (self.state["l1"] & mask) - (self.state["l2"] & mask)
            dr = (self.state["r1"] & mask) - (self.state["r2"] & mask)
        return ((dl * self.dither_scale) >> 8,
                (dr * self.dither_scale) >> 8)

    def _channel(self, xc, err, err2, dither):
        if self.ns2_en:
            w = xc - ((307 * err - 77 * err2) >> 8)
        else:
            w = xc - ((err * self.ns_coeff) >> 8)
        y = w + dither
        sat = max(MIN24, min(MAX24, y))
        q = sat >> TRUNC_BITS
        return q, (q << TRUNC_BITS) - w

    def push(self, left, right):
        mask = (1 << TRUNC_BITS) - 1
        dl, dr = self.dither()
        ql, next_l = self._channel(left, self.err_l, self.err2_l, dl)
        qr, next_r = self._channel(right, self.err_r, self.err2_r, dr)
        self.err2_l, self.err_l = self.err_l, next_l
        self.err2_r, self.err_r = self.err_r, next_r
        self.prev_rpdf_l = self.state["l1"] & mask
        self.prev_rpdf_r = self.state["r1"] & mask
        return ql, qr


# ---------------------------------------------------------------- pipeline
class Pipeline:
    """全鏈串接（不含 FIFO 時序/serial TX 時序）。

    push_frame(l, r, slip=False) 一個 input frame，回傳該 frame 對應的
    16b 輸出 list: OS2 兩筆、OS4 四筆（stream order）。
    注意 quantizer LFSR 需呼叫端以 advance() 推進 MCK cycles，
    否則 dither 停在 seed 相位（與 RTL dump 比對時由 verify.py 餵 cycle delta）。
    dc_block/slip_xfade 的 registered 延遲以序列語意呈現:
    xfade 輸出即下一階段同 frame 輸入（RTL 為一 frame 延遲，序列等價）。
    """

    def __init__(self, os4=False, inverse_sinc=False, dc_en=False,
                 dc_shift=12, xfade_en=True, xfade_log2=2, comp=None):
        self.os4 = os4
        self.dc = DcBlock(en=dc_en, shift=dc_shift)
        self.xfade = SlipXfade()
        self.xfade_en = xfade_en
        self.xfade_log2 = xfade_log2
        self.pre = Precomp(os4=os4, en=inverse_sinc)
        self.fir1 = HalfBand127()
        self.fir2 = HalfBand23() if os4 else None
        self.comp = comp or Compensation()
        self.quant = Quantizer()

    def push_frame(self, left, right, slip=False):
        l, r = self.dc.push(left, right)
        l, r = self.xfade.push(l, r, slip=slip, en=self.xfade_en,
                               log2_len=self.xfade_log2)
        l, r = self.pre.push(l, r)
        ph0, ph1 = self.fir1.push(l, r)
        if self.os4:
            stream = []
            for l2, r2 in (ph0, ph1):
                a0l, a0r, a1l, a1r = self.fir2.push(l2, r2)
                stream += [(a0l, a0r), (a1l, a1r)]
        else:
            stream = [ph0, ph1]
        out = []
        for l3, r3 in stream:
            cl, cr = self.comp.push(l3, r3)
            out.append(self.quant.push(cl, cr))
        return out
