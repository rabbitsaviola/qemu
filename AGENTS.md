# sifli-qemu

A QEMU 10.2 fork that models SiFli SF32LB52x / SF32LB56x peripherals as QEMU
devices. The only acceptance criterion is that **unmodified real-board
firmware** built by the SDK boots on the model, runs, and draws correctly.
A semihosting stub (`qemu-support`'s `qemu_cortex_m33`) is not verification.

## Read first

| File | Contents |
|---|---|
| `notes/build-and-verify.md` | Build, verification items, CI, environment pitfalls |
| `notes/peripherals.md` | Peripheral model design, bring-up method, cross-series differences |
| `notes/sf32lb56x-design.md` | 56x design and verification checklist; read before touching 56x, update when done |
| `notes/usage.md` | Machine and device command-line usage |

The regression entry points are the three scripts under `notes/`; do not start
a parallel set:

- `notes/verify-sifli.sh` — all checks; its exit code is CI-ready
- `notes/qtest-sifli.sh` — qtest write paths
- `notes/realboard/run.sh` — pixel regression on real firmware

## Definition of done

- A model or behavior change must update the matching chapter of
  `notes/peripherals.md`; build or verification changes must update
  `notes/build-and-verify.md`.
- Every change needs a check that fails when the change is wrong: extend one of
  the three scripts above. Code without a check is not done, and "all green"
  is not evidence.
- The 52x regression must pass unchanged. A new series also needs qtest plus
  real firmware; only the real-firmware items are acceptance, qtest proves the
  write path only.
- 56x additionally needs both tick-clock paths (`BSP_PM_FREQ_SCALING` on/off).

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
  (mutation testing; it temporarily modifies source). At the end of a work unit,
  review first, then run mutation testing; do not run them in parallel.
- Review the content before the commit that carries it, not after. The Stop
  hook is only a backstop: it fires when a turn ends, by which time the commit
  already exists, and it ignores uncommitted `notes/*.md` changes.
- A docs-only change may skip `test-verifier`, but its commands, paths and
  defaults still get a read: run or trace every example it gives.
