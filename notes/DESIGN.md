# sifli-qemu: design

This document describes how the peripheral layer is organised and why, what
each peripheral model does and deliberately does not do, and what a new series
must change. Build, verification and CI live in `build-and-verify.md`;
command-line usage lives in `USAGE.md`.

The document has two parts:

- **Part I (§0–§14)** — the model architecture: the table-driven register
  bank, the timebase, each behavioural device, the memory paths, and the
  bring-up rules that produced them.
- **Part II (§15–§17)** — the machine family: the partition rule, the reuse
  boundary, the series data, and the procedure for adding a machine.

Part I keeps the section numbers it had when it was `peripherals.md`, so
existing references such as `§8.2` or `§12.2` still point at the same chapter.

---

# Part I — model architecture

## 0. Goal: run the real HAL

The firmware is not trimmed and not patched: `bf0_hal_*.c` runs unmodified on
the machine. The model therefore has to match the chip **at register level** —
whichever bit the HAL reads, that bit must carry the right semantics.

At the same time the model stays **thin**: implement only the bits the HAL
actually reads, and return the final state immediately instead of modelling
time. No FIFO depths, no baud-rate dividers, no PLL lock sequences.

---

## 1. Two shapes

Peripherals fall into two classes, and the two are implemented in completely
different ways:

| | Behavioural | Pure configuration |
|---|---|---|
| Examples | USART, DMA, MPI, later I2C/SPI | RCC, AON, PMUC, HPSYS_CFG, PINMUX |
| Implementation | a standalone QOM sysbus device | a data table plus the generic `sifli-regbank` |
| Files | `hw/char/sifli-usart.c`, `hw/dma/sifli-dma.c` | `hw/misc/sifli-regbank.c` + `hw/arm/sf32lb52x-periph.c` |

The reason is direct: RCC + AON + PMUC + CFG together hold more than four
hundred registers, and **none of them has behaviour**. All the firmware wants
from them is "after the enable write, some status bit reads 1". A switch would
be thousands of lines with no logic; as a table, adding a register is adding a
line.

USART does have real behaviour (receive, transmit, interrupts, TC must be
cleared before the next byte can go out). A table cannot express that, so it
gets a proper device model.

---

## 2. Table-driven register banks (sifli-regbank)

### 2.1 One table entry per register

Entries are grouped by whether they affect reads or writes:

```c
typedef struct SifliRegDef {
    /* stored value */
    uint32_t off;          /* byte offset inside the block */
    uint32_t reset;        /* reset value */

    /* write side */
    uint32_t readonly;     /* ordinary writes do not change these bits */
    uint32_t w1c;          /* writing 1 clears these bits of this register */

    /* read side */
    bool     writeonly;    /* reads always return 0 (write-only register) */
    uint32_t force1;       /* these bits always read as 1 */
    uint32_t force0;       /* these bits always read as 0 */

    /* write redirection: writing this register changes the alias target */
    uint32_t alias;
    uint32_t alias_set;    /* written 1 sets the target bit */
    uint32_t alias_clear;  /* written 1 clears the target bit */
} SifliRegDef;
```

`w1c` and `alias` are **orthogonal concepts** and must not be mixed:

| | Applies to | Granularity |
|---|---|---|
| `w1c` | **this register** | bit mask (may coexist with ordinary writable and `readonly` bits) |
| `alias_set`/`alias_clear` | **another register** | whole register (a hit takes over and the storage path is skipped) |

In theory `w1c` could be expressed as an alias pointing at the register
itself, but that is backwards and loses bit granularity, so it is not used.

**`w1c` has no user today**: this chip always clears flags through a separate
clear register (§2.5); no register is "write 1 clears itself". It is kept as
a capability — when such a register does appear, **add a qtest at the same
time**, because until something sets the bit, it is indistinguishable from
`force0`.

Every field defaults to 0, so **the most common plain read/write register needs
only `.off` and `.reset`**. Note that writable is the default: `readonly`
lists the bits that **cannot be changed**, not the bits that can.

As soon as either `alias_set` or `alias_clear` is non-zero the entry is an
alias register, and the other three fields are omitted.

### 2.2 `force1` / `force0` are the whole "fake readiness" toolbox

On hardware, bits such as "PLL locked" or "LDO ready" are raised by hardware
**after some time**. The thin model does not model that time and returns the
final state immediately:

```c
{ .off = 0x2c, .force1 = BIT(31) },    /* DLL1CR: READY */
```

so the firmware's

```c
while (0 == ((*cr) & HPSYS_RCC_DLL1CR_READY)) { }     /* bf0_hal_rcc.c:1424 */
```

passes on the first test.

`force0` is used where the logic is inverted — a branch that is skipped only
when the register reads 0, for example `LPSYS_AON.SLP_CTRL.SLEEP_STATUS`
(`bf0_hal_rcc.c:1714` asks for a wakeup and waits when it is non-zero).

### 2.3 Which bits to fake — **grep the HAL, do not guess from the manual**

Every polling point that can wedge the firmware was found by grepping for
`while`. The bits currently forced and the call sites that wait on them:

| Register | Bits | Who waits |
|---|---|---|
| `HPSYS_AON.ACR` | 30 `HRC48_RDY`, 31 `HXT48_RDY` | `bf0_hal_hpaon.c:501,514` |
| `HPSYS_AON.ISSR` | 4/5 `HP_ACTIVE`/`LP_ACTIVE` | `bf0_hal_hpaon.c:162,165` |
| `LPSYS_AON.ACR` | 30, 31 | `bf0_hal_rcc.c:1772` |
| `LPSYS_AON.SLP_CTRL` | 4 `SLEEP_STATUS` **cleared to 0** | `bf0_hal_rcc.c:1714` |
| `HPSYS_RCC.DLL1CR/DLL2CR` | 31 `READY` | `bf0_hal_rcc.c:1353,1424` |
| `HPSYS_RCC.HRCCAL1` | 31 `CAL_DONE` | `bf0_hal_rcc.c:2277,2358,2434` |
| `PMUC.LXT_CR` | 31 `RDY` | `bf0_hal_pmu.c:476` |
| `PMUC.LRC10_CR/LRC32_CR` | 31 `RDY` | `bf0_hal_pmu.c:524` |
| `PMUC.VRET_CR` | 31 `RDY` | — |
| `PMUC.BUCK_CR1/BUCK_CR2` | 31 `SS_DONE` / 19 `FORCE_RDY` | — |
| `PMUC.HPSYS_LDO/LPSYS_LDO` | 16 `RDY` | — |
| `PMUC.HPSYS_SWR/LPSYS_SWR` | 31 `RDY` | — |
| `PMUC.DBL96_CALR` | 13 `CAL_LOCK` | — |
| `HPSYS_CFG.IDR` | REVID **must be 0x03/0x07/0x0f**; SID must be 0xc2 | the assert at `drv_common.c:712`; the SDK font library |

### 2.4 Two "must read back a specific value" traps

**① `HRCCAL2` must read 0.** It reports two calibration counts:

```c
hxt_cnt = HRCCAL2[31:16];  hrc_cnt = HRCCAL2[15:0];   /* bf0_hal_rcc.c:2439 */
```

Setting bit31 (which "looks like" a status bit) makes `hxt_cnt` 0x8000 and
`cnt_diff` 32768, above the 160 threshold → `HAL_ERROR` → the `HAL_ASSERT` in
`HAL_Init` → **infinite loop**. Reading 0 makes both counts 0, so the first
round `break`s and returns `HAL_OK`.

**② `HPSYS_CFG.IDR` REVID must be 0x03/0x07/0x0f.** `__HAL_SYSCFG_CHECK_REVID()`
is an assert that cold boot always executes; reading 0 hangs immediately. The
high byte of the same register is SID; the SDK font library recognises
`0xc2` as SiFli and otherwise fails LVGL font initialisation.

### 2.5 Cross-register effects: the alias trio

The RCC enable bits span three registers:

```c
void HAL_RCC_EnableModule(...)  { *esr = (1UL << offset); }   /* write ESR */
void HAL_RCC_DisableModule(...) { *ecr = (1UL << offset); }
bool HAL_RCC_IsModuleEnabled(...) { return *enr & (1UL << offset); }  /* read ENR */
```

`ESR`/`ECR` are write-only aliases of bits in `ENR`. Note that the HAL writes
the **whole word, not `|=`** — treating them as ordinary registers would wipe
every other enable bit on the first write.

The table declares this directly, **without C code**:

```c
{ .off = HPSYS_RCC_ESR1, .writeonly = true,
  .alias = HPSYS_RCC_ENR1, .alias_set = ~0u },
{ .off = HPSYS_RCC_ECR1, .writeonly = true,
  .alias = HPSYS_RCC_ENR1, .alias_clear = ~0u },
```

`writeonly` makes reads return 0 (as on hardware) and `alias` redirects the
write to `ENR1`. (This used to be a four-line hand-written `switch case`; moved
into the table, the relationship sits next to every other register.)

**The firmware has two enable paths**, and both must work:
- `HAL_RCC_EnableModule()` → writes ESR (through the alias)
- the `HAL_RCC_HCPU_enable()` macro → direct `ENR1 |=` (an ordinary write the
  table handles itself)

#### "Write A clears B" is the same mechanism

This chip clears flags through a **dedicated clear register**, never through
"write 1 clears itself":

| Write | Clears | Source |
|---|---|---|
| `WCR` | `WSR` | `bf0_hal_pmu.c:364-370` |
| `SCR` | `SR` | `bf0_hal_mpi.c:305,313` |
| `ICR` | `ISR` | USART (done in the device, see below) |

The first two have aligned bit positions, so one alias handles them:

```c
/* WSR is ordinary storage; WCR is write-only and its bits clear WSR */
{ .off = 0x24 },                                  /* WSR */
{ .off = 0x28, .writeonly = true,
  .alias = 0x24, .alias_clear = ~0u },            /* WCR */
```

**USART's ICR/ISR cannot use an alias**, because the positions do not line up
(`TCBGTCF` is ICR bit7, `TCBGT` is ISR bit25). It has to translate by name,
which is one reason USART is a standalone device instead of a regbank entry.

### 2.6 Write hooks: for what the table cannot say

Aliases cover "writing A changes B". What remains is a different class: **the
side effect of the write is a change in system state, not in a register.**

There is only one such place today — the RCC clock registers. Writing
`CSR`/`CFGR`/`DLL1CR` changes the CPU frequency, and the QEMU-side SysTick
rate must follow (§3). No table can express that:

```c
bool (*write_hook)(SifliRegBankState *s, uint32_t off, uint32_t value);
```

Returning `true` means the hook took over and the table does nothing further.
The hook can reach other registers with `sifli_regbank_set_bits()` /
`sifli_regbank_clear_bits()`.

### 2.7 Read hooks and peers: the two things GTIMR needs

The hook in §2.6 covers side effects of writes. GTIMR needs the reverse:
**its value is not stored at all**. Nothing written decides what it reads back,
and no periodic update can keep up — **it is supposed to change between two
reads**, so it can only be computed at read time:

```c
void (*read_hook)(SifliRegBankState *s, uint32_t off, uint32_t *value);
```

The hook receives "the value the table would have returned" (stored bits after
force1/force0) and may replace it entirely; only touch the offsets you own.
GTIMR is currently the only user (§3.3).

GTIMR's rate also depends on a register in **another bank** (`RTC_CR.LPCKSEL`
selects crystal or RC), so a regbank has an optional `peer`: the machine wires
them together with `sifli_regbank_set_peer()` once both exist, and the hook
reads it **at run time**, not at setup time. A bank without a peer leaves it
NULL; check for NULL before use.

### 2.8 Offsets not listed

They read 0 and are logged with `LOG_GUEST_ERROR`. Running with
`-d guest_errors` shows which unmodelled registers the firmware touched —
this is the main way to decide "what to build next".

---

## 3. Timebase: RCC, SysTick and GTIMR

A "second" in the firmware is decided by three things: the CPU frequency
(RCC → SysTick), SysTick's own clock source (the tick clock), and the free
running counter `HAL_GetTick()` reads (GTIMR). **All three must be right**, and
each failure shows up somewhere else. Each subsection below covers one class.

### 3.1 RCC decides SysTick

This is the only **strong cross-module coupling** in the whole model, and it is
easy to miss.

The firmware computes `SystemCoreClock` **itself from the RCC registers**
(`HAL_RCC_GetSysCLKFreq()` → `GetHCLKFreq()`):

```c
uint32_t r = 48000000;                          /* default */
if (core_id == CORE_ID_HCPU)
    switch (hwp_hpsys_rcc->CSR & 3) {
    case RCC_SYSCLK_DLL1: r = HAL_RCC_HCPU_GetDLL1Freq(); break;   /* = 3 */
    }
return r;                                        /* then divide by CFGR HDIV, 0 means 1 */
```

The QEMU-side SysTick rate is decided by the machine's `sysclk`. **The two must
agree**, otherwise the firmware's 1 ms is not 1 ms.

The SDK's own boot flow (`HAL_PreInit` → `HAL_RCC_HCPU_ConfigHCLK(240)`) finally
switches `CSR[1:0]` to DLL1, making the frequency 240 MHz. If the machine clock
is still at the 48 MHz reset value, **every delay in the firmware becomes five
times longer**.

So the RCC table has a hook that recomputes when `CSR`/`CFGR`/`DLL1CR` are
written (`sf32lb52x_rcc_update_clocks()`, `hw/arm/sf32lb52x-periph.c:217`). The
machine hands `sysclk` to every bank (only RCC uses it).

**Publish a new frequency with `clock_update_hz()`, not `clock_set_hz()`.** The
latter only caches the value in the clock object; consumers keep the old value.
`clock_set_source()` copies the frequency once when the clock is **connected**
and never again; a run-time change must go through the `clock_propagate()` in
`clock_update_hz()`. Getting it wrong reports no error — the timebase simply
keeps running at the connection-time value, off by one ratio. This trap was hit
for real in §3.2.

One piece of good news: **the frequency is self-consistent**.
`HAL_RCC_HCPU_GetDLLFreq()` recovers the frequency from the `DLL1CR` stage
field (`freq = stg * 24M + 24M`), and `EnableDLL` writes exactly
`stg = (freq - 24M) / 24M`. So as long as `DLL1CR` stores the written value and
forces READY, writing 240 MHz reads back as 240 MHz with nothing extra to
maintain.

**The USART baud rate does not matter**: `SystemFixClock` is the compile-time
constant 48 MHz (`bf0_hal.h:198`), BRR is derived from it, and the RCC registers
play no part.

This coupling is guarded now: `notes/qtest-sifli.sh` [13] proves that changing
HCLK does not change the refclk period, and [14] proves that flipping
`SYST_CSR.CLKSOURCE` switches the rate with it.

### 3.2 The tick clock: SysTick's other source

On the 52x family SysTick **does not have to** use HCLK. In `rt_hw_systick_init`
(`drv_common.c:126`) the firmware picks the source at compile time; the a128r16
build takes the high-precision branch:

```c
HAL_RCC_HCPU_ClockSelect(RCC_CLK_MOD_HP_TICK, RCC_CLK_TICK_HRC48); /* CSR[14:13]=2 */
HAL_Delay_us(200);
HAL_RCC_HCPU_SetTickDiv(60);                                      /* CFGR[21:16]=60 */
HAL_SYSTICK_Config(800000 / RT_TICK_PER_SECOND);                  /* LOAD=799, 1 ms */
HAL_SYSTICK_CLKSourceConfig(SYSTICK_CLKSOURCE_TICK_CLK);          /* refclk, not HCLK */
```

48 MHz / 60 = 800 kHz. The other two branches (`BSP_PM_FREQ_SCALING` uses
`32768 / 2`; with neither defined, HCLK — `drv_common.c:144-158`) need nothing
extra from the model, but they show that **this frequency is chosen by the
firmware, not fixed** — so the model recomputes it from the registers (in the
same hook as §3.1). The firmware walks this tree at boot and again on every PM
frequency change; a hard-coded constant silently stops matching after the first
change. On the machine side this is **a second independent Clock**
(`systickclk`), connected to SysTick's `refclk`.

Two traps in that chain:

1. **`refclk` not connected.** `hw/arm/armv7m.c:463` forwards `refclk` to
   SysTick only when it has a source; with no source QEMU instead **forces**
   `SYST_CSR.CLKSOURCE=1` (`hw/timer/armv7m_systick.c:143`, `:207`), so SysTick
   counts the CPU clock instead of those 800 kHz. The symptom is a **frame loop
   tens of times too fast** — measured at 0.13 s per frame where the firmware
   wants 3 s. The firmware really did select `refclk`: after writing CMSIS's
   `CLKSOURCE=1` it uses a read-modify-write to clear bit2 (the trace shows
   `CTRL=0x7`, then `CTRL=0x10003`).
2. **`clock_set_hz()` does not propagate** (see §3.1). Wrong is silent; SysTick
   keeps the connection-time value. One intermediate version measured
   **41/s**, exactly 32768/800 — the tick clock had stayed on LXT the whole
   time instead of the 800 kHz.

Upstream also needed one fix: the two `if`s in `systick_cpuclk_update()` /
`systick_refclk_update()` (`hw/timer/armv7m_systick.c:217`, `:231`) had only a
comment and **no `return;`**. The comment says the other clock's change may be
ignored, but the code changed the period anyway — so **whichever clock changed
last won**. Upstream never exposed this because real-board clocks are usually
settled after boot, while the model retunes both at run time. With the returns
added, only the source selected by `CLKSOURCE` can change the period.

After the fix, measured: 14 `Fill framebuffer` frames and 8 `__main loop__`
lines in 45 seconds, exactly what `mdelay(3000)` / `mdelay(5000)` look like at
1 kHz (when broken it was one frame in 20 seconds).

`notes/qtest-sifli.sh` [13] pins this down: after programming the tick clock to
800 kHz, switching HCLK to 240 MHz must leave the refclk period unchanged
(measured by two `SYST_CVR` reads; the two programming traps are documented in
that item). **This is the only upstream QEMU file changed by this tree**
(`da8df8ee59`), and it is the easiest thing to lose silently in a rebase or
when upstreaming — losing it makes [13] fail, where before nothing would
notice.

56x has no fixed tick source: `drv_common.c` defines
`SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT` only for 52x/57x. 56x takes either
`BSP_PM_FREQ_SCALING` (LXT/2 = 16 kHz, `LOAD=16`) or HCLK. Both paths are pinned
by `verify-sifli.sh` item 13 with real firmware (hello_world; the 3-second
`rt_tick` delta is about 3000, and 0 or hundreds of thousands when the tick
source is wrong). A full PM-enabled firmware enters standby, and the model does
not implement sleep/wake (the PC stops in `sifli_standby_handler`), so that
build is not part of the check.

### 3.3 GTIMR: the free counter behind `HAL_GetTick()`

`HAL_GetTick()` (`drv_common.c:322`) reads `HPSYS_AON.GTIMR` (`0x500c0034`), a
free-running counter, converted to milliseconds as `t * 1000 / 32768`
(`:357`). **It really has to run**: when treated as an ordinary register (always
reading back a constant), `HAL_GetTick() - Tickstart` is always 0, **every** HAL
timeout in the SDK never fires, and wait loops turn from "timeout error" into
**infinite loops**.

The first `example/rt_driver` run hit exactly this: serial stopped at
`msh />`, not a single `__main loop__` line, 16 `screendump`s all black, and
`-d guest_errors` had **no LCDC/QSPI errors at all** (only the unmodelled audio
offsets). It looked like a broken LCD but had nothing to do with the LCD:

- **Locate with PC/LR, do not guess**: `info registers` showed PC in
  `HAL_GetTick` and LR in `I2C_WaitOnFlagAndDetectError`. Reading the TCB from
  `rt_current_thread` (`0x2000d29c`) and running addr2line over the flash return
  addresses on the stack gave `tp_init_thread_entry` (`drv_touch.c:489`) → ft6146
  `init` → `read_regs` → `rt_i2c_transfer`. **Touchscreen init was waiting on
  I2C.**
- **Why the screen went black too**: `tp_init` is a priority-12 thread and
  spins without yielding; priority-15 `main` is ready but never scheduled, and
  priority-30 `lcd_refr` never runs at all — hence not a line of LCD log.
  **The same model bug showed its symptom on a completely unrelated
  peripheral.**
- **Fix**: GTIMR is no longer an ordinary register but a **read hook computed on
  demand** (`sf32lb52x_hpsys_aon_read()`, `hw/arm/sf32lb52x-periph.c:502`), with
  the value
  `muldiv64(qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL), hz, NANOSECONDS_PER_SECOND)`.
  The two mechanisms are in §2.7. **No timer, on purpose**: waking up 32768
  times a second to feed a register nobody polls is worse than computing it on
  read — it is supposed to change between reads anyway.
- **The rate is not constant**: `sf32lb52x_gtimr_hz()` (`:493`) selects between
  the 32768 Hz crystal and the 10000 Hz RC according to `RTC_CR.LPCKSEL`
  (`HPSYS_AON_GTIMR_LXT_HZ` / `_RC10K_HZ`, `:490`). That bit lives in the **RTC
  bank**, not the AON bank, and is reached through the regbank `peer` (§2.7). At
  reset LPCKSEL is 0 and the model reports the RC rate, matching hardware.
