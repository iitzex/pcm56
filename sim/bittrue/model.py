#!/usr/bin/env python3
"""Bit-true software model of the PCM56 pipeline stages.

Each class mirrors one RTL stage with exact integer arithmetic, so its output
can be compared sample-by-sample against values probed from RTL simulation
(sim/bittrue/stage_dump_tb.sv). Stage isolation: feed a model the *actual*
RTL dump of its input stage; a mismatch then localizes the fault to that
stage instead of everything downstream of it.

Stages:
  FirModel  rtl/oversampler_fir.sv  24-bit in -> phase0/phase1 24-bit out
  Fir2Model rtl/oversampler2_fir.sv 2Fs in -> phase0/phase1 24-bit out
                                    (OS4 stage 2, 23-tap half-band)
  Os4CascadeModel                stage-1 + stage-2 cascade, 4Fs stream
  DspModel  rtl/audio_dsp.sv        24-bit in -> 16-bit out, TPDF dither
                                    (4 Galois LFSRs) + 1st-order error feedback
  SlipXfadeModel rtl/slip_xfade.sv  slip crossfade, registered output
  FifoControlModel rtl/i2s_top.sv   Tier 0 FIFO control, frame-level spec
                                    model for invariant checks (not cycle-true)
"""
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from gen_fir_vectors import parse_coeffs, parse_precomp, sat_trunc  # noqa: E402

MAX24 = (1 << 23) - 1
MIN24 = -(1 << 23)


def stage2_coeffs():
    """Parse the 12 phase-0 Q1.23 coefficients of rtl/oversampler2_fir.sv.

    The RTL table is the source of truth, same policy as FirModel/parse_coeffs
    for stage 1.
    """
    rtl = Path(__file__).resolve().parents[2] / "rtl" / "oversampler2_fir.sv"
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


class FirModel:
    """Polyphase FIR: push one input frame, get (phase0, phase1) L/R pairs.

    Coefficients are parsed from the RTL (source of truth for values); the
    arithmetic (MAC sum, arithmetic shift, saturation) is modeled here.
    inverse_sinc=True inserts the 15-tap input-rate pre-compensator
    ahead of the half-band stage (os4 selects its coefficient set):
    z[m] = sat_trunc(sum_k c[k]*x[m-k]) with zero pre-history, then z
    feeds the half-band history. The RTL computes z[m] via a partial
    sum precomputed in the quiet window plus the c[0]*x[m] term at the
    frame trigger; integer addition is order-independent and rounding
    happens once in sat_trunc, so the direct form here is bit-identical.
    """

    def __init__(self, inverse_sinc=False, os4=False, headroom=True):
        self.p0, self.p1 = parse_coeffs()
        self.pre = parse_precomp(os4) if inverse_sinc else None
        self.headroom = headroom
        depth = max(len(self.p0), len(self.p1))
        self.hist_l = [0] * depth
        self.hist_r = [0] * depth
        self.raw_l = [0] * 15
        self.raw_r = [0] * 15

    def push(self, left, right):
        if self.pre is not None:
            self.raw_l = [left] + self.raw_l[:-1]
            self.raw_r = [right] + self.raw_r[:-1]
            left = sat_trunc(sum(c * x for c, x in zip(self.pre, self.raw_l)))
            right = sat_trunc(sum(c * x for c, x in zip(self.pre, self.raw_r)))
            if self.headroom:  # RTL scale_headroom: floor(z*30057/32768)
                left = (left * 30057) >> 15
                right = (right * 30057) >> 15
        self.hist_l = [left] + self.hist_l[:-1]
        self.hist_r = [right] + self.hist_r[:-1]
        return (
            (sat_trunc(sum(c * x for c, x in zip(self.p0, self.hist_l))),
             sat_trunc(sum(c * x for c, x in zip(self.p0, self.hist_r)))),
            (sat_trunc(sum(c * x for c, x in zip(self.p1, self.hist_l))),
             sat_trunc(sum(c * x for c, x in zip(self.p1, self.hist_r)))),
        )


