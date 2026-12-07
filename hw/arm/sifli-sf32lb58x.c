/*
 * SiFli SF32LB58x SoC machine (Cortex-M33)
 *
 * The same "register-level thin emulation" approach as the other series: get
 * the machine up so that the real ARM firmware built by the SiFli SDK runs on
 * it, with peripheral models added on demand.
 *
 * It is a separate machine rather than a parameterised one because the series
 * differ in ways a table cannot absorb -- see sf32lb58x.h for the memory map
 * and sf32lb58x-periph.c for the clock model. What is shared is everything
 * downstream of the SoC: the USART, DMA, I2C, GPIO, LCDC, EPIC, EZIP and
 * ramless models are the same devices, mapped at this series' addresses and,
 * where the registers moved, configured for this series' layout.
 *
 * Contract with the firmware:
 *   - The image lives in MPI4 NOR at flash-base, but the 58x ptab has it
 *     execute from PSRAM1: the vector table and every code address are at
 *     exec-base (0x6000_0000 by default), so init-svtor points there and a
 *     raw image is loaded there. This is the one series whose load address is
 *     not the flash address.
 *   - HPSYS RAM at 0x20000000 (2 MB), the LCPUs RAM at 0x203FC000 and its
 *     patch RAM at 0x204FA000.
 *   - Two 16 MB PSRAM regions, MPI1 and MPI2, each with a CBUS view.
 *   - Cortex-M33 with FPU (the firmware is built hard-float).
 *   - SysTick counts the LP domain's LPTIM / 2 clock, as on 56x.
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
#include "hw/core/cpu.h"
#include "hw/qdev-clock.h"
#include "hw/qdev-properties.h"
#include "hw/arm/boot.h"
#include "hw/arm/armv7m.h"
#include "hw/arm/machines-qom.h"
#include "hw/arm/sf32lb58x.h"
#include "hw/char/sifli-usart.h"
#include "hw/display/sifli-epic.h"
#include "hw/display/sifli-ezip.h"
#include "hw/display/sifli-lcdc.h"
#include "hw/display/sifli-ramless.h"
#include "hw/dma/sifli-dma.h"
#include "hw/i2c/sifli-i2c.h"
#include "hw/misc/armv7m_dwt.h"
#include "hw/misc/sifli-gpio.h"
#include "hw/misc/sifli-mailbox.h"
#include "hw/misc/sifli-regbank.h"
#include "hw/misc/sifli-sbus.h"
#include "system/system.h"
#include "system/address-spaces.h"
#include "qom/object.h"

#define TYPE_SIFLI_SF32LB58X_MACHINE MACHINE_TYPE_NAME("sf32lb58x")

struct Sifli58xMachineState {
    MachineState parent;

    ARMv7MState armv7m;
    ARMv7MState acpu;
    MemoryRegion acpu_ram;
    /*
     * A memory region can be a subregion of only one container, and each
     * ARMv7M puts its board memory into its own container. The ACPU therefore
     * gets an alias of the system memory rather than the region itself.
     */
    MemoryRegion acpu_sysmem;
    MemoryRegion flash;
    MemoryRegion flash_sbus;
    MemoryRegion sram;
    MemoryRegion itcm;
    MemoryRegion retm;
    MemoryRegion lpsys_ram;
    MemoryRegion lpsys_patch;
    MemoryRegion psram;
    MemoryRegion psram_cbus;
    MemoryRegion psram2;
    MemoryRegion psram2_cbus;

    Clock *sysclk;
    Clock *systickclk;

    /* Where the image runs; defaults to PSRAM1, where the ptab puts it. */
    uint32_t exec_base;

    /* Boot image window in MPI4; depends on the part number. */
    uint32_t flash_base;
    uint32_t flash_size;

    /* Off-chip PSRAM on MPI1; the MPI2 part is a board property too. */
    uint32_t psram_size;
    uint32_t psram2_size;

    char *ezip_tool;
};

OBJECT_DECLARE_SIMPLE_TYPE(Sifli58xMachineState, SIFLI_SF32LB58X_MACHINE)

