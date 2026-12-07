/*
 * SiFli SF32LB56x ramless LCD frame engine
 *
 * The 56x RGB panels have no GRAM. The LCD controller scans line buffers in
 * SRAM, and a PTC program refills them from the framebuffer in PSRAM through
 * the external DMA engine. The HAL completes a draw from the PTC interrupt,
 * not from the LCD controller's EOF event, so a model that only implements
 * the LCD controller leaves draw_core() waiting for its semaphore forever.
 *
 * The PTC is a small register sequencer and is not interpreted here. This
 * device reproduces the three states the HAL observes:
 *
 *   - EXTDMA.CNDTR falls to zero, so DPI_HW_FSM_START() gets past its
 *     completion wait.
 *   - PTC.ISR reports TCIF4 once per frame while the program has the channel-4
 *     interrupt enabled, so HAL_LCDC_PTC_IRQHandler() reaches
 *     DPI_AUX_FSM_IRQHandler() and releases the BSP's draw semaphore.
 *   - A stop magic written to PTC.MEM3 is completed with the done flag, so
 *     DPI_HW_FSM_STOP() gets past WAIT_EXECUTE_CODE_DONE().
 *
 * EXTDMA is also the plain memory-to-memory engine the SDK uses to copy each
 * LVGL flush into the framebuffer (drv_lcd_fb.c), and on QSPI-panel boards
 * that is its only role. A transfer therefore has to move the pixels and
 * report TCIF through EXTDMA_IRQn as well; the two interrupt lines are
 * separate.
 *
 * The PTC program lives in guest SRAM. Its table address is the CM0AR of the
 * DMA channel the HAL allocated for the loader (it is not a fixed channel
 * number; see sifli_ramless_ptc_base()): DPI_HW_FSM_START() leaves it there
 * before starting the engine. DPI_HW_FSM_UPDATE_LAYER_DATA() patches two
 * words in that table: the layer pointer the next frame must scan, and the
 * interrupt-enable word. Reading those two words is how the model follows
 * what firmware asked the engine to do without decoding the program.
 *
 * See include/hw/display/sifli-lcdc.h for the display side.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef HW_DISPLAY_SIFLI_RAMLESS_H
#define HW_DISPLAY_SIFLI_RAMLESS_H

#include "hw/sysbus.h"
#include "qemu/timer.h"
#include "qom/object.h"

#define TYPE_SIFLI_RAMLESS "sifli-ramless"
OBJECT_DECLARE_SIMPLE_TYPE(SifliRamlessState, SIFLI_RAMLESS)

#define SIFLI_RAMLESS_PTC_MMIO_SIZE     0x100
#define SIFLI_RAMLESS_EXTDMA_MMIO_SIZE  0x40

struct SifliRamlessState {
    SysBusDevice parent_obj;

    MemoryRegion ptc_mmio;
    MemoryRegion extdma_mmio;
    qemu_irq irq;          /**< PTC1 interrupt. */
    qemu_irq extdma_irq;   /**< EXTDMA transfer-complete interrupt. */

    uint32_t ptc[64];
    uint32_t extdma[16];

    DeviceState *lcdc; /**< LCD controller this engine feeds. */

    uint32_t code_base; /**< PTC table address from the loader's CM0AR. */

    QEMUTimer *frame_timer;
};

#endif /* HW_DISPLAY_SIFLI_RAMLESS_H */
