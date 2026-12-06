/*
 * SiFli SF32LB52x SoC machine (Cortex-M33)
 *
 * This is the starting point of the "register-level thin emulation" approach:
 * get the machine up so that the real ARM firmware built by the SiFli SDK
 * (the SOC_QEMU board) runs on it. Peripheral models are added on demand.
 *
 * Contract with the firmware (see SiFli-SDK,
 * customer/boards/qemu_cortex_m33/hcpu/link.lds and
 * rtos/rtthread/bsp/sifli/drivers_qemu/):
 *   - Code region holds the vector table at its start; CPU init-svtor points
 *     at it. The base address is part-number dependent, so it is a machine
 *     property rather than a constant.
 *   - RAM at 0x20000000.
 *   - Cortex-M33 with FPU (the firmware is built hard-float).
 *   - SysTick at 1 ms, SystemCoreClock = 48 MHz (HXT48).
 *
 * Initialisation order follows hw/arm/mps2.c:
 *   clock_new -> qdev_prop_set_* -> qdev_connect_clock_in
 *     -> set_link("memory") -> sysbus_realize -> then mmio_map/connect_irq
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "qemu/error-report.h"
#include "qapi/error.h"
#include "qapi/visitor.h"
#include "hw/boards.h"
#include "hw/qdev-clock.h"
#include "hw/qdev-properties.h"
#include "hw/arm/boot.h"
#include "hw/arm/armv7m.h"
#include "hw/arm/machines-qom.h"
#include "hw/arm/sf32lb52x.h"
#include "hw/char/sifli-usart.h"
#include "hw/display/sifli-epic.h"
#include "hw/display/sifli-ezip.h"
#include "hw/display/sifli-lcdc.h"
#include "hw/dma/sifli-dma.h"
#include "hw/i2c/sifli-i2c.h"
#include "hw/misc/armv7m_dwt.h"
#include "hw/misc/sifli-gpio.h"
#include "hw/misc/sifli-regbank.h"
#include "hw/misc/sifli-sbus.h"
#include "system/system.h"
#include "system/address-spaces.h"
#include "qom/object.h"

#define TYPE_SIFLI_SF32LB52X_MACHINE MACHINE_TYPE_NAME("sf32lb52x")

struct Sifli52xMachineState {
    MachineState parent;

    ARMv7MState armv7m;
    MemoryRegion flash;
    MemoryRegion flash_sbus;
    MemoryRegion sram;
    MemoryRegion psram;
    MemoryRegion psram_cbus;

    /*
     * MPI1's memory is NOR flash on some boards and PSRAM on others
     * (BSP_MPI1_MODE). The PSRAM boards execute from the MPI1 CBUS window
     * with the linker's PSRAM data at the SBUS view of the same RAM; the
     * NOR boards XIP from the window. n16r8 is neither: its MPI1 is PSRAM
     * but the boot image is NOR on MPI2, so this only selects MPI1's type.
     */
    bool mpi1_psram;

    Clock *sysclk;

    /*
     * The 800 kHz tick clock SysTick falls back to. Separate from sysclk
     * because the firmware usually selects it instead, and the two are not
     * related by any divider this model tracks.
     */
    Clock *systickclk;

    /* Boot flash window; depends on the part number. */
    uint32_t flash_base;
    uint32_t flash_size;

    /* Off-chip PSRAM, on MPI1. */
    uint32_t psram_size;

    /*
     * Path to the vendor's ezip decoder, handed to the EZIP model. Only the
     * proprietary bitstream needs it: it is the one format with no open
     * decoder, and the tool lives in the SDK, wherever that was unpacked.
     */
    char *ezip_tool;
};

OBJECT_DECLARE_SIMPLE_TYPE(Sifli52xMachineState, SIFLI_SF32LB52X_MACHINE)

static void sifli_machine_instance_init(Object *obj)
{
    Sifli52xMachineState *s = SIFLI_SF32LB52X_MACHINE(obj);

    /*
     * Defaults for the parts currently in the SDK; overridable on the
     * command line, e.g. -M sf32lb52x,flash-base=0x12000000
     */
    s->flash_base = SF32LB52X_QSPI1_MEM_BASE;
    s->flash_size = SF32LB52X_FLASH_SIZE;
    s->psram_size = SF32LB52X_PSRAM_SIZE;
    s->mpi1_psram = true;
}

