/*
 * SiFli SF32LB57x SoC definitions
 *
 * Addresses and interrupt numbers are taken verbatim from the SiFli SDK:
 *   drivers/cmsis/sf32lb57x/mem_map.h
 *   drivers/cmsis/sf32lb57x/register.h
 *
 * This header is series-specific on purpose, as sf32lb52x.h and
 * sf32lb56x.h are. 57x keeps the 52x peripheral window layout -- HPSYS at
 * 0x5000_0000, LPSYS at 0x4000_0000 -- but it does not follow 52x in
 * everything: its RCC keeps the set/clear aliases the tick clock is derived
 * through, while its always-on blocks and its EPIC are laid out differently.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef HW_ARM_SF32LB57X_H
#define HW_ARM_SF32LB57X_H

#include "qemu/units.h"

/*
 * The QSPI XIP windows. The code flash is on MPI3 for the boards in the SDK,
 * so the default below is all a machine usually needs. MPI1 carries PSRAM on
 * the same boards; its CBUS window is 32 MB wide (QSPI1_MAX_SIZE).
 */
#define SF32LB57X_QSPI1_MEM_BASE    0x10000000ULL
#define SF32LB57X_QSPI1_WINDOW_SIZE 0x02000000ULL
#define SF32LB57X_QSPI2_MEM_BASE    0x12000000ULL
#define SF32LB57X_QSPI3_MEM_BASE    0x14000000ULL

/*
 * Default boot code partition. The n16r8 board's ptab puts the HCPU image at
 * MPI3 + 0x20000 (the first 128K is left for the boot loader), and its
 * max_size is 7 MB. The machine loads a raw image here and points the vector
 * table at it; an ELF is loaded at the addresses it was linked for, which the
 * SDK derives from the same partition.
 */
#define SF32LB57X_FLASH_BASE        0x14020000ULL
#define SF32LB57X_FLASH_SIZE        (7 * MiB)

/*
 * The clock the firmware runs at. HAL_RCC_GetSysCLKFreq() returns 48 MHz
 * unless CSR.SEL_SYS selects DLL1, and the RCC table makes it read back that
 * way without consulting the PLL. If this and the register state disagree,
 * every delay in the firmware is wrong by the ratio.
 */
#define SF32LB57X_HXT48_FRQ         48000000ULL
#define SF32LB57X_HRC48_FRQ         48000000ULL

/* The 32 kHz crystal: the rate GTIMR counts at. */
#define SF32LB57X_LXT_FRQ           32768ULL

/*
 * On-chip RAM: HPSYS RAM0 (128K, also DTCM) + RAM1 (128K) + RAM2 (256K),
 * contiguous from 0x2000_0000. The LCPU's SRAM is a separate 64K window at
 * 0x2040_0000; the HCPU firmware reads the patch RAM inside it at boot.
 */
#define SF32LB57X_SRAM_BASE         0x20000000ULL
#define SF32LB57X_SRAM_SIZE         (512 * KiB)
#define SF32LB57X_LPSYS_SRAM_BASE   0x20400000ULL
#define SF32LB57X_LPSYS_SRAM_SIZE   (64 * KiB)

/*
 * Off-chip PSRAM. MPI1 carries 8 MB on the QSPI acceptance board and 4 MB
 * on the EPD one (BSP_QSPI1_MEM_SIZE's default); MPI2 carries 4 MB on both
 * boards, which is where the EPD driver keeps its mixed grey framebuffer.
 * Both are board properties: -M sf32lb57x,psram-size=...,psram2-size=...
 */
#define SF32LB57X_PSRAM_BASE        0x60000000ULL
#define SF32LB57X_PSRAM_SIZE        (8 * MiB)
#define SF32LB57X_PSRAM2_BASE       0x62000000ULL
#define SF32LB57X_PSRAM2_SIZE       (4 * MiB)

/* Peripheral windows. HPSYS and LPSYS keep the 52x addresses. */
#define SF32LB57X_HPSYS_BASE        0x50000000ULL

