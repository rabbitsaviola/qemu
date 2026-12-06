# SF32LB56x machine 设计

## 背景

`sf32lb52x` 的 machine 已经能让真实板子固件跑到 `main()`/`msh`。现在要支持 56x。

**决定：不抽共享的 SoC 层，直接复制 machine。** 两个系列在 machine 层面的差异是
**逻辑**而非数据——52x 的 tick clock 建立在 `CSR.SEL_TICK` + `CFGR.TICKDIV` 上，
56x 这两个字段**都不存在**（`drivers/cmsis/sf32lb56x/hpsys_rcc.h` 里 grep 不到）；
52x 的 GTIMR 时钟源判据是 `RTC_CR.LPCKSEL`，56x 换成 `PMUC_CR.SEL_LPCLK`。
共享 helper 会立刻长出分支，不如各写各的。

真正要设计的是**行为模型怎么吃寄存器差异**。

## 判据

**不要拿"外设头文件 diff 有几行"当判据。** 头文件是寄存器**定义**，HAL 才是
**行为**：头文件逐字节相同也可能走到不同的分支上。正确判据是

> **HAL 里有没有 `#if defined(SF32LB5xx)`，它改的是不是模型读得到的寄存器、
> 或者模型看得见的输出。**

按这个判据扫 `drivers/hal/`：

| HAL | 56x 分支数 | 结论 |
|---|---|---|
| `bf0_hal_i2c.c` | **0** | 零改动（头文件也相同） |
| `bf0_hal_uart.c` | **0** | 零改动 |
| `bf0_hal_ezip.c` | 1 | `:221` 56x 与 52x **同一分支**，零改动 |
| `bf0_hal_dma.c` | 3 | 见下 |
| `bf0_hal_lcdc.c` | 2 | 见下 |
| `bf0_hal_epic.c` | 1 + 特性阶梯 | **要动** |
| `bf0_hal_rcc.c` | 7 | 表重写 + 时钟模型 |

`bf0_hal_dma.c:453/465/1950`（55x/56x/58x）会把跨 1MB 边界的传输**拆成多个
descriptor** 并带 assert——固件下发的是联播，模型要吃得下；assert 是隐患，
要确认模型的地址布局不会假触发。

`bf0_hal_lcdc.c:1538` 的 H mirror 在 56x 上写到 `CANVAS_BG` 而不是
`LAYER0_CONFIG`，模型只认后者的话 56x 上静默失效。（同文件的 `:3693` PTC assert、
`:4191` DPI VSYNC pinmux 是固件侧/pinmux 的事，模型不用跟。）

## EPIC：头文件一样，行为不一样

这是"头文件相同 ≠ 行为相同"的具体例子。

### L2/L1 在 56x 上是活的

`drivers/hal/bf0_hal_epic.c`：

| 位置 | 52x | 56x |
|---|---|---|
| `:153-154` | 定义 `EPIC_L2_L1_INVALID` | 不定义 |
| `:1724-1730` `HAL_EPIC_ConfigLayer` | 断言 `layer_idx < EPIC_LAYER_IDX_1`（只有 L0） | `#elif !defined(SF32LB55X)` → `< EPIC_LAYER_IDX_2`（L0 **和 L1**） |
| `:6274` 混叠合成器起始层 | `EPIC_LAYER_IDX_0` | `EPIC_LAYER_IDX_2`（**L2**） |
| `:6292` L2 transform | — | 58x 专属，56x 没有 |

### 位域差异的成因是特性差异

`drivers/Include/bf0_hal_epic.h:18-40` 是嵌套阶梯，求值后：

```
52x: MASK MONOCHROME_LAYER A4 A8 L8 YUV DITHER + A2
56x: MASK MONOCHROME_LAYER A4 A8 L8 YUV DITHER
```

`EPIC_SUPPORT_A2` 在 56x 上不存在 → FORMAT=7 无意义 → `CFG.FORMAT` 从 4 bit 收到
3 bit → 上方 6 个字段整体下移一位。**位域下移是 A2 消失的后果，不是独立的排版差异。**

