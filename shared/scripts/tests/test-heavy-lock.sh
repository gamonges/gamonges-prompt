#!/usr/bin/env bash
# heavy-lock.sh（マシン全体の重い処理のロック）の挙動テスト。
#
# 守りたいのは次の 4 つ。どれも壊れても子のコマンドは普通に走るので、普段の操作では気づけない
# （気づくのは、重い処理が重なって PC が落ちたとき）:
#   - 同じ枠を取る処理は 1 本ずつ走る。repo 側のロック（同じ slot ファイルを flock で取る）とも取り合う
#   - 入れ子・repo 側のロックで固まらない
#   - PR 作成後の検査（hook-pr-local-checks.sh）の LOCK の契約を満たす（子として走らせ・TERM を子のグループへ・孫まで待つ）
#   - 待ちすぎたら止まり、何を待っていたかが分かる
#
# 子は sleep などの偽の処理だけを使う（重い処理は流さない）。
# 起動: bash shared/scripts/tests/test-heavy-lock.sh

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red で全件の失敗を確かめられない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
HL="${HEAVY_LOCK_UNDER_TEST:-$REPO_ROOT/shared/scripts/heavy-lock.sh}"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'
pass_count=0
fail_count=0
pass() { echo -e "${GREEN}PASS${NC} $1"; pass_count=$((pass_count + 1)); }
fail() { echo -e "${RED}FAIL${NC} $1"; [ -n "${2:-}" ] && echo "     $2"; fail_count=$((fail_count + 1)); }
assert_eq() {  # $1=名前 $2=期待 $3=実際
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "期待: [$2] 実際: [$3]"; fi
}
assert_contains() {  # $1=名前 $2=対象 $3=含むべき文字列
    case "$2" in *"$3"*) pass "$1" ;; *) fail "$1" "[$3] を含まない: $(printf '%s' "$2" | head -c 600)" ;; esac
}
assert_not_contains() {
    case "$2" in *"$3"*) fail "$1" "[$3] を含む: $(printf '%s' "$2" | head -c 600)" ;; *) pass "$1" ;; esac
}

command -v lockf >/dev/null 2>&1 || { echo "lockf が要る（macOS 標準）" >&2; exit 1; }