/* Peripheral base addresses (register.h) */
#define SF32LB57X_USART1_BASE       0x50084000ULL
#define SF32LB57X_USART2_BASE       0x50085000ULL
#define SF32LB57X_USART3_BASE       0x50086000ULL
#define SF32LB57X_USART4_BASE       0x40005000ULL
#define SF32LB57X_USART5_BASE       0x40006000ULL
#define SF32LB57X_GPTIM1_BASE       0x50090000ULL
#define SF32LB57X_GPTIM2_BASE       0x500b0000ULL
#define SF32LB57X_DMAC1_BASE        0x50081000ULL
#define SF32LB57X_DMAC2_BASE        0x40001000ULL
#define SF32LB57X_GPIO1_BASE        0x500a0000ULL
#define SF32LB57X_I2C1_BASE         0x5009c000ULL
#define SF32LB57X_I2C2_BASE         0x5009d000ULL
#define SF32LB57X_I2C3_BASE         0x5009e000ULL
#define SF32LB57X_I2C4_BASE         0x5009f000ULL
#define SF32LB57X_LCDC1_BASE        0x50008000ULL
#define SF32LB57X_EZIP1_BASE        0x50006000ULL
#define SF32LB57X_EPIC_BASE         0x50007000ULL
#define SF32LB57X_MPI1_BASE         0x50041000ULL
#define SF32LB57X_MPI2_BASE         0x50042000ULL
#define SF32LB57X_MPI3_BASE         0x50043000ULL
#define SF32LB57X_HPSYS_RCC_BASE    0x50000000ULL
#define SF32LB57X_LPSYS_RCC_BASE    0x40000000ULL
#define SF32LB57X_HPSYS_CFG_BASE    0x5000b000ULL
#define SF32LB57X_HPSYS_AON_BASE    0x500c0000ULL
#define SF32LB57X_LPSYS_AON_BASE    0x40040000ULL
#define SF32LB57X_PMUC_BASE         0x500ca000ULL
#define SF32LB57X_RTC_BASE          0x500cb000ULL
#define SF32LB57X_AUDPRC_BASE       0x50087000ULL
#define SF32LB57X_AUDCODEC_BASE     0x50088000ULL
#define SF32LB57X_BT_MAC_BASE       0x40090000ULL
#define SF32LB57X_EFUSEC_BASE       0x5000c000ULL
#define SF32LB57X_AES_BASE          0x5000d000ULL

/* The USARTs are split across the two buses: 1-3 sit in HPSYS, 4-5 in LPSYS. */
#define SF32LB57X_IRQ_USART4        12
#define SF32LB57X_IRQ_USART5        13

/* Descriptions of the peripherals the machine instantiates. */
typedef struct Sf32lb57xRegBank {
    const char *bank;   /* name of the sifli-regbank table to instantiate */
    uint64_t base;
} Sf32lb57xRegBank;

/* Which DMA controller serves a peripheral; SF32LB57X_DMA_NONE for neither. */
#define SF32LB57X_DMA_NONE          0
#define SF32LB57X_DMA_1             1
#define SF32LB57X_DMA_2             2

/*
 * DMA request numbers -- the value firmware writes into CSELRn.CnS to make a
 * channel serve a given peripheral. Transcribed from the SDK's
 * customer/boards/include/config/sf32lb57x/dma_config.h. The numbering is the
 * same as 52x for everything this machine wires; the additional PTM1 and PWM1
 * lines are left out rather than guessed at.
 */

/* Served by DMAC1 (HPSYS). */
#define SF32LB57X_REQ_FLASH1          0
#define SF32LB57X_REQ_FLASH2          1
#define SF32LB57X_REQ_FLASH3          2
#define SF32LB57X_REQ_I2C4            3
#define SF32LB57X_REQ_USART1_TX       4
#define SF32LB57X_REQ_USART1_RX       5
#define SF32LB57X_REQ_USART2_TX       6
#define SF32LB57X_REQ_USART2_RX       7
#define SF32LB57X_REQ_GPTIM1_UPDATE   8
#define SF32LB57X_REQ_GPTIM1_TRIGGER  9
#define SF32LB57X_REQ_GPTIM1_CC1      10
#define SF32LB57X_REQ_GPTIM1_CC2      11
#define SF32LB57X_REQ_GPTIM1_CC3      12
#define SF32LB57X_REQ_GPTIM1_CC4      13
#define SF32LB57X_REQ_PWMT1_UPDATE    SF32LB57X_REQ_GPTIM1_UPDATE
#define SF32LB57X_REQ_PWMT1_TRIGGER   SF32LB57X_REQ_GPTIM1_TRIGGER
#define SF32LB57X_REQ_PWMT1_CC1       SF32LB57X_REQ_GPTIM1_CC1
#define SF32LB57X_REQ_PWMT1_CC2       SF32LB57X_REQ_GPTIM1_CC2
#define SF32LB57X_REQ_PWMT1_CC3       SF32LB57X_REQ_GPTIM1_CC3
#define SF32LB57X_REQ_PWMT1_CC4       SF32LB57X_REQ_GPTIM1_CC4
#define SF32LB57X_REQ_BTIM1           14
#define SF32LB57X_REQ_BTIM2           15
#define SF32LB57X_REQ_ATIM1_UPDATE    16
#define SF32LB57X_REQ_ATIM1_TRIGGER   17
#define SF32LB57X_REQ_ATIM1_CC1       18
#define SF32LB57X_REQ_ATIM1_CC2       19
#define SF32LB57X_REQ_ATIM1_CC3       20
#define SF32LB57X_REQ_ATIM1_CC4       21
#define SF32LB57X_REQ_PWMA1_UPDATE    SF32LB57X_REQ_ATIM1_UPDATE
#define SF32LB57X_REQ_PWMA1_TRIGGER   SF32LB57X_REQ_ATIM1_TRIGGER
#define SF32LB57X_REQ_PWMA1_CC1       SF32LB57X_REQ_ATIM1_CC1
#define SF32LB57X_REQ_PWMA1_CC2       SF32LB57X_REQ_ATIM1_CC2
#define SF32LB57X_REQ_PWMA1_CC3       SF32LB57X_REQ_ATIM1_CC3
#define SF32LB57X_REQ_PWMA1_CC4       SF32LB57X_REQ_ATIM1_CC4
#define SF32LB57X_REQ_I2C1            22
#define SF32LB57X_REQ_I2C2            23
#define SF32LB57X_REQ_I2C3            24
#define SF32LB57X_REQ_ATIM1_COM       25
#define SF32LB57X_REQ_USART3_TX       26
#define SF32LB57X_REQ_USART3_RX       27
#define SF32LB57X_REQ_SPI1_TX         28
#define SF32LB57X_REQ_SPI1_RX         29
#define SF32LB57X_REQ_SPI2_TX         30
#define SF32LB57X_REQ_SPI2_RX         31

