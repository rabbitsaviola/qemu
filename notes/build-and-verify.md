# sifli-qemu: build and verification

This document records how this repository (a SiFli fork of QEMU 10.2.4) is
built and verified, and the environment traps that bite if you do not know
about them.

**Do everything in WSL** — the Windows side has no gcc/meson and cannot build.

The scripts live under `notes/` (not in `$HOME`): **local development** uses the
first four, **distributable artifacts** use the last two.

| File | Purpose |
|---|---|
| `build-sifli.sh` | local build (skips configure once done; day to day only ninja runs) |
| `verify-sifli.sh` | all twenty-two checks in one command; exit code is CI-ready |
| `qtest-sifli.sh` | peripheral write paths on their own; called by verify item 7 |
| `qtest-touch.py` | `qtest-sifli.sh` item [17]: the touch chain, needing qtest and QMP interleaved |
| `DESIGN.md` | model architecture and machine family (§0–§17) |
| `build-and-verify.md` | this document |
| `../build-dist.sh` | build **distributable artifacts** (three platforms), see §6 |
| `../build-static-deps.sh` | macOS static dependencies, called by build-dist.sh |

---

## 0. Two environment preconditions

**① `MSYS_NO_PATHCONV=1` is required when calling wsl from Git Bash**

Otherwise MSYS treats `/home/...` as a Windows path and rewrites it to
`C:/Program Files/Git/home/...`:

```bash
# wrong
wsl.exe -d ubuntu-24.04 -- bash /home/x/y.sh
#   bash: C:/Program Files/Git/home/x/y.sh: No such file or directory

# right
MSYS_NO_PATHCONV=1 wsl.exe -d ubuntu-24.04 -- bash /home/x/y.sh
```

**② meson / ninja live in a venv; the system has neither**

```
$HOME/.venvs/qemu/bin/     # meson 1.12 + ninja
```

Reason: Ubuntu 24.04's pip is blocked by PEP 668, and `apt install` needs a sudo
password. The venv is the no-sudo workaround. The build script already does the
`export PATH`.

---

## 1. Build

```bash
bash notes/build-sifli.sh
```

What the script does:
1. fill in the wrap subprojects (see §4 trap ③)
2. `configure --target-list=arm-softmmu,aarch64-softmmu ...` (skipped once configured)
3. `ninja -j6` (see §4 trap ⑤)

Both build scripts pass `--with-pkgversion=sifli-qemu-$(cat SIFLI_VERSION)` to
configure, so every binary reports:

```
QEMU emulator version 10.2.4 (sifli-qemu-0.1.0)
```

`VERSION` stays at the upstream release; the fork's own number lives in
`SIFLI_VERSION` at the repository root and is bumped to cut a release. The value
is whitespace-stripped and must be non-empty; both build scripts abort
otherwise. `SIFLI_VERSION=...` overrides the file for one build; pass the same
value to `verify-sifli.sh`, which otherwise compares against the file.
`build-sifli.sh` skips configure once the build directory exists, so a file bump
or an override needs the build directory recreated (`rm -rf ~/build-sifli`) —
`ninja` and `ninja reconfigure` both keep the old `--with-pkgversion` value.

Artifacts land in `~/build-sifli/`:
```
qemu-system-arm          ~95 MB
qemu-system-aarch64     ~116 MB
```

**Why build both targets**: to verify the machine is visible in both binaries
(see §2 item 1).

---

## 2. Verification

### ① machine visibility — **check both binaries**

```bash
cd ~/build-sifli
./qemu-system-arm     -M help | grep -E 'sf32lb5(2|6)x'
./qemu-system-aarch64 -M help | grep -E 'sf32lb5(2|6)x'
```

Both must print:

```
sf32lb52x            SiFli SF32LB52x (Cortex-M33)
```

**Only one side showing, or neither = the TypeInfo's `.interfaces` is wrong.**

Reason: both `-M help` and `-M <name>` lookups go through an interface filter
(`qom/object.c:1117`):

```c
if (data->implements_type &&
    !object_class_dynamic_cast(k, data->implements_type)) {
    return;                     /* classes not implementing the interface are skipped */
}
```

The caller is `object_class_get_list(target_machine_typename(), false)`
(`system/vl.c:1570, 1680`).

| How it is defined | Interfaces implemented | In `-M help` |
|---|---|---|
| `DEFINE_MACHINE_ARM(...)` | `arm_machine_interfaces` (both arm and aarch64) | present in both binaries |
| hand-written TypeInfo with `.interfaces = arm_machine_interfaces` | same | same |
| **bare `DEFINE_MACHINE(...)`** | **none** | **absent from both (silent failure)** |

The last row happened upstream: `max78000fthr` disappeared from `-M help`
because it omitted the interface; nothing failed to compile and `-M` could not
select it either.

**Why aarch64 can run Cortex-M too**: both binaries are built from the same
`target/arm/`; `cortex-m33` is in `target/arm/tcg/cpu-v7m.c`, and the only
difference is the `TARGET_AARCH64` / `TARGET_LONG_BITS` macros. Measured: the
same firmware produces identical output on aarch64.

### ② functional regression — run real-board firmware

This is the only check that can falsify: the SDK's own `scons` build,
**firmware not modified by a single line**, run on the real board's behalf.

```bash
cd ~/build-sifli
timeout 60 ./qemu-system-arm -M sf32lb52x -nographic \
  -kernel /mnt/e/code2/SiFli-SDK/example/get-started/hello_world/rtt/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf
```

Expected last two lines:

```
Hello world!
msh />
```

The firmware **stops at the shell waiting for input and never exits on its own**,
so the script watches the output and kills it — finishing as soon as `msh />`
appears, measured at **2.6 seconds**. (60 seconds is the cap; it is only reached
if the shell never comes up, which is exactly the failure case.)

**No `-semihosting`, and that is the point.** The firmware's `rt_kprintf` takes
the whole chain:

```
rt_kprintf → drv_usart.c's sifli_putc → write USART1->TDR
           → sifli-usart model → chardev → stdout
```

Break any link and not one character appears. **Adding `-semihosting` bypasses
precisely what is being verified** — it makes the firmware hand characters to the
host with `BKPT 0xAB` (`semihosting/arm-compat-semi.c`) without touching a single
HAL register.

Firmware build:

```bash
cd <SDK>/example/get-started/hello_world/rtt/project
scons --board=sf32lb52-lcd_a128r16_hcpu -j8
```

**Note that the two trees' firmware differ**: `SiFli-SDK` and `qemu-support`
have different `hello_world` sources (one prints `Hello world3!`, the other
`Hello world!`) and different `ptab.yaml` partition layouts. When reporting a
problem, say which tree's firmware was used.

#### EZIP example firmware — from "it runs" to "it runs correctly"

The check above only proves the firmware **runs**. `example/hal/ezip` goes
further: it carries test vectors and expected assets, and `main()` runs EZIP
private format (polling), EZIP private format (interrupt), LZ4 and GZIP in turn,
`memcmp`ing every decoded buffer against the expected asset and printing
`[EZIP]Output is correct.` only on a match.

```bash
cd <SDK>/example/hal/ezip/project
scons --board=sf32lb52-lcd_a128r16_hcpu -j8

cd ~/build-sifli
timeout 120 ./qemu-system-arm -M sf32lb52x,ezip-tool=<SDK>/tools/png2ezip/ezip_linux \
  -display none -serial stdio -monitor none \
  -kernel <SDK>/example/hal/ezip/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf
```

Expect four `[EZIP]Output is correct.` lines and no `incorrect`. Four lines mean
all three decode paths and both completion handshakes are right: private format
(the model really spawned `ezip_linux`), LZ4, GZIP, and both polling `INT_MASK`
and the interrupt path through `INT_EN`/IRQ 89. This firmware ends in `while(1)`
and does not exit; the script watches the output and kills it.

Without `ezip-tool=`, the two private-format lines cannot decode (the model logs
it and completes normally instead of hanging), so the script SKIPs the whole item
when the tool is missing.

`source export.sh` is slow when the SDK is on `/mnt/e`; see §4⑦.

#### EPIC example firmware — are the pixels right?

`example/hal/epic` runs two-level alpha blending: foreground blue 150×100
@(50,50), background red 150×100 @(100,100), both `alpha=128`, blended into a
full-screen (390-pixel-wide) buffer in a 250×200 output area. All three buffers
are in PSRAM (`L2_NON_RET_BSS_SECT` → `.RW_PSRAM_NON_RET`).

**This example does not check pixels itself**; it only checks
`HAL_EPIC_BlendStartEx`'s return value, so `EPIC blend succeeded` only means the
HAL's call sequence completed on the model. The real check is the script reading
the output buffer back from memory and comparing it:

```bash
cd <SDK>/example/hal/epic/project
scons --board=sf32lb52-lcd_a128r16_hcpu -j8

cd ~/build-sifli
timeout 120 ./qemu-system-arm -M sf32lb52x \
  -display none -serial file:/tmp/epic.log -monitor stdio \
  -kernel <SDK>/example/hal/epic/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf
```

Once the firmware is running, type this into the monitor (`(qemu) ` is the
prompt, not part of what you type):

```
stop
xp /1wx 0x60417afc
```

`stop` halts the CPU — the example ends in `while(1)`, and reading without
stopping gives memory that is still changing. `xp` reads **physical** memory;
`/1wx` means "one unit, 4 bytes wide, displayed in hex".

`0x60417afc` is one sample point in the overlap area: buffer2's `0x60400000` +
124 rows × 780 bytes + 150 pixels × 2 bytes. One word holds two pixels, and it
reads back as `0x80088008`.

**The monitor does not understand `#` comments**; do not type them in (it
reports `unknown command: '#'`).

The output buffer's address is fixed at link time (`__PSRAM_BASE`), so the
script reads `buffer2` from the symbol table instead of hard-coding it. The
sample points are chosen so the four regions have different values:

| Region | Sample points | Expected |
|---|---|---|
| canvas (covered by no layer) | (10,10) (260,60) | `0x00000000` |
| foreground only | (74,74) (198,74) | `0x00100010` |
| background only | (240,124) (148,196) | `0x80008000` |
| foreground/background overlap | (150,124) | `0x80088008` |

Blue and red are both `0x10`/`0x8000`, i.e. level 16 of 31 ≈ 128/255, so alpha
is working. The overlap is `0x8008`: red over blue, red at 16 and blue pressed
to 8 (`16 × 127/255`). **The exact rounded blend value depends on how the model
computes it, but the four regions differing proves the layer positions and blend
order are right** — off by one pixel, a sample lands in another region and the
value is immediately wrong.

