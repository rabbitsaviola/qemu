/*
 * SiFli SF32LB57x peripheral tables
 *
 * The register maps for the configuration blocks -- RCC, AON, PMUC, RTC -- and
 * the list of instances the machine wires up. The layouts come from the SDK:
 *
 *   drivers/cmsis/sf32lb57x/hpsys_rcc.h
 *   drivers/cmsis/sf32lb57x/lpsys_rcc.h
 *   drivers/cmsis/sf32lb57x/hpsys_cfg.h
 *   drivers/cmsis/sf32lb57x/hpsys_aon.h
 *   drivers/cmsis/sf32lb57x/lpsys_aon.h
 *   drivers/cmsis/sf32lb57x/pmuc.h
 *   drivers/cmsis/sf32lb57x/rtc.h
 *
 * None of these blocks do anything a model would want to reproduce. They are
 * a few hundred bits of configuration, and the only thing firmware asks of
 * them is whether some clock, regulator or PLL has finished starting. So the
 * tables below store what is written and force the handful of status bits
 * that hardware would raise, which is enough to make the HAL's
 *
 *     write enable; while (!(reg & RDY));
 *
 * settle on the first test instead of spinning forever.
 *
 * Two things here are not a matter of copying sf32lb52x-periph.c and renaming.
 * The always-on blocks drop the CR3 register 52x has, so their GTIMR and the
 * wake-up registers move; and the low-power clock selector GTIMR follows is
 * PMUC.CR.SEL_RTC here rather than 52x's RTC_CR.LPCKSEL. The RCC itself keeps
 * 52x's set/clear aliases and its CSR.SEL_TICK / CFGR.TICKDIV tick clock.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "hw/arm/sf32lb57x.h"
#include "hw/misc/sifli-regbank.h"
#include "qemu/bitops.h"
#include "qemu/host-utils.h"
#include "qemu/module.h"
#include "qemu/timer.h"

/* HPSYS_RCC register offsets */
enum {
    HPSYS_RCC_RSTR1     = 0x00,
    HPSYS_RCC_RSTR2     = 0x04,
    HPSYS_RCC_ENR1      = 0x08,
    HPSYS_RCC_ENR2      = 0x0c,
    HPSYS_RCC_ESR1      = 0x10,
    HPSYS_RCC_ESR2      = 0x14,
    HPSYS_RCC_ECR1      = 0x18,
    HPSYS_RCC_ECR2      = 0x1c,
    HPSYS_RCC_CSR       = 0x20,
    HPSYS_RCC_CFGR      = 0x24,
    HPSYS_RCC_DLL1CR    = 0x2c,
    HPSYS_RCC_DLL2CR    = 0x30,
    HPSYS_RCC_HRCCAL1   = 0x34,
    HPSYS_RCC_HRCCAL2   = 0x38,
    HPSYS_RCC_DBGCLKR   = 0x3c,
    HPSYS_RCC_DBGR      = 0x40,
    HPSYS_RCC_DWCFGR    = 0x44,
};

/* HPSYS_RCC bit fields the clock calculation needs */
#define HPSYS_RCC_DLL1CR_EN         BIT(0)
#define HPSYS_RCC_DLL1CR_STG_POS    2
#define HPSYS_RCC_DLL1CR_STG_MSK    (0xfUL << HPSYS_RCC_DLL1CR_STG_POS)

/*
 * The clock sources CSR.CSR[1:0] can select (bf0_hal_rcc.h:77-87). Only DLL1
 * changes what HAL_RCC_GetSysCLKFreq() returns.
 */
#define SF32LB57X_RCC_SYSCLK_DLL1   3

/* DLL step, from bf0_hal_rcc.c:20-26: freq = stg * step + min. */
#define SF32LB57X_DLL_STEP_FRQ      24000000

/*
 * Tick-clock fields: CSR.SEL_TICK picks the source, CFGR.TICKDIV divides it.
 * 57x keeps the 52x arrangement, so these are the same positions.
 */
#define HPSYS_RCC_CSR_SEL_TICK_POS  13
#define HPSYS_RCC_CSR_SEL_TICK_MSK  (3UL << HPSYS_RCC_CSR_SEL_TICK_POS)
#define HPSYS_RCC_CFGR_TICKDIV_POS  16
#define HPSYS_RCC_CFGR_TICKDIV_MSK  (0x3fUL << HPSYS_RCC_CFGR_TICKDIV_POS)

/* What CSR.SEL_TICK can select (bf0_hal_rcc.h:176-178). */
#define SF32LB57X_RCC_TICK_LP       0
#define SF32LB57X_RCC_TICK_HRC48    2
#define SF32LB57X_RCC_TICK_HXT48    3

/* HPSYS_CFG register offsets */
enum {
    HPSYS_CFG_BMR       = 0x00,
    HPSYS_CFG_IDR       = 0x04,
    HPSYS_CFG_SWCR      = 0x08,
    HPSYS_CFG_SCR       = 0x0c,
    HPSYS_CFG_SYSCR     = 0x10,
    HPSYS_CFG_RTC_TR    = 0x14,
    HPSYS_CFG_RTC_DR    = 0x18,
    HPSYS_CFG_ULPMCR    = 0x1c,
    HPSYS_CFG_DBGR      = 0x20,
    HPSYS_CFG_MDBGR     = 0x24,
    HPSYS_CFG_BISTCR    = 0x28,
    HPSYS_CFG_BISTR     = 0x2c,
    HPSYS_CFG_ROMCR0    = 0x30,
    HPSYS_CFG_ROMCR1    = 0x34,
    HPSYS_CFG_LPIRQ     = 0x38,
    HPSYS_CFG_USBCR     = 0x3c,
    HPSYS_CFG_SYS_RSVD  = 0x40,
    HPSYS_CFG_ANAU_CR   = 0x44,
    HPSYS_CFG_ANAU_RSVD = 0x48,
    HPSYS_CFG_ANATR     = 0x4c,
    HPSYS_CFG_CAU2_CR   = 0x50,
    HPSYS_CFG_CAU2_RSVD = 0x54,
};

#define HPSYS_CFG_SIZE      0x58

