/*
 * SiFli SF32LB56x ramless LCD frame engine (PTC1 + EXTDMA)
 *
 * See include/hw/display/sifli-ramless.h for what is modelled and why.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "hw/display/sifli-ramless.h"
#include "hw/display/sifli-lcdc.h"
#include "hw/irq.h"
#include "hw/qdev-properties.h"
#include "qemu/bitops.h"
#include "qemu/log.h"
#include "qemu/module.h"
#include "system/address-spaces.h"
#include "system/dma.h"
#include "system/memory.h"

/* PTC register indices, from drivers/cmsis/sf32lb56x/ptc.h. */
enum {
    PTC_ISR     = 0x00 / 4,
    PTC_ICR     = 0x04 / 4,
    PTC_IER     = 0x08 / 4,
    PTC_TCR1    = 0x10 / 4,
    PTC_TDR1    = 0x18 / 4,
    PTC_MEM1    = 0xd0 / 4,
    PTC_MEM2,
    PTC_MEM3,
    PTC_MEM4,
    PTC_NREGS   = 0x100 / 4,
};

#define PTC_ISR_TCIF4   BIT(3)
#define PTC_IER_TCIE4   BIT(3)

/*
 * DPI_HW_FSM_STOP() writes this to MEM3 and then spins until the PTC stop
 * program ORs RAMLESS_DONE_MAGIC_FLAG into the low half.
 */
#define PTC_MEM3_STOP_MAGIC     0xaabb0000u
#define PTC_MEM3_DONE_FLAG      0x0000deadu

/* EXTDMA register indices, from drivers/cmsis/sf32lb56x/extdma.h. */
enum {
    EXTDMA_ISR      = 0x00 / 4,
    EXTDMA_IFCR     = 0x04 / 4,
    EXTDMA_CCR      = 0x08 / 4,
    EXTDMA_CNDTR    = 0x0c / 4,
    EXTDMA_SRCAR    = 0x10 / 4,
    EXTDMA_DSTAR    = 0x14 / 4,
    EXTDMA_CMPRCR   = 0x20 / 4,
    EXTDMA_CMPRSR   = 0x24 / 4,
    EXTDMA_CMPRNDTR = 0x28 / 4,
    EXTDMA_NREGS    = 0x40 / 4,
};

#define EXTDMA_CCR_EN   BIT(0)
#define EXTDMA_CCR_TCIE BIT(1)
#define EXTDMA_CCR_HTIE BIT(2)
#define EXTDMA_CCR_TEIE BIT(3)
#define EXTDMA_CCR_OFIE BIT(4)
#define EXTDMA_CCR_SRCSIZE_Msk (3u << 10)

#define EXTDMA_ISR_GIF  BIT(0)
#define EXTDMA_ISR_TCIF BIT(1)

#define EXTDMA_CMPRCR_CMPREN BIT(0)
#define EXTDMA_CMPRCR_SRCFMT_Msk (3u << 4)
#define EXTDMA_CMPRCR_SRCFMT_RGB565 0u
#define EXTDMA_CMPRSR_LINESIZE_Msk 0xfffu
#define EXTDMA_CMPRSR_TGTSIZE_Msk  (0xfffu << 16)

/*
 * The DPI program table is 16 phases of eight four-word entries. The HAL
 * patches phase 7 channel 3 to the layer data pointer that the next frame
 * must scan (DPI_HW_FSM_UPDATE_LAYER_DATA) and phase 8 channel 7 to the
 * channel-4 interrupt-enable value (the program writes it to IER).
 */
#define PTC_PHASE_WORDS         32
#define PTC_LAYER_SRC_WORD      (7 * PTC_PHASE_WORDS + 4 * 2 + 2)
#define PTC_IRQ_ENABLE_WORD     (8 * PTC_PHASE_WORDS + 4 * 6 + 2)

/*
 * DMA1 register bank and channel layout, from drivers/cmsis/sf32lb56x/dmac.h
 * and hw/dma/sifli-dma.h.
 */
#define DMAC1_BASE              0x40001000
#define DMA_CH_BASE             0x08
#define DMA_CH_STRIDE           0x14
#define DMA_CCR                 0x00
#define DMA_CPAR                0x08
#define DMA_CM0AR               0x0c
#define DMA_CCR_EN              BIT(0)
#define DMAC1_NUM_CHANNELS      8

/* PTC1.TCR1, the DMA destination DPI_HW_FSM_START() sets up. */
#define PTC1_TCR1_ADDR          0x40020010

/* The 56x LCD boards scan their panels at about 60 Hz. */
#define SIFLI_RAMLESS_FRAME_NS  (NANOSECONDS_PER_SECOND / 60)

