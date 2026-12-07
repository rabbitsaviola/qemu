/*
 * SiFli SF32LB56x SoC definitions
 *
 * Addresses and interrupt numbers are taken verbatim from the SiFli SDK:
 *   drivers/cmsis/sf32lb56x/mem_map.h
 *   drivers/cmsis/sf32lb56x/register.h
 *
 * This header is series-specific on purpose, and deliberately does not share
 * anything with sf32lb52x.h. The two series swap their HPSYS and LPSYS
 * peripheral windows -- 52x has HPSYS at 0x5000_0000 and LPSYS at 0x4000_0000,
 * 56x the other way round -- so every address below would have to be written
 * twice anyway. The structs at the bottom are separate types for the same
 * reason: sharing them would mean one header that is really two.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef HW_ARM_SF32LB56X_H
#define HW_ARM_SF32LB56X_H

#include "qemu/units.h"

/*
 * The QSPI XIP windows. Unlike 52x, where the boot flash can sit on either of
 * two controllers and is therefore a machine property, the 56x parts put the
 * code flash on MPI3, so the default below is all a machine usually needs.
 */
#define SF32LB56X_QSPI1_MEM_BASE    0x10000000ULL
/* MPI1's address window, from QSPI1_MAX_SIZE in the SDK's mem_map.h. */
#define SF32LB56X_QSPI1_WINDOW_SIZE 0x00400000ULL
#define SF32LB56X_QSPI2_MEM_BASE    0x10800000ULL
#define SF32LB56X_QSPI3_MEM_BASE    0x14000000ULL
#define SF32LB56X_QSPI5_MEM_BASE    0x1C000000ULL

/*
 * Default size of the XIP window, used when the machine is not told otherwise
 * via -M sf32lb56x,flash-size=...
 *
 * The QSPI3 address window is 128 MB, but the part the acceptance board fits
 * carries a 16 MB NOR and lays a 2 MB code partition at its start (its
 * ptab.yaml). Sizing to the part rather than to the window keeps the machine
 * from allocating 128 MB of host memory for a ROM the firmware uses 2 MB of.
 */
#define SF32LB56X_FLASH_SIZE        (16 * MiB)

/*
 * The clock the firmware runs at, and therefore the one the machine must
 * clock SysTick from.
 *
 * Not free to choose: HAL_RCC_GetSysCLKFreq() (bf0_hal_rcc.c:1570) returns
 * 48 MHz unless CSR.SEL_SYS selects DLL1, and the RCC table in
 * hw/arm/sf32lb56x-periph.c is set up so that it reads back that way without
 * consulting the PLL. If this and the register state disagree, every delay in
 * the firmware is wrong by the ratio.
 *
 * The DLL1 step is the same on 56x as on 52x: stg * 24 MHz + 24 MHz
 * (bf0_hal_rcc.c:1217), and HAL_RCC_GetHCLKFreq() (:1586) divides the result
 * by CFGR.HDIV, treating a zero as one. HAL_RCC_HCPU_ConfigHCLK() (:2906)
 * accepts only 240, 288 or 312 MHz and asserts on anything else, so those are
 * the rates the model has to be able to report.
 */
#define SF32LB56X_HXT48_FRQ         48000000ULL
#define SF32LB56X_HRC48_FRQ         48000000ULL

/*
 * The 32 kHz crystal: the rate GTIMR counts at.
 */
#define SF32LB56X_LXT_FRQ           32768ULL

/*
 * The tick clock, and the one thing about 56x's clock tree that is genuinely
 * different from 52x.
 *
 * 52x has no HP tick clock unless the firmware is built with
 * SYSTICK_HIGH_PRICISION_FIXED_CLK_SUPPORT, which is defined only for 52x/57x
 * (drv_common.c:49). Everything else falls through to the branch that, when
 * BSP_PM_FREQ_SCALING is set, configures SysTick from HAL_LPTIM_GetFreq() / 2
 * with CLKSOURCE clear (drv_common.c:126). On 52x that branch is dead code and
 * on 56x it is live, so the machine has to publish the clock even though the
 * board in the SDK does not currently select it.
 *
 * The rate is LXT / 2: HAL_LPTIM_GetFreq() returns LXT_FREQ when the crystal
 * is up (drv_common.c:398) and the caller halves it. Nothing in the HAL writes
 * RCC_CSR.SEL_LPTIM, so the source stays at its reset value and the model can
 * set this once rather than tracking writes.
 */
#define SF32LB56X_LPTIM_DIV2_FRQ    16384ULL

