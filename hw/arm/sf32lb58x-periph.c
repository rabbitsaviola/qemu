/*
 * SiFli SF32LB58x peripheral tables
 *
 * The register maps for the configuration blocks -- RCC, AON, PMUC, RTC -- and
 * the list of instances the machine wires up. The layouts come from the SDK:
 *
 *   drivers/cmsis/sf32lb58x/hpsys_rcc.h
 *   drivers/cmsis/sf32lb58x/lpsys_rcc.h
 *   drivers/cmsis/sf32lb58x/hpsys_cfg.h
 *   drivers/cmsis/sf32lb58x/hpsys_aon.h
 *   drivers/cmsis/sf32lb58x/lpsys_aon.h
 *   drivers/cmsis/sf32lb58x/pmuc.h
 *   drivers/cmsis/sf32lb58x/rtc.h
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
 * The RCC and both AON blocks are laid out exactly as on 56x, including the
 * absence of the set/clear aliases 52x has, so the clock model below is the
 * 56x one. What does differ is the PMUC: 58x gives the bucks, LDOs and
 * switches their own registers rather than the 56x names, and the RTC grows
 * two more protected backup registers because HAL_PBR_MAX is 5 here. Both are
 * called out where they bite.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "hw/arm/sf32lb58x.h"
#include "hw/misc/sifli-regbank.h"
#include "qemu/bitops.h"
#include "qemu/host-utils.h"
#include "qemu/module.h"
#include "qemu/timer.h"

/*
 * HPSYS_RCC register offsets. No ESR1/ESR2/ECR1/ECR2 on this series, as on
 * 56x: the HAL writes ENR1/ENR2 directly, so everything from CSR on sits
 * 0x10 lower than it does on 52x.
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

/* What CSR.SEL_SYS can select. Only DLL1 changes the reported frequency. */
#define HPSYS_RCC_CSR_SEL_SYS_MSK   3
#define SF32LB58X_RCC_SYSCLK_DLL1   3

/* DLL step, from bf0_hal_rcc.c:20-26: freq = stg * step + min. */
#define SF32LB58X_DLL_STEP_FRQ      24000000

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
    HPSYS_CFG_CAU2_RSVD1 = 0x28,
    HPSYS_CFG_CAU2_RSVD2 = 0x2c,
    HPSYS_CFG_BISTCR    = 0x30,
    HPSYS_CFG_BISTR     = 0x34,
    HPSYS_CFG_SYS_RSVD  = 0x38,
    HPSYS_CFG_LPIRQ     = 0x3c,
    HPSYS_CFG_PATCH1    = 0x40,
    HPSYS_CFG_PATCH2    = 0x44,
    HPSYS_CFG_PATCH3    = 0x48,
    HPSYS_CFG_PATCH4    = 0x4c,
    HPSYS_CFG_PATCH5    = 0x50,
    HPSYS_CFG_PATCH6    = 0x54,
    HPSYS_CFG_PATCH7    = 0x58,
    HPSYS_CFG_PATCH8    = 0x5c,
    HPSYS_CFG_PATCH9    = 0x60,
    HPSYS_CFG_ROMCR0    = 0x64,
    HPSYS_CFG_ROMCR1    = 0x68,
    HPSYS_CFG_ROMCR2    = 0x6c,
    HPSYS_CFG_ROMCR3    = 0x70,
    HPSYS_CFG_SYSCR     = 0x74,
};

#define HPSYS_CFG_SIZE      0x78

/*
 * RTC register offsets. The tail is longer than 56x's: HAL_PBR_MAX is 5 on
 * this series, so there are six protected backup registers (PBR0R-PBR5R)
 * against 56x's four, and the wake-up registers move along with them.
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
    RTC_PBRCR   = 0xb0,
    RTC_PBR0R   = 0xb4,
    RTC_PBR5R   = 0xc8,
    RTC_PAWKUP  = 0xcc,
    RTC_PBWKUP  = 0xd0,
};

#define RTC_SIZE    0xd4

/* LPSYS_RCC register offsets, as on 56x. */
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
 * There is no tick clock to update here. 58x has no CSR.SEL_TICK and no
 * CFGR.TICKDIV -- neither field exists in its hpsys_rcc.h -- so the 52x/57x
 * calculation cannot be transcribed. The firmware's HP tick comes from the LP
 * domain instead (HAL_LPTIM_GetFreq() / 2, drv_common.c:126), nothing in the
 * HAL writes RCC_CSR.SEL_LPTIM, and so the machine sets that clock once.
 */