另有一处不是下移而是**语义合并**：`MISC_CFG` 的镜像位，52x 是 `V_MIRROR`(bit1) +
`H_MIRROR`(bit2) 两个独立位，56x 只有单个 `MIRROR`(bit2)。

56x 的 L1 也吃同一套位域（`sf32lb56x/epic.h:457-470`：FORMAT 3 bit@0、
ALPHA_SEL@3、WIDTH@15），所以**一套 decode 覆盖所有图层**，图层差异走图层表。

## 时钟：tick 时钟照样要有，只是来源不同

**tick 时钟在 56x 上不是不存在，而是走另一个 Kconfig 才生效。**
`rtos/rtthread/bsp/sifli/drivers/drv_common.c` 的 `rt_hw_systick_init()` (`:126`)
是两个嵌套分支：

```c
#if defined(SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT) && defined(SOC_BF0_HCPU)
    /* 52x/57x 走这里：HP_TICK = HRC48，TICKDIV=60，800kHz，数 tick 时钟 */
#else
  #if defined(BSP_PM_FREQ_SCALING)
    /* 56x 走这里可以落到这支 */
    HAL_SYSTICK_Config(HAL_LPTIM_GetFreq() / 2 / RT_TICK_PER_SECOND);
    HAL_SYSTICK_CLKSourceConfig(SYSTICK_CLKSOURCE_TICK_CLK);   /* CLKSOURCE=0 */
  #else
    HAL_SYSTICK_Config(HAL_RCC_GetHCLKFreq() / RT_TICK_PER_SECOND);
    HAL_SYSTICK_CLKSourceConfig(SYSTICK_CLKSOURCE_HCLK);       /* CLKSOURCE=1 */
  #endif
#endif
```

`SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT` 只在 `:49-52` 给
`SF32LB52X || SF32LB57X` 定义，所以 56x 落到外层 `#else`。而在 52x 上
`BSP_PM_FREQ_SCALING` 那支是**死代码**（第一支先命中了）——这正是为什么现有的
52x machine 完全不用管它。**56x 上它是活的。**

`SYSTICK_CLKSOURCE_TICK_CLK = 0`（`drivers/Include/bf0_hal_cortex.h:94`）→
清 `CTRL.CLKSOURCE` → SysTick 数**外部参考时钟**，就是 QEMU 的 `refclk`。

速率：`drv_common.c:398` 的 `HAL_LPTIM_GetFreq()` 在 LXT 活着时返回
`LXT_FREQ = 32768`，再吃掉那句 `/* TODO: half of LP clock */` 的 /2 →
**tick 时钟 = 16384 Hz**。56x 的 LPTIM 源选择是 `RCC_CSR.SEL_LPTIM`（bit16，
2 bit），但 HAL 里没有任何代码写它，保持复位值即可，当普通 RW 字段处理。

**所以 56x 的 machine 照样要发布 `refclk`，不能省。** 变的只是**推导**——不是
`CSR.SEL_TICK` + `CFGR.TICKDIV`，而是 LP 域出来的 `LPTIM_freq / 2`。能不能用哪条
是**固件的编译期选择**（`BSP_PM_FREQ_SCALING`，`middleware/system/Kconfig:39`，
`default n`），不是机器的属性，所以机器必须两条都撑住。

`hw/arm/sifli-sf32lb52x.c:252-276` 那段 refclk 注释记的坑在这里**更严重**：
QEMU 的 `armv7m.c` 只在 `refclk` 有源时才转给 systick，没源时把 `CLKSOURCE`
强置 1。对选 HCLK 的固件这是"碰巧对"，对开了 `BSP_PM_FREQ_SCALING` 的固件就是
52x 那个老 bug 重现（`rt_thread_mdelay()` 早返回）。

**载重不变量有两条**：

- `sysclk` 必须等于 `HAL_RCC_GetHCLKFreq()` 报的值（否则 HCLK 那支的 reload 算错）
- `systickclk` 必须等于 `LPTIM_freq / 2`（否则 tick 时钟那支算错）

