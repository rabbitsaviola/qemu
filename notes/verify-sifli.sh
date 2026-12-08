#!/bin/bash
#
# sifli-qemu verification script. Checks and what they cover are in build-and-verify.md beside this file.
#
# Usage:
#   bash notes/verify-sifli.sh
#
# Exit code 0 when everything passes, 1 on failure (usable directly by CI).
#
# Environment overrides:
#   SIFLI_QEMU_SRC    source tree (defaults to the repository holding this script)
#   SIFLI_QEMU_BUILD  build directory (defaults to ~/build-sifli)
#   SIFLI_VERIFY_SCOPE     all (default) or no-firmware, which skips items 9-19
#   SIFLI_VERIFY_BINARIES  binaries items 1-2 expect
#                          (default: qemu-system-arm qemu-system-aarch64)
#   SIFLI_VERSION      fork version item 1 expects in --version (default: the
#                      SIFLI_VERSION file; must match the value used to build)
#   SIFLI_VERIFY_BASE      first commit NOT checked by item 5; when unset only
#                          SIFLI_VERIFY_HEAD is checked
#   SIFLI_VERIFY_HEAD      last commit checked by item 5 (default HEAD)
#   SIFLI_REAL_FW     real-board firmware; pass "-" to skip that item
#   SIFLI_N16R8_FW    n16r8 firmware (code in MPI2 NOR); pass "-" to skip
#   SIFLI_EZIP_FW     example firmware; pass "-" to skip that item
#   SIFLI_EZIP_TOOL   host ezip decoder (needed by the private format)
#   SIFLI_EPIC_FW     EPIC example firmware; pass "-" to skip that item
#   SIFLI_EPIC56_FW   56x EPIC example firmware; pass "-" to skip that item
#   SIFLI_EPIC57_FW   57x EPIC example firmware; pass "-" to skip that item
#   SIFLI_EPIC58_FW   58x EPIC example firmware; pass "-" to skip that item
#   SIFLI_EPD57_FW    57x EPD example firmware; pass "-" to skip that item
#   SIFLI_DSI58_FW    58x DSI example firmware; pass "-" to skip that item
#   SIFLI_ARM_NM      arm-none-eabi-nm (reads buffer2's address from the firmware)
#   SIFLI_RTDRV_FW    rt_driver example firmware (touch chain); pass "-" to skip
#   SIFLI_WATCH52_FW  52x lvgl/watch firmware (main.app.bin); "-" skips the series
#   SIFLI_WATCH56_FW  56x lvgl/watch firmware (output/main.bin); "-" skips it
#   SIFLI_WATCH57_FW  57x lvgl/watch firmware (main.elf); "-" skips the series
#   SIFLI_WATCH58_FW  58x lvgl/watch dual-core firmware (output/main.bin); "-" skips it
#   SIFLI_WATCH58_ACPU_FW  58x ACPU image; defaults to acpu/output/acpu.bin
#                           in the WATCH58_FW build directory

set -u

SRC=${SIFLI_QEMU_SRC:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
BUILD=${SIFLI_QEMU_BUILD:-$HOME/build-sifli}
SCOPE=${SIFLI_VERIFY_SCOPE:-all}
BINARIES=${SIFLI_VERIFY_BINARIES:-qemu-system-arm qemu-system-aarch64}

case "$SCOPE" in
    all|no-firmware) ;;
    *) echo "SIFLI_VERIFY_SCOPE must be all or no-firmware" >&2; exit 2 ;;
esac

FAILED=0
pass() { echo "  [PASS] $*"; }
fail() { echo "  [FAIL] $*"; FAILED=$((FAILED + 1)); }
skip() { echo "  [SKIP] $*"; }

echo "sifli-qemu verification"
echo "  source: $SRC"
echo "  build:  $BUILD"
echo

# ---------------------------------------------------------------- 1. binaries
echo "[1] build artifacts"
if [ -z "$BINARIES" ]; then
    fail "SIFLI_VERIFY_BINARIES is empty"
fi
for bin in $BINARIES; do
    if [ -x "$BUILD/$bin" ]; then
        pass "$bin"
    else
        fail "$bin is missing; run build-sifli.sh first"
    fi
done
# Without --with-pkgversion the banner falls back to the bare upstream version,
# so two builds cannot be told apart. Exact match also catches a stale binary
# or a build configured against a different SIFLI_VERSION.
sifli_version="${SIFLI_VERSION:-$(cat "$SRC/SIFLI_VERSION" 2>/dev/null)}"
# Normalise the same way the build scripts do, or a CRLF or padded version file
# would look like a mismatch.
sifli_version="$(printf '%s' "$sifli_version" | tr -d '[:space:]')"
upstream_version="$(tr -d '[:space:]' < "$SRC/VERSION" 2>/dev/null)"
expected="QEMU emulator version ${upstream_version} (sifli-qemu-${sifli_version})"
if [ -z "$sifli_version" ]; then
    fail "SIFLI_VERSION is missing or empty"
else
    for bin in $BINARIES; do
        [ -x "$BUILD/$bin" ] || { skip "$bin is missing"; continue; }
        banner="$(timeout 5 "$BUILD/$bin" --version 2>/dev/null | head -n 1)"
        if [ "$banner" = "$expected" ]; then
            pass "$bin reports sifli-qemu-$sifli_version"
        else
            fail "$bin reports '$banner'; expected '$expected'"
        fi
    done
fi
# A blank value must be refused before configure. A blank file already fails
# the banner check above, but a blank override leaves the file intact, so the
# build would spend minutes producing "(sifli-qemu-)" and only a verify run
# against that build would reject it. Both scripts are copied to a scratch tree
# so a regression cannot reach the real configure or build directory.
guard_dir=$(mktemp -d)
mkdir -p "$guard_dir/src/notes"
cp "$SRC/build-dist.sh" "$guard_dir/src/"
cp "$SRC/notes/build-sifli.sh" "$guard_dir/src/notes/"
cp "$SRC/VERSION" "$SRC/SIFLI_VERSION" "$guard_dir/src/"
for script in "$guard_dir/src/build-dist.sh" "$guard_dir/src/notes/build-sifli.sh"; do
    out=$(SIFLI_QEMU_SRC="$guard_dir/src" SIFLI_QEMU_BUILD="$guard_dir/build" \
          SIFLI_VERSION='   ' timeout 10 bash "$script" 2>&1)
    rc=$?
    # The exact output proves the script stopped at the guard; a script that
    # prints the error and then continues would fail later on the missing
    # configure and still exit non-zero.
    if [ "$rc" -ne 0 ] && [ "$out" = "ERROR: SIFLI_VERSION is empty" ]; then
        pass "$(basename "$script") rejects a blank SIFLI_VERSION"
    else
        fail "$(basename "$script") does not refuse a blank SIFLI_VERSION"
    fi
done
rm -rf "$guard_dir"
echo

# -------------------------------------------- 2. machine visibility (each binary)
# A missing interface declaration makes the machine vanish silently from -M help
# (the build does not fail), so every configured binary must be checked.
echo "[2] machine visibility -- every binary must list it"
for bin in $BINARIES; do
    [ -x "$BUILD/$bin" ] || { skip "$bin is missing"; continue; }
    for m in sf32lb52x sf32lb56x sf32lb57x sf32lb58x; do
        if "$BUILD/$bin" -M help 2>&1 | grep -q "^$m"; then
            pass "$bin lists $m"
        else
            fail "$bin lacks $m -- check TypeInfo's .interfaces"
        fi
    done
done

# MPI1 is PSRAM on the 56x. flash-base conflicts with it in two ways: the image's
# CBUS segment reaches into PSRAM's CBUS window (base near 0x10000000-flash-size),
# or flash's SBUS alias reaches into PSRAM's SBUS view (base above the window).
# Both sides are rejected. The rejection side samples the first byte inside the
# window past the lower bound and the byte before the upper bound; the accept
# side samples both open-interval endpoints, the first address past the shadow
# region and MPI5's non-default base. "Accepted" means qtest did not exit (124),
# not a specific error code; a small kernel then confirms the base was really used.
if [ -x "$BUILD/qemu-system-arm" ]; then
    err=$(mktemp)
    bad=""
    for base in 0x0ff00000 0xc0000000 0x10000000 0x10200000 0x103fffff 0x107fffff; do
        timeout 5 "$BUILD/qemu-system-arm" -M sf32lb56x,flash-base=$base \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if [ "$rc" -eq 124 ]; then
            bad="$base was not rejected (qemu kept running)"
        elif ! grep -q 'MPI1 PSRAM' "$err"; then
            bad="$base exited $rc with the wrong error: $(tail -1 "$err")"
        fi
        [ -n "$bad" ] && break
    done
    if [ -z "$bad" ]; then
        # The default flash-base 0x14000000 only conflicts once psram-size exceeds
        # 0x4000000; without a flash-base key only the re-check in machine init stops it.
        timeout 5 "$BUILD/qemu-system-arm" -M sf32lb56x,psram-size=0x8000000 \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if [ "$rc" -eq 124 ] || ! grep -q 'MPI1 PSRAM' "$err"; then
            bad="psram-size=0x8000000 did not get the default flash-base rejected"
        fi
    fi
    if [ -z "$bad" ]; then
        # Use addition, not subtraction, for the lower bound: subtracting wraps once
        # flash-size exceeds 0x10000000 and the guard would catch nothing.
        timeout 5 "$BUILD/qemu-system-arm" \
            -M sf32lb56x,flash-base=0x0f000000,flash-size=0x20000000 \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if [ "$rc" -eq 124 ] || ! grep -q 'MPI1 PSRAM' "$err"; then
            bad="the lower bound wrapped at flash-size=0x20000000"
        fi
    fi
    for base in 0x0f000000 0x10800000 0x1C000000; do
        [ -n "$bad" ] && break
        timeout 5 "$BUILD/qemu-system-arm" -M sf32lb56x,flash-base=$base \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if grep -q 'MPI1 PSRAM' "$err"; then
            bad="$base was rejected when it should not have been"
        elif [ "$rc" -ne 124 ]; then
            bad="$base did not come up (exit $rc): $(tail -1 "$err")"
        fi
    done
    if [ -z "$bad" ]; then
        f=$(mktemp)
        printf '\x44\x33\x22\x11' > "$f"
        probe=$(printf 'readl 0x10800000\nreadl 0x60800000\n' | \
            timeout 5 "$BUILD/qemu-system-arm" \
                -M sf32lb56x,flash-base=0x10800000 \
                -accel qtest -display none -serial none -qtest stdio \
                -kernel "$f" 2>/dev/null)
        rm -f "$f"
        got=$(printf '%s\n' "$probe" | grep '^OK 0x' \
              | sed 's/^OK 0x0*//' | tr '\n' ' ')
        if [ "$got" != "11223344 11223344 " ]; then
            bad="flash at 0x10800000 was not mapped there (read: ${got:-none})"
        fi
    fi
    if [ -n "$bad" ]; then
        fail "flash-base=$bad"
    else
        pass "56x rejects only MPI1 PSRAM's shadow region (open interval 0x0f000000-0x10800000)"
    fi
    rm -f "$err"
fi

# 52x: MPI1 PSRAM and a NOR boot flash are separate MPI windows, so flash-base
# may name a code partition outside MPI1 (n16r8: MPI2+0x20000) while 0x10000000
# stays the PSRAM's CBUS view. The two regions must not overlap, the flash's
# SBUS alias must not land inside the PSRAM's SBUS view, and a PSRAM-boot
# partition must stay inside the CBUS view. Reject each conflict, then check
# the accepted layout maps both windows.
if [ -x "$BUILD/qemu-system-arm" ]; then
    err=$(mktemp)
    bad=""
    # Each conflict must be rejected by its own check. Matching "flash-base" alone
    # is not enough: when flash presses into the MPI1 window the SBUS alias
    # necessarily presses into PSRAM too, and the later check would cover for it.
    while IFS='|' read -r args want; do
        timeout 5 "$BUILD/qemu-system-arm" -M sf32lb52x,$args \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if [ "$rc" -eq 124 ]; then
            bad="$bad$args was not rejected (qemu kept running); "
        elif ! grep -qF "$want" "$err"; then
            bad="$bad$args exited $rc without reporting "$want": $(tail -1 "$err"); "
        fi
    done <<'EOF'
mpi1-psram=off,flash-base=0x12020000|outside the MPI1 window
flash-base=0x0f000000,flash-size=0x2000000|overlaps the MPI1 CBUS window
flash-base=0x12020000,flash-size=0x700000,psram-size=0x3000000|overlaps the MPI1 PSRAM
flash-base=0x11000000|past the PSRAM's CBUS view
EOF
    if [ -z "$bad" ]; then
        # 0x11000000 is inside the MPI1 window but outside the CBUS view of a 16 MB
        # PSRAM; if the window constant shrinks, this is treated as flash outside MPI1
        # and mpi1-psram=off would error out.
        timeout 5 "$BUILD/qemu-system-arm" \
            -M sf32lb52x,mpi1-psram=off,flash-base=0x11000000,flash-size=0x1000000 \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if [ "$rc" -ne 124 ]; then
            bad="flash-base=0x11000000 was not treated as inside the MPI1 window (wrong window constant?): $(tail -1 "$err")"
        fi
    fi
    if [ -z "$bad" ]; then
        f=$(mktemp)
        printf '\x44\x33\x22\x11' > "$f"
        probe=$(printf 'writel 0x60000000 0xdeadbeef\nreadl 0x12020000\nreadl 0x62020000\nreadl 0x10000000\n' | \
            timeout 5 "$BUILD/qemu-system-arm" \
                -M sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x800000 \
                -accel qtest -display none -serial none -qtest stdio \
                -kernel "$f" 2>/dev/null)
        rm -f "$f"
        got=$(printf '%s\n' "$probe" | grep '^OK 0x' \
              | sed 's/^OK 0x0*//' | tr '\n' ' ')
        if [ "$got" != "11223344 11223344 deadbeef " ]; then
            bad="MPI2 code partition and MPI1 PSRAM views are wrong (read: ${got:-none})"
        fi
    fi
    if [ -n "$bad" ]; then
        fail "52x boot arguments: $bad"
    else
        pass "52x maps MPI1 PSRAM and MPI2 NOR together and rejects the conflicting combinations"
    fi
    rm -f "$err"
fi

