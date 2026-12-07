/*
 * SiFli EPIC 2D graphics engine
 *
 * Register map from the SiFli SDK's drivers/cmsis/sf32lb52x/epic.h.
 *
 * EPIC has no operation code. EPIC_RUN() in the HAL is a single
 * "COMMAND |= START" (bf0_hal_epic.c:522), and COMMAND only defines START
 * and RESET, so what a job does is implied entirely by which layer registers
 * are live and what the output registers say. This model reads the job the
 * same way the hardware would: fill the canvas rectangle if it is asked to,
 * then composite each active layer onto it.
 *
 * That collapses the HAL's fill, copy and blend entry points into one path,
 * because on hardware they are one path -- HAL_EPIC_Copy_IT and
 * HAL_EPIC_BlendStart* differ only in the registers they leave behind.
 *
 * Thin semantics again:
 *
 *   - The job finishes inside the write that sets START, so STATUS reads
 *     back zero. This is not an optimisation: EPIC_WaitDone() on 52x is a
 *     bare "while (STATUS != 0)", and EPIC_WaitValidInstance() redirects
 *     writes to a RAM shadow instance and then calls it, so a model that
 *     reported a busy engine would spin forever rather than finish.
 *   - EOF_IRQ is sticky and the interrupt is a level, gated by
 *     SETTING.EOF_IRQ_MASK. The HAL clears it by writing the status back.
 *   - The VL layer's rotation and scaling are done, as an inverse map from
 *     output pixels back to source ones; see the comment on
 *     epic_draw_layer_transformed(). A layer with no transform still takes
 *     the rectangle path, byte for byte.
 *   - The EZIP co-engine's decoded frame goes through that same map when the
 *     layer is scaled. The HAL allows scaling a co-engine layer and only
 *     refuses rotating one (bf0_hal_epic.c:6196-6204), so the two cases are
 *     scaled and not-scaled; a co-engine layer with an angle set is not
 *     something the HAL can produce and is drawn untransformed with a log.
 *   - A layer mask (MASK_CFG) multiplies or replaces the layer alpha from an
 *     A8/A4 coverage buffer; its rectangle is in canvas coordinates.
 *
 * What is still not here, and is logged rather than silently mis-drawn:
 * mirroring (the HAL supports it, the SDK's own drivers never ask for it),
 * YUV input, dithering, the L8 source format (it needs
 * the palette), rotation of a co-engine layer, and output straight to the
 * LCD (AHB_CTRL.DESTINATION). A
 * job that uses one of those still completes, so that firmware waiting on it
 * is not left hanging, but the pixels it produced are not the ones hardware
 * would have produced.
 *
 * L1 and L2 are absent on this part: the HAL defines EPIC_L2_L1_INVALID for
 * SF32LB52X. Their registers exist and are stored, but no job can reach
 * them.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "qapi/error.h"
#include "hw/display/sifli-epic.h"
#include "hw/irq.h"
#include "hw/qdev-properties.h"
#include "qemu/bswap.h"
#include "qemu/log.h"
#include "qemu/module.h"
#include "system/address-spaces.h"
#include "system/memory.h"

#include <math.h>

/*
 * The most pixels one job may touch. A 10-bit coordinate space is 1024x1024;
 * the cap only bites on a register set that could not have come from the
 * HAL, and keeps a wild rectangle from being turned into a wild allocation.
 */
#define EPIC_MAX_PIXELS         (1024 * 1024)

/* What a layer's registers say, pulled out of the flat register file. */
typedef struct EpicLayer {
    const char *name;       /* for the log messages */
    unsigned channel;       /* what COENG_CFG.CH_SEL calls this layer */
    unsigned cfg_off;       /* SIFLI_EPIC_<name>_CFG */
    unsigned tl_off;
    unsigned br_off;
    unsigned src_off;
    unsigned fill_off;
    unsigned filter_off;    /* SIFLI_EPIC_<name>_FILTER */
    unsigned mask_en;       /* MASK_CFG bit that enables this layer's mask */
    unsigned misc_off;      /* SIFLI_EPIC_<name>_MISC_CFG */
    bool transformable;     /* has the EXTENTS/ROT/SCALE block at all */

    /*
     * The transform's own parameter registers. The rest of that block sits at
     * the fixed offsets below, because every layer that has one has the same
     * one -- VL and L2 differ in where their blocks start, not in their shape
     * -- but these two are not inside the layer block and so are not a
     * constant distance from its CFG.
     *
     * Only read for a transformable layer; left zero otherwise.
     */
    unsigned rot_m_off;     /* ROT_M_CFG1; CFG2/CFG3 follow at +4 and +8 */
    unsigned scale_init_off;/* SCALE_INIT_CFG1; CFG2 follows at +4 */
} EpicLayer;

/*
 * Offsets within a transformable layer's block, from its CFG. Checked
 * against both VL (CFG 0x01c) and L2 (CFG 0x090) in the SDK's epic.h, which
 * declare the same twelve registers in the same order.
 */
#define EPIC_XF_EXTENTS_DELTA   0x0c
#define EPIC_XF_ROT_DELTA       0x18
#define EPIC_XF_SCALE_H_DELTA   0x20
#define EPIC_XF_SCALE_V_DELTA   0x24

/*
 * The layers a series has, listed in the order the hardware composites them:
 * furthest from the viewer first. L0 is the graphics layer the HAL paints
 * backgrounds and copies into; VL is the video layer that goes on top of it,
 * which is also the one HAL_EPIC_ConfigFilling sets up when it fills with an
 * alpha rather than an opaque colour. 56x adds L1 and L2 between them, and
 * its compositor allocates upwards from L2, so a model that stopped at L0 and
 * VL would silently drop the upper layers of a multi-layer frame.
 *
 * The channel numbers are HAL LayerIdx2CH's, not the layer index
 * (bf0_hal_epic.c:1445): the co-engine selects a channel, and the mapping --
 * VL 0, L0 1, L1 2, L2 3 -- is the same on both series.
 */
static const EpicLayer epic_layers_52x[] = {
    { "L0", 1, SIFLI_EPIC_L0_CFG, SIFLI_EPIC_L0_TL_POS, SIFLI_EPIC_L0_BR_POS,
      SIFLI_EPIC_L0_SRC, SIFLI_EPIC_L0_FILL, SIFLI_EPIC_L0_FILTER,
      EPIC_MASK_CFG_L0_EN, SIFLI_EPIC_L0_MISC_CFG, false, 0, 0 },
    { "VL", 0, SIFLI_EPIC_VL_CFG, SIFLI_EPIC_VL_TL_POS, SIFLI_EPIC_VL_BR_POS,
      SIFLI_EPIC_VL_SRC, SIFLI_EPIC_VL_FILL, SIFLI_EPIC_VL_FILTER,
      EPIC_MASK_CFG_VL_EN, SIFLI_EPIC_VL_MISC_CFG, true,
      SIFLI_EPIC_VL_ROT_M_CFG1, SIFLI_EPIC_VL_SCALE_INIT_CFG1 },
};

static const EpicLayer epic_layers_56x[] = {
    { "L0", 1, SIFLI_EPIC_L0_CFG, SIFLI_EPIC_L0_TL_POS, SIFLI_EPIC_L0_BR_POS,
      SIFLI_EPIC_L0_SRC, SIFLI_EPIC_L0_FILL, SIFLI_EPIC_L0_FILTER,
      EPIC_MASK_CFG_L0_EN, SIFLI_EPIC_L0_MISC_CFG, false, 0, 0 },
    /*
     * L1 has no EXTENTS/ROT/SCALE block: it is a plain rectangle like L0, so
     * there is nothing to transform and no transform registers to name.
     */
    { "L1", 2, SIFLI_EPIC_L1_CFG, SIFLI_EPIC_L1_TL_POS, SIFLI_EPIC_L1_BR_POS,
      SIFLI_EPIC_L1_SRC, SIFLI_EPIC_L1_FILL, SIFLI_EPIC_L1_FILTER,
      EPIC_MASK_CFG_L1_EN, SIFLI_EPIC_L1_MISC_CFG, false, 0, 0 },
    { "L2", 3, SIFLI_EPIC_L2_CFG, SIFLI_EPIC_L2_TL_POS, SIFLI_EPIC_L2_BR_POS,
      SIFLI_EPIC_L2_SRC, SIFLI_EPIC_L2_FILL, SIFLI_EPIC_L2_FILTER,
      EPIC_MASK_CFG_L2_EN, SIFLI_EPIC_L2_MISC_CFG, true,
      SIFLI_EPIC_L2_ROT_M_CFG1, SIFLI_EPIC_L2_SCALE_INIT_CFG1 },
    { "VL", 0, SIFLI_EPIC_VL_CFG, SIFLI_EPIC_VL_TL_POS, SIFLI_EPIC_VL_BR_POS,
      SIFLI_EPIC_VL_SRC, SIFLI_EPIC_VL_FILL, SIFLI_EPIC_VL_FILTER,
      EPIC_MASK_CFG_VL_EN, SIFLI_EPIC_VL_MISC_CFG, true,
      SIFLI_EPIC_VL_ROT_M_CFG1, SIFLI_EPIC_VL_SCALE_INIT_CFG1 },
};

/*
 * 57x has the same four layers, but L2 is the colour-matrix layer: its block
 * holds L2_MAT_A0..C2 instead of EXTENTS/ROT/SCALE, so it has no transform
 * registers in the sense this model implements. Treating it as a plain
 * rectangle is the honest subset -- a matrix-transformed L2 is drawn without
 * its matrix rather than with a guessed one.
 */
