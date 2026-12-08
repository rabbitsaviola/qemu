# Real-firmware verification (three EPIC scenarios)

Runs **real-board firmware**, lets the HAL compute the registers itself, freezes
the vCPU to read buffers back from guest memory, and compares sample points
derived from the registers pixel by pixel. qtest cannot replace this: qtest only
writes registers with human-chosen values and cannot verify "the registers the
HAL issues are right".

These three scenarios' scripts used to be scattered in `/tmp` (`cap3.py` /
`cap_scale2.py` / `cap_scalemem.py` and three `verify_*.py`) and vanished on
reboot. They are fixed here so every EPIC change can be followed by one run, and
regression does not depend on memory.

```
bash notes/realboard/run.sh
```

Exit code 0 when all pass, 1 on failure; scenarios missing the SDK / firmware /
ezip tool print `[SKIP]` and are skipped, not counted as failures (the same
convention as `notes/verify-sifli.sh` and `notes/qtest-sifli.sh`).

## Methodology

The methodology has not changed across three generations of scripts and is kept
as-is when moving into the repository:

1. **Registers are the only truth.** Expected sample points are always derived
   from the EPIC VL registers at the frozen moment (`VL_ROT`,
   `VL_SCALE_RATIO_H/V`, `VL_SCALE_INIT_CFG1/2`, `VL_TL_POS`, …), never from HAL
   intermediates and never from hard-coded constants. Marker lines are only
   triggers — for example, the N in the rotation marker `mask start--- N` is not
   the degree value in `VL_ROT`.
2. **Full resolution, no sampling.** Comparison walks every pixel, with no
   stride. The rotation scenario compares all 72,897 pixels of the 390×450
   canvas that fall inside the source range; the two scaling scenarios compare
   175,500.
3. **A negative control is mandatory.** Score the same frame against "the mapping
   derived from the registers", then against "pasted 1:1" (the transform unit's
   old behaviour). If the negative control is not clearly lower than the positive
   score, the test is fake.

One more rule: **never hard-code addresses**. Symbol addresses and sizes come
from the firmware ELF with `nm -S`, and change on every rebuild.

## The three scenarios

All three run the same firmware — `single_mode` — whose `main()`'s `while(1)`
runs blending, gradients, co-engine scaling (1/2/3×), memory-layer scaling
(2/3×), rotate+mask, and text in turn. Each scenario starts its own machine, so
they do not interfere.

| Scenario | Firmware path | Marker | Source image |
|---|---|---|---|
| rotation | `rotate_and_mask_demo()` | `mask start--- N...` | `mask_2_data` (guest memory) |
| coeng scaling | `scale_down_demo(m, 205, 208)` | the nth `show lcd ...` → `m = (n-1)%3+1` | the firmware's `ezip_img_data` |
| memory scaling | `scale_memory_demo(m)` | `scale_mem start--- N` | `mask_2_data` (guest memory) |

The co-engine scenario decodes its source **on the spot**: take the firmware's
own `ezip_img_data` from the ELF and decode it with the same host `ezip_linux`
using **the model's own command** (see the comment on
`common.build_ezip_asset`; `-dpt 1` is essential). The reference is the current
firmware, not some old directory left in `/tmp` — an old copy can differ from a
fresh decode by one rounding step, giving a score of only 0.19 and making it
easy to misdiagnose the model as broken.

## Known numbers

A passing run should reproduce these (`run.sh` prints them):

| Scenario | Positive score | Negative control |
|---|---|---|
| rotation | `≈0.994` (`72472/72897 = 0.99417` for `deg=189`, `72484/72897 = 0.99433` for `deg=144`) | `≈0.600` (theta=0) |
| coeng m2 | `10712/10712 = 1.0000` | `183/10712 = 0.0171` |
| coeng m3 | `4761/4761 = 1.0000` | `88/4761 = 0.0185` |
| coeng m1 (the 1:1 case) | `42640/42640 = 1.0000` | not applicable |
| memory m2 | whole frame `175500/175500`, non-black inside box `7305/7305` | `7045/18225 = 0.3866` |
| memory m3 | whole frame `175500/175500`, non-black inside box `3249/3249` | `3947/8100 = 0.4873` |