# 58x: the raw image is loaded at exec-base and executes from PSRAM1. Flash is
# a separate MPI4 window whose alias must stay clear of both PSRAMs, and an
# exec-base outside PSRAM1 has to be refused rather than loaded somewhere the
# CPU never fetches from.
if [ -x "$BUILD/qemu-system-arm" ]; then
    err=$(mktemp)
    bad=""
    while IFS='|' read -r args want; do
        timeout 5 "$BUILD/qemu-system-arm" -M "sf32lb58x,$args" \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if [ "$rc" -eq 124 ]; then
            bad="$bad$args was not rejected (qemu kept running); "
        elif ! grep -qF "$want" "$err"; then
            bad="$bad$args exited $rc without reporting "$want": $(tail -1 "$err"); "
        fi
    done <<'EOF'
exec-base=0x20000000|outside the MPI1 PSRAM
exec-base=0x61000000|outside the MPI1 PSRAM
flash-base=0x10000000|overlaps a PSRAM mapping
flash-base=0x12000000|overlaps a PSRAM mapping
EOF
    if [ -z "$bad" ]; then
        f=$(mktemp)
        printf '\x44\x33\x22\x11' > "$f"
        probe=$(printf 'readl 0x60000000\nreadl 0x10000000\nreadl 0xe000ed08\n' | \
            timeout 5 "$BUILD/qemu-system-arm" -M sf32lb58x \
                -accel qtest -display none -serial none -qtest stdio \
                -kernel "$f" 2>/dev/null)
        rm -f "$f"
        got=$(printf '%s\n' "$probe" | grep '^OK 0x' \
              | sed 's/^OK 0x0*//' | tr '\n' ' ')
        if [ "$got" != "11223344 11223344 60000000 " ]; then
            bad="the exec-base image did not land in PSRAM1 (read: ${got:-none})"
        fi
    fi
    if [ -n "$bad" ]; then
        fail "58x boot arguments: $bad"
    else
        pass "58x exec-base is confined to PSRAM1; flash and the two PSRAM aliases do not overlap"
    fi
    rm -f "$err"
fi

# 58x's I2C4 is the one interrupt that moves relative to 57x: the SDK gives
# it 115, while 57x has 78. The acceptance firmware does not open the touch
# controller, so no frame or console check can see the line; compare the
# model's macro with the SDK's register.h instead of trusting the copied
# neighbouring series.
sdk_reg=$HOME/code/sifli-sdk/drivers/cmsis/sf32lb58x/register.h
model_hdr=$SRC/include/hw/arm/sf32lb58x.h
if [ -f "$sdk_reg" ] && [ -f "$model_hdr" ]; then
    sdk_irq=$(grep -m1 'I2C4_IRQn' "$sdk_reg" \
              | sed -n 's/.*= *\([0-9]\+\).*/\1/p')
    model_irq=$(grep -m1 'SF32LB58X_IRQ_I2C4' "$model_hdr" | awk '{print $NF}')
    if [ -n "$sdk_irq" ] && [ "$sdk_irq" = "$model_irq" ]; then
        pass "58x I2C4 IRQ = $model_irq, matching the SDK register.h"
    else
        fail "58x I2C4 IRQ: model ${model_irq:-?}, SDK ${sdk_irq:-?}"
    fi
else
    skip "no SDK register.h or model header; skipping the 58x I2C4 IRQ comparison"
fi

# 57x: flash is MPI3 (0x14000000), and PSRAM sits on both MPI1 and MPI2. A
# flash-base whose CBUS range walks into either PSRAM window, or whose SBUS
# alias would wrap 32 bits, has to be refused.
if [ -x "$BUILD/qemu-system-arm" ]; then
    err=$(mktemp)
    bad=""
    for base in 0x10000000 0x107fffff 0x12000000 0xc0000000; do
        timeout 5 "$BUILD/qemu-system-arm" -M "sf32lb57x,flash-base=$base" \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if [ "$rc" -eq 124 ]; then
            bad="$bad$base was not rejected (qemu kept running); "
        elif ! grep -qF "overlaps a PSRAM mapping" "$err"; then
            bad="$bad$base exited $rc without reporting an overlap: $(tail -1 "$err"); "
        fi
    done
    if [ -n "$bad" ]; then
        fail "57x boot arguments: $bad"
    else
        pass "57x rejects flash-base views that conflict with either PSRAM"
    fi
    rm -f "$err"
fi
echo

# ------------------------------------------------------- 3. formatting (checkpatch)
echo "[3] code formatting"
NEW_FILES="hw/arm/sifli-sf32lb52x.c
include/hw/arm/sf32lb52x.h
hw/arm/sf32lb52x-periph.c
hw/arm/sf32lb56x-periph.c
hw/arm/sifli-sf32lb56x.c
include/hw/arm/sf32lb56x.h
hw/arm/sifli-sf32lb57x.c
include/hw/arm/sf32lb57x.h
hw/arm/sf32lb57x-periph.c
hw/arm/sifli-sf32lb58x.c
include/hw/arm/sf32lb58x.h
hw/arm/sf32lb58x-periph.c
hw/char/sifli-usart.c
include/hw/char/sifli-usart.h
hw/dma/sifli-dma.c
hw/dma/sifli-extdma.c
include/hw/dma/sifli-dma.h
hw/display/sifli-epic.c
include/hw/display/sifli-epic.h
hw/display/sifli-ezip.c
include/hw/display/sifli-ezip.h
include/hw/misc/sifli-sbus.h
hw/misc/sifli-regbank.c
include/hw/misc/sifli-regbank.h
hw/misc/sifli-aes.c
include/hw/misc/sifli-aes.h
hw/misc/sifli-mailbox.c
include/hw/misc/sifli-mailbox.h
hw/display/sifli-lcdc.c
include/hw/display/sifli-lcdc.h
hw/display/sifli-lcd-panel.c
include/hw/display/sifli-lcd-panel.h
hw/display/sifli-ramless.c
include/hw/display/sifli-ramless.h
hw/i2c/sifli-i2c.c
include/hw/i2c/sifli-i2c.h
hw/input/touch-panel.c
include/hw/input/touch-panel.h
hw/input/ft6146.c
include/hw/input/ft6146.h
hw/misc/sifli-gpio.c
include/hw/misc/sifli-gpio.h"

if [ -f "$SRC/scripts/checkpatch.pl" ]; then
    for f in $NEW_FILES; do
                [ -f "$SRC/$f" ] || { skip "$f is missing"; continue; }
                # The path must be **absolute**. Some checkpatch rules match "/hw/" and
                # the like against $realfile; a relative path such as "hw/dma/x.c" has
                # no leading "/", so those rules silently never fire and 0 errors is a
                # false pass. That is how the qemu_bh_new vs aio_bh_new_guarded rule was
                # missed.
        out=$(cd "$SRC" && perl scripts/checkpatch.pl --no-tree --file "$SRC/$f" 2>&1)
        # checkpatch returns non-zero only on ERROR, so capture the summary line
        if echo "$out" | grep -qE '^total: 0 errors, 0 warnings'; then
            pass "$f"
        else
            fail "$f"
            echo "$out" | grep -E '^(ERROR|WARNING|total):' | head -5 | sed 's/^/         /'
        fi
    done
else
    skip "cannot find checkpatch.pl"
fi
echo

# --------------------------------------------------------------- 4. line endings
echo "[4] line endings in the work tree (must be LF)"
# -e, not -d: in a git worktree .git is a file pointing at the main repository,
# yet git commands still work.
if [ -e "$SRC/.git" ]; then
    bad=$(cd "$SRC" && git ls-files --eol \
              $NEW_FILES \
              hw/arm/Kconfig hw/arm/meson.build \
              hw/char/Kconfig hw/char/meson.build \
              hw/dma/Kconfig hw/dma/meson.build \
              hw/display/Kconfig hw/display/meson.build \
              hw/i2c/Kconfig hw/i2c/meson.build \
              hw/input/Kconfig hw/input/meson.build \
              hw/misc/Kconfig hw/misc/meson.build 2>/dev/null \
          | grep 'w/crlf' || true)
    if [ -z "$bad" ]; then
        pass "new files and modified build files are all LF"
    else
        fail "a work-tree file uses CRLF; git diff would show the whole file changed:"
        echo "$bad" | sed 's/^/         /'
        echo "         fix: sed -i 's/\r$//' <file>"
    fi
else
    skip "not a git repository"
fi
echo

# ----------------------------------------------------------- 5. commit integrity
# Every commit that will land must be signed off. A rebase-only PR has no merge
# commit of its own, so checking HEAD alone would miss an unsigned commit below
# it; with a base, walk the whole range.
echo "[5] commit integrity"
if [ -e "$SRC/.git" ]; then
    base=${SIFLI_VERIFY_BASE:-}
    head=${SIFLI_VERIFY_HEAD:-HEAD}
    commits=""
    if ! (cd "$SRC" && git rev-parse --verify "$head^{commit}" >/dev/null 2>&1); then
        fail "$head is not a commit"
    elif [ -n "$base" ] && [ "$base" != "0000000000000000000000000000000000000000" ]; then
        # A force push makes the base unreachable from the pushed ref, so the
        # object may not be in the clone at all; check what can be checked.
        if ! (cd "$SRC" && git rev-parse --verify "$base^{commit}" >/dev/null 2>&1); then
            echo "  [note] base $base is not in this clone (force push?); checking $head only"
            commits=$(cd "$SRC" && git rev-parse "$head^{commit}")
        else
            commits=$(cd "$SRC" && git rev-list --no-merges --reverse "$base..$head")
            if [ -z "$commits" ]; then
                skip "no non-merge commits in $base..$head"
            fi
        fi
    else
        commits=$(cd "$SRC" && git rev-parse "$head^{commit}")
    fi
    checked=0
    bad=0
    for c in $commits; do
        short=$(cd "$SRC" && git rev-parse --short "$c")
        author=$(cd "$SRC" && git log -1 --format='%an <%ae>' "$c")
        sob=$(cd "$SRC" && git log -1 --format=%B "$c" | sed -n 's/^Signed-off-by: *//p')
        if [ -z "$sob" ]; then
            fail "$short has no Signed-off-by"
            bad=$((bad + 1))
        elif printf '%s\n' "$sob" | grep -qxF "$author"; then
            checked=$((checked + 1))
        else
            fail "$short: Signed-off-by does not match the author"
            echo "         author: $author"
            echo "         sob   : $(echo "$sob" | tr '\n' ' ')"
            bad=$((bad + 1))
        fi
    done
    if [ "$bad" -eq 0 ] && [ "$checked" -gt 0 ]; then
        pass "$checked commit(s) carry a matching Signed-off-by"
    fi
else
    skip "not a git repository"
fi
echo

# --------------------------------------------------------------- 6. peripheral model
# Table registration / device creation / address mapping / forced bits: break
# any link in that chain and the machine still boots, but firmware reads all
# zeroes and hangs in some while loop. So read the registers back through the
# monitor.
echo "[6] peripheral model (register readback)"
if [ ! -x "$BUILD/qemu-system-arm" ]; then
    skip "binary missing"
else
    probe_in=$(cat <<'EOF'
info mtree
xp /1wx 0x50006000
xp /1wx 0x50007000
xp /1wx 0x40040040
xp /1wx 0x50000020
xp /1wx 0x5000002c
xp /1wx 0x5000b004
xp /1wx 0x5008401c
xp /1wx 0x500c0010
xp /1wx 0x500c002c
xp /1wx 0x500ca01c
xp /1wx 0x500ca020
xp /1wx 0x50008004
xp /1wx 0x50008008
xp /1wx 0x50008090
EOF
)
    probe=$(printf '%s\nquit\n' "$probe_in" \
                | timeout 40 "$BUILD/qemu-system-arm" -M sf32lb52x \
                      -display none -monitor stdio -serial none -S 2>&1 \
                | tr -d '\r')

    if [ -z "$probe" ]; then
        fail "cannot get monitor output"
    else
        for r in sf32lb52x.hpsys_rcc sf32lb52x.lpsys_rcc sf32lb52x.hpsys_cfg \
                 sf32lb52x.hpsys_aon sf32lb52x.lpsys_aon sf32lb52x.pmuc; do
            if echo "$probe" | grep -q "$r"; then
                pass "$r is mapped"
            else
                fail "$r is not in info mtree"
            fi
        done

        # Both DMACs use the same region name, so identify them by address; both must
        # be present.
        while read -r a region what; do
            [ -n "$a" ] || continue
            if echo "$probe" | grep -q "$a-.*$region"; then
                pass "$what is mapped ($a)"
            else
                fail "$what is not in info mtree ($a)"
            fi
        done <<'EOF'
50081000 sifli-dma  DMAC1
40001000 sifli-dma  DMAC2
50006000 sifli-ezip EZIP1
50007000 sifli-epic EPIC
EOF

        # address, region name, description. PSRAM must be real RAM and not the
        # ignore_memory_transaction_failures fallback: the firmware's 514 KiB frame
        # buffer sits at 0x60400000, and in both cases reads and writes succeed and
        # read back zero, so only mtree tells them apart.
        while read -r a name what; do
            [ -n "$a" ] || continue
            if echo "$probe" | grep -q "$a-.*$name"; then
                pass "$what is mapped ($a -> $name)"
            else
                fail "$what is not in info mtree ($a -> $name)"
            fi
        done <<'EOF'
50008000 sifli-lcdc  LCDC1
60000000 sifli.psram PSRAM
EOF

        # address, expected value, description
        while read -r addr want what; do
            [ -n "$addr" ] || continue
            got=$(echo "$probe" | grep -i "$addr:" | awk '{print $2}' \
                      | tr 'A-F' 'a-f')
            want=$(echo "$want" | tr 'A-F' 'a-f')
            if [ "$got" = "$want" ]; then
                pass "$what = $got"
            else
                fail "$what: expected $want, got ${got:-<unreadable>}"
            fi
        done <<'EOF'