static bool sifli_ramless_is_sram(uint32_t addr)
{
    return addr >= 0x20000000 && addr < 0x20400000;
}

/*
 * Any PSRAM slot on the 56x SBUS map lives in [0x60000000, 0x70000000); this
 * is only a sanity check on the patched pointer, not a mapping lookup, so it
 * does not need the machine's actual psram-size.
 */
static bool sifli_ramless_is_framebuffer(uint32_t addr)
{
    return sifli_ramless_is_sram(addr) ||
           (addr >= 0x60000000 && addr < 0x70000000);
}

static void sifli_ramless_update_irq(SifliRamlessState *s)
{
    qemu_set_irq(s->irq, (s->ptc[PTC_ISR] & s->ptc[PTC_IER]) != 0);
}

static void sifli_ramless_update_extdma_irq(SifliRamlessState *s)
{
    uint32_t isr = s->extdma[EXTDMA_ISR];
    uint32_t ccr = s->extdma[EXTDMA_CCR];
    uint32_t enables = EXTDMA_CCR_TCIE | EXTDMA_CCR_HTIE |
                       EXTDMA_CCR_TEIE | EXTDMA_CCR_OFIE;

    qemu_set_irq(s->extdma_irq, (isr & ccr & enables) != 0);
}

/*
 * The lossy image codec the EXTDMA applies when CMPRCR.CMPREN is set. Rate 1
 * for RGB565 is 12 bits per pixel (the HAL's 1.33 ratio), which is RGB444
 * packed four pixels to six bytes; that is the only level the LVGL frame
 * buffer uses. A consistent packer here and unpacker in the LCDC model is
 * what matters, not bit-exactness with the hardware's quantiser -- the guest
 * never reads the buffer back, only its own display controller does.
 */
#define EXTDMA_CMPR_GROUP_PIXELS 4
#define EXTDMA_CMPR_GROUP_BYTES  6

static uint16_t sifli_ramless_rgb565_to_rgb444(uint16_t p)
{
    return ((p >> 12) & 0xf) << 8 | ((p >> 7) & 0xf) << 4 | ((p >> 1) & 0xf);
}

static bool sifli_ramless_copy_cmpr(SifliRamlessState *s)
{
    unsigned width = s->extdma[EXTDMA_CMPRSR] & EXTDMA_CMPRSR_LINESIZE_Msk;
    unsigned groups = (s->extdma[EXTDMA_CMPRSR] &
                       EXTDMA_CMPRSR_TGTSIZE_Msk) >> 16;
    /* CMPRNDTR counts 32-bit words of compressed data, not 6-byte groups. */
    unsigned rows = groups ?
                    (uint64_t)(s->extdma[EXTDMA_CMPRNDTR] & 0xfffff) * 4 /
                    (groups * EXTDMA_CMPR_GROUP_BYTES) : 0;
    unsigned src_line = width * 2;
    unsigned dst_line = groups * EXTDMA_CMPR_GROUP_BYTES;
    hwaddr src = s->extdma[EXTDMA_SRCAR];
    hwaddr dst = s->extdma[EXTDMA_DSTAR];
    g_autofree uint8_t *in = g_malloc(MAX(src_line, 1));
    g_autofree uint8_t *out = g_malloc(MAX(dst_line, 1));
    unsigned x, y;

    if (!width || !groups) {
        return false;
    }
    if (!rows) {
        return true;
    }

    for (y = 0; y < rows; y++) {
        if (dma_memory_read(&address_space_memory, src, in, src_line,
                            MEMTXATTRS_UNSPECIFIED) != MEMTX_OK) {
            return false;
        }

        for (x = 0; x < groups * EXTDMA_CMPR_GROUP_PIXELS;
             x += EXTDMA_CMPR_GROUP_PIXELS) {
            uint64_t v = 0;
            unsigned i;

            for (i = 0; i < EXTDMA_CMPR_GROUP_PIXELS; i++) {
                uint16_t p = 0;

                if (x + i < width) {
                    p = in[(x + i) * 2] | (in[(x + i) * 2 + 1] << 8);
                }
                v |= (uint64_t)sifli_ramless_rgb565_to_rgb444(p) << (12 * i);
            }
            for (i = 0; i < EXTDMA_CMPR_GROUP_BYTES; i++) {
                out[(x / EXTDMA_CMPR_GROUP_PIXELS) *
                    EXTDMA_CMPR_GROUP_BYTES + i] = v >> (8 * i);
            }
        }

        if (dma_memory_write(&address_space_memory, dst, out, dst_line,
                             MEMTXATTRS_UNSPECIFIED) != MEMTX_OK) {
            return false;
        }
        src += src_line;
        dst += dst_line;
    }

    return true;
}