static void sifli_machine_instance_init(Object *obj)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);

    /*
     * Defaults for the acceptance board, the one whose ptab puts its image in
     * MPI4 and its exec region at the start of PSRAM1. Overridable on the
     * command line, e.g. -M sf32lb58x,flash-base=0x1C000000
     */
    s->exec_base = SF32LB58X_PSRAM_BASE;
    s->flash_base = SF32LB58X_QSPI4_MEM_BASE;
    s->flash_size = SF32LB58X_FLASH_SIZE;
    s->psram_size = SF32LB58X_PSRAM_SIZE;
    s->psram2_size = SF32LB58X_PSRAM2_SIZE;
}

static void sifli_get_flash_base(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);
    uint32_t value = s->flash_base;

    visit_type_uint32(v, name, &value, errp);
}

/*
 * Flash may not overlap either PSRAM CBUS window, and its SBUS alias may not
 * overlap either PSRAM. Both are half-open. The alias is computed in 64 bits
 * first so a base that would wrap the 32-bit address space is rejected rather
 * than mapped where these tests never look.
 */
static bool sifli_flash_base_overlaps_psram(Sifli58xMachineState *s,
                                            uint32_t value)
{
    uint64_t alias = (uint64_t)value + SIFLI_SBUS_OFFSET;
    uint64_t end = (uint64_t)value + s->flash_size;

    if (alias > UINT32_MAX || end > UINT32_MAX) {
        return true;
    }

    return (value < SF32LB58X_QSPI1_MEM_BASE + SF32LB58X_QSPI1_WINDOW_SIZE &&
            end > SF32LB58X_QSPI1_MEM_BASE) ||
           (value < SF32LB58X_QSPI2_MEM_BASE + SF32LB58X_QSPI1_WINDOW_SIZE &&
            end > SF32LB58X_QSPI2_MEM_BASE) ||
           (alias < SF32LB58X_PSRAM_BASE + s->psram_size &&
            alias + s->flash_size > SF32LB58X_PSRAM_BASE) ||
           (alias < SF32LB58X_PSRAM2_BASE + s->psram2_size &&
            alias + s->flash_size > SF32LB58X_PSRAM2_BASE);
}

static void sifli_set_flash_base(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);
    uint32_t value;

    if (!visit_type_uint32(v, name, &value, errp)) {
        return;
    }

    /* Validated in sifli_sf32lb58x_init() once every size is final. */
    s->flash_base = value;
}

static void sifli_get_flash_size(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);
    uint32_t value = s->flash_size;

    visit_type_uint32(v, name, &value, errp);
}

static void sifli_set_flash_size(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);
    uint32_t value;

    if (!visit_type_uint32(v, name, &value, errp)) {
        return;
    }
    s->flash_size = value;
}

static void sifli_get_exec_base(Object *obj, Visitor *v, const char *name,
                                void *opaque, Error **errp)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);
    uint32_t value = s->exec_base;

    visit_type_uint32(v, name, &value, errp);
}

static void sifli_set_exec_base(Object *obj, Visitor *v, const char *name,
                                void *opaque, Error **errp)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);
    uint32_t value;

    if (!visit_type_uint32(v, name, &value, errp)) {
        return;
    }
    s->exec_base = value;
}

static void sifli_get_psram_size(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);
    uint32_t value = s->psram_size;

    visit_type_uint32(v, name, &value, errp);
}

static void sifli_set_psram_size(Object *obj, Visitor *v, const char *name,
                                 void *opaque, Error **errp)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);
    uint32_t value;

    if (!visit_type_uint32(v, name, &value, errp)) {
        return;
    }
    s->psram_size = value;
}

static void sifli_get_psram2_size(Object *obj, Visitor *v, const char *name,
                                  void *opaque, Error **errp)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);
    uint32_t value = s->psram2_size;

    visit_type_uint32(v, name, &value, errp);
}

static void sifli_set_psram2_size(Object *obj, Visitor *v, const char *name,
                                  void *opaque, Error **errp)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);
    uint32_t value;

    if (!visit_type_uint32(v, name, &value, errp)) {
        return;
    }
    s->psram2_size = value;
}

static char *sifli_get_ezip_tool(Object *obj, Error **errp)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);

    return g_strdup(s->ezip_tool);
}

static void sifli_set_ezip_tool(Object *obj, const char *value, Error **errp)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(obj);

    g_free(s->ezip_tool);
    s->ezip_tool = g_strdup(value);
}