/* RTC register offsets */
enum {
    RTC_TR          = 0x00,
    RTC_DR          = 0x04,
    RTC_CR          = 0x08,
    RTC_ISR         = 0x0c,
    RTC_PSCLR       = 0x10,
    RTC_WUTR        = 0x14,
    RTC_ALRMTR      = 0x18,
    RTC_ALRMDR      = 0x1c,
    RTC_SHIFTR      = 0x20,
    RTC_TSTR        = 0x24,
    RTC_TSDR        = 0x28,
    RTC_OR          = 0x2c,
    RTC_BKP0R       = 0x30,
};

#define RTC_SIZE        0x58

/* LPSYS_RCC register offsets */
enum {
    LPSYS_RCC_RSTR1     = 0x00,
    LPSYS_RCC_ENR1      = 0x04,
    LPSYS_RCC_ESR1      = 0x08,
    LPSYS_RCC_ECR1      = 0x0c,
    LPSYS_RCC_CSR       = 0x10,
    LPSYS_RCC_CFGR      = 0x14,
    LPSYS_RCC_DBGR      = 0x18,
};

#define LPSYS_RCC_SIZE      0x1c

/*
 * Warp both clock outputs of the RCC to the rates the firmware would compute
 * for itself, so that SysTick keeps matching what the firmware believes.
 *
 * System clock (drives the CPU, and SysTick when it selects HCLK). This
 * mirrors HAL_RCC_GetSysCLKFreq() (bf0_hal_rcc.c:1570) followed by
 * HAL_RCC_GetHCLKFreq() (:1586): 48 MHz unless CSR selects DLL1, and when it
 * does, the DLL1 stage register gives stg * 24 MHz + 24 MHz; then divide by
 * CFGR's HDIV, where zero counts as one.
 *
 * Tick clock (drives SysTick when it selects the tick clock instead, which is
 * what this firmware does). The rate is source / TICKDIV, with the source
 * from CSR.SEL_TICK: HRC48 or HXT48 at 48 MHz, or the LP clock at the LXT's
 * 32 kHz. rt_hw_systick_init() (drv_common.c:126) asks for HRC48 over 60,
 * giving the 800 kHz it then programs SysTick's reload against. 57x is one of
 * the two series that defines SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT, so
 * this is the path its firmware actually takes.
 *
 * Both have to be modelled from the registers rather than pinned, because the
 * firmware walks the clock tree at start-up and again on every PM frequency
 * change; a tick clock fixed at whatever boot happened to leave behind would
 * silently disagree after the first change.
 *
 * Note the rates go out with clock_update_hz(), not clock_set_hz(). The latter
 * only caches the value on the clock object and leaves every consumer holding
 * the old one -- clock_set_source() copies a rate when a clock is *connected*,
 * but nothing after that, so a clock tuned at run time needs the explicit
 * clock_propagate() that clock_update_hz() does for it.
 */
static void sf32lb57x_rcc_update_clocks(SifliRegBankState *s)
{
    uint32_t csr, cfgr, dll1cr, div, hz;

    if (!s->clk && !s->tick_clk) {
        return;
    }

    csr = sifli_regbank_reg(s, HPSYS_RCC_CSR);
    cfgr = sifli_regbank_reg(s, HPSYS_RCC_CFGR);
    dll1cr = sifli_regbank_reg(s, HPSYS_RCC_DLL1CR);

    if (s->tick_clk) {
        switch ((csr & HPSYS_RCC_CSR_SEL_TICK_MSK)
                >> HPSYS_RCC_CSR_SEL_TICK_POS) {
        case SF32LB57X_RCC_TICK_HRC48:
            hz = SF32LB57X_HRC48_FRQ;
            break;
        case SF32LB57X_RCC_TICK_HXT48:
            hz = SF32LB57X_HXT48_FRQ;
            break;
        default:
            /* TICK_CLK_LP, the low-power clock. */
            hz = SF32LB57X_LXT_FRQ;
            break;
        }
        div = (cfgr & HPSYS_RCC_CFGR_TICKDIV_MSK)
              >> HPSYS_RCC_CFGR_TICKDIV_POS;
        if (div == 0) {
            div = 1;
        }
        clock_update_hz(s->tick_clk, hz / div);
    }

    if (!s->clk) {
        return;
    }

    if ((csr & 3) == SF32LB57X_RCC_SYSCLK_DLL1) {
        if (!(dll1cr & HPSYS_RCC_DLL1CR_EN)) {
            /*
             * DLL1 selected but not running. The firmware would read zero
             * here too; leaving the clock where it was is better than
             * driving SysTick to a standstill.
             */
            return;
        }
        hz = (((dll1cr & HPSYS_RCC_DLL1CR_STG_MSK)
               >> HPSYS_RCC_DLL1CR_STG_POS) + 1) * SF32LB57X_DLL_STEP_FRQ;
    } else {
        hz = SF32LB57X_HXT48_FRQ;
    }

    div = cfgr & 0xff;
    if (div == 0) {
        div = 1;
    }
    clock_update_hz(s->clk, hz / div);
}

/*
 * The enable set/clear aliases need nothing here: they are declared in the
 * table, and sifli_regbank_write() applies them. What is left is the one
 * thing a table cannot say -- that writing the clock registers changes how
 * fast the CPU and its tick clock run.
 */
static bool sf32lb57x_hpsys_rcc_write(SifliRegBankState *s, uint32_t off,
                                      uint32_t value)
{
    switch (off) {
    /*
     * The three registers the two clocks are derived from. They are stored
     * here rather than by the table so that the new rates go out in the
     * same step, and so that a change to any one of them re-evaluates the
     * whole calculation.
     */
    case HPSYS_RCC_CSR:
    case HPSYS_RCC_CFGR:
    case HPSYS_RCC_DLL1CR:
        sifli_regbank_set_reg(s, off, value);
        sf32lb57x_rcc_update_clocks(s);
        return true;

    default:
        return false;
    }
}