/*
 * One memory-to-memory transfer. The HAL programs 32-bit source and
 * destination sizes for every plain transfer, so the count is in words; a
 * zero-length transfer still completes.
 */
static void sifli_ramless_extdma_run(SifliRamlessState *s)
{
    uint32_t ccr = s->extdma[EXTDMA_CCR];
    uint32_t unit = 1u << ((ccr & EXTDMA_CCR_SRCSIZE_Msk) >> 10);
    hwaddr src = s->extdma[EXTDMA_SRCAR];
    hwaddr dst = s->extdma[EXTDMA_DSTAR];
    uint64_t remaining = (uint64_t)s->extdma[EXTDMA_CNDTR] * unit;
    uint8_t buf[4096];
    bool ok = true;

    if (s->extdma[EXTDMA_CMPRCR] & EXTDMA_CMPRCR_CMPREN) {
        if ((s->extdma[EXTDMA_CMPRCR] & EXTDMA_CMPRCR_SRCFMT_Msk) !=
            EXTDMA_CMPRCR_SRCFMT_RGB565) {
            qemu_log_mask(LOG_GUEST_ERROR,
                          "%s: compressed source format 0x%x is not "
                          "implemented; the transfer is not performed\n",
                          TYPE_SIFLI_RAMLESS,
                          s->extdma[EXTDMA_CMPRCR] & EXTDMA_CMPRCR_SRCFMT_Msk);
            ok = false;
            goto done;
        }
        ok = sifli_ramless_copy_cmpr(s);
        goto done;
    }

    while (remaining > 0) {
        size_t n = remaining < sizeof(buf) ? (size_t)remaining : sizeof(buf);

        if (dma_memory_read(&address_space_memory, src, buf, n,
                            MEMTXATTRS_UNSPECIFIED) != MEMTX_OK ||
            dma_memory_write(&address_space_memory, dst, buf, n,
                             MEMTXATTRS_UNSPECIFIED) != MEMTX_OK) {
            /*
             * A real transfer would stop on the bus error and report TEIF.
             * The copy path in drv_lcd_fb.c only looks at the completion
             * callback, so report both; a wrong source or destination is a
             * broken fb geometry and should not leave the flush waiting.
             */
            qemu_log_mask(LOG_GUEST_ERROR,
                          "%s: EXTDMA cannot copy 0x%" HWADDR_PRIx
                          " -> 0x%" HWADDR_PRIx "\n",
                          TYPE_SIFLI_RAMLESS, src, dst);
            ok = false;
            break;
        }
        src += n;
        dst += n;
        remaining -= n;
    }

done:
    s->extdma[EXTDMA_CNDTR] = 0;
    s->extdma[EXTDMA_ISR] |= EXTDMA_ISR_GIF |
                             (ok ? EXTDMA_ISR_TCIF : BIT(3));
}

static uint32_t sifli_ramless_ldl(SifliRamlessState *s, uint32_t addr)
{
    MemTxResult result;
    uint32_t v = address_space_ldl_le(&address_space_memory, addr,
                                      MEMTXATTRS_UNSPECIFIED, &result);

    if (result != MEMTX_OK) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "%s: cannot read PTC program word at 0x%08x\n",
                      TYPE_SIFLI_RAMLESS, addr);
        return 0;
    }
    return v;
}

/*
 * The program table's base lives in the CM0AR of the DMA channel the LCD uses
 * for it. DMA_SUPPORT_DYN_CHANNEL_ALLOC makes HAL_DMA_AllocChannel() pick that
 * channel, so it is not fixed: the board's dma_config.h assigns UART1 TX and
 * UART2 RX to DMA1 channel 5 too. The loader's channel is the enabled one
 * whose destination is PTC1.TCR1.
 */
static uint32_t sifli_ramless_ptc_base(SifliRamlessState *s)
{
    int i;

    for (i = 0; i < DMAC1_NUM_CHANNELS; i++) {
        hwaddr ch = DMAC1_BASE + DMA_CH_BASE + i * DMA_CH_STRIDE;
        uint32_t ccr = sifli_ramless_ldl(s, ch + DMA_CCR);
        uint32_t cpar = sifli_ramless_ldl(s, ch + DMA_CPAR);
        uint32_t cm0ar = sifli_ramless_ldl(s, ch + DMA_CM0AR);

        if ((ccr & DMA_CCR_EN) && cpar == PTC1_TCR1_ADDR &&
            sifli_ramless_is_sram(cm0ar)) {
            return cm0ar;
        }
    }

    return 0;
}

