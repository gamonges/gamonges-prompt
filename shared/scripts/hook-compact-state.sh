#!/bin/bash
#
# hook-compact-state.sh
# ---------------------
# SessionStart hook。source が compact（圧縮の直後）のときだけ、作業の状態ファイル（worktree の tmp/state.md）の
# パス・更新時刻・照合の案内・本文を文脈に入れ直す。要約が決定や禁止を落としても、窓の外のノートから戻すため。
# 書式の正典は shared/skills/brief/reference/state-file.md。書くのは作業者で、この hook は読むだけ。
#
# 設計上の制約:
# - 案内であってガードではないので、内部で何が失敗しても常に exit 0 で終わる。失敗はログに 1 行
# - startup・resume・clear では何も出さない（matcher なしのグループに居るので、source をここで見る）
# - git の外のセッションには何も出さない（毎回「無い」を出すと無視されるようになる）
# - 本文を出すのは repo の tmp/ の中の、通常の・git に追跡されていないファイルだけ。hook の読み取りは
#   Claude のファイルの検査を通らないので、symlink・repo の外・追跡済みは読まない。追跡の確認は
#   ls-files の rc=1（未一致）だけを未追跡とし、128 など git の失敗は読まない（開く側に倒さない）
# - 本文は 6,000 字で切り、出力全体を 1 万字未満に保つ（超えると Claude Code は先頭 2,000 字しか入れない）
# - 照合の案内は毎回出す（保存の直後にも状態は変わる）。24 時間より古いときと、記録のブランチが今と違う・
#   無いときは注意の行を足す（本文は出す。決めるのは作業者）
# - 状態ファイルのパスの解決は hook-precompact-keep.sh と同じ関数を複製して持つ（source しない）
# - Codex には写さない（setup.sh・verify-skills.sh の claudeonly）
#
# 使い方: settings.json の SessionStart hook（自前グループ 0 の末尾）から起動される

set -uo pipefail

NAME="hook-compact-state.sh"
LOG_DIR="${COMPACT_HOOK_LOG_DIR:-$HOME/.claude/logs}"

log_line() {  # $1=内容。ログの失敗は無視する
    { mkdir -p "$LOG_DIR" && printf '[%s] %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$NAME" "$1" >>"$LOG_DIR/hook-trace.log"; } 2>/dev/null || true
}

# json_field <JSON> <キー>: 文字列の値を出す。読めない・文字列でなければ rc=1
json_field() {
    python3 -c 'import json, sys
try:
    v = json.loads(sys.argv[1]).get(sys.argv[2])
except Exception:
    sys.exit(1)
if not isinstance(v, str):
    sys.exit(1)
print(v)' "$1" "$2" 2>/dev/null
}

# resolve_state_path <cwd>: 作業の状態ファイルのパス（git のルートの下の tmp/state.md）。解決できなければ rc=1
resolve_state_path() {
    local root
    [ -n "$1" ] || return 1
    root="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" || return 1
    [ -n "$root" ] || return 1
    printf '%s/tmp/state.md' "$root"
}

input="$(cat 2>/dev/null)" || input=""
if ! command -v python3 >/dev/null 2>&1; then
    log_line "error=no-python3"
    exit 0
fi
source_v="$(json_field "$input" source)" || { log_line "error=input"; exit 0; }
[ "$source_v" = "compact" ] || exit 0
cwd="$(json_field "$input" cwd)" || { log_line "error=input-cwd"; exit 0; }
state_path="$(resolve_state_path "$cwd")" || { log_line "error=resolve"; exit 0; }
root="${state_path%/tmp/state.md}"
branch="$(git -C "$root" branch --show-current 2>/dev/null)" || branch=""

# 境界の検査と整形は python で行う（字数を文字で数えるため。cut -c は多バイトで壊れる）。
# プログラムはコマンド置換の外で読む（bash 3.2 は $(...) 内のヒアドキュメントで構文を誤ることがある）
read -r -d '' FORMAT_PY <<'PY' || true
import datetime, os, re, subprocess, sys

path, root, branch = sys.argv[1], sys.argv[2], sys.argv[3]
LIMIT = 6000
head = "今の状態ファイル: " + path


def out(lines):
    sys.stdout.write("\n".join(lines) + "\n")


def refuse(reason):
    out([head + "（読まない: " + reason + "）"])
    print("refuse=" + reason, file=sys.stderr)
    sys.exit(0)


try:
    st = os.lstat(path)
except FileNotFoundError:
    out([head + "（無い）"])
    sys.exit(0)
except OSError:
    out([head + "（読めない）"])
    print("unreadable", file=sys.stderr)
    sys.exit(0)

import stat as _stat
if _stat.S_ISLNK(st.st_mode):
    refuse("symlink")
if not _stat.S_ISREG(st.st_mode):
    refuse("通常のファイルでない")
real_root = os.path.realpath(root)
real_path = os.path.realpath(path)
if not real_path.startswith(os.path.join(real_root, "tmp") + os.sep):
    refuse("repo の tmp/ の外")
try:
    rc = subprocess.run(["git", "-C", root, "ls-files", "--error-unmatch", "--", "tmp/state.md"],
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5).returncode
except Exception:
    rc = -1
if rc == 0:
    refuse("git に追跡されている")
if rc != 1:
    refuse("追跡の確認に失敗")

try:
    with open(path, encoding="utf-8", errors="replace") as fp:
        body = fp.read()
except OSError:
    out([head + "（読めない）"])
    print("unreadable", file=sys.stderr)
    sys.exit(0)

mtime = datetime.datetime.fromtimestamp(st.st_mtime).astimezone()
age = datetime.datetime.now().astimezone() - mtime
hours = int(age.total_seconds() // 3600)
age_text = "{} 時間".format(hours) if hours >= 1 else "{} 分".format(max(0, int(age.total_seconds() // 60)))
lines = [head + "（更新 " + mtime.replace(microsecond=0).isoformat() + "・" + age_text + " 前）",
         "push・PR・worker への指示の前に、GitHub とアイテムで今の状態を確かめる（この記録の後に変わっていることがある）"]
if age.total_seconds() > 24 * 3600:
    lines.append("古い可能性: 24 時間より前の記録。決定・未決が今も同じかを確かめてから使う")

recorded = None
m = re.match(r"^---\n(.*?)\n---\n", body, re.S)
if m:
    for fl in m.group(1).splitlines():
        b = re.match(r"^branch:\s*(.*?)\s*$", fl)
        if b:
            recorded = b.group(1).strip("'\"")
if recorded is None or recorded != branch:
    lines.append("別の作業の記録の可能性（記録のブランチ: {}・今のブランチ: {}）".format(
        recorded if recorded else "なし", branch if branch else "なし"))

if len(body) > LIMIT:
    body = body[:LIMIT] + "\n（以下略。続きは上のパスを Read）"
lines.append("")
lines.append(body.rstrip("\n"))
out(lines)
PY

err_file="$(mktemp 2>/dev/null)" || err_file="/dev/null"
python3 -c "$FORMAT_PY" "$state_path" "$root" "$branch" 2>"$err_file" || log_line "error=format"
if [ "$err_file" != "/dev/null" ]; then
    if [ -s "$err_file" ]; then
        log_line "$(head -c 200 "$err_file" | tr '\n' ' ')"
    fi
    rm -f "$err_file"
fi
exit 0
