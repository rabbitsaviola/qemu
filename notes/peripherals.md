# sifli-qemu：外设模型

这份文档说明外设层是怎么组织的、为什么这么组织，以及加一个新外设时要做什么。
构建和验证见 `build-and-verify.md`。

---

## 0. 目标：让真实 HAL 跑起来

固件不做任何裁剪，`bf0_hal_*.c` 一行不改，直接跑在 machine 里。所以模型必须
和真实芯片**寄存器级对齐**——HAL 读哪个位，那个位就得给出正确语义。

同时保持"薄"：**只实现 HAL 真正读到的位，并且立刻给出终态，不建模时序**。
不做 FIFO 深度、不做波特率分频、不做 PLL 锁定过程。

---

## 1. 两种形态

外设按"有没有行为"分成两类，用两套完全不同的做法：

| | 有行为 | 纯配置 |
|---|---|---|
| 例子 | USART、DMA、MPI、以后的 I2C/SPI | RCC、AON、PMUC、HPSYS_CFG、PINMUX |
| 实现 | 独立的 QOM sysbus 设备 | 数据表 + 通用 `sifli-regbank` |
| 文件 | `hw/char/sifli-usart.c`、`hw/dma/sifli-dma.c` | `hw/misc/sifli-regbank.c` + `hw/arm/sf32lb52x-periph.c` |

这么分的原因很直接：RCC + AON + PMUC + CFG 加起来四百多个寄存器，**没有一个是
有行为的**。固件对它们的全部要求就是"写完 enable 之后，某个状态位能读到 1"。
用 switch 一个个写是几千行没有逻辑的代码；写成表之后，加一个寄存器是加一行。

而 USART 有真行为（收、发、中断、清了 TC 才能发下一个字节），表表达不了，就该
老老实实写设备模型。

---

## 2. 表驱动寄存器组（sifli-regbank）

### 2.1 一条表项描述一个寄存器

按**影响读还是影响写**分三组：

```c
typedef struct SifliRegDef {
    /* 存储值 */
    uint32_t off;          /* 块内字节偏移 */
    uint32_t reset;        /* 复位值 */

    /* 写侧 */
    uint32_t readonly;     /* 普通写不改这些位 */
    uint32_t w1c;          /* 写 1 清本寄存器的这些位 */

    /* 读侧 */
    bool     writeonly;    /* 读恒为 0（只写寄存器） */
    uint32_t force1;       /* 这些位读恒为 1 */
    uint32_t force0;       /* 这些位读恒为 0 */

    /* 写重定向：写本寄存器，实际改的是 alias 指向的那个 */
    uint32_t alias;
    uint32_t alias_set;    /* 写 1 置目标位 */
    uint32_t alias_clear;  /* 写 1 清目标位 */
} SifliRegDef;
```

`w1c` 和 `alias` 是**两个正交概念**，别混：

| | 作用对象 | 粒度 |
|---|---|---|
| `w1c` | **本寄存器** | 位掩码（可以和普通可写位、`readonly` 位共存） |
| `alias_set`/`alias_clear` | **别的寄存器** | 整寄存器（命中就接管，不再走存储路径） |

理论上 `w1c` 能用"指向自己的 alias"表达，但那是说反话、而且丢了位粒度，
所以不用那种写法。

**`w1c` 目前零使用**：这颗芯片清标志一律用独立清寄存器（见 §2.5），没有哪个
寄存器是「写 1 清自己」。保留它是作为能力储备——真出现自清的寄存器时，
**记得同时补一条 qtest**，因为在有东西把它置起来之前，它和 `force0` 观察不到差别。

字段全部默认 0，所以**最常见的普通读写寄存器只要写 `.off` 和 `.reset`**。
注意"可写"是默认值：`readonly` 列的是**改不动**的位，不是可写的位。

`alias_set`/`alias_clear` **任一非 0** 就表示这是个别名寄存器，其余寄存器三个字段
全省略。

### 2.2 `force1` / `force0` 是"伪造就绪"的全部手段

硬件上"PLL 锁定""LDO 就绪"这类位是**经过一段时间之后**由硬件置起来的。薄模型
不建模那段时间，直接让它恒为终态：

```c
{ .off = 0x2c, .force1 = BIT(31) },    /* DLL1CR: READY */
```

于是固件里

```c
while (0 == ((*cr) & HPSYS_RCC_DLL1CR_READY)) { }     /* bf0_hal_rcc.c:1424 */
```

第一次判断就通过。

`force0` 用在使用反向逻辑的地方——需要读回 0 才不进入的分支，比如
`LPSYS_AON.SLP_CTRL.SLEEP_STATUS`（`bf0_hal_rcc.c:1714` 在它非 0 时会要求唤醒并等待）。

### 2.3 哪些位需要伪造——**从 HAL 里 grep 出来，不是从手册里猜**

所有会让固件卡死的轮询点都是 grep `while` 找到的。当前强制的位和它们的调用点：

| 寄存器 | 位 | 谁在等 |
|---|---|---|
| `HPSYS_AON.ACR` | 30 `HRC48_RDY`, 31 `HXT48_RDY` | `bf0_hal_hpaon.c:501,514` |
| `HPSYS_AON.ISSR` | 4/5 `HP_ACTIVE`/`LP_ACTIVE` | `bf0_hal_hpaon.c:162,165` |
| `LPSYS_AON.ACR` | 30, 31 | `bf0_hal_rcc.c:1772` |
| `LPSYS_AON.SLP_CTRL` | 4 `SLEEP_STATUS` **清 0** | `bf0_hal_rcc.c:1714` |
| `HPSYS_RCC.DLL1CR/DLL2CR` | 31 `READY` | `bf0_hal_rcc.c:1353,1424` |
| `HPSYS_RCC.HRCCAL1` | 31 `CAL_DONE` | `bf0_hal_rcc.c:2277,2358,2434` |
| `PMUC.LXT_CR` | 31 `RDY` | `bf0_hal_pmu.c:476` |
| `PMUC.LRC10_CR/LRC32_CR` | 31 `RDY` | `bf0_hal_pmu.c:524` |
| `PMUC.VRET_CR` | 31 `RDY` | — |
| `PMUC.BUCK_CR1/BUCK_CR2` | 31 `SS_DONE` / 19 `FORCE_RDY` | — |
| `PMUC.HPSYS_LDO/LPSYS_LDO` | 16 `RDY` | — |
| `PMUC.HPSYS_SWR/LPSYS_SWR` | 31 `RDY` | — |
| `PMUC.DBL96_CALR` | 13 `CAL_LOCK` | — |
| `HPSYS_CFG.IDR` | REVID **必须是 0x03/0x07/0x0f**；SID 必须是 0xc2 | `drv_common.c:712` 的 assert；SDK 字体库 |

### 2.4 两个"读回特定值"的坑

**① `HRCCAL2` 必须读 0。** 它上报校准用的两个计数：

```c
hxt_cnt = HRCCAL2[31:16];  hrc_cnt = HRCCAL2[15:0];   /* bf0_hal_rcc.c:2439 */
```

如果给它置 bit31（看着"像"个状态位），`hxt_cnt` 就成了 0x8000，`cnt_diff = 32768`，
超过阈值 160 → 返回 `HAL_ERROR` → `HAL_Init` 里的 `HAL_ASSERT` → **死循环**。
读 0 则两个计数都是 0，第一轮就 `break` 并返回 `HAL_OK`。

**② `HPSYS_CFG.IDR` 的 REVID 必须是 0x03/0x07/0x0f。** `__HAL_SYSCFG_CHECK_REVID()`
是个 assert，冷启动必走；读 0 直接挂。同一个寄存器的高字节是 SID，SDK 的字体库
按 `0xc2` 认定这是 SiFli 芯片，否则 LVGL 的字体初始化直接失败。

### 2.5 跨寄存器联动：alias 三件套

RCC 的使能位是三个寄存器联动的：

```c
void HAL_RCC_EnableModule(...)  { *esr = (1UL << offset); }   /* 写 ESR */
void HAL_RCC_DisableModule(...) { *ecr = (1UL << offset); }
bool HAL_RCC_IsModuleEnabled(...) { return *enr & (1UL << offset); }  /* 读 ENR */
```

`ESR`/`ECR` 是只写别名，改的是 `ENR` 的位。注意是**整字赋值不是 `|=`**——
当成普通寄存器的话，写一次就把其它所有使能位全抹了。

这在表里直接声明，**不用写 C 代码**：

```c
{ .off = HPSYS_RCC_ESR1, .writeonly = true,
  .alias = HPSYS_RCC_ENR1, .alias_set = ~0u },
{ .off = HPSYS_RCC_ECR1, .writeonly = true,
  .alias = HPSYS_RCC_ENR1, .alias_clear = ~0u },
```

`writeonly` 让读返回 0（和硬件一致），`alias` 把写重定向到 `ENR1`。
（早先这里是四行手写 `switch case`，挪进表里之后，这条关系和其它寄存器并排可见。）

**注意固件有两条使能路径**，两条都要支持：
- `HAL_RCC_EnableModule()` → 写 ESR（走 alias）
- `HAL_RCC_HCPU_enable()` 宏 → 直接 `ENR1 |=`（普通写，表自己处理）

#### 「写 A 清 B」是同一个机制

这颗芯片清标志一律用**独立的清寄存器**，而不是「写 1 清自己」：

| 写 | 清 | 出处 |
|---|---|---|
| `WCR` | `WSR` | `bf0_hal_pmu.c:364-370` |
| `SCR` | `SR` | `bf0_hal_mpi.c:305,313` |
| `ICR` | `ISR` | USART（在设备里单独做，见下） |

前两个位号对齐，直接一个 alias 搞定：

```c
/* WSR 是普通存储，WCR 只写、写进去的位去清 WSR */
{ .off = 0x24 },                                  /* WSR */
{ .off = 0x28, .writeonly = true,
  .alias = 0x24, .alias_clear = ~0u },            /* WCR */
```

**USART 的 ICR/ISR 用不了 alias**，因为位号不对齐（`TCBGTCF` 是 ICR bit7，
`TCBGT` 是 ISR bit25）。它必须按名字逐个翻译，这也是 USART 写成独立设备、
不塞进 regbank 的原因之一。

### 2.6 写钩子：留给表说不清的事

alias 解决了"写 A 改 B"。剩下的是另一类：**写的副作用不是改寄存器，而是改变系统状态**。

目前只有一处——RCC 的时钟寄存器。写 `CSR`/`CFGR`/`DLL1CR` 会改变 CPU 频率，
QEMU 侧的 SysTick 速率必须跟着走（见 §3），这是表无论如何表达不了的：

```c
bool (*write_hook)(SifliRegBankState *s, uint32_t off, uint32_t value);
```

返回 `true` 表示这次写由钩子接管，表不再处理。钩子里可以用
`sifli_regbank_set_bits()` / `sifli_regbank_clear_bits()` 够到别的寄存器。

### 2.7 读钩子与 peer：GTIMR 用的两件东西

§2.6 那个钩子管"写进去的副作用"。GTIMR 要的是反过来的那一种：**值根本不是存储**。
写什么进去都不决定它读回什么，也没有周期性的更新能追上——**两次读之间它本来就该
变**，所以只能在被读的那一刻算：

```c
void (*read_hook)(SifliRegBankState *s, uint32_t off, uint32_t *value);
```

钩子拿到的是"表本来会返回的值"（存位经 force1/force0 之后），可以整个换掉；只改
自己负责的偏移，别的放着不动。目前只有 GTIMR 一个用户（见 §3.3）。

GTIMR 的速率还得看**另一个 bank** 的寄存器（`RTC_CR.LPCKSEL` 决定数晶振还是
RC），于是 regbank 有一个可选的 `peer`：machine 在两边都建好之后用
`sifli_regbank_set_peer()` 接上，**钩子运行时才去读**，不在设置时取值。没有 peer
的 bank 留 NULL，用之前先判空。

### 2.8 未列出的偏移

读 0，并以 `LOG_GUEST_ERROR` 记一笔。加 `-d guest_errors` 就能看到固件碰了哪些
没建模的寄存器——这是找"下一步该做什么"的主要手段。

---

## 3. 时间基准：RCC、SysTick 和 GTIMR

固件里的"一秒"由三样东西决定：CPU 频率（RCC → SysTick）、SysTick 自己的时钟源
（tick clock）、以及 `HAL_GetTick()` 读的那个自由计数器（GTIMR）。**三个都得对**，
而且坏掉的症状都不长在自己身上——下面每小节对应一类。

### 3.1 RCC 决定 SysTick

这是整个模型里唯一一处**跨模块的强耦合**，容易漏。

固件的 `SystemCoreClock` 是它**自己读 RCC 寄存器算出来的**
（`HAL_RCC_GetSysCLKFreq()` → `GetHCLKFreq()`）：

```c
uint32_t r = 48000000;                          /* 默认 */
if (core_id == CORE_ID_HCPU)
    switch (hwp_hpsys_rcc->CSR & 3) {
    case RCC_SYSCLK_DLL1: r = HAL_RCC_HCPU_GetDLL1Freq(); break;   /* = 3 */
    }
return r;                                        /* 再除以 CFGR 的 HDIV，0 当 1 */
```

而 QEMU 侧 SysTick 的速率由 machine 的 `sysclk` 决定。**两者必须一致**，否则固件
以为的 1 ms 不是 1 ms。

SDK 自己的启动流程（`HAL_PreInit` → `HAL_RCC_HCPU_ConfigHCLK(240)`）最后会把
`CSR[1:0]` 切到 DLL1，频率变成 240 MHz。如果 machine 的时钟还停在复位值
48 MHz，**固件里每一个延时都会变成五倍长**。

所以 RCC 表带钩子，在 `CSR`/`CFGR`/`DLL1CR` 被写时重算
（`sf32lb52x_rcc_update_clocks()`，`hw/arm/sf32lb52x-periph.c:217`）。machine 把
`sysclk` 交给每个 bank（只有 RCC 会用它）。

**新频率要用 `clock_update_hz()` 发出去，不能用 `clock_set_hz()`。** 后者只把值
缓存在 clock 对象上，消费者拿到的还是旧值——`clock_set_source()` 只在 clock
被**连接**时复制一次频率，之后不再管，运行中改频率必须靠 `clock_update_hz()`
里那下 `clock_propagate()`。用错了不会报错，只是时基一直按连接时的值走，差一个
比例。这个坑在下面 3.2 真踩过一次。

顺带一个好消息：**频率能自洽**。`HAL_RCC_HCPU_GetDLLFreq()` 从 `DLL1CR` 的
stage 字段反推（`freq = stg * 24M + 24M`），而 `EnableDLL` 写进去的就是
`stg = (freq - 24M) / 24M`。所以只要 `DLL1CR` 是"存写入值 + 强制 READY"，
写 240 MHz 读回就是 240 MHz，不需要额外维护。

**USART 的波特率反而不用管**：`SystemFixClock` 是编译期常量 48 MHz
（`bf0_hal.h:198`），BRR 由它算出来，和 RCC 寄存器无关。

这条耦合现在有守卫：`notes/qtest-sifli.sh` 的 [13] 证改 HCLK 不影响 refclk 的
周期，[14] 证 `SYST_CSR.CLKSOURCE` 一切过去速率就跟着换。

### 3.2 tick clock：SysTick 的另一个时钟源

52 系列上 SysTick **不一定要**拿 HCLK 当基准。固件在 `rt_hw_systick_init`
（`drv_common.c:126`）里按编译期开关挑时钟源，a128r16 这份走的是高精度那条：

```c
HAL_RCC_HCPU_ClockSelect(RCC_CLK_MOD_HP_TICK, RCC_CLK_TICK_HRC48); /* CSR[14:13]=2 */
HAL_Delay_us(200);
HAL_RCC_HCPU_SetTickDiv(60);                                      /* CFGR[21:16]=60 */
HAL_SYSTICK_Config(800000 / RT_TICK_PER_SECOND);                  /* LOAD=799, 1 ms */
HAL_SYSTICK_CLKSourceConfig(SYSTICK_CLKSOURCE_TICK_CLK);          /* refclk，不是 HCLK */
```