50000020 0x00000001 HPSYS_RCC.CSR reset selects HXT48
5000002c 0x80000000 HPSYS_RCC.DLL1CR forces READY high
5000b004 0xc2000707 HPSYS_CFG.IDR SID=SiFli REVID=A4
500c0010 0xc0000000 HPSYS_AON.ACR HXT48/HRC48 RDY
500c002c 0x00000030 HPSYS_AON.ISSR HP+LP ACTIVE
500ca01c 0x80000000 PMUC.LRC32_CR RDY
500ca020 0x80000000 PMUC.LXT_CR RDY
40040040 0x00000000 LPSYS_AON.SLP_CTRL SLEEP_STATUS reads 0
5008401c 0x000000c0 USART1.ISR TXE|TC always set
50006000 0x00000000 EZIP1.CTRL 0 after reset (weak check; writes in qtest)
50007000 0x00000000 EPIC.COMMAND 0 after reset (same)
50008004 0x00000000 LCDC.STATUS not busy
50008008 0x00000000 LCDC.IRQ no pending EOF
50008090 0x00000000 LCDC.LCD_SINGLE not busy
EOF

    fi
fi
echo

# --------------------------------------------------------- 7. write path (qtest)
# Item 6 can only read; the write path is verified separately with qtest. See
# qtest-sifli.sh.
echo "[7] write path (qtest)"
if [ -f "$SRC/notes/qtest-sifli.sh" ]; then
    if out=$(SIFLI_QEMU_BUILD="$BUILD" bash "$SRC/notes/qtest-sifli.sh" 2>&1); then
        pass "RCC enable aliases (ESR/ECR -> ENR) and ordinary register read/write"
    else
        fail "qtest write-path verification failed:"
        echo "$out" | sed 's/^/         /'
    fi
else
    skip "cannot find notes/qtest-sifli.sh"
fi
echo

# --------------------------------------------------------------- 8. picture
# The items above only show registers read and write correctly; this one shows
# the **pixels really come out**: qtest puts a known colour in the frame buffer,
# STARTs, has the monitor take a screendump, then parses the PPM and asserts
# specific pixels and dimensions.
#
# No SDL and no firmware are needed. ui/console.c is built into system_ss
# unconditionally, and dpy_gfx_replace_surface() stores the surface in
# con->surface whether or not a display backend exists (ui/console.c:837), so
# screendump still has something to capture under -display none. This item must
# therefore pass in SDL-less builds and in CI.
#
# qtest and the monitor each need an input channel, so qtest keeps stdio (with
# a FIFO, same as item 9) and the monitor gets its own unix socket -- only to
# send one screendump.
echo "[8] picture output (qtest writes the frame buffer + screendump captures it)"
if [ ! -x "$BUILD/qemu-system-arm" ]; then
    skip "binary missing"
elif ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "no nc with -U support; cannot send screendump to the monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "no python3; cannot parse PPM"
else
    fifo=$(mktemp -u)
    sock=$(mktemp -u)
    log=$(mktemp)
    ppm=$(mktemp -u).ppm
    mkfifo "$fifo"

    # -S is required: vCPUs still run under the qtest accelerator, and with no
    # -kernel here the CPU starts executing an all-zero ROM and within seconds runs
    # into a HardFault that kills QEMU (qemu: fatal: Lockup: can't escalate 3 to
    # HardFault). This item only needs register writes and a screenshot, not any
    # guest instruction.
    exec 3<>"$fifo"
    timeout 60 "$BUILD/qemu-system-arm" -M sf32lb52x \
        -display none -serial none -device sifli-lcd-panel -S \
        -qtest stdio -monitor unix:$sock,server=on,wait=off \
        < "$fifo" > "$log" 2>&1 &
    qpid=$!

    for _ in $(seq 1 100); do
        [ -S "$sock" ] && break
        kill -0 "$qpid" 2>/dev/null || break
        sleep 0.1
    done

    # Wait for the n-th START readback. Without it the capture may be the frame
    # from before the draw -- qtest receives commands asynchronously, so
    # screenshotting right after writing races with START.
    wait_eof() {
        for _ in $(seq 1 100); do
            [ "$(grep -c '^OK 0x10001' "$log" 2>/dev/null)" -ge "$1" ] \
                && return 0
            kill -0 "$qpid" 2>/dev/null || return 1
            sleep 0.1
        done
        return 1
    }

    # First frame: 2x1 of pure red (RGB565 0xF800) at (10,20). LAYER0_CONFIG.WIDTH
    # is the **byte** pitch (2 pixels x 2 bytes = 4), hence 4 << 13; LCD_CONF's
    # SPI_LCD_FORMAT is written 1 (bit10) for RGB565 on the panel side. SRC points
    # at this block's first pixel (see the next frame), which here happens to be
    # 0x20000000, so the pattern lives there too.
    printf '%s\n' \
        'writel 0x20000000 0xf800f800' \
        'writel 0x5000801c 0x10008000' \
        'writel 0x50008020 0x0014000a' \
        'writel 0x50008024 0x0014000b' \
        'writel 0x5000802c 0x20000000' \
        'writel 0x50008080 0x00000400' \
        'writel 0x5000800c 0x00000001' \
        'writel 0x50008000 0x00000001' \
        'readl 0x50008008' >&3
    wait_eof 1

    # Second frame takes the rt_driver path: RGB888 source, frame buffer in PSRAM,
    # pitch 390x3 = 1170 bytes, one pixel at (100,50). The acceptance firmware is
    # configured exactly like this; verifying the geometry now avoids finding a
    # conversion or PSRAM-fetch bug only after the firmware is built.
    #
    # LAYER0_SRC gives **this block's own first pixel** (0x60400000 + 50x1170 +
    # 100x3), not the frame-buffer base: the hardware addresses relative to SRC and
    # TL/BR only decide where on screen it lands. That is what the SDK computes --
    # SetupLineIrq() (bf0_hal_lcdc.c:1150-1165) first subtracts the data_area
    # corners and then predicts which address LCDC will read; drv_lcd likewise
    # hands LayerUpdate the dirty rectangle's first-pixel pointer (drv_lcd.c:1503,
    # :3290). Given the base, the model would honestly read from the base and draw
    # all black.
    #
    # The colour is deliberately **pure blue**: RGB888 in memory is B,G,R, so the
    # bytes are FF,00,00. If the model gets the byte order backwards it reads pure
    # red and the (10,20) block turns red too, visible at a glance.
    printf '%s\n' \
        'writel 0x50008008 0x00010001' \
        'writeb 0x6040e5b0 0xff' \
        'writeb 0x6040e5b1 0x00' \
        'writeb 0x6040e5b2 0x00' \
        'writel 0x5000801c 0x10924001' \
        'writel 0x50008020 0x00320064' \
        'writel 0x50008024 0x00320064' \
        'writel 0x5000802c 0x6040e5b0' \
        'writel 0x50008000 0x00000001' \
        'readl 0x50008008' >&3
    wait_eof 2

    printf 'screendump %s\n' "$ppm" \
        | timeout 10 nc -U -q 1 "$sock" >/dev/null 2>&1
    for _ in $(seq 1 50); do
        [ -s "$ppm" ] && break
        sleep 0.1
    done

    kill "$qpid" 2>/dev/null
    wait "$qpid" 2>/dev/null
    exec 3>&-
    rm -f "$fifo" "$sock"

    if [ ! -s "$ppm" ]; then
        fail "screendump produced no file"
        sed 's/^/         /' "$log" | tail -6
    else
        # The P6 header is variable-length (and may contain comments), so parse by
        # token, not by line. Expectations: 390x450 as the panel reports; the red block
        # from the first frame is still there (the shadow frame buffer composes the
        # frames, it is not cleared per frame); the RGB888 pixel from the second frame
        # is **blue**, not red (byte order correct); corners that were never drawn are
        # black (the shadow was zeroed at creation, so "only those two blocks were
        # drawn" is verified too).
        bad=$(python3 - "$ppm" <<'PY' 2>&1
import sys

raw = open(sys.argv[1], 'rb').read()
if raw[:2] != b'P6':
    print('not a P6 PPM (header is %r)' % raw[:2])
    sys.exit(0)

i, tok = 2, []
while len(tok) < 3:
    while raw[i:i + 1] and raw[i:i + 1].isspace():
        i += 1
    if raw[i:i + 1] == b'#':
        while raw[i:i + 1] and raw[i:i + 1] != b'\n':
            i += 1
        continue
    j = i
    while raw[j:j + 1] and not raw[j:j + 1].isspace():
        j += 1
    if j == i:
        print('failed to parse the PPM header')
        sys.exit(0)
    tok.append(int(raw[i:j]))
    i = j
i += 1
w, h = tok[0], tok[1]

# The pitch is not w*3. ppm_save() (ui/ui-qmp-cmds.c:321) writes
# pixman_image_get_stride(linebuf) per row, and that linebuf is 24bpp, so
# pixman aligns the pitch to 4 bytes -- 1170 becomes 1172 at 390 pixels. The
# header still says 390 pixels wide, so the PPM is strictly inconsistent and
# parsing as w*3 would misalign every row. Try both and trust the actual file
# length, so an upstream switch to packed layout would not break this either.
tight, aligned = w * 3, (w * 3 + 3) & ~3
if len(raw) - i == tight * h:
    pitch = tight
elif len(raw) - i == aligned * h:
    pitch = aligned
else:
    print('data length %d is neither %d nor %d' % (len(raw) - i, tight * h, aligned * h))
    sys.exit(0)

def px(x, y):
    o = i + y * pitch + x * 3
    return tuple(raw[o:o + 3])

if (w, h) != (390, 450):
    print('size is %dx%d, expected 390x450 (what the panel reports)' % (w, h))
elif px(10, 20) != (255, 0, 0):
    print('(10,20) is %s, expected red (255,0,0)' % (px(10, 20),))
elif px(11, 20) != (255, 0, 0):
    print('(11,20) is %s, expected red (255,0,0)' % (px(11, 20),))
elif px(12, 20) != (0, 0, 0) or px(10, 21) != (0, 0, 0):
    print('(12,20)/(10,21) are %s/%s, expected black (only the 2x1 block should be drawn)'
          % (px(12, 20), px(10, 21)))
elif px(100, 50) != (0, 0, 255):
    print('(100,50) is %s, expected blue (0,0,255) -- RGB888 B,G,R byte order, '
          'and the data comes from PSRAM' % (px(100, 50),))
elif px(0, 0) != (0, 0, 0):
    print('(0,0) is %s, expected black (never drawn)' % (px(0, 0),))
elif px(389, 449) != (0, 0, 0):
    print('(389,449) is %s, expected black (never drawn)' % (px(389, 449),))
PY
)
        rm -f "$ppm"
        if [ -z "$bad" ]; then
            pass "390x450; the RGB565 red block and the RGB888 blue pixel in PSRAM are both in place, undrawn areas black"
        else
            fail "screenshot pixels are wrong: $bad"
            sed 's/^/         /' "$log" | tail -6
        fi
    fi
    rm -f "$log"
fi
echo

echo "[8b] 56x/58x compressed layer: LCDC decompresses the RGB444 rows packed by EXTDMA"
# Both series have LAYER0_DECOMP; the 58x watch's full-frame flush goes through
# this path, and the 56x machine must also set the LCDC variant to "56x", or
# the decompression block does not exist (has_decomp is false). Here the EXTDMA
# output is written straight into memory, pinning the decompression half: the
# packer and unpacker are inverses, so an error on either side turns a sample
# into a different colour. Every pixel survives RGB444 quantisation unchanged.
#
# One row of 8 pixels = 2 groups = 12 bytes; the compressed stride goes into
# LAYER0_CONFIG.WIDTH.
if [ ! -x "$BUILD/qemu-system-arm" ]; then
    skip "binary missing"
elif ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "no nc with -U support; cannot send screendump to the monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "no python3; cannot parse PPM"
else
    decomp_check() {
        local mach=$1 fifo sock log ppm qpid bad

        fifo=$(mktemp -u)
        sock=$(mktemp -u)
        log=$(mktemp)
        ppm=$(mktemp -u).ppm
        mkfifo "$fifo"

        exec 3<>"$fifo"
        timeout 60 "$BUILD/qemu-system-arm" -M "$mach" \
            -display none -serial none -S \
            -qtest stdio -monitor unix:$sock,server=on,wait=off \
            < "$fifo" > "$log" 2>&1 &
        qpid=$!

        for _ in $(seq 1 100); do
            [ -S "$sock" ] && break
            kill -0 "$qpid" 2>/dev/null || break
            sleep 0.1
        done

        # The compressed stream is emitted from the RGB565 source F800/07E0/001F/FFFF,
        # FFE0/F81F/07FF/0000, i.e. the three words 0x0f0f0f00 / 0xfff0fff0 / 0x0000fff0
        # (see the packing in qtest [19b]).
        printf '%s\n' \
            'writel 0x20000000 0x0f0f0f00' \
            'writel 0x20000004 0xfff0fff0' \
            'writel 0x20000008 0x0000fff0' \
            'writel 0x40008080 0x00000400' \
            'writel 0x4000800c 0x00000001' \
            'writel 0x4000801c 0x10018000' \
            'writel 0x40008020 0x0014000a' \
            'writel 0x40008024 0x00140011' \
            'writel 0x4000802c 0x20000000' \
            'writel 0x40008034 0x00000001' \
            'writel 0x40008000 0x00000001' \
            'readl 0x40008008' >&3
        for _ in $(seq 1 100); do
            [ "$(grep -c '^OK 0x10001' "$log" 2>/dev/null)" -ge 1 ] && break
            kill -0 "$qpid" 2>/dev/null || break
            sleep 0.1
        done

        printf 'screendump %s\n' "$ppm" \
            | timeout 10 nc -U -q 1 "$sock" >/dev/null 2>&1
        for _ in $(seq 1 50); do
            [ -s "$ppm" ] && break
            sleep 0.1
        done

        kill "$qpid" 2>/dev/null
        wait "$qpid" 2>/dev/null
        exec 3>&-
        rm -f "$fifo" "$sock"

        if [ ! -s "$ppm" ]; then
            fail "$mach: screendump produced no file"
            sed 's/^/         /' "$log" | tail -6
        else
            bad=$(python3 - "$ppm" <<'PYEOF' 2>&1
import sys

raw = open(sys.argv[1], 'rb').read()
if raw[:2] != b'P6':
    print('not a P6 PPM (header is %r)' % raw[:2])
    sys.exit(0)

i, tok = 2, []
while len(tok) < 3:
    while raw[i:i + 1] and raw[i:i + 1].isspace():
        i += 1
    if raw[i:i + 1] == b'#':
        while raw[i:i + 1] and raw[i:i + 1] != b'\n':
            i += 1
        continue
    j = i
    while raw[j:j + 1] and not raw[j:j + 1].isspace():
        j += 1
    if j == i:
        print('failed to parse the PPM header')
        sys.exit(0)
    tok.append(int(raw[i:j]))
    i = j
i += 1
w, h = tok[0], tok[1]

tight, aligned = w * 3, (w * 3 + 3) & ~3
if len(raw) - i == tight * h:
    pitch = tight
elif len(raw) - i == aligned * h:
    pitch = aligned
else:
    print('data length %d is neither %d nor %d' % (len(raw) - i, tight * h, aligned * h))
    sys.exit(0)

def px(x, y):
    o = i + y * pitch + x * 3
    return tuple(raw[o:o + 3])

want = {
    (10, 20): (255, 0, 0),      # F800
    (11, 20): (0, 255, 0),      # 07E0
    (12, 20): (0, 0, 255),      # 001F
    (13, 20): (255, 255, 255),  # FFFF
    (14, 20): (255, 255, 0),    # FFE0
    (15, 20): (255, 0, 255),    # F81F
    (16, 20): (0, 255, 255),    # 07FF
    (17, 20): (0, 0, 0),        # 0000
    (18, 20): (0, 0, 0),        # outside the rectangle
    (10, 21): (0, 0, 0),        # next row not drawn
}
if (w, h) != (1024, 600):
    print('size is %dx%d, expected 1024x600 (set by the machine)' % (w, h))
else:
    for (x, y), exp in want.items():
        if px(x, y) != exp:
            print('(%d,%d) is %s, expected %s' % (x, y, px(x, y), exp))
            break
PYEOF
)
            rm -f "$ppm"
            if [ -z "$bad" ]; then
                pass "$mach: the compressed row decompresses to 7 sample colours; outside the rectangle and on the next row it is still black"
            else
                fail "$mach: screenshot pixels are wrong: $bad"
                sed 's/^/         /' "$log" | tail -6
            fi
        fi
        rm -f "$log"
    }

    decomp_check sf32lb56x
    decomp_check sf32lb58x
