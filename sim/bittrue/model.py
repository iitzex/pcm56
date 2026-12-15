#!/usr/bin/env python3
"""Bit-true software model of the PCM56 pipeline stages.

Each class mirrors one RTL stage with exact integer arithmetic, so its output
can be compared sample-by-sample against values probed from RTL simulation
(sim/bittrue/stage_dump_tb.sv). Stage isolation: feed a model the *actual*
RTL dump of its input stage; a mismatch then localizes the fault to that
stage instead of everything downstream of it.

Stages:
  FirModel  rtl/oversampler_fir.sv  24-bit in -> phase0/phase1 24-bit out
  DspModel  rtl/audio_dsp.sv        24-bit in -> 16-bit out, TPDF dither
                                    (4 Galois LFSRs) + 1st-order error feedback
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from gen_fir_vectors import parse_coeffs, sat_trunc  # noqa: E402

MAX24 = (1 << 23) - 1
MIN24 = -(1 << 23)


class FirModel:
    """Polyphase FIR: push one input frame, get (phase0, phase1) L/R pairs.

    Coefficients are parsed from the RTL (source of truth for values); the
    arithmetic (MAC sum, arithmetic shift, saturation) is modeled here.
    """

    def __init__(self, inverse_sinc=False):
        self.p0, self.p1 = parse_coeffs(inverse_sinc)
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


# Galois LFSR parameters from rtl/audio_dsp.sv: (width, poly, reset seed)
LFSRS = {
    "l1": (32, 0x80200003, 0xACE1ACE1),
    "l2": (31, 0x08000001, 0x5A5A5A5A),
    "r1": (29, 0x04000001, 0x12345678),
    "r2": (25, 0x00200001, 0x01ABCDEF),
}
TRUNC_BITS = 8  # 24 -> 16


def lfsr_step(state, width, poly):
    msb = (state >> (width - 1)) & 1
    nxt = ((state << 1) & ((1 << width) - 1))
    return nxt ^ (poly if msb else 0)


class DspModel:
    """TPDF dither + error-feedback noise shaping, 24 -> 16 bit.

    The LFSRs free-run at MCK in hardware, so the dither value at each
    dsp_update depends on how many MCK cycles elapsed. Call advance(cycles)
    with the cycle delta between updates (from the RTL dump), or seed the
    LFSR state from a probed dump row with set_lfsr_state().
    """

    def __init__(self):
        self.state = {k: seed for k, (_, _, seed) in LFSRS.items()}
        self.err_l = 0
        self.err_r = 0

    def set_lfsr_state(self, l1, l2, r1, r2):
        self.state = {"l1": l1, "l2": l2, "r1": r1, "r2": r2}

    def lfsr_state(self):
        s = self.state
        return s["l1"], s["l2"], s["r1"], s["r2"]

    def advance(self, cycles):
        for _ in range(cycles):
            for k, (width, poly, _) in LFSRS.items():
                self.state[k] = lfsr_step(self.state[k], width, poly)

    def dither(self):
        mask = (1 << TRUNC_BITS) - 1
        dl = (self.state["l1"] & mask) - (self.state["l2"] & mask)
        dr = (self.state["r1"] & mask) - (self.state["r2"] & mask)
        return dl, dr

    def _channel(self, x, err, dither):
        w = x - err
        y = w + dither
        sat = max(MIN24, min(MAX24, y))
        q = sat >> TRUNC_BITS                 # arithmetic shift, as RTL slice
        next_err = (q << TRUNC_BITS) - w
        return q, next_err

    def push(self, left, right):
        dl, dr = self.dither()
        ql, self.err_l = self._channel(left, self.err_l, dl)
        qr, self.err_r = self._channel(right, self.err_r, dr)
        return ql, qr
