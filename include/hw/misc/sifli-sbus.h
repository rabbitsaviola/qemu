/*
 * SiFli SBUS address alias
 *
 * Each MPI memory appears at a CBUS window starting at 0x1000_0000. The same
 * memory is reachable, by the CPU and by every bus master, through the SBUS
 * window 0x5000_0000 above it:
 *
 *   drivers/cmsis/sf32lb52x/register.h:
 *     #define HCPU_MPI_SBUS_ADDR(addr) \
 *       (HCPU_IS_MPI_CBUS_ADDR(addr) ? HCPU_MPI_CBUS_ADDR_2_SBUS_ADDR(addr) \
 *                                    : ((uint32_t)(addr)))
 *
 * The model puts that alias in the machine's address space rather than
 * translating in each device: a CPU read of either address returns the same
 * bytes, and a device model that reads guest memory -- DMA, EZIP, EPIC,
 * LCDC -- needs no translation at all.
 *
 * On 52x MPI1 is PSRAM on the acceptance board (CBUS 0x1000_0000, SBUS
 * 0x6000_0000); mpi1-psram=off turns it into a NOR ROM instead. The NOR SBUS
 * alias stops at 4 MB, the board's code partition and also where psram_data
 * starts (PSRAM + 0x400000), so it shadows only the unused prefix of the
 * PSRAM region. The MPI1 window itself is 32 MB.
 *
 * On 56x flash is on MPI3 (0x1400_0000, SBUS 0x6400_0000) and PSRAM is on
 * MPI1: SBUS 0x6000_0000, with only the 4 MB QSPI1 CBUS window at
 * 0x1000_0000. The SDK also defines SDMMC2_MEM_BASE as 0x6400_0000; that is
 * the SDMMC master's own address space, not the HCPU's.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef HW_MISC_SIFLI_SBUS_H
#define HW_MISC_SIFLI_SBUS_H

#include "qemu/osdep.h"

/* The distance from a CBUS MPI address to its SBUS alias. */
#define SIFLI_SBUS_OFFSET       0x50000000u

/*
 * How much of the 52x flash's SBUS side the alias covers: the board's code
 * partition, which is also where psram_data starts.
 */
#define SIFLI_SBUS_FLASH_ALIAS_SIZE 0x00400000u

#endif /* HW_MISC_SIFLI_SBUS_H */