This item also exercises PSRAM data: `.RW_PSRAM_NON_RET` is 0x868a0 bytes. In
`hello_world` that section is 0, and item 9 only exercises MPI1 PSRAM's
instruction-fetch path (ptab's `exec: {region: psram1}`) with no data payload.
It also exercises EPIC's two address paths — `AHB_MEM` through the CPU address,
layer `SRC` through the SBUS alias; see `DESIGN.md` §8.2.

#### 56x example firmware — ramless DPI and the PTC completion interrupt

The same `example/hal/epic`, built for a 56x board, covers a whole chain that
does not exist on 52x: 56x's RGB panel has no GRAM, and `draw_rect_async`
releases `draw_sem` through PTC1's interrupt rather than LCDC EOF
(`DESIGN.md` §9.6); EPIC's layer buffers are in 56x's PSRAM (from 0x60000000)
and flash's SBUS alias is at 0x64000000, so the two do not collide (§8.2). If
the PTC model sends no frame-completion interrupt, `draw_core()` prints
`lcd_timeout_error` and asserts, so this item is the only acceptance for 56x's
display path.

```bash
cd <SDK>/example/hal/epic/project
scons --board=sf32lb56-lcd_n16r12n1_hcpu -j8

cd ~/build-sifli
timeout 120 ./qemu-system-arm -M sf32lb56x \
  -display none -serial file:/tmp/epic56.log \
  -monitor unix:/tmp/mon.sock,server=on,wait=off \
  -kernel <SDK>/example/hal/epic/project/build_sf32lb56-lcd_n16r12n1_hcpu/main.elf
```

The 56x machine and 52x are in the same binary, so the usual `~/build-sifli`
works; if you have another build directory (say a worktree's
`~/build-sifli-56x`), change the `cd` and point `SIFLI_QEMU_BUILD=` at the same
directory when running `verify-sifli.sh`.

Wait for `EPIC blend succeeded` and `draw_rect_async called` on serial (within a
second), then capture from the monitor:

```
screendump /tmp/epic56.ppm
```

The panel is 1024×600 (HTM-H070A20), and buffer2's row width is also 1024
pixels. The sample points are the same as the 52x item, but this time they are
read from the **screendump**, not buffer2: those pixels can only come from
`sifli_lcdc_render_layer()`, and that is only called at PTC frame boundaries.
Under `-display none` the screendump still has content (LCDC's console exists
even without a panel), so SDL is not needed.

| Region | Sample point | Expected RGB888 |
|---|---|---|
| foreground only (blue, alpha 128) | (60,60) | `(0,0,132)` |
| foreground/background overlap | (120,120) | `(132,0,66)` |
| background only (red, alpha 128) | (220,180) | `(132,0,0)` |
| canvas (not drawn) | (300,300) | `(0,0,0)` |

`verify-sifli.sh` item 12 runs this automatically and looks for
`draw_core timeout` / `lcd_timeout_error` / `Assertion failed` on serial; any of
them is a failure. Override the firmware path with `SIFLI_EPIC56_FW=`; pass `-`
to skip.

#### 57x / 58x example firmware — QSPI panels and their own boot paths

The same `example/hal/epic` built for 57x/58x boards. Both panels are QSPI
CO5300, so `-device sifli-lcd-panel` is required; 57x's LCDC uses the moved
register block, 58x uses 52x's, and EPIC uses the third bitfield layout and 56x's
bitfields respectively.

```bash
cd <SDK>/example/hal/epic/project
scons --board=sf32lb57-dpi-hdk_n16r8_qspi_hcpu -j8
scons --board=sf32lb58-lcd_n16r32n1_qspi_hcpu -j8

cd ~/build-sifli
timeout 120 ./qemu-system-arm -M sf32lb57x \
  -device sifli-lcd-panel -display none -serial file:/tmp/epic57.log \
  -kernel <SDK>/example/hal/epic/project/build_sf32lb57-dpi-hdk_n16r8_qspi_hcpu/main.elf
timeout 120 ./qemu-system-arm -M sf32lb58x \
  -device sifli-lcd-panel -display none -serial file:/tmp/epic58.log \
  -kernel <SDK>/example/hal/epic/project/build_sf32lb58-lcd_n16r32n1_qspi_hcpu/main.elf
```

Both serial logs should show:

```
HAL_EPIC_Init ok
Starting EPIC blend demo...
EPIC blend succeeded
Found lcd co5300 id:331100h
LCD Info: Width=390, Height=450, BPP=16
draw_rect_async called
```

`Assertion failed` / `HAL_AssertFailed` means failure. Before console init, 57x
must get through BT_MAC RC calibration, EFUSEC PKGID and MPI OPSRAM calibration;
58x must fetch vectors from PSRAM1 and copy the RETM veneers in
(`DESIGN.md` §12.8). Override the firmware paths with `SIFLI_EPIC57_FW=` /
`SIFLI_EPIC58_FW=`; pass `-` to skip.

#### 57x EPD / 58x DSI — two more display paths

57x's e-paper board uses `epd_opm060da` (`LCD_CONF` interface 8, size from TCON),
and 58x's DSI board uses `jd9365da` (interface 7, size from `DPI_IF_CONF4`). The
model differences are in `DESIGN.md` §9.7/§9.8.

```bash
cd <SDK>/example/hal/epic/project
scons --board=sf32lb57-dpi-hdk_n16r8_epd_hcpu -j8
scons --board=sf32lb58-lcd_n16r32n1_dsi_hcpu -j8

cd ~/build-sifli
timeout 180 ./qemu-system-arm -M sf32lb57x \
  -display none -serial file:/tmp/epd57.log \
  -kernel <SDK>/example/hal/epic/project/build_sf32lb57-dpi-hdk_n16r8_epd_hcpu/main.elf
# the DSI panel is not on QSPI, so do not add -device sifli-lcd-panel
timeout 180 ./qemu-system-arm -M sf32lb58x \
  -display none -serial file:/tmp/dsi58.log \
  -kernel <SDK>/example/hal/epic/project/build_sf32lb58-lcd_n16r32n1_dsi_hcpu/main.elf
```

EPD serial should show `Found lcd epd_opm060da id:19386h`,
`LCD Info: Width=1032, Height=758, BPP=0`,
`Done. Start to flush total_frames = 32`, `draw_rect_async called`, and
`ISR: Take` advancing frame by frame; the screendump is 1032×758 and the red
region is grey level 2 (`(33,32,33)`). DSI serial should show
`Found lcd jd9365da id:8000h`, `LCD Info: Width=800, Height=1280, BPP=24`,
`draw_rect_async called`; the screendump is 800×1280 and the blend sample points
are `(0,0,132)`, `(132,0,0)`, `(132,0,66)`. An assertion means failure. Override
firmware paths with `SIFLI_EPD57_FW=` / `SIFLI_DSI58_FW=`; pass `-` to skip.

#### 56x tick dual path — HCLK / FREQ_SCALING

56x has no 52x-style fixed HRC48/60 tick source: `drv_common.c` defines
`SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT` only for 52x/57x. Without
`BSP_PM_FREQ_SCALING`, SysTick counts HCLK; with it, SysTick counts the tick
clock (LXT/2 = 16 kHz, `LOAD=16`). The firmware configures RCC differently, so
**both must run on real firmware** — this is how 52x found its unconnected
`refclk` and a frame loop 25× too fast.

`sf32lb56-lcd_n16r12n1` is a ramless LCD, and the SDK's `drv_lcd.c` forbids
`BSP_USING_RAMLESS_LCD` and `BSP_PM_FREQ_SCALING` together; with `BSP_USING_PM`
on, the idle thread enters standby, the model does not implement sleep/wake, and
the tick freezes in `sifli_standby_handler`. So use `hello_world` with the tick
branch enabled alone and the PM framework off — what is verified is the tick
clock chain, not PM sleep.

```bash
rm -rf /tmp/tick56-hclk /tmp/tick56-ref
cp -a <SDK>/example/get-started/hello_world/rtt /tmp/tick56-hclk
cp -a <SDK>/example/get-started/hello_world/rtt /tmp/tick56-ref
echo '# CONFIG_BSP_USING_LCD is not set' >> /tmp/tick56-hclk/project/proj.conf
cp /tmp/tick56-hclk/project/proj.conf /tmp/tick56-ref/project/proj.conf
# the ref build enables the tick branch and BTIM1 (needed by HAL_Delay_us; without
# it hal_delay_us_timer_init asserts)
echo 'CONFIG_BSP_USING_BTIM1=y' >> /tmp/tick56-ref/project/proj.conf
sed -i 's/^#endif$/#define BSP_PM_FREQ_SCALING 1\n\n#endif/' \
    /tmp/tick56-ref/project/rtconfig_project.h

source <SDK>/export.sh
for d in /tmp/tick56-hclk /tmp/tick56-ref; do
    (cd "$d/project" && scons --board=sf32lb56-lcd_n16r12n1_hcpu -j8)
done
mkdir -p ~/build-sifli-fw/tick56-hclk ~/build-sifli-fw/tick56-refclk
cp /tmp/tick56-hclk/project/build_*/main.elf ~/build-sifli-fw/tick56-hclk/
cp /tmp/tick56-ref/project/build_*/main.elf ~/build-sifli-fw/tick56-refclk/
```

`verify-sifli.sh` item 13 reads `rt_tick` from the symbol table, once before and
once after 3 seconds of wall clock: both paths should advance about 3000 ticks.
It also uses the `hal_delay_us_timer` symbol to confirm that the ref build really
compiled the FREQ_SCALING branch in. Override paths with
`SIFLI_TICK56_FW_HCLK=` / `SIFLI_TICK56_FW_REFCLK=`.

#### `example_ezip` case — co-engine (EZIP decompression fed straight to EPIC)

Neither example above takes this pairing: `example/hal/ezip` only does
`HAL_EZIP_OUTPUT_AHB`, and every layer in `example/hal/epic` is
`EPIC_COLOR_RGB565` (`src/main.c:109/125/146`). What really reaches
`EPIC_ConfigEzipDec` is the `example_ezip` case in `example/hal_example` —
`fg_img.color_mode = EPIC_COLOR_EZIP` — and it **carries an expected asset and
compares pixel by pixel** (`cmp_data()`), so one wrong pixel fails it.

```bash
cd <SDK>/example/hal_example/project
scons --board=sf32lb52-lcd_a128r16_hcpu -j8
```

This project is a utest container; `main()` just idles and cases are typed on
serial. **stdin must stay open** (use a FIFO; do not let the chardev be removed
on EOF). Note that **its prompt is `msh >`, not `msh />`** — the prompt comes
from `finsh_get_prompt()`, the two firmwares differ, and copying hello_world's
wait will wait forever:

```bash
fifo=$(mktemp -u); log=/tmp/ezip.log; mkfifo "$fifo"; exec 3<>"$fifo"
./qemu-system-arm -M sf32lb52x,ezip-tool=<SDK>/tools/png2ezip/ezip_linux \
    -display none -serial stdio -monitor none \
    -kernel <SDK>/example/hal_example/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf \
    < "$fifo" > "$log" 2>&1 &
# after "msh >" appears (boot takes tens of seconds):
printf 'utest_run example_ezip\r\n' > "$fifo"
```

Expected:

```
[----------] [ testcase ] (example_ezip) started
blending done
check done
blending done
check done
[  PASSED  ] [ result   ] testcase (example_ezip)
[==========] [ utest    ] Total: 1, Fail: 0
```

The case blends twice: the whole 88×88 @(10,5), and the half clipped to 40×50 —
the second run is exactly the window clipping check (`EPIC_CalcDecImgArea`
shrinks the window to the visible part).

**Without `ezip-tool=` this item must fail cleanly** (`Total: 1, Fail: 1`,
exiting within seconds), not hang. EPIC clears the "EZIP running" flag only in
the completion callback, and the callback is only called on END, so reporting an
error for an EPIC-output job would pin the firmware in
`while (epic->coeng_state)`. The model must keep this behaviour; see `DESIGN.md`
§6.5.

#### `single_mode` — co-engine layer **with scaling** (EZIP + `SCALE_RATIO`)

The `example_ezip` case above is 1:1 co-engine. The scaled version is in
`example/rt_device/gpu/single_mode`: `scale_down_demo(multiple, 205, 208)`
(`src/main.c:186`) scales the same EZIP asset by
`scale_x = scale_y = 1024 * multiple` onto `buffer0` (390×450 RGB565), and
`main()` runs 1/2/3× in turn (`src/main.c:547-551`), printing one
`show lcd ...` line after each `drv_epic_blend()` returns — **that line is the
signal that `buffer0` has been drawn**.

```bash
cd <SDK>/example/rt_device/gpu/single_mode/project
scons --board=sf32lb52-lcd_a128r16_hcpu -j8
```

This example does not print a checksum either, so again "read `buffer0` back from
memory and compare". The difficulty is timing: after `show lcd ...` the firmware
immediately calls `lcd_display_update()` and moves on. Start it with
`-gdb tcp::<port> -S`, watch the serial file, and on seeing that line break in
and freeze the vCPU, then read `buffer0` at the symbol address taken from the
ELF. **Do not hard-code the address** — it changes on every rebuild:

```bash
arm-none-eabi-nm -S <SDK>/example/rt_device/gpu/single_mode/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf | grep -w buffer0
# 604ab680 00055b18 b buffer0        (351000 bytes = 390*450*2)
```

```bash
timeout 300 ~/build-sifli/qemu-system-arm -M sf32lb52x,ezip-tool=<SDK>/tools/png2ezip/ezip_linux \
  -device sifli-lcd-panel -display none \
  -serial file:/tmp/scale.log \
  -monitor unix:/tmp/scale-mon.sock,server,nowait \
  -gdb tcp::45505 -S \
  -kernel <SDK>/example/rt_device/gpu/single_mode/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf
```

A gdb RSP client connects to `:45505`: `cont`, then poll `/tmp/scale.log` for the
number of `show lcd ...` lines (the nth line means
`multiple = (n - 1) % 3 + 1`; `main()`'s `while(1)` wraps around). When one
appears, break, and read the 351000 bytes of `buffer0` — **the CPU must be
stopped while reading memory**. To capture the LCD image too, send
`screendump /tmp/scale.ppm` (through the monitor socket); **at 390 pixels wide
the PPM stride is 1172, not 1170**.

Expected (**non-black** bounding box; coordinates are absolute positions inside
`buffer0`):

| multiple | bbox | Meaning |
|---|---|---|
| 1 | (92,121) 205×208 | unscaled, pasted 1:1 (the co-engine untransformed path; **the registers cannot tell you this case**, see below) |
| 2 | (143,173) 103×104 | the whole 205×208 scaled by 2× |
| 3 | (160,191) 69×69 | the whole 205×208 scaled by 3× (`BR` rounded to 69×69 by the HAL, vertical phase offset by 1 row from `SCALE_INIT_CFG2` = 0x1fffe) |

Pixel-by-pixel method: run the same `ezip_linux` on the host to decode the asset
(the container header gives width and height, see `DESIGN.md` §6.3), then derive
sample points from the registers — `buffer0` at the layer's `TL + (x, y)` should
equal the asset at
`((SCALE_INIT_X + x*SCALE_RATIO_H) >> 16, (SCALE_INIT_Y + y*SCALE_RATIO_V) >> 16)`.
Read the register values from `0x50007020` at the frozen moment (TL/BR;
`0x5000703c`/`:40` are `SCALE_RATIO_H/V`; `0x50007114`/`:118` are
`SCALE_INIT_CFG1/2`).

**The `multiple = 1` case cannot be judged from the registers.** On the
untransformed co-engine path the HAL does not touch the VL registers, so when m1
is frozen they read back **leftovers from the previous job** (whole canvas, not
this job's values); only m2/m3 are self-consistent (`EXTENTS`' max_col/max_line =
204/207, matching the 205×208 asset). So m1 is judged by content only: bounding
box (92,121) 205×208, pixel-identical to the asset decoded on the spot
(42640/42640). A negative control is meaningless for this case — it is "paste
1:1" by definition.

#### `single_mode` — **memory layer** with scaling (RGB565 + `SCALE_RATIO`)

The section above scales the co-engine path (source is the EZIP-decoded frame).
A source that is an **ordinary memory layer** takes another code path, also
present in `single_mode`: `scale_memory_demo(multiple)` (`src/main.c:243`) scales
a 270×270 RGB565 bitmap `mask_2_data` by `scale_x = scale_y = 1024 * multiple`
onto `buffer0`, and `main()` runs 2× and 3× (`src/main.c:602-604`), printing one
`scale_mem start--- N` line after each `drv_epic_blend()` returns — **that line
is the signal that `buffer0` has been drawn**.

Same firmware, same ELF, so the symbol addresses (`nm -S` for `buffer0` and
`mask_2_data`) and the way the machine is started are exactly as in the previous
section; only the marker changes to `scale_mem start--- N`. `mask_2_data` must
also be read from guest memory — it is in PSRAM's `.data`, copied from flash by
startup after boot, and **reading it right after reset gives zeros**.

One captured run (`VL_EXTENTS`' max_col/max_line are both 269; the source is
270×270):

| multiple | `VL_TL_POS` | Box | `SCALE_RATIO_H/V` | `SCALE_INIT_CFG1/2` | Non-black inside box |
|---|---|---|---|---|---|
| 2 | (128,158) | 135×135 | 0x20000 | 0x10000 / 0x10000 | 7305 |
| 3 | (150,180) | 90×90 | 0x30000 | 0x0 / 0x0 | 3249 |

This table is only an **order-of-magnitude** reference, not an assertion: in
particular do not hard-code the `SCALE_INIT` columns — the HAL computes them
from phase, and they can differ depending on capture timing. What is stable is
`SCALE_RATIO` (2×/3×), the box size and the "non-black inside box" count. The
criterion does not compare against these constants either; it always derives
from the registers at the frozen moment — constants in assertions would keep
"passing" even after the model changes how it uses the registers.

The pixel-by-pixel method is as above (derive sample points from the registers),
with the source swapped for `mask_2_data`. **This case must look at the
"non-black inside box" number**: most of the canvas is black, and feeding m3's
frame with m2's registers still gives 0.9590 for the whole frame, close to the
0.97 threshold, while non-black inside the box drops immediately to 0.0311. The
whole-frame number only proves the outside is really black. The negative control
(paste 1:1) measures 0.3866 / 0.4873.

#### `example/rt_driver` — the whole display chain

The items above each pin one link; this one runs the whole **display** chain: HAL
readback → driver recognises the panel → PSRAM placement → LCDC frame output.
How to run it is in ③ below (it is the firmware that needs SDL); this section
records **the answers**.

```bash
cd <SDK>/example/rt_driver/project
scons --board=sf32lb52-lcd_a128r16_hcpu -j8
```

Three serial lines, each pinning an independent link (`\r\n` omitted):

```
CO5300_ReadID 0x331100
Lcd info w:390, h450, bits_per_pixel 16, draw_align:2
Fill framebuffer addr=0x60400000, w=390, h=450, size=351000(Bytes)
```

| Line | Proves | Source |
|---|---|---|
| `CO5300_ReadID 0x331100` | LCDC readback path works + the panel is really attached | `co5300.c:295` |
| `Lcd info w:390, h450, …` | the driver recognised the panel | `rt_driver/src/main.c:330` |
| `Fill framebuffer addr=0x…` | PSRAM is mapped right and the firmware is refreshing | `main.c:353` |

Two easy misreads:

- **`h450` has no colon** — that is the firmware's own format string (`"h%d"`),
  not a typo on your side.
- **`size=351000` = 390 × 450 × 2** (RGB565). The comment at `main.c:286`
  saying "PSRAM boards use RGB888" is **stale**; both `#ifdef` branches'
  `#define`s are actually RGB565 — do not trust the comment, read
  `FB_PIXEL_BYTES`.
- `addr` is fixed at **link time** and varies with board and link script
  (dpi-hdk lands at `0x62040000`, a128r16 at `0x60400000`); as long as it is in
  the PSRAM range (`0x60000000`–`0x63000000`) it is fine. Check it from the ELF:
  `arm-none-eabi-nm <elf> | grep framebuffer`.

After that, `Fill framebuffer` repeats **every 3 seconds**, and `__main loop__`
appears **every 5 seconds** (the main loop's liveness signal). Those two periods
are the timebase criterion; see `DESIGN.md` §3. With a broken tick the frame
period stretches to tens of seconds.

The screen changes the whole frame and cycles through seven frames
(`main.c:354-361`), and the order is part of the answer:

| Frame | Picture |
|---|---|
| 0 | 8-segment horizontal colour-bar gradient |
| 1 | vertical grey gradient |
| 2–6 | solid red → green → blue → white → black |

With no window, use `screendump` for evidence (the last two rows of ③'s
diagnostic table correspond to GTIMR and the tick clock). **Note that the PPM
stride is not `width × 3`**: at 390 pixels it is 1172 — see §5; decoding it as
1170 is misaligned from the second row on.

Capture one full cycle: one shot every 1.5 seconds, 16 in a row, exactly covering
7 frames × 3 seconds = 21 seconds. **The criterion is the order** (0→6 then back
to 0), not what any single shot looks like — with a broken tick the frame period
stretches past 70 seconds, 1.5-second sampling cannot keep up, and the sampled
order is scrambled. Incidentally, two shots per frame is a natural result of that
sampling, not the picture flickering.

### ③ Looking at the picture

**`-device sifli-lcd-panel` is required**, otherwise LCDC does not know how big
to draw and the driver does not recognise the panel (the firmware prints
`unknow lcd!`, and the screen is black but nothing crashes):

```bash
~/build-sifli/qemu-system-arm -M sf32lb52x -device sifli-lcd-panel -display sdl \
    -serial stdio \
    -kernel <SDK>/example/rt_driver/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf
```

In WSL, `DISPLAY=:0` is provided by WSLg with no extra configuration. Changing
the panel is changing the command line, not QEMU:

```bash
-device sifli-lcd-panel,id=0x60834200,width=480,height=272
```

#### hal/epic also sends to the screen, by a different path

`example/hal/epic` hands `buffer2` to `lcd_display_update()` after blending. It
does not arrive at `draw_rect` above but at `draw_rect_async` — that SDK function
does not touch LCDC directly; it posts an `LCD_MSG_DRAW_RECT_ASYNC` message to
the LCD task's queue (`drv_lcd.c:1824`), which the task handles later. So it
also exercises rt-thread's task/message-queue layer, not just registers.

```bash
cd <SDK>/example/hal/epic/project
scons --board=sf32lb52-lcd_a128r16_hcpu -j8

~/build-sifli/qemu-system-arm -M sf32lb52x -device sifli-lcd-panel -display sdl \
    -serial stdio \
    -kernel <SDK>/example/hal/epic/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf
```

The window shows a still picture (`main()` blends once, then idle-loops
`while(1) rt_thread_mdelay(1000)`); serial first shows `HAL_EPIC_Init ok`, then
one `draw_rect_async called` per screen update. **Look at the overlap first**:
the region where foreground blue x=[50,199] y=[50,149] meets background red
x=[100,249] y=[100,199], i.e. x=[100,199] y=[100,149], should be a **dark
purple**, neither pure blue nor pure red. Only when the three regions differ is
the layer placement and blend order right; the sample values are in ②'s table.
Whether the pixels are right is still checked automatically by item 11; what is
observed here is whether it can send the picture out at all.

If the rt_driver line above shows no picture, check in this order: does
`screendump` have content under `-display none` (item 8 automates this) → does
serial show `CO5300_ReadID 0x331100` → does it show
`Fill framebuffer addr=`. The three correspond to the readback path, whether
`-device` was given, and whether the firmware is really refreshing. (hal/epic's
serial output is the other set of lines, above.)

There are two more **LCD-unrelated** failures whose symptoms appear on the
screen, with not one LCDC/QSPI error under `-d guest_errors`:

| Symptom | Cause |
|---|---|
| serial stops at `msh />`, not a `__main loop__` line, screenshots all black | `HAL_GetTick()` is frozen — GTIMR is not a free counter, and every HAL timeout becomes an infinite loop |
| all three lines appear and the screen really changes frames, but **absurdly slowly** | SysTick's clock source is wrong — the tick clock is not connected to `refclk`, or the frequency was not published with `clock_update_hz()` |

Both are in `DESIGN.md` §3. These and the previous two are all **silent
failures**: the firmware does not crash and the refresh thread does not stall;
the screen is just wrong — so those three lines must be checked explicitly and
"no error" is not a pass.

### ④ Code style

```bash
cd ~/code/sifli-qemu
perl scripts/checkpatch.pl --no-tree --file $PWD/hw/arm/sifli-sf32lb52x.c
perl scripts/checkpatch.pl --no-tree --file $PWD/include/hw/arm/sf32lb52x.h
```

Each should end with:

```
... has no obvious style problems and is ready for submission.
```

`--no-tree` is required — this is not a kernel tree, and without it
`top_of_kernel_tree` stops you.

**The filename must be an absolute path (or any path containing `/hw/`).**
checkpatch has rules matching on `$realfile`, for example

```perl
if ($realfile =~ /.*\/hw\/.*/ && $line =~ /\bqemu_bh_new(_guarded)?\s*\(/) {
    ERROR("use aio_bh_new_guarded() instead of qemu_bh_new*() ...");
}
```

The relative path `hw/dma/sifli-dma.c` does **not** contain `/hw/` (it starts
with `hw/`, with no slash before it), so the rule never fires and the report is
0 errors — **a false pass**; checking `qemu_bh_new()` through a relative path
misses it.

`verify-sifli.sh` item 3 has been changed to pass absolute paths.

**The two most common messages**:
- `ERROR: New file '...' requires 'SPDX-License-Identifier'` — new `.c`/`.h` files
  must have an SPDX header
- `WARNING: Block comments use a leading /* on a separate line` — QEMU requires
  the `/*` and `*/` of a multi-line block comment to be **on their own lines**
  (not `/* text… */`)

**Do not use the SDK's `_Pos`/`_Msk` naming for register masks.** The SDK headers
look like this:

```c
#define EPIC_L0_CFG_ALPHA_Pos   5
#define EPIC_L0_CFG_ALPHA_Msk   (0xff << 5)
```

Names such as `ALPHA_Pos` are treated as **type names** by checkpatch — its
`$typeTypedefs` includes a CamelCase heuristic
`[A-Z][A-Z\d_]*[a-z][A-Za-z\d_]*` (an uppercase run followed by a lowercase
letter), which is exactly what SDK names look like. As a result
`(cfg >> EPIC_L0_CFG_ALPHA_Pos) & 0xff` is read as "a type followed by `&`":

```
ERROR: space prohibited after that '&' (ctx:WxW)
```

**It is a false positive, and only in this one form**: checkpatch's `)` pops
`@av_paren_type`, but **only resets `$type` when the popped value is not `'_'`**,
so the last token inside the parentheses decides the type test outside them.
QEMU's own macros are all uppercase and never hit it.

Following the SDK's shift-mask convention avoids it — `_Msk` is defined
**already shifted**:

```c
#define EPIC_L0_CFG_ALPHA_Pos   5
#define EPIC_L0_CFG_ALPHA_Msk   (0xffu << 5)
/* always extract as (v & Msk) >> Pos */
```

`Msk` starts with an uppercase `M` but is not "uppercase run + lowercase", so it
does not trigger the heuristic. Both forms produce the same result, and the SDK
headers already follow this convention.

### ⑤ Properties take effect

```bash
# default 0x10000000: the verification board copies code into MPI1 PSRAM and executes from the CBUS view
./qemu-system-arm -M sf32lb52x -nographic -kernel <a128r16 fw.elf>
# MPI2 NOR boot (n16r8): code links at 0x12020000, MPI1 is still PSRAM
./qemu-system-arm -M sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x800000 \
    -nographic -kernel <n16r8 fw.elf>
./qemu-system-arm -M sf32lb52x,flash-size=0x800000 -nographic -kernel <fw.elf>
# when MPI1 is NOR (read-only XIP) rather than the verification board's PSRAM
./qemu-system-arm -M sf32lb52x,mpi1-psram=off -nographic -kernel <fw.elf>
```

The n16r8 path was verified with the SDK's
`example/get-started/hello_world/rtt` (built for `sf32lb52-lcd_n16r8`): serial
prints `Hello world3!` and reaches `msh />`. It is verify item 9b, and the
firmware path is set by `SIFLI_N16R8_FW` (defaulting to a build directory under
`~/code/sifli-sdk`).

### ⑥ Commit integrity

```bash
cd ~/code/sifli-qemu
git ls-files --eol hw/arm/Kconfig hw/arm/meson.build   # expect i/lf w/lf
git diff --stat                                        # only your own changes should remain
git log -1 --format="%h  %an <%ae>"
git log -1 --format=%B | grep -E "^(Signed-off-by|Co-Authored-By)"
```

The `Signed-off-by:` email **must match the author**, otherwise CI's `check-dco`
fails outright.

### ⑦ Whole-device watch regression (lvgl/watch)

PR #1's acceptance target is `example/multimedia/lvgl/watch` (LVGL v8): freetype
fonts, EZIP palettes, EPIC layer transforms and scaling, the LCDC frame path and
touch in one run. The same **source-unmodified** firmware must boot to the main
menu and finish its transition animation on all four machines, and
`notes/verify-sifli.sh`'s `[19]` is the automatic entry for all four series.

Per the user's 2026-12-06 instruction, all four series use LCD boards:

| Series | Board (`scons --board=..._hcpu`) | Build directory |
|---|---|---|
| 52x | `sf32lb52-lcd_n16r8` | `build_sf32lb52-lcd_n16r8_hcpu` |
| 56x | `sf32lb56-lcd_n16r12n1` | `build_sf32lb56-lcd_n16r12n1_hcpu` |
| 57x | `sf32lb57-dpi-hdk_n16r8_qspi` | `build_sf32lb57-dpi-hdk_n16r8_qspi_hcpu` |
| 58x | `sf32lb58-lcd_n16r32n1_qspi` | `build_sf32lb58-lcd_n16r32n1_qspi_hcpu` |

52x/57x/58x are QSPI CO5300 (390×450) and need `-device sifli-lcd-panel`; 56x is
a 1024×600 HTM_H070A20 RGB panel and goes through ramless
(`BSP_USING_RAMLESS_LCD`), so **do not** attach the QSPI panel device; its
screendump is 1024×600.

The four firmware paths are overridden with `SIFLI_WATCH52_FW` / `...56...` /
`...57...` / `...58...`; a missing one SKIPs only that series. 58x uses the
board-default dual-core firmware and also needs the same build's
`acpu/output/acpu.bin`; the ACPU model is in `DESIGN.md` §12.10.

#### Build

```bash
cd ~/code/sifli-sdk && source ./export.sh
cd example/multimedia/lvgl/watch/project
scons --board=sf32lb52-lcd_n16r8_hcpu -j8
scons --board=sf32lb56-lcd_n16r12n1_hcpu -j8
scons --board=sf32lb57-dpi-hdk_n16r8_qspi_hcpu -j8
scons --board=sf32lb58-lcd_n16r32n1_qspi_hcpu -j8
```

All four build directories existed on 2026-12-07; rebuild once before verifying
rather than using old artifacts. QEMU only recognises `$HOME/build-sifli`; do not
use the repo's `build/` or `dist/bin/`.

#### Run commands

Common: `E=$HOME/code/sifli-sdk/tools/png2ezip/ezip_linux`, `-display none`,
`-serial file:...`, `-monitor unix:...,server=on,wait=off`.

52x:

```bash
B=~/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb52-lcd_n16r8_hcpu
~/build-sifli/qemu-system-arm \
  -M "sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x800000,ezip-tool=$E" \
  -device sifli-lcd-panel -display none \
  -serial file:/tmp/w52.log -monitor unix:/tmp/w52.sock,server=on,wait=off \
  -device loader,file=$B/output/main.hcpu_flash2_img.bin,addr=0x12320000 \
  -device loader,file=$B/output/main.hcpu_flash2_font.bin,addr=0x12420000 \
  -kernel $B/output/main.app.bin
```

Criteria: serial shows `Trans-anim finish`; screendump 390×450, line stride 1172
(4-byte aligned), measured 527415 bytes and 64866 non-black pixels. The manual
52x run below measured 64867; the difference of one pixel comes from the
capture timing at the end of the transition, **so do not treat the non-black
pixel count as a hard criterion**.

56x / 57x / 58x:

```bash
# 56x: the board ptab is PSRAM1 8 MB + PSRAM2 4 MB (0x60800000), and the machine
# defaults to only 8 MB; without growing it, .RW_PSRAM2 has nowhere to land. The
# panel goes through ramless, so do not attach a panel device.
-M "sf32lb56x,psram-size=0xc00000,ezip-tool=$E" \
  -kernel .../build_sf32lb56-lcd_n16r12n1_hcpu/output/main.bin

-M "sf32lb57x,ezip-tool=$E" -device sifli-lcd-panel \
  -kernel .../build_sf32lb57-dpi-hdk_n16r8_qspi_hcpu/main.elf

# 58x's default (dual-core) firmware needs the same build's ACPU image in RAM6;
# without it the ACPU fetches vectors from empty RAM. Details in DESIGN.md §12.10.
-M "sf32lb58x,ezip-tool=$E" -device sifli-lcd-panel \
  -device loader,file=.../build_sf32lb58-lcd_n16r32n1_qspi_hcpu/acpu/output/acpu.bin,addr=0x20200000 \
  -kernel .../build_sf32lb58-lcd_n16r32n1_qspi_hcpu/output/main.bin
```

56x gives the same result with `main.elf` or `output/main.bin` (both tried).

#### Manual 52x PR acceptance (lchspi-ulp / n16r8)

The PR description uses `sf32lb52-lchspi-ulp_hcpu`, and also builds the n16r8
board:

```bash
cd ~/code/sifli-sdk && source ./export.sh
cd example/multimedia/lvgl/watch/project
scons --board=sf32lb52-lchspi-ulp_hcpu -j8
scons --board=sf32lb52-lcd_n16r8_hcpu -j8
```

The two boards' flash layouts differ: lchspi-ulp has a single `main.bin` at
`0x12020000`; n16r8 splits into `output/main.app.bin` (`0x12020000`) and flash2's
`main.hcpu_flash2_img.bin` (`0x12320000`), `main.hcpu_flash2_font.bin`
(`0x12420000`), the latter two preloaded with `-device loader`. How to run
(lchspi-ulp as the example):

```bash
B=~/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb52-lchspi-ulp_hcpu
~/build-sifli/qemu-system-arm \
  -M "sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x800000,ezip-tool=$E" \
  -device ft6146,id=touch,bus=i2c1,irqchip=gpio1,irq-pin=41 \
  -device sifli-lcd-panel -display none \
  -serial file:/tmp/watch.log -monitor unix:/tmp/watch.sock,server=on,wait=off \
  -kernel $B/main.bin
```

Wait for `Trans-anim finish` on serial, then send `screendump /tmp/watch.ppm` to
the monitor socket. Each PPM row is 4-byte aligned (390 pixels = 1170 bytes,
stride 1172); reading it as 3 bytes per pixel is misaligned.

Criteria and result: the main menu appears (clock, mail, weather and alarm icons
plus large Chinese text), serial has no assert/panic, and the freetype fonts and
0x13 palette icons are correct; `-device ft6146`'s coordinates follow the board
wiring (lchspi-ulp is i2c1/PA41), and without it the touch driver prints
`bus err:1, xfer:0/2 ... reset and send 9 clks` and continues (NACK fails at the
address phase), without affecting display. The two boards' screenshots are
byte-identical (64867 non-black pixels, 0 pixels different). The PR's "0.84%
different from the real board" needs a real-board screenshot; there is no local
reference image, so it cannot be reproduced here.

lchspi-ulp's AW32001 charger is on i2c2 and is not modelled. The I2C model
reports only `BED`, not `TE`, on an address NACK (`DESIGN.md` §10.1), the
firmware immediately takes the error path and continues, so **no device needs to
be attached**. This board boots to the main menu in about 4.5 seconds, comparable
to n16r8's 3–6 seconds.

#### State (2026-12-07): all four series reach `Trans-anim finish`

**52x.** Passes. Screendump 390×450 (527415 bytes), non-black pixels between 64k
and 66k, varying with capture timing.

**56x.** Two root causes, both model gaps:

1. `FT_Init_FreeType` returns -1. The SDK's prebuilt `libTiny_font_gcc.a` reads
   `0x4000b000+4` (HPSYS_CFG.IDR) and `0x5000b000+4` at `FT_Init_FreeType`, masks
   with `0xfff00000` and compares against `0xc2000000`, returning -1 on a
   mismatch. 56x's IDR reset value used to be only `0x00000707`, with SID (bits
   31:24) = 0; changing it to `0xc2000707`, as on 52x/57x/58x, made font
   initialisation pass.
2. Then it stalled in `partial_done_cb`. 56x's 1024-wide DPI_AUX mode occupies
   EXTDMA, and `drv_lcd_fb.c` clears `use_extdma` when
   `LCD_HOR_RES_MAX`(1024) > `LCDC_DPI_MAX_WIDTH`(512), so a full-frame
   continuous flush takes the AES bypass copy (`drv_aes_copy_async`), whose
   completion callback depends on `AES_IRQn` (67). The 56x machine had no AES
   device, so the copy never completed. Adding `TYPE_SIFLI_AES` (base
   `0x4000d000`, IRQ 67) got past the transition.

Acceptance: serial reaches `Trans-anim finish`; screendump 1024×600, 1843216
bytes, about 250k non-black pixels; no panel device attached (ramless DPI).

**57x.** The root cause was not LCDC EOF but the AES flush copy not completing
(57x has no EXTDMA, and `drv_lcd_fb.c` takes the AES bypass too). After adding
the `sifli-aes` model it passed `partial_done_cb` and reached `Trans-anim
finish`. Screendump 390×450, within the RGB444 quantisation tolerance of the 52x
reference pixel by pixel.

**58x.** Single-core (a temporary `CONFIG_DRV_EPIC_NEW_API_SINGLE_CORE=y` build)
passes: serial reaches `Trans-anim finish`, screendump 390×450, layout identical
to 52x and colours within RGB444 quantisation.

Three model gaps:

1. Modelling EXTDMA only as a compression engine is not enough: `drv_lcd_fb.c`
   also uses it for ordinary memcpy (`EXT_DMA_START_ASYNC`), completing through
   EXTDMA's interrupt (77); the ramless device needs a second IRQ line and
   `CNDTR` reaching zero.
2. The LVGL framebuffer is compressed: `CMPRSR` gives width/group count and
   `CMPRNDTR` counts 32-bit words; each 390-pixel row compresses to 588 bytes
   (RGB444, four pixels in six bytes). LCDC decompresses in the same format when
   `LAYER0_DECOMP` is on.
3. 58x's EPIC has no `COENG_CFG`: each layer declares its pixels come from EZIP
   with `CFG.EZIP_EN` (bit31), and `MISC_CFG.EZIP_SEL` selects the decoder. The
   model only knew 52x/56x/57x's global `COENG_CFG`, read the EZIP compressed
   stream as ARGB8888, and the icon and text areas were therefore noise.

The board-default `DUAL_CORE_HCPU` build also runs end to end: RAM6–9,
`RSTR2.ACPU` release, MAILBOX1, and EPIC/EZIP interrupt fan-out are all in the
`sf32lb58x` machine; the module checks qtest `[19f]`/`[19g]`/`[19h]` and verify
`[8c]` pass; the default dual-core watch reaches `Trans-anim finish`, with a
screenshot pixel-identical to single-core 58x. The last gap fixed here was that
EZIP's completion interrupt went only to HCPU: a render list with a co-engine
layer returned early from the EPIC callback, and ACPU could not receive that
interrupt. All four series now run automatically under `verify-sifli.sh`'s
`[19]`; the ACPU design is in `DESIGN.md` §12.10.

#### Design choices and results

**D1 (57x/56x) LCD framebuffer completion path**: model the copy engine and its
completion interrupt as hardware, rather than faking `EVENT_WRITE_DONE` in the
machine. Result: 57x's flush does not use LCDC EOF but `drv_lcd_fb.c`'s AES
bypass copy; 56x's full-frame flush also uses AES (the EXTDMA branch is not
compiled into that build). Both series pass `partial_done_cb` through
`sifli-aes`'s DONE interrupt. 56x's ramless PTC/DPI is still the drawing path and
was not bypassed.

**D2 (56x) ramless write path**: `FT_Init_FreeType: -1` has nothing to do with
the heap or write path; the prebuilt font library reads HPSYS_CFG.IDR's SID bits.
Fixing IDR's reset value is enough. Only after fonts worked did the second gap
(AES copy) appear; see D1. The earlier assumption "the write path steps on FT's
heap" was falsified.

**D3 (58x) ACPU**: the single-core build unblocked the UI path first, and
acceptance returned to the board-default `DUAL_CORE_HCPU` build. ACPU's second
M33, RAM6–9, Mailbox/IPC, and EPIC/EZIP interrupt fan-out are modelled as
described in `DESIGN.md` §12.10; the default dual-core watch reaches `Trans-anim
finish`. EZIP's fan-out was the last gap found during bring-up: its completion
callback releases ACPU's render semaphore, and a line going only to HCPU hangs
in `wait_hw_done()`.

**D4 (verification item)**: `verify-sifli.sh`'s `[19]` is the automatic entry for
all four series. The four firmware paths are overridden with `SIFLI_WATCH52_FW` /
`...56...` / `...57...` / `...58...`; a missing one SKIPs only that series.
Assertions: serial `Trans-anim finish`, no assert/panic, screendump dimensions
and a non-black pixel floor, and exact colours in several solid regions;
the capture happens 1 second after the marker, when the transition has ended.
52x/57x/58x share 390×450 sample points; 56x's ramless panel has its own. 58x
uses the default dual-core firmware and also needs `acpu/output/acpu.bin`.

**D5 (automation)**: every model gap found during bring-up has an independent
check in qtest or verify, not a human looking at a watch screenshot: 56x IDR's
SID in qtest `[19d]`; 56x's LCDC variant and decompression path in verify `[8b]`
(both 56x and 58x machines run it); AES bypass completion and W1C in qtest
`[19c]` (56x) / `[57-6]` (57x), with 56x's real flush additionally covered
end-to-end by `[12]`; EXTDMA's compressed copy, ordinary memcpy and interrupt in
qtest `[19b]` (56x) and `[19e]` (58x's mapping and IRQ wiring); 58x's per-layer
`CFG.EZIP_EN` in qtest `[18b]` (with no frame the layer must be skipped, not fall
back to reading SRC); ACPU's RAM6–9 and mailbox direction/mask in qtest
`[19f]`/`[19g]`, EZIP's two interrupt lines in `[19h]`; the second core starting,
and EPIC IRQ 62, EZIP IRQ 89 and mailbox IRQ 78 reaching its NVIC, in verify
`[8c]`. All of these were mutation-tested. `[19]` is now in `verify-sifli.sh` and
passed twice in a row on 2026-12-07 with all four board-default firmwares; it was
itself mutation-tested: removing EZIP's ACPU output makes 58x stop producing the
marker, and swapping LCDC decompression's R/B turns 58x's red sample blue. 56x's
sample points do not go through `LAYER0_DECOMP` (that series' watch uses ramless
RGB565); the decompression channel is covered by `[8b]`'s blended frame.

#### How to start a new session

1. Read `AGENTS.md`, `DESIGN.md` §9 (LCDC/EPIC) and §12 (cross-series
   differences), and this section.
2. Rebuild the four firmware images, and reproduce 52x/56x/57x and 58x
   dual-core passing with the commands above.
3. Run `verify-sifli.sh`'s `[19]`; when changing the model, do one mutation (for
   example remove the mailbox ITR's ISR set or EZIP's ACPU output) to confirm the
   check fails.

#### Do not

- Do not commit a `[19]` that SKIPs or fails every 56x/57x/58x series just to
  "have a check".
- Do not modify SDK sources; when a Kconfig/board configuration change is
  needed, get the user's decision first and state in the document whether it is a
  configuration deviation or a model gap.
- Do not verify with the repo's `build/`, `dist/bin/`, or accept the
  `qemu_cortex_m33` stub.
- Do not turn non-black pixel counts such as 64866/64867 into hard assertions;
  capture timing at the end of the transition differs by one pixel. Use
  dimensions, markers and stable sample points.

## 3. Everything in one command

Each item above is a check in `notes/verify-sifli.sh`:

```bash
bash notes/verify-sifli.sh                       # all 22 items, default firmware
SIFLI_VERIFY_SCOPE=no-firmware bash notes/verify-sifli.sh   # items 1-8c only
SIFLI_REAL_FW=/path/to/main.elf bash notes/verify-sifli.sh   # different firmware
SIFLI_REAL_FW=- bash notes/verify-sifli.sh       # skip item 9
```

`SIFLI_VERIFY_SCOPE` is `all` (default) or `no-firmware`. The second runs only
the ten items that need no SDK. That is what lets CI check the artifact the
same job just built; a local run still points `SIFLI_QEMU_BUILD` at
`~/build-sifli`, as the Do-not above requires. The subset is not a substitute
for the full run — items 9–19 are the acceptance items.

`SIFLI_VERIFY_BINARIES` (default `qemu-system-arm qemu-system-aarch64`) lists
the binaries items 1 and 2 look for. The distributable carries only the 32-bit
target, so CI sets it to `qemu-system-arm`; a source-tree build should run both.

`SIFLI_VERSION` (default: the `SIFLI_VERSION` file) is the fork version item 1
expects in `--version`; when overriding it for a build, pass the same value to
the verify run.

Item 5 checks `Signed-off-by` against the author. With no base it checks only
`HEAD`; with a range it checks every non-merge commit in it, which is what a
multi-commit PR needs:

```bash
SIFLI_VERIFY_BASE=origin/sifli-10.2 SIFLI_VERIFY_HEAD=HEAD \
    bash notes/verify-sifli.sh
```

CI passes the PR's real base and head SHAs, so a rebase-only PR (no merge
commit of its own) still has every commit that will land checked. A base of all
zeros — the first push of a branch — falls back to the head commit, and so does
a base no longer in the clone (a force push); the script prints a note for the
latter. A range holding only merge commits SKIPs, since there is nothing to
sign off.

