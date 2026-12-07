/*
 * SiFli SF32LB58x MAILBOX1
 *
 * The two-core mailbox between HCPU and ACPU. Four channels of six registers
 * each; this model gives channels 3 (HCPU to ACPU) and 4 (ACPU to HCPU) an
 * interrupt output each, because those are the ones the IPC layer uses. The
 * other two belong to the LCPU and are stored without behaviour.
 *
 * Register map from drivers/cmsis/sf32lb58x/mailbox1.h. ITR sets bits in ISR,
 * ICR clears them, MISR is ISR & IER, and EXR is the mutex ownership word.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef HW_MISC_SIFLI_MAILBOX_H
#define HW_MISC_SIFLI_MAILBOX_H

#include "hw/sysbus.h"
#include "qom/object.h"

#define TYPE_SIFLI_MAILBOX "sifli-mailbox"
OBJECT_DECLARE_SIMPLE_TYPE(SifliMailboxState, SIFLI_MAILBOX)

#define SIFLI_MAILBOX_NUM_CHANNELS  4
#define SIFLI_MAILBOX_MMIO_SIZE     0x100

struct SifliMailboxState {
    SysBusDevice parent_obj;

    MemoryRegion mmio;

    /*
     * irq[0] is channel 4 (ACPU to HCPU) and irq[1] is channel 3 (HCPU to
     * ACPU); each goes to the receiving core's own line.
     */
    qemu_irq irq[2];

    uint32_t ier[SIFLI_MAILBOX_NUM_CHANNELS];
    uint32_t isr[SIFLI_MAILBOX_NUM_CHANNELS];
    uint32_t exr[SIFLI_MAILBOX_NUM_CHANNELS];
};

#endif /* HW_MISC_SIFLI_MAILBOX_H */