static const SifliRegDef sf32lb57x_hpsys_rcc_regs[] = {
    /* Reset control. The HAL writes a bit, then clears it again. */
    { .off = HPSYS_RCC_RSTR1 },
    { .off = HPSYS_RCC_RSTR2 },

    /* Module clock enables; the readable state. */
    { .off = HPSYS_RCC_ENR1 },
    { .off = HPSYS_RCC_ENR2 },

    /*
     * Enable set / clear aliases. Write-only: the write lands on the ENR
     * pair, and a read of these returns zero as it does on hardware.
     */
    { .off = HPSYS_RCC_ESR1, .writeonly = true,
      .alias = HPSYS_RCC_ENR1, .alias_set = ~0u },
    { .off = HPSYS_RCC_ESR2, .writeonly = true,
      .alias = HPSYS_RCC_ENR2, .alias_set = ~0u },
    { .off = HPSYS_RCC_ECR1, .writeonly = true,
      .alias = HPSYS_RCC_ENR1, .alias_clear = ~0u },
    { .off = HPSYS_RCC_ECR2, .writeonly = true,
      .alias = HPSYS_RCC_ENR2, .alias_clear = ~0u },

    { .off = HPSYS_RCC_CSR, .reset = 1 },
    { .off = HPSYS_RCC_CFGR },

    { .off = 0x28 },                    /* USBCR */

    /*
     * The DLLs and the RC calibration. Both DLL control registers have a
     * READY bit at 31 that the HAL spins on after enabling one, and HRCCAL1
     * has CAL_DONE at 31. HAL_RCC_HCPU_GetDLLFreq() reads the stage field
     * back out of the same register, so storing the written value and
     * forcing READY makes the frequency round-trip consistently.
     */
    { .off = HPSYS_RCC_DLL1CR, .force1 = BIT(31) },
    { .off = HPSYS_RCC_DLL2CR, .force1 = BIT(31) },
    { .off = HPSYS_RCC_HRCCAL1, .force1 = BIT(31) },

    /*
     * HRCCAL2 reads zero, and that is load-bearing: it reports the two
     * counts the calibration compares. With both zero the first iteration
     * finds cnt_diff == 0, breaks out of the loop and returns HAL_OK.
     */
    { .off = HPSYS_RCC_HRCCAL2 },

    { .off = HPSYS_RCC_DBGCLKR },
    { .off = HPSYS_RCC_DBGR },
    { .off = HPSYS_RCC_DWCFGR },
    /* 0x48-0x78 are the secondary status/calibration registers. */
    { .off = 0x48 },                    /* SR1        */
    { .off = 0x4c },                    /* SR2        */
    { .off = 0x50 },                    /* RC10CAL1   */
    { .off = 0x54 },                    /* RC10CAL2   */
    { .off = 0x7c },                    /* TESTR      */
};

static const SifliRegDef sf32lb57x_lpsys_rcc_regs[] = {
    /*
     * RSTR1 carries RFC (bit 18), which HAL_RCC_ResetBluetoothRF() sets
     * itself and then polls, so plain storage already satisfies it. The
     * "while (!RSTR1)" loops in HAL_RCC_ResetLCPU() are the same story:
     * the HAL writes a nonzero value on the line before.
     */
    { .off = LPSYS_RCC_RSTR1 },
    { .off = LPSYS_RCC_ENR1 },
    { .off = LPSYS_RCC_ESR1, .writeonly = true,
      .alias = LPSYS_RCC_ENR1, .alias_set = ~0u },
    { .off = LPSYS_RCC_ECR1, .writeonly = true,
      .alias = LPSYS_RCC_ENR1, .alias_clear = ~0u },
    { .off = LPSYS_RCC_CSR },
    { .off = LPSYS_RCC_CFGR },
    { .off = LPSYS_RCC_DBGR },
};

/*
 * System configuration: boot mode, chip identity and assorted odds and ends.
 * Nothing here is polled; two registers have to report particular values, and
 * the rest is plain storage. 57x has no per-peripheral PINR block here: pin
 * routing lives in a separate PINMUX block on this series.
 */
static const SifliRegDef sf32lb57x_hpsys_cfg_regs[] = {
    /* BMR: BOOT_MODE (bit 0) reads 0, i.e. not a ROM boot. */
    { .off = HPSYS_CFG_BMR },

    /*
     * IDR -- SID[31:24], CID[23:16], PID[15:8], REVID[7:0]. The SID
     * identifies SiFli (0xc2); the SDK's font library rejects anything else.
     * 57x has no REVID assertion, but a real revision keeps the boot banner
     * truthful.
     */
    { .off = HPSYS_CFG_IDR, .reset = 0xc2000707, .readonly = ~0u },

    { .off = HPSYS_CFG_SWCR },
    { .off = HPSYS_CFG_SCR },
    { .off = HPSYS_CFG_SYSCR },
    { .off = HPSYS_CFG_RTC_TR },

    /*
     * RTC_DR: bit 31 is ERR, and drv_common.c is a bare
     *
     *     while (HAL_RTC_GetDate(...) == HAL_ERROR);
     *
     * so the error bit has to stay clear. Zero is the only safe answer.
     */
    { .off = HPSYS_CFG_RTC_DR },

    { .off = HPSYS_CFG_ULPMCR },
    { .off = HPSYS_CFG_DBGR },
    { .off = HPSYS_CFG_MDBGR },
    { .off = HPSYS_CFG_BISTCR },
    { .off = HPSYS_CFG_BISTR },
    { .off = HPSYS_CFG_ROMCR0 },
    { .off = HPSYS_CFG_ROMCR1 },
    { .off = HPSYS_CFG_LPIRQ },
    { .off = HPSYS_CFG_USBCR },
    { .off = HPSYS_CFG_SYS_RSVD },
    { .off = HPSYS_CFG_ANAU_CR },
    { .off = HPSYS_CFG_ANAU_RSVD },
    { .off = HPSYS_CFG_ANATR },
    { .off = HPSYS_CFG_CAU2_CR },
    { .off = HPSYS_CFG_CAU2_RSVD },
};

#define HPSYS_AON_GTIMR     0x2c

/* PMUC.CR, whose SEL_RTC bit decides the low-power clock. */
#define PMUC_CR             0x00