/* Served by DMAC2 (LPSYS). */
#define SF32LB57X_REQ_USART4_TX       0
#define SF32LB57X_REQ_USART4_RX       1
#define SF32LB57X_REQ_USART5_TX       2
#define SF32LB57X_REQ_USART5_RX       3
#define SF32LB57X_REQ_BTIM3           6
#define SF32LB57X_REQ_BTIM4           7

typedef struct Sf32lb57xDma {
    unsigned id;        /* SF32LB57X_DMA_1 or _2 */
    uint64_t base;
    unsigned irq;       /* interrupt number of channel 1 */
} Sf32lb57xDma;

typedef struct Sf32lb57xUsart {
    uint64_t base;
    unsigned irq;
    /*
     * The DMA request the receiver is wired to, and on which controller.
     * From the board's dma_config.h; a USART with SF32LB57X_DMA_NONE has no
     * request line and its dma_rx_req is not looked at.
     */
    unsigned dma_ctrl;
    unsigned dma_rx_req;
} Sf32lb57xUsart;

extern const Sf32lb57xRegBank sf32lb57x_reg_banks[];
extern const unsigned sf32lb57x_num_reg_banks;
extern const Sf32lb57xDma sf32lb57x_dmas[];
extern const unsigned sf32lb57x_num_dmas;
extern const Sf32lb57xUsart sf32lb57x_usarts[];
extern const unsigned sf32lb57x_num_usarts;

typedef struct Sf32lb57xI2c {
    uint64_t base;
    unsigned irq;
} Sf32lb57xI2c;

extern const Sf32lb57xI2c sf32lb57x_i2cs[];
extern const unsigned sf32lb57x_num_i2cs;

/*
 * External interrupt numbers (IRQn_Type, HCPU side). The set this machine
 * uses is the 52x one; the series also has lines above 98 (PWM1 at 105), so
 * the NVIC is sized past them.
 */
#define SF32LB57X_IRQ_DMA_NUM       8
#define SF32LB57X_IRQ_DMAC1_CH1     50
#define SF32LB57X_IRQ_DMAC2_CH1     2
#define SF32LB57X_IRQ_USART1        59
#define SF32LB57X_IRQ_SPI1          60
#define SF32LB57X_IRQ_I2C1          61
#define SF32LB57X_IRQ_EPIC          62
#define SF32LB57X_IRQ_LCDC1         63
#define SF32LB57X_IRQ_AES           67
#define SF32LB57X_IRQ_GPTIM1        70
#define SF32LB57X_IRQ_GPTIM2        71
#define SF32LB57X_IRQ_USART2        74
#define SF32LB57X_IRQ_SPI2          75
#define SF32LB57X_IRQ_I2C2          76
/* I2C4's line sits below I2C3's; the numbering is not in address order. */
#define SF32LB57X_IRQ_I2C4          78
#define SF32LB57X_IRQ_GPIO1         84
#define SF32LB57X_IRQ_MPI1          85
#define SF32LB57X_IRQ_MPI2          86
#define SF32LB57X_IRQ_MPI3          87
#define SF32LB57X_IRQ_EZIP          89
#define SF32LB57X_IRQ_I2C3          93
#define SF32LB57X_IRQ_USART3        95

/*
 * Number of NVIC external interrupt lines. The highest line this series
 * defines is PWM1_IRQn = 105; armv7m's limit is 496.
 */
#define SF32LB57X_NUM_IRQ           106

/*
 * Numbers that differ between series (check before use on another series):
 *   LPTIM2: 52x/57x = 47, 56x/58x = 42
 *   GPIO2 : 52x/57x = 20, 56x/58x = 35
 *   GPADC : 52x/57x = 65, 56x/58x = 28
 */

#endif /* HW_ARM_SF32LB57X_H */