/*
 * On-chip RAM, as one region.
 *
 * HPSYS RAM0 (128K, also DTCM) + RAM1 (128K) + RAM2 (256K) + RAM3 (288K); RAM2
 * ends exactly where RAM3 starts (0x2008_0000), so the four are contiguous and
 * a single region describes them. Sized to the part rather than to the
 * firmware's link.lds, so running out of memory shows up as it would on
 * hardware.
 */
#define SF32LB56X_SRAM_BASE         0x20000000ULL
#define SF32LB56X_SRAM_SIZE         (800 * KiB)

/*
 * The LCPU's RAM and its SRAM, which are two different windows onto the same
 * silicon and both appear in mem_map.h. The HCPU firmware does not run from
 * them, but it does read the patch RAM at boot, so leaving them unmapped makes
 * the first access fault rather than read zero.
 */
#define SF32LB56X_LPSYS_RAM_BASE    0x203FC000ULL
#define SF32LB56X_LPSYS_RAM_SIZE    (96 * KiB)
#define SF32LB56X_LPSYS_SRAM_BASE   0x20400000ULL
#define SF32LB56X_LPSYS_SRAM_SIZE   (128 * KiB)

/*
 * Off-chip PSRAM, on MPI1, in Xccela mode (the board's BSP_MPI1_MODE_3).
 *
 * mem_map.h hangs the size off BSP_QSPI1_MEM_SIZE (:190), which the
 * acceptance board does not set, so it takes Kconfig_drv's `default 8` -- the
 * chip is an SF32LB566VCB36, not one of the parts with a larger SiP. That is
 * the number the firmware's own PSRAM_SIZE macro ends up with, so it is the
 * one the model has to offer. (The board's name says r12: 8 MB of Xccela plus
 * the 4 MB legacy PSRAM on MPI2, which is a separate window.)
 *
 * Still a board property, -M sf32lb56x,psram-size=..., as on 52x.
 */
#define SF32LB56X_PSRAM_BASE        0x60000000ULL
#define SF32LB56X_PSRAM_SIZE        (8 * MiB)

/*
 * Peripheral windows. Note that HPSYS and LPSYS are the other way round from
 * 52x, and that the split is not by peripheral number: I2C4 is in HPSYS while
 * I2C5-7 are in LPSYS, and USART4-6 are in LPSYS while USART1-3 are in HPSYS.
 */
#define SF32LB56X_HPSYS_BASE        0x40000000ULL

/* Peripheral base addresses (register.h) */
#define SF32LB56X_USART1_BASE       0x40004000ULL
#define SF32LB56X_USART2_BASE       0x40005000ULL
#define SF32LB56X_USART3_BASE       0x40029000ULL
#define SF32LB56X_USART4_BASE       0x50005000ULL
#define SF32LB56X_USART5_BASE       0x50006000ULL
#define SF32LB56X_USART6_BASE       0x50007000ULL
#define SF32LB56X_GPTIM1_BASE       0x40010000ULL
#define SF32LB56X_GPTIM2_BASE       0x40011000ULL
#define SF32LB56X_GPTIM3_BASE       0x50010000ULL
#define SF32LB56X_GPTIM4_BASE       0x50011000ULL
#define SF32LB56X_GPTIM5_BASE       0x50012000ULL
#define SF32LB56X_BTIM1_BASE        0x40012000ULL
#define SF32LB56X_BTIM2_BASE        0x40013000ULL
#define SF32LB56X_BTIM3_BASE        0x50013000ULL
#define SF32LB56X_BTIM4_BASE        0x50014000ULL
#define SF32LB56X_ATIM1_BASE        0x40023000ULL
#define SF32LB56X_DMAC1_BASE        0x40001000ULL
#define SF32LB56X_DMAC2_BASE        0x50001000ULL
#define SF32LB56X_CRC1_BASE         0x40088000ULL
#define SF32LB56X_GPIO1_BASE        0x40080000ULL
#define SF32LB56X_GPIO2_BASE        0x50080000ULL
#define SF32LB56X_I2C1_BASE         0x4001c000ULL
#define SF32LB56X_I2C2_BASE         0x4001d000ULL
#define SF32LB56X_I2C3_BASE         0x40022000ULL
#define SF32LB56X_I2C4_BASE         0x4002f000ULL
#define SF32LB56X_LCDC1_BASE        0x40008000ULL
#define SF32LB56X_EXTDMA_BASE       0x40017000ULL
#define SF32LB56X_AES_BASE          0x4000d000ULL
#define SF32LB56X_PTC1_BASE         0x40020000ULL
#define SF32LB56X_SPI1_BASE         0x40015000ULL
#define SF32LB56X_SPI2_BASE         0x40016000ULL
#define SF32LB56X_EZIP1_BASE        0x40006000ULL
#define SF32LB56X_EPIC_BASE         0x40007000ULL
#define SF32LB56X_MPI1_BASE         0x40081000ULL
#define SF32LB56X_MPI2_BASE         0x40082000ULL
#define SF32LB56X_MPI3_BASE         0x40083000ULL
/*
 * MPI5 is in LPSYS and carries the SiP's own boot flash (QSPI5, the 1 MB NOR
 * at 0x1C000000 that mem_map.h calls FLASH_BASE_ADDR). The board does not
 * enable it, but the HAL's flash driver still programs commands through it
 * during start-up and spins on the status register, so a machine that leaves
 * it unmapped hangs before it can print anything.
 */
