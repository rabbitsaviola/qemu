/*
 * SiFli SF32LB56x SoC machine (Cortex-M33)
 *
 * The same "register-level thin emulation" approach as sf32lb52x: get the
 * machine up so that the real ARM firmware built by the SiFli SDK runs on it,
 * with peripheral models added on demand.
 *
 * It is a separate machine rather than a parameterised one because the two
 * series differ in ways a table cannot absorb -- see sf32lb56x.h for the
 * address swap and sf32lb56x-periph.c for the clock model. What is shared is
 * everything downstream of the SoC: the USART, DMA, I2C, GPIO, LCDC, EPIC and
 * EZIP models are the same devices, mapped at this series' addresses.
 *
 * Contract with the firmware:
 *   - Code region holds the vector table at its start; CPU init-svtor points
 *     at it. The base address is part-number dependent, so it is a machine
 *     property rather than a constant.
 *   - HPSYS RAM at 0x20000000, the LCPU's at 0x203FC000 and 0x20400000.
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
#include "hw/arm/sf32lb56x.h"
#include "hw/char/sifli-usart.h"
#include "hw/display/sifli-epic.h"
#include "hw/display/sifli-ezip.h"
#include "hw/display/sifli-lcdc.h"
#include "hw/display/sifli-ramless.h"
#include "hw/misc/sifli-aes.h"
#include "hw/dma/sifli-dma.h"
#include "hw/i2c/sifli-i2c.h"
#include "hw/misc/armv7m_dwt.h"
#include "hw/misc/sifli-gpio.h"
#include "hw/misc/sifli-regbank.h"
#include "hw/misc/sifli-sbus.h"
#include "system/system.h"
#include "system/address-spaces.h"
#include "qom/object.h"

#define TYPE_SIFLI_SF32LB56X_MACHINE MACHINE_TYPE_NAME("sf32lb56x")

struct Sifli56xMachineState {
    MachineState parent;

    ARMv7MState armv7m;
    MemoryRegion flash;
    MemoryRegion flash_sbus;
    MemoryRegion sram;
    MemoryRegion lpsys_ram;
    MemoryRegion lpsys_sram;
    MemoryRegion psram;
    MemoryRegion psram_cbus;

    Clock *sysclk;

    /*
     * SysTick's other clock source. On 52x this is the divided HP tick clock
     * the RCC publishes; here it is the LP domain's LPTIM clock, which the
     * firmware only selects when it is built with BSP_PM_FREQ_SCALING. Either
     * way it has to be connected -- see the comment where it is wired.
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

OBJECT_DECLARE_SIMPLE_TYPE(Sifli56xMachineState, SIFLI_SF32LB56X_MACHINE)

static void sifli_machine_instance_init(Object *obj)
{
    Sifli56xMachineState *s = SIFLI_SF32LB56X_MACHINE(obj);

    /*
     * Defaults for the acceptance board, the one whose ptab.yaml puts its code
     * partition at the start of MPI3. Overridable on the command line, e.g.
     * -M sf32lb56x,flash-base=0x1C000000
     */
    s->flash_base = SF32LB56X_QSPI3_MEM_BASE;
    s->flash_size = SF32LB56X_FLASH_SIZE;
    s->psram_size = SF32LB56X_PSRAM_SIZE;
}

static void sifli_get_flash_base(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli56xMachineState *s = SIFLI_SF32LB56X_MACHINE(obj);
    uint32_t value = s->flash_base;

    visit_type_uint32(v, name, &value, errp);
}

/*
 * A flash image overlaps PSRAM when its CBUS range reaches into the PSRAM
 * CBUS window, or when its SBUS alias reaches into the PSRAM SBUS view. The
 * lower test keeps a flash whose tail crosses 0x1000_0000 from being
 * accepted; the upper one covers a base whose own alias starts inside
 * PSRAM. Both endpoints are exclusive. The lower bound is written as a sum
 * so a flash-size above 0x1000_0000 cannot wrap a subtracted bound; a base
 * whose SBUS alias would wrap the 32-bit address space is rejected too.
 */