class Fir2Model:
    """23-tap half-band stage-2 FIR (2x), one 2Fs input sample per push.

    Mirrors rtl/oversampler2_fir.sv: 12-deep shift history, phase 0 =
    12-tap MAC sum >> 23 with saturation, phase 1 = pure delay = input
    delayed 5 samples (hist[4] pre-shift). Coefficients are parsed from
    the RTL (source of truth). push() returns (phase0_l, phase0_r,
    phase1_l, phase1_r) for that one input sample, in stream order --
    note the raw RTL output register presents phase1 first; the
    re-mux into stream order happens in i2s_top (see stage_dump_tb.sv /
    compare.py os4 mode for the raw-order check).
    """

    def __init__(self):
        self.c2 = stage2_coeffs()
        self.hist_l = [0] * len(self.c2)
        self.hist_r = [0] * len(self.c2)

    def push(self, left, right):
        self.hist_l = [left] + self.hist_l[:-1]
        self.hist_r = [right] + self.hist_r[:-1]
        return (
            sat_trunc(sum(c * x for c, x in zip(self.c2, self.hist_l))),
            sat_trunc(sum(c * x for c, x in zip(self.c2, self.hist_r))),
            # Half-band phase 1 = center tap = input delayed 5 samples.
            self.hist_l[5], self.hist_r[5],
        )


class Os4CascadeModel:
    """Stage-1 A127 half-band (2x) + stage-2 23-tap half-band (2x) = 4x.

    push(left, right) consumes one input frame and returns the four 4Fs
    24-bit output pairs in stream order: per stage-2 input m, phase0(m)
    then phase1(m) = x[m-5]. Both coefficient sets are parsed from the
    RTL (source of truth); arithmetic is exact integer like the RTL
    (MAC sum >> 23, saturation, zero pre-history).
    """

    def __init__(self, inverse_sinc=False, headroom=True):
        # Stage-1 pre-compensator uses the OS4 latch-rate coefficient set.
        self.fir1 = FirModel(inverse_sinc=inverse_sinc, os4=True,
                             headroom=headroom)
        self.fir2 = Fir2Model()

    def push(self, left, right):
        (ph0_l, ph0_r), (ph1_l, ph1_r) = self.fir1.push(left, right)
        out = []
        for l2, r2 in ((ph0_l, ph0_r), (ph1_l, ph1_r)):
            a0_l, a0_r, a1_l, a1_r = self.fir2.push(l2, r2)
            out.append((a0_l, a0_r))   # y4[2m]   = phase0(m)
            out.append((a1_l, a1_r))   # y4[2m+1] = phase1(m)
        return out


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
    """Soft 2nd-order NS (307/-77 Q8) + HPDF dither, 24 -> 16 bit.
    Mirrors rtl/audio_dsp.sv ns2_en=1 default (NS2_HPDF=1).

    The LFSRs free-run at MCK in hardware, so the dither value at each
    dsp_update depends on how many MCK cycles elapsed. Call advance(cycles)
    with the cycle delta between updates (from the RTL dump), or seed the
    LFSR state from a probed dump row with set_lfsr_state().
    """

    def __init__(self):
        self.state = {k: seed for k, (_, _, seed) in LFSRS.items()}
        self.err_l = 0
        self.err_r = 0
        self.err2_l = 0
        self.err2_r = 0
        self.prev_rpdf_l = 0
        self.prev_rpdf_r = 0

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
        # HPDF: ((rpdf - prev_rpdf) * 181) >> 8, 24-bit units
        mask = (1 << TRUNC_BITS) - 1
        dl = (((self.state["l1"] & mask) - self.prev_rpdf_l) * 181) >> 8
        dr = (((self.state["r1"] & mask) - self.prev_rpdf_r) * 181) >> 8
        return dl, dr

    def _channel(self, x, err, err2, dither):
        w = x - ((307 * err - 77 * err2) >> 8)
        y = w + dither
        sat = max(MIN24, min(MAX24, y))
        q = sat >> TRUNC_BITS                 # arithmetic shift, as RTL slice
        next_err = (q << TRUNC_BITS) - w
        return q, next_err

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


