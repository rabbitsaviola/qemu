# SF32LB58x machine 设计

## 背景

58x 沿用 56x 的外设窗口（HPSYS 0x4000_0000、LPSYS 0x5000_0000），但内存拓扑和
启动方式和前三颗都不同：

- 代码镜像在 MPI4 NOR，却从 PSRAM1 执行——`flash-base` 和 `exec-base` 是两个
  独立属性，这是四颗里唯一"加载地址不是 flash 地址"的；
- 两个 16 MB PSRAM，MPI1/MPI2 各有 CBUS 视图；
- 三个 DMA 控制器，七个 I2C；
- `ITCM`/`RETM` 在 0x0001_0000/0x0002_0000，不在 RAM0 里；
- tick 时钟是固定的 LPTIM/2，没有 SEL_TICK/TICKDIV。

文件独立：`hw/arm/sifli-sf32lb58x.c`、`hw/arm/sf32lb58x-periph.c`、
`include/hw/arm/sf32lb58x.h`。

## 判据

| HAL | 58x 分支 | 结论 |
|---|---|---|
| `bf0_hal_rcc.c` | 不定义 `SYSTICK_HIGH_PRICISION`（只有 52x/57x 定义） | tick 走 LPTIM/2 |
| `bf0_hal_lcdc.c` | 寄存器块回到 52x 偏移 | LCDC 用 `variant=52x` |
| `bf0_hal_epic.c` | 56x 的 CFG 位域 | EPIC 用 56x decode |
| `bf0_hal_dsi.c` | DSI 主机/PHY 有一串 bring-up 轮询 | 需要 DSI host/PHY 薄模型 |
| ptab / linker | app 分区 exec 在 psram1，`__RAM_SIZE=0x001FAC00` | 2 MB SRAM，向量表在 0x6000_0000 |
| `dma_config.h` | DMAC1/DMAC2 在 HPSYS，DMAC3 在 LPSYS | 三个控制器 |

## 时钟

`rt_hw_systick_init()`（`drv_common.c:126`）在 58x 上和 56x 同一分支：refclk
取 `HAL_LPTIM_GetFreq() / 2`，即 16384 Hz。HAL 不写 `RCC_CSR.SEL_LPTIM`，所以
machine 在复位时把 SysTick 时钟设成 16384 Hz 一次，之后不再看 RCC。`clock_step`
下 100 ms 走 1638 拍。

GTIMR 在 `HPSYS_AON + 0x30`（0x4004_0030）。读钩子按 `PMUC.CR.SEL_LPCLK`
（bit0）选 10 kHz RC 或 32768 Hz LXT；58x 的 `RTC_CR` 没有这个位，所以 peer 指向
PMUC（0x5004_a000）而不是 RTC。SEL_LPCLK 复位为 0，固件不碰它时是 10 kHz。

## 内存：2 MB SRAM 和 ITCM/RETM

`-kernel main.elf` 把 .data 拷到 SRAM 后，堆顶在 0x201F_ABF0——SDK 链接脚本
要 `0x001FAC00` 字节。SRAM 窗口按 2 MB 建；少一点，`rt_malloc` 的块头落进未映射
区、读回 0，`rt_serial_open()` 里会触发 `HEAP_MAGIC` 断言。

58x 的 `ITCM`/`RETM` 在 RAM 窗口下面，链接器把 RAM-resident veneer 放在 RETM，
startup 从 flash 拷过去。两块各 64K、必须可写；不映射的话拷贝被丢弃，调用 veneer
就执行零字节。

LPSYS RAM（896K，0x203F_C000）和 LCPU patch RAM（8K，0x204F_A000）单独映射，
后者在启动时被 HCPU 读。

## 启动：flash 与 exec 分离

验收板的 ptab 把镜像放在 MPI4 NOR（0x1800_0000），执行区在 PSRAM1 起始
（0x6000_0000）。machine 的契约是：

- `init-svtor`/`init-nsvtor` 指向 `exec-base`；
- 裸镜像装到 `exec-base`；
- ELF 按自身链接地址装载。SDK 链接的 ELF 走 MPI1 的 CBUS 视图
  （`__Vectors` 在 0x1000_0000，入口 0x1002_7795），而 machine 把同一块
  PSRAM1 同时映射在 CBUS 0x1000_0000 和 SBUS 0x6000_0000，所以
  `init-svtor` 指向 0x6000_0000 读到的就是同一张向量表。

`exec-base` 必须在 MPI1 PSRAM 窗口内，否则启动时报
`outside the MPI1 PSRAM`。`flash-base` 的 CBUS 段不能压进任一 PSRAM 的 CBUS
视图，SBUS 别名（+0x5000_0000）不能压进任一 PSRAM；两者都在启动前拒绝。

## EPIC：56x 的位域，自己的寄存器偏移

58x 的 CFG 是 56x 的三位 FORMAT 排版，几何字段是 52x 的宽度
（坐标 10 位、EXTENTS 10 位、pivot 11 位、pitch/init 26 位），`DEG_FORCE` 仍在
`MISC_CFG` 的 bit29。所以 decode 用 `epic_layer_decode_56x()`，geometry 用
52x 的一组。