#define SF32LB56X_MPI5_BASE         0x50081000ULL
#define SF32LB56X_HPSYS_RCC_BASE    0x40000000ULL
#define SF32LB56X_LPSYS_RCC_BASE    0x50000000ULL
#define SF32LB56X_HPSYS_CFG_BASE    0x4000b000ULL
#define SF32LB56X_HPSYS_AON_BASE    0x40040000ULL
#define SF32LB56X_LPSYS_AON_BASE    0x50040000ULL
#define SF32LB56X_PMUC_BASE         0x5004a000ULL
#define SF32LB56X_RTC_BASE          0x5004b000ULL
#define SF32LB56X_AUDPRC_BASE       0x40025000ULL
/*
 * 56x has two codecs where 52x has one. The LP one is the one this model
 * answers: the PLL calibration the HAL waits on is in AUDCODEC_LP
 * (bf0_hal_audcodec.c:203), and a read of the HP instance would otherwise
 * land on nothing.
 */
#define SF32LB56X_AUDCODEC_BASE     0x50018000ULL

/*
 * The USARTs are split across the two buses: 1-3 sit in HPSYS, 4-6 in LPSYS.
 * Their interrupt numbers are not contiguous either.
 */
#define SF32LB56X_IRQ_USART4        12
#define SF32LB56X_IRQ_USART5        13
#define SF32LB56X_IRQ_USART6        14

/* Descriptions of the peripherals the machine instantiates. */
typedef struct Sf32lb56xRegBank {
    const char *bank;   /* name of the sifli-regbank table to instantiate */
    uint64_t base;
} Sf32lb56xRegBank;

/* Which DMA controller serves a peripheral; SF32LB56X_DMA_NONE for neither. */
#define SF32LB56X_DMA_NONE          0
#define SF32LB56X_DMA_1             1
#define SF32LB56X_DMA_2             2

/*
 * DMA request numbers -- the value firmware writes into CSELRn.CnS to make a
 * channel serve a given peripheral. Transcribed from the SDK's
 * customer/boards/include/config/sf32lb56x/dma_config.h, which calls the same
 * signals UARTn_*_DMA_REQUEST; the PWMT/PWMA entries there are aliases for the
 * PWM mode of the same timer, kept so a lookup by either name works.
 *
 * A number means nothing on its own: it is an index into one controller's
 * request table, and the numbering restarts at zero for each. Two things about
 * this series are worth knowing before reading the tables. I2C4 is on DMAC1,
 * not on the LPSYS controller that serves the other high-numbered I2Cs; and
 * GPTIM2's CC2/CC3/CC4 are numbered 54-56 while its CC1 is 45, so the run is
 * not contiguous -- that is the SDK's numbering, not a transcription slip.
 */

