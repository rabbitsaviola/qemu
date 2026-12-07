#!/bin/bash
#
# sifli-qemu 验证脚本。检查项与说明见同目录的 build-and-verify.md。
#
# 用法：
#   bash notes/verify-sifli.sh
#
# 全部通过退出码为 0，有失败为 1（可直接用于 CI）。
#
# 环境变量可覆盖：
#   SIFLI_QEMU_SRC    源码树   （默认脚本所在仓库）
#   SIFLI_QEMU_BUILD  构建目录 （默认 ~/build-sifli）
#   SIFLI_REAL_FW     真实板子固件；传 "-" 跳过那一项
#   SIFLI_N16R8_FW    n16r8（代码在 MPI2 NOR）固件；传 "-" 跳过那一项
#   SIFLI_EZIP_FW     例程固件；传 "-" 跳过那一项
#   SIFLI_EZIP_TOOL   宿主的 ezip 解码器（私有格式要用）
#   SIFLI_EPIC_FW     EPIC 例程固件；传 "-" 跳过那一项
#   SIFLI_EPIC56_FW   56x EPIC 例程固件；传 "-" 跳过那一项
#   SIFLI_EPIC57_FW   57x EPIC 例程固件；传 "-" 跳过那一项
#   SIFLI_EPIC58_FW   58x EPIC 例程固件；传 "-" 跳过那一项
#   SIFLI_EPD57_FW    57x 墨水屏例程固件；传 "-" 跳过那一项
#   SIFLI_DSI58_FW    58x DSI 例程固件；传 "-" 跳过那一项
#   SIFLI_ARM_NM      arm-none-eabi-nm（要从固件里读 buffer2 的地址）
#   SIFLI_RTDRV_FW    rt_driver 例程固件（触控中断链）；传 "-" 跳过那一项
#   SIFLI_WATCH52_FW  52x lvgl/watch 固件（main.app.bin）；传 "-" 跳过该系列
#   SIFLI_WATCH56_FW  56x lvgl/watch 固件（output/main.bin）；传 "-" 跳过该系列
#   SIFLI_WATCH57_FW  57x lvgl/watch 固件（main.elf）；传 "-" 跳过该系列
#   SIFLI_WATCH58_FW  58x lvgl/watch 默认双核固件（output/main.bin）；传 "-" 跳过该系列
#   SIFLI_WATCH58_ACPU_FW  58x ACPU 镜像；默认取 WATCH58_FW 构建目录的 acpu/output/acpu.bin

set -u