48 MHz / 60 = 800 kHz。另两条分支（`BSP_PM_FREQ_SCALING` 用 `32768 / 2`，都没定义
时用 HCLK，`drv_common.c:144-158`）不需要模型额外做什么，但**说明这个频率是固件
选的、不是固定的**——所以模型得按寄存体现算（3.1 那个钩子里一并算），固件启动时
走一遍这棵树、每次 PM 变频再走一遍，钉死常数会在第一次变频后悄悄对不上。
machine 侧是**独立的第二个 Clock**（`systickclk`），接到 systick 的 `refclk`。

链路上两个坑：

1. **`refclk` 没接。** `hw/arm/armv7m.c:463` 只在 `refclk` 有源时才把它转给
   systick；没有源时 QEMU 反过来**强制** `SYST_CSR.CLKSOURCE=1`
   （`hw/timer/armv7m_systick.c:143`、`:207`），于是 SysTick 去数 CPU 时钟而不是
   那 800 kHz。症状是**帧循环快了几十倍**——实测帧间隔 0.13 秒，固件要的是 3 秒。
   固件确实选的是 `refclk`：它写完 CMSIS 的 `CLKSOURCE=1` 之后又用一次读改写把
   bit2 清掉（trace 里 `CTRL=0x7`，随后 `CTRL=0x10003`）。
2. **`clock_set_hz()` 不传播**（见 3.1）。用错了不报错，SysTick 一直按连接时的值
   走。中间试出过一版量到 **41/s**，正好是 32768/800——即 tick clock 从头到尾
   停在 LXT 上，而不是那 800 kHz。

另外得连上游一起补一处：`systick_cpuclk_update()` / `systick_refclk_update()`
（`hw/timer/armv7m_systick.c:217`、`:231`）里那两个 `if` 原本只有注释、**没有
`return;`**，注释写的是"可以忽略另一路时钟的变化"，代码却照样把周期改成自己那
一路——于是**后变的那个时钟赢**。上游没暴露是因为真板子的时钟一般启动后就定了，
而模型会在运行中重调两路。补上之后只有被 `CLKSOURCE` 选中的那一路能改周期。

改完实测：45 秒里 14 帧 `Fill framebuffer`、8 行 `__main loop__`，正是
`mdelay(3000)` / `mdelay(5000)` 在 1 kHz 下的样子（坏着的时候 20 秒才 1 帧）。

`notes/qtest-sifli.sh` 的 [13] 把这个行为钉住了：把 tick clock 程序成 800 kHz
之后再把 HCLK 切到 240 MHz，refclk 的周期必须不变（量法是读两次 `SYST_CVR`
取差，写法上的两个坑都写在那一项里）。**这是本树唯一改动的上游 QEMU 文件**
（`da8df8ee59`），rebase 或摘出去合上游时最容易静默丢掉——丢了 [13] 会挂，
以前没有任何测试会报警。

56x 的 tick 没有固定源：`drv_common.c` 只给 52x/57x 定义
`SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT`，56x 走 `BSP_PM_FREQ_SCALING`
（LXT/2 = 16 kHz，`LOAD=16`）或 HCLK 两路。两路都由 `verify-sifli.sh` 第 13
项用真固件钉住（hello_world；3 秒的 `rt_tick` 差约 3000，tick 源接错时
差值是 0 或几十万）。带 PM 的完整固件会进 standby，模型还没实现
sleep/wake（PC 停在 `sifli_standby_handler`），所以那一版不在这项里。

### 3.3 GTIMR：`HAL_GetTick()` 的自由计数器

`HAL_GetTick()`（`drv_common.c:322`）读 `HPSYS_AON.GTIMR`（`0x500c0034`），一个
自由计数器，按 `t * 1000 / 32768` 折成毫秒（`:357`）。**它必须真的在走**——
当普通寄存器存着（永远读回定值）时 `HAL_GetTick() - Tickstart` 恒为 0，SDK 里
**每一个** HAL 超时都永不触发，等待循环从"超时报错"变成**死循环**。

第一次跑 `example/rt_driver` 就撞上了：串口停在 `msh />`、`__main loop__` 一行
不出、16 张 `screendump` 全黑，而 `-d guest_errors` 里**一条 LCDC/QSPI 的报错都
没有**（只有音频那几个未建模偏移）。看着像 LCD 坏了，其实跟 LCD 无关：

- **定位靠 PC/LR 而不是猜**：`info registers` 看到 PC 在 `HAL_GetTick`、LR 在
  `I2C_WaitOnFlagAndDetectError`；再从 `rt_current_thread`（`0x2000d29c`）读 TCB、
  扫栈上的 flash 返回地址做 addr2line，拿到 `tp_init_thread_entry`
  （`drv_touch.c:489`）→ ft6146 `init` → `read_regs` → `rt_i2c_transfer`。
  **是触摸屏初始化在等 I2C。**
- **屏幕为什么跟着黑**：`tp_init` 是优先号 12 的线程，自旋不让出；优先号 15 的
  `main` 一直就绪但轮不到，优先号 30 的 `lcd_refr` 更不用想——所以 LCD 那边一行
  日志都没有。**同一个模型问题，症状长在一个完全无关的外设上。**
- **修法**：GTIMR 不再是普通寄存器，改成**读钩子现算**
  （`sf32lb52x_hpsys_aon_read()`，`hw/arm/sf32lb52x-periph.c:502`），值就是
  `muldiv64(qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL), hz, NANOSECONDS_PER_SECOND)`。
  两个机制见 §2.7。**不用 timer 是有意的**：要让 32768 次/秒的唤醒去喂一个
  没人轮询的寄存器，不如读的时候算一次——反正两次读之间它本来就该变。
- **速率不是常数**：`sf32lb52x_gtimr_hz()`（`:493`）按 `RTC_CR.LPCKSEL` 在晶振
  32768 和 RC 10000（`HPSYS_AON_GTIMR_LXT_HZ` / `_RC10K_HZ`，`:490`）之间选。
  这个位在 **RTC bank**、不在 AON bank，靠 regbank 的 `peer` 链过去（§2.7）。
  复位时 LPCKSEL 为 0，报 RC 速率——和硬件一致。
- **故意不做的**：RC 那条路还有个分支，固件存了校准值就按校准频率除而不是除以
  10k（`drv_common.c:351`），模型不产生那个值；对着验的固件跑在晶振上。
- **回归检查**：`notes/qtest-sifli.sh` 的 [15] 查它"在计数"，并跟着
  `RTC_CR.LPCKSEL` 在 32768（晶振）/ 10000（RC）之间变频。这一段原先在
  `verify-sifli.sh` 的第 6 项，搬到 qtest 才进得了 CI（verify 的第 7 项会跑
  qtest-sifli.sh，所以那边的覆盖没丢）。
- **当时 I2C 还没有模型**（I2C1–4 在 `0x5009c000` 起），所以触摸屏在 QEMU 里
  用不了——只会干净地超时失败，不把系统挂住。验 LCD 用不着它。它后来有了
  （§10），这条链整个跑通了；但上面这个定位过程成立，跟它有没有模型无关——
  **症状长在 LCD 上，病根在 I2C 上**。

> 日志里 `[152104]` 那样的数字**不是毫秒**：`ulog_get_tick()`
> （`drv_common.c:750`）直接返回 GTIMR 原值，除以 32768 才是秒。当毫秒读会以为
> 固件快了几十倍。

---

## 4. USART 的薄语义

`hw/char/sifli-usart.c`。寄存器定义在 `drivers/cmsis/Include/usart.h`，
**五个系列共享**，所以一个模型管全部。要点：

- **TXE（ISR bit7）恒 1**：没有 FIFO 要填、没有移位寄存器要排空。
- **TC（ISR bit6）复位时置 1，每次写 TDR 后再置 1**，可以由 ICR 清除。
  控制台每一行输出都走这条：
  ```c
  UART_INSTANCE_CLEAR_FUNCTION(&handle, UART_FLAG_TC);   /* ICR |= TCCF */
  __HAL_UART_PUTC(&handle, c);                           /* TDR = ch */
  while (__HAL_UART_GET_FLAG(&handle, UART_FLAG_TC) == RESET);   /* drv_usart.c:263 */
  ```
  最后那行是**没有超时的裸 while**，TC 不置位就是死循环。
- **BUSY（ISR bit16）和 EXR 读 0**：永远没有正在进行的传输。
- 接收一个字节缓冲，RXNE 置位、读 RDR 清位；没被读走时告诉 chardev 先别送。
- `BRR`/`CR2`/`MISCR`/`GTPR`/`RTOR` 只存不生效——波特率、流控、采样点
  都不影响主机看到的一个字符。`CR3` 也只存，**只有 `DMAR`(bit6) 例外**：
  它决定 `dma-rx` 那条请求线举不举（见 §5.1）。

**不用做**：TEACK/REACK（52x 的 `UART_CheckIdleState` 把等待 `#if 0` 掉了）、
DRDR/DTDR（HAL 从不碰）、FIFO 使能（HAL 里没有 `FIFOEN` 写入）。

### 中断

使能位在 CR1，但**状态位不在同一位置**（`PEIE` 是 CR1 bit8，`PE` 是 ISR bit0），
所以中断条件不能写成两个寄存器相与，要一个个判。ICR→ISR 的位映射同理
（`TCBGTCF` 是 ICR bit7，`TCBGT` 是 ISR bit25），按名字翻译而不是移位。

### 接收走 DMA，不走 RXNE 中断

这块板子的控制台**把 uart1 按 DMA 模式打开**（`board.conf` 的
`CONFIG_BSP_UART1_RX_USING_DMA=y`），所以模型里那条 RXNE→中断的路固件根本
不走：字节要经 USART 的请求线 → DMA 通道 → 再由 IDLE 中断反推收到了多少，
才能到 shell。只把 USART 做对，表现是提示符打得出来、敲什么都没反应。

---

## 5. DMA 控制器

`hw/dma/sifli-dma.c`。寄存器定义在 `drivers/cmsis/sf32lb52x/dmac.h`（**每系列
一份**，和 USART 不同），基址由 machine 传进来：DMAC1 在 HPSYS、DMAC2 在 LPSYS。
八个通道，每个通道是一段 0x14 字节的平铺寄存器，不是结构体数组。

### 5.1 请求是电平，不是脉冲

DMA 只有 **64 条按请求号索引的输入线**，不是每个通道一条。这是照着
`CSELRn` 那个请求 mux 建的：控制器只知道"请求号 n 到了"，要知道该哪个通道
干活，得去查 `CSELRn`——**而且每次搬运都重查**，因为 HAL 的
`DMA_AllocChannel` 会挑第一个空闲通道，请求随时可能换通道。

请求线是**电平**：源一直举着，直到消费它的那次搬运发生。这一点是必需的，
不是风格问题——控制台重开时固件会先 `HAL_DMA_Start` 再置 `CR3.DMAR`，而在
那之前到达的字节只能靠"线还举着"被重新发现。所以 `CCR` 的 EN 0→1 和
`CSELRn` 的写入都要**重扫一遍所有请求线**，否则重开后敲的第一个字符会烂在
RDR 里，直到下一次按键才出来。

### 5.2 重入守卫是必需的

搬运一字节靠的是 `address_space_read(CPAR)`，而 CPAR 指向 USART 的 RDR——
那个读会清 RXNE 并调 `qemu_chr_fe_accept_input()`，它**同步**回调进
`sifli_usart_receive()`，把下一个字节放进 RDR、又把请求线举起来，于是嵌套
进入 DMA 处理。

没有守卫的话，嵌套那次会用**还没推进的 CM0AR** 写第二个字节，悄悄把环形缓冲
写坏。所以：

- `req_level[n] = level` 在守卫判断**之前**记录——否则嵌套那次的边沿丢了，
  它带来的那个字节就没人搬。
- 外层在守卫内**循环**搬运，直到请求线落下，把嵌套送来的字节在外层 CM0AR
  已经推进之后消费掉。

每次调用最多搬 `SIFLI_DMA_MAX_DRAIN` 个，剩下的交给 bottom half——粘一大段
文本进来时不该把线程占在那儿搬完。

### 5.3 环形模式必须重装地址，不只是重装计数

CIRC 绕回时，硬件**把 CM0AR 也恢复到通道使能时的值**，不只是 `CNDTR`。
只重装计数的话，缓冲区一绕回就一路往后写：uart1 的 DMA 目标是 RT-Thread 的
64 字节接收环（`RT_SERIAL_RB_BUFSZ`），一次粘 420 字节进去就会踩掉后面
356 字节的堆——表现是 RT-Thread 在 `rt_thread_timeout` 里断言失败然后 hardfault。
所以使能时锁存 `cpar_reload`/`cm0ar_reload`，绕回时一起恢复。

> 顺带一提：64 字节的环装不下 420 字节的粘贴，**真板子也一样丢**（IDLE 只在
> 一批结束时来一次）。这种丢数据是固件缓冲区的性质，不是模型的锅；模型要保证
> 的是**不越界**。

### 5.4 不做的事

- **TEIF 不置位**：模型能搬的东西不会失败。
- **优先级（PL）、CBSR、DBGSEL 只存不生效**：没有竞争的总线要仲裁，也没有
  总线错误要上报。
- **HT/TC 标志照置**（`ISR` 里可见），但通道 IRQ 只在对应的 `TCIE`/`HTIE`/`TEIE`
  置位时才拉高。UART RX 这条路上两个回调都没人接（尽头是弱符号空函数），
  真正干活的是 IDLE。
- **MEM2MEM 会在置 EN 时直接跑完**：这类通道没有外设来举请求线。`drv_lcd_fb.c`
  用了它。CIRC+MEM2MEM 会无限重写同一块缓冲，所以同样受搬运预算限制。
- **CNDTR 为 0 时使能不搬**：56x 的 PTC 代码装载器就是这样启用的——它先把
  表地址写进 HAL 分到的 DMA1 通道的 CM0AR，再使能一个计数为 0 的通道，真正的
  长度由 PTC 程序稍后写进 CNDTR。模型若在使能时无条件搬一次，会把 CM0AR 提前
  推进 4 字节，PTC 表地址就错了一格。`qtest-sifli.sh` 的 [6b] 钉的就是这条。

### 5.5 外挂的 EXTDMA（52x）

`hw/dma/sifli-extdma.c`，`0x5000_1000`，IRQ 77，只有一组寄存器、没有通道。
它做非压缩的 mem2mem 拷贝（LCD 图层搬运），`CCR.EN` 一写就在这次写里拷完。

`ISR` 完成时同时置 GIF/TCIF/HTIF：HAL 的两条等待路径分别轮询 TCIF 和 HTIF，
同步模型没有"搬了一半"的时刻，两个都置才不会让某条路径空转。`CMPRCR.CMPREN`
置位时模型不猜压缩格式，置 TEIF 拒绝，`CNDTR` 保持原值。

56x 的同一外设在 `0x4001_7000`，由 `sifli-ramless.c` 连同 PTC1 一起建模，
所以这个独立设备只在 52x 上实例化。

---

## 6. EZIP（解压加速器）

LVGL 的 GPU 后端、`middleware/ezipa_dec/` 和 DFU 都走它。窗口
`0x50006000`–`0x5000609c`（40 个字），IRQ 89。

### 6.1 完成握手：两个中断寄存器，且都不受 INT_EN 管

HAL 有两条路，等的**不是同一个寄存器**：

| 路径 | 等什么 | 出处 |
|---|---|---|
| `HAL_EZIP_Decode`（轮询） | `while (0 == INT_MASK)` | `bf0_hal_ezip.c:599` |
| `HAL_EZIP_Decode_IT`（中断） | `INT_EN = END\|…`，ISR 里读 `INT_STA` | 同上 `:678`、`:496` |

所以模型完成时**同时**置 `INT_STA` 和 `INT_MASK`，两个都是 W1C、也都不受
`INT_EN` 影响；`INT_EN` 只管中断线（`INT_EN & INT_MASK` 的按位与，电平）。
只做一个是会挂的：轮询那条永远等不到，而它从头到尾没碰过 `INT_EN`。

`EZIP_CTRL` bit0 写 1 启动，模型**在这次 MMIO 写里就解完**——写返回时
`INT_*` 已经置好、IRQ 89 已经拉高，固件接着去取信号量就能过。

### 6.2 输入长度：52x 上 `SRC_LEN` 根本没人写

`HAL_EZIP_MULTI_BLOCK_DECODING_SUPPORTED` 只在 `EZIP_EZIP_PARA_LAST` 存在时
才定义（`drivers/Include/bf0_hal_ezip.h:36`），而 52x 的 `ezip.h` 里没有这个
字段——于是 `HAL_EZIP_Decode` 里写 `SRC_LEN` 的那段**被编译掉了**，寄存器
恒为 0。这不是模型抄近路，是这颗芯片的真实行为。

