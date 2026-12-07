/*
 * SiFli SF32LB58x MAILBOX1
 *
 * See include/hw/misc/sifli-mailbox.h for what is modelled and why.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "hw/irq.h"
#include "hw/misc/sifli-mailbox.h"
#include "qemu/log.h"
#include "qemu/module.h"

/* Four channels of {IER, ITR, ICR, ISR, MISR, EXR}, mailbox1.h. */
#define MBOX_CH_STRIDE  0x18

enum {
    MBOX_IER    = 0x00 / 4,
    MBOX_ITR    = 0x04 / 4,
    MBOX_ICR    = 0x08 / 4,
    MBOX_ISR    = 0x0c / 4,
    MBOX_MISR   = 0x10 / 4,
    MBOX_EXR    = 0x14 / 4,
};

/* register.h: H2A_MAILBOX is channel 3, A2H_MAILBOX channel 4. */
#define MBOX_CH_H2A  2
#define MBOX_CH_A2H  3

static void sifli_mailbox_update_irq(SifliMailboxState *s)
{
    qemu_set_irq(s->irq[0],
                 (s->isr[MBOX_CH_A2H] & s->ier[MBOX_CH_A2H]) != 0);
    qemu_set_irq(s->irq[1],
                 (s->isr[MBOX_CH_H2A] & s->ier[MBOX_CH_H2A]) != 0);
}

static uint64_t sifli_mailbox_read(void *opaque, hwaddr addr, unsigned size)
{
    SifliMailboxState *s = opaque;
    unsigned ch = addr / MBOX_CH_STRIDE;
    unsigned reg = (addr % MBOX_CH_STRIDE) / 4;

    if (size != 4 || ch >= SIFLI_MAILBOX_NUM_CHANNELS ||
        addr >= SIFLI_MAILBOX_MMIO_SIZE) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "%s: read of 0x%" HWADDR_PRIx " (%u bytes) is not "
                      "modelled\n", TYPE_SIFLI_MAILBOX, addr, size);
        return 0;
    }

    switch (reg) {
    case MBOX_IER:
        return s->ier[ch];
    case MBOX_ISR:
        return s->isr[ch];
    case MBOX_MISR:
        return s->isr[ch] & s->ier[ch];
    case MBOX_EXR:
        return s->exr[ch];
    case MBOX_ITR:
    case MBOX_ICR:
        /* Strobes; nothing to read back. */
        return 0;
    default:
        return 0;
    }
}

static void sifli_mailbox_write(void *opaque, hwaddr addr, uint64_t value,
                                unsigned size)
{
    SifliMailboxState *s = opaque;
    unsigned ch = addr / MBOX_CH_STRIDE;
    unsigned reg = (addr % MBOX_CH_STRIDE) / 4;

    if (size != 4 || ch >= SIFLI_MAILBOX_NUM_CHANNELS ||
        addr >= SIFLI_MAILBOX_MMIO_SIZE) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "%s: write of 0x%" PRIx64 " to 0x%" HWADDR_PRIx
                      " (%u bytes) is not modelled\n",
                      TYPE_SIFLI_MAILBOX, value, addr, size);
        return;
    }

    switch (reg) {
    case MBOX_IER:
        s->ier[ch] = value;
        break;
    case MBOX_ITR:
        s->isr[ch] |= value;
        break;
    case MBOX_ICR:
        s->isr[ch] &= ~value;
        break;
    case MBOX_EXR:
        s->exr[ch] = value;
        break;
    case MBOX_ISR:
    case MBOX_MISR:
        /* Hardware-owned; the HAL only reads them. */
        return;
    default:
        return;
    }
    sifli_mailbox_update_irq(s);
}

static const MemoryRegionOps sifli_mailbox_ops = {
    .read = sifli_mailbox_read,
    .write = sifli_mailbox_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid.min_access_size = 4,
    .valid.max_access_size = 4,
};

static void sifli_mailbox_reset(DeviceState *dev)
{
    SifliMailboxState *s = SIFLI_MAILBOX(dev);

    memset(s->ier, 0, sizeof(s->ier));
    memset(s->isr, 0, sizeof(s->isr));
    memset(s->exr, 0, sizeof(s->exr));
    sifli_mailbox_update_irq(s);
}

static void sifli_mailbox_instance_init(Object *obj)
{
    SifliMailboxState *s = SIFLI_MAILBOX(obj);

    memory_region_init_io(&s->mmio, obj, &sifli_mailbox_ops, s,
                          TYPE_SIFLI_MAILBOX, SIFLI_MAILBOX_MMIO_SIZE);
    sysbus_init_mmio(SYS_BUS_DEVICE(obj), &s->mmio);
    sysbus_init_irq(SYS_BUS_DEVICE(obj), &s->irq[0]);
    sysbus_init_irq(SYS_BUS_DEVICE(obj), &s->irq[1]);
}

static void sifli_mailbox_class_init(ObjectClass *klass, const void *data)
{
    DeviceClass *dc = DEVICE_CLASS(klass);

    dc->user_creatable = false;
    device_class_set_legacy_reset(dc, sifli_mailbox_reset);
}

static const TypeInfo sifli_mailbox_types[] = {
    {
        .name          = TYPE_SIFLI_MAILBOX,
        .parent        = TYPE_SYS_BUS_DEVICE,
        .instance_size = sizeof(SifliMailboxState),
        .instance_init = sifli_mailbox_instance_init,
        .class_init    = sifli_mailbox_class_init,
    },
};

DEFINE_TYPES(sifli_mailbox_types)