static bool sifli_flash_base_overlaps_psram(Sifli56xMachineState *s,
                                            uint32_t value)
{
    uint64_t upper = (uint64_t)SF32LB56X_QSPI1_MEM_BASE + s->psram_size;
    uint64_t alias = (uint64_t)value + SIFLI_SBUS_OFFSET;

    /*
     * The machine adds the alias offset with 32-bit arithmetic, so a base
     * that wraps it would map the alias where the tests below never look.
     */
    if (alias > UINT32_MAX) {
        return true;
    }

    return (uint64_t)value + s->flash_size > SF32LB56X_QSPI1_MEM_BASE &&
           value < upper;
}

static void sifli_set_flash_base(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli56xMachineState *s = SIFLI_SF32LB56X_MACHINE(obj);
    uint32_t value;

    if (!visit_type_uint32(v, name, &value, errp)) {
        return;
    }

    /* Validated in sifli_sf32lb56x_init() once every size is final. */
    s->flash_base = value;
}

static void sifli_get_flash_size(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli56xMachineState *s = SIFLI_SF32LB56X_MACHINE(obj);
    uint32_t value = s->flash_size;

    visit_type_uint32(v, name, &value, errp);
}

static void sifli_set_flash_size(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli56xMachineState *s = SIFLI_SF32LB56X_MACHINE(obj);
    uint32_t value;

    if (!visit_type_uint32(v, name, &value, errp)) {
        return;
    }
    s->flash_size = value;
}

static void sifli_get_psram_size(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli56xMachineState *s = SIFLI_SF32LB56X_MACHINE(obj);
    uint32_t value = s->psram_size;

    visit_type_uint32(v, name, &value, errp);
}

static void sifli_set_psram_size(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli56xMachineState *s = SIFLI_SF32LB56X_MACHINE(obj);
    uint32_t value;

    if (!visit_type_uint32(v, name, &value, errp)) {
        return;
    }
    s->psram_size = value;
}

static char *sifli_get_ezip_tool(Object *obj, Error **errp)
{
    Sifli56xMachineState *s = SIFLI_SF32LB56X_MACHINE(obj);

    return g_strdup(s->ezip_tool);
}

static void sifli_set_ezip_tool(Object *obj, const char *value, Error **errp)
{
    Sifli56xMachineState *s = SIFLI_SF32LB56X_MACHINE(obj);

    g_free(s->ezip_tool);
    s->ezip_tool = g_strdup(value);
}