static void sf32lb58x_rcc_update_clocks(SifliRegBankState *s)
{
    uint32_t csr, cfgr, dll1cr, div, hz;

    if (!s->clk) {
        return;
    }

    csr = sifli_regbank_reg(s, HPSYS_RCC_CSR);
    cfgr = sifli_regbank_reg(s, HPSYS_RCC_CFGR);
    dll1cr = sifli_regbank_reg(s, HPSYS_RCC_DLL1CR);

    if ((csr & HPSYS_RCC_CSR_SEL_SYS_MSK) == SF32LB58X_RCC_SYSCLK_DLL1) {
        if (!(dll1cr & HPSYS_RCC_DLL1CR_EN)) {
            /*
             * DLL1 selected but not running. The firmware would read zero
             * here too; leaving the clock where it was is better than
             * driving SysTick to a standstill.
             */
            return;
        }
        hz = (((dll1cr & HPSYS_RCC_DLL1CR_STG_MSK)
               >> HPSYS_RCC_DLL1CR_STG_POS) + 1) * SF32LB58X_DLL_STEP_FRQ;
    } else {
        hz = SF32LB58X_HXT48_FRQ;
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
 */
static bool sf32lb58x_hpsys_rcc_write(SifliRegBankState *s, uint32_t off,
                                      uint32_t value)
{
    switch (off) {
    case HPSYS_RCC_CSR:
    case HPSYS_RCC_CFGR:
    case HPSYS_RCC_DLL1CR:
        sifli_regbank_set_reg(s, off, value);
        sf32lb58x_rcc_update_clocks(s);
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
 * 55x/56x/58x branch; 52x calibrates through a different path.
 *
 * RSTR1 and RSTR2 are deliberately plain read/write with no force and no
 * alias: HAL_RCC_ResetBluetoothRF() (:1653) sets an RFC bit in RSTR2 and then
 * waits for it to read back, and HAL_RCC's other reset loops have the same
 * shape -- the HAL writes a nonzero value on the line before -- so storing the
 * write is enough. A register made write-one-to-clear would spin forever.
 */
static const SifliRegDef sf32lb58x_hpsys_rcc_regs[] = {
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

static const SifliRegDef sf32lb58x_lpsys_rcc_regs[] = {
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
 * System configuration: boot mode, chip identity, ROM patches, and assorted
 * odds and ends. Nothing here is polled; two registers have to report
 * particular values, and the rest is plain storage.
 *
 * Unlike 56x there is no per-peripheral PINR block: pin routing moved to the
 * separate HPSYS_PINMUX block on this series.
 */
static const SifliRegDef sf32lb58x_hpsys_cfg_regs[] = {
    /* BMR: BOOT_MODE (bit 0) reads 0, i.e. not a ROM boot. */
    { .off = HPSYS_CFG_BMR },

    /*
     * IDR -- SID[31:24], CID[23:16], PID[15:8], REVID[7:0]. The SID
     * identifies SiFli (0xc2); the SDK's font library rejects anything else.
     * 58x does not compile the REVID assertion (bf0_hal.h guards it with
     * SF32LB52X), but reporting revision A4 keeps the boot banner truthful.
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
    { .off = HPSYS_CFG_CAU2_RSVD1 },
    { .off = HPSYS_CFG_CAU2_RSVD2 },
    { .off = HPSYS_CFG_BISTCR },
    { .off = HPSYS_CFG_BISTR },
    { .off = HPSYS_CFG_SYS_RSVD },
    { .off = HPSYS_CFG_LPIRQ },
    { .off = HPSYS_CFG_PATCH1 },
    { .off = HPSYS_CFG_PATCH2 },
    { .off = HPSYS_CFG_PATCH3 },
    { .off = HPSYS_CFG_PATCH4 },
    { .off = HPSYS_CFG_PATCH5 },
    { .off = HPSYS_CFG_PATCH6 },
    { .off = HPSYS_CFG_PATCH7 },
    { .off = HPSYS_CFG_PATCH8 },
    { .off = HPSYS_CFG_PATCH9 },
    { .off = HPSYS_CFG_ROMCR0 },
    { .off = HPSYS_CFG_ROMCR1 },
    { .off = HPSYS_CFG_ROMCR2 },
    { .off = HPSYS_CFG_ROMCR3 },
    { .off = HPSYS_CFG_SYSCR },
};

#define HPSYS_AON_GTIMR     0x30

/* PMUC.CR, whose bit 0 decides the low-power clock. */
#define PMUC_CR             0x00

/*
 * PMUC.CR bit 0. Set selects the 32 kHz crystal for the low-power clock,
 * clear the ~10 kHz RC -- HAL_PMU_LpCLockSelect() clears the bit for
 * PMU_LPCLK_RC10 and takes the other branch otherwise. 58x keeps the 56x
 * arrangement; HAL_PMU_LXT_ENABLED() (bf0_hal_pmu.h:377) reads this same bit.
 */
#define PMUC_CR_SEL_LPCLK   BIT(0)

/*
 * GTIMR is a free-running up-counter with no control bits of its own, so its
 * rate is the only thing to get right -- and the rate is not fixed. It counts
 * whichever low-power clock is selected, and on this series that is
 * PMUC.CR.SEL_LPCLK rather than the 52x RTC_CR.LPCKSEL: 58x's RTC_CR has no
 * such bit, its bit 0 being WUCKSEL.
 *
 * The choice is not a detail of the counter, because HAL_GetTick() picks its
 * conversion from the same selection (drv_common.c, via HAL_LXT_ENABLED()):
 * t * 1000 / 32768 on the crystal, t / 10 on the RC. A counter running at one
 * rate while the firmware divides by the other makes every HAL timeout in the
 * SDK wrong by the ratio.
 *
 * SEL_LPCLK is clear on reset, so a machine whose firmware never touches the
 * PMUC reports the RC rate. That is what the hardware does too.
 *
 * Ticks come from the virtual clock rather than a timer: the answer has to be
 * current at the instant of the read, and the alternative is 32768 timer
 * wake-ups a second to keep a register nobody polls.
 */
#define HPSYS_AON_GTIMR_LXT_HZ      32768
#define HPSYS_AON_GTIMR_RC10K_HZ    10000

static uint32_t sf32lb58x_gtimr_hz(SifliRegBankState *s)
{
    if (s->peer && (sifli_regbank_reg(s->peer, PMUC_CR) & PMUC_CR_SEL_LPCLK)) {
        return HPSYS_AON_GTIMR_LXT_HZ;
    }

    return HPSYS_AON_GTIMR_RC10K_HZ;
}

static void sf32lb58x_hpsys_aon_read(SifliRegBankState *s, uint32_t off,
                                     uint32_t *value)
{
    if (off == HPSYS_AON_GTIMR) {
        *value = muldiv64(qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL),
                          sf32lb58x_gtimr_hz(s), NANOSECONDS_PER_SECOND);
    }
}

/*
 * The always-on blocks hold the 48 MHz and 32 kHz clock controls and the
 * wake-up sources. Nothing here is polled except the clock-ready flags and
 * the activity status.
 *
 * Both blocks are laid out as on 56x, which has no CR3 register at 0x0C;
 * everything from ACR on is 4 bytes lower than 52x.
 */
static const SifliRegDef sf32lb58x_hpsys_aon_regs[] = {
    { .off = 0x00 },                    /* PMR  */
    { .off = 0x04 },                    /* CR1  */
    { .off = 0x08 },                    /* CR2  */

    /*
     * ACR: HRC48_RDY (30) and HXT48_RDY (31). bf0_hal_hpaon.c:465,478 waits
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

static const SifliRegDef sf32lb58x_lpsys_aon_regs[] = {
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
 * Two status bits are forced, both of them waited on by bf0_hal_pmu.c:
 * LXT_CR.RDY (bit 31) after HAL_PMU_LXTReady() starts the crystal, and
 * BUCK2_CR.BUCK2_RDY (bit 26) in HAL_PMU_EnableBuck2() (:586). That function
 * is compiled for 58x -- it is excluded only for 56x/52x/57x -- and it is
 * guarded by BUCK2_EN, so a machine that never enables buck 2 never reaches
 * the wait.
 *
 * The LRC32 wait is not live here (HAL_PMU_RC32KReady() is guarded by
 * 52x/57x), and nothing polls the LDO or switch ready bits, so neither is
 * forced. The layout is this series' own: bucks, LDOs and switches have
 * separate registers rather than the 56x names, and LXT_CR sits at 0x1c.
 */
static const SifliRegDef sf32lb58x_pmuc_regs[] = {
    { .off = 0x00 },                    /* CR  -- SEL_LPCLK; see above */
    { .off = 0x04 },                    /* WER */
    { .off = 0x08 },                    /* WSR */
    /* WCR clears WSR, as in the AON blocks. */
    { .off = 0x0c, .writeonly = true,
      .alias = 0x08, .alias_clear = ~0u },

    { .off = 0x10 },                    /* VRTC_CR   */
    { .off = 0x14 },                    /* VRET_CR   */
    { .off = 0x18 },                    /* LRC_CR    */
    { .off = 0x1c, .force1 = BIT(31) },    /* LXT_CR: RDY */
    { .off = 0x20 },                    /* BG1_CR    */
    { .off = 0x24 },                    /* BG2_CR    */
    { .off = 0x28 },                    /* BUCK1_CR  */
    { .off = 0x2c, .force1 = BIT(26) },    /* BUCK2_CR: BUCK2_RDY */
    { .off = 0x30 },                    /* LDO_CR    */
    { .off = 0x34 },                    /* HPSYS_SWR */
    { .off = 0x38 },                    /* LPSYS_SWR */
    { .off = 0x3c },                    /* LPCOMP_CR */
    { .off = 0x40 },                    /* PMU_TR    */
    { .off = 0x44 },                    /* PMU_RSVD1 */
    { .off = 0x48 },                    /* PMU_RSVD2 */
    { .off = 0x4c },                    /* HXT_CR1   */
    { .off = 0x50 },                    /* HXT_CR2   */
    { .off = 0x54 },                    /* HXT_CR3   */
    { .off = 0x58 },                    /* HRC_CR    */
    { .off = 0x5c },                    /* RC1M_CR   */
    { .off = 0x60 },                    /* DBL96_CR  */
    { .off = 0x64 },                    /* DBL96_CALR */
    { .off = 0x68 },                    /* CAU_BGR   */
    { .off = 0x6c },                    /* CAU_TR    */
    { .off = 0x70 },                    /* CAU_RSVD  */
    { .off = 0x74 },                    /* TSTIF_CR  */
    { .off = 0x78 },                    /* HFOSC_CR  */
    { .off = 0x7c },                    /* ULPVR_CR1 */
    { .off = 0x80 },                    /* ULPVR_CR2 */
    { .off = 0x84 },                    /* ULPVR_CR3 */
    { .off = 0x88 },                    /* ULPVR_CR4 */
    { .off = 0x8c },                    /* ULPVR_CR5 */
    { .off = 0x90 },                    /* WKUP_CNT  */
};

#define PMUC_SIZE   0x94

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
 *
 * The backup registers are reachable as HAL_Get_backup()/HAL_Set_backup().
 * The protected ones are HAL_PBR_MAX = 5 on this series, so PBR0R-PBR5R are
 * all present; the wake-up registers follow them.
 */
static const SifliRegDef sf32lb58x_rtc_regs[] = {
    { .off = RTC_TR },
    { .off = RTC_DR },
    /*
     * CR. Plain storage: the low-power clock selection lives in PMUC.CR on
     * this series, and bit 0 here is WUCKSEL, which nothing waits on.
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
    { .off = RTC_PBR0R + 0x04 },
    { .off = RTC_PBR0R + 0x08 },
    { .off = RTC_PBR0R + 0x0c },
    { .off = RTC_PBR0R + 0x10 },
    { .off = RTC_PBR0R + 0x14 },
    { .off = RTC_PAWKUP },
    { .off = RTC_PBWKUP },
};

/*
 * MPI1-5, the QSPI/PSRAM/flash controllers.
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
 * CMDR1 reads back but does nothing. There is no CALCR on this series, so the
 * NOR DTR calibration wait 56x has at 0x94 does not exist here.
 *
 * DR has to read zero: several of the HAL's program/erase paths poll it as a
 * busy flag -- `busy = HAL_FLASH_READ32(handle); while (busy & 0x1);` -- and a
 * DR that read back with bit 0 set would spin forever. Zero is also its reset
 * value.
 */
static const SifliRegDef sf32lb58x_mpi_regs[] = {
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
};

#define MPI_SIZE    0x94

/*
 * AUDPRC, the audio processor.
 *
 * Only the DAC path configuration is stored, because only that is where this
 * series' HAL would wait -- and it does not: the
 *
 *     while (!(DAC_PATH_CFG1 & SRC_CH_CLR_DONE));
 *
 * at bf0_hal_audprc.c:563 is guarded by #ifdef on the field, and this
 * series' DAC_PATH_CFG1 has no such field. The registers are plain storage so
 * that a board which does configure the DAC path does not fill the log with
 * unmodelled-access reports.
 */
static const SifliRegDef sf32lb58x_audprc_regs[] = {
    { .off = 0x50 },                    /* DAC_PATH_CFG0 */
    { .off = 0x54 },                    /* DAC_PATH_CFG1 */
    { .off = 0x58 },                    /* DAC_PATH_CFG2 */
};

#define AUDPRC_SIZE 0x400

/*
 * AUDCODEC_LP, the audio codec's low-power instance.
 *
 * 58x has two codecs, an HP and an LP, as 56x does; the LP one is what the
 * HAL calibrates (bf0_hal_audcodec.c:203), and its PLL registers keep the
 * 56x offsets.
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
static const SifliRegDef sf32lb58x_audcodec_regs[] = {
    { .off = 0x74 },                    /* PLL_CFG0: FC_VCO */
    { .off = 0x78 },                    /* PLL_CFG1 */
    { .off = 0x7c },                    /* PLL_CFG2 */

    { .off = 0x94, .force1 = BIT(1) },     /* PLL_CAL_CFG: DONE */

    { .off = 0x98 },                    /* PLL_CAL_RESULT */
};

#define AUDCODEC_SIZE   0x400

/*
 * The MIPI DSI host and PHY. The LCDC's DSI video path programs them and
 * polls three things: the PHY's bias calibration DONE bit, the command
 * FIFO being empty after a write, and the read FIFO holding a payload after
 * a read. The panel driver reads a few DCS registers and ignores the values,
 * so the payload can read back as zero; what matters is that each wait
 * terminates.
 */
#define DSI_HOST_SIZE           0x1000
#define DSI_PHY_SIZE            0x1000

#define DSI_HOST_CMD_PKT_STAT   0x30
#define DSI_HOST_PHY_STAT       0x6c
#define DSI_HOST_INT_STAT1      0x74
#define DSI_HOST_INT_STAT2      0x78

/*
 * COM_CMD_EMPTY, COM_WRPLD_EMPTY and the two DBI FIFOs are clear, so
 * HAL_DSI_IsBusy() sees an idle host. COM_RDPLD_EMPTY is clear as well, so
 * HAL_DSI_Read() finds a payload to consume without waiting.
 */
#define DSI_HOST_STAT_IDLE      (BIT(0) | BIT(2) | BIT(7) | BIT(9))
#define DSI_PHY_BIAS_CAL        0x58
#define DSI_PHY_BIAS_CAL_DONE   BIT(9)

static void sf32lb58x_dsi_host_read(SifliRegBankState *s, uint32_t off,
                                    uint32_t *value)
{
    if (off == DSI_HOST_CMD_PKT_STAT) {
        *value = DSI_HOST_STAT_IDLE;
    } else if (off == DSI_HOST_PHY_STAT ||
               off == DSI_HOST_INT_STAT1 || off == DSI_HOST_INT_STAT2) {
        /* All lanes idle and no error flag pending. */
        *value = 0;
    }
}

static const SifliRegDef sf32lb58x_dsi_host_regs[] = {
    { .off = 0x00 }, { .off = 0x04 }, { .off = 0x08 }, { .off = 0x0c },
    { .off = 0x10 }, { .off = 0x14 }, { .off = 0x18 }, { .off = 0x1c },
    { .off = 0x20 }, { .off = 0x24 }, { .off = 0x28 }, { .off = 0x2c },
    { .off = 0x30 }, { .off = 0x34 }, { .off = 0x38 }, { .off = 0x3c },
    { .off = 0x40 }, { .off = 0x44 }, { .off = 0x48 }, { .off = 0x4c },
    { .off = 0x50 }, { .off = 0x54 }, { .off = 0x58 }, { .off = 0x5c },
    { .off = 0x60 }, { .off = 0x64 }, { .off = 0x68 }, { .off = 0x6c },
    { .off = 0x70 }, { .off = 0x74 }, { .off = 0x78 }, { .off = 0x7c },
    { .off = 0x80 }, { .off = 0x84 }, { .off = 0x88 }, { .off = 0x8c },
    { .off = 0x90 }, { .off = 0x94 }, { .off = 0x98 }, { .off = 0x9c },
    { .off = 0xa0 }, { .off = 0xa4 }, { .off = 0xa8 }, { .off = 0xac },
    { .off = 0xb0 }, { .off = 0xb4 }, { .off = 0xb8 }, { .off = 0xbc },
    { .off = 0xc0 }, { .off = 0xc4 }, { .off = 0xc8 }, { .off = 0xcc },
};

static void sf32lb58x_dsi_phy_read(SifliRegBankState *s, uint32_t off,
                                   uint32_t *value)
{
    if (off == DSI_PHY_BIAS_CAL) {
        *value |= DSI_PHY_BIAS_CAL_DONE;
    }
}

static const SifliRegDef sf32lb58x_dsi_phy_regs[] = {
    { .off = 0x00 }, { .off = 0x04 }, { .off = 0x08 }, { .off = 0x0c },
    { .off = 0x10 }, { .off = 0x14 }, { .off = 0x18 }, { .off = 0x1c },
    { .off = 0x20 }, { .off = 0x24 }, { .off = 0x28 }, { .off = 0x2c },
    { .off = 0x30 }, { .off = 0x34 }, { .off = 0x38 }, { .off = 0x3c },
    { .off = 0x40 }, { .off = 0x44 }, { .off = 0x48 }, { .off = 0x4c },
    { .off = 0x50 }, { .off = 0x54 }, { .off = 0x58 }, { .off = 0x5c },
    { .off = 0x60 }, { .off = 0x64 }, { .off = 0x68 }, { .off = 0x6c },
};

static const SifliRegBankDef sf32lb58x_banks[] = {
    {
        .name = "sf32lb58x.hpsys_rcc",
        .size = HPSYS_RCC_SIZE,
        .regs = sf32lb58x_hpsys_rcc_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_hpsys_rcc_regs),
        .write_hook = sf32lb58x_hpsys_rcc_write,
    },
    {
        .name = "sf32lb58x.lpsys_rcc",
        .size = LPSYS_RCC_SIZE,
        .regs = sf32lb58x_lpsys_rcc_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_lpsys_rcc_regs),
    },
    {
        .name = "sf32lb58x.hpsys_cfg",
        .size = HPSYS_CFG_SIZE,
        .regs = sf32lb58x_hpsys_cfg_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_hpsys_cfg_regs),
    },
    {
        .name = "sf32lb58x.hpsys_aon",
        .size = 0x3c,
        .regs = sf32lb58x_hpsys_aon_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_hpsys_aon_regs),
        .read_hook = sf32lb58x_hpsys_aon_read,
    },
    {
        .name = "sf32lb58x.lpsys_aon",
        .size = 0x108,
        .regs = sf32lb58x_lpsys_aon_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_lpsys_aon_regs),
    },
    {
        .name = "sf32lb58x.pmuc",
        .size = PMUC_SIZE,
        .regs = sf32lb58x_pmuc_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_pmuc_regs),
    },
    {
        .name = "sf32lb58x.rtc",
        .size = RTC_SIZE,
        .regs = sf32lb58x_rtc_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_rtc_regs),
    },
    {
        .name = "sf32lb58x.mpi1",
        .size = MPI_SIZE,
        .regs = sf32lb58x_mpi_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_mpi_regs),
    },
    {
        .name = "sf32lb58x.mpi2",
        .size = MPI_SIZE,
        .regs = sf32lb58x_mpi_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_mpi_regs),
    },
    {
        .name = "sf32lb58x.mpi3",
        .size = MPI_SIZE,
        .regs = sf32lb58x_mpi_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_mpi_regs),
    },
    {
        .name = "sf32lb58x.mpi4",
        .size = MPI_SIZE,
        .regs = sf32lb58x_mpi_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_mpi_regs),
    },
    {
        .name = "sf32lb58x.mpi5",
        .size = MPI_SIZE,
        .regs = sf32lb58x_mpi_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_mpi_regs),
    },
    {
        .name = "sf32lb58x.audprc",
        .size = AUDPRC_SIZE,
        .regs = sf32lb58x_audprc_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_audprc_regs),
    },
    {
        .name = "sf32lb58x.audcodec",
        .size = AUDCODEC_SIZE,
        .regs = sf32lb58x_audcodec_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_audcodec_regs),
    },
    {
        .name = "sf32lb58x.dsi_host",
        .size = DSI_HOST_SIZE,
        .regs = sf32lb58x_dsi_host_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_dsi_host_regs),
        .read_hook = sf32lb58x_dsi_host_read,
    },
    {
        .name = "sf32lb58x.dsi_phy",
        .size = DSI_PHY_SIZE,
        .regs = sf32lb58x_dsi_phy_regs,
        .nregs = ARRAY_SIZE(sf32lb58x_dsi_phy_regs),
        .read_hook = sf32lb58x_dsi_phy_read,
    },
};

