/*
 * SiFli SF32LB52x / SF32LB56x LCD controller (LCDC)
 *
 * Register map and semantics from the SiFli SDK:
 * drivers/cmsis/sf32lb52x/lcd_if.h for the registers,
 * drivers/hal/bf0_hal_lcdc.c for what the HAL does with them.
 * See include/hw/display/sifli-lcdc.h.
 *
 * Thin semantics, as everywhere else in this machine: the model reproduces
 * the states the HAL waits for and nothing about how long they take.
 *
 *   - STATUS.LCD_BUSY and LCD_SINGLE.LCD_BUSY always read clear. Nothing is
 *     ever in flight, so WaitBusy() and WAIT_LCDC_SINGLE_BUSY() fall through
 *     on the first test instead of running to their timeouts.
 *   - A write of COMMAND.START finishes the frame there and then: the pixels
 *     are fetched, the shadow framebuffer is updated and IRQ.EOF_STAT is
 *     raised before the write returns. Firmware never sees a partial frame.
 *     The EPD interface is the exception: its driver starts the next frame
 *     from the previous EOF callback, so the interrupt is delivered from a
 *     timer after the HAL call has returned (see sifli_lcdc_finish_frame()).
 *   - IRQ is write-one-to-clear and *not* read-to-clear. The HAL both polls
 *     it bare (bf0_hal_lcdc.c:2026) and clears it by writing back what it
 *     read (:5784), and a read that cleared would spin the poll forever.
 *
 * There are two independent paths through this device and they do not meet:
 *
 *   (a) The command path -- LCD_WR and LCD_SINGLE. This is the controller
 *       talking to the panel: sending it a register address, and reading one
 *       back. Nothing here touches guest memory.
 *   (b) The frame path -- COMMAND.START on a QSPI panel, DPI_CTRL.DPI_EN on a
 *       plain DPI panel, or sifli_lcdc_render_layer() from the 56x PTC engine.
 *       The controller is an AHB bus master and fetches the layer's pixels
 *       itself, so this model reads them out of guest memory with
 *       dma_memory_read() rather than waiting for a DMA channel to push them.
 *
 * Output format is fixed at RGB565, which is what these panels take and what
 * the display surface holds. The source format is whatever firmware put in
 * LAYER0_CONFIG.FORMAT: RGB565 and RGB888 are handled, anything else is
 * reported and the frame is dropped rather than drawn wrongly.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "hw/display/sifli-lcdc.h"
#include "hw/display/sifli-lcd-panel.h"
#include "hw/irq.h"
#include "hw/qdev-properties.h"
#include "qemu/bitops.h"
#include "qemu/log.h"
#include "qemu/module.h"
#include "qemu/timer.h"
#include "system/address-spaces.h"
#include "system/dma.h"

/* COMMAND */
#define LCDC_COMMAND_START      BIT(0)
#define LCDC_COMMAND_RESET      BIT(1)

/* IRQ. The same EOF event seen two ways: masked and raw. */
#define LCDC_IRQ_EOF_STAT       BIT(0)
#define LCDC_IRQ_EOF_RAW_STAT   BIT(16)
/* DPI line done, used by the synchronous path. */
#define LCDC_IRQ_DPIL_STAT      BIT(2)
#define LCDC_IRQ_DPIL_RAW_STAT  BIT(18)

/* SETTING */
#define LCDC_SETTING_EOF_MASK   BIT(0)
#define LCDC_SETTING_DPIL_MASK  BIT(2)

/* LAYER0_DECOMP */
#define LCDC_LAYER0_DECOMP_EN   BIT(0)

/* DPI_CTRL */
#define LCDC_DPI_EN             BIT(0)

/* LCD_SINGLE */
#define LCDC_SINGLE_TYPE        BIT(0)
#define LCDC_SINGLE_WR_TRIG     BIT(1)
#define LCDC_SINGLE_RD_TRIG     BIT(2)
#define LCDC_SINGLE_LCD_BUSY    BIT(3)

/* SPI_IF_CONF */
#define LCDC_SPI_RD_LEN_Pos     20
#define LCDC_SPI_RD_LEN_LEN     2
#define LCDC_SPI_WR_LEN_Pos     22
#define LCDC_SPI_WR_LEN_LEN     2
#define LCDC_SPI_CS_AUTO_DIS    BIT(27)

/* LAYER0_CONFIG */
#define LCDC_LAYER0_FORMAT_Pos  0
#define LCDC_LAYER0_FORMAT_LEN  3
#define LCDC_LAYER0_WIDTH_Pos   13

/* LAYER0_TL_POS / LAYER0_BR_POS */
#define LCDC_LAYER_X_Pos        0
#define LCDC_LAYER_Y_Pos        16
#define LCDC_LAYER_XY_LEN       11

/* LAYER0_CONFIG.FORMAT */
#define LCDC_FORMAT_RGB565      0
#define LCDC_FORMAT_RGB888      1
#define LCDC_FORMAT_L8          6

