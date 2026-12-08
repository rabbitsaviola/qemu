#!/usr/bin/env python3
"""Scenario 1: the transform unit's **rotation**. Freeze the vCPU and read the
real-board buffer0 back.

The firmware is single_mode's `rotate_and_mask_demo()`, and every animation frame
prints one `mask start--------------------------- N...` line on serial. That line
is **only a trigger** — the angle always comes from the `VL_ROT` register at the
frozen moment; the N in the marker is not the register's degree value.

A captured frame must pass the content gate before it is accepted: the
register-derived mapping is compared at full resolution, and only a match rate
above GATE counts as "this frame is finished". Otherwise a half-drawn frame
frozen mid-animation would be taken as evidence — which is exactly why this
harness exists.

    cap_rot.py <workdir> [tag]

Artifacts (all in workdir):
    rot_deg<angle>_buffer0.bin   the 390x450 RGB565 frame at the frozen moment
    rot_deg<angle>_regs.txt      PC/r0-r15 + EPIC registers at the same moment
    mask_2_data.bin              source image, read from guest memory (it is in
                                 PSRAM .data, copied from flash by startup after
                                 boot)
    shot_rot_deg<angle>.ppm      screendump, as human-viewable evidence
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import common as c  # noqa: E402

MARKER = r"mask start-+ (\d+)\.\.\."
# the animation starts at 90 and adds one each frame; earlier frames have not
# turned far enough to be distinguishable.
MIN_MARKER_ANGLE = 700
GATE = 0.97          # full-resolution match threshold, same number as the previous generation
TIMEOUT = 420
DELAYS = (0.10, 0.08, 0.08, 0.08, 0.08)


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: cap_rot.py <workdir> [tag]")
    workdir = sys.argv[1]
    tag = sys.argv[2] if len(sys.argv) > 2 else "rot"
    os.makedirs(workdir, exist_ok=True)

    syms = c.resolve_symbols(c.FW, ["buffer0", "mask_2_data"])
    _, mask_size, _ = c.symbol_bytes(c.FW, "mask_2_data")
    side = c.math.isqrt(mask_size // 2)
    if side * side * 2 != mask_size:
        sys.exit("mask_2_data is not square RGB565: %d bytes" % mask_size)

    print("firmware   %s" % c.FW)
    print("buffer0      = 0x%08x" % syms["buffer0"])
    print("mask_2_data  = 0x%08x (%dx%d)" % (syms["mask_2_data"], side, side))

    accepted = None
    src = None
    with c.QemuSession(tag, workdir) as ser:
        seen = 0
        last_tried = None
        deadline = time.time() + TIMEOUT
        while accepted is None and time.time() < deadline:
            found = ser.wait_markers(MARKER, seen, timeout=deadline - time.time())
            if not found:
                break
            seen = len(found)
            angle = int(found[-1])
            if angle < MIN_MARKER_ANGLE or angle == last_tried:
                continue
            last_tried = angle
            for delay in DELAYS:
                ser.cont()
                time.sleep(delay)
                regs = ser.freeze()
                if src is None:
                    src = ser.read(syms["mask_2_data"], mask_size)
                    with open(os.path.join(workdir, "mask_2_data.bin"), "wb") as f:
                        f.write(src)
                    print("mask_2_data (guest is up): first=%s non-zero=%d"
                          % (src[:8].hex(), sum(1 for b in src if b)))
                # take the angle from the register: the N in the marker is not the degree.
                theta = (ser.reg32(c.EPIC + 0x034) >> 2) & 0x1ff
                if theta == 0:
                    # A frame that has not started turning is identical to the
                    # theta=0 negative control; accepting it would destroy the
                    # separation, so wait for the next frame.
                    continue
                data = ser.read_frame(syms["buffer0"])
                ok, n = c.rot_score(data, src, side, side, theta)
                print("  try delay=%.2f pc=0x%x ROT_DEG=%d match=%d/%d = %.4f"
                      % (delay, regs[15], theta, ok, n, ok / n if n else 0))
                if n > 1000 and ok / n > GATE:
                    accepted = theta
                    break
            if accepted is None:
                ser.cont()

        if accepted is None:
            print("no rotation frame passed the gate (timeout %ds)" % TIMEOUT)
            return 1

        base = os.path.join(workdir, "rot_deg%d" % accepted)
        with open(base + "_buffer0.bin", "wb") as f:
            f.write(data)
        c.dump_state(ser.rsp, base + "_regs.txt", regs)
        ser.screendump(os.path.join(workdir, "shot_rot_deg%d.ppm" % accepted))
        print("ACCEPTED rotation deg=%d -> %s_buffer0.bin" % (accepted, base))
    return 0


if __name__ == "__main__":
    sys.exit(main())
