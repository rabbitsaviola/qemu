#!/usr/bin/env python3
"""Scenario 2: EPIC co-engine's **scaling** (EZIP asset + SCALE_RATIO).

The firmware is single_mode's `scale_down_demo(multiple, 205, 208)`, and
`main()` runs 1/2/3× in turn. Each `drv_epic_blend()` return prints one
`show lcd ...` line, which is the signal that buffer0 has been drawn; the nth
line corresponds to `multiple = (n - 1) % 3 + 1`, because `main()`'s `while(1)`
wraps around.

Sample points are always derived from the registers at the frozen moment
(VL_TL_POS / VL_BR_POS / SCALE_RATIO_H/V / SCALE_INIT_CFG1/2), not from HAL
intermediates.

The EZIP asset is also decoded **on the spot**: the source image is the
firmware's own `ezip_img_data`, decoded with the same host `ezip_linux` using the
model's own command (see common.build_ezip_asset). The reference is therefore
this firmware, not some old directory left in /tmp.

    cap_scale.py <workdir> [tag]

Artifacts (all in workdir):
    scale_m{1,2,3}_buffer0.bin  the 390x450 RGB565 frame at the frozen moment
    scale_m{1,2,3}_regs.txt     PC/r0-r15 + EPIC registers at the same moment
    ezip_image.bin              the asset decoded on the spot (4-byte container header + RGB565A)
"""
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import common as c  # noqa: E402

MARKER = "show lcd ..."
TIMEOUT = 480
FREEZE_DELAY = 0.25


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: cap_scale.py <workdir> [tag]")
    workdir = sys.argv[1]
    tag = sys.argv[2] if len(sys.argv) > 2 else "scale"
    os.makedirs(workdir, exist_ok=True)

    buffer0 = c.resolve_symbols(c.FW, ["buffer0"])["buffer0"]
    print("firmware   %s" % c.FW)
    print("buffer0 = 0x%08x" % buffer0)

    # Decode the asset first: QEMU itself depends on the same tool for the
    # co-engine path, and without it this scenario cannot be verified at all.
    asset = os.path.join(workdir, c.EZIP_ASSET_NAME)
    try:
        w, h, fmt = c.build_ezip_asset(c.FW, asset)
    except Exception as e:
        print("failed to decode the EZIP asset: %s" % e)
        return 1
    print("EZIP asset %dx%d fmt=%d -> %s" % (w, h, fmt, asset))

    got = set()
    with c.QemuSession(tag, workdir) as ser:
        seen = 0
        deadline = time.time() + TIMEOUT
        while len(got) < 3 and time.time() < deadline:
            found = ser.wait_markers(re.escape(MARKER), seen,
                                     timeout=deadline - time.time())
            if not found:
                break
            seen = len(found)
            multiple = seen % 3 or 3
            if multiple in got:
                continue
            # the line is printed after blend returns but before the HAL's
            # wait_done; wait a little longer to be safe before freezing.
            time.sleep(FREEZE_DELAY)
            regs = ser.freeze()
            ratio_h = ser.reg32(c.EPIC + 0x03c)
            print("show #%d -> multiple=%d pc=0x%x SCALE_RATIO_H=0x%x"
                  % (seen, multiple, regs[15], ratio_h))
            data = ser.read_frame(buffer0)
            with open(os.path.join(workdir, "scale_m%d_buffer0.bin" % multiple),
                      "wb") as f:
                f.write(data)
            c.dump_state(ser.rsp,
                         os.path.join(workdir, "scale_m%d_regs.txt" % multiple),
                         regs)
            print("  captured m%d: non-zero=%d first=%s"
                  % (multiple, sum(1 for b in data if b), data[:8].hex()))
            got.add(multiple)
            if len(got) < 3:
                ser.cont()
        if len(got) < 3:
            print("captured only m%s (timeout %ds)" % (sorted(got), TIMEOUT))
            return 1
        print("done got=%s" % sorted(got))
    return 0


if __name__ == "__main__":
    sys.exit(main())