/* Served by DMAC1 (HPSYS). */
#define SF32LB56X_REQ_FLASH1          0
#define SF32LB56X_REQ_FLASH2          1
#define SF32LB56X_REQ_FLASH3          2
#define SF32LB56X_REQ_I2C4            3
#define SF32LB56X_REQ_USART1_TX       4
#define SF32LB56X_REQ_USART1_RX       5
#define SF32LB56X_REQ_USART2_TX       6
#define SF32LB56X_REQ_USART2_RX       7
#define SF32LB56X_REQ_GPTIM1_UPDATE   8
#define SF32LB56X_REQ_GPTIM1_TRIGGER  9
#define SF32LB56X_REQ_GPTIM1_CC1      10
#define SF32LB56X_REQ_GPTIM1_CC2      11
#define SF32LB56X_REQ_GPTIM1_CC3      12
#define SF32LB56X_REQ_GPTIM1_CC4      13
#define SF32LB56X_REQ_PWMT1_UPDATE    SF32LB56X_REQ_GPTIM1_UPDATE
#define SF32LB56X_REQ_PWMT1_TRIGGER   SF32LB56X_REQ_GPTIM1_TRIGGER
#define SF32LB56X_REQ_PWMT1_CC1       SF32LB56X_REQ_GPTIM1_CC1
#define SF32LB56X_REQ_PWMT1_CC2       SF32LB56X_REQ_GPTIM1_CC2
#define SF32LB56X_REQ_PWMT1_CC3       SF32LB56X_REQ_GPTIM1_CC3
#define SF32LB56X_REQ_PWMT1_CC4       SF32LB56X_REQ_GPTIM1_CC4
#define SF32LB56X_REQ_BTIM1           14
#define SF32LB56X_REQ_BTIM2           15
#define SF32LB56X_REQ_ATIM1_UPDATE    16
#define SF32LB56X_REQ_ATIM1_TRIGGER   17
#define SF32LB56X_REQ_ATIM1_CC1       18
#define SF32LB56X_REQ_ATIM1_CC2       19
#define SF32LB56X_REQ_ATIM1_CC3       20
#define SF32LB56X_REQ_ATIM1_CC4       21
#define SF32LB56X_REQ_PWMA1_UPDATE    SF32LB56X_REQ_ATIM1_UPDATE
#define SF32LB56X_REQ_PWMA1_TRIGGER   SF32LB56X_REQ_ATIM1_TRIGGER
#define SF32LB56X_REQ_PWMA1_CC1       SF32LB56X_REQ_ATIM1_CC1
#define SF32LB56X_REQ_PWMA1_CC2       SF32LB56X_REQ_ATIM1_CC2
#define SF32LB56X_REQ_PWMA1_CC3       SF32LB56X_REQ_ATIM1_CC3
#define SF32LB56X_REQ_PWMA1_CC4       SF32LB56X_REQ_ATIM1_CC4
#define SF32LB56X_REQ_I2C1            22
#define SF32LB56X_REQ_I2C2            23
#define SF32LB56X_REQ_I2C3            24
#define SF32LB56X_REQ_ATIM1_COM       25
#define SF32LB56X_REQ_USART3_TX       26
#define SF32LB56X_REQ_USART3_RX       27
#define SF32LB56X_REQ_SPI1_TX         28
#define SF32LB56X_REQ_SPI1_RX         29
#define SF32LB56X_REQ_SPI2_TX         30
#define SF32LB56X_REQ_SPI2_RX         31
#define SF32LB56X_REQ_I2S_TX          32
#define SF32LB56X_REQ_I2S_RX          33
#define SF32LB56X_REQ_SCI_TX          34
#define SF32LB56X_REQ_SCI_RX          35
#define SF32LB56X_REQ_PDM1_L          36
#define SF32LB56X_REQ_PDM1_R          37
#define SF32LB56X_REQ_PDM2_L          38
#define SF32LB56X_REQ_PDM2_R          39
/* 40 is unused in the SDK's table. */
#define SF32LB56X_REQ_AUDCODEC_DAC0   41
#define SF32LB56X_REQ_AUDCODEC_DAC1   42
#define SF32LB56X_REQ_GPTIM2_UPDATE   43
#define SF32LB56X_REQ_GPTIM2_TRIGGER  44
#define SF32LB56X_REQ_PWMT2_UPDATE    SF32LB56X_REQ_GPTIM2_UPDATE
#define SF32LB56X_REQ_PWMT2_TRIGGER   SF32LB56X_REQ_GPTIM2_TRIGGER
#define SF32LB56X_REQ_GPTIM2_CC1      45
#define SF32LB56X_REQ_PWMT2_CC1       SF32LB56X_REQ_GPTIM2_CC1
#define SF32LB56X_REQ_AUDPRC_TX_OUT1  46
#define SF32LB56X_REQ_AUDPRC_TX_OUT0  47
#define SF32LB56X_REQ_AUDPRC_TX3      48
#define SF32LB56X_REQ_AUDPRC_TX2      49
#define SF32LB56X_REQ_AUDPRC_TX1      50
#define SF32LB56X_REQ_AUDPRC_TX0      51
#define SF32LB56X_REQ_AUDPRC_RX1      52
#define SF32LB56X_REQ_AUDPRC_RX0      53
#define SF32LB56X_REQ_GPTIM2_CC2      54
#define SF32LB56X_REQ_GPTIM2_CC3      55
#define SF32LB56X_REQ_GPTIM2_CC4      56
#define SF32LB56X_REQ_PWMT2_CC2       SF32LB56X_REQ_GPTIM2_CC2
#define SF32LB56X_REQ_PWMT2_CC3       SF32LB56X_REQ_GPTIM2_CC3
#define SF32LB56X_REQ_PWMT2_CC4       SF32LB56X_REQ_GPTIM2_CC4
#define SF32LB56X_REQ_SDMMC2          57