/* LCD_CONF.SPI_LCD_FORMAT, the one output format this model can present. */
#define LCDC_SPI_LCD_FORMAT_Pos 10
#define LCDC_SPI_LCD_FORMAT_LEN 2
#define LCDC_SPI_LCD_FORMAT_RGB565  1

/* LCD_CONF.LCD_INTF_SEL: which interface the controller drives. */
#define LCDC_INTF_SEL_Pos       2
#define LCDC_INTF_SEL_LEN       4
#define LCDC_INTF_DSI_VIDEO     7
#define LCDC_INTF_EPD_8BIT      8

/*
 * Geometry the controller is told at init. The DSI video path fills
 * DPI_IF_CONF4 with the active area; the EPD path fills TCON_IF_CONF3/4 with
 * the line data length (in 4-pixel units) and the frame data length.
 */
#define LCDC_DPI4_VAH_Pos       0
#define LCDC_DPI4_VAH_LEN       11
#define LCDC_DPI4_HAW_Pos       16
#define LCDC_DPI4_HAW_LEN       11
#define LCDC_TCON3_LDL_Pos      16
#define LCDC_TCON3_LDL_LEN      16
#define LCDC_TCON4_FDL_Pos      0
#define LCDC_TCON4_FDL_LEN      16

/* One EPD frame's worth of virtual time, enough to leave the HAL's lock. */
#define LCDC_EPD_FRAME_NS       (NANOSECONDS_PER_SECOND / 1000)

/* Upper bound on a layer, so a nonsense register cannot ask for a huge read. */
#define LCDC_MAX_DIM            4096

/*
 * The registers whose offset is not common to every series. Values are byte
 * offsets from the block base, as in the SDK's lcd_if.h; 56x and 58x share
 * the 52x ones, and 57x moves the interface block down by 0x10 (0x14 for
 * DPI_CTRL) because it has no room for the extra DPI configuration registers
 * where 52x put the interface.
 */
typedef struct SifliLcdcVariant {
    uint32_t lcd_conf;
    uint32_t lcd_if_conf;
    uint32_t lcd_single;
    uint32_t lcd_wr;
    uint32_t lcd_rd;
    uint32_t spi_if_conf;
    uint32_t dpi_ctrl;
    uint32_t dpi_if_conf4;
    uint32_t tcon_if_conf3;
    uint32_t tcon_if_conf4;
    /*
     * LAYER0_CONFIG's line width is a byte count whose field widened on 57x
     * to 15 bits, and ACTIVE moved up one bit with it.
     */
    unsigned layer_width_len;
    uint32_t layer_active;
} SifliLcdcVariant;

static const SifliLcdcVariant lcdc_variant_52x = {
    .lcd_conf = 0x080,
    .lcd_if_conf = 0x084,
    .lcd_single = 0x090,
    .lcd_wr = 0x094,
    .lcd_rd = 0x098,
    .spi_if_conf = 0x09c,
    .dpi_ctrl = 0x0bc,
    .dpi_if_conf4 = 0x0b4,
    .layer_width_len = 13,
    .layer_active = BIT(28),
};

static const SifliLcdcVariant lcdc_variant_57x = {
    .lcd_conf = 0x070,
    .lcd_if_conf = 0x074,
    .lcd_single = 0x080,
    .lcd_wr = 0x084,
    .lcd_rd = 0x088,
    .spi_if_conf = 0x08c,
    .dpi_ctrl = 0x0c0,
    .dpi_if_conf4 = 0x0b8,
    .tcon_if_conf3 = 0x110,
    .tcon_if_conf4 = 0x114,
    .layer_width_len = 15,
    .layer_active = BIT(29),
};

static uint32_t sifli_lcdc_read_reg(SifliLcdcState *s, unsigned idx)
{
    if (idx == LCDC_COMMAND || idx == LCDC_STATUS ||
        idx == s->variant->lcd_single / 4) {
        /*
         * COMMAND is a strobe and the two status registers report states
         * that never occur here, so all three read back clear. In
         * particular a zero LCD_SINGLE is what WAIT_LCDC_SINGLE_BUSY wants.
         */
        return 0;
    }
    if (idx == LCDC_IRQ) {
        uint32_t v = 0;

        if (s->eof) {
            v |= LCDC_IRQ_EOF_RAW_STAT;
            if (s->regs[LCDC_SETTING] & LCDC_SETTING_EOF_MASK) {
                v |= LCDC_IRQ_EOF_STAT;
            }
        }
        if (s->dpil) {
            v |= LCDC_IRQ_DPIL_RAW_STAT;
            if (s->regs[LCDC_SETTING] & LCDC_SETTING_DPIL_MASK) {
                v |= LCDC_IRQ_DPIL_STAT;
            }
        }
        return v;
    }
    if (idx == s->variant->lcd_rd / 4) {
        return s->rd_data;
    }
    return s->regs[idx];
}

