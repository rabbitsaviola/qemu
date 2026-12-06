/*
 * SiFli SF32LB52x external DMA
 *
 * Register map from the SDK's drivers/cmsis/sf32lb52x/extdma.h. The 56x part
 * has the same block at 0x4001_7000, where hw/display/sifli-ramless.c models
 * the one use it has (the ramless LCD's layer pointer), so this device is
 * only instantiated on 52x.
 *
 * The controller moves uncompressed items between two guest addresses. A
 * transfer completes inside the write that starts it, like the other SiFli
 * DMA models: there is no bus to arbitrate for and nothing to wait on, and
 * the HAL's poll loops look at ISR once.
 *
 * Only the fields that change how bytes move are interpreted -- item size,
 * the two increment bits and the enable. Burst size and the interrupt-enable
 * bits are stored and read back. Compression (CMPRCR.CMPREN) is not modelled:
 * such a transfer is refused with TEIF rather than copying the compressed
 * bytes as if they were pixels.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "hw/sysbus.h"
#include "hw/irq.h"
#include "qemu/log.h"
#include "qemu/module.h"
#include "system/address-spaces.h"
#include "system/memory.h"

#define TYPE_SIFLI_EXTDMA "sifli-extdma"
OBJECT_DECLARE_SIMPLE_TYPE(SifliExtdmaState, SIFLI_EXTDMA)

enum {
    EDMA_ISR    = 0x00,
    EDMA_IFCR   = 0x04,
    EDMA_CCR    = 0x08,
    EDMA_CNDTR  = 0x0c,
    EDMA_SRCAR  = 0x10,
    EDMA_DSTAR  = 0x14,
    EDMA_CMPRCR = 0x20,
    EDMA_NREGS  = 0x40 / 4,
};

#define EDMA_ISR_GIF    BIT(0)
#define EDMA_ISR_TCIF   BIT(1)
#define EDMA_ISR_HTIF   BIT(2)
#define EDMA_ISR_TEIF   BIT(3)
#define EDMA_ISR_IRQ    (EDMA_ISR_TCIF | EDMA_ISR_HTIF | \
                         EDMA_ISR_TEIF | BIT(4))

#define EDMA_CCR_EN         BIT(0)
#define EDMA_CCR_TCIE       BIT(1)
#define EDMA_CCR_HTIE       BIT(2)
#define EDMA_CCR_TEIE       BIT(3)
#define EDMA_CCR_OFIE       BIT(4)
#define EDMA_CCR_DSTINC     BIT(6)
#define EDMA_CCR_SRCINC     BIT(7)
#define EDMA_CCR_DSTSIZE_Pos 8
#define EDMA_CCR_SRCSIZE_Pos 10
#define EDMA_CCR_RESET      BIT(31)
#define EDMA_CCR_IRQ        (EDMA_CCR_TCIE | EDMA_CCR_HTIE | \
                             EDMA_CCR_TEIE | EDMA_CCR_OFIE)

struct SifliExtdmaState {
    SysBusDevice parent_obj;

    MemoryRegion mmio;
    qemu_irq irq;
    uint32_t reg[EDMA_NREGS];
};

static void extdma_update_irq(SifliExtdmaState *s)
{
    qemu_set_irq(s->irq, (s->reg[EDMA_ISR / 4] & s->reg[EDMA_CCR / 4] &
                          EDMA_CCR_IRQ) != 0);
}

static void extdma_run(SifliExtdmaState *s)
{
    uint32_t ccr = s->reg[EDMA_CCR / 4];
    unsigned src_size = 1u << extract32(ccr, EDMA_CCR_SRCSIZE_Pos, 2);
    unsigned dst_size = 1u << extract32(ccr, EDMA_CCR_DSTSIZE_Pos, 2);
    uint32_t src = s->reg[EDMA_SRCAR / 4];
    uint32_t dst = s->reg[EDMA_DSTAR / 4];
    uint32_t remaining = s->reg[EDMA_CNDTR / 4] & 0xfffff;
    uint32_t flags = EDMA_ISR_TCIF;

    if ((s->reg[EDMA_CMPRCR / 4] & BIT(0)) ||
        src_size > 4 || dst_size > 4 || src_size != dst_size) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "sifli-extdma: unsupported compression or item sizes\n");
        flags = EDMA_ISR_TEIF;
    } else {
        while (remaining) {
            uint8_t item[4];

            if (address_space_read(&address_space_memory, src,
                                   MEMTXATTRS_UNSPECIFIED, item, src_size) !=
                MEMTX_OK ||
                address_space_write(&address_space_memory, dst,
                                    MEMTXATTRS_UNSPECIFIED, item, dst_size) !=
                MEMTX_OK) {
                flags = EDMA_ISR_TEIF;
                break;
            }
            if (ccr & EDMA_CCR_SRCINC) {
                src += src_size;
            }
            if (ccr & EDMA_CCR_DSTINC) {
                dst += dst_size;
            }
            remaining--;
        }
    }

    s->reg[EDMA_CNDTR / 4] = remaining;
    s->reg[EDMA_CCR / 4] &= ~EDMA_CCR_EN;
    s->reg[EDMA_ISR / 4] |= EDMA_ISR_GIF | flags;
    if (!remaining) {
        /*
         * Half-transfer is meaningless for a copy that completes in one go,
         * but the HAL polls either flag and disables HTIE when it sees it,
         * so raise both rather than leave a waiter spinning.
         */
        s->reg[EDMA_ISR / 4] |= EDMA_ISR_HTIF;
    }
    extdma_update_irq(s);
}