56x 的 `HAL_RCC_HCPU_ConfigHCLK`（`bf0_hal_rcc.c:2815`）只接受 240/288/312 MHz
（否则 `HAL_ASSERT(0)`），所以机器只要把这三种之一报对。

## 验收基准：`sf32lb56-lcd_n16r12n1`

比 `sf32lb56-lcd_a128r12n1` 好，因为它的 mpi3 是 **NOR** 不是 NAND：

| | `n16r12n1` | `a128r12n1` |
|---|---|---|
| mpi3 类型 | **nor** 16MB | **nand** 128MB |
| 代码分区 | `mpi3` offset 0, 2MB，**无 exec 重映射** | `mpi3` + `exec: {region: mpi1}` |

即 n16r12n1 的代码直接 XIP 在 **0x14000000**；a128r12n1 要先把 NAND 映像重映射到
MPI1 才能在片外执行，那得先有 NAND/MPI 模型。选 n16r12n1 省掉整个 NAND。

地址（`customer/boards/sf32lb56-lcd_n16r12n1/` + `drivers/cmsis/sf32lb56x/mem_map.h`）：

| 区域 | 基址 | 大小 |
|---|---|---|
| code flash（MPI3 = QSPI3） | **0x14000000** | 16MB NOR |
| code flash 的 SBUS 别名 | 0x64000000 | 16MB，同一块 ROM |
| PSRAM（`BSP_MPI1_MODE_3` → `mem_map.h:190`） | **0x60000000** | MPI1 8MB（板子 12MB = MPI1 8 + MPI2 4）；模型按 8MB 建 |
| PSRAM 的 MPI1 CBUS 视图 | 0x10000000 | 4MB（`QSPI1_MAX_SIZE`） |
| MPI2（`BSP_MPI2_MODE_5` + `BSP_QSPI2_MEM_SIZE=4`） | 0x10800000 | 4MB LEGACY_PSRAM |
| HPSYS SRAM（RAM0-3） | 0x20000000 | 800K，**连续** |
| LPSYS RAM | 0x203FC000 | 96K |
| LPSYS SRAM0-2 | 0x20400000 | 128K |

HPSYS SRAM 是 RAM0 128K + RAM1 128K + RAM2 256K + RAM3 288K = 800K，且 RAM2 结束
正好是 0x20080000 = RAM3 起点，所以**一个 region 就够**，不需要"RAM0-3 各建各的"。

固件：`scons --board=sf32lb56-lcd_n16r12n1_hcpu`（在 `example/hal/epic` 或
`example/rt_device/gpu/single_mode` 里跑，和 52x 那条同一套场景）。
`qemu_cortex_m33` 是 `SOC_QEMU` 合成桩，与系列无关，不能用。

## 实现

### 1. `include/hw/arm/sf32lb56x.h`（新建）

照 `sf32lb52x.h` 的结构重写一份，**不要** include 它。基址 **HPSYS 0x40000000 /
LPSYS 0x50000000（与 52x 互换）**；EPIC 0x40007000、EZIP1 0x40006000、
LCDC1 0x40008000、DMAC1 0x40001000 / DMAC2 0x50001000；HPSYS_AON 0x40040000、
LPSYS_AON 0x50040000、PMUC 0x5004a000、RTC 0x5004b000。无 SECU；USART1-6。
IRQ 沿用相同的那批，新增 USART6 / GPTIM3-5；`num-irq` 仍是 99（两代最大都是 98）。

结构体 `Sf32lb56xRegBank` / `Dma` / `Usart` 与 52x 同名不同前缀——两份头文件各自
独立，不要为了共用提到公共头里。

### 2. `hw/arm/sf32lb56x-periph.c`（新建）

寄存器偏移从 56x 头文件**重录**，不要从 52x 改：