static void sifli_lcdc_update_irq(SifliLcdcState *s)
{
    bool level = (s->eof && (s->regs[LCDC_SETTING] & LCDC_SETTING_EOF_MASK)) ||
                 (s->dpil && (s->regs[LCDC_SETTING] & LCDC_SETTING_DPIL_MASK));

    qemu_set_irq(s->irq, level);
}

/* (a) The command path: the controller sending the panel a register address. */

/*
 * Work out the register a command word is addressing.
 *
 * The word is built by the caller, not by the hardware: co5300.c sends
 * (0x03 << 24) | (reg << 8) for a read, and HAL_LCDC_ReadU32Reg() passes
 * addr_len = 4 regardless of how many bytes come back. So the top byte is an
 * opcode, the next two are the register, and the byte count is not in the
 * word at all -- it is in SPI_IF_CONF.RD_LEN, which is where the HAL puts it
 * just before triggering the read.
 */
static unsigned sifli_lcdc_cmd_reg(uint32_t cmd_word)
{
    return (cmd_word >> 8) & 0xffff;
}

static void sifli_lcdc_write_cmd(SifliLcdcState *s, uint32_t v)
{
    uint32_t wr_len = extract32(s->regs[s->variant->spi_if_conf / 4],
                                LCDC_SPI_WR_LEN_Pos, LCDC_SPI_WR_LEN_LEN);

    if (wr_len == 0) {
        /*
         * Byte-at-a-time mode, used when the panel needs a gap between
         * bytes. SendSingleCmd() writes the word one byte at a time, most
         * significant first; reassemble them so the register can still be
         * read out of the word afterwards.
         */
        s->cmd_acc = (s->cmd_acc << 8) | (v & 0xff);
    } else {
        s->cmd_acc = v;
    }

    s->cmd_word = s->cmd_acc;
}

static void sifli_lcdc_write_single(SifliLcdcState *s, uint32_t v)
{
    if (v & LCDC_SINGLE_WR_TRIG) {
        /* The command word has gone out; it is no longer just a register. */
        s->cmd_word = s->cmd_acc;
    }

    if (v & LCDC_SINGLE_RD_TRIG) {
        unsigned len = extract32(s->regs[s->variant->spi_if_conf / 4],
                                 LCDC_SPI_RD_LEN_Pos, LCDC_SPI_RD_LEN_LEN) + 1;

        if (!s->panel_dev) {
            if (!s->warned_no_panel) {
                s->warned_no_panel = true;
                qemu_log_mask(LOG_GUEST_ERROR,
                              "%s: firmware is reading panel register 0x%02x "
                              "but no panel is attached; pass "
                              "-device sifli-lcd-panel\n",
                              TYPE_SIFLI_LCDC, sifli_lcdc_cmd_reg(s->cmd_word));
            }
            s->rd_data = 0;
            return;
        }

        s->rd_data = sifli_lcd_panel_read_reg(SIFLI_LCD_PANEL(s->panel_dev),
                                          sifli_lcdc_cmd_reg(s->cmd_word), len);
    }
}

/*
 * (b) The frame path.
 *
 * The controller fetches a rectangle of the layer straight out of guest
 * memory and hands it to the display surface. TL_POS/BR_POS are inclusive
 * panel coordinates and LAYER0_CONFIG.WIDTH is the source row stride in
 * bytes, not a pixel count -- LayerUpdate() shifts the byte count into that
 * field (bf0_hal_lcdc.c:1661).
 *
 * LAYER0_SRC points at the rectangle's own first pixel rather than at the
 * framebuffer origin, so the fetch address is
 * SRC + (y - y0) * stride + (x - x0) * bytes_per_pixel and TL/BR only say
 * where on the panel the rectangle lands. SetupLineIrq() relies on exactly
 * that when it programs the bus monitor to catch this layer's reads: it
 * subtracts data_area's corner first (bf0_hal_lcdc.c:1150-1165), and the
 * driver hands LayerUpdate the dirty rectangle's own first pixel
 * (drv_lcd.c:1503, :3290).
 *
 * The value in the register is not quite a CPU address: the HAL puts it
 * through HCPU_MPI_SBUS_ADDR() (bf0_hal_lcdc.c:1727), which lifts the MPI
 * CBUS window -- flash -- by 0x50000000 so the memory interface can tell an
 * external access from a CPU one. The machine maps that alias onto the same
 * flash (peripherals.md §8.2), so the register is read as given: the address
 * space resolves both forms.
 */

static uint16_t sifli_lcdc_to_rgb565(const uint8_t *p, unsigned format)
{
    if (format == LCDC_FORMAT_RGB888) {
        /*
         * RGB888 sits in memory little-endian, so the bytes come out B, G,
         * R. This is how the SDK's own example packs the format:
         * (r << 16) | (g << 8) | b, stored a byte at a time.
         */
        return ((p[2] >> 3) << 11) | ((p[1] >> 2) << 5) | (p[0] >> 3);
    }

    return p[0] | (p[1] << 8);
}

