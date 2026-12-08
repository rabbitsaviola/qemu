#!/bin/bash
#
# Verify the peripheral model's **write path** with qtest. Item 7 of
# verify-sifli.sh can only read; this fills in the write side.
#
# Why qtest rather than -device loader: loader writes happen **before** the
# device reset and get wiped. qtest's writel/readl use
# address_space_write/read, the same path as MMIO, after reset has completed.
#
# The focus is RCC's enable aliases -- the most convoluted part of the regbank:
#   the HAL writes ESR to set and ECR to clear, but reads ENR
#   (bf0_hal_rcc.c:1959 / :1998 / :2037)
# A plain register table cannot express this cross-register relation; a write hook does.
#
# Besides register readback, the DMA section runs a real memory-to-memory transfer:
# DMA request lines are driven by peripherals, and qtest has none; only a MEM2MEM
# channel -- "set EN and it runs" -- proves address_space really moved bytes.
#
# [13]-[16] cover the time base (SysTick / tick clock / GTIMR / DWT) and need
# clock stepping, so they run through run_clock(); see the comment there.
#
# [17] is the touch chain (I2C -> FT6146 -> GPIO1 -> NVIC): registers use qtest,
# but the finger needs QMP qom-set, so the protocols interleave in qtest-touch.py.
#
# [18] contrasts the two EPIC generations: the same CFG value must decode
# differently on 52x and 56x, so it starts two machines rather than the sf32lb52x run().
#
# [19]/[20] are 56x ramless frame completion and DPI frame entry; [57-*]/[58-*]
# are the 57x and 58x checks.
#
# Checks are grouped by machine: qtest_52x / qtest_cross / qtest_56x / qtest_52x_ext /
# qtest_57x / qtest_58x. qtest_cross is the 52x/56x EPIC contrast and runs when
# either series is selected. All run by default; a series can be selected:
#
# Usage: bash notes/qtest-sifli.sh [52x|56x|57x|58x|all]
#
# Environment overrides:
#   SIFLI_QEMU_BUILD  build directory (defaults to ~/build-sifli)

set -u

BUILD=${SIFLI_QEMU_BUILD:-$HOME/build-sifli}
QEMU=$BUILD/qemu-system-arm
FAILED=0

# Session shutdown is in qtest_run(): it kills the process once the expected
# number of replies arrive. These values are only a hang fallback. The EZIP
# sections start the SDK's ezip_linux and are slower off /mnt/e, hence 30 s.
# Both values are overridable from the environment.
QTEST_TIMEOUT=${SIFLI_QTEST_TIMEOUT:-1}
QTEST_TOOL_TIMEOUT=${SIFLI_QTEST_TOOL_TIMEOUT:-30}

[ -x "$QEMU" ] || { echo "cannot find $QEMU; run notes/build-sifli.sh first"; exit 1; }

# -accel qtest is essential, not a shortcut: with no -kernel the CPU starts in an
# all-zero ROM and within milliseconds hits a HardFault that QEMU treats as
# fatal and aborts. Whether the command stream or the abort reaches the main
# loop first depends on host scheduling; when the abort wins, the whole output is
# gone before anyone reads it and check reports "got <none>" (this is how the
# LCDC frame path failed inside verify-sifli.sh and passed when run alone).
# Under -accel qtest there is no vCPU thread to crash and this is all MMIO, so
# skipping the CPU changes nothing. Item 6's GTIMR in verify-sifli.sh uses it too.
# qtest does not accept quit and never exits; each command yields one "OK"
# reply, so the script kills it once all arrive. tmo is only a hang fallback,
# because a model infinite loop never replies and must not hang the run.
qtest_run() {
    local tmo=$1 machine=$2
    local -a cmds=()
    local out pid n left started

    shift 2
    mapfile -t cmds
    out=$(mktemp)
    "$QEMU" -M "$machine" "$@" -qtest stdio \
        < <(printf '%s\n' "${cmds[@]}") >"$out" 2>/dev/null &
    pid=$!

    # Start and reply get separate tmo values: slow cold start must not eat the
    # reply budget, the start one still covers a hang, and it resets on the first OK.
    n=0
    started=0
    left=$(( tmo * 100 ))
    while [ "$n" -lt "${#cmds[@]}" ] && [ "$left" -gt 0 ]; do
        n=$(grep -c '^OK' "$out" 2>/dev/null)
        kill -0 "$pid" 2>/dev/null || break
        if [ "$started" -eq 0 ] && [ "$n" -gt 0 ]; then
            started=1
            left=$(( tmo * 100 ))
        fi
        sleep 0.01
        left=$(( left - 1 ))
    done

    # SIGTERM takes 25 seconds to exit sessions with ezip-tool (the main loop waits
    # on a device thread), so SIGKILL is used; replies already written survive.
    kill -9 "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    tr -d '\r' < "$out"
    rm -f "$out"
}

run() {
    # stderr is not merged: its [R ...]/[S ...] is qtest's trace and disturbs reply order
    printf '%s\n' "$@" \
        | qtest_run "$QTEST_TIMEOUT" sf32lb52x -display none -accel qtest \
              -serial none
}

# The panel is added with -device, so it needs its own machine. Devices are
# created after machine init, and the panel registers itself on LCDC's QSPI bus at realize.
run_panel() {
    printf '%s\n' "$@" \
        | qtest_run "$QTEST_TIMEOUT" sf32lb52x -display none -accel qtest \
              -serial none -device sifli-lcd-panel
}

# Items that need clock_step take this path and must pass -accel qtest explicitly.
# With no -kernel the CPU starts in an all-zero ROM and hits a HardFault within
# milliseconds after resume, killing QEMU; when the monitor commands are processed
# depends on host scheduling, so a second read is gone. -accel qtest runs no CPU
# (create_vcpu_thread in accel/qtest/qtest.c is empty; the virtual clock is its
# counter), clock_step only advances that counter, so every read is accurate.
#
# qtest_run handles shutdown by reply count; do not start too many sessions.
run_clock() {
    printf '%s\n' "$@" \
        | qtest_run "$QTEST_TIMEOUT" sf32lb52x -display none \
              -serial none -accel qtest
}

# Used by [19]: 56x ramless frame completion also needs clock stepping, with different machine and registers.
run_clock_56x() {
    printf '%s\n' "$@" \
        | qtest_run "$QTEST_TIMEOUT" sf32lb56x -display none \
              -serial none -accel qtest
}

check() {
    i=$((i + 1))
    local want=$1 what=$2 got
    got=$(echo "$vals" | sed -n "${i}p" | sed 's/^OK //')
    if [ -n "$got" ] && [ $((got)) -eq $((want)) ]; then
        printf '  [PASS] %-40s = %s\n' "$what" "$got"
    else
        printf '  [FAIL] %-40s expected %s, got %s\n' "$what" "$want" "${got:-<none>}"
        FAILED=$((FAILED + 1))
    fi
}

# Bitwise check: mask selects the bits, want is the expected value under it. The
# NVIC ICSR also carries VECTPENDING and friends, which would skew a whole-word compare.
check_mask() {
    i=$((i + 1))
    local mask=$1 want=$2 what=$3 got
    got=$(echo "$vals" | sed -n "${i}p" | sed 's/^OK //')
    if [ -n "$got" ] && [ $((got & mask)) -eq $((want)) ]; then
        printf '  [PASS] %-40s = %s\n' "$what" "$got"
    else
        printf '  [FAIL] %-40s mask %s expects %s, got %s\n' \
            "$what" "$mask" "$want" "${got:-<none>}"
        FAILED=$((FAILED + 1))
    fi
}

# Tolerant check for timers: reading CVR is not aligned to tick boundaries, so
# one tick more or less is normal. want is ticks, tol the allowed error.
check_near() {
    i=$((i + 1))
    local want=$1 tol=$2 what=$3 got
    got=$(echo "$vals" | sed -n "${i}p" | sed 's/^OK //')
    if [ -n "$got" ] && [ $((got)) -ge $((want - tol)) ] \
                   && [ $((got)) -le $((want + tol)) ]; then
        printf '  [PASS] %-40s = %s\n' "$what" "$got"
    else
        printf '  [FAIL] %-40s expected %s+/-%s, got %s\n' \
            "$what" "$want" "$tol" "${got:-<none>}"
        FAILED=$((FAILED + 1))
    fi
}

# Take the n-th read reply of this session (decimal); unreadable is 0, and check reports it.
rd() {
    local x
    x=$(echo "$vals" | sed -n "${1}p" | sed 's/^OK //')
    echo $(( ${x:-0} ))
}

# Each function below is one chip series' checks. All run by default; selecting a
# series runs only its group (qtest_cross runs for both 52x and 56x).
SERIES=${1:-all}