/* HPSYS_RCC.RSTR2, from sf32lb58x-periph.c, and the ACPU hold bit in it. */
#define HPSYS_RCC_RSTR2_OFF     0x04
#define HPSYS_RCC_RSTR2_ACPU    (1u << 31)

/*
 * RSTR2.ACPU is the ACPU's reset and run control. Setting it holds the core
 * in reset; clearing it lets the core run from the vector table the image
 * put at RAM6. Both edges reset the core. The work runs on the ACPU's own
 * thread: with MTTCG the HCPU is the one taking this MMIO write, and CPU
 * state may only be changed from the target's thread.
 */
static void sifli58x_acpu_reset_work(CPUState *cpu, run_on_cpu_data data)
{
    /*
     * Reload SP and PC from the image's vector table. start-powered-off
     * leaves the core halted, which is the hold state; only the release
     * clears halted.
     */
    cpu_reset(cpu);
    cpu->halted = data.host_int != 0;
}

static void sifli58x_rcc_write_notify(void *opaque, uint32_t off,
                                      uint32_t old, uint32_t value)
{
    Sifli58xMachineState *s = opaque;
    bool was_held, now_held;
    CPUState *cpu;

    if (off != HPSYS_RCC_RSTR2_OFF) {
        return;
    }
    was_held = (old & HPSYS_RCC_RSTR2_ACPU) != 0;
    now_held = (value & HPSYS_RCC_RSTR2_ACPU) != 0;
    if (was_held == now_held) {
        return;
    }

    cpu = CPU(s->acpu.cpu);
    async_run_on_cpu(cpu, sifli58x_acpu_reset_work,
                     RUN_ON_CPU_HOST_INT(now_held));
}