模型于是从位流自己读长度：

| 模式 | `SRC_ADDR` 指着什么 | 长度从哪来 |
|---|---|---|
| GZIP | 裸 deflate 流 | zlib 解到 `Z_STREAM_END` 自己停 |
| LZ4 | `[LE u32 块长][LZ4 块]` | 先读那 4 字节 |
| EZIP 私有 | 私有比特流 | 交给工具，它自己认 |

**"GZIP 模式"吃的不是 gzip 流，是裸 deflate。** SDK 的资产生成命令是
`ezip -gzip <file> -length -noheader`（`docs/source/zh_CN/app_note/ezip_tool_usage.md`
里写着"4 字节长度后面的都是 gzip 压缩数据，即直接作为硬件 ezip 的输入部分"）
——头已经被剥掉了。示例资产印证了这点：`assets/gzip_input.dat` 里看着像 gzip
头的 `1f 8b 08 08` 其实在注释掉的行里，真正的流是个匿名 deflate 块，而且末尾
还挂着 gzip 的 CRC32/ISIZE（deflate 解码器根本走不到那儿，硬件也照样不管）。
所以模型是 `inflateInit2(&z, -15)`：喂一个完整的 gzip 流给它反而会解错，
这一点和硬件一致。

读取上界是设备属性 `window-bytes`（默认 1 MiB），再被夹到源地址所在内存
区域的末尾。这里有个 `address_space_translate()` 的坑：**它的 `len` 是入出
参**，进来是调用者的上界、出去被 `physmem.c:395` 夹到区域尾；不初始化就拿
栈上的垃圾去夹，结果是随机的 `len == 0`。

### 6.3 私有格式：真的去跑 SDK 的 ezip 工具

SDK 里没有私有格式的软件解码器（`external/ffmpeg/libavcodec/ezipdec.c` 只是
把 packet 拷进帧缓冲）。所以机器属性 `ezip-tool=`（或环境变量
`SIFLI_EZIP_TOOL`）指向 `tools/png2ezip/ezip_linux`，模型用 `g_spawn_sync()`
同步调它：

```
ezip -convert in/image.ezip -spt 1 -dpt 1 -binfile 1 \
     -dec_off_no_header 0 -outdir out
```

两个细节是拿 SDK 自带资产标定出来的，不是猜的：`-binfile 1` 会把扩展名换成
`.bin`（产出叫 `image.bin` 而不是 `image.ezip`）；产出文件前面还有 4 字节容器
头（宽高大端 u16），要跳过再写进 `DST_ADDR`，顺便用它填 `DB_DATA1`。

**调色板流的 alpha 要解两次。** 类型 0x13（PXL_RGB565）的流是调色板索引，
颜色和 alpha 都在表里（B,G,R,A 四项一组，索引流本身不带 alpha）。工具的
RGB565 输出会把 alpha 丢掉、把颜色舍入，所以喂 co-engine 时（§6.5）改用
`-dpt 0` 拿 RGB888，再把表里每一项的颜色改成只剩绿通道 = alpha 字节
（alpha 写 255）、再解一次，取绿通道当覆盖度。AHB 落内存那条路目的地本来
就是 565，保持单次 `-dpt 1`。qtest [9e] 内嵌了 SDK 手表资产
`img_calendar.tmp.c` 的 685 字节位流来钉这条路径。

`window-bytes`（未知长度时的读取上限）默认 1 MiB：整屏表盘的压缩流超过 64 KiB。

**这次调用是在 MMIO 写处理里同步阻塞的**——开发用模型可以接受，但它会让
vCPU 停住几十毫秒；调色板流要跑两次。只有私有格式走这条路。工具路径没给
或者找不到，就记一笔 `LOG_GUEST_ERROR` 照常完成，不挂死。

### 6.4 不做的事

- AEZIP / animation（`AEZIP_CTRL`、`FRAME_*`、`SEQ_NUM`）只存寄存器。
- `OUT_SEL = EPIC` 配非私有格式：HAL 自己就挡掉了（`bf0_hal_ezip.c:103`），
  模型也记一笔 `LOG_GUEST_ERROR`，用 `END` 收尾——**只有私有格式带容器头，
  才知道图有多大**，`ezip_coeng_store()` 靠它算每像素几字节（见 §6.5）。
- `IN_SEL` 选 NAND/QSPI 输入：只做 AHB 输入。
- 多块解码：52x 上本来就编译掉了。

### 6.5 `OUT_SEL = EPIC`：解码结果不落内存，喂给 EPIC 的 2D 流水线

`OUT_SEL = EPIC` 时 `DST_ADDR` 根本不参与——像素进的是 EPIC 的输入，不是地址
空间。所以模型不能像 AHB 那样写内存，而要把解出来的帧**留在 EZIP 里**，等
`epic_run()` 来取。两个设备之间是一条 QOM link（EPIC 的 `ezip` 属性，机器在
`hw/arm/sifli-sf32lb52x.c` 里接上），**不是**让 EPIC 去读 EZIP 的 MMIO 窗口
——那不是内存，按内存读什么也解不出来。

谁吃这份数据由 EPIC 侧决定，两套写法：

- 52x/56x/57x 有全局 `COENG_CFG`：`COENG_CFG.EZIP_EN`(bit0) 置起，
  `EZIP_CH_SEL`(bits[2:1]) 选中某一层的 channel。**channel 不是图层号**：
  HAL 的 `LayerIdx2CH()`（`bf0_hal_epic.c:1445`）把 VL 编成 0、L0 编成 1。
- 58x 没有 `COENG_CFG`：每层用自己的 `CFG.EZIP_EN`（bit31）声明输入来自
  EZIP，`MISC_CFG.EZIP_SEL` 选解码器（`bf0_hal_epic.c:1593-1604`）。
  只看全局寄存器会把 58x 的 EZIP 图层当普通内存层，把压缩流按 ARGB8888
  画成噪声。

**窗口（`START_POINT`/`END_POINT`）在 EPIC 输出模式下确实会写进寄存器**
（`bf0_hal_ezip.c:288-324`），列在 bit31:16、行在 bit15:0。硬件只解这一块矩形
——图层被画布裁掉时用不着整幅图。模型这边宿主工具总会吐整幅，所以按窗口裁。
窗口原点是源图的 `(start_col, start_row)`，也是图层 `TL_POS` 所对应的源坐标：
HAL 的 TL 是**裁剪后**源区的左上角，不是原图 `(0,0)`。于是**未缩放**时帧从
`MAX(TL, 画布TL)` 开始铺；带缩放时帧和普通图层一样过 VL 的变换单元（§7.7）：
窗口起点取 `变换(MAX(TL, 画布TL))`，输出像素先反算成源坐标 `s`，再取帧内
`(s - 起点)` 那个像素，落在窗口外的就不画。HAL 允许缩放 EZIP 图层、只拒绝
旋转它（`bf0_hal_epic.c:6196-6204`），缩放时 `SCALE_RATIO`、`SCALE_INIT`、
`EXTENTS`、TL/BR 照常下发。

**像素按 ARGB8888 喂给 EPIC。** HAL 把 EZIP 图层的格式一律折成
`EPIC_L0_CFG_FMT_ARGB8888`（`bf0_hal_epic.c:722`），而工具产出的是
565/565A/888/888A（见 §6.3 的容器头）。模型按容器头 + 解码长度定出每像素
几字节：

| 字节/像素 | 容器头 format | 布局 |
|---|---|---|
| 2 | 4 | RGB565（无 alpha） |
| 3 | 4 | RGB888（B,G,R） |
| 3 | 5 | ARGB8565（565 小端 + alpha） |
| 4 | 5 | ARGB8888（B,G,R,A） |

565 系按位复制扩成 8888——EPIC 再打包回 565 输出时无损；888/888A 与 EPIC 的
字节序本来就一致，直接搬。**认不出的 format 记一笔并丢帧**，绝不按别的格式硬解。

**解码出来的 alpha 默认参与混合**：`ALPHA_SEL`/`ALPHA_BLEND` 都不置时，模型取
像素自己的 alpha（普通 RGB 源就是 255）。HAL 给这种图层传的是
`EPIC_LAYER_OPAQUE`，于是两个位都不置（`bf0_hal_epic.c:3098`），而 SDK 自带的
`example_ezip` 用例（`example/hal_example/src/example/example_ezip.c`）拿
资产自己算了期望像素，期望值就是按解码 alpha 混到背景上的，所以真机确实在混。

**`OUT_SEL = EPIC` 的作业永远用 `END` 收尾，绝不用错误位。** EPIC 清它的
"EZIP 在跑"标志**只**从完成回调里做（`EPIC_EzipCpltCallback`，
`bf0_hal_epic.c:6138`），而 `HAL_EZIP_IRQHandler` 只在 END 时调这个回调
（`bf0_hal_ezip.c:530`）——报错误位等于让固件永远卡在
`while (epic->coeng_state)`（`bf0_hal_epic.c:4688`）。所以模型这一侧无论
解不出来（缺工具、坏流）还是存不下（认不出的格式），都记一笔 `LOG_GUEST_ERROR`
再用 `END` 收尾：**故障通过日志和"EPIC 找不到帧"两层可见**，而不是靠一个会挂死
的状态位。AHB 那条路的调用方是轮询 `INT_MASK` 的，照旧报 `BTYPE_ERR`/`ETYPE_ERR`
（qtest [7d] 钉着）。

**co-engine 开着却没有解码帧**（EPIC 先跑、EZIP 没跑或解失败）：EPIC 记一笔
`LOG_GUEST_ERROR` 并跳过该图层——绝不拿 `SRC`（那是压缩流地址）当像素读。

---

## 7. EPIC（2D 图形引擎）

52x/57x 在 `0x50007000`、56x/58x 在 `0x40007000`，IRQ 62。寄存器布局有三套
（52x、56x、57x），58x 复用 56x 的 CFG 位域但用自己的一套偏移；选法见 §7.8，
系列细节见 `sf32lb57x-design.md` 和 `sf32lb58x-design.md`。

### 7.1 没有操作码

`EPIC_RUN()` 就是 `COMMAND |= START`（`bf0_hal_epic.c:522`），而 `COMMAND`
只有 `START`(bit0) / `RESET`(bit1)。**硬件没有"这次干什么"这个字段**——一次
作业是什么完全由当时活着的寄存器决定：`CANVAS_*` + `AHB_*` 给出目标矩形、
内存地址、行距和输出格式，各 `Ln_CFG.ACTIVE` 决定哪些图层参与。

模型就照着读题：先把 `CANVAS_BG` 铺满矩形（除非置了 bypass），再按硬件顺序
（L0 是背景先画、VL 是前景后画）把每个 ACTIVE 图层混上去。填充、拷贝、混合
在硬件上本来是同一条路，在模型里也是——`HAL_EPIC_Copy_IT` 和
`HAL_EPIC_BlendStart*` 的差别只是留下的寄存器不同。

### 7.2 为什么必须同步完成

`EPIC_WaitDone()` 在 52x 上是裸 `while (STATUS != 0)`（`bf0_hal_epic.c:4431`）。
更麻烦的是 `EPIC_WaitValidInstance()`：`STATUS != 0` 且存在 RAM shadow 时，它
会把后续寄存器写**改道到 shadow**，然后再调 `EPIC_WaitDone()`——于是模型只要
报"忙"，固件就永久自旋，而且看栈还看不出来。所以 STATUS 恒为 0：活在这次写
里干完。

### 7.3 alpha 的极性由源格式决定

`Ln_CFG` 里有 `ALPHA_SEL`(bit4)、`ALPHA[12:5]`、`ALPHA_BLEND`(bit31)。
HAL 的写法（`bf0_hal_epic.c:1897`、`:4025`）是：

- 源带 alpha 通道（非 RGB565/RGB888/MONO）→ 置 `ALPHA_BLEND`，取
  `px.a * ALPHA / 255`
- 源不带 alpha → 置 `ALPHA_SEL`，用 `ALPHA` 常量
- 整层不透明 → 两个都不置，取像素自己的 alpha（彩色源就是 255）

注意 `ALPHA` 字段在**前两种情况下都会被写**，所以判断顺序是
**先 `ALPHA_SEL`、再 `ALPHA_BLEND`**；反过来会把该逐像素混的图层当成常量混，
而常量恰好也是调用者传的那个值，看起来"差不多对"——qtest 那节就是钉这个的。

**源格式的字节布局**：ARGB8565 是 **3 字节**——565 小端后面再跟一个 alpha
字节，不是 2 字节。A8/A4/A2 只存覆盖度，颜色来自该层的 `FILL` 寄存器；A4/A2
按低位在前打包，每行补齐到整字节。`A8` + `WIDTH=0` 是 HAL 用来画纯色 MONO 的
特殊编码，此时不读内存、颜色取 `FILL`、覆盖度 255。L8 要调色板，仍未做。

**`CFG.FILTER_EN` 是色键，不是缩放插值。** 它和该层的 `FILTER` 寄存器配合：
源像素颜色等于 `FILTER[23:0]` 时整像素跳过、保留目标。这一位在 52x 是 bit15，
56x/57x/58x 因为 CFG 的排版不同在 bit14；各套 decode 各自读自己的位。

**`MASK_*` 是逐像素覆盖度。** `MASK_CFG` 有每层一个使能位（L0=bit2、
L1=bit3、L2=bit4、VL=bit5）、`WIDTH`（字节步进）、`A4`(bit0) 和 `ACTIVE`
(bit28)；源在 `MASK_SRC`，矩形在 `MASK_TL_POS`/`MASK_BR_POS`。默认按
`alpha * mask / 255` 缩放图层 alpha，`OVERWRITE`(bit1) 则用遮罩值直接替换。
矩形是**画布坐标**，不随图层的旋转/缩放走（`rotate_and_mask_demo()` 正是把
遮罩贴在画布上）。A4 遮罩和 A4 源一样低半字节在前。矩形外的像素覆盖度按 0
处理——图层被裁到遮罩矩形，HAL 也总是把矩形摆成遮罩缓冲的整幅范围
（`bf0_hal_epic.c:3289`）。

### 7.4 `CANVAS_BG` 的两个 bypass 位

`BG_BLENDING_BYPASS`(bit24，SDK 里就是这个叠了两个 BG 的拼写)、
`ALL_BLENDING_BYPASS`(bit25)，**任一个置起都不清画布**。拷贝那条路置
`ALL_BLENDING_BYPASS` 且把 `CANVAS_BG` 留在 0——照清不误的话，会把马上要读的
目标先擦掉。

### 7.5 仍不做的事（记一笔、照常置 STATUS=0，但画出来的是错的）

镜像（`VL_MISC_CFG.H_MIRROR`/`V_MIRROR`：HAL 支持，但 SDK 自己的驱动没有一处
置它）、YUV 输入、dither、L8 源格式（要调色板）、co-engine 图层的
**旋转**（HAL 自己就拒，见 §6.5），以及
`AHB_CTRL.DESTINATION = LCD`（只做写内存）。VL 的旋转和缩放、co-engine 图层的
**缩放**、图层遮罩（`MASK_*`，§7.3）都**不在**这一类了，见 §7.7 和 §7.3。

**遇到这些也照常完成**是刻意的：作业用了它们，固件就在等它，卡死比画错更难
查。L1/L2 在这颗芯片上不存在（HAL 为 `SF32LB52X` 定义 `EPIC_L2_L1_INVALID`，
`bf0_hal_epic.c:154`），寄存器存着但够不到。

### 7.6 co-engine：图层的输入来自 EZIP（已做）

`COENG_CFG.EZIP_EN` 置起时，被 `EZIP_CH_SEL` 选中的那一层**不从 `SRC` 取像素**
——它的输入是 EZIP 解码出来的帧。`VL_SRC` 这时仍然指着压缩流，照普通图层读会
把位流当像素画。**58x 没有 `COENG_CFG`，改由每层 `CFG.EZIP_EN`(bit31) 点名**
（见 §6.5）。模型从 EZIP 设备的 link（属性 `ezip`，机器接的）取帧，几何和
alpha 的规矩见 §6.5；没有帧可用时记一笔并跳过该层。