static uint64_t extdma_read(void *opaque, hwaddr offset, unsigned size)
{
    SifliExtdmaState *s = opaque;

    return s->reg[offset / 4];
}

static void extdma_write(void *opaque, hwaddr offset, uint64_t value,
                         unsigned size)
{
    SifliExtdmaState *s = opaque;

    switch (offset) {
    case EDMA_ISR:
        return;
    case EDMA_IFCR:
        if (value & BIT(0)) {
            s->reg[EDMA_ISR / 4] = 0;
        } else {
            s->reg[EDMA_ISR / 4] &= ~(uint32_t)value;
        }
        break;
    case EDMA_CCR:
        if (value & EDMA_CCR_RESET) {
            memset(s->reg, 0, sizeof(s->reg));
        } else {
            s->reg[EDMA_CCR / 4] = value;
            if (value & EDMA_CCR_EN) {
                extdma_run(s);
            }
        }
        break;
    default:
        s->reg[offset / 4] = value;
        break;
    }
    extdma_update_irq(s);
}

static const MemoryRegionOps extdma_ops = {
    .read = extdma_read,
    .write = extdma_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid.min_access_size = 4,
    .valid.max_access_size = 4,
};

static void extdma_reset(DeviceState *dev)
{
    SifliExtdmaState *s = SIFLI_EXTDMA(dev);

    memset(s->reg, 0, sizeof(s->reg));
    extdma_update_irq(s);
}

static void extdma_init(Object *obj)
{
    SifliExtdmaState *s = SIFLI_EXTDMA(obj);

    memory_region_init_io(&s->mmio, obj, &extdma_ops, s,
                          TYPE_SIFLI_EXTDMA, sizeof(s->reg));
    sysbus_init_mmio(SYS_BUS_DEVICE(obj), &s->mmio);
    sysbus_init_irq(SYS_BUS_DEVICE(obj), &s->irq);
}

static void extdma_class_init(ObjectClass *klass, const void *data)
{
    device_class_set_legacy_reset(DEVICE_CLASS(klass), extdma_reset);
}

static const TypeInfo extdma_info = {
    .name = TYPE_SIFLI_EXTDMA,
    .parent = TYPE_SYS_BUS_DEVICE,
    .instance_size = sizeof(SifliExtdmaState),
    .instance_init = extdma_init,
    .class_init = extdma_class_init,
};

static void extdma_register_types(void)
{
    type_register_static(&extdma_info);
}

type_init(extdma_register_types)
