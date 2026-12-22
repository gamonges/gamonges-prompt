#!/usr/bin/env bash
# 圧縮の前後の hook（shared/scripts/hook-precompact-keep.sh・hook-compact-state.sh）の挙動テスト。
# 書式の正典は shared/skills/brief/reference/state-file.md。
#
# 守りたいのは次の 4 つで、どれも壊れても何も失敗しない（要約や文脈から黙って抜けるだけ）:
# - PreCompact は何が失敗しても圧縮を止めない（rc 2・decision を出さない）
# - SessionStart は compact のときだけ、1 万字未満で状態ファイルを入れ直す
# - 読み取りの境界（symlink・repo の外・追跡済み・追跡の確認の失敗）では本文を出さない
# - 2 本の hook が同じ作業に同じパスを選ぶ
#
# git は一時ディレクトリの偽の repo だけに使う。HOME は差し替えない（mise の shim が壊れるため）。
# ログの置き場は COMPACT_HOOK_LOG_DIR で一時ディレクトリへ向ける。
#
# 起動: bash shared/scripts/tests/test-compact-hooks.sh

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red で全件の失敗を確かめられない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
PRE="$REPO_ROOT/shared/scripts/hook-precompact-keep.sh"
SS="$REPO_ROOT/shared/scripts/hook-compact-state.sh"
CANON="$REPO_ROOT/shared/skills/brief/reference/state-file.md"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

pass_count=0
fail_count=0

pass() { echo -e "${GREEN}[PASS]${NC} $1"; pass_count=$((pass_count + 1)); }
fail() { echo -e "${RED}[FAIL]${NC} $1"; fail_count=$((fail_count + 1)); }

BASE="$(cd "$(mktemp -d)" && pwd -P)"
cleanup() { chmod -R u+rwx "$BASE" 2>/dev/null; rm -rf "$BASE"; }
trap cleanup EXIT

LOGD="$BASE/logs"
export COMPACT_HOOK_LOG_DIR="$LOGD"
REAL_GIT="$(command -v git)"

assert_rc() {  # $1=名前 $2=期待 $3=実際
    if [[ "$3" == "$2" ]]; then pass "$1"; else fail "$1（rc=$3、期待 $2）: ${OUT:0:300}"; fi
}
assert_has() {  # $1=名前 $2=出力 $3=含むべき文字列
    if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1（「$3」が無い）: ${2:0:300}"; fi
}
assert_not_has() {  # $1=名前 $2=出力 $3=含まないはずの文字列
    if [[ "$2" != *"$3"* ]]; then pass "$1"; else fail "$1（「$3」がある）: ${2:0:300}"; fi
}
assert_empty() {  # $1=名前 $2=出力
    if [[ -z "$2" ]]; then pass "$1"; else fail "$1（空でない）: ${2:0:300}"; fi
}
nchars() { python3 -c 'import sys; print(len(sys.stdin.read()))' <<<"$1"; }
assert_under() {  # $1=名前 $2=出力 $3=上限の字数（未満）
    local n; n="$(nchars "$2")"
    if [[ "$n" -lt "$3" ]]; then pass "$1（${n} 字）"; else fail "$1（${n} 字、上限 $3 未満）"; fi
}
log_has() {  # $1=名前 $2=含むべき文字列
    local t=""; [[ -f "$LOGD/hook-trace.log" ]] && t="$(cat "$LOGD/hook-trace.log")"
    assert_has "$1" "$t" "$2"
}
reset_log() { rm -f "$LOGD/hook-trace.log"; }

# make_repo <名前>: ブランチ wt-test に 1 コミットした偽の repo を作り、パスを R に置く
R=""
make_repo() {
    R="$BASE/$1"
    mkdir -p "$R/sub/dir" "$R/tmp"
    (cd "$R" && "$REAL_GIT" init -q && "$REAL_GIT" checkout -q -b wt-test \
        && "$REAL_GIT" -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m init)
}

# write_state <ブランチの行の値|-（行なし）>: 決定の原文を含む状態ファイルを書く
write_state() {
    local branch_line=""
    [[ "$1" != "-" ]] && branch_line="branch: $1"
    {
        printf -- '---\ntype: State\ntitle: 試験\ndescription: 試験の状態\nstatus: stable\ntask: T-1\n'
        [[ -n "$branch_line" ]] && printf '%s\n' "$branch_line"
        printf -- '---\n## オーナーの決定（原文）\n- 2026-12-21 Kaka 経由:「X は Y にする」\n## 禁止\n- 「Z をしない」\n## 未決\n- なし\n## 済んだ検証\n- なし\n## 試して駄目だったこと\n- なし\n## 次の一手\n- 次は KIWI-7 を確かめる\n'
    } >"$R/tmp/state.md"
}