只有 `CH_SEL` 指到的那一层吃 co-engine，其余照旧读 `SRC`。带缩放时这条路和
普通内存图层共用同一套反算（`epic_vl_transform_apply()`），只是采样点换成帧内
下标——见 §6.5 和 §7.7。HAL 拒收 co-engine 图层的旋转，所以旋转那条不用担心。

### 7.7 VL 的旋转与缩放（已做）

52x 只有 VL 带变换单元；56x/58x 的 L2 和 VL 都能变换；57x 的 L2 是矩阵层
（没有 EXTENTS/ROT/SCALE 块），只有 VL 带变换。`VL_ROT`、`VL_ROT_M_CFG1/2/3`、
`VL_SCALE_RATIO_H/V`、`VL_SCALE_INIT_CFG1/2`、`VL_EXTENTS`、`VL_MISC_CFG` 是
变换层专属的，L0 和 57x 的 L2 没有这套。HAL 在 CPU 上把正变换算完，把结果当
寄存器留给硬件（`bf0_hal_epic.c:2506-2966` 算、`:3145-3250` 写）；硬件反过来按
输出像素逐个反算源坐标。模型做的是同一件事。

**读题。** 这些寄存器一旦不表示"原样"，VL 图层就走变换那条路：

| 寄存器 | 意思 |
|---|---|
| `ROT.DEG_FORCE` / `ROT_DEG` / `ROT_M_CFG1.M_MODE` | 有旋转 |
| `SCALE_RATIO_H/V` ≠ `0x10000`、`SCALE_INIT_CFG1/2` ≠ 0 | 有缩放 |

三者都不成立时走原来的矩形快路径，逐字节结果不变——[8]/[8b] 和 `example/hal/epic`
那四个采样点钉的就是这条。

**反算。** 对画布上属于该图层的像素（相对左上角偏移 `l`）：

```
r        = (SCALE_INIT + l * SCALE_RATIO) >> 16          // 未旋转的源坐标
source   = R(-ROT_DEG) * (r - PIVOT) + PIVOT - SRC_TL    // 有旋转时
```

`r` 的表达式不是猜的：`EPIC_CalcDecImgArea()`（`bf0_hal_epic.c:3755`）给
co-engine 算窗口起点时用的就是 `(start_col * scale_x + scale_init_x) >> 16`，
`start_col` 正是像素相对图层 `TL_POS` 的偏移。旋转那一步是 HAL 正变换
（`TRANSFORM_POINT`，`bf0_hal_epic.c:1301`）的逆：源点 `u` 落画布
`TL + (R(θ)·(u + SRC_TL - PIVOT) + PIVOT) / 缩放`。`ROT_M_CFG2` 是 pivot、
`ROT_M_CFG3` 是旋转前的源图左上角，都以图层左上角为原点、11 位有符号
（52x 起才有符号，55x 的正寄存器容不下负值，HAL 为此加了 `d2/d3` 平移，
`bf0_hal_epic.c:2627-2680`）。

**角度与 sin/cos。** `ROT_DEG` 的单位是**整度**：HAL 的输入是 0.1 度，它先除以
10 再下发，遇到恰好 0/90/180/270 会 +1 让象限确定（`bf0_hal_epic.c:2551`）。
HAL 还把 `|sin|`/`|cos|` 强行放进 `VL_MISC_CFG` 的 `SIN_FORCE_VALUE`/
`COS_FORCE_VALUE`（Q1.12，即 HAL 里 Q1.15 表右移 3 位，`EPIC_SIN_COS_FRAC_BIT`
与 `EPIC_VL_MISC_CFG_SIN_FRAC_BIT` 之差），符号由 `ROT_DEG` 的象限给。模型照
这个读；只有 `DEG_FORCE` 没置时才退回去按角度现算。

**采样是双线性。** `VL_FILTER`/`CFG.FILTER_EN` 不是插值开关：那个 FILTER 寄存器
装的是 RGB，作用是色键（源色等于它就跳过，见 §7.3）。反算保留 16.16 的小数
部分：非旋转图层取 8 位权重、旋转图层取 12 位，每个轴分别对 2x2 采样做
`(a*(D-w) + b*w + D/2)/D` 的定点混合。采样坐标夹在 `EXTENTS` 的
`max_col/max_line` 内；旋转图层还要求完整的 2x2 足迹都在框内，否则该像素不画。

**合成按 straight alpha。** 目标像素自带 alpha 时，混合要把它的覆盖率算进分母：

```
out_a   = a + dst_a * (255 - a) / 255
out_rgb = (src * a * 255 + dst * dst_a * (255 - a)) /
          (a * 255 + dst_a * (255 - a))
```

分母为 0（源和目标都全透明）时保留源色、不除。旧的逐通道 `/255` 只在目标
alpha=255 时与它等价。

**源外怎么办。** 只画 `EXTENTS` 框住的那块源区——它就是 HAL 裁好的
`clip_area`，也是它交给 co-engine 的窗口边界（`bf0_hal_epic.c:3145`、
`:3755`）。反算落在框外的输出像素原样留下，不取样、不混。

**co-engine 图层走同一套反算。** `COENG_CFG` 把某层的输入换成 EZIP 解码帧时
（§6.5/§7.6），若该层带缩放，反算不变，只是把"在 `SRC` 里按 `(sx, sy)` 取样"
换成"取帧内 `(sx - origin_x, sy - origin_y)`"，其中 origin 是
`变换(MAX(TL, 画布TL))`——帧本身就是 HAL 按同一份 `clip_area` 裁出来的窗口
（`EPIC_CalcDecImgArea()`，`bf0_hal_epic.c:3696-3790`），所以帧边界就是读取的
边界，落在帧外的输出像素不画。旋转对 co-engine 图层不可达
（HAL 入口就拒，`bf0_hal_epic.c:6200`）：真遇到带角度的寄存器组，模型记一笔并
按未变换画，不猜。

**SCALE_RATIO 为 0 算"没缩放"。** HAL 给不缩放的图层写的永远是
`EPIC_SCALE_1`（`bf0_hal_epic.c:3375-3379`，`EPIC_ContResetVideoLayer` 也一样，
`:3479-3483`），从不下发 0。按变换读 0 会把整个矩形塌到一个源像素上，所以模型把
0 当作"没有缩放"——[9b] 那段手写的寄存器组正是这种情况。

**验证。** `notes/qtest-sifli.sh` 的 [8c] 各跑一次 90° 旋转和 2× 放大，期望像素
手工可推（见那节的注释）；[9b] 钉 co-engine 的未变换那条，[9d] 在同一个窗口上
加一条横向 2× 钉带缩放的 co-engine 那条。真机固件那一侧现在
有了 co-engine 缩放的样本：`example/rt_device/gpu/single_mode` 的
`scale_down_demo()` 依次跑 `multiple = 1/2/3`（`src/main.c:534-552`），模型把
`buffer0` 抓出来、宿主解码同一份资产逐像素比对——1× 与改动前逐字节相同，2×/3×
与寄存器反算的采样完全一致（跑法见 `notes/build-and-verify.md`）。旋转仍没有
可比对样本：SDK 里真做旋转的例程（`single_mode` 的旋转+mask、LVGL 那条
`lv_draw_epic_img.c` → `HAL_EPIC_Adv`）只把结果打到 LCD 上，既不打印校验和也不
比期望像素，`docs/source/en/hal/epic.md` 也没有逐像素算法的描述。

### 7.8 三套寄存器布局

`hw/display/sifli-epic.c` 里的 variant 表把差异收成四样：decode、图层表、
全局寄存器偏移、几何字段宽度。52x 和 56x 各有自己的 decode；57x 是第三套
CFG 排版（FORMAT 4 位、ALPHA_BLEND 在 bit13、WIDTH 15 位@16、ACTIVE 在
bit31），必须单独 decode；58x 复用 56x 的 decode，几何仍用 52x 的宽度。

| | 52x | 56x | 57x | 58x |
|---|---|---|---|---|
| 图层 | L0/VL | L0/L1/L2/VL | L0/L1/L2/VL | L0/L1/L2/VL |
| 可变换 | VL | L2/VL | VL | L2/VL |
| MASK | 0x0c0 | 0x0c0 | 0x0e0 | 0x0c0 |
| COENG | 0x0d0 | 0x0d0 | 0x0f0 | 没有 |
| AHB | 0x0f8 | 0x0f8 | 0x15c | 0x0d8 |
| VL 变换 | 0x108 | 0x108 | 0x16c | 0x0e8 |
| L2 变换 | — | 0x11c | — | 0x0fc |

57x 在 co-engine 和 AHB 之间插了 JPEG/解压/颜色矩阵三块，所以 MASK 之后的
寄存器整体后移；它的 L2 是矩阵层，没有 EXTENTS，`SRC/FILL/FILTER/MISC` 比
52x/56x 低 4 字节。58x 则相反：去掉了 co-engine，AHB 提前到 0xD8，MASK 还在
52x 的位置。`DEG_FORCE` 只有 57x 在 `VL_ROT` 的 bit12，其余系列在
`MISC_CFG` 的 bit29。

qtest 按机器分组钉这些差异：`[57-3]` 验 57x 的 L2 偏移、MASK 0xe0、13 位
坐标和 `VL_ROT` 里的 DEG_FORCE；`[58-4]` 验 58x 的 L2 变换寄存器 0xfc/0x108。

---

## 8. 内存：PSRAM 与两条地址通路

### 8.1 PSRAM 就是一块 RAM

`mem_map.h` 把 PSRAM 挂在 QSPI1 的容量上（`PSRAM_BASE 0x60000000`，
`PSRAM_SIZE = BSP_QSPI1_MEM_SIZE`），所以容量是**板子属性**，做成 machine 属性
`psram-size`，默认 16 MB——`sf32lb52-lcd_a128r16` 的板子配置就是这个数。

**MPI1 本身可能是 flash，也可能是 PSRAM。** 板子的 `BSP_MPI1_MODE`（NOR /
NAND / PSRAM / OPSRAM / HPSRAM / LEGACY / HYPERBUS）决定 0x1000_0000 这块
CBUS 窗口后面接的是什么。a128r16 的 MPI1 是 HYPERBUS PSRAM，ptab 的代码分区
写着 `exec: {region: psram1}`：启动时把代码从 NAND/NOR 拷到 PSRAM，在 **CBUS
0x1000_0000** 执行；链接脚本的 PSRAM 数据在 **SBUS 0x6040_0000**。n16r8 的
MPI1 是 OPSRAM，但代码分区在 MPI2 的 NOR 上 XIP（见下一段）。所以 machine
默认把 MPI1 当 RAM（`mpi1-psram`，默认 on），0x1000_0000 和 0x6000_0000 是
同一块 PSRAM；MPI1 是 NOR 的板子用 `mpi1-psram=off` 换成只读 flash。

**MPI1 和 MPI2 是独立窗口，启动代码不一定在 MPI1。** n16r8 的 NOR 挂在 MPI2，
ptab 把代码分区放在 `MPI2+0x20000`（`0x1202_0000`），MPI1 仍然是 8 MB PSRAM。
所以 `flash-base` 命名的是启动代码分区（向量表和加载地址），不是“MPI1 窗口
基址”；MPI1 的 CBUS 视图永远是 `0x1000_0000`，不随 `flash-base` 移动。

模型侧只有 `memory_region_init_ram()`。把它拉起来是 MPI 的事（读延迟、写延迟、
QSPI 模式），HAL 问的那些寄存器 RCC/MPI 那几张表已经在答了；固件认为它起来了
之后，对这块内存做的事就是普通的 load/store。

**`hello_world`（a128r16 那份）的数据区用不到它**：它的 `.RW_PSRAM_NON_RET`
段长度是 0，所以第 9 项检查没往 PSRAM 数据区放东西；但代码本身就在 MPI1
PSRAM 里执行（ptab 的 `exec: {region: psram1}`），这也是 machine 默认
`mpi1-psram=on` 的原因。`example/rt_driver` 和 `example/hal/epic` 才是真往里放东西的
（EPIC 的 0x868a0 字节三个 buffer；rt_driver 的 351000 字节显存 = 390×450×2，
RGB565），加 PSRAM 就是为了让它们能跑。

### 8.2 SBUS 是同一块内存的第二个地址

**同一个 buffer，交给 EPIC 的两个寄存器，地址形式不一样：**

| 寄存器 | HAL 怎么写 | 出处 |
|---|---|---|
| 图层 `VL_SRC`/`L0_SRC`/`MASK_SRC`/`Y_SRC`… | `HCPU_MPI_SBUS_ADDR(config->data)` | `bf0_hal_epic.c:1885,2070,3050,3357,3535,4015` |
| `AHB_MEM`（输出） | 裸指针 `(uint32_t)output->data + offset` | `bf0_hal_epic.c:2255,2377` |

原因是 MPI 要能分辨"这次访问是 CPU 发的还是外设发的"：flash 在 MPI 的 CBUS
窗口 0x1000_0000，外设读它时 HAL 把地址 **+0x50000000**
（`HPSYS_MPI_MEM_CBUS_2_SBUS_OFFSET`）再给出去，落进 SBUS 窗口。
`HCPU_MPI_SBUS_ADDR` 只对 MPI CBUS 窗口里的地址做这个加法，别的原样传出去——
PSRAM 指针不加，`AHB_MEM` 更是根本不走这个宏。

**两个地址指向同一块物理内存，CPU 两个都能用，外设只走 SBUS。** 所以模型不在
设备里做反算，而是把别名直接映射进 machine 的地址空间
（`memory_region_init_alias()`）：

| MPI 存储 | CBUS 地址 | SBUS 地址 |
|---|---|---|
| 52x MPI1 PSRAM（默认） | 0x1000_0000 | `[0x6000_0000, 0x6100_0000)`，16 MB，同一块 RAM |
| 52x MPI1 NOR（`mpi1-psram=off`） | 0x1000_0000 | `[0x6000_0000, 0x6040_0000)`，4 MB（别名覆盖的代码分区）；PSRAM 是另一块 |
| 52x MPI2 NOR（n16r8） | 0x1202_0000 | `[0x6202_0000, 0x6202_0000+flash-size)`，和 MPI1 PSRAM 同时存在 |
| 56x MPI1 PSRAM | 0x1000_0000 | 0x6000_0000，8 MB；CBUS 视图只有 MPI1 窗口的 4 MB |
| 56x MPI3 flash | 0x1400_0000 | `[0x6400_0000, 0x6500_0000)`，16 MB |

不管哪种，machine 都是同一段 `memory_region_init_alias()`：把一块存储同时挂到
它的 CBUS 和 SBUS 地址上。`mpi1-psram` 只决定 0x1000_0000 背后是 RAM 还是
ROM，不改变挂法。52x 的启动 flash 独立于 MPI1：`flash-base` 不在 MPI1 窗口
时，machine 在它那里建 ROM，并按 `+0x50000000` 建 SBUS 别名，MPI1 照常按
`mpi1-psram` 建——n16r8 的 MPI2 NOR 和 MPI1 PSRAM 就是这样一起用的。两个
地址读到同一份字节，EZIP/EPIC/LCDC/DMA 这些读 guest 内存的模型直接拿寄存器里
的地址去读，不需要各自维护翻译开关。
`notes/qtest-sifli.sh` 的 [7e] 在 52x（PSRAM、MPI1 NOR、MPI2 NOR 三种配置）
与 56x 上各钉一遍：两个地址读到同一份、写一边另一边立即可见、EZIP 用 SBUS
地址能解出流。

56x machine 还拒绝会让 flash 和 PSRAM 互相遮住的 `flash-base`，开区间
`(0x10000000 - flash-size, 0x10000000 + psram-size)`：下界是镜像尾部伸进
PSRAM 的 CBUS 窗口，上界是 flash 的 SBUS 别名落进 PSRAM。默认 0x14000000
在区间外。检查放在 machine init，`-M` 属性的应用顺序不影响结果。

**还有第三条路：根本不经过地址。** 图层被 EZIP co-engine 接管时（§6.5/§7.6），
像素来自 EZIP 设备里那份解码帧，`SRC` 只是压缩流地址、不参与取像素。这条路上
既没有 SBUS 别名也没有 `AHB_MEM` 的事，两个设备之间是一条 QOM link。

### 8.3 NOR 模式下别名为什么只到 0x6040_0000

