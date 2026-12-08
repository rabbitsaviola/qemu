#!/usr/bin/env python3
"""Comparison 1: is the captured frame the source image rotated by the angle in VL_ROT?

Positive score: the mapping derived by common.rot_index, **full resolution,
pixel by pixel**.
Negative score: score the same frame against "pasted 1:1" (theta=0, i.e. the
      transform unit's old behaviour), plus a few nearby and unrelated angles as
      controls. If the negative control is not clearly lower than the positive
      score, this test is fake.

    verify_rot.py <workdir>
"""
import glob
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import common as c  # noqa: E402

POSITIVE_MIN = 0.97        # positive-score floor
CONTROL_MAX = 0.80         # negative-control ceiling (measured around 0.60)
HIST_STRIDE = 2            # the previous gate's subsampling, only to match old numbers


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: verify_rot.py <workdir>")
    workdir = sys.argv[1]
    v = c.Verdict("rotation")

    src_path = os.path.join(workdir, "mask_2_data.bin")
    if not os.path.exists(src_path):
        v.bad("missing %s; run cap_rot.py first" % src_path)
        v.finish()
    src = open(src_path, "rb").read()
    side = c.math.isqrt(len(src) // 2)
    print("source mask_2_data %dx%d, non-zero pixels %d"
          % (side, side, sum(1 for i in range(0, len(src), 2)
                             if src[i] or src[i + 1])))

    frames = sorted(glob.glob(os.path.join(workdir, "rot_deg*_buffer0.bin")))
    if not frames:
        v.bad("no rot_deg*_buffer0.bin; run cap_rot.py first")
        v.finish()

    for path in frames:
        theta = int(os.path.basename(path).split("deg")[1].split("_")[0])
        buf = open(path, "rb").read()
        print("\n=== %s  (angle derived from VL_ROT = %d) ==="
              % (os.path.basename(path), theta))

        ok, n = c.rot_score(buf, src, side, side, theta)
        ratio = ok / n if n else 0.0
        print("  positive, register mapping (full resolution): %d/%d = %.5f" % (ok, n, ratio))

        ok1, n1 = c.rot_score(buf, src, side, side, theta, tol=1)
        print("       tolerance ±1 pixel (only to measure the distance): %d/%d = %.5f"
              % (ok1, n1, ok1 / n1 if n1 else 0))

        hist_ok, hist_n = c.rot_score(buf, src, side, side, theta,
                                      stride=HIST_STRIDE)
        print("       previous gate's subsampling stride=%d: %d/%d = %.5f"
              % (HIST_STRIDE, hist_ok, hist_n,
                 hist_ok / hist_n if hist_n else 0))

        # negative control: paste 1:1, plus nearby and unrelated angles.
        ctrl = {}
        for t in sorted({0, 90, 180, theta - 9, theta + 9}):
            ck, cn = c.rot_score(buf, src, side, side, t)
            ctrl[t] = ck / cn if cn else 0.0
            print("  control theta=%-4d: %d/%d = %.5f" % (t, ck, cn, ctrl[t]))
        print("  negative control (paste 1:1, theta=0): %.5f" % ctrl[0])

        v.check(ratio >= POSITIVE_MIN,
                "deg=%d positive %.5f >= %.2f" % (theta, ratio, POSITIVE_MIN))
        v.check(ctrl[0] <= CONTROL_MAX,
                "deg=%d negative control %.5f <= %.2f" % (theta, ctrl[0], CONTROL_MAX))
        best_ctrl = max(ctrl.values())
        v.check(ratio > best_ctrl,
                "deg=%d positive %.5f above the best control %.5f"
                % (theta, ratio, best_ctrl))
        if ratio < POSITIVE_MIN:
            print("  first mismatching pixels (x, y, src_x, src_y, got, want):")
            for row in c.rot_mismatches(buf, src, side, side, theta):
                print("    %s" % (row,))

    v.finish()


if __name__ == "__main__":
    main()