SRC=${SIFLI_QEMU_SRC:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
BUILD=${SIFLI_QEMU_BUILD:-$HOME/build-sifli}

FAILED=0
pass() { echo "  [PASS] $*"; }
fail() { echo "  [FAIL] $*"; FAILED=$((FAILED + 1)); }
skip() { echo "  [SKIP] $*"; }

echo "sifli-qemu 验证"
echo "  源码: $SRC"
echo "  构建: $BUILD"
echo

# ---------------------------------------------------------------- 1. 二进制
echo "[1] 构建产物"
for bin in qemu-system-arm qemu-system-aarch64; do
    if [ -x "$BUILD/$bin" ]; then
        pass "$bin"
    else
        fail "$bin 不存在，先跑 build-sifli.sh"
    fi
done
echo

# -------------------------------------------- 2. machine 可见性（两个二进制）
# 接口声明漏了的话，machine 会静默从 -M help 消失（编译不报错）。
# 所以两个二进制都必须查。
echo "[2] machine 可见性 —— 两个二进制都要有"
for bin in qemu-system-arm qemu-system-aarch64; do
    [ -x "$BUILD/$bin" ] || { skip "$bin 不存在"; continue; }
    for m in sf32lb52x sf32lb56x sf32lb57x sf32lb58x; do
        if "$BUILD/$bin" -M help 2>&1 | grep -q "^$m"; then
            pass "$bin 能看到 $m"
        else
            fail "$bin 里没有 $m —— 检查 TypeInfo 的 .interfaces"
        fi
    done
done

# MPI1 在 56x 上是 PSRAM。flash-base 与它冲突有两种：镜像的 CBUS 段伸进
# PSRAM 的 CBUS 窗口（基址低到 0x10000000-flash-size 附近），或 flash 的
# SBUS 别名伸进 PSRAM 的 SBUS 视图（基址落在窗口上方）。两侧都拒绝。拒绝
# 侧取窗口内部、下边界后的第一字节和上边界前一字节；放行侧取两个开区间
# 端点、影子区后的第一个地址和 MPI5 的非默认基址。"放行"以 qtest 不退出
# （124）为准，不依赖某个具体错误码；再用一个小内核确认基址真的被用了。
if [ -x "$BUILD/qemu-system-arm" ]; then
    err=$(mktemp)
    bad=""
    for base in 0x0ff00000 0xc0000000 0x10000000 0x10200000 0x103fffff 0x107fffff; do
        timeout 5 "$BUILD/qemu-system-arm" -M sf32lb56x,flash-base=$base \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if [ "$rc" -eq 124 ]; then
            bad="$base 没被拒绝（qemu 一直跑着）"
        elif ! grep -q 'MPI1 PSRAM' "$err"; then
            bad="$base 退出 $rc，错误信息不对：$(tail -1 "$err")"
        fi
        [ -n "$bad" ] && break
    done
    if [ -z "$bad" ]; then
        # 默认 flash-base 0x14000000 要等 psram-size 涨到 0x4000000 以上才
        # 冲突；不带 flash-base 键，只有 machine init 的复检能挡住它。
        timeout 5 "$BUILD/qemu-system-arm" -M sf32lb56x,psram-size=0x8000000 \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if [ "$rc" -eq 124 ] || ! grep -q 'MPI1 PSRAM' "$err"; then
            bad="psram-size=0x8000000 没让默认 flash-base 被拒绝"
        fi
    fi
    if [ -z "$bad" ]; then
        # 下界用加法而不是减法：flash-size 超过 0x10000000 时相减会回绕，
        # 守卫就什么也拦不住了。
        timeout 5 "$BUILD/qemu-system-arm" \
            -M sf32lb56x,flash-base=0x0f000000,flash-size=0x20000000 \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if [ "$rc" -eq 124 ] || ! grep -q 'MPI1 PSRAM' "$err"; then
            bad="flash-size=0x20000000 时下边界回绕了"
        fi
    fi
    for base in 0x0f000000 0x10800000 0x1C000000; do
        [ -n "$bad" ] && break
        timeout 5 "$BUILD/qemu-system-arm" -M sf32lb56x,flash-base=$base \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if grep -q 'MPI1 PSRAM' "$err"; then
            bad="$base 被错误拒绝"
        elif [ "$rc" -ne 124 ]; then
            bad="$base 没起来（退出 $rc）：$(tail -1 "$err")"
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
            bad="0x10800000 的 flash 没映射到该地址（读到：${got:-无}）"
        fi
    fi
    if [ -n "$bad" ]; then
        fail "flash-base=$bad"
    else
        pass "56x 只拒绝 MPI1 PSRAM 的影子区（开区间 0x0f000000–0x10800000）"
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
    # 每种冲突必须由它自己的那条检查拒绝。只匹配 "flash-base" 不够：flash 压到
    # MPI1 窗口时，SBUS 别名必然也压到 PSRAM，后一条检查会替前一条顶包。
    while IFS='|' read -r args want; do
        timeout 5 "$BUILD/qemu-system-arm" -M sf32lb52x,$args \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if [ "$rc" -eq 124 ]; then
            bad="$bad$args 没被拒绝（qemu 一直跑着）; "
        elif ! grep -qF "$want" "$err"; then
            bad="$bad$args 退出 $rc，没报 “$want”：$(tail -1 "$err"); "
        fi
    done <<'EOF'
mpi1-psram=off,flash-base=0x12020000|outside the MPI1 window
flash-base=0x0f000000,flash-size=0x2000000|overlaps the MPI1 CBUS window
flash-base=0x12020000,flash-size=0x700000,psram-size=0x3000000|overlaps the MPI1 PSRAM
flash-base=0x11000000|past the PSRAM's CBUS view
EOF
    if [ -z "$bad" ]; then
        # 0x11000000 在 MPI1 窗口内但在 16 MB PSRAM 的 CBUS 视图之外；如果窗口
        # 常量被改小，这里会被当成 MPI1 之外的 flash，mpi1-psram=off 就会报错。
        timeout 5 "$BUILD/qemu-system-arm" \
            -M sf32lb52x,mpi1-psram=off,flash-base=0x11000000,flash-size=0x1000000 \
            -accel qtest -display none -serial none -qtest stdio \
            </dev/null >/dev/null 2>"$err"
        rc=$?
        if [ "$rc" -ne 124 ]; then
            bad="flash-base=0x11000000 没被当成 MPI1 窗口内（窗口常量不对？）：$(tail -1 "$err")"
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
            bad="MPI2 代码分区和 MPI1 PSRAM 的视图不对（读到：${got:-无}）"
        fi
    fi
    if [ -n "$bad" ]; then
        fail "52x 启动参数：$bad"
    else
        pass "52x MPI1 PSRAM 与 MPI2 NOR 同时映射，冲突组合被拒绝"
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
            bad="$bad$args 没被拒绝（qemu 一直跑着）; "
        elif ! grep -qF "$want" "$err"; then
            bad="$bad$args 退出 $rc，没报 “$want”：$(tail -1 "$err"); "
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
            bad="exec-base 的镜像没落到 PSRAM1（读到：${got:-无}）"
        fi
    fi
    if [ -n "$bad" ]; then
        fail "58x 启动参数：$bad"
    else
        pass "58x exec-base 限于 PSRAM1，flash 与两个 PSRAM 的别名互不重叠"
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
        pass "58x I2C4 IRQ = $model_irq，与 SDK register.h 一致"
    else
        fail "58x I2C4 IRQ：模型 ${model_irq:-?}，SDK ${sdk_irq:-?}"
    fi
else
    skip "没有 SDK register.h 或模型头，跳过 58x I2C4 IRQ 对照"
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
            bad="$bad$base 没被拒绝（qemu 一直跑着）; "
        elif ! grep -qF "overlaps a PSRAM mapping" "$err"; then
            bad="$bad$base 退出 $rc，没报重叠：$(tail -1 "$err"); "
        fi
    done
    if [ -n "$bad" ]; then
        fail "57x 启动参数：$bad"
    else
        pass "57x flash-base 与任一 PSRAM 的视图冲突被拒绝"
    fi
    rm -f "$err"
fi
echo

# ------------------------------------------------------- 3. 格式（checkpatch）
echo "[3] 代码格式"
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
        [ -f "$SRC/$f" ] || { skip "$f 不存在"; continue; }
        # 必须给**绝对路径**。checkpatch 有若干规则按 $realfile 里的 "/hw/" 之类
        # 匹配，相对路径 "hw/dma/x.c" 里没有前导那个 "/"，规则就静默不触发——
        # 于是 0 errors 是个假通过。qemu_bh_new 必须换成 aio_bh_new_guarded 那条
        # 就是这么漏掉的。
        out=$(cd "$SRC" && perl scripts/checkpatch.pl --no-tree --file "$SRC/$f" 2>&1)
        # checkpatch 只在有 ERROR 时返回非零，所以要抓 summary 行
        if echo "$out" | grep -qE '^total: 0 errors, 0 warnings'; then
            pass "$f"
        else
            fail "$f"
            echo "$out" | grep -E '^(ERROR|WARNING|total):' | head -5 | sed 's/^/         /'
        fi
    done
else
    skip "找不到 checkpatch.pl"
fi
echo

# --------------------------------------------------------------- 4. 行尾
echo "[4] 工作区行尾（应为 LF）"
# -e 而不是 -d：在 git worktree 里 .git 是个指向主仓库的文件，git 命令照样能用。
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
        pass "新文件与改动的构建文件都是 LF"
    else
        fail "有文件在工作区是 CRLF，git diff 会显示整个文件被改："
        echo "$bad" | sed 's/^/         /'
        echo "         修：sed -i 's/\r$//' <文件>"
    fi
else
    skip "不是 git 仓库"
fi
echo

# ----------------------------------------------------------- 5. 提交完整性
echo "[5] 提交完整性"
if [ -e "$SRC/.git" ]; then
    last=$(cd "$SRC" && git log -1 --format=%B)
    author=$(cd "$SRC" && git log -1 --format='%an <%ae>')
    sob=$(echo "$last" | grep -m1 '^Signed-off-by:' | sed 's/^Signed-off-by: *//')
    if [ -z "$sob" ]; then
        fail "最新提交没有 Signed-off-by（CI 的 check-dco 会挂）"
    elif [ "$sob" = "$author" ]; then
        pass "Signed-off-by 与 author 一致（$author）"
    else
        fail "Signed-off-by 与 author 不一致"
        echo "         author: $author"
        echo "         sob   : $sob"
    fi
else
    skip "不是 git 仓库"
fi
echo

# --------------------------------------------------------------- 6. 外设模型
# 表注册 / 设备创建 / 地址映射 / 强制位，这条链上任何一环断了，机器照样能启动，
# 只是固件读到一片 0 然后卡在某个 while 里。所以直接从 monitor 读回寄存器。
echo "[6] 外设模型（寄存器回读）"
if [ ! -x "$BUILD/qemu-system-arm" ]; then
    skip "二进制不存在"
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
        fail "拿不到 monitor 输出"
    else
        for r in sf32lb52x.hpsys_rcc sf32lb52x.lpsys_rcc sf32lb52x.hpsys_cfg \
                 sf32lb52x.hpsys_aon sf32lb52x.lpsys_aon sf32lb52x.pmuc; do
            if echo "$probe" | grep -q "$r"; then
                pass "$r 已映射"
            else
                fail "$r 不在 info mtree 里"
            fi
        done

        # 两个 DMAC 的 region 同名，所以按地址认，两个都必须在。
        while read -r a region what; do
            [ -n "$a" ] || continue
            if echo "$probe" | grep -q "$a-.*$region"; then
                pass "$what 已映射（$a）"
            else
                fail "$what 不在 info mtree 里（$a）"
            fi
        done <<'EOF'
50081000 sifli-dma  DMAC1
40001000 sifli-dma  DMAC2
50006000 sifli-ezip EZIP1
50007000 sifli-epic EPIC
EOF

        # 地址 region名 说明。PSRAM 必须真的是块 RAM 而不是落到
        # ignore_memory_transaction_failures 的兜底上——固件的 514 KiB 显存
        # 在 0x60400000，两种情况下读写都不报错、读回都是 0，只有 mtree 分得清。
        while read -r a name what; do
            [ -n "$a" ] || continue
            if echo "$probe" | grep -q "$a-.*$name"; then
                pass "$what 已映射（$a → $name）"
            else
                fail "$what 不在 info mtree 里（$a → $name）"
            fi
        done <<'EOF'
50008000 sifli-lcdc  LCDC1
60000000 sifli.psram PSRAM
EOF

        # 地址 期望值 说明
        while read -r addr want what; do
            [ -n "$addr" ] || continue
            got=$(echo "$probe" | grep -i "$addr:" | awk '{print $2}' \
                      | tr 'A-F' 'a-f')
            want=$(echo "$want" | tr 'A-F' 'a-f')
            if [ "$got" = "$want" ]; then
                pass "$what = $got"
            else
                fail "$what：期望 $want，实际 ${got:-<读不到>}"
            fi
        done <<'EOF'
50000020 0x00000001 HPSYS_RCC.CSR 复位选 HXT48
5000002c 0x80000000 HPSYS_RCC.DLL1CR READY 强制置位
5000b004 0xc2000707 HPSYS_CFG.IDR SID=SiFli REVID=A4
500c0010 0xc0000000 HPSYS_AON.ACR HXT48/HRC48 RDY
500c002c 0x00000030 HPSYS_AON.ISSR HP+LP ACTIVE
500ca01c 0x80000000 PMUC.LRC32_CR RDY
500ca020 0x80000000 PMUC.LXT_CR RDY
40040040 0x00000000 LPSYS_AON.SLP_CTRL SLEEP_STATUS 读 0
5008401c 0x000000c0 USART1.ISR TXE|TC 恒置
50006000 0x00000000 EZIP1.CTRL 复位后为 0（弱检查，写路径在 qtest 里）
50007000 0x00000000 EPIC.COMMAND 复位后为 0（同上）
50008004 0x00000000 LCDC.STATUS 不 busy
50008008 0x00000000 LCDC.IRQ 无未决 EOF
50008090 0x00000000 LCDC.LCD_SINGLE 不 busy
EOF

    fi
fi
echo

# --------------------------------------------------------- 7. 写路径（qtest）
# 第 6 项只能读，写路径单独用 qtest 验。说明见 qtest-sifli.sh。
echo "[7] 写路径（qtest）"
if [ -f "$SRC/notes/qtest-sifli.sh" ]; then
    if out=$(SIFLI_QEMU_BUILD="$BUILD" bash "$SRC/notes/qtest-sifli.sh" 2>&1); then
        pass "RCC 使能别名（ESR/ECR→ENR）与普通寄存器读写"
    else
        fail "qtest 写路径验证失败："
        echo "$out" | sed 's/^/         /'
    fi
else
    skip "找不到 notes/qtest-sifli.sh"
fi
echo

# --------------------------------------------------------------- 8. 画面
# 前面几项只证明寄存器读写对；这一项证明**像素真的出去了**：qtest 在显存里
# 放一块已知颜色、START、然后让 monitor 截图，再解 PPM 断言具体像素和尺寸。
#
# 不需要 SDL，也不需要固件。ui/console.c 是无条件编进 system_ss 的，而且
# dpy_gfx_replace_surface() 不管有没有显示后端都会把 surface 存进 con->surface
# （ui/console.c:837），所以 -display none 下 screendump 照样有东西可截。
# 也就是说这一项在没有 SDL 的构建和 CI 上都要能过。
#
# qtest 和 monitor 各要一条输入通道，所以 qtest 仍走 stdio（配 FIFO，和第 9 项
# 同一个写法），monitor 另开一条 unix socket —— 只为了发一句 screendump。
echo "[8] 画面输出（qtest 写显存 + screendump 截图）"
if [ ! -x "$BUILD/qemu-system-arm" ]; then
    skip "二进制不存在"
elif ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "没有支持 -U 的 nc，发不了 screendump 给 monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "没有 python3，解不了 PPM"
else
    fifo=$(mktemp -u)
    sock=$(mktemp -u)
    log=$(mktemp)
    ppm=$(mktemp -u).ppm
    mkfifo "$fifo"

    # -S 是必须的：qtest 加速器下 vCPU 仍然会跑，而这里没有 -kernel，CPU 从
    # 一片全零的 ROM 开始执行，几秒后必然撞进 HardFault 把 QEMU 打死
    # （qemu: fatal: Lockup: can't escalate 3 to HardFault）。这一项要的只是
    # 寄存器写和截图，不需要客户机执行任何指令。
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

    # 等第 n 次 START 的回读出现。不等的话截到的可能是画之前的那一帧 ——
    # qtest 是异步收命令的，写完就截图会和 START 抢。
    wait_eof() {
        for _ in $(seq 1 100); do
            [ "$(grep -c '^OK 0x10001' "$log" 2>/dev/null)" -ge "$1" ] \
                && return 0
            kill -0 "$qpid" 2>/dev/null || return 1
            sleep 0.1
        done
        return 1
    }

    # 第一帧：2x1 的纯红（RGB565 0xF800）画在 (10,20)。LAYER0_CONFIG.WIDTH 是
    # **字节**行距（2 像素 × 2 字节 = 4），所以是 4 << 13；LCD_CONF 的
    # SPI_LCD_FORMAT 写 1（bit10）表示面板侧 RGB565。SRC 指向这一块的首像素
    # （见下一帧的说明），这里它正好就是 0x20000000，所以图案也放这儿。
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

    # 第二帧走 rt_driver 那条路：RGB888 源、显存在 PSRAM、行距 390×3 = 1170
    # 字节、一个像素画在 (100,50)。验收固件正是这么配的，先把这条几何验掉，
    # 免得等固件编出来才发现转换或 PSRAM 取数是错的。
    #
    # LAYER0_SRC 给的是**这一块自己的首像素**（0x60400000 + 50×1170 + 100×3），
    # 不是显存基址：硬件从 SRC 起按相对坐标寻址，TL/BR 只决定画到屏幕哪儿。
    # SDK 就是这么算的——SetupLineIrq()（bf0_hal_lcdc.c:1150-1165）先把
    # data_area 的角点减掉，再去预测 LCDC 会读哪个地址；drv_lcd 也是把脏矩形
    # 的首像素指针交给 LayerUpdate 的（drv_lcd.c:1503、:3290）。给成基址的话
    # 模型会老老实实从基址读，画出来一片黑。
    #
    # 颜色特意选**纯蓝**：RGB888 在内存里是 B,G,R，所以字节是 FF,00,00。
    # 要是模型把字节序弄反了，读出来就是纯红，(10,20) 那块也是红的，一眼可见。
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
        fail "screendump 没产出文件"
        sed 's/^/         /' "$log" | tail -6
    else
        # P6 的头是变长的（还可能夹注释），所以按 token 解而不是按行。
        # 期望：面板给的 390x450；第一帧画的红块还在（影子显存把两帧叠起来了，
        # 不是每帧清屏）；第二帧那个 RGB888 像素是**蓝**不是红（字节序对了）；
        # 没画到的角落是黑（影子建的时候清过零，所以"只有那两块被画上去"
        # 这件事也一起验了）。
        bad=$(python3 - "$ppm" <<'PY' 2>&1
import sys

raw = open(sys.argv[1], 'rb').read()
if raw[:2] != b'P6':
    print('不是 P6 PPM（头是 %r）' % raw[:2])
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
        print('PPM 头解析失败')
        sys.exit(0)
    tok.append(int(raw[i:j]))
    i = j
i += 1
w, h = tok[0], tok[1]

# 行距不是 w*3。ppm_save()（ui/ui-qmp-cmds.c:321）每行写的是
# pixman_image_get_stride(linebuf)，而那个 linebuf 是 24bpp 的，pixman 会把
# 行距按 4 字节对齐 —— 390 像素时 1170 变成 1172。头里写的还是 390 像素宽，
# 所以这个 PPM 严格来说对不上，按 w*3 去解会逐行错位。两个都试，以文件实际
# 长度为准，这样上游哪天改成紧凑排布也不会挂。
tight, aligned = w * 3, (w * 3 + 3) & ~3
if len(raw) - i == tight * h:
    pitch = tight
elif len(raw) - i == aligned * h:
    pitch = aligned
else:
    print('数据长度 %d 既不是 %d 也不是 %d' % (len(raw) - i, tight * h, aligned * h))
    sys.exit(0)

def px(x, y):
    o = i + y * pitch + x * 3
    return tuple(raw[o:o + 3])

if (w, h) != (390, 450):
    print('尺寸是 %dx%d，期望 390x450（面板给的）' % (w, h))
elif px(10, 20) != (255, 0, 0):
    print('(10,20) 是 %s，期望红 (255,0,0)' % (px(10, 20),))
elif px(11, 20) != (255, 0, 0):
    print('(11,20) 是 %s，期望红 (255,0,0)' % (px(11, 20),))
elif px(12, 20) != (0, 0, 0) or px(10, 21) != (0, 0, 0):
    print('(12,20)/(10,21) 是 %s/%s，期望黑（只该画 2x1 那一块）'
          % (px(12, 20), px(10, 21)))
elif px(100, 50) != (0, 0, 255):
    print('(100,50) 是 %s，期望蓝 (0,0,255)——RGB888 的 B,G,R 字节序，'
          '以及从 PSRAM 取数' % (px(100, 50),))
elif px(0, 0) != (0, 0, 0):
    print('(0,0) 是 %s，期望黑（没画到的地方）' % (px(0, 0),))
elif px(389, 449) != (0, 0, 0):
    print('(389,449) 是 %s，期望黑（没画到的地方）' % (px(389, 449),))
PY
)
        rm -f "$ppm"
        if [ -z "$bad" ]; then
            pass "390x450；RGB565 红块与 PSRAM 里 RGB888 蓝点各就各位，未画处黑"
        else
            fail "截图像素不对：$bad"
            sed 's/^/         /' "$log" | tail -6
        fi
    fi
    rm -f "$log"
fi
echo

echo "[8b] 56x/58x 压缩图层：EXTDMA 打包的 RGB444 行由 LCDC 解压"
# 两个系列都有 LAYER0_DECOMP；58x 手表的整帧 flush 走这条路，56x 的 machine
# 也必须把 LCDC variant 设成 "56x"，否则解压块不存在（has_decomp 为假）。
# 这里把 EXTDMA 的产物直接写进内存，钉解压这一半：打包器与解包器互为逆运算，
# 任何一边改错，采样点都会变成别的颜色。像素都选 RGB444 量化前后相同的值。
#
# 一行 8 像素 = 2 组 = 12 字节，压缩步进写进 LAYER0_CONFIG.WIDTH。
if [ ! -x "$BUILD/qemu-system-arm" ]; then
    skip "二进制不存在"
elif ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "没有支持 -U 的 nc，发不了 screendump 给 monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "没有 python3，解不了 PPM"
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

        # 压缩流按 RGB565 源 F800/07E0/001F/FFFF、FFE0/F81F/07FF/0000 打出来，
        # 即三个字 0x0f0f0f00 / 0xfff0fff0 / 0x0000fff0（见 qtest [19b] 的打包）。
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
            fail "$mach：screendump 没产出文件"
            sed 's/^/         /' "$log" | tail -6
        else
            bad=$(python3 - "$ppm" <<'PYEOF' 2>&1
import sys

raw = open(sys.argv[1], 'rb').read()
if raw[:2] != b'P6':
    print('不是 P6 PPM（头是 %r）' % raw[:2])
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
        print('PPM 头解析失败')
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
    print('数据长度 %d 既不是 %d 也不是 %d' % (len(raw) - i, tight * h, aligned * h))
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
    (18, 20): (0, 0, 0),        # 矩形外
    (10, 21): (0, 0, 0),        # 下一行没画
}
if (w, h) != (1024, 600):
    print('尺寸是 %dx%d，期望 1024x600（machine 设的）' % (w, h))
else:
    for (x, y), exp in want.items():
        if px(x, y) != exp:
            print('(%d,%d) 是 %s，期望 %s' % (x, y, px(x, y), exp))
            break
PYEOF
)
            rm -f "$ppm"
            if [ -z "$bad" ]; then
                pass "$mach：压缩行解压出 7 个采样色，矩形外与下一行仍是黑"
            else
                fail "$mach：截图像素不对：$bad"
                sed 's/^/         /' "$log" | tail -6
            fi
        fi
        rm -f "$log"
    }

    decomp_check sf32lb56x
    decomp_check sf32lb58x