/*
 * Decompress one pixel of the EXTDMA's lossy layer buffer: four RGB444
 * pixels to six bytes, little-endian. See the packer in
 * hw/display/sifli-ramless.c; the two have to agree, and they are the only
 * readers or writers of this format.
 */
static uint16_t sifli_lcdc_cmpr_pixel(const uint8_t *line, unsigned i)
{
    const uint8_t *group = line + (i / 4) * 6;
    uint64_t v = 0;
    unsigned c, b;

    for (b = 0; b < 6; b++) {
        v |= (uint64_t)group[b] << (8 * b);
    }
    c = (v >> (12 * (i % 4))) & 0xfff;

    return ((((c >> 8) & 0xf) * 2 + ((c >> 11) & 1)) << 11) |
           ((((c >> 4) & 0xf) * 4 + ((c >> 6) & 3)) << 5) |
           (((c & 0xf) * 2) + ((c >> 3) & 1));
}

static void sifli_lcdc_blit(SifliLcdcState *s, uint32_t src, unsigned format,
                            unsigned x0, unsigned y0, unsigned x1, unsigned y1,
                            uint32_t stride, bool decomp)
{
    unsigned bpp = (format == LCDC_FORMAT_RGB888) ? 3 : 2;
    unsigned dw = x1 - x0 + 1;
    unsigned row_bytes = decomp ? stride : dw * bpp;

    /*
     * The packed line holds stride / 6 groups of four pixels. The HAL sizes
     * the rectangle from the uncompressed width, which can exceed that by a
     * few columns when the group count rounds down (450 px packs into 448),
     * so stop at the line's capacity instead of reading into the next row's
     * bytes past the end of this one.
     */
    if (decomp) {
        unsigned groups = stride / 6;

        if (!groups) {
            return;
        }
        x1 = MIN(x1, x0 + groups * 4 - 1);
        if (x1 < x0) {
            return;
        }
    }
    uint8_t *row = g_malloc(MAX(row_bytes, 1));
    unsigned x, y;

    for (y = y0; y <= y1; y++) {
        hwaddr off = (hwaddr)(y - y0) * stride;

        if (dma_memory_read(&address_space_memory, src + off, row, row_bytes,
                            MEMTXATTRS_UNSPECIFIED) != MEMTX_OK) {
            qemu_log_mask(LOG_GUEST_ERROR,
                          "%s: cannot read %u bytes of layer data at 0x%"
                          HWADDR_PRIx "\n", TYPE_SIFLI_LCDC, row_bytes,
                          src + off);
            break;
        }

        if (y >= s->fb_height) {
            continue;
        }

        for (x = x0; x <= x1 && x < s->fb_width; x++) {
            s->fb[y * s->fb_width + x] =
                decomp ? sifli_lcdc_cmpr_pixel(row, x - x0) :
                         sifli_lcdc_to_rgb565(row + (x - x0) * bpp, format);
        }
    }

    g_free(row);
}

/*
 * The EPD interface sends L8, and the driver's L8 buffer packs two 4-bit
 * grey levels per byte: the old pixel in the high nibble and the new one in
 * the low nibble. The lookup table the HAL copies to base + 0x400 is not a
 * palette but the panel's waveform data, which this model does not run; the
 * console shows the new grey level so the frame is visible at all.
 */
static void sifli_lcdc_blit_epd_gray(SifliLcdcState *s, uint32_t src,
                                     unsigned x0, unsigned y0,
                                     unsigned x1, unsigned y1, uint32_t stride)
{
    unsigned dw = x1 - x0 + 1;
    uint8_t *row = g_malloc(dw);
    unsigned x, y;

    for (y = y0; y <= y1; y++) {
        hwaddr off = (hwaddr)(y - y0) * stride;

        if (dma_memory_read(&address_space_memory, src + off, row, dw,
                            MEMTXATTRS_UNSPECIFIED) != MEMTX_OK) {
            qemu_log_mask(LOG_GUEST_ERROR,
                          "%s: cannot read %u bytes of layer data at 0x%"
                          HWADDR_PRIx "\n", TYPE_SIFLI_LCDC, dw, src + off);
            break;
        }

        if (y >= s->fb_height) {
            continue;
        }

        for (x = x0; x <= x1 && x < s->fb_width; x++) {
            unsigned gray = (row[x - x0] & 0xf) * 17;

            s->fb[y * s->fb_width + x] =
                ((gray >> 3) << 11) | ((gray >> 2) << 5) | (gray >> 3);
        }
    }

    g_free(row);
}

static void sifli_lcdc_gfx_update(void *opaque);

