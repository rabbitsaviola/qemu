# machine and device usage

The full property set and defaults are authoritative from
`-M <machine>,help` / `-device <device>,help` (`ft6146`'s `address` is the
exception, see below); this document only lists common combinations and board
wiring. Addresses, IRQs and register semantics are in `DESIGN.md`.

## Quick start

First prepare a working binary, referred to below as `$QEMU`:

```bash
QEMU=~/build-sifli/qemu-system-arm     # change to your local build
```

52x (QSPI panel, board `sf32lb52-lcd_a128r16`; build the firmware as described
in `build-and-verify.md`):

```bash
$QEMU -M sf32lb52x -device sifli-lcd-panel \
    -serial stdio -display sdl \
    -kernel <SDK>/example/rt_driver/project/build_sf32lb52-lcd_a128r16_hcpu/main.elf
```

56x (ramless DPI, board `sf32lb56-lcd_n16r12n1`):

```bash
$QEMU -M sf32lb56x -serial stdio -display sdl \
    -kernel <SDK>/example/hal/epic/project/build_sf32lb56-lcd_n16r12n1_hcpu/main.elf
```

56x's DPI panel has no GRAM; LCDC/EPIC/ramless are wired inside the machine, the
resolution is built in as 1024×600, and no `-device` is needed.

57x (QSPI panel, board `sf32lb57-dpi-hdk_n16r8_qspi`):

```bash
$QEMU -M sf32lb57x -device sifli-lcd-panel -serial stdio -display sdl \
    -kernel <SDK>/example/hal/epic/project/build_sf32lb57-dpi-hdk_n16r8_qspi_hcpu/main.elf
```

58x (QSPI panel, board `sf32lb58-lcd_n16r32n1_qspi`):

```bash
$QEMU -M sf32lb58x -device sifli-lcd-panel -serial stdio -display sdl \
    -kernel <SDK>/example/hal/epic/project/build_sf32lb58-lcd_n16r32n1_qspi_hcpu/main.elf
```

58x's image is in MPI4 NOR and executes from PSRAM1, so `flash-base` and
`exec-base` are two properties; the defaults are this board's ptab.

57x e-paper (board `sf32lb57-dpi-hdk_n16r8_epd`): there is no QSPI panel device;
the firmware switches the interface to EPD, the ID is a driver constant, and the
size comes from TCON, so the command line only needs the machine.

```bash
$QEMU -M sf32lb57x -serial stdio -display sdl \
    -kernel <SDK>/example/hal/epic/project/build_sf32lb57-dpi-hdk_n16r8_epd_hcpu/main.elf
```

58x DSI panel (board `sf32lb58-lcd_n16r32n1_dsi`): the panel is on the DSI bus,
so **do not** attach `-device sifli-lcd-panel`, or the controller takes the
panel's reported 390×450 as its size; the resolution comes from
`DPI_IF_CONF4` (800×1280).

```bash
$QEMU -M sf32lb58x -serial stdio -display sdl \
    -kernel <SDK>/example/hal/epic/project/build_sf32lb58-lcd_n16r32n1_dsi_hcpu/main.elf
```

## Machine options

| Property | sf32lb52x | sf32lb56x | sf32lb57x | sf32lb58x |
|---|---|---|---|---|
| `flash-base` | `0x10000000` | `0x14000000` | `0x14020000` | `0x18000000` |
| `flash-size` | 32 MiB | 16 MiB | 7 MiB | 16 MiB |
| `exec-base` | — | — | — | `0x60000000` |
| `psram-size` | 16 MiB | 8 MiB | 8 MiB | 16 MiB |
| `psram2-size` | — | — | 4 MiB | 16 MiB |
| `mpi1-psram` | on | — | — | — |
| `ezip-tool` | no default | no default | no default | no default |

`flash-base` is the base of the boot code partition (vector table, load
address). 58x is the exception: the image is there, but the vector table and code
addresses are at `exec-base`, and a raw image is also loaded at `exec-base`.