/*
 * PMUC.CR.SEL_RTC selects the 32 kHz crystal for the low-power clock.
 * HAL_PMU_LpCLockSelect() (bf0_hal_pmu_sf32lb57x.c:123) only writes
 * SEL_WDT, but the RTC's own enable and HAL_LXT_ENABLED() both go through
 * SEL_RTC (bf0_hal_rtc.h:628), and that is the selection HAL_GetTick()
 * divides by.
 */
#define PMUC_CR_SEL_RTC     BIT(1)

/*
 * GTIMR is a free-running up-counter with no control bits of its own, so its
 * rate is the only thing to get right -- and the rate is not fixed. It counts
 * whichever low-power clock is selected, and on this series HAL_GetTick()
 * picks its conversion from PMUC.CR.SEL_RTC (drv_common.c, via
 * HAL_LXT_ENABLED()): t * 1000 / 32768 on the crystal, t / 10 on the RC. A
 * counter running at one rate while the firmware divides by the other makes
 * every HAL timeout in the SDK wrong by the ratio.
 *
 * SEL_RTC is clear on reset, so a machine whose firmware never touches the
 * PMUC reports the RC rate. That is what the hardware does too.
 *
 * Ticks come from the virtual clock rather than a timer: the answer has to be
 * current at the instant of the read, and the alternative is 32768 timer
 * wake-ups a second to keep a register nobody polls.
 */
#define HPSYS_AON_GTIMR_LXT_HZ      32768
#define HPSYS_AON_GTIMR_RC10K_HZ    10000

static uint32_t sf32lb57x_gtimr_hz(SifliRegBankState *s)
{
    if (s->peer && (sifli_regbank_reg(s->peer, PMUC_CR) & PMUC_CR_SEL_RTC)) {
        return HPSYS_AON_GTIMR_LXT_HZ;
    }

    return HPSYS_AON_GTIMR_RC10K_HZ;
}

static void sf32lb57x_hpsys_aon_read(SifliRegBankState *s, uint32_t off,
                                     uint32_t *value)
{
    if (off == HPSYS_AON_GTIMR) {
        *value = muldiv64(qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL),
                          sf32lb57x_gtimr_hz(s), NANOSECONDS_PER_SECOND);
    }
}

/*
 * EFUSE. Only the path startup takes is needed: bsp_psram_init_info() reads
 * PKGID (bank 0, bit 228) to learn which PSRAM package is fitted. The read
 * polls SR.DONE and then reads BANK0_DATA0..7, so DONE has to be set and the
 * data registers have to exist; zeros mean package type 0, which is the
 * board's 8-bit PSRAM.
 */
static const SifliRegDef sf32lb57x_efusec_regs[] = {
    { .off = 0x00 },                    /* CR          */
    { .off = 0x04 },                    /* TCR         */
    { .off = 0x08, .force1 = BIT(0) },  /* SR: DONE    */
    { .off = 0x0c },                    /* RSVDR       */
    { .off = 0x10 }, { .off = 0x14 },   /* PGM_DATA0-1 */
    { .off = 0x18 }, { .off = 0x1c },   /* PGM_DATA2-3 */
    { .off = 0x20 }, { .off = 0x24 },   /* PGM_DATA4-5 */
    { .off = 0x28 }, { .off = 0x2c },   /* PGM_DATA6-7 */
    { .off = 0x30 }, { .off = 0x34 },   /* BANK0_DATA0-1 */
    { .off = 0x38 }, { .off = 0x3c },   /* BANK0_DATA2-3 */
    { .off = 0x40 }, { .off = 0x44 },   /* BANK0_DATA4-5 */
    { .off = 0x48 }, { .off = 0x4c },   /* BANK0_DATA6-7 */
};

/*
 * BT_MAC's RC calibration engine.
 *
 * Startup calibrates the RC oscillator before the console is up: it starts a
 * measurement through RCCAL_CTRL and spins on RCCAL_RESULT.RCCAL_DONE, so
 * without this the firmware never reaches main(). The result counts LP clock
 * cycles per 48 MHz count, and the low-power clock here is the ~10 kHz RC.
 */
#define BT_MAC_RCCAL_CTRL       0x114
#define BT_MAC_RCCAL_RESULT     0x118
#define BT_MAC_RCCAL_DONE       BIT(31)
#define BT_MAC_RCCAL_RC10K      10000

static void sf32lb57x_bt_mac_read(SifliRegBankState *s, uint32_t off,
                                  uint32_t *value)
{
    if (off == BT_MAC_RCCAL_RESULT) {
        *value = BT_MAC_RCCAL_DONE | BT_MAC_RCCAL_RC10K;
    }
}

static const SifliRegDef sf32lb57x_bt_mac_regs[] = {
    { .off = BT_MAC_RCCAL_CTRL },
    { .off = BT_MAC_RCCAL_RESULT },
};

/*
 * The always-on blocks hold the 48 MHz and 32 kHz clock controls and the
 * wake-up sources. Nothing here is polled except the clock-ready flags and
 * the activity status.
 *
 * This series drops the CR3 register 52x has at 0x0C, so ACR starts at 0x08
 * and everything after it is 4 bytes lower.
 */
static const SifliRegDef sf32lb57x_hpsys_aon_regs[] = {
    { .off = 0x00 },                    /* PMR  */
    { .off = 0x04 },                    /* CR   */

    /*
     * ACR: HRC48_RDY (30) and HXT48_RDY (31). bf0_hal_hpaon.c waits on each
     * after starting the corresponding oscillator, and the HXT48 one is on
     * the boot path of every board.
     */
    { .off = 0x08, .force1 = BIT(30) | BIT(31) },

    { .off = 0x0c },                    /* LSCR */
    { .off = 0x10 },                    /* DSCR */
    { .off = 0x14 },                    /* SBCR */
    { .off = 0x18 },                    /* WER  */
    { .off = 0x1c },                    /* WSR  */
    /* WCR clears WSR: HAL_PMU_CheckBootMode() reads one, writes the other. */
    { .off = 0x20, .writeonly = true,
      .alias = 0x1c, .alias_clear = ~0u },

    /*
     * ISSR: HP_ACTIVE (4) and LP_ACTIVE (5). Both are reported set -- this
     * model has no second core that could be genuinely inactive.
     */
    { .off = 0x24, .force1 = BIT(4) | BIT(5) },

    { .off = 0x28 },                    /* ANACR */
    /* GTIMR: free-running, so its value comes from the read hook. */
    { .off = HPSYS_AON_GTIMR },
    { .off = 0x30 },                    /* RESERVE0 */
    { .off = 0x34 },                    /* RESERVE1 */
};

