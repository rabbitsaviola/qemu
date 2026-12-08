#!/bin/bash
#
# Real-board firmware verification: run the three EPIC scenarios, each of which
# "starts QEMU -> watches the serial marker -> freezes the vCPU -> reads the
# real-board buffer back -> derives sample points from the registers ->
# compares every pixel at full resolution -> requires the 1:1 negative control
# not to match".
#
# Same convention as notes/verify-sifli.sh and notes/qtest-sifli.sh: exit code 0
# when everything passes, 1 on failure; missing SDK / firmware / ezip tool prints
# [SKIP] and is skipped, not counted as failure.
#
# Why this item must exist: qtest only writes human-chosen register values and
# cannot verify "the registers the HAL computes itself are right". These three
# scenarios run real-board firmware; registers are the only truth.
#
# Usage:
#   bash notes/realboard/run.sh
#
# Environment overrides:
#   SIFLI_QEMU_BUILD     build directory (default ~/build-sifli)
#   SIFLI_SDK            SDK root (default /mnt/e/code2/SiFli-SDK)
#   SIFLI_ARM_NM         arm-none-eabi-nm (default arm-none-eabi-nm)
#   SIFLI_REALBOARD_FW   firmware ELF shared by the three scenarios (default the single_mode build)
#   SIFLI_EZIP_TOOL      host ezip decoder (default $SIFLI_SDK/tools/png2ezip/ezip_linux)
#   SIFLI_REALBOARD_WORK working directory (default $TMPDIR/sifli-realboard)
#   SIFLI_REALBOARD_TIMEOUT  per-scenario timeout in seconds (default 900)

set -u

HERE=$(cd "$(dirname "$0")" && pwd)

BUILD=${SIFLI_QEMU_BUILD:-$HOME/build-sifli}
SDK=${SIFLI_SDK:-/mnt/e/code2/SiFli-SDK}
ARM_NM=${SIFLI_ARM_NM:-arm-none-eabi-nm}
EZIP_TOOL=${SIFLI_EZIP_TOOL:-$SDK/tools/png2ezip/ezip_linux}
FW=${SIFLI_REALBOARD_FW:-$SDK/example/rt_device/gpu/single_mode/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf}
WORK=${SIFLI_REALBOARD_WORK:-${TMPDIR:-/tmp}/sifli-realboard}
TIMEOUT=${SIFLI_REALBOARD_TIMEOUT:-900}

QEMU=$BUILD/qemu-system-arm
FAILED=0
SUMMARY=""

# The environment variables must reach the python layer; the python side reads
# the same names.
export SIFLI_QEMU_BUILD="$BUILD" SIFLI_SDK="$SDK" SIFLI_ARM_NM="$ARM_NM"
export SIFLI_EZIP_TOOL="$EZIP_TOOL" SIFLI_REALBOARD_FW="$FW"

mkdir -p "$WORK"

echo "sifli-qemu real-firmware verification"
echo "  build:  $BUILD"
echo "  SDK:    $SDK"
echo "  fw:     $FW"
echo "  work:   $WORK"
echo

# ------------------------------------------------------------ preconditions
# QEMU missing is a build problem, counted as failure like verify-sifli.sh;
# missing SDK-side assets are an environment problem, [SKIP] per scenario.
if [ ! -x "$QEMU" ]; then
    echo "  [FAIL] cannot find $QEMU; run notes/build-sifli.sh first"
    echo
    echo "1 item failed."
    exit 1
fi
echo "  [PASS] $QEMU"
echo

run_scenario() {
    # run_scenario <display name> <tag> <capture script> <verify script> [skip reason]
    # tag is ASCII only: it becomes part of serial/monitor log filenames.
    local name=$1 tag=$2 cap=$3 ver=$4 reason=${5:-}
    echo "[$name]"

    if [ -n "$reason" ]; then
        echo "  [SKIP] $reason"
        SUMMARY="$SUMMARY
  $name SKIP"
        echo
        return
    fi

    # The work directory persists across runs; verify globs the whole directory,
    # and frames left by a previous failure would make this run judge wrongly.
    # Each scenario clears its own old artifacts first.
    case $tag in
    rot)      rm -f "$WORK"/rot_deg*_buffer0.bin \
                     "$WORK"/rot_deg*_regs.txt "$WORK"/shot_rot_deg*.ppm ;;
    scale)    rm -f "$WORK"/scale_m*_buffer0.bin \
                     "$WORK"/scale_m*_regs.txt ;;
    scalemem) rm -f "$WORK"/mem_m*_buffer0.bin "$WORK"/mem_m*_regs.txt ;;
    esac

    local log=$WORK/$tag.log
    if ! timeout "$TIMEOUT" python3 "$HERE/$cap" "$WORK" "$tag" \
            >"$log" 2>&1; then
        echo "  [FAIL] capture failed or timed out ($TIMEOUT s); tail of $log:"
        tail -8 "$log" | sed 's/^/         /'
        SUMMARY="$SUMMARY
  $name FAIL"
        FAILED=$((FAILED + 1))
        echo
        return
    fi
    tail -3 "$log" | sed 's/^/         /'

    local out=$WORK/$tag.verify.log
    if python3 "$HERE/$ver" "$WORK" >"$out" 2>&1; then
        sed 's/^/  /' "$out"
        SUMMARY="$SUMMARY
  $name PASS"
    else
        sed 's/^/  /' "$out"
        echo "  [FAIL] comparison failed; log $out"
        SUMMARY="$SUMMARY
  $name FAIL"
        FAILED=$((FAILED + 1))
    fi
    echo
}

# Each scenario starts its own machine: they do not interfere, and one failure
# does not drag the others down.
skip_reason=""
if [ ! -e "$FW" ]; then
    skip_reason="missing firmware $FW (set SIFLI_REALBOARD_FW or SIFLI_SDK)"
elif ! command -v "$ARM_NM" >/dev/null 2>&1; then
    skip_reason="cannot find $ARM_NM (set SIFLI_ARM_NM)"
fi

# The co-engine path also needs the host decoder: QEMU itself depends on it to
# decode EZIP.
scale_reason=$skip_reason
if [ -z "$scale_reason" ] && [ ! -x "$EZIP_TOOL" ]; then
    scale_reason="missing ezip tool $EZIP_TOOL (set SIFLI_EZIP_TOOL)"
fi

run_scenario rotation    rot       cap_rot.py      verify_rot.py      "$skip_reason"
run_scenario coeng-scale scale     cap_scale.py    verify_scale.py    "$scale_reason"
run_scenario mem-scale   scalemem  cap_scalemem.py verify_scalemem.py "$skip_reason"

# ------------------------------------------------------------------- result
echo "===== summary ====="
echo "$SUMMARY" | sed '/^$/d'
echo
if [ "$FAILED" -eq 0 ]; then
    echo "all passed."
    exit 0
fi
echo "$FAILED item(s) failed."
exit 1
