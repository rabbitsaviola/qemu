/*
 * SiFli SF32LB56x peripheral tables
 *
 * The register maps for the configuration blocks -- RCC, AON, PMUC, RTC -- and
 * the list of instances the machine wires up. The layouts come from the SDK:
 *
 *   drivers/cmsis/sf32lb56x/hpsys_rcc.h
 *   drivers/cmsis/sf32lb56x/lpsys_rcc.h
 *   drivers/cmsis/sf32lb56x/hpsys_cfg.h
 *   drivers/cmsis/sf32lb56x/hpsys_aon.h
 *   drivers/cmsis/sf32lb56x/lpsys_aon.h
 *   drivers/cmsis/sf32lb56x/pmuc.h
 *   drivers/cmsis/sf32lb56x/rtc.h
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
 * Two things here are not a matter of copying sf32lb52x-periph.c and renaming:
 * the offsets, which move because 56x drops the RCC's set/clear aliases and
 * both AON blocks' CR3, and the clock model, because the two registers 52x
 * derives its tick clock from do not exist on this series. Both are called out
 * where they bite.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "hw/arm/sf32lb56x.h"
#include "hw/misc/sifli-regbank.h"
#include "qemu/bitops.h"
#include "qemu/host-utils.h"
#include "qemu/module.h"
#include "qemu/timer.h"

/*
 * HPSYS_RCC register offsets.
 *
 * No ESR1/ESR2/ECR1/ECR2 on this series: the HAL writes ENR1/ENR2 directly
 * (bf0_hal_rcc.c compares against SF32LB52X to pick a path), so the enable
 * set/clear aliases the 52x table declares have nothing to alias. Everything
 * from CSR on therefore sits 0x10 lower than it does on 52x.
 */
enum {
    HPSYS_RCC_RSTR1     = 0x00,
    HPSYS_RCC_RSTR2     = 0x04,
    HPSYS_RCC_ENR1      = 0x08,
    HPSYS_RCC_ENR2      = 0x0c,
    HPSYS_RCC_CSR       = 0x10,
    HPSYS_RCC_CFGR      = 0x14,
    HPSYS_RCC_USBCR     = 0x18,
    HPSYS_RCC_DLL1CR    = 0x1c,
    HPSYS_RCC_DLL2CR    = 0x20,
    HPSYS_RCC_DLL3CR    = 0x24,
    HPSYS_RCC_HRCCAL1   = 0x28,
    HPSYS_RCC_HRCCAL2   = 0x2c,
    HPSYS_RCC_DBGCLKR   = 0x30,
    HPSYS_RCC_DBGR      = 0x34,
    HPSYS_RCC_DWCFGR    = 0x38,
};

#define HPSYS_RCC_SIZE      0x3c

/* HPSYS_RCC bit fields the clock calculation needs */
#define HPSYS_RCC_DLL1CR_EN         BIT(0)
#define HPSYS_RCC_DLL1CR_STG_POS    2
#define HPSYS_RCC_DLL1CR_STG_MSK    (0xfUL << HPSYS_RCC_DLL1CR_STG_POS)

/*
 * What CSR.SEL_SYS can select. Only DLL1 changes what
 * HAL_RCC_GetSysCLKFreq() returns: every other value falls through to the
 * hard-coded 48 MHz at bf0_hal_rcc.c:1572, including the ones that name a
 * real oscillator.
 */
#define HPSYS_RCC_CSR_SEL_SYS_MSK   3
#define SF32LB56X_RCC_SYSCLK_DLL1   3

/* DLL step, from bf0_hal_rcc.c:20-26: freq = stg * step + min. */
#define SF32LB56X_DLL_STEP_FRQ      24000000

/* HPSYS_CFG register offsets */
enum {
    HPSYS_CFG_BMR       = 0x00,
    HPSYS_CFG_IDR       = 0x04,
    HPSYS_CFG_SCR       = 0x08,
    HPSYS_CFG_USBCR     = 0x0c,
    HPSYS_CFG_MCR       = 0x10,
    HPSYS_CFG_ULPMCR    = 0x14,
    HPSYS_CFG_RTC_TR    = 0x18,
    HPSYS_CFG_RTC_DR    = 0x1c,
    HPSYS_CFG_DBGR      = 0x20,
    HPSYS_CFG_CAU2_CR   = 0x24,
    HPSYS_CFG_BISTCR    = 0x30,
    HPSYS_CFG_BISTR     = 0x34,
    HPSYS_CFG_LPIRQ     = 0x3c,
    HPSYS_CFG_PATCH1    = 0x40,
    HPSYS_CFG_PATCH2    = 0x44,
    HPSYS_CFG_PATCH3    = 0x48,
    HPSYS_CFG_ROMCR0    = 0x4c,
    HPSYS_CFG_ROMCR1    = 0x50,
    HPSYS_CFG_ROMCR2    = 0x54,
    HPSYS_CFG_ROMCR3    = 0x58,
    HPSYS_CFG_SYSCR     = 0x5c,
    HPSYS_CFG_I2C1_PINR = 0x60,
    HPSYS_CFG_I2C2_PINR = 0x64,
    HPSYS_CFG_I2C3_PINR = 0x68,
    HPSYS_CFG_I2C4_PINR = 0x6c,
    HPSYS_CFG_USART1_PINR = 0x70,
    HPSYS_CFG_USART2_PINR = 0x74,
    HPSYS_CFG_USART3_PINR = 0x78,
    HPSYS_CFG_GPTIM1_PINR = 0x7c,
    HPSYS_CFG_GPTIM2_PINR = 0x80,
    HPSYS_CFG_ETR_PINR  = 0x84,
    HPSYS_CFG_LPTIM1_PINR = 0x88,
};

