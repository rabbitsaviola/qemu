/*
 * SiFli SF32LB58x SoC definitions
 *
 * Addresses and interrupt numbers are taken verbatim from the SiFli SDK:
 *   drivers/cmsis/sf32lb58x/mem_map.h
 *   drivers/cmsis/sf32lb58x/register.h
 *
 * This header is series-specific on purpose. 58x keeps the 56x peripheral
 * window layout -- HPSYS at 0x4000_0000, LPSYS at 0x5000_0000 -- but it adds
 * a third DMA controller, a fourth MPI window for the code flash, and a
 * second PSRAM window. Those are not differences a shared table can absorb
 * without growing a series column, so 58x gets its own header as 56x did.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef HW_ARM_SF32LB58X_H
#define HW_ARM_SF32LB58X_H

#include "qemu/units.h"

/*
 * The QSPI XIP windows. The boards in the SDK put the code image on MPI4 and
 * run it from PSRAM: the ptab's app partition has exec in psram1, so the
 * vector table is at 0x6000_0000 while the image lives in MPI4 at
 * 0x1800_0000. flash-base and exec-base are therefore separate machine
 * properties.
 */
#define SF32LB58X_QSPI1_MEM_BASE    0x10000000ULL
#define SF32LB58X_QSPI1_WINDOW_SIZE 0x02000000ULL
#define SF32LB58X_QSPI2_MEM_BASE    0x12000000ULL
#define SF32LB58X_QSPI3_MEM_BASE    0x14000000ULL
#define SF32LB58X_QSPI4_MEM_BASE    0x18000000ULL
#define SF32LB58X_QSPI5_MEM_BASE    0x1C000000ULL

/*
 * Default size of the code-flash XIP window. The n16r32 boards fit a 16 MB
 * NOR for the image on MPI4; the rest of the 64 MB window is not populated.
 */
#define SF32LB58X_FLASH_SIZE        (16 * MiB)

/*
 * The clock the firmware runs at. HAL_RCC_GetSysCLKFreq() returns 48 MHz
 * unless CSR.SEL_SYS selects DLL1, and the RCC table makes it read back that
 * way without consulting the PLL.
 */
#define SF32LB58X_HXT48_FRQ         48000000ULL
#define SF32LB58X_HRC48_FRQ         48000000ULL

/* The 32 kHz crystal: the rate GTIMR counts at. */
#define SF32LB58X_LXT_FRQ           32768ULL

/*
 * The tick clock. 58x takes the same path as 56x: SYSTICK_HIGH_PRICISION is
 * defined for 52x/57x only, so a firmware built with BSP_PM_FREQ_SCALING
 * counts the LP domain's LPTIM / 2 clock. The source is PMUC.CR.SEL_LPCLK, and
 * nothing in the HAL writes it, so the machine can set the rate once.
 */
#define SF32LB58X_LPTIM_DIV2_FRQ    16384ULL

/*
 * On-chip RAM.
 *
 * HPSYS RAM0 (128K, also DTCM) + RAM1 (128K) + RAM2 (256K) sit at
 * 0x2000_0000; RAM3-5 (512K each) follow from 0x2008_0000, so the whole 2 MB
 * is one contiguous window. The SDK's linker asks for 0x1FAC00 of it, so a
 * smaller window leaves the top of the heap unmapped and the allocator's
 * block magic reads back zero. The LCPUs RAM and SRAM occupy the 896K window at
 * 0x203F_C000; the LCPU patch RAM is at 0x204F_A000 and the HCPU firmware
 * reads it at boot, so it needs its own region.
 *
 * Unlike 52x/56x, where the RETM region is the start of RAM0, 58x puts ITCM
 * and RETM below the RAM windows at 0x0001_0000 and 0x0002_0000. The linker
 * places its RAM-resident veneers there and startup copies them out of flash,
 * so both have to be writable or the copies are dropped and calls into them
 * execute zeroes.
 */
#define SF32LB58X_SRAM_BASE         0x20000000ULL
#define SF32LB58X_SRAM_SIZE         (2048 * KiB)
/*
 * RAM6-9, the ACPU's RAM: four 128K banks directly above the HCPU's 2 MB
 * window. The ACPU vector table and image start at the base; the bootloader
 * copies acpu.bin there from flash on a real board.
 */