fi
echo

echo "[8c] 58x ACPU：第二颗 M33 从 RAM6 取向量并执行"
# [19f]/[19g]/[19h] 只证明 RAM6-9、mailbox 和 EZIP 的寄存器/连线语义；它们
# 不证明 machine 真的创建了第二颗核、RSTR2.ACPU 的释放路径接上了、核会从
# 0x20200000 取向量。
# 这里让 HCPU 跑一段桩代码：写 RSTR2.ACPU=1，在 hold 和 release 之间把 ACPU
# 的向量表写进 RAM6 起点（和 bootloader 重启后拷镜像的顺序一致），再清 0
# 释放；等 ACPU 的就绪标志后，触发一次 EPIC EOF、EZIP 完成和 mailbox C3。
# ACPU 的复位代码先写就绪标志，再打开 IRQ 62/78/89 并自旋，三个 handler 各
# 写一个魔数；IRQ 78 的 handler 再用 C4 回一条，HCPU 自己的 IRQ 78 handler
# 写回执。五个字都对，才说明第二颗核真的起跑、EPIC/EZIP 分叉和 mailbox 两个
# 方向都经过真实 NVIC。EZIP 那一路是双核 watch 的 co-engine 完成路径。
#
# 两颗核都用 -device loader 直接装入，绕开 bootloader。HCPU 的向量表在
# exec-base（默认 PSRAM 0x60000000），和 -kernel 的落点一致。
if [ ! -x "$BUILD/qemu-system-arm" ]; then
    skip "二进制不存在"