#define HPSYS_CFG_SIZE      0x8c

/*
 * RTC register offsets. The first twelve are where 52x has them; the tail is
 * longer, the part carrying 32 backup registers to 52x's ten.
 */
enum {
    RTC_TR      = 0x00,
    RTC_DR      = 0x04,
    RTC_CR      = 0x08,
    RTC_ISR     = 0x0c,
    RTC_PSCLR   = 0x10,
    RTC_WUTR    = 0x14,
    RTC_ALRMTR  = 0x18,
    RTC_ALRMDR  = 0x1c,
    RTC_SHIFTR  = 0x20,
    RTC_TSTR    = 0x24,
    RTC_TSDR    = 0x28,
    RTC_OR      = 0x2c,
    RTC_BKP0R   = 0x30,
    RTC_BKP31R  = 0xac,
    RTC_PBRCR   = 0xb0,
    RTC_PBR0R   = 0xb4,
    RTC_PBR1R   = 0xb8,
    RTC_PBR2R   = 0xbc,
    RTC_PBR3R   = 0xc0,
    RTC_PAWKUP  = 0xc4,
    RTC_PBWKUP  = 0xc8,
};

#define RTC_SIZE    0xcc

/*
 * LPSYS_RCC register offsets. No ESR1/ECR1 here either, and the bank has a
 * second reset and enable register that 52x's does not.
 */
enum {
    LPSYS_RCC_RSTR1     = 0x00,
    LPSYS_RCC_RSTR2     = 0x04,
    LPSYS_RCC_ENR1      = 0x08,
    LPSYS_RCC_ENR2      = 0x0c,
    LPSYS_RCC_CSR       = 0x10,
    LPSYS_RCC_CFGR      = 0x14,
    LPSYS_RCC_HRC1M_CAL1 = 0x18,
    LPSYS_RCC_HRC1M_CAL2 = 0x1c,
    LPSYS_RCC_DBGR      = 0x20,
};

#define LPSYS_RCC_SIZE      0x24

/*
 * The system clock, warped to whatever the firmware would compute for itself.
 *
 * This mirrors HAL_RCC_GetSysCLKFreq() (bf0_hal_rcc.c:1570) followed by
 * HAL_RCC_GetHCLKFreq() (:1586): 48 MHz unless CSR.SEL_SYS selects DLL1, and
 * when it does, the DLL1 stage register gives stg * 24 MHz + 24 MHz; then
 * divide by CFGR.HDIV, where zero counts as one and the field is used as a
 * plain divisor rather than a shift.
 *
 * It matters because the firmware's millisecond comes from SystemCoreClock,
 * which it derives from these same registers -- and its start-up
 * (HAL_RCC_HCPU_ConfigHCLK, :2906) finishes by selecting DLL1 at 240 MHz. A
 * machine clock left at its reset 48 MHz would make every delay in the
 * firmware five times too long. That function asserts on any frequency but
 * 240, 288 or 312 MHz, so those are the three the model has to be able to
 * report.
 *
 * The rates go out with clock_update_hz(), not clock_set_hz(). The latter only
 * caches the value on the clock object and leaves every consumer holding the
 * old one -- clock_set_source() copies a rate when a clock is *connected*, but
 * nothing after that, so a clock tuned at run time needs the explicit
 * clock_propagate() that clock_update_hz() does for it. Getting this wrong is
 * silent: SysTick keeps counting at whatever rate it was connected with.
 *
 * There is no tick clock to update here, which is the one structural
 * difference from the 52x model. 56x has no CSR.SEL_TICK and no CFGR.TICKDIV
 * -- neither field exists in its hpsys_rcc.h -- so the 52x calculation cannot
 * be transcribed. The firmware's HP tick comes from the LP domain instead
 * (HAL_LPTIM_GetFreq() / 2, drv_common.c:126), nothing in the HAL writes
 * RCC_CSR.SEL_LPTIM, and so the machine sets that clock once and it stays put.
 */
static void sf32lb56x_rcc_update_clocks(SifliRegBankState *s)
{
    uint32_t csr, cfgr, dll1cr, div, hz;

    if (!s->clk) {
        return;
    }

    csr = sifli_regbank_reg(s, HPSYS_RCC_CSR);
    cfgr = sifli_regbank_reg(s, HPSYS_RCC_CFGR);
    dll1cr = sifli_regbank_reg(s, HPSYS_RCC_DLL1CR);

    if ((csr & HPSYS_RCC_CSR_SEL_SYS_MSK) == SF32LB56X_RCC_SYSCLK_DLL1) {
        if (!(dll1cr & HPSYS_RCC_DLL1CR_EN)) {
            /*
             * DLL1 selected but not running. The firmware would read zero
             * here too; leaving the clock where it was is better than
             * driving SysTick to a standstill.
             */
            return;
        }
        hz = (((dll1cr & HPSYS_RCC_DLL1CR_STG_MSK)
               >> HPSYS_RCC_DLL1CR_STG_POS) + 1) * SF32LB56X_DLL_STEP_FRQ;
    } else {
        hz = SF32LB56X_HXT48_FRQ;
    }

    div = cfgr & 0xff;
    if (div == 0) {
        div = 1;
    }
    clock_update_hz(s->clk, hz / div);
}

/*
 * The three registers the system clock is derived from are stored here rather
 * than by the table, so that the new rate goes out in the same step and a
 * change to any one of them re-evaluates the whole calculation.
 *
 * Note the two registers 52x also hooks here are absent: CFGR.TICKDIV and
 * CSR.SEL_TICK do not exist on this series, so a write to CFGR only matters
 * through HDIV.
 */
