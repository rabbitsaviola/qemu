#!/usr/bin/env bash
#
# Stop hook: at the end of a turn, if unreviewed code changes are sitting in the
# work tree, hand control back to the main session to launch the code-reviewer subagent.
#
# Exit code 2 means "do not stop yet"; stderr is fed back to the main session as context.
#
# Silent pass (exit 0) in these cases:
#   1. this turn was itself triggered by the hook (stop_hook_active), to avoid a loop
#   2. no changes, or only pure documentation such as notes/*.md
#   3. these changes were already reviewed last turn (same fingerprint)
#   4. not in a git repository, or python3 is missing
#
# Which tree to review comes from the Stop input's cwd, not this script's tree: the
# session may have entered a worktree with EnterWorktree or be finishing in a
# subdirectory. State files are per tree and live in the main checkout's
# .claude/.state/ (ignored by the .gitignore there), so a worktree needs no .claude/.

set -u

PROJECT_DIR=${CLAUDE_PROJECT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}
STATE_DIR="$PROJECT_DIR/.claude/.state"

command -v python3 >/dev/null 2>&1 || exit 0

input=$(cat)

# ---------------------------------------------------------- 1. loop guard
active=$(printf '%s' "$input" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("stop_hook_active", False))
except Exception:
    print(False)
' 2>/dev/null)
[ "$active" = "True" ] && exit 0

# ------------------------------------------------ 1.5 which tree
review_dir=$(printf '%s' "$input" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("cwd", "") or "")
except Exception:
    pass
' 2>/dev/null)
if [ -z "$review_dir" ] || [ ! -d "$review_dir" ]; then
    review_dir=$PROJECT_DIR
fi
cd "$review_dir" 2>/dev/null || exit 0
git rev-parse --git-dir >/dev/null 2>&1 || exit 0

# Review from the repository root and key state by tree: the main checkout and each
# worktree have independent diffs; one fingerprint must not mark another tree reviewed.
# The physical path is the key; symlinks or subdirectories do not matter.
top=$(git rev-parse --show-toplevel 2>/dev/null || echo "$review_dir")
cd "$top" || exit 0
top=$(pwd -P)
tree_key=$(printf '%s' "$top" | python3 -c '
import hashlib, sys
print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:16])
')
FP_FILE="$STATE_DIR/last-review-$tree_key"
HEAD_FILE="$STATE_DIR/last-review-head-$tree_key"

head_sha=$(git rev-parse HEAD 2>/dev/null || echo none)

# ------------------------------------------------- 2. is there anything to review?
# Long-lived untracked noise in this tree is not a change:
#   .claude/settings*.json    local preferences (settings.json and
#                             settings.local.json); not part of the change
#                             under review
#   .claude/.state/           review fingerprints; already gitignored, kept
#                             here as defence
#   subprojects/libblkio/     meson subproject cloned by hand per the .wrap
#                             (see notes/build-and-verify.md §4 ③/⑥)
NOISE_PATH='^(\.claude/(settings(\.local)?\.json|\.state/)|subprojects/libblkio/)'
NOISE="^(\?\?|..) ${NOISE_PATH#^}"
dirty=$(git status --porcelain 2>/dev/null | grep -vE "$NOISE" || true)

# Commits added since the last review
last_head=$(cat "$HEAD_FILE" 2>/dev/null || echo "")
new_commits=""
if [ -n "$last_head" ] && [ "$last_head" != "$head_sha" ] &&
   git cat-file -e "$last_head^{commit}" 2>/dev/null; then
    new_commits=$(git log --oneline "$last_head..HEAD" 2>/dev/null || true)
fi

[ -z "$dirty" ] && [ -z "$new_commits" ] && exit 0

# Pure documentation changes with no new commits are not prompted here:
# AGENTS.md requires code-reviewer before the commit, and this hook only
# catches code changes after the fact.
if [ -z "$new_commits" ]; then
    paths=$(printf '%s\n' "$dirty" | sed 's/^...//; s/^.* -> //')
    if [ -n "$paths" ] && ! printf '%s\n' "$paths" | grep -qvE '\.md$'; then
        exit 0
    fi
fi

# ------------------------------------------------- 3. was this change reviewed?
#
# The **content** of untracked files must be included. A new device model is not
# git-added yet, so git diff cannot see it; comparing only file names leaves the
# fingerprint unchanged and misses the second edit.
fp=$(
    {
        printf '%s\n' "$head_sha"
        printf '%s\n' "$dirty"
        git diff HEAD 2>/dev/null
        git ls-files --others --exclude-standard 2>/dev/null \
            | grep -vE "$NOISE_PATH" \
            | while IFS= read -r f; do sha256sum -- "$f" 2>/dev/null; done
    } | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
)
[ "$fp" = "$(cat "$FP_FILE" 2>/dev/null)" ] && exit 0

# ----------------------------------------------------------- 4. record state
mkdir -p "$STATE_DIR"
printf '%s' "$fp" > "$FP_FILE"
printf '%s' "$head_sha" > "$HEAD_FILE"

# ------------------------------------------------------- 5. hand back to the main session
n_files=$(printf '%s\n' "$dirty" | grep -c . || true)
n_new=$(printf '%s\n' "$dirty" | grep -c '^??' || true)
shortstat=$(git diff HEAD --shortstat 2>/dev/null | sed 's/^ *//')
[ -n "$shortstat" ] || shortstat="no tracked-file changes"
[ "$n_new" -gt 0 ] && shortstat="$shortstat, including $n_new new files"

{
    echo "[code-review] there are unreviewed changes."
    echo "  review directory: ${top}"
    [ "$n_files" -gt 0 ] && echo "  uncommitted: ${n_files} files (${shortstat})"
    if [ -n "$new_commits" ]; then
        echo "  new commits ($last_head..HEAD):"
        printf '%s\n' "$new_commits" | sed 's/^/    /'
    fi
    if [ -n "$new_commits" ]; then
        RANGE="$last_head..HEAD commits, plus uncommitted changes"
    else
        RANGE="the current uncommitted changes"
    fi
    echo
    echo "Before ending this turn, do two things in order."
    echo
    echo "1) code review (read-only, run first):"
    echo "     Agent(subagent_type=\"code-reviewer\", prompt=\"review $RANGE\")"
    echo "   After the verdict: fix [BUG] findings directly (ones with a concrete failure"
    echo "   scenario), rerun a round after fixing, at most 3 rounds. Do not auto-change"
    echo "   [MAYBE]/[STYLE]/[QUESTION]/[PRE-EXISTING]; report them to me and I decide."
    echo
    echo "2) verification review (temporarily breaks the source and restores it; must run"
    echo "   exclusively, not in parallel with step 1):"
    echo "     Agent(subagent_type=\"test-verifier\", prompt=\"confirm $RANGE is adequately verified and look for false passes\")"
    echo "   Do not auto-change its [FALSE-PASS]/[NO-COVERAGE]/[WEAK]/[SKIPPED] findings;"
    echo "   report them to me."
    echo "   **Check every \"restore state\" item at the end of its report**; if one is not"
    echo "   ticked, stop immediately and tell me, and do not touch the work tree again."
    echo
    echo "If this turn was only small fixes (typos, log wording, comments), skip step 2"
    echo "only; step 1 is never skipped (pre-commit, or after the fact when the hook fires"
    echo "on an existing commit). Changes confined to .claude/ configuration"
    echo "(agents, hooks, .gitignore) also skip step 2: test-verifier mutates QEMU"
    echo "source and runs the three checks, which do not cover prompts, shell config"
    echo "or ignore rules. Step 1 still applies."
} >&2

exit 2