static void sifli_lcdc_resize(SifliLcdcState *s, uint32_t w, uint32_t h)
{
    if (w == s->fb_width && h == s->fb_height) {
        return;
    }

    s->fb_width = w;
    s->fb_height = h;
    s->fb_size = (size_t)w * h * 2;
    s->fb = g_realloc(s->fb, s->fb_size);
    memset(s->fb, 0, s->fb_size);

    if (s->con) {
        /* qemu_console_resize() frees the surface this pointed at. */
        s->surface = NULL;
        qemu_console_resize(s->con, w, h);
    }
}

static unsigned sifli_lcdc_intf(SifliLcdcState *s)
{
    return extract32(s->regs[s->variant->lcd_conf / 4],
                     LCDC_INTF_SEL_Pos, LCDC_INTF_SEL_LEN);
}

static void sifli_lcdc_epd_eof(void *opaque)
{
    SifliLcdcState *s = opaque;

    s->eof = true;
    sifli_lcdc_update_irq(s);
    sifli_lcdc_gfx_update(s);
}

/*
 * The EPD driver chains one frame per EOF interrupt from the previous
 * frame's callback. Delivering that interrupt from inside COMMAND.START
 * would re-enter the HAL while it still holds its lock, so this interface
 * gets its EOF one timer tick later; every other interface completes the
 * frame inside the write.
 */
static void sifli_lcdc_finish_frame(SifliLcdcState *s)
{
    if (sifli_lcdc_intf(s) == LCDC_INTF_EPD_8BIT) {
        timer_mod(s->eof_timer,
                  qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + LCDC_EPD_FRAME_NS);
        return;
    }

    s->eof = true;
    sifli_lcdc_update_irq(s);
    sifli_lcdc_gfx_update(s);
}

static void sifli_lcdc_send_frame(SifliLcdcState *s)
{
    uint32_t cfg = s->regs[LCDC_LAYER0_CONFIG];
    unsigned format = extract32(cfg, LCDC_LAYER0_FORMAT_Pos,
                                LCDC_LAYER0_FORMAT_LEN);
    uint32_t stride = extract32(cfg, LCDC_LAYER0_WIDTH_Pos,
                                s->variant->layer_width_len);
    uint32_t src = s->regs[LCDC_LAYER0_SRC];
    unsigned x0 = extract32(s->regs[LCDC_LAYER0_TL_POS], LCDC_LAYER_X_Pos,
                            LCDC_LAYER_XY_LEN);
    unsigned y0 = extract32(s->regs[LCDC_LAYER0_TL_POS], LCDC_LAYER_Y_Pos,
                            LCDC_LAYER_XY_LEN);
    unsigned x1 = extract32(s->regs[LCDC_LAYER0_BR_POS], LCDC_LAYER_X_Pos,
                            LCDC_LAYER_XY_LEN);
    unsigned y1 = extract32(s->regs[LCDC_LAYER0_BR_POS], LCDC_LAYER_Y_Pos,
                            LCDC_LAYER_XY_LEN);
    unsigned intf = sifli_lcdc_intf(s);
    unsigned bytes_per_pixel;

    if (intf == LCDC_INTF_EPD_8BIT) {
        /*
         * The EPD driver sends 4-bit grey through an L8 layer; the panel
         * waveform turns that into a picture, which this model does not have.
         * Drawing the new grey nibble shows the same image on the console,
         * and the frame cadence is what firmware actually waits on.
         */
        unsigned w, h;

        if (!s->variant->tcon_if_conf3 || !s->variant->tcon_if_conf4) {
            qemu_log_mask(LOG_GUEST_ERROR,
                          "%s: the EPD interface has no TCON registers on "
                          "this variant\n", TYPE_SIFLI_LCDC);
            goto done;
        }
        w = extract32(s->regs[s->variant->tcon_if_conf3 / 4],
                      LCDC_TCON3_LDL_Pos, LCDC_TCON3_LDL_LEN) << 2;
        h = extract32(s->regs[s->variant->tcon_if_conf4 / 4],
                      LCDC_TCON4_FDL_Pos, LCDC_TCON4_FDL_LEN);

        if (!w) {
            w = x1 + 1;
        }
        if (!h) {
            h = y1 + 1;
        }
        if (w > LCDC_MAX_DIM || h > LCDC_MAX_DIM) {
            qemu_log_mask(LOG_GUEST_ERROR,
                          "%s: EPD geometry %ux%u is not usable\n",
                          TYPE_SIFLI_LCDC, w, h);
            goto done;
        }
        if (w && h) {
            sifli_lcdc_resize(s, w, h);
        }

        if ((cfg & s->variant->layer_active) && format == LCDC_FORMAT_L8 &&
            x1 >= x0 && y1 >= y0 && x1 < LCDC_MAX_DIM && y1 < LCDC_MAX_DIM) {
            if (stride == 0) {
                stride = x1 - x0 + 1;
            }
            if (s->fb) {
                sifli_lcdc_blit_epd_gray(s, src, x0, y0, x1, y1, stride);
            }
        }
        goto done;
    }

    if (!(cfg & s->variant->layer_active)) {
        /* Layer switched off: nothing to fetch, but the frame still ends. */
        goto done;
    }

    if (format != LCDC_FORMAT_RGB565 && format != LCDC_FORMAT_RGB888) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "%s: source format %u is not modelled, dropping frame\n",
                      TYPE_SIFLI_LCDC, format);
        goto done;
    }

    if (x1 < x0 || y1 < y0 || x1 >= LCDC_MAX_DIM || y1 >= LCDC_MAX_DIM) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "%s: layer rectangle %ux%u+%u+%u is not usable\n",
                      TYPE_SIFLI_LCDC, x1 - x0 + 1, y1 - y0 + 1, x0, y0);
        goto done;
    }

    if (intf != LCDC_INTF_DSI_VIDEO &&
        extract32(s->regs[s->variant->lcd_conf / 4],
                  LCDC_SPI_LCD_FORMAT_Pos,
                  LCDC_SPI_LCD_FORMAT_LEN) != LCDC_SPI_LCD_FORMAT_RGB565) {
        qemu_log_mask(LOG_GUEST_ERROR,
                      "%s: panel output format is not RGB565; the drawn "
                      "colours will be wrong\n", TYPE_SIFLI_LCDC);
    }

    bytes_per_pixel = (format == LCDC_FORMAT_RGB888) ? 3 : 2;
    if (stride == 0) {
        stride = (x1 - x0 + 1) * bytes_per_pixel;
    }

    if (!s->panel_dev) {
        if (intf == LCDC_INTF_DSI_VIDEO) {
            /*
             * A DSI video panel is told its active area at init, through
             * DPI_IF_CONF4. There is no separate panel device to ask.
             */
            unsigned w = extract32(s->regs[s->variant->dpi_if_conf4 / 4],
                                   LCDC_DPI4_HAW_Pos, LCDC_DPI4_HAW_LEN);
            unsigned h = extract32(s->regs[s->variant->dpi_if_conf4 / 4],
                                   LCDC_DPI4_VAH_Pos, LCDC_DPI4_VAH_LEN);

            if (w && h) {
                sifli_lcdc_resize(s, w, h);
            }
        } else {
            /*
             * Without a panel there is nothing to say how big the screen is,
             * so grow to fit whatever has been drawn. The guest error above
             * has already pointed at the missing -device.
             */
            sifli_lcdc_resize(s, MAX(s->fb_width, x1 + 1),
                              MAX(s->fb_height, y1 + 1));
        }
    }

    if (s->fb) {
        sifli_lcdc_blit(s, src, format, x0, y0, x1, y1, stride,
                        s->has_decomp &&
                        (s->regs[LCDC_LAYER0_DECOMP] & LCDC_LAYER0_DECOMP_EN));
    }