static void sifli_get_flash_base(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli52xMachineState *s = SIFLI_SF32LB52X_MACHINE(obj);
    uint32_t value = s->flash_base;

    visit_type_uint32(v, name, &value, errp);
}

static void sifli_set_flash_base(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli52xMachineState *s = SIFLI_SF32LB52X_MACHINE(obj);
    uint32_t value;

    if (!visit_type_uint32(v, name, &value, errp)) {
        return;
    }
    s->flash_base = value;
}

static void sifli_get_flash_size(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli52xMachineState *s = SIFLI_SF32LB52X_MACHINE(obj);
    uint32_t value = s->flash_size;

    visit_type_uint32(v, name, &value, errp);
}

static void sifli_set_flash_size(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli52xMachineState *s = SIFLI_SF32LB52X_MACHINE(obj);
    uint32_t value;

    if (!visit_type_uint32(v, name, &value, errp)) {
        return;
    }
    s->flash_size = value;
}

static void sifli_get_psram_size(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli52xMachineState *s = SIFLI_SF32LB52X_MACHINE(obj);
    uint32_t value = s->psram_size;

    visit_type_uint32(v, name, &value, errp);
}

static void sifli_set_psram_size(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli52xMachineState *s = SIFLI_SF32LB52X_MACHINE(obj);
    uint32_t value;

    if (!visit_type_uint32(v, name, &value, errp)) {
        return;
    }
    s->psram_size = value;
}

static bool sifli_get_mpi1_psram(Object *obj, Error **errp)
{
    Sifli52xMachineState *s = SIFLI_SF32LB52X_MACHINE(obj);

    return s->mpi1_psram;
}

static void sifli_set_mpi1_psram(Object *obj, bool value, Error **errp)
{
    Sifli52xMachineState *s = SIFLI_SF32LB52X_MACHINE(obj);

    s->mpi1_psram = value;
}

static char *sifli_get_ezip_tool(Object *obj, Error **errp)
{
    Sifli52xMachineState *s = SIFLI_SF32LB52X_MACHINE(obj);

    return g_strdup(s->ezip_tool);
}

static void sifli_set_ezip_tool(Object *obj, const char *value, Error **errp)
{
    Sifli52xMachineState *s = SIFLI_SF32LB52X_MACHINE(obj);

    g_free(s->ezip_tool);
    s->ezip_tool = g_strdup(value);
}

/* Half-open ranges, used to keep the boot flash and MPI1 out of each other. */
static bool sifli_ranges_overlap(uint64_t a, uint64_t alen,
                                 uint64_t b, uint64_t blen)
{
    return a < b + blen && b < a + alen;
}