fi
echo

echo "[8c] 58x ACPU: the second M33 takes its vectors from RAM6 and executes"
# [19f]/[19g]/[19h] only prove the register/wiring semantics of RAM6-9, the
# mailbox and EZIP; they do not prove the machine really creates the second
# core, that RSTR2.ACPU's release path is connected, or that the core takes its
# vectors from 0x20200000.
# Here the HCPU runs a stub: write RSTR2.ACPU=1, write the ACPU vector table to
# the start of RAM6 between hold and release (the same order as the bootloader
# after a restart), then clear it to release; after the ACPU ready flag,
# trigger one EPIC EOF, an EZIP completion and mailbox C3.
# The ACPU reset code first writes the ready flag, then enables IRQ 62/78/89
# and spins; the three handlers each write a magic value; the IRQ 78 handler
# then replies with C4 and the HCPU's own IRQ 78 handler writes the ack. All
# five words must match before the second core is proven to run, and the
# EPIC/EZIP fan-out and both mailbox directions are proven to go through the
# real NVIC. The EZIP route is the dual-core watch's co-engine completion path.
#
# Both cores are loaded directly with -device loader, bypassing the bootloader.
# The HCPU vector table is at exec-base (PSRAM 0x60000000 by default), the same
# place -kernel puts it.
if [ ! -x "$BUILD/qemu-system-arm" ]; then
    skip "binary missing"
elif ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "no nc with -U support; cannot send cont/stop to the monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "no python3; cannot generate the test image"
else
    dir=$(mktemp -d)
    python3 - "$dir" <<'PY'
import struct
import sys

out = sys.argv[1]

def ldr(rt, target, at):
    imm = target - ((at + 4) & ~3)
    assert 0 <= imm <= 1020 and imm % 4 == 0
    return 0x4800 | (rt << 8) | imm // 4

def build(start, insns, lits):
    """insns: ('ldr',rt,li) ('movs',rt,imm) ('str',rn,rt) ('ldrr',rt,rn)
    ('cmp0',rt) ('raw',hw) ('bx',) ('b',); each ldr reads one entry from the literal pool."""
    pool = (start + 2 * len(insns) + 3) & ~3
    buf = bytearray()
    for i, ins in enumerate(insns):
        at = start + 2 * i
        k = ins[0]
        if k == 'ldr':
            buf += struct.pack('<H', ldr(ins[1], pool + 4 * ins[2], at))
        elif k == 'movs':
            buf += struct.pack('<H', 0x2000 | (ins[1] << 8) | ins[2])
        elif k == 'str':
            buf += struct.pack('<H', 0x6000 | (ins[1] << 3) | ins[2])
        elif k == 'ldrr':
            buf += struct.pack('<H', 0x6800 | (ins[2] << 3) | ins[1])
        elif k == 'cmp0':
            buf += struct.pack('<H', 0x2800 | (ins[1] << 8))
        elif k == 'raw':
            buf += struct.pack('<H', ins[1])
        elif k == 'bx':
            buf += struct.pack('<H', 0x4770)
        elif k == 'b':
            buf += struct.pack('<H', 0xe7fe)
    buf += b'\0' * (pool - (start + 2 * len(insns)))
    for v in lits:
        buf += struct.pack('<I', v)
    return bytes(buf)

# ACPU: only the code is loaded; the HCPU writes the vector table to the start
# of RAM6 between hold and release. That is what really verifies "cpu_reset()
# re-reads the vector table on release": if the vector table also came from
# -device loader, the boot reset would read it early and the test would still
# pass with cpu_reset() removed from the release path. Code starts at
# 0x20200200; after reset it sets ready flag 1, enables IRQ 62 (EPIC), IRQ 78
# (mailbox) and IRQ 89 (EZIP) in the NVIC, then spins. The three handlers each
# write a magic value; the IRQ 62 handler also writes the EPIC EOF_IRQ status
# bit 1 to clear it, or the level interrupt would keep re-entering.
acpu = bytearray(0x100)

reset = build(0x20200200, [
    ('ldr', 0, 0), ('movs', 1, 1), ('str', 0, 1),      # ready = 1
    ('ldr', 0, 1), ('ldr', 1, 2), ('str', 0, 1),       # ISER1: IRQ 62
    ('ldr', 0, 3), ('ldr', 1, 4), ('str', 0, 1),       # ISER2: IRQ 78/89
    ('b',),
], [0x20201000, 0xE000E104, 0x40000000, 0xE000E108, 0x02004000])
acpu[0x00:0x00 + len(reset)] = reset

h62 = build(0x20200240, [
    ('ldr', 0, 0), ('ldr', 1, 1), ('str', 0, 1),       # magic62
    ('ldr', 0, 2), ('ldr', 1, 3), ('str', 0, 1),       # ack EOF (W1C)
    ('bx',),
], [0x20201004, 0x62, 0x40007008, 0x10001])
acpu[0x40:0x40 + len(h62)] = h62

h78 = build(0x20200280, [
    ('ldr', 0, 0), ('ldr', 1, 1), ('str', 0, 1),       # magic78
    ('ldr', 0, 2), ('movs', 1, 2), ('str', 0, 1),      # clear C3 ISR
    ('ldr', 0, 3), ('ldr', 1, 4), ('str', 0, 1),       # C4 ITR = 1 (reply)
    ('ldr', 0, 5), ('str', 0, 1),                      # C4 IER = 1
    ('bx',),
], [0x20201008, 0x78, 0x40002038, 0x4000204c, 1, 0x40002048])
acpu[0x80:0x80 + len(h78)] = h78

h89 = build(0x202002c0, [
    ('ldr', 0, 0), ('ldr', 1, 1), ('str', 0, 1),       # magic59
    ('ldr', 0, 2), ('movs', 1, 1), ('str', 0, 1),      # clear INT_STA
    ('ldr', 0, 3), ('movs', 1, 1), ('str', 0, 1),      # clear INT_MASK
    ('bx',),
], [0x20201010, 0x59, 0x40006024, 0x40006028])
acpu[0xc0:0xc0 + len(h89)] = h89

# HCPU: enable its own IRQ 78 first, then write RSTR2 in ResetACPU/ReleaseACPU
# order. Between hold and release, write the ACPU vector table to RAM6 (SP,
# Reset, IRQ 62, IRQ 78 and IRQ 89, five entries), so only a re-fetch on
# release lets the ACPU reach the code at 0x20200200. Then poll the ready flag
# and trigger EPIC EOF, EZIP completion and
# mailbox C3.
# The ACPU's IRQ 78 handler clears C3 and replies with C4; the HCPU's IRQ 78
# handler writes 0x4e and clears C4 -- both directions go through the real
# NVIC, so this is not just ISRPENDING.
hcpu = bytearray(0x1c0)
struct.pack_into('<II', hcpu, 0, 0x20080000, 0x60000009)
struct.pack_into('<I', hcpu, 4 * (16 + 78), 0x60000101)

hbuild = build(0x60000008, [
    ('ldr', 0, 0), ('ldr', 1, 1), ('str', 0, 1),       # enable HCPU IRQ 78
    ('ldr', 0, 2), ('ldr', 1, 3), ('str', 0, 1),       # RSTR2 = hold
    ('ldr', 0, 4), ('ldr', 1, 5), ('str', 0, 1),       # 0x20200000 = SP
    ('ldr', 0, 6), ('ldr', 1, 7), ('str', 0, 1),       # 0x20200004 = Reset
    ('ldr', 0, 8), ('ldr', 1, 9), ('str', 0, 1),       # IRQ 62 vector
    ('ldr', 0, 10), ('ldr', 1, 11), ('str', 0, 1),     # IRQ 78 vector
    ('ldr', 0, 26), ('ldr', 1, 27), ('str', 0, 1),     # IRQ 89 vector
    ('ldr', 0, 12), ('movs', 1, 0), ('str', 0, 1),     # release
    ('ldr', 0, 13),
    ('ldrr', 2, 0), ('cmp0', 2), ('raw', 0xD0FC),      # wait for ready
    ('ldr', 0, 14), ('ldr', 1, 15), ('str', 0, 1),     # EPIC SETTING = 1
    ('ldr', 0, 16), ('ldr', 1, 17), ('str', 0, 1),     # AHB_MEM
    ('ldr', 0, 18), ('movs', 1, 1), ('str', 0, 1),     # START -> EOF
    ('ldr', 0, 19), ('ldr', 1, 20), ('str', 0, 1),     # mailbox C3 ITR
    ('ldr', 0, 21), ('str', 0, 1),                     # mailbox C3 IER
    ('ldr', 0, 22), ('movs', 1, 1), ('str', 0, 1),     # EZIP INT_EN
    ('ldr', 0, 23), ('ldr', 1, 24), ('str', 0, 1),     # EZIP SRC_ADDR
    ('ldr', 0, 25), ('movs', 1, 1), ('str', 0, 1),     # EZIP START -> IRQ 89
    ('b',),
], [0xE000E108, 0x4000, 0x40000004, 0x80000000,
    0x20200000, 0x20280000, 0x20200004, 0x20200201,
    0x20200138, 0x20200241, 0x20200178, 0x20200281,
    0x40000004, 0x20201000, 0x4000700c, 1,
    0x400070dc, 0x20001000, 0x40007000, 0x40002034,
    2, 0x40002030, 0x40006020, 0x40006004, 0xfffffff0,
    0x40006000, 0x202001a4, 0x202002c1])
hcpu[0x08:0x08 + len(hbuild)] = hbuild

hirq = build(0x60000100, [
    ('ldr', 0, 0), ('ldr', 1, 1), ('str', 0, 1),       # magic4e
    ('ldr', 0, 2), ('movs', 1, 1), ('str', 0, 1),      # clear C4 ISR
    ('bx',),
], [0x2020100c, 0x4e, 0x40002050])
hcpu[0x100:0x100 + len(hirq)] = hirq

open(f'{out}/hcpu.bin', 'wb').write(hcpu)
open(f'{out}/acpu.bin', 'wb').write(acpu)
PY

    sock=$(mktemp -u)
    log=$(mktemp)
    mon=$(mktemp)
    timeout 30 "$BUILD/qemu-system-arm" -M sf32lb58x -accel tcg \
        -display none -serial none -S \
        -monitor unix:$sock,server=on,wait=off \
        -device loader,file=$dir/hcpu.bin,addr=0x60000000 \
        -device loader,file=$dir/acpu.bin,addr=0x20200200 \
        > "$log" 2>&1 &
    qpid=$!

    for _ in $(seq 1 100); do
        [ -S "$sock" ] && break
        kill -0 "$qpid" 2>/dev/null || break
        sleep 0.1
    done

    printf 'cont\n' | timeout 10 nc -U -q 1 "$sock" >/dev/null 2>&1
    sleep 0.6
    printf 'stop\nxp /1xw 0x20201000\nxp /1xw 0x20201004\nxp /1xw 0x20201008\nxp /1xw 0x2020100c\nxp /1xw 0x20201010\n' \
        | timeout 10 nc -U -q 1 "$sock" > "$mon" 2>&1

    kill "$qpid" 2>/dev/null
    wait "$qpid" 2>/dev/null
    rm -f "$sock"

    if grep -q '20201000: 0x00000001' "$mon" && \
       grep -q '20201004: 0x00000062' "$mon" && \
       grep -q '20201008: 0x00000078' "$mon" && \
       grep -q '2020100c: 0x0000004e' "$mon" && \
       grep -q '20201010: 0x00000059' "$mon"; then
        pass "ACPU runs; EPIC IRQ 62, EZIP IRQ 89 and both mailbox directions all go through the real NVIC"
    else
        fail "ACPU did not run to completion: expected 1, 0x62 from IRQ 62, 0x78 from IRQ 78, ack 0x4e, EZIP 0x59"
        sed 's/^/         /' "$mon" | tail -6
        sed 's/^/         /' "$log" | tail -6
    fi
    rm -rf "$dir" "$log" "$mon"
fi
echo

if [ "$SCOPE" != "all" ]; then
    echo "[9]-[19] skipped: SIFLI_VERIFY_SCOPE=$SCOPE"
    echo