static const EpicLayer epic_layers_57x[] = {
    { "L0", 1, SIFLI_EPIC_L0_CFG, SIFLI_EPIC_L0_TL_POS, SIFLI_EPIC_L0_BR_POS,
      SIFLI_EPIC_L0_SRC, SIFLI_EPIC_L0_FILL, SIFLI_EPIC_L0_FILTER,
      EPIC_MASK_CFG_L0_EN, SIFLI_EPIC_L0_MISC_CFG, false, 0, 0 },
    { "L1", 2, SIFLI_EPIC_L1_CFG, SIFLI_EPIC_L1_TL_POS, SIFLI_EPIC_L1_BR_POS,
      SIFLI_EPIC_L1_SRC, SIFLI_EPIC_L1_FILL, SIFLI_EPIC_L1_FILTER,
      EPIC_MASK_CFG_L1_EN, SIFLI_EPIC_L1_MISC_CFG, false, 0, 0 },
    { "L2", 3, SIFLI_EPIC_L2_CFG, SIFLI_EPIC_L2_TL_POS, SIFLI_EPIC_L2_BR_POS,
      SIFLI_EPIC57_L2_SRC, SIFLI_EPIC57_L2_FILL, SIFLI_EPIC57_L2_FILTER,
      EPIC_MASK_CFG_L2_EN, SIFLI_EPIC57_L2_MISC_CFG, false, 0, 0 },
    { "VL", 0, SIFLI_EPIC_VL_CFG, SIFLI_EPIC_VL_TL_POS, SIFLI_EPIC_VL_BR_POS,
      SIFLI_EPIC_VL_SRC, SIFLI_EPIC_VL_FILL, SIFLI_EPIC_VL_FILTER,
      EPIC_MASK_CFG_VL_EN, SIFLI_EPIC_VL_MISC_CFG, true,
      SIFLI_EPIC57_VL_ROT_M_CFG1, SIFLI_EPIC57_VL_SCALE_INIT_CFG1 },
};

static const EpicLayer epic_layers_58x[] = {
    { "L0", 1, SIFLI_EPIC_L0_CFG, SIFLI_EPIC_L0_TL_POS, SIFLI_EPIC_L0_BR_POS,
      SIFLI_EPIC_L0_SRC, SIFLI_EPIC_L0_FILL, SIFLI_EPIC_L0_FILTER,
      EPIC_MASK_CFG_L0_EN, SIFLI_EPIC_L0_MISC_CFG, false, 0, 0 },
    { "L1", 2, SIFLI_EPIC_L1_CFG, SIFLI_EPIC_L1_TL_POS, SIFLI_EPIC_L1_BR_POS,
      SIFLI_EPIC_L1_SRC, SIFLI_EPIC_L1_FILL, SIFLI_EPIC_L1_FILTER,
      EPIC_MASK_CFG_L1_EN, SIFLI_EPIC_L1_MISC_CFG, false, 0, 0 },
    { "L2", 3, SIFLI_EPIC_L2_CFG, SIFLI_EPIC_L2_TL_POS, SIFLI_EPIC_L2_BR_POS,
      SIFLI_EPIC_L2_SRC, SIFLI_EPIC_L2_FILL, SIFLI_EPIC_L2_FILTER,
      EPIC_MASK_CFG_L2_EN, SIFLI_EPIC_L2_MISC_CFG, true,
      SIFLI_EPIC58_L2_ROT_M_CFG1, SIFLI_EPIC58_L2_SCALE_INIT_CFG1 },
    { "VL", 0, SIFLI_EPIC_VL_CFG, SIFLI_EPIC_VL_TL_POS, SIFLI_EPIC_VL_BR_POS,
      SIFLI_EPIC_VL_SRC, SIFLI_EPIC_VL_FILL, SIFLI_EPIC_VL_FILTER,
      EPIC_MASK_CFG_VL_EN, SIFLI_EPIC_VL_MISC_CFG, true,
      SIFLI_EPIC58_VL_ROT_M_CFG1, SIFLI_EPIC58_VL_SCALE_INIT_CFG1 },
};

typedef struct EpicPixel {
    uint8_t r, g, b, a;
} EpicPixel;

/*
 * What a layer's CFG says, plus the one thing that comes from the MISC_CFG
 * beside it. Both drawing paths read the same fields out of the same word, so
 * it is decoded once here rather than once per path.
 */
typedef struct EpicLayerCfg {
    unsigned format;        /* CFG.FORMAT, one of the EPIC_FMT_* */
    unsigned src_bpp;       /* bytes per source pixel, from the format */
    unsigned src_stride;    /* bytes per source row */
    unsigned alpha;         /* CFG.ALPHA, the alpha to use when told to */
    bool active;            /* CFG.ACTIVE: this layer is part of the job */
    bool alpha_sel;         /* take the alpha from CFG rather than the pixel */
    bool blend;             /* scale the pixel's own alpha by CFG.ALPHA */
    bool filter_en;         /* CFG.FILTER_EN: reject the FILTER colour */
    bool mirrored;          /* MISC_CFG asks for a flip */
} EpicLayerCfg;

/*
 * The registers outside the layer blocks: the job, the canvas, the mask and
 * the AHB interface. They sit at the same offsets on 52x and 56x, move on
 * both newer series, and one of them (COENG_CFG) does not exist on 58x at
 * all -- hence a table rather than constants.
 */
typedef struct EpicGlobals {
    unsigned command, status, eof_irq, setting;
    unsigned canvas_tl, canvas_br, canvas_bg;
    unsigned mask_cfg, mask_tl, mask_br, mask_src;
    unsigned coeng_cfg;         /* 0: this series has no co-engine */
    unsigned ahb_ctrl, ahb_mem, ahb_stride;
} EpicGlobals;

/*
 * Field widths the transform and mask units use. They are per-variant for the
 * same reason: 57x widened most of them by three bits, and 57x also moved
 * DEG_FORCE out of MISC_CFG into VL_ROT.
 */
typedef struct EpicGeometry {
    uint32_t coord_msk;         /* TL/BR coordinate field, both axes */
    uint32_t extents_msk;       /* EXTENTS max line/col */
    uint32_t pitch_msk;         /* SCALE_RATIO_H/V */
    uint32_t init_msk;          /* SCALE_INIT_CFG1/2 */
    uint32_t pivot_msk;         /* ROT_M_CFG2 pivot, both axes */
    unsigned pivot_sign_bit;
    uint32_t xtl_msk;           /* ROT_M_CFG3 source TL, both axes */
    unsigned xtl_sign_bit;
    uint32_t o_format_msk;      /* AHB_CTRL.O_FORMAT */
    uint32_t mask_width_msk;
    unsigned mask_width_pos;
    uint32_t mask_active;
    uint32_t deg_force_rot;     /* DEG_FORCE in VL_ROT, or 0 */
    uint32_t deg_force_misc;    /* DEG_FORCE in MISC_CFG, or 0 */
} EpicGeometry;

/*
 * One series' EPIC: how it reads a layer's configuration, which layers it
 * has, and where the rest of its registers live. The machine picks one by
 * name, because the same binary carries every series.
 *
 * The decodes are written out rather than driven from a bitfield table. There
 * are a dozen numbers in each; a table would be a dozen indices serving a
 * dozen lines, and these can be read against the SDK's own headers -- where
 * the fields are named the same way -- at a glance.
 */
typedef struct SifliEpicVariant {
    void (*decode)(uint32_t cfg, uint32_t misc, EpicLayerCfg *out);
    const EpicLayer *layers;
    unsigned num_layers;
    const EpicGlobals *globals;
    const EpicGeometry *geom;
} SifliEpicVariant;

/* ------------------------------------------------------------------ */
/* Pixel formats.                                                      */
/* ------------------------------------------------------------------ */

/*
 * Bytes per pixel of a source layer, by CFG.FORMAT. A4 and A2 are packed,
 * so they have no whole number of bytes per pixel; epic_read_pixel()
 * handles their sub-byte addressing separately.
 */
static unsigned epic_src_bpp(unsigned format)
{
    switch (format) {
    case EPIC_FMT_RGB565:
        return 2;
    case EPIC_FMT_ARGB8565:
    case EPIC_FMT_RGB888:
        return 3;
    case EPIC_FMT_ARGB8888:
        return 4;
    case EPIC_FMT_A8:
    case EPIC_FMT_L8:
    case EPIC_FMT_A4:
    case EPIC_FMT_A2:
    default:
        return 1;
    }
}

/* Bytes per pixel of the destination, by AHB_CTRL.O_FORMAT. */
static unsigned epic_dst_bpp(unsigned o_format)
{
    switch (o_format) {
    case EPIC_OUT_RGB565:
        return 2;
    case EPIC_OUT_RGB888:
    case EPIC_OUT_ARGB8565:
        return 3;
    case EPIC_OUT_ARGB8888:
    default:
        return 4;
    }
}

/* --- the 565 family, which both the source and the destination speak --- */

static void epic_unpack565(uint16_t v, EpicPixel *px)
{
    unsigned r = (v >> 11) & 0x1f;
    unsigned g = (v >> 5) & 0x3f;
    unsigned b = v & 0x1f;

    px->r = (r << 3) | (r >> 2);
    px->g = (g << 2) | (g >> 4);
    px->b = (b << 3) | (b >> 2);
}

static uint16_t epic_pack565(EpicPixel px)
{
    return ((px.r >> 3) << 11) | ((px.g >> 2) << 5) | (px.b >> 3);
}

static EpicPixel epic_decode_pixel(const uint8_t *p, unsigned format)
{
    EpicPixel px = { 0, 0, 0, 0xff };

    switch (format) {
    case EPIC_FMT_RGB565:
        epic_unpack565(lduw_le_p(p), &px);
        break;
    case EPIC_FMT_RGB888:
        px.b = p[0];
        px.g = p[1];
        px.r = p[2];
        break;
    case EPIC_FMT_ARGB8888:
        px.b = p[0];
        px.g = p[1];
        px.r = p[2];
        px.a = p[3];
        break;
    case EPIC_FMT_ARGB8565:
        epic_unpack565(lduw_le_p(p), &px);
        px.a = p[2];
        break;
    case EPIC_FMT_A8:
        /* Alpha only: the colour comes from the layer's FILL register. */
        px.a = p[0];
        px.r = px.g = px.b = 0;
        break;
    case EPIC_FMT_L8:
    default:
        /* Luminance, and the palette formats: not decoded. */
        px.a = 0;
        break;
    }

    return px;
}

