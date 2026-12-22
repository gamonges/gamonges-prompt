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
#   Claude のファイルの検査を通らないので、symlink・repo の外・追跡済みは読まない。tmp を dir fd で開いて
#   state.md を 1 つの fd で読み、検査と読み込みの実体をそろえる。追跡の確認は大小を区別しない照合で、
#   一致したパスが同じ実体なら読まない。git の失敗（rc≠0）は読まない（開く側に倒さない）。読むのは先頭 64KiB まで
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
# 一時ファイルを作れないとヒアドキュメントが失敗して read が走らず、未設定のまま set -u で落ちるので先に空にする
FORMAT_PY=""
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
# 検査した実体と読む実体を 1 つの fd でそろえる（パスを開き直すと、間の差し替えで検査していないファイルを読む）。
# tmp を symlink をたどらずに開き、その dir fd を基点に state.md を開く（O_NOFOLLOW はパスの末尾にしか効かない）
try:
    dfd = os.open(os.path.join(root, "tmp"), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    fd = os.open("state.md", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
except OSError as e:
    import errno
    if e.errno in (errno.ELOOP, errno.ENOTDIR, errno.ENOENT):
        refuse("確かめた後に差し替わった")
    out([head + "（読めない）"])
    print("unreadable", file=sys.stderr)
    sys.exit(0)
fst = os.fstat(fd)
if not _stat.S_ISREG(fst.st_mode) or (fst.st_dev, fst.st_ino) != (st.st_dev, st.st_ino):
    refuse("確かめた後に差し替わった")
try:
    import fcntl
    getpath = getattr(fcntl, "F_GETPATH", None)
    if getpath is not None:
        opened = fcntl.fcntl(fd, getpath, b"\0" * 1024).split(b"\0", 1)[0].decode("utf-8", "replace")
        pst = os.stat(os.path.dirname(opened))
        dst = os.fstat(dfd)
        if (pst.st_dev, pst.st_ino) != (dst.st_dev, dst.st_ino):
            refuse("確かめた後に差し替わった")
except OSError:
    refuse("確かめた後に差し替わった")
st = fst

# 追跡の確認は大小を区別せずに照合し、一致したパスが開いた fd と同じ実体なら読まない
# （macOS の既定では tmp/State.md の追跡と tmp/state.md が同じ実体。大小を区別する環境では別の実体なので読む）
try:
    r = subprocess.run(["git", "-C", root, "ls-files", "-z", "--", ":(icase,literal)tmp/state.md"],
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5)
    rc, listed = r.returncode, r.stdout
except Exception:
    rc, listed = -1, b""
if rc != 0:
    refuse("追跡の確認に失敗")
for p in listed.split(b"\0"):
    if not p:
        continue
    try:
        tst = os.stat(os.path.join(root, os.fsdecode(p)))
    except OSError:
        continue
    if (tst.st_dev, tst.st_ino) == (st.st_dev, st.st_ino):
        refuse("git に追跡されている")

MAX_BYTES = 65536
chunks, got = [], 0
try:
    while got <= MAX_BYTES:
        c = os.read(fd, MAX_BYTES + 1 - got)
        if not c:
            break
        chunks.append(c)
        got += len(c)
except OSError:
    out([head + "（読めない）"])
    print("unreadable", file=sys.stderr)
    sys.exit(0)
if got > MAX_BYTES:
    # 上限で読むのを止めたことをログに残す（読んだバイト数。上限を外すと全サイズになる）
    print("read_bytes=" + str(got), file=sys.stderr)
raw = b"".join(chunks)
over = got > MAX_BYTES
# テキストモードの open と同じく改行を \n にそろえる（CRLF の frontmatter を読めるように）
body = raw[:MAX_BYTES].decode("utf-8", "replace").replace("\r\n", "\n").replace("\r", "\n")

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

if len(body) > LIMIT or over:
    body = body[:LIMIT] + "\n（以下略。続きは上のパスを Read）"
lines.append("")
lines.append(body.rstrip("\n"))
out(lines)
PY
# 空のまま python3 -c "" を流すと何も出さずに rc=0 で終わり、失敗が残らない
[ -n "$FORMAT_PY" ] || { log_line "error=program"; exit 0; }

err_file="$(mktemp 2>/dev/null)" || err_file="/dev/null"
python3 -c "$FORMAT_PY" "$state_path" "$root" "$branch" 2>"$err_file" || log_line "error=format"
if [ "$err_file" != "/dev/null" ]; then
    if [ -s "$err_file" ]; then
        log_line "$(head -c 200 "$err_file" | tr '\n' ' ')"
    fi
    rm -f "$err_file"
fi
exit 0
