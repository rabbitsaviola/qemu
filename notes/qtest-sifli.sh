#!/bin/bash
#
# 用 qtest 验证外设模型的**写路径**。verify-sifli.sh 的第 7 项只能读，
# 这里补上写。
#
# 为什么用 qtest 而不是 -device loader：loader 的写在设备 reset **之前**，
# 寄存器会被复位冲掉。qtest 的 writel/readl 走 address_space_write/read，
# 和外设 MMIO 是同一条路，而且在机器建好、复位完成之后。
#
# 重点验 RCC 的使能别名 —— 这是 regbank 里最绕的一处：
#   HAL 写 ESR 置位、写 ECR 清位，但读的是 ENR
#   （bf0_hal_rcc.c:1959 / :1998 / :2037）
# 纯表表达不了这种跨寄存器关系，靠 write_hook 实现。
#
# DMA 那一段除了寄存器回读，还跑一次真的 memory-to-memory 搬运：DMA 的
# 请求线是外设驱动的，qtest 里没有外设，只有 MEM2MEM 这种"置 EN 就跑"的
# 通道能在没有请求的情况下证明 address_space 那两下真的搬了字节。
#
# [13]–[16] 是时基那几件（SysTick / tick clock / GTIMR / DWT），要推时钟，
# 所以单独走 run_clock()（多一个 -accel qtest），见那里的注释。
#
# [17] 是触控链（I2C → FT6146 → GPIO1 → NVIC）：寄存器用 qtest 敲，
# 手指只能从 QMP 的 qom-set 注入，两个协议要交错，所以拆到 qtest-touch.py。
#
# [18] 是两代 EPIC 的对照：同一个 CFG 值要在 52x 和 56x 下解出不同结果，
# 所以它自己起两台机器，故意不走上面那个绑死 sf32lb52x 的 run()。
#
# [19]/[20] 是 56x 的 ramless 帧完成与 DPI 帧入口；[57-*]/[58-*] 是 57x 和
# 58x 各自的检查。
#
# 检查按 machine 分组：qtest_52x / qtest_cross / qtest_56x / qtest_52x_ext /
# qtest_57x / qtest_58x。qtest_cross 是 52x 与 56x 的 EPIC 对照，选这两个
# 系列时都会跑。默认跑全部，也可以只跑一个系列：
#
# 用法：bash notes/qtest-sifli.sh [52x|56x|57x|58x|all]
#
# 环境变量可覆盖：
#   SIFLI_QEMU_BUILD  构建目录（默认 ~/build-sifli）

set -u

BUILD=${SIFLI_QEMU_BUILD:-$HOME/build-sifli}
QEMU=$BUILD/qemu-system-arm
FAILED=0

# 会话收尾见 qtest_run()：按应答条数判断跑完就杀进程。这两个值只是挂死兜底
# （模型死循环时永远等不到应答）。EZIP 那几段要起 SDK 的 ezip_linux，资产和
# 工具在 /mnt/e 上时启动偶尔慢，兜底放宽到 30 秒。可用环境变量覆盖。
QTEST_TIMEOUT=${SIFLI_QTEST_TIMEOUT:-1}
QTEST_TOOL_TIMEOUT=${SIFLI_QTEST_TOOL_TIMEOUT:-30}

[ -x "$QEMU" ] || { echo "找不到 $QEMU，先跑 notes/build-sifli.sh"; exit 1; }

# -accel qtest 是关键，不是省事：这台机器不带 -kernel，CPU 从全零 ROM 起跑，
# 几毫秒就撞进 HardFault，QEMU 当成致命错直接 abort。命令流和这次 abort 谁先
# 到主循环看主机调度——输的那次整段输出在被人读走之前就没了，check 报出来是
# "实际 <无>"，现场什么都不剩（LCDC 的帧路径就是这么在 verify-sifli.sh 里挂
# 掉、单独跑却次次通过的）。-accel qtest 下根本没有 vCPU 线程可崩，这一段
# 又全是 MMIO 访问，不跑 CPU 结果不变。verify-sifli.sh 第 6 项的 GTIMR 也是
# 同一个原因用了它。
# qtest 不认 quit，命令跑完后进程也不会退出。脚本知道每发一条命令就收到一条
# 以 "OK" 开头的应答，收齐后立即杀掉进程，无需固定等待。tmo（秒）只是兜底：
# 模型死循环时读命令永远没有应答，别让整轮卡死。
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

    # 启动和应答各给一份 tmo：冷启动慢不该吃掉模型应答的时间，死循环仍由
    # 启动那一份兜住；收到第一条 OK 时重置一次。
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

    # SIGTERM 在带 ezip-tool 的会话上要 25 秒才退（QEMU 主循环在等设备线程），
    # 会把整轮拖慢；输出走 write(2)，SIGKILL 不会丢已经写出的应答。
    kill -9 "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    tr -d '\r' < "$out"
    rm -f "$out"
}

run() {
    # 不合并 stderr：那里的 [R ...]/[S ...] 是 qtest 的 trace，会打乱取值顺序
    printf '%s\n' "$@" \
        | qtest_run "$QTEST_TIMEOUT" sf32lb52x -display none -accel qtest \
              -serial none
}

# 面板是 -device 加进来的，所以要单独起一次机器。设备在 machine init 之后
# 才建，面板 realize 时把自己反向注册给 LCDC 的 QSPI 总线。
run_panel() {
    printf '%s\n' "$@" \
        | qtest_run "$QTEST_TIMEOUT" sf32lb52x -display none -accel qtest \
              -serial none -device sifli-lcd-panel
}

# 要用 clock_step 推时基的那几项走这一条，必须显式 -accel qtest。
# 这台机器没有 -kernel，CPU 从全零 ROM 起跑，resume 后几毫秒就撞进 HardFault
# 把 QEMU 打死；monitor 那几条命令什么时候被处理又取决于主机调度，读第二次
# 就没了。`-accel qtest` 不跑 CPU（accel/qtest/qtest.c 的 create_vcpu_thread
# 是空实现，虚拟时钟就是它自己那个计数器），clock_step 只推计数器，读多少
# 遍都准。
#
# 收尾由 qtest_run 按应答条数负责；会话别起太多。
run_clock() {
    printf '%s\n' "$@" \
        | qtest_run "$QTEST_TIMEOUT" sf32lb52x -display none \
              -serial none -accel qtest
}

# [19] 用：56x 的 ramless 帧完成同样要推时钟，但 machine 和寄存器都不同。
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
        printf '  [FAIL] %-40s 期望 %s，实际 %s\n' "$what" "$want" "${got:-<无>}"
        FAILED=$((FAILED + 1))
    fi
}

# check 的按位版：want 是掩码，expected 是掩码下的期望值。NVIC 的 ICSR 里
# 还夹着 VECTPENDING 等字段，整体比较会被它们带偏。
check_mask() {
    i=$((i + 1))
    local mask=$1 want=$2 what=$3 got
    got=$(echo "$vals" | sed -n "${i}p" | sed 's/^OK //')
    if [ -n "$got" ] && [ $((got & mask)) -eq $((want)) ]; then
        printf '  [PASS] %-40s = %s\n' "$what" "$got"
    else
        printf '  [FAIL] %-40s 期望掩码 %s 下为 %s，实际 %s\n' \
            "$what" "$mask" "$want" "${got:-<无>}"
        FAILED=$((FAILED + 1))
    fi
}

# check 的容差版，给定时器用：读 CVR 的时刻和拍边界不一定对齐，窗口里少
# 一拍或多一拍都正常（窗口越短越明显）。want 是期望拍数，tol 是允许的偏差。
check_near() {
    i=$((i + 1))
    local want=$1 tol=$2 what=$3 got
    got=$(echo "$vals" | sed -n "${i}p" | sed 's/^OK //')
    if [ -n "$got" ] && [ $((got)) -ge $((want - tol)) ] \
                   && [ $((got)) -le $((want + tol)) ]; then
        printf '  [PASS] %-40s = %s\n' "$what" "$got"
    else
        printf '  [FAIL] %-40s 期望 %s±%s，实际 %s\n' \
            "$what" "$want" "$tol" "${got:-<无>}"
        FAILED=$((FAILED + 1))
    fi
}

# 取这一轮里第 n 个读命令的返回值（十进制）。读不到当 0，由 check 去报。
rd() {
    local x
    x=$(echo "$vals" | sed -n "${1}p" | sed 's/^OK //')
    echo $(( ${x:-0} ))
}

# 下面每个函数是一个芯片系列的检查。默认全跑；选单个系列时只跑它的那组
# （qtest_cross 是 52x/56x 的 EPIC 对照，两个系列都跑）。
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
    echo "拿不到 qtest 输出"
    exit 1
fi

# 只取读命令的返回（写命令只回一个 "OK"）。qtest 回的是 64 位十六进制。
vals=$(echo "$out" | grep '^OK 0x')
i=0

echo "qtest 写路径验证（$QEMU）"
echo
echo "[1] RCC 使能别名：ESR 置位 / ECR 清位，读 ENR"
check 0x10 "ESR1 写 bit4 后读 ENR1"
check 0x0  "ECR1 写 bit4 后读 ENR1"
check 0x3c "ESR2 写 0x3c 后读 ENR2"
check 0x38 "ECR2 写 bit2 后读 ENR2"

echo
echo "[2] 普通寄存器"
check 0x3        "CSR 整字读写"
check 0xc0000026 "HRCCAL1 存写入值，bit31 强制置位"

echo
echo "[3] 写 A 清 B：HPSYS_AON.WCR 清 WSR"
# WSR 是普通存储，所以可以先把它写满，再用 WCR 清掉一部分 —— 这样
# 清的是"另一个寄存器"这件事就可见了。HAL_PMU_CheckBootMode() 正是
# 读 WSR 再写回 WCR（bf0_hal_pmu.c:364-370）。
check 0xffffffff "先直接写 WSR（它是普通存储）"
check 0xfffffff0 "WCR 写 0xf 后，WSR 低 4 位被清"
check 0x0        "WCR 自身只写，读回 0"

echo
echo "[4] DMA：CSELR 请求号字段布局"
# C 字段 6 bit，通道 n 在 (n-1)%4 那个字节里（dmac.h DMAC_CSELR1_C1S_Pos）。
# HAL_DMA_Init 就是按这个布局写的（bf0_hal_dma.c），写错了请求号就选不中
# 通道，串口收字节会静默地没人搬。
check 0x50000    "CSELR2 通道 7 写 5（bit23:16）"
check 0x4000000  "CSELR1 通道 4 写 4（bit31:24）"

echo
echo "[5] DMA：通道寄存器"
check 0x40       "CNDTR1 写 64"
check 0x50084024 "CPAR1 写 USART1.RDR"
check 0x20000100 "CM0AR1 写内存地址"

