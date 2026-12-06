# machine 与外设用法

属性全集和默认值以 `-M <machine>,help` / `-device <device>,help` 为准
（`ft6146` 的 `address` 是例外，见下）；本文只列常用组合和板级接线。地址、
IRQ、寄存器语义见 `peripherals.md`。

## 快速开始

先准备能跑这两台 machine 的二进制，下面记作 `$QEMU`：

```bash
QEMU=~/build-sifli-56x/qemu-system-arm     # 换成本地构建
```

52x（QSPI 面板，板子 `sf32lb52-lcd_a128r16`；固件先按 `build-and-verify.md` 构建）：

```bash
$QEMU -M sf32lb52x -device sifli-lcd-panel \
    -serial stdio -display sdl \
    -kernel <SDK>/example/rt_driver/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf
```

56x（ramless DPI，板子 `sf32lb56-lcd_n16r12n1`）：

```bash
$QEMU -M sf32lb56x -serial stdio -display sdl \
    -kernel <SDK>/example/hal/epic/project/build_sf32lb56-lcd_n16r12n1_hcpu/main.elf
```

56x 的 DPI 屏没有 GRAM，LCDC/EPIC/ramless 在 machine 里接好，分辨率内建
1024×600，不需要 `-device`。

## machine 选项

| 属性 | sf32lb52x | sf32lb56x | 说明 |
|---|---|---|---|
| `flash-base` | `0x10000000` | `0x14000000` | 启动代码分区的基址（向量表、加载地址） |
| `flash-size` | 32 MiB | 16 MiB | 启动 flash 窗口大小 |
| `psram-size` | 16 MiB | 8 MiB | MPI1 PSRAM 大小 |
| `mpi1-psram` | on | — | 52x 专有；`off` 把 MPI1 换成只读 NOR |
| `ezip-tool` | 无默认 | 无默认 | `ezip_linux` 路径，私有 EZIP 格式才需要 |

52x 的 MPI1 和 MPI2 是独立的 CBUS 窗口，各有自己的 SBUS 视图（`+0x5000_0000`）。
MPI1 PSRAM 的 CBUS 视图固定在 `0x1000_0000`、SBUS 视图在 `0x6000_0000`，不随
`flash-base` 移动；`flash-base` 只命名启动代码分区，可以在 MPI1（验收板把代码
拷进 PSRAM，默认 `0x10000000`），也可以在其他 MPI 窗口——`n16r8` 的 NOR 在
MPI2，代码链接在 `0x1202_0000`：

```bash
-M sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x800000
```

`mpi1-psram=off` 表示 MPI1 窗口里是只读 NOR，这时它必须就是启动 flash；把一个
MPI1 之外的 `flash-base` 和它一起用会在启动时报错。flash 的 CBUS 段压进 MPI1
窗口、或它的 SBUS 别名落进 PSRAM 视图，也会在启动前被拒绝。

56x 的 PSRAM 固定在 MPI1，flash 在 MPI3（`0x1400_0000`，SBUS 别名
`0x6400_0000`）。`flash-base` 落进
`(0x1000_0000 - flash-size, 0x1000_0000 + psram-size)` 会在启动时报错。

## 显示

52x 必须带 QSPI 面板，否则 LCDC 不知道分辨率，驱动也认不出屏：

```bash
-device sifli-lcd-panel                          # 默认 390×450
-device sifli-lcd-panel,width=480,height=272
```

属性 `width` / `height` / `id` / `id-reg`：`id` 是面板 ID（默认 `0x331100`），
`id-reg` 是读 ID 的寄存器号（默认 `4`）。

## 触控

触控芯片和接线是板子的事，整条链在命令行上拼：

```bash
-device ft6146,id=touch,bus=i2c1,irqchip=gpio1,irq-pin=31
```

- `bus`：I2C 总线名，形如 `i2c1`。
- `irqchip` / `irq-pin`：中断脚落点；不写就是悬空。
- `address`：从机地址（默认 `0x38`，即 SDK 的 `FT_DEV_ADDR`；help 显示的 0
  是父类默认值，实例会覆盖）。`id-h` / `id-l` 默认 0。
- `max-x` / `max-y`：面板坐标范围（默认 390/450）。

注入触摸用 monitor 的 `qom-set`：

```bash
qom-set /machine/peripheral/touch touch-x 120
qom-set /machine/peripheral/touch touch-y 200
qom-set /machine/peripheral/touch touch-down true
```

等串口出现 `ft6146 id_L=` 再注入，否则中断脚还没接上；松开用
`touch-down false`。

## 查属性

```bash
$QEMU -M help
$QEMU -M sf32lb52x,help
$QEMU -M sf32lb56x,help
$QEMU -device ft6146,help
$QEMU -device sifli-lcd-panel,help
```