done:
    sifli_lcdc_finish_frame(s);
}

static void sifli_lcdc_write_reg(SifliLcdcState *s, unsigned idx,
                                 uint32_t v, uint32_t field)
{
    if (idx == LCDC_COMMAND) {
        if (v & LCDC_COMMAND_RESET) {
            s->eof = false;
            s->dpil = false;
            timer_del(s->eof_timer);
            sifli_lcdc_update_irq(s);
        }
        if (v & LCDC_COMMAND_START) {
            sifli_lcdc_send_frame(s);
        }
        return;
    }
    if (idx == s->variant->dpi_ctrl / 4) {
        s->regs[idx] = (s->regs[idx] & ~field) | (v & field);
        if (v & field & LCDC_DPI_EN) {
            /*
             * DPI mode starts a frame by enabling the interface; it never
             * writes COMMAND.START. The frame still ends with the EOF event,
             * and DPIL is set for the synchronous wait.
             */
            sifli_lcdc_send_frame(s);
            s->dpil = true;
            sifli_lcdc_update_irq(s);
        }
        return;
    }
    if (idx == LCDC_IRQ) {
        /*
         * Write one to clear. Either view of the EOF event clears the one
         * event behind it: the HAL clears through EOF_STAT, the synchronous
         * path through EOF_RAW.
         */
        if (v & (LCDC_IRQ_EOF_STAT | LCDC_IRQ_EOF_RAW_STAT)) {
            s->eof = false;
        }
        if (v & (LCDC_IRQ_DPIL_STAT | LCDC_IRQ_DPIL_RAW_STAT)) {
            s->dpil = false;
        }
        sifli_lcdc_update_irq(s);
        return;
    }
    if (idx == LCDC_STATUS) {
        /* Read-only. */
        return;
    }
    if (idx == s->variant->lcd_single / 4) {
        /*
         * The trigger bits are write-only strobes; the busy bit is status and
         * is not stored, so a write here leaves nothing behind to read back.
         */
        sifli_lcdc_write_single(s, v & field);
        return;
    }
    if (idx == s->variant->lcd_wr / 4) {
        sifli_lcdc_write_cmd(s, v & field);
        return;
    }
    if (idx == s->variant->spi_if_conf / 4) {
        uint32_t old = s->regs[idx];
        uint32_t new = (old & ~field) | (v & field);

        /*
         * SPI_CS_AUTO_DIS falling is the HAL bracketing a transaction
         * (HAL_LCDC_SPI_Sequence), so it is where a byte-wise command word
         * starts over.
         */
        if ((old & LCDC_SPI_CS_AUTO_DIS) && !(new & LCDC_SPI_CS_AUTO_DIS)) {
            s->cmd_acc = 0;
        }
        s->regs[idx] = new;
        return;
    }
    if (idx == LCDC_SETTING) {
        s->regs[LCDC_SETTING] = (s->regs[LCDC_SETTING] & ~field) | (v & field);
        sifli_lcdc_update_irq(s);
        return;
    }

    s->regs[idx] = (s->regs[idx] & ~field) | (v & field);
}