Items 10 and 11 each need one example firmware; if the path is wrong, override
with `SIFLI_EZIP_FW=` / `SIFLI_EPIC_FW=` (`SIFLI_EZIP_TOOL=` names the host's
`ezip_linux`); item 12 needs the 56x EPIC firmware, overridden with
`SIFLI_EPIC56_FW=`; items 15 and 16 need the 57x/58x EPIC firmware, overridden
with `SIFLI_EPIC57_FW=` / `SIFLI_EPIC58_FW=`; items 17 and 18 need the 57x EPD
and 58x DSI firmware, overridden with `SIFLI_EPD57_FW=` / `SIFLI_DSI58_FW=`;
item 13 needs the two 56x tick firmware images, overridden with
`SIFLI_TICK56_FW_HCLK=` / `SIFLI_TICK56_FW_REFCLK=`; item 14 (touch) needs the
rt_driver firmware, overridden with `SIFLI_RTDRV_FW=`. Item 19 needs the four
lvgl/watch firmware images, overridden with `SIFLI_WATCH52_FW` / `...56...` /
`...57...` / `...58...` (52x's two flash2 images sit next to the main firmware;
58x also needs the same build's `acpu/output/acpu.bin`, separately overridable
with `SIFLI_WATCH58_ACPU_FW=`). A missing firmware or tool SKIPs the whole item
rather than pretending success; `[19]` is the only item that SKIPs per series.