- `hpsys_rcc`：CSR 0x10、CFGR 0x14、USBCR 0x18、DLL1CR 0x1C、DLL2CR 0x20、
  DLL3CR 0x24、HRCCAL1 0x28、HRCCAL2 0x2C、DBGCLKR 0x30、DBGR 0x34、DWCFGR 0x38。
  **没有 ESR1/ESR2/ECR1/ECR2**——HAL 直接 `ENR1 |=`，regbank 的 alias 机制在这颗
  芯片上用不到。
- `hpsys_aon`：GTIMR 0x30（52x 是 0x34）；`lpsys_aon`：GTIMR 0x44（52x 0x48）
- `pmuc` / `hpsys_cfg` / `rtc`：按 56x 头文件重录
- **tick 写钩子要重写，不是删掉**：56x 没有 `CSR.SEL_TICK`/`CFGR.TICKDIV`，
  所以 `sf32lb52x-periph.c:198-248` 那套"按 SEL_TICK 选源、按 TICKDIV 分频"
  不成立。56x 的 `systickclk` 速率来自 LP 域（`LPTIM_freq / 2`，LXT 活着 =
  16384 Hz），且没有 HAL 代码会改它——可以在 realize 时设一次，不需要写钩子。
  但 `systickclk` **这个 clock 本身和 `refclk` 接线要保留**（见上）
- **GTIMR 读钩子**：时钟源判据换成 `PMUC_CR.SEL_LPCLK`，peer 从 AON↔RTC 改成
  **AON↔PMUC**

**需要伪造/保留的状态位**（从 56x 的 HAL 等待循环 grep，不是从 52x 的清单搬）：
保留 `HPSYS_RCC.DLL1CR.READY`、`HRCCAL1.CAL_DONE`、`PMUC.LXT_CR.RDY`、
`HPSYS_AON.ACR.HRC48_RDY/HXT48_RDY`、`ISSR.HP_ACTIVE/LP_ACTIVE`、
`LPSYS_AON.SLP_CTRL.SLEEP_STATUS` 清 0。
**删除** `PMUC.LRC32_CR.RDY`（56x 的 `HAL_PMU_RC32KReady` 整段在
`#if defined(SF32LB52X)||defined(SF32LB57X)` 里，是空操作）、
`PMUC.BUCK2_CR.BUCK2_RDY`（56x 编译掉）。

**RSTR 必须原值读回**——这是**挂死风险**，不是可有可无。
`bf0_hal_rcc.c:2496` 的 `HAL_RCC_Reset_DMAC2_and_MPI5`：

```c
hwp_lpsys_rcc->RSTR1 = LPSYS_RCC_RSTR1_DMAC2;
while (!hwp_lpsys_rcc->RSTR1)                        /* 等它非零 */
    hwp_lpsys_rcc->RSTR1 &= ~LPSYS_RCC_RSTR1_DMAC2;  /* 循环体却在清它 */
```

循环体清掉自己等的位。若写进去读回 0，**死循环**。所以 `lpsys_rcc.RSTR1/RSTR2`
要是普通 RW、原值读回，不能做成 w1c 或 read-as-zero。

### 3. EPIC 加 variant（唯一要动的行为模型）

**先做一步与 56x 无关的重构**：`epic_draw_layer_transformed()` 的 653-658 行和
`epic_draw_layer()` 的 741-755 行是同一段 CFG decode 抄了两遍，先收成

```c
static void epic_layer_decode(uint32_t cfg, uint32_t misc, EpicLayerCfg *out);
```

然后加 variant 属性。**variant 不只带位域，要带三样**：

```c
typedef struct SifliEpicVariant {
    void (*decode)(uint32_t cfg, uint32_t misc, EpicLayerCfg *out);
    const EpicLayer *layers;
    unsigned num_layers;
} SifliEpicVariant;
```

- **`decode`**：两套各 10 行左右，对应各自 `epic.h` 的位域。52x 用
  `EPIC_L_CFG_*`（FORMAT 4 bit、两个 mirror 位），56x 用 3 bit FORMAT、单个
  `MIRROR`。**不要**做位域描述表——12 个下标服务 12 行代码，不如两份 decode 能
  直接对着 SDK 头文件 diff。