else
# ------------------------------------------------------- 9. real-board firmware
# This item is the real acceptance.
#
# Items 6 and 7 only read a few registers structurally; a wrong model still
# passes them (the DWT mapping bug in DESIGN.md §12.2 fooled all of
# them). Only here -- SDK-built real-board firmware, not one line changed --
# can show that the whole HAL really runs on the model: clock tree, power,
# RTC, MPI, audio, console, all the way to main() and the RT-Thread shell.
#
# And commands have to be typed at the prompt -- this is the only place that
# verifies the **receive** path. The console opens uart1 in DMA mode
# (board.conf's CONFIG_BSP_UART1_RX_USING_DMA); bytes must go through USART's
# dma-rx request line, the DMA channel, and the IDLE interrupt that infers the
# length, to reach the shell. Break any link and the prompt still prints, but
# typing does nothing.
#
# Both boards run the same example; only the link address differs. a128r16
# copies code into MPI1 PSRAM and runs it there (flash-base defaults to
# 0x10000000); n16r8 executes in place from MPI2 NOR (flash-base=0x12020000).
# The latter is the real-hardware acceptance for separate MPI1 PSRAM and MPI2
# NOR mappings; qtest can prove the address space but not that the CPU really
# takes vectors there and starts.
#
# Build the firmware with scons:
#   cd <SDK>/example/get-started/hello_world/rtt/project
#   scons --board=sf32lb52-lcd_a128r16_hcpu -j8
#   scons --board=sf32lb52-lcd_n16r8_hcpu -j8
boot_hello_fw() {
    local machine=$1 fw=$2 label=$3
    local fifo log qpid out missing

    if [ "$fw" = "-" ]; then
        skip "${label:+$label }skipped on request"
        return
    elif [ ! -f "$fw" ]; then
        skip "${label:+$label }firmware is missing; build it with scons first: $fw"
        return
    fi

    # No -semihosting: the firmware must go through the real HAL UART driver and
    # our USART model, with output going through the chardev to stdout.
    # -semihosting would bypass exactly what is being verified.
    #
    # -serial stdio -monitor none rather than -nographic: the latter is mon:stdio,
    # so input first goes through the monitor's mux and typed characters take
    # another path. The "-serial" path is precisely what this item verifies.
    #
    # The firmware reaches the shell and waits for input forever, so it can only be
    # killed after watching the output. Otherwise this item would wait out the full
    # 60 seconds -- in practice it is done in 3.
    fifo=$(mktemp -u)
    log=$(mktemp)
    mkfifo "$fifo"

    # The FIFO is opened read-write (<>): O_RDWR opens it without blocking, and as
    # long as this fd is open the write end is never fully closed. If it closed,
    # QEMU would read EOF on stdin, shut the serial port down, and later writes
    # would go nowhere.
    exec 3<>"$fifo"
    timeout 60 "$BUILD/qemu-system-arm" -M "$machine" \
        -display none -serial stdio -monitor none \
        -kernel "$fw" < "$fifo" > "$log" 2>&1 &
    qpid=$!

    # 600 x 0.1s, matching the timeout above
    for _ in $(seq 1 600); do
        grep -q 'msh />' "$log" 2>/dev/null && break
        kill -0 "$qpid" 2>/dev/null || break   # QEMU exited on its own (error); stop waiting
        sleep 0.1
    done

    # Type the command only after the prompt appears, then wait for the shell's
    # response, not just the echo of the command. "RT-Thread shell commands:" is
    # the first line of msh_help() (finsh/msh.c).
    printf 'help\r' >&3
    for _ in $(seq 1 150); do
        grep -q 'RT-Thread shell commands:' "$log" 2>/dev/null && break
        kill -0 "$qpid" 2>/dev/null || break
        sleep 0.1
    done

    kill "$qpid" 2>/dev/null
    wait "$qpid" 2>/dev/null
    exec 3>&-
    rm -f "$fifo"

    # sed strips the ANSI colour codes from RT-Thread logs (ESC[32;22m...)
    out=$(sed 's/\x1b\[[0-9;]*m//g' "$log")
    rm -f "$log"

    missing=""
    echo "$out" | grep -q "Hello world"              || missing="$missing main() output"
    echo "$out" | grep -q "msh />"                   || missing="$missing msh prompt"
    echo "$out" | grep -q "RT-Thread shell commands:" \
        || missing="$missing the response to typing help (receive path not working)"
    if [ -z "$missing" ]; then
        pass "${label:+$label }boots to main(); the msh prompt accepts input and answers help with the command table"
    else
        fail "${label:+$label }did not see: $missing. Last lines:"
        echo "$out" | tail -6 | sed 's/^/         /'
    fi
}

echo "[9] real-board firmware (sf32lb52-lcd_a128r16 hello_world)"
REAL_FW=${SIFLI_REAL_FW:-/mnt/e/code2/SiFli-SDK/example/get-started/hello_world/rtt/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf}
boot_hello_fw sf32lb52x "$REAL_FW" ""
echo

echo "[9b] real-board firmware (sf32lb52-lcd_n16r8 hello_world, code in MPI2 NOR)"
N16R8_FW=${SIFLI_N16R8_FW:-$HOME/code/sifli-sdk/example/get-started/hello_world/rtt/project/build_sf32lb52-lcd_n16r8_hcpu/main.elf}
boot_hello_fw "sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x800000" \
    "$N16R8_FW" "n16r8"
echo

# ---------------------------------------------------- 10. real-board firmware: EZIP
# Item 9 proves the firmware runs; this item proves it **produces the right
# result**.
#
# example/hal/ezip ships test vectors and expected assets: main() runs the EZIP
# private format (polling), the EZIP private format (interrupt), LZ4 and GZIP in
# turn, and memcmps each decoded buffer against the expected asset, printing
# "[EZIP]Output is correct." only on a match. All four lines mean the three
# decode paths (host tool / LZ4 / GZIP) and the two completion handshakes
# (polling INT_MASK; interrupt via INT_EN -> IRQ 89 -> semaphore) all work.
#
# Item 7 cannot replace this: qtest feeds in a bitstream it assembled itself,
# whereas here the **SDK's own assets and the HAL call sequence are
# untouched**, and the private-format case really spawns ezip_linux.
#
# The two private-format cases pass the tool path to a machine property, so the
# whole item is skipped when the tool is missing -- that half cannot be
# verified, and the rest is not worth running alone.
#
# The firmware never leaves while(1), so it is killed after watching the output.
#
# Build:
#   cd <SDK>/example/hal/ezip/project
#   scons --board=sf32lb52-lcd_a128r16_hcpu -j8
echo "[10] real-board firmware (sf32lb52-lcd_a128r16 ezip)"
EZIP_FW=${SIFLI_EZIP_FW:-/mnt/e/code2/SiFli-SDK/example/hal/ezip/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf}
EZIP_TOOL=${SIFLI_EZIP_TOOL:-/mnt/e/code2/SiFli-SDK/tools/png2ezip/ezip_linux}
if [ "$EZIP_FW" = "-" ]; then
    skip "skipped on request"
elif [ ! -f "$EZIP_FW" ]; then
    skip "firmware is missing; build it with scons first: $EZIP_FW"
elif [ ! -x "$EZIP_TOOL" ]; then
    skip "cannot find the host decoder $EZIP_TOOL"
else
    fifo=$(mktemp -u)
    log=$(mktemp)
    mkfifo "$fifo"
    # Same as item 9: keep the stdin end open so the chardev is not removed on EOF.
    exec 3<>"$fifo"
    timeout 120 "$BUILD/qemu-system-arm" -M "sf32lb52x,ezip-tool=$EZIP_TOOL" \
        -display none -serial stdio -monitor none \
        -kernel "$EZIP_FW" < "$fifo" > "$log" 2>&1 &
    qpid=$!

    for _ in $(seq 1 1200); do
        [ "$(grep -c 'Output is correct' "$log" 2>/dev/null)" -ge 4 ] && break
        grep -q 'Output is incorrect' "$log" 2>/dev/null && break
        kill -0 "$qpid" 2>/dev/null || break
        sleep 0.1
    done

    kill "$qpid" 2>/dev/null
    wait "$qpid" 2>/dev/null
    exec 3>&-
    rm -f "$fifo"

    out=$(sed 's/\x1b\[[0-9;]*m//g' "$log")
    rm -f "$log"

    ok=$(echo "$out" | grep -c '\[EZIP\]Output is correct\.')
    bad=$(echo "$out" | grep -c '\[EZIP\]Output is incorrect\.')
    if [ "$ok" -eq 4 ] && [ "$bad" -eq 0 ]; then
        pass "all four decode paths (private, private-IRQ, LZ4, GZIP) match the assets byte for byte"
    else
        fail "$ok/4 passed, $bad reported an error. Last lines:"
        echo "$out" | tail -6 | sed 's/^/         /'
    fi
fi
echo

# ---------------------------------------------------- 11. real-board firmware: EPIC
# Item 9 proves the firmware runs, item 10 proves decoding decodes correctly,
# and this item proves **the pixels drawn are correct** -- with the SDK's own
# example and the SDK's own EPIC HAL call sequence.
#
# example/hal/epic does two-level alpha blending (blue foreground 150x100 at
# (50,50), red background 150x100 at (100,100), both alpha=128, output 250x200
# into a 390-pixel-wide full-screen buffer); all three buffers live in PSRAM
# (L2_NON_RET_BSS_SECT -> .RW_PSRAM_NON_RET). So this item verifies EPIC fill,
# layer placement and alpha blending, plus the path between PSRAM and EPIC (the
# CPU address for AHB_MEM, the SBUS alias for the layer SRC).
#
# The example does not check pixels itself, only the HAL return values, so the
# output buffer is read back and compared here. Sample points are picked by
# region: canvas (black), foreground only (50% blue), background only (50%
# red), and the overlap (red over blue, 0x8008). The exact blended value
# depends on how the model rounds; a difference at these points means the layer
# placement or the blend order is wrong.
#
# The firmware never leaves while(1): wait for "EPIC blend succeeded", stop the
# machine from the monitor to read memory, then quit.
#
# Build:
#   cd <SDK>/example/hal/epic/project
#   scons --board=sf32lb52-lcd_a128r16_hcpu -j8
echo "[11] real-board firmware (sf32lb52-lcd_a128r16 epic)"
EPIC_FW=${SIFLI_EPIC_FW:-/mnt/e/code2/SiFli-SDK/example/hal/epic/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf}
ARM_NM=${SIFLI_ARM_NM:-arm-none-eabi-nm}
if [ "$EPIC_FW" = "-" ]; then
    skip "skipped on request"
elif [ ! -f "$EPIC_FW" ]; then
    skip "firmware is missing; build it with scons first: $EPIC_FW"
elif ! command -v "$ARM_NM" >/dev/null 2>&1; then
    skip "cannot find $ARM_NM -- the output buffer address must be read from the firmware symbol table"
else
    # The output buffer address is fixed at link time (__PSRAM_BASE), so read it
    # from the symbol table instead of hard-coding it. The row width comes from the
    # board's LCD_HOR_RES_MAX=390 (the example's "LCD Info: Width=390" too);
    # RGB565, so a row is 780 bytes.
    buf2=$("$ARM_NM" "$EPIC_FW" 2>/dev/null | awk '$3 == "buffer2" {print $1}')
    ROW=780
    if [ -z "$buf2" ]; then
        fail "cannot read buffer2's address"
    else
        ser=$(mktemp)
        mon=$(mktemp)
        monout=$(mktemp)
        fifo=$(mktemp -u)
        mkfifo "$fifo"

        exec 3<>"$fifo"
        timeout 120 "$BUILD/qemu-system-arm" -M sf32lb52x \
            -display none -serial "file:$ser" -monitor stdio \
            -kernel "$EPIC_FW" < "$fifo" > "$monout" 2>&1 &
        qpid=$!

        for _ in $(seq 1 900); do
            grep -q 'EPIC blend succeeded' "$ser" 2>/dev/null && break
            grep -q 'EPIC blend failed' "$ser" 2>/dev/null && break
            kill -0 "$qpid" 2>/dev/null || break
            sleep 0.1
        done

        # Stop the machine before reading memory. The read uses /1wx (word), so sample
        # x values are even and both pixels in a word fall in the same region, making
        # the expected value the same value written twice.
        {
            printf 'stop\n'
            while read -r x y want what; do
                [ -n "$x" ] || continue
                printf 'xp /1wx 0x%08x\n' \
                       $(( 0x$buf2 + y * ROW + x * 2 ))
            done <<'EOF'
10  10  0x00000000 canvas (top left)
260 60  0x00000000 canvas (right)
74  74  0x00100010 foreground only -- blue at alpha 128
198 74  0x00100010 foreground only (right edge)
240 124 0x80008000 background only -- red at alpha 128
148 196 0x80008000 background only (bottom edge)
150 124 0x80088008 foreground/background overlap
EOF
            printf 'quit\n'
        } >&3

        wait "$qpid" 2>/dev/null
        exec 3>&-
        rm -f "$fifo"

        got=$(sed 's/\x1b\[[0-9;]*m//g' "$monout" \
                  | grep -o '^00000000[0-9a-f]*: 0x[0-9a-f]*' | awk '{print $2}')
        rm -f "$monout"

        bad=""
        exec 5<<<"$got"
        while read -r x y want what; do
            [ -n "$x" ] || continue
            read -r have <&5
            [ "$have" = "$want" ] || bad="$bad; $what expected $want got ${have:-<unreadable>}"
        done <<'EOF'
10  10  0x00000000 canvas (top left)
260 60  0x00000000 canvas (right)
74  74  0x00100010 foreground only -- blue at alpha 128
198 74  0x00100010 foreground only (right edge)
240 124 0x80008000 background only -- red at alpha 128
148 196 0x80008000 background only (bottom edge)
150 124 0x80088008 foreground/background overlap
EOF
        exec 5<&-

        if [ -z "$bad" ]; then
            pass "fill, layer placement and alpha blending: all 7 sample pixels match"
        else
            fail "blend result is wrong: $bad. Last serial lines:"
            sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -4 | sed 's/^/         /'
        fi
        rm -f "$ser"
    fi
fi
echo