/*
 * Sub-word accesses are folded onto the containing 32-bit register. The HAL
 * only ever touches these as words, but a stray byte access should read
 * something sane rather than silently return zero.
 */
static uint64_t sifli_lcdc_read(void *opaque, hwaddr addr, unsigned size)
{
    SifliLcdcState *s = opaque;
    unsigned idx = addr >> 2;

    if (idx >= LCDC_NREGS) {
        return 0;
    }
    return extract32(sifli_lcdc_read_reg(s, idx), (addr & 3) * 8, size * 8);
}

static void sifli_lcdc_write(void *opaque, hwaddr addr, uint64_t val,
                             unsigned size)
{
    SifliLcdcState *s = opaque;
    unsigned idx = addr >> 2;
    unsigned shift = (addr & 3) * 8;
    uint32_t field, v;

    if (idx >= LCDC_NREGS) {
        return;
    }

    if (size >= 4) {
        field = ~0u;
    } else {
        field = ((1u << (size * 8)) - 1) << shift;
    }
    v = ((uint32_t)val << shift) & field;

    sifli_lcdc_write_reg(s, idx, v, field);
}

static const MemoryRegionOps sifli_lcdc_ops = {
    .read = sifli_lcdc_read,
    .write = sifli_lcdc_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = {
        .min_access_size = 1,
        .max_access_size = 4,
    },
};

/*
 * Both of these are the same job: make the surface point at the shadow
 * framebuffer and push all of it. The shadow is needed because firmware
 * redraws only the rectangle that changed, so without one the screen would
 * show just the last small patch that was sent.
 */
static void sifli_lcdc_gfx_update(void *opaque)
{
    SifliLcdcState *s = opaque;

    if (!s->con || !s->fb || !s->fb_width || !s->fb_height) {
        return;
    }

    if (!s->surface) {
        s->surface = qemu_create_displaysurface_from(s->fb_width, s->fb_height,
                                                     PIXMAN_r5g6b5,
                                                     s->fb_width * 2,
                                                     (uint8_t *)s->fb);
        dpy_gfx_replace_surface(s->con, s->surface);
    }

    dpy_gfx_update_full(s->con);
}

static void sifli_lcdc_gfx_invalidate(void *opaque)
{
    sifli_lcdc_gfx_update(opaque);
}

static const GraphicHwOps sifli_lcdc_gfx_ops = {
    .invalidate = sifli_lcdc_gfx_invalidate,
    .gfx_update = sifli_lcdc_gfx_update,
};

void sifli_lcdc_set_size(SifliLcdcState *s, uint32_t width, uint32_t height)
{
    if (width && height) {
        sifli_lcdc_resize(s, width, height);
    }
}

void sifli_lcdc_render_layer(SifliLcdcState *s, uint32_t src)
{
    uint32_t cfg = s->regs[LCDC_LAYER0_CONFIG];
    unsigned format = extract32(cfg, LCDC_LAYER0_FORMAT_Pos,
                                LCDC_LAYER0_FORMAT_LEN);
    uint32_t stride = extract32(cfg, LCDC_LAYER0_WIDTH_Pos,
                                s->variant->layer_width_len);
    unsigned bytes_per_pixel;

    if (!s->fb || !s->fb_width || !s->fb_height ||
        !(cfg & s->variant->layer_active)) {
        return;
    }
    if (format != LCDC_FORMAT_RGB565 && format != LCDC_FORMAT_RGB888) {
        return;
    }

    bytes_per_pixel = (format == LCDC_FORMAT_RGB888) ? 3 : 2;
    if (stride == 0) {
        stride = s->fb_width * bytes_per_pixel;
    }

    /*
     * LAYER0's TL/BR no longer describe the update rectangle by the time the
     * PTC frame boundary arrives: DPI_HW_FSM_START() has repointed them at the
     * SRAM line buffer. The model therefore draws the whole panel from the
     * layer pointer, which is right for a full-screen update (what the SDK's
     * draw_rect_async() sends in the tested example) and wrong for a partial
     * one, whose packed buffer would be stretched over the whole panel.
     */
    sifli_lcdc_blit(s, src, format, 0, 0,
                    s->fb_width - 1, s->fb_height - 1, stride,
                    s->has_decomp &&
                    (s->regs[LCDC_LAYER0_DECOMP] & LCDC_LAYER0_DECOMP_EN));
    sifli_lcdc_gfx_update(s);
}