/* Ax layers carry their colour in FILL; ALPHA scales per-pixel coverage. */
static unsigned epic_layer_alpha(SifliEpicState *s, const EpicLayer *l,
                                 const EpicLayerCfg *lc, EpicPixel *px)
{
    if (lc->format == EPIC_FMT_A8 || lc->format == EPIC_FMT_A4 ||
        lc->format == EPIC_FMT_A2) {
        uint32_t fill = s->reg[l->fill_off / 4];

        px->r = (fill >> 16) & 0xff;
        px->g = (fill >> 8) & 0xff;
        px->b = fill & 0xff;
    }

    if (lc->alpha_sel) {
        return lc->alpha;
    }
    if (lc->blend) {
        return (px->a * lc->alpha + 127) / 255;
    }
    return px->a;
}

static void epic_encode_pixel(uint8_t *p, unsigned o_format, EpicPixel px)
{
    switch (o_format) {
    case EPIC_OUT_RGB565:
        stw_le_p(p, epic_pack565(px));
        break;
    case EPIC_OUT_RGB888:
        p[0] = px.b;
        p[1] = px.g;
        p[2] = px.r;
        break;
    case EPIC_OUT_ARGB8565:
        stw_le_p(p, epic_pack565(px));
        p[2] = px.a;
        break;
    case EPIC_OUT_ARGB8888:
    default:
        p[0] = px.b;
        p[1] = px.g;
        p[2] = px.r;
        p[3] = px.a;
        break;
    }
}

/* ------------------------------------------------------------------ */
/* Guest memory helpers.                                               */
/* ------------------------------------------------------------------ */

static bool epic_guest_read(uint32_t addr, void *buf, size_t len)
{
    return address_space_read(&address_space_memory, addr,
                              MEMTXATTRS_UNSPECIFIED, buf, len) == MEMTX_OK;
}

/* Ax samples are low-bit first, with each row padded to a byte. */
static bool epic_read_pixel(uint32_t src, unsigned stride, unsigned x,
                            unsigned y, unsigned format, EpicPixel *px)
{
    unsigned bits = format == EPIC_FMT_A4 ? 4 :
                    format == EPIC_FMT_A2 ? 2 : 0;
    unsigned bytes = epic_src_bpp(format);
    uint64_t offset = bits ? (uint64_t)x * bits / 8 : (uint64_t)x * bytes;
    uint64_t addr = src + (uint64_t)y * stride + offset;
    uint8_t raw[4];

    /* The HAL encodes a constant-colour MONO layer as A8 with zero stride. */
    if (!stride && format == EPIC_FMT_A8) {
        *px = (EpicPixel) { .a = 255 };
        return true;
    }
    if (addr > UINT32_MAX ||
        !epic_guest_read(addr, raw, bits ? 1 : bytes)) {
        return false;
    }
    if (bits) {
        unsigned mask = (1u << bits) - 1;

        *px = (EpicPixel) { .a = ((raw[0] >> ((x * bits) % 8)) & mask) *
                                 (255 / mask) };
    } else {
        *px = epic_decode_pixel(raw, format);
    }
    return true;
}

static bool epic_guest_write(uint32_t addr, const void *buf, size_t len)
{
    return address_space_write(&address_space_memory, addr,
                               MEMTXATTRS_UNSPECIFIED, buf, len) == MEMTX_OK;
}

/*
 * The coverage mask, if MASK_CFG enables one for this layer.
 *
 * MASK_TL_POS/MASK_BR_POS are canvas coordinates, so a mask does not follow a
 * rotated or scaled layer. With OVERWRITE the sample replaces the layer alpha
 * outright; otherwise it scales it.
 */
static unsigned epic_mask_alpha(SifliEpicState *s, const EpicLayer *l,
                                unsigned x, unsigned y, unsigned alpha)
{
    const EpicGlobals *glob = s->variant->globals;
    const EpicGeometry *g = s->variant->geom;
    uint32_t cfg = s->reg[glob->mask_cfg / 4];
    uint32_t tl, br, width, src;
    unsigned x0, y0, mx;
    uint8_t mask;

    if (!(cfg & g->mask_active) || !(cfg & l->mask_en)) {
        return alpha;
    }

    tl = s->reg[glob->mask_tl / 4];
    br = s->reg[glob->mask_br / 4];
    x0 = tl & g->coord_msk;
    y0 = (tl & (g->coord_msk << 16)) >> EPIC_CANVAS_Y_Pos;
    if (x < x0 || y < y0 || x > (br & g->coord_msk) ||
        y > ((br & (g->coord_msk << 16)) >> EPIC_CANVAS_Y_Pos)) {
        return 0;
    }

    width = (cfg & g->mask_width_msk) >> g->mask_width_pos;
    src = s->reg[glob->mask_src / 4];
    mx = x - x0;
    if (!epic_guest_read(src + (uint64_t)(y - y0) * width +
                         ((cfg & EPIC_MASK_CFG_A4) ? mx / 2 : mx),
                         &mask, 1)) {
        return 0;
    }
    if (cfg & EPIC_MASK_CFG_A4) {
        mask = ((mask >> ((mx & 1) * 4)) & 15) * 17;
    }

    return (cfg & EPIC_MASK_CFG_OVERWRITE) ? mask :
                                             (alpha * mask + 127) / 255;
}

/* ------------------------------------------------------------------ */
/* The job.                                                            */
/* ------------------------------------------------------------------ */

/*
 * The interrupt is the level of "end of frame latched" masked by "firmware
 * wants to hear about it", so both registers change what the line does and
 * both go through here.
 */
static void epic_update_irq(SifliEpicState *s)
{
    const EpicGlobals *g = s->variant->globals;
    bool armed = (s->reg[g->setting / 4] & EPIC_SETTING_EOF_IRQ_MASK) &&
                 (s->reg[g->eof_irq / 4] & EPIC_EOF_IRQ_STATUS);

    qemu_set_irq(s->irq, armed);
    qemu_set_irq(s->irq_acpu, armed);
}

static void epic_finish(SifliEpicState *s)
{
    const EpicGlobals *g = s->variant->globals;

    s->reg[g->status / 4] = 0;
    s->reg[g->eof_irq / 4] |= EPIC_EOF_IRQ_STATUS;
    epic_update_irq(s);
}

/*
 * Composite one pixel onto the canvas and re-encode it.
 *
 * The alpha handed in comes from epic_layer_alpha(): ALPHA_SEL takes the
 * register's constant, ALPHA_BLEND scales the source pixel's coverage by it,
 * and with neither bit the pixel's own alpha is used -- which is 255 for the
 * colour-only formats. epic_mask_alpha() may have scaled or replaced it since.
 */
static void epic_composite(uint8_t *dst, unsigned o_format, unsigned format,
                           EpicPixel px, unsigned a)
{
    if (a != 255) {
        EpicPixel under = epic_decode_pixel(dst, o_format);
        unsigned out_a = a + (under.a * (255 - a) + 127) / 255;
        unsigned weight = under.a * (255 - a);
        unsigned denominator = a * 255 + weight;

        if (denominator) {
            px.r = (px.r * a * 255 + under.r * weight + denominator / 2) /
                   denominator;
            px.g = (px.g * a * 255 + under.g * weight + denominator / 2) /
                   denominator;
            px.b = (px.b * a * 255 + under.b * weight + denominator / 2) /
                   denominator;
        }
        px.a = out_a;
    } else if (format == EPIC_FMT_RGB565 || format == EPIC_FMT_RGB888) {
        /* No alpha channel in the source; the output has one. */
        px.a = 255;
    }

    epic_encode_pixel(dst, o_format, px);
}

/*
 * Draw a layer whose pixels come from the EZIP co-engine instead of memory.
 *
 * The decoded frame is the window EZIP was asked for, in source-image
 * coordinates: frame pixel (0, 0) is source pixel (start_col, start_row).
 * The layer registers describe the clipped source, so the window begins at
 * the layer/canvas intersection. The HAL refuses rotating such a layer
 * (bf0_hal_epic.c:6200) but allows scaling one, so this is only the
 * untransformed case; epic_draw_coeng_ezip_scaled() handles scaling.
 *
 * The decoded pixels are ARGB8888. The HAL passes EPIC_LAYER_OPAQUE for the
 * blend and leaves both alpha bits clear (bf0_hal_epic.c:3098), so the CFG's
 * alpha path leaves the decoded coverage alone. That is what the SDK's own
 * example_ezip check expects: it compares against the image composited onto
 * the background by that alpha.
 */
static void epic_draw_coeng_ezip(SifliEpicState *s, const EpicLayer *l,
                                 uint8_t *canvas, unsigned cx0, unsigned cy0,
                                 unsigned cw, unsigned ch, unsigned dst_bpp,
                                 unsigned o_format, unsigned lx0, unsigned ly0,
                                 unsigned lx1, unsigned ly1)
{
    SifliEzipFrame frame;
    EpicLayerCfg lc;
    unsigned fx0, fy0, x0, y0, x1, y1, x, y;

    s->variant->decode(s->reg[l->cfg_off / 4], s->reg[l->misc_off / 4],
                       &lc);

    if (s->ezip == NULL || !sifli_ezip_coeng_frame(s->ezip, &frame)) {
        /*
         * COENG_CFG says this layer's input is EZIP but nothing has been
         * decoded. Reading SRC instead would take the compressed stream for
         * pixels, and drawing nothing quietly would hide the mistake.
         */
        qemu_log_mask(LOG_GUEST_ERROR,
                      "sifli-epic: %s is fed by the EZIP co-engine but no "
                      "decoded frame is available; the layer is skipped\n",
                      l->name);
        return;
    }

    /* The decoded window starts at the layer/canvas intersection. */
    fx0 = MAX(lx0, cx0);
    fy0 = MAX(ly0, cy0);
    x0 = MAX(fx0, MAX(lx0, cx0));
    y0 = MAX(fy0, MAX(ly0, cy0));
    x1 = MIN(fx0 + frame.width - 1, MIN(lx1, cx0 + cw - 1));
    y1 = MIN(fy0 + frame.height - 1, MIN(ly1, cy0 + ch - 1));
    if (x1 < x0 || y1 < y0) {
        return;
    }

    for (y = y0; y <= y1; y++) {
        const uint8_t *row = frame.pixels +
                             (size_t)(y - fy0) * frame.width * 4;

        for (x = x0; x <= x1; x++) {
            const uint8_t *raw = row + (size_t)(x - fx0) * 4;
            uint8_t *dst = canvas + ((y - cy0) * cw + (x - cx0)) * dst_bpp;
            EpicPixel px = epic_decode_pixel(raw, EPIC_FMT_ARGB8888);
            unsigned a = epic_layer_alpha(s, l, &lc, &px);

            a = epic_mask_alpha(s, l, x, y, a);
            epic_composite(dst, o_format, EPIC_FMT_ARGB8888, px, a);
        }
    }
}