/* Served by DMAC2 (LPSYS). */
#define SF32LB56X_REQ_USART4_TX       0
#define SF32LB56X_REQ_USART4_RX       1
#define SF32LB56X_REQ_USART5_TX       2
#define SF32LB56X_REQ_USART5_RX       3
#define SF32LB56X_REQ_USART6_TX       4
#define SF32LB56X_REQ_USART6_RX       5
#define SF32LB56X_REQ_BTIM3           6
#define SF32LB56X_REQ_BTIM4           7

typedef struct Sf32lb56xDma {
    unsigned id;        /* SF32LB56X_DMA_1 or _2 */
    uint64_t base;
    unsigned irq;       /* interrupt number of channel 1 */
} Sf32lb56xDma;

typedef struct Sf32lb56xUsart {
    uint64_t base;
    unsigned irq;
    /*
     * The DMA request the receiver is wired to, and on which controller.
     * From the board's dma_config.h; a USART with SF32LB56X_DMA_NONE has no
     * request line and its dma_rx_req is not looked at.
     */
    unsigned dma_ctrl;
    unsigned dma_rx_req;
} Sf32lb56xUsart;

extern const Sf32lb56xRegBank sf32lb56x_reg_banks[];
extern const unsigned sf32lb56x_num_reg_banks;
extern const Sf32lb56xDma sf32lb56x_dmas[];
extern const unsigned sf32lb56x_num_dmas;
extern const Sf32lb56xUsart sf32lb56x_usarts[];
extern const unsigned sf32lb56x_num_usarts;

typedef struct Sf32lb56xI2c {
    uint64_t base;
    unsigned irq;
} Sf32lb56xI2c;

extern const Sf32lb56xI2c sf32lb56x_i2cs[];
extern const unsigned sf32lb56x_num_i2cs;

/*
 * External interrupt numbers (IRQn_Type, HCPU side).
 *
 * Most of these are the same numbers 52x uses, but the ones that are not are
 * worth listing: the three low-power timers, GPIO2 and the GPADC all move, and
 * MPI3 has no line of its own -- it shares QSPI3's.
 */
/*
 * Each DMA controller interrupts on one line per channel, numbered
 * consecutively from the first.
 */
#define SF32LB56X_IRQ_DMA_NUM       8
#define SF32LB56X_IRQ_DMAC1_CH1     50
#define SF32LB56X_IRQ_DMAC2_CH1     2
#define SF32LB56X_IRQ_USART1        59
#define SF32LB56X_IRQ_SPI1          60
#define SF32LB56X_IRQ_I2C1          61
#define SF32LB56X_IRQ_EPIC          62
#define SF32LB56X_IRQ_LCDC1         63
#define SF32LB56X_IRQ_PTC1          68
#define SF32LB56X_IRQ_EXTDMA        77
#define SF32LB56X_IRQ_AES           67
#define SF32LB56X_IRQ_GPTIM1        70
#define SF32LB56X_IRQ_BTIM1         72
#define SF32LB56X_IRQ_USART2        74
#define SF32LB56X_IRQ_SPI2          75
#define SF32LB56X_IRQ_I2C2          76
/* I2C4's line sits below I2C3's; the numbering is not in address order. */
#define SF32LB56X_IRQ_I2C4          78
#define SF32LB56X_IRQ_GPIO1         84
/* MPI1-3 have no interrupt of their own; they answer on the QSPI lines. */
#define SF32LB56X_IRQ_MPI1          85
#define SF32LB56X_IRQ_MPI2          86
#define SF32LB56X_IRQ_MPI3          87
#define SF32LB56X_IRQ_EZIP          89
#define SF32LB56X_IRQ_I2C3          93
#define SF32LB56X_IRQ_USART3        95

/*
 * Number of NVIC external interrupt lines to instantiate.
 * The highest number used is FACC1_IRQn = 98 -- the same count as 52x, where
 * 98 is SECU1, a peripheral this series does not have. armv7m's limit is 496.
 */
#define SF32LB56X_NUM_IRQ           99

/*
 * Numbers that differ between series (check before use on another series):
 *   LPTIM2: 52x/57x = 47, 56x/58x = 42
 *   GPIO2 : 52x = 20,      56x/58x = 35
 *   GPADC : 52x/57x = 65,  56x/58x = 28
 *   MPI5  : 56x = 36, and MPI1-3 use the QSPI1-3 lines at 85-87
 */

#endif /* HW_ARM_SF32LB56X_H */