def _wrap24(x):
    """Interpret x as a 24-bit two's-complement value (RTL bit semantics)."""
    return ((x - MIN24) & 0xFFFFFF) + MIN24


def _sat24(v):
    return MAX24 if v > MAX24 else (MIN24 if v < MIN24 else v)


class SlipXfadeModel:
    """Exact integer mirror of rtl/slip_xfade.sv.

    push(left, right, slip, en, log2_len) applies one update_i pulse and
    returns the registered output (left_o, right_o) after that update,
    i.e. the value the RTL output registers hold until the next update.
    Inputs are taken modulo 2**24 (signed 24-bit), as RTL bits are.

    Mirrored quirks, deliberately not "fixed":
      * log2_len is clamped to 4 (16 frames); 0 or en=0 bypasses (output
        is the input, still registered / one frame late).
      * last/slope track the output on every update, bypassed or not.
      * A slip while active (re)starts the fade at k=1 from the pre-slip
        last/slope, frozen as anchor/fslope; later steps extrapolate
        anchor + fslope*k and blend toward the input by k/2**log2 with
        an arithmetic (floor) shift, then saturate to 24 bits. At
        k == 2**log2 the output equals the input exactly (pre-sat the
        blend is exact; sat of an in-range input is identity).
      * The fading/fade_k state machine advances even while bypassed
        (en=0 or log2=0): fade_k increments toward the *current*
        fade_len, and a bypassed slip rewinds fade_k to 1 (k_next=1)
        without restarting anchor/fslope. Re-enabling mid-"fade"
        therefore resumes from the frozen anchor. Changing log2
        mid-fade changes both the blend shift and the end condition
        on the next update.
    """

    def __init__(self):
        self.reset()

    def reset(self):
        self.last_l = self.last_r = 0
        self.slope_l = self.slope_r = 0
        self.anchor_l = self.anchor_r = 0
        self.fslope_l = self.fslope_r = 0
        self.fade_k = 0
        self.fading = False
        self.out_l = self.out_r = 0
        # Observability for invariant checks (not RTL ports):
        self.last_do_fade = False
        self.last_k = 0
        self.last_fade_len = 1

    @staticmethod
    def _blend(base, bslope, x, k, log2_clamped):
        old = base + bslope * k
        return _sat24(old + (((x - old) * k) >> log2_clamped))

    def push(self, left, right, slip=False, en=True, log2_len=2):
        left = _wrap24(int(left))
        right = _wrap24(int(right))
        log2_clamped = min(int(log2_len) & 0x7, 4)
        active = bool(en) and log2_clamped != 0
        fade_len = 1 << log2_clamped
        k_next = 1 if slip else self.fade_k + 1
        if slip:
            base_l, base_r = self.last_l, self.last_r
            bslope_l, bslope_r = self.slope_l, self.slope_r
        else:
            base_l, base_r = self.anchor_l, self.anchor_r
            bslope_l, bslope_r = self.fslope_l, self.fslope_r
        do_fade = active and (self.fading or slip)
        if do_fade:
            out_l = self._blend(base_l, bslope_l, left, k_next, log2_clamped)
            out_r = self._blend(base_r, bslope_r, right, k_next, log2_clamped)
        else:
            out_l, out_r = left, right
        # Registered output + trajectory tracking (every update).
        pre_last_l, pre_last_r = self.last_l, self.last_r
        pre_slope_l, pre_slope_r = self.slope_l, self.slope_r
        self.out_l, self.out_r = out_l, out_r
        self.slope_l = out_l - pre_last_l
        self.slope_r = out_r - pre_last_r
        self.last_l, self.last_r = out_l, out_r
        self.last_do_fade = do_fade
        self.last_k = k_next
        self.last_fade_len = fade_len
        if active and slip:
            # Freeze the pre-slip trajectory for the remaining steps.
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