run_pre() {  # $1=stdin
    OUT="$(printf '%s' "$1" | bash "$PRE" 2>/dev/null)"; RC=$?
}
run_ss() {  # $1=stdin
    OUT="$(printf '%s' "$1" | bash "$SS" 2>/dev/null)"; RC=$?
}
pre_json() { printf '{"hook_event_name":"PreCompact","trigger":"auto","custom_instructions":null,"cwd":"%s"}' "$1"; }
ss_json() { printf '{"hook_event_name":"SessionStart","source":"%s","cwd":"%s"}' "$1" "$2"; }

# 正典の「要約と共有する」節の名前（括弧の前まで）。期待値は hook の出力から作らない
# プログラムはプロセス置換の外で読む（bash 3.2 は $(...)・<(...) 内のヒアドキュメントのバッククォートで構文エラーになる）
read -r -d '' SHARED_PY <<'PY' || true
import re, sys
for line in open(sys.argv[1], encoding="utf-8"):
    m = re.match(r"^\| `## ([^`]+)` \|.*\| する \|\s*$", line)
    if m:
        print(re.split(r"（", m.group(1))[0])
PY
SHARED_WORDS=()
while IFS= read -r w; do SHARED_WORDS+=("$w"); done < <(python3 -c "$SHARED_PY" "$CANON")
if [[ "${#SHARED_WORDS[@]}" -eq 4 ]]; then pass "前提: 正典から共有の 4 節を読めた（${SHARED_WORDS[*]}）"
else fail "前提: 正典から共有の節を 4 つ読めない（${#SHARED_WORDS[@]} 個: ${SHARED_WORDS[*]:-}）"; fi

echo "== PreCompact =="
make_repo r1
run_pre "$(pre_json "$R")"
assert_rc "P-1 rc 0" 0 "$RC"
assert_has "P-1 見出し" "$OUT" "## 圧縮で残す項目"
# 5 項目のうち正典の共有の 4 節は下の SHARED_WORDS で見る。固有の項目だけをここで見る
assert_has "P-1 項目 現在地" "$OUT" "現在地"
for w in "${SHARED_WORDS[@]}"; do assert_has "P-1 正典の共有の節 $w" "$OUT" "$w"; done
assert_has "P-1 解決したパス" "$OUT" "$R/tmp/state.md"
assert_under "P-1 1 万字未満" "$OUT" 10000
assert_not_has "P-1 decision を出さない" "$OUT" '"decision"'

mkdir -p "$BASE/nogit"
for c in empty notjson nogit; do
    case "$c" in
        empty) run_pre "" ;;
        notjson) run_pre "not json {" ;;
        nogit) run_pre "$(pre_json "$BASE/nogit")" ;;
    esac
    assert_rc "P-2 [$c] rc 0" 0 "$RC"
    assert_has "P-2 [$c] 指示を出す" "$OUT" "## 圧縮で残す項目"
    assert_has "P-2 [$c] パスは解決できない" "$OUT" "（解決できない）"
    assert_not_has "P-2 [$c] decision を出さない" "$OUT" '"decision"'
done

# 書けないログの置き場（親を読み取り専用にして mkdir を失敗させる）
mkdir -p "$BASE/ro"; chmod 555 "$BASE/ro"
if mkdir "$BASE/ro/probe" 2>/dev/null; then
    fail "前提: 読み取り専用のディレクトリに書けてしまう（root で動いている？）"
else
    OUT="$(pre_json "$BASE/nogit" | COMPACT_HOOK_LOG_DIR="$BASE/ro/logs" bash "$PRE" 2>/dev/null)"; RC=$?
    assert_rc "P-3 ログに書けなくても rc 0" 0 "$RC"
    assert_has "P-3 ログに書けなくても指示を出す" "$OUT" "## 圧縮で残す項目"
fi

echo "== SessionStart =="
write_state wt-test
touch -t "$(date -v-1H +%Y%m%d%H%M.%S)" "$R/tmp/state.md"
for src in startup resume clear; do
    run_ss "$(ss_json "$src" "$R")"
    assert_rc "S-1 [$src] rc 0" 0 "$RC"
    assert_empty "S-1 [$src] 何も出さない" "$OUT"