void sifli_lcdc_set_panel(SifliLcdcState *s, DeviceState *panel)
{
    SifliLcdPanelState *p = SIFLI_LCD_PANEL(panel);

    s->panel_dev = panel;

    /*
     * Only the panel knows how big the screen is: LCD_CONF carries formats
     * and interfaces but no resolution, and the layer's TL/BR rectangle is
     * the region being refreshed, not the panel.
     */
    sifli_lcdc_resize(s, p->width, p->height);
}

static void sifli_lcdc_reset(DeviceState *dev)
{
    SifliLcdcState *s = SIFLI_LCDC(dev);

    memset(s->regs, 0, sizeof(s->regs));
    s->cmd_word = 0;
    s->cmd_acc = 0;
    s->rd_data = 0;
    s->eof = false;
    s->dpil = false;
    s->warned_no_panel = false;
    timer_del(s->eof_timer);

    if (s->fb) {
        memset(s->fb, 0, s->fb_size);
    }
    qemu_set_irq(s->irq, 0);
}

static void sifli_lcdc_init(Object *obj)
{
    SifliLcdcState *s = SIFLI_LCDC(obj);

    /*
     * A default for a hand-written "-device sifli-lcdc": 52x and 56x rely on
     * it, while 57x and 58x name their layout explicitly.
     */
    s->variant_name = g_strdup("52x");

    sysbus_init_irq(SYS_BUS_DEVICE(obj), &s->irq);

    memory_region_init_io(&s->mmio, obj, &sifli_lcdc_ops, s,
                          TYPE_SIFLI_LCDC, SIFLI_LCDC_MMIO_SIZE);
    sysbus_init_mmio(SYS_BUS_DEVICE(obj), &s->mmio);

    /* The panel attaches here; a bare -device sifli-lcd-panel finds it. */
    s->qspi = qbus_new(TYPE_SIFLI_QSPI_BUS, DEVICE(obj), "qspi");

    s->eof_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, sifli_lcdc_epd_eof, s);
}

static void sifli_lcdc_finalize(Object *obj)
{
    SifliLcdcState *s = SIFLI_LCDC(obj);

    timer_free(s->eof_timer);
}

static void sifli_lcdc_realize(DeviceState *dev, Error **errp)
{
    SifliLcdcState *s = SIFLI_LCDC(dev);

    if (!strcmp(s->variant_name, "52x") || !strcmp(s->variant_name, "56x") ||
        !strcmp(s->variant_name, "58x")) {
        s->variant = &lcdc_variant_52x;
    } else if (!strcmp(s->variant_name, "57x")) {
        s->variant = &lcdc_variant_57x;
    } else {
        error_setg(errp, "%s: unknown variant '%s', expected 52x, 56x, 57x "
                   "or 58x", TYPE_SIFLI_LCDC, s->variant_name);
        return;
    }

    /* Only the series with an EXTDMA can be handed a compressed layer. */
    s->has_decomp = !strcmp(s->variant_name, "56x") ||
                    !strcmp(s->variant_name, "58x");

    /*
     * The console comes up empty and is sized by the panel when it arrives:
     * -device devices are created after the machine, so the panel is always
     * later than this.
     */
    s->con = graphic_console_init(dev, 0, &sifli_lcdc_gfx_ops, s);
}

static const Property sifli_lcdc_properties[] = {
    /*
     * Which series this is. 52x, 56x and 58x share the register map; 57x
     * moved the interface block and DPI_CTRL, and reading the 52x offsets on
     * it would leave the command path dead.
     */
    DEFINE_PROP_STRING("variant", SifliLcdcState, variant_name),
};

static void sifli_lcdc_class_init(ObjectClass *klass, const void *data)
{
    DeviceClass *dc = DEVICE_CLASS(klass);

    device_class_set_legacy_reset(dc, sifli_lcdc_reset);
    dc->realize = sifli_lcdc_realize;
    device_class_set_props(dc, sifli_lcdc_properties);
}

static const TypeInfo sifli_lcdc_info = {
    .name          = TYPE_SIFLI_LCDC,
    .parent        = TYPE_SYS_BUS_DEVICE,
    .instance_size = sizeof(SifliLcdcState),
    .instance_init = sifli_lcdc_init,
    .instance_finalize = sifli_lcdc_finalize,
    .class_init    = sifli_lcdc_class_init,
};

static void sifli_lcdc_register_types(void)
{
    type_register_static(&sifli_lcdc_info);
}

type_init(sifli_lcdc_register_types)