只有 NOR 模式需要这条限制：MPI1 窗口里的 flash 和 0x6000_0000 的 PSRAM 在
平坦地址空间里重叠。验收板的 `__PSRAM_BASE` 是 **0x6040_0000**，PSRAM 数据区
从 4 MB 处才开始，所以别名取 MPI1 窗口的前 4 MB：
```c
#define SIFLI_SBUS_FLASH_ALIAS_SIZE 0x00400000u
```
并用更高的 subregion 优先级压住 PSRAM region 的前 4 MB；0x6040_0000 起照常
读写。

PSRAM 模式没有这个问题：0x1000_0000 和 0x6000_0000 本来就是同一块 16 MB
RAM，两个地址都挂满。56x 也没有：PSRAM 在 0x6000_0000（CBUS 视图
0x1000_0000，只到 MPI1 窗口的 4 MB），flash 别名在 0x6400_0000，互不重叠。
52x 的 MPI2 NOR 也没有：别名在 0x6202_0000，PSRAM 的 SBUS 视图只到
`0x6000_0000 + psram-size`，machine 在启动前检查两者不重叠，别名按
flash-size 挂满，不受 4 MB 限制。

一个副作用：NOR 模式下 52x machine 的 PSRAM region 仍从 0x6000_0000 建，
mtree 里两边都看得见；实际访问 `[0x6000_0000, 0x6040_0000)` 按别名走 flash。
验收固件的 PSRAM 数据都从 0x6040_0000 起，不受影响。超过 4 MB 的 flash 地址
在 SBUS 空间里会和 PSRAM 数据重叠，一个平坦地址空间表达不了；这棵树里没有
固件这么干。真要做全得给外设单开一个 SBUS 的 `AddressSpace`。

---

## 9. LCDC 与面板（显示）

`hw/display/sifli-lcdc.c`（控制器，machine 建；52x/57x `0x50008000`、56x/58x
`0x40008000`，IRQ 63）+ `hw/display/sifli-lcd-panel.c`（面板，`-device`）。
控制器有 `variant` 属性：52x/56x/58x 用同一套偏移，57x 的配置寄存器整体前移
（`LCD_CONF` 0x70、`SPI_IF_CONF` 0x8c、`DPI_CTRL` 0xc0，`TCON_IF_CONF3/4` 在
0x110/0x114）。57x 的 `LAYER0_CONFIG` 也换了一套字段：`WIDTH` 是 15 位、
`ACTIVE` 在 bit29（其余系列 13 位 / bit28）。这些位置全部从 variant 取。
画面直接进 QEMU 的显示控制台，`-display sdl` 就是屏幕。

### 9.1 两条互不相干的路径

```
(a) 命令/读数路径  LCD_WR + LCD_SINGLE   —— 控制器跟**面板**说话，不碰内存
(b) 帧路径         COMMAND.START         —— 控制器是 AHB 总线主控，自己取显存
```

**(b) 不经过我们的 DMA 模型**：LCDC 自己按 `LAYER0_SRC` 去 AHB 上取像素
（`bf0_hal_lcdc.c:1692`），所以模型直接用 `dma_memory_read()` 读 guest 内存。
这也是为什么刷屏链路完全不依赖 DMAC——调试时别往 DMA 那边找。

### 9.2 帧路径

固件侧 `LayerUpdate()` 配 `LAYER0_CONFIG`（源格式 + **字节**行距）、`LAYER0_SRC`、
`TL/BR_POS`，然后 `COMMAND.START` 一写，硬件送完一整帧才置 `IRQ.EOF`。

**`LAYER0_SRC` 指的是这一块自己的首像素，不是显存基址。** 取数地址是

```
SRC + (y - y0) * stride + (x - x0) * bytes_per_pixel
```

`TL/BR` 只决定画到屏幕哪儿。这条不是我猜的：`SetupLineIrq()`
（`bf0_hal_lcdc.c:1150-1165`）为了用 bus monitor 抓住这一层的读，先把
`data_area` 的角点减掉再算预期地址；`drv_lcd` 也是把脏矩形的首像素指针交给
`LayerUpdate` 的（`drv_lcd.c:1503`、`:3290`）。**照基址去读会画出一片黑**，
而且全屏刷新时两种解释恰好重合，所以只有部分刷新才暴露——写测试时专门验它。

两个字段容易记反：

| 字段 | 含义 |
|---|---|
| `LAYER0_CONFIG.WIDTH`（bit13，13 位；57x 15 位） | **字节**行距，不是像素数（`:1661`） |
| `LAYER0_SRC_ADDR_Pos` | **0**（`lcd_if.h:291`），所以寄存器里就是裸地址 |

**源格式和输出格式是分开的**：`LAYER0_CONFIG.FORMAT` 是源（`drv_lcd` 按
`RTGRAPHIC_CTRL_SET_BUF_FORMAT` 设成 RGB565/RGB888），面板侧输出由 `LCD_CONF`
的 `SPI_LCD_FORMAT` 决定。转换是硬件做的，所以模型自己做 RGB888→RGB565。
RGB888 在内存里是 **B,G,R**（小端），别按 R 开头解。

**压缩层（56x/58x）**：`LAYER0_DECOMP`（偏移 `0x034`）的 bit0 打开时，这一层
在内存里不是 RGB565 而是 EXTDMA 压出来的 12-bit 流：每行四个像素打成 6 字节
（每像素 RGB444，小端），`LAYER0_CONFIG.WIDTH` 仍是**压缩后**的字节行距（390
像素是 588 字节）。模型按 6 字节一组取 4 个 12-bit 值，按位复制扩回 RGB565。
打包和拆包必须互为逆运算；与硬件量化器不必逐位一致，因为固件只把这块内存
交给自己的 LCDC 解压，从不按像素读回。

**影子显存是必需的**，不是优化：LVGL 每次只送脏矩形，没有影子的话屏幕只会
留下最后那一小块。推画面用 `qemu_create_displaysurface_from()` 零拷贝包一层
（`ramfb.c` 的路子）+ `dpy_gfx_update_full()`，**不需要定时器**——UI 自己以
30–60 Hz 轮询 `gfx_update`。

**SBUS 别名由 machine 映射**：`LAYER0_SRC` 在 HAL 里过了一道
`HCPU_MPI_SBUS_ADDR()`（`bf0_hal_lcdc.c:1727`），显存落在 flash 时寄存器里拿到
的是 `+0x50000000` 之后的地址。machine 把这个别名直接映射到同一块 flash
（§8.2），所以模型按寄存器里的地址取数就行，不需要反算。

**帧也可以由 `DPI_CTRL.DPI_EN` 触发**（plain DPI 屏）：写这一位等于 START，
模型走同一条 `send_frame()`；`SETTING` 的 DPIL 掩码打开时，写这一位还会把
IRQ 的 bit2/bit18（DPIL 的 STAT/RAW）置起来，对应 HAL 的同步等待。56x
ramless 的帧入口又不同，见 §9.6。

### 9.3 EOF 中断是命门，不是可选项

驱动匹配上之后 `drv_lcd.assert_timeout = 1`，而 `draw_core` 里
`rt_sem_take(&draw_sem, MAX_LCD_DRAW_TIME)` 一超时就 `RT_ASSERT(0)`
（`drv_lcd.c:1728-1736`）。而放行这个信号量的正是 EOF：

```
IRQ.EOF → HAL_LCDC_IRQHandler → LCDC_TransCpltCallback → SendLayerDataCpltCbk
        → rt_sem_release(&draw_sem)
```

所以模型不能"把 START 收下就算了"——**必须在写 START 时就把整帧做完并置 EOF**，
固件才不会被断言打死。`IRQ` 是**写 1 清**、不是读清：HAL 既裸轮询它
（`bf0_hal_lcdc.c:2026`）又把读到的值写回去清（`:5784`），读清会让轮询死循环。

> 56x 的 ramless DPI 是例外：LCDC 没有 EOF 可等，放信号量的是 PTC1 中断，
> 见 §9.6。EPD 也是例外，但原因不同：它的驱动在上一帧的 EOF 回调里发下一帧，
> 同步交付会让 HAL 在仍持锁时重入并断言；模型把 EPD 的 EOF 放到 1 ms 虚拟
> 定时器上，`START` 写完后 IRQ 先是 0，下一拍才置位。见 §9.7。

固件会等的两个 BUSY 位（`STATUS.LCD_BUSY`、`LCD_SINGLE.LCD_BUSY`）**恒读 0**，
`WaitBusy()` 和 `WAIT_LCDC_SINGLE_BUSY()` 第一次判断就过，不必跑满超时。

### 9.4 面板为什么做成 `-device`

不同板子接不同型号的屏，**ID 和分辨率都不一样**，而在设备里硬编码就不是
"换命令行就能换屏"了：

```bash
-device sifli-lcd-panel                                   # 默认就是 a128r16 的 CO5300
-device sifli-lcd-panel,id=0x60834200,width=480,height=272
```

**名字说的是"什么"，不是"哪颗芯片"。** SDK 里躺着十几个面板驱动（co5300 /
co5300_dual / sh8601 / sh8601a / st7789h2 / st7789v / ft2308…），但它们落到这个
模型上的差别只有三样：ID 值、ID 在哪个寄存器、屏多大。`ft2308` 的 ID 寄存器在
`0x0400` 而非 `0x04`，各家的 ID 值互不相同（a128r16 这颗 CO5300 是 `0x331100`，
别的板子那颗是 `0x530001`），`sh8601` 的驱动压根不作读——它直接返回常量，因为
那块屏没有可读的 ID。所以按芯片分设备只是把同一段代码抄十几遍，**做成属性就够**。

这么叫还顺带把两个 "panel" 分开了：`sifli-lcd-panel` 跟 `sifli-lcdc` 成对，
不至于和 `hw/input/touch-panel.c` 那个触控的 panel 看混。

**面板比 LCDC 晚 realize，所以只能由面板反向注册。** `-device` 的处理在
`machine_run_board_init()` **之后**（`system/vl.c:2751` vs `:2716`），LCDC 在
自己 realize 时看不到面板。于是面板 realize 里反过来调
`sifli_lcdc_set_panel()`，把尺寸带过去。

**分辨率只能由面板给**：`LCD_CONF` 只有格式/接口字段、没有分辨率；
`CANVAS_TL/BR_POS` 写的是刷新脏矩形，不是屏的物理尺寸。忘了 `-device` 的话
模型打 `LOG_GUEST_ERROR`（带 "pass -device sifli-lcd-panel"），固件自己也会打
`unknow lcd!`，屏幕黑但不崩——两条都值得留痕。DSI video 是例外：它的面板不在
QSPI 上，模型从 `DPI_IF_CONF4` 的 HAW/VAH 取尺寸（§9.8）。

面板侧**不建模 QSPI 协议、不建模命令序列、不建模面板 GRAM**：初始化的那一长串
`LCD_WriteReg` 收下丢掉，QEMU 控制台的 surface 就是 GRAM。

### 9.5 读数路径：面板对固件唯一要回答的问题

固件只是问"你是谁"。这一路要看清楚**模型怎么知道固件在读哪个寄存器**：

```
co5300.c:291   LCD_ReadID()  → LCD_ReadData(hlcdc, 0x04, 3)
co5300.c:415   LCD_ReadData()→ HAL_LCDC_ReadU32Reg(hlcdc, (0x03<<24)|(0x04<<8), buf, 3)
bf0_hal_lcdc.c:2793  HAL_LCDC_ReadDatas()  ── SPI 分支 ──
    清 SPI_IF_CONF.SPI_CS_AUTO_DIS(bit27)   ← 事务开始
    SendSingleCmd(addr, 4)                  → LCD_WR = 命令字
                                            → SPI_IF_CONF.WR_LEN = 3
                                            → LCD_SINGLE = WR_TRIG(bit1)
    置 bit27；SPI_IF_CONF ← RD_LEN=2
    LCD_SINGLE = TYPE|RD_TRIG(bit0|bit2)    ← 面板此刻把 3 字节摆上总线
    data = LCD_RD   → 按小端拆成 3 字节
```

两个关键点：

1. **读发生时 `LCD_WR` 里还留着命令字**（`SendSingleCmd` 先写 `LCD_WR` 再写
   `LCD_SINGLE`，中间没人碰）。所以模型能看见在读哪个寄存器：
   `reg = (cmd_word >> 8) & 0xffff`。字节数不在命令字里，在 `SPI_IF_CONF.RD_LEN`。
2. **`SendSingleCmd` 在 `bytes_gap_us > 0` 时逐字节写 `LCD_WR`**，那时只留最后
   一字节。所以模型盯 `SPI_CS_AUTO_DIS` 的 1→0 边沿重置累加器，并在
   `WR_LEN == 0` 时把字节左移拼起来。CO5300 走整字路径，但别的屏不一定。

**为什么"寄存器 → ID"就够覆盖所有能选的屏**：把 SDK 里 ~48 个面板驱动的
`ReadID` 过了一遍，这个 SoC 上能选的 SPI/QADSPI 屏只有两种写法——直接返回
寄存器读到的值（CO5300、ST7789H2），或返回驱动里写死的常量（GC9A01A、GC9107、
NV3041A、SH8603B、SPD2012、FT2308…）。两种情况下"面板返回自己的 ID"都是对的。
（例外是 ST7789V 那种对读到的值做位运算的，它在本 SoC 上不可选。）

⚠️ a128r16 这块屏的 ID 是 **`0x331100`**，不是 `0x530001`：`co5300.c:45-56` 按
模组挑 ID，`AM196Q…`/`H0198S…` 一个都没定义，于是落到 `#else` 分支。模型不能
偷懒——读回的 3 字节必须真的是 `0x331100`。

### 9.6 56x/58x：ramless DPI（PTC1 + EXTDMA）

56x 的 RGB 屏（板子 `sf32lb56-lcd_n16r12n1` 的 HTM-H070A20，1024×600）没有
GRAM。58x 的 RGB 屏走同一条路（PTC1 `0x40020000` + EXTDMA `0x40017000`，
IRQ 68），只是外设窗口不同。LCDC 扫的是 SRAM 里的行缓冲，PTC 程序按帧把行
缓冲从 PSRAM 的显存里重新填满，填数由 EXTDMA 做。于是 **一次 draw 的完成信号
来自 PTC1 中断，不是 LCDC 的 EOF**：

```
EXTDMA 填完行 → PTC1.ISR.TCIF4 → HAL_LCDC_PTC_IRQHandler
              → DPI_AUX_FSM_IRQHandler → DPI_HW_FSM_UPDATE_LAYER_DATA_DONE
              → LCDC_TransCpltCallback → rt_sem_release(&draw_sem)
```

模型只实现 HAL 看得见的三个状态（`hw/display/sifli-ramless.c`，
`0x40020000` / IRQ 68 加 EXTDMA 的 `0x40017000` / IRQ 77）：

- 写 `EXTDMA.CCR.EN` 之后 `CNDTR` 落 0，`DPI_HW_FSM_START()` 的等待才出得来；
  `CCR.EN` 也用于**普通 memcpy**（`EXT_DMA_START_ASYNC` 的调用方，例如 DPI
  行缓冲的填充），此时 `CMPRCR.CMPREN` 为 0；而 58x 的 LVGL 整帧 flush 走的是
  压缩路径（`CMPREN` = 1）。两种完成都靠 EXTDMA 自己的中断线（IRQ 77，由
  `ISR & CCR` 的使能位驱动），与 PTC 的 IRQ 68 分开；
- 每次帧边界置 `PTC1.ISR` 的 TCIF4（bit3），并同时把 IER 的 TCIE4 打上，
  `HAL_LCDC_PTC_IRQHandler()` 才能放 `draw_sem`；
- 关屏时 `DPI_HW_FSM_STOP()` 往 `PTC1.MEM3` 写 `0xaabb0000`，PTC 停止程序把
  `0xdead` OR 进低半，`WAIT_EXECUTE_CODE_DONE()` 等的是 `MEM3 & 0xffff`。模型
  不执行停止程序，就在这个写动作上直接补 `0xdead`，同时停掉帧定时器、清
  `EXTDMA.CCR.EN`——否则关屏路径等满 1 秒后 `HAL_LCDC_ASSERT()` 死循环，而且
  驱动随后会 free 掉 PTC 表，定时器还在读会踩释放后的 SRAM。