/*
 * Where the machine should put them. The bank is looked up by name from
 * sf32lb58x_banks above, so the order here is only for readability.
 */
const Sf32lb58xRegBank sf32lb58x_reg_banks[] = {
    { .bank = "sf32lb58x.hpsys_rcc", .base = SF32LB58X_HPSYS_RCC_BASE },
    { .bank = "sf32lb58x.lpsys_rcc", .base = SF32LB58X_LPSYS_RCC_BASE },
    { .bank = "sf32lb58x.hpsys_cfg", .base = SF32LB58X_HPSYS_CFG_BASE },
    { .bank = "sf32lb58x.hpsys_aon", .base = SF32LB58X_HPSYS_AON_BASE },
    { .bank = "sf32lb58x.lpsys_aon", .base = SF32LB58X_LPSYS_AON_BASE },
    { .bank = "sf32lb58x.pmuc",      .base = SF32LB58X_PMUC_BASE },
    { .bank = "sf32lb58x.rtc",       .base = SF32LB58X_RTC_BASE },
    { .bank = "sf32lb58x.mpi1",      .base = SF32LB58X_MPI1_BASE },
    { .bank = "sf32lb58x.mpi2",      .base = SF32LB58X_MPI2_BASE },
    { .bank = "sf32lb58x.mpi3",      .base = SF32LB58X_MPI3_BASE },
    { .bank = "sf32lb58x.mpi4",      .base = SF32LB58X_MPI4_BASE },
    { .bank = "sf32lb58x.mpi5",      .base = SF32LB58X_MPI5_BASE },
    { .bank = "sf32lb58x.audprc",    .base = SF32LB58X_AUDPRC_BASE },
    { .bank = "sf32lb58x.audcodec",  .base = SF32LB58X_AUDCODEC_BASE },
    { .bank = "sf32lb58x.dsi_host",  .base = SF32LB58X_DSI_HOST_BASE },
    { .bank = "sf32lb58x.dsi_phy",   .base = SF32LB58X_DSI_PHY_BASE },
};

