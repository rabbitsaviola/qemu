#!/usr/bin/env python3
"""Scenario 3: RGB565 downscaling of a **memory layer** (not co-engine; the VL path).

The firmware is single_mode's `scale_memory_demo(multiple)`, and the source is
the in-memory `mask_2_data` (270x270 RGB565), scaled onto buffer0 by
`scale_x = scale_y = 1024 * multiple`. `main()` runs only 2× and 3×.

The serial line `scale_mem start--- N` is printed after `drv_epic_blend()`
returns; buffer0 is already drawn, and freezing at that moment reads back this
job's output.

    cap_scalemem.py <workdir> [tag]

Artifacts (all in workdir):
    mem_m{2,3}_buffer0.bin  the 390x450 RGB565 frame at the frozen moment
    mem_m{2,3}_regs.txt     PC/r0-r15 + EPIC registers at the same moment
    mask_2_data.bin         source image, read from guest memory
"""
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import common as c  # noqa: E402

MARKER = r"scale_mem start--- (\d+)"
WANTED = (2, 3)
TIMEOUT = 480
FREEZE_DELAY = 0.12


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: cap_scalemem.py <workdir> [tag]")
    workdir = sys.argv[1]
    tag = sys.argv[2] if len(sys.argv) > 2 else "scalemem"
    os.makedirs(workdir, exist_ok=True)

    syms = c.resolve_symbols(c.FW, ["buffer0", "mask_2_data"])
    _, mask_size, _ = c.symbol_bytes(c.FW, "mask_2_data")
    side = c.math.isqrt(mask_size // 2)
    if side * side * 2 != mask_size:
        sys.exit("mask_2_data is not square RGB565: %d bytes" % mask_size)

    print("firmware   %s" % c.FW)
    print("buffer0      = 0x%08x" % syms["buffer0"])
    print("mask_2_data  = 0x%08x (%dx%d)" % (syms["mask_2_data"], side, side))

    got = set()
    src_saved = False
    with c.QemuSession(tag, workdir) as ser:
        seen = 0
        deadline = time.time() + TIMEOUT
        while len(got) < len(WANTED) and time.time() < deadline:
            found = ser.wait_markers(MARKER, seen, timeout=deadline - time.time())
            if not found:
                break
            seen = len(found)
            multiple = int(found[-1])
            if multiple not in WANTED or multiple in got:
                continue
            # the line comes after blend returns and before wait_done; wait a
            # little longer to be safe before freezing.
            time.sleep(FREEZE_DELAY)
            regs = ser.freeze()
            ratio_h = ser.reg32(c.EPIC + 0x03c)
            ratio_v = ser.reg32(c.EPIC + 0x040)
            print("marker %d pc=0x%x SCALE_RATIO_H=0x%x V=0x%x"
                  % (multiple, regs[15], ratio_h, ratio_v))
            data = ser.read_frame(syms["buffer0"])
            with open(os.path.join(workdir, "mem_m%d_buffer0.bin" % multiple),
                      "wb") as f:
                f.write(data)
            c.dump_state(ser.rsp,
                         os.path.join(workdir, "mem_m%d_regs.txt" % multiple),
                         regs)
            if not src_saved:
                src = ser.read(syms["mask_2_data"], mask_size)
                with open(os.path.join(workdir, "mask_2_data.bin"), "wb") as f:
                    f.write(src)
                print("mask_2_data first=%s non-zero=%d"
                      % (src[:8].hex(), sum(1 for b in src if b)))
                src_saved = True
            nz = sum(1 for i in range(0, len(data), 2)
                     if data[i] or data[i + 1])
            print("  captured m%d: non-black pixels=%d" % (multiple, nz))
            got.add(multiple)
            if len(got) < len(WANTED):
                ser.cont()
        if len(got) < len(WANTED):
            print("captured only m%s (timeout %ds)" % (sorted(got), TIMEOUT))
            return 1
        print("done got=%s" % sorted(got))
    return 0


if __name__ == "__main__":
    sys.exit(main())