/* ------------------------------------------------------------------ */
/* VL layer rotation and scaling.                                      */
/* ------------------------------------------------------------------ */

/*
 * Sign-extend one of the signed fields of ROT_M_CFG2/3. They are eleven bits
 * on 52x/56x/58x and fourteen on 57x; the width comes from the variant. The
 * HAL only had to fit them in an unsigned field on 55x
 * (bf0_hal_epic.c:3193).
 */
static int32_t epic_vl_signed(uint32_t reg, uint32_t msk, unsigned pos,
                              unsigned sign_bit)
{
    int32_t v = (reg & msk) >> pos;

    return (v & (1 << sign_bit)) ? v - (1 << (sign_bit + 1)) : v;
}

/*
 * The sine and cosine the hardware rotates by, as Q16.16.
 *
 * The HAL computes them itself and leaves them in MISC_CFG as magnitudes in
 * Q1.12, with the signs coming from ROT_DEG's quadrant (bf0_hal_epic.c:3168).
 * When DEG_FORCE is clear the hardware would run its own calculator from
 * ROT_DEG, so derive them from the angle instead.
 *
 * Note ROT_DEG is whole degrees: the HAL's input angle is in 0.1 degrees and
 * it divides before writing, bumping an exact 0/90/180/270 by one so that the
 * quadrant is defined (bf0_hal_epic.c:2551).
 */
static void epic_vl_sin_cos(SifliEpicState *s, uint32_t rot, uint32_t misc,
                            int32_t *sin_q16, int32_t *cos_q16)
{
    const EpicGeometry *g = s->variant->geom;
    unsigned deg = (rot & EPIC_VL_ROT_DEG_Msk) >> EPIC_VL_ROT_DEG_Pos;
    int32_t sv, cv;

    if (!(rot & g->deg_force_rot) && !(misc & g->deg_force_misc)) {
        const double rad = deg * 0.017453292519943295;

        *sin_q16 = lround(sin(rad) * 65536.0);
        *cos_q16 = lround(cos(rad) * 65536.0);
        return;
    }

    sv = ((misc & EPIC_VL_MISC_CFG_SIN_FORCE_VALUE_Msk) >>
          EPIC_VL_MISC_CFG_SIN_FORCE_VALUE_Pos) <<
        (16 - EPIC_VL_SIN_COS_FRAC_BIT);
    cv = ((misc & EPIC_VL_MISC_CFG_COS_FORCE_VALUE_Msk) >>
          EPIC_VL_MISC_CFG_COS_FORCE_VALUE_Pos) <<
        (16 - EPIC_VL_SIN_COS_FRAC_BIT);

    /* The registers hold |sin| and |cos|; ROT_DEG says which quadrant. */
    if (deg >= 180) {
        sv = -sv;
    }
    if (deg >= 90 && deg < 270) {
        cv = -cv;
    }
    *sin_q16 = sv;
    *cos_q16 = cv;
}

/*
 * Whether a layer's transform registers ask for a transform at all. With none
 * of these set the layer is a plain rectangle copy and takes the byte-for-byte
 * path above, which is what keeps an untransformed job identical.
 *
 * The layer block's internal offsets and the ROT_M/SCALE_INIT registers are
 * the same on every series; where the block starts, how wide its fields are
 * and where DEG_FORCE lives come from the variant.
 */
static bool epic_vl_transform_active(SifliEpicState *s, const EpicLayer *l)
{
    const EpicGeometry *g = s->variant->geom;
    uint32_t rot = s->reg[(l->cfg_off + EPIC_XF_ROT_DELTA) / 4];
    uint32_t misc = s->reg[l->misc_off / 4];
    uint32_t mcfg1 = s->reg[l->rot_m_off / 4];
    uint32_t pitch_h = s->reg[(l->cfg_off + EPIC_XF_SCALE_H_DELTA) / 4] &
                       g->pitch_msk;
    uint32_t pitch_v = s->reg[(l->cfg_off + EPIC_XF_SCALE_V_DELTA) / 4] &
                       g->pitch_msk;

    if ((rot & EPIC_VL_ROT_DEG_Msk) || (rot & g->deg_force_rot) ||
        (misc & g->deg_force_misc) ||
        (mcfg1 & EPIC_VL_ROT_M_CFG1_M_MODE)) {
        return true;
    }
    /*
     * A step of zero is not a step. The HAL writes EPIC_SCALE_1 for a layer
     * it is not scaling -- both when it configures one and when it resets the
     * video layer's transform (bf0_hal_epic.c:3375-3379, :3479-3483) -- and
     * never leaves zero behind, so zero is a register set the hardware is not
     * asked to run. Reading it as a transform would collapse the whole
     * rectangle onto one source pixel; treat it as "not scaled".
     */
    if ((pitch_h != EPIC_VL_SCALE_1 && pitch_h != 0) ||
        (pitch_v != EPIC_VL_SCALE_1 && pitch_v != 0)) {
        return true;
    }
    if ((s->reg[l->scale_init_off / 4] & g->init_msk) ||
        (s->reg[(l->scale_init_off + 4) / 4] & g->init_msk)) {
        return true;
    }
    return false;
}

/*
 * The transform registers, read together and then used to walk an output
 * pixel back to the source coordinate it samples. Keeping them in one place
 * lets a co-engine layer go through the same mapping a memory layer does:
 * the HAL programs the scaler for both, and only the pixel source differs.
 */
typedef struct EpicVlTransform {
    unsigned lx0, ly0;          /* the layer's TL; lx is measured from it */
    int64_t pitch_x, pitch_y;   /* SCALE_RATIO_H/V, 16.16 */
    int64_t init_x, init_y;     /* SCALE_INIT_CFG1/2, 16.16 */
    int64_t pivot_x_16p16, pivot_y_16p16;
    int64_t xtl, ytl;           /* pre-rotation source TL, signed */
    int32_t sin_q16, cos_q16;
    bool rotating;
} EpicVlTransform;

static void epic_vl_transform_init(SifliEpicState *s, const EpicLayer *l,
                                   EpicVlTransform *t)
{
    const EpicGeometry *g = s->variant->geom;
    uint32_t tl = s->reg[l->tl_off / 4];
    uint32_t rot = s->reg[(l->cfg_off + EPIC_XF_ROT_DELTA) / 4];
    uint32_t misc = s->reg[l->misc_off / 4];
    uint32_t mcfg1 = s->reg[l->rot_m_off / 4];
    uint32_t mcfg2 = s->reg[(l->rot_m_off + 4) / 4];
    uint32_t mcfg3 = s->reg[(l->rot_m_off + 8) / 4];
    int32_t pivot_x = epic_vl_signed(mcfg2, g->pivot_msk,
                                     EPIC_VL_ROT_M_CFG2_M_PIVOT_X_Pos,
                                     g->pivot_sign_bit);
    int32_t pivot_y = epic_vl_signed(mcfg2, g->pivot_msk << 16,
                                     EPIC_VL_ROT_M_CFG2_M_PIVOT_Y_Pos,
                                     g->pivot_sign_bit);

    t->lx0 = tl & g->coord_msk;
    t->ly0 = (tl & (g->coord_msk << 16)) >> EPIC_CANVAS_Y_Pos;
    t->pitch_x = s->reg[(l->cfg_off + EPIC_XF_SCALE_H_DELTA) / 4] &
                 g->pitch_msk;
    t->pitch_y = s->reg[(l->cfg_off + EPIC_XF_SCALE_V_DELTA) / 4] &
                 g->pitch_msk;
    t->init_x = s->reg[l->scale_init_off / 4] & g->init_msk;
    t->init_y = s->reg[(l->scale_init_off + 4) / 4] & g->init_msk;
    t->pivot_x_16p16 = (int64_t)pivot_x << 16;
    t->pivot_y_16p16 = (int64_t)pivot_y << 16;
    t->xtl = epic_vl_signed(mcfg3, g->xtl_msk, EPIC_VL_ROT_M_CFG3_M_XTL_Pos,
                            g->xtl_sign_bit);
    t->ytl = epic_vl_signed(mcfg3, g->xtl_msk << 16,
                            EPIC_VL_ROT_M_CFG3_M_YTL_Pos, g->xtl_sign_bit);
    t->rotating = (rot & EPIC_VL_ROT_DEG_Msk) ||
                  (rot & g->deg_force_rot) ||
                  (misc & g->deg_force_misc) ||
                  (mcfg1 & EPIC_VL_ROT_M_CFG1_M_MODE);
    t->sin_q16 = 0;
    t->cos_q16 = 0;
    if (t->rotating) {
        epic_vl_sin_cos(s, rot, misc, &t->sin_q16, &t->cos_q16);
    }
}

