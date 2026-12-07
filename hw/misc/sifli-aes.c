/*
 * SiFli SF32LB5xx AES/HASH accelerator
 *
 * The block is a scatter of crypto registers plus a memory-to-memory engine
 * that the SDK uses as a memcpy when the SoC has no EXTDMA of its own: on
 * boards where drv_lcd_fb.c picks AES_COPY, every framebuffer flush rides on
 * this completion path. What has to be right is therefore the transfer, the
 * DONE status and the interrupt; the cipher itself is not used by any
 * firmware this model runs.
 *
 * The transfer is synchronous inside the COMMAND.START write. Nothing polls
 * STATUS in interrupt mode, and finishing immediately means BUSY, a register
 * the HAL checks before starting a new transfer, reads back 0 as it would on
 * a part that had already caught up.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "hw/irq.h"
#include "hw/misc/sifli-aes.h"
#include "qemu/log.h"
#include "qemu/module.h"
#include "system/address-spaces.h"
#include "system/dma.h"

#define SIFLI_AES_BLOCK_SIZE 16
#define SIFLI_AES_CHUNK_SIZE 4096

static void sifli_aes_update_irq(SifliAesState *s)
{
    uint32_t irq = s->regs[SIFLI_AES_IRQ / 4];
    uint32_t setting = s->regs[SIFLI_AES_SETTING / 4];
    bool armed =
        ((irq & SIFLI_AES_IRQ_DONE_STAT) &&
         (setting & SIFLI_AES_SETTING_DONE_MASK)) ||
        ((irq & SIFLI_AES_IRQ_BUS_ERR_STAT) &&
         (setting & SIFLI_AES_SETTING_BUS_ERR_MASK)) ||
        ((irq & SIFLI_AES_IRQ_SETUP_ERR_STAT) &&
         (setting & SIFLI_AES_SETTING_SETUP_ERR_MASK));

    qemu_set_irq(s->irq, armed);
}

/*
 * Copy DMA_DATA blocks of 16 bytes from DMA_IN to DMA_OUT. Both addresses
 * have already been through the guest's SBUS translation, so they are used
 * as they stand; the block is an AHB master like the LCDC.
 */
static void sifli_aes_run(SifliAesState *s)
{
    hwaddr src = s->regs[SIFLI_AES_DMA_IN / 4];
    hwaddr dst = s->regs[SIFLI_AES_DMA_OUT / 4];
    uint64_t remaining =
        (uint64_t)s->regs[SIFLI_AES_DMA_DATA / 4] * SIFLI_AES_BLOCK_SIZE;
    uint8_t buf[SIFLI_AES_CHUNK_SIZE];
    bool bus_err = false;

    while (remaining > 0) {
        size_t n = remaining < sizeof(buf) ? (size_t)remaining : sizeof(buf);

        if (dma_memory_read(&address_space_memory, src, buf, n,
                            MEMTXATTRS_UNSPECIFIED) != MEMTX_OK ||
            dma_memory_write(&address_space_memory, dst, buf, n,
                             MEMTXATTRS_UNSPECIFIED) != MEMTX_OK) {
            bus_err = true;
            break;
        }
        src += n;
        dst += n;
        remaining -= n;
    }

    if (bus_err) {
        s->regs[SIFLI_AES_IRQ / 4] |= SIFLI_AES_IRQ_BUS_ERR_STAT |
                                      SIFLI_AES_IRQ_BUS_ERR_RAW_STAT;
    } else {
        s->regs[SIFLI_AES_IRQ / 4] |= SIFLI_AES_IRQ_DONE_STAT |
                                      SIFLI_AES_IRQ_DONE_RAW_STAT;
    }
    sifli_aes_update_irq(s);
}

static uint64_t sifli_aes_read(void *opaque, hwaddr addr, unsigned size)
{
    SifliAesState *s = SIFLI_AES(opaque);

    if (size != 4 || addr >= SIFLI_AES_REGS_SIZE) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "%s: read of 0x%" HWADDR_PRIx " (%u bytes) is not "
                      "modelled\n", TYPE_SIFLI_AES, addr, size);
        return 0;
    }

    /* BUSY is never set: the transfer finished before the write returned. */
    if (addr == SIFLI_AES_STATUS) {
        return s->regs[addr / 4] & ~SIFLI_AES_STATUS_BUSY;
    }

    return s->regs[addr / 4];
}

static void sifli_aes_write(void *opaque, hwaddr addr, uint64_t value,
                            unsigned size)
{
    SifliAesState *s = SIFLI_AES(opaque);

    if (size != 4 || addr >= SIFLI_AES_REGS_SIZE) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "%s: write of 0x%" HWADDR_PRIx " (%u bytes) is not "
                      "modelled\n", TYPE_SIFLI_AES, addr, size);
        return;
    }

    switch (addr) {
    case SIFLI_AES_COMMAND:
        if (value & SIFLI_AES_COMMAND_RESET) {
            memset(s->regs, 0, sizeof(s->regs));
            sifli_aes_update_irq(s);
        }
        /*
         * Commands are strobes and do not read back. A write can carry both
         * RESET and START; the HAL never does, and running after a reset
         * would have nothing configured to run with.
         */
        if (!(value & SIFLI_AES_COMMAND_RESET) &&
            (value & SIFLI_AES_COMMAND_START)) {
            sifli_aes_run(s);
        }
        break;
    case SIFLI_AES_IRQ:
        /* Status bits are write-1-to-clear; the raw copies follow them. */
        s->regs[addr / 4] &= ~value;
        sifli_aes_update_irq(s);
        break;
    case SIFLI_AES_STATUS:
        break;
    default:
        s->regs[addr / 4] = value;
        if (addr == SIFLI_AES_SETTING) {
            sifli_aes_update_irq(s);
        }
        break;
    }
}

static const MemoryRegionOps sifli_aes_ops = {
    .read = sifli_aes_read,
    .write = sifli_aes_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid.min_access_size = 4,
    .valid.max_access_size = 4,
    .impl.min_access_size = 4,
    .impl.max_access_size = 4,
};

static void sifli_aes_reset(DeviceState *dev)
{
    SifliAesState *s = SIFLI_AES(dev);

    memset(s->regs, 0, sizeof(s->regs));
    sifli_aes_update_irq(s);
}

static void sifli_aes_instance_init(Object *obj)
{
    SifliAesState *s = SIFLI_AES(obj);

    memory_region_init_io(&s->mmio, obj, &sifli_aes_ops, s,
                          TYPE_SIFLI_AES, SIFLI_AES_REGS_SIZE);
    sysbus_init_mmio(SYS_BUS_DEVICE(obj), &s->mmio);
    sysbus_init_irq(SYS_BUS_DEVICE(obj), &s->irq);
}

static void sifli_aes_class_init(ObjectClass *klass, const void *data)
{
    DeviceClass *dc = DEVICE_CLASS(klass);

    dc->user_creatable = false;
    device_class_set_legacy_reset(dc, sifli_aes_reset);
}

static const TypeInfo sifli_aes_types[] = {
    {
        .name          = TYPE_SIFLI_AES,
        .parent        = TYPE_SYS_BUS_DEVICE,
        .instance_size = sizeof(SifliAesState),
        .instance_init = sifli_aes_instance_init,
        .class_init    = sifli_aes_class_init,
    },
};

DEFINE_TYPES(sifli_aes_types)