static bool sf32lb56x_hpsys_rcc_write(SifliRegBankState *s, uint32_t off,
                                      uint32_t value)
{
    switch (off) {
    case HPSYS_RCC_CSR:
    case HPSYS_RCC_CFGR:
    case HPSYS_RCC_DLL1CR:
        sifli_regbank_set_reg(s, off, value);
        sf32lb56x_rcc_update_clocks(s);
        return true;

    default:
        return false;
    }
}

/*
 * HPSYS_RCC.
 *
 * The three DLL control registers each have a READY bit at 31 that
 * bf0_hal_rcc.c:1424 spins on after enabling one:
 *
 *     wr = value; while (!(*cr & HPSYS_RCC_DLL1CR_READY));
 *
 * The board brings up all three (DLL1 at 240 MHz, DLL2 at 288, DLL3 at 120),
 * so all three have to answer.
 *
 * HRCCAL1's CAL_DONE (bit 31) is the other one, waited on by
 * HAL_RCC_CalibrateRC48 (bf0_hal_rcc.c:2434). That wait sits in the
 * 55x/56x/58x branch; 52x calibrates through a different path, which is why
 * the two tables force the same bit for different reasons.
 *
 * RSTR1 and RSTR2 are deliberately plain read/write with no force and no
 * alias. HAL_RCC_Reset_DMAC2_and_MPI5 (bf0_hal_rcc.c:2589) is compiled only
 * for this series and reads:
 *
 *     RSTR1 = LPSYS_RCC_RSTR1_DMAC2;
 *     while (!RSTR1)
 *         RSTR1 &= ~LPSYS_RCC_RSTR1_DMAC2;      <- the body clears the bit
 *
 * so a register that read back zero, or one made write-one-to-clear, would
 * spin forever. The same shape appears for RSTR2 at :2593.
 */
static const SifliRegDef sf32lb56x_hpsys_rcc_regs[] = {
    { .off = HPSYS_RCC_RSTR1 },
    { .off = HPSYS_RCC_RSTR2 },
    { .off = HPSYS_RCC_ENR1 },
    { .off = HPSYS_RCC_ENR2 },
    { .off = HPSYS_RCC_CSR },
    { .off = HPSYS_RCC_CFGR },
    { .off = HPSYS_RCC_USBCR },

    { .off = HPSYS_RCC_DLL1CR, .force1 = BIT(31) },     /* READY */
    { .off = HPSYS_RCC_DLL2CR, .force1 = BIT(31) },     /* READY */
    { .off = HPSYS_RCC_DLL3CR, .force1 = BIT(31) },     /* READY */
    { .off = HPSYS_RCC_HRCCAL1, .force1 = BIT(31) },    /* CAL_DONE */
    { .off = HPSYS_RCC_HRCCAL2 },

    { .off = HPSYS_RCC_DBGCLKR },
    { .off = HPSYS_RCC_DBGR },
    { .off = HPSYS_RCC_DWCFGR },
};

static const SifliRegDef sf32lb56x_lpsys_rcc_regs[] = {
    { .off = LPSYS_RCC_RSTR1 },
    { .off = LPSYS_RCC_RSTR2 },
    { .off = LPSYS_RCC_ENR1 },
    { .off = LPSYS_RCC_ENR2 },
    { .off = LPSYS_RCC_CSR },
    { .off = LPSYS_RCC_CFGR },
    { .off = LPSYS_RCC_HRC1M_CAL1 },
    { .off = LPSYS_RCC_HRC1M_CAL2 },
    { .off = LPSYS_RCC_DBGR },
};

/*
 * System configuration: boot mode, chip identity, pin muxing, and assorted
 * odds and ends. Nothing here is polled; two registers have to report
 * particular values, and the rest is plain storage.
 */
static const SifliRegDef sf32lb56x_hpsys_cfg_regs[] = {
    /* BMR: BOOT_MODE (bit 0) reads 0, i.e. not a ROM boot. */
    { .off = HPSYS_CFG_BMR },

    /*
     * IDR -- SID[31:24], CID[23:16], PID[15:8], REVID[7:0].
     *
     * drv_common.c calls __HAL_SYSCFG_CHECK_REVID(), which is a HAL_ASSERT
     * that REVID is one of 0x03, 0x07 or 0x0f. Reading zero fails it, and
     * HAL_AssertFailed() is a while(1). Report revision A4.
     * SID identifies SiFli (0xc2); the SDK's prebuilt font library reads it
     * and returns failure for anything else.
     */
    { .off = HPSYS_CFG_IDR, .reset = 0xc2000707, .readonly = ~0u },

    { .off = HPSYS_CFG_SCR },
    { .off = HPSYS_CFG_USBCR },
    { .off = HPSYS_CFG_MCR },
    { .off = HPSYS_CFG_ULPMCR },
    { .off = HPSYS_CFG_RTC_TR },

    /*
     * RTC_DR: bit 31 is ERR, and drv_common.c is a bare
     *
     *     while (HAL_RTC_GetDate(...) == HAL_ERROR);
     *
     * so the error bit has to stay clear. Zero is the only safe answer.
     */
    { .off = HPSYS_CFG_RTC_DR },

    { .off = HPSYS_CFG_DBGR },
    { .off = HPSYS_CFG_CAU2_CR },
    { .off = HPSYS_CFG_BISTCR },
    { .off = HPSYS_CFG_BISTR },
    { .off = HPSYS_CFG_LPIRQ },
    { .off = HPSYS_CFG_PATCH1 },
    { .off = HPSYS_CFG_PATCH2 },
    { .off = HPSYS_CFG_PATCH3 },
    { .off = HPSYS_CFG_ROMCR0 },
    { .off = HPSYS_CFG_ROMCR1 },
    { .off = HPSYS_CFG_ROMCR2 },
    { .off = HPSYS_CFG_ROMCR3 },
    { .off = HPSYS_CFG_SYSCR },

    /* Per-peripheral pin routing. Written by HAL_PIN_Set(), never polled. */
    { .off = HPSYS_CFG_I2C1_PINR },
    { .off = HPSYS_CFG_I2C2_PINR },
    { .off = HPSYS_CFG_I2C3_PINR },
    { .off = HPSYS_CFG_I2C4_PINR },
    { .off = HPSYS_CFG_USART1_PINR },
    { .off = HPSYS_CFG_USART2_PINR },
    { .off = HPSYS_CFG_USART3_PINR },
    { .off = HPSYS_CFG_GPTIM1_PINR },
    { .off = HPSYS_CFG_GPTIM2_PINR },
    { .off = HPSYS_CFG_ETR_PINR },
    { .off = HPSYS_CFG_LPTIM1_PINR },
};