`verify-sifli.sh` is the umbrella: items 1–8c are model and build checks, items
9–19 are real-board firmware. Two more scripts specialise, with the same
convention (exit 0 when all pass; missing assets `[SKIP]` is not a failure):

| Script | Sections | What it covers |
|---|---|---|
| `notes/qtest-sifli.sh` | 374 | writes registers with human-chosen values and checks the model's **read/write paths**. Needs no SDK and runs in CI |
| `notes/realboard/run.sh` | 3 scenarios | real-board firmware, checking that **the registers the HAL computes itself** are right. See §2② |

```bash
SIFLI_QEMU_BUILD=~/build-sifli bash notes/qtest-sifli.sh      # all series
SIFLI_QEMU_BUILD=~/build-sifli bash notes/qtest-sifli.sh 57x  # 57x only
bash notes/realboard/run.sh
```

`qtest-sifli.sh` groups by machine: `52x` (including the cross-series EPIC
comparison), `56x`, `57x`, `58x`, `all` (default). Per-series counts are 52x 201,
56x 81, 57x 32, 58x 68; the 52x/56x counts include the eight cross-series
comparison items, which `all` runs only once, totalling 374. An unrecognised
argument exits 2.

The full qtest suite takes about 5 seconds. QEMU's qtest session ignores `quit`:
the process does not exit after the commands finish. The script counts "one `OK`
reply per command sent", and once all replies are in it SIGKILLs the process
(SIGTERM takes 25 seconds to exit a session with an ezip-tool). `SIFLI_QTEST_TIMEOUT` /
`SIFLI_QTEST_TOOL_TIMEOUT` (default 1/30 seconds) are only the backstop for a
hung model; do not change them back to 30/90 seconds.

