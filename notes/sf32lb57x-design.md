# SF32LB57x machine 设计

## 背景

57x 的 HPSYS/LPSYS 窗口、外设基址和 52x 同一套（HPSYS 0x5000_0000、LPSYS
0x4000_0000），但 machine 层面的每一处判据都换成了 52x 或 56x 的变体：

- RCC 保留 52x 的 ESR/ECR 别名和 `CSR.SEL_TICK` + `CFGR.TICKDIV` tick 时钟；
- GTIMR 的低功耗时钟判据是 `PMUC.CR.SEL_RTC`（bit1），不是 52x 的
  `RTC_CR.LPCKSEL`，也不是 56x 的 `PMUC.CR.SEL_LPCLK`（bit0）；
- AON 没有 52x 的 CR3，寄存器整体前移（GTIMR 0x2c）；
- EPIC 是第三套位域，LCDC 的配置寄存器整体前移 0x10。

因此 57x 不共享 52x/56x 的 machine 或 periph 表，文件独立：

- `hw/arm/sifli-sf32lb57x.c` — machine
- `hw/arm/sf32lb57x-periph.c` — 寄存器表与钩子
- `include/hw/arm/sf32lb57x.h` — 基址、IRQ、表结构

## 判据

和 56x 一样，看 HAL 的 `#if defined(SF32LB57X)` 改了什么，而不是头文件 diff：

| HAL | 57x 分支 | 结论 |
|---|---|---|
| `bf0_hal_rcc.c` | 定义 `SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT` | tick 时钟走 SEL_TICK/TICKDIV |
| `bf0_hal_lrc_cal.c` | 和 52x 同分支，但 boot 会先跑 | 需要 BT_MAC 校准模型 |
| `bf0_hal_mpi_psram.c` | 独立 OPSRAM 扫描校准 | 需要 MPI CALRR 模型 |
| `customer/boards/common/bsp_psram.c` | 先读 EFUSE PKGID | 需要 EFUSEC 模型 |
| `bf0_hal_lcdc.c` | 寄存器块前移 | LCDC 变体 |
| `bf0_hal_epic.c` | 第三套 CFG 位域 | EPIC 变体 |

## 时钟

`rt_hw_systick_init()`（`drv_common.c:126`）在 57x 上和 52x 同一分支：把
`CSR.SEL_TICK` 选到 HRC48、`CFGR.TICKDIV` 写 60，得到 800 kHz。RCC 的写钩子算出
tick 频率并 `clock_update_hz()` 到 SysTick 的 refclk，所以 `clock_step` 下
100 ms 走 80000 拍。SysTick 复位时 refclk 是 LXT 32768 Hz。

GTIMR 在 `HPSYS_AON + 0x2c`，读钩子按 `PMUC.CR.SEL_RTC` 选 10 kHz RC 或
32768 Hz LXT。AON 和 PMUC 是两个 bank，用 `sifli_regbank_set_peer()` 接起来
（52x 是 aon→rtc，57x 是 aon→pmuc）。

## 启动路径上的三个"表里没有"的外设

57x 的真实固件比 52x/56x 更早碰下面三块，缺一个就起不来：

1. **BT_MAC（0x4009_0000）**。`HAL_RC_CAL_update_reference_cycle_on_48M_ex()`
   在控制台初始化之前标定 RC，写 `RCCAL_CTRL` 后死等 `RCCAL_RESULT.RCCAL_DONE`。
   模型把 `RCCAL_RESULT` 读成 `DONE | 10000`（RC 约 10 kHz 时的 LP cycles per
   48M counts）。
2. **EFUSEC（0x5000_c000）**。`bsp_psram_init_info()` 读 `PKGID`
   （bank 0、bit 228）选 PSRAM 封装类型；读失败会让 `bsp_psramc_init()` 断言。
   模型提供 `CR/TCR/SR`、`PGM_DATA0-7`、`BANK0_DATA0-7`，`SR.DONE` 恒置，
   数据全 0 = 封装类型 0（板上 8 位 PSRAM）。
3. **MPI 的 OPSRAM 延迟校准**。`HAL_MPI_OPSRAM_CAL_DELAY()` 从 0 扫
   `MISCR.SCKDLY`，找 `CALRR.CSMP` 由 0 变 1 的边界；扫不到就断言。模型的
   MPI 读钩子在 `SCKDLY >= 64` 时返回 CSMP=1。

## EPIC：57x 的第三套位域

`drivers/cmsis/sf32lb57x/epic.h` 里 `CFG` 既不是 52x 也不是 56x 的排版：

| 字段 | 52x | 56x | 57x |
|---|---|---|---|
| FORMAT | 4 bit@0 | 3 bit@0 | 4 bit@0 |
| ALPHA_SEL | bit4 | bit3 | bit4 |
| ALPHA | 5..12 | 4..11 | 5..12 |
| ALPHA_BLEND | bit31 | bit30 | bit13 |
| FILTER_EN | bit15 | bit14 | bit14 |
| WIDTH | 13 bit@16 | 13 bit@15 | 15 bit@16 |
| ACTIVE | bit30 | bit29 | bit31 |

所以 57x 有自己的 decode（`epic_layer_decode_57x()`），不能用 52x 或 56x 的。