#define HPSYS_AON_GTIMR     0x30

/* PMUC.CR, whose bit 0 decides the low-power clock. */
#define PMUC_CR             0x00

/*
 * PMUC.CR bit 0. Set selects the 32 kHz crystal for the low-power clock,
 * clear the ~10 kHz RC -- HAL_PMU_LpCLockSelect() (bf0_hal_pmu.c:534) clears
 * the bit for PMU_LPCLK_RC10 and takes the other branch otherwise.
 */
#define PMUC_CR_SEL_LPCLK   BIT(0)

/*
 * GTIMR is a free-running up-counter with no control bits of its own, so its
 * rate is the only thing to get right -- and the rate is not fixed. It counts
 * whichever low-power clock is selected, and on this series that is
 * PMUC.CR.SEL_LPCLK rather than the 52x RTC_CR.LPCKSEL: 56x's RTC_CR has no
 * such bit, its bit 0 being WUCKSEL.
 *
 * The choice is not a detail of the counter, because HAL_GetTick() picks its
 * conversion from the same selection (drv_common.c, via HAL_LXT_ENABLED()):
 * t * 1000 / 32768 on the crystal, t / 10 on the RC. A counter running at one
 * rate while the firmware divides by the other makes every HAL timeout in the
 * SDK wrong by the ratio -- the touch driver's I2C waits are the first to
 * care, and on this model they are what turns an unmodelled bus into a hung
 * board rather than a clean HAL_TIMEOUT.
 *
 * SEL_LPCLK is clear on reset, so a machine whose firmware never touches the
 * PMUC reports the RC rate. That is what the hardware does too.
 *
 * The calibrated RC path is deliberately not modelled: when the RC is
 * selected and the firmware holds a stored calibration value, HAL_GetTick()
 * divides by the calibrated frequency rather than 10 kHz. Nothing here
 * produces that value, and the firmware this model is checked against runs on
 * the crystal.
 *
 * Ticks come from the virtual clock rather than a timer: the answer has to be
 * current at the instant of the read, and the alternative is 32768 timer
 * wake-ups a second to keep a register nobody polls.
 */
#define HPSYS_AON_GTIMR_LXT_HZ      32768
#define HPSYS_AON_GTIMR_RC10K_HZ    10000

static uint32_t sf32lb56x_gtimr_hz(SifliRegBankState *s)
{
    if (s->peer && (sifli_regbank_reg(s->peer, PMUC_CR) & PMUC_CR_SEL_LPCLK)) {
        return HPSYS_AON_GTIMR_LXT_HZ;
    }

    return HPSYS_AON_GTIMR_RC10K_HZ;
}

static void sf32lb56x_hpsys_aon_read(SifliRegBankState *s, uint32_t off,
                                     uint32_t *value)
{
    if (off == HPSYS_AON_GTIMR) {
        *value = muldiv64(qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL),
                          sf32lb56x_gtimr_hz(s), NANOSECONDS_PER_SECOND);
    }
}

/*
 * The always-on blocks hold the 48 MHz and 32 kHz clock controls and the
 * wake-up sources. Nothing here is polled except the clock-ready flags and
 * the activity status.
 *
 * Both blocks are laid out differently from 52x, which has a CR3 register at
 * 0x0C that this series does not; everything from ACR on is 4 bytes lower.
 */
static const SifliRegDef sf32lb56x_hpsys_aon_regs[] = {
    { .off = 0x00 },                    /* PMR  */
    { .off = 0x04 },                    /* CR1  */
    { .off = 0x08 },                    /* CR2  */

    /*
     * ACR: HRC48_RDY (30) and HXT48_RDY (31). bf0_hal_hpaon.c:501,514 waits
     * on each after starting the corresponding oscillator, and the HXT48 one
     * is on the boot path of every board.
     */
    { .off = 0x0c, .force1 = BIT(30) | BIT(31) },

    { .off = 0x10 },                    /* LSCR */
    { .off = 0x14 },                    /* DSCR */
    { .off = 0x18 },                    /* SBCR */
    { .off = 0x1c },                    /* WER  */
    { .off = 0x20 },                    /* WSR  */
    /* WCR clears WSR: HAL_PMU_CheckBootMode() reads one, writes the other. */
    { .off = 0x24, .writeonly = true,
      .alias = 0x20, .alias_clear = ~0u },

    /*
     * ISSR: HP_ACTIVE (4) and LP_ACTIVE (5). bf0_hal_hpaon.c:162,165 waits
     * for LP_ACTIVE after waking the other core, so both are reported set --
     * this model has no second core that could be genuinely inactive.
     */
    { .off = 0x28, .force1 = BIT(4) | BIT(5) },

    { .off = 0x2c },                    /* ANACR */
    /* GTIMR: free-running, so its value comes from the read hook. */
    { .off = HPSYS_AON_GTIMR },
    { .off = 0x34 },                    /* RESERVE0 */
    { .off = 0x38 },                    /* RESERVE1 */
};