static void sifli_sf32lb52x_init(MachineState *machine)
{
    Sifli52xMachineState *s = SIFLI_SF32LB52X_MACHINE(machine);
    MemoryRegion *sysmem = get_system_memory();
    DeviceState *armv7m;
    /* Indexed by SF32LB52X_DMA_*, so the USARTs can find their controller. */
    DeviceState *dmas[SF32LB52X_DMA_2 + 1] = { NULL };
    /* Is the boot code partition inside MPI1's CBUS window? */
    bool boot_in_mpi1 = s->flash_base >= SF32LB52X_QSPI1_MEM_BASE &&
                        s->flash_base < SF32LB52X_QSPI1_MEM_BASE +
                                       SF32LB52X_QSPI1_WINDOW_SIZE;
    unsigned i;

    /*
     * Clocks. The rate has to agree with what the RCC model makes the
     * firmware believe: see SF32LB52X_HXT48_FRQ.
     */
    s->sysclk = clock_new(OBJECT(machine), "SYSCLK");
    clock_set_hz(s->sysclk, SF32LB52X_HXT48_FRQ);

    /*
     * Memory.
     *
     * MPI1 (QSPI1) and MPI2 (QSPI2) are separate CBUS windows, each with an
     * SBUS view 0x5000_0000 above it. MPI1 is PSRAM on the SDK's 52x
     * acceptance boards (BSP_MPI1_MODE 2..6) and NOR on others: its CBUS
     * view stays at 0x1000_0000 and its SBUS view at 0x6000_0000, neither
     * moves with flash-base.
     *
     * The boot image can be in either window. The a128r16 boards copy their
     * code into MPI1 PSRAM and execute it at 0x1000_0000 (ptab exec: psram1);
     * the n16r8 board boots NOR on MPI2 and links its code at 0x1202_0000
     * (ptab: code partition at MPI2+0x20000). flash-base names that code
     * partition, so PSRAM on MPI1 and NOR on MPI2 coexist.
     *
     * SRAM is sized to the part's real capacity (512K) rather than to the
     * 4M declared in the firmware's link.lds, so that running out of memory
     * shows up the same way it would on hardware.
     *
     * The owner is NULL on purpose: the migration-enabled variants of these
     * helpers call DEVICE(owner) to register RAM migration state, and a
     * MachineState is not a Device. hw/arm/mps2.c does the same.
     */
    memory_region_init_ram(&s->psram, NULL, "sifli.psram",
                           s->psram_size, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB52X_PSRAM_BASE, &s->psram);

    if (s->mpi1_psram) {
        /*
         * PSRAM is plain RAM here. Bringing it up is the MPI's job -- read
         * latency, write latency, the QSPI mode -- and the HAL asks for
         * that through registers the RCC/MPI banks already answer; once the
         * firmware believes it is up, what it does with the memory is
         * ordinary loads and stores. The firmware's LCD framebuffer lands
         * here too, at 0x60400000 on the a128r16 board.
         */
        memory_region_init_alias(&s->psram_cbus, NULL, "sifli.psram-cbus",
                                 &s->psram, 0,
                                 MIN(s->psram_size,
                                     (uint32_t)SF32LB52X_QSPI1_WINDOW_SIZE));
        memory_region_add_subregion(sysmem, SF32LB52X_QSPI1_MEM_BASE,
                                    &s->psram_cbus);
    }

    if (boot_in_mpi1) {
        if (!s->mpi1_psram) {
            /*
             * MPI1 is the boot NOR: read-only XIP at the code partition.
             * The SBUS alias covers the board's 4 MB code partition --
             * psram_data starts at PSRAM+4 MB (the a128r16 ptab), so the
             * alias shadows only that unused prefix of the PSRAM region.
             */
            memory_region_init_rom(&s->flash, NULL, "sifli.flash",
                                   s->flash_size, &error_fatal);
            memory_region_add_subregion(sysmem, s->flash_base, &s->flash);

            memory_region_init_alias(&s->flash_sbus, NULL, "sifli.flash-sbus",
                                     &s->flash, 0,
                                     MIN(s->flash_size,
                                         SIFLI_SBUS_FLASH_ALIAS_SIZE));
            memory_region_add_subregion_overlap(sysmem,
                                                s->flash_base +
                                                SIFLI_SBUS_OFFSET,
                                                &s->flash_sbus, 1);
        } else {
            /*
             * The boot image runs in the PSRAM's CBUS view, which covers
             * the PSRAM rather than the whole MPI1 window. A code partition
             * past its end would load nowhere and reset into zeros.
             */
            uint64_t cbus_end = SF32LB52X_QSPI1_MEM_BASE +
                MIN(s->psram_size, (uint32_t)SF32LB52X_QSPI1_WINDOW_SIZE);

            if (s->flash_base >= cbus_end) {
                error_report("flash-base 0x%08x is past the PSRAM's CBUS "
                             "view, which ends at 0x%08llx", s->flash_base,
                             (unsigned long long)cbus_end);
                exit(1);
            }
        }
    } else {
        uint64_t alias = (uint64_t)s->flash_base + SIFLI_SBUS_OFFSET;

        /*
         * A boot flash in another MPI window, e.g. the n16r8's MPI2 NOR.
         * MPI1 has to stay PSRAM: with mpi1-psram=off the MPI1 window is the
         * boot flash itself, and there is no second window to put it in.
         */
        if (!s->mpi1_psram) {
            error_report("flash-base 0x%08x is outside the MPI1 window, but "
                         "mpi1-psram=off makes MPI1 the boot flash",
                         s->flash_base);
            exit(1);
        }
        if ((uint64_t)s->flash_base + s->flash_size > UINT32_MAX ||
            sifli_ranges_overlap(s->flash_base, s->flash_size,
                                 SF32LB52X_QSPI1_MEM_BASE,
                                 SF32LB52X_QSPI1_WINDOW_SIZE)) {
            error_report("flash-base 0x%08x with flash-size 0x%08x overlaps "
                         "the MPI1 CBUS window", s->flash_base,
                         s->flash_size);
            exit(1);
        }
        if (alias + s->flash_size > UINT32_MAX ||
            sifli_ranges_overlap(alias, s->flash_size,
                                 SF32LB52X_PSRAM_BASE, s->psram_size)) {
            error_report("the SBUS alias of flash-base 0x%08x (0x%08llx) "
                         "overlaps the MPI1 PSRAM", s->flash_base,
                         (unsigned long long)alias);
            exit(1);
        }

        memory_region_init_rom(&s->flash, NULL, "sifli.flash",
                               s->flash_size, &error_fatal);
        memory_region_add_subregion(sysmem, s->flash_base, &s->flash);

        memory_region_init_alias(&s->flash_sbus, NULL, "sifli.flash-sbus",
                                 &s->flash, 0, s->flash_size);
        memory_region_add_subregion(sysmem, alias, &s->flash_sbus);
    }

    memory_region_init_ram(&s->sram, NULL, "sifli.sram",
                           SF32LB52X_SRAM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB52X_SRAM_BASE, &s->sram);

    /* CPU, NVIC and SysTick */
    object_initialize_child(OBJECT(s), "armv7m", &s->armv7m, TYPE_ARMV7M);
    armv7m = DEVICE(&s->armv7m);

    /*
     * Highest interrupt number in use is SECU1_IRQn = 98, so at least 99
     * lines are needed. The NVIC limit is 496.
     */
    qdev_prop_set_uint32(armv7m, "num-irq", SF32LB52X_NUM_IRQ);

    /*
     * The firmware's CMSIS header sets __NVIC_PRIO_BITS = 3. Leaving the
     * ARMv8-M default of 8 in place breaks the BASEPRI comparison after
     * CMSIS priority shifting (FreeRTOS critical sections stop working).
     */
    qdev_prop_set_uint8(armv7m, "num-prio-bits", 3);

    qdev_prop_set_string(armv7m, "cpu-type", ARM_CPU_TYPE_NAME("cortex-m33"));

    /*
     * The firmware's vector table sits at the start of the code region
     * (startup_qemu.S puts .vectors first, link.lds places it at the top of
     * ROM). Without this the CPU would fetch vectors from 0x0.
     */
    qdev_prop_set_uint32(armv7m, "init-svtor", s->flash_base);
    qdev_prop_set_uint32(armv7m, "init-nsvtor", s->flash_base);

    qdev_connect_clock_in(armv7m, "cpuclk", s->sysclk);

    /*
     * SysTick's other clock source, and the one this firmware actually uses.
     *
     * rt_hw_systick_init() (drv_common.c:126) points the HP tick at HRC48,
     * divides it by 60, and then programs the reload as
     * 800000 / RT_TICK_PER_SECOND, so it takes SysTick to be counting 800 kHz
     * and gets its 1 ms tick from that. The firmware then clears CLKSOURCE,
     * selecting this clock rather than HCLK.
     *
     * The rate is not set here: the RCC model derives it from CSR.SEL_TICK
     * and CFGR.TICKDIV on every write to those registers, exactly as the
     * firmware's SetTickDiv() and ClockSelect() expect, and this is just the
     * wire it publishes it on. Before the firmware programs them the clock
     * reads the LXT, which is what the reset values select.
     *
     * Leaving refclk unconnected is not neutral: armv7m.c only forwards it to
     * the systick when it has a source, and QEMU's systick forces CLKSOURCE to
     * 1 when it does not, so the guest's choice is overridden and the tick is
     * counted off the CPU clock instead. Every rt_thread_mdelay() in the
     * firmware then returned about 25x early -- the frame loop came round
     * every 0.13 s instead of the 3 s it asks for.
     */
    s->systickclk = clock_new(OBJECT(machine), "SYSTICKCLK");
    clock_set_hz(s->systickclk, SF32LB52X_LXT_FRQ);
    qdev_connect_clock_in(armv7m, "refclk", s->systickclk);
    object_property_set_link(OBJECT(&s->armv7m), "memory",
                             OBJECT(sysmem), &error_abort);
    sysbus_realize(SYS_BUS_DEVICE(&s->armv7m), &error_fatal);

    /*
     * The DWT cycle counter.
     *
     * QEMU's M-profile CPU implements no DWT: the whole trace page at
     * 0xe0000000 is covered by armv7m's "nvic-default" region, which
     * swallows the access and reads back zero. The firmware's HAL_Delay_us_()
     * spins on DWT_CYCCNT, so a counter that never moves turns every delay
     * into an infinite loop -- and the board's HAL_PreInit calls it before
     * anything can be printed.
     *
     * It has to go into the armv7m container rather than into this board's
     * system memory. armv7m layers nvic-default over the whole PPB at the
     * same priority it gives board memory, and
     * memory_region_update_container_subregions() inserts a new subregion
     * *before* an existing one of equal priority -- so nvic-default, added
     * second, renders first and claims 0xe0001000. Anything inside board
     * memory only ever gets the gaps, which is why mapping it there left
     * DWT_CTRL reading back zero.
     *
     * Adding it here at priority 0 puts it ahead of nvic-default's -1.
     */
    {
        DeviceState *dwt = qdev_new(TYPE_ARMV7M_DWT);

        qdev_connect_clock_in(dwt, "clk", s->sysclk);
        object_property_add_child(OBJECT(machine), "dwt", OBJECT(dwt));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(dwt), &error_fatal);
        memory_region_add_subregion_overlap(&s->armv7m.container,
                                            ARMV7M_DWT_BASE,
                                            sysbus_mmio_get_region(
                                                SYS_BUS_DEVICE(dwt), 0),
                                            0);
    }

    /*
     * Peripherals.
     *
     * The configuration blocks -- RCC, AON, PMUC -- carry no behaviour, so
     * they are table-driven: one sifli-regbank device per block, told which
     * table to use and where to live. The tables are in sf32lb52x-periph.c.
     */
    SifliRegBankState *aon = NULL, *rtc = NULL;

    for (i = 0; i < sf32lb52x_num_reg_banks; i++) {
        const Sf32lb52xRegBank *b = &sf32lb52x_reg_banks[i];
        DeviceState *dev = qdev_new(TYPE_SIFLI_REGBANK);

        qdev_prop_set_string(dev, "bank", b->bank);

        /* Kept for the peer link just after the loop. */
        if (!strcmp(b->bank, "sf32lb52x.hpsys_aon")) {
            aon = SIFLI_REGBANK(dev);
        } else if (!strcmp(b->bank, "sf32lb52x.rtc")) {
            rtc = SIFLI_REGBANK(dev);
        }

        /*
         * Every bank is offered the system clock; only the RCC has a hook
         * that drives it, retuning SysTick as the firmware walks the clock
         * tree. The others ignore it.
         *
         * The RCC also gets the tick clock, for the other half of the same
         * job: SysTick counts that one instead whenever CLKSOURCE is clear,
         * which is the normal case here.
         */
        sifli_regbank_set_clock(SIFLI_REGBANK(dev), s->sysclk);
        sifli_regbank_set_tick_clock(SIFLI_REGBANK(dev), s->systickclk);

        object_property_add_child(OBJECT(machine), b->bank, OBJECT(dev));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(dev), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(dev), 0, b->base);
    }

    /*
     * The AON's GTIMR counts whichever low-power clock the RTC selected, so
     * its read hook has to see RTC_CR.LPCKSEL -- a register in the RTC bank
     * rather than in the AON one. Link the two; see the comment above
     * sf32lb52x_gtimr_hz().
     */
    sifli_regbank_set_peer(aon, rtc);

    /*
     * Both DMA controllers, with all eight channels of each.
     *
     * The requests they serve are wired up by the peripherals below, not
     * here: a controller only knows a request by its number, so it is the
     * source, which knows which number it was given, that has to say so.
     * DMAC2 is built even though nothing on this board drives it from the
     * HCPU -- the firmware still probes it, and a peripheral it does not
     * find is a peripheral it may try to bring up differently.
     */
    for (i = 0; i < sf32lb52x_num_dmas; i++) {
        const Sf32lb52xDma *d = &sf32lb52x_dmas[i];
        g_autofree char *name = g_strdup_printf("dmac%u", d->id);
        DeviceState *dev = qdev_new(TYPE_SIFLI_DMA);
        unsigned c;

        object_property_add_child(OBJECT(machine), name, OBJECT(dev));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(dev), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(dev), 0, d->base);

        for (c = 0; c < SF32LB52X_IRQ_DMA_NUM; c++) {
            sysbus_connect_irq(SYS_BUS_DEVICE(dev), c,
                               qdev_get_gpio_in(armv7m, d->irq + c));
        }

        dmas[d->id] = dev;
    }

    /*
     * The external DMA's job on this part is to copy LCD layer buffers, and
     * the HAL polls its ISR rather than a channel. It is a single register
     * block with one interrupt line, not part of either DMAC above.
     */
    sysbus_create_simple("sifli-extdma", SF32LB52X_EXTDMA_BASE,
                         qdev_get_gpio_in(armv7m, SF32LB52X_IRQ_EXTDMA));

    /*
     * All five USARTs exist so that firmware probing them finds something.
     * Only the first is given a backend: it is the one a board wires to the
     * console, and the one "-serial" reaches through serial_hd(0).
     *
     * The receiver of each is wired to its DMA request, which is what a
     * board's dma_config.h does on hardware. Nothing here depends on that
     * request being served: a USART whose controller is absent simply never
     * sees RDR read, which is also what happens when firmware leaves DMA
     * receive switched off.
     */
    for (i = 0; i < sf32lb52x_num_usarts; i++) {
        const Sf32lb52xUsart *u = &sf32lb52x_usarts[i];
        g_autofree char *name = g_strdup_printf("usart%u", i + 1);
        DeviceState *dev = qdev_new(TYPE_SIFLI_USART);

        if (i == 0) {
            qdev_prop_set_chr(dev, "chardev", serial_hd(0));
        }
        object_property_add_child(OBJECT(machine), name, OBJECT(dev));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(dev), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(dev), 0, u->base);
        sysbus_connect_irq(SYS_BUS_DEVICE(dev), 0,
                           qdev_get_gpio_in(armv7m, u->irq));

        if (u->dma_ctrl != SF32LB52X_DMA_NONE) {
            qdev_connect_gpio_out_named(dev, "dma-rx", 0,
                                        qdev_get_gpio_in_named(
                                            dmas[u->dma_ctrl], "request",
                                            u->dma_rx_req));
        }
    }

    /*
     * GPIO1 only. It carries the pins this board's reference firmware acts
     * on -- the panel and touch resets, and the touch controller's interrupt
     * line -- and its interrupt registers are the plain ones.
     *
     * GPIO2 is a different block in the same shape: on the HCPU its
     * interrupts arrive through the _EXT registers, which is how the other
     * core raises one on this, and nothing here needs that yet. Leaving it
     * unmodelled is what it has always been: reads return zero.
     */
    {
        DeviceState *gpio = qdev_new(TYPE_SIFLI_GPIO);

        qdev_prop_set_uint32(gpio, "num-banks", 2);
        object_property_add_child(OBJECT(machine), "gpio1", OBJECT(gpio));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(gpio), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(gpio), 0, SF32LB52X_GPIO1_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(gpio), 0,
                           qdev_get_gpio_in(armv7m, SF32LB52X_IRQ_GPIO1));
    }

    /*
     * All four I2C controllers. Like the USARTs they are built whether or not
     * anything is attached to them: the board's touchdriver opens I2C1 by
     * name at boot, and firmware that finds no controller there fails
     * earlier and less legibly than one that finds a controller with an
     * empty bus.
     *
     * The slaves are not built here. A panel's touch controller is a part of
     * the board, not of the SoC, so it arrives as its own -device and hangs
     * itself on whichever controller's bus it is told to:
     *
     *   -device ft6146,bus=i2c1,irqchip=gpio1,irq-pin=31
     *
     * which is what the a128r16 panel needs: its board pulls in
     * sf32lb52-lcd_base, whose bsp_pinmux.c puts I2C1's SCL/SDA on PA30/PA33,
     * the touch interrupt on PA31 and its reset on PA09. Each controller's bus
     * is named after it so that "bus=" can say which one -- another panel on
     * I2C2 would ask for bus=i2c2.
     */
    for (i = 0; i < sf32lb52x_num_i2cs; i++) {
        const Sf32lb52xI2c *c = &sf32lb52x_i2cs[i];
        g_autofree char *name = g_strdup_printf("i2c%u", i + 1);
        DeviceState *dev = qdev_new(TYPE_SIFLI_I2C);

        qdev_prop_set_string(dev, "bus-name", name);
        object_property_add_child(OBJECT(machine), name, OBJECT(dev));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(dev), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(dev), 0, c->base);
        sysbus_connect_irq(SYS_BUS_DEVICE(dev), 0,
                           qdev_get_gpio_in(armv7m, c->irq));
    }

    /*
     * The two graphics accelerators. Neither is touched during boot -- the
     * EPIC driver only memsets its handle in an INIT_PRE_APP_EXPORT hook,
     * and the EZIP driver does not run at all until LVGL opens the GPU -- so
     * they exist here for the sake of firmware that goes on to use them.
     *
     * The EZIP decoder path comes from the machine property, or the
     * environment when a script would rather not spell it out on the command
     * line. Neither is an error to leave unset; see hw/display/sifli-ezip.c.
     */
    {
        DeviceState *epic = qdev_new(TYPE_SIFLI_EPIC);
        DeviceState *ezip = qdev_new(TYPE_SIFLI_EZIP);
        const char *tool = s->ezip_tool;

        if (tool == NULL) {
            tool = g_getenv("SIFLI_EZIP_TOOL");
        }
        if (tool != NULL) {
            qdev_prop_set_string(ezip, "tool", tool);
        }

        /*
         * The layer count and the CFG layout differ between series; this is
         * which one this SoC has.
         */
        qdev_prop_set_string(epic, "variant", "52x");

        object_property_add_child(OBJECT(machine), "epic", OBJECT(epic));
        object_property_add_child(OBJECT(machine), "ezip", OBJECT(ezip));

        /*
         * EPIC's co-engine needs the EZIP decoder itself, not its registers:
         * a layer can take its pixels from EZIP instead of memory, and the
         * decoded frame never lands in the address space. The link is set
         * once both are in the QOM tree, because it is stored as a path.
         */
        object_property_set_link(OBJECT(epic), "ezip", OBJECT(ezip),
                                 &error_abort);

        sysbus_realize_and_unref(SYS_BUS_DEVICE(epic), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(epic), 0, SF32LB52X_EPIC_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(epic), 0,
                           qdev_get_gpio_in(armv7m, SF32LB52X_IRQ_EPIC));

        sysbus_realize_and_unref(SYS_BUS_DEVICE(ezip), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(ezip), 0, SF32LB52X_EZIP1_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(ezip), 0,
                           qdev_get_gpio_in(armv7m, SF32LB52X_IRQ_EZIP));
    }

    /*
     * The LCD controller. Its panel is not built here: a panel is a part of
     * the board rather than of the SoC, so it is whatever "-device
     * sifli-lcd-panel" the user passed, and it attaches itself to this device's
     * QSPI bus when it realizes. Without one the controller still runs and
     * still draws, sized from the layer's own rectangle, but the panel ID
     * read comes back zero and the firmware will not recognise the screen.
     */
    {
        DeviceState *lcdc = qdev_new(TYPE_SIFLI_LCDC);

        object_property_add_child(OBJECT(machine), "lcdc", OBJECT(lcdc));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(lcdc), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(lcdc), 0, SF32LB52X_LCDC1_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(lcdc), 0,
                           qdev_get_gpio_in(armv7m, SF32LB52X_IRQ_LCDC1));
    }

    /*
     * Anything the firmware touches beyond this reads back as zero, because
     * mc->ignore_memory_transaction_failures is set. To find out what is
     * still missing, add create_unimplemented_device("sifli.<name>", base,
     * size) (needs hw/misc/unimp.h) and run with -d guest_errors.
     */

    /*
     * Load the firmware.
     *
     * This also registers the CPU's system reset handler; every M-profile
     * board must call it (see the comment in hw/arm/armv7m.c).
     *
     * A raw image lands at flash-base; an ELF at its own link addresses.
     * When the boot image runs in MPI1 PSRAM the cap is the PSRAM, otherwise
     * it is the flash window.
     */
    armv7m_load_kernel(s->armv7m.cpu, machine->kernel_filename,
                       s->flash_base,
                       boot_in_mpi1 && s->mpi1_psram
                           ? MIN(s->flash_size, s->psram_size)
                           : s->flash_size);
}

