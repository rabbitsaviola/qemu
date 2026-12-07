/*
 * SiFli SF32LB52x / 56x / 57x / 58x LCD controller (LCDC)
 *
 * Register map from the SiFli SDK's drivers/cmsis/sf32lb<series>/lcd_if.h
 * (LCD_IF_TypeDef is a flat array of uint32_t, so an offset divided by four
 * is the register's index). 56x and 58x keep the 52x offsets; 57x moves the
 * interface block below LCD_CONF down by 0x10 and its DPI control by four, so
 * the model takes those offsets from a per-series variant. See
 * hw/display/sifli-ramless.h for the PTC side of the 56x/58x ramless path.
 *
 * The controller is an AHB bus master: it fetches the layer's pixels out of
 * guest memory itself, so nothing on this path goes through the SiFli DMA
 * model. That also means the model has to be the one to read the framebuffer.
 *
 * The panel hanging off the controller's QSPI bus is a separate device
 * (-device sifli-lcd-panel), not part of this one; see sifli-lcd-panel.h.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef HW_DISPLAY_SIFLI_LCDC_H
#define HW_DISPLAY_SIFLI_LCDC_H

#include "hw/sysbus.h"
#include "qemu/timer.h"
#include "qom/object.h"
#include "ui/console.h"

#define TYPE_SIFLI_LCDC "sifli-lcdc"
OBJECT_DECLARE_SIMPLE_TYPE(SifliLcdcState, SIFLI_LCDC)

/*
 * The controller's register window. Round up past the largest series' block
 * (57x's last register is at 0x15C): the SDK's register.h gives LCDC1 a 4K
 * page, and nothing else in it answers.
 */
#define SIFLI_LCDC_MMIO_SIZE    0x1000

/*
 * Registers the model reaches by a fixed index. The layer 1 block and the
 * decompression configuration are only stored and read back; the interface
 * registers have behaviour but per-series offsets, so they live in the
 * variant table instead.
 */
enum {
    LCDC_COMMAND        = 0x000 / 4,
    LCDC_STATUS         = 0x004 / 4,
    LCDC_IRQ            = 0x008 / 4,
    LCDC_SETTING        = 0x00c / 4,
    LCDC_CANVAS_TL_POS  = 0x010 / 4,
    LCDC_CANVAS_BR_POS  = 0x014 / 4,
    LCDC_CANVAS_BG      = 0x018 / 4,
    LCDC_LAYER0_CONFIG  = 0x01c / 4,
    LCDC_LAYER0_TL_POS  = 0x020 / 4,
    LCDC_LAYER0_BR_POS  = 0x024 / 4,
    LCDC_LAYER0_FILTER  = 0x028 / 4,
    LCDC_LAYER0_SRC     = 0x02c / 4,
    LCDC_LAYER0_FILL    = 0x030 / 4,
    /* 56x/58x only; 52x/57x do not decompress a layer. */
    LCDC_LAYER0_DECOMP  = 0x034 / 4,

    /*
     * The interface block from LCD_CONF down, and DPI_CTRL, are absent on
     * purpose: 57x moves them, so only the variant table in
     * hw/display/sifli-lcdc.c may name their offsets.
     */
    LCDC_CANVAS_STAT0   = 0x110 / 4,
    LCDC_PERF_CNT       = 0x124 / 4,

    /*
     * 57x's block is longer than the 52x/56x/58x one and its interface
     * registers sit lower; the variant table in hw/display/sifli-lcdc.c
     * carries the offsets. The array is sized for the largest block.
     */
    LCDC_NREGS          = 0x200 / 4,
};

/* Per-series offsets of the registers whose position is not common. */
struct SifliLcdcVariant;

struct SifliLcdcState {
    SysBusDevice parent_obj;

    MemoryRegion mmio;
    qemu_irq irq;
    QemuConsole *con;

    uint32_t regs[LCDC_NREGS];

    /* Resolved from the "variant" property at realize. */
    const struct SifliLcdcVariant *variant;
    char *variant_name;

    /*
     * True where LAYER0_DECOMP exists: the series can read a layer the
     * EXTDMA stored compressed. The bit in that register turns it on per
     * frame, so this state is only the "does the block exist" half.
     */
    bool has_decomp;

    /*
     * Command path -- LCD_WR + LCD_SINGLE, the controller talking to the
     * panel rather than to memory.
     */
    uint32_t cmd_word;      /* last complete command word written */
    uint32_t cmd_acc;       /* byte-wise accumulator, see sifli_lcdc_write() */
    uint32_t rd_data;       /* what the panel put on the bus last */

    /* Frame path */
    BusState *qspi;         /* the bus a panel attaches to */
    DeviceState *panel_dev; /* held as DeviceState to keep the headers apart */
    /*
     * Shadow framebuffer, one RGB565 pixel per element. It is typed as the
     * pixels rather than as bytes so that the index in the blit is a pixel
     * index; the display surface made from it wants a byte pointer instead.
     */
    uint16_t *fb;
    size_t fb_size;
    uint32_t fb_width;
    uint32_t fb_height;
    DisplaySurface *surface;
    bool eof;
    bool dpil;
    bool warned_no_panel;

    /*
     * The EPD interface cannot complete inside the COMMAND write: its driver
     * sends one frame per EOF interrupt from inside the previous frame's
     * callback, and a synchronous interrupt would re-enter the HAL while it
     * still holds the LCDC lock. The event is therefore delivered from this
     * timer instead; every other interface completes immediately.
     */
    QEMUTimer *eof_timer;
};

/*
 * Attach a panel. Called from the panel's realize: -device devices are
 * created after the machine, so the panel always arrives after the LCDC has
 * realized and cannot be found by the controller itself.
 */
void sifli_lcdc_set_panel(SifliLcdcState *s, DeviceState *panel);

/**
 * @brief Set the panel size when no panel device supplies it.
 *
 * DPI panels are wired straight to the controller and have no QSPI device to
 * announce their resolution, so the machine sets it instead.
 *
 * @param s the controller
 * @param width panel width in pixels
 * @param height panel height in pixels
 */
void sifli_lcdc_set_size(SifliLcdcState *s, uint32_t width, uint32_t height);

/**
 * @brief Draw the whole panel from a layer the ramless engine selected.
 *
 * Used on the DPI path, where the PTC program moves the layer pointer and the
 * controller never sees a START command or a full-panel TL/BR rectangle.
 *
 * @param s the controller
 * @param src guest address of the layer's first pixel
 */
void sifli_lcdc_render_layer(SifliLcdcState *s, uint32_t src);

#endif /* HW_DISPLAY_SIFLI_LCDC_H */