/*
 * One frame boundary. The PTC program would write IER from the patched table
 * word and raise TCIF4; it would also have moved the layer pointer into
 * EXTDMA.SRCAR, which is what DPI_HW_FSM_UPDATE_LAYER_DATA_DONE() compares
 * against the layer it was given.
 */
static void sifli_ramless_tick(void *opaque)
{
    SifliRamlessState *s = opaque;
    uint32_t enable;
    uint32_t layer;

    /* Keep sampling at the panel rate even if the table is not known yet. */
    timer_mod(s->frame_timer,
              qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + SIFLI_RAMLESS_FRAME_NS);

    if (!s->code_base) {
        s->code_base = sifli_ramless_ptc_base(s);
        if (!s->code_base) {
            return;
        }
    }

    enable = sifli_ramless_ldl(s, s->code_base + PTC_IRQ_ENABLE_WORD * 4);
    if (enable) {
        layer = sifli_ramless_ldl(s,
                                  s->code_base + PTC_LAYER_SRC_WORD * 4);
        if (sifli_ramless_is_framebuffer(layer)) {
            s->extdma[EXTDMA_SRCAR] = layer;
            if (s->lcdc) {
                sifli_lcdc_render_layer(SIFLI_LCDC(s->lcdc), layer);
            }
        }

        s->ptc[PTC_ISR] |= PTC_ISR_TCIF4;
        s->ptc[PTC_IER] |= PTC_IER_TCIE4;
        sifli_ramless_update_irq(s);

        /*
         * DPI_HW_FSM_UPDATE_LAYER_DATA_DONE() disables the interrupt by
         * clearing this word; do it here too so a frame with no waiting draw
         * does not raise the line again on the next tick.
         */
        address_space_stl_le(&address_space_memory,
                             s->code_base + PTC_IRQ_ENABLE_WORD * 4, 0,
                             MEMTXATTRS_UNSPECIFIED, NULL);
    }
}

static uint64_t sifli_ramless_ptc_read(void *opaque, hwaddr addr, unsigned size)
{
    SifliRamlessState *s = opaque;
    unsigned idx = addr >> 2;

    if (idx >= PTC_NREGS) {
        return 0;
    }
    return extract32(s->ptc[idx], (addr & 3) * 8, size * 8);
}

static void sifli_ramless_ptc_write(void *opaque, hwaddr addr, uint64_t val,
                                    unsigned size)
{
    SifliRamlessState *s = opaque;
    unsigned idx = addr >> 2;
    unsigned shift = (addr & 3) * 8;
    uint32_t field, v;

    if (idx >= PTC_NREGS) {
        return;
    }
    field = (size >= 4) ? ~0u : (((1u << (size * 8)) - 1) << shift);
    v = ((uint32_t)val << shift) & field;

    switch (idx) {
    case PTC_ICR:
        s->ptc[PTC_ISR] &= ~(v & 0xff);
        sifli_ramless_update_irq(s);
        return;
    case PTC_IER:
        s->ptc[PTC_IER] = (s->ptc[PTC_IER] & ~field) | (v & field);
        sifli_ramless_update_irq(s);
        return;
    case PTC_MEM3:
        s->ptc[PTC_MEM3] = (s->ptc[PTC_MEM3] & ~field) | (v & field);
        if (s->ptc[PTC_MEM3] == PTC_MEM3_STOP_MAGIC) {
            /*
             * The model does not execute the PTC stop program, so complete
             * the handshake here; without it WAIT_EXECUTE_CODE_DONE() spins
             * for a second and then HAL_LCDC_ASSERT() hangs the CPU. Stop
             * what the program's tail would stop as well, so the frame timer
             * cannot keep reading the table after the driver frees it.
             */
            s->ptc[PTC_MEM3] |= PTC_MEM3_DONE_FLAG;
            timer_del(s->frame_timer);
            s->code_base = 0;
            s->extdma[EXTDMA_CCR] &= ~EXTDMA_CCR_EN;
        }
        return;
    default:
        s->ptc[idx] = (s->ptc[idx] & ~field) | (v & field);
        return;
    }
}

static uint64_t sifli_ramless_extdma_read(void *opaque, hwaddr addr,
                                          unsigned size)
{
    SifliRamlessState *s = opaque;
    unsigned idx = addr >> 2;

    if (idx >= EXTDMA_NREGS) {
        return 0;
    }
    return extract32(s->extdma[idx], (addr & 3) * 8, size * 8);
}