#define SF32LB58X_ACPU_RAM_BASE     0x20200000ULL
#define SF32LB58X_ACPU_RAM_SIZE     (512 * KiB)
#define SF32LB58X_ITCM_BASE         0x00010000ULL
#define SF32LB58X_ITCM_SIZE         (64 * KiB)
#define SF32LB58X_RETM_BASE         0x00020000ULL
#define SF32LB58X_RETM_SIZE         (64 * KiB)
#define SF32LB58X_LPSYS_RAM_BASE    0x203FC000ULL
#define SF32LB58X_LPSYS_RAM_SIZE    (896 * KiB)
#define SF32LB58X_LPSYS_PATCH_BASE  0x204FA000ULL
#define SF32LB58X_LPSYS_PATCH_SIZE  (8 * KiB)

/*
 * Off-chip PSRAM. The acceptance boards carry 16 MB on MPI1 and 16 MB on
 * MPI2. The image is executed from the MPI1 PSRAM (psram1 in the ptab), which
 * is why exec-base defaults to 0x6000_0000.
 */
#define SF32LB58X_PSRAM_BASE        0x60000000ULL
#define SF32LB58X_PSRAM_SIZE        (16 * MiB)
#define SF32LB58X_PSRAM2_BASE       0x62000000ULL
#define SF32LB58X_PSRAM2_SIZE       (16 * MiB)

/* Peripheral windows. HPSYS at 0x4000_0000, LPSYS at 0x5000_0000. */
#define SF32LB58X_HPSYS_BASE        0x40000000ULL

/* Peripheral base addresses (register.h) */
#define SF32LB58X_USART1_BASE       0x40004000ULL
#define SF32LB58X_USART2_BASE       0x40005000ULL
#define SF32LB58X_USART3_BASE       0x40029000ULL
#define SF32LB58X_USART4_BASE       0x50005000ULL
#define SF32LB58X_USART5_BASE       0x50006000ULL
#define SF32LB58X_USART6_BASE       0x50007000ULL
#define SF32LB58X_GPTIM1_BASE       0x40010000ULL
#define SF32LB58X_GPTIM2_BASE       0x40011000ULL
#define SF32LB58X_DMAC1_BASE        0x40001000ULL
#define SF32LB58X_MAILBOX1_BASE     0x40002000ULL
#define SF32LB58X_DMAC2_BASE        0x40018000ULL
#define SF32LB58X_DMAC3_BASE        0x50001000ULL
#define SF32LB58X_EXTDMA_BASE       0x40017000ULL
#define SF32LB58X_PTC1_BASE         0x40020000ULL
#define SF32LB58X_GPIO1_BASE        0x40080000ULL
#define SF32LB58X_GPIO2_BASE        0x50080000ULL
#define SF32LB58X_I2C1_BASE         0x4001c000ULL
#define SF32LB58X_I2C2_BASE         0x4001d000ULL
#define SF32LB58X_I2C3_BASE         0x40022000ULL
#define SF32LB58X_I2C4_BASE         0x4002f000ULL
#define SF32LB58X_I2C5_BASE         0x5000c000ULL
#define SF32LB58X_I2C6_BASE         0x5000d000ULL
#define SF32LB58X_I2C7_BASE         0x5000e000ULL
#define SF32LB58X_LCDC1_BASE        0x40008000ULL
#define SF32LB58X_EZIP1_BASE        0x40006000ULL
#define SF32LB58X_EPIC_BASE         0x40007000ULL
#define SF32LB58X_MPI1_BASE         0x40081000ULL
#define SF32LB58X_MPI2_BASE         0x40082000ULL
#define SF32LB58X_MPI3_BASE         0x40083000ULL
#define SF32LB58X_MPI4_BASE         0x40084000ULL
/* MPI5 is in LPSYS and carries the SiP's own boot flash at 0x1C00_0000. */
#define SF32LB58X_MPI5_BASE         0x50081000ULL
/*
 * The MIPI DSI host and PHY. The 58x LCDC drives its video interface through
 * these blocks, so firmware that selects LCDC_INTF_DSI_VIDEO polls the PHY's
 * calibration-done bit before it can configure a frame.
 */
