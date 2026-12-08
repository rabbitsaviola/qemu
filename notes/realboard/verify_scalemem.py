#!/usr/bin/env python3
"""Comparison 3: memory-layer scaling. Registers are the only truth.

    sx = (SCALE_INIT_CFG1 + dx * SCALE_RATIO_H) >> 16      (same for sy)

dx/dy is the canvas pixel's offset from `VL_TL_POS`; a landing point outside
`VL_EXTENTS` (the range the source allows reading) is black, and so is anything
outside the box. The source is the in-memory `mask_2_data`, read back from guest
memory by cap_scalemem.py.

Both hypotheses run over the whole 390x450 canvas:

  positive  the scaling mapping above (what the model does now)
  negative  paste 1:1 — lay the unscaled source down from TL, the transform
            unit's old behaviour

    verify_scalemem.py <workdir>
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import common as c  # noqa: E402

POSITIVE_MIN = 0.97
CONTROL_MAX = 0.70        # measured 0.3866 / 0.4873


def check_multiple(v, workdir, src, mw, mh, m):
    bpath = os.path.join(workdir, "mem_m%d_buffer0.bin" % m)
    rpath = os.path.join(workdir, "mem_m%d_regs.txt" % m)
    if not (os.path.exists(bpath) and os.path.exists(rpath)):
        v.bad("m%d capture missing (%s / %s)" % (m, bpath, rpath))
        return

    reg = c.parse_regs(rpath)
    tl, br = reg["VL_TL_POS"], reg["VL_BR_POS"]
    lx0, ly0 = tl & c.X_MASK, (tl & c.Y_MASK) >> 16
    lx1, ly1 = br & c.X_MASK, (br & c.Y_MASK) >> 16
    px = reg["VL_SCALE_RATIO_H"] & c.PITCH_MASK
    py = reg["VL_SCALE_RATIO_V"] & c.PITCH_MASK
    ix = reg["VL_SCALE_INIT_CFG1"] & c.PITCH_MASK
    iy = reg["VL_SCALE_INIT_CFG2"] & c.PITCH_MASK
    ext = reg["VL_EXTENTS"]
    max_col, max_line = (ext & c.COL_MASK) >> 16, ext & c.LINE_MASK
    buf = c.load_pixels(bpath)

    print("\n=== memory-layer scaling, multiple=%d ===" % m)
    print("  VL_CFG=0x%08x  VL_SRC=0x%08x  VL_ROT=0x%x  VL_MISC_CFG=0x%x"
          % (reg["VL_CFG"], reg["VL_SRC"], reg["VL_ROT"], reg["VL_MISC_CFG"]))
    print("  VL_TL_POS=(%d,%d) VL_BR_POS=(%d,%d) -> box %dx%d at TL"
          % (lx0, ly0, lx1, ly1, lx1 - lx0 + 1, ly1 - ly0 + 1))
    print("  VL_SCALE_RATIO_H=0x%x (%.4f) V=0x%x (%.4f)"
          % (px, px / 65536.0, py, py / 65536.0))
    print("  VL_SCALE_INIT_CFG1=0x%x (%.4f) CFG2=0x%x (%.4f)"
          % (ix, ix / 65536.0, iy, iy / 65536.0))
    print("  VL_EXTENTS max_col=%d max_line=%d" % (max_col, max_line))
    print("  sample x: dx=0 -> sx=%d ; dx=%d -> sx=%d"
          % (ix >> 16, lx1 - lx0, (ix + (lx1 - lx0) * px) >> 16))
    bb = c.bbox(buf)
    if bb:
        print("  buffer0 non-black bbox=(%d,%d) %dx%d count=%d"
              % (bb[0], bb[1], bb[2], bb[3], bb[4]))
    else:
        print("  buffer0 all black")

    # the positive score runs over the whole canvas: inside the box by the
    # mapping, outside it must be black.
    pos_ok = pos_n = 0
    bad = []
    for y in range(c.CANVAS_H):
        in_y = ly0 <= y <= ly1
        dy = y - ly0
        sy = (iy + dy * py) >> 16 if in_y else None
        for x in range(c.CANVAS_W):
            got = buf[y * c.CANVAS_W + x]
            pos_n += 1
            if in_y and lx0 <= x <= lx1:
                dx = x - lx0
                sx = (ix + dx * px) >> 16
                if 0 <= sx <= max_col and 0 <= sy <= max_line:
                    want = src[sy * mw + sx]
                else:
                    want = 0
            else:
                want = 0
            if got == want:
                pos_ok += 1
            elif len(bad) < 12:
                bad.append((x, y, want, got))

    # non-black pixels inside the box — the ones this job really wrote; count
    # them separately.
    box_nonblack_ok = box_nonblack_n = 0
    for y in range(ly0, ly1 + 1):
        dy = y - ly0
        sy = (iy + dy * py) >> 16
        for x in range(lx0, lx1 + 1):
            got = buf[y * c.CANVAS_W + x]
            if not got:
                continue
            dx = x - lx0
            sx = (ix + dx * px) >> 16
            want = (src[sy * mw + sx]
                    if 0 <= sx <= max_col and 0 <= sy <= max_line else 0)
            box_nonblack_n += 1
            if got == want:
                box_nonblack_ok += 1

    # negative control: the same in-box pixels, with "the source laid from TL 1:1".
    c1_ok = c1_n = 0
    for y in range(ly0, ly1 + 1):
        dy = y - ly0
        for x in range(lx0, lx1 + 1):
            dx = x - lx0
            if 0 <= dx < mw and 0 <= dy < mh:
                c1_n += 1
                if buf[y * c.CANVAS_W + x] == src[dy * mw + dx]:
                    c1_ok += 1

    pos = pos_ok / pos_n if pos_n else 0.0
    ctl = c1_ok / c1_n if c1_n else 0.0
    boxnb = box_nonblack_ok / box_nonblack_n if box_nonblack_n else 0.0
    print("  whole frame, register mapping: %d/%d = %.4f" % (pos_ok, pos_n, pos))
    print("  inside box, non-black pixels : %d/%d = %.4f" % (box_nonblack_ok,
                                                box_nonblack_n, boxnb))
    print("  negative control, paste 1:1: %d/%d = %.4f" % (c1_ok, c1_n, ctl))
    for x, y, want, got in bad:
        print("      mismatch (x=%d,y=%d) want=0x%04x got=0x%04x" % (x, y, want, got))

    v.check(pos >= POSITIVE_MIN,
            "m%d whole-frame positive %.4f >= %.2f" % (m, pos, POSITIVE_MIN))
    v.check(boxnb >= POSITIVE_MIN,
            "m%d inside-box non-black positive %.4f >= %.2f" % (m, boxnb, POSITIVE_MIN))
    v.check(ctl <= CONTROL_MAX,
            "m%d negative control %.4f <= %.2f" % (m, ctl, CONTROL_MAX))


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: verify_scalemem.py <workdir>")
    workdir = sys.argv[1]
    v = c.Verdict("memory-layer scaling")

    src_path = os.path.join(workdir, "mask_2_data.bin")
    if not os.path.exists(src_path):
        v.bad("missing %s; run cap_scalemem.py first" % src_path)
        v.finish()
    blob = open(src_path, "rb").read()
    mw = mh = c.math.isqrt(len(blob) // 2)
    src = c.load_pixels(src_path, mw * mh)
    print("source mask_2_data %dx%d, non-black=%d"
          % (mw, mh, sum(1 for p in src if p)))

    for m in (2, 3):
        check_multiple(v, workdir, src, mw, mh, m)

    v.finish()


if __name__ == "__main__":
    main()