done

run_ss "$(ss_json compact "$R")"
assert_rc "S-2 rc 0" 0 "$RC"
assert_has "S-2 パス" "$OUT" "今の状態ファイル: $R/tmp/state.md"
assert_has "S-2 更新時刻" "$OUT" "更新"
assert_has "S-2 照合の案内" "$OUT" "push・PR・worker への指示の前に"
assert_has "S-2 決定の原文" "$OUT" "「X は Y にする」"
assert_has "S-2 次の一手" "$OUT" "KIWI-7"
assert_not_has "S-2 新しいので古さの行なし" "$OUT" "古い可能性"
assert_not_has "S-2 同じブランチなので別の作業の行なし" "$OUT" "別の作業の記録の可能性"

touch -t "$(date -v-25H +%Y%m%d%H%M.%S)" "$R/tmp/state.md"
run_ss "$(ss_json compact "$R")"
assert_has "S-3 25 時間前は古い可能性" "$OUT" "古い可能性"
assert_has "S-3 照合の案内は毎回" "$OUT" "push・PR・worker への指示の前に"

# 20,000 字の多バイトの本文。末尾にだけある印が出ないこと
python3 - "$R/tmp/state.md" <<'PY'
import sys
head = "---\ntype: State\ntitle: 長い\ndescription: 長い\nstatus: stable\ntask: T-1\nbranch: wt-test\n---\n## 次の一手\n"
open(sys.argv[1], "w", encoding="utf-8").write(head + "あ" * 20000 + "末尾の印\n")
PY
run_ss "$(ss_json compact "$R")"
assert_rc "S-4 rc 0" 0 "$RC"
assert_has "S-4 切った印" "$OUT" "（以下略。続きは上のパスを Read）"
assert_not_has "S-4 6,000 字より後ろは出ない" "$OUT" "末尾の印"
assert_under "S-4 1 万字未満" "$OUT" 10000
n_a="$(python3 -c 'import sys; print(sys.stdin.read().count("あ"))' <<<"$OUT")"
if [[ "$n_a" -gt 5000 && "$n_a" -le 6000 ]]; then pass "S-4 本文は 6,000 字まで（あ が ${n_a} 字）"; else fail "S-4 本文の字数（あ が ${n_a} 字）"; fi

rm -f "$R/tmp/state.md"
run_ss "$(ss_json compact "$R")"
assert_rc "S-5 無い rc 0" 0 "$RC"
assert_has "S-5 無い" "$OUT" "今の状態ファイル: $R/tmp/state.md（無い）"

write_state wt-test; chmod 000 "$R/tmp/state.md"
if cat "$R/tmp/state.md" >/dev/null 2>&1; then
    fail "前提: 権限 000 のファイルが読めてしまう（root で動いている？）"
else
    reset_log
    run_ss "$(ss_json compact "$R")"
    assert_rc "S-6 読めない rc 0" 0 "$RC"
    assert_has "S-6 読めない" "$OUT" "（読めない）"
    assert_not_has "S-6 本文を出さない" "$OUT" "「X は Y にする」"
    log_has "S-6 ログに 1 行" "hook-compact-state.sh"
fi
chmod 644 "$R/tmp/state.md"

reset_log
run_ss "$(ss_json compact "$BASE/nogit")"
assert_rc "S-7 git の外 rc 0" 0 "$RC"
assert_empty "S-7 git の外は何も出さない" "$OUT"
log_has "S-7 ログに 1 行" "hook-compact-state.sh"

run_ss "not json"
assert_rc "S-7b JSON でない rc 0" 0 "$RC"
assert_empty "S-7b JSON でないと何も出さない" "$OUT"

reset_log
run_ss '{"hook_event_name":"SessionStart","source":"compact"}'
assert_rc "S-7c cwd が無い rc 0" 0 "$RC"
assert_empty "S-7c cwd が無いと何も出さない" "$OUT"
log_has "S-7c ログに cwd の読み損ないを残す" "error=input-cwd"