Twenty-two checks, exit code 0 when all pass, directly usable in CI. Ten need
nothing but the build; the other twelve need SDK-built firmware. That line is
what `SIFLI_VERIFY_SCOPE` selects between (§3).

**Items 1–8c — no firmware:**

| # | Check | Nature |
|---|---|---|
| 1 | the configured binaries are built and each `--version` first line is exactly `QEMU emulator version <VERSION> (sifli-qemu-<SIFLI_VERSION>)` (`SIFLI_VERIFY_BINARIES`, both by default); both build scripts also refuse a blank `SIFLI_VERSION`, run from a scratch copy | |
| 2 | `-M help` shows sf32lb52x, sf32lb56x, sf32lb57x and sf32lb58x in every configured binary; 56x rejects `flash-base=0x10000000`; 52x rejects a flash outside MPI1 combined with `mpi1-psram=off`, flash pushing into MPI1, the SBUS alias pushing into PSRAM, and a base outside PSRAM's CBUS view, and verifies MPI2 NOR and MPI1 PSRAM mapping together; 57x rejects a `flash-base` pushing into either PSRAM; 58x rejects an `exec-base` outside PSRAM1 and a flash overlapping either PSRAM view, verifies `-kernel` reads the same data through both views, and pins I2C4's IRQ=115 against the SDK | |
| 3 | checkpatch 0 errors 0 warnings | |
| 4 | working tree line endings are LF (not CRLF) | |
| 5 | every commit in `SIFLI_VERIFY_BASE..SIFLI_VERIFY_HEAD` carries a `Signed-off-by` matching its author (the head commit alone when no base is given) | |
| 6 | peripheral regions are all mapped and registers read back correctly | structural |
| 7 | peripheral write paths (qtest, grouped by series) | structural |
| 8 | the picture really goes out (write framebuffer + decode screendump pixels) | structural |
| 8b | 56x/58x compressed layers (LAYER0_DECOMP) decode to the right colours | structural |
| 8c | 58x ACPU starts from RAM6; EPIC, EZIP and mailbox interrupts enter its NVIC | structural |

