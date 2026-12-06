#!/usr/bin/env bash
#
# Stop hook：一轮工作收尾时，如果工作区里躺着还没审过的代码改动，就把控制权交回
# 主会话，由它启动 code-reviewer 子代理去审。
#
# 退出码 2 表示「先别停，继续」，stderr 的内容会作为上下文回灌给主会话。
#
# 静默放行（exit 0）的几种情况：
#   1. 这一轮本来就是被这个 hook 唤起来的（stop_hook_active），否则会死循环
#   2. 没有改动；或者改动只有 notes/*.md 这类纯文档
#   3. 这份改动上一轮已经审过了（指纹没变），不重复审
#   4. 不在 git 仓库里，或者缺 python3
#
# 审哪棵树由 Stop 输入里的 cwd 决定，不是这个脚本所在的树：会话可能
# EnterWorktree 进了 worktree，也可能在子目录里收尾。状态文件按树分开，
# 都放在主 checkout 的 .claude/.state/ 下（被同目录的 .gitignore 挡住），
# 这样 worktree 里不需要有 .claude/。

set -u

PROJECT_DIR=${CLAUDE_PROJECT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}
STATE_DIR="$PROJECT_DIR/.claude/.state"

command -v python3 >/dev/null 2>&1 || exit 0

input=$(cat)

# ---------------------------------------------------------- 1. 防死循环
active=$(printf '%s' "$input" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("stop_hook_active", False))
except Exception:
    print(False)
' 2>/dev/null)
[ "$active" = "True" ] && exit 0

# ------------------------------------------------ 1.5 审哪棵树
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

# 从仓库根审，并按键区分状态：主 checkout 和每个 worktree 的 diff 各自独立，
# 不能用一个指纹把别的树标成已审。物理路径做键，符号链接或子目录不影响。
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

# ------------------------------------------------- 2. 有东西可审吗
# 这棵树里长期挂着的未跟踪噪音，不算改动：
#   .claude/                  我们自己的配置，一改就自触发会没完没了
#   subprojects/libblkio/     按 .wrap 手工 clone 的 meson 子项目
#                             （见 notes/build-and-verify.md §4.6）
NOISE_PATH='^(\.claude/|subprojects/libblkio/)'
NOISE="^(\?\?|..) ${NOISE_PATH#^}"
dirty=$(git status --porcelain 2>/dev/null | grep -vE "$NOISE" || true)

# 上次审过之后新落的提交
last_head=$(cat "$HEAD_FILE" 2>/dev/null || echo "")
new_commits=""
if [ -n "$last_head" ] && [ "$last_head" != "$head_sha" ] &&
   git cat-file -e "$last_head^{commit}" 2>/dev/null; then
    new_commits=$(git log --oneline "$last_head..HEAD" 2>/dev/null || true)
fi

[ -z "$dirty" ] && [ -z "$new_commits" ] && exit 0

# 只有纯文档改动、又没有新提交，就不审了（对文档做正确性审查没意义）
if [ -z "$new_commits" ]; then
    paths=$(printf '%s\n' "$dirty" | sed 's/^...//; s/^.* -> //')
    if [ -n "$paths" ] && ! printf '%s\n' "$paths" | grep -qvE '\.md$'; then
        exit 0
    fi
fi

# ------------------------------------------------- 3. 这份改动审过了吗
#
# 未跟踪文件的**内容**必须算进去。新写一个设备模型时文件还没 git add，
# git diff 看不见它，只比文件名的话改多少指纹都不变，第二笔就漏审了。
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

# ----------------------------------------------------------- 4. 记状态
mkdir -p "$STATE_DIR"
printf '%s' "$fp" > "$FP_FILE"
printf '%s' "$head_sha" > "$HEAD_FILE"

# ------------------------------------------------------- 5. 交回主会话
n_files=$(printf '%s\n' "$dirty" | grep -c . || true)
n_new=$(printf '%s\n' "$dirty" | grep -c '^??' || true)
shortstat=$(git diff HEAD --shortstat 2>/dev/null | sed 's/^ *//')
[ -n "$shortstat" ] || shortstat="无已跟踪文件的改动"
[ "$n_new" -gt 0 ] && shortstat="$shortstat，含 $n_new 个新文件"

{
    echo "[code-review] 有还没审过的改动。"
    echo "  审查目录：${top}"
    [ "$n_files" -gt 0 ] && echo "  未提交：${n_files} 个文件（${shortstat}）"
    if [ -n "$new_commits" ]; then
        echo "  新提交（$last_head..HEAD）："
        printf '%s\n' "$new_commits" | sed 's/^/    /'
    fi
    if [ -n "$new_commits" ]; then
        RANGE="$last_head..HEAD 这些提交，以及未提交的改动"
    else
        RANGE="当前未提交的改动"
    fi
    echo
    echo "这一轮收尾前依次做两件事。"
    echo
    echo "1) 代码审查（只读，先跑）："
    echo "     Agent(subagent_type=\"code-reviewer\", prompt=\"审查 $RANGE\")"
    echo "   拿到结论后：[BUG]（给了具体失败场景的那种）直接修，修完再跑一轮，"
    echo "   最多 3 轮。[MAYBE]/[STYLE]/[QUESTION]/[PRE-EXISTING] 不要自动改，"
    echo "   在回话里汇报给我，由我拍板。"
    echo
    echo "2) 验证审查（会临时把源码改坏再还原，必须独占，别和第 1 步并行）："
    echo "     Agent(subagent_type=\"test-verifier\", prompt=\"确认 $RANGE 被充分验证，检查有没有假通过\")"
    echo "   它报的 [FALSE-PASS]/[NO-COVERAGE]/[WEAK]/[SKIPPED] 不要自动改，"
    echo "   汇报给我。"
    echo "   **它报告末尾那几条「还原状态」必须逐条核对**；有一条没打勾，"
    echo "   立刻停下告诉我，不要再动工作区。"
    echo
    echo "这一轮如果只是琐碎修补（错别字、日志措辞、注释），说明一句就收尾，"
    echo "两步都省。"
} >&2

exit 2