const unsigned sf32lb58x_num_reg_banks = ARRAY_SIZE(sf32lb58x_reg_banks);

/*
 * All three DMA controllers are modelled. The HAL allocates channels by taking
 * the first free one and may move a request between them, so all eight
 * channels of each are live; see the CSELR note in hw/dma/sifli-dma.c.
 */
const Sf32lb58xDma sf32lb58x_dmas[] = {
    {
        .id = SF32LB58X_DMA_1,
        .base = SF32LB58X_DMAC1_BASE,
        .irq = SF32LB58X_IRQ_DMAC1_CH1,
    }, {
        .id = SF32LB58X_DMA_2,
        .base = SF32LB58X_DMAC2_BASE,
        .irq = SF32LB58X_IRQ_DMAC2_CH1,
    }, {
        .id = SF32LB58X_DMA_3,
        .base = SF32LB58X_DMAC3_BASE,
        .irq = SF32LB58X_IRQ_DMAC3_CH1,
    },
};

const unsigned sf32lb58x_num_dmas = ARRAY_SIZE(sf32lb58x_dmas);

/*
 * All six USARTs are modelled. Only the first is wired to a chardev by the
 * machine; the rest exist so that firmware probing them does not hang.
 *
 * The request numbers come from customer/boards/include/config/sf32lb58x/
 * dma_config.h and are named in include/hw/arm/sf32lb58x.h. USART1-3 are in
 * HPSYS and served by DMAC1; USART4-6 are in LPSYS and served by DMAC3, whose
 * request numbering restarts at zero.
 */
