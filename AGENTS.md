# sifli-qemu

A QEMU 10.2 fork that models SiFli SF32LB52x / SF32LB56x peripherals as QEMU
devices. The only acceptance criterion is that **unmodified real-board
firmware** built by the SDK boots on the model, runs, and draws correctly.
A semihosting stub (`qemu-support`'s `qemu_cortex_m33`) is not verification.

## Read first

| File | Contents |
|---|---|
| `notes/DESIGN.md` | Model architecture and design points (§0–§14, including secondary cores in §12.10); the machine family: partition, reuse, series data and adding a machine (§15–§17) |
| `notes/build-and-verify.md` | Build, verification items, CI, environment pitfalls |
| `notes/USAGE.md` | Machine and device command-line usage |

The regression entry points are the three scripts under `notes/`; do not start
a parallel set:

- `notes/verify-sifli.sh` — all checks; its exit code is CI-ready
- `notes/qtest-sifli.sh` — qtest write paths
- `notes/realboard/run.sh` — pixel regression on real firmware

## Definition of done

- A model or behavior change must update the matching section of
  `notes/DESIGN.md`; build or verification changes must update
  `notes/build-and-verify.md`. A new series or cross-layer feature adds its own
  section to `DESIGN.md`.
- Every model, build or verification change needs a check that fails when the
  change is wrong: extend one of the three scripts above. Code without a check
  is not done, and "all green" is not evidence.
- The 52x regression must pass unchanged. A new series also needs qtest plus
  real firmware; only the real-firmware items are acceptance, qtest proves the
  write path only. `notes/qtest-sifli.sh` takes a series selector
  (`52x|56x|57x|58x|all`) so each machine can be checked on its own.
- 56x additionally needs both tick-clock paths (`BSP_PM_FREQ_SCALING` on/off).
  57x and 58x need their QSPI-panel EPIC firmware in `verify-sifli.sh`; 57x also
  needs the EPD board and 58x the DSI board there, because those two interfaces
  use geometry registers no other series reads. 58x additionally needs the
  `exec-base` / `flash-base` rejection checks, because it is the one series
  that executes from PSRAM rather than from flash.

## Design first, then delegate

A new series, a new display or peripheral path, or any change that crosses more
than one of {machine, device model, verification scripts} starts with a design
section in `notes/DESIGN.md`. Write it before the first code change and keep it
current when a bring-up finding changes the plan. It records what the code
cannot show later:

- the HAL branch (`#if defined(SF32LB...)`) and the decision it forces;
- address map, IRQs, memory map and boot path;
- register/field differences and the variant table they select;
- the acceptance board, its firmware build command, and the markers or pixels
  the checks expect;
- open questions, and the check that would falsify each decision.

The document is the handoff. For a `design:` task, prefer two fresh contexts:
one writes the document, a second implements from it. Hand each the document
path and the acceptance criteria, not the whole conversation: the document is
what survives a context reset. The main session keeps the design, integration
and final acceptance, and must read the diff and run the checks rather than
trust a subagent's summary.

Classify a task before its first write as `direct:` (one existing file, small,
no new interface) or `design:` (anything else). A `direct:` edit needs no
document. Do not start implementation on a `design:` task until the user has
accepted the document. The Review section below owns the review and mutation
order.

## Build

- Build QEMU only in the WSL checkout `~/code/sifli-qemu`; artifacts live in
  `$HOME/build-sifli`. The repo's `build/` and `dist/bin/` are packaged
  artifacts that silently go stale; never verify against them.
- Use the firmware SDK at `~/code/sifli-sdk` (not `/mnt/e`): `source ./export.sh`
  then `scons --board=...`.

## Comments

- C comments are English only. Functions use doxygen (`/** ... */` with
  `@brief`, `@param`, `@return`); struct members and enum values use `/**< ... */`.
- Beyond those headings, a comment states only what a maintainer needs in order
  to change the code safely and cannot infer from the code: non-obvious
  constraints (timing, ordering, alignment, hardware errata), formulas,
  register or protocol references, or the design summary of a non-trivial block.
- Do not narrate what the next statement does. Never record the authoring or
  debugging process, earlier versions, or rejected alternatives: that history
  belongs in the commit message, while a constraint that still governs the code
  stays in the comment.
- Cover-the-comment test: hide the comment; if the code still tells a maintainer
  at a glance how to change it correctly, delete the comment.

## Commits

- English. The first body sentence names the point: the problem if there is one,
  otherwise the decision. Keep the problem and its resolution in separate
  paragraphs, problem first; name a file or function only where the reader needs
  it.
- Do not tour the diff hunk by hunk, re-list implementation details, or record
  the authoring/debugging process. Length is fine as long as every paragraph
  carries something the diff cannot show.
- One logical change per commit. Keep unrelated areas apart so each commit can
  be reverted on its own; split a change that spans them.
- Wrap at 72 columns.
- Put changes to upstream QEMU files (`hw/timer/`, etc.) in a separate commit.
- Do not add `Co-Authored-By` trailers; keep `Signed-off-by`.
- Ask the branch owner before pushing.

## Review

- `.claude/agents/` contains `code-reviewer` (read-only) and `test-verifier`
  (mutation testing; it temporarily modifies source). Run `code-reviewer`
  first, then `test-verifier`; do not run them in parallel.
- Review each commit's content **before** that commit. Stage the change, run
  `code-reviewer` on the staged diff, fix its findings, then commit. Do not
  chain `git add` and `git commit` in one step.
- The Stop hook is only a backstop: it fires at the end of a turn, after the
  commit if there is one, and it skips uncommitted `notes/*.md` changes. It
  cannot replace the pre-commit `code-reviewer` pass.
- A docs-only change may skip `test-verifier` **only**. It still needs
  `code-reviewer`, and its commands, paths and defaults still get a read: run
  or trace every example it gives.
- A change confined to `.claude/` configuration gets `code-reviewer`;
  `test-verifier` does not apply because there is no QEMU check to mutate. This
  is the exception to the check rule above. A hook change is still run through
  `bash -n` and the path cases its filter changes; that pass is manual and has
  no stored expected output.