/*
 * Where the output pixel (x, y) samples the source. The HAL's own arithmetic
 * gives the un-rotated source coordinate as
 *
 *     r = (scale_init + lx * pitch) >> 16
 *
 * with lx the pixel's offset from the layer's top-left. That is literally the
 * expression the HAL uses to size a co-engine window (bf0_hal_epic.c:3755),
 * and it is what DISABLE_SCALE turns into lx. Rotation is undone about the
 * pivot, then the pre-rotation source origin is taken back off:
 *
 *     source = R(-angle) * (r - pivot) + pivot - src_tl
 *
 * so that a source pixel u lands at canvas TL + (R(angle) * (u + src_tl -
 * pivot) + pivot) / factor, which is the placement the HAL's bounding box was
 * built around. The sampled point is truncated, not rounded.
 */
static void epic_vl_transform_fixed(const EpicVlTransform *t,
                                    unsigned x, unsigned y,
                                    int64_t *sx, int64_t *sy)
{
    int64_t rx = t->init_x + (int64_t)(x - t->lx0) * t->pitch_x;
    int64_t ry = t->init_y + (int64_t)(y - t->ly0) * t->pitch_y;
    int64_t sx_16p16, sy_16p16;

    if (t->rotating) {
        int64_t dx = rx - t->pivot_x_16p16;
        int64_t dy = ry - t->pivot_y_16p16;

        sx_16p16 = ((t->cos_q16 * dx + t->sin_q16 * dy) >> 16) +
                   t->pivot_x_16p16 - (t->xtl << 16);
        sy_16p16 = ((-t->sin_q16 * dx + t->cos_q16 * dy) >> 16) +
                   t->pivot_y_16p16 - (t->ytl << 16);
    } else {
        sx_16p16 = rx;
        sy_16p16 = ry;
    }
    *sx = sx_16p16;
    *sy = sy_16p16;
}

static void epic_vl_transform_apply(const EpicVlTransform *t,
                                    unsigned x, unsigned y,
                                    int32_t *sx, int32_t *sy)
{
    int64_t fx, fy;

    epic_vl_transform_fixed(t, x, y, &fx, &fy);
    *sx = fx >> 16;
    *sy = fy >> 16;
}

/*
 * The co-engine twin of epic_draw_layer_transformed(): the same mapping, with
 * the sampled pixel taken from the EZIP decoder's frame instead of SRC.
 *
 * The HAL lets a co-engine layer be scaled but not rotated
 * (bf0_hal_epic.c:6196-6204): such a job still goes through
 * EPIC_ConfigRotation, so SCALE_RATIO, SCALE_INIT, EXTENTS and the TL/BR
 * bounding box are programmed exactly as they are for a memory layer, and only
 * the pixel source differs. The frame is the window EZIP was asked to decode,
 * which EPIC_CalcDecImgArea derived from the same source-side clip area that
 * produced EXTENTS (bf0_hal_epic.c:3696-3790). The layer registers describe the
 * clipped source, so the window's origin on the canvas is the transform of the
 * layer/canvas intersection, not start_col/start_row. A canvas pixel that maps
 * to (sx, sy) samples frame pixel (sx - origin_x, sy - origin_y), and anything
 * outside the frame is left undrawn -- the frame is the clipped region, so it
 * bounds the read on its own. Sampling and blending match the untransformed
 * co-engine path.
 */
static void epic_draw_coeng_ezip_scaled(SifliEpicState *s, const EpicLayer *l,
                                        const EpicVlTransform *t,
                                        uint8_t *canvas, unsigned cx0,
                                        unsigned cy0, unsigned cw, unsigned ch,
                                        unsigned dst_bpp, unsigned o_format,
                                        unsigned lx1, unsigned ly1)
{
    SifliEzipFrame frame;
    EpicLayerCfg lc;
    unsigned x, y;
    int32_t origin_x, origin_y;

    s->variant->decode(s->reg[l->cfg_off / 4], s->reg[l->misc_off / 4],
                       &lc);

    if (s->ezip == NULL || !sifli_ezip_coeng_frame(s->ezip, &frame)) {
        /* Same report as the untransformed path: nothing to sample. */
        qemu_log_mask(LOG_GUEST_ERROR,
                      "sifli-epic: %s is fed by the EZIP co-engine but no "
                      "decoded frame is available; the layer is skipped\n",
                      l->name);
        return;
    }

    /* The HAL adds the clipped source origin to the EZIP window. */
    epic_vl_transform_apply(t, MAX(t->lx0, cx0), MAX(t->ly0, cy0),
                            &origin_x, &origin_y);

    for (y = MAX(t->ly0, cy0); y <= MIN(ly1, cy0 + ch - 1); y++) {
        for (x = MAX(t->lx0, cx0); x <= MIN(lx1, cx0 + cw - 1); x++) {
            uint8_t *dst;
            EpicPixel px;
            int32_t sx, sy;
            int64_t fixed_x, fixed_y;
            unsigned fx, fy, a;

            epic_vl_transform_fixed(t, x, y, &fixed_x, &fixed_y);
            sx = fixed_x >> 16;
            sy = fixed_y >> 16;
            if (sx < origin_x || sy < origin_y) {
                continue;
            }
            fx = sx - origin_x;
            fy = sy - origin_y;
            if (fx >= frame.width || fy >= frame.height) {
                continue;
            }

            {
                unsigned wx = (fixed_x & 0xffff) >> 8;
                unsigned wy = (fixed_y & 0xffff) >> 8;
                EpicPixel samples[2][2];
                unsigned ix, iy, channel;

                for (iy = 0; iy < 2; iy++) {
                    for (ix = 0; ix < 2; ix++) {
                        size_t pos =
                            (size_t)MIN(fy + iy, frame.height - 1) *
                            frame.width +
                            MIN(fx + ix, frame.width - 1);

                        samples[iy][ix] = epic_decode_pixel(frame.pixels +
                                              pos * 4, EPIC_FMT_ARGB8888);
                    }
                }
                for (channel = 0; channel < sizeof(px); channel++) {
                    unsigned top = (((uint8_t *)&samples[0][0])[channel] *
                                    (255 - wx) +
                                    ((uint8_t *)&samples[0][1])[channel] * wx +
                                    127) / 255;
                    unsigned bottom =
                        (((uint8_t *)&samples[1][0])[channel] *
                         (255 - wx) +
                         ((uint8_t *)&samples[1][1])[channel] * wx +
                         127) / 255;

                    ((uint8_t *)&px)[channel] =
                        (top * (255 - wy) + bottom * wy + 127) / 255;
                }
            }
            a = epic_layer_alpha(s, l, &lc, &px);

            a = epic_mask_alpha(s, l, x, y, a);
            dst = canvas + ((y - cy0) * cw + (x - cx0)) * dst_bpp;
            epic_composite(dst, o_format, EPIC_FMT_ARGB8888, px, a);
        }
    }
}

/* ------------------------------------------------------------------ */
/* Layer configuration.                                                */
/* ------------------------------------------------------------------ */

static void epic_layer_decode_52x(uint32_t cfg, uint32_t misc,
                                  EpicLayerCfg *out)
{
    out->format = cfg & EPIC_L_CFG_FORMAT_Msk;
    out->src_bpp = epic_src_bpp(out->format);
    out->src_stride = (cfg & EPIC_L_CFG_WIDTH_Msk) >> EPIC_L_CFG_WIDTH_Pos;
    out->alpha = (cfg & EPIC_L_CFG_ALPHA_Msk) >> EPIC_L_CFG_ALPHA_Pos;
    out->active = (cfg & EPIC_L_CFG_ACTIVE) != 0;
    out->alpha_sel = (cfg & EPIC_L_CFG_ALPHA_SEL) != 0;
    out->blend = (cfg & EPIC_L_CFG_ALPHA_BLEND) != 0;
    out->filter_en = (cfg & EPIC_L_CFG_FILTER_EN) != 0;
    /*
     * On 52x the mirror bits live only in VL's MISC_CFG, and only the
     * transform unit reads them; L0's copy of the register has no bit here.
     */
    out->mirrored = (misc & (EPIC_VL_MISC_CFG_H_MIRROR |
                             EPIC_VL_MISC_CFG_V_MIRROR)) != 0;
}

static void epic_layer_decode_56x(uint32_t cfg, uint32_t misc,
                                  EpicLayerCfg *out)
{
    out->format = cfg & EPIC_L_CFG56_FORMAT_Msk;
    out->src_bpp = epic_src_bpp(out->format);
    out->src_stride = (cfg & EPIC_L_CFG56_WIDTH_Msk) >> EPIC_L_CFG56_WIDTH_Pos;
    out->alpha = (cfg & EPIC_L_CFG56_ALPHA_Msk) >> EPIC_L_CFG56_ALPHA_Pos;
    out->active = (cfg & EPIC_L_CFG56_ACTIVE) != 0;
    out->alpha_sel = (cfg & EPIC_L_CFG56_ALPHA_SEL) != 0;
    out->blend = (cfg & EPIC_L_CFG56_ALPHA_BLEND) != 0;
    out->filter_en = (cfg & EPIC_L_CFG56_FILTER_EN) != 0;
    out->mirrored = (misc & EPIC_L_CFG56_MIRROR) != 0;
}

/*
 * 57x's CFG word: four-bit FORMAT like 52x, but the bits above it were
 * rearranged rather than shifted. Checked against sf32lb57x/epic.h.
 */
static void epic_layer_decode_57x(uint32_t cfg, uint32_t misc,
                                  EpicLayerCfg *out)
{
    out->format = cfg & EPIC_L_CFG57_FORMAT_Msk;
    out->src_bpp = epic_src_bpp(out->format);
    out->src_stride = (cfg & EPIC_L_CFG57_WIDTH_Msk) >> EPIC_L_CFG57_WIDTH_Pos;
    out->alpha = (cfg & EPIC_L_CFG57_ALPHA_Msk) >> EPIC_L_CFG57_ALPHA_Pos;
    out->active = (cfg & EPIC_L_CFG57_ACTIVE) != 0;
    out->alpha_sel = (cfg & EPIC_L_CFG57_ALPHA_SEL) != 0;
    out->blend = (cfg & EPIC_L_CFG57_ALPHA_BLEND) != 0;
    out->filter_en = (cfg & EPIC_L_CFG57_FILTER_EN) != 0;
    out->mirrored = (misc & (EPIC_VL_MISC_CFG_H_MIRROR |
                             EPIC_VL_MISC_CFG_V_MIRROR)) != 0;
}