static const SifliRegDef sf32lb56x_lpsys_aon_regs[] = {
    { .off = 0x00 },                    /* PMR  */
    { .off = 0x04 },                    /* CR1  */
    { .off = 0x08 },                    /* CR2  */

    /* ACR, as in HPSYS_AON; bf0_hal_lpaon.c:440,453 is the wait. */
    { .off = 0x0c, .force1 = BIT(30) | BIT(31) },

    { .off = 0x10 },                    /* LSCR     */
    { .off = 0x14 },                    /* DSCR     */
    { .off = 0x18 },                    /* SBCR     */
    { .off = 0x1c },                    /* WER      */
    { .off = 0x20 },                    /* WSR      */
    /* WCR clears WSR, as in HPSYS_AON. */
    { .off = 0x24, .writeonly = true,
      .alias = 0x20, .alias_clear = ~0u },

    /*
     * ISSR. Here it is HP_ACTIVE (4) that is waited on, by
     * bf0_hal_lpaon.c:140, which the LCPU calls when it wants the HCPU; both
     * bits are reported set for the same reason as above.
     */
    { .off = 0x28, .force1 = BIT(4) | BIT(5) },

    { .off = 0x2c },                    /* TARGET   */
    { .off = 0x30 },                    /* ACTUAL   */
    { .off = 0x34 },                    /* PRE_WKUP */
    { .off = 0x38 },                    /* SLP_CFG  */

    /*
     * SLP_CTRL: SLEEP_STATUS (4) reads clear, so the "if we are asleep, ask
     * to wake up and wait" branch in bf0_hal_rcc.c:1712 is never entered.
     */
    { .off = 0x3c, .force0 = BIT(4) },

    { .off = 0x40 },                    /* ANACR    */
    /*
     * GTIMR, the LCPU's twin of the HPSYS one. Left as storage: only the LCPU
     * build reaches it, and this machine runs the HCPU firmware.
     */
    { .off = 0x44 },
    { .off = 0x48 },                    /* RESERVE0 */
    { .off = 0x4c },                    /* RESERVE1 */
    /* 0x50-0xfc are reserved. */
    { .off = 0x100 },                   /* SPR */
    { .off = 0x104 },                   /* PCR */
};

/*
 * The power management controller.
 *
 * Only one bit here is forced, and it is worth saying why the 52x table's
 * other five are not. The regulator ready bits are read, but nothing waits on
 * them: the HAL's only PMUC wait loops are the LXT one below and the RC32K
 * one, and the latter is compiled out for this series. BUCK1_CR1 does have a
 * BUCK1_RDY bit, but HAL_PMU only ever writes the trim fields beside it.
 * Forcing a bit nothing polls would be dead weight, so the table stays as
 * short as the HAL's behaviour allows.
 */
static const SifliRegDef sf32lb56x_pmuc_regs[] = {
    { .off = 0x00 },                    /* CR  -- SEL_LPCLK; see above */
    { .off = 0x04 },                    /* WER */
    { .off = 0x08 },                    /* WSR */
    /* WCR clears WSR, as in the AON blocks. */
    { .off = 0x0c, .writeonly = true,
      .alias = 0x08, .alias_clear = ~0u },

    { .off = 0x10 },                    /* VRTC_CR */
    { .off = 0x14 },                    /* VRET_CR */
    /*
     * LRC_CR. 52x calls this LRC32_CR and waits on a RDY bit at 31; this
     * series has neither the name nor the bit.
     */
    { .off = 0x18 },
    { .off = 0x1c, .force1 = BIT(31) },    /* LXT_CR: RDY, bf0_hal_pmu.c:476 */
    { .off = 0x20 },                    /* BG1_CR    */
    { .off = 0x24 },                    /* BUCK1_CR1 */
    { .off = 0x28 },                    /* BUCK1_CR2 */
    { .off = 0x2c },                    /* HPSYS_LDO */
    { .off = 0x30 },                    /* LPSYS_LDO */
    { .off = 0x34 },                    /* HPSYS_SWR */
    { .off = 0x38 },                    /* LPSYS_SWR */
    { .off = 0x3c },                    /* PMU_TR    */
    { .off = 0x40 },                    /* PMU_RSVD1 */
    { .off = 0x44 },                    /* HXT_CR1   */
    { .off = 0x48 },                    /* HXT_CR2   */
    { .off = 0x4c },                    /* HXT_CR3   */
    { .off = 0x50 },                    /* HRC_CR    */
    { .off = 0x54 },                    /* RC1M_CR   */
    { .off = 0x58 },                    /* DBL96_CR  */
    { .off = 0x5c },                    /* DBL96_CALR */
    { .off = 0x60 },                    /* CAU_BGR   */
    { .off = 0x64 },                    /* CAU_TR    */
    { .off = 0x68 },                    /* CAU_RSVD  */
    { .off = 0x6c },                    /* WKUP_CNT  */
};