static void sifli_sf32lb56x_init(MachineState *machine)
{
    Sifli56xMachineState *s = SIFLI_SF32LB56X_MACHINE(machine);
    MemoryRegion *sysmem = get_system_memory();
    DeviceState *armv7m;
    /* Indexed by SF32LB56X_DMA_*, so the USARTs can find their controller. */
    DeviceState *dmas[SF32LB56X_DMA_2 + 1] = { NULL };
    unsigned i;

    /*
     * -M properties may be applied in any order, and the default flash-base
     * only conflicts once psram-size is final; decide on the finished map.
     */
    if (sifli_flash_base_overlaps_psram(s, s->flash_base)) {
        error_report("flash-base 0x%08x overlaps the MPI1 PSRAM mapping",
                     s->flash_base);
        exit(1);
    }

    /*
     * Clocks. The rate has to agree with what the RCC model makes the
     * firmware believe: see SF32LB56X_HXT48_FRQ.
     */
    s->sysclk = clock_new(OBJECT(machine), "SYSCLK");
    clock_set_hz(s->sysclk, SF32LB56X_HXT48_FRQ);

    /*
     * Memory.
     *
     * ROM semantics: on real silicon the boot QSPI window is read-only XIP.
     * RAM is sized to the part's real capacity rather than to the 4M declared
     * in the firmware's link.lds, so that running out of memory shows up the
     * same way it would on hardware.
     *
     * The three RAM regions are separate because they are separated in the
     * part: HPSYS RAM0-3 are contiguous and get one region, but the LCPU's RAM
     * and SRAM are down at 0x203FC000 and 0x20400000 with a gap above them.
     * The firmware reads the patch RAM at boot, so leaving these unmapped
     * would fault rather than read zero.
     *
     * The owner is NULL on purpose: the migration-enabled variants of these
     * helpers call DEVICE(owner) to register RAM migration state, and a
     * MachineState is not a Device. hw/arm/mps2.c does the same.
     */
    memory_region_init_rom(&s->flash, NULL, "sifli.flash",
                           s->flash_size, &error_fatal);
    memory_region_add_subregion(sysmem, s->flash_base, &s->flash);

    memory_region_init_ram(&s->sram, NULL, "sifli.sram",
                           SF32LB56X_SRAM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB56X_SRAM_BASE, &s->sram);

    memory_region_init_ram(&s->lpsys_ram, NULL, "sifli.lpsys-ram",
                           SF32LB56X_LPSYS_RAM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB56X_LPSYS_RAM_BASE,
                                &s->lpsys_ram);

    memory_region_init_ram(&s->lpsys_sram, NULL, "sifli.lpsys-sram",
                           SF32LB56X_LPSYS_SRAM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB56X_LPSYS_SRAM_BASE,
                                &s->lpsys_sram);

    /*
     * PSRAM is plain RAM here. Bringing it up is the MPI's job -- read
     * latency, write latency, the QSPI mode -- and the HAL asks for that
     * through registers the RCC/MPI banks already answer; once the firmware
     * believes it is up, what it does with the memory is ordinary loads and
     * stores.
     */
    memory_region_init_ram(&s->psram, NULL, "sifli.psram",
                           s->psram_size, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB56X_PSRAM_BASE, &s->psram);

    /*
     * PSRAM is on MPI1: the CBUS window 0x1000_0000 and the SBUS view
     * 0x6000_0000 reach the same RAM. The MPI1 window is 4 MB, so only that
     * much of the PSRAM has a CBUS view; the rest is SBUS-only.
     */
    memory_region_init_alias(&s->psram_cbus, NULL, "sifli.psram-cbus",
                             &s->psram, 0,
                             MIN(s->psram_size,
                                 (uint32_t)SF32LB56X_QSPI1_WINDOW_SIZE));
    memory_region_add_subregion(sysmem, SF32LB56X_QSPI1_MEM_BASE,
                                &s->psram_cbus);

    /*
     * The SBUS alias of the same flash: the CPU and every bus master read
     * the same bytes through either address. Flash is on MPI3 at
     * 0x1400_0000, so the alias at 0x6400_0000 is clear of the PSRAM at
     * 0x6000_0000. The setter rejects a flash-base whose SBUS alias would
     * land on the PSRAM instead of silently letting one region win.
     */
    memory_region_init_alias(&s->flash_sbus, NULL, "sifli.flash-sbus",
                             &s->flash, 0, s->flash_size);
    memory_region_add_subregion_overlap(sysmem,
                                        s->flash_base + SIFLI_SBUS_OFFSET,
                                        &s->flash_sbus, 1);

    /* CPU, NVIC and SysTick */
    object_initialize_child(OBJECT(s), "armv7m", &s->armv7m, TYPE_ARMV7M);
    armv7m = DEVICE(&s->armv7m);

    /*
     * Highest interrupt number in use is FACC1_IRQn = 98, so at least 99
     * lines are needed. The NVIC limit is 496.
     */
    qdev_prop_set_uint32(armv7m, "num-irq", SF32LB56X_NUM_IRQ);

    /*
     * The firmware's CMSIS header sets __NVIC_PRIO_BITS = 3. Leaving the
     * ARMv8-M default of 8 in place breaks the BASEPRI comparison after
     * CMSIS priority shifting (FreeRTOS critical sections stop working).
     */
    qdev_prop_set_uint8(armv7m, "num-prio-bits", 3);

    qdev_prop_set_string(armv7m, "cpu-type", ARM_CPU_TYPE_NAME("cortex-m33"));

    /*
     * The firmware's vector table sits at the start of the code region
     * (link.lds places it at the top of the code partition). Without this the
     * CPU would fetch vectors from 0x0.
     */
    qdev_prop_set_uint32(armv7m, "init-svtor", s->flash_base);
    qdev_prop_set_uint32(armv7m, "init-nsvtor", s->flash_base);

    qdev_connect_clock_in(armv7m, "cpuclk", s->sysclk);

    /*
     * SysTick's other clock source.
     *
     * On 52x this is the HP tick clock, the one the firmware programs through
     * CSR.SEL_TICK and CFGR.TICKDIV. Neither register exists on this series:
     * the HP tick here comes out of the LP domain as HAL_LPTIM_GetFreq() / 2,
     * and because nothing in the HAL writes RCC_CSR.SEL_LPTIM it is a constant
     * the machine can set once. It is connected even though the board in the
     * SDK does not currently select it, because whether the firmware does is a
     * compile-time choice (BSP_PM_FREQ_SCALING) and the machine has to hold up
     * either way.
     *
     * Leaving refclk unconnected is not neutral: armv7m.c only forwards it to
     * the systick when it has a source, and QEMU's systick forces CLKSOURCE to
     * 1 when it does not, so the guest's choice is overridden and the tick is
     * counted off the CPU clock instead. On 52x every rt_thread_mdelay() in
     * the firmware then returned about 25x early -- the frame loop came round
     * every 0.13 s instead of the 3 s it asks for. A firmware built here with
     * BSP_PM_FREQ_SCALING would reproduce exactly that.
     */
    s->systickclk = clock_new(OBJECT(machine), "SYSTICKCLK");
    clock_set_hz(s->systickclk, SF32LB56X_LPTIM_DIV2_FRQ);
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
     * The configuration blocks -- RCC, AON, PMUC, RTC -- carry no behaviour,
     * so they are table-driven: one sifli-regbank device per block, told which
     * table to use and where to live. The tables are in sf32lb56x-periph.c.
     */
    SifliRegBankState *aon = NULL, *pmuc = NULL;

    for (i = 0; i < sf32lb56x_num_reg_banks; i++) {
        const Sf32lb56xRegBank *b = &sf32lb56x_reg_banks[i];
        DeviceState *dev = qdev_new(TYPE_SIFLI_REGBANK);

        qdev_prop_set_string(dev, "bank", b->bank);

        /* Kept for the peer link just after the loop. */
        if (!strcmp(b->bank, "sf32lb56x.hpsys_aon")) {
            aon = SIFLI_REGBANK(dev);
        } else if (!strcmp(b->bank, "sf32lb56x.pmuc")) {
            pmuc = SIFLI_REGBANK(dev);
        }

        /*
         * Every bank is offered the system clock; only the RCC has a hook
         * that drives it, retuning SysTick as the firmware walks the clock
         * tree. The others ignore it.
         *
         * The tick clock is offered too, although no 56x bank drives it: the
         * rate is a constant here (see sf32lb56x.h), so the value the machine
         * set above is the one that reaches SysTick.
         */
        sifli_regbank_set_clock(SIFLI_REGBANK(dev), s->sysclk);
        sifli_regbank_set_tick_clock(SIFLI_REGBANK(dev), s->systickclk);

        object_property_add_child(OBJECT(machine), b->bank, OBJECT(dev));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(dev), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(dev), 0, b->base);
    }

    /*
     * The AON's GTIMR counts whichever low-power clock the PMUC selected, so
     * its read hook has to see PMUC.CR.SEL_LPCLK -- a register in the PMUC
     * bank rather than in the AON one. On 52x the same bit lives in the RTC,
     * which is why that machine links aon to rtc and this one to pmuc. See
     * the comment above sf32lb56x_gtimr_hz().
     */
    sifli_regbank_set_peer(aon, pmuc);

    /*
     * Both DMA controllers, with all eight channels of each.
     *
     * The requests they serve are wired up by the peripherals below, not
     * here: a controller only knows a request by its number, so it is the
     * source, which knows which number it was given, that has to say so.
     */
    for (i = 0; i < sf32lb56x_num_dmas; i++) {
        const Sf32lb56xDma *d = &sf32lb56x_dmas[i];
        g_autofree char *name = g_strdup_printf("dmac%u", d->id);
        DeviceState *dev = qdev_new(TYPE_SIFLI_DMA);
        unsigned c;

        object_property_add_child(OBJECT(machine), name, OBJECT(dev));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(dev), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(dev), 0, d->base);

        for (c = 0; c < SF32LB56X_IRQ_DMA_NUM; c++) {
            sysbus_connect_irq(SYS_BUS_DEVICE(dev), c,
                               qdev_get_gpio_in(armv7m, d->irq + c));
        }

        dmas[d->id] = dev;
    }

    /*
     * All six USARTs exist so that firmware probing them finds something.
     * Only the first is given a backend: it is the one a board wires to the
     * console, and the one "-serial" reaches through serial_hd(0).
     *
     * The receiver of each is wired to its DMA request, which is what a
     * board's dma_config.h does on hardware. Nothing here depends on that
     * request being served: a USART whose controller is absent simply never
     * sees RDR read, which is also what happens when firmware leaves DMA
     * receive switched off.
     */
    for (i = 0; i < sf32lb56x_num_usarts; i++) {
        const Sf32lb56xUsart *u = &sf32lb56x_usarts[i];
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

        if (u->dma_ctrl != SF32LB56X_DMA_NONE) {
            qdev_connect_gpio_out_named(dev, "dma-rx", 0,
                                        qdev_get_gpio_in_named(
                                            dmas[u->dma_ctrl], "request",
                                            u->dma_rx_req));
        }
    }

    /*
     * GPIO1 only, as on 52x. It carries the pins a board's reference firmware
     * acts on -- panel and touch resets, interrupt lines -- and its interrupt
     * registers are the plain ones. GPIO2 is a different block in the same
     * shape and sits in the other window here; leaving it unmodelled is what
     * it has always been, and reads return zero.
     */
    {
        DeviceState *gpio = qdev_new(TYPE_SIFLI_GPIO);

        qdev_prop_set_uint32(gpio, "num-banks", 2);
        object_property_add_child(OBJECT(machine), "gpio1", OBJECT(gpio));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(gpio), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(gpio), 0, SF32LB56X_GPIO1_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(gpio), 0,
                           qdev_get_gpio_in(armv7m, SF32LB56X_IRQ_GPIO1));
    }

    /*
     * All four I2C controllers. Like the USARTs they are built whether or not
     * anything is attached to them: firmware that finds no controller fails
     * earlier and less legibly than one that finds a controller with an empty
     * bus.
     *
     * The slaves are not built here. A panel's touch controller is a part of
     * the board, not of the SoC, so it arrives as its own -device and hangs
     * itself on whichever controller's bus it is told to:
     *
     *   -device ft6146,bus=i2c1,irqchip=gpio1,irq-pin=31
     *
     * Each controller's bus is named after it so that "bus=" can say which
     * one.
     */
    for (i = 0; i < sf32lb56x_num_i2cs; i++) {
        const Sf32lb56xI2c *c = &sf32lb56x_i2cs[i];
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
     * EPIC driver only memsets its handle in an INIT_PRE_APP_EXPORT hook, and
     * the EZIP driver does not run at all until LVGL opens the GPU -- so they
     * exist here for the sake of firmware that goes on to use them.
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
         * which one this SoC has. 56x has L1 and L2 between L0 and VL, and a
         * three-bit FORMAT, so getting this wrong is not cosmetic.
         */
        qdev_prop_set_string(epic, "variant", "56x");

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
        sysbus_mmio_map(SYS_BUS_DEVICE(epic), 0, SF32LB56X_EPIC_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(epic), 0,
                           qdev_get_gpio_in(armv7m, SF32LB56X_IRQ_EPIC));

        sysbus_realize_and_unref(SYS_BUS_DEVICE(ezip), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(ezip), 0, SF32LB56X_EZIP1_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(ezip), 0,
                           qdev_get_gpio_in(armv7m, SF32LB56X_IRQ_EZIP));
    }

    /*
     * The 1024-wide DPI_AUX mode owns EXTDMA on this series: drv_lcd_fb.c
     * clears use_extdma when LCD_HOR_RES_MAX (1024) exceeds
     * LCDC_DPI_MAX_WIDTH (512), so a continuous framebuffer flush is copied
     * with the AES block's bypass mode instead. The flush completion the
     * LVGL driver waits for therefore arrives through AES_IRQn, not through
     * a DMA channel.
     */
    {
        DeviceState *aes = qdev_new(TYPE_SIFLI_AES);

        object_property_add_child(OBJECT(machine), "aes", OBJECT(aes));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(aes), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(aes), 0, SF32LB56X_AES_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(aes), 0,
                           qdev_get_gpio_in(armv7m, SF32LB56X_IRQ_AES));
    }

    /*
     * The LCD controller. Its panel is not built here: a panel is a part of
     * the board rather than of the SoC, so it is whatever "-device
     * sifli-lcd-panel" the user passed, and it attaches itself to this
     * device's QSPI bus when it realizes. Without one the controller still
     * runs and still draws, sized from the layer's own rectangle, but the
     * panel ID read comes back zero and the firmware will not recognise the
     * screen.
     */
    {
        DeviceState *lcdc = qdev_new(TYPE_SIFLI_LCDC);
        DeviceState *ramless;

        /* Names the DECOMP block this series has; the register map is 52x's. */
        qdev_prop_set_string(lcdc, "variant", "56x");
        object_property_add_child(OBJECT(machine), "lcdc", OBJECT(lcdc));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(lcdc), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(lcdc), 0, SF32LB56X_LCDC1_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(lcdc), 0,
                           qdev_get_gpio_in(armv7m, SF32LB56X_IRQ_LCDC1));

        /*
         * 56x RGB panels are ramless: PTC1 refills SRAM line buffers from the
         * PSRAM framebuffer through EXTDMA, and the HAL completes a draw from
         * the PTC interrupt. Both blocks belong to that one frame path here.
         */
        ramless = qdev_new(TYPE_SIFLI_RAMLESS);
        object_property_set_link(OBJECT(ramless), "lcdc", OBJECT(lcdc),
                                 &error_abort);
        sysbus_realize_and_unref(SYS_BUS_DEVICE(ramless), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(ramless), 0, SF32LB56X_PTC1_BASE);
        sysbus_mmio_map(SYS_BUS_DEVICE(ramless), 1, SF32LB56X_EXTDMA_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(ramless), 0,
                           qdev_get_gpio_in(armv7m, SF32LB56X_IRQ_PTC1));
        sysbus_connect_irq(SYS_BUS_DEVICE(ramless), 1,
                           qdev_get_gpio_in(armv7m, SF32LB56X_IRQ_EXTDMA));

        sifli_lcdc_set_size(SIFLI_LCDC(lcdc), 1024, 600);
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
     */
    armv7m_load_kernel(s->armv7m.cpu, machine->kernel_filename,
                       s->flash_base, s->flash_size);
}