echo "== 読み取りの境界 =="
mkdir -p "$BASE/outside"
printf 'SECRET-WORD-9\n' >"$BASE/outside/secret"
rm -f "$R/tmp/state.md"; ln -s "$BASE/outside/secret" "$R/tmp/state.md"
reset_log
run_ss "$(ss_json compact "$R")"
assert_rc "B-1 symlink rc 0" 0 "$RC"
assert_has "B-1 symlink は読まない" "$OUT" "（読まない:"
assert_not_has "B-1 symlink の先を出さない" "$OUT" "SECRET-WORD-9"
log_has "B-1 ログに 1 行" "hook-compact-state.sh"
rm -f "$R/tmp/state.md"
# repo の tmp/ の中を指す symlink（repo の外の検査では捕まらず、symlink の拒否だけが捕まえる）
printf 'INSIDE-WORD-3\n' >"$R/tmp/real.md"
ln -s "$R/tmp/real.md" "$R/tmp/state.md"
run_ss "$(ss_json compact "$R")"
assert_has "B-1b tmp/ の中を指す symlink も読まない" "$OUT" "（読まない: symlink）"
assert_not_has "B-1b symlink の先を出さない" "$OUT" "INSIDE-WORD-3"
rm -f "$R/tmp/state.md" "$R/tmp/real.md"

# 通常のファイルでない（ディレクトリ・FIFO）。FIFO を開くと書き手が来るまで固まる
mkdir "$R/tmp/state.md"
run_ss "$(ss_json compact "$R")"
assert_has "B-5 ディレクトリは読まない" "$OUT" "（読まない: 通常のファイルでない）"
rmdir "$R/tmp/state.md"
mkfifo "$R/tmp/state.md"
# 判定が外れると hook の子の python が open で固まる。alarm は直接の子しか止めないので、新しいプロセスグループで
# 起こし、時間切れでグループごと止める（固まったまま $(...) が待ち続けないように）
OUT="$(ss_json compact "$R" | perl -e 'my $p = fork; if (!$p) { setpgrp(0, 0); exec @ARGV; exit 127 }
    $SIG{ALRM} = sub { kill "KILL", -$p; exit 124 }; alarm 20; waitpid($p, 0); exit($? >> 8)' bash "$SS" 2>/dev/null)"; RC=$?
assert_rc "B-5 FIFO でも固まらず rc 0" 0 "$RC"
assert_has "B-5 FIFO は読まない" "$OUT" "（読まない: 通常のファイルでない）"
rm -f "$R/tmp/state.md"

make_repo r2
rmdir "$R/tmp"
mkdir -p "$BASE/outside/tmpdir"
printf -- '---\ntype: State\ntitle: x\ndescription: x\nstatus: stable\ntask: T\nbranch: wt-test\n---\nSECRET-WORD-9\n' >"$BASE/outside/tmpdir/state.md"
ln -s "$BASE/outside/tmpdir" "$R/tmp"
run_ss "$(ss_json compact "$R")"
assert_has "B-2 repo の外の tmp は読まない" "$OUT" "（読まない: repo の tmp/ の外）"
assert_not_has "B-2 repo の外の本文を出さない" "$OUT" "SECRET-WORD-9"

make_repo r3
write_state wt-test
(cd "$R" && "$REAL_GIT" add -f tmp/state.md && "$REAL_GIT" -c user.email=t@example.invalid -c user.name=t commit -q -m track)
run_ss "$(ss_json compact "$R")"
assert_has "B-3 追跡済みは読まない" "$OUT" "（読まない: git に追跡されている）"
assert_not_has "B-3 追跡済みの本文を出さない" "$OUT" "「X は Y にする」"

# ls-files だけ rc=128 を返す偽の git。ほかの呼び出しは本物に渡す
make_repo r4
write_state wt-test
mkdir -p "$BASE/fakegit"
cat >"$BASE/fakegit/git" <<EOF
#!/bin/bash
for a in "\$@"; do [ "\$a" = ls-files ] && exit 128; done
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$BASE/fakegit/git"
OUT="$(ss_json compact "$R" | PATH="$BASE/fakegit:$PATH" bash "$SS" 2>/dev/null)"; RC=$?
assert_rc "B-4 追跡の確認の失敗 rc 0" 0 "$RC"
assert_has "B-4 追跡の確認の失敗は読まない" "$OUT" "（読まない: 追跡の確認に失敗）"
assert_not_has "B-4 追跡の確認の失敗で本文を出さない" "$OUT" "「X は Y にする」"