- **Deliberately not done**: the RC path has another branch where the firmware
  divides by a calibrated frequency instead of 10k (`drv_common.c:351`); the
  model never produces that value, and the firmware used for verification runs
  on the crystal.
- **Regression check**: `notes/qtest-sifli.sh` [15] checks that it is counting
  and follows `RTC_CR.LPCKSEL` between 32768 (crystal) and 10000 (RC). This used
  to be item 6 of `verify-sifli.sh`; moving it to qtest is what got it into CI
  (verify item 7 runs qtest-sifli.sh, so that coverage is not lost).
- **I2C had no model at the time** (I2C1–4 start at `0x5009c000`), so the
  touchscreen was unusable in QEMU — it failed by timing out cleanly instead of
  wedging the system. LCD verification did not need it. It was modelled later
  (§10) and the whole chain works now; the debugging story above holds either
  way — **the symptom was on the LCD, the disease was on I2C**.

> A number such as `[152104]` in the log **is not milliseconds**:
> `ulog_get_tick()` (`drv_common.c:750`) returns the raw GTIMR value; divide by
> 32768 to get seconds. Reading it as milliseconds makes the firmware look tens
> of times too fast.

---

## 4. Thin USART semantics

`hw/char/sifli-usart.c`. The register definitions live in
`drivers/cmsis/Include/usart.h` and are **shared by all five series**, so one
model covers them all. Key points:

- **TXE (ISR bit7) is always 1**: there is no FIFO to fill and no shift register
  to drain.
- **TC (ISR bit6) is set at reset and again after every TDR write**, and can be
  cleared through ICR. Every console line goes through this:
  ```c
  UART_INSTANCE_CLEAR_FUNCTION(&handle, UART_FLAG_TC);   /* ICR |= TCCF */
  __HAL_UART_PUTC(&handle, c);                           /* TDR = ch */
  while (__HAL_UART_GET_FLAG(&handle, UART_FLAG_TC) == RESET);   /* drv_usart.c:263 */
  ```
  The last line is a **bare `while` with no timeout**; if TC never sets, it is
  an infinite loop.
- **BUSY (ISR bit16) and EXR read 0**: a transfer is never in progress.
- One received byte is buffered, RXNE is set, reading RDR clears it; while the
  byte is pending, tell the chardev not to deliver more.
- `BRR`/`CR2`/`MISCR`/`GTPR`/`RTOR` are stored but have no effect — baud rate,
  flow control and sampling point do not change the character the host sees.
  `CR3` is stored too, **with one exception, `DMAR` (bit6)**: it decides whether
  the `dma-rx` request line is raised (§5.1).

**Not needed**: TEACK/REACK (52x's `UART_CheckIdleState` has the wait under
`#if 0`), DRDR/DTDR (the HAL never touches them), FIFO enable (the HAL never
writes `FIFOEN`).

### Interrupts

The enable bits live in CR1, but **the status bits are not at the same
position** (`PEIE` is CR1 bit8, `PE` is ISR bit0), so the interrupt condition
cannot be written as a bitwise AND of two registers; each one is checked
individually. The ICR→ISR mapping is the same story (`TCBGTCF` is ICR bit7,
`TCBGT` is ISR bit25): translate by name rather than shift.

### Receive goes through DMA, not the RXNE interrupt

This board's console **opens uart1 in DMA mode** (`CONFIG_BSP_UART1_RX_USING_DMA=y`
in `board.conf`), so the firmware never takes the RXNE→interrupt path in the
model: bytes go USART request line → DMA channel → IDLE interrupt works out how
many arrived, and only then reach the shell. Get only USART right and the
prompt prints, but typing does nothing.

---

## 5. DMA controller

`hw/dma/sifli-dma.c`. Register definitions live in
`drivers/cmsis/sf32lb52x/dmac.h` (**one per series**, unlike USART). The base
address is passed in by the machine: DMAC1 in HPSYS, DMAC2 in LPSYS. Eight
channels, each a flat 0x14-byte register block, not an array of structs.

### 5.1 Requests are levels, not pulses

DMA has **64 input lines indexed by request number**, not one per channel. This
follows the `CSELRn` request mux: the controller only knows "request n is
asserted" and has to consult `CSELRn` to know which channel should act on it —
**and it re-checks on every transfer**, because the HAL's `DMA_AllocChannel`
picks the first free channel, so a request can move channels at any time.

Request lines are **level-sensitive**: the source holds the line until the
transfer that consumes it happens. This is required, not stylistic — when the
console is reopened the firmware calls `HAL_DMA_Start` before setting
`CR3.DMAR`, and bytes that arrived before that can only be rediscovered because
the line is still high. So both the `CCR` EN 0→1 edge and a `CSELRn` write must
**rescan every request line**; otherwise the first character typed after a
reopen sits in RDR until the next keypress.

### 5.2 The reentrancy guard is required

Moving one byte uses `address_space_read(CPAR)`, and CPAR points at USART's
RDR. That read clears RXNE and calls `qemu_chr_fe_accept_input()`, which
**synchronously** calls back into `sifli_usart_receive()`, puts the next byte in
RDR and raises the request line again — a nested entry into DMA processing.

Without a guard, the nested call writes the second byte with a **not yet
advanced CM0AR** and silently corrupts the ring buffer. Therefore:

- `req_level[n] = level` is recorded **before** the guard check — otherwise the
  nested edge is lost and the byte it carried is never moved.
- the outer invocation **loops** inside the guard until the request line drops,
  consuming bytes delivered by nested calls after the outer CM0AR has advanced.

Each call moves at most `SIFLI_DMA_MAX_DRAIN` bytes and leaves the rest to the
bottom half — a large paste should not occupy the thread until it is all moved.

### 5.3 Circular mode must reload the address, not just the count

On a CIRC wrap the hardware **restores CM0AR to its channel-enable value**, not
just `CNDTR`. Reloading only the count means the buffer keeps writing forward
after the first wrap: uart1's DMA target is RT-Thread's 64-byte receive ring
(`RT_SERIAL_RB_BUFSZ`), so pasting 420 bytes at once overwrites the 356 bytes of
heap behind it — RT-Thread then fails an assert in `rt_thread_timeout` and
hardfaults. So `cpar_reload`/`cm0ar_reload` are latched at enable time and
restored on wrap.

> Note: a 64-byte ring cannot hold a 420-byte paste and **a real board loses
> the same data** (IDLE only fires once per burst). That loss is a property of
> the firmware buffer, not a model bug; what the model must guarantee is that
> it **does not write out of bounds**.

### 5.4 What is not done

- **TEIF is never set**: nothing the model moves can fail.
- **Priority (PL), CBSR and DBGSEL are stored but have no effect**: there is no
  bus contention to arbitrate and no bus error to report.
- **HT/TC flags are set as usual** (visible in `ISR`), but the channel IRQ is
  raised only when the matching `TCIE`/`HTIE`/`TEIE` is set. On the UART RX path
  neither callback is connected (the ends are weak empty functions); the work is
  done by IDLE.
- **MEM2MEM runs to completion on the EN write**: such a channel has no
  peripheral to raise a request line. `drv_lcd_fb.c` uses it. CIRC+MEM2MEM would
  rewrite the same buffer forever, so it is also subject to the transfer budget.
- **Enabling with CNDTR = 0 moves nothing**: the 56x PTC code loader enables a
  channel exactly that way — it first writes the table address into CM0AR of a
  HAL-allocated DMA1 channel, then enables the channel with a count of 0; the
  real length is written into CNDTR later by the PTC program. A model that
  moved unconditionally on enable would advance CM0AR by 4 bytes early and put
  the PTC table address one word off. `qtest-sifli.sh` [6b] pins this.

### 5.5 The external EXTDMA (52x)

`hw/dma/sifli-extdma.c`, `0x5000_1000`, IRQ 77: one register set, no channels.
It does uncompressed mem2mem copies (LCD layer moves); writing `CCR.EN` copies
everything within that write.

On completion `ISR` sets GIF/TCIF/HTIF together: the HAL has two wait paths, one
polling TCIF and one HTIF, and a synchronous model has no "half done" moment, so
setting both keeps either path from spinning. When `CMPRCR.CMPREN` is set the
model does not guess the compressed format; it sets TEIF and refuses, leaving
`CNDTR` unchanged.

The same peripheral sits at `0x4001_7000` on 56x, modelled by
`sifli-ramless.c` together with PTC1, so this standalone device is instantiated
only on 52x.

---

## 6. EZIP (decompression accelerator)

LVGL's GPU backend, `middleware/ezipa_dec/` and DFU all use it. Window
`0x50006000`–`0x5000609c` (40 words), IRQ 89.

### 6.1 Completion handshake: two interrupt registers, neither gated by INT_EN

The HAL has two paths, and they wait on **different registers**:

| Path | Waits on | Source |
|---|---|---|
| `HAL_EZIP_Decode` (polling) | `while (0 == INT_MASK)` | `bf0_hal_ezip.c:599` |
| `HAL_EZIP_Decode_IT` (interrupt) | `INT_EN = END\|…`, ISR reads `INT_STA` | same file `:678`, `:496` |

So on completion the model sets **both** `INT_STA` and `INT_MASK`; both are W1C
and neither is affected by `INT_EN`. `INT_EN` gates only the interrupt line
(`INT_EN & INT_MASK`, level). Implementing one alone hangs: the polling path
never sees it, and it never touched `INT_EN`.

`EZIP_CTRL` bit0 written 1 starts a job, and the model **finishes it inside that
MMIO write** — when the write returns, `INT_*` are set and IRQ 89 is raised, so
the firmware's next semaphore take succeeds.

### 6.2 Input length: on 52x nobody writes `SRC_LEN`

`HAL_EZIP_MULTI_BLOCK_DECODING_SUPPORTED` is defined only when
`EZIP_EZIP_PARA_LAST` exists (`drivers/Include/bf0_hal_ezip.h:36`), and 52x's
`ezip.h` has no such field — so the `SRC_LEN` write in `HAL_EZIP_Decode` is
**compiled out** and the register stays 0. That is not the model cutting a
corner; it is what the chip does.

The model therefore reads the length from the bitstream:

| Mode | What `SRC_ADDR` points at | Where the length comes from |
|---|---|---|
| GZIP | a raw deflate stream | zlib stops at `Z_STREAM_END` |
| LZ4 | `[LE u32 block length][LZ4 block]` | read those 4 bytes first |
| EZIP private | a private bitstream | handed to the tool, which knows |

**"GZIP mode" does not eat a gzip stream; it eats raw deflate.** The SDK asset
command is `ezip -gzip <file> -length -noheader` (the note at
`docs/source/zh_CN/app_note/ezip_tool_usage.md` says "everything after the
4-byte length is gzip-compressed data, i.e. fed directly to the hardware ezip").
The header is already stripped. The sample asset confirms it: the `1f 8b 08 08`
that looks like a gzip header in `assets/gzip_input.dat` is in a commented-out
line; the real stream is an anonymous deflate block, with gzip's CRC32/ISIZE
trailing it (the deflate decoder never reaches them, and the hardware ignores
them too). The model therefore uses `inflateInit2(&z, -15)`; handing it a
complete gzip stream decodes wrong, exactly as on hardware.

The read upper bound is the device property `window-bytes` (default 1 MiB),
clamped to the end of the memory region containing the source address. There is
an `address_space_translate()` trap here: **its `len` is in/out** — it comes in
as the caller's bound and goes out clamped to the region end by
`physmem.c:395`; leaving it uninitialised clamps with stack garbage, giving a
random `len == 0`.

### 6.3 Private format: actually run the SDK's ezip tool

The SDK has no software decoder for the private format
(`external/ffmpeg/libavcodec/ezipdec.c` only copies the packet into a frame
buffer). So the machine property `ezip-tool=` (or the environment variable
`SIFLI_EZIP_TOOL`) points at `tools/png2ezip/ezip_linux`, and the model invokes
it synchronously with `g_spawn_sync()`:

```
ezip -convert in/image.ezip -spt 1 -dpt 1 -binfile 1 \
     -dec_off_no_header 0 -outdir out
```

Two details were calibrated against the SDK's own assets, not guessed:
`-binfile 1` changes the extension to `.bin` (the output is `image.bin`, not
`image.ezip`); the output file has a 4-byte container header (width and height,
big-endian u16) that must be skipped before writing to `DST_ADDR` and is also
used to fill `DB_DATA1`.

**Palette streams need alpha decoded twice.** A type 0x13 (PXL_RGB565) stream
is palette indices; colour and alpha both live in the table (B,G,R,A per entry;
the index stream carries no alpha). The tool's RGB565 output drops alpha and
rounds colour, so when feeding the co-engine (§6.5) the model uses `-dpt 0` for
RGB888, rewrites each table entry's colour to hold only the green channel =
alpha byte (alpha written as 255), decodes again, and takes the green channel as
coverage. The AHB-to-memory path targets 565 anyway, so it keeps a single
`-dpt 1`. qtest [9e] embeds the SDK watch asset `img_calendar.tmp.c`'s 685-byte
bitstream to pin this path.

`window-bytes` (the read bound when the length is unknown) defaults to 1 MiB:
the compressed stream for a full-screen watchface exceeds 64 KiB.

**The invocation blocks synchronously inside MMIO write handling.** Acceptable
for a development model, but it stops the vCPU for tens of milliseconds, and
palette streams run twice. Only the private format takes this path. If no tool
path is given or the tool is missing, log `LOG_GUEST_ERROR` and complete
normally rather than hanging.

### 6.4 What is not done

- AEZIP / animation (`AEZIP_CTRL`, `FRAME_*`, `SEQ_NUM`) only store registers.
- `OUT_SEL = EPIC` with a non-private format: the HAL rejects it itself
  (`bf0_hal_ezip.c:103`), and the model also logs `LOG_GUEST_ERROR` and finishes
  with `END` — **only the private format has a container header, so only it
  knows how large the image is**, and `ezip_coeng_store()` uses that to compute
  bytes per pixel (§6.5).
- `IN_SEL` selecting NAND/QSPI input: only AHB input is implemented.
- Multi-block decoding: compiled out on 52x anyway.

### 6.5 `OUT_SEL = EPIC`: the decoded frame feeds EPIC's 2D pipeline instead of memory

With `OUT_SEL = EPIC`, `DST_ADDR` plays no part — pixels go into EPIC's input,
not the address space. So the model must not write memory as it does for AHB;
it **keeps the decoded frame inside EZIP** for `epic_run()` to fetch. The two
devices are joined by a QOM link (EPIC's `ezip` property, wired in
`hw/arm/sifli-sf32lb52x.c`), **not** by having EPIC read EZIP's MMIO window —
that is not memory, and reading it as memory decodes nothing.

Who consumes the frame is decided on the EPIC side, in two ways:

- 52x/56x/57x have a global `COENG_CFG`: `COENG_CFG.EZIP_EN`(bit0) is set and
  `EZIP_CH_SEL`(bits[2:1]) selects the channel of one layer. **The channel is
  not the layer number**: HAL's `LayerIdx2CH()` (`bf0_hal_epic.c:1445`) encodes
  VL as 0 and L0 as 1.
- 58x has no `COENG_CFG`: each layer declares that its input comes from EZIP
  with its own `CFG.EZIP_EN`(bit31), and `MISC_CFG.EZIP_SEL` selects the
  decoder (`bf0_hal_epic.c:1593-1604`). Looking only at the global register
  treats 58x's EZIP layer as an ordinary memory layer and draws the compressed
  stream as ARGB8888 noise.

**The window (`START_POINT`/`END_POINT`) really is written in EPIC output
mode** (`bf0_hal_ezip.c:288-324`), column in bit31:16, row in bit15:0. The
hardware decodes only that rectangle — when a layer is clipped by the canvas,
the whole image is not needed. The host tool always emits the whole image, so
the model crops by the window. The window origin is `(start_col, start_row)` of
the source image, which is also the source coordinate the layer's `TL_POS`
refers to: HAL's TL is the top-left of the **clipped** source area, not the
original `(0,0)`. Thus **unscaled**, the frame starts at `MAX(TL, canvas TL)`;
with scaling, the frame goes through VL's transform unit like any other layer
(§7.7): the window origin is `transform(MAX(TL, canvas TL))`, each output pixel
is mapped back to a source coordinate `s`, and the frame pixel at `(s - origin)`
is taken; anything outside the window is not drawn. The HAL allows scaling an
EZIP layer and rejects only rotating it (`bf0_hal_epic.c:6196-6204`); with
scaling, `SCALE_RATIO`, `SCALE_INIT`, `EXTENTS` and TL/BR are written as usual.

**Pixels are fed to EPIC as ARGB8888.** The HAL folds every EZIP layer's format
to `EPIC_L0_CFG_FMT_ARGB8888` (`bf0_hal_epic.c:722`), while the tool emits
565/565A/888/888A (see the container header in §6.3). The model derives bytes
per pixel from the container header plus decoded length:

| Bytes/pixel | Container format | Layout |
|---|---|---|
| 2 | 4 | RGB565 (no alpha) |
| 3 | 4 | RGB888 (B,G,R) |
| 3 | 5 | ARGB8565 (565 little-endian + alpha) |
| 4 | 5 | ARGB8888 (B,G,R,A) |

565-family values are expanded to 8888 by bit replication — EPIC packs back to
565 on output losslessly; 888/888A already match EPIC's byte order and are
copied directly. **An unrecognised format is logged and the frame dropped**;
never decode it as something else.

**Decoded alpha participates in blending by default**: with neither `ALPHA_SEL`
nor `ALPHA_BLEND` set, the model uses the pixel's own alpha (255 for ordinary
RGB sources). The HAL passes `EPIC_LAYER_OPAQUE` for such layers, leaving both
bits clear (`bf0_hal_epic.c:3098`), and the SDK's own `example_ezip` case
(`example/hal_example/src/example/example_ezip.c`) computes expected pixels
from the asset — expected values are blended onto the background using decoded
alpha, so the real chip does blend.

**`OUT_SEL = EPIC` jobs always finish with `END`, never with an error bit.**
EPIC clears its "EZIP running" flag **only** from the completion callback
(`EPIC_EzipCpltCallback`, `bf0_hal_epic.c:6138`), and `HAL_EZIP_IRQHandler` calls
that callback only on END (`bf0_hal_ezip.c:530`) — reporting an error means the
firmware stays forever in `while (epic->coeng_state)` (`bf0_hal_epic.c:4688`).
So whether the model cannot decode (missing tool, bad stream) or cannot store
(unknown format), it logs `LOG_GUEST_ERROR` and finishes with `END`: **failures
are visible through the log and through "EPIC finds no frame"**, not through a
status bit that hangs. The AHB path has a caller polling `INT_MASK`, and keeps
reporting `BTYPE_ERR`/`ETYPE_ERR` (pinned by qtest [7d]).

**co-engine enabled but no decoded frame** (EPIC ran first, EZIP did not run or
failed): EPIC logs `LOG_GUEST_ERROR` and skips the layer — never read `SRC`
(that is the compressed stream address) as pixels.

---

## 7. EPIC (2D graphics engine)

52x/57x at `0x50007000`, 56x/58x at `0x40007000`, IRQ 62. There are three
register layouts (52x, 56x, 57x); 58x reuses 56x's CFG bitfields with its own
offsets. Selection is described in §7.8; series details are in §16.

### 7.1 There is no opcode

`EPIC_RUN()` is just `COMMAND |= START` (`bf0_hal_epic.c:522`), and `COMMAND`
has only `START`(bit0) / `RESET`(bit1). **The hardware has no "what is this job"
field** — what a job does is fully determined by the registers live at that
moment: `CANVAS_*` + `AHB_*` give the destination rectangle, memory address,
stride and output format; each `Ln_CFG.ACTIVE` decides which layers take part.

The model reads the assignment the same way: fill `CANVAS_BG` over the
rectangle (unless a bypass bit is set), then blend every ACTIVE layer in
hardware order (L0 is the background drawn first, VL is the foreground drawn
last). Fill, copy and blend are the same path on hardware, and the same in the
model — `HAL_EPIC_Copy_IT` and `HAL_EPIC_BlendStart*` differ only in which
registers they leave behind.

### 7.2 Why completion must be synchronous

On 52x `EPIC_WaitDone()` is a bare `while (STATUS != 0)` (`bf0_hal_epic.c:4431`).
Worse is `EPIC_WaitValidInstance()`: when `STATUS != 0` and a RAM shadow exists,
it redirects subsequent register writes **to the shadow** and then calls
`EPIC_WaitDone()` — so as soon as the model reports "busy", the firmware spins
forever, and the stack does not show it. STATUS is therefore always 0: the job
is finished inside the write.

### 7.3 Alpha polarity comes from the source format

`Ln_CFG` has `ALPHA_SEL`(bit4), `ALPHA[12:5]`, `ALPHA_BLEND`(bit31). The HAL
writes them as (`bf0_hal_epic.c:1897`, `:4025`):