static void sifli_sf32lb58x_init(MachineState *machine)
{
    Sifli58xMachineState *s = SIFLI_SF32LB58X_MACHINE(machine);
    MemoryRegion *sysmem = get_system_memory();
    DeviceState *armv7m;
    /* Indexed by SF32LB58X_DMA_*, so the USARTs can find their controller. */
    DeviceState *dmas[SF32LB58X_DMA_3 + 1] = { NULL };
    unsigned i;

    /*
     * -M properties may be applied in any order, and the default flash-base
     * only conflicts once the PSRAM sizes are final; decide on the finished
     * map.
     */
    if (sifli_flash_base_overlaps_psram(s, s->flash_base)) {
        error_report("flash-base 0x%08x overlaps a PSRAM mapping",
                     s->flash_base);
        exit(1);
    }

    /*
     * A raw image is loaded at exec-base, so that address has to be inside
     * PSRAM1. An ELF brings its own addresses, but its vectors still have to
     * be where init-svtor says, and on this board that is PSRAM1 too.
     */
    if (s->exec_base < SF32LB58X_PSRAM_BASE ||
        s->exec_base >= SF32LB58X_PSRAM_BASE + s->psram_size) {
        error_report("exec-base 0x%08x is outside the MPI1 PSRAM "
                     "(0x%08llx-0x%08llx)", s->exec_base,
                     (unsigned long long)SF32LB58X_PSRAM_BASE,
                     (unsigned long long)(SF32LB58X_PSRAM_BASE +
                                          s->psram_size - 1));
        exit(1);
    }

    /*
     * Clocks. The rate has to agree with what the RCC model makes the
     * firmware believe: see SF32LB58X_HXT48_FRQ.
     */
    s->sysclk = clock_new(OBJECT(machine), "SYSCLK");
    clock_set_hz(s->sysclk, SF32LB58X_HXT48_FRQ);

    /*
     * Memory.
     *
     * ROM semantics for the flash: on real silicon the boot QSPI window is
     * read-only XIP. Here the image is executed from PSRAM and the flash
     * window only has to exist so that firmware reading partitions finds zero
     * rather than an unmapped hole.
     *
     * RAM is sized to the part's real capacity rather than to the 4M declared
     * in the firmware's link.lds, so that running out of memory shows up the
     * same way it would on hardware.
     *
     * The RAM regions are separate because they are separated in the part:
     * HPSYS RAM0-5 are contiguous, but the LCPU's RAM sits at 0x203F_C000
     * and its patch RAM at 0x204F_A000 with a gap between them. The HCPU
     * firmware reads the patch RAM at boot, so leaving it unmapped would
     * fault rather than read zero.
     *
     * The owner is NULL on purpose: the migration-enabled variants of these
     * helpers call DEVICE(owner) to register RAM migration state, and a
     * MachineState is not a Device. hw/arm/mps2.c does the same.
     */
    memory_region_init_rom(&s->flash, NULL, "sifli.flash",
                           s->flash_size, &error_fatal);
    memory_region_add_subregion(sysmem, s->flash_base, &s->flash);

    memory_region_init_alias(&s->flash_sbus, NULL, "sifli.flash-sbus",
                             &s->flash, 0, s->flash_size);
    memory_region_add_subregion_overlap(sysmem,
                                        s->flash_base + SIFLI_SBUS_OFFSET,
                                        &s->flash_sbus, 1);

    memory_region_init_ram(&s->sram, NULL, "sifli.sram",
                           SF32LB58X_SRAM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB58X_SRAM_BASE, &s->sram);

    /*
     * RAM6-9, where the ACPU image runs. On a real board the bootloader
     * copies acpu.bin here from its flash partition; the test and acceptance
     * commands load the image directly instead (sf32lb58x-acpu-design.md).
     */
    memory_region_init_ram(&s->acpu_ram, NULL, "sifli.acpu-ram",
                           SF32LB58X_ACPU_RAM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB58X_ACPU_RAM_BASE,
                                &s->acpu_ram);

    /*
     * ITCM and RETM live below the RAM windows on this series, and the
     * linker puts its RAM-resident veneers in RETM. Startup copies them
     * from flash; without these regions the copies are dropped and every
     * call into a veneer executes zeroes.
     */
    memory_region_init_ram(&s->itcm, NULL, "sifli.itcm",
                           SF32LB58X_ITCM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB58X_ITCM_BASE, &s->itcm);

    memory_region_init_ram(&s->retm, NULL, "sifli.retm",
                           SF32LB58X_RETM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB58X_RETM_BASE, &s->retm);

    memory_region_init_ram(&s->lpsys_ram, NULL, "sifli.lpsys-ram",
                           SF32LB58X_LPSYS_RAM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB58X_LPSYS_RAM_BASE,
                                &s->lpsys_ram);

    memory_region_init_ram(&s->lpsys_patch, NULL, "sifli.lpsys-patch",
                           SF32LB58X_LPSYS_PATCH_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB58X_LPSYS_PATCH_BASE,
                                &s->lpsys_patch);

    /*
     * Both PSRAM parts are plain RAM here. Bringing them up is the MPI's
     * job and the HAL asks for that through registers the RCC/MPI banks
     * already answer; once the firmware believes they are up, what it does
     * with the memory is ordinary loads and stores.
     */
    memory_region_init_ram(&s->psram, NULL, "sifli.psram",
                           s->psram_size, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB58X_PSRAM_BASE, &s->psram);

    memory_region_init_alias(&s->psram_cbus, NULL, "sifli.psram-cbus",
                             &s->psram, 0,
                             MIN(s->psram_size,
                                 (uint32_t)SF32LB58X_QSPI1_WINDOW_SIZE));
    memory_region_add_subregion(sysmem, SF32LB58X_QSPI1_MEM_BASE,
                                &s->psram_cbus);

    memory_region_init_ram(&s->psram2, NULL, "sifli.psram2",
                           s->psram2_size, &error_fatal);
    memory_region_add_subregion(sysmem, SF32LB58X_PSRAM2_BASE, &s->psram2);

    memory_region_init_alias(&s->psram2_cbus, NULL, "sifli.psram2-cbus",
                             &s->psram2, 0,
                             MIN(s->psram2_size,
                                 (uint32_t)SF32LB58X_QSPI1_WINDOW_SIZE));
    memory_region_add_subregion(sysmem, SF32LB58X_QSPI2_MEM_BASE,
                                &s->psram2_cbus);

    /* CPU, NVIC and SysTick */
    object_initialize_child(OBJECT(s), "armv7m", &s->armv7m, TYPE_ARMV7M);
    armv7m = DEVICE(&s->armv7m);

    /*
     * Highest interrupt number in use is USART3_IRQn = 107, so at least 108
     * lines are needed. The NVIC limit is 496.
     */
    qdev_prop_set_uint32(armv7m, "num-irq", SF32LB58X_NUM_IRQ);

    /*
     * The firmware's CMSIS header sets __NVIC_PRIO_BITS = 3. Leaving the
     * ARMv8-M default of 8 in place breaks the BASEPRI comparison after
     * CMSIS priority shifting (FreeRTOS critical sections stop working).
     */
    qdev_prop_set_uint8(armv7m, "num-prio-bits", 3);

    qdev_prop_set_string(armv7m, "cpu-type", ARM_CPU_TYPE_NAME("cortex-m33"));

    /*
     * The vector table is at exec-base, not at the flash address: the image
     * is linked to run from PSRAM1 and is loaded there. Without this the CPU
     * would fetch vectors from 0x0.
     */
    qdev_prop_set_uint32(armv7m, "init-svtor", s->exec_base);
    qdev_prop_set_uint32(armv7m, "init-nsvtor", s->exec_base);

    qdev_connect_clock_in(armv7m, "cpuclk", s->sysclk);

    /*
     * SysTick's other clock source.
     *
     * As on 56x, the HP tick comes out of the LP domain as
     * HAL_LPTIM_GetFreq() / 2, and because nothing in the HAL writes
     * RCC_CSR.SEL_LPTIM it is a constant the machine can set once. It is
     * connected even though the board in the SDK does not currently select
     * it, because whether the firmware does is a compile-time choice
     * (BSP_PM_FREQ_SCALING) and the machine has to hold up either way.
     *
     * Leaving refclk unconnected is not neutral: armv7m.c only forwards it to
     * the systick when it has a source, and QEMU's systick forces CLKSOURCE to
     * 1 when it does not, so the guest's choice is overridden and the tick is
     * counted off the CPU clock instead.
     */
    s->systickclk = clock_new(OBJECT(machine), "SYSTICKCLK");
    clock_set_hz(s->systickclk, SF32LB58X_LPTIM_DIV2_FRQ);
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
     * The ACPU: a second Cortex-M33 with its own NVIC, SysTick and PPB,
     * sharing this machine's address space. Firmware holds it in reset
     * through HPSYS_RCC.RSTR2.ACPU and releases it when it has loaded the
     * image into RAM6; start-powered-off keeps it halted until then. The
     * vector table is the first word of that image, so both initial vector
     * addresses point at RAM6.
     */
    object_initialize_child(OBJECT(s), "acpu", &s->acpu, TYPE_ARMV7M);
    memory_region_init_alias(&s->acpu_sysmem, NULL, "sifli.acpu-sysmem",
                             sysmem, 0, UINT64_MAX);
    {
        DeviceState *acpu = DEVICE(&s->acpu);

        qdev_prop_set_uint32(acpu, "num-irq", SF32LB58X_NUM_IRQ);
        qdev_prop_set_uint8(acpu, "num-prio-bits", 3);
        qdev_prop_set_string(acpu, "cpu-type",
                             ARM_CPU_TYPE_NAME("cortex-m33"));
        qdev_prop_set_uint32(acpu, "init-svtor", SF32LB58X_ACPU_RAM_BASE);
        qdev_prop_set_uint32(acpu, "init-nsvtor", SF32LB58X_ACPU_RAM_BASE);
        qdev_prop_set_bit(acpu, "start-powered-off", true);
        qdev_connect_clock_in(acpu, "cpuclk", s->sysclk);
        qdev_connect_clock_in(acpu, "refclk", s->systickclk);
        object_property_set_link(OBJECT(&s->acpu), "memory",
                                 OBJECT(&s->acpu_sysmem), &error_abort);
        sysbus_realize(SYS_BUS_DEVICE(&s->acpu), &error_fatal);
    }

    /*
     * The ACPU runs the same HAL delay loops as the HCPU, so it needs the
     * same DWT counter in its own PPB. See the HCPU's block above.
     */
    {
        DeviceState *dwt = qdev_new(TYPE_ARMV7M_DWT);

        qdev_connect_clock_in(dwt, "clk", s->sysclk);
        object_property_add_child(OBJECT(machine), "acpu-dwt", OBJECT(dwt));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(dwt), &error_fatal);
        memory_region_add_subregion_overlap(&s->acpu.container,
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
     * table to use and where to live. The tables are in sf32lb58x-periph.c.
     */
    SifliRegBankState *aon = NULL, *pmuc = NULL, *hpsys_rcc = NULL;

    for (i = 0; i < sf32lb58x_num_reg_banks; i++) {
        const Sf32lb58xRegBank *b = &sf32lb58x_reg_banks[i];
        DeviceState *dev = qdev_new(TYPE_SIFLI_REGBANK);

        qdev_prop_set_string(dev, "bank", b->bank);

        /* Kept for the peer link just after the loop. */
        if (!strcmp(b->bank, "sf32lb58x.hpsys_aon")) {
            aon = SIFLI_REGBANK(dev);
        } else if (!strcmp(b->bank, "sf32lb58x.pmuc")) {
            pmuc = SIFLI_REGBANK(dev);
        } else if (!strcmp(b->bank, "sf32lb58x.hpsys_rcc")) {
            hpsys_rcc = SIFLI_REGBANK(dev);
        }

        /*
         * Every bank is offered the system clock; only the RCC has a hook
         * that drives it, retuning SysTick as the firmware walks the clock
         * tree. The others ignore it.
         *
         * The tick clock is offered too, although no 58x bank drives it: the
         * rate is a constant here (see sf32lb58x.h), so the value the machine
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
     * bank rather than in the AON one. See the comment above
     * sf32lb58x_gtimr_hz().
     */
    sifli_regbank_set_peer(aon, pmuc);

    /*
     * RSTR2.ACPU is how the firmware starts and stops the second core.
     * HAL_RCC_ResetACPU() sets it; HAL_RCC_ReleaseACPU() clears it after the
     * image is in place.
     */
    sifli_regbank_set_write_notify(hpsys_rcc, sifli58x_rcc_write_notify, s);

    /*
     * MAILBOX1: C4 carries ACPU-to-HCPU and C3 HCPU-to-ACPU; the model gives
     * each direction its own output, wired to the receiving core's line 78.
     */
    {
        DeviceState *mbox = qdev_new(TYPE_SIFLI_MAILBOX);

        object_property_add_child(OBJECT(machine), "mailbox1", OBJECT(mbox));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(mbox), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(mbox), 0, SF32LB58X_MAILBOX1_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(mbox), 0,
                           qdev_get_gpio_in(armv7m,
                                            SF32LB58X_IRQ_MAILBOX1));
        sysbus_connect_irq(SYS_BUS_DEVICE(mbox), 1,
                           qdev_get_gpio_in(DEVICE(&s->acpu),
                                            SF32LB58X_IRQ_MAILBOX1));
    }

    /*
     * All three DMA controllers, with all eight channels of each. DMAC1 and
     * DMAC2 are in HPSYS, DMAC3 in LPSYS; the LPSYS USARTs are wired to
     * DMAC3 below.
     */
    for (i = 0; i < sf32lb58x_num_dmas; i++) {
        const Sf32lb58xDma *d = &sf32lb58x_dmas[i];
        g_autofree char *name = g_strdup_printf("dmac%u", d->id);
        DeviceState *dev = qdev_new(TYPE_SIFLI_DMA);
        unsigned c;

        object_property_add_child(OBJECT(machine), name, OBJECT(dev));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(dev), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(dev), 0, d->base);

        for (c = 0; c < SF32LB58X_IRQ_DMA_NUM; c++) {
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
    for (i = 0; i < sf32lb58x_num_usarts; i++) {
        const Sf32lb58xUsart *u = &sf32lb58x_usarts[i];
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

        if (u->dma_ctrl != SF32LB58X_DMA_NONE) {
            qdev_connect_gpio_out_named(dev, "dma-rx", 0,
                                        qdev_get_gpio_in_named(
                                            dmas[u->dma_ctrl], "request",
                                            u->dma_rx_req));
        }
    }

    /*
     * GPIO1 only, as on the other series. It carries the pins a board's
     * reference firmware acts on -- panel and touch resets, interrupt lines
     * -- and its interrupt registers are the plain ones. GPIO2 is a different
     * block in the same shape and sits in the other window here; leaving it
     * unmodelled is what it has always been, and reads return zero.
     */
    {
        DeviceState *gpio = qdev_new(TYPE_SIFLI_GPIO);

        qdev_prop_set_uint32(gpio, "num-banks", 2);
        object_property_add_child(OBJECT(machine), "gpio1", OBJECT(gpio));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(gpio), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(gpio), 0, SF32LB58X_GPIO1_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(gpio), 0,
                           qdev_get_gpio_in(armv7m, SF32LB58X_IRQ_GPIO1));
    }

    /*
     * All seven I2C controllers. Like the USARTs they are built whether or
     * not anything is attached to them: firmware that finds no controller
     * fails earlier and less legibly than one that finds a controller with an
     * empty bus.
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
    for (i = 0; i < sf32lb58x_num_i2cs; i++) {
        const Sf32lb58xI2c *c = &sf32lb58x_i2cs[i];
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
         * This series has the 56x four-layer arrangement and 56x CFG layout
         * (three-bit FORMAT), with its own register offsets for the AHB
         * interface.
         */
        qdev_prop_set_string(epic, "variant", "58x");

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
        sysbus_mmio_map(SYS_BUS_DEVICE(epic), 0, SF32LB58X_EPIC_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(epic), 0,
                           qdev_get_gpio_in(armv7m, SF32LB58X_IRQ_EPIC));
        /*
         * The ACPU waits on the same end-of-frame for the render list it
         * submitted, so the second output goes to its NVIC. See the EPIC's
         * irq_acpu.
         */
        sysbus_connect_irq(SYS_BUS_DEVICE(epic), 1,
                           qdev_get_gpio_in(DEVICE(&s->acpu),
                                            SF32LB58X_IRQ_EPIC));

        sysbus_realize_and_unref(SYS_BUS_DEVICE(ezip), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(ezip), 0, SF32LB58X_EZIP1_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(ezip), 0,
                           qdev_get_gpio_in(armv7m, SF32LB58X_IRQ_EZIP));
        /*
         * A render list that uses the EZIP co-engine completes on the EZIP
         * interrupt, and in dual-core mode the ACPU is the one running that
         * list.
         */
        sysbus_connect_irq(SYS_BUS_DEVICE(ezip), 1,
                           qdev_get_gpio_in(DEVICE(&s->acpu),
                                            SF32LB58X_IRQ_EZIP));
    }

    /*
     * The LCD controller. Its panel is not built here: a panel is a part of
     * the board rather than of the SoC, so it is whatever "-device
     * sifli-lcd-panel" the user passed, and it attaches itself to this
     * device's QSPI bus when it realizes.
     */
    {
        DeviceState *lcdc = qdev_new(TYPE_SIFLI_LCDC);
        DeviceState *ramless;

        /* 58x keeps the 52x layout; name it rather than rely on the default. */
        qdev_prop_set_string(lcdc, "variant", "58x");
        object_property_add_child(OBJECT(machine), "lcdc", OBJECT(lcdc));
        sysbus_realize_and_unref(SYS_BUS_DEVICE(lcdc), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(lcdc), 0, SF32LB58X_LCDC1_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(lcdc), 0,
                           qdev_get_gpio_in(armv7m, SF32LB58X_IRQ_LCDC1));

        /*
         * 58x RGB panels are ramless, as on 56x: PTC1 refills SRAM line
         * buffers from the PSRAM framebuffer through EXTDMA, and the HAL
         * completes a draw from the PTC interrupt.
         */
        ramless = qdev_new(TYPE_SIFLI_RAMLESS);
        object_property_set_link(OBJECT(ramless), "lcdc", OBJECT(lcdc),
                                 &error_abort);
        sysbus_realize_and_unref(SYS_BUS_DEVICE(ramless), &error_fatal);
        sysbus_mmio_map(SYS_BUS_DEVICE(ramless), 0, SF32LB58X_PTC1_BASE);
        sysbus_mmio_map(SYS_BUS_DEVICE(ramless), 1, SF32LB58X_EXTDMA_BASE);
        sysbus_connect_irq(SYS_BUS_DEVICE(ramless), 0,
                           qdev_get_gpio_in(armv7m, SF32LB58X_IRQ_PTC1));
        sysbus_connect_irq(SYS_BUS_DEVICE(ramless), 1,
                           qdev_get_gpio_in(armv7m, SF32LB58X_IRQ_EXTDMA));

        sifli_lcdc_set_size(SIFLI_LCDC(lcdc), 1024, 600);
    }

    /*
     * Anything the firmware touches beyond this reads back as zero, because
     * mc->ignore_memory_transaction_failures is set. To find out what is
     * still missing, add create_unimplemented_device("sifli.<name>", base,
     * size) (needs hw/misc/unimp.h) and run with -d guest_errors.
     */

    /*
     * Load the firmware at its execution address.
     *
     * This also registers the CPU's system reset handler; every M-profile
     * board must call it (see the comment in hw/arm/armv7m.c). A raw image
     * lands at exec-base; an ELF at its own link addresses, which the SDK
     * derives from the ptab's exec region and is therefore the same place.
     * The cap is the PSRAM, not the flash window, because that is where the
     * image runs.
     */
    armv7m_load_kernel(s->armv7m.cpu, machine->kernel_filename,
                       s->exec_base, s->psram_size);

    /*
     * The ACPU has no kernel to load here -- the bootloader (or, in tests,
     * -device loader) puts its image in RAM6 -- but this call is also what
     * registers an M-profile CPU's system reset handler; passing NULL only
     * registers it. See the comment in hw/arm/armv7m.c.
     */
    armv7m_load_kernel(s->acpu.cpu, NULL, SF32LB58X_ACPU_RAM_BASE,
                       SF32LB58X_ACPU_RAM_SIZE);
}