qtest_52x() {
out=$(run \
    'writel 0x50000010 0x10' \
    'readl 0x50000008' \
    'writel 0x50000018 0x10' \
    'readl 0x50000008' \
    'writel 0x50000014 0x3c' \
    'readl 0x5000000c' \
    'writel 0x5000001c 0x04' \
    'readl 0x5000000c' \
    'writel 0x50000020 0x3' \
    'readl 0x50000020' \
    'writel 0x50000034 0x40000026' \
    'readl 0x50000034' \
    'writel 0x500c0024 0xffffffff' \
    'readl 0x500c0024' \
    'writel 0x500c0028 0x0000000f' \
    'readl 0x500c0024' \
    'readl 0x500c0028' \
    \
    'writel 0x500810ac 0x00050000' \
    'readl 0x500810ac' \
    'writel 0x500810a8 0x04000000' \
    'readl 0x500810a8' \
    \
    'writel 0x5008100c 0x00000040' \
    'readl 0x5008100c' \
    'writel 0x50081010 0x50084024' \
    'readl 0x50081010' \
    'writel 0x50081014 0x20000100' \
    'readl 0x50081014' \
    \
    'writel 0x20000000 0x04030201' \
    'writel 0x50081010 0x20000000' \
    'writel 0x50081014 0x20000010' \
    'writel 0x5008100c 0x00000004' \
    'writel 0x50081004 0xffffffff' \
    'writel 0x50081008 0x000040c1' \
    'readl 0x20000010' \
    'readl 0x5008100c' \
    'readl 0x50081010' \
    'readl 0x50081014' \
    'readl 0x50081000' \
    'writel 0x50081004 0xffffffff' \
    'readl 0x50081000' \
    \
    'writel 0x20000300 0x11223344' \
    'writel 0x20000310 0xdeadbeef' \
    'writel 0x50081028 0x20000300' \
    'writel 0x50081024 0x20000310' \
    'writel 0x50081020 0x00000000' \
    'writel 0x5008101c 0x000040c1' \
    'readl 0x20000300' \
    'readl 0x50081020' \
    'readl 0x50081028' \
    'readl 0x50081024' \
    \
    'write 0x20001000 0x10 0x13543276094d2bef98b96af719000000' \
    'writel 0x50006018 0x00030000' \
    'writel 0x50006008 0x20002000' \
    'writel 0x50006004 0x20001000' \
    'writel 0x5000600c 0x00000003' \
    'writel 0x50006000 0x00000001' \
    'readl 0x20002000' \
    'readl 0x20002004' \
    'readl 0x20002008' \
    'readl 0x5000606c' \
    'readl 0x50006070' \
    'readl 0x50006028' \
    \
    'write 0x20001100 0xf 0x0b0000008001020304050607080800' \
    'writel 0x50006018 0x00000000' \
    'writel 0x50006008 0x20002040' \
    'writel 0x50006004 0x20001100' \
    'writel 0x5000600c 0x00000005' \
    'writel 0x50006000 0x00000001' \
    'readl 0x20002040' \
    'readl 0x20002044' \
    'readl 0x20002048' \
    'readl 0x50006070' \
    \
    'writel 0x50006024 0x00000001' \
    'readl 0x50006024' \
    'readl 0x50006028' \
    'writel 0x50006028 0x00000001' \
    'readl 0x50006028' \
    \
    'write 0x20001180 0x8 0x0400000010aabb00' \
    'writel 0x20002080 0xdeadbeef' \
    'writel 0x50006024 0xffffffff' \
    'writel 0x50006028 0xffffffff' \
    'writel 0x50006008 0x20002080' \
    'writel 0x50006004 0x20001180' \
    'writel 0x5000600c 0x00000005' \
    'writel 0x50006000 0x00000001' \
    'readl 0x50006028' \
    'readl 0x20002080' \
    \
    'writel 0x50007010 0x00000002' \
    'writel 0x50007014 0x00000004' \
    'writel 0x50007018 0x00112233' \
    'writel 0x500070f8 0x00000002' \
    'writel 0x500070fc 0x20003000' \
    'writel 0x50007100 0x00000000' \
    'writel 0x50007000 0x00000001' \
    'readl 0x20003000' \
    'readl 0x20003004' \
    'readl 0x20003008' \
    'readl 0x50007004' \
    'readl 0x50007008' \
    'readl 0x50007130' \
    \
    'write 0x20003100 0x4 0xffff0000' \
    'write 0x20003200 0x4 0x00f800f8' \
    'writel 0x50007018 0x02000000' \
    'writel 0x50007010 0x00000000' \
    'writel 0x50007014 0x00000001' \
    'writel 0x500070fc 0x20003100' \
    'writel 0x500070f8 0x00000000' \
    'writel 0x50007054 0x00000000' \
    'writel 0x50007058 0x00000001' \
    'writel 0x50007060 0x20003200' \
    'writel 0x50007050 0x40041010' \
    'writel 0x50007000 0x00000001' \
    'readl 0x20003100')

if [ -z "$out" ]; then
    echo "cannot get qtest output"
    exit 1
fi

# Only read replies are taken (writes return just "OK"). qtest answers in 64-bit hex.
vals=$(echo "$out" | grep '^OK 0x')
i=0

echo "qtest write-path verification ($QEMU)"
echo
echo "[1] RCC enable aliases: ESR sets / ECR clears, read ENR"
check 0x10 "ENR1 after ESR1 writes bit4"
check 0x0  "ENR1 after ECR1 writes bit4"
check 0x3c "ENR2 after ESR2 writes 0x3c"
check 0x38 "ENR2 after ECR2 writes bit2"

echo
echo "[2] ordinary registers"
check 0x3        "CSR whole-word read/write"
check 0xc0000026 "HRCCAL1 stores the written value, bit31 forced high"

echo
echo "[3] writing A clears B: HPSYS_AON.WCR clears WSR"
# WSR is plain storage, so it can be filled first and partly cleared with WCR --
# making "it clears another register" visible. HAL_PMU_CheckBootMode() does
# exactly that: read WSR, write WCR (bf0_hal_pmu.c:364-370).
check 0xffffffff "write WSR directly (it is plain storage)"
check 0xfffffff0 "WCR 0xf clears WSR's low 4 bits"
check 0x0        "WCR is write-only, reads 0"

echo
echo "[4] DMA: CSELR request-number field layout"
# The C field is 6 bits; channel n sits in byte (n-1)%4 (dmac.h DMAC_CSELR1_C1S_Pos).
# HAL_DMA_Init writes this layout (bf0_hal_dma.c); a wrong layout selects the
# wrong channel and serial bytes are silently never moved.
check 0x50000    "CSELR2 channel 7 writes 5 (bit23:16)"
check 0x4000000  "CSELR1 channel 4 writes 4 (bit31:24)"

echo
echo "[5] DMA: channel registers"
check 0x40       "CNDTR1 writes 64"
check 0x50084024 "CPAR1 writes USART1.RDR"
check 0x20000100 "CM0AR1 writes a memory address"

echo
echo "[6] DMA: a real transfer (MEM2MEM, set EN and it runs)"
# Source 0x20000000, destination 0x20000010, 4 bytes, MINC|PINC.
check 0x04030201 "destination memory gets the source contents"
check 0x0        "CNDTR1 falls to 0"
check 0x20000004 "CPAR1 advances 4 via PINC (PSIZE=byte)"
check 0x20000014 "CM0AR1 advances 4 via MINC"
# HTIF sets at NDT/2 remaining (SVD: half NDT are transferred) -- for 4 bytes it
# is set after the second byte, hence 7, not 3.
check 0x7        "ISR sets GIF1|TCIF1|HTIF1"
# CGIF clears the whole group (SVD: flags clear on "write 1 to CTCIF or CGIF").
check 0x0        "IFCR CGIF clears ISR"

echo
echo "[6b] DMA: enabling with CNDTR=0 transfers nothing"
# The 56x PTC code loader sets EN first and the PTC program writes CNDTR later;
# an unconditional transfer on enable would advance CM0AR 4 bytes early
# (DESIGN.md §5.4). Channel 2 uses the same MEM2MEM config with CNDTR=0.
check 0x11223344 "destination untouched (zero count, no transfer)"
check 0x0        "CNDTR stays 0"
check 0x20000300 "CM0AR not advanced"
check 0x20000310 "CPAR not advanced"

echo
echo "[7] EZIP: decompress to AHB"
# 12 bytes of plaintext 11 22 .. cc, 14 bytes after raw deflate. This is the real
# decode path: PARA selects MOD_GZIP with AHB output, and CTRL.START produces it.
#
# Note the input is **raw deflate, with no gzip header or trailer**. SDK assets
# are built that way (`ezip -gzip <file> -length -noheader`, see DESIGN.md
# §6.2), and the hardware accepts only this: a full gzip stream decodes wrongly.
check 0x44332211 "GZIP first 4 bytes"
check 0x88776655 "GZIP next 4 bytes"
check 0xccbbaa99 "GZIP last 4 bytes"
# DB_DATA1 is geometry: START/END_POINT give col 0..3, row 0, so 4x1.
# Row is the low half, col the high half; swapped, this would be 2x3.
check 0x40001    "DB_DATA1 = width 4 height 1"
# DB_DATA2 is the input bytes actually consumed (the deflate stream says where it ends).
check 0xe        "DB_DATA2 = 14 (raw deflate stream length)"
# HAL_EZIP_Decode polls INT_MASK, not INT_STA, and never touches INT_EN.
check 0x1        "INT_MASK sets END"

echo
echo "[7b] EZIP: LZ4"
# A hand-built raw LZ4 block (first 4 bytes are the block length, as in SDK .dat assets):
#   80           token: 8 literals, match-length code 0
#   01..08       8 literals
#   08 00        offset 8
# Match-length code 0 is 4 bytes, so the first 4 literals repeat, 12 bytes total.
check 0x04030201 "LZ4 first 4 bytes (literals)"
check 0x08070605 "LZ4 next 4 bytes (literals)"
check 0x04030201 "LZ4 last 4 bytes (copy back at offset 8)"
check 0xf        "DB_DATA2 = 15 (4-byte block length + 11-byte block)"

echo
echo "[7c] EZIP: the two interrupt registers are independently W1C"
check 0x0        "INT_STA write 1 clears"
# INT_MASK is independent; clearing INT_STA must not clear it -- the polling path reads it.
check 0x1        "INT_MASK survives clearing INT_STA"
check 0x0        "INT_MASK write 1 also clears itself"

echo
echo "[7d] EZIP: a bad block only reports an error and leaves the target alone"
# Offset 0xbb points at data not yet decoded; the decoder must reject it, not read past memory.
check 0x8        "INT_MASK sets BTYPE_ERR"
check 0xdeadbeef "destination memory untouched"

echo
echo "[7e] SBUS alias: one memory block at two addresses"
# HAL's HCPU_MPI_SBUS_ADDR() just adds 0x50000000 to an MPI CBUS address. The
# machine does not translate back per device; each MPI memory is mapped at both:
#   - 52x boot storage (MPI1 PSRAM on the acceptance board) at 0x10000000 / 0x60000000;
#     with `mpi1-psram=off` (NOR flash) both addresses are still mapped.
#   - 56x PSRAM (MPI1) at 0x10000000 / 0x60000000, its CBUS view only the MPI1
#     window's 4 MB; flash (MPI3) at 0x14000000 / 0x64000000.
# So the CPU reads the same bytes at either address, and EZIP reads correctly via SBUS.
#
# This section uses its own session while [8]'s reads are in the long vals chain
# above, so save and restore the chain position around it.
saved_vals=$vals
saved_i=$i

# 52x default (mpi1-psram): 0x10000000 is PSRAM's MPI1 CBUS view and
# 0x60000000 the SBUS view of the same PSRAM. -kernel puts the stream in the CBUS
# view; the CPU reads the same at both, and EZIP decodes from the SBUS address.
f=$(mktemp)
printf '\x13\x54\x32\x76\x09\x4d\x2b\xef\x98\xb9\x6a\xf7\x19\x00' > "$f"
out7e=$(printf '%s\n' \
    'readl 0x10000000' \
    'readl 0x60000000' \
    'writel 0x50006018 0x00030000' \
    'writel 0x50006008 0x20002000' \
    'writel 0x50006004 0x60000000' \
    'writel 0x5000600c 0x00000003' \
    'writel 0x50006000 0x00000001' \
    'readl 0x20002000' \
    'readl 0x20002004' \
    'readl 0x20002008' \
    'writel 0x10000000 0xdeadbeef' \
    'readl 0x60000000' \
    'writel 0x60400000 0x5a5a5a5a' \
    'readl 0x60400000' \
    'writel 0x60fffffc 0xcafef00d' \
    'readl 0x10fffffc' \
    'writel 0x11000000 0x5a5a5a5a' \
    'readl 0x11000000' \
    | qtest_run "$QTEST_TIMEOUT" sf32lb52x -display none -serial none \
          -accel qtest -kernel "$f")
rm -f "$f"
vals=$(echo "$out7e" | grep '^OK 0x')
i=0
check 0x76325413 "52x CPU reads MPI1 PSRAM CBUS 0x10000000"
check 0x76325413 "52x CPU reads MPI1 PSRAM SBUS 0x60000000"
check 0x44332211 "52x EZIP decodes PSRAM via SBUS: first 4 bytes"
check 0x88776655 "52x EZIP decodes PSRAM via SBUS: next 4 bytes"
check 0xccbbaa99 "52x EZIP decodes PSRAM via SBUS: last 4 bytes"
check 0xdeadbeef "52x write CBUS, immediately visible via SBUS"
check 0x5a5a5a5a "52x PSRAM at 0x60400000 reads and writes normally"
check 0xcafef00d "52x PSRAM CBUS view reaches 16 MB (0x10fffffc)"
check 0 "52x PSRAM CBUS view does not pass 16 MB (0x11000000)"

# 52x NOR mode (mpi1-psram=off): the same CBUS window becomes read-only XIP, its
# SBUS alias is another view, and PSRAM is separate memory below 0x60000000.
f=$(mktemp)
printf '\x13\x54\x32\x76\x09\x4d\x2b\xef\x98\xb9\x6a\xf7\x19\x00' > "$f"
out7e=$(printf '%s\n' \
    'readl 0x10000000' \
    'readl 0x60000000' \
    'writel 0x50006018 0x00030000' \
    'writel 0x50006008 0x20002000' \
    'writel 0x50006004 0x60000000' \
    'writel 0x5000600c 0x00000003' \
    'writel 0x50006000 0x00000001' \
    'readl 0x20002000' \
    'readl 0x20002004' \
    'readl 0x20002008' \
    'writel 0x60000000 0xdeadbeef' \
    'readl 0x60000000' \
    'writel 0x60400000 0x5a5a5a5a' \
    'readl 0x60400000' \
    | qtest_run "$QTEST_TIMEOUT" "sf32lb52x,mpi1-psram=off" \
          -display none -serial none -accel qtest -kernel "$f")
rm -f "$f"
vals=$(echo "$out7e" | grep '^OK 0x')
i=0
check 0x76325413 "52x NOR CPU reads flash CBUS 0x10000000"
check 0x76325413 "52x NOR CPU reads flash SBUS 0x60000000"
check 0x44332211 "52x NOR EZIP decodes flash: first 4 bytes"
check 0x88776655 "52x NOR EZIP decodes flash: next 4 bytes"
check 0xccbbaa99 "52x NOR EZIP decodes flash: last 4 bytes"
check 0x76325413 "52x NOR alias is read-only (write to 0x60000000 discarded)"
check 0x5a5a5a5a "in 52x NOR mode 0x60400000 is still PSRAM"

# 52x MPI1 PSRAM + MPI2 NOR (the n16r8 layout): the code partition is at MPI2
# offset 0x20000 and PSRAM stays in MPI1. flash-base moves only the flash window;
# MPI1's CBUS view stays at 0x10000000; the raw -kernel image lands at flash-base, so the stream is read from 0x12020000.
f=$(mktemp)
printf '\x13\x54\x32\x76\x09\x4d\x2b\xef\x98\xb9\x6a\xf7\x19\x00' > "$f"
out7e=$(printf '%s\n' \
    'readl 0x12020000' \
    'readl 0x62020000' \
    'writel 0x10000000 0x13572468' \
    'readl 0x10000000' \
    'writel 0x10000000 0xdeadbeef' \
    'readl 0x60000000' \
    'writel 0x50006018 0x00030000' \
    'writel 0x50006008 0x20002000' \
    'writel 0x50006004 0x62020000' \
    'writel 0x5000600c 0x00000003' \
    'writel 0x50006000 0x00000001' \
    'readl 0x20002000' \
    'readl 0x20002004' \
    'readl 0x20002008' \
    'writel 0x107ffffc 0xcafef00d' \
    'readl 0x607ffffc' \
    'readl 0xE000ED08' \
    | qtest_run "$QTEST_TIMEOUT" \
          "sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x800000" \
          -display none -serial none -accel qtest -kernel "$f")
rm -f "$f"
vals=$(echo "$out7e" | grep '^OK 0x')
i=0
check 0x76325413 "52x+MPI2 NOR: code partition CBUS 0x12020000"
check 0x76325413 "52x+MPI2 NOR: code partition SBUS 0x62020000"
check 0x13572468 "52x+MPI2 NOR: 0x10000000 is the writable PSRAM CBUS view"
check 0xdeadbeef "52x+MPI2 NOR: write PSRAM CBUS, immediately visible via SBUS"
check 0x44332211 "52x+MPI2 NOR: EZIP decodes flash via SBUS: first 4 bytes"
check 0x88776655 "52x+MPI2 NOR: EZIP decodes flash via SBUS: next 4 bytes"
check 0xccbbaa99 "52x+MPI2 NOR: EZIP decodes flash via SBUS: last 4 bytes"
check 0xcafef00d "52x+MPI2 NOR: PSRAM CBUS view reaches 8 MB (0x107ffffc)"
check 0x12020000 "52x+MPI2 NOR: VTOR points at flash-base"

# When PSRAM exceeds the MPI1 window (32 MB), the CBUS view must stop at the
# window end. Write PSRAM's 32nd MB via SBUS; 0x12000000 must read nothing, or the alias covers MPI2.
out7e=$(printf '%s\n' \
    'writel 0x62000000 0xdeadbeef' \
    'readl 0x62000000' \
    'readl 0x12000000' \
    | qtest_run "$QTEST_TIMEOUT" "sf32lb52x,psram-size=0x3000000" \
          -display none -serial none -accel qtest)
vals=$(echo "$out7e" | grep '^OK 0x')
i=0
check 0xdeadbeef "52x: PSRAM SBUS 32nd MB is writable (0x62000000)"
check 0          "52x: PSRAM CBUS view stops at the MPI1 window end (0x12000000)"

# A raw image's load limit depends only on the flash window. When flash is outside
# MPI1, PSRAM must not truncate it -- MIN(flash-size, psram-size) would cut this
# 1.5 MB image to 1 MB or refuse it. The image puts a marker at 0x140000, read at flash-base+0x140000.
f=$(mktemp)
truncate -s $((0x180000)) "$f"
printf '\x67\x45\x23\x01' | dd of="$f" bs=1 seek=$((0x140000)) conv=notrunc 2>/dev/null
out7e=$(printf '%s\n' 'readl 0x12160000' \
    | qtest_run "$QTEST_TIMEOUT" \
          "sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x100000" \
          -display none -serial none -accel qtest -kernel "$f")
rm -f "$f"
vals=$(echo "$out7e" | grep '^OK 0x')
i=0
check 0x01234567 "52x+MPI2 NOR: raw image not truncated by PSRAM size"

vals=$saved_vals
i=$saved_i


echo
echo "[7f] EZIP: window-bytes default"
# The full-screen watch face's compressed stream exceeds 64 KiB, so the source
# window defaults to 1 MiB. This can only be read from a device property: the
# qtest protocol cannot see QOM, so QMP asks; -accel qtest is required or the CPU hits HardFault.
wb=$(printf '%s\n' \
        '{"execute":"qmp_capabilities"}' \
        '{"execute":"qom-get","arguments":{"path":"/machine/ezip","property":"window-bytes"}}' \
        '{"execute":"quit"}' \
    | timeout 10 "$QEMU" -M sf32lb52x -accel qtest -display none -serial none \
          -qmp stdio 2>/dev/null \
    | grep -o '"return": [0-9][0-9]*' | tail -1 | grep -o '[0-9]*$')
if [ "${wb:-}" = "1048576" ]; then
    printf '  [PASS] %-40s = %s\n' "window-bytes default 1 MiB" "$wb"
else
    printf '  [FAIL] %-40s expected 1048576, got %s\n' \
        "window-bytes default" "${wb:-<none>}"
    FAILED=$((FAILED + 1))
fi
echo
echo "[8] EPIC: opaque fill"
# HAL_EPIC_Fill with alpha==0xFF configures no layer at all, only CANVAS_BG and the
# rectangle, so this also proves "draw without a layer". RGB888 output, B,G,R per pixel.
check 0x33112233 "fill pixel 0 (B=33 G=22 R=11)"
check 0x22331122 "fill pixel 1"
check 0x11       "first byte of fill pixel 2"
check 0x0        "STATUS reads 0 (the job completes in the START write)"
check 0x10000    "EOF_IRQ sets the STATUS bit"
# EPIC_WaitDone reads PERF_CNT twice then writes 0 on 52x, so it must be readable and writable.
check 0x0        "PERF_CNT readable"

echo
echo "[8b] EPIC: layer blending"
# Two target RGB565 pixels, white 0xFFFF and black 0x0000, kept intact by
# ALL_BLENDING_BYPASS; L0 has two pure red 0xF800 pixels blended with ALPHA_SEL + ALPHA=128.
#   alpha = 128, out = (src*128 + dst*127 + 127) / 255
#   white: R=(255*128+255*127+127)/255=255  G=B=(0+255*127+127)/255=127
#         -> in 565 R=31 G=31 B=15 -> 0xFBEF
#   black: R=(255*128+0+127)/255=128        G=B=0
#         -> in 565 R=16 -> 0x8000
check 0x8000fbef "white blends to 0xFBEF, black to 0x8000"

echo
echo "[8c] EPIC: VL layer rotation and scaling"
# These pin the VL transform unit; registers are set as the HAL would compute them
# and expected pixels are derived by hand. 2x2 RGB565 source at 0x20002000 (pitch 4):
#   (0,0)=0xF800 red  (1,0)=0x07E0 green
#   (0,1)=0x001F blue  (1,1)=0xFFFF white
# Canvas cleared to CANVAS_BG=0x80 (B channel), 0x0010 in RGB565.
#
# Rotation: the HAL divides the input angle (0.1 degree) by 10, so 90 degrees is
# ROT_DEG=90, with DEG_FORCE forcing |sin|=1/|cos|=0 (Q1.12, 4096 and 0; see §7.5).
# The source rotates 90 degrees about pivot(2,2) and shifts into a 5x5 window at
# TL(0,0); inversely src_x = ly-1, src_y = 3-lx. Interpolation needs a full 2x2
# footprint, and only output pixel (3,1) satisfies it; the rest stay CANVAS_BG.
out=$(run \
    'write 0x20002000 0x8 0x00f8e0071f00ffff' \
    'writel 0x50007018 0x00000080' \
    'writel 0x50007010 0x00000000' \
    'writel 0x50007014 0x00040004' \
    'writel 0x5000701c 0x40040000' \
    'writel 0x50007020 0x00000000' \
    'writel 0x50007024 0x00040004' \
    'writel 0x50007028 0x00010001' \
    'writel 0x50007030 0x20002000' \
    'writel 0x50007034 0x00000168' \
    'writel 0x5000703c 0x00010000' \
    'writel 0x50007040 0x00010000' \
    'writel 0x50007048 0x30000000' \
    'writel 0x50007108 0x80040004' \
    'writel 0x5000710c 0x00020002' \
    'writel 0x50007110 0x00010001' \
    'writel 0x50007114 0x00000000' \
    'writel 0x50007118 0x00000000' \
    'writel 0x500070f8 0x00000000' \
    'writel 0x500070fc 0x20003000' \
    'writel 0x50007100 0x00000000' \
    'writel 0x50007000 0x00000001' \
    'readl 0x20003000' \
    'readl 0x2000300e' \
    'readl 0x20003018')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x00100010 "rotate 90: areas not covered by the source keep CANVAS_BG"
check 0xf8000010 "rotate 90: only (3,1) has a full footprint and picks up red"
check 0x00100010 "rotate 90: incomplete footprints are not drawn"

# Scale: 2x enlargement. HAL input is fixed point with 1024=1.0, so 2x writes 512,
# which becomes 512<<6 = 0x8000 (0.5 in 16.16). With init=0,
# src = (lx * 0x8000) >> 16 = lx/2, and half-pixels blend two neighbours bilinearly.
out=$(run \
    'write 0x20002000 0x8 0x00f8e0071f00ffff' \
    'writel 0x50007018 0x00000080' \
    'writel 0x50007010 0x00000000' \
    'writel 0x50007014 0x00030003' \
    'writel 0x5000701c 0x40040000' \
    'writel 0x50007020 0x00000000' \
    'writel 0x50007024 0x00030003' \
    'writel 0x50007028 0x00010001' \
    'writel 0x50007030 0x20002000' \
    'writel 0x50007034 0x00000000' \
    'writel 0x5000703c 0x00008000' \
    'writel 0x50007040 0x00008000' \
    'writel 0x50007048 0x00000000' \
    'writel 0x50007114 0x00000000' \
    'writel 0x50007118 0x00000000' \
    'writel 0x500070f8 0x00000000' \
    'writel 0x500070fc 0x20003000' \
    'writel 0x50007100 0x00000000' \
    'writel 0x50007000 0x00000001' \
    'readl 0x20003000' \
    'readl 0x20003004' \
    'readl 0x20003010' \
    'readl 0x20003014')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x7c00f800 "scale 2x: half-pixel is half red, half green ((0,0) red, (1,0) mixed)"
check 0x07e007e0 "scale 2x: source (1,0) green covers (2,0)(3,0)"
check 0x841f001f "scale 2x: half-pixel is half blue, half white ((0,1) blue, (1,1) mixed)"
check 0xffffffff "scale 2x: source (1,1) white lands in the last two pixels of row 2"

echo
echo "[8d] EPIC: memory-layer downscale (RGB565 source)"
# This pins epic_draw_layer_transformed()'s downscale path -- [8c] only pins 2x
# upscale, and the memory path's downscale was untested in qtest. 4x4 RGB565
# source at 0x20002000, pitch 4 pixels = 8 bytes (VL_CFG's width is this **byte**
# count, see [8c]), canvas 4x4, uncovered pixels keep CANVAS_BG=0x0010:
#   row0 red green blue white     row2 green blue white red
#   row1 row3 are decoys; a 2x downscale must not sample them
# Downscale 2x: SCALE_RATIO = 0x20000 (2.0 in 16.16), init = 0, so
#   src = (0 + lx*0x20000) >> 16 = 2*lx, sampling only even indices, the four corners
#   (0,0) red (2,0) blue (0,2) green (2,2) white, downscaled to 2x2 at TL(0,0).
out=$(run \
    'write 0x20002000 0x20 0x00f8e0071f00ffff1111222233334444e0071f00ffff00f85555666677778888' \
    'writel 0x50007018 0x00000080' \
    'writel 0x50007010 0x00000000' \
    'writel 0x50007014 0x00030003' \
    'writel 0x5000701c 0x40080000' \
    'writel 0x50007020 0x00000000' \
    'writel 0x50007024 0x00010001' \
    'writel 0x50007028 0x00030003' \
    'writel 0x50007030 0x20002000' \
    'writel 0x50007034 0x00000000' \
    'writel 0x5000703c 0x00020000' \
    'writel 0x50007040 0x00020000' \
    'writel 0x50007048 0x00000000' \
    'writel 0x50007114 0x00000000' \
    'writel 0x50007118 0x00000000' \
    'writel 0x500070f8 0x00000000' \
    'writel 0x500070fc 0x20003000' \
    'writel 0x50007100 0x00000000' \
    'writel 0x50007000 0x00000001' \
    'readl 0x20003000' \
    'readl 0x20003008' \
    'readl 0x20003010' \
    'readl 0x20003018')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x001ff800 "downscale 2x: source (0,0) red / (2,0) blue -> output row 0"
check 0xffff07e0 "downscale 2x: source (0,2) green / (2,2) white -> output row 1"
check 0x00100010 "downscale 2x: output row 2 is outside the box, keeps CANVAS_BG"
check 0x00100010 "downscale 2x: output row 3 is outside the box, keeps CANVAS_BG"

echo
echo "[8e] EPIC: transformed layers take the mask too"
# Repeat [8c]'s 2x upscale with a mask keeping only the left column. The VL mask
# enable is bit5 and the rectangle uses **canvas** coordinates, so the masked
# right pixel keeps CANVAS_BG (0x0010); without the mask call it returns to the 0x7c00 half-blend.
out=$(run \
    'write 0x20002000 0x8 0x00f8e0071f00ffff' \
    'write 0x20006000 2 0xff00' \
    'writel 0x50007018 0x00000080' \
    'writel 0x50007010 0' \
    'writel 0x50007014 1' \
    'writel 0x5000701c 0x40040000' \
    'writel 0x50007020 0' \
    'writel 0x50007024 1' \
    'writel 0x50007028 0x00010001' \
    'writel 0x50007030 0x20002000' \
    'writel 0x50007034 0' \
    'writel 0x5000703c 0x00008000' \
    'writel 0x50007040 0x00008000' \
    'writel 0x50007048 0' \
    'writel 0x50007114 0' \
    'writel 0x50007118 0' \
    'writel 0x500070f8 0' \
    'writel 0x500070fc 0x20003000' \
    'writel 0x50007100 0' \
    'writel 0x500070c4 0' \
    'writel 0x500070c8 1' \
    'writel 0x500070cc 0x20006000' \
    'writel 0x500070c0 0x10008020' \
    'writel 0x50007000 1' \
    'readl 0x20003000')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x0010f800 "the transform path's right pixel is masked to background"

echo
echo "[8f] EPIC: scaler values sampled from real hardware"
# [8c]/[8d] expectations are hand-derived; these come from real-board screenshots
# (the cases in notes/qtest-epic-pixels.py from PR #1, not imported here), pinning
# bilinear rounding and rotated sampling independently of the model's own maths.
# Canvas is 2x1 or 1x1; VL source at 0x20004000.
#   half pixel: red/black source cells, H=0.5, output 0xf800/0x0078;
#   both axes: 2x2 source + start phase 0.5/0.795, yields 0x7584;
#   8-bit: start phase only to 0x0fff; unrotated 8-bit weights give 0x6108 (12 bits: 0x8210);
#   12-bit: DEG_FORCE + identity rotation (cos=4096), yields 0xd9b5;
#   footprint: start phase 1.0 puts the 2x2 footprint outside, nothing drawn, 0xffff kept.
out=$(run \
    'write 0x20004000 4 0x00f80000' \
    'writel 0x50007010 0' \
    'writel 0x50007014 1' \
    'writel 0x50007018 0x02000000' \
    'writel 0x500070f8 0' \
    'writel 0x500070fc 0x20008000' \
    'writel 0x50007100 0' \
    'writel 0x50007050 0' \
    'writel 0x5000701c 0x40040000' \
    'writel 0x50007020 0' \
    'writel 0x50007024 1' \
    'writel 0x50007028 0x00010000' \
    'writel 0x50007030 0x20004000' \
    'writel 0x5000703c 0x00008000' \
    'writel 0x50007040 0x00010000' \
    'writel 0x50007114 0' \
    'writel 0x50007118 0' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20004000 8 0x547cfcde137498ad' \
    'writel 0x50007014 0' \
    'writel 0x50007024 0' \
    'writel 0x50007028 0x00010001' \
    'writel 0x50007114 0x000037ff' \
    'writel 0x50007118 0x0000cb7f' \
    'writel 0x50007000 1' \
    'read 0x20008000 2' \
    'write 0x20004000 8 0x00000000ffffffff' \
    'writel 0x50007114 0' \
    'writel 0x50007118 0x00000fff' \
    'writel 0x50007000 1' \
    'read 0x20008000 2' \
    'write 0x20004000 8 0x1ce777a51374f26b' \
    'writel 0x50007114 0x00002340' \
    'writel 0x50007118 0x00005ba0' \
    'writel 0x50007048 0x20008000' \
    'writel 0x50007000 1' \
    'read 0x20008000 2' \
    'writel 0x50007114 0x00010000' \
    'write 0x20008000 2 0xffff' \
    'writel 0x50007000 1' \
    'read 0x20008000 2')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x00f80078 "real board: half-pixel bilinear"
check 0x7584     "real board: both-axis 8-bit weight rounding"
check 0x6108     "real board: unrotated uses 8-bit weights (12 bits gives 0x8210)"
check 0xd9b5     "real board: rotated 12-bit weight rounding"
check 0xffff     "real board: footprint outside the box is not drawn"

echo
echo "[9] EZIP: private format (really runs the SDK's ezip_linux)"
# This section verifies the seam between model and external tool: hand the stream
# to the tool, parse its 4-byte header into width/height, then put the 7548 pixels into DST.
#
# Use the SDK's own example asset: a 2980-byte stream whose result is 7548 = 68*37*3
# bytes of pixels. Compare the whole block, because word-by-word readl takes 1887 reads.
#
# The tool and assets may be absent (only the qemu repo checked out), so skip;
# real acceptance is the real-firmware step; this only pins the tool invocation.
SDK=${SIFLI_SDK:-/mnt/e/code2/SiFli-SDK}
TOOL=$SDK/tools/png2ezip/ezip_linux
ASSET_SRC=$SDK/example/hal/ezip/assets/clock_mickey_shoe01_565A_s_ezip.dat
ASSET_PIX=$SDK/example/hal/ezip/assets/clock_mickey_shoe01_565A.dat

strip_array() {
    sed 's,/\*.*\*/,,g; s,//.*,,' "$1" | grep -o '0x[0-9a-fA-F]\{2\}' \
        | tr -d '\n' | sed 's/0x//g'
}

if [ ! -x "$TOOL" ] || [ ! -r "$ASSET_SRC" ] || [ ! -r "$ASSET_PIX" ]; then
    echo "  [SKIP] missing $TOOL or SDK assets; point SIFLI_SDK at the SDK root to enable"
else
    src_hex=$(strip_array "$ASSET_SRC")
    pix_hex=$(strip_array "$ASSET_PIX")
    src_len=$(( ${#src_hex} / 2 ))
    pix_len=$(( ${#pix_hex} / 2 ))
    if [ "$src_len" -ne 2980 ] || [ "$pix_len" -ne 7548 ]; then
        echo "  [FAIL] wrong asset lengths: source $src_len, pixels $pix_len"
        FAILED=$((FAILED + 1))
    else
        # Source at 0x20004000, result at 0x20005000.
        out9=$(printf '%s\n' \
                "write 0x20004000 $src_len 0x$src_hex" \
                'writel 0x50006008 0x20005000' \
                'writel 0x50006004 0x20004000' \
                'writel 0x5000600c 0x00000001' \
                'writel 0x50006000 0x00000001' \
                "b64read 0x20005000 $pix_len" \
            | qtest_run "$QTEST_TOOL_TIMEOUT" "sf32lb52x,ezip-tool=$TOOL" \
                  -display none -serial none -accel qtest)
        # b64read is the only reply with a payload (write/writel answer just OK).
        got=$(echo "$out9" | grep '^OK .' | tail -1 | sed 's/^OK //')
        if [ -z "$got" ]; then
            echo "  [FAIL] cannot get the b64read result"
            FAILED=$((FAILED + 1))
        else
            got_sha=$(printf '%s' "$got" | base64 -d | sha1sum | cut -d' ' -f1)
            want_sha=$(printf '%s' "$pix_hex" | xxd -r -p | sha1sum \
                       | cut -d' ' -f1)
            if [ "$got_sha" = "$want_sha" ]; then
                printf '  [PASS] %-40s = %s\n' \
                    "private format 2980B -> 7548B byte-identical" "${got_sha:0:12}"
            else
                printf '  [FAIL] %-40s expected %s, got %s\n' \
                    "private-format decode" "${want_sha:0:12}" "${got_sha:0:12}"
                FAILED=$((FAILED + 1))
            fi
        fi
    fi
fi

echo
echo "[9b] EZIP -> EPIC: decoded output feeds the 2D pipeline"
# Same private-format path as [9], but PARA.OUT_SEL selects EPIC (bit0 = 0): pixels
# do not land in memory but stay in EZIP for EPIC's co-engine. EPIC's COENG_CFG
# says which layer consumes it: EZIP_EN(bit0) + EZIP_CH_SEL(bits[2:1]), and CH_SEL = 0
# is VL (HAL's LayerIdx2CH, not the layer number). VL_SRC still holds the compressed
# stream address and must never be read as pixels -- the separation this path needs.
#
# The window is decoded row 10, x=28..31 (START/END_POINT carry col in bit31:16 and
# row in bit15:0, i.e. START=0x001c000a, END=0x001f000a). The first two pixels have alpha=255,
# so output equals the asset's 565 values 0xffc9/0xb4e6; the next two have alpha=248/243,
# giving 0x0820/0x5aa2 blended onto black -- note x=31: the original 0x62c3 becomes
# 0x5aa2 when blended and stays 0x62c3 otherwise. HAL passes EPIC_LAYER_OPAQUE for
# the EZIP layer, so neither alpha bit is set in CFG; read as an ordinary layer it
# would draw 0x62c3. This cell pins "co-engine pixels carry their own alpha".
#
# The layer TL is the cropped source's top-left, the window origin (28,10); the frame starts there.
# Canvas 32x11 with VL full-size; sample (28,10) is at word offset (10*32+28)*2 = 696.
if [ ! -x "$TOOL" ] || [ ! -r "$ASSET_SRC" ]; then
    echo "  [SKIP] missing $TOOL or SDK assets; point SIFLI_SDK at the SDK root to enable"
else
    src_hex=$(strip_array "$ASSET_SRC")
    src_len=$(( ${#src_hex} / 2 ))
    out9b=$(printf '%s\n' \
            "write 0x20004000 $src_len 0x$src_hex" \
            'writel 0x50006004 0x20004000' \
            'writel 0x5000600c 0x00000000' \
            'writel 0x50006014 0x001c000a' \
            'writel 0x50006018 0x001f000a' \
            'writel 0x50006000 0x00000001' \
            'writel 0x500070f8 0x00000000' \
            'writel 0x500070fc 0x20005000' \
            'writel 0x50007100 0x00000000' \
            'writel 0x50007010 0x00000000' \
            'writel 0x50007014 0x000a001f' \
            'writel 0x50007018 0x01000000' \
            'writel 0x5000701c 0x40000002' \
            'writel 0x50007020 0x000a001c' \
            'writel 0x50007024 0x000a001f' \
            'writel 0x500070d0 0x00000001' \
            'writel 0x50007000 0x00000001' \
            'readl 0x200052b8' \
            'readl 0x200052bc' \
            'write 0x200052b8 8 0x0000000000000000' \
            'write 0x20006000 2 0xffff' \
            'writel 0x500070c4 0x000a001c' \
            'writel 0x500070c8 0x000a001d' \
            'writel 0x500070cc 0x20006000' \
            'writel 0x500070c0 0x10008020' \
            'writel 0x50007000 0x00000001' \
            'readl 0x200052b8' \
            'readl 0x200052bc' \
        | qtest_run "$QTEST_TOOL_TIMEOUT" "sf32lb52x,ezip-tool=$TOOL" \
              -display none -serial none -accel qtest)
    # Four read replies: the first two without a mask, the last two with the mask
    # narrowed to col 28..29, so col 30/31 is outside and stays zero after redraw.
    got0=$(echo "$out9b" | grep '^OK 0x' | tail -4 | sed -n '1p' | sed 's/^OK //')
    got1=$(echo "$out9b" | grep '^OK 0x' | tail -4 | sed -n '2p' | sed 's/^OK //')
    gotm0=$(echo "$out9b" | grep '^OK 0x' | tail -4 | sed -n '3p' | sed 's/^OK //')
    gotm1=$(echo "$out9b" | grep '^OK 0x' | tail -4 | sed -n '4p' | sed 's/^OK //')
    for pair in "0xb4e6ffc9:$got0:opaque pixels land at their asset values" \
                "0x5aa20820:$got1:translucent pixels blend onto black using decoded alpha" \
                "0xb4e6ffc9:$gotm0:pixels inside the mask land normally" \
                "0x0:$gotm1:pixels outside the mask rectangle are not drawn"; do
        want=${pair%%:*}; rest=${pair#*:}; got=${rest%%:*}; what=${rest#*:}
        if [ -n "$got" ] && [ $((got)) -eq $((want)) ]; then
            printf '  [PASS] %-40s = %s\n' "$what" "$got"
        else
            printf '  [FAIL] %-40s expected %s, got %s\n' \
                "$what" "$want" "${got:-<none>}"
            FAILED=$((FAILED + 1))
        fi
    done
fi

echo
echo "[9c] EZIP: EPIC output must report END even on failure, never an error bit"
# EPIC's co-engine handshake uses only the completion callback, which
# HAL_EZIP_IRQHandler invokes only on END (bf0_hal_ezip.c:530); an error bit would
# leave firmware stuck in while (epic->coeng_state) (bf0_hal_epic.c:4688). With
# EPIC output the model records the error and finishes with END; AHB still reports it ([7d]).
#
# Point SRC_ADDR somewhere unreadable to force a decode failure.
out=$(run \
    'writel 0x50006004 0xffffffff' \
    'writel 0x5000600c 0x00000000' \
    'writel 0x50006014 0x00000000' \
    'writel 0x50006018 0x00000001' \
    'writel 0x50006000 0x00000001' \
    'readl 0x50006024' \
    'readl 0x50006028')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x1 "INT_STA reports END, not BTYPE_ERR"
check 0x1 "INT_MASK reports END, not BTYPE_ERR"

echo
echo "[9d] EZIP -> EPIC: co-engine layer with scaling"
# Same path as [9b] with one extra SCALE_RATIO write. The HAL allows scaling a
# co-engine layer and rejects only rotation (bf0_hal_epic.c:6196-6204); EPIC is
# still programmed: only the pixel source changes, the inverse mapping is the
# same, and samples become (sx-start_col, sy-start_row) in the frame; outside is not drawn.
#
# The window is still the 4 pixels of source row 10, x=28..31; H=0x8000 means one
# source pixel covers two output pixels. The layer TL is the cropped source's
# top-left, sits at (56,10); SCALE_INIT biases back to 28/10, so src = 28 + (x-56)/2:
#   x=56 -> source 28 -> frame[0] alpha=255 -> 0xffc9
#   x=58 -> source 29 -> frame[1] alpha=255 -> 0xb4e6
#   x=60 -> source 30 -> frame[2] alpha=248 -> blended onto black 0x0820
#   x=62 -> source 31 -> frame[3] alpha=243 -> blended onto black 0x5aa2
# Odd x lands on a half-pixel and blends two neighbours; only integer points are
# sampled here; interpolation is pinned in [8c]. Canvas 64x11, read points:
# (10*64+56)*2 = 1392 = 0x570.
if [ ! -x "$TOOL" ] || [ ! -r "$ASSET_SRC" ]; then
    echo "  [SKIP] missing $TOOL or SDK assets; point SIFLI_SDK at the SDK root to enable"
else
    src_hex=$(strip_array "$ASSET_SRC")
    src_len=$(( ${#src_hex} / 2 ))
    out9d=$(printf '%s\n' \
            "write 0x20004000 $src_len 0x$src_hex" \
            'writel 0x50006004 0x20004000' \
            'writel 0x5000600c 0x00000000' \
            'writel 0x50006014 0x001c000a' \
            'writel 0x50006018 0x001f000a' \
            'writel 0x50006000 0x00000001' \
            'writel 0x500070f8 0x00000000' \
            'writel 0x500070fc 0x20005000' \
            'writel 0x50007100 0x00000000' \
            'writel 0x50007010 0x00000000' \
            'writel 0x50007014 0x000a003f' \
            'writel 0x50007018 0x01000000' \
            'writel 0x5000701c 0x40000002' \
            'writel 0x50007020 0x000a0038' \
            'writel 0x50007024 0x000a003f' \
            'writel 0x5000703c 0x00008000' \
            'writel 0x50007040 0x00010000' \
            'writel 0x50007114 0x001c0000' \
            'writel 0x50007118 0x000a0000' \
            'writel 0x500070d0 0x00000001' \
            'writel 0x50007000 0x00000001' \
            'readw 0x20005570' \
            'readw 0x20005574' \
            'readw 0x20005578' \
            'readw 0x2000557c' \
            'write 0x20005570 8 0x0000000000000000' \
            'write 0x20006000 1 0xff' \
            'writel 0x500070c4 0x000a0038' \
            'writel 0x500070c8 0x000a0038' \
            'writel 0x500070cc 0x20006000' \
            'writel 0x500070c0 0x10000020' \
            'writel 0x50007000 0x00000001' \
            'readw 0x20005570' \
            'readw 0x20005574' \
        | qtest_run "$QTEST_TOOL_TIMEOUT" "sf32lb52x,ezip-tool=$TOOL" \
              -display none -serial none -accel qtest)
    vals=$(echo "$out9d" | grep '^OK 0x' | tail -6)
    i=0
    check 0xffc9 "source 28 lands at x=56"
    check 0xb4e6 "source 29 lands at x=58"
    check 0x0820 "source 30 (alpha 248) lands at x=60"
    check 0x5aa2 "source 31 (alpha 243) lands at x=62"
    check 0xffc9 "scaled path: pixels inside the mask land normally"
    check 0x0 "scaled path: pixels outside the mask are not drawn"
fi


echo
echo "[9e] EZIP palette stream: co-engine restores palette alpha"
# Palette streams (type 0x13) carry colour and alpha in the table; the index stream
# has none. The vendor tool's RGB565 output throws both away, so the model feeds
# the co-engine RGB888, replaces the palette with "grey = alpha" and decodes again
# to read green. The stream is from SDK watch asset img_calendar
# (88x88, 17-entry B,G,R,A palette), embedded to avoid the SDK's generated dir.
# Window row 3, x=10..13; alphas are 0/51/119/119. Entry 1 is changed before the
# run to (B=0,G=0,R=0xff, a=0x33), so this cell must blend red (swapped channels
# would give blue). The other colour (255,254,254) blends to 0x73ae; without alpha the row is opaque white.
if [ ! -x "$TOOL" ]; then
    echo "  [SKIP] missing $TOOL; point SIFLI_SDK at the SDK root to enable"
else
    pal_hex=$(cat <<'HEX'
000002ad130820000058005800110000ffffff00fefeff33fefeff77fefeff44
fefeff00fefeff55fefefffffefeffeefefeffbbfefeffddfefeff99fefeff11
fefeff66fefeff22fefeff88fefeffaafefeffcced99619aa3200c8625888228
72ffd3ae55412041b46e9fe9ee907f33ca6b9a7c09419b6a943100e08bb1f69e
b1658d0010eb1f149877b1f5b2607d743b64c1ac7b647970f30c2c3e05e63f00
569f024b770bb661bf44a8cdadd26530b11acae0b6822bb8821f81899e7ea18d
5c00bf6715fc15e05a20155cc1ff1518b09d5c52e5d94dfd73f3f197827fe0d4
c49f81873c78558f3b1ce84ba752bddfbd2c1cf3317e59fbd07e0b78324a7f00
2ce625f7e66f83b56b363cf3d282bd09f65392252f43d7b36be045d053e4711f
5758fc735e8fddc28f80da020fc166734fdabda25a5f973dca1fdf1e6a35055e
d749f0ef8346c7512cd944dc93dad8879d8cc06312428efcd32a6e9068db5a1f
89c02689a06b7581bc442e7f43404660bb5ff21923522573f93bc806e50e3943
30f2f93b46f631010bc4a19cf3ebd3fad336471ed24890e0632b48df26322ff3
9e513bbf6d4ec1ad138612a8917424d947a200de94357bac20d4bc9420118902
78c9b182a0d465109223cc56234d3405700b710c943df4116cf2d2815ded4011
9cd8c2d04405764332b4b19be0974aec8452bb7a18f609d5dc04af3ef6a01335
5a96383cdc05cfbbc0e6292c204823dc09022ccff6562fdde01f8a7b49f8a2d1
04b82f3b1cfcaca1331a35cc4d2429f82416474f3b7ab677b769a6389538c561
410482302a1907d12e3dc1ecc51680839717569a65e6dbc73f013024df13a6ec
5ca1c779135b003637e7d7dcc0a24788c1e3556edcf52f0c2cead6678a1b6016
07f2fc84706b766343198b3afeb5d94d7330521e8d36322b67401bc93b632cbf
743aa91f19abe5ed0fe49d6d4f
HEX
)
    pal_hex=$(echo "$pal_hex" | tr -d ' \n')
    if [ "${#pal_hex}" -ne 1370 ]; then
        printf '  [FAIL] %-40s = %s\n' "palette stream length" "${#pal_hex}"
        FAILED=$((FAILED + 1))
    else
        out9d=$(printf '%s\n' \
                "write 0x20004000 685 0x$pal_hex" \
                'write 0x20004014 4 0x0000ff33' \
                'writel 0x50006004 0x20004000' \
                'writel 0x5000600c 0x00000000' \
                'writel 0x50006014 0x000a0003' \
                'writel 0x50006018 0x000d0003' \
                'writel 0x50006000 0x00000001' \
                'writel 0x500070f8 0x00000000' \
                'writel 0x500070fc 0x20005000' \
                'writel 0x50007100 0x00000000' \
                'writel 0x50007010 0x0003000a' \
                'writel 0x50007014 0x0003000d' \
                'writel 0x50007018 0x00000000' \
                'writel 0x5000701c 0x40000002' \
                'writel 0x50007020 0x0003000a' \
                'writel 0x50007024 0x0003000d' \
                'writel 0x500070d0 0x00000001' \
                'writel 0x50007000 0x00000001' \
                'read 0x20005000 8' \
            | qtest_run "$QTEST_TOOL_TIMEOUT" "sf32lb52x,ezip-tool=$TOOL" \
                  -display none -serial none -accel qtest)
        got=$(echo "$out9d" | grep '^OK 0x' | tail -1 \
              | sed 's/^OK //')
        if [ "$((${got:-0}))" -eq "$((0x00000030ae73ae73))" ]; then
            printf '  [PASS] %-40s = %s\n' "palette alpha and channel order" "$got"
        else
            printf '  [FAIL] %-40s expected 0x00000030ae73ae73, got %s\n' \
                "palette alpha and channel order" "${got:-<none>}"
            FAILED=$((FAILED + 1))
        fi
    fi
fi
echo
echo "[10] LCDC: command path (the controller asks the panel who it is)"
# This sequence copies co5300.c's LCD_ReadID() exactly:
#   LCD_ReadMode(true)        SPI_IF_CONF divider
#   HAL_LCDC_SPI_Sequence(0)  SPI_CS_AUTO_DIS(bit27) falling edge starts a transaction
#   SendSingleCmd(0x03000400, 4)
#                             SPI_IF_CONF.WR_LEN = 3 (addr_len-1),
#                             LCD_WR = command, LCD_SINGLE = WR_TRIG
#   HAL_LCDC_SPI_Sequence(1)  sets bit27 back
#   SPI_IF_CONF <- RD_LEN=2 | SPI_RD_MODE, LCD_SINGLE = RD_TRIG
#   data = LCD_RD             the panel now puts 3 bytes on the bus
# Note 0x03 in the command is not a length: HAL_LCDC_ReadU32Reg is a macro with
# addr_len always 4; bytes to read go in SPI_IF_CONF.RD_LEN, register in (cmd >> 8) & 0xffff.
out=$(run_panel \
    'writel 0x5000809c 0x00000000' \
    'writel 0x5000809c 0x00c00000' \
    'writel 0x50008094 0x03000400' \
    'writel 0x50008090 0x00000002' \
    'writel 0x5000809c 0x09200000' \
    'writel 0x50008090 0x00000005' \
    'readl 0x50008098' \
    'readl 0x50008004' \
    'readl 0x50008090' \
    'writel 0x5000809c 0x00000000' \
    'writel 0x5000809c 0x00c00000' \
    'writel 0x50008094 0x03000a00' \
    'writel 0x50008090 0x00000002' \
    'writel 0x5000809c 0x09200000' \
    'writel 0x50008090 0x00000005' \
    'readl 0x50008098')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x331100 "LCD_RD returns the a128r16's CO5300 panel ID"
check 0x0      "STATUS never busy (WaitBusy cannot time out)"
check 0x0      "LCD_SINGLE never busy (same for WAIT_LCDC_SINGLE_BUSY)"
check 0x0      "reading non-existent panel register 0x0A returns 0"

echo
echo "[11] LCDC: frame path (COMMAND.START produces a frame in place)"
# A 2x1 RGB565 pattern in SRAM, pointed at by LAYER0_SRC. LAYER0_CONFIG.WIDTH is
# the **byte** pitch (LayerUpdate writes layer_1line_total_bytes), not a pixel count.
# The HAL unmasks the EOF interrupt first, then STARTs.
out=$(run_panel \
    'writel 0x20000000 0x001f001f' \
    'writel 0x5000801c 0x10008000' \
    'writel 0x50008020 0x00000000' \
    'writel 0x50008024 0x00000001' \
    'writel 0x5000802c 0x20000000' \
    'writel 0x50008080 0x00000400' \
    'writel 0x5000800c 0x00000001' \
    'writel 0x50008000 0x00000001' \
    'readl 0x50008008' \
    'writel 0x50008008 0x00010001' \
    'readl 0x50008008')
vals=$(echo "$out" | grep '^OK 0x')
i=0
# EOF is unmasked in SETTING, so STAT(bit0) and RAW(bit16) set together.
check 0x10001 "START sets IRQ EOF_STAT|EOF_RAW"
check 0x0     "write-1 clear leaves IRQ 0"

echo
echo "[12] LCDC: without -device sifli-lcd-panel it does not crash, just reads 0"
out=$(run \
    'writel 0x5000809c 0x00000000' \
    'writel 0x5000809c 0x00c00000' \
    'writel 0x50008094 0x03000400' \
    'writel 0x50008090 0x00000002' \
    'writel 0x5000809c 0x09200000' \
    'writel 0x50008090 0x00000005' \
    'readl 0x50008098')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x0 "read path returns 0 with no panel"

echo
echo "[13] SysTick: tick clock (refclk) rate"
# This pins the **one in systick_cpuclk_update()** in hw/timer/armv7m_systick.c --
# the only upstream QEMU file changed in this tree. With SYST_CSR.CLKSOURCE=0,
# SysTick counts refclk, so changing the CPU clock **must not** change its period;
# without that return, switching HCLK to 240 MHz at the end would change the period,
# reading 7222784 ticks per 100 ms instead of 80000, and check_near would FAIL.
#
# The other return (in systick_refclk_update()) is not covered here: CLKSOURCE stays
# 0 throughout and it does not short-circuit on refclk changes either way. The two
# guards are complementary (one `if (!(csr & CLKSOURCE))`, one `if (csr & ...)`), so
# each needs pinning under its own CLKSOURCE; [14]'s second part handles the other.
#
# Method: fill RVR (24-bit, no wrap in a 100 ms window), read CVR as the start,
# clock_step, read CVR as the end; the difference is the ticks elapsed.
#   - **do not use "write CVR to zero" as the baseline**: systick_write() case 0x8 does
#     clear the count, but the ptimer has NO_IMMEDIATE_RELOAD, so reload waits for the
#     next tick and the immediate read gives ~0, not RVR; a window across that reload
#     is wrong. Instead "prime a step": the first read after ENABLE is before reload
#     (reads 0), so advance 10 ms before each window to let it settle.
#   - reads are not aligned to tick boundaries, so assertions allow a few ticks (check_near).
#
# At reset the machine wires a source to refclk (systickclk), so QEMU's "no refclk
# forces CLKSOURCE=1" branch does not apply and CSR reads 0 -- the counter is
# stopped and ENABLE must be written. refclk is the reset-selected LXT 32768 Hz.
#
# Then program it to 800 kHz as firmware does (HRC48 / TICKDIV=60, see §3.2) and
# measure; switch HCLK to 240 MHz (DLL1CR EN + STG=9) and measure again -- both must
# stay 800 kHz, which that return in systick_cpuclk_update() ensures (refclk: [14]).
out=$(run_clock \
    'readl 0xe000e010' \
    'writel 0xe000e014 0x00ffffff' \
    'writel 0xe000e010 0x1' \
    'clock_step 10000000' \
    'readl 0xe000e018' \
    'clock_step 100000000' \
    'readl 0xe000e018' \
    'writel 0x50000024 0x003c0000' \
    'writel 0x50000020 0x00004001' \
    'clock_step 10000000' \
    'readl 0xe000e018' \
    'clock_step 100000000' \
    'readl 0xe000e018' \
    'writel 0x5000002c 0x00000025' \
    'writel 0x50000020 0x00004003' \
    'clock_step 10000000' \
    'readl 0xe000e018' \
    'clock_step 100000000' \
    'readl 0xe000e018')
vals=$(echo "$out" | grep '^OK 0x')
# CVR counts down, so the window is previous read minus later read.
csr=$(( $(rd 1) ))
lxt=$(( $(rd 2) - $(rd 3) ))
hrc=$(( $(rd 4) - $(rd 5) ))
dll=$(( $(rd 6) - $(rd 7) ))
vals=$(printf 'OK 0x%x\nOK 0x%x\nOK 0x%x\nOK 0x%x\n' "$csr" "$lxt" "$hrc" "$dll")
i=0
check 0x0 "reset CSR: refclk sourced, counter stopped by default"
check_near 3276 4 "reset tick (LXT 32768 Hz): 3276 ticks per 100 ms"
check_near 80000 5 "after programming HRC48/60: 80000 ticks per 100 ms"
check_near 80000 5 "HCLK at 240 MHz leaves refclk alone: still 80000"

echo
echo "[14] RCC -> SysTick: CLKSOURCE gating"
# [13] covers only the return in systick_cpuclk_update() (active with CLKSOURCE=0).
# This item covers the other with CLKSOURCE=1 and also pins the RCC -> sysclk
# coupling, not merely "CLKSOURCE selects the clock":
#   - set CSR to 0x5 (ENABLE | CLKSOURCE) -- it follows HCLK immediately; reset
#     sysclk is 48 MHz (HXT48, CSR measured in [2]), so 1 ms is 48000 ticks.
#   - **change the tick clock while CLKSOURCE=1** (TICKDIV 60->30, 800 kHz->1.6 MHz).
#     That takes only the refclk callback, which must short-circuit because
#     CLKSOURCE=1; without the return in systick_refclk_update() the period becomes
#     1.6 MHz and this reads 1600 ticks instead of 48000, FAILing.
#   - **switch HCLK to 240 MHz while CLKSOURCE=1** (DLL1CR EN + STG=9, as in [13]).
#     This must read 240000 ticks/ms, not the 48000 at reset -- it verifies the
#     DESIGN.md §3.1 coupling: "the sysclk RCC computes really reaches
#     SysTick". If clock_update_hz(s->clk, ...) at the end of the RCC hook is lost
#     and sysclk stays 48 MHz, [13] and the first two parts here stay green (they
#     use CLKSOURCE=0 or move only tick); only this part reads 48000 and FAILs.
#   - finally set CSR back to 0x1 and return to 800 kHz immediately.
out=$(run_clock \
    'writel 0x50000024 0x003c0000' \
    'writel 0x50000020 0x00004001' \
    'writel 0xe000e014 0x00ffffff' \
    'writel 0xe000e010 0x5' \
    'clock_step 1000000' \
    'readl 0xe000e018' \
    'clock_step 1000000' \
    'readl 0xe000e018' \
    'writel 0x50000024 0x001e0000' \
    'clock_step 1000000' \
    'readl 0xe000e018' \
    'writel 0x50000024 0x003c0000' \
    'writel 0x5000002c 0x00000025' \
    'writel 0x50000020 0x00004003' \
    'clock_step 1000000' \
    'readl 0xe000e018' \
    'clock_step 1000000' \
    'readl 0xe000e018' \
    'writel 0xe000e010 0x1' \
    'clock_step 1000000' \
    'readl 0xe000e018' \
    'clock_step 1000000' \
    'readl 0xe000e018')
vals=$(echo "$out" | grep '^OK 0x')
cpu=$(( $(rd 1) - $(rd 2) ))
gated=$(( $(rd 2) - $(rd 3) ))
hclk=$(( $(rd 4) - $(rd 5) ))
tick=$(( $(rd 6) - $(rd 7) ))
vals=$(printf 'OK 0x%x\nOK 0x%x\nOK 0x%x\nOK 0x%x\n' \
       "$cpu" "$gated" "$hclk" "$tick")
i=0
check_near 48000 8    "CLKSOURCE=1: HCLK 48 MHz, 48000 ticks per ms"
check_near 48000 8    "tick at 1.6 MHz with CLKSOURCE=1: the cpuclk path is untouched"
check_near 240000 12  "HCLK at 240 MHz with CLKSOURCE=1: 240000 ticks per ms"
check_near 800 4      "back to CLKSOURCE=0: immediately 800 kHz"

echo
echo "[15] GTIMR: free-running counter, rate follows RTC_CR.LPCKSEL"
# This was item 6 in verify-sifli.sh; moving it to qtest gets it into CI (item 7
# runs this script, so coverage in verify is not lost).
#
# GTIMR is free-running and cannot be checked against a fixed value, only that it
# moves. HAL_GetTick() folds it to milliseconds, dividing by 32768 or 10 depending
# on RTC_CR.LPCKSEL (crystal or RC; drv_common.c:342, :360). Frozen, every HAL wait
# loop in the SDK never times out, and an unmodelled peripheral hangs instead of
# returning HAL_TIMEOUT. rt_driver's touch init hit this (§3.3).
#
# The rate is not constant: RTC_CR.LPCKSEL set selects the 32 kHz crystal, clear
# selects the ~10 kHz RC (reset default). HAL_GetTick() uses the same bit to choose
# /32768 or /10 (drv_common.c:342, :360), so both must agree. The two reads and
# the re-rate reads share one qtest session; another would pay startup and teardown again.
out=$(run_clock \
    'readl 0x500c0034' \
    'clock_step 1000000' 'readl 0x500c0034' \
    'writel 0x500cb008 0x1' \
    'clock_step 1000000000' 'readl 0x500c0034' \
    'clock_step 1000000000' 'readl 0x500c0034' \
    'writel 0x500cb008 0x0' \
    'clock_step 1000000000' 'readl 0x500c0034' \
    'clock_step 1000000000' 'readl 0x500c0034')
vals=$(echo "$out" | grep '^OK 0x')
# Each setting runs one second; count how much it rises. Register readback like [6] does not need it.
rc=$(( $(rd 2) - $(rd 1) ))
xt=$(( $(rd 4) - $(rd 3) ))
rc2=$(( $(rd 6) - $(rd 5) ))
vals=$(printf 'OK 0x%x\nOK 0x%x\nOK 0x%x\n' "$rc" "$xt" "$rc2")
i=0
check 10    "under RC, 10 ticks per ms (the counter is alive)"
check 32768 "LPCKSEL=1: 32768 ticks per second (crystal)"
check 10000 "LPCKSEL=0: 10000 ticks per second (RC)"

echo
echo "[16] DWT: the cycle counter runs"
# A new device in this tree (hw/misc/armv7m_dwt.c, at 0xe0001000). Firmware's
# HAL_Delay_us_ spins on DWT_CYCCNT, so frozen means a hang -- and HAL_PreInit
# calls it before anything can print (§11.1). Weak check: CTRL is readable and
# writable (proving the page is ours, not swallowed by armv7m's nvic-default);
# after clearing CYCCNT and stepping the clock, the counter must advance.
#
# CYCCNT is computed from the **host** wall clock (the device header explains why
# not the virtual clock), so this step mostly lets real time pass; clock_step does not move it.
out=$(run_clock \
    'readl 0xe0001000' \
    'writel 0xe0001000 0x1' \
    'readl 0xe0001000' \
    'writel 0xe0001004 0x0' \
    'readl 0xe0001004' \
    'clock_step 1000000000' \
    'readl 0xe0001004')
vals=$(echo "$out" | grep '^OK 0x')
ctrl0=$(( $(rd 1) ))
ctrl1=$(( $(rd 2) ))
base=$(( $(rd 3) ))
now=$(( $(rd 4) ))
vals=$(printf 'OK 0x%x\nOK 0x%x\nOK 0x%x\n' \
       "$ctrl0" "$ctrl1" "$(( now > base ? 1 : 0 ))")
i=0
check 0x0 "DWT_CTRL resets to 0"
check 0x1 "DWT_CTRL readable/writable (the 0xe0001000 page is ours)"
check 0x1 "after clearing CYCCNT and one clock step, the counter advances"

echo
echo "[17] touch chain: I2C controller -> FT6146 -> GPIO1 -> NVIC"
# This needs two protocols: registers via qtest, the finger only via QMP qom-set
# (qtest has no qom command), interleaved. Not expressible in bash; lives in qtest-touch.py.
TOUCH_PY=$(dirname "$0")/qtest-touch.py
if ! command -v python3 >/dev/null 2>&1; then
    echo "  [SKIP] no python3"
elif [ ! -r "$TOUCH_PY" ]; then
    echo "  [SKIP] cannot find $TOUCH_PY"
else
    out17=$(python3 -I "$TOUCH_PY" "$BUILD" 2>&1)
    if [ $? -eq 0 ]; then
        echo "$out17" | grep -E '\[PASS\]|\[17'
    else
        echo "$out17"
        FAILED=$((FAILED + 1))
    fi
fi

}

qtest_cross() {
echo
echo "[18] EPIC: decode and layer set across the two variants"
# The same CFG must decode differently on the two generations -- the only way to pin
# "the two decoders are not swapped". 56x has no A2 format (EPIC_SUPPORT_A2 does not
# exist there), so CFG.FORMAT is 3 bits not 4 and fields shift down one: ACTIVE
# is bit29 on 56x and bit30 on 52x. So 0x20020000 means "ACTIVE | source pitch 4"
# on 56x, while on 52x ACTIVE is not set and the layer must be skipped.
#
# Also pins the layer set: 56x has L1 and L2, 52x does not. Both write the same
# registers; 56x output is overwritten by L1/L2, 52x does not move.
#
# The EPIC base differs (52x 0x50007000, 56x 0x40007000), so this starts its own
# machine instead of the sf32lb52x run() above.
#
# Two source cells: two red 0xF800 at 0x20002000, two green 0x07E0 at 0x20002004.
# The canvas is cleared blue (CANVAS_BG B channel = 0xff, 0x001F in RGB565), so
# "not drawn" (0x1f001f00) and "drawn wrong" are distinguishable.
epic_variant() {
    _m=$1; _base=$2; _extra=$3
    _r() { printf '0x%08x' $(( _base + $1 )); }
    _cfg=0x20020000
    {
        echo 'write 0x20002000 0x4 0x00f800f8'
        echo 'write 0x20002004 0x4 0xe007e007'
        case $_extra in
        key52)
            echo 'write 0x20002000 0x4 0xf800e007'  # red, green
            echo "writel $(_r 0x05c) 0x0000ff00"    # L0_FILTER green
            _cfg=0x40028000                         # ACTIVE|pitch4|FILTER_EN(bit15)
            ;;
        key56)
            echo 'write 0x20002000 0x4 0xf800e007'
            echo "writel $(_r 0x05c) 0x0000ff00"
            _cfg=0x20024000                         # ACTIVE|pitch4|FILTER_EN(bit14)
            ;;
        esac
        echo "writel $(_r 0x018) 0x000000ff"      # CANVAS_BG  blue
        echo "writel $(_r 0x010) 0x00000000"      # CANVAS_TL
        echo "writel $(_r 0x014) 0x00000001"      # CANVAS_BR
        echo "writel $(_r 0x0f8) 0x00000000"      # AHB_CTRL   dest=RAM, RGB565
        echo "writel $(_r 0x0fc) 0x20001000"      # AHB_MEM
        echo "writel $(_r 0x100) 0x00000000"      # AHB_STRIDE
        if [ "$_extra" = l1 ]; then
            echo "writel $(_r 0x070) 0x20020000"
            echo "writel $(_r 0x074) 0x00000000"
            echo "writel $(_r 0x078) 0x00000001"
            echo "writel $(_r 0x080) 0x20002004"
        fi
        if [ "$_extra" = l2 ]; then
            echo "writel $(_r 0x090) 0x20020000"
            echo "writel $(_r 0x094) 0x00000000"
            echo "writel $(_r 0x098) 0x00000001"
            echo "writel $(_r 0x0a4) 0x20002004"
        fi
        echo "writel $(_r 0x050) $_cfg"           # L0  ACTIVE|pitch 4
        echo "writel $(_r 0x054) 0x00000000"
        echo "writel $(_r 0x058) 0x00000001"
        echo "writel $(_r 0x060) 0x20002000"
        echo "writel $(_r 0x000) 0x00000001"      # COMMAND.START
        echo 'read 0x20001000 0x4'
    } | qtest_run "$QTEST_TIMEOUT" "$_m" -display none -accel qtest \
          -serial none \
      | grep -E '^OK' | tail -1
}
vals=$(printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' \
    "$(epic_variant sf32lb56x 0x40007000 none)" \
    "$(epic_variant sf32lb52x 0x50007000 none)" \
    "$(epic_variant sf32lb56x 0x40007000 l1)" \
    "$(epic_variant sf32lb52x 0x50007000 l1)" \
    "$(epic_variant sf32lb56x 0x40007000 l2)" \
    "$(epic_variant sf32lb52x 0x50007000 l2)" \
    "$(epic_variant sf32lb56x 0x40007000 key56)" \
    "$(epic_variant sf32lb52x 0x50007000 key52)")
i=0
check 0x00f800f8 "56x: L0 active (ACTIVE at bit29)"
check 0x1f001f00 "52x: same CFG, layer not active"
check 0xe007e007 "56x: L1 participates"
check 0x1f001f00 "52x: no L1 layer"
check 0xe007e007 "56x: L2 participates"
check 0x1f001f00 "52x: no L2 layer"
check 0xf8001f00 "56x: FILTER_EN at bit14, green pixels keyed out"
check 0xf8001f00 "52x: FILTER_EN at bit15, green pixels keyed out"

}

qtest_56x() {
echo
echo "[7e-56x] SBUS aliases: 56x flash and PSRAM"
# 56x: a 14-byte raw deflate stream in flash (-kernel at 0x14000000); the CPU reads
# at both CBUS and SBUS addresses and EZIP decodes from SBUS.
f=$(mktemp)
printf '\x13\x54\x32\x76\x09\x4d\x2b\xef\x98\xb9\x6a\xf7\x19\x00' > "$f"
out7e=$(printf '%s\n' \
    'readl 0x14000000' \
    'readl 0x64000000' \
    'writel 0x40006018 0x00030000' \
    'writel 0x40006008 0x20002000' \
    'writel 0x40006004 0x64000000' \
    'writel 0x4000600c 0x00000003' \
    'writel 0x40006000 0x00000001' \
    'readl 0x20002000' \
    'readl 0x20002004' \
    'readl 0x20002008' \
    | qtest_run "$QTEST_TIMEOUT" sf32lb56x -display none -serial none \
          -accel qtest -kernel "$f")
rm -f "$f"
vals=$(echo "$out7e" | grep '^OK 0x')
i=0
check 0x76325413 "56x CPU reads flash CBUS 0x14000000"
check 0x76325413 "56x CPU reads flash SBUS 0x64000000"
check 0x44332211 "56x EZIP decodes flash via SBUS: first 4 bytes"
check 0x88776655 "56x EZIP decodes flash via SBUS: next 4 bytes"
check 0xccbbaa99 "56x EZIP decodes flash via SBUS: last 4 bytes"

# 56x PSRAM: write SBUS 0x60000000; the CPU at CBUS 0x10000000 must see the same;
# CBUS writes must be visible via SBUS. EZIP decodes the stream in PSRAM via SBUS.
out7e=$(printf '%s\n' \
    'write 0x60000000 0x10 0x13543276094d2bef98b96af719000000' \
    'readl 0x60000000' \
    'readl 0x10000000' \
    'writel 0x603ffffc 0xcafebabe' \
    'readl 0x103ffffc' \
    'writel 0x60400000 0x5a5a5a5a' \
    'readl 0x10400000' \
    'writel 0x40006018 0x00030000' \
    'writel 0x40006008 0x20002000' \
    'writel 0x40006004 0x60000000' \
    'writel 0x4000600c 0x00000003' \
    'writel 0x40006000 0x00000001' \
    'readl 0x20002000' \
    'readl 0x20002004' \
    'readl 0x20002008' \
    'writel 0x60000000 0xdeadbeef' \
    'readl 0x10000000' \
    | qtest_run "$QTEST_TIMEOUT" sf32lb56x -display none -serial none \
          -accel qtest)
vals=$(echo "$out7e" | grep '^OK 0x')
i=0
check 0x76325413 "56x CPU reads PSRAM SBUS 0x60000000"
check 0x76325413 "56x CPU reads the same via CBUS 0x10000000"
check 0xcafebabe "56x PSRAM CBUS view reaches 4 MB (0x103ffffc)"
check 0 "56x PSRAM CBUS view does not pass 4 MB (0x10400000)"
check 0x44332211 "56x EZIP decodes PSRAM source: first 4 bytes"
check 0x88776655 "56x EZIP decodes PSRAM source: next 4 bytes"
check 0xccbbaa99 "56x EZIP decodes PSRAM source: last 4 bytes"
check 0xdeadbeef "56x write SBUS, immediately visible at CBUS"

echo
echo "[19] 56x ramless: PTC1 frame-complete interrupt and EXTDMA layer pointer"
# The 56x RGB panel has no GRAM; a draw completes on PTC1.ISR.TCIF4, not LCDC
# EOF (DESIGN.md §9.6). The model does not decode the PTC program; it reads
# two HAL-patched words in the table at the PTC load channel's CM0AR: phase 7 ch3
# (layer pointer, word offset 234) and phase 8 ch7 (interrupt enable, word offset
# 282). The channel is dynamic, so the model identifies it by enabled + CPAR = PTC1.TCR1.
#
# The loader here is on **channel 2** (not 5), plus a decoy channel 1 with CPAR
# pointing at USART1.RDR (a lower number) whose table has enable=1 and a layer
# pointer into another buffer. Hard-coding CM0AR5 or "any enabled channel" fails.
#   0x20010000 + 234*4 = 0x200103a8  layer pointer
#   0x20010000 + 282*4 = 0x20010468  interrupt enable
# With enable=0 a frame must not raise; after writing 1 it must set ISR/IER bit3,
# move the table pointer into EXTDMA.SRCAR and clear the enable word (one frame only).
out=$(run_clock_56x \
    'readl 0x40020000' \
    'writel 0x200103a8 0x60000000' \
    'writel 0x20010468 0x00000000' \
    'writel 0x200123a8 0x60002000' \
    'writel 0x20012468 0x00000001' \
    'writel 0x40001010 0x40004024' \
    'writel 0x40001014 0x20012000' \
    'writel 0x4000100c 0x00000000' \
    'writel 0x40001008 0x000040c1' \
    'writel 0x40001024 0x40020010' \
    'writel 0x40001028 0x20010000' \
    'writel 0x40001020 0x00000000' \
    'writel 0x4000101c 0x000040c1' \
    'writel 0x4001700c 0x00000100' \
    'writel 0x40017008 0x00000001' \
    'clock_step 20000000' \
    'readl 0x40020000' \
    'readl 0x40017010' \
    'writel 0x20010468 0x00000001' \
    'clock_step 20000000' \
    'readl 0x40020000' \
    'readl 0x40020008' \
    'readl 0x40017010' \
    'readl 0x4001700c' \
    'readl 0x20010468' \
    'writel 0x40020004 0x00000008' \
    'readl 0x40020000' \
    'clock_step 20000000' \
    'readl 0x40020000' \
    \
    'writel 0x200113a8 0x60001000' \
    'writel 0x20011468 0x00000001' \
    'writel 0x40001024 0x40020010' \
    'writel 0x40001028 0x20011000' \
    'writel 0x40001020 0x00000000' \
    'writel 0x4000101c 0x000040c1' \
    'writel 0x40017008 0x00000001' \
    'clock_step 20000000' \
    'readl 0x40020000' \
    'readl 0x40017010' \
    'readl 0x20011468' \
    \
    'writel 0x40020004 0x00000008' \
    'writel 0x400200d8 0xaabb0000' \
    'readl 0x400200d8' \
    'clock_step 20000000' \
    'readl 0x40017008' \
    'writel 0x20011468 0x00000001' \
    'clock_step 20000000' \
    'readl 0x40020000' \
    \
    'writel 0x40017008 0x00000001' \
    'readl 0x40020000' \
    'clock_step 20000000' \
    'readl 0x40020000' \
    'readl 0x40017010')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x0        "ISR empty after reset"
check 0x0        "enable=0: one frame passes, no interrupt"
check 0x0        "enable=0: EXTDMA.SRCAR not written"
check 0x8        "enable=1: ISR sets TCIF4"
check 0x8        "IER sets TCIE4 (how the HAL enters the ISR)"
check 0x60000000 "EXTDMA.SRCAR = the table's layer pointer"
check 0x0        "EXTDMA.CNDTR falls 0x100 -> 0 (DPI_HW_FSM_START waits on it)"
check 0x0        "model writes enable back to 0 (one report per frame)"
check 0x0        "ICR write 1 clears ISR"
check 0x0        "another frame after clearing does not set ISR"
# Each frame start writes the table address into the load channel's CM0AR, and the
# old table may be freed on screen off/on. The model re-samples CM0AR when EXTDMA
# is enabled; later frames would use the old address. Two tables run the same sequence.
check 0x8        "with a new table (new CM0AR), ISR still sets TCIF4"
check 0x60001000 "the new table's layer pointer moves into EXTDMA.SRCAR"
check 0x0        "the new table's enable word is also cleared"
# DPI_HW_FSM_STOP() writes 0xaabb0000 to MEM3; the PTC stop program ORs in 0xdead,
# and WAIT_EXECUTE_CODE_DONE() waits for those low 16 bits; without this, the
# screen-off path (rt_device_close / POWEROFF -> HAL_LCDC_DeInit) waits forever.
check 0xaabbdead "screen-off magic in MEM3: model adds the PTC stop program's 0xdead"
check 0x0        "EXTDMA EN cleared after stop"
# The enable word was already cleared at the frame boundary, so "one more frame"
# cannot fail. Set it back to 1: a live timer would re-sample CM0AR and raise TCIF4.
check 0x0        "after stop the frame timer is gone: enable=1 raises nothing"
check 0x0        "re-enable EXTDMA: no interrupt before clock stepping"
check 0x8        "stop then restart: timer re-arms and the next frame raises TCIF4"
check 0x60001000 "after restart the layer pointer still comes from the load channel's table"

echo
echo "[20] LCDC: DPI_CTRL frame trigger and the DPIL interrupt"
# A plain DPI panel takes no COMMAND.START: writing DPI_CTRL.DPI_EN sends a frame
# (bf0_hal_lcdc.c:1936/1940). With the DPIL mask in SETTING enabled, the synchronous
# wait looks at IRQ bit2/bit18. The positive case pins three things: the frame path
# really ran (EOF also sets), DPIL STAT/RAW set, and the line drops on write-1.
# Then mask DPIL and resend: RAW still reflects it, STAT must not; only positives let a mask-ignoring impl pass.
out=$(run_clock_56x \
    'writel 0x20000000 0x001f001f' \
    'writel 0x4000801c 0x10008000' \
    'writel 0x40008020 0x00000000' \
    'writel 0x40008024 0x00000001' \
    'writel 0x4000802c 0x20000000' \
    'writel 0x40008080 0x00000400' \
    'writel 0x4000800c 0x00000005' \
    'readl 0x40008008' \
    'writel 0x400080bc 0x00000001' \
    'readl 0x40008008' \
    'writel 0x40008008 0x00050005' \
    'readl 0x40008008' \
    'writel 0x4000800c 0x00000001' \
    'writel 0x400080bc 0x00000001' \
    'readl 0x40008008' \
    'readl 0x400080bc')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x0     "IRQ empty before DPI_EN"
check 0x50005 "DPI_EN sets EOF and DPIL STAT/RAW together"
check 0x0     "write-1 clear leaves IRQ 0"
check 0x50001 "DPIL masked: RAW still sets, STAT does not"
check 0x1     "DPI_CTRL reads back DPI_EN"

echo
echo "[19b] 56x EXTDMA: compressed copy, plain copy and interrupts"
# Two rows of 8 pixels (2 groups, 12 bytes). CMPRNDTR counts compressed 32-bit
# words: 24 bytes = 6 words. Too many rows would hit the sentinel 24 bytes after
# the destination, so it must survive. Pixels are RGB444-exact values
# (F800/07E0/001F/FFFF and so on), so expected words do not depend on quantisation error.
#
# Row 1: F800/07E0/001F/FFFF,0000/1234/5678/9ABC
# Row 2: FFE0/F81F/07FF/0000,FFFF/0000/0000/0000
out=$(printf '%s\n' \
    'readl 0xE000ED04' \
    'writel 0x20000000 0x07e0f800' \
    'writel 0x20000004 0xffff001f' \
    'writel 0x20000008 0x12340000' \
    'writel 0x2000000c 0x9abc5678' \
    'writel 0x20000010 0xf81fffe0' \
    'writel 0x20000014 0x000007ff' \
    'writel 0x20000018 0x0000ffff' \
    'writel 0x2000001c 0x00000000' \
    'writel 0x20001018 0xdeadbeef' \
    'writel 0x40017010 0x20000000' \
    'writel 0x40017014 0x20001000' \
    'writel 0x40017020 0x00000001' \
    'writel 0x40017024 0x00020008' \
    'writel 0x40017028 0x00000006' \
    'writel 0x40017008 0x00000003' \
    'readl 0x20001000' \
    'readl 0x20001004' \
    'readl 0x20001008' \
    'readl 0x2000100c' \
    'readl 0x20001010' \
    'readl 0x20001014' \
    'readl 0x20001018' \
    'readl 0x40017000' \
    'readl 0x4001700c' \
    'readl 0xE000ED04' \
    'writel 0x40017004 0x00000003' \
    'readl 0x40017000' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb56x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check_mask 0x400000 0x0 "no pending NVIC interrupt before the copy"
check 0x0f0f0f00 "compressed copy: row 1 group 1 RGB444"
check 0xa000fff0 "compressed copy: row 1 group 2 RGB444"
check 0x95e5cc14 "compressed copy: row 1 group 3 RGB444"
check 0x0fff0fff0 "compressed copy: row 2 group 1 RGB444"
check 0x0fff0000 "compressed copy: row 2 group 2 RGB444"
check 0x0 "compressed copy: row 2 group 3 RGB444"
check 0xdeadbeef "writes only two rows for CMPRNDTR's 6 words, no overrun"
check 0x3 "ISR sets GIF|TCIF"
check 0x0 "CNDTR falls to 0"
check_mask 0x400000 0x400000 "EXTDMA interrupt line reaches NVIC"
check 0x0 "IFCR clears TCIF"

# Plain memcpy path: CMPREN=0, HAL's 32-bit item width is SRCSIZE/DSTSIZE=2, so
# CNDTR counts 8 items -> 32 bytes. This is the DPI line-buffer fill path; data must move.
out=$(printf '%s\n' \
    'writel 0x20002000 0x11223344' \
    'writel 0x20002004 0x55667788' \
    'writel 0x20002008 0x99aabbcc' \
    'writel 0x2000200c 0xddeeff00' \
    'writel 0x20002010 0x0a0b0c0d' \
    'writel 0x20002014 0x01020304' \
    'writel 0x20002018 0xdeadc0de' \
    'writel 0x2000201c 0xcafebabe' \
    'writel 0x20003000 0x00000000' \
    'writel 0x40017010 0x20002000' \
    'writel 0x40017014 0x20003000' \
    'writel 0x40017020 0x00000000' \
    'writel 0x4001700c 0x00000008' \
    'writel 0x40017008 0x00000a03' \
    'readl 0x20003000' \
    'readl 0x20003004' \
    'readl 0x20003008' \
    'readl 0x2000300c' \
    'readl 0x20003010' \
    'readl 0x20003014' \
    'readl 0x20003018' \
    'readl 0x2000301c' \
    'readl 0x40017000' \
    'readl 0x4001700c' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb56x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x11223344 "plain copy: word 1"
check 0x55667788 "plain copy: word 2"
check 0x99aabbcc "plain copy: word 3"
check 0xddeeff00 "plain copy: word 4"
check 0x0a0b0c0d "plain copy: word 5"
check 0x01020304 "plain copy: word 6"
check 0xdeadc0de "plain copy: word 7"
check 0xcafebabe "plain copy: word 8"
check 0x3 "plain-copy ISR sets GIF|TCIF"
check 0x0 "plain-copy CNDTR falls to 0"

# RGB888 source is not modelled: reject it (TEIF), never draw bytes as RGB565.
out=$(printf '%s\n' \
    'writel 0x20000000 0x07e0f800' \
    'writel 0x20000004 0xffff001f' \
    'writel 0x20001000 0xdeadbeef' \
    'writel 0x40017010 0x20000000' \
    'writel 0x40017014 0x20001000' \
    'writel 0x40017020 0x00000011' \
    'writel 0x40017024 0x00020008' \
    'writel 0x40017028 0x00000003' \
    'writel 0x40017008 0x00000003' \
    'readl 0x20001000' \
    'readl 0x40017000' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb56x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0xdeadbeef "unimplemented compressed source leaves the destination untouched"
check 0x9 "unimplemented compressed source reports GIF|TEIF"

echo
echo "[19c] 56x AES: bypass memcpy, DONE interrupt and mask"
# DMA_DATA is the number of 16-byte blocks; COMMAND.START copies synchronously and
# sets DONE. SETTING defaults to 0, so the first copy only sets status, no line;
# after the DONE mask the same status raises the line. Finally writing 0x2 touches
# the unset BUS_ERR: W1C clears nothing, while a whole-word-clear impl loses DONE.
out=$(printf '%s\n' \
    'readl 0xE000ED04' \
    'writel 0x20000000 0x11223344' \
    'writel 0x20000004 0x55667788' \
    'writel 0x20000008 0x99aabbcc' \
    'writel 0x2000000c 0xddeeff00' \
    'writel 0x20001000 0xdeadbeef' \
    'writel 0x4000d014 0x20000000' \
    'writel 0x4000d018 0x20001000' \
    'writel 0x4000d01c 0x00000001' \
    'writel 0x4000d000 0x00000001' \
    'readl 0x20001000' \
    'readl 0x20001004' \
    'readl 0x20001008' \
    'readl 0x2000100c' \
    'readl 0x4000d008' \
    'readl 0x4000d004' \
    'readl 0xE000ED04' \
    'writel 0x4000d00c 0x00000001' \
    'readl 0xE000ED04' \
    'writel 0x4000d008 0x00000002' \
    'readl 0x4000d008' \
    'writel 0x4000d008 0x00010001' \
    'readl 0x4000d008' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb56x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check_mask 0x400000 0x0 "no pending NVIC interrupt before AES"
check 0x11223344 "AES bypass copy word 1"
check 0x55667788 "AES bypass copy word 2"
check 0x99aabbcc "AES bypass copy word 3"
check 0xddeeff00 "AES bypass copy word 4"
check 0x10001    "IRQ sets DONE_STAT|DONE_RAW_STAT"
check 0x0        "STATUS.BUSY always 0"
check_mask 0x400000 0x0 "SETTING mask 0 raises no interrupt"
check_mask 0x400000 0x400000 "DONE mask in SETTING raises the line to NVIC"
check 0x10001    "writing unset BUS_ERR does not clear DONE (W1C)"
check 0x0        "writing IRQ back clears STAT and RAW"

echo
echo "[19d] 56x HPSYS_CFG.IDR: SID and REVID"
# The SDK's prebuilt libTiny_font_gcc.a reads IDR's SID in FT_Init_FreeType and
# returns -1 unless it is SiFli (0xc2), leaving the watch on a fontless main menu.
# REVID must also be a value __HAL_SYSCFG_CHECK_REVID() accepts, 0x07.
out=$(printf '%s\n' \
    'readl 0x4000b004' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb56x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0xc2000707 "56x IDR = SID 0xc2 | REVID A4"

}

qtest_52x_ext() {
echo
echo "[21] 52x EXTDMA: uncompressed copy"
# One register set, no channels: writing CCR.EN completes the copy in that write.
# CCR = EN(1) | TCIE(2) | DSTINC(0x40) | SRCINC(0x80) | DSTSIZE 2<<8 |
# SRCSIZE 2<<10 = 0xac3. 32-bit items increment; after the copy EN self-clears and ISR sets GIF|TCIF|HTIF.
# Compression enable (CMPRCR.CMPREN) does not guess a format: it sets TEIF and leaves CNDTR.
out=$(run \
    'writel 0x20004000 0x11223344' \
    'writel 0x20004004 0x55667788' \
    'writel 0x50001010 0x20004000' \
    'writel 0x50001014 0x20008000' \
    'writel 0x5000100c 0x00000002' \
    'readl 0x50001000' \
    'writel 0x50001008 0x00000ac3' \
    'readl 0x20008000' \
    'readl 0x20008004' \
    'readl 0x50001000' \
    'readl 0x5000100c' \
    'readl 0x50001008' \
    'writel 0x50001004 0x00000002' \
    'readl 0x50001000' \
    'writel 0x50001004 0x00000004' \
    'readl 0x50001000' \
    'writel 0x50001004 0x00000001' \
    'readl 0x50001000' \
    'writel 0x50001020 0x00000001' \
    'writel 0x5000100c 0x00000002' \
    'writel 0x50001008 0x00000ac3' \
    'readl 0x50001000' \
    'readl 0x5000100c' \
    'writel 0x50001008 0x80000000' \
    'readl 0x50001008')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x0        "ISR empty before enable"
check 0x11223344 "first item moved to destination"
check 0x55667788 "second item moved to destination"
check 0x7        "ISR = GIF|TCIF|HTIF"
check 0x0        "CNDTR falls to 0"
check 0xac2      "EN self-clears, other bits preserved"
check 0x5        "clearing TCIF leaves GIF|HTIF"
check 0x1        "clearing HTIF leaves GIF"
check 0x0        "CGIF clears everything"
check 0x9        "compression enabled: TEIF|GIF, no transfer"
check 0x2        "compression enabled: CNDTR unchanged"
check 0x0        "CCR.RESET clears all registers"

echo
echo "[22] EPIC: ARGB8565 and A8/A4/A2 sources"
# Each draw first rewrites the target white; CANVAS_BG's ALL_BLENDING_BYPASS (bit25)
# keeps it. L0 has two pixels, output RGB565. A8/A4/A2 colour comes from L0_FILL, coverage from the source.
out=$(run \
    'writel 0x50007010 0' \
    'writel 0x50007014 1' \
    'writel 0x50007018 0x02000000' \
    'writel 0x500070f8 0' \
    'writel 0x500070fc 0x20008000' \
    'writel 0x50007100 0' \
    'writel 0x50007054 0' \
    'writel 0x50007058 1' \
    'write 0x20008000 4 0xffffffff' \
    'write 0x20004000 6 0x00f880e007ff' \
    'writel 0x50007060 0x20004000' \
    'writel 0x50007050 0x40060003' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 4 0xffffffff' \
    'write 0x20004000 2 0x80ff' \
    'writel 0x50007064 0x00ff0000' \
    'writel 0x50007060 0x20004000' \
    'writel 0x50007050 0x40020004' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 4 0xffffffff' \
    'writel 0x50007050 0xc0021004' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 4 0xffffffff' \
    'write 0x20004000 1 0xf8' \
    'writel 0x50007050 0x40010005' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 4 0xffffffff' \
    'write 0x20004000 1 0x0e' \
    'writel 0x50007050 0x40010007' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 8 0xffffffffffffffff' \
    'writel 0x50007014 0x00010001' \
    'writel 0x50007058 0x00010001' \
    'write 0x20004000 4 0xf8ee0fee' \
    'writel 0x50007050 0x40020005' \
    'writel 0x50007000 1' \
    'read 0x20008000 8' \
    'write 0x20008000 4 0xffffffff' \
    'writel 0x50007014 1' \
    'writel 0x50007058 1' \
    'writel 0x50007050 0x40001014' \
    'writel 0x50007000 1' \
    'read 0x20008000 4')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0xeffbe007         "ARGB8565 steps 3 bytes"
check 0xeffb00f8         "A8 coverage + FILL colour"
check 0xf7fdeffb         "A8 coverage times global alpha"
check 0xaefb00f8         "A4 low nibble first"
check 0xaafa00f8         "A2 low bits first"
check 0xaefb00f800f8ffff "A4 rows step by bytes and align"
check 0xeffbeffb         "zero-step MONO: FILL + constant alpha"

echo
echo "[23] EPIC: layer coverage mask"
# On a white canvas, L0 has two red pixels, and MASK_CFG's A8/A4 source clips L0's
# coverage. A8 source 0x00/0xff makes the left pixel fully transparent; A4 reads the
# same byte low-nibble first. OVERWRITE (bit1) replaces the layer alpha with the mask:
# with L0's ALPHA_SEL set and ALPHA=0 only it makes the right pixel red. Later cases
# pin register semantics: enabling only VL's mask, or clearing ACTIVE, must not touch L0;
# the mask rectangle is relative to TL, so TL=(1,0) masks only the right pixel. The
# second-last case gives alpha and mask both 0x80: MULT yields 0x40, OVERWRITE
out=$(run \
    'writel 0x50007010 0' \
    'writel 0x50007014 1' \
    'writel 0x50007018 0x02000000' \
    'writel 0x500070f8 0' \
    'writel 0x500070fc 0x20008000' \
    'writel 0x50007100 0' \
    'writel 0x50007054 0' \
    'writel 0x50007058 1' \
    'write 0x20004000 4 0x00f800f8' \
    'writel 0x50007060 0x20004000' \
    'writel 0x50007050 0x40040000' \
    'write 0x20006000 2 0x00ff' \
    'writel 0x500070cc 0x20006000' \
    'writel 0x500070c8 1' \
    'write 0x20008000 4 0xffffffff' \
    'writel 0x500070c4 0' \
    'writel 0x500070c0 0x10008004' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 4 0xffffffff' \
    'write 0x20006000 1 0xf0' \
    'writel 0x500070c0 0x10004005' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 4 0xffffffff' \
    'writel 0x50007050 0x40040010' \
    'writel 0x500070c0 0x10004007' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 4 0xffffffff' \
    'writel 0x50007050 0x40040000' \
    'writel 0x500070c0 0x10008020' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 4 0xffffffff' \
    'writel 0x500070c0 0x00008004' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 4 0xffffffff' \
    'write 0x20006000 2 0x00ff' \
    'writel 0x500070c4 1' \
    'writel 0x500070c8 1' \
    'writel 0x500070c0 0x10008004' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 4 0xffffffff' \
    'write 0x20006000 2 0x0080' \
    'writel 0x500070c4 0' \
    'writel 0x500070c8 1' \
    'writel 0x50007050 0x40041010' \
    'writel 0x500070c0 0x10008004' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 8 0xffffffffffffffff' \
    'write 0x20004000 8 0x00f800f800f800f8' \
    'write 0x20006000 4 0x000000ff' \
    'writel 0x50007010 0' \
    'writel 0x50007014 0x00010001' \
    'writel 0x50007054 0' \
    'writel 0x50007058 0x00010001' \
    'writel 0x50007050 0x40040000' \
    'writel 0x500070c4 0' \
    'writel 0x500070c8 0x00010001' \
    'writel 0x500070c0 0x10008004' \
    'writel 0x50007000 1' \
    'read 0x20008000 8' \
    'write 0x20008000 4 0xffffffff' \
    'write 0x20004000 4 0x00f800f8' \
    'write 0x20006000 2 0xffff' \
    'writel 0x50007010 0' \
    'writel 0x50007014 1' \
    'writel 0x50007054 0' \
    'writel 0x50007058 1' \
    'writel 0x50007050 0x40040000' \
    'writel 0x500070c4 0' \
    'writel 0x500070c8 0' \
    'writel 0x500070c0 0x10008004' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
    'write 0x20008000 4 0xffffffff' \
    'write 0x20006000 1 0xff' \
    'write 0x20005fff 1 0xff' \
    'writel 0x50007010 0' \
    'writel 0x50007014 0x00010000' \
    'writel 0x50007054 0' \
    'writel 0x50007058 0x00010000' \
    'writel 0x50007050 0x40020000' \
    'writel 0x500070c4 0x00010000' \
    'writel 0x500070c8 0x00010000' \
    'writel 0x500070c0 0x10004004' \
    'writel 0x50007000 1' \
    'read 0x20008000 4')
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0xffff00f8 "A8 mask: the 0x00 pixel shows the background"
check 0xffff00f8 "A4 mask: low nibble first"
check 0xffff00f8 "OVERWRITE: mask replaces layer alpha"
check 0x00f800f8 "only VL's mask enabled: L0 unaffected"
check 0x00f800f8 "ACTIVE cleared: mask has no effect"
check 0xffffffff "mask rectangle starts at TL: TL=(1,0) covers only the right pixel"
check 0xfffff7fd "default multiply: alpha 0x80 x mask 0x80"
check 0xffffffffffff00f8 "mask steps per row: only (1,1) visible"
check 0x00f8ffff "nothing beyond the mask BR (x upper bound)"
check 0xffff00f8 "mask y origin applies (row y=0 masked)"

}

# ------------------------------------------------------------------
# 57x
# ------------------------------------------------------------------
qtest_57x() {
echo "qtest write-path verification ($QEMU): sf32lb57x"
echo
echo "[57-1] RCC: ESR/ECR aliases and the tick clock"
# 57x keeps 52x's set/clear aliases; the tick clock is also selected by CSR.SEL_TICK
# and CFGR.TICKDIV (this series' SDK defines the fixed-clock compensation
# SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT).
out=$(printf '%s\n' \
    'writel 0x50000010 0x10' \
    'readl 0x50000008' \
    'writel 0x50000018 0x10' \
    'readl 0x50000008' \
    'readl 0xe000e010' \
    'writel 0xe000e014 0x00ffffff' \
    'writel 0xe000e010 0x1' \
    'clock_step 10000000' 'readl 0xe000e018' \
    'clock_step 100000000' 'readl 0xe000e018' \
    'writel 0x50000024 0x003c0000' \
    'writel 0x50000020 0x00004001' \
    'clock_step 10000000' 'readl 0xe000e018' \
    'clock_step 100000000' 'readl 0xe000e018' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb57x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x10 "ENR1 after ESR1 writes bit4"
check 0x0  "ENR1 after ECR1 writes bit4"
check 0x0  "reset CSR: refclk sourced, counter stopped by default"
# CVR counts down; window = earlier read - later read (as in [13]).
lxt=$(( $(rd 4) - $(rd 5) ))
hrc=$(( $(rd 6) - $(rd 7) ))
vals=$(printf 'OK 0x%x\nOK 0x%x\n' "$lxt" "$hrc")
i=0
check_near 3276 4 "reset tick (LXT 32768 Hz): 3276 ticks per 100 ms"
check_near 80000 5 "after programming HRC48/60: 80000 ticks per 100 ms"

echo
echo "[57-2] GTIMR: PMUC.CR.SEL_RTC selects the low-power clock"
# GTIMR is at HPSYS_AON 0x2c; the AON block lacks 52x's CR3, so registers shift.
# The rate switches between RC 10 kHz and LXT 32768 Hz via PMUC.CR.SEL_RTC (bit1).
out=$(printf '%s\n' \
    'readl 0x500c002c' \
    'clock_step 100000000' 'readl 0x500c002c' \
    'writel 0x500ca000 0x2' \
    'clock_step 100000000' 'readl 0x500c002c' \
    'clock_step 100000000' 'readl 0x500c002c' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb57x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
rc=$(( $(rd 2) - $(rd 1) ))
lxt=$(( $(rd 4) - $(rd 3) ))
vals=$(printf 'OK 0x%x\nOK 0x%x\n' "$rc" "$lxt")
i=0
check_near 1000 2 "reset: RC 10 kHz, 1000 ticks per 100 ms"
check_near 3277 3 "SEL_RTC set: 3277 ticks per 100 ms"

echo
echo "[57-3] EPIC: 57x decode, layers and register layout"
# 57x has a third CFG layout: ACTIVE at bit31, FILTER_EN at bit14; MASK moves to
# 0xe0 and AHB to 0x15c; L2 is a matrix layer with no EXTENTS and SRC/FILL/FILTER/MISC
# four bytes lower than 52x. The same CFG cannot decode the same on 52x/56x.
out=$(printf '%s\n' \
    'write 0x20002000 0x4 0x00f800f8' \
    'write 0x20002004 0x4 0xe007e007' \
    'writel 0x50007018 0x000000ff' \
    'writel 0x50007010 0x00000000' \
    'writel 0x50007014 0x00000001' \
    'writel 0x5000715c 0x00000000' \
    'writel 0x50007160 0x20001000' \
    'writel 0x50007164 0x00000000' \
    'writel 0x50007050 0x80020000' \
    'writel 0x50007054 0x00000000' \
    'writel 0x50007058 0x00000001' \
    'writel 0x50007060 0x20002000' \
    'writel 0x50007000 0x00000001' \
    'read 0x20001000 0x4' \
    'writel 0x50007070 0x80020000' \
    'writel 0x50007074 0x00000000' \
    'writel 0x50007078 0x00000001' \
    'writel 0x50007080 0x20002004' \
    'writel 0x50007000 0x00000001' \
    'read 0x20001000 0x4' \
    'writel 0x50007090 0x80020000' \
    'writel 0x50007094 0x00000000' \
    'writel 0x50007098 0x00000001' \
    'writel 0x500070a0 0x20002004' \
    'writel 0x50007000 0x00000001' \
    'read 0x20001000 0x4' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb57x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x00f800f8 "L0 active (ACTIVE at bit31)"
check 0xe007e007 "L1 participates"
check 0xe007e007 "L2's SRC at 0xa0 participates"

# Same L0, FILTER_EN at bit14 (same as 56x, 52x uses bit15), keying out green pixels.
out=$(printf '%s\n' \
    'write 0x20002000 0x4 0xf800e007' \
    'writel 0x50007018 0x000000ff' \
    'writel 0x50007010 0x00000000' \
    'writel 0x50007014 0x00000001' \
    'writel 0x5000715c 0x00000000' \
    'writel 0x50007160 0x20001000' \
    'writel 0x50007164 0x00000000' \
    'writel 0x50007070 0x00000000' \
    'writel 0x50007090 0x00000000' \
    'writel 0x5000705c 0x0000ff00' \
    'writel 0x50007050 0x80024000' \
    'writel 0x50007054 0x00000000' \
    'writel 0x50007058 0x00000001' \
    'writel 0x50007060 0x20002000' \
    'writel 0x50007000 0x00000001' \
    'read 0x20001000 0x4' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb57x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0xf8001f00 "FILTER_EN at bit14, green pixels keyed out"

# Mask: the MASK block is at 0xe0, WIDTH at bit16, ACTIVE at bit31. A8 source 0x00/0xff
# makes the left pixel fully transparent and leaves the right layer red.
out=$(printf '%s\n' \
    'writel 0x50007010 0' \
    'writel 0x50007014 1' \
    'writel 0x50007018 0x02000000' \
    'writel 0x5000715c 0' \
    'writel 0x50007160 0x20008000' \
    'writel 0x50007164 0' \
    'writel 0x50007054 0' \
    'writel 0x50007058 1' \
    'write 0x20004000 4 0x00f800f8' \
    'writel 0x50007060 0x20004000' \
    'writel 0x50007050 0x80040000' \
    'write 0x20006000 2 0x00ff' \
    'writel 0x500070ec 0x20006000' \
    'writel 0x500070e8 1' \
    'write 0x20008000 4 0xffffffff' \
    'writel 0x500070e4 0' \
    'writel 0x500070e0 0x80020004' \
    'writel 0x50007000 1' \
    'read 0x20008000 4' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb57x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0xffff00f8 "A8 mask: the 0x00 pixel shows the background"

# On 57x DEG_FORCE is in VL_ROT (bit12), not MISC_CFG. The code sets only ROT
# bit12 and puts sin/cos in MISC (sin=1.0, cos=0) with angle 0; 52x would read
# that as a 0-degree identity, while 57x rotates 90 degrees. Expected values match [8c].
out=$(printf '%s\n' \
    'write 0x20002000 0x8 0x00f8e0071f00ffff' \
    'writel 0x50007018 0x00000080' \
    'writel 0x50007010 0x00000000' \
    'writel 0x50007014 0x00040004' \
    'writel 0x5000701c 0x80040000' \
    'writel 0x50007020 0x00000000' \
    'writel 0x50007024 0x00040004' \
    'writel 0x50007028 0x00010001' \
    'writel 0x50007030 0x20002000' \
    'writel 0x50007034 0x00001000' \
    'writel 0x5000703c 0x00010000' \
    'writel 0x50007040 0x00010000' \
    'writel 0x50007048 0x10000000' \
    'writel 0x5000716c 0x80040004' \
    'writel 0x50007170 0x00020002' \
    'writel 0x50007174 0x00010001' \
    'writel 0x50007178 0x00000000' \
    'writel 0x5000717c 0x00000000' \
    'writel 0x5000715c 0x00000000' \
    'writel 0x50007160 0x20003000' \
    'writel 0x50007164 0x00000000' \
    'writel 0x50007000 0x00000001' \
    'readl 0x20003000' \
    'readl 0x2000300e' \
    'readl 0x20003018' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb57x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x00100010 "DEG_FORCE at ROT.bit12: uncovered areas keep the background"
check 0xf8000010 "DEG_FORCE at ROT.bit12: rotation applies, only (3,1) picks up red"
check 0x00100010 "DEG_FORCE at ROT.bit12: incomplete footprints are not drawn"

# Coordinate fields are 13 bits. The layer sits at x=1024 (TL=BR=0x400): 52x's 10-bit
# field would truncate it to 0; only 57x can draw it.
out=$(printf '%s\n' \
    'write 0x20002000 0x8 0x00f800f800f800f8' \
    'writel 0x50007018 0x00000080' \
    'writel 0x50007010 0x00000000' \
    'writel 0x50007014 0x00000400' \
    'writel 0x50007050 0x80040000' \
    'writel 0x50007054 0x00000400' \
    'writel 0x50007058 0x00000400' \
    'writel 0x50007060 0x20002000' \
    'writel 0x5000715c 0x00000000' \
    'writel 0x50007160 0x20008000' \
    'writel 0x50007164 0x00000000' \
    'writel 0x50007000 0x00000001' \
    'readl 0x20008000' \
    'readl 0x20008800' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb57x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x00100010 "13-bit coordinates: x=0 stays background"
check 0x0000f800 "13-bit coordinates: the x=1024 pixel is drawn"

echo
echo "[57-4] LCDC: 57x register layout"
# The whole LCD_CONF..DPI_CTRL range shifts by 0x10 on 57x, so the command and
# frame paths must use the new offsets; panel ID read and COMMAND.START pin each.
out=$(printf '%s\n' \
    'writel 0x5000808c 0x00000000' \
    'writel 0x5000808c 0x00c00000' \
    'writel 0x50008084 0x03000400' \
    'writel 0x50008080 0x00000002' \
    'writel 0x5000808c 0x09200000' \
    'writel 0x50008080 0x00000005' \
    'readl 0x50008088' \
    'readl 0x50008004' \
    'readl 0x50008080' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb57x -display none -serial none \
        -accel qtest -device sifli-lcd-panel)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x331100 "LCD_RD returns the CO5300 panel ID"
check 0x0      "STATUS never busy"
check 0x0      "LCD_SINGLE never busy"

out=$(printf '%s\n' \
    'writel 0x20000000 0x001f001f' \
    'writel 0x5000801c 0x10008000' \
    'writel 0x50008020 0x00000000' \
    'writel 0x50008024 0x00000001' \
    'writel 0x5000802c 0x20000000' \
    'writel 0x5000800c 0x00000001' \
    'writel 0x50008000 0x00000001' \
    'readl 0x50008008' \
    'writel 0x50008008 0x00010001' \
    'readl 0x50008008' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb57x -display none -serial none \
        -accel qtest -device sifli-lcd-panel)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x10001 "START sets IRQ EOF_STAT|EOF_RAW"
check 0x0     "write-1 clear leaves IRQ 0"

echo
echo "[57-5] LCDC: the EPD interface defers EOF by a step"
# LCD_CONF's interface field is bit5:2, value 8 is EPD_8BIT. The EPD driver sends
# the next frame from the previous frame's EOF callback, and a synchronous interrupt
# would re-enter the HAL while it holds its lock (real firmware asserts). So IRQ must
# read 0 right after START and set only after 1 ms of virtual time. 57x's LCD_CONF
# is at 0x70 and TCON geometry at 0x110/0x114; the model must use these, or it
# degenerates to synchronous completion. COMMAND.RESET must cancel the queued timer or a stale EOF arrives.
out=$(printf '%s\n' \
    'writel 0x50008070 0x00000020' \
    'writel 0x5000800c 0x00000001' \
    'writel 0x50008110 0x00020000' \
    'writel 0x50008114 0x00000001' \
    'writel 0x20000000 0x00000002' \
    'writel 0x5000801c 0x20010006' \
    'writel 0x50008020 0x00000000' \
    'writel 0x50008024 0x00000000' \
    'writel 0x5000802c 0x20000000' \
    'writel 0x50008000 0x00000001' \
    'readl 0x50008008' \
    'clock_step 2000000' \
    'readl 0x50008008' \
    'writel 0x50008008 0x00010001' \
    'readl 0x50008008' \
    'writel 0x50008000 0x00000001' \
    'writel 0x50008000 0x00000002' \
    'clock_step 2000000' \
    'readl 0x50008008' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb57x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x0     "IRQ still 0 after START (not synchronous)"
check 0x10001 "after 1 ms IRQ sets EOF_STAT|EOF_RAW"
check 0x0     "the EPD EOF also clears bitwise"
check 0x0     "COMMAND.RESET cancels the queued EPD EOF"

echo
echo "[57-6] AES: bypass memcpy and DONE interrupt (57x base)"
# Same semantics as 56x's [19c]; only the 57x base and interrupt line are pinned here.
out=$(printf '%s\n' \
    'readl 0xE000ED04' \
    'writel 0x20000000 0x11223344' \
    'writel 0x20000004 0x55667788' \
    'writel 0x20000008 0x99aabbcc' \
    'writel 0x2000000c 0xddeeff00' \
    'writel 0x5000d014 0x20000000' \
    'writel 0x5000d018 0x20001000' \
    'writel 0x5000d01c 0x00000001' \
    'writel 0x5000d000 0x00000001' \
    'readl 0x20001000' \
    'readl 0x2000100c' \
    'readl 0x5000d008' \
    'writel 0x5000d00c 0x00000001' \
    'readl 0xE000ED04' \
    'writel 0x5000d008 0x00010001' \
    'readl 0x5000d008' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb57x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check_mask 0x400000 0x0 "no pending NVIC interrupt before 57x AES"
check 0x11223344 "57x AES copy word 1"
check 0xddeeff00 "57x AES copy word 4"
check 0x10001    "57x AES IRQ sets DONE_STAT|DONE_RAW_STAT"
check_mask 0x400000 0x400000 "57x AES interrupt line reaches NVIC"
check 0x0        "writing 57x AES IRQ back clears STAT and RAW"
}

# ------------------------------------------------------------------
# 58x
# ------------------------------------------------------------------
qtest_58x() {
echo "qtest write-path verification ($QEMU): sf32lb58x"
echo
echo "[58-1] memory map: PSRAM aliases and VTOR"
# -kernel lands at exec-base in PSRAM1 (0x60000000); the CBUS view 0x10000000 reads
# the same bytes; PSRAM2's SBUS 0x62000000 and CBUS 0x12000000 are also one block.
f=$(mktemp)
printf '\x13\x54\x32\x76\x09\x4d\x2b\xef\x98\xb9\x6a\xf7\x19\x00' > "$f"
out=$(printf '%s\n' \
    'readl 0x60000000' \
    'readl 0x10000000' \
    'writel 0x62000000 0xdeadbeef' \
    'readl 0x12000000' \
    'readl 0xE000ED08' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest -kernel "$f")
rm -f "$f"
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x76325413 "CPU reads -kernel via PSRAM1 SBUS 0x60000000"
check 0x76325413 "same bytes via CBUS 0x10000000"
check 0xdeadbeef "PSRAM2: write SBUS 0x62000000, visible at CBUS 0x12000000"
check 0x60000000 "VTOR points at exec-base (PSRAM1)"

echo
echo "[58-2] SysTick: tick clock fixed at LPTIM/2 = 16384 Hz"
# 58x has no SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT; the tick clock is constant,
# so 52x/57x SEL_TICK/TICKDIV writes must not change it (58x CSR/CFGR at 0x10/0x14).
out=$(printf '%s\n' \
    'writel 0xe000e014 0x00ffffff' \
    'writel 0xe000e010 0x1' \
    'clock_step 10000000' 'readl 0xe000e018' \
    'clock_step 100000000' 'readl 0xe000e018' \
    'writel 0x40000014 0x003c0000' \
    'writel 0x40000010 0x00004001' \
    'clock_step 100000000' 'readl 0xe000e018' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
first=$(( $(rd 1) - $(rd 2) ))
second=$(( $(rd 2) - $(rd 3) ))
vals=$(printf 'OK 0x%x\nOK 0x%x\n' "$first" "$second")
i=0
check_near 1638 3 "reset: 1638 ticks per 100 ms"
check_near 1638 3 "still 1638 ticks after SEL_TICK/TICKDIV writes"

echo
echo "[58-3] GTIMR: PMUC.CR.SEL_LPCLK selects the low-power clock"
# GTIMR is at HPSYS_AON 0x30; 58x selects the low-power clock with PMUC.CR bit0.
out=$(printf '%s\n' \
    'readl 0x40040030' \
    'clock_step 100000000' 'readl 0x40040030' \
    'writel 0x5004a000 0x1' \
    'clock_step 100000000' 'readl 0x40040030' \
    'clock_step 100000000' 'readl 0x40040030' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
rc=$(( $(rd 2) - $(rd 1) ))
lxt=$(( $(rd 4) - $(rd 3) ))
vals=$(printf 'OK 0x%x\nOK 0x%x\n' "$rc" "$lxt")
i=0
check_near 1000 2 "reset: RC 10 kHz, 1000 ticks per 100 ms"
check_near 3277 3 "SEL_LPCLK set: 3277 ticks per 100 ms"

echo
echo "[58-4] EPIC: 58x decode and L2 transform registers"
# 58x keeps 56x's 3-bit FORMAT (ACTIVE at bit29); AHB is at 0xd8, L2 is transformable,
# with transform registers at 0xfc/0x108.
out=$(printf '%s\n' \
    'write 0x20002000 0x4 0x00f800f8' \
    'write 0x20002004 0x4 0xe007e007' \
    'writel 0x40007018 0x000000ff' \
    'writel 0x40007010 0x00000000' \
    'writel 0x40007014 0x00000001' \
    'writel 0x400070d8 0x00000000' \
    'writel 0x400070dc 0x20001000' \
    'writel 0x400070e0 0x00000000' \
    'writel 0x40007050 0x20020000' \
    'writel 0x40007054 0x00000000' \
    'writel 0x40007058 0x00000001' \
    'writel 0x40007060 0x20002000' \
    'writel 0x40007000 0x00000001' \
    'read 0x20001000 0x4' \
    'writel 0x40007070 0x20020000' \
    'writel 0x40007074 0x00000000' \
    'writel 0x40007078 0x00000001' \
    'writel 0x40007080 0x20002004' \
    'writel 0x40007000 0x00000001' \
    'read 0x20001000 0x4' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x00f800f8 "L0 active (ACTIVE at bit29)"
check 0xe007e007 "L1 participates"

# L2 rotation: the same registers do no L2 transform on 56x; 58x's ROT_M/SCALE_INIT
# are at 0xfc/0x108. Expected values match [8c]'s 90-degree rotation.
out=$(printf '%s\n' \
    'write 0x20002000 0x8 0x00f8e0071f00ffff' \
    'writel 0x40007018 0x00000080' \
    'writel 0x40007010 0x00000000' \
    'writel 0x40007014 0x00040004' \
    'writel 0x40007090 0x20040000' \
    'writel 0x40007094 0x00000000' \
    'writel 0x40007098 0x00040004' \
    'writel 0x4000709c 0x00010001' \
    'writel 0x400070a4 0x20002000' \
    'writel 0x400070a8 0x00000168' \
    'writel 0x400070b0 0x00010000' \
    'writel 0x400070b4 0x00010000' \
    'writel 0x400070bc 0x30000000' \
    'writel 0x400070fc 0x80040004' \
    'writel 0x40007100 0x00020002' \
    'writel 0x40007104 0x00010001' \
    'writel 0x40007108 0x00000000' \
    'writel 0x4000710c 0x00000000' \
    'writel 0x400070d8 0x00000000' \
    'writel 0x400070dc 0x20003000' \
    'writel 0x400070e0 0x00000000' \
    'writel 0x40007000 0x00000001' \
    'readl 0x20003000' \
    'readl 0x2000300e' \
    'readl 0x20003018' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x00100010 "L2 rotation applies: background"
check 0xf8000010 "L2 rotation applies: only (3,1) picks up red"
check 0x00100010 "L2 rotation applies: incomplete footprints are not drawn"

echo
echo "[58-5] DMAC3 and the seven I2Cs"
# Of the three DMA controllers DMAC3 is in LPSYS; MEM2MEM proves it really moves bytes.
out=$(printf '%s\n' \
    'writel 0x20000000 0x04030201' \
    'writel 0x50001024 0x20000000' \
    'writel 0x50001028 0x20000010' \
    'writel 0x50001020 0x00000004' \
    'writel 0x5000101c 0x000040c3' \
    'readl 0x20000010' \
    'readl 0x50001020' \
    'readl 0x50001024' \
    'readl 0x50001028' \
    'readl 0x50001000' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x04030201 "DMAC3 moves into the destination"
check 0x0        "CNDTR falls to 0"
check 0x20000004 "CPAR advances 4 via PINC"
check 0x20000014 "CM0AR advances 4 via MINC"
check 0x70       "DMAC3 sets GIF|TCIF|HTIF (channel 1)"

# All seven I2Cs exist and each SAR is an independent register.
out=$(printf '%s\n' \
    'writel 0x4001c014 0x11' 'readl 0x4001c014' \
    'writel 0x4001d014 0x22' 'readl 0x4001d014' \
    'writel 0x40022014 0x33' 'readl 0x40022014' \
    'writel 0x4002f014 0x44' 'readl 0x4002f014' \
    'writel 0x5000c014 0x55' 'readl 0x5000c014' \
    'writel 0x5000d014 0x66' 'readl 0x5000d014' \
    'writel 0x5000e014 0x77' 'readl 0x5000e014' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x11 "I2C1 SAR"
check 0x22 "I2C2 SAR"
check 0x33 "I2C3 SAR"
check 0x44 "I2C4 SAR"
check 0x55 "I2C5 SAR"
check 0x66 "I2C6 SAR"
check 0x77 "I2C7 SAR"

echo
echo "[58-6] exec-base must fall in PSRAM1"
# exec-base decides where -kernel loads and VTOR points; loading into RAM or flash is
# not how this board boots, so reject rather than load an image that never executes.
msg=$(timeout 5 "$QEMU" -M sf32lb58x,exec-base=0x20000000 -display none \
      -accel qtest -serial none -qtest stdio </dev/null 2>&1)
if [ $? -ne 0 ] && echo "$msg" | grep -q "outside the MPI1 PSRAM"; then
    printf '  [PASS] %-40s\n' "exec-base out of range is rejected"
else
    printf '  [FAIL] %-40s got %s\n' "exec-base out of range is rejected" "$msg"
    FAILED=$((FAILED + 1))
fi

echo
echo "[58-7] DSI: host/PHY status and the DPI_EN frame entry"
# DSI PHY BIAS_CAL.DONE (bit9 at 0x58) is where HAL_DSI_Init waits; the model must
# set it without clobbering the other written bits. Host-side CMD_PKT_STAT's idle
# bits (0/2/7/9) and PHY_STAT/INT_STAT determine whether HAL polling completes.
out=$(printf '%s\n' \
    'writel 0x4001f058 0x00000100' \
    'readl 0x4001f058' \
    'writel 0x4001e030 0xffffffff' \
    'readl 0x4001e030' \
    'readl 0x4001e06c' \
    'readl 0x4001e074' \
    'readl 0x4001e078' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x300 "PHY BIAS_CAL: written bits preserved, DONE set"
check 0x285 "CMD_PKT_STAT: always idle (bit0|2|7|9)"
check 0x0   "PHY_STAT no error"
check 0x0   "INT_STAT1 no interrupt"
check 0x0   "INT_STAT2 no interrupt"

# A DSI video panel has no separate panel device; frames start on DPI_CTRL.DPI_EN, not
# COMMAND.START. This pins that entry and the two EOF/DPIL views. Size comes from
# DPI_IF_CONF4 (HAW bit16, VAH bit0), visible only on the display surface;
# qtest cannot see it, so verify-sifli.sh item 18 covers it with a real-firmware screendump.
out=$(printf '%s\n' \
    'writel 0x40008080 0x0000001c' \
    'writel 0x400080b4 0x00040002' \
    'writel 0x4000800c 0x00000005' \
    'writel 0x20000000 0x001f001f' \
    'writel 0x4000801c 0x10008000' \
    'writel 0x40008020 0x00000000' \
    'writel 0x40008024 0x00000003' \
    'writel 0x4000802c 0x20000000' \
    'writel 0x400080bc 0x00000001' \
    'readl 0x40008008' \
    'writel 0x40008008 0x00000005' \
    'readl 0x40008008' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x50005 "DPI_EN sends a frame: EOF_STAT|DPIL_STAT and both RAW"
check 0x0     "clearing EOF|DPIL leaves IRQ zero"

echo
echo "[18b] 58x EPIC: per-layer CFG.EZIP_EN selects EZIP input"
# 58x has no COENG_CFG; a layer declares EZIP input in its own CFG bit31. There is
# no decoded EZIP frame here, so a set bit must make the layer be **skipped**, leaving
# the blue background; reading SRC would draw its red pixels. The 58x watch's icons
# and text turning to noise was the model reading the stream as SRC pixels; this pins it.
out=$(printf '%s\n' \
    'writel 0x20002000 0xf800f800' \
    'writel 0x40007010 0x00000000' \
    'writel 0x40007014 0x00000001' \
    'writel 0x40007018 0x000000ff' \
    'writel 0x400070d8 0x00000000' \
    'writel 0x400070dc 0x20001000' \
    'writel 0x400070e0 0x00000000' \
    'writel 0x40007050 0x20020000' \
    'writel 0x40007054 0x00000000' \
    'writel 0x40007058 0x00000001' \
    'writel 0x40007060 0x20002000' \
    'writel 0x40007000 0x00000001' \
    'read 0x20001000 0x4' \
    'writel 0x40007050 0xa0020000' \
    'writel 0x40007000 0x00000001' \
    'read 0x20001000 0x4' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x00f800f8 "EZIP_EN clear: red pixels drawn from SRC"
check 0x1f001f00 "EZIP_EN set with no frame: layer skipped, blue background kept"

echo
echo "[19e] 58x EXTDMA: compressed copy and interrupt (58x machine wiring)"
# Same device as 56x's [19b]; here the 58x mapping (0x40017000) and interrupt line
# (IRQ 77 into the NVIC) are pinned, because the 58x watch's full-frame flush uses this path.
out=$(printf '%s\n' \
    'readl 0xE000ED04' \
    'writel 0x20000000 0x07e0f800' \
    'writel 0x20000004 0xffff001f' \
    'writel 0x20000008 0x12340000' \
    'writel 0x2000000c 0x9abc5678' \
    'writel 0x40017010 0x20000000' \
    'writel 0x40017014 0x20001000' \
    'writel 0x40017020 0x00000001' \
    'writel 0x40017024 0x00020008' \
    'writel 0x40017028 0x00000003' \
    'writel 0x40017008 0x00000003' \
    'readl 0x20001000' \
    'readl 0x20001004' \
    'readl 0x20001008' \
    'readl 0x40017000' \
    'readl 0xE000ED04' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check_mask 0x400000 0x0 "no pending NVIC interrupt before the 58x copy"
check 0x0f0f0f00 "58x compressed copy: group 1 RGB444"
check 0xa000fff0 "58x compressed copy: group 2 RGB444"
check 0x95e5cc14 "58x compressed copy: group 3 RGB444"
check 0x3 "58x ISR sets GIF|TCIF"
check_mask 0x400000 0x400000 "58x EXTDMA interrupt line reaches NVIC"

echo
echo "[19f] 58x ACPU: RAM6-9 window"
# The ACPU's code, vector table and IPC queues live in RAM6-9 (0x20200000, 512 KB),
# adjacent to but disjoint from the HCPU's RAM0-5. Boundary words of the two windows
# are pinned; merging them or dropping the last word fails.
out=$(printf '%s\n' \
    'writel 0x20200000 0x13572468' \
    'writel 0x20240000 0x2468ace0' \
    'writel 0x2027fffc 0xace0f00d' \
    'writel 0x201ffffc 0x5a5a5a5a' \
    'writel 0x20280000 0xdeadbeef' \
    'readl 0x20200000' \
    'readl 0x20240000' \
    'readl 0x2027fffc' \
    'readl 0x201ffffc' \
    'readl 0x20280000' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x13572468 "RAM6 start readable/writable"
check 0x2468ace0 "RAM6-9 middle readable/writable"
check 0xace0f00d "RAM9 last word readable/writable"
check 0x5a5a5a5a "HCPU SRAM last word unaffected (windows disjoint)"
check 0x0 "RAM6-9 stops at 0x20280000 (512 KB limit)"

echo
echo "[19g] 58x MAILBOX1: channel directions, masks and interrupt lines"
# Channel C3 is HCPU->ACPU and C4 ACPU->HCPU, each direction with its own IRQ 78.
# The model must raise only HCPU's pending bit for C4 and only ACPU's for C3; ITR
# sets, ICR clears, MISR is masked by IER, ISR is hardware-maintained. C4 regs at 0x40002048.
#
# NVIC external interrupt pending latches on the rising edge and only clears on exception
# return (armv7m_nvic.c:954), so only raise is checked, not drop; C3 uses a fresh session.
out=$(printf '%s\n' \
    'readl 0xE000ED04' \
    'writel 0x4000204c 0x00000001' \
    'readl 0x40002054' \
    'readl 0x40002058' \
    'readl 0xE000ED04' \
    'writel 0x40002048 0x00000001' \
    'readl 0x40002048' \
    'readl 0xE000ED04' \
    'writel 0x40002050 0x00000001' \
    'readl 0x40002054' \
    'writel 0x40002054 0xffffffff' \
    'readl 0x40002054' \
    'writel 0x4000205c 0x12345678' \
    'readl 0x4000205c' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check_mask 0x400000 0x0 "NVIC starts with no pending interrupt"
check 0x1 "C4 ITR sets ISR"
check 0x0 "MISR clear while IER is 0"
check_mask 0x400000 0x0 "mask 0 raises no line"
check 0x1 "C4 IER readback"
check_mask 0x400000 0x400000 "C4 interrupt line reaches HCPU"
check 0x0 "C4 ICR clears ISR"
check 0x0 "ISR is hardware-maintained and not writable"
check 0x12345678 "EXR mutex word readable/writable"

out=$(printf '%s\n' \
    'readl 0xE000ED04' \
    'writel 0x40002034 0x00000002' \
    'readl 0x4000203c' \
    'readl 0x40002040' \
    'readl 0xE000ED04' \
    'writel 0x40002030 0x00000002' \
    'readl 0x40002040' \
    'readl 0xE000ED04' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check_mask 0x400000 0x0 "C3 session starts with a clean NVIC"
check 0x2 "C3 ITR sets ISR"
check 0x0 "MISR clear while C3 IER is 0"
check_mask 0x400000 0x0 "C3 reaches only ACPU, not HCPU's line"
check 0x2 "with C3 IER set, MISR reads back ISR"
check_mask 0x400000 0x0 "with the mask set C3 still does not raise HCPU's line"

echo
echo "[19h] 58x EZIP: the interrupt raises both HCPU and ACPU lines"
# When the ACPU runs a render list with the EZIP co-engine, EPIC's completion callback
# leaves the finish to the EZIP interrupt; a HCPU-only line would stop the dual-core watch in acpu_run_task.
# A task with unreadable source data forces the completion interrupt: with INT_EN open,
# a failing START still sets INT_STA/INT_MASK and raises the lines (ezip_complete).
# Clearing INT_MASK de-arms, and both lines must drop, not just raise.
# In the sysbus-irq list 0 is the HCPU line and 1 is the ACPU line.
out=$(printf '%s\n' \
    'irq_intercept_out /machine/ezip sysbus-irq' \
    'writel 0x40006020 0x00000001' \
    'writel 0x40006004 0xfffffff0' \
    'writel 0x40006000 0x00000001' \
    'readl 0x40006024' \
    'readl 0x40006028' \
    'writel 0x40006028 0x00000001' \
    'readl 0x40006028' \
  | qtest_run "$QTEST_TIMEOUT" sf32lb58x -display none -serial none \
        -accel qtest)
vals=$(echo "$out" | grep '^OK 0x')
i=0
check 0x1 "failed decode still sets INT_STA"
check 0x1 "failed decode still sets INT_MASK"
check 0x0 "clearing the mask leaves INT_MASK 0"
n=0
for what in "EZIP interrupt raises HCPU (line 0)" "EZIP interrupt raises ACPU (line 1)"; do
    if echo "$out" | grep -q "^IRQ raise $n\$"; then
        printf '  [PASS] %-40s = raise\n' "$what"
    else
        printf '  [FAIL] %-40s expected raise, none seen\n' "$what"
        FAILED=$((FAILED + 1))
    fi
    n=$((n + 1))
done
n=0
for what in "EZIP interrupt drops at HCPU (line 0)" "EZIP interrupt drops at ACPU (line 1)"; do
    if echo "$out" | grep -q "^IRQ lower $n\$"; then
        printf '  [PASS] %-40s = lower\n' "$what"
    else
        printf '  [FAIL] %-40s expected lower, none seen\n' "$what"
        FAILED=$((FAILED + 1))
    fi
    n=$((n + 1))
done
}

case "$SERIES" in
52x)
    qtest_52x
    qtest_cross
    qtest_52x_ext
    ;;
56x)
    qtest_cross
    qtest_56x
    ;;
57x)
    qtest_57x
    ;;
58x)
    qtest_58x
    ;;
all)
    qtest_52x
    qtest_cross
    qtest_56x
    qtest_52x_ext
    qtest_57x
    qtest_58x
    ;;
*)
    echo "unknown series '$SERIES'; choose 52x 56x 57x 58x all" >&2
    exit 2
    ;;
esac


echo
if [ "$FAILED" -eq 0 ]; then
    echo "all passed."
    exit 0
fi
echo "$FAILED item(s) failed."
exit 1