- source has an alpha channel (not RGB565/RGB888/MONO) → set `ALPHA_BLEND`, use
  `px.a * ALPHA / 255`
- source has no alpha → set `ALPHA_SEL`, use the `ALPHA` constant
- whole layer opaque → set neither, use the pixel's own alpha (255 for colour
  sources)

Note that `ALPHA` is written in **both** of the first two cases, so the order of
checks is **`ALPHA_SEL` first, then `ALPHA_BLEND`**; the reverse treats a
per-pixel blend as a constant blend, and the constant happens to be the value
the caller passed, so it "looks about right" — qtest pins this.

**Source byte layouts**: ARGB8565 is **3 bytes** — 565 little-endian followed by
one alpha byte, not 2 bytes. A8/A4/A2 store coverage only; colour comes from the
layer's `FILL` register. A4/A2 pack low nibble first and pad each row to a whole
byte. `A8` + `WIDTH=0` is the HAL's encoding for a solid MONO fill: no memory
read, colour from `FILL`, coverage 255. L8 needs a palette and is still not
implemented.

**`CFG.FILTER_EN` is a colour key, not scaling interpolation.** It works with
the layer's `FILTER` register: when a source pixel's colour equals
`FILTER[23:0]`, the whole pixel is skipped and the destination is kept. The bit
is bit15 on 52x and bit14 on 56x/57x/58x because CFG's layout differs; each
decode reads its own bit.

**`MASK_*` is per-pixel coverage.** `MASK_CFG` has one enable bit per layer
(L0=bit2, L1=bit3, L2=bit4, VL=bit5), `WIDTH` (byte stride), `A4`(bit0) and
`ACTIVE`(bit28); the source is `MASK_SRC`, the rectangle
`MASK_TL_POS`/`MASK_BR_POS`. By default the layer alpha is scaled by
`alpha * mask / 255`; `OVERWRITE`(bit1) replaces it with the mask value. The
rectangle is in **canvas coordinates** and does not follow the layer's
rotation/scaling (`rotate_and_mask_demo()` is exactly a mask stuck to the
canvas). An A4 mask packs low nibble first, like A4 sources. Coverage outside
the rectangle is 0 — layers are clipped to the mask rectangle, and the HAL
always puts the rectangle over the whole mask buffer (`bf0_hal_epic.c:3289`).

### 7.4 The two bypass bits in `CANVAS_BG`

`BG_BLENDING_BYPASS`(bit24 — spelled that way in the SDK, with two Gs),
`ALL_BLENDING_BYPASS`(bit25): **either one set means the canvas is not
cleared**. The copy path sets `ALL_BLENDING_BYPASS` and leaves `CANVAS_BG` at 0;
clearing anyway would erase the destination it is about to read.

### 7.5 Still not done (logged, STATUS=0 as usual, but the picture is wrong)

Mirroring (`VL_MISC_CFG.H_MIRROR`/`V_MIRROR`: the HAL supports it, but no SDK
driver ever sets it), YUV input, dither, L8 source format (needs a palette),
**rotation** of co-engine layers (the HAL rejects it, §6.5), and
`AHB_CTRL.DESTINATION = LCD` (only memory output is implemented). VL rotation
and scaling, co-engine layer **scaling**, and layer masks (`MASK_*`, §7.3) are
**no longer** in this class; see §7.7 and §7.3.

**Completing anyway** when these appear is deliberate: the job used them, the
firmware is waiting, and a hang is harder to diagnose than a wrong picture. L1/L2
do not exist on this chip (the HAL defines `EPIC_L2_L1_INVALID` for
`SF32LB52X`, `bf0_hal_epic.c:154`); the registers store values but are
unreachable.

### 7.6 co-engine: a layer's input comes from EZIP (done)

When `COENG_CFG.EZIP_EN` is set, the layer selected by `EZIP_CH_SEL` **does not
take pixels from `SRC`** — its input is the frame decoded by EZIP. `VL_SRC`
still points at the compressed stream, and reading it like an ordinary layer
would draw the bitstream as pixels. **58x has no `COENG_CFG`; each layer names
itself with `CFG.EZIP_EN`(bit31)** (§6.5). The model fetches the frame through
the EZIP device's link (the `ezip` property the machine wires up); geometry and
alpha rules are in §6.5, and a missing frame is logged and the layer skipped.

Only the layer `CH_SEL` names uses co-engine; the others read `SRC` as usual.
With scaling, this path shares the same inverse mapping as ordinary memory
layers (`epic_vl_transform_apply()`), only sampling inside the frame — see §6.5
and §7.7. The HAL rejects rotation of co-engine layers, so rotation is not a
concern here.

### 7.7 VL rotation and scaling (done)

52x has a transform unit only on VL; 56x/58x can transform L2 and VL; 57x's L2
is a matrix layer (no EXTENTS/ROT/SCALE block) and only VL transforms.
`VL_ROT`, `VL_ROT_M_CFG1/2/3`, `VL_SCALE_RATIO_H/V`, `VL_SCALE_INIT_CFG1/2`,
`VL_EXTENTS` and `VL_MISC_CFG` belong to transform layers only; L0 and 57x's L2
have none of them. The HAL computes the forward transform on the CPU and leaves
the result as registers for the hardware to use (`bf0_hal_epic.c:2506-2966`
computes, `:3145-3250` writes); the hardware then maps each output pixel back to
a source coordinate. The model does the same.

**Reading the assignment.** As soon as these registers do not mean "identity",
the VL layer takes the transform path:

| Register | Meaning |
|---|---|
| `ROT.DEG_FORCE` / `ROT_DEG` / `ROT_M_CFG1.M_MODE` | rotation present |
| `SCALE_RATIO_H/V` ≠ `0x10000`, `SCALE_INIT_CFG1/2` ≠ 0 | scaling present |

When none holds, the original rectangle fast path runs and every byte is
unchanged — [8]/[8b] and the four sample points of `example/hal/epic` pin that.

**Inverse mapping.** For a canvas pixel belonging to the layer (offset `l`
relative to the top-left):

```
r        = (SCALE_INIT + l * SCALE_RATIO) >> 16          // unrotated source coordinate
source   = R(-ROT_DEG) * (r - PIVOT) + PIVOT - SRC_TL    // when rotated
```

The expression for `r` is not guessed: `EPIC_CalcDecImgArea()`
(`bf0_hal_epic.c:3755`) computes the co-engine window origin as
`(start_col * scale_x + scale_init_x) >> 16`, where `start_col` is exactly the
pixel offset relative to the layer's `TL_POS`. The rotation step is the inverse
of the HAL's forward transform (`TRANSFORM_POINT`, `bf0_hal_epic.c:1301`): source
point `u` lands on canvas
`TL + (R(θ)·(u + SRC_TL - PIVOT) + PIVOT) / scale`. `ROT_M_CFG2` is the pivot,
`ROT_M_CFG3` the pre-rotation source top-left, both relative to the layer's
top-left and 11-bit signed (signed since 52x; 55x's unsigned registers cannot
hold negatives, which is why the HAL adds the `d2`/`d3` translations,
`bf0_hal_epic.c:2627-2680`).

**Angles and sin/cos.** `ROT_DEG` is in **whole degrees**: the HAL's input is
tenths of a degree, divided by 10 before programming, with +1 added at exactly
0/90/180/270 so the quadrant is unambiguous (`bf0_hal_epic.c:2551`). The HAL
also forces `|sin|`/`|cos|` into `VL_MISC_CFG`'s `SIN_FORCE_VALUE`/
`COS_FORCE_VALUE` (Q1.12, i.e. the HAL's Q1.15 table shifted right by 3 —
`EPIC_SIN_COS_FRAC_BIT` minus `EPIC_VL_MISC_CFG_SIN_FRAC_BIT`), with signs from
`ROT_DEG`'s quadrant. The model reads them as written and only falls back to
computing from the angle when `DEG_FORCE` is clear.

**Sampling is bilinear.** `VL_FILTER`/`CFG.FILTER_EN` is not an interpolation
switch: that FILTER register holds RGB and is the colour key (§7.3). The inverse
mapping keeps the 16.16 fraction: 8-bit weights for unrotated layers, 12-bit for
rotated ones, fixed-point blending of the 2x2 samples per axis as
`(a*(D-w) + b*w + D/2)/D`. Sample coordinates are clamped to `EXTENTS`'
`max_col`/`max_line`; rotated layers additionally require the whole 2x2 footprint
to be inside the box, otherwise the pixel is not drawn.

**Compositing uses straight alpha.** When the destination carries alpha, the
blend must count its coverage in the denominator:

```
out_a   = a + dst_a * (255 - a) / 255
out_rgb = (src * a * 255 + dst * dst_a * (255 - a)) /
          (a * 255 + dst_a * (255 - a))
```

When the denominator is 0 (both fully transparent), keep the source colour and
do not divide. The old per-channel `/255` only agrees when destination alpha is
255.

**Outside the source.** Only the source area framed by `EXTENTS` is drawn — it
is the `clip_area` the HAL prepared and the window boundary it handed to the
co-engine (`bf0_hal_epic.c:3145`, `:3755`). Output pixels mapping outside the box
are left untouched: no sample, no blend.

**co-engine layers use the same inverse mapping.** When `COENG_CFG` swaps a
layer's input for the EZIP-decoded frame (§6.5/§7.6) and the layer is scaled, the
mapping is unchanged; only "sample `(sx, sy)` in `SRC`" becomes "take
`(sx - origin_x, sy - origin_y)` inside the frame", where origin is
`transform(MAX(TL, canvas TL))` — the frame is the window the HAL cropped with
the same `clip_area` (`EPIC_CalcDecImgArea()`, `bf0_hal_epic.c:3696-3790`), so the
frame boundary is the read boundary and output pixels outside it are not drawn.
Rotation is unreachable for co-engine layers (the HAL rejects it at entry,
`bf0_hal_epic.c:6200`): given an angled register set anyway, the model logs it
and draws untransformed rather than guessing.

**`SCALE_RATIO` 0 means "no scaling".** The HAL always writes `EPIC_SCALE_1`
for unscaled layers (`bf0_hal_epic.c:3375-3379`; `EPIC_ContResetVideoLayer` does
the same, `:3479-3483`) and never writes 0. Treating 0 as a transform collapses
the whole rectangle onto one source pixel, so the model treats 0 as "no scaling"
— the hand-written register set in [9b] is exactly this case.

**Verification.** `notes/qtest-sifli.sh` [8c] runs one 90° rotation and one 2×
magnification, with hand-derivable expected pixels (see the comments in that
item); [9b] pins co-engine's untransformed path, and [9d] adds a horizontal 2×
in the same window to pin scaled co-engine. Real-board firmware now has a
co-engine scaling sample: `scale_down_demo()` in
`example/rt_device/gpu/single_mode` runs `multiple = 1/2/3` in turn
(`src/main.c:534-552`); the model captures `buffer0`, decodes the same asset on
the host and compares pixel by pixel — 1× is byte-identical to before the
change, 2×/3× match the register-derived samples exactly (how to run it is in
`notes/build-and-verify.md`). Rotation still has no sample to compare against:
the SDK examples that really rotate (`single_mode`'s rotate+mask, LVGL's
`lv_draw_epic_img.c` → `HAL_EPIC_Adv`) only send the result to the LCD, printing
neither a checksum nor an expected pixel, and `docs/source/en/hal/epic.md` does
not describe the per-pixel algorithm either.

### 7.8 Three register layouts

The variant table in `hw/display/sifli-epic.c` reduces the differences to four
things: decode, layer table, global register offsets, and geometry field widths.
52x and 56x each have their own decode; 57x is a third CFG layout (FORMAT 4
bits, ALPHA_BLEND at bit13, WIDTH 15 bits@16, ACTIVE at bit31) and needs a
separate decode; 58x reuses 56x's decode with 52x's geometry widths.

| | 52x | 56x | 57x | 58x |
|---|---|---|---|---|
| Layers | L0/VL | L0/L1/L2/VL | L0/L1/L2/VL | L0/L1/L2/VL |
| Transformable | VL | L2/VL | VL | L2/VL |
| MASK | 0x0c0 | 0x0c0 | 0x0e0 | 0x0c0 |
| COENG | 0x0d0 | 0x0d0 | 0x0f0 | none |
| AHB | 0x0f8 | 0x0f8 | 0x15c | 0x0d8 |
| VL transform | 0x108 | 0x108 | 0x16c | 0x0e8 |
| L2 transform | — | 0x11c | — | 0x0fc |

57x inserts JPEG/decompression/colour-matrix blocks between co-engine and AHB,
so everything after MASK moves later; its L2 is a matrix layer without EXTENTS,
and `SRC/FILL/FILTER/MISC` are 4 bytes lower than 52x/56x. 58x is the opposite:
co-engine is gone, AHB moves up to 0xD8, and MASK stays at 52x's position.
`DEG_FORCE` is in `VL_ROT` bit12 only on 57x; the other series have it in
`MISC_CFG` bit29.

qtest pins these differences per machine: `[57-3]` checks 57x's L2 offset, MASK
0xe0, 13-bit coordinates and `DEG_FORCE` in `VL_ROT`; `[58-4]` checks 58x's L2
transform registers 0xfc/0x108.

---

## 8. Memory: PSRAM and the two address paths

### 8.1 PSRAM is just RAM

`mem_map.h` hangs PSRAM off QSPI1's capacity (`PSRAM_BASE 0x60000000`,
`PSRAM_SIZE = BSP_QSPI1_MEM_SIZE`), so the size is a **board property** and is
exposed as the machine property `psram-size`, default 16 MB — the value in
`sf32lb52-lcd_a128r16`'s board configuration.

**MPI1 itself may be flash or PSRAM.** The board's `BSP_MPI1_MODE` (NOR / NAND /
PSRAM / OPSRAM / HPSRAM / LEGACY / HYPERBUS) decides what sits behind the
0x1000_0000 CBUS window. a128r16's MPI1 is HYPERBUS PSRAM and its ptab code
partition says `exec: {region: psram1}`: at boot the code is copied from NAND/NOR
into PSRAM and executes at **CBUS 0x1000_0000**; the linker's PSRAM data lives at
**SBUS 0x6040_0000**. n16r8's MPI1 is OPSRAM, but its code partition XIPs from
MPI2 NOR (next paragraph). So the machine treats MPI1 as RAM by default
(`mpi1-psram`, default on), with 0x1000_0000 and 0x6000_0000 the same PSRAM;
boards whose MPI1 is NOR use `mpi1-psram=off` to make it read-only flash.

**MPI1 and MPI2 are independent windows, and boot code is not necessarily in
MPI1.** n16r8's NOR is on MPI2, its ptab puts the code partition at
`MPI2+0x20000` (`0x1202_0000`), and MPI1 stays 8 MB PSRAM. So `flash-base` names
the boot code partition (vector table and load address), not "the MPI1 window
base"; MPI1's CBUS view is always `0x1000_0000` and does not move with
`flash-base`.

On the model side there is only `memory_region_init_ram()`. Bringing it up is
MPI's job (read latency, write latency, QSPI mode); the registers the HAL asks
about are already answered by the RCC/MPI tables, and once the firmware believes
it is up, everything it does to this memory is an ordinary load/store.

**`hello_world` (the a128r16 build) never uses its data area**: its
`.RW_PSRAM_NON_RET` section has length 0, so check 9 puts nothing in the PSRAM
data area; but the code itself executes from MPI1 PSRAM (ptab's
`exec: {region: psram1}`), which is why the machine defaults to `mpi1-psram=on`.
`example/rt_driver` and `example/hal/epic` are the ones that really put things
there (EPIC's three buffers, 0x868a0 bytes; rt_driver's 351000-byte framebuffer =
390×450×2, RGB565). PSRAM exists so they can run.

### 8.2 SBUS is a second address for the same memory

**The same buffer reaches EPIC through two registers in different address
forms:**

| Register | How the HAL writes it | Source |
|---|---|---|
| Layer `VL_SRC`/`L0_SRC`/`MASK_SRC`/`Y_SRC`… | `HCPU_MPI_SBUS_ADDR(config->data)` | `bf0_hal_epic.c:1885,2070,3050,3357,3535,4015` |
| `AHB_MEM` (output) | raw pointer `(uint32_t)output->data + offset` | `bf0_hal_epic.c:2255,2377` |

The reason is that MPI must tell "this access came from the CPU" from "this
access came from a peripheral": flash lives in MPI's CBUS window at 0x1000_0000,
and when a peripheral reads it the HAL adds **+0x50000000**
(`HPSYS_MPI_MEM_CBUS_2_SBUS_OFFSET`) and hands over an address in the SBUS
window. `HCPU_MPI_SBUS_ADDR` adds it only for addresses inside an MPI CBUS
window and passes everything else through unchanged — PSRAM pointers get no
offset, and `AHB_MEM` never goes through the macro at all.

**The two addresses refer to the same physical memory; the CPU may use either,
peripherals use only SBUS.** The model therefore does no translation inside
devices; it maps the alias straight into the machine's address space
(`memory_region_init_alias()`):

| MPI storage | CBUS address | SBUS address |
|---|---|---|
| 52x MPI1 PSRAM (default) | 0x1000_0000 | `[0x6000_0000, 0x6100_0000)`, 16 MB, same RAM |
| 52x MPI1 NOR (`mpi1-psram=off`) | 0x1000_0000 | `[0x6000_0000, 0x6040_0000)`, 4 MB (the code partition the alias covers); PSRAM is a different block |
| 52x MPI2 NOR (n16r8) | 0x1202_0000 | `[0x6202_0000, 0x6202_0000+flash-size)`, coexists with MPI1 PSRAM |
| 56x MPI1 PSRAM | 0x1000_0000 | 0x6000_0000, 8 MB; the CBUS view covers only 4 MB of the MPI1 window |
| 56x MPI3 flash | 0x1400_0000 | `[0x6400_0000, 0x6500_0000)`, 16 MB |

In every case the machine does the same `memory_region_init_alias()`: attach one
storage to both its CBUS and SBUS addresses. `mpi1-psram` decides only whether
0x1000_0000 is RAM or ROM, not how it is attached. 52x's boot flash is
independent of MPI1: when `flash-base` is outside the MPI1 window, the machine
creates ROM there and an SBUS alias at `+0x50000000`, while MPI1 is built
according to `mpi1-psram` — that is how n16r8's MPI2 NOR and MPI1 PSRAM coexist.
Both addresses read the same bytes, so models that read guest memory (EZIP, EPIC,
LCDC, DMA) use the register address directly and do not each keep a translation
switch. `notes/qtest-sifli.sh` [7e] pins this on 52x (three configurations: PSRAM,
MPI1 NOR, MPI2 NOR) and on 56x: both addresses read the same, a write through one
is immediately visible through the other, and EZIP can decode a stream through
the SBUS address.

The 56x machine also rejects a `flash-base` that would make flash and PSRAM
overlap, open interval `(0x10000000 - flash-size, 0x10000000 + psram-size)`: the
lower bound is the image tail reaching into PSRAM's CBUS window, the upper bound
is flash's SBUS alias landing in PSRAM. The default 0x14000000 is outside it.
The check is in machine init, so the order in which `-M` properties are applied
does not matter.

**There is a third path that bypasses addresses entirely.** When a layer is
taken over by the EZIP co-engine (§6.5/§7.6), pixels come from the decoded frame
inside the EZIP device; `SRC` is only the compressed-stream address and does not
take part in sampling. That path has neither an SBUS alias nor `AHB_MEM`; the two
devices are joined by a QOM link.

### 8.3 Why the alias stops at 0x6040_0000 in NOR mode

Only NOR mode needs that limit: flash in the MPI1 window and PSRAM at
0x6000_0000 overlap in a flat address space. The verification board's
`__PSRAM_BASE` is **0x6040_0000**, and PSRAM data starts only at +4 MB, so the
alias takes the first 4 MB of the MPI1 window:
```c
#define SIFLI_SBUS_FLASH_ALIAS_SIZE 0x00400000u
```
and a higher subregion priority covers the first 4 MB of the PSRAM region;
0x6040_0000 and above read/write as usual.

PSRAM mode has no such problem: 0x1000_0000 and 0x6000_0000 are the same 16 MB
RAM, so both addresses are fully populated. 56x has none either: PSRAM is at
0x6000_0000 (CBUS view 0x1000_0000, only the first 4 MB of the MPI1 window) and
the flash alias at 0x6400_0000, disjoint. Nor does 52x's MPI2 NOR: the alias is
at 0x6202_0000 and PSRAM's SBUS view ends at `0x6000_0000 + psram-size`; the
machine checks before boot that they do not overlap, and the alias covers the
full flash-size, not limited to 4 MB.

One side effect: in NOR mode the 52x machine still creates the PSRAM region from
0x6000_0000, so it is visible in mtree on both sides; actual accesses to
`[0x6000_0000, 0x6040_0000)` go to flash through the alias. Verification firmware
keeps its PSRAM data at 0x6040_0000 and above, so it is unaffected. Flash
addresses beyond 4 MB overlap PSRAM data in SBUS space, which a flat address
space cannot express; no firmware in this tree does that. Doing it fully would
need a separate SBUS `AddressSpace` for peripherals.