- **`layers`**：52x = `{L0, VL}`（现状）；56x = `{L0, L1, L2, VL}`，按合成顺序
  （离观察者最远在前）。L1 无 transform（`sf32lb56x/epic.h` 里 L1 没有
  EXTENTS/ROT/SCALE 块），L2 有。给 `EpicLayer` 补 L2 需要的 `extents_off`。
- **`num_layers`**：52x 保持 2。**不能靠"加了也无害"来省事**——56x 的合成器从 L2
  开始分配（`bf0_hal_epic.c:6274`），模型只画 L0+VL 的话 56x 的多图层帧会
  **静默画错**。

realize 时按 variant 选 `decode` 和图层表。variant 用 `DEFINE_PROP_STRING` 选，
机器按自己的系列设。

### 4. `hw/arm/sifli-sf32lb56x.c`（新建）

复制 `hw/arm/sifli-sf32lb52x.c` 改常量。两处**必须改逻辑**：

- **内存**：HPSYS SRAM 一个 800K region @0x20000000（RAM0-3 连续）+ LPSYS RAM 96K
  @0x203FC000 + LPSYS SRAM 128K @0x20400000
- **时钟**：`cpuclk` 接 `sysclk`；`systickclk` 接 `refclk`，其速率按 LP 域推导
  （LXT 活着 → 16384 Hz）。**不能省这一步**——见上面 `BSP_PM_FREQ_SCALING` 那段，
  56x 上那条路是活的

其余（DWT 注册、regbank 循环、DMA/USART/EPIC/EZIP/LCDC 接线、
`armv7m_load_kernel`）照抄。**`sifli-sf32lb52x.c:281-313` 的 DWT 注释和
`:252-276` 的 refclk 注释一起抄过去**——它们记的是踩过的坑（DWT 要以 priority 0
加进 `armv7m.container` 才压得过 `nvic-default` 的 -1；`refclk` 不接不是中性的），
不是可以精简的废话。

`flash-base` 默认 **0x14000000**（不是 0x1C000000），`psram-size` 默认 8MB
@0x60000000。板子贴的是 12MB，但 `BSP_QSPI1_MEM_SIZE` 没设，Kconfig 取默认
8；固件的 `PSRAM_SIZE` 就是这个数，模型按 8MB 建。machine init 拒绝落在
`(0x10000000 - flash-size, 0x10000000 + psram-size)` 的 `flash-base`：下界
是镜像尾部压进 PSRAM CBUS 窗口，上界是 SBUS 别名压进 PSRAM，两种都要在
启动前报错。

### 5. 构建接线

`hw/arm/Kconfig` 加 `config SIFLI_SF32LB56X`（select 与 52x 相同的
`SIFLI_USART`/`SIFLI_DMA` 等）；`hw/arm/meson.build` 加两个新 .c；
machine type 名 `sf32lb56x`。

### 6. ramless DPI 显示（PTC1 + EXTDMA）

`sf32lb56-lcd_n16r12n1` 是 1024×600 RGB DPI 屏、没有 GRAM：LCDC 扫 SRAM
行缓冲，PTC1 程序按帧让 EXTDMA 从 PSRAM 显存重填，draw 的完成信号是
`PTC1.ISR.TCIF4`（IRQ 68），不是 LCDC EOF。实现是独立设备
`hw/display/sifli-ramless.c` + `include/hw/display/sifli-ramless.h`：

- PTC1 `0x40020000`、EXTDMA `0x40017000` 各一个 MMIO，machine 建好并连
  IRQ 68。SBUS 别名由 machine 映射进地址空间（flash 0x14000000 ↔
  0x64000000），LCDC/EXTDMA 都按寄存器里的地址直接读，不再有反算开关。
- 模型不解 PTC 程序：帧定时器每个面板周期读表里被 HAL 补丁的两个词
  （phase 7 ch3 图层指针、phase 8 ch7 中断使能），置 TCIF4、写
  `EXTDMA.SRCAR`、整屏 blit。