/*
 * Where the registers outside the layer blocks are, per series. The 52x set
 * is also 56x's; 58x shares it up to MASK_CFG and then drops the co-engine.
 */
static const EpicGlobals epic_globals_52x = {
    .command = SIFLI_EPIC_COMMAND, .status = SIFLI_EPIC_STATUS,
    .eof_irq = SIFLI_EPIC_EOF_IRQ, .setting = SIFLI_EPIC_SETTING,
    .canvas_tl = SIFLI_EPIC_CANVAS_TL_POS,
    .canvas_br = SIFLI_EPIC_CANVAS_BR_POS,
    .canvas_bg = SIFLI_EPIC_CANVAS_BG,
    .mask_cfg = SIFLI_EPIC_MASK_CFG, .mask_tl = SIFLI_EPIC_MASK_TL_POS,
    .mask_br = SIFLI_EPIC_MASK_BR_POS, .mask_src = SIFLI_EPIC_MASK_SRC,
    .coeng_cfg = SIFLI_EPIC_COENG_CFG,
    .ahb_ctrl = SIFLI_EPIC_AHB_CTRL, .ahb_mem = SIFLI_EPIC_AHB_MEM,
    .ahb_stride = SIFLI_EPIC_AHB_STRIDE,
};

static const EpicGlobals epic_globals_57x = {
    .command = SIFLI_EPIC_COMMAND, .status = SIFLI_EPIC_STATUS,
    .eof_irq = SIFLI_EPIC_EOF_IRQ, .setting = SIFLI_EPIC_SETTING,
    .canvas_tl = SIFLI_EPIC_CANVAS_TL_POS,
    .canvas_br = SIFLI_EPIC_CANVAS_BR_POS,
    .canvas_bg = SIFLI_EPIC_CANVAS_BG,
    .mask_cfg = SIFLI_EPIC57_MASK_CFG, .mask_tl = SIFLI_EPIC57_MASK_TL_POS,
    .mask_br = SIFLI_EPIC57_MASK_BR_POS, .mask_src = SIFLI_EPIC57_MASK_SRC,
    .coeng_cfg = SIFLI_EPIC57_COENG_CFG,
    .ahb_ctrl = SIFLI_EPIC57_AHB_CTRL, .ahb_mem = SIFLI_EPIC57_AHB_MEM,
    .ahb_stride = SIFLI_EPIC57_AHB_STRIDE,
};

/* 58x has no COENG_CFG; MASK and CANVAS stay where 52x put them. */
static const EpicGlobals epic_globals_58x = {
    .command = SIFLI_EPIC_COMMAND, .status = SIFLI_EPIC_STATUS,
    .eof_irq = SIFLI_EPIC_EOF_IRQ, .setting = SIFLI_EPIC_SETTING,
    .canvas_tl = SIFLI_EPIC_CANVAS_TL_POS,
    .canvas_br = SIFLI_EPIC_CANVAS_BR_POS,
    .canvas_bg = SIFLI_EPIC_CANVAS_BG,
    .mask_cfg = SIFLI_EPIC_MASK_CFG, .mask_tl = SIFLI_EPIC_MASK_TL_POS,
    .mask_br = SIFLI_EPIC_MASK_BR_POS, .mask_src = SIFLI_EPIC_MASK_SRC,
    .coeng_cfg = 0,
    .ahb_ctrl = SIFLI_EPIC58_AHB_CTRL, .ahb_mem = SIFLI_EPIC58_AHB_MEM,
    .ahb_stride = SIFLI_EPIC58_AHB_STRIDE,
};

static const EpicGeometry epic_geom_52x = {
    .coord_msk = 0x3ff,
    .extents_msk = 0x3ff,
    .pitch_msk = 0x3ffffff,
    .init_msk = 0x3ffffff,
    .pivot_msk = 0x7ff,
    .pivot_sign_bit = 10,
    .xtl_msk = 0x7ff,
    .xtl_sign_bit = 10,
    .o_format_msk = 0x3u << 1,
    .mask_width_msk = 0x1fffu << 14,
    .mask_width_pos = 14,
    .mask_active = BIT(28),
    .deg_force_misc = BIT(29),
};

static const EpicGeometry epic_geom_57x = {
    .coord_msk = EPIC_57_COORD_Msk,
    .extents_msk = EPIC_57_EXTENTS_Msk,
    .pitch_msk = EPIC_57_PITCH_Msk,
    .init_msk = EPIC_57_PITCH_Msk,
    .pivot_msk = EPIC_57_PIVOT_Msk,
    .pivot_sign_bit = EPIC_57_PIVOT_SIGN_BIT,
    .xtl_msk = EPIC_57_PIVOT_Msk,
    .xtl_sign_bit = EPIC_57_PIVOT_SIGN_BIT,
    .o_format_msk = EPIC_57_O_FORMAT_Msk,
    .mask_width_msk = EPIC_57_MASK_WIDTH_Msk,
    .mask_width_pos = EPIC_57_MASK_WIDTH_Pos,
    .mask_active = EPIC_57_MASK_ACTIVE,
    .deg_force_rot = BIT(12),
};

/* 58x keeps the 52x geometry and the 56x decode. */
static const EpicGeometry epic_geom_58x = {
    .coord_msk = 0x3ff,
    .extents_msk = 0x3ff,
    .pitch_msk = 0x3ffffff,
    .init_msk = 0x3ffffff,
    .pivot_msk = 0x7ff,
    .pivot_sign_bit = 10,
    .xtl_msk = 0x7ff,
    .xtl_sign_bit = 10,
    .o_format_msk = 0x3u << 1,
    .mask_width_msk = 0x1fffu << 14,
    .mask_width_pos = 14,
    .mask_active = BIT(28),
    .deg_force_misc = BIT(29),
};

static const SifliEpicVariant epic_variant_52x = {
    .decode = epic_layer_decode_52x,
    .layers = epic_layers_52x,
    .num_layers = ARRAY_SIZE(epic_layers_52x),
    .globals = &epic_globals_52x,
    .geom = &epic_geom_52x,
};

static const SifliEpicVariant epic_variant_56x = {
    .decode = epic_layer_decode_56x,
    .layers = epic_layers_56x,
    .num_layers = ARRAY_SIZE(epic_layers_56x),
    .globals = &epic_globals_52x,
    .geom = &epic_geom_52x,
};

static const SifliEpicVariant epic_variant_57x = {
    .decode = epic_layer_decode_57x,
    .layers = epic_layers_57x,
    .num_layers = ARRAY_SIZE(epic_layers_57x),
    .globals = &epic_globals_57x,
    .geom = &epic_geom_57x,
};

static const SifliEpicVariant epic_variant_58x = {
    .decode = epic_layer_decode_56x,
    .layers = epic_layers_58x,
    .num_layers = ARRAY_SIZE(epic_layers_58x),
    .globals = &epic_globals_58x,
    .geom = &epic_geom_58x,
};

/*
 * Draw the VL layer through the rotation and scaling unit.
 *
 * The HAL does the forward transform on the CPU -- it works out where the
 * rotated and scaled image lands and programs TL_POS/BR_POS, the rotated
 * extent, the pivot, the source top-left and the scale step accordingly
 * (bf0_hal_epic.c:2506-2966, written out at :3145-3250). The hardware then
 * runs that backwards, one output pixel at a time, and that is what this does:
 * epic_vl_transform_apply() maps the pixel, and the sampled point is read from
 * SRC. The source region the layer may read is the clipped one EXTENTS
 * describes -- the same bound EPIC_CalcDecImgArea walks. Nothing outside it is
 * drawn.
 *
 * Memory layers interpolate colour and coverage independently. FILTER_EN
 * controls colour-key rejection, not the sampling kernel.
 */