---

## 9. LCDC and panels (display)

`hw/display/sifli-lcdc.c` (controller, created by the machine; 52x/57x
`0x50008000`, 56x/58x `0x40008000`, IRQ 63) + `hw/display/sifli-lcd-panel.c`
(panel, `-device`). The controller has a `variant` property: 52x/56x/58x share
one offset set, while 57x's configuration registers move later (`LCD_CONF` 0x70,
`SPI_IF_CONF` 0x8c, `DPI_CTRL` 0xc0, `TCON_IF_CONF3/4` at 0x110/0x114). 57x's
`LAYER0_CONFIG` also has different fields: `WIDTH` is 15 bits and `ACTIVE` is
bit29 (13 bits / bit28 elsewhere). All of these positions come from the variant.
The picture goes straight to QEMU's display console; `-display sdl` is the
screen.

### 9.1 Two independent paths

```
(a) command/readback path  LCD_WR + LCD_SINGLE   — the controller talks to the **panel**, not memory
(b) frame path             COMMAND.START         — the controller is an AHB bus master, fetching its own framebuffer
```

**(b) does not go through our DMA model**: LCDC fetches pixels from AHB itself
using `LAYER0_SRC` (`bf0_hal_lcdc.c:1692`), so the model reads guest memory with
`dma_memory_read()` directly. This is also why the whole frame-refresh chain
does not involve DMAC — do not go looking there when debugging.

### 9.2 The frame path

On the firmware side `LayerUpdate()` configures `LAYER0_CONFIG` (source format +
**byte** stride), `LAYER0_SRC`, `TL/BR_POS`, and then a write to `COMMAND.START`
makes the hardware deliver a whole frame before raising `IRQ.EOF`.

**`LAYER0_SRC` points at the first pixel of this block, not at the framebuffer
base.** The fetch address is

```
SRC + (y - y0) * stride + (x - x0) * bytes_per_pixel
```

`TL/BR` only decide where on screen it is drawn. This is not a guess:
`SetupLineIrq()` (`bf0_hal_lcdc.c:1150-1165`) subtracts the `data_area` corner
before computing the expected address so the bus monitor can catch this layer's
reads, and `drv_lcd` hands `LayerUpdate` the dirty rectangle's first-pixel
pointer (`drv_lcd.c:1503`, `:3290`). **Reading from the base draws a black
rectangle**, and a full-screen refresh makes both interpretations coincide, so
only partial refresh exposes it — tests verify it on purpose.

Two fields are easy to swap:

| Field | Meaning |
|---|---|
| `LAYER0_CONFIG.WIDTH` (bit13, 13 bits; 15 bits on 57x) | **byte** stride, not pixel count (`:1661`) |
| `LAYER0_SRC_ADDR_Pos` | **0** (`lcd_if.h:291`), so the register holds the raw address |

**Source format and output format are separate**: `LAYER0_CONFIG.FORMAT` is the
source (`drv_lcd` sets RGB565/RGB888 via `RTGRAPHIC_CTRL_SET_BUF_FORMAT`), while
the panel-side output is decided by `LCD_CONF`'s `SPI_LCD_FORMAT`. Hardware does
the conversion, so the model does RGB888→RGB565 itself. RGB888 in memory is
**B,G,R** (little-endian); do not read it as R first.

**Compressed layers (56x/58x)**: when bit0 of `LAYER0_DECOMP` (offset `0x034`)
is set, this layer in memory is not RGB565 but the 12-bit stream EXTDMA packed:
four pixels per row packed into 6 bytes (RGB444 per pixel, little-endian), and
`LAYER0_CONFIG.WIDTH` is still the **compressed** byte stride (390 pixels →
588 bytes). The model takes four 12-bit values per 6-byte group and expands them
back to RGB565 by bit replication. Packing and unpacking must be inverse
operations; they need not match the hardware quantiser bit for bit, because the
firmware only hands this memory to its own LCDC decompressor and never reads it
back as pixels.

**A shadow framebuffer is required, not an optimisation**: LVGL only sends dirty
rectangles, and without a shadow the screen would keep only the last small
block. Pushing the picture wraps the surface zero-copy with
`qemu_create_displaysurface_from()` (the `ramfb.c` approach) +
`dpy_gfx_update_full()`, and **needs no timer** — the UI polls `gfx_update` at
30–60 Hz on its own.

**The SBUS alias is mapped by the machine**: `LAYER0_SRC` passes through
`HCPU_MPI_SBUS_ADDR()` in the HAL (`bf0_hal_lcdc.c:1727`), so when the
framebuffer is in flash the register holds an address after `+0x50000000`. The
machine maps that alias to the same flash (§8.2), so the model fetches using the
register address and needs no inverse translation.

**A frame can also be started by `DPI_CTRL.DPI_EN`** (plain DPI panels): writing
that bit is equivalent to START, and the model takes the same `send_frame()`;
when `SETTING`'s DPIL mask is open, the write also raises IRQ bits 2/18 (DPIL
STAT/RAW), matching the HAL's synchronous wait. 56x ramless uses yet another
entry point; see §9.6.

### 9.3 The EOF interrupt is the lifeline, not optional

Once the driver has matched, `drv_lcd.assert_timeout = 1`, and
`rt_sem_take(&draw_sem, MAX_LCD_DRAW_TIME)` in `draw_core` does `RT_ASSERT(0)`
on timeout (`drv_lcd.c:1728-1736`). EOF is what releases that semaphore:

```
IRQ.EOF → HAL_LCDC_IRQHandler → LCDC_TransCpltCallback → SendLayerDataCpltCbk
        → rt_sem_release(&draw_sem)
```

So the model cannot "accept START and move on" — **it must complete the whole
frame and raise EOF during the START write**, or the firmware dies on the
assert. `IRQ` is **write-1-to-clear**, not read-to-clear: the HAL both polls it
bare (`bf0_hal_lcdc.c:2026`) and writes the read value back to clear
(`:5784`); read-to-clear would make the poll loop forever.

> 56x ramless DPI is the exception: LCDC has no EOF to wait for, and PTC1's
> interrupt releases the semaphore (§9.6). EPD is also an exception, for a
> different reason: its driver starts the next frame from the previous frame's
> EOF callback, and synchronous delivery makes the HAL re-enter while still
> holding its lock and assert; the model delivers EPD EOF on a 1 ms virtual
> timer, so `IRQ` is 0 right after the `START` write and is raised on the next
> tick. See §9.7.

The two BUSY bits the firmware waits on (`STATUS.LCD_BUSY`,
`LCD_SINGLE.LCD_BUSY`) **read 0**, so `WaitBusy()` and
`WAIT_LCDC_SINGLE_BUSY()` pass on the first test instead of running out the
timeout.

### 9.4 Why the panel is a `-device`

Different boards carry different panel models, with **different IDs and
resolutions**, and hard-coding them in the device would mean "change the
command line to change the panel" no longer works:

```bash
-device sifli-lcd-panel                                   # defaults to a128r16's CO5300
-device sifli-lcd-panel,id=0x60834200,width=480,height=272
```

**The name says "what", not "which chip".** The SDK carries more than a dozen
panel drivers (co5300 / co5300_dual / sh8601 / sh8601a / st7789h2 / st7789v /
ft2308…), but their differences on this model are only three: the ID value,
which register holds the ID, and the screen size. `ft2308`'s ID register is at
`0x0400` rather than `0x04`; the ID values differ (a128r16's CO5300 is
`0x331100`, another board's is `0x530001`); `sh8601`'s driver never reads at all
— it returns a constant because that panel has no readable ID. One device per
chip would be the same code copied a dozen times; **properties are enough**.

The name also keeps the two "panels" apart: `sifli-lcd-panel` pairs with
`sifli-lcdc` and cannot be confused with `hw/input/touch-panel.c`.

**The panel realizes after LCDC, so only the panel can register backwards.**
`-device` is processed **after** `machine_run_board_init()` (`system/vl.c:2751`
vs `:2716`), so LCDC cannot see the panel during its own realize. The panel's
realize therefore calls `sifli_lcdc_set_panel()` and passes the size in.

**Only the panel can supply the resolution**: `LCD_CONF` has format/interface
fields but no resolution, and `CANVAS_TL/BR_POS` describes the dirty refresh
rectangle, not the physical screen. Forgetting `-device` makes the model log
`LOG_GUEST_ERROR` (mentioning "pass -device sifli-lcd-panel"), and the firmware
logs `unknow lcd!`; the screen is black but nothing crashes — both are worth
keeping for diagnosis. DSI video is the exception: its panel is not on QSPI, and
the model takes the size from `DPI_IF_CONF4`'s HAW/VAH (§9.8).

The panel side **does not model the QSPI protocol, command sequences or panel
GRAM**: the long initialisation string of `LCD_WriteReg` is accepted and
discarded, and QEMU's console surface is the GRAM.

### 9.5 The readback path: the only question the panel must answer

The firmware only asks "who are you". The path shows **how the model knows which
register the firmware is reading**:

```
co5300.c:291   LCD_ReadID()  → LCD_ReadData(hlcdc, 0x04, 3)
co5300.c:415   LCD_ReadData()→ HAL_LCDC_ReadU32Reg(hlcdc, (0x03<<24)|(0x04<<8), buf, 3)
bf0_hal_lcdc.c:2793  HAL_LCDC_ReadDatas()  ── SPI branch ──
    clear SPI_IF_CONF.SPI_CS_AUTO_DIS(bit27)   ← transaction starts
    SendSingleCmd(addr, 4)                  → LCD_WR = command word
                                            → SPI_IF_CONF.WR_LEN = 3
                                            → LCD_SINGLE = WR_TRIG(bit1)
    set bit27; SPI_IF_CONF ← RD_LEN=2
    LCD_SINGLE = TYPE|RD_TRIG(bit0|bit2)    ← the panel puts 3 bytes on the bus now
    data = LCD_RD   → split into 3 bytes little-endian
```

Two key points:

1. **The command word is still in `LCD_WR` when the read happens**
   (`SendSingleCmd` writes `LCD_WR` then `LCD_SINGLE`, with nothing in between).
   The model can therefore see which register is read:
   `reg = (cmd_word >> 8) & 0xffff`. The byte count is not in the command word;
   it is in `SPI_IF_CONF.RD_LEN`.
2. **`SendSingleCmd` writes `LCD_WR` byte by byte when `bytes_gap_us > 0`**,
   leaving only the last byte. The model watches the 1→0 edge of
   `SPI_CS_AUTO_DIS` to reset the accumulator, and shifts bytes in while
   `WR_LEN == 0`. CO5300 takes the whole-word path, but other panels need not.

**Why "register → ID" covers every selectable panel**: going through the
`ReadID` of ~48 panel drivers in the SDK, the SPI/QADSPI panels selectable on
this SoC come in only two forms — return what the register read gave (CO5300,
ST7789H2), or return a constant written in the driver (GC9A01A, GC9107,
NV3041A, SH8603B, SPD2012, FT2308…). In both cases "the panel returns its own
ID" is correct. (ST7789V, which does bit operations on the read value, is not
selectable on this SoC.)

⚠️ a128r16's panel ID is **`0x331100`**, not `0x530001`: `co5300.c:45-56` picks
the ID by module, neither `AM196Q…` nor `H0198S…` is defined, so it falls into
the `#else` branch. The model cannot cut corners — the three bytes read back
must really be `0x331100`.

### 9.6 56x/58x: ramless DPI (PTC1 + EXTDMA)

56x's RGB panel (`sf32lb56-lcd_n16r12n1`'s HTM-H070A20, 1024×600) has no GRAM.
58x's RGB panel takes the same path (PTC1 `0x40020000` + EXTDMA `0x40017000`,
IRQ 68), only in a different peripheral window. LCDC scans a line buffer in
SRAM, a PTC program refills that line buffer from the PSRAM framebuffer every
frame, and EXTDMA does the data movement. So **one draw completes on a PTC1
interrupt, not LCDC's EOF**:

```
EXTDMA fills the line → PTC1.ISR.TCIF4 → HAL_LCDC_PTC_IRQHandler
                      → DPI_AUX_FSM_IRQHandler → DPI_HW_FSM_UPDATE_LAYER_DATA_DONE
                      → LCDC_TransCpltCallback → rt_sem_release(&draw_sem)
```

The model implements only the three states the HAL sees
(`hw/display/sifli-ramless.c`, `0x40020000` / IRQ 68 plus EXTDMA's
`0x40017000` / IRQ 77):

- after `EXTDMA.CCR.EN` is written `CNDTR` drops to 0, which is what gets
  `DPI_HW_FSM_START()`'s wait out of the way; `CCR.EN` is also used for
  **ordinary memcpy** (callers of `EXT_DMA_START_ASYNC`, e.g. filling the DPI
  line buffer), where `CMPRCR.CMPREN` is 0, while 58x's full-frame LVGL flush
  takes the compressed path (`CMPREN` = 1). Both completions use EXTDMA's own
  interrupt line (IRQ 77, driven by the enable bits of `ISR & CCR`), separate
  from PTC's IRQ 68;
- at every frame boundary set `PTC1.ISR`'s TCIF4 (bit3) and also set IER's
  TCIE4, so `HAL_LCDC_PTC_IRQHandler()` can release `draw_sem`;
- on screen-off `DPI_HW_FSM_STOP()` writes `0xaabb0000` to `PTC1.MEM3`, and the
  PTC stop program ORs `0xdead` into the low half;
  `WAIT_EXECUTE_CODE_DONE()` waits for `MEM3 & 0xffff`. The model does not
  execute the stop program: it supplies `0xdead` on that write itself, stops the
  frame timer and clears `EXTDMA.CCR.EN` — otherwise the screen-off path waits
  out one second and then loops in `HAL_LCDC_ASSERT()`, and the driver then
  frees the PTC table while the timer is still reading freed SRAM.

The PTC program itself is not interpreted. It is a 16-phase × 8-channel × 4-word
table in guest SRAM; `DPI_HW_FSM_START()` leaves the table address in the load
channel's **CM0AR**, not in a PTC register. The channel number is not fixed:
`DMA_SUPPORT_DYN_CHANNEL_ALLOC` lets the HAL allocate one, and the board's
`dma_config.h` also puts UART1 TX and UART2 RX on DMA1 channel 5. The model
therefore scans DMA1's eight channels for the one that is **enabled with CPAR
pointing at PTC1.TCR1** (`0x40020010`) — the destination
`DPI_HW_FSM_START()` gives the load channel (`bf0_hal_lcdc.c:4320`).
`DPI_HW_FSM_UPDATE_LAYER_DATA()` patches two words per frame — phase 7 ch3 (the
layer pointer, word offset 234, i.e. `PTC_CH_DATA_CODE_ADDR(7,3)`) and phase 8
ch7 (interrupt enable, word offset 282). The model reads those two words to know
which framebuffer to scan at the next frame boundary and whether to raise the
interrupt; after raising it the model writes the enable word back to 0 so frames
nobody waits for do not keep raising the line. 56x and 58x share this layout
(58x's DPI start uses the same patch function); 55x is different (24 words,
`3*(ch-1)+2`), and 57x goes through PTM with no such table — do not copy across.

**Under the DPI path LCDC does not tile (full-screen blit for now).** At the PTC
frame boundary `LAYER0`'s `TL/BR` have already been changed by
`DPI_HW_FSM_START()` to the SRAM line-buffer range (`SRC` is now `sram_buf0`),
no longer the firmware's dirty rectangle, so the model uses
`sifli_lcdc_render_layer()` to blit the whole screen from the layer pointer in
the PTC table. This is correct for **full-screen refresh** — the SDK's
`draw_rect_async()` in the verification examples really is
`set_window(0,0,W-1,H-1)`; **partial refresh is not done yet**: then the pointer
addresses a compact buffer holding only the dirty rectangle, and the model
spreads it over the whole screen, producing a wrong picture. Doing it right
requires saving `TL/BR` separately when `LayerUpdate` writes `SRC`, while
`DPI_HW_FSM_START()` also writes `SRC`, so the two writes must first be told
apart.

The panel resolution does not come from `-device` either — a DPI panel is wired
directly to the controller, with no QSPI panel device to ask, so the machine
tells the controller with `sifli_lcdc_set_size()` (1024×600 on 56x).

**The SBUS alias is in §8.2**: the machine maps flash's two address views to the
same memory, and LCDC reads the register address directly.

### 9.7 57x: EPD e-paper (`LCDC_INTF_EPD_8BIT`)

The verification board is `sf32lb57-dpi-hdk_n16r8_epd` with the `epd_opm060da`
panel. It does not take the QSPI RGB panel path; `LCD_CONF`'s interface field
bits 5:2 is 8. There is no QSPI panel device to attach: the panel ID is a driver
constant, and frame content and geometry come from a different register set.

- **Greyscale is in the L8 layer, not in the LUT.** The driver sends
  `FORMAT=6` (L8); one byte packs two 4-bit greys: the old pixel in the high
  half, the new pixel in the low half. The table the HAL copies to `base + 0x400`
  is EPD waveform data and reads back as values like `0xff000000`, not a
  palette. The model therefore draws **low nibble ×17** as RGB565, so the
  on-screen grey is the new pixel the panel will finally show.
- **Geometry comes from TCON, not TL/BR.** `TCON_IF_CONF3.LDL` (bit16) is in
  units of 4 pixels, width = `LDL << 2`; `TCON_IF_CONF4.FDL` (bit0) is the
  height. On 57x these two registers are at 0x110/0x114, unlike the JDI block on
  52x/56x/58x. The verification board reads 1032×758.
- **57x's layer fields are another set.** `LAYER0_CONFIG.ACTIVE` is bit29 (not
  bit28) and `WIDTH` is 15 bits. Decoded with 52x's bits, ACTIVE is always 0,
  the whole `blit` is skipped and the screen is black — this trap is shared by
  EPD and QSPI panels.
- **The mixed framebuffer is in PSRAM2.** The driver puts `mixed_framebuffer` at
  MPI2's 0x6200_0000 (CBUS 0x1200_0000); the 57x machine defaults to 4 MB.
  Unmapped, the greys the driver writes cannot be read back and the EPD is black
  too.
- **EOF must be one tick late.** The EPD driver starts the next frame directly
  from the previous frame's callback (32 waveform-refresh frames); a synchronous
  interrupt re-enters while the HAL still holds `__HAL_LCDC_LOCK`, and real
  firmware asserts at `bf0_hal_lcdc.c:3352`. The model delivers EOF on a 1 ms
  virtual timer, which is why the firmware's serial log shows `ISR: Take`
  advancing frame by frame.

Verification expects: `Found lcd epd_opm060da id:19386h`,
`LCD Info: Width=1032, Height=758, BPP=0`,
`Done. Start to flush total_frames = 32`, `draw_rect_async called`, and a
1032×758 screendump whose red region is grey level 2 (RGB `(33,32,33)`). The
command is in `USAGE.md`.

### 9.8 58x: DSI video (`LCDC_INTF_DSI_VIDEO` = 7)

The verification board is `sf32lb58-lcd_n16r32n1_dsi` with the `jd9365da` panel
(800×1280). LCDC's interface field bits 5:2 is 7, meaning DPI output goes to the
DSI host rather than a QSPI panel: **do not pass `-device sifli-lcd-panel` on
the command line**. The frame starts with `DPI_CTRL.DPI_EN` (not
`COMMAND.START`), and the model takes the same `send_frame()`, raising EOF and
DPIL together.

- **The size comes from `DPI_IF_CONF4`.** HAW is bit16, VAH bit0; the driver
  writes 800/1280 during init. There is no panel device to ask, and none should
  be asked. The RGB565 output-format warning does not apply to DSI (the source
  is RGB888 24bpp), and the model skips it.
- **The DSI host/PHY answer only the bring-up wait points.** Host
  `0x4001e000`, PHY `0x4001f000` (IRQ 83); the model does not model the D-PHY,
  packets or panel GRAM:
  - PHY `BIAS_CAL` (0x58) bit9 `DONE` is always set, which is what lets
    `HAL_DSI_Init()` proceed; other written bits are preserved.
  - Host `CMD_PKT_STAT` (0x30) always reads idle (bit0|2|7|9); `PHY_STAT` (0x6c)
    and `INT_STAT1/2` (0x74/0x78) read 0.
  These values come from the polls in `bf0_hal_dsi.c`, not from a complete
  state machine in the manual.

Verification expects: `Found lcd jd9365da id:8000h`,
`LCD Info: Width=800, Height=1280, BPP=24`, `draw_rect_async called`, and an
800×1280 screendump with the three blend samples `(0,0,132)`, `(132,0,0)`,
`(132,0,66)`. The command is in `USAGE.md`.

---

### 9.9 AES bypass used as memcpy (flush completion on 56x/57x)

In builds where no EXTDMA copy branch is available, `drv_lcd_fb.c` hands the
whole-frame continuous flush to `drv_aes_copy_async()`: the AES accelerator's
bypass mode is a 16-byte-at-a-time memcpy, completing on `AES_IRQn` (67). The
`lcd_sema` that `partial_done_cb` waits on is released by that callback chain,
so with no AES device in the machine the UI stops at the first flush (the same
symptom on 57x and 56x; it is not an LCDC EOF problem).