- 表地址取 DMA1 装载通道的 CM0AR。通道由 HAL 动态分配
  （`DMA_SUPPORT_DYN_CHANNEL_ALLOC`），按"使能 + CPAR 指向 PTC1.TCR1"
  识别，不能写死通道号。
- 停止握手：`DPI_HW_FSM_STOP()` 往 MEM3 写 `0xaabb0000`，模型补 `0xdead`
  并停帧定时器、清 EXTDMA EN；否则关屏路径等满 1 秒后
  `HAL_LCDC_ASSERT()` 死循环。
- 已知缺口：部分刷新没做（模型按整屏 blit）；`code_base` 的清零在
  `timer_del` 之后没有独立可观察点。

## 验证

1. **52x 回归必须原样通过。** EPIC 的 decode 重构动的是共享代码，
   `notes/verify-sifli.sh` 十四项 + `notes/qtest-sifli.sh` + `notes/realboard/run.sh`
   三个 EPIC 场景全要过。**这一步单独提交**（纯重构，52x 行为不变）。
2. **56x qtest**：把 `notes/qtest-sifli.sh` 参数化（machine 名 + 地址表），不要
   新开一份会各自腐烂的脚本。
3. **EPIC 位域**：加 qtest，同一个 CFG 值在 variant=52x / variant=56x 下解出不同的
   format/width/alpha，钉住两套 decode 没写反。
4. **EPIC 图层**：加 qtest 确认 56x 下 L1/L2 真的参与合成（52x 下被忽略）。
5. **真机固件**：`scons --board=sf32lb56-lcd_n16r12n1_hcpu` 编出 `.elf`，
   加载后跑到串口出 `msh />`——`verify-sifli.sh` 第 13 项的 hello_world 两路
   固件都验到了 msh；`notes/realboard/` 那套 EPIC 场景还没有 56x 版本，
   `realboard/run.sh` 目前只跑 52x。验的是"HAL 下发的寄存器对不对"，这是
   qtest 替代不了的。
6. **tick 时钟两条路都要验**：同一份固件开/关 `BSP_PM_FREQ_SCALING`
   （`middleware/system/Kconfig:39`，默认 n）各跑一次，用 `rt_thread_mdelay()`
   的实际耗时对墙钟——52x 那次就是这样发现 `refclk` 没接导致早返回 25 倍。
   已做：`verify-sifli.sh` 第 13 项用 hello_world 的 HCLK / FREQ_SCALING
   两份固件各读一次 `rt_tick`（3 秒约 3000 拍）。ramless 板子的 SDK 禁止
   `BSP_USING_RAMLESS_LCD` + `BSP_PM_FREQ_SCALING`，而 `BSP_USING_PM` 的
   standby 模型还没实现，所以这一项在 `rtconfig_project.h` 里单独打开 tick
   分支、不启用 PM 框架；PM 睡眠本身不在验收里。
7. **56x ramless**：`verify-sifli.sh` 第 12 项用 `sf32lb56-lcd_n16r12n1`
   的 epic 示例固件跑真机 draw，抓屏检查 1024×600 和四个采样点；
   `qtest-sifli.sh` 的 [19]/[20] 钉 PTC 帧完成/停止握手/表切换与 DPIL 写路径。

## 顺序

1. EPIC decode 重构（纯重构，52x 不变，**独立提交**）
2. 56x 头文件 + regbank 表 → 跑到串口出 `msh />`
3. EPIC variant（decode + 图层表）
4. 真机 EPIC 场景回归

## 未落实

- ramless 的部分刷新没做（模型按整屏 blit，脏矩形会被铺满全屏）
- PM 的 standby/sleep 未建模：带 `BSP_USING_PM` 的固件空闲后 PC 停在
  `sifli_standby_handler`，tick 冻住；tick 双路验收因此用不带 PM 框架的
  固件（见验证第 6 条）
- MPI1 固定按 PSRAM 建模；SDK 里 MPI1-exec 的 `sf32lb56-lcd_a128r12n1` 板
  要等 NAND 模型，并像 52x 的 `mpi1-psram` 那样加一个映射开关