static const SifliRegDef sf32lb57x_lpsys_aon_regs[] = {
    { .off = 0x00 },                    /* PMR  */
    { .off = 0x04 },                    /* CR   */

    /* ACR, as in HPSYS_AON. */
    { .off = 0x08, .force1 = BIT(30) | BIT(31) },

    { .off = 0x0c },                    /* LSCR     */
    { .off = 0x10 },                    /* DSCR     */
    { .off = 0x14 },                    /* SBCR     */
    { .off = 0x18 },                    /* WER      */
    { .off = 0x1c },                    /* WSR      */
    /* WCR clears WSR, as in HPSYS_AON. */
    { .off = 0x20, .writeonly = true,
      .alias = 0x1c, .alias_clear = ~0u },

    /* ISSR: both active bits set, as in HPSYS_AON. */
    { .off = 0x24, .force1 = BIT(4) | BIT(5) },

    { .off = 0x28 },                    /* TARGET   */
    { .off = 0x2c },                    /* ACTUAL   */
    { .off = 0x30 },                    /* PRE_WKUP */
    { .off = 0x34 },                    /* SLP_CFG  */

    /*
     * SLP_CTRL: SLEEP_STATUS (4) reads clear, so the "if we are asleep, ask
     * to wake up and wait" branch in bf0_hal_rcc.c is never entered.
     */
    { .off = 0x38, .force0 = BIT(4) },

    { .off = 0x3c },                    /* ANACR    */
    /*
     * GTIMR, the LCPU's twin of the HPSYS one. Left as storage: only the LCPU
     * build reaches it, and this machine runs the HCPU firmware.
     */
    { .off = 0x40 },
    { .off = 0x44 },                    /* RESERVE0 */
    { .off = 0x48 },                    /* RESERVE1 */
    /* 0x4c-0xfc are reserved. */
    { .off = 0x100 },                   /* SPR */
    { .off = 0x104 },                   /* PCR */
};

/*
 * The power management controller.
 *
 * Only two status bits are forced, and the 52x table's other four are not,
 * because nothing on this series polls them: the HAL's PMUC wait loops are
 * HAL_PMU_LXTReady() and HAL_PMU_RC32KReady() (bf0_hal_pmu.c:464, :520), and
 * the regulator, buck and switch ready bits are never read.
 * HAL_PMU_RC32KReady() itself is compiled out for 56x/58x but is live here,
 * which is why LRC32_CR keeps its RDY bit; the 52x-only low-level helper that
 * waits on LRC10_CR does not exist for this series.
 */
static const SifliRegDef sf32lb57x_pmuc_regs[] = {
    { .off = 0x00 },                    /* CR  -- SEL_WDT/SEL_RTC; see above */
    { .off = 0x04 },                    /* WER */
    { .off = 0x08 },                    /* WSR */
    /* WCR clears WSR, as in the AON blocks. */
    { .off = 0x0c, .writeonly = true,
      .alias = 0x08, .alias_clear = ~0u },

    { .off = 0x10 },                    /* VRTC_CR  */
    { .off = 0x14 },                    /* VRET_CR  */
    { .off = 0x18 },                    /* LRC10_CR */
    { .off = 0x1c, .force1 = BIT(31) },    /* LRC32_CR: RDY */
    { .off = 0x20, .force1 = BIT(31) },    /* LXT_CR: RDY   */
    { .off = 0x24 },                    /* AON_BG   */
    { .off = 0x28 },                    /* AON_LDO  */
    { .off = 0x2c },                    /* BUCK_CR1 */
    { .off = 0x30 },                    /* BUCK_CR2 */
    { .off = 0x34 },                    /* BUCK_CR3 */
    { .off = 0x38 },                    /* CHG_CR1  */
    { .off = 0x3c },                    /* CHG_CR2  */
    { .off = 0x40 },                    /* CHG_CR3  */
    { .off = 0x44 },                    /* CHG_CR4  */
    { .off = 0x48 },                    /* CHG_CR5  */
    { .off = 0x4c },                    /* CHG_SR   */
    { .off = 0x50 },                    /* HPSYS_LDO */
    { .off = 0x54 },                    /* LPSYS_LDO */
    { .off = 0x58 },                    /* HPSYS_SWR */
    { .off = 0x5c },                    /* LPSYS_SWR */
    { .off = 0x60 },                    /* PERI_LDO */
    { .off = 0x64 },                    /* PMU_TR   */
    { .off = 0x68 },                    /* PMU_RSVD */
    { .off = 0x6c },                    /* HXT_CR1  */
    { .off = 0x70 },                    /* HXT_CR2  */
    { .off = 0x74 },                    /* HXT_CR3  */
    { .off = 0x78 },                    /* HRC_CR1  */
    { .off = 0x7c },                    /* HRC_CR2  */
    { .off = 0x80 },                    /* CAU_BGR  */
    { .off = 0x84 },                    /* CAU_TR   */
    { .off = 0x88 },                    /* CAU_RSVD */
    { .off = 0x8c },                    /* PWRKEY_CNT */
    { .off = 0x90 },                    /* HPSYS_VOUT */
    { .off = 0x94 },                    /* LPSYS_VOUT */
    { .off = 0x98 },                    /* BUCK_VOUT  */
    { .off = 0x9c },                    /* WKUP_MODE  */
    { .off = 0xa0 },                    /* WKUP_CNT   */
};

#define PMUC_SIZE   0xa4