PTC 程序本身不解释。它是 guest SRAM 里的一张 16 相 × 8 通道 × 4 字表；
`DPI_HW_FSM_START()` 把表地址留在装载通道的 **CM0AR**，而不是某个 PTC
寄存器。通道号不固定：`DMA_SUPPORT_DYN_CHANNEL_ALLOC` 让 HAL 自己分配，
板级 `dma_config.h` 又把 UART1 TX、UART2 RX 也挂在 DMA1 通道 5 上。模型
因此扫描 DMA1 的八个通道，认**使能且 CPAR 指向 PTC1.TCR1**（`0x40020010`）
的那一条——这是 `DPI_HW_FSM_START()` 给装载通道设的目标（`bf0_hal_lcdc.c:4320`）。
`DPI_HW_FSM_UPDATE_LAYER_DATA()` 每帧补丁两个词——phase 7 ch3（图层指针，字
偏移 234，即 `PTC_CH_DATA_CODE_ADDR(7,3)`）和 phase 8 ch7（中断使能，字偏移
282）。模型读这两个词，就知道下一次帧边界该扫哪块显存、要不要报中断；报完
把使能词写回 0，免得没有等画完的帧继续拉中断线。这段布局 56x 和 58x 共用
（58x 的 DPI 启动走同一个补丁函数）；55x 是另一套（24 字、`3*(ch-1)+2`），
57x 走 PTM、没有这张表，别照搬。

**DPI 路径下 LCDC 不分块（暂按整屏画）。** 到 PTC 帧边界时 `LAYER0` 的
`TL/BR` 已经被 `DPI_HW_FSM_START()` 改成 SRAM 行缓冲的范围（`SRC` 也换成了
`sram_buf0`），不再是固件给的脏矩形，所以模型用 `sifli_lcdc_render_layer()`
从 PTC 表里的图层指针整屏 blit。这对**整屏刷新**是对的——SDK 的
`draw_rect_async()` 在验收例程里就是 `set_window(0,0,W-1,H-1)`；**部分刷新
还没做**：那时光标指向的是只装脏矩形的紧凑 buffer，模型会把它当成整屏铺开，
画面会错。要做对得在 `LayerUpdate` 写 `SRC` 时把 `TL/BR` 另外存一份，而
`DPI_HW_FSM_START()` 自己也会写 `SRC`，得先把这两次写区分开。

面板分辨率也不是 `-device` 给的——DPI 屏直接接在控制器上，没有 QSPI 面板设备
可以问，machine 用 `sifli_lcdc_set_size()` 告诉控制器（56x 上是 1024×600）。

**SBUS 别名见 §8.2**：machine 把 flash 的两个地址视图映射到同一块内存，
LCDC 按寄存器里的地址直接读。

### 9.7 57x：EPD 墨水屏（`LCDC_INTF_EPD_8BIT`）

验收板是 `sf32lb57-dpi-hdk_n16r8_epd`，屏是 `epd_opm060da`。它走的不是 QSPI
RGB 面板那条路，而是 `LCD_CONF` 的接口字段 bit5:2 = 8。这条路上没有 QSPI
面板设备可挂：屏的 ID 是驱动里的常量，帧内容和几何都来自另一套寄存器。

- **灰阶在 L8 图层里，不在 LUT 里。** 驱动送 `FORMAT=6`（L8），一个字节
  打包两个 4-bit 灰阶：旧像素在高半、新像素在低半。HAL 拷到 `base + 0x400`
  的那张表是 EPD 的波形数据，读回来是 `0xff000000` 一类，不是调色板。模型
  因此直接用**低半字节 ×17** 画成 RGB565，屏幕上的灰阶就是面板最终会显示的
  新像素。
- **几何来自 TCON，不是 TL/BR。** `TCON_IF_CONF3.LDL`（bit16）以 4 像素为
  单位，宽 = `LDL << 2`；`TCON_IF_CONF4.FDL`（bit0）是高。57x 这两个寄存器
  在 0x110/0x114，和 52x/56x/58x 的 JDI 块不同。验收板读到 1032×758。
- **57x 的图层字段是另一套。** `LAYER0_CONFIG.ACTIVE` 在 bit29（不是
  bit28）、`WIDTH` 15 位。用 52x 的位去解，ACTIVE 恒 0，`blit` 整段跳过，
  屏全黑——这一处是 EPD 和 QSPI 面板共用的坑。
- **混合帧缓冲在 PSRAM2。** 驱动把 `mixed_framebuffer` 放在 MPI2 的
  0x6200_0000（CBUS 0x1200_0000），57x machine 默认 4 MB。没映射的话驱动
  写进去的灰阶读不回来，EPD 也是黑的。
- **EOF 必须晚一拍。** EPD 驱动在上一帧的回调里直接发下一帧（32 帧波形
  刷新）；同步中断会在 HAL 仍持 `__HAL_LCDC_LOCK` 时重入，真机固件断言在
  `bf0_hal_lcdc.c:3352`。模型用 1 ms 虚拟定时器交付 EOF，固件串口因此能
  看到 `ISR: Take` 一行行推进。

验收看：`Found lcd epd_opm060da id:19386h`、
`LCD Info: Width=1032, Height=758, BPP=0`、
`Done. Start to flush total_frames = 32`、`draw_rect_async called`，以及
screendump 的 1032×758 与红色区域的灰阶 2（RGB `(33,32,33)`）。命令见
`usage.md`。

### 9.8 58x：DSI video（`LCDC_INTF_DSI_VIDEO` = 7）

验收板是 `sf32lb58-lcd_n16r32n1_dsi`，屏是 `jd9365da`（800×1280）。LCDC 的
接口字段 bit5:2 = 7，表示 DPI 输出接 DSI 主机，不是 QSPI 面板：**命令行不要
挂 `-device sifli-lcd-panel`**。帧由 `DPI_CTRL.DPI_EN` 启动（不是
`COMMAND.START`），模型走同一条 `send_frame()` 并同时置 EOF 和 DPIL。

- **尺寸从 `DPI_IF_CONF4` 取。** HAW 在 bit16、VAH 在 bit0，驱动初始化时
  写入 800/1280。没有面板设备可问，也不该问。输出格式的 RGB565 告警对 DSI
  不成立（源是 RGB888 24bpp），模型跳过。
- **DSI 主机/PHY 只回答 bring-up 的等待点。** 主机 `0x4001e000`、PHY
  `0x4001f000`（IRQ 83），模型不建模 D-PHY、数据包和面板 GRAM：
  - PHY `BIAS_CAL`（0x58）的 bit9 `DONE` 恒置，`HAL_DSI_Init()` 才出得来；
    写进去的其它位保留。
  - 主机 `CMD_PKT_STAT`（0x30）恒读 idle（bit0|2|7|9）；`PHY_STAT`（0x6c）、
    `INT_STAT1/2`（0x74/0x78）读 0。
  这几个值来自 `bf0_hal_dsi.c` 的轮询，不是手册上的完整状态机。

验收看：`Found lcd jd9365da id:8000h`、
`LCD Info: Width=800, Height=1280, BPP=24`、`draw_rect_async called`，以及
screendump 的 800×1280 与三个 blend 采样点（`(0,0,132)`、`(132,0,0)`、
`(132,0,66)`）。命令见 `usage.md`。

---

### 9.9 AES bypass 当 memcpy 用（56x/57x 的 flush 完成）

`drv_lcd_fb.c` 在没有可用 EXTDMA 拷贝分支的 build 上，把整帧连续 flush 交给
`drv_aes_copy_async()`：AES 加速器的 bypass 模式就是每 16 字节一块的
memcpy，完成时给 `AES_IRQn`（67）。`partial_done_cb` 等的 `lcd_sema` 由这条
回调链释放，所以 machine 没有 AES 设备时 UI 会停在第一次 flush（57x 和 56x
都是这个现象，不是 LCDC EOF 的问题）。

模型（`hw/misc/sifli-aes.c`）只做 bypass：`COMMAND.START` 时按
`DMA_DATA`（16 字节块数）从 `DMA_IN` 读到 `DMA_OUT`，置 DONE 并拉 IRQ；
`IRQ` 状态位写 1 清，`SETTING` 的掩码决定中断是否出线，`STATUS.BUSY` 恒读 0
（拷贝在写 COMMAND 里同步完成）。加密/解密不建模：本仓库跑到的固件只用它当
memcpy。56x/58x 的 AES 在 `0x4000d000`，52x/57x 在 `0x5000d000`，都是 IRQ 67。

## 10. I2C、GPIO 与触控

CO5300 面板的触控是这条链：**I2C1 → FT6146 → PA31 → GPIO1 → NVIC**。三个模型
拼出来——`hw/i2c/sifli-i2c.c`（控制器）、`hw/input/ft6146.c`（从机）、
`hw/misc/sifli-gpio.c`（中断脚）——**机器里一行接线都没有**，整条链是命令行上
拼的：

```
-device ft6146,id=touch,bus=i2c1,irqchip=gpio1,irq-pin=31
```

哪条总线、哪个管脚、用哪颗芯片全是板子的事，所以它们都是属性，不是
machine 的常量（§10.4）。换一颗触控芯片就是换一个 `-device`，换一条总线
就是换 `bus=`。

### 10.1 控制器：SR 和 IER 共用位号

四个控制器 I2C1–4，基址和中断号在 `sf32lb52x_i2cs[]`
（`hw/arm/sf32lb52x-periph.c`）。每个控制器的总线由 `bus-name` 属性命名
（机器依次给 `i2c1`…`i2c4`），**这条命名是 `-device ...,bus=` 能不能用的前提**：
QEMU 按名字找总线，四条都叫 `i2c` 的话只有第一条够得着，`bus=i2c2` 直接
`Bus 'i2c2' not found`。不给 `bus-name` 时 QEMU 自己的默认是按创建顺序编号的
`i2c-bus.0`、`i2c-bus.1`…，那串数字和"第几个控制器"没有对应关系。

HAL 是中断状态机：`SR` 里的一位配上 `IER` 里的同一位就是一次中断，所以两套
位号是重合的（`drivers/cmsis/Include/i2c.h`），`HAL_I2C_IRQHandler` 读 `SR`、
和 `IER` 相与、分派、最后把 `SR` 写回去清位。**`SR` 是写 1 清**——"事件发生了"
和"该不该叫醒 CPU"因此是分开的两件事。

`TCR` 那一个写下去就是**立刻执行**，没有 FIFO、没有时序：

- `START`：`DBR` 里是地址和读写位，去总线上发起一次传输。没人应答置 `BED`。
- `TB`：收发一个字节。收的时候结果进 `DBR`，置 `RF`。
- `STOP`（可带 `NACK`）：收尾，置 `MSD`。

`BED` 必须真的置起来。`I2C_WaitOnFlagAndDetectError` 轮的就是它和 `RF`，总线上
没人应答却不报错的话，固件就在那儿转到超时，而超时在模型上永远不会来。
`verify-sifli.sh` 第 [7] 项里跑的 `qtest-touch.py` [17g] 段钉的就是这个。

**NACK 的时候不能置 `TE`。** 这个 HAL 的轮询是先等 `TE` 置位，只有 `TE` 还是
0 的时候才进循环体去查 `BED`/`EBB`。`START` 失败也把 `TE` 置起来的话，轮询会
带着"地址发出去了"的假象退出、顺手清掉 `BED`，然后把数据字节发给一条根本没
建立起来的总线。`TB` 在 `active` 为假时什么也不做，数据阶段的轮询只能等到
超时：**一次失败的传输（一个 HAL 调用）就是一个 5000 tick 的超时**，不是每个
字节各一次。lchspi-ulp 板的 AW32001 充电器挂在 i2c2，模型里没有这颗从机，
开机做一次充电器初始化（其中几次调用全部失败）就能因此多花约 27 秒（实测
31.5 s → 4.5 s）。中断式那条路同样靠"NACK 只报 BED"：ISR 里 `I2C_FLAG_AF`
就是 `BED`。`qtest-touch.py` 的 [17g] 两头都钉：ACK 的 `START` 置 `TE`、不置
`BED`；NACK 的 `START` 置 `BED`，并清掉上一次传输留下的 `TE`。

`CR.RSTREQ` 是自清的：HAL 写下去，再轮询等它读回 0。

### 10.2 FT6146：寄存器指针要跨过 STOP

从机在 7 位地址 `0x38`。驱动真正读的只有 `TD_STATUS(0x02)` 和 P1 那四个坐标
字节，一次读 14 个（`read_regs(0x01, 2 + 6 * MAX_POINT_NUM)`，所以下标 1 才是
`TD_STATUS`）。

**最要紧的一处是指针要跨传输活着。** 驱动分两次传输读：先写指针、STOP，再重新
START 读。所以指针只在**新的写传输**开头重置，读传输和重复起始都不能碰它
（`addr_phase` 只在 `I2C_START_SEND`/`I2C_FINISH` 上清）。写成"每次传输都重置"
的话读回来永远是同一个字节，而现象只是"坐标不对"。

中断线**低有效，并且一直低到主机把状态读走**。主机还没读时再报一次不构成新的
下降沿——这一条对应的真机现象是触摸事件重复上报。线在 **reset exit** 相里驱到
空闲的高电平，不是 reset hold：GPIO bank 在自己的 hold 相里清输入电平，两个设备
的 hold 顺序没有定义，放 hold 里会被冲掉；而线本来就是低的话，第一次触摸就是
个 0→0、没有边沿可锁。

ID 字节（`0xA3`/`0x9F`）做成 QOM 属性，方便换料。a128r16 上驱动会打
`ft6146 id_H=0` 的警告然后继续——它不据此失败。

坐标是**原样透传**的：驱动里 `ft6146_correct_pos()`（会把 x 变成 `390 - x`）
定义了但**从来没被调用**，所以注入什么就读回什么，不是它的镜像。

### 10.3 GPIO：写一个寄存器置位、写另一个清位、读第三个

`0x80` 字节一个 bank，一个 bank 32 根脚。GPIO1 的两个 bank 落在 `0x500a0000`
和 `0x500a0080`。

HAL 几乎不直接写 `DIR`/`DOR`。它写**别名**：`DOESR`/`DOECR` 管输出使能，
`IESR`/`IECR` 管中断使能，`ITSR`/`ITCR` 管触发方式，`IPHSR`/`IPHCR` 和
`IPLSR`/`IPLCR` 管极性——然后读旁边那个"正身"。这四对是 regbank 那套「写 A 清 B」
的另一种用法（§2.5），模型里就是 W1S/W1C 两种写钩子喂一个回读寄存器。

`ISR` 是**写 1 清**。整个 block 共用一条 NVIC 线（GPIO1 = IRQ 84）：任何 bank 有
"锁存了且使能了"的位就把线拉起来，全清掉才放下。

脚的电平读回是 `(dor & doer) | (in & ~doer)`——配成输出的脚读回的是自己驱动的
电平，不是外部的。

只做 GPIO1，而且只做两个 bank：GPIO2 的中断在 HCPU 上走 `_EXT` 那一套寄存器
（另一个核靠它打断这个核），暂时用不上。

### 10.4 板级接线与验收

**I2C1 和 PA31 是板子的事，不是 SoC 的事**：a128r16 自己没有 pinmux，它的
`SConscript`/`Kconfig.board` 把 `sf32lb52-lcd_base` 拉进来，那里面
`bsp_pinmux.c:213-216` 写的是 `PAD_PA09 → GPIO_A9`（CTP_RESET）、
`PAD_PA31 → GPIO_A31`（CTP_INT）、`PAD_PA30 → I2C1_SCL`、`PAD_PA33 → I2C1_SDA`；
触摸驱动的 `TOUCH_IRQ_PIN` 默认也是 31。

换一块板子，这几个脚会变：lchspi-ulp 的 `sf32lb52-lchspi-ulp_base` 把 I2C1
放在 `PAD_PA33`（SDA）和 `PAD_PA37`（SCL），触控中断是 PA41
（`TOUCH_IRQ_PIN=41`），`PA30` 是传感器电源。**pinmux 本身没有模型**：机器
没有给 PINMUX 建内存区域，固件写下去被直接丢掉、读回 0（`HAL_PIN_Select()`
的读-改-写看到的也是 0）。I2C 控制器和 GPIO 的模型不经过 pad，所以对 QEMU
来说真正要跟着板子改的只有两件事——控制器（两块板都是 `i2c1`）和 `irq-pin`
（31 还是 41）。

**这些都不在 machine 里。** 芯片挂哪条总线靠 `bus=`；中断线靠两个属性，
因为**命令行没法把两个器件的 GPIO 线连起来**——`qdev_connect_gpio_out()` 是
C 接口，`-device` 里没有对应写法。所以芯片自己在 realize 里接（照抄
`hw/riscv/riscv-iommu-sys.c` 的 `irqchip` + `base-irq`）：