**Items 9–19 — SDK firmware:**

| # | Check | Nature |
|---|---|---|
| **9** | **real-board firmware reaches `main()` and the msh prompt** | **true acceptance** |
| **9b** | **n16r8 firmware (code in MPI2 NOR) likewise reaches `main()` and msh** | **true acceptance** |
| 10 | the EZIP example's four decodes match the assets byte for byte | result correctness |
| 11 | the EPIC example's blended pixels are right | result correctness |
| 12 | 56x EPIC example: the ramless DPI frame reaches the screen, pixels right | result correctness |
| 13 | 56x real firmware, both tick paths (HCLK / FREQ_SCALING), about 3000 ticks in 3 s | result correctness |
| 14 | rt_driver example: an injected touch reports coordinates through **GPIO1 → NVIC 84 → ISR** | result correctness |
| **15** | **57x EPIC firmware: boots after BT_MAC/EFUSE/MPI calibration, recognises the panel and draws** | **true acceptance** |
| **16** | **58x EPIC firmware: fetches vectors from PSRAM1, recognises the panel and draws** | **true acceptance** |
| **17** | **57x EPD firmware: TCON geometry, L8 greys and one-tick-late EOF reach the screen** | **true acceptance** |
| **18** | **58x DSI firmware: DSI PHY comes up, DPI_IF_CONF4 geometry and frames reach the screen** | **true acceptance** |
| **19** | **lvgl/watch on all four series: serial reaches `Trans-anim finish`, dimensions, non-black pixels and sample points match** | **true acceptance** |