static void sifli_sf32lb56x_class_init(ObjectClass *oc, const void *data)
{
    MachineClass *mc = MACHINE_CLASS(oc);
    static const char * const valid_cpu_types[] = {
        ARM_CPU_TYPE_NAME("cortex-m33"),
        NULL
    };

    mc->desc = "SiFli SF32LB56x (Cortex-M33)";
    mc->init = sifli_sf32lb56x_init;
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
        "Base address of the boot QSPI flash XIP window "
        "(MPI1 holds PSRAM, not flash)");

    object_class_property_add(oc, "flash-size", "uint32",
                              sifli_get_flash_size, sifli_set_flash_size,
                              NULL, NULL);
    object_class_property_set_description(oc, "flash-size",
        "Size of the boot QSPI flash XIP window in bytes");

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

static const TypeInfo sifli_sf32lb56x_machine_typeinfo = {
    .name          = TYPE_SIFLI_SF32LB56X_MACHINE,
    .parent        = TYPE_MACHINE,
    .instance_size = sizeof(Sifli56xMachineState),
    .instance_init = sifli_machine_instance_init,
    .class_init    = sifli_sf32lb56x_class_init,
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

static void sifli_sf32lb56x_machine_register_types(void)
{
    type_register_static(&sifli_sf32lb56x_machine_typeinfo);
}

type_init(sifli_sf32lb56x_machine_register_types)