/*
 * The real-time clock.
 *
 * Everything the HAL waits on here is in ISR, and the wait is the same shape
 * as on 52x: write a control bit, then spin until the matching flag appears.
 * The bit positions are identical across the series, so the mask below is the
 * same one sf32lb52x-periph.c uses -- but it was re-checked against this
 * series' rtc.h rather than copied, because a flag that moved would turn
 * into a hang rather than a wrong answer.
 *
 *   ALRMWF (0)  alarm write ok          -- bf0_hal_rtc.c:588, :635
 *   ALRMF  (1)  alarm matched           -- :750
 *   WUTWF  (2)  wakeup timer write ok   -- :164, :1093
 *   RSF    (7)  registers synchronised  -- :810
 *   INITS  (8)  shadow registers loaded
 *   INITF  (9)  init mode entered       -- :1009  <- the first one reached
 *
 * SHPF (6) is the opposite: "a shift is pending", waited on to clear.
 */
static const SifliRegDef sf32lb57x_rtc_regs[] = {
    { .off = RTC_TR },
    { .off = RTC_DR },
    /*
     * CR. Plain storage: this series keeps the low-power RTC clock selection
     * in PMUC.CR.SEL_RTC, and bit 1 here is WUCKSEL, which nothing waits on.
     */
    { .off = RTC_CR },

    { .off = RTC_ISR,
      .force1 = BIT(0) | BIT(1) | BIT(2) | BIT(7) | BIT(8) | BIT(9),
      .force0 = BIT(6) },

    { .off = RTC_PSCLR },
    { .off = RTC_WUTR },
    { .off = RTC_ALRMTR },
    { .off = RTC_ALRMDR },
    { .off = RTC_SHIFTR },
    { .off = RTC_TSTR },
    { .off = RTC_TSDR },
    { .off = RTC_OR },

    /* Backup registers, reachable as HAL_Get_backup()/HAL_Set_backup(). */
    { .off = RTC_BKP0R },  { .off = RTC_BKP0R + 0x04 },
    { .off = RTC_BKP0R + 0x08 }, { .off = RTC_BKP0R + 0x0c },
    { .off = RTC_BKP0R + 0x10 }, { .off = RTC_BKP0R + 0x14 },
    { .off = RTC_BKP0R + 0x18 }, { .off = RTC_BKP0R + 0x1c },
    { .off = RTC_BKP0R + 0x20 }, { .off = RTC_BKP0R + 0x24 },
};

/*
 * MPI1-3, the QSPI/PSRAM/flash controllers.
 *
 * These are behavioural hardware: they drive a serial protocol to a flash or
 * PSRAM chip and report progress through a status register. None of that is
 * implemented here. What the table does is make the handshakes the firmware
 * waits on resolve at once:
 *
 *   SR.TCF    (bit 0)   transfer complete -- HAL_FLASH_IS_CMD_DONE()
 *   SR.SMF    (bit 3)   status match      -- HAL_FLASH_STATUS_MATCH()
 *   SR.BUSY   (bit 31)  never busy
 *
 * The command and data registers are plain storage: a command written to
 * CMDR1 reads back but does nothing.
 *
 * DR has to read zero: several of the HAL's program/erase paths poll it as a
 * busy flag -- `busy = HAL_FLASH_READ32(handle); while (busy & 0x1);` -- and a
 * DR that read back with bit 0 set would spin forever. Zero is also its reset
 * value.
 */
static const SifliRegDef sf32lb57x_mpi_regs[] = {
    { .off = 0x00 },                    /* CR     */
    { .off = 0x04 },                    /* DR     -- must read 0; see above */
    { .off = 0x08 },                    /* DCR    */
    { .off = 0x0c },                    /* PSCLR  */

    { .off = 0x10, .force1 = BIT(0) | BIT(3), .force0 = BIT(31) },   /* SR */

    /*
     * SCR clears SR, and the two registers' bit positions line up exactly
     * (SCR.TCFC is bit 0 just as SR.TCF is), so the generic alias does the
     * job: HAL_FLASH_CLR_CMD_DONE() writes the flag it just read.
     */
    { .off = 0x14, .writeonly = true,
      .alias = 0x10, .alias_clear = ~0u },
    { .off = 0x18 },                    /* CMDR1  */
    { .off = 0x1c },                    /* AR1    */
    { .off = 0x20 },                    /* ABR1   */
    { .off = 0x24 },                    /* DLR1   */
    { .off = 0x28 },                    /* CCR1   */
    { .off = 0x2c },                    /* CMDR2  */
    { .off = 0x30 },                    /* AR2    */
    { .off = 0x34 },                    /* ABR2   */
    { .off = 0x38 },                    /* DLR2   */
    { .off = 0x3c },                    /* CCR2   */
    { .off = 0x40 },                    /* HCMDR  */
    { .off = 0x44 },                    /* HRABR  */
    { .off = 0x48 },                    /* HRCCR  */
    { .off = 0x4c },                    /* HWABR  */
    { .off = 0x50 },                    /* HWCCR  */
    { .off = 0x54 },                    /* FIFOCR */
    { .off = 0x58 },                    /* MISCR  */
    { .off = 0x5c },                    /* CALCR  */
    { .off = 0x60 },                    /* CALRR  */
    { .off = 0x64 },                    /* CTRSAR */
    { .off = 0x68 },                    /* CTREAR */
    { .off = 0x6c },                    /* NONCEA */
    { .off = 0x70 },                    /* NONCEB */
    { .off = 0x74 },                    /* AASAR  */
    { .off = 0x78 },                    /* AAEAR  */
    { .off = 0x7c },                    /* AAOAR  */
    { .off = 0x80 },                    /* CIR    */
    { .off = 0x84 },                    /* SMR    */
    { .off = 0x88 },                    /* SMKR   */
    { .off = 0x8c },                    /* TIMR   */
    { .off = 0x90 },                    /* WDTR   */
    { .off = 0x94 },                    /* CR2    */
    { .off = 0x98 },                    /* DCR2   */
    { .off = 0x9c },                    /* CTRSAR2 */
    { .off = 0xa0 },                    /* CTREAR2 */
    { .off = 0xa4 },                    /* NONCEA2 */
    { .off = 0xa8 },                    /* NONCEB2 */
    { .off = 0xac },                    /* DBGR    */
};