echo
echo "[6] DMA：一次真的搬运（MEM2MEM，置 EN 就跑）"
# 源在 0x20000000，目的在 0x20000010，4 个字节，MINC|PINC。
check 0x04030201 "目的内存拿到源内存的内容"
check 0x0        "CNDTR1 减到 0"
check 0x20000004 "CPAR1 按 PINC 前进 4（PSIZE=byte）"
check 0x20000014 "CM0AR1 按 MINC 前进 4"
# HTIF 在还剩 NDT/2 时置（SVD：half NDT are transferred）——4 字节的第 2 个
# 字节搬完就置上了，所以是 7 不是 3。
check 0x7        "ISR 置 GIF1|TCIF1|HTIF1"
# CGIF 是整组的清位（SVD：各标志"write 1 to CTCIF or CGIF"清除）。
check 0x0        "IFCR 写 CGIF 后 ISR 清零"

echo
echo "[6b] DMA：CNDTR 为 0 时使能不搬"
# 56x 的 PTC 代码装载器就是先置 EN、由 PTC 程序稍后写 CNDTR；模型若在使能
# 时无条件搬一次，会把 CM0AR 提前推进 4 字节（peripherals.md §5.4）。这里用
# 通道 2 走同一套 MEM2MEM 配置，CNDTR 预置 0，看四个寄存器都没动。
check 0x11223344 "目的内存原样（零计数不搬）"
check 0x0        "CNDTR 保持 0"
check 0x20000300 "CM0AR 没被推进"
check 0x20000310 "CPAR 没被推进"

echo
echo "[7] EZIP：解压到 AHB"
# 12 个字节的明文 11 22 .. cc，raw deflate 之后 14 字节。走的是真实的解码路径：
# PARA 选 MOD_GZIP + 输出到 AHB，写 CTRL.START 就出结果。
#
# 注意喂进去的是**裸 deflate，没有 gzip 头也没有尾**。SDK 的资产就是这么
# 造的（`ezip -gzip <file> -length -noheader`，见 peripherals.md §6.2），
# 硬件也只认这个：给它一个完整的 gzip 流，它会把头当成压缩数据，直接解错。
check 0x44332211 "GZIP 前 4 字节"
check 0x88776655 "GZIP 次 4 字节"
check 0xccbbaa99 "GZIP 末 4 字节"
# DB_DATA1 是几何：START/END_POINT 给的是 col 0..3、row 0，所以 4x1。
# 位序是 row 在低半、col 在高半，写反了这里会是 2x3。
check 0x40001    "DB_DATA1 = 宽 4 高 1"
# DB_DATA2 是这次真正吃掉的输入字节数（deflate 流自己说自己到哪儿结束）。
check 0xe        "DB_DATA2 = 14（裸 deflate 流的长度）"
# HAL_EZIP_Decode 轮询的是 INT_MASK，不是 INT_STA，而且它从没碰过 INT_EN。
check 0x1        "INT_MASK 置 END"

echo
echo "[7b] EZIP：LZ4"
# 手工构造的裸 LZ4 块（前面 4 字节是块长，和 SDK 自己的 .dat 资产一致）：
#   80           token：8 个字面量，匹配长度码 0
#   01..08       8 个字面量
#   08 00        偏移 8
# 匹配长度码 0 即 4 字节，于是把前 8 个字节的头 4 个再吐一遍，共 12 字节。
check 0x04030201 "LZ4 前 4 字节（字面量）"
check 0x08070605 "LZ4 次 4 字节（字面量）"
check 0x04030201 "LZ4 末 4 字节（按偏移 8 回拷）"
check 0xf        "DB_DATA2 = 15（4 字节块长 + 11 字节块）"

echo
echo "[7c] EZIP：两个中断寄存器各自 W1C"
check 0x0        "INT_STA 写 1 清位"
# INT_MASK 是独立的一份，清 INT_STA 不该把它也清了 —— 轮询路径读的是它。
check 0x1        "清 INT_STA 之后 INT_MASK 还在"
check 0x0        "INT_MASK 自己写 1 也清得掉"

echo
echo "[7d] EZIP：坏块只报错，不动目标"
# 偏移 0xbb 指向还没解出来的地方，解码器必须拒绝而不是把内存读穿。
check 0x8        "INT_MASK 置 BTYPE_ERR"
check 0xdeadbeef "目标内存原样没动"

echo
echo "[7e] SBUS 别名：同一块内存挂两个地址"
# HAL 的 HCPU_MPI_SBUS_ADDR() 只把 MPI CBUS 地址抬 0x50000000。machine 不对
# 设备做反算，而是把每块 MPI 存储同时挂到 CBUS 和 SBUS 两个地址上：
#   - 52x 的 boot 存储（验收板是 MPI1 PSRAM）在 0x10000000 / 0x60000000；
#     `mpi1-psram=off` 换成 NOR flash 时，两个地址同样都挂。
#   - 56x 的 PSRAM（MPI1）在 0x10000000 / 0x60000000，CBUS 视图只有 MPI1
#     窗口的 4 MB；flash（MPI3）在 0x14000000 / 0x64000000。
# 所以 CPU 从两个地址读到同样的字节，EZIP 拿 SBUS 地址也直接读对。
#
# 这一段用自己的会话，而 [8] 起的读取仍在上面那条长 vals 链里，所以进出
# 这一段要把链上的位置存起来还回去。
saved_vals=$vals
saved_i=$i

# 52x 默认（mpi1-psram）：0x10000000 是 PSRAM 的 MPI1 CBUS 视图，
# 0x60000000 是同一块 PSRAM 的 SBUS 视图。-kernel 把流放进 CBUS 视图，
# CPU 从两个地址读到同一份，EZIP 从 SBUS 地址解。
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
check 0x76325413 "52x CPU 读 MPI1 PSRAM CBUS 0x10000000"
check 0x76325413 "52x CPU 读 MPI1 PSRAM SBUS 0x60000000"
check 0x44332211 "52x EZIP 用 SBUS 地址解 PSRAM：前 4 字节"
check 0x88776655 "52x EZIP 用 SBUS 地址解 PSRAM：次 4 字节"
check 0xccbbaa99 "52x EZIP 用 SBUS 地址解 PSRAM：末 4 字节"
check 0xdeadbeef "52x 写 CBUS，SBUS 地址立即可见"
check 0x5a5a5a5a "52x 0x60400000 的 PSRAM 读写正常"
check 0xcafef00d "52x PSRAM CBUS 视图覆盖到 16 MB（0x10fffffc）"
check 0 "52x PSRAM 的 CBUS 视图不越过 16 MB（0x11000000）"

# 52x NOR 模式（mpi1-psram=off）：同一个 CBUS 窗口改成只读 XIP，SBUS 别名
# 仍是它的另一个视图；PSRAM 是 0x60000000 下的另一块内存。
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
check 0x76325413 "52x NOR CPU 读 flash CBUS 0x10000000"
check 0x76325413 "52x NOR CPU 读 flash SBUS 0x60000000"
check 0x44332211 "52x NOR EZIP 解 flash：前 4 字节"
check 0x88776655 "52x NOR EZIP 解 flash：次 4 字节"
check 0xccbbaa99 "52x NOR EZIP 解 flash：末 4 字节"
check 0x76325413 "52x NOR 别名是只读的（写 0x60000000 被丢弃）"
check 0x5a5a5a5a "52x NOR 模式下 0x60400000 仍是 PSRAM"

# 52x MPI1 PSRAM + MPI2 NOR（n16r8 的布局）：代码分区在 MPI2 offset 0x20000，
# PSRAM 仍在 MPI1。flash-base 只挪 flash 窗口，MPI1 的 CBUS 视图固定在
# 0x10000000；-kernel 的裸镜像落在 flash-base，所以流从 0x12020000 读。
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
check 0x76325413 "52x+MPI2 NOR：代码分区 CBUS 0x12020000"
check 0x76325413 "52x+MPI2 NOR：代码分区 SBUS 0x62020000"
check 0x13572468 "52x+MPI2 NOR：0x10000000 是可写的 PSRAM CBUS 视图"
check 0xdeadbeef "52x+MPI2 NOR：写 PSRAM CBUS，SBUS 立即可见"
check 0x44332211 "52x+MPI2 NOR：EZIP 用 SBUS 地址解 flash：前 4 字节"
check 0x88776655 "52x+MPI2 NOR：EZIP 用 SBUS 地址解 flash：次 4 字节"
check 0xccbbaa99 "52x+MPI2 NOR：EZIP 用 SBUS 地址解 flash：末 4 字节"
check 0xcafef00d "52x+MPI2 NOR：PSRAM CBUS 视图覆盖到 8 MB（0x107ffffc）"
check 0x12020000 "52x+MPI2 NOR：VTOR 指向 flash-base"

# PSRAM 比 MPI1 窗口（32 MB）大时，CBUS 视图必须停在窗口末尾。写 PSRAM
# SBUS 的第 32 MB，0x12000000 必须读不到——否则别名会盖住 MPI2 窗口。
out7e=$(printf '%s\n' \
    'writel 0x62000000 0xdeadbeef' \
    'readl 0x62000000' \
    'readl 0x12000000' \
    | qtest_run "$QTEST_TIMEOUT" "sf32lb52x,psram-size=0x3000000" \
          -display none -serial none -accel qtest)
vals=$(echo "$out7e" | grep '^OK 0x')
i=0
check 0xdeadbeef "52x：PSRAM SBUS 第 32 MB 写得进（0x62000000）"
check 0          "52x：PSRAM CBUS 视图在 MPI1 窗口末尾截止（0x12000000）"

# 裸镜像的装载上限只由 flash 窗口决定。flash 落在 MPI1 之外时，PSRAM 再小也
# 不能截断它——用 MIN(flash-size, psram-size) 会把这份 1.5 MB 的镜像砍到 1 MB，
# 甚至拒绝装载。镜像在 0x140000 处放一个标记，读回地址是 flash-base+0x140000。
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
check 0x01234567 "52x+MPI2 NOR：裸镜像不受 PSRAM 大小截断"

vals=$saved_vals
i=$saved_i


echo
echo "[7f] EZIP：window-bytes 默认值"
# 整屏表盘的压缩流超过 64 KiB，读源上限默认提到 1 MiB。这条只能从设备属性
# 上读：qtest 协议看不到 QOM，所以另起一个 QMP 会话问（-accel qtest 是必须
# 的，否则没有 -kernel 的 CPU 会撞 HardFault 把进程打死）。
wb=$(printf '%s\n' \
        '{"execute":"qmp_capabilities"}' \
        '{"execute":"qom-get","arguments":{"path":"/machine/ezip","property":"window-bytes"}}' \
        '{"execute":"quit"}' \
    | timeout 10 "$QEMU" -M sf32lb52x -accel qtest -display none -serial none \
          -qmp stdio 2>/dev/null \
    | grep -o '"return": [0-9][0-9]*' | tail -1 | grep -o '[0-9]*$')
if [ "${wb:-}" = "1048576" ]; then
    printf '  [PASS] %-40s = %s\n' "window-bytes 默认 1 MiB" "$wb"
