#!/usr/bin/env python3
"""Tier 0 FIFO-control + slip-xfade model verification.

Directed boundary tests (watermark +/-1, silence 2047/2048/2049,
cooldown re-trigger, gross/clock-loss recenter, prefill, back-to-back
slips, big fill step over the watermark) plus randomized scenarios:
drift ppm in {0,+-2,+-5,+-20,+-100,+-1000} and random ppm, mid-run
drift mutation, clock loss/recovery, long digital silence, gross
over/underfill bursts. Smaller depths are mixed in so watermark/slip
behaviour is exercised densely; depth=4096 seeds cover the real config
(initial fill placed near watermarks, since 20 ppm needs ~39 min of
frames to walk center->watermark).

Invariants checked every tick: fill within [0, depth] and queue length
== fill; no output while unprimed; drop interval >= 4 frames, repeat
interval >= 2 (cooldown limit); recenter lands exactly on center
(primed kept) or empty (re-prime); output ids strictly increase except
repeats repeat the previous id; xfade output equals input exactly when
not fading and on the fade-landing frame; every scenario recovers to
primed, in-band, outputting (no stuck state).
"""
import argparse
import random
import sys
from collections import deque
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "bittrue"))
from model import FifoControlModel, SlipXfadeModel  # noqa: E402

PPM_SET = [0, 2, -2, 5, -5, 20, -20, 100, -100, 1000, -1000]


def poke_fill(f, n, primed=True):
    """Place model at an exact fill with consistent ids (directed tests)."""
    f.fill = n
    f.queue = deque(range(n))
    f.next_id = n
    f.last_out_id = -1
    f.primed = primed
    f.mute = False
    f.no_input_cnt = 0
    f.silence_cnt = 0
    f.drop_cool = f.repeat_cool = 0
    f.slip_next = False
    return f


