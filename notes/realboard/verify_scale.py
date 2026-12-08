#!/usr/bin/env python3
"""Comparison 2: co-engine scaling. Every sample point is derived from the
**registers at the frozen moment**.

    sx = (SCALE_INIT_CFG1 + dx * SCALE_RATIO_H) >> 16      (same for sy)

where dx/dy is the canvas pixel's offset from `VL_TL_POS`; a landing point
outside `VL_EXTENTS` is black. The source is the asset decoded **on the spot**
from the firmware's own ezip_img_data with the host ezip_linux (cap_scale.py's
ezip_image.bin), not some old directory left in /tmp.

Two hypotheses are scored together:

  positive  the scaling mapping above (what the model does now)
  negative  paste 1:1 — lay the unscaled source down from TL, the transform
            unit's old behaviour. The negative control must be clearly lower,
            or this test cannot tell whether scaling happened.

    verify_scale.py <workdir>
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import common as c  # noqa: E402

POSITIVE_MIN = 0.97
CONTROL_MAX = 0.20        # measured 0.017 / 0.0185


def check_identity(v, workdir, asset):
    """multiple=1: the co-engine **untransformed** path.

    This job's registers cannot be used — the captured VL_SCALE_RATIO_H/EXTENTS
    are the values after the job (the HAL clears ACTIVE and COENG_CFG), and
    deriving from them only gives fake sample points. So this case does not use
    the registers; it only checks "the asset pasted unchanged, pixel-identical":
    m1 is 1:1 by definition, "paste 1:1" is the positive score here, and a
    negative control does not apply.
    """
    bpath = os.path.join(workdir, "scale_m1_buffer0.bin")
    if not os.path.exists(bpath):
        return
    iw, ih, src = asset
    buf = c.load_pixels(bpath)
    bb = c.bbox(buf)
    print("\n=== co-engine scaling, multiple=1 (the 1:1 case, not judged from the registers) ===")
    if bb is None:
        v.bad("m1 buffer0 is all black")
        return
    bx, by, bw, bh, nz = bb
    print("  non-black bbox=(%d,%d) %dx%d count=%d; asset %dx%d"
          % (bx, by, bw, bh, nz, iw, ih))
    ok = n = 0
    for dy in range(min(bh, ih)):
        for dx in range(min(bw, iw)):
            n += 1
            if buf[(by + dy) * c.CANVAS_W + bx + dx] == src[dy * iw + dx]:
                ok += 1
    ratio = ok / n if n else 0.0
    print("  asset pasted 1:1: %d/%d = %.4f" % (ok, n, ratio))
    v.check(ratio >= POSITIVE_MIN,
            "m1 asset pasted 1:1 %.4f >= %.2f" % (ratio, POSITIVE_MIN))


def check_multiple(v, workdir, asset, m):
    bpath = os.path.join(workdir, "scale_m%d_buffer0.bin" % m)
    rpath = os.path.join(workdir, "scale_m%d_regs.txt" % m)
    if not (os.path.exists(bpath) and os.path.exists(rpath)):
        v.bad("m%d capture missing (%s / %s)" % (m, bpath, rpath))
        return

    iw, ih, src = asset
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

    bw, bh = lx1 - lx0 + 1, ly1 - ly0 + 1
    print("\n=== co-engine scaling, multiple=%d ===" % m)
    print("  registers VL_TL_POS=(%d,%d) VL_BR_POS=(%d,%d) -> box %dx%d"
          % (lx0, ly0, lx1, ly1, bw, bh))
    print("  SCALE_RATIO_H=0x%x (%.4f) V=0x%x (%.4f)"
          % (px, px / 65536.0, py, py / 65536.0))
    print("  SCALE_INIT_CFG1=0x%x (%.4f) CFG2=0x%x (%.4f)"
          % (ix, ix / 65536.0, iy, iy / 65536.0))
    print("  VL_EXTENTS max_col=%d max_line=%d; asset %dx%d"
          % (max_col, max_line, iw, ih))
    bb = c.bbox(buf)
    if bb:
        print("  buffer0 non-black bbox=(%d,%d) %dx%d count=%d"
              % (bb[0], bb[1], bb[2], bb[3], bb[4]))

    # both hypotheses run over the whole canvas: outside the box must be black,
    # and that counts too.
    pos_ok = pos_n = box_ok = box_n = ctl_ok = ctl_n = 0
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
                    want = src[sy * iw + sx]
                else:
                    want = 0
                box_n += 1
                if got == want:
                    box_ok += 1
                # negative control: the same pixels, with "the source laid from TL 1:1".
                ctl_n += 1
                if 0 <= dx < iw and 0 <= dy < ih and got == src[dy * iw + dx]:
                    ctl_ok += 1
            else:
                want = 0
            if got == want:
                pos_ok += 1

    pos = pos_ok / pos_n if pos_n else 0.0
    box = box_ok / box_n if box_n else 0.0
    ctl = ctl_ok / ctl_n if ctl_n else 0.0
    print("  whole frame, register mapping: %d/%d = %.4f" % (pos_ok, pos_n, pos))
    print("  inside box, register mapping: %d/%d = %.4f" % (box_ok, box_n, box))
    print("  negative control, paste 1:1: %d/%d = %.4f" % (ctl_ok, ctl_n, ctl))

    v.check(box >= POSITIVE_MIN,
            "m%d inside-box positive %.4f >= %.2f" % (m, box, POSITIVE_MIN))
    v.check(pos >= POSITIVE_MIN,
            "m%d whole-frame positive %.4f >= %.2f" % (m, pos, POSITIVE_MIN))
    v.check(ctl <= CONTROL_MAX,
            "m%d negative control %.4f <= %.2f" % (m, ctl, CONTROL_MAX))


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: verify_scale.py <workdir>")
    workdir = sys.argv[1]
    v = c.Verdict("co-engine scaling")

    asset_path = os.path.join(workdir, c.EZIP_ASSET_NAME)
    if not os.path.exists(asset_path):
        v.bad("missing %s; run cap_scale.py first" % asset_path)
        v.finish()
    asset = c.load_asset(asset_path)
    print("asset %s: %dx%d (the version decoded on the spot)"
          % (c.EZIP_ASSET_NAME, asset[0], asset[1]))

    for m in (2, 3):
        check_multiple(v, workdir, asset, m)
    check_identity(v, workdir, asset)

    v.finish()


if __name__ == "__main__":
    main()