else
    printf '  [FAIL] %-40s 期望 1048576，实际 %s\n' \
        "window-bytes 默认值" "${wb:-<无>}"
    FAILED=$((FAILED + 1))
fi
echo
echo "[8] EPIC：不透明填充"
# HAL_EPIC_Fill 的 alpha==0xFF 那一路根本不配图层，只写 CANVAS_BG 和矩形，
# 所以这一段同时也在证明"没有图层也要画"。RGB888 输出，每像素 B,G,R。
check 0x33112233 "填充像素 0（B=33 G=22 R=11）"
check 0x22331122 "填充像素 1"
check 0x11       "填充像素 2 的首字节"
check 0x0        "STATUS 读回 0（作业在 START 那次写里做完）"
check 0x10000    "EOF_IRQ 置 STATUS 位"
# EPIC_WaitDone 在 52x 上会读它两次再写 0，所以它必须可读可写。
check 0x0        "PERF_CNT 可读"

echo
echo "[8b] EPIC：图层混合"
# 目标两个 RGB565 像素：白 0xFFFF、黑 0x0000，由 ALL_BLENDING_BYPASS 保住
# 不被 CANVAS_BG 冲掉；L0 两个纯红 0xF800，ALPHA_SEL + ALPHA=128 常量混合。
#   alpha = 128，out = (src*128 + dst*127 + 127) / 255
#   白底：R=(255*128+255*127+127)/255=255  G=B=(0+255*127+127)/255=127
#         -> 565 里 R=31 G=31 B=15 -> 0xFBEF
#   黑底：R=(255*128+0+127)/255=128        G=B=0
#         -> 565 里 R=16 -> 0x8000
check 0x8000fbef "白底混出 0xFBEF，黑底混出 0x8000"

echo
echo "[8c] EPIC：VL 图层的旋转与缩放"
# 这两段钉的是 VL 的变换单元，寄存器值都按 HAL 会算出来的样子摆，期望像素
# 手工可推。源图 2x2 RGB565 放在 0x20002000（行距 4 字节）：
#   (0,0)=0xF800 红  (1,0)=0x07E0 绿
#   (0,1)=0x001F 蓝  (1,1)=0xFFFF 白
# 画布清成 CANVAS_BG=0x80（B 通道），RGB565 里是 0x0010。
#
# 旋转：HAL 把输入角度（0.1 度）除以 10 再下发，90 度就是 ROT_DEG=90，并且
# 用 DEG_FORCE 送进 |sin|=1/|cos|=0（Q1.12，4096 和 0，见 §7.5 与文件头）。
# 源绕 pivot(2,2) 转 90 度、再平移，落在 TL(0,0) 起 5x5 的窗口里；反算
# src_x = ly-1、src_y = 3-lx。插值要完整的 2x2 采样足迹，2x2 的源只有
# (3,1) 这一个输出像素满足，其余保持 CANVAS_BG。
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
check 0x00100010 "旋转 90°：没被源盖住的地方留 CANVAS_BG"
check 0xf8000010 "旋转 90°：只有 (3,1) 有完整采样足迹，取到红"
check 0x00100010 "旋转 90°：足迹不全的像素不画"

# 缩放：2 倍放大。HAL 的输入是 1024=1.0 的定点，放大 2 倍写 512，换算到
# 寄存器是 512<<6 = 0x8000（16.16 的 0.5）。源不动，(init=0) 时反算
# src = (lx * 0x8000) >> 16 = lx/2，半像素处按双线性混相邻两格。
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
check 0x7c00f800 "放大 2×：半像素处红绿各半（(0,0) 红、(1,0) 混色）"
check 0x07e007e0 "放大 2×：源 (1,0) 绿铺成 (2,0)(3,0)"
check 0x841f001f "放大 2×：半像素处蓝白各半（(0,1) 蓝、(1,1) 混色）"
check 0xffffffff "放大 2×：源 (1,1) 白落到第 2 行后两个"

echo
echo "[8d] EPIC：内存图层的缩小（RGB565 源）"
# 钉的是 epic_draw_layer_transformed() 的缩小路径——[8c] 只钉了放大 2×，
# 内存路径的缩小在 qtest 里一直是空的。源 4x4 RGB565 放在 0x20002000，
# 行距 4 像素 = 8 字节（VL_CFG 的 width 字段就是这个**字节**数，见 [8c]），
# 画布 4x4，不覆盖的地方留 CANVAS_BG=0x0010：
#   row0 红 绿 蓝 白     row2 绿 蓝 白 红
#   row1 row3 是干扰行，缩小 2× 不该采到它们
# 缩小 2×：SCALE_RATIO = 0x20000（16.16 的 2.0），init = 0，反算
#   src = (0 + lx*0x20000) >> 16 = 2*lx，只采偶数下标，正好是四个角
#   (0,0)红 (2,0)蓝 (0,2)绿 (2,2)白，缩成 2x2 贴在 TL(0,0)。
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
check 0x001ff800 "缩小 2×：源 (0,0) 红 / (2,0) 蓝 -> 输出行 0"
check 0xffff07e0 "缩小 2×：源 (0,2) 绿 / (2,2) 白 -> 输出行 1"
check 0x00100010 "缩小 2×：输出行 2 在框外，留 CANVAS_BG"
check 0x00100010 "缩小 2×：输出行 3 在框外，留 CANVAS_BG"

echo
echo "[8e] EPIC：变换图层也吃遮罩"
# [8c] 的 2× 放大再来一遍，遮罩只留左列。VL 图层的遮罩使能位是 bit5，矩形
# 用的是**画布**坐标，所以被遮掉的右像素保留 CANVAS_BG（0x0010）；把变换
# 路径里的 mask 调用去掉，右像素会变回半像素混色 0x7c00。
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
check 0x0010f800 "变换路径的右像素被遮罩清成背景"

echo
echo "[8f] EPIC：缩放器的实机采样值"
# [8c]/[8d] 的期望是手推的；这里几条是拿真机截图抓下来的数（PR #1 的
# notes/qtest-epic-pixels.py 里的用例，那个脚本没带进本仓库），用来钉
# 双线性的舍入和旋转取样，不依赖模型自己的推导。画布 2x1 或 1x1，VL 源
# 在 0x20004000。
#   半像素：源红/黑两格，H=0.5，输出 0xf800/0x0078；
#   双轴：2x2 源 + 0.5/0.795 的起始相位，取到 0x7584；
#   8 位：起始相位只到 0x0fff，非旋转取 8 位权重得 0x6108（12 位给 0x8210）；
#   12 位：DEG_FORCE + 恒等旋转（cos=4096），取到 0xd9b5；
#   足迹：把起始相位推到 1.0，2x2 足迹出框，不画，保留 0xffff。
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
check 0x00f80078 "实机：半像素双线性"
check 0x7584     "实机：双轴 8 位权重舍入"
check 0x6108     "实机：非旋转取 8 位权重（12 位会给 0x8210）"
check 0xd9b5     "实机：旋转 12 位权重舍入"
check 0xffff     "实机：足迹出框不画"

echo
echo "[9] EZIP：私有格式（真的去跑 SDK 的 ezip_linux）"
# 这一节验的是模型和外部工具之间那段：把位流交给工具、把工具吐出来的
# 4 字节头解析成宽高、再把头后面那 7548 个像素放进 DST。
#
# 用 SDK 自己的示例资产：源是 2980 字节的位流，期望结果是 7548 = 68*37*3
# 字节的像素。比对整块内存，因为 readl 逐字读要 1887 次。
#
# 工具和资产都可能不在（比如只 checkout 了 qemu 这个仓库），那就跳过；
# 真正的验收在真机固件那一步，这里只是把工具调用单独钉死。
SDK=${SIFLI_SDK:-/mnt/e/code2/SiFli-SDK}
TOOL=$SDK/tools/png2ezip/ezip_linux
ASSET_SRC=$SDK/example/hal/ezip/assets/clock_mickey_shoe01_565A_s_ezip.dat
ASSET_PIX=$SDK/example/hal/ezip/assets/clock_mickey_shoe01_565A.dat

strip_array() {
    sed 's,/\*.*\*/,,g; s,//.*,,' "$1" | grep -o '0x[0-9a-fA-F]\{2\}' \
        | tr -d '\n' | sed 's/0x//g'
}

if [ ! -x "$TOOL" ] || [ ! -r "$ASSET_SRC" ] || [ ! -r "$ASSET_PIX" ]; then
    echo "  [SKIP] 缺 $TOOL 或 SDK 资产，设 SIFLI_SDK 指向 SDK 根目录可打开"
