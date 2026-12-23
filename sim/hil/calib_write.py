#!/usr/bin/env python3
"""Write PCM56 calibration registers over ecp5-JTAGG ER2 (dirtyJTAG).

ecp5-JTAGG ER1 is read-only, so host->FPGA calibration writes use the
count-framed ER2 stream decoded by rtl/jtagg_calib_loader.sv:

    ER2 0x60          start (reset chunk state)
    ER2 4 x 7-bit     word = {addr[3:0], data[23:0]}, LSB-first chunks
    ER1 probe ch4     readback {8'hC5, payload[23:0]} for the last written addr

The image is count-framed: any 7-bit chunk value is accepted as data.
Do not interleave other ER2 writes (channel selects, ILA control 0x70..0x77,
auto-rotate 0x7F) inside an image, or they will be consumed as chunks.
In HIL builds gain regs 3..6 and addr 9's ns_coeff are elaboration constants
(DSP budget); writes to them are ignored, readback still shows their values.
Use this script, then `ila_read.py --channels 5` for ILA capture readout.

Usage:
  python3 sim/hil/calib_write.py --addr 9 --data 0x1D61B2
  python3 sim/hil/calib_write.py 0x00000001 0x00000100 --verify
  python3 sim/hil/calib_write.py --read          # read current probe4 echo only

Environment: JTAGG_DIR overrides the sibling repo path (default ../../ecp5/ecp5-JTAGG).
Not yet hardware-validated (same status as the rest of ecp5-JTAGG).
"""
import argparse
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
JTAGG_DIR = Path(os.environ.get("JTAGG_DIR", "../../ecp5/ecp5-JTAGG"))
if not JTAGG_DIR.is_absolute():
    JTAGG_DIR = ROOT / JTAGG_DIR
sys.path.insert(0, str(JTAGG_DIR / "host"))
import jtag_common as jc  # noqa: E402

CALIB_PROBE_CH = 4
READBACK_MAGIC = 0xC5
ER2_START = 0x60


def chunks(addr, data):
    """Pack {addr[3:0], data[23:0]} into 4 LSB-first 7-bit ER2 payloads."""
    word = ((addr & 0xF) << 24) | (data & 0xFFFFFF)
    return [(word >> (7 * k)) & 0x7F for k in range(4)]


def expected_rdata(addr, data):
    """Mirror calib_regs.sv rd_payload for the register at `addr` (HIL build)."""
    mask = {0: 0xF, 9: 0x1FF, 10: 0x7, 11: 0x1F, 12: 0x1}.get(addr, 0xFFFF)
    v = data & mask
    if 1 <= addr <= 8:  # 16-bit signed registers are sign-extended to 24
        v = (v & 0xFFFF) | (0xFF0000 if v & 0x8000 else 0)
    if addr == 9:       # HIL: ns_coeff held at 256, only dither_scale writable
        v |= 256 << 9
    return (READBACK_MAGIC << 24) | v


def write_regs(e, regs, verify=True):
    """Send one 5-write ER2 image per (addr, data) pair; return (ok, e)."""
    for addr, data in regs:
        cks = chunks(addr, data)
        ok, e = jc.write_er2(e, ER2_START, verify=False)
        if not ok or e._last_er2_rb != ER2_START:
            return False, e
        for c in cks:
            ok, e = jc.write_er2(e, c, verify=False)
            if not ok or e._last_er2_rb != c:
                return False, e
        if verify:
            got, e = jc.read32(e, CALIB_PROBE_CH)
            exp = expected_rdata(addr, data)
            if got != exp:
                print("calib verify FAIL addr=%d data=0x%06X: got %08X expected %08X"
                      % (addr, data, got or 0, exp), file=sys.stderr)
                return False, e
            print("calib addr=%2d data=0x%06X -> probe4 %08X OK" % (addr, data, got))
    return True, e


def parse_int(s):
    return int(s, 0)


def main():
    # Accept both `--addr N --data V` and positional `ADDR=DATA` pairs.
    argv = sys.argv[1:]
    pre = argparse.ArgumentParser(add_help=False)
    pre.add_argument("--addr", type=parse_int)
    pre.add_argument("--data", type=parse_int)
    pre.add_argument("--read", action="store_true")
    pre.add_argument("--no-verify", action="store_true")
    args, rest = pre.parse_known_args(argv)
    if rest and rest[0] == "--":
        rest = rest[1:]
    if rest and rest[0].startswith("--help"):
        pre.print_help()
        return 0

    regs = []
    if args.addr is not None or args.data is not None:
        if args.addr is None or args.data is None:
            pre.error("--addr and --data must be given together")
        regs.append((args.addr, args.data))
    for item in rest:
        if "=" not in item:
            pre.error("expected ADDR=DATA, got %r" % (item,))
        a, d = item.split("=", 1)
        regs.append((parse_int(a), parse_int(d)))
    if not regs and not args.read:
        pre.error("give --addr/--data, ADDR=DATA pairs, or --read")

    e = jc.open_jtag()
    if args.read:
        v, e = jc.read32(e, CALIB_PROBE_CH)
        print("probe4 = %08X" % (v if v is not None else 0))
        return 0 if v is not None and (v >> 24) == READBACK_MAGIC else 1
    ok, e = write_regs(e, regs, verify=not args.no_verify)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