The model (`hw/misc/sifli-aes.c`) does bypass only: on `COMMAND.START` it copies
`DMA_DATA` (number of 16-byte blocks) from `DMA_IN` to `DMA_OUT`, sets DONE and
raises the IRQ; `IRQ` status bits are W1C, `SETTING`'s mask decides whether the
line goes out, and `STATUS.BUSY` always reads 0 (the copy completes inside the
COMMAND write). Encryption/decryption is not modelled: the firmware reached by
this tree only uses it as memcpy. 56x/58x's AES is at `0x4000d000`, 52x/57x's at
`0x5000d000`, all IRQ 67.

## 10. I2C, GPIO and touch

The CO5300 panel's touch runs on this chain: **I2C1 → FT6146 → PA31 → GPIO1 →
NVIC**. Three models make it up — `hw/i2c/sifli-i2c.c` (controller),
`hw/input/ft6146.c` (slave) and `hw/misc/sifli-gpio.c` (interrupt pin) — and
**the machine contains not a single wire**: the whole chain is assembled on the
command line:

```
-device ft6146,id=touch,bus=i2c1,irqchip=gpio1,irq-pin=31
```

Which bus, which pin, which chip are all board matters, so they are properties,
not machine constants (§10.4). Changing the touch chip is changing one
`-device`; changing the bus is changing `bus=`.

### 10.1 Controller: SR and IER share bit numbers

Four controllers I2C1–4; bases and IRQs are in `sf32lb52x_i2cs[]`
(`hw/arm/sf32lb52x-periph.c`). Each controller's bus is named by the `bus-name`
property (the machine names them `i2c1`…`i2c4`). **That naming is what makes
`-device ...,bus=` usable**: QEMU finds buses by name, and if all four were
called `i2c` only the first would be reachable, with `bus=i2c2` failing with
`Bus 'i2c2' not found`. Without `bus-name`, QEMU's own default is to number them
in creation order (`i2c-bus.0`, `i2c-bus.1`…), and those numbers do not
correspond to "the nth controller".

The HAL is an interrupt state machine: one bit in `SR` together with the same
bit in `IER` is one interrupt, so the two bit numbering schemes coincide
(`drivers/cmsis/Include/i2c.h`). `HAL_I2C_IRQHandler` reads `SR`, ANDs it with
`IER`, dispatches, and finally writes `SR` back to clear it. **`SR` is
write-1-to-clear** — "the event happened" and "should the CPU be woken" are
therefore two separate things.

A write to `TCR` **executes immediately**; no FIFO, no timing:

- `START`: `DBR` holds the address and read/write bit; start a transfer on the
  bus. If nobody acknowledges, set `BED`.
- `TB`: transfer one byte. When receiving, the result lands in `DBR` and `RF` is
  set.
- `STOP` (optionally with `NACK`): finish, set `MSD`.

`BED` must really be set. `I2C_WaitOnFlagAndDetectError` polls it and `RF`; if
nobody on the bus acknowledges and no error is reported, the firmware spins there
until timeout, and on the model that timeout never comes. `qtest-touch.py`
section [17g], run by `verify-sifli.sh` item [7], pins this.

**Do not set `TE` on NACK.** This HAL's poll first waits for `TE` and only enters
the loop body to check `BED`/`EBB` while `TE` is still 0. Setting `TE` on a failed
`START` makes the poll exit under the illusion that the address went out, clear
`BED` along the way, and then send data bytes onto a bus that was never
established. `TB` does nothing while `active` is false, and the data-phase poll
can only reach its timeout: **one failed transfer (one HAL call) is one
5000-tick timeout**, not one per byte. The lchspi-ulp board's AW32001 charger is
on i2c2 and is not modelled; one charger init at boot (several calls, all
failing) used to cost about 27 seconds (measured 31.5 s → 4.5 s after the fix).
The interrupt path relies on the same "NACK reports only BED": `I2C_FLAG_AF` in
the ISR is `BED`. `qtest-touch.py` [17g] pins both ends: an ACKed `START` sets
`TE` and not `BED`; a NACKed `START` sets `BED` and clears a `TE` left over from
the previous transfer.

`CR.RSTREQ` is self-clearing: the HAL writes it, then polls until it reads 0.

### 10.2 FT6146: the register pointer must survive STOP

The slave is at 7-bit address `0x38`. The driver really reads only
`TD_STATUS(0x02)` and P1's four coordinate bytes, 14 bytes at a time
(`read_regs(0x01, 2 + 6 * MAX_POINT_NUM)`, so index 1 is `TD_STATUS`).

**The most important point is that the pointer survives across transfers.** The
driver reads in two transfers: write the pointer, STOP, then START again to
read. The pointer is therefore reset only at the start of a **new write
transfer**; a read transfer and a repeated start must not touch it
(`addr_phase` is cleared only on `I2C_START_SEND`/`I2C_FINISH`). Reset it "on
every transfer" and the read always returns the same byte, with the only symptom
being "the coordinates are wrong".

The interrupt line is **active low, and stays low until the host reads the
status**. Reporting again before the host has read does not create a new falling
edge — the real-board symptom that corresponds to this is duplicate touch
events. The line is driven to the idle high level in the **reset-exit** phase,
not reset-hold: the GPIO bank clears its input level in its own hold phase, the
hold order of the two devices is undefined, and driving it in hold would be
overwritten; and if the line were already low, the first touch would be a 0→0
with no edge to latch.

The ID bytes (`0xA3`/`0x9F`) are QOM properties for easy part substitution. On
a128r16 the driver prints the warning `ft6146 id_H=0` and continues — it does
not fail on it.

Coordinates are **passed through unchanged**: `ft6146_correct_pos()` (which
would turn x into `390 - x`) is defined but **never called**, so whatever is
injected is read back, not its mirror image.

### 10.3 GPIO: write one register to set, another to clear, read a third

One bank is `0x80` bytes with 32 pins. GPIO1's two banks sit at `0x500a0000` and
`0x500a0080`.

The HAL almost never writes `DIR`/`DOR` directly. It writes **aliases**:
`DOESR`/`DOECR` for output enable, `IESR`/`IECR` for interrupt enable,
`ITSR`/`ITCR` for trigger type, `IPHSR`/`IPHCR` and `IPLSR`/`IPLCR` for polarity
— then reads the "real" register next to them. These four pairs are another use
of regbank's "write A clears B" (§2.5): two write hooks (W1S/W1C) feeding one
readback register.

`ISR` is **write-1-to-clear**. The whole block shares one NVIC line (GPIO1 = IRQ
84): any bank with a latched-and-enabled bit raises the line, and only clearing
all of them drops it.

A pin's readback level is `(dor & doer) | (in & ~doer)` — a pin configured as
output reads back the level it drives, not the external one.

Only GPIO1 is implemented, and only its two banks: GPIO2's interrupt goes
through the `_EXT` register set on HCPU (the other core uses it to interrupt this
one) and is not needed yet.

### 10.4 Board wiring and verification

**I2C1 and PA31 are board matters, not SoC matters**: a128r16 has no pinmux of
its own; its `SConscript`/`Kconfig.board` pulls in `sf32lb52-lcd_base`, where
`bsp_pinmux.c:213-216` writes `PAD_PA09 → GPIO_A9` (CTP_RESET),
`PAD_PA31 → GPIO_A31` (CTP_INT), `PAD_PA30 → I2C1_SCL`, `PAD_PA33 → I2C1_SDA`;
the touch driver's `TOUCH_IRQ_PIN` also defaults to 31.

On another board these pins change: lchspi-ulp's `sf32lb52-lchspi-ulp_base` puts
I2C1 on `PAD_PA33` (SDA) and `PAD_PA37` (SCL), the touch interrupt is PA41
(`TOUCH_IRQ_PIN=41`), and `PA30` is sensor power. **Pinmux itself is not
modelled**: the machine creates no memory region for PINMUX, writes are
discarded and reads return 0 (the read-modify-write in `HAL_PIN_Select()` sees 0
too). The I2C controller and GPIO models do not go through pads, so the only two
things that really have to follow the board in QEMU are the controller (both
boards use `i2c1`) and `irq-pin` (31 or 41).