| 属性 | 作用 |
| --- | --- |
| `bus` | 挂在哪条控制器上，`i2c1`…`i2c4` |
| `address` | 7 位从机地址，默认 `0x38` |
| `irqchip` | 中断线的落点，link 到 GPIO 控制器（`gpio1`，或全路径 `/machine/gpio1`） |
| `irq-pin` | 落点里的第几根脚 |
| `max-x` / `max-y` | 面板的坐标范围，默认 `390`/`450`（驱动里的 `FT_MAX_WIDTH`/`FT_MAX_HEIGHT`） |

`irqchip` 不写就悬空——没接中断线的板子可以什么都不给。写错的名字是正常报错
（`Device 'nosuchchip' not found`），不是 assert。

`max-x`/`max-y` 同样是板子的事而不是料号的事：SDK 里 FT6146 那个驱动写 390×450，
FT6336 那个写 240×240，同一颗芯片配不同尺寸的屏是常态。它们还兼着一个开关的
作用，见 §10.5。

验收跑的是 `sf32lb52-lcd_a128r16_hcpu` 的 `example/rt_driver`，SDK 原样构建、
一行不改，手指从 QMP 的 `qom-set` 注入（芯片给了 `id=touch`，所以路径是
`/machine/peripheral/touch`）：

```
I/TOUCH tp_init: touch screen found driver  2000a7c8, ft6146
E/drv.ft6146 tp_init: ft6146 id_H=0
E/drv.ft6146 tp_init: ft6146 id_L=0
Touch down [120,200]
Touch up   [120,200]
Touch down [300,200]
Touch down [300,400]
Touch up   [300,400]
```

注入的是三步（按下 → 移到别处 → 抬起），出来是五次上报，两次都是有原因的：
`[300,200]` 是 x 和 y 分两个 QOM 属性写，一次只能写一个，而**手指按着的时候每写
一次就重发一次当前点**（`touch-x`/`touch-y` 在 `touch_down` 为真时报，`touch-down`
自己每次都报），所以先写 x 的那一瞬间报的是新 x 配旧 y；第二行那个
`Touch up [120,200]` 是下面那个看门狗合成的。真机上一根手指扫过去本来也会连出
一串点，驱动只认最新的那个——别把这一条当成"注入了几次就该有几行"。

> **注入之间别停太久。** 驱动有个 200 ms 的卡点看门狗
> （`ft6146_check_timer_handler`，100 ms 周期，连着两次没收到新点就
> `abnormal_recovery`），它会在最后一次坐标上自己合成一个 **UP**。dwell 超过
> 200 ms 就会多出一行 `Touch up`——上面日志的第二行就是这么来的（注入脚本两步
> 之间停 2 s），是驱动干的，不是模型。把 dwell 压到 200 ms 以内它就没了。

`qtest-sifli.sh` 第 [17] 段的 `qtest-touch.py` 钉前半截：PA31 空闲高、下降沿锁存、
W1C 清位、主机没读走之前不再产生边沿、写指针那段传输的 STOP 不松线、读走后松开、
抬起后 TD_STATUS 归零，外加"GPIO 的中断线到了 NVIC"。这一项要 qtest 和 QMP 两个
协议交错，写不成 bash，单独放在 `notes/qtest-touch.py`。

**但最后一跳它钉不住，别指望它。** 那个测试跑的是 `-accel qtest` 的假 vCPU
（`accel/dummy-cpus.c`），一条 guest 指令都不执行，"CPU 取不取异常"结构上看不到；
退一步想问"是哪条线"，又被 TrustZone 挡着——这颗 cortex-m33 有安全扩展，中断默认
定位到 Secure，而 qtest 走非安全访问，带向量号的 NVIC 读写（ISPR 的读、ISER 和
ITNS 的写）全被 `attrs.secure || itns[vec]` 滤成 0。它只能退到 `ICSR.ISRPENDING`
（那一位 `nvic_isrpending()` 不看 itns），而那一问不出**号**。

所以 IRQ 号 84 对不对，只能靠真固件验：`verify-sifli.sh` 第 [14] 项跑
`example/rt_driver`（它的触控线程 `rt_device_set_rx_indicate` + `rt_sem_take` 真正
等在中断上），从 monitor 注入一次按下，断言串口出 `Touch down [120,200]`。IRQ 号
写错、`sysbus_connect_irq` 断掉、GPIO 的 `qemu_set_irq` 不驱动，这行都不会出现。

### 10.5 共用的一半，和让鼠标点得动的那一半

**共用的一半在 `hw/input/touch-panel.{c,h}`。** 动机是 SDK 里躺着二十个触控驱动
（`customer/peripherals/touch_panel/`：cst816、gt911、ft5446u、it7257、tma525b、
ztw622…），**没有两个共用寄存器映射**，但它们都做同样三件事：从外面收一次注入
的触摸、把它写进自己的寄存器、按着一条低有效的中断线直到主机把数据读走。这三件
原本都写在 `ft6146.c` 里，第二颗芯片就只能抄一遍。

抽出去的是**结构体，不是 QOM 基类**，和 `hw/input/hid.c` 同一个形状、同一个理由：
这些芯片不在同一条总线上。SDK 里的 ADS7846 是 SPI 件，挂在 `TYPE_I2C_SLAVE`
下面的基类对它一句话也说不上。所以是芯片 `struct` 里嵌一个 `TouchPanelState`
（`s->tp`），共用层不管你是谁，只管那三件事。

**分界线画在"电平"和"什么时候拉低"之间**，这一条是被证据逼出来的，不是审美：

- 共用层管**电平**：低有效、reset exit 相驱到空闲高、同一状态重复驱动不发新边沿
  （`touch_panel_set_int()` 里那次早返回，保证板子那边一次触摸只锁一个边沿）。
- 芯片管**什么时候拉低**：FT6146 是"一次读扫过了 TD_STATUS"，而 GT911 是"主机
  往 `0x814e` 写 0"（`gt911.c:146` 的 `write_reg(0x814e, 0); //clear tp
  interrupt`）——写清，不是读清。共用层要是把"读状态寄存器就松线"写死，GT911
  就得反过来绕开它。所以松开那一下留在 `ft6146_event()` 里。

同理**寄存器映射一律各写各的**：FT5446U 的 P1 四个字节里 X 和 Y 是错位的
（`P1_XH=0x05/P1_XL=0x06/P1_YH=0x03/P1_YL=0x04`），GT911 是 16 位寄存器
`0x814e/0x8150` 且往 `0x814e` 写 0 清中断，CST816 是 8 位寄存器（它那个 16 位的
`FTS_REG_GET_POSI 0xD000` 只在文件里定义了一次、全文没人用），TMA525B 是 PIP 帧，
ADS7846 干脆走 SPI。这几条不是"暂时不一样"，是抽象不掉的。

**另一半是让 SDL 窗口里点得动的那一半，也在同一个文件里。** 之前只有 QMP 的
`qom-set` 能注入触摸，窗口里点下去什么都不会发生——QEMU 的指针事件只发给注册过
`QemuInputHandler` 的设备（`ui/input.c:306`），一个都没注册的模型不在这张名单上。
现在 `touch_panel_realize()` 顺手注册一个，形状是：

- **绝对坐标（`INPUT_EVENT_MASK_ABS`），不是相对位移。** 面板本来就是个绝对的东西
  ——手指在某处，不是移动了多少像素。附带的好处是 SDL 那头据此进绝对鼠标模式
  （`ui/sdl2.c:217-219` 的 `if (!qemu_input_is_absolute(...))`），窗口不抓鼠标。
- **`max-x`/`max-y` 就是开关。** 报了尺寸才注册：UI 层给的是 `0..0x7FFF`，没有尺寸
  就没得缩放，而没有面板的模型也没道理去认领窗口的鼠标。`max-x=0` 时
  `query-mice` 是空数组（第 [13j] 段钉的），指针事件自然也没人接。
- **注册放在 realize，不放在 `touch_panel_init()`。** `qmp_device_list_properties`
  会 `object_new()` 一个再扔掉，在 instance_init 里注册的话名单上会留一个指向已
  释放内存的表项。
- **按钮和坐标分两次到，顺序是按钮在先。** SDL 先给 `BTN_LEFT` 再给坐标，所以按
  下那一下只记 `ui_pressed`、不发上报——当场报的话发出去的是上一次点击留下的
  坐标。抬起那一下才落 `down=false` 并上报。
- **sync 那一下补报"只有按钮、没有坐标"的按下。** 不是所有前端都跟着按钮给位置：
  SDL 是（`ui/sdl2.c:340` 的 sync 排在两次 ABS 之后，所以到这里 `down` 已经为真，
  什么也不用补），**GTK 不是**——`gd_button_event()`（`ui/gtk.c:1109-1111`）只
  `queue_btn` 再 sync，位置全靠指针移动给。没有这一下，GTK 里按住不动的一击
  永远不上报，窗口看着像坏的。补报用的是指针上一次的位置，也就是点下去的地方；
  一个位置都还没有过就不补（`ui_have_pos`），否则等于凭空编一个 `[0,0]`。
- **注销在 `unrealize` 里。** UI 层的 handler 名单是全局的、比总线活得久，设备没
  了就调不到了。今天 I2C 从机根本拔不掉（`device_del` 会以 `Bus 'i2c1' does not
  support hotplugging` 失败，全树没有 i2c 总线注册过 hotplug handler），所以这是
  照惯例补上的，不是补一个能复现的悬垂。

真机验收换个法子驱动同一条链：不发 `qom-set`，发窗口点击会发的那个 QMP
`input-send-event`（按钮按下 → 两次 ABS → 按钮抬起），走的正是
`touch_panel_ui_event()`：

```
input-send-event {type:btn, down:true, button:left}
input-send-event {type:abs, axis:x, value:16384}
input-send-event {type:abs, axis:y, value:32767}
input-send-event {type:abs, axis:x, value:0}
input-send-event {type:abs, axis:y, value:0}
input-send-event {type:btn, down:false, button:left}

