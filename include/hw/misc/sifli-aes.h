/*
 * SiFli SF32LB5xx AES/HASH accelerator
 *
 * Only the bypass transfer is modelled: the block's other job here is to
 * encrypt or decrypt, and no firmware this model runs does that. The transfer
 * copies DMA_DATA blocks of 16 bytes from DMA_IN to DMA_OUT in the address
 * space, exactly as AES_SETTING.BYPASS asks the hardware to, and reports
 * DONE through IRQ. The SDK uses it as a memcpy engine for the LCD
 * framebuffer on boards without an EXTDMA (drv_lcd_fb.c).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef HW_MISC_SIFLI_AES_H
#define HW_MISC_SIFLI_AES_H

#include "hw/sysbus.h"
#include "qom/object.h"

#define TYPE_SIFLI_AES "sifli-aes"
OBJECT_DECLARE_SIMPLE_TYPE(SifliAesState, SIFLI_AES)

/* Register offsets, from the SDK's aes_acc.h. */
enum {
    SIFLI_AES_COMMAND    = 0x00,
    SIFLI_AES_STATUS     = 0x04,
    SIFLI_AES_IRQ        = 0x08,
    SIFLI_AES_SETTING    = 0x0c,
    SIFLI_AES_AES_SETTING = 0x10,
    SIFLI_AES_DMA_IN     = 0x14,
    SIFLI_AES_DMA_OUT    = 0x18,
    SIFLI_AES_DMA_DATA   = 0x1c,
    SIFLI_AES_REGS_SIZE  = 0x100,
    SIFLI_AES_NREGS      = SIFLI_AES_REGS_SIZE / 4,
};

/* COMMAND */
#define SIFLI_AES_COMMAND_START     BIT(0)
#define SIFLI_AES_COMMAND_RESET     BIT(1)

/*
 * STATUS: the transfer completes inside the COMMAND write, so BUSY is never
 * observable.
 */
#define SIFLI_AES_STATUS_BUSY       BIT(0)

/* IRQ. Each status bit is sticky and cleared by writing one back. */
#define SIFLI_AES_IRQ_DONE_STAT     BIT(0)
#define SIFLI_AES_IRQ_BUS_ERR_STAT  BIT(1)
#define SIFLI_AES_IRQ_SETUP_ERR_STAT BIT(2)
#define SIFLI_AES_IRQ_DONE_RAW_STAT BIT(16)
#define SIFLI_AES_IRQ_BUS_ERR_RAW_STAT BIT(17)

/* SETTING: one interrupt mask per status bit above. */
#define SIFLI_AES_SETTING_DONE_MASK     BIT(0)
#define SIFLI_AES_SETTING_BUS_ERR_MASK  BIT(1)
#define SIFLI_AES_SETTING_SETUP_ERR_MASK BIT(2)

struct SifliAesState {
    SysBusDevice parent_obj;

    MemoryRegion mmio;
    qemu_irq irq;

    uint32_t regs[SIFLI_AES_NREGS];
};

#endif /* HW_MISC_SIFLI_AES_H */