const Sf32lb58xUsart sf32lb58x_usarts[] = {
    {
        .base = SF32LB58X_USART1_BASE,
        .irq = SF32LB58X_IRQ_USART1,
        .dma_ctrl = SF32LB58X_DMA_1,
        .dma_rx_req = SF32LB58X_REQ_USART1_RX,
    }, {
        .base = SF32LB58X_USART2_BASE,
        .irq = SF32LB58X_IRQ_USART2,
        .dma_ctrl = SF32LB58X_DMA_1,
        .dma_rx_req = SF32LB58X_REQ_USART2_RX,
    }, {
        .base = SF32LB58X_USART3_BASE,
        .irq = SF32LB58X_IRQ_USART3,
        .dma_ctrl = SF32LB58X_DMA_1,
        .dma_rx_req = SF32LB58X_REQ_USART3_RX,
    }, {
        .base = SF32LB58X_USART4_BASE,
        .irq = SF32LB58X_IRQ_USART4,
        .dma_ctrl = SF32LB58X_DMA_3,
        .dma_rx_req = SF32LB58X_REQ_USART4_RX,
    }, {
        .base = SF32LB58X_USART5_BASE,
        .irq = SF32LB58X_IRQ_USART5,
        .dma_ctrl = SF32LB58X_DMA_3,
        .dma_rx_req = SF32LB58X_REQ_USART5_RX,
    }, {
        .base = SF32LB58X_USART6_BASE,
        .irq = SF32LB58X_IRQ_USART6,
        .dma_ctrl = SF32LB58X_DMA_3,
        .dma_rx_req = SF32LB58X_REQ_USART6_RX,
    },
};