# ------------------------------------------- 12. real-board firmware: 56x ramless
# The 56x board's RGB panel has no GRAM: LCDC scans SRAM line buffers and PTC1
# refills them from the PSRAM frame buffer once per frame, so a draw completes
# on the PTC1 interrupt, not LCDC EOF (DESIGN.md §9.6). If the PTC model
# never reports the frame done, the firmware's draw_core() hits
# lcd_timeout_error and asserts. On the 56x, EPIC layer addresses also skip
# the 52x SBUS shift (§8.2), so this item pins both cross-series differences.
#
# Pixels come from the screendump PPM, not from buffer2: the on-screen pixels
# can only have been drawn by sifli_lcdc_render_layer() at a PTC frame
# boundary, whereas buffer2 already holds its value when EPIC finishes
# blending and proves nothing about the draw path.
#
# Build:
#   cd <SDK>/example/hal/epic/project
#   scons --board=sf32lb56-lcd_n16r12n1_hcpu -j8
echo "[12] real-board firmware (sf32lb56-lcd_n16r12n1 epic + ramless DPI)"
EPIC56_FW=${SIFLI_EPIC56_FW:-$HOME/code/sifli-sdk/example/hal/epic/project/build_sf32lb56-lcd_n16r12n1_hcpu/main.elf}
if [ "$EPIC56_FW" = "-" ]; then
    skip "skipped on request"
elif [ ! -f "$EPIC56_FW" ]; then
    skip "firmware is missing; build it with scons first: $EPIC56_FW"
elif ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "no nc with -U support; cannot send screendump to the monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "no python3; cannot parse PPM"
else
    ser=$(mktemp)
    sock=$(mktemp -u)
    log=$(mktemp)
    ppm=$(mktemp -u).ppm

    timeout 120 "$BUILD/qemu-system-arm" -M sf32lb56x \
        -display none -serial "file:$ser" \
        -monitor unix:$sock,server=on,wait=off \
        -kernel "$EPIC56_FW" > "$log" 2>&1 &
    qpid=$!

    for _ in $(seq 1 900); do
        grep -q 'draw_rect_async called' "$ser" 2>/dev/null && break
        grep -q 'EPIC blend failed' "$ser" 2>/dev/null && break
        kill -0 "$qpid" 2>/dev/null || break
        sleep 0.1
    done

    # The screenshot must wait for PTC to draw the layer into LCDC's shadow frame
    # buffer. Poll until the pixels match instead of a fixed sleep -- the first
    # frame may not have arrived yet on a slow CI machine.
    got=""
    for _ in $(seq 1 20); do
        rm -f "$ppm"
        printf 'screendump %s\n' "$ppm" | timeout 10 nc -U -q 1 "$sock" \
            >/dev/null 2>&1
        for _ in $(seq 1 30); do
            [ -s "$ppm" ] && break
            sleep 0.1
        done
        got=$(python3 - "$ppm" <<'PY' 2>&1
import sys

try:
    raw = open(sys.argv[1], 'rb').read()
except OSError:
    print('no screenshot captured')
    sys.exit()
if raw[:2] != b'P6':
    print('not a P6 PPM')
    sys.exit()

i, tok = 2, []
while len(tok) < 3:
    while raw[i:i + 1].isspace():
        i += 1
    if raw[i:i + 1] == b'#':
        while raw[i:i + 1] and raw[i:i + 1] != b'\n':
            i += 1
        continue
    j = i
    while raw[j:j + 1] and not raw[j:j + 1].isspace():
        j += 1
    if j == i:
        print('failed to parse the PPM header')
        sys.exit()
    tok.append(int(raw[i:j]))
    i = j
i += 1
w, h = tok[0], tok[1]

# The pitch is pixman's 4-byte alignment; try both as in [8] and trust the file
# length.
tight, aligned = w * 3, (w * 3 + 3) & ~3
if len(raw) - i == tight * h:
    pitch = tight
elif len(raw) - i == aligned * h:
    pitch = aligned
else:
    print('PPM data length does not match')
    sys.exit()

def px(x, y):
    o = i + y * pitch + x * 3
    return tuple(raw[o:o + 3])

# Expected values are derived from the firmware's RGB565 constants, not copied
# from the screenshot: a 5-bit channel value 16 expands to 16*255/31~132 in 8
# bits; alpha 128 over black gives 132*128/255~66; the overlap is blue over
# red, giving (132,0,66).
checks = [
    (60, 60, (0, 0, 132), 'foreground only (blue alpha 128)'),
    (120, 120, (132, 0, 66), 'foreground/background overlap'),
    (220, 180, (132, 0, 0), 'background only (red alpha 128)'),
    (300, 300, (0, 0, 0), 'canvas'),
]
if (w, h) != (1024, 600):
    print('size is %dx%d, expected 1024x600' % (w, h))
else:
    for x, y, want, what in checks:
        have = px(x, y)
        if have != want:
            print('%s: (%d,%d) is %s, expected %s' % (what, x, y, have, want))
            break
    else:
        print('pass')
PY
)
        [ "$got" = pass ] && break
        sleep 0.2
    done

    kill "$qpid" 2>/dev/null
    wait "$qpid" 2>/dev/null
    rm -f "$sock"

    bad=""
    for m in 'EPIC blend succeeded' 'draw_rect_async called'; do
        grep -q "$m" "$ser" 2>/dev/null || bad="$bad; serial did not show \"$m\""
    done
    if grep -qE 'draw_core timeout|lcd_timeout_error|Assertion failed|fatal error' \
            "$ser" 2>/dev/null; then
        bad="$bad; serial shows a draw timeout/assertion"
    fi

    if [ "$got" = pass ] && [ -z "$bad" ]; then
        pass "1024x600 DPI frame drawn to screen; all four EPIC sample colours match"
    else
        fail "56x frame is wrong: ${got}${bad}"
        sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -4 | sed 's/^/         /'
    fi
    rm -f "$ser" "$log" "$ppm"
fi
echo

# ------------------------------------------- 13. real-board firmware: 56x tick, two paths
# The 56x lacks the 52x fixed HRC48/60 source: drv_common.c defines
# SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT only for 52x/57x, so the tick takes
# one of two RCC paths:
#   - BSP_PM_FREQ_SCALING undefined: SysTick counts HCLK, LOAD = HCLK/1000;
#   - defined: SysTick counts the tick clock (LXT/2 = 16 kHz), LOAD = 16.
# The firmware configures RCC differently for the two, so running only one
# silently breaks the other (that is how the 52x was found with refclk
# unconnected and its frame loop 25x too fast).
#
# sf32lb56-lcd_n16r12n1 is a ramless LCD, and the SDK's drv_lcd.c forbids
# enabling BSP_USING_RAMLESS_LCD and BSP_PM_FREQ_SCALING together; with
# BSP_USING_PM on, the idle thread enters standby, which the model does not
# implement yet (the PC stays in sifli_standby_handler and the tick freezes).
# So this item uses hello_world, turns the tick branch on alone and leaves the
# PM framework off: it verifies the tick clock chain, not PM sleep. Build
# instructions are in the 56x tick two-path section of build-and-verify.md.
#
# Observation: take rt_tick from the symbol table and read it twice from the
# monitor about 3 wall-clock seconds apart. At 1 kHz the difference is about
# 3000; a misconnected tick clock (HCLK/16 = 15 MHz) or an unconnected one (0)
# is far outside the band.
echo "[13] real-board firmware (56x tick, two paths: HCLK / FREQ_SCALING)"
TICK56_HCLK=${SIFLI_TICK56_FW_HCLK:-$HOME/build-sifli-fw/tick56-hclk/main.elf}
TICK56_REF=${SIFLI_TICK56_FW_REFCLK:-$HOME/build-sifli-fw/tick56-refclk/main.elf}
TICK_NM=${SIFLI_ARM_NM:-arm-none-eabi-nm}
if ! command -v "$TICK_NM" >/dev/null 2>&1; then
    skip "cannot find $TICK_NM -- rt_tick's address must be read from the symbol table"