The rotation scenario also prints `stride=2: 18101/18224 = 0.99325` — that is a
leftover from the previous generation's `cap3.py` **subsampling** gate, recorded
elsewhere as "ACCEPTED deg=189, 18101/18224". The criterion ignores it (the
criterion is the full-resolution line).

Rotation's 0.58% shortfall is the transform unit's ±1-pixel behaviour at layer
edges: the ±1-tolerance line is `72897/72897 = 1.0000`. Other-angle controls
measure 0.60–0.64 against a 0.994 positive score, enough separation.

The scaling scenarios print both "whole frame" and "inside box / non-black inside
box" because **the whole-frame number is very blunt**: most of the canvas is
black, and feeding an m3 frame with m2's registers still gives 0.9590 for the
whole frame (close to the 0.97 threshold), while non-black inside the box drops
immediately to 0.0311. The number that really catches "the model produced a
wrong frame" is the inside-box one; the whole-frame number only proves the
outside really is black.

Criteria (written at the top of each `verify_*.py`; change them and say why):

* positive score ≥ `0.97`
* negative control ≤ rotation `0.80` / coeng `0.20` / memory `0.70`
* rotation additionally: the positive score must exceed the maximum of all
  control angles

## Environment variables

| Variable | Default | Meaning |
|---|---|---|
| `SIFLI_QEMU_BUILD` | `~/build-sifli` | build directory (same name as in `qtest-sifli.sh`) |
| `SIFLI_SDK` | `/mnt/e/code2/SiFli-SDK` | SDK root |
| `SIFLI_ARM_NM` | `arm-none-eabi-nm` | reads symbol addresses and sizes |
| `SIFLI_REALBOARD_FW` | `$SIFLI_SDK/example/rt_device/gpu/single_mode/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf` | firmware shared by the three scenarios |
| `SIFLI_EZIP_TOOL` | `$SIFLI_SDK/tools/png2ezip/ezip_linux` | host ezip decoder |
| `SIFLI_REALBOARD_WORK` | `${TMPDIR:-/tmp}/sifli-realboard` | working directory (captured frames, registers, serial logs) |
| `SIFLI_REALBOARD_TIMEOUT` | `900` | per-scenario timeout in seconds |

## Files

```
run.sh              entry point: run each of the three scenarios, print PASS/FAIL summary
common.py          RSP (gdbstub) / Mon (monitor) clients, EPIC register table,
                   ELF symbols and byte reads, rotation mapping, EZIP asset decode,
                   QemuSession driver
cap_rot.py         scenario 1 capture (rotation) — a thin configuration on the driver
cap_scale.py       scenario 2 capture (co-engine scaling)
cap_scalemem.py    scenario 3 capture (memory-layer scaling)
verify_rot.py      comparison 1: register-derived mapping vs 1:1 paste
verify_scale.py    comparison 2: SCALE_RATIO/INIT-derived mapping vs 1:1 paste
verify_scalemem.py comparison 3: same, with the source swapped for in-memory mask_2_data
```

What the capture scripts produce (all in the working directory):

* `rot_deg<angle>_buffer0.bin` + `_regs.txt` — the 390×450 RGB565 frame and
  PC/r0-r15/EPIC registers at the frozen moment
* `scale_m{1,2,3}_*`, `mem_m{2,3}_*` — same
* `mask_2_data.bin` — the source image, read from guest memory (it is in PSRAM's
  `.data`, copied from flash by startup after boot; reading right after reset
  gives zeros)
* `ezip_image.bin` — the EZIP asset decoded on the spot (4-byte container header
  + RGB565A)
* `serial-<tag>.log`, `qemu-<tag>.log`, `guest-errors-<tag>.log` — for debugging

## Adding a scenario

Add another thin configuration on the driver: write a `cap_xxx.py` that starts a
machine with `common.QemuSession`, watches serial markers with `wait_markers()`,
dumps after `freeze()` with `read()`, and reads registers with `reg32()`; then
write a `verify_xxx.py` that derives from the registers, scores, and adds a
negative control, and finally add a `run_scenario` call in `run.sh`.

The capture side's "content gate" is worth keeping: the rotation case's
`GATE = 0.97` compares at full resolution **at capture time** and only accepts a
finished frame; otherwise a half-drawn frame from mid-animation would be taken as
evidence.