寄存器位置也不同：

- MASK 在 0x0e0，COENG 在 0x0f0，AHB 在 0x15c；
- VL 的 ROT_M_CFG1 在 0x16c、SCALE_INIT 在 0x178；
- L2 是矩阵层，没有 EXTENTS，`SRC/FILL/FILTER/MISC` 比 52x 低 4 字节
  （0x0a0/0x0a4/0x09c/0x0a8）。

字段宽度也变了：坐标/EXTENTS 13 位、pivot 14 位、pitch/init 29 位，
`DEG_FORCE` 从 `MISC_CFG` 移到 `VL_ROT` 的 bit12。模型把这些宽度和
DEG_FORCE 的位置都放进 `EpicGeometry`，按 variant 选。

`notes/qtest-sifli.sh` 的 `[57-3]` 用四组寄存器钉住这些差异：同一份 CFG 在
52x/56x 下解不出同样的结果；`x=1024` 的图层只有 13 位坐标才画得出来；
只置 `VL_ROT[12]` 的 DEG_FORCE 在 52x 下会被当成 0 度恒等变换。

## LCDC

`bf0_hal_lcdc.c` 在 57x 上用的寄存器块整体前移（`LCD_CONF` 0x70、
`LCD_IF_CONF` 0x74、`LCD_MEM` 0x78、`LCD_O_WIDTH` 0x7c、`LCD_SINGLE` 0x80、
`LCD_WR` 0x84、`LCD_RD` 0x88、`SPI_IF_CONF` 0x8c、`DPI_CTRL` 0xc0）。
图层寄存器和 IRQ 仍在 52x 的位置。`sifli-lcdc` 用 `variant` 属性选布局，
52x/56x/58x 用同一套 52x 偏移，57x 用前移后的。

57x 没有 ramless 路径：RGB 屏走 PTM1 + DPI 辅助块，本 machine 不建模；验收板是
QSPI 屏（CO5300）和 EPD 墨水屏。

57x 的 `LAYER0_CONFIG` 也是另一套字段：`ACTIVE` 在 bit29（52x/56x/58x 是
bit28）、`WIDTH` 15 位（其余 13 位）。LCDC 的 variant 同时带 `layer_active`
和 `layer_width_len`；按 52x 的位解，ACTIVE 恒 0，EPD 和 QSPI 屏都会全黑。

### EPD 墨水屏

`sf32lb57-dpi-hdk_n16r8_epd` 的屏是 `epd_opm060da`，`LCD_CONF[5:2] = 8`
（`LCDC_INTF_EPD_8BIT`）。和 QSPI RGB 面板的差别：

- 帧是 L8（`FORMAT=6`），每字节两个 4-bit 灰阶（旧像素高半、新像素低半）。
  模型按低半 ×17 画成 RGB565；HAL 拷到 `base + 0x400` 的 LUT 是波形数据，
  不是调色板。
- 尺寸来自 `TCON_IF_CONF3.LDL`（bit16，单位 4 像素）和
  `TCON_IF_CONF4.FDL`（bit0）。57x 这两个寄存器在 0x110/0x114，验收板
  LDL=258、FDL=758，即 1032×758。
- 驱动把 `mixed_framebuffer` 放在 PSRAM2：MPI2 的 0x6200_0000（CBUS
  0x1200_0000），machine 的 `psram2-size` 默认 4 MB。EPD 板也是 4 MB。
- EOF 由 1 ms 虚拟定时器交付，不能同步：驱动在上一帧的 EOF 回调里发下一帧，
  同步中断会让 HAL 在仍持锁时重入并断言（`bf0_hal_lcdc.c:3352`）。

## 验收

板级：`sf32lb57-dpi-hdk_n16r8_qspi`

```
cd ~/code/sifli-sdk/example/hal/epic/project
scons --board=sf32lb57-dpi-hdk_n16r8_qspi_hcpu -j8
```

`-M sf32lb57x -kernel main.elf -device sifli-lcd-panel` 下应看到：

```
HAL_EPIC_Init ok
Starting EPIC blend demo...
EPIC blend succeeded
...
Found lcd co5300 id:331100h
LCD Info: Width=390, Height=450, BPP=16
draw_rect_async called
```

镜像的 `main.elf` 入口在 flash（0x1404_0427），vectors 在 0x1402_0000；机器按
ELF 的 phys 地址装载，`init-svtor` 指向 `flash-base`。

墨水屏板：`sf32lb57-dpi-hdk_n16r8_epd`

```
cd ~/code/sifli-sdk/example/hal/epic/project
scons --board=sf32lb57-dpi-hdk_n16r8_epd_hcpu -j8
```

`-M sf32lb57x -kernel main.elf`（EPD 没有 QSPI 面板设备，不加 `-device`）下
应看到：

```
Found lcd epd_opm060da id:19386h
LCD Info: Width=1032, Height=758, BPP=0
Done. Start to flush total_frames = 32
draw_rect_async called
ISR: Take ...
```

screendump 是 1032×758；红色区域是灰阶 2，即 RGB `(33,32,33)`。`ISR: Take`
说明 1 ms 的 EOF 定时器在逐帧推进；没有它，屏停在第一帧。