else
    for pair in "HCLK:$TICK56_HCLK:0" "FREQ_SCALING:$TICK56_REF:1"; do
        name=${pair%%:*}
        rest=${pair#*:}
        elf=${rest%%:*}
        want_ref=${rest##*:}

        if [ ! -f "$elf" ]; then
            skip "$name firmware is missing: $elf (see build-and-verify.md for how to build it)"
            continue
        fi
        addr=$("$TICK_NM" "$elf" 2>/dev/null \
                   | awk '$3 == "rt_tick" {print $1}')
        if [ -z "$addr" ]; then
            fail "$name: the symbol table has no rt_tick"
            continue
        fi
        # hal_delay_us_timer is defined only with FREQ_SCALING and a non-fixed source,
        # so use it to confirm this ELF really built that branch -- otherwise both runs
        # could be the same configuration.
        if "$TICK_NM" "$elf" 2>/dev/null | grep -q 'hal_delay_us_timer'; then
            have_ref=1
        else
            have_ref=0
        fi
        if [ "$want_ref" -ne "$have_ref" ]; then
            fail "$name: the ELF's tick branch is not the expected one (FREQ_SCALING=$have_ref)"
            continue
        fi

        ser=$(mktemp); mon=$(mktemp); fifo=$(mktemp -u)
        mkfifo "$fifo"
        exec 4<>"$fifo"
        timeout 40 "$BUILD/qemu-system-arm" -M sf32lb56x -display none \
            -serial "file:$ser" -monitor stdio -kernel "$elf" \
            < "$fifo" > "$mon" 2>&1 &
        qpid=$!
        booted=0
        for _ in $(seq 1 400); do
            if grep -q 'msh />' "$ser" 2>/dev/null; then
                booted=1
                break
            fi
            kill -0 "$qpid" 2>/dev/null || break
            sleep 0.1
        done
        if [ "$booted" -eq 1 ]; then
            {
                printf 'stop\nxp /1xw 0x%s\ncont\n' "$addr"
                sleep 3
                printf 'stop\nxp /1xw 0x%s\nquit\n' "$addr"
            } >&4
        else
            printf 'quit\n' >&4
        fi
        wait "$qpid" 2>/dev/null
        exec 4>&-
        rm -f "$fifo"

        if [ "$booted" -ne 1 ]; then
            fail "$name: serial never reached the msh prompt"
            sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -3 | sed 's/^/         /'
            rm -f "$ser" "$mon"
            continue
        fi

        vals=$(sed 's/\x1b\[[0-9;]*m//g' "$mon" \
                   | grep -oE '^[0-9a-f]{8,}: 0x[0-9a-f]+' \
                   | awk '{print $2}' | tail -2)
        rm -f "$ser" "$mon"
        if [ "$(printf '%s\n' "$vals" | grep -c .)" -ne 2 ]; then
            fail "$name: cannot read rt_tick twice (${vals:-none})"
            continue
        fi
        t0=$(printf '%s\n' "$vals" | sed -n 1p)
        t1=$(printf '%s\n' "$vals" | sed -n 2p)
        delta=$(( t1 - t0 ))
        if [ "$delta" -ge 2400 ] && [ "$delta" -le 3600 ]; then
            pass "$name: $delta ticks in 3 seconds (~$((delta / 3)) Hz); tick path correct"
        else
            fail "$name: only $delta ticks in 3 seconds ($t0 -> $t1), expected about 3000"
        fi
    done
fi
echo

# ---------------------------------------- 14. real-board firmware: touch interrupt chain
# None of the real-firmware items above touch the touchscreen, so the touch
# chain was verified only by qtest -- and qtest is exactly what cannot see its
# last hop.
#
# The chain is: FT6146 pulls the interrupt line low -> GPIO1's PA31 latches the
# falling edge -> NVIC line 84 (GPIO1_IRQn = 84,
# drivers/cmsis/sf32lb52x/register.h:120) -> the CPU takes exception 100
# (NVIC_FIRST_IRQ 16 + 84) -> the driver ISR posts a semaphore -> the touch
# thread reads the point -> rt_kprintf("Touch down [x,y]"). The second half of
# that path (GPIO's output line, NVIC wiring, IRQ number) is **structurally**
# invisible to qtest: qtest-touch.py runs -accel qtest, which uses the fake
# vCPU in accel/dummy-cpus.c and executes no guest instruction, so it cannot
# observe whether the NVIC received anything or the CPU took the exception.
# Only real firmware on a real CPU can pin that hop down.
#
# The assertion is that serial log line. A wrong IRQ number, a broken
# sysbus_connect_irq or a GPIO qemu_set_irq that drives nothing all look the
# same: the interrupt never arrives and the line never appears -- while the
# rest of the firmware keeps running (LCD refresh, main loop), so skipping
# this line misses it.
#
# Example: example/rt_driver (its README calls it a "display module debug
# program"); main() starts a touch thread, hooks rt_device_set_rx_indicate,
# waits on the interrupt with rt_sem_take and prints when it arrives.
# Build:
#   cd <SDK>/example/rt_driver/project
#   scons --board=sf32lb52-lcd_a128r16_hcpu -j8
#
# Touch is injected through the monitor's qom-set (touch-x/touch-y/touch-down
# are plain properties added by touch_panel_init on the ft6146). Injection
# must wait until tp_init attaches the interrupt pin: rt_touch_irq_pin_attach
# runs only after the ID is read, so wait for the "ft6146 id_L=" line. The
# default firmware uses the /mnt/e tree from [9]-[11] (the only one with a
# prebuilt main.elf on this machine); with ~/code/sifli-sdk, run scons first
# and point SIFLI_RTDRV_FW there.
echo "[14] real-board firmware (sf32lb52-lcd_a128r16 rt_driver: touch interrupt chain)"
RTDRV_FW=${SIFLI_RTDRV_FW:-/mnt/e/code2/SiFli-SDK/example/rt_driver/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf}
if [ "$RTDRV_FW" = "-" ]; then
    skip "skipped on request"
elif [ ! -f "$RTDRV_FW" ]; then
    skip "firmware is missing; build it with scons first: $RTDRV_FW"
else
    ser=$(mktemp)
    mon=$(mktemp)
    fifo=$(mktemp -u)
    mkfifo "$fifo"

    # The touch chip is a board matter, not something the machine creates -- that
    # -device line is the board-level wiring: on i2c1, interrupt to GPIO1's PA31.
    # Same one qtest-touch.py uses in [7].
    exec 3<>"$fifo"
    timeout 120 "$BUILD/qemu-system-arm" -M sf32lb52x \
        -display none -serial "file:$ser" -monitor stdio \
        -device ft6146,id=touch,bus=i2c1,irqchip=gpio1,irq-pin=31 \
        -kernel "$RTDRV_FW" < "$fifo" > "$mon" 2>&1 &
    qpid=$!

    seen_id=0
    for _ in $(seq 1 900); do
        if grep -q 'ft6146 id_L=' "$ser" 2>/dev/null; then
            seen_id=1
            break
        fi
        kill -0 "$qpid" 2>/dev/null || break
        sleep 0.1
    done

    # Inject only after seeing the line before attach: the IRQ pin is connected
    # only after id_L, and pulling the line low earlier loses the edge before PA31
    # is configured, which looks like "the interrupt never came".
    if [ "$seen_id" -eq 1 ]; then
        # attach follows that log line immediately; allow a little margin before
        # injecting so it does not come first
        sleep 1

        # Set the coordinates before pressing: they are published with the registers
        # only on a press.
        {
            printf 'qom-set /machine/peripheral/touch touch-x 120\n'
            printf 'qom-set /machine/peripheral/touch touch-y 200\n'
            printf 'qom-set /machine/peripheral/touch touch-down true\n'
        } >&3

        for _ in $(seq 1 100); do
            grep -q 'Touch down \[120,200\]' "$ser" 2>/dev/null && break
            kill -0 "$qpid" 2>/dev/null || break
            sleep 0.1
        done
    fi

    printf 'quit\n' >&3
    wait "$qpid" 2>/dev/null
    exec 3>&-
    rm -f "$fifo"

    out=$(sed 's/\x1b\[[0-9;]*m//g' "$ser")
    rm -f "$ser" "$mon"

    # Assert the coordinates too: accepting any "touch happened" would also pass
    # when the registers report some other point.
    if [ "$seen_id" -ne 1 ]; then
        fail "never saw 'ft6146 id_L='; nothing was injected (the chain may not be initialised yet). Last serial lines:"
        echo "$out" | tail -6 | sed 's/^/         /'
    elif echo "$out" | grep -q 'Touch down \[120,200\]'; then
        pass "the injected press went GPIO1 PA31 -> NVIC 84 -> ISR -> semaphore and reported the coordinates"
    elif ! echo "$out" | grep -q 'touch_re: Opened'; then
        fail "the touch device did not open; the firmware may not have booted. Last serial lines:"
        echo "$out" | tail -6 | sed 's/^/         /'
    else
        fail "the touch device opened but no interrupt arrived (never saw 'Touch down [120,200]'). Last serial lines:"
        echo "$out" | tail -6 | sed 's/^/         /'
    fi
fi
echo

# ------------------------------------- 15/16. real-board firmware: 57x / 58x EPIC
# Both acceptance boards have a QSPI CO5300 panel (390x450), so -device
# sifli-lcd-panel is used and the LCDC command/frame path runs instead of the
# 56x ramless one. Each boot path has a model block 52x/56x do not need
# (DESIGN.md §12.8): 57x does BT_MAC RC calibration, EFUSEC PKGID and MPI
# OPSRAM calibration first; 58x takes vectors from PSRAM1 and copies the RETM
# veneer in. Miss any block and serial shows an assertion or stops halfway,
# never reaching "draw_rect_async called".
#
# Pixels are read from buffer2's symbol address, with the same sample points as
# [11]: the example lays the same 390x450 output onto the LCD and the EPIC
# blend lands in buffer2 first; 57x's buffer2 is in PSRAM1 and 58x's in PSRAM2
# (both fixed at link time, read from the symbol table).
epic_qspi_series() {
    local machine=$1 fw=$2 label=$3
    local buf2 row=780 ser monout fifo qpid got bad x y want what have_val
    local -a have

    buf2=$("$ARM_NM" "$fw" 2>/dev/null | awk '$3 == "buffer2" {print $1}')
    if [ -z "$buf2" ]; then
        fail "$label: cannot read buffer2's address"
        return
    fi

    ser=$(mktemp)
    monout=$(mktemp)
    fifo=$(mktemp -u)
    mkfifo "$fifo"

    exec 3<>"$fifo"
    timeout 180 "$BUILD/qemu-system-arm" -M "$machine" \
        -device sifli-lcd-panel -display none \
        -serial "file:$ser" -monitor stdio \
        -kernel "$fw" < "$fifo" > "$monout" 2>&1 &
    qpid=$!

    for _ in $(seq 1 1200); do
        grep -q 'draw_rect_async called' "$ser" 2>/dev/null && break
        grep -q 'EPIC blend failed' "$ser" 2>/dev/null && break
        kill -0 "$qpid" 2>/dev/null || break
        sleep 0.1
    done

    {
        printf 'stop\n'
        while read -r x y want what; do
            [ -n "$x" ] || continue
            printf 'xp /1wx 0x%08x\n' $(( 0x$buf2 + y * row + x * 2 ))
        done <<'EOF'
10  10  0x00000000 canvas (top left)
260 60  0x00000000 canvas (right)
74  74  0x00100010 foreground only -- blue at alpha 128
198 74  0x00100010 foreground only (right edge)
240 124 0x80008000 background only -- red at alpha 128
148 196 0x80008000 background only (bottom edge)
150 124 0x80088008 foreground/background overlap
EOF
        printf 'quit\n'
    } >&3

    wait "$qpid" 2>/dev/null
    exec 3>&-
    rm -f "$fifo"

    got=$(sed 's/\x1b\[[0-9;]*m//g' "$monout" \
              | grep -o '^00000000[0-9a-f]*: 0x[0-9a-f]*' | awk '{print $2}')
    rm -f "$monout"
    mapfile -t have <<< "$got"

    bad=""
    for m in 'HAL_EPIC_Init ok' 'Starting EPIC blend demo...' \
             'EPIC blend succeeded' 'Found lcd co5300 id:331100h' \
             'LCD Info: Width=390, Height=450, BPP=16' \
             'draw_rect_async called'; do
        grep -qF "$m" "$ser" 2>/dev/null || bad="$bad; serial did not show \"$m\""
    done
    if grep -qE 'Assertion failed|HAL_AssertFailed|fatal error|hard fault' \
            "$ser" 2>/dev/null; then
        bad="$bad; serial shows an assertion/exception"
    fi

    if [ -n "$bad" ]; then
        fail "$label did not start correctly: $bad. Last serial lines:"
        sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -6 | sed 's/^/         /'
        rm -f "$ser"
        return
    fi

    bad=""
    local i=0
    while read -r x y want what; do
        [ -n "$x" ] || continue
        have_val=${have[$i]-}
        [ "$have_val" = "$want" ] || \
            bad="$bad; $what expected $want got ${have_val:-<unreadable>}"
        i=$((i + 1))
    done <<'EOF'
10  10  0x00000000 canvas (top left)
260 60  0x00000000 canvas (right)
74  74  0x00100010 foreground only -- blue at alpha 128
198 74  0x00100010 foreground only (right edge)
240 124 0x80008000 background only -- red at alpha 128
148 196 0x80008000 background only (bottom edge)
150 124 0x80088008 foreground/background overlap
EOF

    if [ -z "$bad" ]; then
        pass "$label: booted, recognised the panel and drew all 7 sample points"
    else
        fail "$label blend result is wrong: $bad. Last serial lines:"
        sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -4 | sed 's/^/         /'
    fi
    rm -f "$ser"
}

echo "[15] real-board firmware (sf32lb57-dpi-hdk_n16r8_qspi epic)"
EPIC57_FW=${SIFLI_EPIC57_FW:-$HOME/code/sifli-sdk/example/hal/epic/project/build_sf32lb57-dpi-hdk_n16r8_qspi_hcpu/main.elf}
if [ "$EPIC57_FW" = "-" ]; then
    skip "skipped on request"
elif [ ! -f "$EPIC57_FW" ]; then
    skip "firmware is missing; build it with scons first: $EPIC57_FW"
elif ! command -v "$ARM_NM" >/dev/null 2>&1; then
    skip "cannot find $ARM_NM -- the output buffer address must be read from the firmware symbol table"
else
    epic_qspi_series sf32lb57x "$EPIC57_FW" "57x EPIC"
fi
echo

echo "[16] real-board firmware (sf32lb58-lcd_n16r32n1_qspi epic)"
EPIC58_FW=${SIFLI_EPIC58_FW:-$HOME/code/sifli-sdk/example/hal/epic/project/build_sf32lb58-lcd_n16r32n1_qspi_hcpu/main.elf}
if [ "$EPIC58_FW" = "-" ]; then
    skip "skipped on request"
elif [ ! -f "$EPIC58_FW" ]; then
    skip "firmware is missing; build it with scons first: $EPIC58_FW"
elif ! command -v "$ARM_NM" >/dev/null 2>&1; then
    skip "cannot find $ARM_NM -- the output buffer address must be read from the firmware symbol table"
else
    epic_qspi_series sf32lb58x "$EPIC58_FW" "58x EPIC"
fi
echo

# --------------------------------- 17/18. real-board firmware: 57x EPD / 58x DSI
# These two display interfaces each have one indispensable model behaviour that
# QSPI/DPI do not:
#   - EPD's EOF cannot be produced synchronously (the driver re-enters the HAL
#     in the callback while the HAL still holds the lock), so frame completion
#     is delivered by a 1 ms virtual timer;
#   - DSI video has no separate panel device; width and height come from
#     DPI_IF_CONF4's HAW/VAH instead of waiting for a -device to report them.
# EPD also has no QSPI panel device to attach: its ID is a driver constant and
# its geometry comes from TCON, so item 17's command line is just the machine
# and -kernel. Both use screendump pixels for acceptance: register readback is
# already covered in qtest, and here the real firmware's frame must really
# reach the screen, with dimensions coming from the registers it wrote.
#
# Build:
#   cd <SDK>/example/hal/epic/project
#   scons --board=sf32lb57-dpi-hdk_n16r8_epd_hcpu -j8
#   scons --board=sf32lb58-lcd_n16r32n1_dsi_hcpu -j8

# ppm_expect <ppm> <w> <h> <x,y,r,g,b,label>...
# Prints pass, or the first mismatch. The pitch is pixman's 4-byte alignment,
# as in [8]/[12]. PPM_MIN_NONBLACK sets the minimum non-black pixel count
# (only visible pixels != (0,0,0) are counted).
ppm_expect() {
    python3 - "$@" <<'PY'
import os, sys

path = sys.argv[1]
want_w, want_h = int(sys.argv[2]), int(sys.argv[3])
try:
    raw = open(path, 'rb').read()
except OSError:
    print('no screenshot captured')
    sys.exit()
if raw[:2] != b'P6':
    print('not a P6 PPM')
    sys.exit()

i, tok = 2, []
while len(tok) < 3:
    while raw[i:i + 1].isspace():
        i += 1
    if raw[i:i + 1] == b'#':
        while raw[i:i + 1] and raw[i:i + 1] != b'\n':
            i += 1
        continue
    j = i
    while raw[j:j + 1] and not raw[j:j + 1].isspace():
        j += 1
    if j == i:
        print('failed to parse the PPM header')
        sys.exit()
    tok.append(int(raw[i:j]))
    i = j
i += 1
w, h = tok[0], tok[1]

tight, aligned = w * 3, (w * 3 + 3) & ~3
if len(raw) - i == tight * h:
    pitch = tight
elif len(raw) - i == aligned * h:
    pitch = aligned
else:
    print('PPM data length does not match')
    sys.exit()

if (w, h) != (want_w, want_h):
    print('size is %dx%d, expected %dx%d' % (w, h, want_w, want_h))
    sys.exit()

def px(x, y):
    o = i + y * pitch + x * 3
    return tuple(raw[o:o + 3])

min_nb = os.environ.get('PPM_MIN_NONBLACK')
if min_nb is not None:
    n = sum(1 for yy in range(h) for xx in range(w) if px(xx, yy) != (0, 0, 0))
    if n < int(min_nb):
        print('non-black pixels %d, below the minimum %s' % (n, min_nb))
        sys.exit()

for spec in sys.argv[4:]:
    xs, ys, rs, gs, bs, what = spec.split(',', 5)
    x, y, want = int(xs), int(ys), (int(rs), int(gs), int(bs))
    have = px(x, y)
    if have != want:
        print('%s: (%d,%d) is %s, expected %s' % (what, x, y, have, want))
        sys.exit()
print('pass')
PY
}

echo "[17] real-board firmware (sf32lb57-dpi-hdk_n16r8_epd e-paper)"
EPD57_FW=${SIFLI_EPD57_FW:-$HOME/code/sifli-sdk/example/hal/epic/project/build_sf32lb57-dpi-hdk_n16r8_epd_hcpu/main.elf}
if [ "$EPD57_FW" = "-" ]; then
    skip "skipped on request"
elif [ ! -f "$EPD57_FW" ]; then
    skip "firmware is missing; build it with scons first: $EPD57_FW"
elif ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "no nc with -U support; cannot send screendump to the monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "no python3; cannot parse PPM"
else
    ser=$(mktemp)
    sock=$(mktemp -u)
    log=$(mktemp)
    ppm=$(mktemp -u).ppm

    timeout 180 "$BUILD/qemu-system-arm" -M sf32lb57x \
        -display none -serial "file:$ser" \
        -monitor unix:$sock,server=on,wait=off \
        -kernel "$EPD57_FW" > "$log" 2>&1 &
    qpid=$!

    for _ in $(seq 1 1500); do
        grep -q 'draw_rect_async called' "$ser" 2>/dev/null && break
        grep -q 'EPIC blend failed' "$ser" 2>/dev/null && break
        kill -0 "$qpid" 2>/dev/null || break
        sleep 0.1
    done

    # The 32-frame waveform refreshes one frame after another; pixels appear only
    # once the EOF timer advances to that frame, so poll until the colours match
    # instead of a fixed sleep.
    got=""
    for _ in $(seq 1 20); do
        rm -f "$ppm"
        printf 'screendump %s\n' "$ppm" | timeout 10 nc -U -q 1 "$sock" \
            >/dev/null 2>&1
        for _ in $(seq 1 30); do
            [ -s "$ppm" ] && break
            sleep 0.1
        done
        got=$(ppm_expect "$ppm" 1032 758 \
                        '10,10,0,0,0,canvas (top left)' \
                        '260,60,0,0,0,canvas (right)' \
                        '74,74,0,0,0,foreground only' \
                        '240,124,33,32,33,background only -- 4-bit grey level 2' \
                        '148,196,33,32,33,background only (bottom edge)' \
                        '150,124,33,32,33,foreground/background overlap' 2>&1)
        [ "$got" = pass ] && break
        sleep 0.2
    done

    kill "$qpid" 2>/dev/null
    wait "$qpid" 2>/dev/null
    rm -f "$sock"

    bad=""
    for m in 'HAL_EPIC_Init ok' 'Starting EPIC blend demo...' \
             'EPIC blend succeeded' 'Found lcd epd_opm060da id:19386h' \
             'LCD Info: Width=1032, Height=758, BPP=0' \
             'Done. Start to flush total_frames = 32' \
             'draw_rect_async called'; do
        grep -qF "$m" "$ser" 2>/dev/null || bad="$bad; serial did not show \"$m\""
    done
    # Take comes from the EPD driver's EOF callback counting waveform frames: no
    # timer delivery, no Take, and the screen never advances to the next frame.
    grep -q 'ISR: Take ' "$ser" 2>/dev/null || \
        bad="$bad; serial did not show the EPD's \"ISR: Take\""
    if grep -qE 'Assertion failed|HAL_AssertFailed|fatal error|hard fault' \
            "$ser" 2>/dev/null; then
        bad="$bad; serial shows an assertion/exception"
    fi

    if [ "$got" = pass ] && [ -z "$bad" ]; then
        pass "1032x758 e-paper frame drawn to screen; TCON geometry and grey-level samples match"
    else
        fail "57x EPD frame is wrong: ${got}${bad}"
        sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -4 | sed 's/^/         /'
    fi
    rm -f "$ser" "$log" "$ppm"
fi
echo

echo "[18] real-board firmware (sf32lb58-lcd_n16r32n1_dsi DSI panel)"
DSI58_FW=${SIFLI_DSI58_FW:-$HOME/code/sifli-sdk/example/hal/epic/project/build_sf32lb58-lcd_n16r32n1_dsi_hcpu/main.elf}
if [ "$DSI58_FW" = "-" ]; then
    skip "skipped on request"
elif [ ! -f "$DSI58_FW" ]; then
    skip "firmware is missing; build it with scons first: $DSI58_FW"
elif ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "no nc with -U support; cannot send screendump to the monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "no python3; cannot parse PPM"
else
    ser=$(mktemp)
    sock=$(mktemp -u)
    log=$(mktemp)
    ppm=$(mktemp -u).ppm

    # No -device sifli-lcd-panel: the DSI panel is on the DSI bus and there is no
    # QSPI device to attach; the controller gets 800x1280 from DPI_IF_CONF4 itself.
    timeout 180 "$BUILD/qemu-system-arm" -M sf32lb58x \
        -display none -serial "file:$ser" \
        -monitor unix:$sock,server=on,wait=off \
        -kernel "$DSI58_FW" > "$log" 2>&1 &
    qpid=$!

    for _ in $(seq 1 1500); do
        grep -q 'draw_rect_async called' "$ser" 2>/dev/null && break
        grep -q 'EPIC blend failed' "$ser" 2>/dev/null && break
        kill -0 "$qpid" 2>/dev/null || break
        sleep 0.1
    done

    got=""
    for _ in $(seq 1 20); do
        rm -f "$ppm"
        printf 'screendump %s\n' "$ppm" | timeout 10 nc -U -q 1 "$sock" \
            >/dev/null 2>&1
        for _ in $(seq 1 30); do
            [ -s "$ppm" ] && break
            sleep 0.1
        done
        got=$(ppm_expect "$ppm" 800 1280 \
                        '10,10,0,0,0,canvas (top left)' \
                        '260,60,0,0,0,canvas (right)' \
                        '74,74,0,0,132,foreground only -- blue at alpha 128' \
                        '198,74,0,0,132,foreground only (right edge)' \
                        '240,124,132,0,0,background only -- red at alpha 128' \
                        '148,196,132,0,0,background only (bottom edge)' \
                        '150,124,132,0,66,foreground/background overlap' 2>&1)
        [ "$got" = pass ] && break
        sleep 0.2
    done

    kill "$qpid" 2>/dev/null
    wait "$qpid" 2>/dev/null
    rm -f "$sock"

    bad=""
    for m in 'HAL_EPIC_Init ok' 'Starting EPIC blend demo...' \
             'EPIC blend succeeded' 'Found lcd jd9365da id:8000h' \
             'LCD Info: Width=800, Height=1280, BPP=24' \
             'draw_rect_async called'; do
        grep -qF "$m" "$ser" 2>/dev/null || bad="$bad; serial did not show \"$m\""
    done
    if grep -qE 'Assertion failed|HAL_AssertFailed|fatal error|hard fault' \
            "$ser" 2>/dev/null; then
        bad="$bad; serial shows an assertion/exception"
    fi

    if [ "$got" = pass ] && [ -z "$bad" ]; then
        pass "800x1280 DSI frame drawn to screen; DPI_IF_CONF4 geometry and sample colours match"
    else
        fail "58x DSI frame is wrong: ${got}${bad}"
        sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -4 | sed 's/^/         /'
    fi
    rm -f "$ser" "$log" "$ppm"
fi
echo

# ---------------------------------------------------------------- 19. watch
echo "[19] real-board firmware (lvgl/watch full-system regression, four series)"
# All four builds use the board's default configuration with no source changes.
# SIFLI_WATCH*_FW names the main firmware file; pass "-" to skip that series;
# the 52x's two flash2 images are taken from the same directory. 58x uses the
# default dual-core build, and the ACPU image defaults to the build directory's
# acpu/output/acpu.bin, overridable with SIFLI_WATCH58_ACPU_FW.
WATCH52_FW=${SIFLI_WATCH52_FW:-$HOME/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb52-lcd_n16r8_hcpu/output/main.app.bin}
WATCH56_FW=${SIFLI_WATCH56_FW:-$HOME/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb56-lcd_n16r12n1_hcpu/output/main.bin}
WATCH57_FW=${SIFLI_WATCH57_FW:-$HOME/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb57-dpi-hdk_n16r8_qspi_hcpu/main.elf}
WATCH58_FW=${SIFLI_WATCH58_FW:-$HOME/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb58-lcd_n16r32n1_qspi_hcpu/output/main.bin}
WATCH58_ACPU=${SIFLI_WATCH58_ACPU_FW:-}
if [ -z "$WATCH58_ACPU" ] && [ "$WATCH58_FW" != "-" ]; then
    WATCH58_ACPU=$(dirname "$(dirname "$WATCH58_FW")")/acpu/output/acpu.bin
fi
WATCH_EZIP=${SIFLI_EZIP_TOOL:-$HOME/code/sifli-sdk/tools/png2ezip/ezip_linux}
# An old environment may only have the /mnt/e SDK; [10]'s default still points
# there.
if [ ! -x "$WATCH_EZIP" ] && [ -x "$EZIP_TOOL" ]; then
    WATCH_EZIP=$EZIP_TOOL
fi

# watch_run <series> <width> <height> <non-black minimum> <QEMU args...> :: <x,y,r,g,b,label...>
# Wait for Trans-anim finish on serial, confirm there is no assertion, then take
# a screendump and check size, non-black pixel count and sample points. The
# picture is static after the transition, and samples are taken in solid
# icon/text areas.
watch_run() {
    local tag=$1 w=$2 h=$3 min=$4
    shift 4
    local qargs=() samples=() ser sock log ppm qpid got bad
    while [ "$#" -gt 0 ] && [ "$1" != "::" ]; do
        qargs+=("$1")
        shift
    done
    [ "$#" -gt 0 ] && shift
    samples=("$@")

    ser=$(mktemp)
    sock=$(mktemp -u)
    log=$(mktemp)
    ppm=$(mktemp -u).ppm

    timeout 180 "$BUILD/qemu-system-arm" "${qargs[@]}" \
        -display none -serial "file:$ser" \
        -monitor unix:$sock,server=on,wait=off > "$log" 2>&1 &
    qpid=$!

    for _ in $(seq 1 600); do
        grep -q 'Trans-anim finish' "$ser" 2>/dev/null && break
        kill -0 "$qpid" 2>/dev/null || break
        sleep 0.2
    done
    # Let the transition's last frame land before capturing; too early is a few
    # pixels off.
    sleep 1

    got=""
    if kill -0 "$qpid" 2>/dev/null; then
        # A slow machine may still capture an unfinished frame after 1 second; retry
        # until it matches, as in [12]/[17]/[18].
        for _ in $(seq 1 10); do
            rm -f "$ppm"
            printf 'screendump %s\n' "$ppm" | timeout 10 nc -U -q 1 "$sock" \
                >/dev/null 2>&1
            for _ in $(seq 1 30); do
                [ -s "$ppm" ] && break
                sleep 0.1
            done
            got=$(PPM_MIN_NONBLACK=$min ppm_expect "$ppm" "$w" "$h" \
                  "${samples[@]}" 2>&1)
            [ "$got" = pass ] && break
            sleep 0.3
        done
    else
        got="QEMU exited early"
    fi

    kill "$qpid" 2>/dev/null
    wait "$qpid" 2>/dev/null
    rm -f "$sock"

    bad=""
    grep -q 'Trans-anim finish' "$ser" 2>/dev/null ||
        bad="$bad; serial did not show \"Trans-anim finish\""
    if grep -qE 'Assertion failed|HAL_AssertFailed|fatal error|hard fault' \
            "$ser" 2>/dev/null; then
        bad="$bad; serial shows an assertion/exception"
    fi

    if [ "$got" = pass ] && [ -z "$bad" ]; then
        pass "$tag: reached Trans-anim finish; ${w}x${h} frame size, non-black pixel count and samples all match"
    else
        fail "$tag: ${got}${bad}"
        sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -4 | sed 's/^/         /'
        sed 's/\x1b\[[0-9;]*m//g' "$log" | tail -4 | sed 's/^/         /'
    fi
    rm -f "$ser" "$log" "$ppm"
}

if ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "no nc with -U support; cannot send screendump to the monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "no python3; cannot parse PPM"
elif [ ! -x "$WATCH_EZIP" ]; then
    skip "cannot find the host decoder $WATCH_EZIP"
else
    if [ "$WATCH52_FW" = "-" ]; then
        skip "52x skipped on request"
    elif [ ! -f "$WATCH52_FW" ] ||
         [ ! -f "$(dirname "$WATCH52_FW")/main.hcpu_flash2_img.bin" ] ||
         [ ! -f "$(dirname "$WATCH52_FW")/main.hcpu_flash2_font.bin" ]; then
        skip "52x watch firmware is missing; build it with scons first: $WATCH52_FW"
    else
        d=$(dirname "$WATCH52_FW")
        watch_run 52x 390 450 55000 \
            -M "sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x800000,ezip-tool=$WATCH_EZIP" \
            -device sifli-lcd-panel \
            -device loader,file="$d/main.hcpu_flash2_img.bin",addr=0x12320000 \
            -device loader,file="$d/main.hcpu_flash2_font.bin",addr=0x12420000 \
            -kernel "$WATCH52_FW" \
            :: \
                        '0,0,0,0,0,black background' \
                        '170,40,33,32,33,grey layer' \
                        '290,40,82,85,82,grey layer (right)' \
                        '150,100,255,85,66,red icon' \
                        '310,120,16,16,16,dark grey icon' \
                        '350,120,115,117,115,mid grey icon' \
                        '186,198,255,255,255,white large text' \
                        '222,234,255,255,255,white large text (lower)'
    fi

    if [ "$WATCH56_FW" = "-" ]; then
        skip "56x skipped on request"
    elif [ ! -f "$WATCH56_FW" ]; then
        skip "56x watch firmware is missing: $WATCH56_FW"
    else
        watch_run 56x 1024 600 200000 \
            -M "sf32lb56x,psram-size=0xc00000,ezip-tool=$WATCH_EZIP" \
            -kernel "$WATCH56_FW" \
            :: \
                        '0,0,0,0,0,black background' \
                        '204,210,123,125,123,grey layer' \
                        '498,198,255,255,255,white icon' \
                        '342,102,74,162,214,light blue icon' \
                        '570,84,33,81,107,dark blue icon' \
                        '930,258,90,125,33,green icon' \
                        '600,168,123,81,8,brown icon' \
                        '354,168,255,162,24,orange icon' \
                        '696,246,16,65,123,dark blue icon (lower)'
    fi

    if [ "$WATCH57_FW" = "-" ]; then
        skip "57x skipped on request"
    elif [ ! -f "$WATCH57_FW" ]; then
        skip "57x watch firmware is missing: $WATCH57_FW"
    else
        watch_run 57x 390 450 55000 \
            -M "sf32lb57x,ezip-tool=$WATCH_EZIP" \
            -device sifli-lcd-panel \
            -kernel "$WATCH57_FW" \
            :: \
                        '0,0,0,0,0,black background' \
                        '170,40,33,32,33,grey layer' \
                        '290,40,82,85,82,grey layer (right)' \
                        '150,100,255,85,66,red icon' \
                        '310,120,16,16,16,dark grey icon' \
                        '350,120,115,117,115,mid grey icon' \
                        '186,198,255,255,255,white large text' \
                        '222,234,255,255,255,white large text (lower)'
    fi

    if [ "$WATCH58_FW" = "-" ]; then
        skip "58x skipped on request"
    elif [ ! -f "$WATCH58_FW" ] || [ ! -f "$WATCH58_ACPU" ]; then
        skip "58x watch firmware or ACPU image is missing: $WATCH58_FW / $WATCH58_ACPU"
    else
        watch_run 58x 390 450 55000 \
            -M "sf32lb58x,ezip-tool=$WATCH_EZIP" \
            -device sifli-lcd-panel \
            -device loader,file="$WATCH58_ACPU",addr=0x20200000 \
            -kernel "$WATCH58_FW" \
            :: \
                        '0,0,0,0,0,black background' \
                        '170,40,33,32,33,grey layer' \
                        '290,40,82,85,82,grey layer (right)' \
                        '150,100,255,85,66,red icon' \
                        '310,120,16,16,16,dark grey icon' \
                        '350,120,115,117,115,mid grey icon' \
                        '186,198,255,255,255,white large text' \
                        '222,234,255,255,255,white large text (lower)'
    fi
fi
echo
fi
# ------------------------------------------------------------------- result
if [ "$FAILED" -eq 0 ]; then
    echo "all passed."
    exit 0
else
    echo "$FAILED item(s) failed."
    exit 1
fi
