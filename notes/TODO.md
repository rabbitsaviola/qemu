# TODO

On 2026-12-06 the six commits on `worktree-sf32lb56x` (`51113282c9..HEAD`) went
through `code-reviewer` and `test-verifier` mutation testing. No `[BUG]` or
`[FALSE-PASS]`; the non-BUG items not addressed at the time are recorded here
for later.

## Code robustness

- [ ] **52x MPI1 NOR's 4 MB alias still covers the start of a small PSRAM**
  ([MAYBE])
  Splitting the MPI mappings added peripheral guards: when `flash-base` is
  outside MPI1, its CBUS range is checked not to push into the MPI1 window and
  its SBUS alias neither to wrap nor to land in PSRAM; `mpi1-psram=off` with a
  `flash-base` outside MPI1 reports an error. What remains is the alias covering
  the PSRAM prefix by priority when `psram-size < 4 MB` — that is the
  precondition of the a128r16 ptab (psram_data starts at +4 MB), and the
  verification board does not trigger it. Solving it fully needs a separate SBUS
  `AddressSpace` for peripherals (see `DESIGN.md` §8.3).

- [ ] **`SIFLI_RAMLESS` lacks `depends on SIFLI_LCDC`** ([MAYBE])
  `hw/display/Kconfig`. `sifli-ramless.c` calls `sifli_lcdc_render_layer()`,
  and that symbol is compiled into `system_ss` only under `CONFIG_SIFLI_LCDC`.
  The only current selector, `SIFLI_SF32LB56X`, selects both, so it is
  unreachable; a future machine selecting only RAMLESS would fail to link.

- [ ] **56x panel size hard-coded to 1024×600** ([QUESTION])
  Machine init in `hw/arm/sifli-sf32lb56x.c`. A second 56x board with a
  different panel would be silently stretched to 1024×600. When a second board
  is really supported, add a `panel-size` property or a panel device.

## Coverage

- [ ] **plain DPI path has only qtest** ([NO-COVERAGE])
  `DPI_CTRL.DPI_EN`/DPIL bit semantics are covered by qtest [20], but the 56x
  verification firmware uses ramless and 52x uses a QSPI panel, so no real
  firmware goes through this path. Covering it needs firmware for a plain RGB
  board.

- [ ] **qtest [7e] cannot tell the old SBUS→CBUS inverse translation** ([WEAK])
  The two behave equivalently, and [7e] pins that the final memory view is the
  same. No action needed unless the memory mapping changes again.

- [ ] **qtest [12]/[19] do not distinguish stride** ([WEAK])
  The verification firmware uses full-screen layers, where `width * bpp`
  happens to equal the register stride; a wrong stride on non-default or partial
  layers would not be caught. Add a case when partial refresh is implemented.

- [ ] **realboard's theta==0 rejection and stale-screenshot cleanup have no
  automatic counterexample** ([NO-COVERAGE])
  Add a case that injects a theta=0 frame and pre-places a stale
  `rot_deg*_buffer0.bin`.

- [ ] **`qtest_run` has no self-test** ([NO-COVERAGE])
  The two meta-behaviours — killing the process on hang, and resetting the
  deadline on the first OK — are untested; the failure mode is a missing reply
  reported as FAIL, not a false pass, so the risk is low.

- [ ] **ramless secondary paths untested** ([NO-COVERAGE])
  `EXTDMA.IFCR` clear semantics, 1/2-byte MMIO, the SRAM layer pointer, flash
  SBUS alias content after the first byte, and `COMMAND.RESET` clearing DPIL.

- [ ] **real-board acceptance items silently SKIP without the SDK**
  ([SKIPPED], structural risk)
  verify's [12]/[13] and qtest's ezip items print `[SKIP]` and still exit 0 when
  assets are missing; CI runs verify's no-firmware scope, where [12]/[13] never
  run and qtest's ezip items still SKIP. "All green" on a bare checkout is not
  real-board acceptance; consider adding SDK assets to CI, or treating SKIP as
  failure in acceptance runs.

## Process/structure

- [ ] **old checks still default to the `/mnt/e` SDK path** ([PRE-EXISTING])
  Old items in `notes/verify-sifli.sh`, `notes/qtest-sifli.sh` and
  `notes/realboard/run.sh` default to `/mnt/e`, coexisting with the newer items'
  `~/code/sifli-sdk`; unify them on the latter.

- [ ] **`380e033d1c` combined the harness rewrite with new checks** ([STYLE])
  If independent rollback of the harness matters, it could be split into a
  commit before the checks; splitting needs a reorder and another review round.