def directed():
    frames = 0
    checks = 0

    def step(f, **kw):
        nonlocal frames
        frames += 1
        return f.step(**kw)

    # --- watermark +/-1 (drop decided on post-read fill)
    f = poke_fill(FifoControlModel(), 3072 + 1)   # read -> 3072 == hi
    assert step(f, writes=0)["slip"] == "drop"; checks += 1
    f = poke_fill(FifoControlModel(), 3072)       # read -> 3071 < hi
    assert step(f, writes=0)["slip"] is None; checks += 1
    f = poke_fill(FifoControlModel(), 1024)       # == lo: repeat
    ev = step(f, writes=0)
    assert ev["slip"] == "repeat" and ev["out_id"] == -1; checks += 1
    f = poke_fill(FifoControlModel(), 1024 + 1)   # lo+1: normal read
    ev = step(f, writes=0)
    assert ev["slip"] is None and ev["out_id"] == 0; checks += 1

    # --- cooldown: drop re-trigger attempts inside cooldown are denied,
    #     drops land exactly every 4 frames while fill stays >= hi
    f = poke_fill(FifoControlModel(), 3072 + 100)
    drop_ticks = [t for t in range(13)
                  if step(f, writes=1)["slip"] == "drop"]
    assert drop_ticks == [0, 4, 8, 12], drop_ticks; checks += 1
    # repeat cooldown: repeat, read, repeat (interval 2)
    f = poke_fill(FifoControlModel(), 1000)
    slips = [step(f, writes=0)["slip"] for _ in range(6)]
    assert slips == ["repeat", None, "repeat", None, "repeat", None], slips
    checks += 1

    # --- silence 2047 / 2048 / 2049, off-center above and below band,
    #     and in-band (no recenter ever)
    for start in (2048 + 256 + 100, 2048 - 256 - 100):
        f = poke_fill(FifoControlModel(), start)
        for _ in range(2047):
            assert step(f, writes=1, silent=True)["recenter"] is None
        ev = step(f, writes=1, silent=True)      # 2048th silent frame
        assert ev["recenter"] == "empty" and f.fill == 0 and not f.primed
        checks += 1
        # 2049th and beyond: refill under continued silence, prime at
        # center, in-band so no second recenter.
        recenters = 0
        for _ in range(4200):
            recenters += step(f, writes=1, silent=True)["recenter"] is not None
        assert recenters == 0 and f.primed and 1024 <= f.fill <= 3072
        checks += 1
    f = poke_fill(FifoControlModel(), 2048)
    for _ in range(2100):
        assert step(f, writes=1, silent=True)["recenter"] is None
    checks += 1
    # non-silent frame resets the silence count
    f = poke_fill(FifoControlModel(), 2048 + 256 + 100)
    for _ in range(2047):
        step(f, writes=1, silent=True)
    step(f, writes=1, silent=False)
    for _ in range(2047):
        assert step(f, writes=1, silent=True)["recenter"] is None
    assert step(f, writes=1, silent=True)["recenter"] == "empty"
    checks += 1

    # --- gross overfill: boundary, big step, overflow cap, new data
    #     arriving on the recenter tick is drained with the rest
    f = poke_fill(FifoControlModel(), 3840 - 2)
    ev = step(f, writes=1)                        # fill 3839 < gross
    assert ev["recenter"] is None and ev["slip"] == "drop"; checks += 1
    f = poke_fill(FifoControlModel(), 3840 - 1)
    ev = step(f, writes=1)                        # fill 3840 == gross
    assert ev["recenter"] == "center" and f.fill == 2048 and f.primed
    assert ev["muted"] and not ev["output_valid"]; checks += 1
    f = poke_fill(FifoControlModel(), 2048)
    ev = step(f, writes=10000)                    # burst past full
    assert ev["overflow"] == 10000 - 2048 and ev["recenter"] == "center"
    assert f.fill == 2048; checks += 1
    ids = [step(f, writes=1)["out_id"] for _ in range(10)]
    assert ids == sorted(ids) and len(set(ids)) == 10; checks += 1

    # --- clock loss: watchdog 16 frames, drain to empty, re-prime;
    #     no output while prefill unfilled
    f = poke_fill(FifoControlModel(), 2048)
    for _ in range(15):
        ev = step(f, writes=0, clock_present=False)
        assert ev["recenter"] is None and ev["output_valid"]
    ev = step(f, writes=0, clock_present=False)   # 16th: mute + drain
    assert ev["recenter"] == "empty" and f.fill == 0 and not f.primed
    checks += 1
    outs = 0
    for _ in range(2048):
        outs += step(f, writes=1)["output_valid"]
    assert f.primed and outs >= 1; checks += 1
    # clock loss before priming completes: partial fill kept, no drain
    f = FifoControlModel()
    for _ in range(10):
        step(f, writes=100)
    for _ in range(100):
        ev = step(f, writes=0, clock_present=False)
        assert ev["recenter"] is None and not ev["output_valid"]
    assert f.fill == 1000 and not f.primed; checks += 1

    # --- prefill: no drain/output until center reached
    f = FifoControlModel()
    for _ in range(20):
        ev = step(f, writes=100)
        assert not ev["output_valid"] and not f.primed
    ev = step(f, writes=100)                      # 2100 >= 2048
    assert f.primed and ev["output_valid"]; checks += 1

    # --- big fill step over hi watermark (below gross): drops walk
    #     fill back below hi, no bulk recenter, interval >= 4
    f = poke_fill(FifoControlModel(), 2048)
    ev = step(f, writes=1500)                     # fill 3548, in (hi, gross)
    assert ev["recenter"] is None
    last_drop, ticks = -10, 0
    while f.fill >= 3072 and ticks < 10000:
        ev = step(f, writes=1)
        ticks += 1
        assert ev["recenter"] is None
        if ev["slip"] == "drop":
            assert ticks - last_drop >= 4
            last_drop = ticks
    assert f.fill < 3072; checks += 1

    # --- gross underfill: input at 1/3 rate, repeats + eventual
    #     invalid frames, then recovery; never negative, never stuck
    f = poke_fill(FifoControlModel(), 100)
    for t in range(3000):
        ev = step(f, writes=1 if t % 3 == 0 else 0)
        assert 0 <= f.fill <= 4096 and ev["recenter"] is None
    assert f.repeats > 100; checks += 1
    for _ in range(4000):
        step(f, writes=2)
        if f.fill > 1024:
            break
    assert f.fill > 1024 and f.primed; checks += 1

    # --- xfade back-to-back slips / slip during fade / en+log2 switch:
    #     fade always lands exactly on input
    m = SlipXfadeModel()
    for i in range(50):
        m.push(8000000 if i % 2 else -8000000, 12345 * i - 300000,
               slip=True, en=True, log2_len=2)
    landed = False
    for i in range(10):
        out = m.push(1000 * i, -1000 * i, slip=False, en=True, log2_len=2)
        if not m.last_do_fade or m.last_k >= m.last_fade_len:
            assert out == (1000 * i, -1000 * i)
            landed = True
    assert landed and not m.fading; checks += 1
    m = SlipXfadeModel()
    m.push(0, 0, slip=False, en=True, log2_len=4)
    m.push(100000, 0, slip=True, en=True, log2_len=4)
    out = m.push(200000, 0, slip=False, en=False, log2_len=0)  # bypass
    assert out == (200000, 0); checks += 1

    print(f"directed: checks={checks} frames={frames} PASS")
    return frames