static void sifli_ramless_extdma_write(void *opaque, hwaddr addr,
                                       uint64_t val, unsigned size)
{
    SifliRamlessState *s = opaque;
    unsigned idx = addr >> 2;
    unsigned shift = (addr & 3) * 8;
    uint32_t field, v;

    if (idx >= EXTDMA_NREGS) {
        return;
    }
    field = (size >= 4) ? ~0u : (((1u << (size * 8)) - 1) << shift);
    v = ((uint32_t)val << shift) & field;

    switch (idx) {
    case EXTDMA_IFCR:
        s->extdma[EXTDMA_ISR] &= ~(v & 0xff);
        sifli_ramless_update_extdma_irq(s);
        return;
    default:
        s->extdma[idx] = (s->extdma[idx] & ~field) | (v & field);
        break;
    }

    if (idx == EXTDMA_CCR && (s->extdma[EXTDMA_CCR] & EXTDMA_CCR_EN)) {
        /*
         * DPI_HW_FSM_START() writes the DMA channel's CM0AR just before it
         * enables EXTDMA, and drv_lcd frees and reallocates the table across
         * a display close/open. Re-sample here so a new table is picked up.
         */
        s->code_base = sifli_ramless_ptc_base(s);

        /*
         * A memcpy flush is a plain transfer; the DPI start leaves CNDTR
         * alone, where the program's own transfer is not the CPU's to run.
         * Either way the model must retire CNDTR, because
         * DPI_HW_FSM_START() waits for it to fall to zero.
         */
        sifli_ramless_extdma_run(s);
        sifli_ramless_update_extdma_irq(s);

        timer_mod(s->frame_timer,
                  qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) +
                  SIFLI_RAMLESS_FRAME_NS);
    }
}

static const MemoryRegionOps sifli_ramless_ptc_ops = {
    .read = sifli_ramless_ptc_read,
    .write = sifli_ramless_ptc_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = {
        .min_access_size = 1,
        .max_access_size = 4,
    },
};

static const MemoryRegionOps sifli_ramless_extdma_ops = {
    .read = sifli_ramless_extdma_read,
    .write = sifli_ramless_extdma_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = {
        .min_access_size = 1,
        .max_access_size = 4,
    },
};

static void sifli_ramless_reset(DeviceState *dev)
{
    SifliRamlessState *s = SIFLI_RAMLESS(dev);

    memset(s->ptc, 0, sizeof(s->ptc));
    memset(s->extdma, 0, sizeof(s->extdma));
    s->code_base = 0;
    timer_del(s->frame_timer);
    qemu_set_irq(s->irq, 0);
    qemu_set_irq(s->extdma_irq, 0);
}

static void sifli_ramless_init(Object *obj)
{
    SifliRamlessState *s = SIFLI_RAMLESS(obj);

    sysbus_init_irq(SYS_BUS_DEVICE(obj), &s->irq);
    sysbus_init_irq(SYS_BUS_DEVICE(obj), &s->extdma_irq);

    memory_region_init_io(&s->ptc_mmio, obj, &sifli_ramless_ptc_ops, s,
                          TYPE_SIFLI_RAMLESS ".ptc",
                          SIFLI_RAMLESS_PTC_MMIO_SIZE);
    sysbus_init_mmio(SYS_BUS_DEVICE(obj), &s->ptc_mmio);

    memory_region_init_io(&s->extdma_mmio, obj, &sifli_ramless_extdma_ops, s,
                          TYPE_SIFLI_RAMLESS ".extdma",
                          SIFLI_RAMLESS_EXTDMA_MMIO_SIZE);
    sysbus_init_mmio(SYS_BUS_DEVICE(obj), &s->extdma_mmio);

    s->frame_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, sifli_ramless_tick, s);
}

static const Property sifli_ramless_props[] = {
    DEFINE_PROP_LINK("lcdc", SifliRamlessState, lcdc, TYPE_SIFLI_LCDC,
                     DeviceState *),
};

static void sifli_ramless_class_init(ObjectClass *klass, const void *data)
{
    DeviceClass *dc = DEVICE_CLASS(klass);

    device_class_set_legacy_reset(dc, sifli_ramless_reset);
    device_class_set_props(dc, sifli_ramless_props);
}

static const TypeInfo sifli_ramless_info = {
    .name          = TYPE_SIFLI_RAMLESS,
    .parent        = TYPE_SYS_BUS_DEVICE,
    .instance_size = sizeof(SifliRamlessState),
    .instance_init = sifli_ramless_init,
    .class_init    = sifli_ramless_class_init,
};

static void sifli_ramless_register_types(void)
{
    type_register_static(&sifli_ramless_info);
}

type_init(sifli_ramless_register_types)