static void epic_draw_layer_transformed(SifliEpicState *s, const EpicLayer *l,
                                        uint8_t *canvas, unsigned cx0,
                                        unsigned cy0, unsigned cw, unsigned ch,
                                        unsigned dst_bpp, unsigned o_format)
{
    const EpicGeometry *g = s->variant->geom;
    uint32_t cfg = s->reg[l->cfg_off / 4];
    uint32_t br = s->reg[l->br_off / 4];
    uint32_t extents = s->reg[(l->cfg_off + EPIC_XF_EXTENTS_DELTA) / 4];
    /* SRC may be an SBUS alias; the machine maps it onto the same memory. */
    uint32_t src = s->reg[l->src_off / 4];
    EpicLayerCfg lc;
    unsigned max_col = (extents & (g->extents_msk << 16)) >>
                       EPIC_VL_EXTENTS_MAX_COL_Pos;
    unsigned max_line = (extents & g->extents_msk) >>
                        EPIC_VL_EXTENTS_MAX_LINE_Pos;
    unsigned lx1 = br & g->coord_msk;
    unsigned ly1 = (br & (g->coord_msk << 16)) >> EPIC_CANVAS_Y_Pos;
    EpicVlTransform t;
    unsigned x, y;

    s->variant->decode(cfg, s->reg[l->misc_off / 4], &lc);
    epic_vl_transform_init(s, l, &t);

    if (lc.mirrored) {
        /*
         * Mirroring is part of the same unit but is not modelled: the HAL
         * only reaches it from a caller that sets h_mirror/v_mirror, and the
         * SDK's own drivers never do. Drawing it unmirrored is wrong in the
         * same way the whole layer used to be, but it is not silent.
         */
        qemu_log_mask(LOG_GUEST_ERROR,
                      "sifli-epic: %s asks for mirroring, which is not "
                      "implemented; it is drawn unmirrored\n", l->name);
    }

    for (y = MAX(t.ly0, cy0); y <= MIN(ly1, cy0 + ch - 1); y++) {
        for (x = MAX(t.lx0, cx0); x <= MIN(lx1, cx0 + cw - 1); x++) {
            int32_t sx, sy;
            int64_t fx, fy;
            EpicPixel px;
            uint8_t *dst;
            unsigned a;

            epic_vl_transform_fixed(&t, x, y, &fx, &fy);
            sx = fx >> 16;
            sy = fy >> 16;

            /*
             * Only the region the HAL clipped -- and told the hardware about
             * through EXTENTS -- is drawn. Everything else is left as it was.
             * A rotating layer also needs a complete 2x2 footprint inside it.
             */
            if (sx < 0 || sy < 0 || sx > (int32_t)max_col ||
                sy > (int32_t)max_line ||
                (t.rotating && (sx >= (int32_t)max_col ||
                                sy >= (int32_t)max_line))) {
                continue;
            }

            {
                unsigned bits = t.rotating ? 12 : 8;
                unsigned denominator = (1u << bits) - 1;
                unsigned wx = (fx & 0xffff) >> (16 - bits);
                unsigned wy = (fy & 0xffff) >> (16 - bits);
                EpicPixel samples[2][2] = { 0 };
                unsigned ix, iy, channel;

                for (iy = 0; iy < 2; iy++) {
                    for (ix = 0; ix < 2; ix++) {
                        epic_read_pixel(src, lc.src_stride,
                                        (unsigned)MIN(sx + (int32_t)ix,
                                                      (int32_t)max_col),
                                        (unsigned)MIN(sy + (int32_t)iy,
                                                      (int32_t)max_line),
                                        lc.format, &samples[iy][ix]);
                    }
                }
                /* Each axis rounds separately; rotation uses 12-bit weights. */
                for (channel = 0; channel < sizeof(px); channel++) {
                    unsigned top = (((uint8_t *)&samples[0][0])[channel] *
                                    (denominator - wx) +
                                    ((uint8_t *)&samples[0][1])[channel] * wx +
                                    denominator / 2) / denominator;
                    unsigned bottom =
                        (((uint8_t *)&samples[1][0])[channel] *
                         (denominator - wx) +
                         ((uint8_t *)&samples[1][1])[channel] * wx +
                         denominator / 2) / denominator;

                    ((uint8_t *)&px)[channel] =
                        (top * (denominator - wy) + bottom * wy +
                         denominator / 2) / denominator;
                }
            }
            a = epic_layer_alpha(s, l, &lc, &px);

            a = epic_mask_alpha(s, l, x, y, a);
            dst = canvas + ((y - cy0) * cw + (x - cx0)) * dst_bpp;
            epic_composite(dst, o_format, lc.format, px, a);
        }
    }
}

/*
 * Composite one layer onto the canvas.
 *
 * The layer's own rectangle is in canvas coordinates; the canvas rectangle is
 * the clip. The source buffer is addressed through the layer's CFG.WIDTH,
 * which is a byte stride, so a source row may be wider than the rectangle
 * drawn from it.
 */
static void epic_draw_layer(SifliEpicState *s, const EpicLayer *l,
                            uint8_t *canvas, unsigned cx0, unsigned cy0,
                            unsigned cw, unsigned ch, unsigned dst_bpp,
                            unsigned o_format)
{
    const EpicGlobals *glob = s->variant->globals;
    const EpicGeometry *g = s->variant->geom;
    uint32_t cfg = s->reg[l->cfg_off / 4];
    uint32_t tl = s->reg[l->tl_off / 4];
    uint32_t br = s->reg[l->br_off / 4];
    /* SRC may be an SBUS alias; the machine maps it onto the same memory. */
    uint32_t src = s->reg[l->src_off / 4];
    EpicLayerCfg lc;
    bool ezip_fed;
    unsigned lx0 = tl & g->coord_msk;
    unsigned ly0 = (tl & (g->coord_msk << 16)) >> EPIC_CANVAS_Y_Pos;
    unsigned lx1 = br & g->coord_msk;
    unsigned ly1 = (br & (g->coord_msk << 16)) >> EPIC_CANVAS_Y_Pos;
    unsigned x, y;

    s->variant->decode(cfg, s->reg[l->misc_off / 4], &lc);

    if (!lc.active) {
        return;
    }
    if (lx1 < lx0 || ly1 < ly0) {
        return;
    }

    /*
     * One layer at a time takes its input from the EZIP decoder; the rest
     * keep reading SRC. 52x/56x/57x name that channel in COENG_CFG, 58x
     * dropped the register and has each layer ask for the decoder in its
     * own CFG.
     */
    if (glob->coeng_cfg) {
        uint32_t coeng = s->reg[glob->coeng_cfg / 4];

        ezip_fed = (coeng & EPIC_COENG_CFG_EZIP_EN) &&
                   ((coeng & EPIC_COENG_CFG_EZIP_CH_SEL_Msk) >>
                    EPIC_COENG_CFG_EZIP_CH_SEL_Pos) == l->channel;
    } else {
        ezip_fed = (cfg & EPIC_L_CFG56_EZIP_EN) != 0;
    }
    if (ezip_fed) {
        if (l->transformable && epic_vl_transform_active(s, l)) {
            EpicVlTransform t;

            epic_vl_transform_init(s, l, &t);
            if (!t.rotating) {
                /*
                 * The HAL allows scaling a co-engine layer
                 * (bf0_hal_epic.c:6196-6204), and the scaler is programmed
                 * for it just as it is for a memory layer, so run the coded
                 * frame through the same inverse map and sample it there.
                 */
                epic_draw_coeng_ezip_scaled(s, l, &t, canvas, cx0, cy0, cw,
                                            ch, dst_bpp, o_format, lx1, ly1);
                return;
            }
            /*
             * Rotation is the one transform the HAL refuses for an EZIP
             * layer (bf0_hal_epic.c:6200), so this register set cannot come
             * from it. Draw the window untransformed rather than guess, and
             * say so.
             */
            qemu_log_mask(LOG_GUEST_ERROR,
                          "sifli-epic: %s is fed by the EZIP co-engine with "
                          "a rotation configured; the co-engine path does "
                          "not apply it\n", l->name);
        }
        epic_draw_coeng_ezip(s, l, canvas, cx0, cy0, cw, ch, dst_bpp,
                             o_format, lx0, ly0, lx1, ly1);
        return;
    }

    if (lc.src_stride == 0 && lc.format != EPIC_FMT_A8) {
        /*
         * Only the constant-colour MONO encoding (A8) uses zero stride.
         */
        qemu_log_mask(LOG_GUEST_ERROR,
                      "sifli-epic: %s is active with a zero row stride\n",
                      l->name);
        return;
    }
    if (lc.format != EPIC_FMT_RGB565 && lc.format != EPIC_FMT_RGB888 &&
        lc.format != EPIC_FMT_ARGB8888 && lc.format != EPIC_FMT_ARGB8565 &&
        lc.format != EPIC_FMT_A8 && lc.format != EPIC_FMT_A4 &&
        lc.format != EPIC_FMT_A2) {
        /*
         * L8 needs the palette, which is not modelled.
         */
        qemu_log_mask(LOG_GUEST_ERROR,
                      "sifli-epic: %s uses source format %u, which is not "
                      "implemented; the layer is skipped\n", l->name,
                      lc.format);
        return;
    }

    /*
     * A transform is the one thing that stops the layer being a plain
     * rectangle read: it re-reads the same registers as a mapping from
     * output pixels back to source ones.
     */
    if (l->transformable && epic_vl_transform_active(s, l)) {
        epic_draw_layer_transformed(s, l, canvas, cx0, cy0, cw, ch, dst_bpp,
                                    o_format);
        return;
    }

    for (y = MAX(ly0, cy0); y <= MIN(ly1, cy0 + ch - 1); y++) {
        for (x = MAX(lx0, cx0); x <= MIN(lx1, cx0 + cw - 1); x++) {
            EpicPixel px;
            uint8_t *dst = canvas + ((y - cy0) * cw + (x - cx0)) * dst_bpp;
            unsigned a;

            if (!epic_read_pixel(src, lc.src_stride, x - lx0, y - ly0,
                                 lc.format, &px)) {
                continue;
            }

            if (lc.filter_en) {
                uint32_t filter = s->reg[l->filter_off / 4];
                uint32_t rgb = (px.r << 16) | (px.g << 8) | px.b;

                if (!(filter >> 24) && rgb == (filter & 0xffffff)) {
                    continue;
                }
            }
            a = epic_layer_alpha(s, l, &lc, &px);

            a = epic_mask_alpha(s, l, x, y, a);
            epic_composite(dst, o_format, lc.format, px, a);
        }
    }
}