else
    src_hex=$(strip_array "$ASSET_SRC")
    pix_hex=$(strip_array "$ASSET_PIX")
    src_len=$(( ${#src_hex} / 2 ))
    pix_len=$(( ${#pix_hex} / 2 ))
    if [ "$src_len" -ne 2980 ] || [ "$pix_len" -ne 7548 ]; then
        echo "  [FAIL] 资产长度不对：源 $src_len，像素 $pix_len"
        FAILED=$((FAILED + 1))
    else
        # 源放 0x20004000，结果放 0x20005000。
        out9=$(printf '%s\n' \
                "write 0x20004000 $src_len 0x$src_hex" \
                'writel 0x50006008 0x20005000' \
                'writel 0x50006004 0x20004000' \
                'writel 0x5000600c 0x00000001' \
                'writel 0x50006000 0x00000001' \
                "b64read 0x20005000 $pix_len" \
            | qtest_run "$QTEST_TOOL_TIMEOUT" "sf32lb52x,ezip-tool=$TOOL" \
                  -display none -serial none -accel qtest)
        # b64read 是这一轮里唯一带载荷的 OK（write/writel 只回 OK）。
        got=$(echo "$out9" | grep '^OK .' | tail -1 | sed 's/^OK //')
        if [ -z "$got" ]; then
            echo "  [FAIL] 拿不到 b64read 结果"
            FAILED=$((FAILED + 1))
        else
            got_sha=$(printf '%s' "$got" | base64 -d | sha1sum | cut -d' ' -f1)
            want_sha=$(printf '%s' "$pix_hex" | xxd -r -p | sha1sum \
                       | cut -d' ' -f1)
            if [ "$got_sha" = "$want_sha" ]; then
                printf '  [PASS] %-40s = %s\n' \
                    "私有格式 2980B -> 7548B 逐字节一致" "${got_sha:0:12}"
            else
                printf '  [FAIL] %-40s 期望 %s，实际 %s\n' \
                    "私有格式解码" "${want_sha:0:12}" "${got_sha:0:12}"
                FAILED=$((FAILED + 1))
            fi
        fi
    fi
fi

echo
echo "[9b] EZIP → EPIC：解码结果喂进 2D 流水线"
# 与 [9] 同一条私有格式路径，但 PARA.OUT_SEL 选 EPIC（bit0 = 0）：像素不落
# 内存，而是留在 EZIP 里等 EPIC 的 co-engine 来取。EPIC 侧由 COENG_CFG 指定
# 哪一层吃它：EZIP_EN(bit0) + EZIP_CH_SEL(bits[2:1])，而 CH_SEL = 0 是 VL
# （HAL 的 LayerIdx2CH，不是图层号）。VL_SRC 这时还是压缩流地址，绝不能被
# 当成像素读 —— 这正是模型要和内存取像素那条路分开的地方。
#
# 窗口取解码图第 10 行 x=28..31（START/END_POINT 里列在 bit31:16、行在
# bit15:0，即 START=0x001c000a、END=0x001f000a）。前两个像素 alpha=255，
# 输出应等于资产里的 565 原值 0xffc9/0xb4e6；后两个 alpha=248/243，输出是
# 按解码 alpha 混到黑底上的 0x0820/0x5aa2 —— 注意 x=31 那个：原值 0x62c3
# 混完是 0x5aa2，不混就是原色。HAL 给 EZIP 图层传的是 EPIC_LAYER_OPAQUE，
# CFG 里两个 alpha 位都不置，按普通图层的读法这会画成 0x62c3，所以这一格
# 钉的就是"co-engine 的像素带自己的 alpha"。
#
# 图层的 TL 是裁剪后源区的左上角，也就是窗口原点 (28,10)；帧从这里开始铺。
# 画布 32x11、VL 铺满，采样点 (28,10) 的字偏移是 (10*32+28)*2 = 696。
if [ ! -x "$TOOL" ] || [ ! -r "$ASSET_SRC" ]; then
    echo "  [SKIP] 缺 $TOOL 或 SDK 资产，设 SIFLI_SDK 指向 SDK 根目录可打开"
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
    # 四个读的返回：前两个不带遮罩，后两个把遮罩矩形收到 col 28..29，
    # col 30/31 落在矩形外，重画后应保持清过零。
    got0=$(echo "$out9b" | grep '^OK 0x' | tail -4 | sed -n '1p' | sed 's/^OK //')
    got1=$(echo "$out9b" | grep '^OK 0x' | tail -4 | sed -n '2p' | sed 's/^OK //')
    gotm0=$(echo "$out9b" | grep '^OK 0x' | tail -4 | sed -n '3p' | sed 's/^OK //')
    gotm1=$(echo "$out9b" | grep '^OK 0x' | tail -4 | sed -n '4p' | sed 's/^OK //')
    for pair in "0xb4e6ffc9:$got0:不透明像素按资产原值落位" \
                "0x5aa20820:$got1:半透明像素按解码 alpha 混到黑底" \
                "0xb4e6ffc9:$gotm0:遮罩内的像素照常落位" \
                "0x0:$gotm1:遮罩矩形外的像素不画"; do
        want=${pair%%:*}; rest=${pair#*:}; got=${rest%%:*}; what=${rest#*:}
        if [ -n "$got" ] && [ $((got)) -eq $((want)) ]; then
            printf '  [PASS] %-40s = %s\n' "$what" "$got"
        else
            printf '  [FAIL] %-40s 期望 %s，实际 %s\n' \
                "$what" "$want" "${got:-<无>}"
            FAILED=$((FAILED + 1))
        fi
    done
fi

echo
echo "[9c] EZIP：EPIC 输出下解不出来也必须报 END，不能报错误位"
# EPIC 的 co-engine 握手只认完成回调，而 HAL_EZIP_IRQHandler 只在 END 时调它
# （bf0_hal_ezip.c:530），错误位会让固件永远卡在 while (epic->coeng_state)
# （bf0_hal_epic.c:4688）。所以 EPIC 输出模式下模型必须记一笔、用 END 收尾；
# AHB 那条路照旧报错误位（[7d] 仍是 BTYPE_ERR）。
#
# 把 SRC_ADDR 指到一个读不了的地方，制造一次解码失败。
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
check 0x1 "INT_STA 报 END 而不是 BTYPE_ERR"
check 0x1 "INT_MASK 报 END 而不是 BTYPE_ERR"

echo
echo "[9d] EZIP → EPIC：co-engine 图层带缩放"
# 和 [9b] 同一条路，只是多写一条 SCALE_RATIO。HAL 允许缩放 co-engine 图层，
# 只拒旋转（bf0_hal_epic.c:6196-6204），缩放时 EPIC 照常被编程：像素来源换
# 了，反算不变，采样点从"SRC 里的 (sx,sy)"改成"帧内的 (sx-start_col,
# sy-start_row)"，落在帧外的不画。
#
# 窗口还是源图第 10 行 x=28..31 那 4 个像素，H=0x8000 表示一个源像素铺两个
# 输出像素。图层的 TL 是裁剪后源区左上角，所以放在 (56,10)，SCALE_INIT 把
# 源坐标偏回 28/10；反算 src = 28 + (x-56)/2：
#   x=56 -> 源 28 -> 帧[0] alpha=255 -> 0xffc9
#   x=58 -> 源 29 -> 帧[1] alpha=255 -> 0xb4e6
#   x=60 -> 源 30 -> 帧[2] alpha=248 -> 混到黑底 0x0820
#   x=62 -> 源 31 -> 帧[3] alpha=243 -> 混到黑底 0x5aa2
# 奇数 x 落在半像素上，双线性混相邻两格；这里只取整像素点，避免把插值
# 期望写死在这条链路上（内存图层的插值在 [8c] 里钉）。画布 64x11，读点
# (10*64+56)*2 = 1392 = 0x570。
if [ ! -x "$TOOL" ] || [ ! -r "$ASSET_SRC" ]; then
    echo "  [SKIP] 缺 $TOOL 或 SDK 资产，设 SIFLI_SDK 指向 SDK 根目录可打开"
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
    check 0xffc9 "源 28 落在 x=56"
    check 0xb4e6 "源 29 落在 x=58"
    check 0x0820 "源 30（alpha 248）落在 x=60"
    check 0x5aa2 "源 31（alpha 243）落在 x=62"
    check 0xffc9 "缩放路径的遮罩内像素照常落位"
    check 0x0 "缩放路径的遮罩外像素不画"
fi


echo
echo "[9e] EZIP 调色板流：co-engine 恢复调色板 alpha"
# 调色板流（类型 0x13）的颜色和 alpha 都在表里，索引流本身不带 alpha。厂商
# 工具的 RGB565 输出会把两者都舍掉，所以模型给 co-engine 走 RGB888，并把
# 调色板换成"灰度=alpha"再解一次取绿通道。位流取自 SDK 手表资产
# img_calendar（88x88，17 项 B,G,R,A 调色板），内嵌在这里是为了不依赖
# SDK 的生成目录。窗口取第 3 行、x=10..13，四项的 alpha 依次是 0/51/119/119。
# 第 1 项在运行前改成 (B=0,G=0,R=0xff, a=0x33)，这一格必须混成红色，
# 调色板通道顺序反了会变成蓝色；其余两项颜色 (255,254,254) 混成 0x73ae。
# 黑底上应得到 0x0000/0x3000/0x73ae/0x73ae；不恢复 alpha 则整行不透明白。
if [ ! -x "$TOOL" ]; then
    echo "  [SKIP] 缺 $TOOL，设 SIFLI_SDK 指向 SDK 根目录可打开"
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
        printf '  [FAIL] %-40s = %s\n' "调色板位流长度" "${#pal_hex}"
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
            printf '  [PASS] %-40s = %s\n' "调色板 alpha 与通道顺序" "$got"
        else
            printf '  [FAIL] %-40s 期望 0x00000030ae73ae73，实际 %s\n' \
                "调色板 alpha 与通道顺序" "${got:-<无>}"
            FAILED=$((FAILED + 1))
        fi
    fi
fi
echo
echo "[10] LCDC：命令路径（控制器问面板「你是谁」）"
# 这一串完全照抄 co5300.c 的 LCD_ReadID()：
#   LCD_ReadMode(true)        SPI_IF_CONF 分频
#   HAL_LCDC_SPI_Sequence(0)  SPI_CS_AUTO_DIS(bit27) 落沿 = 一次事务开始
#   SendSingleCmd(0x03000400, 4)
#                             SPI_IF_CONF.WR_LEN = 3（addr_len-1），
#                             LCD_WR = 命令字，LCD_SINGLE = WR_TRIG
#   HAL_LCDC_SPI_Sequence(1)  置回 bit27
#   SPI_IF_CONF ← RD_LEN=2 | SPI_RD_MODE，LCD_SINGLE = RD_TRIG
#   data = LCD_RD             面板此刻把 3 字节摆在总线上
# 注意命令字里的 0x03 不是长度：HAL_LCDC_ReadU32Reg 是宏，addr_len 恒为 4，
# 要读几个字节写在 SPI_IF_CONF.RD_LEN 里。寄存器号在 (cmd >> 8) & 0xffff。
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
check 0x331100 "读 LCD_RD 拿到 a128r16 的 CO5300 面板 ID"
check 0x0      "STATUS 恒不 busy（WaitBusy 不会超时）"
check 0x0      "LCD_SINGLE 恒不 busy（WAIT_LCDC_SINGLE_BUSY 同理）"
check 0x0      "读面板上不存在的寄存器 0x0A 回 0"

echo
echo "[11] LCDC：帧路径（COMMAND.START 就地出帧）"
# 2x1 的 RGB565 图案放在 SRAM 里，LAYER0_SRC 指过去。LAYER0_CONFIG.WIDTH
# 是**字节**行距（LayerUpdate 把 layer_1line_total_bytes 移进去），不是像素数。
# HAL 的顺序是先把 EOF 中断解除屏蔽，再 START。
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
# SETTING 里 EOF 已解除屏蔽，所以 STAT(bit0) 和 RAW(bit16) 一起置起来。
check 0x10001 "START 后 IRQ 置 EOF_STAT|EOF_RAW"
check 0x0     "写 1 清后 IRQ 读回 0"

echo
echo "[12] LCDC：忘了 -device sifli-lcd-panel 时不崩，只是读回 0"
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
check 0x0 "没有面板时读数路径回 0"

echo
echo "[13] SysTick：tick clock（refclk）速率"
# 这一项钉的是 hw/timer/armv7m_systick.c 里 **systick_cpuclk_update() 那个**
# return; —— 本树唯一改动的上游 QEMU 文件。SYST_CSR.CLKSOURCE=0 时 SysTick
# 数的是 refclk，这时改 CPU 时钟**不能**动到它的周期；丢了那个 return，末段
# 把 HCLK 切到 240 MHz 会把周期一起改掉，100 ms 读回 7222784 拍而不是
# 80000，check_near 直接 FAIL。
#
# 另一个 return;（systick_refclk_update() 里的）这一项盖不到：全程
# CLKSOURCE=0，refclk 变化时它本来就不短路，有没有那行行为一样。两个 return
# 的守卫条件正好互补（一个 `if (!(csr & CLKSOURCE))`、一个 `if (csr & ...)`），
# 所以得分处在两种 CLKSOURCE 下各钉一个 —— 那个由 [14] 的第二段负责。
#
# 量法：把 RVR 写满（24 位，100 ms 窗口内不会 wrap），读 CVR 记初值，
# clock_step 之后读 CVR 记末值，差值就是走过的拍数。
#   - **不要拿"写 CVR 清零"当取基准的办法**：systick_write() 的 case 0x8 确实
#     清计数，但 ptimer 带 NO_IMMEDIATE_RELOAD，重装要等下一拍，写完之后紧接
#     的那次读是 ~0 而不是 RVR；窗口跨过这次重装，差值就是错的。改用"先垫
#     一步"：开 ENABLE 之后第一次读还在重装前（读回 0），所以每段窗口前面先
#     推 10 ms，等它稳定下来。
#   - 读的时刻和拍边界不一定对齐，所以断言带几拍容差（check_near）。
#
# 复位：machine 给 refclk 接了源（systickclk），QEMU 那条"没有 refclk 就
# 强制 CLKSOURCE=1"的分支因此不生效，CSR 复位读回 0 —— 计数器是停的，
# 得自己写 ENABLE。此刻 refclk 就是 RCC 复位选中的 LXT 32768 Hz。
#
# 然后按固件的做法把它程序成 800 kHz（HRC48 / TICKDIV=60，见 §3.2），量一次；
# 再把 HCLK 切到 240 MHz（DLL1CR 的 EN + STG=9）量一次 —— 两次都必须是
# 800 kHz，这是 systick_cpuclk_update() 那个 return 管的事（refclk 那个见 [14]）。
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
# CVR 是往下数的，所以窗口 = 前一次读 - 后一次读。
csr=$(( $(rd 1) ))
lxt=$(( $(rd 2) - $(rd 3) ))
hrc=$(( $(rd 4) - $(rd 5) ))
dll=$(( $(rd 6) - $(rd 7) ))
vals=$(printf 'OK 0x%x\nOK 0x%x\nOK 0x%x\nOK 0x%x\n' "$csr" "$lxt" "$hrc" "$dll")
i=0
check 0x0 "复位 CSR：refclk 有源，计数器默认停着"
check_near 3276 4 "复位 tick（LXT 32768 Hz）：100 ms 走 3276 拍"
check_near 80000 5 "程序成 HRC48/60 后：100 ms 走 80000 拍"
check_near 80000 5 "HCLK 切到 240 MHz 后，refclk 不动：还是 80000"

echo
echo "[14] RCC → SysTick：CLKSOURCE 门控"
# [13] 只盖到了 systick_cpuclk_update() 那个 return;（它在 CLKSOURCE=0 下
# 全程有效）。这一项在 CLKSOURCE=1 下盖另一个，顺带把 RCC→sysclk 那条耦合
# 也钉住，而不是只证"CLKSOURCE 真的在选时钟"：
#   - 把 CSR 置 1（0x5 = ENABLE | CLKSOURCE）—— 立刻按 HCLK 走；复位的
#     sysclk 是 48 MHz（HXT48，[2] 那边量过 CSR），1 ms 正好 48000 拍。
#   - **在 CLKSOURCE=1 期间改 tick clock**（TICKDIV 60→30，800 kHz→1.6 MHz）。
#     这一改只走 refclk 那条回调，它必须因为 CLKSOURCE=1 而短路；丢了
#     systick_refclk_update() 里的 return;，周期会被改成 1.6 MHz，这一段
#     读回 1600 拍而不是 48000，直接 FAIL。
#   - **再在 CLKSOURCE=1 期间把 HCLK 切到 240 MHz**（DLL1CR 的 EN + STG=9，
#     同 [13]）。这一段要读到 240000 拍/ms，而不是复位那个 48000 —— 也就是
#     说它验的是 peripherals.md §3.1 那条耦合："RCC 算出来的 sysclk 真的喂
#     到了 SysTick"。RCC 钩子末尾那行 clock_update_hz(s->clk, …) 丢了、
#     sysclk 永远停在 48 MHz，[13] 和本项前面两段都不会红（它们要么
#     CLKSOURCE=0、要么只动 tick），只有这一段会读到 48000 而 FAIL。
#   - 最后把 CSR 切回 0x1，立刻回到 800 kHz。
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
check_near 48000 8    "CLKSOURCE=1：HCLK 48 MHz，1 ms 走 48000 拍"
check_near 48000 8    "CLKSOURCE=1 时把 tick 改成 1.6 MHz：cpuclk 路不动"
check_near 240000 12  "CLKSOURCE=1 时 HCLK 切到 240 MHz：1 ms 走 240000 拍"
check_near 800 4      "切回 CLKSOURCE=0：立刻回到 800 kHz"

echo
echo "[15] GTIMR：自由计数器，跟着 RTC_CR.LPCKSEL 变频"
# 这一段原在 verify-sifli.sh 第 6 项，搬到 qtest 里才进得了 CI（第 7 项会跑
# 本脚本，所以 verify 那边的覆盖没丢）。
#
# GTIMR 是自由计数器，不能按固定值查——只能看它动没动。HAL_GetTick() 就是
# 它折成毫秒的结果，除以 32768 还是除以 10 取决于 RTC_CR.LPCKSEL 选的是
# 晶振还是 RC（drv_common.c:342、:360）；冻住的话 SDK 里每个 HAL 等待循环
# 都不再超时，未建模的外设会变成死循环而不是干净的 HAL_TIMEOUT。rt_driver
# 的触摸初始化踩过这个坑（§3.3）。
#
# 频率不是常数：RTC_CR.LPCKSEL 置位是 32 kHz 晶振，清零是约 10 kHz 的 RC
# （复位默认清零），HAL_GetTick() 拿同一个位决定除 32768 还是除 10
# （drv_common.c:342、:360），所以两边必须一致。两次读和后面变频的读数共用
# 一次 qtest——多起一次就要多付一次进程启动和收尾的开销。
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
# 每个设置各走 1 秒，数这 1 秒里涨了多少；[6] 那类寄存器回读用不上它。
rc=$(( $(rd 2) - $(rd 1) ))
xt=$(( $(rd 4) - $(rd 3) ))
rc2=$(( $(rd 6) - $(rd 5) ))
vals=$(printf 'OK 0x%x\nOK 0x%x\nOK 0x%x\n' "$rc" "$xt" "$rc2")
i=0
check 10    "RC 下 1 ms 走 10 拍（计数器是活的）"
check 32768 "LPCKSEL=1：1 秒走 32768 拍（晶振）"
check 10000 "LPCKSEL=0：1 秒走 10000 拍（RC）"

echo
echo "[16] DWT：周期计数器在动"
# 本树新写的设备（hw/misc/armv7m_dwt.c，落在 0xe0001000）。固件的
# HAL_Delay_us_ 自旋在 DWT_CYCCNT 上，冻住就是死循环——而且 HAL_PreInit
# 在能打印任何东西之前就会调到它（§11.1）。弱检查：CTRL 能读写（证明那一页
# 是我们的，而不是被 armv7m 的 nvic-default 吞掉），清过 CYCCNT 之后推一次
# 时钟，计数器必须往前走。
#
# CYCCNT 是按**主机**墙钟现算的（设备文件头解释了为什么不用虚拟时钟），
# 所以这一推主要是让真实时间过去；clock_step 本身推不动它。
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
check 0x0 "DWT_CTRL 复位为 0"
check 0x1 "DWT_CTRL 可读写（0xe0001000 这一页是我们的）"
check 0x1 "清 CYCCNT 后推一次时钟，计数器在涨"

echo
echo "[17] 触控链：I2C 控制器 → FT6146 → GPIO1 → NVIC"
# 这一项要两个协议：寄存器用 qtest 敲，手指按下去只能从 QMP 的 qom-set 注入
# （qtest 没有 qom 命令），两个还要交错。写不成 bash，单独放在 qtest-touch.py。
TOUCH_PY=$(dirname "$0")/qtest-touch.py
if ! command -v python3 >/dev/null 2>&1; then
    echo "  [SKIP] 没有 python3"
elif [ ! -r "$TOUCH_PY" ]; then
    echo "  [SKIP] 找不到 $TOUCH_PY"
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
echo "[18] EPIC：两代 variant 的解码与图层集合"
# 同一个 CFG 值在两代下必须解出不同结果，这是钉住"两套 decode 没写反"的唯一办法。
# 56x 没有 A2 格式（EPIC_SUPPORT_A2 在该系列不存在），CFG.FORMAT 于是只有 3 bit
# 而不是 4，上面的字段整体下移一位：ACTIVE 在 56x 是 bit29、在 52x 是 bit30。
# 于是同一个 0x20020000 在 56x 下是"ACTIVE | 源行距 4"，在 52x 下 ACTIVE 根本没
# 置位，图层该被跳过。
#
# 顺带钉图层集合：56x 有 L1 和 L2，52x 没有。两代写同样一串寄存器，56x 的输出
# 会被 L1/L2 覆盖，52x 一动不动。
#
# 两代的 EPIC 基址不同（52x 0x50007000、56x 0x40007000），所以这一段自己起机器，
# 不走上面那个绑死 sf32lb52x 的 run()。
#
# 源图两格：0x20002000 两个红 0xF800，0x20002004 两个绿 0x07E0。画布清成蓝
# （CANVAS_BG 的 B 通道 = 0xff，RGB565 里是 0x001F），所以"没画"和"画错了"
# 分得开：没画是 0x1f001f00。
epic_variant() {
    _m=$1; _base=$2; _extra=$3
    _r() { printf '0x%08x' $(( _base + $1 )); }
    _cfg=0x20020000
    {
        echo 'write 0x20002000 0x4 0x00f800f8'
        echo 'write 0x20002004 0x4 0xe007e007'
        case $_extra in
        key52)
            echo 'write 0x20002000 0x4 0xf800e007'  # 红、绿
            echo "writel $(_r 0x05c) 0x0000ff00"    # L0_FILTER 绿
            _cfg=0x40028000                         # ACTIVE|行距4|FILTER_EN(bit15)
            ;;
        key56)
            echo 'write 0x20002000 0x4 0xf800e007'
            echo "writel $(_r 0x05c) 0x0000ff00"
            _cfg=0x20024000                         # ACTIVE|行距4|FILTER_EN(bit14)
            ;;
        esac
        echo "writel $(_r 0x018) 0x000000ff"      # CANVAS_BG  蓝
        echo "writel $(_r 0x010) 0x00000000"      # CANVAS_TL
        echo "writel $(_r 0x014) 0x00000001"      # CANVAS_BR
        echo "writel $(_r 0x0f8) 0x00000000"      # AHB_CTRL   目标=RAM, RGB565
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
        echo "writel $(_r 0x050) $_cfg"           # L0  ACTIVE|行距 4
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
check 0x00f800f8 "56x：L0 被激活（ACTIVE 在 bit29）"
check 0x1f001f00 "52x：同一个 CFG，图层没被激活"
check 0xe007e007 "56x：L1 参与合成"
check 0x1f001f00 "52x：没有 L1 这一层"
check 0xe007e007 "56x：L2 参与合成"
check 0x1f001f00 "52x：没有 L2 这一层"
check 0xf8001f00 "56x：FILTER_EN 在 bit14，绿像素被抠掉"
check 0xf8001f00 "52x：FILTER_EN 在 bit15，绿像素被抠掉"

}

qtest_56x() {
echo
echo "[7e-56x] SBUS 别名：56x 的 flash 与 PSRAM"
# 56x：14 字节的裸 deflate 流放进 flash（-kernel 落在 0x14000000），CPU 从
# CBUS 和 SBUS 两个地址读，EZIP 用 SBUS 地址解。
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
check 0x76325413 "56x CPU 读 flash CBUS 0x14000000"
check 0x76325413 "56x CPU 读 flash SBUS 0x64000000"
check 0x44332211 "56x EZIP 用 SBUS 地址解 flash：前 4 字节"
check 0x88776655 "56x EZIP 用 SBUS 地址解 flash：次 4 字节"
check 0xccbbaa99 "56x EZIP 用 SBUS 地址解 flash：末 4 字节"

# 56x PSRAM：写 SBUS 0x60000000，CPU 从 CBUS 0x10000000 也要读到同一份；
# 写 CBUS 也要能从 SBUS 看到。EZIP 用 SBUS 地址解 PSRAM 里的流。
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
check 0x76325413 "56x CPU 读 PSRAM SBUS 0x60000000"
check 0x76325413 "56x CPU 从 CBUS 0x10000000 读到同一份"
check 0xcafebabe "56x PSRAM CBUS 视图覆盖到 4 MB（0x103ffffc）"
check 0 "56x PSRAM 的 CBUS 视图不越过 4 MB（0x10400000）"
check 0x44332211 "56x EZIP 解 PSRAM 源：前 4 字节"
check 0x88776655 "56x EZIP 解 PSRAM 源：次 4 字节"
check 0xccbbaa99 "56x EZIP 解 PSRAM 源：末 4 字节"
check 0xdeadbeef "56x 写 SBUS，CBUS 地址立即可见"

echo
echo "[19] 56x ramless：PTC1 帧完成中断与 EXTDMA 图层指针"
# 56x 的 RGB 面板没有 GRAM，draw 的完成信号是 PTC1.ISR.TCIF4，不是 LCDC 的
# EOF（peripherals.md §9.6）。模型不解 PTC 程序，读的是 PTC 装载通道 CM0AR
# 指的那张表里被 HAL 补丁过的两个词：phase 7 ch3（图层指针，字偏移 234）、
# phase 8 ch7（中断使能，字偏移 282）。通道号不是固定的——HAL 动态分配——
# 所以模型按"使能、CPAR 指向 PTC1.TCR1"认出那条通道。
#
# 这里把装载器放在**通道 2**（不是通道 5），并另外开一条 CPAR 指向 USART1.RDR
# 的诱饵通道 1（编号更靠前），它的表里使能词是 1、图层指针指向另一块显存。
# 写死 CM0AR5 或"随便挑一条使能的通道"都会让 ISR/SRCAR 断言失败。
#   0x20010000 + 234*4 = 0x200103a8  图层指针
#   0x20010000 + 282*4 = 0x20010468  中断使能
# 使能词为 0 时推过一帧不能报中断；写成 1 之后必须置 ISR/IER 的 bit3，把表里
# 的指针搬进 EXTDMA.SRCAR，并且自己把使能词清掉（报一帧就收手）。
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
check 0x0        "复位后 ISR 为空"
check 0x0        "使能词为 0：一帧过去，没有中断"
check 0x0        "使能词为 0：EXTDMA.SRCAR 没被写"
check 0x8        "使能词置 1：ISR 置 TCIF4"
check 0x8        "IER 置 TCIE4（HAL 靠它进中断）"
check 0x60000000 "EXTDMA.SRCAR = 表里的图层指针"
check 0x0        "EXTDMA.CNDTR 从 0x100 落 0（DPI_HW_FSM_START 等的是它）"
check 0x0        "模型把使能词写回 0（一帧只报一次）"
check 0x0        "ICR 写 1 清掉 ISR"
check 0x0        "清完再推一帧，ISR 不再出现"
# 驱动每次开始一帧都会把表地址写进装载通道的 CM0AR，关屏/开屏时旧表还会被
# 释放。模型在 EXTDMA 使能时重新采样 CM0AR，否则后续帧还读旧地址。这里用
# 两张不同位置的表走同一段寄存器序列。
check 0x8        "换一张表（新 CM0AR）后，ISR 照样置 TCIF4"
check 0x60001000 "新表的图层指针被搬进 EXTDMA.SRCAR"
check 0x0        "新表的使能词也被写回 0"
# DPI_HW_FSM_STOP() 往 MEM3 写 0xaabb0000，PTC 停止程序会 OR 进 0xdead，
# WAIT_EXECUTE_CODE_DONE() 等的就是低半这 16 位；不补这一步，关屏路径
# （rt_device_close / POWEROFF → HAL_LCDC_DeInit）会死等。
check 0xaabbdead "关屏魔数写进 MEM3：模型补上 PTC 停止程序的 0xdead"
check 0x0        "停止后 EXTDMA 的 EN 被清掉"
# 使能词在上一步已被帧边界清 0，只看"再推一帧"是打不挂的；把它重新置 1，
# 定时器若还活着就会重新采样 CM0AR、报出 TCIF4。
check 0x0        "停止后帧定时器不再跑：使能词再置 1 也不报中断"
check 0x0        "重新使能 EXTDMA：推时钟前不报中断"
check 0x8        "停止后重开：定时器重新装起来，下一帧照报 TCIF4"
check 0x60001000 "重开后的帧仍从装载通道的表取图层指针"

echo
echo "[20] LCDC：DPI_CTRL 触发帧与 DPIL 中断"
# plain DPI 屏不发 COMMAND.START：HAL 写 DPI_CTRL.DPI_EN 就等于发一帧
# （bf0_hal_lcdc.c:1936/1940）。SETTING 的 DPIL 掩码打开时，同步等待看的是
# IRQ 的 bit2/bit18。正例钉三件事：帧路径真的跑了（EOF 位也起来）、DPIL 的
# STAT/RAW 置起、写 1 清之后线落下。随后关掉 DPIL 掩码重发一帧：RAW 仍要
# 反映事件，STAT 不该再置——只测正例的话，一个无视掩码的实现也能过。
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
check 0x0     "DPI_EN 之前 IRQ 为空"
check 0x50005 "DPI_EN 后 EOF 与 DPIL 的 STAT/RAW 同时置起"
check 0x0     "写 1 清后 IRQ 读回 0"
check 0x50001 "DPIL 掩码关闭：RAW 仍置，STAT 不置"
check 0x1     "DPI_CTRL 读回 DPI_EN"

echo
echo "[19b] 56x EXTDMA：压缩拷贝、普通拷贝与中断"
# 两行、每行 8 像素（2 组、12 字节）。CMPRNDTR 按压缩后的 32 位字计：
# 两行共 24 字节 = 6 字。行数算多了就会踩到目的区后 24 字节处的哨兵，所以
# 哨兵必须还在。像素选的都是 RGB444 量化前后的原值（F800/07E0/001F/FFFF
# 等），期望的字不依赖量化误差。
#
# 第一行 F800/07E0/001F/FFFF,0000/1234/5678/9ABC
# 第二行 FFE0/F81F/07FF/0000,FFFF/0000/0000/0000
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
check_mask 0x400000 0x0 "拷贝前 NVIC 没有挂起中断"
check 0x0f0f0f00 "压缩拷贝：第 1 行第 1 组 RGB444"
check 0xa000fff0 "压缩拷贝：第 1 行第 2 组 RGB444"
check 0x95e5cc14 "压缩拷贝：第 1 行第 3 组 RGB444"
check 0x0fff0fff0 "压缩拷贝：第 2 行第 1 组 RGB444"
check 0x0fff0000 "压缩拷贝：第 2 行第 2 组 RGB444"
check 0x0 "压缩拷贝：第 2 行第 3 组 RGB444"
check 0xdeadbeef "按 CMPRNDTR 的 6 字只写两行，不越界"
check 0x3 "ISR 置 GIF|TCIF"
check 0x0 "CNDTR 落 0"
check_mask 0x400000 0x400000 "EXTDMA 中断线到 NVIC"
check 0x0 "IFCR 清掉 TCIF"

# 普通 memcpy 路径：CMPREN=0，HAL 的 32 位项宽是 SRCSIZE/DSTSIZE=2，
# CNDTR 计 8 项 → 32 字节。这条是 DPI 行缓冲填充走的路，数据必须真的搬。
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
check 0x11223344 "普通拷贝：第 1 字"
check 0x55667788 "普通拷贝：第 2 字"
check 0x99aabbcc "普通拷贝：第 3 字"
check 0xddeeff00 "普通拷贝：第 4 字"
check 0x0a0b0c0d "普通拷贝：第 5 字"
check 0x01020304 "普通拷贝：第 6 字"
check 0xdeadc0de "普通拷贝：第 7 字"
check 0xcafebabe "普通拷贝：第 8 字"
check 0x3 "普通拷贝 ISR 置 GIF|TCIF"
check 0x0 "普通拷贝 CNDTR 落 0"

# RGB888 源没有建模：要拒绝（TEIF），不能把字节当 RGB565 画。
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
check 0xdeadbeef "未实现的压缩源格式不动目的内存"
check 0x9 "未实现的压缩源格式报 GIF|TEIF"

echo
echo "[19c] 56x AES：bypass memcpy、DONE 中断与掩码"
# DMA_DATA 是 16 字节块的个数；COMMAND.START 里同步拷完并置 DONE。SETTING
# 默认是 0，所以第一次拷贝只置状态、不出中断线；写 DONE 掩码后同一份状态
# 才拉线。最后写 0x2 只碰没置位的 BUS_ERR：W1C 下什么都不清，整体清零的
# 实现会让 DONE 一起消失。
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
check_mask 0x400000 0x0 "AES 前 NVIC 没有挂起中断"
check 0x11223344 "AES bypass 拷贝第 1 字"
check 0x55667788 "AES bypass 拷贝第 2 字"
check 0x99aabbcc "AES bypass 拷贝第 3 字"
check 0xddeeff00 "AES bypass 拷贝第 4 字"
check 0x10001    "IRQ 置 DONE_STAT|DONE_RAW_STAT"
check 0x0        "STATUS.BUSY 恒 0"
check_mask 0x400000 0x0 "SETTING 掩码为 0 时不出中断"
check_mask 0x400000 0x400000 "SETTING 置 DONE 掩码后中断线到 NVIC"
check 0x10001    "只写未置位的 BUS_ERR 不清 DONE（W1C）"
check 0x0        "IRQ 写回自身清掉 STAT 与 RAW"

echo
echo "[19d] 56x HPSYS_CFG.IDR：SID 与 REVID"
# SDK 预编译的 libTiny_font_gcc.a 在 FT_Init_FreeType 里读 IDR 的 SID，
# 不是 SiFli (0xc2) 就返回 -1，手表停在没有字体的主菜单。REVID 同时要落在
# __HAL_SYSCFG_CHECK_REVID() 认的 0x07。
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
echo "[21] 52x EXTDMA：非压缩拷贝"
# 一组寄存器、没有通道：写 CCR.EN 就在这次写里拷完。32 位项、源/目的都递增，
# CCR = EN(1) | TCIE(2) | DSTINC(0x40) | SRCINC(0x80) | DSTSIZE 2<<8 |
# SRCSIZE 2<<10 = 0xac3。拷贝完 EN 自清，ISR 置 GIF|TCIF|HTIF。
# 压缩使能（CMPRCR.CMPREN）不猜格式，置 TEIF 且不动 CNDTR。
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
check 0x0        "使能前 ISR 为空"
check 0x11223344 "第一项搬到目的"
check 0x55667788 "第二项搬到目的"
check 0x7        "ISR = GIF|TCIF|HTIF"
check 0x0        "CNDTR 落 0"
check 0xac2      "EN 自清，其余位保留"
check 0x5        "清 TCIF 后剩 GIF|HTIF"
check 0x1        "清 HTIF 后剩 GIF"
check 0x0        "CGIF 清全部"
check 0x9        "压缩使能：TEIF|GIF，不搬"
check 0x2        "压缩使能：CNDTR 不动"
check 0x0        "CCR.RESET 清掉所有寄存器"

echo
echo "[22] EPIC：ARGB8565 与 A8/A4/A2 源"
# 每次画之前把目标重写成白色，CANVAS_BG 的 ALL_BLENDING_BYPASS（bit25）保住
# 它；L0 两个像素，输出 RGB565。A8/A4/A2 的颜色来自 L0_FILL，覆盖度来自源。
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
check 0xeffbe007         "ARGB8565 按 3 字节步进"
check 0xeffb00f8         "A8 覆盖度 + FILL 颜色"
check 0xf7fdeffb         "A8 覆盖度再乘全局 alpha"
check 0xaefb00f8         "A4 低半字节在前"
check 0xaafa00f8         "A2 低位在前"
check 0xaefb00f800f8ffff "A4 行按字节步进并对齐"
check 0xeffbeffb         "零步长 MONO：FILL + 常量 alpha"

echo
echo "[23] EPIC：图层覆盖遮罩"
# 白色画布上 L0 两个红像素，MASK_CFG 的 A8/A4 源按 L0 覆盖度裁剪。A8 源
# 0x00/0xff 让左边像素完全透明；A4 同一个字节按低半字节在前读。OVERWRITE
# （bit1）用遮罩值替换图层 alpha：L0 的 ALPHA_SEL 置起且 ALPHA=0 时只有它能
# 让右像素变红。最后几例反过来钉寄存器语义：只使能 VL 的掩码、以及 ACTIVE
# 清掉，都不该动 L0——遮罩矩形也从 TL 起算，TL=(1,0) 时遮罩只覆盖右像素。
# 倒数第二例故意让图层 alpha 和遮罩都是 0x80：MULT 得 0x40，OVERWRITE 得
# 0x80，两者像素不同，才钉得住"默认是乘"。最后一例两行、步进 2，钉 y 项。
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
check 0xffff00f8 "A8 遮罩：0x00 的像素透出背景"
check 0xffff00f8 "A4 遮罩：低半字节在前"
check 0xffff00f8 "OVERWRITE：遮罩替换图层 alpha"
check 0x00f800f8 "只使能 VL 的遮罩：L0 不受影响"
check 0x00f800f8 "ACTIVE 清掉：遮罩不生效"
check 0xffffffff "遮罩矩形从 TL 起算：TL=(1,0) 只覆盖右像素"
check 0xfffff7fd "默认相乘：alpha 0x80 × 遮罩 0x80"
check 0xffffffffffff00f8 "遮罩按步进逐行取：只有 (1,1) 可见"
check 0x00f8ffff "遮罩 BR 之外不画（x 上界）"
check 0xffff00f8 "遮罩 y 原点生效（y=0 那行被挡）"

}

# ------------------------------------------------------------------
# 57x
# ------------------------------------------------------------------
qtest_57x() {
echo "qtest 写路径验证（$QEMU）：sf32lb57x"
echo
echo "[57-1] RCC：ESR/ECR 别名与 tick 时钟"
# 57x 保留 52x 的 set/clear 别名；tick 时钟也由 CSR.SEL_TICK 与
# CFGR.TICKDIV 决定（该系列的 SDK 定义了固定时钟补偿
# SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT）。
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
check 0x10 "ESR1 写 bit4 后读 ENR1"
check 0x0  "ECR1 写 bit4 后读 ENR1"
check 0x0  "复位 CSR：refclk 有源，计数器默认停着"
# CVR 往下数，窗口 = 前一次读 - 后一次读（同 [13]）。
lxt=$(( $(rd 4) - $(rd 5) ))
hrc=$(( $(rd 6) - $(rd 7) ))
vals=$(printf 'OK 0x%x\nOK 0x%x\n' "$lxt" "$hrc")
i=0
check_near 3276 4 "复位 tick（LXT 32768 Hz）：100 ms 走 3276 拍"
check_near 80000 5 "程序成 HRC48/60 后：100 ms 走 80000 拍"

echo
echo "[57-2] GTIMR：PMUC.CR.SEL_RTC 选择低功耗时钟"
# GTIMR 在 HPSYS_AON 0x2c；AON 没有 52x 的 CR3，寄存器因此前移。频率由
# PMUC.CR.SEL_RTC（bit1）在 RC 10 kHz 和 LXT 32768 Hz 之间切换。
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
check_near 1000 2 "复位：RC 10 kHz，100 ms 走 1000 拍"
check_near 3277 3 "置 SEL_RTC：100 ms 走 3277 拍"

echo
echo "[57-3] EPIC：57x 的解码、图层与寄存器位置"
# 57x 的 CFG 是第三套：ACTIVE 在 bit31、FILTER_EN 在 bit14；MASK 移到
# 0xe0，AHB 在 0x15c；L2 是矩阵层，没有 EXTENTS，SRC/FILL/FILTER/MISC 比
# 52x 低四个字节。同一份 CFG 在 52x/56x 下解不出同样的结果。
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
check 0x00f800f8 "L0 被激活（ACTIVE 在 bit31）"
check 0xe007e007 "L1 参与合成"
check 0xe007e007 "L2 的 SRC 在 0xa0，参与合成"

# 同一个 L0，FILTER_EN 在 bit14（56x 同位置，52x 在 bit15），把绿像素抠掉。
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
check 0xf8001f00 "FILTER_EN 在 bit14，绿像素被抠掉"

# 遮罩：MASK 整块在 0xe0，WIDTH 在 bit16，ACTIVE 在 bit31。A8 源 0x00/0xff
# 让左边像素完全透明，右边保持图层红。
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
check 0xffff00f8 "A8 遮罩：0x00 的像素透出背景"

# DEG_FORCE 在 57x 的 VL_ROT（bit12），不在 MISC_CFG。下面只置 ROT 的
# bit12、把 sin/cos 放进 MISC（sin=1.0, cos=0），角度字段是 0；52x 会把它
# 当成 0 度恒等变换，57x 才按 90 度转。期望值与 [8c] 的 90 度一致。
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
check 0x00100010 "DEG_FORCE 在 ROT.bit12：没被源盖住的地方留背景"
check 0xf8000010 "DEG_FORCE 在 ROT.bit12：旋转生效，只有 (3,1) 取到红"
check 0x00100010 "DEG_FORCE 在 ROT.bit12：足迹不全的像素不画"

# 坐标字段 13 位。图层放在 x=1024（TL=BR=0x400）：52x 的 10 位字段会把它
# 截成 0，57x 才画得出来。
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
check 0x00100010 "坐标 13 位：x=0 留在背景色"
check 0x0000f800 "坐标 13 位：x=1024 的像素画出来了"

echo
echo "[57-4] LCDC：57x 的寄存器位置"
# 52x 的 LCD_CONF..DPI_CTRL 整段在 57x 前移了 0x10，命令路径和帧路径都得
# 走新的位置；用面板读 ID 和 COMMAND.START 各钉一次。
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
check 0x331100 "读 LCD_RD 拿到 CO5300 面板 ID"
check 0x0      "STATUS 恒不 busy"
check 0x0      "LCD_SINGLE 恒不 busy"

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
check 0x10001 "START 后 IRQ 置 EOF_STAT|EOF_RAW"
check 0x0     "写 1 清后 IRQ 读回 0"

echo
echo "[57-5] LCDC：EPD 接口的 EOF 延后一拍"
# LCD_CONF 的接口字段是 bit5:2，值 8 是 EPD_8BIT。EPD 驱动在上一帧的 EOF
# 回调里发下一帧，同步中断会让 HAL 在仍持锁时重入（真机固件直接断言），
# 所以 START 写完后立刻读 IRQ 必须是 0，推过 1 ms 的虚拟时间才置位。
# 57x 的 LCD_CONF 在 0x70，TCON 的几何在 0x110/0x114；模型要按这三处新
# 位置走，否则这一段退化成同步完成（第一读就非 0）。COMMAND.RESET 还必须
# 取消已经排队的定时器，不然复位后还会补来一次 EOF。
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
check 0x0     "START 后 IRQ 仍是 0（不同步完成）"
check 0x10001 "推过 1 ms 后 IRQ 置 EOF_STAT|EOF_RAW"
check 0x0     "EPD 的 EOF 也能按位清掉"
check 0x0     "COMMAND.RESET 取消已经排队的 EPD EOF"

echo
echo "[57-6] AES：bypass memcpy 与 DONE 中断（57x 的基址）"
# 和 56x 的 [19c] 同一套语义；这里只额外钉住 57x 的基址和中断线。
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
check_mask 0x400000 0x0 "57x AES 前 NVIC 没有挂起中断"
check 0x11223344 "57x AES 拷贝第 1 字"
check 0xddeeff00 "57x AES 拷贝第 4 字"
check 0x10001    "57x AES IRQ 置 DONE_STAT|DONE_RAW_STAT"
check_mask 0x400000 0x400000 "57x AES 中断线到 NVIC"
check 0x0        "57x AES IRQ 写回自身清掉 STAT 与 RAW"
}

# ------------------------------------------------------------------
# 58x
# ------------------------------------------------------------------
qtest_58x() {
echo "qtest 写路径验证（$QEMU）：sf32lb58x"
echo
echo "[58-1] 内存映射：PSRAM 别名与 VTOR"
# -kernel 按 exec-base 落在 PSRAM1 (0x60000000)，CBUS 视图 0x10000000 读到
# 同一份；PSRAM2 的 SBUS 0x62000000 与 CBUS 0x12000000 也是同一块。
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
check 0x76325413 "CPU 从 PSRAM1 SBUS 0x60000000 读 -kernel"
check 0x76325413 "同一份从 CBUS 0x10000000 读到"
check 0xdeadbeef "PSRAM2：写 SBUS 0x62000000，CBUS 0x12000000 可见"
check 0x60000000 "VTOR 指向 exec-base（PSRAM1）"

echo
echo "[58-2] SysTick：tick clock 固定 LPTIM/2 = 16384 Hz"
# 58x 没有 SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT，tick 时钟是常量；
# 写 52x/57x 的 SEL_TICK/TICKDIV 不应改变它（58x 的 CSR/CFGR 在 0x10/0x14）。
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
check_near 1638 3 "复位：100 ms 走 1638 拍"
check_near 1638 3 "写 SEL_TICK/TICKDIV 后仍是 1638 拍"

echo
echo "[58-3] GTIMR：PMUC.CR.SEL_LPCLK 选择低功耗时钟"
# GTIMR 在 HPSYS_AON 0x30；58x 的低功耗时钟选择在 PMUC.CR 的 bit0。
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
check_near 1000 2 "复位：RC 10 kHz，100 ms 走 1000 拍"
check_near 3277 3 "置 SEL_LPCLK：100 ms 走 3277 拍"

echo
echo "[58-4] EPIC：58x 的解码与 L2 变换寄存器"
# 58x 沿用 56x 的三位 FORMAT（ACTIVE 在 bit29），AHB 在 0xd8，L2 可变换、
# 变换寄存器在 0xfc/0x108。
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
check 0x00f800f8 "L0 被激活（ACTIVE 在 bit29）"
check 0xe007e007 "L1 参与合成"

# L2 的旋转：同一组寄存器在 56x 下没有 L2 变换，58x 的 ROT_M/SCALE_INIT 在
# 0xfc/0x108。期望值与 [8c] 的 90 度旋转一致。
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
check 0x00100010 "L2 旋转变换生效：背景"
check 0xf8000010 "L2 旋转变换生效：只有 (3,1) 取到红"
check 0x00100010 "L2 旋转变换生效：足迹不全的像素不画"

echo
echo "[58-5] DMAC3 与七个 I2C"
# 三个 DMA 控制器里 DMAC3 在 LPSYS；MEM2MEM 直接证明它真的搬了字节。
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
check 0x04030201 "DMAC3 搬到目的内存"
check 0x0        "CNDTR 减到 0"
check 0x20000004 "CPAR 按 PINC 前进 4"
check 0x20000014 "CM0AR 按 MINC 前进 4"
check 0x70       "DMAC3 置 GIF|TCIF|HTIF（通道 1）"

# 七个 I2C 都建出来了，各自的 SAR 是独立的寄存器。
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
echo "[58-6] exec-base 必须落在 PSRAM1"
# exec-base 决定 -kernel 装到哪、VTOR 指哪；装到 RAM 或 flash 里都不是这块
# 板子的启动方式，机器必须拒绝，而不是让镜像落到一个不会被执行的地方。
msg=$(timeout 5 "$QEMU" -M sf32lb58x,exec-base=0x20000000 -display none \
      -accel qtest -serial none -qtest stdio </dev/null 2>&1)
if [ $? -ne 0 ] && echo "$msg" | grep -q "outside the MPI1 PSRAM"; then
    printf '  [PASS] %-40s\n' "exec-base 越界被拒绝"
else
    printf '  [FAIL] %-40s 实际 %s\n' "exec-base 越界被拒绝" "$msg"
    FAILED=$((FAILED + 1))
fi

echo
echo "[58-7] DSI：主机/PHY 状态与 DPI_EN 帧入口"
# DSI PHY 的 BIAS_CAL.DONE（0x58 的 bit9）是 HAL_DSI_Init 的等待点，模型
# 必须让它置位；同时不能把写进去的其它位冲掉。主机侧 CMD_PKT_STAT 的
# idle 位（0/2/7/9）和 PHY_STAT/INT_STAT 决定 HAL 的轮询能走完。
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
check 0x300 "PHY BIAS_CAL：保留写入位并置 DONE"
check 0x285 "CMD_PKT_STAT：恒为 idle（bit0|2|7|9）"
check 0x0   "PHY_STAT 无错误"
check 0x0   "INT_STAT1 无中断"
check 0x0   "INT_STAT2 无中断"

# DSI video 面板没有独立的面板设备，帧由 DPI_CTRL.DPI_EN 启动，不是
# COMMAND.START；这里钉住这个入口和 EOF/DPIL 的两个视图。尺寸要走
# DPI_IF_CONF4（HAW 在 bit16、VAH 在 bit0）只能从显示面看，qtest 看不到，
# 由 verify-sifli.sh 第 18 项用真实固件的 screendump 覆盖。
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
check 0x50005 "DPI_EN 发帧：EOF_STAT|DPIL_STAT 及两个 RAW"
check 0x0     "清掉 EOF|DPIL 后 IRQ 归零"

echo
echo "[18b] 58x EPIC：每层 CFG.EZIP_EN 选择 EZIP 输入"
# 58x 没有 COENG_CFG，图层在自己 CFG 的 bit31 声明输入来自 EZIP。这里没有
# 解好的 EZIP 帧，所以置位后这一层必须被**跳过**，画出蓝底；回归成读 SRC
# 的话就会画出 SRC 里的红像素。手表 58x 的图标/文字变噪声就是模型把压缩流
# 当 SRC 像素读了，这条检查钉住那个分支。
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
check 0x00f800f8 "未置 EZIP_EN：从 SRC 画红像素"
check 0x1f001f00 "置 EZIP_EN 且无帧：跳过该层，留蓝底"

echo
echo "[19e] 58x EXTDMA：压缩拷贝与中断（58x 的 machine 接线）"
# 和 56x 的 [19b] 同一个设备，这里钉 58x 的映射（0x40017000）和中断线
# （IRQ 77 接进 NVIC），因为 58x 手表的整帧 flush 走这条压缩路径。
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
check_mask 0x400000 0x0 "58x 拷贝前 NVIC 没有挂起中断"
check 0x0f0f0f00 "58x 压缩拷贝：第 1 组 RGB444"
check 0xa000fff0 "58x 压缩拷贝：第 2 组 RGB444"
check 0x95e5cc14 "58x 压缩拷贝：第 3 组 RGB444"
check 0x3 "58x ISR 置 GIF|TCIF"
check_mask 0x400000 0x400000 "58x EXTDMA 中断线到 NVIC"

echo
echo "[19f] 58x ACPU：RAM6-9 窗口"
# ACPU 的代码、向量表和 IPC 队列都在 RAM6-9（0x20200000 起 512 KB），
# 与 HCPU 的 RAM0-5 相邻但不相交。这里钉两个窗口的边界字，回归成同一块
# 内存或漏掉末端一个字都会挂。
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
check 0x13572468 "RAM6 起点可读写"
check 0x2468ace0 "RAM6-9 中段可读写"
check 0xace0f00d "RAM9 末字可读写"
check 0x5a5a5a5a "HCPU SRAM 末字不受影响（窗口不相交）"
check 0x0 "RAM6-9 不越过 0x20280000（512 KB 上界）"

echo
echo "[19g] 58x MAILBOX1：通道方向、掩码与中断线"
# 通道 C3 是 HCPU→ACPU、C4 是 ACPU→HCPU，两个方向各自一条 IRQ 78。模型必须
# 让 C4 只拉起 HCPU 的挂起位、C3 只到 ACPU；ITR 置位、ICR 清除、MISR 受 IER
# 掩码、ISR 由硬件维护。C4 的寄存器在 0x40002048。
#
# NVIC 的外部中断挂起位在上升沿锁存，只有异常返回才清（armv7m_nvic.c:954），
# 所以这里只查"线上拉了"，不查清掉后回落；C3 的方向另开一次会话，基线干净。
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
check_mask 0x400000 0x0 "初始 NVIC 没有挂起中断"
check 0x1 "C4 ITR 置 ISR"
check 0x0 "IER 为 0 时 MISR 不置"
check_mask 0x400000 0x0 "掩码为 0 时中断不出线"
check 0x1 "C4 IER 读回"
check_mask 0x400000 0x400000 "C4 中断线到 HCPU"
check 0x0 "C4 ICR 清掉 ISR"
check 0x0 "ISR 由硬件维护，写不进去"
check 0x12345678 "EXR 互斥字可读写"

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
check_mask 0x400000 0x0 "C3 会话初始 NVIC 干净"
check 0x2 "C3 ITR 置 ISR"
check 0x0 "C3 IER 为 0 时 MISR 不置"
check_mask 0x400000 0x0 "C3 只到 ACPU，不拉 HCPU 的线"
check 0x2 "C3 IER 置位后 MISR 读回 ISR"
check_mask 0x400000 0x0 "置掩码后 C3 仍不拉 HCPU 的线"

echo
echo "[19h] 58x EZIP：中断同时拉 HCPU 与 ACPU 两条线"
# ACPU 执行带 EZIP co-engine 的 render list 时，EPIC 的完成回调把收尾留给
# EZIP 中断；这条线只到 HCPU 的话，双核 watch 会停在 acpu_run_task。
# 用一个读不到源数据的任务制造完成中断：INT_EN 打开后，START 解码失败也会
# 置 INT_STA/INT_MASK 并出线（hw/display/sifli-ezip.c 的 ezip_complete）；
# 清掉 INT_MASK 后 armed 归零，两条线都要落下，不能只查 raise。
# sysbus-irq 这个 GPIO 列表里 0 是 HCPU 那条、1 是 ACPU 那条。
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
check 0x1 "解码失败也置 INT_STA"
check 0x1 "解码失败也置 INT_MASK"
check 0x0 "清掩码后 INT_MASK 为 0"
n=0
for what in "EZIP 中断拉到 HCPU（线 0）" "EZIP 中断拉到 ACPU（线 1）"; do
    if echo "$out" | grep -q "^IRQ raise $n\$"; then
        printf '  [PASS] %-40s = raise\n' "$what"
    else
        printf '  [FAIL] %-40s 期望 raise，实际没有\n' "$what"
        FAILED=$((FAILED + 1))
    fi
    n=$((n + 1))
done
n=0
for what in "EZIP 中断从 HCPU 落下（线 0）" "EZIP 中断从 ACPU 落下（线 1）"; do
    if echo "$out" | grep -q "^IRQ lower $n\$"; then
        printf '  [PASS] %-40s = lower\n' "$what"
    else
        printf '  [FAIL] %-40s 期望 lower，实际没有\n' "$what"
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
    echo "未知系列 '$SERIES'，可选：52x 56x 57x 58x all" >&2
    exit 2
    ;;
esac


echo
if [ "$FAILED" -eq 0 ]; then
    echo "全部通过。"
    exit 0
fi
echo "有 $FAILED 项失败。"
exit 1