class FifoControlModel:
    """Frame-level spec model of the Tier 0 FIFO control in rtl/i2s_top.sv.

    One step() is one output (clean) frame tick. This is a *spec* model
    for invariant checking, not a cycle mirror: the RTL drains a bulk
    recenter at one word per MCK cycle (256x frame rate) under mute;
    here the drain collapses into the tick that triggers it (that tick
    is muted, fill lands exactly on center / empty). Everything else
    follows the RTL thresholds and priority:

      depth 4096, prefill = center (2048), drop watermark 3/4 (3072),
      repeat watermark 1/4 (1024), gross overfill >= 15/16 (3840)
      bulk-drains to center (primed kept); clock loss (mute watchdog,
      4096 MCK = 16 frames at 256Fs) or >=2048 consecutive all-zero
      input frames with fill outside center +/- center/8 bulk-drains
      to empty and re-primes. Priority per tick mirrors the RTL
      always_ff: recenter-in-progress > priming > mute/silence
      recenter-all > gross recenter. Single slips: drop (extra read)
      at fill >= hi, repeat (no read) at fill <= lo, each gated by a
      cooldown re-arm. RTL timing makes the minimum drop-to-drop
      interval 4 output frames (drop_cool=4 loaded mid-frame, first
      decrement at that frame's frame_done) and repeat-to-repeat 2
      frames (repeat_cool=1 loaded at frame_done); the counters below
      reproduce those intervals at frame granularity.

    Frame identities are tracked (queue of ids) so repeat/drop/order
    invariants can be checked; writes past full are dropped (RTL blocks
    wr_en when full) and counted as overflow.
    """

    def __init__(self, depth=4096, prefill=None, drop_cool_frames=4,
                 repeat_cool_frames=1, silence_thresh=2048,
                 mute_timeout_frames=16, track_ids=True):
        assert depth >= 16 and (depth & (depth - 1)) == 0
        self.depth = depth
        self.center = depth // 2
        self.prefill = self.center if prefill is None else prefill
        self.hi_wm = depth * 3 // 4
        self.lo_wm = depth // 4
        self.gross_hi = depth * 15 // 16
        self.silence_band = self.center // 8
        self.drop_cool_frames = drop_cool_frames
        self.repeat_cool_frames = repeat_cool_frames
        self.silence_thresh = silence_thresh
        self.mute_timeout_frames = mute_timeout_frames
        self.track_ids = track_ids
        self.reset()

    def reset(self):
        from collections import deque
        self.fill = 0
        self.primed = self.prefill == 0
        self.drop_cool = 0
        self.repeat_cool = 0
        self.silence_cnt = 0
        self.no_input_cnt = 0
        self.mute = True           # watchdog starts muted, as RTL
        self.tick = 0
        self.next_id = 0
        self.queue = deque() if self.track_ids else None
        self.last_out_id = None
        self.slip_next = False     # drop happened: next output is slipped
        self.drops = self.repeats = 0
        self.recenters_center = self.recenters_empty = 0
        self.overflow = self.underflow = 0
        self.last_drop_tick = None
        self.last_repeat_tick = None

    def _drain_to(self, target):
        n = self.fill - target
        if n > 0:
            self.fill = target
            if self.track_ids:
                for _ in range(n):
                    self.queue.popleft()
        return max(n, 0)

    def step(self, writes=1, silent=False, clock_present=True):
        """Advance one output frame tick.

        writes: input frames arriving during this tick (ignored, forced
        0, when clock_present is False). silent: those frames are all
        digital zero. Returns an event dict; `slip` is 'drop'/'repeat'
        for a slip decided this tick, `out_slip` marks whether the
        frame output this tick is the slipped one (repeat: same tick;
        drop: the following output frame, via slip_next).
        """
        ev = {"tick": self.tick, "output_valid": False, "out_id": None,
              "out_slip": False, "slip": None, "recenter": None,
              "muted": False, "overflow": 0}
        if not clock_present:
            writes = 0
        # --- input side: silence count, watchdog, writes (cap at full)
        if writes > 0:
            self.no_input_cnt = 0
            self.mute = False
            if silent:
                self.silence_cnt = min(self.silence_thresh,
                                        self.silence_cnt + writes)
            else:
                self.silence_cnt = 0
            room = self.depth - self.fill
            accepted = min(writes, room)
            ev["overflow"] = writes - accepted
            self.overflow += ev["overflow"]
            self.fill += accepted
            if self.track_ids:
                for _ in range(accepted):
                    self.queue.append(self.next_id)
                    self.next_id += 1
            else:
                self.next_id += accepted
        else:
            self.no_input_cnt += 1
            if self.no_input_cnt >= self.mute_timeout_frames:
                self.mute = True
        # --- control state transitions (RTL priority)
        silence_req = (self.silence_cnt >= self.silence_thresh and
                       (self.fill > self.center + self.silence_band or
                        self.fill < self.center - self.silence_band))
        recentered = False
        if not self.primed and self.fill >= self.prefill:
            self.primed = True
        elif self.primed and (self.mute or silence_req):
            ev["recenter"] = "empty"
            ev["drained"] = self._drain_to(0)
            self.primed = False
            self.recenters_empty += 1
            recentered = True
        elif self.primed and self.fill >= self.gross_hi:
            ev["recenter"] = "center"
            ev["drained"] = self._drain_to(self.center)
            self.recenters_center += 1
            recentered = True
        # --- output side
        drop_now = repeat_now = False
        if recentered:
            ev["muted"] = True
            self.slip_next = False
        elif self.primed:
            if self.fill <= self.lo_wm and self.repeat_cool == 0 \
                    and self.last_out_id is not None:
                repeat_now = True
                ev["slip"] = "repeat"
                ev["output_valid"] = True
                ev["out_id"] = self.last_out_id
                ev["out_slip"] = True
                self.repeats += 1
                self.last_repeat_tick = self.tick
                self.repeat_cool = self.repeat_cool_frames
                self.slip_next = False
            elif self.fill > 0:
                ev["output_valid"] = True
                ev["out_slip"] = self.slip_next
                self.slip_next = False
                self.fill -= 1
                if self.track_ids:
                    ev["out_id"] = self.queue.popleft()
                else:
                    ev["out_id"] = self.next_id - self.fill - 1
                self.last_out_id = ev["out_id"]
            else:
                # Primed but empty with repeat unavailable (no frame
                # ever output): RTL would output invalid; count it.
                self.underflow += 1
                ev["muted"] = True
            # Drop: extra mid-frame read after the normal read.
            if ev["output_valid"] and not repeat_now \
                    and self.drop_cool == 0 and self.fill >= self.hi_wm:
                drop_now = True
                ev["slip"] = "drop"
                self.fill -= 1
                if self.track_ids:
                    ev["dropped_id"] = self.queue.popleft()
                self.drops += 1
                self.last_drop_tick = self.tick
                self.drop_cool = self.drop_cool_frames
                self.slip_next = True
        else:
            ev["muted"] = True  # prefill: no drain, no output
        # --- cooldown decrements. Drop cool decrements at the same
        # frame's frame_done (min interval == drop_cool_frames);
        # repeat cool is loaded at frame_done, so it first decrements
        # next tick (min interval == repeat_cool_frames + 1).
        if self.drop_cool > 0:
            self.drop_cool -= 1
        if self.repeat_cool > 0 and not repeat_now:
            self.repeat_cool -= 1
        ev["fill"] = self.fill
        ev["primed"] = self.primed
        ev["drop_cool"] = self.drop_cool
        ev["repeat_cool"] = self.repeat_cool
        self.tick += 1
        return ev