/*
 * The real-time clock.
 *
 * Everything the HAL waits on here is in ISR, and the wait is the same shape
 * as on 52x: write a control bit, then spin until the matching flag appears.
 * The bit positions are identical between the two series, so the mask below
 * is the same one sf32lb52x-periph.c uses -- but it was re-checked against
 * this series' rtc.h rather than copied, because a flag that moved would turn
 * into a hang rather than a wrong answer.
 *
 *   ALRMWF (0)  alarm write ok          -- bf0_hal_rtc.c:588, :635
 *   ALRMF  (1)  alarm matched           -- :750
 *   WUTWF  (2)  wakeup timer write ok   -- :164, :1093
 *   RSF    (7)  registers synchronised  -- :810
 *   INITS  (8)  shadow registers loaded
 *   INITF  (9)  init mode entered       -- :1009  <- the first one reached
 *
 * SHPF (6) is the opposite: "a shift is pending", waited on to clear. Note
 * that WUTWF is also waited on to *clear* at :1074, but only underneath a
 * check of RTC_CR.WUTE, which nothing here sets.
 *
 * The rest is storage: the backup registers HAL_Get_backup() uses, the
 * prescaler, and date/time registers that read harmlessly as zero.
 */
static const SifliRegDef sf32lb56x_rtc_regs[] = {
    { .off = RTC_TR },
    { .off = RTC_DR },
    /*
     * CR. Plain storage: 52x keeps the low-power clock selection here, but
     * this series moved it to PMUC.CR, and the firmware's HAL_RTC_ENABLE_LXT()
     * resolves to that. Bit 0 here is WUCKSEL, which nothing waits on.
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

    /*
     * Backup registers, reachable as HAL_Get_backup()/HAL_Set_backup().
     * 32 of them here against 52x's ten.
     */
    { .off = RTC_BKP0R },  { .off = RTC_BKP0R + 0x04 },
    { .off = RTC_BKP0R + 0x08 }, { .off = RTC_BKP0R + 0x0c },
    { .off = RTC_BKP0R + 0x10 }, { .off = RTC_BKP0R + 0x14 },
    { .off = RTC_BKP0R + 0x18 }, { .off = RTC_BKP0R + 0x1c },
    { .off = RTC_BKP0R + 0x20 }, { .off = RTC_BKP0R + 0x24 },
    { .off = RTC_BKP0R + 0x28 }, { .off = RTC_BKP0R + 0x2c },
    { .off = RTC_BKP0R + 0x30 }, { .off = RTC_BKP0R + 0x34 },
    { .off = RTC_BKP0R + 0x38 }, { .off = RTC_BKP0R + 0x3c },
    { .off = RTC_BKP0R + 0x40 }, { .off = RTC_BKP0R + 0x44 },
    { .off = RTC_BKP0R + 0x48 }, { .off = RTC_BKP0R + 0x4c },
    { .off = RTC_BKP0R + 0x50 }, { .off = RTC_BKP0R + 0x54 },
    { .off = RTC_BKP0R + 0x58 }, { .off = RTC_BKP0R + 0x5c },
    { .off = RTC_BKP0R + 0x60 }, { .off = RTC_BKP0R + 0x64 },
    { .off = RTC_BKP0R + 0x68 }, { .off = RTC_BKP0R + 0x6c },
    { .off = RTC_BKP0R + 0x70 }, { .off = RTC_BKP0R + 0x74 },
    { .off = RTC_BKP0R + 0x78 }, { .off = RTC_BKP0R + 0x7c },
    { .off = RTC_PBRCR },
    { .off = RTC_PBR0R },
    { .off = RTC_PBR1R },
    { .off = RTC_PBR2R },
    { .off = RTC_PBR3R },
    { .off = RTC_PAWKUP },
    { .off = RTC_PBWKUP },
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
 *   CALCR.DONE (bit 8)  what bf0_hal_mpi_ex.c:2937 spins on after setting
 *                       CALCR.EN, reached from the NOR DTR calibration
 *
 * The command and data registers are plain storage: a command written to
 * CMDR1 reads back but does nothing.
 *
 * DR is the one register here that has to be *zero* rather than merely
 * stored-and-forgotten. Several of the HAL's program/erase paths poll it as a
 * busy flag -- `busy = HAL_FLASH_READ32(handle); while (busy & 0x1);` -- and a
 * DR that read back with bit 0 set would spin forever. Zero is also what the
 * reset value gives, so it needs no entry of its own; the comment is here so
 * that nobody later "improves" it into a staged command word.
 */
static const SifliRegDef sf32lb56x_mpi_regs[] = {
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
    { .off = 0x5c },                    /* CTRSAR */
    { .off = 0x60 },                    /* CTREAR */
    { .off = 0x64 },                    /* NONCEA */
    { .off = 0x68 },                    /* NONCEB */
    { .off = 0x6c },                    /* AASAR  */
    { .off = 0x70 },                    /* AAEAR  */
    { .off = 0x74 },                    /* AAOAR  */
    { .off = 0x78 },                    /* CIR    */
    { .off = 0x7c },                    /* SMR    */
    { .off = 0x80 },                    /* SMKR   */
    { .off = 0x84 },                    /* TIMR   */
    { .off = 0x88 },                    /* WDTR   */
    { .off = 0x8c },                    /* PRSAR  */
    { .off = 0x90 },                    /* PREAR  */

    { .off = 0x94, .force1 = BIT(8) },     /* CALCR: DONE */

    { .off = 0x98 },                    /* APM32CR */
    { .off = 0x9c },                    /* CR2     */
};

#define MPI_SIZE    0xa0

/*
 * AUDPRC, the audio processor.
 *
 * Deliberately almost empty. It is a large block -- a bank of EQ
 * coefficients alone runs to dozens of registers -- and the board's BSP
 * configures the whole DAC path at start-up, but only one thing it does is
 * a wait:
 *
 *     haprc->Instance->DAC_PATH_CFG1 = value;
 *     while ((haprc->Instance->DAC_PATH_CFG1
 *             & AUDPRC_DAC_PATH_CFG1_SRC_CH_CLR_DONE) == 0);
 *                                              bf0_hal_audprc.c:563
 *
 * SRC_CH_CLR_DONE is a two-bit field at [29:28]; any value but zero ends the
 * wait, and the field's position is the same on this series. The rest of the
 * block is left out rather than transcribed, so that anything the firmware
 * turns out to need shows up as a guest-error log instead of being silently
 * invented.
 */
static const SifliRegDef sf32lb56x_audprc_regs[] = {
    { .off = 0x54, .force1 = BIT(28) | BIT(29) },  /* DAC_PATH_CFG1 */
};

#define AUDPRC_SIZE 0x400

/*
 * AUDCODEC, the audio codec's analogue side.
 *
 * 56x has two of these, an HP and an LP instance, where 52x has one. The one
 * that matters is the LP: its PLL calibration is what the HAL waits on
 * (bf0_hal_audcodec.c:203), and its register block is laid out differently
 * from 52x's single codec -- PLL_CAL_CFG sits at 0x94 here against 0xa4
 * there, so the offset was taken from this series' audcodec_lp.h rather than
 * carried over.
 *
 * The calibration is a search loop rather than a single wait:
 *
 *     PLL_CAL_CFG |= EN;
 *     while (!(PLL_CAL_CFG & DONE));
 *     pll_cnt = PLL_CAL_RESULT >> PLL_CNT_Pos;
 *     ... adjust FC_VCO and try again ...
 *
 * Only DONE has to be invented. The search around it terminates on its own:
 * it halves its step each pass (8, 4, 2, 1, then zero), so it is bounded at
 * four iterations however wrong the counts it reads back are. With
 * PLL_CAL_RESULT reading zero it simply never converges on a good value,
 * which is a calibration that did not work rather than a hang.
 */
static const SifliRegDef sf32lb56x_audcodec_regs[] = {
    { .off = 0x74 },                    /* PLL_CFG0: FC_VCO */
    { .off = 0x78 },                    /* PLL_CFG1 */
    { .off = 0x7c },                    /* PLL_CFG2 */

    { .off = 0x94, .force1 = BIT(1) },     /* PLL_CAL_CFG: DONE */

    { .off = 0x98 },                    /* PLL_CAL_RESULT */
};

#define AUDCODEC_SIZE   0x400

static const SifliRegBankDef sf32lb56x_banks[] = {
    {
        .name = "sf32lb56x.hpsys_rcc",
        .size = HPSYS_RCC_SIZE,
        .regs = sf32lb56x_hpsys_rcc_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_hpsys_rcc_regs),
        .write_hook = sf32lb56x_hpsys_rcc_write,
    },
    {
        .name = "sf32lb56x.lpsys_rcc",
        .size = LPSYS_RCC_SIZE,
        .regs = sf32lb56x_lpsys_rcc_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_lpsys_rcc_regs),
    },
    {
        .name = "sf32lb56x.hpsys_cfg",
        .size = HPSYS_CFG_SIZE,
        .regs = sf32lb56x_hpsys_cfg_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_hpsys_cfg_regs),
    },
    {
        .name = "sf32lb56x.hpsys_aon",
        .size = 0x3c,
        .regs = sf32lb56x_hpsys_aon_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_hpsys_aon_regs),
        .read_hook = sf32lb56x_hpsys_aon_read,
    },
    {
        .name = "sf32lb56x.lpsys_aon",
        .size = 0x108,
        .regs = sf32lb56x_lpsys_aon_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_lpsys_aon_regs),
    },
    {
        .name = "sf32lb56x.pmuc",
        .size = 0x70,
        .regs = sf32lb56x_pmuc_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_pmuc_regs),
    },
    {
        .name = "sf32lb56x.rtc",
        .size = RTC_SIZE,
        .regs = sf32lb56x_rtc_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_rtc_regs),
    },
    {
        .name = "sf32lb56x.mpi1",
        .size = MPI_SIZE,
        .regs = sf32lb56x_mpi_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_mpi_regs),
    },
    {
        .name = "sf32lb56x.mpi2",
        .size = MPI_SIZE,
        .regs = sf32lb56x_mpi_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_mpi_regs),
    },
    {
        .name = "sf32lb56x.mpi3",
        .size = MPI_SIZE,
        .regs = sf32lb56x_mpi_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_mpi_regs),
    },
    {
        .name = "sf32lb56x.mpi5",
        .size = MPI_SIZE,
        .regs = sf32lb56x_mpi_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_mpi_regs),
    },
    {
        .name = "sf32lb56x.audprc",
        .size = AUDPRC_SIZE,
        .regs = sf32lb56x_audprc_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_audprc_regs),
    },
    {
        .name = "sf32lb56x.audcodec",
        .size = AUDCODEC_SIZE,
        .regs = sf32lb56x_audcodec_regs,
        .nregs = ARRAY_SIZE(sf32lb56x_audcodec_regs),
    },
};