static void epic_run(SifliEpicState *s)
{
    const EpicGlobals *glob = s->variant->globals;
    const EpicGeometry *g = s->variant->geom;
    uint32_t tl = s->reg[glob->canvas_tl / 4];
    uint32_t br = s->reg[glob->canvas_br / 4];
    uint32_t bg = s->reg[glob->canvas_bg / 4];
    uint32_t ahb_ctrl = s->reg[glob->ahb_ctrl / 4];
    uint32_t mem = s->reg[glob->ahb_mem / 4];
    uint32_t gap = s->reg[glob->ahb_stride / 4];
    unsigned o_format = (ahb_ctrl & g->o_format_msk) >>
                        EPIC_AHB_CTRL_O_FORMAT_Pos;
    unsigned dst_bpp;
    unsigned x0 = tl & g->coord_msk;
    unsigned y0 = (tl & (g->coord_msk << 16)) >> EPIC_CANVAS_Y_Pos;
    unsigned x1 = br & g->coord_msk;
    unsigned y1 = (br & (g->coord_msk << 16)) >> EPIC_CANVAS_Y_Pos;
    unsigned w, h, row_bytes, stride, i;
    g_autofree uint8_t *canvas = NULL;
    /*
     * The colour the canvas is cleared to, which is also the fill colour: an
     * opaque fill programs no layer at all, just CANVAS_BG and this
     * rectangle. ALL_BLENDING_BYPASS preserves the destination, while
     * BG_BLENDING_BYPASS excludes the constant background for alpha output.
     */
    bool clear_canvas = !(bg & (EPIC_CANVAS_BG_BG_BLENDING_BYPASS |
                                EPIC_CANVAS_BG_ALL_BLENDING_BYPASS));
    EpicPixel fill = {
        .r = (bg & EPIC_CANVAS_BG_RED_Msk) >> EPIC_CANVAS_BG_RED_Pos,
        .g = (bg & EPIC_CANVAS_BG_GREEN_Msk) >> EPIC_CANVAS_BG_GREEN_Pos,
        .b = (bg & EPIC_CANVAS_BG_BLUE_Msk) >> EPIC_CANVAS_BG_BLUE_Pos,
        .a = 255,
    };

    /*
     * Four output formats are implemented. 57x's field is four bits wide and
     * adds A8/GRAY8; drawing those as if they were RGB565 would be worse than
     * saying so.
     */
    if (o_format > EPIC_OUT_ARGB8565) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "sifli-epic: output format %u is not implemented; the "
                      "job completes without drawing\n", o_format);
        epic_finish(s);
        return;
    }
    dst_bpp = epic_dst_bpp(o_format);

    if (ahb_ctrl & EPIC_AHB_CTRL_DESTINATION) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "sifli-epic: output to the LCD is not implemented; the "
                      "job completes without drawing\n");
        epic_finish(s);
        return;
    }

    if (x1 < x0 || y1 < y0) {
        /* Nothing to draw, which is what a zero-width fill looks like. */
        epic_finish(s);
        return;
    }
    w = x1 - x0 + 1;
    h = y1 - y0 + 1;

    if ((uint64_t)w * h > EPIC_MAX_PIXELS) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "sifli-epic: refusing a %ux%u job\n", w, h);
        epic_finish(s);
        return;
    }

    /*
     * The destination is walked as the rectangle's own rows, with AHB_STRIDE
     * bytes skipped at the end of each. That is what the HAL computes the
     * register from: it stores (total_width - rect_width) * depth there, so
     * the row advance comes back out as the full canvas width.
     */
    row_bytes = w * dst_bpp;
    stride = row_bytes + gap;

    canvas = g_malloc((size_t)row_bytes * h);

    for (i = 0; i < h; i++) {
        uint32_t row = mem + i * stride;
        uint8_t *p = canvas + (size_t)i * row_bytes;

        if (!epic_guest_read(row, p, row_bytes)) {
            qemu_log_mask(LOG_GUEST_ERROR,
                          "sifli-epic: cannot read the canvas row at "
                          "0x%08x\n", row);
            epic_finish(s);
            return;
        }

        if (!clear_canvas &&
            !(bg & EPIC_CANVAS_BG_ALL_BLENDING_BYPASS)) {
            memset(p, 0, row_bytes);
        }
        if (clear_canvas) {
            unsigned x;

            for (x = 0; x < w; x++) {
                epic_encode_pixel(p + (size_t)x * dst_bpp, o_format, fill);
            }
        }
    }

    for (i = 0; i < s->variant->num_layers; i++) {
        epic_draw_layer(s, &s->variant->layers[i], canvas, x0, y0, w, h,
                        dst_bpp, o_format);
    }

    for (i = 0; i < h; i++) {
        uint32_t row = mem + i * stride;
        const uint8_t *p = canvas + (size_t)i * row_bytes;

        if (!epic_guest_write(row, p, row_bytes)) {
            qemu_log_mask(LOG_GUEST_ERROR,
                          "sifli-epic: cannot write the canvas row at "
                          "0x%08x\n", row);
            break;
        }
    }

    epic_finish(s);
}

/* ------------------------------------------------------------------ */
/* MMIO.                                                               */
/* ------------------------------------------------------------------ */

static uint64_t epic_read(void *opaque, hwaddr addr, unsigned size)
{
    SifliEpicState *s = opaque;
    unsigned index = addr / 4;
    unsigned shift = (addr & 3) * 8;
    uint32_t mask;

    if (size > 4 || addr + size > SIFLI_EPIC_MMIO_SIZE) {
        qemu_log_mask(LOG_GUEST_ERROR, "%s: bad access size %u at 0x%"
                      HWADDR_PRIx "\n", __func__, size, addr);
        return 0;
    }
    if (index >= SIFLI_EPIC_NUM_REGS) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "%s: offset 0x%" HWADDR_PRIx " is not a register\n",
                      __func__, addr);
        return 0;
    }

    mask = (size == 4) ? ~0u : ((1u << (size * 8)) - 1);
    return (s->reg[index] >> shift) & mask;
}

static void epic_write(void *opaque, hwaddr addr, uint64_t value,
                       unsigned size)
{
    SifliEpicState *s = opaque;
    unsigned index = addr / 4;
    unsigned shift = (addr & 3) * 8;
    uint32_t field;
    uint32_t v;

    if (size > 4 || addr + size > SIFLI_EPIC_MMIO_SIZE) {
        qemu_log_mask(LOG_GUEST_ERROR, "%s: bad access size %u at 0x%"
                      HWADDR_PRIx "\n", __func__, size, addr);
        return;
    }
    if (index >= SIFLI_EPIC_NUM_REGS) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "%s: offset 0x%" HWADDR_PRIx " is not a register\n",
                      __func__, addr);
        return;
    }

    field = (size == 4) ? ~0u : (((1u << (size * 8)) - 1) << shift);
    v = ((uint32_t)value << shift) & field;

    {
        const EpicGlobals *g = s->variant->globals;

        if (index * 4 == g->command) {
            /*
             * RESET is accepted and does nothing beyond the clearing the
             * write itself implies: nothing here is mid-flight to cancel.
             */
            if (v & EPIC_COMMAND_START) {
                epic_run(s);
            }
            return;
        }

        if (index * 4 == g->eof_irq) {
            /*
             * Every bit the HAL writes here is write-one-to-clear: it
             * acknowledges by writing back the status it read. The cause
             * bits share the register and clear the same way.
             */
            s->reg[index] &= ~v;
            epic_update_irq(s);
            return;
        }

        if (index * 4 == g->setting) {
            s->reg[index] = (s->reg[index] & ~field) | v;
            epic_update_irq(s);
            return;
        }
    }

    s->reg[index] = (s->reg[index] & ~field) | v;
}

static const MemoryRegionOps sifli_epic_ops = {
    .read = epic_read,
    .write = epic_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = {
        .min_access_size = 1,
        .max_access_size = 4,
    },
};

static void sifli_epic_reset(DeviceState *dev)
{
    SifliEpicState *s = SIFLI_EPIC(dev);

    memset(s->reg, 0, sizeof(s->reg));
    qemu_set_irq(s->irq, 0);
    qemu_set_irq(s->irq_acpu, 0);
}

static void sifli_epic_init(Object *obj)
{
    SifliEpicState *s = SIFLI_EPIC(obj);

    /*
     * A default for a hand-written "-device sifli-epic": the machines always
     * set the property, so this only decides what such a device means.
     */
    s->variant_name = g_strdup("52x");

    sysbus_init_irq(SYS_BUS_DEVICE(obj), &s->irq);
    sysbus_init_irq(SYS_BUS_DEVICE(obj), &s->irq_acpu);

    memory_region_init_io(&s->mmio, obj, &sifli_epic_ops, s,
                          TYPE_SIFLI_EPIC, SIFLI_EPIC_MMIO_SIZE);
    sysbus_init_mmio(SYS_BUS_DEVICE(obj), &s->mmio);
}

static void sifli_epic_realize(DeviceState *dev, Error **errp)
{
    SifliEpicState *s = SIFLI_EPIC(dev);

    if (!strcmp(s->variant_name, "52x")) {
        s->variant = &epic_variant_52x;
    } else if (!strcmp(s->variant_name, "56x")) {
        s->variant = &epic_variant_56x;
    } else if (!strcmp(s->variant_name, "57x")) {
        s->variant = &epic_variant_57x;
    } else if (!strcmp(s->variant_name, "58x")) {
        s->variant = &epic_variant_58x;
    } else {
        error_setg(errp, "%s: unknown variant '%s', expected 52x, 56x, 57x "
                   "or 58x", TYPE_SIFLI_EPIC, s->variant_name);
    }
}

static const Property sifli_epic_properties[] = {
    /*
     * Which series this is. It decides two things the two EPICs do not agree
     * on: how many layers there are, and where a layer's CFG fields sit --
     * 56x has no A2 format, so its FORMAT is three bits and everything above
     * it is one bit lower.
     */
    DEFINE_PROP_STRING("variant", SifliEpicState, variant_name),

    /*
     * The EZIP decoder this engine's co-engine reads pixels from. It is a
     * link rather than a plain pointer so the machine wires it the way it
     * wires every other device relationship, and so a board without one
     * still has a working EPIC.
     */
    DEFINE_PROP_LINK("ezip", SifliEpicState, ezip, TYPE_SIFLI_EZIP,
                     SifliEzipState *),
};

static void sifli_epic_class_init(ObjectClass *klass, const void *data)
{
    DeviceClass *dc = DEVICE_CLASS(klass);

    device_class_set_legacy_reset(dc, sifli_epic_reset);
    device_class_set_props(dc, sifli_epic_properties);
    dc->realize = sifli_epic_realize;
}

static const TypeInfo sifli_epic_info = {
    .name          = TYPE_SIFLI_EPIC,
    .parent        = TYPE_SYS_BUS_DEVICE,
    .instance_size = sizeof(SifliEpicState),
    .instance_init = sifli_epic_init,
    .class_init    = sifli_epic_class_init,
};

static void sifli_epic_register_types(void)
{
    type_register_static(&sifli_epic_info);
}

type_init(sifli_epic_register_types)