#define SF32LB58X_DSI_HOST_BASE     0x4001e000ULL
#define SF32LB58X_DSI_PHY_BASE      0x4001f000ULL
#define SF32LB58X_HPSYS_RCC_BASE    0x40000000ULL
#define SF32LB58X_LPSYS_RCC_BASE    0x50000000ULL
#define SF32LB58X_HPSYS_CFG_BASE    0x4000b000ULL
#define SF32LB58X_HPSYS_AON_BASE    0x40040000ULL
#define SF32LB58X_LPSYS_AON_BASE    0x50040000ULL
#define SF32LB58X_PMUC_BASE         0x5004a000ULL
#define SF32LB58X_RTC_BASE          0x5004b000ULL
#define SF32LB58X_AUDPRC_BASE       0x40025000ULL
#define SF32LB58X_AUDCODEC_BASE     0x50018000ULL

/* The USARTs are split across the two buses: 1-3 in HPSYS, 4-6 in LPSYS. */
#define SF32LB58X_IRQ_USART4        12
#define SF32LB58X_IRQ_USART5        13
#define SF32LB58X_IRQ_USART6        14

/* Descriptions of the peripherals the machine instantiates. */
typedef struct Sf32lb58xRegBank {
    const char *bank;   /* name of the sifli-regbank table to instantiate */
    uint64_t base;
} Sf32lb58xRegBank;

/* Which DMA controller serves a peripheral; SF32LB58X_DMA_NONE for neither. */
#define SF32LB58X_DMA_NONE          0
#define SF32LB58X_DMA_1             1
#define SF32LB58X_DMA_2             2
#define SF32LB58X_DMA_3             3

/*
 * DMA request numbers, transcribed from the SDK's
 * customer/boards/include/config/sf32lb58x/dma_config.h. DMAC1 serves the
 * HPSYS peripherals and DMAC3 the LPSYS USARTs; DMAC2 is the second HPSYS
 * controller, used here only by the audio path, so its request table is not
 * reproduced.
 */

/* Served by DMAC1 (HPSYS). */
#define SF32LB58X_REQ_FLASH1          0
#define SF32LB58X_REQ_I2C4            1
#define SF32LB58X_REQ_FLASH2          1
#define SF32LB58X_REQ_FLASH3          2
#define SF32LB58X_REQ_FLASH4          3
#define SF32LB58X_REQ_USART1_TX       4
#define SF32LB58X_REQ_USART1_RX       5
#define SF32LB58X_REQ_USART2_TX       6
#define SF32LB58X_REQ_USART2_RX       7
#define SF32LB58X_REQ_GPTIM1_UPDATE   8
#define SF32LB58X_REQ_GPTIM1_TRIGGER  9
#define SF32LB58X_REQ_GPTIM1_CC1      10
#define SF32LB58X_REQ_GPTIM1_CC2      11
#define SF32LB58X_REQ_GPTIM1_CC3      12
#define SF32LB58X_REQ_GPTIM1_CC4      13
#define SF32LB58X_REQ_BTIM1           14
#define SF32LB58X_REQ_BTIM2           15
#define SF32LB58X_REQ_ATIM1_UPDATE    16
#define SF32LB58X_REQ_ATIM1_TRIGGER   17
#define SF32LB58X_REQ_ATIM1_CC1       18
#define SF32LB58X_REQ_ATIM1_CC2       19
#define SF32LB58X_REQ_ATIM1_CC3       20
#define SF32LB58X_REQ_ATIM1_CC4       21
#define SF32LB58X_REQ_I2C1            22
#define SF32LB58X_REQ_I2C2            23
#define SF32LB58X_REQ_I2C3            24
#define SF32LB58X_REQ_ATIM1_COM       25
#define SF32LB58X_REQ_USART3_TX       26
#define SF32LB58X_REQ_USART3_RX       27
#define SF32LB58X_REQ_SPI1_TX         28
#define SF32LB58X_REQ_SPI1_RX         29
#define SF32LB58X_REQ_SPI2_TX         30
#define SF32LB58X_REQ_SPI2_RX         31