WORK="$(cd "$(mktemp -d)" && pwd -P)"
MARK="heavy-lock-test-marker-$$"
cleanup() {
    pkill -f "$MARK" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

export HEAVY_LOCK_CONFIG_DIR="$WORK/conf"
export HEAVY_LOCK_DIR="$WORK/locks"
unset HEAVY_LOCK_HELD HEAVY_LOCK_TIMEOUT
mkdir -p "$HEAVY_LOCK_CONFIG_DIR"

# wait_for <秒> <ファイル>: ファイルができるまで待つ（0.1 秒刻み）。できなければ 1
wait_for() {
    local n=$(($1 * 10))
    while [ ! -e "$2" ] && [ "$n" -gt 0 ]; do sleep 0.1; n=$((n - 1)); done
    [ -e "$2" ]
}
# wait_gone <秒> <pid>: プロセスが消えるまで待つ
wait_gone() {
    local n=$(($1 * 10))
    while kill -0 "$2" 2>/dev/null && [ "$n" -gt 0 ]; do sleep 0.1; n=$((n - 1)); done
    ! kill -0 "$2" 2>/dev/null
}
# try_slot: repo 側のロック（backend の heavy-task-lock.sh）と同じ取り方で slot-0 を一瞬だけ試す。取れたら 0
try_slot() {
    mkdir -p "$HEAVY_LOCK_DIR"
    bash -c 'exec 9>>"$1/slot-0.lock"; lockf -s -t 0 9' _ "$HEAVY_LOCK_DIR" 2>/dev/null
}
reset() {
    pkill -f "$MARK" 2>/dev/null || true
    sleep 0.2
    rm -rf "$HEAVY_LOCK_DIR" "$WORK/t"
    rm -f "$HEAVY_LOCK_CONFIG_DIR/lock.conf"
    mkdir -p "$WORK/t"
}

T="$WORK/t"

# --- HLK-1: 2 本は 1 本ずつ走る ---
reset
bash "$HL" sh -c 'touch "$1/a.start"; sleep 2; touch "$1/a.end" # '"$MARK" _ "$T" >/dev/null 2>&1 &
a=$!
wait_for 5 "$T/a.start"
bash "$HL" sh -c 'if [ -e "$1/a.end" ]; then touch "$1/b.after"; else touch "$1/b.overlap"; fi' _ "$T" >/dev/null 2>&1
wait "$a"
assert_eq "HLK-1 2 本目は 1 本目の終了後に始まる" "after" "$([ -e "$T/b.after" ] && echo after || echo overlap)"

# --- HLK-2: repo 側のロック（同じ slot ファイル・同じ flock）と取り合う ---
reset
mkdir -p "$HEAVY_LOCK_DIR"
bash -c 'exec 9>>"$1/slot-0.lock"; lockf -s -t 0 9 || exit 9; touch "$2/held"; sleep 2; touch "$2/released" # '"$MARK" _ "$HEAVY_LOCK_DIR" "$T" &
holder=$!
wait_for 5 "$T/held"
bash "$HL" sh -c 'if [ -e "$1/released" ]; then touch "$1/after"; else touch "$1/overlap"; fi' _ "$T" >/dev/null 2>&1
wait "$holder"
assert_eq "HLK-2a repo 側のロックが持つ間は待つ" "after" "$([ -e "$T/after" ] && echo after || echo overlap)"
bash "$HL" sh -c 'touch "$1/held2"; sleep 2 # '"$MARK" _ "$T" >/dev/null 2>&1 &
h2=$!
wait_for 5 "$T/held2"
if try_slot; then r=taken; else r=blocked; fi
assert_eq "HLK-2b heavy-lock が持つ間は repo 側のロックが取れない" "blocked" "$r"
wait "$h2"
if try_slot; then r=taken; else r=blocked; fi
assert_eq "HLK-2c 終わったら枠が空く" "taken" "$r"

# --- HLK-3: 時間切れは exit 75 で、持ち主が分かる ---
reset
bash "$HL" sh -c 'touch "$1/h"; sleep 4 # holder-'"$MARK" _ "$T" >/dev/null 2>&1 &
h3=$!
wait_for 5 "$T/h"
err="$(HEAVY_LOCK_TIMEOUT=2 bash "$HL" true 2>&1 >/dev/null)"
rc=$?
assert_eq "HLK-3a 時間切れは exit 75" "75" "$rc"
assert_contains "HLK-3b 待っていた持ち主の cmd が出る" "$err" "holder-$MARK"
wait "$h3"

# --- HLK-4: 入れ子は待たない。印を外すと待つ ---
reset
HEAVY_LOCK_TIMEOUT=3 bash "$HL" bash "$HL" sh -c 'touch "$1/nested"' _ "$T" >/dev/null 2>&1
rc=$?
assert_eq "HLK-4a 入れ子の heavy-lock は待たずに走る" "0:yes" "$rc:$([ -e "$T/nested" ] && echo yes || echo no)"
HEAVY_LOCK_TIMEOUT=2 bash "$HL" env -u HEAVY_LOCK_HELD bash "$HL" true >/dev/null 2>&1
rc=$?
assert_eq "HLK-4b 印（HEAVY_LOCK_HELD）を外すと待って時間切れ（印が効いていることの確かめ）" "75" "$rc"

# --- HLK-5: CHILD_ENV が子に入る。不正な名前は無視 ---
reset
printf '%s\n' 'CHILD_ENV=FOO_LOCK=0' 'CHILD_ENV=BAD-NAME=x' 'CHILD_ENV=BAR_LOCK=a b' >"$HEAVY_LOCK_CONFIG_DIR/lock.conf"
bash "$HL" sh -c 'printf "%s|%s" "${FOO_LOCK-unset}" "${BAR_LOCK-unset}" >"$1/env"; env >"$1/envall"' _ "$T" >/dev/null 2>&1
assert_eq "HLK-5a CHILD_ENV の値が子の環境に入る" "0|a b" "$(cat "$T/env" 2>/dev/null)"
assert_not_contains "HLK-5b 不正な名前の行は無視する" "$(cat "$T/envall" 2>/dev/null)" "BAD-NAME"

# --- HLK-6: pr-local-checks の起動の写し（shared/scripts/hook-pr-local-checks.sh の LOCK の起動と同じ形） ---
reset
cat >"$T/inner.sh" <<'EOF'
d="$2"
trap 'touch "$d/termed"; exit 143' TERM
ps -o pgid= -p $$ | tr -d ' ' >"$d/inner.pgid"
touch "$d/ran"
while :; do sleep 0.2; done
EOF
lockstr="bash $HL"
(
    set -m
    read -r -a lockw <<<"$lockstr"
    "${lockw[@]}" /bin/bash "$T/inner.sh" --inner "$T" "$MARK" </dev/null >"$T/lock.log" 2>&1 &
    echo $! >"$T/lock.pid"
    wait $!
) &
wait_for 5 "$T/ran"
assert_eq "HLK-6a 絶対パスの LOCK で内側が起動する" "yes" "$([ -e "$T/ran" ] && echo yes || echo no)"
lp="$(cat "$T/lock.pid")"
assert_eq "HLK-6b 内側はロックと別のプロセスグループ" "differ" "$([ "$(cat "$T/inner.pgid")" != "$lp" ] && echo differ || echo same)"
kill -TERM -- "-$lp" 2>/dev/null
wait_gone 5 "$lp"
assert_eq "HLK-6c ロックのグループへの TERM が内側へ転送される" "yes" "$([ -e "$T/termed" ] && echo yes || echo no)"
if try_slot; then r=taken; else r=blocked; fi
assert_eq "HLK-6d 止めた後に枠が空く" "taken" "$r"
rm -f "$T/ran"
(
    read -r -a lockw <<<'bash ~/.claude/scripts/heavy-lock.sh'
    HOME="$WORK/nohome" "${lockw[@]}" /bin/bash "$T/inner.sh" --inner "$T" </dev/null >/dev/null 2>&1
)
assert_eq "HLK-6e ~ で書いた LOCK は起動しない（README に絶対パスを書く理由）" "no" "$([ -e "$T/ran" ] && echo yes || echo no)"

# --- HLK-7: 子が終わっても孫が生きている間は枠を持つ ---
reset
bash "$HL" sh -c '(sleep 2; touch "$1/grandchild.done") >/dev/null 2>&1 & exit 0' _ "$T" >/dev/null 2>&1
assert_eq "HLK-7 ロックは孫の終了まで待ってから戻る" "yes" "$([ -e "$T/grandchild.done" ] && echo yes || echo no)"

# --- HLK-8: 子の終了コードを返す ---
reset
bash "$HL" true >/dev/null 2>&1
r0=$?
bash "$HL" sh -c 'exit 3' >/dev/null 2>&1
r3=$?
assert_eq "HLK-8 子の終了コードがそのまま返る" "0 3" "$r0 $r3"

# --- HLK-9: --status ---
reset
bash "$HL" sh -c 'touch "$1/h"; sleep 4 # holder-'"$MARK" _ "$T" >/dev/null 2>&1 &
h9=$!
wait_for 5 "$T/h"
HEAVY_LOCK_TIMEOUT=10 bash "$HL" sh -c 'true # waiter-'"$MARK" >/dev/null 2>&1 &
w9=$!
sleep 1
st="$(bash "$HL" --status 2>&1)"
assert_contains "HLK-9a 持ち主の cmd が出る" "$st" "holder-$MARK"
assert_contains "HLK-9b 待っている者の cmd が出る" "$st" "waiter-$MARK"
wait "$h9" "$w9"
echo "12:00:00 pid=1 cwd=/x cmd=stale-$MARK" >"$HEAVY_LOCK_DIR/slot-0.owner"
st="$(bash "$HL" --status 2>&1)"
assert_contains "HLK-9c 枠が空いていれば「空き」" "$st" "空き"
assert_not_contains "HLK-9d 古い owner は持ち主として出さない" "$st" "stale-$MARK"
assert_not_contains "HLK-9e 終わった待ち手は出さない" "$st" "waiter-$MARK"

# --- HLK-10: 設定ファイルは source しない ---
reset
printf '%s\n' "TIMEOUT=\$(touch $T/pwned)" "EVIL=\$(touch $T/pwned2)" "CHILD_ENV=X=\$(touch $T/pwned3)" >"$HEAVY_LOCK_CONFIG_DIR/lock.conf"
bash "$HL" true >/dev/null 2>&1
pwned=none
for f in "$T"/pwned*; do [ -e "$f" ] && pwned="$f"; done
assert_eq "HLK-10 設定の値は実行されない" "none" "$pwned"

echo
echo "${pass_count} passed / ${fail_count} failed"
[[ "$fail_count" -eq 0 ]] || exit 1