**None of this is in the machine.** Which bus the chip sits on is `bus=`; the
interrupt line is two properties, because **the command line cannot connect two
devices' GPIO lines** — `qdev_connect_gpio_out()` is a C interface with no
`-device` equivalent. So the chip connects itself in realize (following
`hw/riscv/riscv-iommu-sys.c`'s `irqchip` + `base-irq`):

| Property | Effect |
| --- | --- |
| `bus` | which controller it hangs on, `i2c1`…`i2c4` |
| `address` | 7-bit slave address, default `0x38` |
| `irqchip` | where the interrupt line lands, a link to the GPIO controller (`gpio1`, or the full path `/machine/gpio1`) |
| `irq-pin` | which pin inside that target |
| `max-x` / `max-y` | panel coordinate range, default `390`/`450` (the driver's `FT_MAX_WIDTH`/`FT_MAX_HEIGHT`) |

Omitting `irqchip` leaves the line unconnected — a board without an interrupt
wire can pass nothing. A wrong name is a normal error
(`Device 'nosuchchip' not found`), not an assert.

`max-x`/`max-y` are also board matters rather than part-number matters: the SDK's
FT6146 driver says 390×450 and its FT6336 driver says 240×240; one chip with
different panel sizes is normal. They double as a switch; see §10.5.

Verification runs `example/rt_driver` on `sf32lb52-lcd_a128r16_hcpu`, built by
the SDK unmodified, with the finger injected through QMP `qom-set` (the chip is
given `id=touch`, so the path is `/machine/peripheral/touch`):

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

Three injection steps (press → move elsewhere → release) produce five reports,
and two of them have reasons: `[300,200]` exists because x and y are two
separate QOM properties and only one can be written at a time, and **while the
finger is down every write re-reports the current point** (`touch-x`/`touch-y`
report while `touch_down` is true, and `touch-down` itself reports every time),
so the instant x is written first it reports the new x with the old y. The second
`Touch up [120,200]` line is synthesised by the watchdog described below. A real
finger sweeping across the panel also emits a string of points and the driver
only keeps the latest — do not expect "one line per injection".

> **Do not pause too long between injections.** The driver has a 200 ms stuck
> watchdog (`ft6146_check_timer_handler`, 100 ms period, calls
> `abnormal_recovery` after two periods without a new point), which synthesises
> an **UP** at the last coordinate. A dwell over 200 ms adds a `Touch up` line —
> the second one above comes from exactly that (the injection script paused 2 s
> between steps); the driver did it, not the model. Keep the dwell under 200 ms
> and it disappears.

`qtest-sifli.sh` section [17] (`qtest-touch.py`) pins the first half: PA31 idle
high, falling edge latched, W1C clear, no new edge before the host reads, the
pointer-write transfer's STOP does not release the line, release after the read,
TD_STATUS back to zero on release, and "the GPIO interrupt line reaches the
NVIC". That item needs qtest and QMP interleaved, which cannot be written in
bash, so it lives in `notes/qtest-touch.py`.

**But it cannot pin the last hop; do not expect it to.** That test runs qtest's
fake vCPU (`accel/dummy-cpus.c`), executes not a single guest instruction, and
structurally cannot see "does the CPU take the exception". Asking "which line"
is blocked by TrustZone — this Cortex-M33 has the security extension,
interrupts target Secure by default, and qtest accesses are non-secure, so every
NVIC read/write carrying a vector number (reading ISPR, writing ISER and ITNS)
is filtered to 0 by `attrs.secure || itns[vec]`. It can only fall back to
`ICSR.ISRPENDING` (`nvic_isrpending()` ignores itns), which does not say
**which** line.

So whether IRQ 84 is right can only be verified with real firmware:
`verify-sifli.sh` item [14] runs `example/rt_driver` (whose touch thread really
waits on the interrupt via `rt_device_set_rx_indicate` + `rt_sem_take`), injects
one press from the monitor, and asserts that the serial log shows
`Touch down [120,200]`. A wrong IRQ number, a broken `sysbus_connect_irq`, or a
GPIO `qemu_set_irq` that does not drive would all make that line disappear.

### 10.5 The shared half, and the half that makes the mouse click

**The shared half is `hw/input/touch-panel.{c,h}`.** The motivation: the SDK
carries twenty touch drivers (`customer/peripherals/touch_panel/`: cst816,
gt911, ft5446u, it7257, tma525b, ztw622…), **no two share a register map**, but
they all do the same three things: take an injected touch from outside, write it
into their own registers, and hold an active-low interrupt line down until the
host reads the data. All three used to live in `ft6146.c`, so a second chip
would have meant copying them.

What was extracted is **a struct, not a QOM base class**, the same shape and for
the same reason as `hw/input/hid.c`: these chips are not on the same bus. The
SDK's ADS7846 is an SPI part, and a base class under `TYPE_I2C_SLAVE` would tell
it nothing. So the chip's `struct` embeds a `TouchPanelState` (`s->tp`), and the
shared layer does not care who you are, only about those three things.

**The boundary is drawn between "the level" and "when to pull low"**, and that
line was forced by evidence, not taste:

- The shared layer owns **the level**: active low, driven to idle high on reset
  exit, and repeated drives of the same state do not produce a new edge (the
  early return in `touch_panel_set_int()`, so one touch on the board side latches
  exactly one edge).
- The chip owns **when to pull low**: FT6146 pulls low when "a read scanned
  past TD_STATUS", while GT911 pulls low when "the host writes 0 to `0x814e`"
  (`gt911.c:146`'s `write_reg(0x814e, 0); //clear tp interrupt`) — a write
  clears it, not a read. If the shared layer hard-coded "reading the status
  register releases the line", GT911 would have to work around it. So the
  release stays in `ft6146_event()`.

By the same token **register maps are always local**: FT5446U's P1 bytes have X
and Y in swapped positions (`P1_XH=0x05/P1_XL=0x06/P1_YH=0x03/P1_YL=0x04`); GT911
uses 16-bit registers `0x814e/0x8150` and clears the interrupt by writing 0 to
`0x814e`; CST816 uses 8-bit registers (its 16-bit `FTS_REG_GET_POSI 0xD000` is
defined once and used nowhere); TMA525B uses PIP frames; ADS7846 is SPI. These
are not "different for now", they cannot be abstracted.

**The other half makes the SDL window clickable, and lives in the same file.**
Previously only QMP `qom-set` could inject a touch; clicking in the window did
nothing, because QEMU delivers pointer events only to devices that registered a
`QemuInputHandler` (`ui/input.c:306`), and a model that registered none was not
on that list. Now `touch_panel_realize()` registers one, shaped as follows:

- **Absolute coordinates (`INPUT_EVENT_MASK_ABS`), not relative deltas.** A panel
  is absolute by nature — the finger is somewhere, not moved by some number of
  pixels. A side benefit is that SDL switches to absolute mouse mode based on it
  (`ui/sdl2.c:217-219`'s `if (!qemu_input_is_absolute(...))`), so the window does
  not grab the mouse.
- **`max-x`/`max-y` are the switch.** Registration happens only when a size is
  reported: the UI layer supplies `0..0x7FFF`, and without a size there is
  nothing to scale from; a model without a panel also has no business claiming
  the window's mouse. With `max-x=0`, `query-mice` is an empty array (pinned by
  [13j]), and pointer events naturally find no one.
- **Registration is in realize, not `touch_panel_init()`.** `qmp_device_list_properties`
  calls `object_new()` and then drops it; registering in instance_init would
  leave a list entry pointing at freed memory.
- **The button and the coordinates arrive separately, button first.** SDL sends
  `BTN_LEFT` before coordinates, so the press records `ui_pressed` without
  reporting — reporting immediately would send the coordinates left over from
  the previous click. The release sets `down=false` and reports.
- **The sync callback reports a press that carried only a button and no
  coordinate.** Not every frontend follows the button with a position: SDL does
  (`ui/sdl2.c:340`'s sync comes after the two ABS events, so `down` is already
  true and nothing needs reporting), **GTK does not** — `gd_button_event()`
  (`ui/gtk.c:1109-1111`) only queues the button and syncs, and position comes
  entirely from pointer motion. Without this, a press-and-hold in GTK is never
  reported and the window looks broken. The report uses the pointer's last
  position, i.e. where the click happened; if there has never been a position it
  reports nothing (`ui_have_pos`), otherwise it would invent `[0,0]`.
- **Unregistration is in `unrealize`.** The UI layer's handler list is global
  and outlives the bus, and a device that is gone can no longer be called.
  Today an I2C slave cannot be removed at all (`device_del` fails with
  `Bus 'i2c1' does not support hotplugging`; no i2c bus in the tree registers a
  hotplug handler), so this follows convention rather than fixing a reproducible
  dangling pointer.

Real-firmware verification drives the same chain a different way: instead of
`qom-set` it sends the QMP `input-send-event` that a window click would send
(button down → two ABS → button up), which goes through
`touch_panel_ui_event()`:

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

x and y appear on separate lines for the same reason as `qom-set` above (each
event carries one axis). The numbers add up: the panel is 390×450, the UI
layer's full scale `0x7FFF` maps to `0..389`, so
`16384*389/32767 = 194` and `32767 → 449` (`max_y - 1`); with
`-device ft6146,...,max-x=240,max-y=240` the values are `119` and `239`.

The block above needs real firmware, but **the same path runs without firmware in
`qtest-sifli.sh` section [13i]**: that section injects this `input-send-event`
sequence into QMP directly and reads FT6146's registers from the qtest side,
pinning scaling (`0x4000 → 194`, full scale `→ 449`), release to zero, and
"report a button that arrives alone". Section [13j] starts another session to pin
the opt-in half: with `max-x=0` the list is empty, with `max-x=240` it has one.

> **What cannot be pinned is SDL's own step** (whether
> `SDL_SetRelativeMouseMode` is really called and how window coordinates become
> `0..0x7FFF`); that needs a real window. `query-mice` reporting
> `absolute: true` is the evidence that "SDL does not grab the mouse"
> (`qemu_input_is_absolute()` uses the same mask, `ui/input.c:461-468`); [13h]
> pins that.

> **On this machine it is the only pointer device.** Handler registration does
> not bind a console, and `qemu_input_find_handler()` returns only the first mask
> match (`ui/input.c:100-123`), so it consumes ABS and BTN for every console.
> That is fine today — the `sf32lb52x` machine has no PS/2 and no USB, and the
> `-display` frontends register no pointer device. If `usb-tablet` is ever
> added, FT6146 realizes during machine init and will always be first in order,
> silently disabling the other mouse; at that point it must be confined to
> LCDC's console with `qemu_input_handler_bind()`.

---

## 11. Adding a peripheral

**Pure configuration (GPIO config, PINMUX, LPSYS_CFG…)**:
1. add a `SifliRegDef[]` table in `sf32lb52x-periph.c`
2. add a `.name` / `.size` / `.regs` entry in `sf32lb52x_banks[]`
3. add `.bank` and `.base` in `sf32lb52x_reg_banks[]`
4. add the base-address macro in `include/hw/arm/sf32lb52x.h`

**Do not write it all up front**: list only the registers that are read, and let
`-d guest_errors` report the rest.

**Behavioural**: write a sysbus device modelled on `hw/char/sifli-usart.c`, and
in the machine do `sysbus_mmio_map` + `sysbus_connect_irq`. Register headers
shared across series (`drivers/cmsis/Include/`) go in `hw/char` or `hw/misc`;
per-series ones (`drivers/cmsis/sf32lb52x/`) take the base address as a device
property passed in by the machine — **never hard-code it in the device**, because
the HPSYS/LPSYS windows are swapped between 52x/57x and 56x/58x.

---

## 12. Real-firmware bring-up record

These were found one by one with `sf32lb52-lcd_a128r16`'s `hello_world` (built
unmodified by the SDK, not one line changed). **None of them could ever be found
with a semihosting stub such as `hello_qemu`** — it does not touch a single HAL
register.

Method: once the firmware is running, sample `info registers` from the monitor
to see the PC; two identical samples mean an infinite loop, and
`arm-none-eabi-addr2line` maps the address back to a source line.

### 12.1 The DWT cycle counter (a QEMU gap)

The PC sits in `HAL_Delay_us_` (`bf0_hal.c:407`):

```asm
ldr r1, [r2, #4]      @ start = DWT_CYCCNT
ldr r3, [r2, #4]      @ ← stuck here
cmp r3, r4
bcc.n ...
```

**QEMU's M-profile CPU does not implement DWT at all**; the `0xE0001000` page is
swallowed by armv7m's `nvic-default` region and always reads 0. And
`HAL_PreInit` calls `HAL_RCC_HCPU_ConfigHCLK(240)` → `EnableDLL1` →
`HAL_Delay_us(10)` before it can print anything.

The fix is `hw/misc/armv7m_dwt.c` (alongside `armv7m_ras.c`, under the same
`CONFIG_ARM_V7M`). §12.2 explains why it must attach to armv7m's container. The
guard is `notes/qtest-sifli.sh` [16]: `DWT_CTRL` is readable and writable
(proving the page really belongs to us rather than `nvic-default`), and after
clearing `DWT_CYCCNT` and advancing the clock once, the counter must move — if
it is frozen that item fails.

### 12.2 The armv7m container priority trap

Mapping DWT into the board's system memory **does not take effect**, even though
`info mtree -f` shows it:

```
e0000000-e000dfff (prio -1): nvic-default
e0001000-e0001fff (prio 0):  armv7m-dwt      ← shown, but accesses never arrive
```

The reason is `system/memory.c:2665`:

```c
if (subregion->priority >= other->priority) {   /* >= not > */
    QTAILQ_INSERT_BEFORE(other, subregion, subregions_link);
```

**Equal priorities mean the later insertion goes in front.** In `armv7m.c`,
`board_memory` is added first with -1 and `nvic-default` afterwards with -1, so
`nvic-default` renders first and takes the whole PPB; whatever is in
`board_memory` only gets the gaps.

The correct fix: attach to `armv7m.container` (public in
`include/hw/arm/armv7m.h`) with priority 0 — above `nvic-default`'s -1.

**Lesson**: `info mtree` lists both overlapping ranges; looking at it alone is
misleading. To confirm a region really takes effect, read and write it.

### 12.3 RTC's LXT enable bit (the wrong branch)

Past DWT, the firmware stuck at `bf0_hal_lrc_cal.c:894`, polling BT MAC's
`RCCAL_RESULT`.

The root cause was not BT MAC but **a branch test**. `bf0_hal_rtc.h` resolves for
52x as:

```c
#define HAL_RTC_ENABLE_LXT()    hwp_rtc->CR |= RTC_CR_LPCKSEL   /* RTC_CR bit0 */
#define HAL_LXT_DISABLED()      (!(hwp_rtc->CR & RTC_CR_LPCKSEL))
```

`bsp_init.c` first calls `HAL_RTC_ENABLE_LXT()` to set the bit, and a few lines
later `HAL_LXT_DISABLED()` reads the same bit to decide whether the crystal is
present. The RTC block was not modelled → reads 0 → "no LXT" → takes
`LRC_init()` → stuck at BT MAC.

Building the RTC block so the bit stores is **far cheaper than modelling BT MAC
for this one bit**, and closer to the real board (which has an LXT crystal).

### 12.4 MPI's CALCR.DONE

`HAL_MPI_OPSRAM_CAL_DELAY` (`bf0_hal_mpi_psram.c:1386`): writes `CALCR.EN`(bit31)
to start calibration, then polls `CALCR.DONE`(bit8). Same shape as RCC's
`HRCCAL1.CAL_DONE` — just `force1 = BIT(8)`.

MPI as a whole is a behavioural device (it speaks a serial protocol), but during
**boot only the handshake bits matter**:

| Bit | Meaning | Who waits |
|---|---|---|
| `SR.TCF` bit0 | command complete | `HAL_FLASH_IS_CMD_DONE()` |
| `SR.SMF` bit3 | status match | `HAL_FLASH_STATUS_MATCH()` |
| `SR.BUSY` bit31 | busy | `HAL_FLASH_IS_BUSY()` |
| `CALCR.DONE` bit8 | calibration complete | `bf0_hal_mpi_psram.c:1386` |

### 12.5 RTC_ISR's six ready flags

`RTC_EnterInitMode` (`bf0_hal_rtc.c:1009`) sets `ISR.INIT`(bit10) and waits for
`ISR.INITF`(bit9). Grepping every `while` in `bf0_hal_rtc.c` turns up six flags,
each with its own wait:

| Bit | Meaning | Line |
|---|---|---|
| `ALRMWF` 0 | alarm registers writable | 588, 635 |
| `ALRMF` 1 | alarm match | 750 |
| `WUTWF` 2 | wakeup timer writable | 164, 1093 |
| `RSF` 7 | shadow registers synchronised | 810 |
| `INITS` 8 | shadow registers loaded | — |
| `INITF` 9 | init mode entered | 1009 |

In addition `SHPF`(6) is inverted — "a shift is still pending"; the wait is for it
to **clear**.

**Lesson: `WUTWF` also has a "wait for it to clear" wait (line 1074), the
opposite direction.** Only the code shows that branch is guarded by
`if (hrtc->Instance->CR & RTC_CR_WUTE)`, and we never set WUTE, so forcing it to
1 is safe. **Conflicts like this must be read from the code; they cannot be
guessed.**

### 12.6 AUDPRC and AUDCODEC (only the registers that are waited on)

For audio, **deliberately only a handful of registers were built**, leaving the
rest blank:

```
AUDPRC    DAC_PATH_CFG1 (0x54)   SRC_CH_CLR_DONE [29:28]   bf0_hal_audprc.c:563
AUDCODEC  PLL_CAL_CFG   (0xa4)   DONE (bit1)               drv_audcodec_m.c:457
```

Reason: AUDPRC alone has dozens of EQ coefficient registers and AUDCODEC is
larger, but at boot the firmware only **waits** on two bits. Copying them all
into the table would be verbose with no benefit; left blank, anything else the
firmware needs shows up through `-d guest_errors` instead of being hidden by an
invented value.

AUDCODEC's PLL calibration makes one more point: **not every loop needs a faked
final state**. It is a search:

```c
PLL_CAL_CFG |= EN;
while (!(PLL_CAL_CFG & DONE));
pll_cnt = PLL_CAL_RESULT >> PLL_CNT_Pos;
... adjust FC_VCO and retry ...
```

The step halves each round (8→4→2→1→0), so **it always exits after four
rounds**, no matter how wild the read-back count is. So it is enough to raise
DONE and let it "fail to converge" — the boot log line `fc 31, xtal 0, pll 0` is
exactly that result: clamped at the boundary and exiting, not stuck.

**Decide whether a loop is inherently bounded before faking its final state.**

### 12.7 Result

`sf32lb52-lcd_a128r16`'s `hello_world`, built unmodified by the SDK:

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

It reaches `main()` and stops at RT-Thread's msh prompt. Item 9 of
`notes/verify-sifli.sh` runs exactly this.

### 12.8 57x/58x: the extra pieces on the boot path

57x's real firmware touches three peripherals before console init that 52x/56x
never touch; missing any one of them prevents boot:

- **BT_MAC RC calibration** (`0x40090000`).
  `HAL_RC_CAL_update_reference_cycle_on_48M_ex()` writes `RCCAL_CTRL` and then
  waits forever for `RCCAL_RESULT.RCCAL_DONE`. The model reads `RCCAL_RESULT` as
  `DONE | 10000` (LP cycles per 48M counts at about 10 kHz RC).
- **EFUSEC** (`0x5000c000`). `bsp_psram_init_info()` reads PKGID (bit 228 of bank
  0) to select the PSRAM package; a read timeout makes `bsp_psramc_init()`
  assert. The model provides `CR/TCR/SR` and the data registers, with `SR.DONE`
  always set and all data 0 (package type 0, the board's 8-bit PSRAM).
- **MPI OPSRAM delay calibration**. `HAL_MPI_OPSRAM_CAL_DELAY()` scans
  `MISCR.SCKDLY` from 0, waiting for `CALRR.CSMP` to go 0→1; failing to find it
  asserts. The read hook returns CSMP=1 at `SCKDLY >= 64`, so the scan is
  bounded.
- **The PSRAM2 window** (EPD board). `epd_opm060da`'s `mixed_framebuffer` lands
  at MPI2's 0x6200_0000 (CBUS 0x1200_0000); the machine defaults to 4 MB.
  Unmapped, greys are written and lost, and the EPD is black.

58x's problems are memory windows and peripherals:

- **ITCM/RETM must be RAM** (0x00010000/0x00020000, 64K each). The linker puts
  RAM-resident veneers in RETM and startup copies them from flash; unmapped, the
  copy is discarded, calling a veneer executes zero bytes, and the CPU stops
  around 0x30000.
- **SRAM must be 2 MB**. The SDK link script requires `__RAM_SIZE=0x001FAC00`;
  with a 1.5 MB window the heap top falls outside the mapping, `rt_malloc`'s
  block header reads 0, and `rt_serial_open()` trips a `HEAP_MAGIC` assert.
- **The image executes from PSRAM1**. The ELF links at CBUS 0x1000_0000; the
  machine maps the same PSRAM at SBUS 0x6000_0000, and `init-svtor` points at
  the latter.
- **DSI PHY's BIAS_CAL.DONE**. DSI-panel firmware waits forever on bit 9 of PHY
  0x58 in `HAL_DSI_Init()`; the model always sets it (§9.8).

### 12.9 The pattern

So far **every trap has had the same shape**: an unmodelled register reads 0, the
firmware makes a decision real hardware would never make, and it enters an
infinite loop or a wrong branch. The point of a thin model was never "store the
written value" but **give the firmware the final state its decision needs**.

### 12.10 Secondary cores: ACPU and LCPU

The family has up to three Cortex-M33 cores: HCPU (the boot core the machine
models as its main CPU), ACPU (application core) and LCPU (low-power core).
The model currently implements HCPU and the 58x ACPU. The 57x ACPU and every
LCPU exist in silicon but are not modelled.

| Series | ACPU | LCPU |
|---|---|---|
| 52x | no ACPU IRQ or HCPU↔ACPU mailbox in `register.h` | defined (mailbox, RAM) |
| 56x | no ACPU IRQ or HCPU↔ACPU mailbox in `register.h` | defined |
| 57x | IRQ 80; HCPU2ACPU/ACPU2HCPU mailbox | defined; LCPU→HCPU IRQ 58 |
| 58x | IRQ 78; modelled | defined; ACPU↔LCPU IRQ 40 |

`rcc.h` also defines `RSTR2.ACPU` bit31 on 52x/56x/57x, but a reset bit alone
is not an ACPU: the HCPU-side IRQ and mailbox entries are what the firmware
uses, and only 57x/58x have them.

**Why the 58x ACPU is modelled.** The 58x board default sets
`CONFIG_DRV_EPIC_NEW_API_DUAL_CORE_HCPU=y`: the EPIC render list is handed by
HCPU to ACPU over IPC, and HCPU only waits for the acknowledgement. With only
HCPU, `acpu_run_task()` asserted on timeout at `acpu_ctrl.c:143` and the watch
stopped at `Trans-anim setup done`. The model makes the ACPU really start,
receive the IPC task, execute the EPIC render list and acknowledge. Single-core
(`CONFIG_DRV_EPIC_NEW_API_SINGLE_CORE=y`) is a debugging tool, not an
acceptance configuration.

The firmware path is `drv_epic_rl_mng.c:468` → `acpu_run_task()` →
`ipc_queue_write()` → mailbox `ITR` → mailbox interrupt on the ACPU side →
ACPU executes the render list. The HCPU-side entry `acpu_init()`
(`INIT_PRE_APP_EXPORT`) creates the IPC queue, then calls `acpu_power_on()`:

```c
HAL_RCC_ResetACPU();          /* RSTR2.ACPU = 1  */
HAL_RCC_EnableModule(RCC_MOD_ACPU);
HAL_RCC_ReleaseACPU();        /* 58x takes no argument: only clears RSTR2.ACPU */
```

`acpu_run_task()` writes the queue and waits on `rt_sem_take(sem, 1000)`; the
acknowledgement is read from the ACPU→HCPU queue by `queue_rx_ind()`
(`p_msg->is_rsp`), which releases the same semaphore. The ACPU must therefore
really run and reply; the machine cannot fake the acknowledgement.

The 58x addresses and interrupts:

| Item | Value | Source |
|---|---|---|
| ACPU code/vector table | `0x20200000` (HPSYS_RAM6_BASE) | `mem_map.h:374` |
| ACPU RAM | RAM6–RAM9, 512 KB, `0x20200000`–`0x20280000` | `mem_map.h` |
| HPSYS RAM (HCPU) | `0x20000000`, 2 MB (RAM0–RAM5) already modelled | machine |
| ACPU firmware flash location | `0x18F60000` (board ImgBurnList), copied by the bootloader to RAM6 | `ImgBurnList.ini` |
| `acpu.bin` header | raw vector table: SP=`0x20209448`, Reset=`0x20207179` | `xxd acpu.bin` |
| ELF entry | `0x2020de1f` (`entry`), `Reset_Handler=0x20207178` | `acpu.elf` |
| HCPU↔ACPU queues | `0x2007F800` / `0x2007FA00`, 512 B each | `mem_map.h:81-87` |
| mailbox | MAILBOX1 `0x40002000`, channels C3=H2A, C4=A2H | `register.h:723-733` |
| ACPU2HCPU_IRQn | 78 (HCPU side) | `register.h:118` |
| HCPU2ACPU_IRQn | 78 (ACPU side) | `register.h:119` |
| EPIC_IRQn | 62 (the ACPU side uses the same one to wait for render-list completion) | `drv_epic_rl_ll.c:89,484` |
| `__NVIC_PRIO_BITS` | 3 | `register.h:285` |

ACPU's RT-Thread tick uses SysTick: `BSP_PM_FREQ_SCALING` is off, so it takes
`HAL_SYSTICK_Config(HAL_RCC_GetHCLKFreq()/RT_TICK_PER_SECOND)` +
`SYSTICK_CLKSOURCE_HCLK` (processor clock), and the second M33's `cpuclk`
connects to the same `sysclk`; `refclk` is connected as on HCPU and left to the
firmware.

**D1: run a real second core.** Add a second `TYPE_ARMV7M` container:
`num-irq`, `num-prio-bits=3`, `cpu-type=cortex-m33`,
`init-svtor=init-nsvtor=0x20200000`, `start-powered-off=on` (it stays halted
after reset until RSTR2 releases it), `cpuclk=sysclk`. The two containers'
NVIC/PPB are independent, and peripheral MMIO and RAM share one address space.
No "fake ACPU" or semihosting stub is added.

`memory` cannot point at sysmem directly: a MemoryRegion can belong to only one
container, and a second ARMv7M taking it over trips the `subregion->container`
assert. ACPU uses `memory_region_init_alias()` on sysmem instead. Each core also
needs its own DWT, or the HAL's delay loops do not turn. The machine sets
`default_cpus` and `max_cpus` both to 2: TCG allocates the per-CPU context table
from `smp.max_cpus`, and changing only `max_cpus` makes the second core assert
when starting its thread; `min_cpus` is also 2, so `-smp 1` fails outright
instead of reaching the assert.

**D2: load the ACPU image.** The machine adds RAM6–RAM9 (512 KB, `0x20200000`).
The acceptance command uses
`-device loader,file=<build>/acpu/output/acpu.bin,addr=0x20200000` to place the
image in RAM6, equivalent to the real bootloader copying it from flash
`0x18F60000`. This is a known deviation from the real boot path, the same kind
of simplification as 52x using `-device loader` for flash2 images; the
bootloader is not modelled.

**D3: reset hold/release.** The second core stays halted after creation until
HPSYS_RCC's `RSTR2.ACPU` (bit31) is cleared. The mechanism is regbank's generic
write notification: the machine registers
`sifli_regbank_set_write_notify()` on the HPSYS_RCC bank; `HAL_RCC_ResetACPU()`
setting the bit keeps it halted, and `HAL_RCC_ReleaseACPU()` clearing it calls
`cpu_reset()` and releases the core to fetch vectors from `0x20200000`;
`sf32lb58x-periph.c`'s register tables need no change. Both edges reset; reset
and halted-state changes are posted to the ACPU's own thread with
`async_run_on_cpu()` — under MTTCG HCPU's thread writes this MMIO, and directly
changing the other core's state is not thread-safe. A register write is used
rather than a `-global` switch because the firmware decides when to power on.
ACPU also calls `armv7m_load_kernel(..., NULL, ...)` once: that registers the
M-profile CPU's system reset handler, and with no kernel it registers only that.

**D4: mailbox.** Add `sifli-mailbox` (MAILBOX1 layout: 4 channels ×
{IER,ITR,ICR,ISR,MISR,EXR}, stride 0x18, `register.h:723-733`). Semantics:

- an `ITR` write sets the corresponding channel's ISR (sender side);
- `ICR` write 1 clears ISR;
- `MISR = ISR & IER`; ISR itself is hardware-maintained;
- channel directions are fixed: C3 is only triggered by HCPU and received by
  ACPU, C4 the other way, so sharing one register file does not confuse the two
  ISRs.

Two independent IRQ outputs:

- `hcpu_irq` = C4's `ISR & IER` → HCPU NVIC 78 (`A2H_MAILBOX`);
- `acpu_irq` = C3's `ISR & IER` → ACPU NVIC 78 (`H2A_MAILBOX`).

MAILBOX2 (`0x50002000`, LCPU) is out of scope; only MAILBOX1 is mapped, and the
LCPU-related channels (C1/C2) store registers without producing behaviour, as
the comment states.

**D5: interrupt fan-out.** ACPU's render-list wait is woken by `EPIC_IRQn`, so
the same EPIC device's IRQ must reach both HCPU's and ACPU's NVIC. This tree's
QEMU has no `qemu_irq_split()`, so EPIC gains a second `qemu_irq` output, which
the machine connects to the ACPU's IRQ 62. The LCD panel frame-completion path
stays on HCPU and is unchanged.

The same fan-out is added to EZIP: a render list with a co-engine layer returns
from EPIC's completion callback when `coeng_state` is non-zero, and the finish
and `epic_sema` release are done by EZIP's completion interrupt
(`EPIC_EzipCpltCallback`, `bf0_hal_epic.c:6138`). EZIP had only one output to
HCPU, so dual-core runs stopped in `wait_hw_done()`; the second output now goes
to ACPU's IRQ 89.

**D6: other peripherals.** The ACPU image's rtconfig also has a UART4 console,
LPTIM2 hwtimer, DMA, GPIO, SPI flash and AES. They share the same models with
HCPU: unimplemented peripherals read 0 through the machine's
`ignore_memory_transaction_failures`; if ACPU waits forever on some ready bit,
add the minimum behaviour for that symptom first rather than modelling every
peripheral up front. UART4 is shared by both cores, so serial logs interleave;
the acceptance script does not depend on ACPU's log text.

**Acceptance.** Build the board default configuration with `proj.conf`
unchanged:

```bash
cd ~/code/sifli-sdk && source ./export.sh
cd example/multimedia/lvgl/watch/project
scons --board=sf32lb58-lcd_n16r32n1_qspi_hcpu -j8
```

Run, with the ACPU image from the same build:

```bash
B=~/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb58-lcd_n16r32n1_qspi_hcpu
E=<path-to-ezip-tool>
~/build-sifli/qemu-system-arm -M "sf32lb58x,ezip-tool=$E" \
  -device sifli-lcd-panel -display none -serial file:/tmp/w58.log \
  -monitor unix:/tmp/w58.sock,server=on,wait=off \
  -device loader,file=$B/acpu/output/acpu.bin,addr=0x20200000 \
  -kernel $B/output/main.bin
```

`E` is the `ezip-tool` path. Criteria:

- serial shows `Trans-anim finish`, with no `Assertion failed` / `acpu assert` /
  `fatal error`;
- screendump 390×450 (527415 bytes), non-black pixel count in the same order as
  the 52x reference, and sample-point colours matching the same series'
  reference ([19] uses one 390×450 sample set for 52x/57x/58x; 58x's screenshot
  is pixel-identical to the single-core build);
- deliberately setting `ITR` or disabling the IRQ fan-out must make the check
  fail (mutation).

**Open questions and falsification.**

1. **Does ACPU BSP init stall on an unmodelled peripheral?** If ACPU produces no
   serial output and IPC still times out: locate the first ready bit reading 0
   with `-d guest_errors` and QEMU's unimplemented-device log; falsify by adding
   only that register and seeing whether ACPU advances.
2. **Does ACPU write EPIC only, never LCDC?** If LCDC register accesses appear,
   the frame-completion path needs fan-out too; falsify by recording the
   accessing CPU in the LCDC model.
3. **MPU/cache semantics when two M33s share sysmem.** QEMU does no coherency
   maintenance, and the firmware's cache clean/invalidate are no-ops; if ACPU
   cannot see what HCPU wrote to the queue, the address mappings differ (not a
   cache problem) — confirm with qtest by writing `0x2007F800` and reading it
   from the ACPU side.
4. **Mailbox ISR/ITR semantics.** If HCPU receives no acknowledgement but the
   ACPU-side MISR is set, suspect the IRQ wired to the wrong core or an IER
   direction first; falsify by printing the channel and target core at the `ITR`
   write and comparing against both sides' MISR.
5. **ACPU image load address.** `-device loader` successfully writing RAM6 is
   the minimum bar; if the loader reports "not RAM", RAM6–RAM9 are unmapped or
   overlap LCPU RAM.

**Status (2026-12-07).** qtest `[19f]`/`[19g]`/`[19h]` cover RAM6-9, mailbox
directions and masks, and EZIP's two interrupt lines; verify `[8c]` uses TCG to
have HCPU write `RSTR2.ACPU` and release the second core; ACPU fetches vectors
from RAM6 itself, responds to EPIC's IRQ 62, EZIP's IRQ 89 and mailbox
C3→IRQ 78, then acknowledges through C4 to HCPU's IRQ 78. The default dual-core
watch runs end to end: the board's
`CONFIG_DRV_EPIC_NEW_API_DUAL_CORE_HCPU=y` `main.bin` with the same build's
`acpu.bin` produces `Trans-anim finish`, and the 390×450 screenshot is
pixel-identical to single-core 58x.

Before the fix, reproducing the default dual-core firmware gave
`Assertion failed at function:acpu_run_task, line number:143` after
`Trans-anim setup done`; the serial log also had
`[I/FAL] The FAL MTD NOR device (acpu) created successfully`. The cause was that
a render list with an EZIP layer returned early from the EPIC callback and then
could not receive the EZIP completion interrupt that was wired only to HCPU.

**Not modelled: 57x ACPU and all LCPUs.** The 57x HCPU register map defines
ACPU IRQ 80 and the HCPU2ACPU/ACPU2HCPU mailbox instances, so the hardware is
there; no acceptance firmware uses it. A 57x ACPU model can reuse D1–D5 but
must take its RAM base, reset source and IRQ numbers from the 57x headers, not
from the 58x values. Every series also defines an LCPU with its own mailbox and
RAM; adding it means a third ARMv7M with its own reset/release source, RAM/ROM
and patch windows, MAILBOX2 and interrupt fan-out. The LCPU's register layout
and IRQ numbers differ from the ACPU's, so none of D1–D5 can be copied without
checking them. The check that would justify the work is real-board firmware
that runs code on LCPU and produces a visible result; until then the model
maps the LCPU's RAM as data windows, runs no LCPU core and gives MAILBOX2 no
behaviour.

---

## 13. Troubleshooting

**See which unmodelled addresses the firmware touched**:

```bash
./qemu-system-arm -M sf32lb52x -nographic -kernel fw.elf -d guest_errors
```

Unlisted register offsets are logged as `LOG_GUEST_ERROR`.

**Find out whether an unbuilt peripheral is accessed**: temporarily add

```c
create_unimplemented_device("sifli.xxx", BASE, SIZE);   /* needs hw/misc/unimp.h */
```

**Confirm the mappings are right**:

```bash
./qemu-system-arm -M sf32lb52x -display none -monitor stdio -serial none -S
(qemu) info mtree
```

You should see regions such as `sf32lb52x.hpsys_rcc`, `sf32lb52x.pmuc`,
`sifli-usart`, `sifli-dma`. Item 6 of `notes/verify-sifli.sh` automates this.

**Add a bit that is not forced but that the firmware waits on**: grep the HAL
directly:

```bash
grep -n "while\s*(" drivers/hal/bf0_hal_xxx.c
```

Every loop polling a bit that only **hardware** sets is a place that needs
`force1`; any loop where the HAL writes first and then reads (for example
`RSTR1 |= x; while (!RSTR1);`) is fine with ordinary storage — do not add
anything.

## 14. Open items: not done, or done but not verified

### 14.1 Model gaps

**co-engine layer scaling is done; rotation is still not.** The HAL has two
restrictions specific to EZIP layers, both at the entry of
`HAL_EPIC_BlendStartEx` (`bf0_hal_epic.c:6196-6204`): **no rotation**
(`rot_cfg->angle != 0` returns an error directly, with the comment `don't
support ezip rotation`), and **two EZIP layers cannot be in the same frame one
after the other**. Scaling is **not** rejected — it goes through the scale
channel like any other layer (the `scale_x/scale_y` part at
`bf0_hal_epic.c:2831`). The model follows scaling (§7.7) and verified it pixel
by pixel with `example/rt_device/gpu/single_mode`'s `scale_down_demo(1/2/3)`;
rotation is unreachable for co-engine layers, so the model does not implement
it and logs and draws untransformed if it ever appears.

**Rotation still has no real-board sample to compare against.** The inverse
mapping in §7.7 is pinned only by [8c]'s hand-computed pixels. The SDK examples
that really rotate (`example/get-started/dualcore`'s rotation3d, LVGL's
`lv_draw_epic_img.c` → `HAL_EPIC_Adv`, `single_mode`'s `rotate_and_mask_demo()`)
only send their output to the LCD; they neither print a checksum nor compare
expected pixels. Scaling is different: `single_mode`'s `scale_down_demo()` leaves
the result in `buffer0`, which can be captured and compared pixel by pixel
(§7.7). `hal_example`'s two EPIC cases do compare expected data, but their
`angle`/`scale` are all defaults when they call `HAL_EPIC_Rotate` (the source
comment says "no rotation and scaling"), so what they verify is really EZIP
decoding.

**GPIO2 has no model.** Only GPIO1 exists (§10.3), because the board's touch
interrupt pin is on it. GPIO2's interrupt goes through a separate `_EXT` register
set on HCPU and reads 0 — not needed yet.

**56x/58x ramless partial refresh is not done.**
`sifli_lcdc_render_layer()` blits the whole screen, covering only the
verification example's `draw_rect_async(0,0,W-1,H-1)`; a dirty rectangle's
compact buffer is spread over the whole screen. The reason and the fix are in
§9.6.

**57x ACPU and LCPU are not modelled.** §12.10 covers the 58x ACPU; the 57x
ACPU has IRQ 80 and mailbox instances but no firmware in the acceptance set,
and every series has an LCPU. The acceptance that would justify either is
real-board firmware that runs code on that core and produces a visible result;
until then the model runs only HCPU (plus the 58x ACPU) and maps LCPU RAM as
data windows.

### 14.2 Modelled, but no real-board evidence yet

- **`ezipa_dec` (the EZIP animation middleware) and LVGL's two GPU backends have
  not run on the model.** The only real-board evidence so far is
  `example/hal_example`'s `example_ezip` (how to run it is in the `example_ezip`
  section of `notes/build-and-verify.md`). Those are the real downstream users:
  `middleware/ezipa_dec/ezipa_dec.c:237`,
  `middleware/lvgl/lv_drivers/lv_gpu.c:115`,
  `middleware/lvgl/lv_drivers_v9/sifli/lv_draw_epic_img.c:212` all set
  `EPIC_INPUT_EZIP`.
- **Layer masks have no real-board evidence yet.** §7.3's `MASK_*` is pinned only
  by qtest [23]/[8e]/[9b]/[9d] (A8/A4, OVERWRITE, rectangle origin and per-layer
  enable bits); `rotate_and_mask_demo()` sends its result to the LCD without a
  checksum, so there is no pixel-by-pixel comparison to capture.
- **The display path has never been looked at in a real SDL window.** Pixels are
  verified with `-display none` + `screendump` and PPM decoding
  (`notes/build-and-verify.md` §2③); the window itself has never been opened.
- **The macOS / Windows SDL path has only been compiled in CI, never run.** CI on
  2026-10-06 was green on all three platforms, with linking and smoke tests
  passing, but the smoke test only runs `--version` and `-M help` and opens no
  window — "it compiles" and "the window comes up" are different things
  (`notes/build-and-verify.md` §6).

---

# Part II — machines

Part I describes the devices. This part describes the machines that assemble
them: what a machine owns, how a series difference is expressed, which code is
shared and which is not, and how to add a series. Secondary cores are a Part I
topic (§12.10); the whole-device watch regression is in `build-and-verify.md`.

---

## 15. The machine family

### 15.1 Partition axis

A machine corresponds to a **chip series**, not to a board and not to a core.
The model has four machine types, one per series:

| Machine type | File | Kconfig symbol |
|---|---|---|
| `sf32lb52x` | `hw/arm/sifli-sf32lb52x.c` | `SIFLI_SF32LB52X` |
| `sf32lb56x` | `hw/arm/sifli-sf32lb56x.c` | `SIFLI_SF32LB56X` |
| `sf32lb57x` | `hw/arm/sifli-sf32lb57x.c` | `SIFLI_SF32LB57X` |
| `sf32lb58x` | `hw/arm/sifli-sf32lb58x.c` | `SIFLI_SF32LB58X` |

`sf32lb52x` is the baseline: it is the first machine and the one Part I's
examples use. The other three are described in this part.

A **board** is the same machine with different values. Board variation is
expressed as machine properties and devices, never as a new machine type:

- 52x: `-M sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=...`;
  `mpi1-psram=off` selects a board whose MPI1 is NOR rather than PSRAM.
- 56x: `-M sf32lb56x,psram-size=...`; the board's ptab decides the flash base.
- 57x: `-M sf32lb57x,psram2-size=...`; QSPI and EPD boards share the machine.
- 58x: `-M sf32lb58x,exec-base=...,flash-base=...`; QSPI and DSI boards share
  the machine.
- Panels and touch controllers are `-device`, not machine properties.

A **core** is also not a machine. The 58x machine has `default_cpus = 2` and
`max_cpus = 2`: HCPU and ACPU share the address space, PSRAM and mailbox/IPC.
The 57x ACPU is not modelled yet, and every series has an LCPU; each will be a
core inside its series' machine, never a machine type of its own. Splitting a
core out would cut the shared memory and interrupt path (§12.10).

The partition follows three rules:

- **Per board** would duplicate the machine skeleton for every board, and board
  variants outnumber chip series.
- **Per core** would break the 58x shared-memory model; the ACPU is not
  independently bootable in the sense a machine type implies.
- **Per series** matches the granularity at which the SDK branches
  (`#if defined(SF32LB5xx)`) and at which the address windows, IRQs, clock
  tree, boot path and device subset change together. A series is the smallest
  closed unit of difference.

### 15.2 What a machine owns

Every machine file, regardless of series, is responsible for:

1. **CPU and NVIC** — `num-irq`, `init-svtor`/`init-nsvtor`, and the optional
   second core.
2. **Memory** — SRAM, PSRAM (one or two instances), flash, CBUS/SBUS aliases,
   ITCM/RETM, and second-core RAM.
3. **Device instances** — create every device from the series' description
   tables and map it at the series' addresses.
4. **Wiring** — IRQ lines, `sysclk`/`refclk`/`systickclk`, regbank peers, and
   DMA request lines.
5. **Boot** — load an ELF at its physical addresses or a raw image at
   `exec-base`, and reject a layout that would execute from unmapped space.
6. **Properties and defaults** — the board-varying values, with checks that run
   before boot.

It does **not** own register semantics (the periph tables), device behaviour
(the shared models), or panel protocol (the panel device).

### 15.3 Reuse boundary

| Layer | Shared? | How |
|---|---|---|
| Device models: USART, DMA, EXTDMA, I2C, GPIO, LCDC, EPIC, EZIP, AES, mailbox, ramless | yes | one implementation, mapped at series addresses |
| `sifli-regbank`, `sifli-sbus`, `armv7m_dwt` | yes | common API |
| EPIC and LCDC layout differences | parameterised | a `variant` string property selects the table |
| Machine skeleton: `instance_init`, property accessors, device loops, memory setup | no | one copy per series; no shared SoC layer |
| Series header: bases, IRQs, table structs | no | independent per series |
| Periph tables: register offsets, hooks, clock model | no | independent per series |
| Boot path, memory topology, second core, window guards | no | machine logic |

The last three rows are the boundary the rest of this document depends on.
Header and periph data *could* be merged into one table with per-series
columns, but the result would be harder to diff against the SDK headers and
would hide a changed register from the compiler. Boot and memory *cannot* be
data: they are control flow, and a table would grow a branch per series.

There are two kinds of "not reusable":

- **Data differs** — addresses, IRQs, register offsets and bitfields. There is
  nothing to share; each series records its own.
- **Control flow differs** — boot order, memory topology, core count, window
  checks. A shared helper would start with a series switch and never recover,
  so each series keeps its own machine.

### 15.4 The copy rule and the criterion

**Decision: do not extract a shared SoC layer; copy the machine.** The
differences are logic, not data. The tick clock is the smallest example: 52x
and 57x build it from `CSR.SEL_TICK` + `CFGR.TICKDIV`; 56x has neither field
and derives it from `LPTIM_freq / 2`; 58x also uses `LPTIM/2` but with a fixed
reset value and no RCC write.

**The criterion is not header diff size.** Headers are register
*definitions*; the HAL is *behaviour*: byte-identical headers can still take
different branches. The question is:

> Does the HAL have an `#if defined(SF32LB5xx)`, and does it change a register
> the model reads, or an output the model can see?

Use the answer to choose the layer:

1. A value, offset, bitfield or layer set consumed by a shared device →
   `variant` table (EPIC, LCDC).
2. An address, IRQ or clock source → series header and periph table.
3. A change in boot order, memory layout or core count → machine code.

If none of the three applies — the branch does not change what the model reads
or shows — do not model it.

---

## 16. Series differences

### 16.1 Comparison matrix

| | 52x | 56x | 57x | 58x |
|---|---|---|---|---|
| HPSYS / LPSYS | 0x5000_0000 / 0x4000_0000 | 0x4000_0000 / 0x5000_0000 | 0x5000_0000 / 0x4000_0000 | 0x4000_0000 / 0x5000_0000 |
| SRAM | 512K @0x2000_0000 | 800K + 96K LPSYS RAM + 128K LPSYS SRAM | 512K + 64K LPSYS | 2MB + ITCM/RETM 64K each + 896K LPSYS + 8K LCPU patch |
| PSRAM | MPI1 16MB @0x6000_0000, CBUS 0x1000_0000 | MPI1 8MB @0x6000_0000; MPI2 4MB @0x1080_0000 | MPI1 8MB; PSRAM2 4MB @0x6200_0000 | PSRAM1 16MB; PSRAM2 16MB @0x6200_0000 |
| flash / exec | default 0x1000_0000 / same | 0x1400_0000 / same | 0x1402_0000 / same | 0x1800_0000 / 0x6000_0000 |
| tick clock | SEL_TICK/TICKDIV, 800 kHz | LPTIM/2, 16384 Hz | SEL_TICK/TICKDIV, 800 kHz | LPTIM/2, 16384 Hz |
| EPIC | 4-bit FORMAT; L0 + VL | 3-bit FORMAT; L0/L1/L2/VL | third layout; L2 matrix | 56x decode + 58x offsets |
| LCDC | 52x offsets | 52x offsets; H mirror via `CANVAS_BG` | block +0x10; ACTIVE bit29, WIDTH 15 | 52x offsets |
| display | QSPI panel | ramless RGB; QSPI | QSPI CO5300; EPD | ramless RGB; QSPI; DSI |
| DMA / I2C | DMAC1/2; I2C1-4 | DMAC1/2; I2C1-4; USART1-6 | DMAC1/2; I2C1-4 | DMAC1/2/3; I2C1-7 |
| secondary cores | LCPU (not modelled) | LCPU (not modelled) | ACPU + LCPU (not modelled) | ACPU (modelled) + LCPU (not modelled) |

Notes on the sizes:

- 52x flash base is a property because the boot flash may sit on QSPI1 or
  QSPI2; `n16r8` puts its code at QSPI2+0x20000.
- 56x's board carries 12MB of PSRAM, but the model builds 8MB: `BSP_QSPI1_MEM_SIZE`
  is unset and Kconfig takes the default, and the firmware's `PSRAM_SIZE` is
  that number (§16.3).
- 57x's code partition starts at 0x1402_0000 and is 7MB; the QSPI3 window is
  larger than the partition.
- 58x's execution area is PSRAM1, not flash; `flash-base` and `exec-base` are
  independent (§16.3).

### 16.2 HAL branches that force a difference

| Series | HAL file | Branch | Forced change |
|---|---|---|---|
| 56x | `bf0_hal_i2c.c`, `bf0_hal_uart.c` | 0 | none (headers also identical) |
| 56x | `bf0_hal_ezip.c` | 1, same branch as 52x at `:221` | none |
| 56x | `bf0_hal_dma.c` | 3 (`:453/465/1950`) | split transfers crossing 1MB; accept |
| 56x | `bf0_hal_lcdc.c` | H mirror writes `CANVAS_BG` | honour `CANVAS_BG` |
| 56x | `bf0_hal_epic.c` | L1/L2 live; FORMAT 3 bits | EPIC `variant=56x` |
| 56x | `bf0_hal_rcc.c` | 7; no SEL_TICK/TICKDIV | new periph table + clock model |
| 57x | `bf0_hal_rcc.c` | defines `SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT` | SEL_TICK/TICKDIV |
| 57x | `bf0_hal_lrc_cal.c` | boot runs BT_MAC calibration first | BT_MAC model |
| 57x | `bf0_hal_mpi_psram.c` | independent OPSRAM scan | MPI CALRR model |
| 57x | `customer/boards/common/bsp_psram.c` | reads EFUSE `PKGID` first | EFUSEC model |
| 57x | `bf0_hal_lcdc.c` | register block moved | LCDC `variant=57x` |
| 57x | `bf0_hal_epic.c` | third CFG layout | EPIC `variant=57x` |
| 58x | `bf0_hal_rcc.c` | no `SYSTICK_HIGH_PRICISION` | LPTIM/2 |
| 58x | `bf0_hal_lcdc.c` | register block back at 52x offsets | LCDC `variant=52x` |
| 58x | `bf0_hal_epic.c` | 56x CFG bitfields | 56x decode + 58x offsets |
| 58x | `bf0_hal_dsi.c` | DSI host/PHY bring-up polls | thin DSI host/PHY |
| 58x | ptab / linker | exec in PSRAM1, `__RAM_SIZE=0x001FAC00` | 2MB SRAM, `exec-base` |
| 58x | `dma_config.h` | DMAC1/2 in HPSYS, DMAC3 in LPSYS | three controllers |

Two branch details matter beyond the table:

- `bf0_hal_dma.c` splits a transfer that crosses a 1MB boundary into several
  descriptors and asserts. The firmware really issues such a broadcast, so the
  model must accept it; the address layout must also be checked so the assert
  does not fire spuriously.
- `bf0_hal_lcdc.c:3693`'s PTC assert and `:4191`'s DPI VSYNC pinmux are
  firmware/pinmux matters the model does not follow.

### 16.3 Address map and boot path

**52x.** HPSYS 0x5000_0000, LPSYS 0x4000_0000. 512K SRAM at 0x2000_0000.
MPI1 PSRAM at 0x6000_0000 (16MB default), CBUS view at 0x1000_0000, SBUS alias
at +0x5000_0000. `flash-base` defaults to 0x1000_0000 with a 32MB window; a
board may move it to QSPI2+0x20000. With `mpi1-psram=off`, MPI1 becomes the
boot flash and the machine maps it as ROM. `init-svtor` is `flash-base`; there
is no `exec-base`.

**56x.** The windows are swapped relative to 52x: HPSYS 0x4000_0000, LPSYS
0x5000_0000. EPIC 0x4000_7000, EZIP1 0x4000_6000, LCDC1 0x4000_8000, DMAC1
0x4000_1000 / DMAC2 0x5000_1000; HPSYS_AON 0x4004_0000, LPSYS_AON 0x5004_0000,
PMUC 0x5004_a000, RTC 0x5004_b000. No SECU; USART1-6; `num-irq` is 99 (the
highest number in use is 98 on both generations).

Memory: one 800K HPSYS SRAM region at 0x2000_0000 (RAM0 128K + RAM1 128K +
RAM2 256K + RAM3 288K, contiguous), LPSYS RAM 96K at 0x203F_C000, LPSYS SRAM
128K at 0x2040_0000. PSRAM 8MB at 0x6000_0000 (CBUS 0x1000_0000), MPI2 4MB at
0x1080_0000, code flash 16MB NOR at 0x1400_0000 with its SBUS alias at
0x6400_0000. Boot is from flash; `init-svtor` is `flash-base`. Machine init
rejects a `flash-base` in `(0x10000000 - flash-size, 0x10000000 + psram-size)`:
the lower bound is the image tail pushing into PSRAM's CBUS window, the upper
bound is the SBUS alias pushing into PSRAM.

**57x.** Windows and peripheral bases are 52x's set (HPSYS 0x5000_0000, LPSYS
0x4000_0000), with these exceptions: AON has no 52x CR3, so GTIMR moves to
0x2c; the flash partition starts at 0x1402_0000 and is 7MB; PSRAM is 8MB at
0x6000_0000 and PSRAM2 is 4MB at 0x6200_0000 (CBUS 0x1200_0000). SRAM is 512K
at 0x2000_0000 plus 64K LPSYS SRAM at 0x2040_0000. `psram2-size` is a machine
property. The machine rejects a `flash-base` whose CBUS range or SBUS alias
would enter either PSRAM. Boot is from flash; `init-svtor` is `flash-base`.

**58x.** Windows are 56x's (HPSYS 0x4000_0000, LPSYS 0x5000_0000), but the
memory topology and boot path are different:

- code image in MPI4 NOR at 0x1800_0000, execution at the start of PSRAM1
  (0x6000_0000): `flash-base` and `exec-base` are independent properties;
- PSRAM1 16MB at 0x6000_0000, PSRAM2 16MB at 0x6200_0000; the CBUS views are
  0x1000_0000 and 0x1200_0000;
- SRAM 2MB at 0x2000_0000; ITCM at 0x0001_0000 and RETM at 0x0002_0000, both
  64K and writable; LPSYS RAM 896K at 0x203F_C000; LCPU patch RAM 8K at
  0x204F_A000, read by HCPU at boot;
- three DMA controllers and seven I2Cs (§16.1).

`init-svtor`/`init-nsvtor` point at `exec-base`; a raw image is loaded there,
while an ELF is loaded at its own link addresses. The SDK-linked ELF goes
through MPI1's CBUS view (`__Vectors` at 0x1000_0000, entry 0x1002_7795), and
the machine maps the same PSRAM1 at both CBUS 0x1000_0000 and SBUS
0x6000_0000, so `init-svtor` at 0x6000_0000 reads the same vector table.
`exec-base` must lie inside the MPI1 PSRAM window; `flash-base`'s CBUS range
must not enter either PSRAM's CBUS view, and its SBUS alias (+0x5000_0000)
must not enter either PSRAM. Both are rejected before boot.

### 16.4 Device variants and display paths

**EPIC.** One device, one `variant` string. The variant carries three things:
the CFG decode function, the layer table and the number of layers, plus the
geometry widths. At realize, `variant=52x|56x|57x|58x` selects them; the
machine sets its own series.

- **52x** — FORMAT 4 bits with two mirror bits (`V_MIRROR` bit1, `H_MIRROR`
  bit2); layers `{L0, VL}`.
- **56x** — `EPIC_SUPPORT_A2` does not exist, so FORMAT is 3 bits and the six
  fields above it move down one bit. The shift is a consequence of A2
  disappearing, not an independent layout. The mirror bits merge into a single
  `MIRROR` bit2. Layers `{L0, L1, L2, VL}` in blending order; L1 has no
  transform, L2 does, so `EpicLayer` carries `extents_off`. The blender starts
  allocating at L2 (`bf0_hal_epic.c:6274`), and a model drawing only L0+VL
  silently draws 56x multi-layer frames wrong.
- **57x** — a third layout: FORMAT 4 bits@0, ALPHA_SEL bit4, ALPHA 5..12,
  ALPHA_BLEND bit13, FILTER_EN bit14, WIDTH 15 bits@16, ACTIVE bit31. Register
  positions also move: MASK 0x0e0, COENG 0x0f0, AHB 0x15c; VL ROT_M_CFG1
  0x16c, SCALE_INIT 0x178; L2 is a matrix layer with no EXTENTS, and
  SRC/FILL/FILTER/MISC are 4 bytes lower than 52x
  (0x0a0/0x0a4/0x09c/0x0a8). Geometry widths change to 13-bit coordinates and
  EXTENTS, 14-bit pivot, 29-bit pitch/init; `DEG_FORCE` moves to `VL_ROT`
  bit12. qtest `[57-3]` pins the layout, the 13-bit coordinate range and the
  `DEG_FORCE` position.
- **58x** — 56x's 3-bit CFG decode with 52x's geometry widths (10-bit
  coordinates/EXTENTS, 11-bit pivot, 26-bit pitch/init), but its own register
  offsets: MASK 0x0c0 with no COENG; AHB 0x0d8/0x0dc/0x0e0; VL ROT_M_CFG1
  0x0e8 and SCALE_INIT 0x0f4; L2 ROT_M_CFG1 0x0fc and SCALE_INIT 0x108. qtest
  `[58-4]` writes L2's transform registers at 0x0fc/0x108; with 52x's offsets
  the rotation does not happen.

**LCDC.** 52x, 56x and 58x use 52x's register offsets; 57x moves the
configuration block earlier by 0x10 (`LCD_CONF` 0x70, `LCD_IF_CONF` 0x74,
`LCD_MEM` 0x78, `LCD_O_WIDTH` 0x7c, `LCD_SINGLE` 0x80, `LCD_WR` 0x84,
`LCD_RD` 0x88, `SPI_IF_CONF` 0x8c, `DPI_CTRL` 0xc0), while layer registers and
IRQs stay at 52x's positions. 57x's `LAYER0_CONFIG` also puts `ACTIVE` at
bit29 (bit28 elsewhere) and uses 15-bit `WIDTH` (13 elsewhere); the variant
carries both `layer_active` and `layer_width_len`. Decoding 57x with 52x's
bits makes `ACTIVE` always 0 and both panels black.

On 56x, the HAL's H mirror writes to `CANVAS_BG`, not `LAYER0_CONFIG`; a model
that honours only the latter silently fails the display.

**Ramless (56x/58x).** RGB panels with no GRAM use PTC1 at 0x4002_0000,
EXTDMA at 0x4001_7000 and IRQ 68. The machine creates both MMIO regions and
maps the flash SBUS alias (`flash-base + 0x5000_0000`). The model does not
interpret the PTC program: at each panel period its frame timer reads the two
words the HAL patches (phase 7 channel 3 layer pointer, phase 8 channel 7
interrupt enable), sets TCIF4, writes `EXTDMA.SRCAR` and blits the whole
screen. The table address comes from the DMA1 load channel's CM0AR; the
channel is allocated dynamically and identified by "enabled + CPAR points at
PTC1.TCR1", never by a hard-coded number. Stop is a handshake: the HAL writes
0xaabb0000 to MEM3, and the model supplies 0xdead, stops the frame timer and
clears EXTDMA EN; otherwise the screen-off path waits a second and loops in
`HAL_LCDC_ASSERT()`. Partial refresh is not implemented (the model blits the
whole screen), and clearing `code_base` has no independently observable point
after `timer_del`.

**EPD (57x).** `sf32lb57-dpi-hdk_n16r8_epd` uses the `epd_opm060da` panel with
`LCD_CONF[5:2] = 8` (`LCDC_INTF_EPD_8BIT`). Frames are L8 (`FORMAT=6`), two
4-bit greys per byte (old pixel in the high half, new in the low half); the
model draws low-half ×17 as RGB565, and the LUT the HAL copies to
`base + 0x400` is waveform data, not a palette. Size comes from
`TCON_IF_CONF3.LDL` (bit16, units of 4 pixels) and `TCON_IF_CONF4.FDL` (bit0),
at 0x110/0x114 on 57x; the verification board gives LDL=258, FDL=758, i.e.
1032×758. The driver puts `mixed_framebuffer` in PSRAM2 (CBUS 0x1200_0000),
and `psram2-size` defaults to 4MB. EOF is delivered by a 1ms virtual timer and
cannot be synchronous: the driver starts the next frame from the previous
frame's EOF callback, and a synchronous interrupt re-enters the HAL while it
still holds the lock and asserts (`bf0_hal_lcdc.c:3352`).

**DSI (58x).** `sf32lb58-lcd_n16r32n1_dsi` uses the `jd9365da` panel
(800×1280) with `LCD_CONF[5:2] = 7` (`LCDC_INTF_DSI_VIDEO`): DPI output feeds
the DSI host, so this path takes no `-device sifli-lcd-panel`. The size comes
from `DPI_IF_CONF4`'s HAW (bit16) / VAH (bit0). The frame starts with
`DPI_CTRL.DPI_EN` rather than `COMMAND.START`; the model takes the same
`send_frame()`, raising EOF and DPIL together. The source is RGB888, so the
RGB565 output-format warning is skipped. The DSI host is at 0x4001_e000, the
PHY at 0x4001_f000, IRQ 83. The model answers only the wait points in
`bf0_hal_dsi.c`: PHY `BIAS_CAL` (0x58) bit9 `DONE` is always set and other
written bits are preserved; host `CMD_PKT_STAT` (0x30) reads idle (bit0|2|7|9);
`PHY_STAT` (0x6c) and `INT_STAT1/2` (0x74/0x78) read 0. D-PHY, packets and
panel GRAM are not modelled. qtest `[58-7]` pins these points and the
EOF/DPIL bit order of `DPI_EN`.

### 16.5 Series constraints and gaps

**56x.**

- The tick clock has two live paths. `SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT`
  is defined only for 52x/57x, so 56x falls into the outer `#else`; with
  `BSP_PM_FREQ_SCALING` it counts the external reference clock, otherwise
  HCLK. The reference clock is `HAL_LPTIM_GetFreq() / 2` = 16384 Hz, and the
  `RCC_CSR.SEL_LPTIM` field is never written, so the reset value is enough.
  The machine must publish `refclk`: QEMU's `armv7m.c` forces `CLKSOURCE` to 1
  when `refclk` has no source, which is "accidentally right" for HCLK firmware
  and reproduces 52x's early-return bug for `BSP_PM_FREQ_SCALING` firmware.
  Two invariants: `sysclk` equals `HAL_RCC_GetHCLKFreq()`, and `systickclk`
  equals `LPTIM_freq / 2`. `HAL_RCC_HCPU_ConfigHCLK` accepts only 240/288/312
  MHz, so the machine reports one of those three.
- `hpsys_rcc` has no ESR1/ESR2/ECR1/ECR2; the HAL does `ENR1 |=` directly. The
  tick write hook must be rewritten, not deleted: 56x has no
  `CSR.SEL_TICK`/`CFGR.TICKDIV`, and `systickclk` is set once at realize. The
  GTIMR read hook uses `PMUC_CR.SEL_LPCLK`, with the peer AON↔PMUC instead of
  AON↔RTC.
- State bits that must be faked or kept: `HPSYS_RCC.DLL1CR.READY`,
  `HRCCAL1.CAL_DONE`, `PMUC.LXT_CR.RDY`,
  `HPSYS_AON.ACR.HRC48_RDY/HXT48_RDY`, `ISSR.HP_ACTIVE/LP_ACTIVE`; clear
  `LPSYS_AON.SLP_CTRL.SLEEP_STATUS`. Delete `PMUC.LRC32_CR.RDY` (56x's
  `HAL_PMU_RC32KReady` is a no-op) and `PMUC.BUCK2_CR.BUCK2_RDY` (compiled
  out).
- `LPSYS_RCC.RSTR1/RSTR2` must be ordinary RW registers that read back the
  written value. `HAL_RCC_Reset_DMAC2_and_MPI5` (`bf0_hal_rcc.c:2496`) waits
  for a bit to become non-zero while its loop body clears that bit; a
  read-as-zero register turns this into an infinite loop.
- The DWT and refclk comments at `sifli-sf32lb52x.c:414-433` and `:399-408`
  record traps that were hit (DWT must be at priority 0 to beat
  `nvic-default`'s -1; an unconnected `refclk` is not neutral). Copy them with
  the code.
- Gaps: ramless partial refresh; PM standby/sleep (firmware with `BSP_USING_PM`
  stops in `sifli_standby_handler` and the tick freezes, so the dual-path tick
  check uses firmware without the PM framework); MPI1 is always PSRAM, so the
  NAND board `sf32lb56-lcd_a128r12n1` is not supported.

**57x.**

- The clock is 52x's: `CSR.SEL_TICK` selects HRC48, `CFGR.TICKDIV` = 60,
  giving 800 kHz; under `clock_step` 100ms is 80000 ticks, and SysTick's refclk
  at reset is LXT 32768 Hz. GTIMR is at `HPSYS_AON + 0x2c`; its read hook
  selects 10 kHz RC or 32768 Hz LXT according to `PMUC.CR.SEL_RTC`, and the
  peer is AON→PMUC.
- Three boot-path peripherals are not in the tables and missing one prevents
  boot:
  1. **BT_MAC (0x4009_0000).** `HAL_RC_CAL_update_reference_cycle_on_48M_ex()`
     writes `RCCAL_CTRL` and waits for `RCCAL_RESULT.RCCAL_DONE`; the model
     reads `DONE | 10000`.
  2. **EFUSEC (0x5000_c000).** `bsp_psram_init_info()` reads `PKGID` (bank 0,
     bit 228); the model provides `CR/TCR/SR`, `PGM_DATA0-7`,
     `BANK0_DATA0-7`, with `SR.DONE` always set and all data 0 = package type 0.
  3. **MPI OPSRAM delay calibration.** `HAL_MPI_OPSRAM_CAL_DELAY()` scans
     `MISCR.SCKDLY` looking for `CALRR.CSMP` to go 0→1; the model returns
     CSMP=1 when `SCKDLY >= 64`.
- The 1ms EPD EOF timer is load-bearing; see §16.4. 57x has no ramless path:
  its RGB panel goes through PTM1 + DPI, which the machine does not model.

**58x.**

- The tick clock is 56x's: `HAL_LPTIM_GetFreq() / 2` = 16384 Hz, set once at
  reset; under `clock_step` 100ms is 1638 ticks. GTIMR is at
  `HPSYS_AON + 0x30` (0x4004_0030); `PMUC.CR.SEL_LPCLK` (bit0) selects 10 kHz
  RC or 32768 Hz LXT, and the peer is AON→PMUC because 58x's `RTC_CR` lacks
  that bit.
- I2C4's interrupt is 115 on 58x (78 on 57x); verify [2] compares it with the
  SDK's `register.h`, because the acceptance firmware does not enable touch.
  DMAC2 is used only for audio and its request table is not replicated; qtest
  `[58-5]` checks DMAC3's mem2mem path and the seven I2C addresses.
- SRAM must be 2MB: the SDK link script requires `0x001FAC00` bytes, and a
  smaller window sends an `rt_malloc` header into unmapped space, where it
  reads 0 and trips `HEAP_MAGIC`. ITCM/RETM must be writable or the startup
  veneer copy is discarded and calling a veneer executes zero bytes.
- The DMA 1MB boundary assert from §16.2 applies here too. The DSI wait points
  and the `exec-base`/`flash-base` guards are in §16.3 and §16.4.

### 16.6 Acceptance

`notes/qtest-sifli.sh` takes `52x|56x|57x|58x|all`; `notes/verify-sifli.sh`
runs the real-firmware items. A new series must add a qtest group with the same
selector and a verify item; do not start a second script.

| Series | qtest selector | verify items | Firmware (env var) |
|---|---|---|---|
| 52x | `52x` | [1]–[11], [14] | `sf32lb52-lcd_a128r16_hcpu` (`SIFLI_REAL_FW`, `SIFLI_EPIC_FW`) |
| 56x | `56x` | [12] ramless | `sf32lb56-lcd_n16r12n1_hcpu` (`SIFLI_EPIC56_FW`) |
| 56x | `56x` | [13] tick paths | `SIFLI_TICK56_FW_HCLK` / `SIFLI_TICK56_FW_REFCLK` |
| 57x | `57x` | [15] QSPI, [17] EPD | `sf32lb57-dpi-hdk_n16r8_qspi_hcpu` (`SIFLI_EPIC57_FW`), `..._epd_hcpu` (`SIFLI_EPD57_FW`) |
| 58x | `58x` | [8c] ACPU, [16] QSPI, [18] DSI; exec-base in [2] | `sf32lb58-lcd_n16r32n1_qspi_hcpu` (`SIFLI_EPIC58_FW`), `..._dsi_hcpu` (`SIFLI_DSI58_FW`) |

Build commands and expected markers:

**56x** — `scons --board=sf32lb56-lcd_n16r12n1_hcpu` in
`example/hal/epic/project` (or `example/rt_device/gpu/single_mode/project`).
Under `-M sf32lb56x -kernel main.elf` (no `-device`: the panel is ramless DPI),
serial shows `EPIC blend succeeded` and `draw_rect_async called`; the screendump
is 1024×600, and verify item [12] checks the four sample points. Item [13] is
separate: it boots the tick-path `hello_world` images and waits for `msh />`.
The model builds 8MB of PSRAM even though the board carries 12MB (MPI1 8 +
MPI2 4), because the firmware's `PSRAM_SIZE` is 8MB. `n16r12n1`'s MPI3 is NOR,
so code XIPs directly at 0x1400_0000; the NAND board `a128r12n1` would need a
NAND model and an exec remap.

**57x QSPI** — `scons --board=sf32lb57-dpi-hdk_n16r8_qspi_hcpu -j8` in
`example/hal/epic/project`. Under
`-M sf32lb57x -kernel main.elf -device sifli-lcd-panel`:

```
HAL_EPIC_Init ok
Starting EPIC blend demo...
EPIC blend succeeded
...
Found lcd co5300 id:331100h
LCD Info: Width=390, Height=450, BPP=16
draw_rect_async called
```

The ELF entry is in flash (0x1404_0427), vectors at 0x1402_0000; the machine
loads by physical addresses and points `init-svtor` at `flash-base`.

**57x EPD** — `scons --board=sf32lb57-dpi-hdk_n16r8_epd_hcpu -j8`, then
`-M sf32lb57x -kernel main.elf` (no `-device`):

```
Found lcd epd_opm060da id:19386h
LCD Info: Width=1032, Height=758, BPP=0
Done. Start to flush total_frames = 32
draw_rect_async called
ISR: Take ...
```

The screendump is 1032×758; the red region is grey level 2 (33,32,33).
`ISR: Take` shows the 1ms EOF timer advancing frame by frame; without it the
screen stays on the first frame.

**58x QSPI** — `scons --board=sf32lb58-lcd_n16r32n1_qspi_hcpu -j8` in
`example/hal/epic/project`. Under
`-M sf32lb58x -kernel main.elf -device sifli-lcd-panel`:

```
HAL_EPIC_Init ok
Starting EPIC blend demo...
EPIC blend succeeded
...
Found lcd co5300 id:331100h
LCD Info: Width=390, Height=450, BPP=16
draw_rect_async called
```

`main.elf`'s section table shows `.vectors` at 0x1000_0000, `.text` from
0x1000_7a08 (PSRAM1's CBUS view), `.retm_bss`/`.retm_data` at
0x0002_7000/0x0002_0000, `.stack`/`.heap` from 0x2000_0000, and `.RW_PSRAM2` at
0x6200_0000. The machine loads sections at their physical addresses and points
`init-svtor` at `exec-base`.

**58x DSI** — `scons --board=sf32lb58-lcd_n16r32n1_dsi_hcpu -j8` in
`example/hal/epic/project`, then
`-M sf32lb58x -kernel main.elf` (no `-device`):

```
Found lcd jd9365da id:8000h
LCD Info: Width=800, Height=1280, BPP=24
draw_rect_async called
```

The screendump is 800×1280; the blend sample points are `(0,0,132)`,
`(132,0,0)`, `(132,0,66)`. Attaching a QSPI panel would make the model take
its reported 390×450 as the size, which is why the acceptance command omits it.

The watch regression's four firmware paths and markers are in
`build-and-verify.md` §2⑦.

---

## 17. Adding a machine

The procedure below is the checklist; §16.3 and §16.5 hold the per-series data
it refers to. Follow it in order.

1. **Scan the HAL.** Run the criterion from §15.4 over `drivers/hal/` and
   produce a branch table like §16.2. Do not start from header diff counts.
2. **Write the header.** Copy the nearest series' `include/hw/arm/sf32lbNNx.h`;
   do not include it. Record bases, IRQs, `num-irq`, and the table structs.
   The 56x example swaps HPSYS/LPSYS, moves EPIC/EZIP/LCDC/DMAC/AON/PMUC/RTC,
   drops SECU, and keeps `num-irq=99`.
3. **Write the periph tables.** Re-record every offset from the new series'
   headers; never edit another series' table. Rewrite hooks where the field
   set changed. The 56x examples are the missing ESR/ECR aliases, the GTIMR
   offsets and AON↔PMUC peer, the rewritten tick hook, the RSTR read-back
   requirement, and the state-bit list in §16.5.
4. **Copy the machine.** Start from the nearest series'
   `hw/arm/sifli-sf32lbNNx.c` and change the constants plus the logic that
   differs. Keep `sifli_machine_instance_init`, the property getters/setters,
   the device loops and the memory setup. Copy the DWT and refclk comments
   with the code; they record traps.
5. **Set the properties and defaults.** `flash-base`, `flash-size`,
   `psram-size`, `psram2-size`, `exec-base`, `mpi1-psram`. Add the window
   checks before boot, not after a failed load: §16.3 lists the three shapes
   (56x overlap, 57x overlap, 58x exec/flash).
6. **Build the memory map.** Create the regions and aliases: SRAM, PSRAM and
   its CBUS/SBUS views, flash and its SBUS alias, ITCM/RETM, second-core RAM.
   Map the same RAM at both views where the firmware uses both (§16.3's 58x
   case).
7. **Instantiate and wire the devices.** Create them from the description
   tables, set the `variant` strings, connect IRQs, clocks, peers and DMA
   request lines. If the series has secondary cores, add them as additional
   ARMv7M containers with their own RAM, reset source and mailbox, not as new
   machine types (§12.10). Add the boot-path stubs the HAL polls (§16.5).
8. **Wire the build.** Add the Kconfig symbol, the two files in
   `hw/arm/meson.build`, and the machine type name. Both `qemu-system-arm` and
   `qemu-system-aarch64` must list it.
9. **Add the checks.** A qtest group with the series selector, a verify item,
   the real-board firmware and its environment variable, and the watch item if
   the series supports it. Update §16.1 and §16.6, and `AGENTS.md`'s read-first
   table.

A series is done when the 52x regression still passes unchanged, the new
series' qtest passes, and the real-board firmware draws the expected pixels.
qtest proves the write path only; it is not acceptance.