52x's MPI1 and MPI2 are independent CBUS windows, each with its own SBUS view
(`+0x5000_0000`). MPI1 PSRAM's CBUS view is fixed at `0x1000_0000` and its SBUS
view at `0x6000_0000`, and neither moves with `flash-base`; `flash-base` names
only the boot code partition, which may be in MPI1 (the verification board
copies code into PSRAM; default `0x10000000`) or in another MPI window — `n16r8`'s
NOR is on MPI2, with code linked at `0x1202_0000`:

```bash
-M sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x800000
```

`mpi1-psram=off` means the MPI1 window holds read-only NOR, which must then be the
boot flash itself; combining it with a `flash-base` outside MPI1 fails at boot.
A flash CBUS range pushing into the MPI1 window, or its SBUS alias landing in the
PSRAM view, is also rejected before boot.

56x's PSRAM is fixed in MPI1 and flash is in MPI3 (`0x1400_0000`, SBUS alias
`0x6400_0000`). A `flash-base` inside
`(0x1000_0000 - flash-size, 0x1000_0000 + psram-size)` fails at boot.

57x's flash is in MPI3 (default `0x1402_0000`), PSRAM in MPI1 (CBUS
`0x1000_0000`, SBUS `0x6000_0000`), and a second block in MPI2 (CBUS
`0x1200_0000`, SBUS `0x6200_0000`, default 4 MiB, used by the EPD board). A
`flash-base` CBUS range, or its SBUS alias (`+0x5000_0000`), pushing into either
PSRAM view is rejected before boot.

58x's code flash is in MPI4 (default `0x1800_0000`), and the two PSRAMs are
MPI1/MPI2 (CBUS `0x1000_0000`/`0x1200_0000`, SBUS `0x6000_0000`/`0x6200_0000`).
`exec-base` must be inside MPI1 PSRAM, otherwise it reports
`outside the MPI1 PSRAM`; a flash CBUS range or SBUS alias overlapping either
PSRAM view is also rejected before boot.

## Display

52x/57x QSPI panels must be given `-device sifli-lcd-panel`, or LCDC does not
know the resolution and the driver does not recognise the panel; the same holds
for 58x's QSPI board, while 56x/58x ramless DPI gets its resolution from the
machine. 57x's EPD board and 58x's DSI board attach no panel device: the former's
ID is a driver constant and its frame size comes from `TCON_IF_CONF3/4`; the
latter's size comes from `DPI_IF_CONF4`.

```bash
-device sifli-lcd-panel                          # default 390×450
-device sifli-lcd-panel,width=480,height=272
```

Properties `width` / `height` / `id` / `id-reg`: `id` is the panel ID (default
`0x331100`), `id-reg` the register number read for the ID (default `4`).

## Touch

The touch chip and wiring are board matters, assembled entirely on the command
line:

```bash
-device ft6146,id=touch,bus=i2c1,irqchip=gpio1,irq-pin=31
```

- `bus`: the I2C bus name, of the form `i2c1`.
- `irqchip` / `irq-pin`: where the interrupt pin lands; omitted means dangling.
- `address`: slave address (default `0x38`, the SDK's `FT_DEV_ADDR`; the 0 shown
  by help is the parent class default, and the instance overrides it).
  `id-h` / `id-l` default to 0.
- `max-x` / `max-y`: panel coordinate range (default 390/450).

Inject a touch with the monitor's `qom-set`:

```bash
qom-set /machine/peripheral/touch touch-x 120
qom-set /machine/peripheral/touch touch-y 200
qom-set /machine/peripheral/touch touch-down true
```

Wait for `ft6146 id_L=` on serial before injecting, otherwise the interrupt pin
is not connected yet; release with `touch-down false`.

## Querying properties

```bash
$QEMU -M help
$QEMU -M sf32lb52x,help
$QEMU -M sf32lb56x,help
$QEMU -M sf32lb57x,help
$QEMU -M sf32lb58x,help
$QEMU -device ft6146,help
$QEMU -device sifli-lcd-panel,help
```