/*
 * Where the machine should put them. The bank is looked up by name from
 * sf32lb56x_banks above, so the order here is only for readability.
 */
const Sf32lb56xRegBank sf32lb56x_reg_banks[] = {
    { .bank = "sf32lb56x.hpsys_rcc", .base = SF32LB56X_HPSYS_RCC_BASE },
    { .bank = "sf32lb56x.lpsys_rcc", .base = SF32LB56X_LPSYS_RCC_BASE },
    { .bank = "sf32lb56x.hpsys_cfg", .base = SF32LB56X_HPSYS_CFG_BASE },
    { .bank = "sf32lb56x.hpsys_aon", .base = SF32LB56X_HPSYS_AON_BASE },
    { .bank = "sf32lb56x.lpsys_aon", .base = SF32LB56X_LPSYS_AON_BASE },
    { .bank = "sf32lb56x.pmuc",      .base = SF32LB56X_PMUC_BASE },
    { .bank = "sf32lb56x.rtc",       .base = SF32LB56X_RTC_BASE },
    { .bank = "sf32lb56x.mpi1",      .base = SF32LB56X_MPI1_BASE },
    { .bank = "sf32lb56x.mpi2",      .base = SF32LB56X_MPI2_BASE },
    { .bank = "sf32lb56x.mpi3",      .base = SF32LB56X_MPI3_BASE },
    { .bank = "sf32lb56x.mpi5",      .base = SF32LB56X_MPI5_BASE },
    { .bank = "sf32lb56x.audprc",    .base = SF32LB56X_AUDPRC_BASE },
    { .bank = "sf32lb56x.audcodec",  .base = SF32LB56X_AUDCODEC_BASE },
};