echo "== 書けない一時領域 =="
# bash 3.2 のヒアドキュメントは一時ファイルを使うので、一時ファイルを作れないと黙って空になる（TMPDIR に書けないだけなら
# /tmp に逃げるので、sandbox-exec で書き込みをログの置き場と /dev 以外すべて禁じる）。/bin/bash で起動する
make_repo r11
write_state wt-test
mkdir -p "$LOGD"
SB_PROFILE="(version 1)(allow default)(deny file-write*)(allow file-write* (subpath \"$LOGD\") (subpath \"/dev\"))"
probe="$(sandbox-exec -p "$SB_PROFILE" /bin/bash -c 'cat <<EOF
heredoc-ok
EOF' 2>/dev/null)"
if command -v sandbox-exec >/dev/null 2>&1 && [[ "$probe" != "heredoc-ok" ]]; then
    OUT="$(pre_json "$R" | sandbox-exec -p "$SB_PROFILE" /bin/bash "$PRE" 2>/dev/null)"; RC=$?
    assert_rc "T-6 一時ファイルを作れなくても PreCompact は rc 0" 0 "$RC"
    assert_has "T-6 一時ファイルを作れなくても要約の指示を出す" "$OUT" "## 圧縮で残す項目"
    reset_log
    OUT="$(ss_json compact "$R" | sandbox-exec -p "$SB_PROFILE" /bin/bash "$SS" 2>/dev/null)"; RC=$?
    assert_rc "T-7 一時ファイルを作れなくても SessionStart は rc 0" 0 "$RC"
    assert_not_has "T-7 プログラムを読めないときは本文を出さない" "$OUT" "「X は Y にする」"
    log_has "T-7 プログラムを読めないことをログに残す" "error=program"
else
    echo "[SKIP] T-6・T-7 sandbox-exec が無い、または一時ファイルを作れなくてもヒアドキュメントが失敗しない"
fi

echo "== 大文字・小文字の違う綴りの追跡 =="
# 大小を区別しないファイルシステム（macOS の既定）では tmp/State.md と tmp/state.md は同じ実体
make_repo r9
mkdir -p "$R/tmp"
printf 'CASE-PROBE\n' >"$R/tmp/State.md"
if [[ "$(cat "$R/tmp/state.md" 2>/dev/null)" == "CASE-PROBE" ]]; then
    rm -f "$R/tmp/State.md"
    write_state wt-test
    mv "$R/tmp/state.md" "$R/tmp/x.md" && mv "$R/tmp/x.md" "$R/tmp/State.md"
    (cd "$R" && "$REAL_GIT" add -f tmp/State.md && "$REAL_GIT" -c user.email=t@example.invalid -c user.name=t commit -q -m track)
    run_ss "$(ss_json compact "$R")"
    assert_has "T-4 別の綴りで追跡された同じ実体は読まない" "$OUT" "（読まない: git に追跡されている）"
    assert_not_has "T-4 別の綴りで追跡された本文を出さない" "$OUT" "「X は Y にする」"
else
    echo "[SKIP] T-4 大小を区別するファイルシステム（同じ実体を作れない）"
fi
# 綴りが一致しても別の実体なら読む（大小を区別する環境の共存の代わりに、ls-files が別の実体のパスと作業ツリーに無いパスを返す偽の git で突く）
make_repo r10
write_state wt-test
printf 'OTHER-COPY\n' >"$R/tmp/other-copy.md"
mkdir -p "$BASE/listgit"
cat >"$BASE/listgit/git" <<EOF
#!/bin/bash
for a in "\$@"; do [ "\$a" = ls-files ] && { printf 'tmp/missing.md\0tmp/other-copy.md\0'; exit 0; }; done
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$BASE/listgit/git"
OUT="$(ss_json compact "$R" | PATH="$BASE/listgit:$PATH" bash "$SS" 2>/dev/null)"; RC=$?
assert_rc "T-5 別の実体の一致 rc 0" 0 "$RC"
assert_has "T-5 一致したパスが別の実体なら本文を出す" "$OUT" "「X は Y にする」"