static void sifli_sf32lb52x_class_init(ObjectClass *oc, const void *data)
{
    MachineClass *mc = MACHINE_CLASS(oc);
    static const char * const valid_cpu_types[] = {
        ARM_CPU_TYPE_NAME("cortex-m33"),
        NULL
    };

    mc->desc = "SiFli SF32LB52x (Cortex-M33)";
    mc->init = sifli_sf32lb52x_init;
    mc->default_cpu_type = ARM_CPU_TYPE_NAME("cortex-m33");
    mc->valid_cpu_types = valid_cpu_types;
    mc->max_cpus = 1;

    /*
     * Accesses to unimplemented peripherals read back as zero instead of
     * aborting, so the firmware can probe for peripherals that QEMU does
     * not model yet. Tighten this as models are added.
     */
    mc->ignore_memory_transaction_failures = true;

    object_class_property_add(oc, "flash-base", "uint32",
                              sifli_get_flash_base, sifli_set_flash_base,
                              NULL, NULL);
    object_class_property_set_description(oc, "flash-base",
        "Base address of the boot image's code partition: its vector table, "
        "load address and, for a NOR boot, the XIP window");

    object_class_property_add(oc, "flash-size", "uint32",
                              sifli_get_flash_size, sifli_set_flash_size,
                              NULL, NULL);
    object_class_property_set_description(oc, "flash-size",
        "Size of the boot flash window in bytes "
        "(in MPI1 PSRAM mode it only caps the loaded image)");

    object_class_property_add_bool(oc, "mpi1-psram",
                                   sifli_get_mpi1_psram,
                                   sifli_set_mpi1_psram);
    object_class_property_set_description(oc, "mpi1-psram",
        "Model MPI1 as PSRAM: one RAM at the CBUS window 0x1000_0000 and the "
        "SBUS view 0x6000_0000. Off models MPI1 as a read-only NOR XIP "
        "window, which then has to be the boot flash. Default on, matching "
        "the SDK's 52x acceptance boards (BSP_MPI1_MODE 2..6).");

    object_class_property_add(oc, "psram-size", "uint32",
                              sifli_get_psram_size, sifli_set_psram_size,
                              NULL, NULL);
    object_class_property_set_description(oc, "psram-size",
        "Size of the MPI1 PSRAM in bytes (board property: mem_map.h takes it "
        "from BSP_QSPI1_MEM_SIZE)");

    /*
     * This one cannot have a default: QEMU is not run from the SDK and has
     * no way to find its tools/png2ezip directory. Unset, the EZIP model
     * still decodes gzip and LZ4; only the proprietary format stops, with a
     * guest error saying so.
     */
    object_class_property_add_str(oc, "ezip-tool",
                                  sifli_get_ezip_tool, sifli_set_ezip_tool);
    object_class_property_set_description(oc, "ezip-tool",
        "Path to the SDK's png2ezip host decoder (ezip_linux/ezip.exe), "
        "needed for the proprietary EZIP format");
}

static const TypeInfo sifli_sf32lb52x_machine_typeinfo = {
    .name          = TYPE_SIFLI_SF32LB52X_MACHINE,
    .parent        = TYPE_MACHINE,
    .instance_size = sizeof(Sifli52xMachineState),
    .instance_init = sifli_machine_instance_init,
    .class_init    = sifli_sf32lb52x_class_init,
    /*
     * Written out by hand rather than using DEFINE_MACHINE_ARM() because the
     * latter fixes instance_size to MachineState and we carry extra state.
     * arm_machine_interfaces is what DEFINE_MACHINE_ARM would have used --
     * and it is mandatory: a machine without it is silently absent from
     * qemu-system-arm. Upstream hit exactly that with max78000fthr
     * (commit d9dd5dad31).
     */
    .interfaces    = arm_machine_interfaces,
};

static void sifli_sf32lb52x_machine_register_types(void)
{
    type_register_static(&sifli_sf32lb52x_machine_typeinfo);
}

type_init(sifli_sf32lb52x_machine_register_types)