#define MPI_SIZE    0xb0

/*
 * OPSRAM delay calibration. HAL_MPI_OPSRAM_CAL_DELAY() sweeps MISCR.SCKDLY
 * from 0 up looking for CALRR.CSMP to go 0 and then 1; the transition is the
 * delay it wants, and without one the PSRAM init asserts. Report a match
 * either side of a midpoint, which makes the sweep settle in a few reads.
 */
#define MPI_MISCR_SCKDLY_Pos    8
#define MPI_MISCR_SCKDLY_Msk    (0xffu << MPI_MISCR_SCKDLY_Pos)
#define MPI_CALRR_CSMP          BIT(16)
#define MPI_CAL_DELAY_MID       64

static void sf32lb57x_mpi_read(SifliRegBankState *s, uint32_t off,
                               uint32_t *value)
{
    if (off == 0x60) {      /* CALRR */
        uint32_t dly = (sifli_regbank_reg(s, 0x58) & MPI_MISCR_SCKDLY_Msk)
                       >> MPI_MISCR_SCKDLY_Pos;

        *value = dly >= MPI_CAL_DELAY_MID ? MPI_CALRR_CSMP : 0;
    }
}

/*
 * AUDPRC, the audio processor.
 *
 * Only the DAC path configuration is stored, because only that is where this
 * series' HAL would wait -- and it does not: the
 *
 *     while (!(DAC_PATH_CFG1 & SRC_CH_CLR_DONE));
 *
 * at bf0_hal_audprc.c:563 is guarded by #ifdef on the field, and this
 * series' DAC_PATH_CFG1 has no such field. The registers below are listed as
 * plain storage so that a board which does configure the DAC path does not
 * fill the log with unmodelled-access reports; they are not an emulation of
 * the processor.
 */
static const SifliRegDef sf32lb57x_audprc_regs[] = {
    { .off = 0x50 },                    /* TX_OUT_CH0_CFG   */
    { .off = 0x54 },                    /* TX_OUT_CH0_ENTRY */
    { .off = 0x58 },                    /* TX_OUT_CH1_CFG   */
    { .off = 0x5c },                    /* TX_OUT_CH1_ENTRY */
    { .off = 0x60 },                    /* DAC_PATH_CFG0    */
    { .off = 0x64 },                    /* DAC_PATH_CFG1    */
    { .off = 0x68 },                    /* DAC_PATH_CFG2    */
    { .off = 0x6c },                    /* DAC_PATH_CFG3    */
    { .off = 0x70 },                    /* ADC_PATH_CFG0    */
};

#define AUDPRC_SIZE 0x400

/*
 * AUDCODEC, the audio codec's analogue side.
 *
 * The driver calibrates the codec PLL at start-up, and that is a search loop
 * rather than a single wait:
 *
 *     PLL_CAL_CFG |= EN;
 *     while (!(PLL_CAL_CFG & DONE));
 *     pll_cnt = PLL_CAL_RESULT >> PLL_CNT_Pos;
 *     ... adjust FC_VCO and try again ...
 *
 * Only DONE has to be invented. The search around it terminates on its own:
 * it halves its step each pass (8, 4, 2, 1, then zero), so it is bounded at
 * four iterations however wrong the counts it reads back are.
 */
static const SifliRegDef sf32lb57x_audcodec_regs[] = {
    { .off = 0x84 },                    /* PLL_CFG0: FC_VCO */
    { .off = 0x88 },                    /* PLL_CFG1 */
    { .off = 0x8c },                    /* PLL_CFG2 */

    { .off = 0xa4, .force1 = BIT(1) },     /* PLL_CAL_CFG: DONE */

    { .off = 0xa8 },                    /* PLL_CAL_RESULT */
};

#define AUDCODEC_SIZE   0x400

static const SifliRegBankDef sf32lb57x_banks[] = {
    {
        .name = "sf32lb57x.hpsys_rcc",
        .size = 0x80,
        .regs = sf32lb57x_hpsys_rcc_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_hpsys_rcc_regs),
        .write_hook = sf32lb57x_hpsys_rcc_write,
    },
    {
        .name = "sf32lb57x.lpsys_rcc",
        .size = LPSYS_RCC_SIZE,
        .regs = sf32lb57x_lpsys_rcc_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_lpsys_rcc_regs),
    },
    {
        .name = "sf32lb57x.hpsys_cfg",
        .size = HPSYS_CFG_SIZE,
        .regs = sf32lb57x_hpsys_cfg_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_hpsys_cfg_regs),
    },
    {
        .name = "sf32lb57x.hpsys_aon",
        .size = 0x38,
        .regs = sf32lb57x_hpsys_aon_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_hpsys_aon_regs),
        .read_hook = sf32lb57x_hpsys_aon_read,
    },
    {
        .name = "sf32lb57x.lpsys_aon",
        .size = 0x108,
        .regs = sf32lb57x_lpsys_aon_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_lpsys_aon_regs),
    },
    {
        .name = "sf32lb57x.pmuc",
        .size = PMUC_SIZE,
        .regs = sf32lb57x_pmuc_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_pmuc_regs),
    },
    {
        .name = "sf32lb57x.rtc",
        .size = RTC_SIZE,
        .regs = sf32lb57x_rtc_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_rtc_regs),
    },
    {
        .name = "sf32lb57x.mpi1",
        .size = MPI_SIZE,
        .regs = sf32lb57x_mpi_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_mpi_regs),
        .read_hook = sf32lb57x_mpi_read,
    },
    {
        .name = "sf32lb57x.mpi2",
        .size = MPI_SIZE,
        .regs = sf32lb57x_mpi_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_mpi_regs),
        .read_hook = sf32lb57x_mpi_read,
    },
    {
        .name = "sf32lb57x.mpi3",
        .size = MPI_SIZE,
        .regs = sf32lb57x_mpi_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_mpi_regs),
        .read_hook = sf32lb57x_mpi_read,
    },
    {
        .name = "sf32lb57x.audprc",
        .size = AUDPRC_SIZE,
        .regs = sf32lb57x_audprc_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_audprc_regs),
    },
    {
        .name = "sf32lb57x.audcodec",
        .size = AUDCODEC_SIZE,
        .regs = sf32lb57x_audcodec_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_audcodec_regs),
    },
    {
        .name = "sf32lb57x.bt_mac",
        .size = 0x1000,
        .regs = sf32lb57x_bt_mac_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_bt_mac_regs),
        .read_hook = sf32lb57x_bt_mac_read,
    },
    {
        .name = "sf32lb57x.efusec",
        .size = 0x100,
        .regs = sf32lb57x_efusec_regs,
        .nregs = ARRAY_SIZE(sf32lb57x_efusec_regs),
    },
};