/* Served by DMAC3 (LPSYS). */
#define SF32LB58X_REQ_USART4_TX       0
#define SF32LB58X_REQ_USART4_RX       1
#define SF32LB58X_REQ_USART5_TX       2
#define SF32LB58X_REQ_USART5_RX       3
#define SF32LB58X_REQ_USART6_TX       4
#define SF32LB58X_REQ_USART6_RX       5

typedef struct Sf32lb58xDma {
    unsigned id;        /* SF32LB58X_DMA_1.._3 */
    uint64_t base;
    unsigned irq;       /* interrupt number of channel 1 */
} Sf32lb58xDma;

typedef struct Sf32lb58xUsart {
    uint64_t base;
    unsigned irq;
    /*
     * The DMA request the receiver is wired to, and on which controller.
     * From the board's dma_config.h; a USART with SF32LB58X_DMA_NONE has no
     * request line and its dma_rx_req is not looked at.
     */
    unsigned dma_ctrl;
    unsigned dma_rx_req;
} Sf32lb58xUsart;

extern const Sf32lb58xRegBank sf32lb58x_reg_banks[];
extern const unsigned sf32lb58x_num_reg_banks;
extern const Sf32lb58xDma sf32lb58x_dmas[];
extern const unsigned sf32lb58x_num_dmas;
extern const Sf32lb58xUsart sf32lb58x_usarts[];
extern const unsigned sf32lb58x_num_usarts;

typedef struct Sf32lb58xI2c {
    uint64_t base;
    unsigned irq;
} Sf32lb58xI2c;

extern const Sf32lb58xI2c sf32lb58x_i2cs[];
extern const unsigned sf32lb58x_num_i2cs;

/*
 * External interrupt numbers (IRQn_Type, HCPU side). The three DMA
 * controllers each interrupt consecutively from their own first line, and
 * the LPSYS USARTs and I2Cs have their own numbers well below the HPSYS ones.
 */
#define SF32LB58X_IRQ_DMA_NUM       8
#define SF32LB58X_IRQ_DMAC1_CH1     50
#define SF32LB58X_IRQ_DMAC2_CH1     96
#define SF32LB58X_IRQ_DMAC3_CH1     2
#define SF32LB58X_IRQ_USART1        59
#define SF32LB58X_IRQ_USART2        74
#define SF32LB58X_IRQ_USART3        107
#define SF32LB58X_IRQ_SPI1          60
#define SF32LB58X_IRQ_SPI2          75
#define SF32LB58X_IRQ_I2C1          61
#define SF32LB58X_IRQ_I2C2          76
#define SF32LB58X_IRQ_I2C3          93
/* I2C4 is the LPSYS exception in the HPSYS numbering: 115, not 57x's 78. */
#define SF32LB58X_IRQ_I2C4          115
#define SF32LB58X_IRQ_I2C5          19
#define SF32LB58X_IRQ_I2C6          20
#define SF32LB58X_IRQ_I2C7          21
#define SF32LB58X_IRQ_EPIC          62
/*
 * Mailbox1 channel C4 (ACPU to HCPU) and C3 (HCPU to ACPU) both raise line
 * 78, each on its own core. The mailbox model has one output per direction.
 */
#define SF32LB58X_IRQ_MAILBOX1      78
#define SF32LB58X_IRQ_LCDC1         63
#define SF32LB58X_IRQ_PTC1          68
#define SF32LB58X_IRQ_EXTDMA        77
#define SF32LB58X_IRQ_DSIHOST       83
#define SF32LB58X_IRQ_GPIO1         84
#define SF32LB58X_IRQ_MPI1          85
#define SF32LB58X_IRQ_MPI2          86
#define SF32LB58X_IRQ_MPI3          87
#define SF32LB58X_IRQ_MPI5          36
#define SF32LB58X_IRQ_EZIP          89

/*
 * Number of NVIC external interrupt lines. The highest line this series
 * defines is I2C4_IRQn = 115; armv7m's limit is 496.
 */
#define SF32LB58X_NUM_IRQ           116

/*
 * Numbers that differ between series (check before use on another series):
 *   LPTIM2: 52x/57x = 47, 56x/58x = 42
 *   GPIO2 : 52x/57x = 20, 56x/58x = 35
 *   GPADC : 52x/57x = 65, 56x/58x = 28
 */

#endif /* HW_ARM_SF32LB58X_H */