elif ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "没有支持 -U 的 nc，发不了 cont/stop 给 monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "没有 python3，生成不了测试镜像"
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
    ('cmp0',rt) ('raw',hw) ('bx',) ('b',); 每个 ldr 取字面量池里的一项。"""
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

# ACPU: 只装代码，向量表由 HCPU 在 hold 和 release 之间写进 RAM6 起点。
# 这样"release 时 cpu_reset() 重读向量表"才真的被验到；若向量表也交给
# -device loader，开机复位会提前读到它，删掉 release 里的 cpu_reset() 测试
# 也照样过。代码从 0x20200200 开始；复位后先置就绪标志 1，再在 NVIC 打开
# IRQ 62 (EPIC)、IRQ 78 (mailbox) 和 IRQ 89 (EZIP)，然后自旋。三个 handler
# 各写一个魔数；IRQ 62 的 handler 把 EPIC EOF_IRQ 的状态位一起写 1 清，否则
# 电平中断一直重入。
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

# HCPU: 先打开自己的 IRQ 78，按 ResetACPU/ReleaseACPU 的顺序写 RSTR2。
# hold 之后、release 之前把 ACPU 的向量表写进 RAM6（SP、Reset、IRQ 62、
# IRQ 78、IRQ 89 五个入口），这样只有 release 时重新取向量，ACPU 才能跑到
# 0x20200200 的代码。之后轮询就绪标志，再触发 EPIC EOF、EZIP 完成和
# mailbox C3。
# ACPU 的 IRQ 78 handler 清掉 C3 后再用 C4 回一条，HCPU 的 IRQ 78 handler
# 写 0x4e 并清 C4——两个方向都经过真实 NVIC，就不只是 ISRPENDING 了。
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
        pass "ACPU 起跑，EPIC IRQ 62、EZIP IRQ 89 和 mailbox 两个方向都经过真实 NVIC"
    else
        fail "ACPU 没有跑完整：期望 1、IRQ 62 的 0x62、IRQ 78 的 0x78、回执 0x4e、EZIP 的 0x59"
        sed 's/^/         /' "$mon" | tail -6
        sed 's/^/         /' "$log" | tail -6
    fi
    rm -rf "$dir" "$log" "$mon"
fi
echo

# ------------------------------------------------------- 9. 真实板子固件
# 这一项才是真正的验收。
#
# 第 6、7 项只是结构性地读几个寄存器，模型写错了它们照样能过
# （peripherals.md §12.2 那个 DWT 映射错位的坑就骗过了它们全部）。只有这里
# ——SDK 原样构建的真实板子固件、一行不改——能证明整个 HAL 真的在模型上跑
# 起来了：时钟树、电源、RTC、MPI、音频、控制台，一路到 main() 和 RT-Thread
# 的 shell。
#
# 而且还要往提示符里敲命令 —— 这是唯一能验到 **接收** 通路的地方。控制台把
# uart1 按 DMA 模式打开（board.conf 的 CONFIG_BSP_UART1_RX_USING_DMA），字节
# 要经 USART 的 dma-rx 请求线、DMA 通道、再由 IDLE 中断反推长度，才能到 shell。
# 这条链上任何一环断了，提示符照样打得出来，只是敲什么都没反应。
#
# 两块板子跑同一个例程，差别只在链接地址：a128r16 把代码拷进 MPI1 PSRAM
# 执行（flash-base 默认 0x10000000），n16r8 直接在 MPI2 NOR 上 XIP
# （flash-base=0x12020000）。后者是 MPI1 PSRAM 与 MPI2 NOR 分离映射的实机验收，
# qtest 只能证明地址空间，证明不了 CPU 真的从那里取向量起跑。
#
# 固件用 scons 构建：
#   cd <SDK>/example/get-started/hello_world/rtt/project
#   scons --board=sf32lb52-lcd_a128r16_hcpu -j8
#   scons --board=sf32lb52-lcd_n16r8_hcpu -j8
boot_hello_fw() {
    local machine=$1 fw=$2 label=$3
    local fifo log qpid out missing

    if [ "$fw" = "-" ]; then
        skip "${label:+$label }按要求跳过"
        return
    elif [ ! -f "$fw" ]; then
        skip "${label:+$label }固件不存在，先用 scons 构建：$fw"
        return
    fi

    # 不带 -semihosting：固件必须走真实的 HAL UART 驱动，走我们的 USART 模型，
    # 输出经 chardev 到 stdout。带了 -semihosting 就等于绕开了要验的东西。
    #
    # 用 -serial stdio -monitor none 而不是 -nographic：后者是 mon:stdio，
    # 输入要先过 monitor 的 mux，敲进去的字符走的是另一条路。这里要验的正是
    # "-serial" 那条。
    #
    # 固件跑到 shell 就停在那儿等输入，永远不会自己退出，所以只能看着输出把它
    # 杀掉。不这么做的话这一项要白等满 60 秒——实测 3 秒就到底了。
    fifo=$(mktemp -u)
    log=$(mktemp)
    mkfifo "$fifo"

    # FIFO 读写都开着（<>）：O_RDWR 打开 FIFO 不阻塞，而且只要这个 fd 还在，
    # 写端就没全关。全关掉的话 QEMU 会从 stdin 读到 EOF、把串口关掉，之后
    # 再往里写就没人接了。
    exec 3<>"$fifo"
    timeout 60 "$BUILD/qemu-system-arm" -M "$machine" \
        -display none -serial stdio -monitor none \
        -kernel "$fw" < "$fifo" > "$log" 2>&1 &
    qpid=$!

    # 600 × 0.1s，和上面那个 timeout 对齐
    for _ in $(seq 1 600); do
        grep -q 'msh />' "$log" 2>/dev/null && break
        kill -0 "$qpid" 2>/dev/null || break   # QEMU 自己退了（出错）就别等了
        sleep 0.1
    done

    # 提示符出来后再敲命令，然后等 shell 的回应 —— 而不只是等命令被回显。
    # "RT-Thread shell commands:" 是 msh_help() 的第一行（finsh/msh.c）。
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

    # sed 去掉 RT-Thread 日志的 ANSI 颜色码（[32;22m...）
    out=$(sed 's/\x1b\[[0-9;]*m//g' "$log")
    rm -f "$log"

    missing=""
    echo "$out" | grep -q "Hello world"              || missing="$missing main()输出"
    echo "$out" | grep -q "msh />"                   || missing="$missing msh提示符"
    echo "$out" | grep -q "RT-Thread shell commands:" \
        || missing="$missing 敲 help 的回应（收通路没通）"
    if [ -z "$missing" ]; then
        pass "${label:+$label }启动到 main()，msh 提示符接受输入并回 help 的命令表"
    else
        fail "${label:+$label }没看到：$missing。最后几行："
        echo "$out" | tail -6 | sed 's/^/         /'
    fi
}

echo "[9] 真实板子固件（sf32lb52-lcd_a128r16 hello_world）"
REAL_FW=${SIFLI_REAL_FW:-/mnt/e/code2/SiFli-SDK/example/get-started/hello_world/rtt/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf}
boot_hello_fw sf32lb52x "$REAL_FW" ""
echo

echo "[9b] 真实板子固件（sf32lb52-lcd_n16r8 hello_world，代码在 MPI2 NOR）"
N16R8_FW=${SIFLI_N16R8_FW:-$HOME/code/sifli-sdk/example/get-started/hello_world/rtt/project/build_sf32lb52-lcd_n16r8_hcpu/main.elf}
boot_hello_fw "sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x800000" \
    "$N16R8_FW" "n16r8"
echo

# ---------------------------------------------------- 10. 真实板子固件：EZIP
# 第 9 项证明固件能跑起来，这一项证明它**跑出了正确结果**。
#
# example/hal/ezip 自带测试向量和期望资产：main() 依次跑 EZIP 私有格式（轮询）、
# EZIP 私有格式（中断）、LZ4、GZIP，每一条都把解出来的缓冲和期望资产整个
# memcmp 一遍，对了才打 "[EZIP]Output is correct."。四句都在，说明三条解码
# 路径（宿主工具 / LZ4 / GZIP）和两种完成握手（轮询读 INT_MASK；中断走
# INT_EN → IRQ 89 → 信号量）都在模型上跑对了。
#
# 这不是第 7 项能替代的：qtest 是自己拼一段位流喂进去，固件这边是**原样的
# SDK 资产、原样的 HAL 调用序列**，而且私有格式那条真的去 spawn 了 ezip_linux。
#
# 私有格式那两条要把工具路径传给机器属性，所以工具不在就整条跳过 —— 那一半
# 验不了，剩下的不值得单独跑。
#
# 固件最后 while(1) 不退出，看着输出把它杀掉。
#
# 构建：
#   cd <SDK>/example/hal/ezip/project
#   scons --board=sf32lb52-lcd_a128r16_hcpu -j8
echo "[10] 真实板子固件（sf32lb52-lcd_a128r16 ezip）"
EZIP_FW=${SIFLI_EZIP_FW:-/mnt/e/code2/SiFli-SDK/example/hal/ezip/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf}
EZIP_TOOL=${SIFLI_EZIP_TOOL:-/mnt/e/code2/SiFli-SDK/tools/png2ezip/ezip_linux}
if [ "$EZIP_FW" = "-" ]; then
    skip "按要求跳过"
elif [ ! -f "$EZIP_FW" ]; then
    skip "固件不存在，先用 scons 构建：$EZIP_FW"
elif [ ! -x "$EZIP_TOOL" ]; then
    skip "找不到宿主解码器 $EZIP_TOOL"
else
    fifo=$(mktemp -u)
    log=$(mktemp)
    mkfifo "$fifo"
    # 和第 9 项一样：让 stdin 那头一直是开着的，免得 chardev 在 EOF 上被摘掉。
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
        pass "私有格式/私有格式中断/LZ4/GZIP 四条解出来都与资产逐字节一致"
    else
        fail "通过 $ok/4 条，报错 $bad 条。最后几行："
        echo "$out" | tail -6 | sed 's/^/         /'
    fi
fi
echo

# ---------------------------------------------------- 11. 真实板子固件：EPIC
# 第 9 项证明固件能跑起来，第 10 项证明解压的解对了，这一项证明**画出来的像素
# 对了** —— 而且是 SDK 原样的例程、原样的 EPIC HAL 调用序列。
#
# example/hal/epic 的两级 alpha 混合（前景蓝 150x100 @(50,50)，背景红
# 150x100 @(100,100)，都 alpha=128，输出 250x200 到 390 像素宽的全屏 buffer），
# 三个 buffer 都在 PSRAM 里（L2_NON_RET_BSS_SECT → .RW_PSRAM_NON_RET）。
# 所以这一项同时验了：EPIC 的填充、图层定位、alpha 混合，以及 PSRAM 和
# EPIC 之间的那条通路（AHB_MEM 走 CPU 地址，图层 SRC 走 SBUS 别名）。
#
# 例程自己不查像素，只查 HAL 的返回值，所以这里把输出 buffer 读回来自己比。
# 采样点按区域挑：画布（黑）、只有前景（50% 的蓝）、只有背景（50% 的红）、
# 前景和背景重叠处（红压在蓝上，0x8008）。混出来的具体数值取决于模型怎么
# 取整，这几处不一样就说明图层位置或混合顺序错了。
#
# 固件最后 while(1) 不退出：等它打完 "EPIC blend succeeded"，从 monitor 把
# 机器停下来读内存，再 quit。
#
# 构建：
#   cd <SDK>/example/hal/epic/project
#   scons --board=sf32lb52-lcd_a128r16_hcpu -j8
echo "[11] 真实板子固件（sf32lb52-lcd_a128r16 epic）"
EPIC_FW=${SIFLI_EPIC_FW:-/mnt/e/code2/SiFli-SDK/example/hal/epic/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf}
ARM_NM=${SIFLI_ARM_NM:-arm-none-eabi-nm}
if [ "$EPIC_FW" = "-" ]; then
    skip "按要求跳过"
elif [ ! -f "$EPIC_FW" ]; then
    skip "固件不存在，先用 scons 构建：$EPIC_FW"
elif ! command -v "$ARM_NM" >/dev/null 2>&1; then
    skip "找不到 $ARM_NM —— 输出 buffer 的地址要从固件符号表里读"
else
    # 输出 buffer 的地址是链接期定的（__PSRAM_BASE），所以从符号表读，别写死。
    # 行宽来自板子的 LCD_HOR_RES_MAX=390（例程打印的 "LCD Info: Width=390"
    # 也是它），RGB565 所以一行 780 字节。
    buf2=$("$ARM_NM" "$EPIC_FW" 2>/dev/null | awk '$3 == "buffer2" {print $1}')
    ROW=780
    if [ -z "$buf2" ]; then
        fail "读不到 buffer2 的地址"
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

        # 停住机器再读内存。用 /1wx 按字读，所以采样点的 x 取偶数，一个字里
        # 两个像素都落在同一个区域，期望值就是同一个值写两遍。
        {
            printf 'stop\n'
            while read -r x y want what; do
                [ -n "$x" ] || continue
                printf 'xp /1wx 0x%08x\n' \
                       $(( 0x$buf2 + y * ROW + x * 2 ))
            done <<'EOF'
10  10  0x00000000 画布（左上角）
260 60  0x00000000 画布（右边）
74  74  0x00100010 只有前景 —— alpha 128 的蓝
198 74  0x00100010 只有前景（右边缘）
240 124 0x80008000 只有背景 —— alpha 128 的红
148 196 0x80008000 只有背景（下边缘）
150 124 0x80088008 前景与背景重叠处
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
            [ "$have" = "$want" ] || bad="$bad; $what 期望 $want 实际 ${have:-<读不到>}"
        done <<'EOF'
10  10  0x00000000 画布（左上角）
260 60  0x00000000 画布（右边）
74  74  0x00100010 只有前景 —— alpha 128 的蓝
198 74  0x00100010 只有前景（右边缘）
240 124 0x80008000 只有背景 —— alpha 128 的红
148 196 0x80008000 只有背景（下边缘）
150 124 0x80088008 前景与背景重叠处
EOF
        exec 5<&-

        if [ -z "$bad" ]; then
            pass "填充/图层定位/alpha 混合的 7 个采样点像素都对"
        else
            fail "混合结果不对：$bad。串口最后几行："
            sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -4 | sed 's/^/         /'
        fi
        rm -f "$ser"
    fi
fi
echo

# ------------------------------------------- 12. 真实板子固件：56x ramless
# 56x 板子的 RGB 屏没有 GRAM：LCDC 扫的是 SRAM 行缓冲，PTC1 按帧把它们从 PSRAM
# 的显存里重新填满，一次 draw 的完成信号来自 PTC1 中断而不是 LCDC 的 EOF
# （peripherals.md §9.6）。PTC 模型不报这一帧完成，固件的 draw_core() 就会
# lcd_timeout_error 然后断言。EPIC 的图层地址在 56x 上也不做 52x 的 SBUS 平移
# （§8.2），所以这一项同时钉住两处跨系列差异。
#
# 像素从 screendump 的 PPM 里取，不从 buffer2 读：屏上的像素只可能由
# sifli_lcdc_render_layer() 在 PTC 帧边界画进去，而 buffer2 里的值在 EPIC
# 混合完成时就有了，证明不了 draw 走通。
#
# 构建：
#   cd <SDK>/example/hal/epic/project
#   scons --board=sf32lb56-lcd_n16r12n1_hcpu -j8
echo "[12] 真实板子固件（sf32lb56-lcd_n16r12n1 epic + ramless DPI）"
EPIC56_FW=${SIFLI_EPIC56_FW:-$HOME/code/sifli-sdk/example/hal/epic/project/build_sf32lb56-lcd_n16r12n1_hcpu/main.elf}
if [ "$EPIC56_FW" = "-" ]; then
    skip "按要求跳过"
elif [ ! -f "$EPIC56_FW" ]; then
    skip "固件不存在，先用 scons 构建：$EPIC56_FW"
elif ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "没有支持 -U 的 nc，发不了 screendump 给 monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "没有 python3，解不了 PPM"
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

    # 截屏要等 PTC 把图层画进 LCDC 的影子显存。轮询到像素对上为止，不固定
    # sleep —— CI 慢机上第一帧可能还没到。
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
    print('没有截到图')
    sys.exit()
if raw[:2] != b'P6':
    print('不是 P6 PPM')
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
        print('PPM 头解析失败')
        sys.exit()
    tok.append(int(raw[i:j]))
    i = j
i += 1
w, h = tok[0], tok[1]

# 行距按 pixman 的 4 字节对齐，和 [8] 一样两个都试，以文件长度为准。
tight, aligned = w * 3, (w * 3 + 3) & ~3
if len(raw) - i == tight * h:
    pitch = tight
elif len(raw) - i == aligned * h:
    pitch = aligned
else:
    print('PPM 数据长度对不上')
    sys.exit()

def px(x, y):
    o = i + y * pitch + x * 3
    return tuple(raw[o:o + 3])

# 期望值从固件的 RGB565 常量推出，不是截屏抄回来的：5 位通道值 16 扩展到
# 8 位是 16*255/31≈132；alpha 128 混到黑底是 132*128/255≈66；重叠点是红底
# 上再混蓝，得 (132,0,66)。
checks = [
    (60, 60, (0, 0, 132), '只有前景（蓝 alpha 128）'),
    (120, 120, (132, 0, 66), '前景与背景重叠'),
    (220, 180, (132, 0, 0), '只有背景（红 alpha 128）'),
    (300, 300, (0, 0, 0), '画布'),
]
if (w, h) != (1024, 600):
    print('尺寸是 %dx%d，期望 1024x600' % (w, h))
else:
    for x, y, want, what in checks:
        have = px(x, y)
        if have != want:
            print('%s：(%d,%d) 是 %s，期望 %s' % (what, x, y, have, want))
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
        grep -q "$m" "$ser" 2>/dev/null || bad="$bad; 串口没看到 \"$m\""
    done
    if grep -qE 'draw_core timeout|lcd_timeout_error|Assertion failed|fatal error' \
            "$ser" 2>/dev/null; then
        bad="$bad; 串口出现 draw 超时/断言"
    fi

    if [ "$got" = pass ] && [ -z "$bad" ]; then
        pass "1024x600 DPI 帧画到屏上，EPIC 四个采样点颜色对"
    else
        fail "56x 帧不对：${got}${bad}"
        sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -4 | sed 's/^/         /'
    fi
    rm -f "$ser" "$log" "$ppm"
fi
echo

# ------------------------------------------- 13. 真实板子固件：56x tick 双路
# 56x 没有 52x 那套 HRC48/60 固定源：drv_common.c 只给 52x/57x 定义
# SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT，所以 tick 走 RCC 的两条路：
#   - BSP_PM_FREQ_SCALING 未定义：SysTick 数 HCLK，LOAD = HCLK/1000；
#   - 定义了：SysTick 数 tick clock（LXT/2 = 16 kHz），LOAD = 16。
# 固件对两条路的 RCC 配置不同，只跑一条会静默错另一条（52x 就是这样发现
# refclk 没接、帧循环快了 25 倍）。
#
# sf32lb56-lcd_n16r12n1 是 ramless LCD，SDK 的 drv_lcd.c 禁止
# BSP_USING_RAMLESS_LCD 和 BSP_PM_FREQ_SCALING 同时打开；而 BSP_USING_PM
# 打开后空闲线程会进 standby，模型还没实现 sleep/wake（PC 停在
# sifli_standby_handler，tick 冻住）。所以这里用 hello_world，并把
# tick 分支单独打开、不启用 PM 框架：验的是 tick clock 这条链，不是 PM 睡眠。
# 构建方法见 build-and-verify.md 的 56x tick 双路一节。
#
# 观测：从符号表取 rt_tick，墙钟 3 秒前后用 monitor 各读一次。1 kHz 下
# 差值约 3000；tick clock 接错（HCLK/16 = 15 MHz）或没接（0）都远在带外。
echo "[13] 真实板子固件（56x tick 双路：HCLK / FREQ_SCALING）"
TICK56_HCLK=${SIFLI_TICK56_FW_HCLK:-$HOME/build-sifli-fw/tick56-hclk/main.elf}
TICK56_REF=${SIFLI_TICK56_FW_REFCLK:-$HOME/build-sifli-fw/tick56-refclk/main.elf}
TICK_NM=${SIFLI_ARM_NM:-arm-none-eabi-nm}
if ! command -v "$TICK_NM" >/dev/null 2>&1; then
    skip "找不到 $TICK_NM —— rt_tick 的地址要从符号表里读"
else
    for pair in "HCLK:$TICK56_HCLK:0" "FREQ_SCALING:$TICK56_REF:1"; do
        name=${pair%%:*}
        rest=${pair#*:}
        elf=${rest%%:*}
        want_ref=${rest##*:}

        if [ ! -f "$elf" ]; then
            skip "$name 固件不存在：$elf（构建方法见 build-and-verify.md）"
            continue
        fi
        addr=$("$TICK_NM" "$elf" 2>/dev/null \
                   | awk '$3 == "rt_tick" {print $1}')
        if [ -z "$addr" ]; then
            fail "$name：符号表里没有 rt_tick"
            continue
        fi
        # hal_delay_us_timer 只在 FREQ_SCALING 且非固定源时定义，用它确认
        # 这份 ELF 真的编的是那一支，避免两路其实跑同一份配置。
        if "$TICK_NM" "$elf" 2>/dev/null | grep -q 'hal_delay_us_timer'; then
            have_ref=1
        else
            have_ref=0
        fi
        if [ "$want_ref" -ne "$have_ref" ]; then
            fail "$name：ELF 的 tick 分支和预期不符（FREQ_SCALING=$have_ref）"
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
            fail "$name：串口没到 msh 提示符"
            sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -3 | sed 's/^/         /'
            rm -f "$ser" "$mon"
            continue
        fi

        vals=$(sed 's/\x1b\[[0-9;]*m//g' "$mon" \
                   | grep -oE '^[0-9a-f]{8,}: 0x[0-9a-f]+' \
                   | awk '{print $2}' | tail -2)
        rm -f "$ser" "$mon"
        if [ "$(printf '%s\n' "$vals" | grep -c .)" -ne 2 ]; then
            fail "$name：读不到两次 rt_tick（${vals:-无}）"
            continue
        fi
        t0=$(printf '%s\n' "$vals" | sed -n 1p)
        t1=$(printf '%s\n' "$vals" | sed -n 2p)
        delta=$(( t1 - t0 ))
        if [ "$delta" -ge 2400 ] && [ "$delta" -le 3600 ]; then
            pass "$name：3 秒 $delta 拍（约 $((delta / 3)) Hz），tick 路径对"
        else
            fail "$name：3 秒只走了 $delta 拍（$t0 -> $t1），期望约 3000"
        fi
    done
fi
echo

# ---------------------------------------- 14. 真实板子固件：触控中断链
# 前三项真机固件都不碰触摸屏，触控那条链原本只有 qtest 在验 —— 而 qtest
# 恰恰验不到它最后一跳。
#
# 链是这样：FT6146 把中断脚拉低 → GPIO1 的 PA31 锁下降沿 → NVIC 第 84 号线
# （GPIO1_IRQn = 84，drivers/cmsis/sf32lb52x/register.h:120）→ CPU 取异常
# 100（NVIC_FIRST_IRQ 16 + 84）→ 驱动 ISR 放信号量 → 触控线程读点 →
# rt_kprintf("Touch down [x,y]")。这一段的后半截（GPIO 的输出线、NVIC 的
# 接线、IRQ 号）在 qtest 里**结构上**看不到：qtest-touch.py 跑的是
# -accel qtest，用的是 accel/dummy-cpus.c 的假 vCPU，一条 guest 指令都不执行，
# 所以 NVIC 收没收到、CPU 取不取异常，它都无从观察。只有真固件跑真 CPU
# 才能把这一跳钉住。
#
# 断言就是串口那行日志。IRQ 号写错、sysbus_connect_irq 断掉、GPIO 的
# qemu_set_irq 不驱动，现象都是中断永远不来、这行永远不出现 —— 而固件其余
# 部分照跑（LCD 刷新、__main loop__ 都在），所以不看这一行是发现不了的。
#
# 例程：example/rt_driver（README 说是"屏幕模组调试程序"），main() 起一个
# 触控线程，rt_device_set_rx_indicate 挂回调、rt_sem_take 等中断，收到就打印。
# 构建：
#   cd <SDK>/example/rt_driver/project
#   scons --board=sf32lb52-lcd_a128r16_hcpu -j8
#
# 触摸从 monitor 的 qom-set 注入（touch-x/touch-y/touch-down 是 ft6146 上
# touch_panel_init 装的普通属性）。注入要等 tp_init 把中断脚挂上：
# rt_touch_irq_pin_attach 在读完 ID 之后才调，所以等 "ft6146 id_L=" 这行。
# 默认固件沿用 [9]–[11] 的 /mnt/e 树（这台机器上唯一带预编 main.elf 的）；
# 用 ~/code/sifli-sdk 时要先 scons，并把 SIFLI_RTDRV_FW 指过去。
echo "[14] 真实板子固件（sf32lb52-lcd_a128r16 rt_driver：触控中断链）"
RTDRV_FW=${SIFLI_RTDRV_FW:-/mnt/e/code2/SiFli-SDK/example/rt_driver/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf}
if [ "$RTDRV_FW" = "-" ]; then
    skip "按要求跳过"
elif [ ! -f "$RTDRV_FW" ]; then
    skip "固件不存在，先用 scons 构建：$RTDRV_FW"
else
    ser=$(mktemp)
    mon=$(mktemp)
    fifo=$(mktemp -u)
    mkfifo "$fifo"

    # 触控芯片是板子的事，machine 不建它 —— 那一行 -device 就是板级接线：
    # 挂在 i2c1 上，中断接 GPIO1 的 PA31。和 [7] 里 qtest-touch.py 用的是同一条。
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

    # 只有见到 attach 之前的那行日志才注入：IRQ 引脚是在 id_L 之后才接上
    # 的，提前把线拉低会让边沿丢在 PA31 配好之前，看起来像"中断没来"。
    if [ "$seen_id" -eq 1 ]; then
        # attach 紧跟在那行日志后面，留一点余量再注入，免得赶在它前面
        sleep 1

        # 先给坐标再按下：坐标只在按下时随寄存器一起发布。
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

    # 坐标也一起断言：只认 "有触摸" 的话，寄存器里报的是别的点也照样过。
    if [ "$seen_id" -ne 1 ]; then
        fail "等不到 'ft6146 id_L='，没有注入（链路可能还没初始化完）。串口最后几行："
        echo "$out" | tail -6 | sed 's/^/         /'
    elif echo "$out" | grep -q 'Touch down \[120,200\]'; then
        pass "注入的按下经 GPIO1 PA31 → NVIC 84 → ISR → 信号量报出了坐标"
    elif ! echo "$out" | grep -q 'touch_re: Opened'; then
        fail "触控设备没打开，固件可能没起来。串口最后几行："
        echo "$out" | tail -6 | sed 's/^/         /'
    else
        fail "触控设备开了，但中断没来（没看到 'Touch down [120,200]'）。串口最后几行："
        echo "$out" | tail -6 | sed 's/^/         /'
    fi
fi
echo

# ------------------------------------- 15/16. 真实板子固件：57x / 58x EPIC
# 两块验收板的屏都是 QSPI 的 CO5300（390x450），所以带 -device sifli-lcd-panel，
# 走 LCDC 的命令/帧路径而不是 56x 的 ramless。启动路径各有一块 52x/56x 不需要
# 的模型（peripherals.md §12.8）：57x 先做 BT_MAC 的 RC 标定、EFUSEC 的 PKGID
# 和 MPI 的 OPSRAM 校准；58x 从 PSRAM1 取向量，并把 RETM 的 veneer 拷进去。
# 缺任何一块，串口都会出现断言或停在半路，到不了 "draw_rect_async called"。
#
# 像素从 buffer2 的符号地址读，和 [11] 同一套采样点：例程把同一块 390x450 的
# 输出铺给 LCD，EPIC 混合结果先落在 buffer2；57x 的 buffer2 在 PSRAM1，
# 58x 的在 PSRAM2（都是链接期定的，从符号表读）。
epic_qspi_series() {
    local machine=$1 fw=$2 label=$3
    local buf2 row=780 ser monout fifo qpid got bad x y want what have_val
    local -a have

    buf2=$("$ARM_NM" "$fw" 2>/dev/null | awk '$3 == "buffer2" {print $1}')
    if [ -z "$buf2" ]; then
        fail "$label：读不到 buffer2 的地址"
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
10  10  0x00000000 画布（左上角）
260 60  0x00000000 画布（右边）
74  74  0x00100010 只有前景 —— alpha 128 的蓝
198 74  0x00100010 只有前景（右边缘）
240 124 0x80008000 只有背景 —— alpha 128 的红
148 196 0x80008000 只有背景（下边缘）
150 124 0x80088008 前景与背景重叠处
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
        grep -qF "$m" "$ser" 2>/dev/null || bad="$bad; 串口没看到 \"$m\""
    done
    if grep -qE 'Assertion failed|HAL_AssertFailed|fatal error|hard fault' \
            "$ser" 2>/dev/null; then
        bad="$bad; 串口出现断言/异常"
    fi

    if [ -n "$bad" ]; then
        fail "$label 启动不对：$bad。串口最后几行："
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
            bad="$bad; $what 期望 $want 实际 ${have_val:-<读不到>}"
        i=$((i + 1))
    done <<'EOF'
10  10  0x00000000 画布（左上角）
260 60  0x00000000 画布（右边）
74  74  0x00100010 只有前景 —— alpha 128 的蓝
198 74  0x00100010 只有前景（右边缘）
240 124 0x80008000 只有背景 —— alpha 128 的红
148 196 0x80008000 只有背景（下边缘）
150 124 0x80088008 前景与背景重叠处
EOF

    if [ -z "$bad" ]; then
        pass "$label：启动、认屏并画出 7 个采样点"
    else
        fail "$label 混合结果不对：$bad。串口最后几行："
        sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -4 | sed 's/^/         /'
    fi
    rm -f "$ser"
}

echo "[15] 真实板子固件（sf32lb57-dpi-hdk_n16r8_qspi epic）"
EPIC57_FW=${SIFLI_EPIC57_FW:-$HOME/code/sifli-sdk/example/hal/epic/project/build_sf32lb57-dpi-hdk_n16r8_qspi_hcpu/main.elf}
if [ "$EPIC57_FW" = "-" ]; then
    skip "按要求跳过"
elif [ ! -f "$EPIC57_FW" ]; then
    skip "固件不存在，先用 scons 构建：$EPIC57_FW"
elif ! command -v "$ARM_NM" >/dev/null 2>&1; then
    skip "找不到 $ARM_NM —— 输出 buffer 的地址要从固件符号表里读"
else
    epic_qspi_series sf32lb57x "$EPIC57_FW" "57x EPIC"
fi
echo

echo "[16] 真实板子固件（sf32lb58-lcd_n16r32n1_qspi epic）"
EPIC58_FW=${SIFLI_EPIC58_FW:-$HOME/code/sifli-sdk/example/hal/epic/project/build_sf32lb58-lcd_n16r32n1_qspi_hcpu/main.elf}
if [ "$EPIC58_FW" = "-" ]; then
    skip "按要求跳过"
elif [ ! -f "$EPIC58_FW" ]; then
    skip "固件不存在，先用 scons 构建：$EPIC58_FW"
elif ! command -v "$ARM_NM" >/dev/null 2>&1; then
    skip "找不到 $ARM_NM —— 输出 buffer 的地址要从固件符号表里读"
else
    epic_qspi_series sf32lb58x "$EPIC58_FW" "58x EPIC"
fi
echo

# --------------------------------- 17/18. 真实板子固件：57x EPD / 58x DSI
# 这两条显示接口和 QSPI/DPI 的区别在模型侧各有一处不可省的行为：
#   - EPD 的 EOF 不能同步产生（驱动在回调里重入 HAL、HAL 仍持锁），
#     所以帧完成由 1 ms 的虚拟定时器交付；
#   - DSI video 没有独立面板设备，宽度和高度从 DPI_IF_CONF4 的 HAW/VAH
#     取，而不是等 -device 报。
# EPD 也没有 QSPI 面板设备可挂：它的 ID 是驱动常量，几何来自 TCON，所以
# 第 17 项的命令行只有 machine 和 -kernel。两条都用 screendump 的像素验收：
# 寄存器回读在 qtest 里已经盖过，这里要证明真实固件的帧真的画到了屏上，
# 尺寸也来自固件写的那几个寄存器。
#
# 构建：
#   cd <SDK>/example/hal/epic/project
#   scons --board=sf32lb57-dpi-hdk_n16r8_epd_hcpu -j8
#   scons --board=sf32lb58-lcd_n16r32n1_dsi_hcpu -j8

# ppm_expect <ppm> <w> <h> <x,y,r,g,b,label>...
# 打印 pass，或第一处不符。行距按 pixman 的 4 字节对齐处理，同 [8]/[12]。
# 环境变量 PPM_MIN_NONBLACK 给出非黑像素下限（只数 != (0,0,0) 的可见像素）。
ppm_expect() {
    python3 - "$@" <<'PY'
import os, sys

path = sys.argv[1]
want_w, want_h = int(sys.argv[2]), int(sys.argv[3])
try:
    raw = open(path, 'rb').read()
except OSError:
    print('没有截到图')
    sys.exit()
if raw[:2] != b'P6':
    print('不是 P6 PPM')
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
        print('PPM 头解析失败')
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
    print('PPM 数据长度对不上')
    sys.exit()

if (w, h) != (want_w, want_h):
    print('尺寸是 %dx%d，期望 %dx%d' % (w, h, want_w, want_h))
    sys.exit()

def px(x, y):
    o = i + y * pitch + x * 3
    return tuple(raw[o:o + 3])

min_nb = os.environ.get('PPM_MIN_NONBLACK')
if min_nb is not None:
    n = sum(1 for yy in range(h) for xx in range(w) if px(xx, yy) != (0, 0, 0))
    if n < int(min_nb):
        print('非黑像素 %d，低于下限 %s' % (n, min_nb))
        sys.exit()

for spec in sys.argv[4:]:
    xs, ys, rs, gs, bs, what = spec.split(',', 5)
    x, y, want = int(xs), int(ys), (int(rs), int(gs), int(bs))
    have = px(x, y)
    if have != want:
        print('%s：(%d,%d) 是 %s，期望 %s' % (what, x, y, have, want))
        sys.exit()
print('pass')
PY
}

echo "[17] 真实板子固件（sf32lb57-dpi-hdk_n16r8_epd 墨水屏）"
EPD57_FW=${SIFLI_EPD57_FW:-$HOME/code/sifli-sdk/example/hal/epic/project/build_sf32lb57-dpi-hdk_n16r8_epd_hcpu/main.elf}
if [ "$EPD57_FW" = "-" ]; then
    skip "按要求跳过"
elif [ ! -f "$EPD57_FW" ]; then
    skip "固件不存在，先用 scons 构建：$EPD57_FW"
elif ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "没有支持 -U 的 nc，发不了 screendump 给 monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "没有 python3，解不了 PPM"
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

    # 32 帧波形刷新一帧接一帧，像素要等 EOF 定时器推到那一帧才出现，
    # 所以轮询到颜色对上为止，不固定 sleep。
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
            '10,10,0,0,0,画布（左上角）' \
            '260,60,0,0,0,画布（右边）' \
            '74,74,0,0,0,只有前景' \
            '240,124,33,32,33,只有背景 —— 4-bit 灰阶 2' \
            '148,196,33,32,33,只有背景（下边缘）' \
            '150,124,33,32,33,前景与背景重叠处' 2>&1)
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
        grep -qF "$m" "$ser" 2>/dev/null || bad="$bad; 串口没看到 \"$m\""
    done
    # Take 是 EPD 驱动的 EOF 回调在数波形帧：定时器没交付就不会有它，
    # 屏上也不会翻到下一帧。
    grep -q 'ISR: Take ' "$ser" 2>/dev/null || \
        bad="$bad; 串口没看到 EPD 的 \"ISR: Take\""
    if grep -qE 'Assertion failed|HAL_AssertFailed|fatal error|hard fault' \
            "$ser" 2>/dev/null; then
        bad="$bad; 串口出现断言/异常"
    fi

    if [ "$got" = pass ] && [ -z "$bad" ]; then
        pass "1032x758 墨水屏帧画到屏上，TCON 几何与灰阶采样点对"
    else
        fail "57x EPD 帧不对：${got}${bad}"
        sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -4 | sed 's/^/         /'
    fi
    rm -f "$ser" "$log" "$ppm"
fi
echo

echo "[18] 真实板子固件（sf32lb58-lcd_n16r32n1_dsi DSI 屏）"
DSI58_FW=${SIFLI_DSI58_FW:-$HOME/code/sifli-sdk/example/hal/epic/project/build_sf32lb58-lcd_n16r32n1_dsi_hcpu/main.elf}
if [ "$DSI58_FW" = "-" ]; then
    skip "按要求跳过"
elif [ ! -f "$DSI58_FW" ]; then
    skip "固件不存在，先用 scons 构建：$DSI58_FW"
elif ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "没有支持 -U 的 nc，发不了 screendump 给 monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "没有 python3，解不了 PPM"
else
    ser=$(mktemp)
    sock=$(mktemp -u)
    log=$(mktemp)
    ppm=$(mktemp -u).ppm

    # 不挂 -device sifli-lcd-panel：DSI 面板在 DSI 总线上，没有 QSPI 设备
    # 可挂；控制器要从 DPI_IF_CONF4 自己拿到 800x1280。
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
            '10,10,0,0,0,画布（左上角）' \
            '260,60,0,0,0,画布（右边）' \
            '74,74,0,0,132,只有前景 —— alpha 128 的蓝' \
            '198,74,0,0,132,只有前景（右边缘）' \
            '240,124,132,0,0,只有背景 —— alpha 128 的红' \
            '148,196,132,0,0,只有背景（下边缘）' \
            '150,124,132,0,66,前景与背景重叠处' 2>&1)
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
        grep -qF "$m" "$ser" 2>/dev/null || bad="$bad; 串口没看到 \"$m\""
    done
    if grep -qE 'Assertion failed|HAL_AssertFailed|fatal error|hard fault' \
            "$ser" 2>/dev/null; then
        bad="$bad; 串口出现断言/异常"
    fi

    if [ "$got" = pass ] && [ -z "$bad" ]; then
        pass "800x1280 DSI 帧画到屏上，DPI_IF_CONF4 几何与采样点颜色对"
    else
        fail "58x DSI 帧不对：${got}${bad}"
        sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -4 | sed 's/^/         /'
    fi
    rm -f "$ser" "$log" "$ppm"
fi
echo

# ---------------------------------------------------------------- 19. watch
echo "[19] 真实板子固件（lvgl/watch 四系列整机回归）"
# 四个构建都是板级默认配置、不改源码。SIFLI_WATCH*_FW 指主固件文件，传 "-"
# 跳过该系列；52x 的两块 flash2 图片取同目录。58x 用默认双核构建，ACPU 镜像
# 默认取构建目录的 acpu/output/acpu.bin，可用 SIFLI_WATCH58_ACPU_FW 覆盖。
WATCH52_FW=${SIFLI_WATCH52_FW:-$HOME/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb52-lcd_n16r8_hcpu/output/main.app.bin}
WATCH56_FW=${SIFLI_WATCH56_FW:-$HOME/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb56-lcd_n16r12n1_hcpu/output/main.bin}
WATCH57_FW=${SIFLI_WATCH57_FW:-$HOME/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb57-dpi-hdk_n16r8_qspi_hcpu/main.elf}
WATCH58_FW=${SIFLI_WATCH58_FW:-$HOME/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb58-lcd_n16r32n1_qspi_hcpu/output/main.bin}
WATCH58_ACPU=${SIFLI_WATCH58_ACPU_FW:-}
if [ -z "$WATCH58_ACPU" ] && [ "$WATCH58_FW" != "-" ]; then
    WATCH58_ACPU=$(dirname "$(dirname "$WATCH58_FW")")/acpu/output/acpu.bin
fi
WATCH_EZIP=${SIFLI_EZIP_TOOL:-$HOME/code/sifli-sdk/tools/png2ezip/ezip_linux}
# 旧环境可能只有 /mnt/e 的 SDK，[10] 的默认值仍指向那里。
if [ ! -x "$WATCH_EZIP" ] && [ -x "$EZIP_TOOL" ]; then
    WATCH_EZIP=$EZIP_TOOL
fi

# watch_run <系列> <宽> <高> <非黑下限> <QEMU 参数...> :: <x,y,r,g,b,标签...>
# 串口等到 Trans-anim finish，确认没有断言，再 screendump 查尺寸、非黑像素
# 数量和采样点。转场结束后的画面是静态的，采样点取在图标/文字的实心区域。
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
    # 让转场的最后一帧落地再截图；抓早了会差几个像素。
    sleep 1

    got=""
    if kill -0 "$qpid" 2>/dev/null; then
        # 慢机上 1 秒后仍可能抓到未刷完的帧；和 [12]/[17]/[18] 一样重试到对上。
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
        got="QEMU 提前退出"
    fi

    kill "$qpid" 2>/dev/null
    wait "$qpid" 2>/dev/null
    rm -f "$sock"

    bad=""
    grep -q 'Trans-anim finish' "$ser" 2>/dev/null ||
        bad="$bad; 串口没看到 \"Trans-anim finish\""
    if grep -qE 'Assertion failed|HAL_AssertFailed|fatal error|hard fault' \
            "$ser" 2>/dev/null; then
        bad="$bad; 串口出现断言/异常"
    fi

    if [ "$got" = pass ] && [ -z "$bad" ]; then
        pass "$tag：到 Trans-anim finish，${w}x${h} 画面尺寸、非黑像素和采样点对"
    else
        fail "$tag：${got}${bad}"
        sed 's/\x1b\[[0-9;]*m//g' "$ser" | tail -4 | sed 's/^/         /'
        sed 's/\x1b\[[0-9;]*m//g' "$log" | tail -4 | sed 's/^/         /'
    fi
    rm -f "$ser" "$log" "$ppm"
}

if ! command -v nc >/dev/null 2>&1 || ! nc -h 2>&1 | grep -q -- '-U'; then
    skip "没有支持 -U 的 nc，发不了 screendump 给 monitor"
elif ! command -v python3 >/dev/null 2>&1; then
    skip "没有 python3，解不了 PPM"
elif [ ! -x "$WATCH_EZIP" ]; then
    skip "找不到宿主解码器 $WATCH_EZIP"
else
    if [ "$WATCH52_FW" = "-" ]; then
        skip "52x 按要求跳过"
    elif [ ! -f "$WATCH52_FW" ] ||
         [ ! -f "$(dirname "$WATCH52_FW")/main.hcpu_flash2_img.bin" ] ||
         [ ! -f "$(dirname "$WATCH52_FW")/main.hcpu_flash2_font.bin" ]; then
        skip "52x watch 固件不存在，先用 scons 构建：$WATCH52_FW"
    else
        d=$(dirname "$WATCH52_FW")
        watch_run 52x 390 450 55000 \
            -M "sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x800000,ezip-tool=$WATCH_EZIP" \
            -device sifli-lcd-panel \
            -device loader,file="$d/main.hcpu_flash2_img.bin",addr=0x12320000 \
            -device loader,file="$d/main.hcpu_flash2_font.bin",addr=0x12420000 \
            -kernel "$WATCH52_FW" \
            :: \
            '0,0,0,0,0,黑色背景' \
            '170,40,33,32,33,灰色图层' \
            '290,40,82,85,82,灰色图层（右）' \
            '150,100,255,85,66,红色图标' \
            '310,120,16,16,16,深灰图标' \
            '350,120,115,117,115,中灰图标' \
            '186,198,255,255,255,白色大字' \
            '222,234,255,255,255,白色大字（下）'
    fi

    if [ "$WATCH56_FW" = "-" ]; then
        skip "56x 按要求跳过"
    elif [ ! -f "$WATCH56_FW" ]; then
        skip "56x watch 固件不存在：$WATCH56_FW"
    else
        watch_run 56x 1024 600 200000 \
            -M "sf32lb56x,psram-size=0xc00000,ezip-tool=$WATCH_EZIP" \
            -kernel "$WATCH56_FW" \
            :: \
            '0,0,0,0,0,黑色背景' \
            '204,210,123,125,123,灰色图层' \
            '498,198,255,255,255,白色图标' \
            '342,102,74,162,214,浅蓝图标' \
            '570,84,33,81,107,深蓝图标' \
            '930,258,90,125,33,绿色图标' \
            '600,168,123,81,8,棕色图标' \
            '354,168,255,162,24,橙色图标' \
            '696,246,16,65,123,深蓝图标（下）'
    fi

    if [ "$WATCH57_FW" = "-" ]; then
        skip "57x 按要求跳过"
    elif [ ! -f "$WATCH57_FW" ]; then
        skip "57x watch 固件不存在：$WATCH57_FW"
    else
        watch_run 57x 390 450 55000 \
            -M "sf32lb57x,ezip-tool=$WATCH_EZIP" \
            -device sifli-lcd-panel \
            -kernel "$WATCH57_FW" \
            :: \
            '0,0,0,0,0,黑色背景' \
            '170,40,33,32,33,灰色图层' \
            '290,40,82,85,82,灰色图层（右）' \
            '150,100,255,85,66,红色图标' \
            '310,120,16,16,16,深灰图标' \
            '350,120,115,117,115,中灰图标' \
            '186,198,255,255,255,白色大字' \
            '222,234,255,255,255,白色大字（下）'
    fi

    if [ "$WATCH58_FW" = "-" ]; then
        skip "58x 按要求跳过"
    elif [ ! -f "$WATCH58_FW" ] || [ ! -f "$WATCH58_ACPU" ]; then
        skip "58x watch 固件或 ACPU 镜像不存在：$WATCH58_FW / $WATCH58_ACPU"
    else
        watch_run 58x 390 450 55000 \
            -M "sf32lb58x,ezip-tool=$WATCH_EZIP" \
            -device sifli-lcd-panel \
            -device loader,file="$WATCH58_ACPU",addr=0x20200000 \
            -kernel "$WATCH58_FW" \
            :: \
            '0,0,0,0,0,黑色背景' \
            '170,40,33,32,33,灰色图层' \
            '290,40,82,85,82,灰色图层（右）' \
            '150,100,255,85,66,红色图标' \
            '310,120,16,16,16,深灰图标' \
            '350,120,115,117,115,中灰图标' \
            '186,198,255,255,255,白色大字' \
            '222,234,255,255,255,白色大字（下）'
    fi
fi
echo
# ------------------------------------------------------------------- 结果
if [ "$FAILED" -eq 0 ]; then
    echo "全部通过。"
    exit 0
else
    echo "有 $FAILED 项失败。"
    exit 1
fi