Touch down [194,0]
Touch down [194,449]
Touch down [0,449]
Touch down [0,0]
Touch up   [0,0]
```

x 和 y 分两行出来，和上一节 `qom-set` 那次是同一个道理（一次事件只带一个轴）。
数值能对上：面板 390×450，UI 层满量程 `0x7FFF` 映到 `0..389`，所以
`16384*389/32767 = 194`、`32767 → 449`（`max_y - 1`）；换成
`-device ft6146,...,max-x=240,max-y=240` 就是 `119` 和 `239`。

上面这段要真机固件才跑得出来，但**同一条路径在 `qtest-sifli.sh` 第 [13i] 段
是无固件跑的**：那一段直接往 QMP 里塞这串 `input-send-event`，再从 qtest 那头
读 FT6146 的寄存器，把缩放（`0x4000 → 194`、满量程 `→ 449`）、抬起的归零、
"按钮单独到就补报"这几格都钉死了。第 [13j] 段另起一个会话钉 opt-in 那一半：
`max-x=0` 时名单是空的，`max-x=240` 时有一个。

> **钉不住的是 SDL 自己那一步**（`SDL_SetRelativeMouseMode` 到底叫没叫、窗口
> 坐标怎么变成 `0..0x7FFF`），那要有真窗口才谈得上。`query-mice` 报的
> `absolute: true` 是"SDL 不抓鼠标"的依据（`qemu_input_is_absolute()` 走的就是
> 同一个 mask，`ui/input.c:461-468`），[13h] 钉的是它。

> **这台机器上只有它一个指针设备。** handler 注册时没有绑 console，而
> `qemu_input_find_handler()` 只返回第一个 mask 命中的（`ui/input.c:100-123`），
> 所以它吃掉所有 console 的 ABS 和 BTN。现在没关系——`sf32lb52x` machine 里
> 没有 PS/2、没有 USB，`-display` 那几个前端也不注册指针设备。要是哪天加了
> `usb-tablet`，FT6146 在 machine init 时就 realize，顺序上永远排在前面，对方的
> 鼠标会静默失效；到那时候得用 `qemu_input_handler_bind()` 把它限定到 LCDC 那个
> console 上。

---

## 11. 加一个新外设

**纯配置的（GPIO 配置、PINMUX、LPSYS_CFG…）**：
1. 在 `sf32lb52x-periph.c` 里加一张 `SifliRegDef[]` 表
2. 在 `sf32lb52x_banks[]` 里加一条 `.name` / `.size` / `.regs`
3. 在 `sf32lb52x_reg_banks[]` 里加 `.bank` 和 `.base`
4. 基址宏加进 `include/hw/arm/sf32lb52x.h`

**先别急着写全**：只列会读的寄存器，其余交给 `-d guest_errors` 报出来。

**有行为的**：照 `hw/char/sifli-usart.c` 写一个 sysbus 设备，在 machine 里
`sysbus_mmio_map` + `sysbus_connect_irq`。跨系列共享的寄存器头（`drivers/cmsis/Include/`）
放 `hw/char` 或 `hw/misc`；每系列一份的（`drivers/cmsis/sf32lb52x/`）把基址做成
设备属性，由 machine 传进去——**绝不能在设备里硬编码**，因为 52x/57x 与 56x/58x
的 HPSYS/LPSYS 窗口是交换的。

---

## 12. 真实固件 bring-up 记录

用 `sf32lb52-lcd_a128r16` 的 `hello_world`（SDK 原样构建，固件一行不改）逐个
排查出来的。**这些用 `hello_qemu` 那种 semihosting 桩永远发现不了**——它一个
HAL 寄存器都不碰。

排查手法：固件跑起来后从 monitor 采 `info registers` 看 PC，两次采样相同就是
死循环，再用 `arm-none-eabi-addr2line` 把地址翻回源码行。

### 12.1 DWT 周期计数器（QEMU 的缺口）

PC 停在 `HAL_Delay_us_`（`bf0_hal.c:407`）：

```asm
ldr r1, [r2, #4]      @ start = DWT_CYCCNT
ldr r3, [r2, #4]      @ ← 卡死
cmp r3, r4
bcc.n ...
```

**QEMU 的 M-profile CPU 完全不实现 DWT**，`0xE0001000` 那一页被 `armv7m` 的
`nvic-default` 区域吞掉、恒读 0。而 `HAL_PreInit` 在能打印任何东西之前就会调
`HAL_RCC_HCPU_ConfigHCLK(240)` → `EnableDLL1` → `HAL_Delay_us(10)`。

补了 `hw/misc/armv7m_dwt.c`（和 `armv7m_ras.c` 并列，同挂 `CONFIG_ARM_V7M`）。
见 §12.2 关于它为什么必须挂进 armv7m 的 container。守卫是
`notes/qtest-sifli.sh` 的 [16]：`DWT_CTRL` 能读写（证明那一页真的归我们，
而不是被 `nvic-default` 吞掉），清过 `DWT_CYCCNT` 之后推一次时钟，计数器
必须往前走——冻住的话那一项挂。

### 12.2 armv7m container 的优先级陷阱

把 DWT 映射进 board 的 system memory **不生效**，尽管 `info mtree -f` 里能看到它：

```
e0000000-e000dfff (prio -1): nvic-default
e0001000-e0001fff (prio 0):  armv7m-dwt      ← 显示了，但访问到不了
```

原因在 `system/memory.c:2665`：

```c
if (subregion->priority >= other->priority) {   /* >= 不是 > */
    QTAILQ_INSERT_BEFORE(other, subregion, subregions_link);
```

**同优先级时后加入的插到前面。** `armv7m.c` 里 `board_memory` 先以 -1 加入、
`nvic-default` 后以 -1 加入，于是 `nvic-default` 先渲染、先占住整个 PPB，
`board_memory` 里的东西只能捡空隙。

正解：挂到 `armv7m.container` 上（该字段在 `include/hw/arm/armv7m.h` 里是
public），优先级给 0 —— 高于 `nvic-default` 的 -1。

**教训**：`info mtree` 会把重叠的两段都列出来，光看它会被骗。要确认一个
区域真的生效，得实际读写它。

### 12.3 RTC 的 LXT 使能位（分支走错）

越过 DWT 后卡在 `bf0_hal_lrc_cal.c:894`，轮询 BT MAC 的 `RCCAL_RESULT`。

根因不是 BT MAC，是**分支判断**。`bf0_hal_rtc.h` 对 52x 解析成：

```c
#define HAL_RTC_ENABLE_LXT()    hwp_rtc->CR |= RTC_CR_LPCKSEL   /* RTC_CR bit0 */
#define HAL_LXT_DISABLED()      (!(hwp_rtc->CR & RTC_CR_LPCKSEL))
```

`bsp_init.c` 先 `HAL_RTC_ENABLE_LXT()` 写这一位，几行后 `HAL_LXT_DISABLED()`
读同一位判断晶振在不在。RTC 块没建模 → 读回 0 → 判定"没有 LXT" → 走
`LRC_init()` → 卡在 BT MAC。

把 RTC 块建起来让这一位存住即可，**比为了这一位去建模 BT MAC 便宜得多**，
也更接近真实板子（板上有 LXT 晶振）。

### 12.4 MPI 的 CALCR.DONE

`HAL_MPI_OPSRAM_CAL_DELAY`（`bf0_hal_mpi_psram.c:1386`）：写 `CALCR.EN`(bit31)
启动校准，然后轮询 `CALCR.DONE`(bit8)。和 RCC 的 `HRCCAL1.CAL_DONE` 同型
——只要 `force1 = BIT(8)`。

MPI 整体是行为型设备（要走串行协议），但**启动阶段只需要握手位**：

| 位 | 含义 | 谁在等 |
|---|---|---|
| `SR.TCF` bit0 | 命令完成 | `HAL_FLASH_IS_CMD_DONE()` |
| `SR.SMF` bit3 | 状态匹配 | `HAL_FLASH_STATUS_MATCH()` |
| `SR.BUSY` bit31 | 忙 | `HAL_FLASH_IS_BUSY()` |
| `CALCR.DONE` bit8 | 校准完成 | `bf0_hal_mpi_psram.c:1386` |

### 12.5 RTC_ISR 的六个就绪标志

`RTC_EnterInitMode`（`bf0_hal_rtc.c:1009`）置 `ISR.INIT`(bit10) 后等
`ISR.INITF`(bit9)。把 `bf0_hal_rtc.c` 里所有 `while` 找出来后发现有六个
标志各有一个等待：

| 位 | 含义 | 行 |
|---|---|---|
| `ALRMWF` 0 | 闹钟寄存器可写 | 588, 635 |
| `ALRMF` 1 | 闹钟匹配 | 750 |
| `WUTWF` 2 | 唤醒定时器可写 | 164, 1093 |
| `RSF` 7 | 影子寄存器已同步 | 810 |
| `INITS` 8 | 影子寄存器已加载 | — |
| `INITF` 9 | 已进入初始化模式 | 1009 |

外加 `SHPF`(6) 是反向的——"有移位未完成"，等的是它**清零**。

**教训：`WUTWF` 同时有一个"等它清"的等待（1074 行），方向相反。** 看代码
才知道那个分支被 `if (hrtc->Instance->CR & RTC_CR_WUTE)` 保护着，而 WUTE 我们
从不置位，所以强制置 1 是安全的。**这类冲突必须读代码，猜不出来。**

### 12.6 AUDPRC 与 AUDCODEC（只列被等的寄存器）

音频这块**故意只建了极少的寄存器**，其余留白：

```
AUDPRC    DAC_PATH_CFG1 (0x54)   SRC_CH_CLR_DONE [29:28]   bf0_hal_audprc.c:563
AUDCODEC  PLL_CAL_CFG   (0xa4)   DONE (bit1)               drv_audcodec_m.c:457
```

理由：AUDPRC 光 EQ 系数就有几十个寄存器，AUDCODEC 更大，而固件启动时只会
**等**其中两个位。全部抄进表里既冗长又没有收益；留白之后，万一固件还需要别的，
`-d guest_errors` 会把它报出来，而不是被悄悄编造一个值掩盖过去。

AUDCODEC 的 PLL 校准还说明了一点：**不是每个循环都需要伪造终态**。它是个搜索：

```c
PLL_CAL_CFG |= EN;
while (!(PLL_CAL_CFG & DONE));
pll_cnt = PLL_CAL_RESULT >> PLL_CNT_Pos;
... 调整 FC_VCO 再来 ...
```

步长每轮折半（8→4→2→1→0），**四轮必然退出**，无论读回的计数值多离谱。所以
只要 DONE 位起来，剩下的让它"校准不收敛"就行——启动日志里那句
`fc 31, xtal 0, pll 0` 就是这个结果：钳在边界值退出，不卡。

**先判断循环是否本身有界，再决定要不要伪造终态。**

### 12.7 结果

`sf32lb52-lcd_a128r16` 的 `hello_world`，SDK 原样构建、一行不改：

```
Serial:0,Chip:0,Package:7,Rev:7  Reason:00000000
[I/drv.adc] Get ADC configure fail, use default calibration
 \ | / - SiFli Corporation ... 2020 - 2022 Copyright by SiFli team
[I/drv.rtc] RTC use LXT RTC_CR=00000001
[I/drv.audprc] HAL_AUDPRC_Init res 0
[I/drv.audcodec] HAL_AUDCODEC_Init res 0
[I/TOUCH] Regist touch screen driver
[I/FAL] Flash Abstraction Layer (V0.5.99) initialize success.
...
Hello world3!
msh />
```

跑到 `main()` 并停在 RT-Thread 的 msh 提示符上。`notes/verify-sifli.sh` 第 9 项
就是跑这个。

### 12.8 57x/58x：启动路径上补的几块

57x 的真实固件在控制台初始化之前就碰三块 52x/56x 不碰的外设，缺一块就起不来：

- **BT_MAC 的 RC 标定**（`0x40090000`）。`HAL_RC_CAL_update_reference_cycle_on_48M_ex()`
  写 `RCCAL_CTRL` 后死等 `RCCAL_RESULT.RCCAL_DONE`。模型把 `RCCAL_RESULT` 读成
  `DONE | 10000`（RC 约 10 kHz 时每 48M counts 的 LP cycles）。
- **EFUSEC**（`0x5000c000`）。`bsp_psram_init_info()` 读 PKGID（bank 0 的
  bit 228）选 PSRAM 封装；读超时会让 `bsp_psramc_init()` 断言。模型提供
  `CR/TCR/SR` 和数据寄存器，`SR.DONE` 恒置、数据全 0（封装类型 0，板上 8 位
  PSRAM）。
- **MPI 的 OPSRAM 延迟校准**。`HAL_MPI_OPSRAM_CAL_DELAY()` 从 0 扫
  `MISCR.SCKDLY`，等 `CALRR.CSMP` 由 0 变 1；扫不到就断言。读钩子在
  `SCKDLY >= 64` 时返回 CSMP=1，扫描有边界。
- **PSRAM2 的窗口**（EPD 板）。`epd_opm060da` 的 `mixed_framebuffer` 落在
  MPI2 的 0x6200_0000（CBUS 0x1200_0000），machine 默认 4 MB；不映射则灰阶
  写丢，EPD 全黑。

58x 的问题在内存窗口和外设：

- **ITCM/RETM 必须是 RAM**（0x00010000/0x00020000，各 64K）。链接器把
  RAM-resident veneer 放在 RETM，startup 从 flash 拷过去；不映射的话拷贝被
  丢弃，调用 veneer 执行零字节，CPU 在 0x30000 附近停住。
- **SRAM 要 2 MB**。SDK 链接脚本要 `__RAM_SIZE=0x001FAC00`，按 1.5 MB 建窗口
  时堆顶超出映射，`rt_malloc` 的块头读回 0，`rt_serial_open()` 里触发
  `HEAP_MAGIC` 断言。
- **镜像从 PSRAM1 执行**。ELF 按 CBUS 视图 0x1000_0000 链接，machine 把同一块
  PSRAM 也映在 SBUS 0x6000_0000，`init-svtor` 指后者。
- **DSI PHY 的 BIAS_CAL.DONE**。DSI 屏的固件在 `HAL_DSI_Init()` 里死等 PHY
  0x58 的 bit9；模型恒置它（§9.8）。

### 12.9 规律

到目前为止**每一个坑都是同一个形状**：没建模的寄存器读回 0，固件据此做了
一个真实硬件上不会做的判断，然后走进死循环或错误分支。所以薄模型的重点
从来不是"存得住写入的值"，而是**让固件读到它会做的那个判断所需的终态**。

### 12.10 58x 双核：ACPU、MAILBOX1 与中断分叉

58x 板级默认把 EPIC render list 交给第二颗 M33（ACPU）。模型里的 ACPU 是
另一个 `TYPE_ARMV7M`，和 HCPU 共享 sysmem：

- RAM6-9 在 `0x20200000`，512 KB，单独一块 RAM。ACPU 的向量表在起点，镜像
  由 bootloader 从 flash `0x18F60000` 拷入；测试里用 `-device loader` 直接放。
- `init-svtor=init-nsvtor=0x20200000`，`start-powered-off=on`：复位后停在
  halted，等 RSTR2 释放。
- `HPSYS_RCC.RSTR2.ACPU`（bit31）是 hold/release：写 1 保持复位，写 0 从
  向量表重新起跑。regbank 的写通知把 `cpu_reset()` 和 halted 变更投到 ACPU
  自己的线程（MTTCG 下 HCPU 在写这个 MMIO，不能直接改另一颗核的状态）。
- 每个 ARMv7M 只能把内存放进自己的 container，所以 ACPU 的 `memory` 属性
  接的是 sysmem 的 alias，不是 sysmem 本身；否则 QEMU 断言 subregion 已有
  container。ACPU 也要自己的 DWT，HAL 的延时循环才转。
- machine 的 `default_cpus`/`max_cpus` 都是 2：TCG 的 per-CPU context 表按
  `smp.max_cpus` 分配，只写 `max_cpus` 不够，第二颗核起线程时直接断言。
- MAILBOX1 在 `0x40002000`，4 通道 × 6 寄存器（IER/ITR/ICR/ISR/MISR/EXR，
  步进 0x18）。C3 是 HCPU→ACPU、C4 是 ACPU→HCPU，各有一条输出接接收核的
  IRQ 78。ITR 置 ISR、ICR 清 ISR、MISR=ISR&IER；ISR 硬件维护。
- EPIC 的 EOF 中断分叉出第二个输出，接 ACPU 的 IRQ 62；ACPU 等的是它自己
  提交的 render list。
- EZIP 的中断同样分叉到 ACPU（IRQ 89）。带 co-engine 的 render list 在 EPIC
  完成回调里看到 `coeng_state` 非零就直接返回，真正收尾和释放信号量要等
  EZIP 的完成中断；这条线只到 HCPU 时，ACPU 会在 `wait_hw_done()` 里等一个
  永远不来的信号量，双核 watch 停在 `acpu_run_task` 超时。

验收分三层：qtest `[19f]` 查 RAM6-9 窗口、`[19g]` 查 mailbox 方向和掩码、
`[19h]` 查 EZIP 的两条中断线；verify `[8c]` 用 TCG 让 HCPU 释放 ACPU，
ACPU 起跑后由 EPIC 的 IRQ 62、EZIP 的 IRQ 89 和 mailbox 的 C3→IRQ 78 各写
一个魔数，再用 C4 回执到 HCPU 的 IRQ 78。双核 watch 的端到端已经跑通
（`Trans-anim finish`，截图与单核 58x 逐像素一致）；四系列整机由 verify
`[19]` 覆盖，58x 用的是默认双核构建。设计细节和未决问题见
`notes/sf32lb58x-acpu-design.md`。

---

## 13. 排查

**看固件碰了哪些没建模的地址**：

```bash
./qemu-system-arm -M sf32lb52x -nographic -kernel fw.elf -d guest_errors
```

未列出的寄存器偏移会以 `LOG_GUEST_ERROR` 打出来。

**想知道还没建的外设被访问了没有**：临时加

```c
create_unimplemented_device("sifli.xxx", BASE, SIZE);   /* 需要 hw/misc/unimp.h */
```

**确认映射对了**：

```bash
./qemu-system-arm -M sf32lb52x -display none -monitor stdio -serial none -S
(qemu) info mtree
```

应能看到 `sf32lb52x.hpsys_rcc`、`sf32lb52x.pmuc`、`sifli-usart`、`sifli-dma`
等区域。
`notes/verify-sifli.sh` 的第 6 项就是自动做这件事。

**加一个没被强制但固件在等的位**：直接 grep HAL：

```bash
grep -n "while\s*(" drivers/hal/bf0_hal_xxx.c
```

凡是轮询**硬件**才会置的位的循环，就是需要 `force1` 的地方；凡是 HAL 自己先写再读的
（比如 `RSTR1 |= x; while (!RSTR1);`），普通存储就够了，不要画蛇添足。

## 14. 待办：还没做、或做了还没验的

### 14.1 模型缺口

**co-engine 图层的缩放已做，旋转仍未做。** HAL 对 EZIP 图层有两条专属限制，
都在 `HAL_EPIC_BlendStartEx` 的入口（`bf0_hal_epic.c:6196-6204`）：**不能旋转**
（`rot_cfg->angle != 0` 直接 `RETURN_ERROR`，注释写着 `don't support ezip
rotation`），以及**两个 EZIP 图层不能一前一后同框**。缩放**不在**拒绝之列——
它和别的图层一样走比例通道（`bf0_hal_epic.c:2831` 那段的 `scale_x/scale_y`）。
缩放那条模型已经跟上了（§7.7），并用 `example/rt_device/gpu/single_mode` 的
`scale_down_demo(1/2/3)` 做了逐像素验收；旋转对 co-engine 图层不可达，模型不
实现，真遇到只记一笔并按未变换画。

**旋转仍没有真机可比对的样本。** §7.7 的旋转反算只由 [8c] 的手推像素钉住。SDK 里
真做旋转的例程（`example/get-started/dualcore` 的 rotation3d、LVGL 那条
`lv_draw_epic_img.c` → `HAL_EPIC_Adv`、`single_mode` 的 `rotate_and_mask_demo()`）
都只把结果打到 LCD 上，既不打印校验和也不比期望像素。缩放那条不同：`single_mode`
的 `scale_down_demo()` 画完把结果留在 `buffer0` 里，抓出来就能逐像素比（§7.7）。
`hal_example` 的两个 EPIC 用例虽然比期望数据，但它们调 `HAL_EPIC_Rotate` 时
`angle`/`scale` 全是默认值（源码注释就写着 "no rotation and scaling"），验的其实
是 EZIP 解码。

**GPIO2 没有模型。** 只有 GPIO1 做了（§10.3），因为板子的触摸中断脚在它上面。
GPIO2 的中断在 HCPU 上走另一套 `_EXT` 寄存器，读到的是 0——现在还不需要它。

**56x/58x ramless 的部分刷新没做。** `sifli_lcdc_render_layer()` 按整屏 blit，
只覆盖验收例程的 `draw_rect_async(0,0,W-1,H-1)`；脏矩形的紧凑 buffer 会被当成
整屏铺开。原因和做法见 §9.6。

### 14.2 有模型、但还没有真机证据

- **`ezipa_dec`（EZIP 动画中间件）和 LVGL 的两个 GPU 后端没在模型上跑过。**
  真机证据目前只有 `example/hal_example` 的 `example_ezip` 一条（跑法见
  `notes/build-and-verify.md` 的 `example_ezip` 小节）。这几个才是真正的下游：
  `middleware/ezipa_dec/ezipa_dec.c:237`、`middleware/lvgl/lv_drivers/lv_gpu.c:115`、
  `middleware/lvgl/lv_drivers_v9/sifli/lv_draw_epic_img.c:212` 都设
  `EPIC_INPUT_EZIP`。
- **图层遮罩还没有真机证据。** §7.3 的 `MASK_*` 只由 qtest [23]/[8e]/[9b]/[9d]
  钉住（A8/A4、OVERWRITE、矩形起算点和每层使能位）；`rotate_and_mask_demo()`
  把结果打到 LCD 上，不打印校验和，抓不到逐像素对照。
- **显示通路没在真的 SDL 窗口里用眼睛看过。** 像素是 `-display none` +
  `screendump` 解 PPM 验的（`notes/build-and-verify.md` §2③），窗口本身没开过。
- **macOS / Windows 的 SDL 路径只在 CI 里编过，没跑过。** 2026-10-06 的 CI
  三个平台全绿，链接和 smoke test 都过了，但 smoke test 只跑 `--version` 和
  `-M help`，不开窗——"编得过"和"窗口出得来"是两回事
  （`notes/build-and-verify.md` §6）。