寄存器位置是 58x 独有的：

- MASK 在 0x0c0，没有 COENG；
- AHB 在 0x0d8/0x0dc/0x0e0；
- VL 的 ROT_M_CFG1 在 0x0e8、SCALE_INIT 在 0x0f4；
- L2 也能做变换，ROT_M_CFG1 在 0x0fc、SCALE_INIT 在 0x108。

`notes/qtest-sifli.sh` 的 `[58-4]` 用 L0/L1 的普通拷贝加 L2 的旋转钉住后两项：
把 L2 的变换寄存器写成 0x0fc/0x108，若模型沿用 52x 的 L2 偏移，旋转不会发生。

## LCDC 与 ramless

LCDC 用 52x 的寄存器偏移，`variant=52x`（和 56x 相同）。RGB 屏仍走 ramless：
PTC1 在 0x4002_0000、EXTDMA 在 0x4001_7000，中断 68。QSPI 屏（验收板的
CO5300）走命令/帧路径，不需要 ramless。

57x 没有 ramless 模型是因为它的 RGB 屏走 PTM1 + DPI；58x 有。

### DSI video

`sf32lb58-lcd_n16r32n1_dsi` 的屏是 `jd9365da`（800×1280），接口字段
`LCD_CONF[5:2] = 7`（`LCDC_INTF_DSI_VIDEO`），即 DPI 输出接 DSI 主机。这条路
**不挂 `-device sifli-lcd-panel`**：面板不在 QSPI 上，尺寸由 `DPI_IF_CONF4`
的 HAW（bit16）/VAH（bit0）给出，模型据此 resize 到 800×1280。

帧由 `DPI_CTRL.DPI_EN` 启动（不是 `COMMAND.START`），模型走同一条
`send_frame()`，同时置 EOF 和 DPIL；源是 RGB888 24bpp，所以跳过 RGB565 的
输出格式告警。

DSI 主机 0x4001_e000、PHY 0x4001_f000，IRQ 83。模型只回答
`bf0_hal_dsi.c` 里会死等的几处：

- PHY `BIAS_CAL`（0x58）bit9 `DONE` 恒置，写入的其它位保留；
- 主机 `CMD_PKT_STAT`（0x30）恒读 idle（bit0|2|7|9），`PHY_STAT`（0x6c）和
  `INT_STAT1/2`（0x74/0x78）读 0。

不建模 D-PHY、数据包、面板 GRAM。`[58-7]` 钉住这几处和 DPI_EN 的
EOF/DPIL 位序。

## DMA 与 I2C

三个控制器：DMAC1 0x4000_1000（HPSYS 主）、DMAC2 0x4001_8000（HPSYS 第二，
本 machine 只用于音频路径，请求表未复刻）、DMAC3 0x5000_1000（LPSYS USART）。
七个 I2C：四个在 HPSYS（0x4001_c000/0x4001_d000/0x4002_2000/0x4002_f000），
三个在 LPSYS（0x5000_c000/0x5000_d000/0x5000_e000）。

`[58-5]` 验 DMAC3 的 mem2mem 和七个 I2C 的地址：三个控制器都在表里。I2C4
的中断号是 115（57x 是 78），验收固件没有打开触控，所以这条只由 verify [2]
与 SDK 的 `register.h` 对照钉住，不是行为测试。

## 验收

板级：`sf32lb58-lcd_n16r32n1_qspi`

```
cd ~/code/sifli-sdk/example/hal/epic/project
scons --board=sf32lb58-lcd_n16r32n1_qspi_hcpu -j8
```

`-M sf32lb58x -kernel main.elf -device sifli-lcd-panel` 下应看到：

```
HAL_EPIC_Init ok
Starting EPIC blend demo...
EPIC blend succeeded
...
Found lcd co5300 id:331100h
LCD Info: Width=390, Height=450, BPP=16
draw_rect_async called
```

`main.elf` 的段表也说明了两点：`.vectors` 在 0x1000_0000、`.text` 从
0x1000_7a08 起（PSRAM1 的 CBUS 视图），`.retm_bss`/`.retm_data` 落在
0x0002_7000/0x0002_0000，`.stack`/`.heap` 从 0x2000_0000 起，`.RW_PSRAM2`
在 0x6200_0000。machine 按 ELF 的 phys 地址装段，`init-svtor` 另指
`exec-base`。

DSI 板：`sf32lb58-lcd_n16r32n1_dsi`

```
cd ~/code/sifli-sdk/example/hal/epic/project
scons --board=sf32lb58-lcd_n16r32n1_dsi_hcpu -j8
```

`-M sf32lb58x -kernel main.elf`（**不要**加 `-device sifli-lcd-panel`）下应
看到：

```
Found lcd jd9365da id:8000h
LCD Info: Width=800, Height=1280, BPP=24
draw_rect_async called
```

screendump 是 800×1280；blend 采样点为 `(0,0,132)`、`(132,0,0)`、
`(132,0,66)`。挂上 QSPI 面板设备反而会把它报的 390×450 当尺寸，所以验收
命令里没有它。