const unsigned sf32lb58x_num_usarts = ARRAY_SIZE(sf32lb58x_usarts);

/*
 * All seven I2C controllers. I2C4 sits in HPSYS well away from I2C1-3 and is
 * the numbering exception: its line is 115, above all of them. I2C5-7 are in
 * LPSYS and numbered below both. The table carries the numbers rather than
 * deriving them.
 */
const Sf32lb58xI2c sf32lb58x_i2cs[] = {
    {
        .base = SF32LB58X_I2C1_BASE,
        .irq = SF32LB58X_IRQ_I2C1,
    }, {
        .base = SF32LB58X_I2C2_BASE,
        .irq = SF32LB58X_IRQ_I2C2,
    }, {
        .base = SF32LB58X_I2C3_BASE,
        .irq = SF32LB58X_IRQ_I2C3,
    }, {
        .base = SF32LB58X_I2C4_BASE,
        .irq = SF32LB58X_IRQ_I2C4,
    }, {
        .base = SF32LB58X_I2C5_BASE,
        .irq = SF32LB58X_IRQ_I2C5,
    }, {
        .base = SF32LB58X_I2C6_BASE,
        .irq = SF32LB58X_IRQ_I2C6,
    }, {
        .base = SF32LB58X_I2C7_BASE,
        .irq = SF32LB58X_IRQ_I2C7,
    },
};

const unsigned sf32lb58x_num_i2cs = ARRAY_SIZE(sf32lb58x_i2cs);

static void sf32lb58x_periph_register_types(void)
{
    unsigned i;

    for (i = 0; i < ARRAY_SIZE(sf32lb58x_banks); i++) {
        sifli_regbank_register(&sf32lb58x_banks[i]);
    }
}

type_init(sf32lb58x_periph_register_types)