def frame_value(out_id):
    v = ((out_id * 2654435761) >> 8) & 0xFFFFFF
    return v - (1 << 24) if v >= (1 << 23) else v


def run_seed(seed):
    rng = random.Random(seed)
    depth = rng.choice([256, 512, 1024, 4096, 4096])
    f = FifoControlModel(depth=depth)
    center, hi, lo, gross = f.center, f.hi_wm, f.lo_wm, f.gross_hi
    if rng.random() < 0.85:  # start primed near an interesting fill
        start = rng.choice([
            center, hi - rng.randint(0, 40), hi + rng.randint(0, 200),
            lo + rng.randint(0, 40), lo - rng.randint(0, min(200, lo - 1)),
            gross - rng.randint(1, 60), rng.randint(lo, hi),
            rng.randint(1, depth - 1)])
        poke_fill(f, max(1, min(depth - 1, start)))
    ppm = rng.choice(PPM_SET + [rng.uniform(-1200, 1200),
                                 rng.uniform(-50, 50)])
    log2 = rng.choice([1, 2, 2, 2, 3, 4])
    xfade = SlipXfadeModel()
    duration = rng.randint(1500, 2600)
    # Event schedule: (tick, kind, length)
    events = []
    if rng.random() < 0.45:
        events.append((rng.randint(100, duration - 200), "clock_loss",
                       rng.randint(5, 90)))
    if rng.random() < 0.30:
        events.append((rng.randint(50, duration - 200), "silence",
                       rng.randint(2100, 2600)))
    if rng.random() < 0.40:
        events.append((rng.randint(50, duration - 100), "burst",
                       rng.randint(depth // 4, depth)))
    if rng.random() < 0.50:
        events.append((rng.randint(100, duration - 100), "mutate", 0))
    if rng.random() < 0.30:
        events.append((rng.randint(50, duration - 100), "stall",
                       rng.randint(1, 12)))
    events.sort()
    total_ticks = duration + sum(n for _, k, n in events if k == "silence")

    acc = 0.0
    prev_out_id = f.last_out_id  # -1 when poked primed, else None
    last_drop = last_repeat = -10**9
    stats = dict(frames=0, drops=0, repeats=0, rec_center=0, rec_empty=0,
                 overflow=0, underflow=0, xfade_slips=0, landings=0)
    clock_loss_until = silence_until = stall_until = -1
    burst_at = {}
    for tick, kind, n in events:
        if kind == "burst":
            burst_at[tick] = burst_at.get(tick, 0) + n
    ev_idx = 0

    def tick_step(t, writes, silent, clock_present):
        nonlocal prev_out_id, last_drop, last_repeat
        ev = f.step(writes=writes, silent=silent,
                    clock_present=clock_present)
        stats["frames"] += 1
        assert 0 <= f.fill <= depth, (seed, t, f.fill)
        assert len(f.queue) == f.fill, (seed, t)
        if not f.primed:
            assert not ev["output_valid"], (seed, t, ev)
        if ev["recenter"] == "center":
            assert f.fill == center and f.primed, (seed, t, ev)
            stats["rec_center"] += 1
        if ev["recenter"] == "empty":
            assert f.fill == 0 and not f.primed, (seed, t, ev)
            stats["rec_empty"] += 1
        if ev["slip"] == "drop":
            assert t - last_drop >= 4, (seed, t, last_drop)
            last_drop = t
            stats["drops"] += 1
        if ev["slip"] == "repeat":
            assert t - last_repeat >= 2, (seed, t, last_repeat)
            last_repeat = t
            stats["repeats"] += 1
        stats["overflow"] += ev["overflow"]
        if ev["output_valid"]:
            if ev["slip"] == "repeat":
                assert ev["out_id"] == prev_out_id, (seed, t, ev)
            elif prev_out_id is not None:
                assert ev["out_id"] > prev_out_id, (seed, t, ev, prev_out_id)
            prev_out_id = ev["out_id"]
            val = frame_value(ev["out_id"])
            out = xfade.push(val, -val, slip=ev["out_slip"],
                             en=True, log2_len=log2)
            stats["xfade_slips"] += ev["out_slip"]
            if not xfade.last_do_fade or \
                    xfade.last_k >= xfade.last_fade_len:
                assert out == (val, -val), (seed, t, out, val)
                stats["landings"] += xfade.last_do_fade
        return ev

    for t in range(total_ticks):
        while ev_idx < len(events) and events[ev_idx][0] == t:
            _, kind, n = events[ev_idx]
            ev_idx += 1
            if kind == "clock_loss":
                clock_loss_until = t + n
            elif kind == "silence":
                silence_until = t + n
            elif kind == "stall":
                stall_until = t + n
            elif kind == "mutate":
                ppm = rng.choice(PPM_SET + [rng.uniform(-2000, 2000)])
        if t < clock_loss_until:
            tick_step(t, 0, False, False)
            continue
        acc += 1.0 + ppm / 1e6
        writes = int(acc)
        acc -= writes
        if t < stall_until:
            writes = 0
        writes += burst_at.get(t, 0)
        tick_step(t, writes, silent=t < silence_until, clock_present=True)

    # Recovery: nominal input must restore primed + in-band + output.
    recovered = False
    for t in range(total_ticks, total_ticks + depth + 6000):
        ev = tick_step(t, 1, silent=False, clock_present=True)
        if f.primed and ev["output_valid"] and lo <= f.fill <= hi:
            recovered = True
            break
    assert recovered, (seed, depth, f.fill, f.primed)
    stats["underflow"] = f.underflow
    return stats


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", type=int, default=520)
    ap.add_argument("--seed-base", type=int, default=20261222)
    args = ap.parse_args()
    total = dict(frames=directed(), drops=0, repeats=0, rec_center=0,
                 rec_empty=0, overflow=0, underflow=0, xfade_slips=0,
                 landings=0)
    for i in range(args.seeds):
        s = run_seed(args.seed_base + i)
        for k in total:
            total[k] += s[k]
    print(f"random: seeds={args.seeds} seed_base={args.seed_base} "
          f"frames={total['frames']} drops={total['drops']} "
          f"repeats={total['repeats']} recenter_center={total['rec_center']} "
          f"recenter_empty={total['rec_empty']} overflow={total['overflow']} "
          f"underflow={total['underflow']} xfade_slips={total['xfade_slips']} "
          f"fade_landings_checked={total['landings']}")
    if args.seeds >= 500:
        assert total["frames"] >= 1_000_000, total["frames"]
    print("model_random PASS")


if __name__ == "__main__":
    main()