echo "== 確かめた後の差し替え =="
# 検査（lstat・realpath）と open の間の窓を、ls-files を呼んだ偽の git の中で決定的に作る。差し替えの後は rc=1（未追跡）。
# 判定は「repo の外の目印の語が出ない」だけにする。追跡の確認が open の後にある版では、差し替えは開いた後に起き、
# fd は元のファイルを指したまま読むので、拒否にはならない（漏れないことだけが不変）
mkdir -p "$BASE/outside2/dir"
printf 'OUTSIDE-380\n' >"$BASE/outside2/secret"
printf -- '---\ntype: State\ntitle: x\ndescription: x\nstatus: stable\ntask: T\nbranch: wt-test\n---\nOUTSIDE-380\n' >"$BASE/outside2/dir/state.md"
mkdir -p "$BASE/swapgit"
cat >"$BASE/swapgit/git" <<EOF
#!/bin/bash
for a in "\$@"; do
    if [ "\$a" = ls-files ]; then
        case "\$SWAP_MODE" in
            file) rm -f "\$SWAP_ROOT/tmp/state.md"; ln -s "$BASE/outside2/secret" "\$SWAP_ROOT/tmp/state.md" ;;
            dir) mv "\$SWAP_ROOT/tmp" "\$SWAP_ROOT/tmp.bak"; ln -s "$BASE/outside2/dir" "\$SWAP_ROOT/tmp" ;;
        esac
        exit 1
    fi
done
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$BASE/swapgit/git"
for mode in file dir; do
    make_repo "rs-$mode"
    write_state wt-test
    OUT="$(ss_json compact "$R" | SWAP_MODE="$mode" SWAP_ROOT="$R" PATH="$BASE/swapgit:$PATH" bash "$SS" 2>/dev/null)"; RC=$?
    assert_rc "T-1 [$mode] 差し替えでも rc 0" 0 "$RC"
    assert_not_has "T-1 [$mode] 確かめた後に差し替えた repo の外の本文を出さない" "$OUT" "OUTSIDE-380"
done

echo "== 読む量の上限と改行 =="
make_repo r8
write_state wt-test
python3 - "$R/tmp/state.md" <<'PY'
import sys
with open(sys.argv[1], "a", encoding="utf-8") as fp:
    fp.write("x" * 200000 + "\n")
PY
reset_log
run_ss "$(ss_json compact "$R")"
assert_has "T-2 大きいファイルも先頭は出す" "$OUT" "「X は Y にする」"
assert_has "T-2 大きいファイルは切り詰める" "$OUT" "（以下略。続きは上のパスを Read）"
log_has "T-2 読む量は上限 + 1 バイトまで" "read_bytes=65537"
python3 - "$R/tmp/state.md" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read().split("x" * 10)[0]
open(p, "w", encoding="utf-8", newline="").write(s.replace("\n", "\r\n"))
PY
run_ss "$(ss_json compact "$R")"
assert_has "T-3 CRLF でも本文を出す" "$OUT" "「X は Y にする」"
assert_not_has "T-3 CRLF でも同じブランチなら別の作業の行なし" "$OUT" "別の作業の記録の可能性"

echo "== 別の作業の記録 =="
make_repo r5
write_state other-branch
run_ss "$(ss_json compact "$R")"
assert_has "W-1 ブランチ違いは別の作業の行" "$OUT" "別の作業の記録の可能性"
assert_has "W-1 ブランチ違いでも本文は出す" "$OUT" "「X は Y にする」"
write_state -
run_ss "$(ss_json compact "$R")"
assert_has "W-2 branch が無いと別の作業の行" "$OUT" "別の作業の記録の可能性"
write_state wt-test
run_ss "$(ss_json compact "$R")"
assert_not_has "W-3 同じブランチは別の作業の行なし" "$OUT" "別の作業の記録の可能性"

echo "== 2 本のパスの一致 =="
make_repo r6
write_state wt-test
run_pre "$(pre_json "$R/sub/dir")"
assert_has "M-1 PreCompact はサブディレクトリから repo のルートの tmp/state.md" "$OUT" "$R/tmp/state.md"
run_ss "$(ss_json compact "$R/sub/dir")"
assert_has "M-1 SessionStart もサブディレクトリから同じパス" "$OUT" "今の状態ファイル: $R/tmp/state.md"
R6="$R"
make_repo r7
run_pre "$(pre_json "$R")"
assert_has "M-2 別の repo では別のパス（PreCompact）" "$OUT" "$R/tmp/state.md"
assert_not_has "M-2 別の repo では前の repo のパスを出さない" "$OUT" "$R6/tmp/state.md"
run_ss "$(ss_json compact "$R")"
assert_has "M-2 別の repo では別のパス（SessionStart）" "$OUT" "今の状態ファイル: $R/tmp/state.md"

echo
echo "${pass_count} passed / ${fail_count} failed"
[[ "$fail_count" -eq 0 ]] || exit 1