/*
 * Where the machine should put them. The bank is looked up by name from
 * sf32lb57x_banks above, so the order here is only for readability.
 */
const Sf32lb57xRegBank sf32lb57x_reg_banks[] = {
    { .bank = "sf32lb57x.hpsys_rcc", .base = SF32LB57X_HPSYS_RCC_BASE },
    { .bank = "sf32lb57x.lpsys_rcc", .base = SF32LB57X_LPSYS_RCC_BASE },
    { .bank = "sf32lb57x.hpsys_cfg", .base = SF32LB57X_HPSYS_CFG_BASE },
    { .bank = "sf32lb57x.hpsys_aon", .base = SF32LB57X_HPSYS_AON_BASE },
    { .bank = "sf32lb57x.lpsys_aon", .base = SF32LB57X_LPSYS_AON_BASE },
    { .bank = "sf32lb57x.pmuc",      .base = SF32LB57X_PMUC_BASE },
    { .bank = "sf32lb57x.rtc",       .base = SF32LB57X_RTC_BASE },
    { .bank = "sf32lb57x.mpi1",      .base = SF32LB57X_MPI1_BASE },
    { .bank = "sf32lb57x.mpi2",      .base = SF32LB57X_MPI2_BASE },
    { .bank = "sf32lb57x.mpi3",      .base = SF32LB57X_MPI3_BASE },
    { .bank = "sf32lb57x.audprc",    .base = SF32LB57X_AUDPRC_BASE },
    { .bank = "sf32lb57x.audcodec",  .base = SF32LB57X_AUDCODEC_BASE },
    { .bank = "sf32lb57x.bt_mac",    .base = SF32LB57X_BT_MAC_BASE },
    { .bank = "sf32lb57x.efusec",    .base = SF32LB57X_EFUSEC_BASE },
};

const unsigned sf32lb57x_num_reg_banks = ARRAY_SIZE(sf32lb57x_reg_banks);

/*
 * Both DMA controllers are modelled. The HAL allocates channels by taking the
 * first free one and may move a request between them, so all eight channels
 * of each are live; see the CSELR note in hw/dma/sifli-dma.c.
 */
const Sf32lb57xDma sf32lb57x_dmas[] = {
    {
        .id = SF32LB57X_DMA_1,
        .base = SF32LB57X_DMAC1_BASE,
        .irq = SF32LB57X_IRQ_DMAC1_CH1,
    }, {
        .id = SF32LB57X_DMA_2,
        .base = SF32LB57X_DMAC2_BASE,
        .irq = SF32LB57X_IRQ_DMAC2_CH1,
    },
};

const unsigned sf32lb57x_num_dmas = ARRAY_SIZE(sf32lb57x_dmas);

/*
 * All five USARTs are modelled. Only the first is wired to a chardev by the
 * machine; the rest exist so that firmware probing them does not hang.
 */
const Sf32lb57xUsart sf32lb57x_usarts[] = {
    {
        .base = SF32LB57X_USART1_BASE,
        .irq = SF32LB57X_IRQ_USART1,
        .dma_ctrl = SF32LB57X_DMA_1,
        .dma_rx_req = SF32LB57X_REQ_USART1_RX,
    }, {
        .base = SF32LB57X_USART2_BASE,
        .irq = SF32LB57X_IRQ_USART2,
        .dma_ctrl = SF32LB57X_DMA_1,
        .dma_rx_req = SF32LB57X_REQ_USART2_RX,
    }, {
        .base = SF32LB57X_USART3_BASE,
        .irq = SF32LB57X_IRQ_USART3,
        .dma_ctrl = SF32LB57X_DMA_1,
        .dma_rx_req = SF32LB57X_REQ_USART3_RX,
    }, {
        .base = SF32LB57X_USART4_BASE,
        .irq = SF32LB57X_IRQ_USART4,
        .dma_ctrl = SF32LB57X_DMA_2,
        .dma_rx_req = SF32LB57X_REQ_USART4_RX,
    }, {
        .base = SF32LB57X_USART5_BASE,
        .irq = SF32LB57X_IRQ_USART5,
        .dma_ctrl = SF32LB57X_DMA_2,
        .dma_rx_req = SF32LB57X_REQ_USART5_RX,
    },
};

const unsigned sf32lb57x_num_usarts = ARRAY_SIZE(sf32lb57x_usarts);

/*
 * All four I2C controllers. I2C4's interrupt line is numbered below I2C3's,
 * which is why the table carries the number rather than deriving it.
 */
const Sf32lb57xI2c sf32lb57x_i2cs[] = {
    {
        .base = SF32LB57X_I2C1_BASE,
        .irq = SF32LB57X_IRQ_I2C1,
    }, {
        .base = SF32LB57X_I2C2_BASE,
        .irq = SF32LB57X_IRQ_I2C2,
    }, {
        .base = SF32LB57X_I2C3_BASE,
        .irq = SF32LB57X_IRQ_I2C3,
    }, {
        .base = SF32LB57X_I2C4_BASE,
        .irq = SF32LB57X_IRQ_I2C4,
    },
};

const unsigned sf32lb57x_num_i2cs = ARRAY_SIZE(sf32lb57x_i2cs);

static void sf32lb57x_periph_register_types(void)
{
    unsigned i;

    for (i = 0; i < ARRAY_SIZE(sf32lb57x_banks); i++) {
        sifli_regbank_register(&sf32lb57x_banks[i]);
    }
}

type_init(sf32lb57x_periph_register_types)