**Item 9 is the key one.** Items 6–8 cannot reach the HAL: 6 and 7 only read a
few registers and **still pass with a wrong model** — the DWT mapping bug in
`DESIGN.md` §12.2 fooled all of them. Only real-board firmware, built unmodified
by the SDK, running to `main()` without a line changed, proves the whole HAL
really runs on the model — clock tree, power, RTC, MPI, audio, console, the whole
chain. Item 9b runs the n16r8 build through the same thing: its code partition is
in MPI2 NOR, the CPU must fetch vectors from `flash-base`, and MPI1's PSRAM must
remain writable — qtest proves only the address space, not that the core really
starts there after reset. Items 10–14 then check **whether the maths is right**
using the examples' own results. Item 12 additionally covers 56x's unique ramless
DPI frame path: if PTC1 sends no frame-completion interrupt, the firmware's
`draw_core()` times out and asserts. Item 13 pins 56x's two tick-clock paths
through `rt_tick`'s wall-clock rate. Item 14 (touch) checks the GPIO1 PA31 →
NVIC 84 → ISR hop, below. Items 15 and 16 are 57x/58x acceptance: they take the
other two boot paths (57x does RC/EFUSE/MPI calibration first; 58x fetches
vectors from PSRAM1 and copies RETM veneers), and any missing piece produces an
assert or a stop halfway on serial, never `EPIC blend succeeded` and
`draw_rect_async called`. Items 17 and 18 check two more display paths: the EPD's
size can only come from `TCON_IF_CONF3/4`, its greys only from L8's low nibble,
and EOF must be one tick late or the HAL asserts; DSI's PHY stopped at
`HAL_DSI_Init()` unless `BIAS_CAL.DONE` is set, and its size can only come from
`DPI_IF_CONF4`. Both judge specific screendump pixels, not just serial.

**Item 8 covers the half items 6 and 7 cannot reach**: registers reading and
writing correctly does not mean pixels go out. It writes a known colour into the
framebuffer, STARTs, has the monitor `screendump`, and asserts specific pixels in
the PPM. It needs neither firmware nor SDL, so it runs in CI. Item 8b is the same
idea, pinning 56x/58x compressed frames: write the RGB444 rows EXTDMA packs
directly into memory, turn on `LAYER0_DECOMP`, and confirm by screenshot that the
decompressor restores seven known colours. Packer and unpacker must be inverse
operations; change the layout on either side and this item fails. The complete
path in watch firmware is covered end to end by `[19]`.

**Item 8c covers "the second core really exists and can run".** qtest's
`[19f]`/`[19g]`/`[19h]` only touch RAM6-9, the mailbox registers and EZIP's two
output lines; they cannot prove that the machine created the ACPU, that the
release path is wired, that the core fetches vectors from `0x20200000`, or that
interrupt fan-out reaches its NVIC. 8c has HCPU first set `RSTR2.ACPU`, writes
the ACPU's vector table into the start of RAM6 while it is held (simulating the
bootloader copying the image after a restart), then clears it to 0; only by
re-fetching vectors on release can the ACPU start. After its ready flag appears
it triggers EPIC EOF, EZIP completion and mailbox C3; the ACPU enables IRQs
62/78/89, each handler writes a magic value, IRQ 78's handler replies through C4,
and HCPU's own IRQ 78 handler writes the acknowledgement. All five words must
match; both mailbox directions go through the real NVIC, not just
`ICSR.ISRPENDING`. Both cores are loaded directly with `-device loader`, with no
bootloader; this path uses `-accel tcg`, because the CPU must really execute
instructions.

**Item 14 covers the last hop qtest cannot reach.** The second half of the touch
chain is GPIO1's output line → NVIC line 84 → the CPU taking the exception.
`qtest-touch.py` in item 7 uses qtest's fake vCPU, executes not one guest
instruction, and structurally cannot see "does the CPU take the exception"; it
can read the NVIC's "an external interrupt is pending" (`ICSR.ISRPENDING`), but
**which line** is also blocked by TrustZone — this Cortex-M33 has the security
extension, interrupts target Secure by default, and qtest accesses are non-secure,
so every NVIC read/write carrying a vector number (ISPR, ISER, ITNS) is filtered
to 0 by `attrs.secure || itns[vec]`. So item 14 runs real firmware, the real CPU
takes vector 100 (16 + 84), and asserts that serial shows `Touch down [120,200]`:
**a wrong IRQ number, a broken `sysbus_connect_irq`, or a `qemu_set_irq` that
does not drive would all suppress that line**, while the rest of the firmware
keeps running (LCD refresh and `__main loop__` are all there); without looking
for that line it goes unnoticed.

**Item 19 is the automatic entry for the four-series whole-device regression.**
All four firmware images use board-default configurations with unmodified
sources; 58x uses the default dual-core build and loads the same build's
`acpu.bin` into RAM6. It checks the serial marker, asserts/exceptions,
screendump dimensions, a non-black pixel floor, and exact colours in several
solid regions; the capture happens 1 second after `Trans-anim finish`, when the
transition has ended. 52x/57x/58x share 390×450 sample points; 56x's ramless
panel has its own. If fonts, EZIP palettes, EPIC layers or the LCDC frame path
go wrong anywhere, the dimensions, pixel count or sample colours will not match.

When not running the script, at least check these by hand:

```
□ both binaries' -M help show sf32lb52x, sf32lb56x, sf32lb57x and sf32lb58x
□ with -device sifli-lcd-panel, the colour block in the screendump's PPM is right
□ real-board firmware prints "Hello world!" and the msh prompt (without -semihosting)
□ the ezip example prints four [EZIP]Output is correct. lines
□ the epic example prints "EPIC blend succeeded"
□ the 56x epic example prints "draw_rect_async called" and (60,60) is blue in the screendump
□ 56x tick dual path: run HCLK / FREQ_SCALING once each, 3-second rt_tick delta about 3000
□ the 57x/58x epic examples print "Found lcd co5300 id:331100h" and "draw_rect_async called"
□ the 57x EPD example prints "Found lcd epd_opm060da" and the screendump is 1032×758
□ the 58x DSI example (no panel device) prints "Found lcd jd9365da" and the screendump is 800×1280
□ checkpatch 0 errors 0 warnings
□ git ls-files --eol shows w/lf (not w/crlf)
□ git diff --stat shows only your own changes
□ commits carry Signed-off-by matching the author
```

---

## 4. Environment traps

### ① CRLF in the repository

Checking out with `core.autocrlf=true` on Windows turns shell scripts and
Makefiles into CRLF, and on Linux `configure`'s shebang becomes `#!/bin/sh\r`,
so the kernel cannot find the interpreter:

```
configure: cannot execute: required file not found
```

QEMU's `.gitattributes` marks only `*.patch`; it **does not protect scripts**.

→ So this repository only works in this WSL Linux checkout. The Windows copy
`E:\code2\sifli-qemu` cannot build (`pebble-qemu` is the same).

**When editing files**: after editing with a tool, confirm it was not written as
CRLF:

```bash
git ls-files --eol <file>      # expect w/lf
# if it did become crlf:
sed -i 's/\r$//' <file>
```

Otherwise `git diff` shows the whole file as changed.

### ② Symlinks are flattened

With `core.symlinks=false`, git writes a symlink as "an ordinary file whose
content is the target path". This repository has 14 (`rust/*/build.rs`,
`subprojects/libv*-user/standard-headers/linux`, …). The build then fails to
find `standard-headers/linux/virtio_ring.h`.

```bash
# list them all
git ls-files -s | awk '$1=="120000" {print $4}'
```

The WSL checkout is normal and does not have this problem.

### ③ Wrap subprojects must be prepared by hand

meson downloading wraps itself is unreliable in this environment, and an
incomplete directory left behind makes it keep reporting
`Subproject exists but has no meson.build file`. Clone by hand at the revision
pinned in the `.wrap`, **and overlay `subprojects/packagefiles/<name>/`** — that
is where `berkeley-softfloat-3`'s `meson.build` comes from.

The build script already handles this.

### ④ Missing `bzip2`

QEMU's `meson.build:177` requires it (only to unpack the EDK2 UEFI blob).
Use `--disable-install-blobs` to bypass it.

### ⑤ Memory

WSL is given only ~11 GiB, and QEMU defaults to compiling one job per core (12),
each `cc1` using hundreds of MB; the OOM reaper kills them (seen as `rsync`/
`ninja` receiving SIGTERM).

→ Use `ninja -j6`. To fix it properly, add this to
`C:\Users\rabbi\.wslconfig`:

```ini
[wsl2]
memory=16GB
```

### ⑥ `subprojects/libblkio/` always shows as untracked

Upstream's `subprojects/.gitignore` lists every wrap subproject **except
`libblkio`**. It does not affect the build (libblkio is not enabled); it is pure
noise.

### ⑦ `source export.sh` hangs for a long time when the SDK is on drvfs