const unsigned sf32lb56x_num_reg_banks = ARRAY_SIZE(sf32lb56x_reg_banks);

/*
 * Both DMA controllers are modelled. The HAL allocates channels by taking the
 * first free one and may move a request between them, so all eight channels
 * of each are live; see the CSELR note in hw/dma/sifli-dma.c.
 */
const Sf32lb56xDma sf32lb56x_dmas[] = {
    {
        .id = SF32LB56X_DMA_1,
        .base = SF32LB56X_DMAC1_BASE,
        .irq = SF32LB56X_IRQ_DMAC1_CH1,
    }, {
        .id = SF32LB56X_DMA_2,
        .base = SF32LB56X_DMAC2_BASE,
        .irq = SF32LB56X_IRQ_DMAC2_CH1,
    },
};

const unsigned sf32lb56x_num_dmas = ARRAY_SIZE(sf32lb56x_dmas);

/*
 * All six USARTs are modelled. Only the first is wired to a chardev by the
 * machine; the rest exist so that firmware probing them does not hang.
 *
 * The DMA request numbers come from customer/boards/include/config/sf32lb56x/
 * dma_config.h and are named in include/hw/arm/sf32lb56x.h. They are a
 * property of the board's routing rather than of the SoC, but a request number
 * that nothing answers to only means a reference firmware never gets its
 * bytes.
 */
const Sf32lb56xUsart sf32lb56x_usarts[] = {
    {
        .base = SF32LB56X_USART1_BASE,
        .irq = SF32LB56X_IRQ_USART1,
        .dma_ctrl = SF32LB56X_DMA_1,
        .dma_rx_req = SF32LB56X_REQ_USART1_RX,
    }, {
        .base = SF32LB56X_USART2_BASE,
        .irq = SF32LB56X_IRQ_USART2,
        .dma_ctrl = SF32LB56X_DMA_1,
        .dma_rx_req = SF32LB56X_REQ_USART2_RX,
    }, {
        .base = SF32LB56X_USART3_BASE,
        .irq = SF32LB56X_IRQ_USART3,
        .dma_ctrl = SF32LB56X_DMA_1,
        .dma_rx_req = SF32LB56X_REQ_USART3_RX,
    }, {
        .base = SF32LB56X_USART4_BASE,
        .irq = SF32LB56X_IRQ_USART4,
        .dma_ctrl = SF32LB56X_DMA_2,
        .dma_rx_req = SF32LB56X_REQ_USART4_RX,
    }, {
        .base = SF32LB56X_USART5_BASE,
        .irq = SF32LB56X_IRQ_USART5,
        .dma_ctrl = SF32LB56X_DMA_2,
        .dma_rx_req = SF32LB56X_REQ_USART5_RX,
    }, {
        .base = SF32LB56X_USART6_BASE,
        .irq = SF32LB56X_IRQ_USART6,
        .dma_ctrl = SF32LB56X_DMA_2,
        .dma_rx_req = SF32LB56X_REQ_USART6_RX,
    },
};

const unsigned sf32lb56x_num_usarts = ARRAY_SIZE(sf32lb56x_usarts);

/*
 * All four I2C controllers. I2C3 and I2C4 are not where their numbers suggest:
 * I2C4 sits at 0x4002f000 in HPSYS, well away from I2C1-3, and its interrupt
 * line is numbered below I2C3's, which is why the table carries the number
 * rather than deriving it.
 */
const Sf32lb56xI2c sf32lb56x_i2cs[] = {
    {
        .base = SF32LB56X_I2C1_BASE,
        .irq = SF32LB56X_IRQ_I2C1,
    }, {
        .base = SF32LB56X_I2C2_BASE,
        .irq = SF32LB56X_IRQ_I2C2,
    }, {
        .base = SF32LB56X_I2C3_BASE,
        .irq = SF32LB56X_IRQ_I2C3,
    }, {
        .base = SF32LB56X_I2C4_BASE,
        .irq = SF32LB56X_IRQ_I2C4,
    },
};

const unsigned sf32lb56x_num_i2cs = ARRAY_SIZE(sf32lb56x_i2cs);

static void sf32lb56x_periph_register_types(void)
{
    unsigned i;

    for (i = 0; i < ARRAY_SIZE(sf32lb56x_banks); i++) {
        sifli_regbank_register(&sf32lb56x_banks[i]);
    }
}

type_init(sf32lb56x_periph_register_types)