static void sifli_sf32lb58x_class_init(ObjectClass *oc, const void *data)
{
    MachineClass *mc = MACHINE_CLASS(oc);
    static const char * const valid_cpu_types[] = {
        ARM_CPU_TYPE_NAME("cortex-m33"),
        NULL
    };

    mc->desc = "SiFli SF32LB58x (Cortex-M33)";
    mc->init = sifli_sf32lb58x_init;
    mc->default_cpu_type = ARM_CPU_TYPE_NAME("cortex-m33");
    mc->valid_cpu_types = valid_cpu_types;
    /*
     * HCPU and ACPU. TCG sizes its per-CPU context table from the default
     * CPU count, so this has to be 2 as well as max_cpus; min_cpus rejects
     * -smp 1, which would leave the ACPU without a TCG context.
     */
    mc->default_cpus = 2;
    mc->min_cpus = 2;
    mc->max_cpus = 2;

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
        "Base address of the boot image window in MPI4 NOR "
        "(the image executes from exec-base, not from here)");

    object_class_property_add(oc, "flash-size", "uint32",
                              sifli_get_flash_size, sifli_set_flash_size,
                              NULL, NULL);
    object_class_property_set_description(oc, "flash-size",
        "Size of the MPI4 flash window in bytes");

    object_class_property_add(oc, "exec-base", "uint32",
                              sifli_get_exec_base, sifli_set_exec_base,
                              NULL, NULL);
    object_class_property_set_description(oc, "exec-base",
        "Address the image executes from, and where a raw image is loaded; "
        "the ptab's exec region is PSRAM1 at 0x60000000");

    object_class_property_add(oc, "psram-size", "uint32",
                              sifli_get_psram_size, sifli_set_psram_size,
                              NULL, NULL);
    object_class_property_set_description(oc, "psram-size",
        "Size of the MPI1 PSRAM in bytes (board property)");

    object_class_property_add(oc, "psram2-size", "uint32",
                              sifli_get_psram2_size, sifli_set_psram2_size,
                              NULL, NULL);
    object_class_property_set_description(oc, "psram2-size",
        "Size of the MPI2 PSRAM in bytes (board property)");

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

static const TypeInfo sifli_sf32lb58x_machine_typeinfo = {
    .name          = TYPE_SIFLI_SF32LB58X_MACHINE,
    .parent        = TYPE_MACHINE,
    .instance_size = sizeof(Sifli58xMachineState),
    .instance_init = sifli_machine_instance_init,
    .class_init    = sifli_sf32lb58x_class_init,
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

static void sifli_sf32lb58x_machine_register_types(void)
{
    type_register_static(&sifli_sf32lb58x_machine_typeinfo);
}

type_init(sifli_sf32lb58x_machine_register_types)