When the SDK is on `/mnt/e` (WSL's drvfs, really a Windows disk), `source
export.sh` takes from tens of seconds to minutes to return — the build system
runs `git status` over the whole tree, and every file's `stat` on drvfs goes
through 9P, which is the slow part.

Temporary workaround, telling git not to compare `stat` (affects this build
only):

```bash
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=core.checkStat
export GIT_CONFIG_VALUE_0=minimal
source export.sh
```

Measured: from "minutes" down to **26 seconds**. Or put the SDK on WSL's own
filesystem (`~/code/`), and this trap disappears.

---

## 5. Debugging techniques

**See which unimplemented addresses the firmware accesses**: temporarily enable
`create_unimplemented_device()` in `hw/arm/sifli-sf32lb52x.c` (needs
`#include "hw/misc/unimp.h"`).

**Get a call stack**: first `source <SDK>/export.sh`. The SDK's GCC toolchain
enters PATH and `arm-none-eabi-gdb` becomes available
(`command -v arm-none-eabi-gdb` should point into
`~/.sifli/tools/arm-none-eabi-gcc/<ver>/bin`); no separate WSL installation is
needed. Start QEMU with `-S -gdb tcp::1234`, connect, and inspect registers,
memory and call stacks:

```bash
arm-none-eabi-gdb -q -ex 'target remote :1234' \
    -ex 'info threads' -ex 'thread 1' -ex 'bt'
```

58x's HCPU/ACPU each appear as a thread in `info threads`, and you can switch
between them. The host gdb may lack ARM support; always use the SDK's cross gdb.
If it is unavailable, fall back to temporary `fprintf(stderr, ...)` of
addresses; for object-lifetime crashes, also inspect the owner
(`memory_region_init_rom()` does `DEVICE()` on the owner).

**Read/write peripheral registers without firmware**: use qtest. Its
`writel`/`readl` go through `address_space_write/read`, the same path as
peripheral MMIO, after the machine is built and reset is complete:

```bash
printf 'readl 0x5000001c\nwritel 0x50000010 0x10\nreadl 0x50000008\nquit\n' \
  | ./qemu-system-arm -M sf32lb52x -display none -serial none -qtest stdio 2>/dev/null
```

Results are 64-bit hex. **Do not merge stderr** — the `[R ...]`/`[S ...]` traces
there scramble the result order.

`-device loader,addr=...,data=...,data-len=4` can also write physical addresses,
but it runs **before** device reset, so register writes are wiped by reset
(writes to SRAM are unaffected). Use qtest for registers.

**With no `-kernel` you must add `-S`**, otherwise QEMU dies on HardFault:

```
qemu: fatal: Lockup: can't escalate 3 to HardFault (current priority -1)
```

qtest is **not** "run devices only, no CPU" — the accelerator still runs the
vCPU. With no `-kernel` it executes from an all-zero ROM and inevitably hits
HardFault within seconds. Whenever an item needs no guest instructions (reading
registers, writing the framebuffer, taking screenshots), add `-S` to freeze the
CPU. Items 6 and 8 use it for this reason.

**The PPM from `screendump` does not have stride `width × 3`.** `ppm_save()`
(`ui/ui-qmp-cmds.c:321`) writes each row with
`pixman_image_get_stride(linebuf)`, and that `linebuf` is 24bpp, so pixman aligns
the stride to 4 bytes — 1170 becomes 1172 at 390 pixels. **The header still says
390 pixels wide**, so strictly the file does not match the standard, and decoding
it as `width × 3` is misaligned from the second row on. Try both strides when
decoding and trust the file's actual length.

**Confirm the interface filter logic**:
```bash
sed -n '1113,1122p' qom/object.c
```

The detailed design of the peripheral models (thin semantics, faking ready bits,
table-driven registers, steps for adding a peripheral) is in `DESIGN.md`.

---

## 6. Distributable artifacts (CI)

`.github/workflows/build.yml` builds `qemu-system-arm` on GitHub Actions for
three platforms, one downloadable artifact each. `build-dist.sh` builds and
packages; `build-static-deps.sh` supplies macOS's static libraries.

The artifact contains **only the 32-bit `qemu-system-arm`**. SF32LB52x is a
Cortex-M33 (ARMv8-M), and the aarch64 binary is useless for this project —
although it can run the board too, building an unused binary for the main use
case only doubles build time and download size.

### 6.1 Runtime requirements

**This is what really decides where the artifact can run**, and it is separate
from whether libraries are bundled:

| Platform | Requirement | Decided by |
|---|---|---|
| Linux | **glibc ≥ 2.34**<br>(Ubuntu 21.10+ / Debian 12+ / RHEL 9+)<br>also needs `libglib2.0-0`, `libpixman-1-0`, `libpng16-16`, `zlib1g`, `libsdl2-2.0-0` | the highest `GLIBC_x.y` symbol the artifact references (not the build host's version) |
| macOS | **macOS ≥ 11**, **arm64 only** | `MACOSX_DEPLOYMENT_TARGET=11.0`; architecture follows the runner |
| Windows | Windows 10+, x86_64 | MSYS2 mingw64's own minimum |

**The Linux minimum must be read from the artifact, not substituted with the
build host's glibc.**

glibc functions carry version numbers (`memcpy@GLIBC_2.14`). At link time the
binary records **the highest version it uses**, and at run time the dynamic
loader checks whether the system has it — without it, the program does not start:

```
version `GLIBC_2.38' not found
```

So the **lowest** glibc the artifact can run on is the highest `GLIBC_x.y` it
references:

```bash
objdump -T <binary> | grep -o 'GLIBC_[0-9.]*' | sort -V | tail -1
```

That value **cannot exceed the build host's glibc** (you cannot link against a
symbol the system lacks), but is usually lower: CI's runner is 22.04 (glibc
2.35), while the artifact actually uses only **2.34**.

**Building on a newer system only raises that value, reducing the machines the
artifact can run on.** Built on Ubuntu 24.04 (glibc 2.39) it is 2.38, runnable
only on 23.10+. The converse always holds: glibc is backward-compatible, so
newer systems run older artifacts. CI picks `ubuntu-22.04` rather than `-latest`
precisely so the artifact runs on **more** machines — that is its only reason.

**macOS is arm64 only for now.** `macos-latest` is Apple silicon, and the
artifact cannot run on Intel Macs (Rosetta only goes one way: an arm64 binary
cannot run on Intel, while an x86_64 binary can run on Apple silicon). Covering
Intel needs another x86_64 job, and GitHub currently offers x86_64 only on the
paid larger runners (`macos-latest-large`).

### 6.2 Why the three platforms package differently

| Platform | What is packaged | Why |
|---|---|---|
| Linux | **nothing** | see §6.3 |
| macOS | statically linked, no dylibs | otherwise the binary contains absolute paths such as `/opt/homebrew/opt/glib/lib/...`, and machines without that Homebrew cannot run it |
| Windows | MSYS2 DLLs | stock Windows has no package manager to obtain them |

### 6.3 Why Linux bundles no libraries

Same as `pebble-qemu`. Bundling `.so`s looks more self-contained, but:

1. **It cannot remove the glibc floor.** glibc can never be bundled, and the
   floor is still decided by the build host. The artifact then looks more
   portable than it is — the worst part.
2. **Library versions freeze, diverging from distribution security updates.**
   `pcre2` and `zlib` have both had CVEs. A system package upgrade does not
   affect you; the bundled copy is what runs.

The cost is only that two packages must be installed (`libglib2.0-0`,
`libpixman-1-0`), which virtually every desktop distribution ships.

The build script prints both the **dependency list and the glibc floor** —
both are decisive and neither is visible in the artifact. The list is read from
the binary's `NEEDED` entries, not hand-written (hand-written lists drift):

```
  no libraries bundled; the distribution provides these:
    libglib-2.0.so.0 libpixman-1.so.0 libpng16.so.16 libz.so.1
  and it needs GLIBC_2.34 or newer: the build host's version
  decides that, and nothing in the artifact changes it.
```

(`libbz2` and `libzstd` used to be in the list too; adding
`--disable-bzip2 --disable-zstd --disable-lzo --disable-snappy` to configure
removed them.)

### 6.4 A check that easily fools you

**"The artifact runs" does not prove it packaged correctly.**

The build machine has the same libraries installed, so a completely **failed
packaging** still runs — it just uses the system's copies. "Run it somewhere
else" does not help either, because somewhere else (on the same machine) has
them too.

What must be verified is the **references**, not the **behaviour**:

| Platform | Check | Where |
|---|---|---|
| macOS | whether `otool -L` lists any non-system library path | `build-dist.sh` |
| Windows | whether every DLL resolved from `/mingw64` sits next to the exe | `build-dist.sh` |

Either failing exits 1.

### 6.5 What CI runs

CI is a build gate, not the acceptance run. Per platform:

| Job | Steps | What it proves |
|---|---|---|
| linux-x86_64 | `build-dist.sh`, smoke, `verify-sifli.sh` with `SIFLI_VERIFY_SCOPE=no-firmware` against `dist/bin` | the build, that the machines are registered, and items 1–8c incl. qtest and the DCO range |
| macos-arm64 | `build-dist.sh`, smoke | the build, the `sifli-qemu-` version string, and that the machines are registered |
| windows-x86_64 | `build-dist.sh`, smoke | the build, the `sifli-qemu-` version string, and that the machines are registered |

The smoke test asserts the exact `--version` banner (`VERSION` plus
`SIFLI_VERSION`) and runs `-M help` against all four machines: it shows the
artifact starts (its libraries resolve), that it carries the right version
string, and that it carries the SiFli machines. It does not exercise a model;
on Linux the verify step does, including the same exact match (item 1). The
version assertion is repeated on macOS and Windows because item 1 only runs on
Linux.

The Linux job needs `netcat-openbsd` for items 8/8b/8c (they drive QEMU through
`nc -U` on the monitor socket) and `fetch-depth: 0` for item 5 (the DCO range
check walks every commit, so a shallow clone has nothing to walk). Without the
former those three items SKIP, which would let the structural pixel checks
disappear silently.

The step also asserts the scope boundary itself: the log must contain `[8c]`
and the `[9]-[19] skipped` line, and must not contain `[19]`. Every firmware
item SKIPs on a runner without the SDK, so without those markers a moved `fi`
or an inverted condition would still exit 0.

The verify step runs with an explicit `bash` shell, whose `-eo pipefail` makes
the `verify-sifli.sh | tee` pipeline report the script's exit status. Under the
implicit `bash -e` the pipeline reported `tee`'s status, so a failing item left
the job green.

Items 9–19 and `notes/realboard/run.sh` are **not** in CI: they need the SDK,
the four boards' firmware images and several minutes per item, none of which
belongs on a hosted runner. They are run locally before a release and are what
the acceptance decision rests on. macOS and Windows run no model test at all —
their job is to catch platform breakage in the build, and model behaviour does
not vary by host.
