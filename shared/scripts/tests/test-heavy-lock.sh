#!/usr/bin/env bash
# heavy-lock.sh（マシン全体の重い処理のロック）の挙動テスト。
#
# 守りたいのは次の 4 つ。どれも壊れても子のコマンドは普通に走るので、普段の操作では気づけない
# （気づくのは、重い処理が重なって PC が落ちたとき）:
#   - 同じ枠を取る処理は 1 本ずつ走る。repo 側のロック（同じ slot ファイルを flock で取る）とも取り合う
#   - 入れ子・repo 側のロックで固まらない
#   - PR 作成後の検査（hook-pr-local-checks.sh）の LOCK の契約を満たす（子として走らせ・TERM を子のグループへ・孫まで待つ）
#   - 待ちすぎたら止まり、何を待っていたかが分かる。置き場所の誤りは待たずに止まる
#
# 子は sleep などの偽の処理だけを使う（重い処理は流さない）。持ち主は目印ファイルが消えるまで枠を持つ形にし、
# テストが目印を消して解放する（時間で解放すると、負荷で順序が入れ替わって不安定になる）。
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
    chmod -R u+rwx "$WORK" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

export HEAVY_LOCK_CONFIG_DIR="$WORK/conf"
export HEAVY_LOCK_DIR="$WORK/locks"
unset HEAVY_LOCK_HELD HEAVY_LOCK_TIMEOUT HEAVY_LOCK_TEST_SPAWN_DELAY
mkdir -p "$HEAVY_LOCK_CONFIG_DIR"

# wait_for <秒> <ファイル> <何を待つか>: ファイルができるまで待つ（0.1 秒刻み）。できなければ fail にして 1
wait_for() {
    local n=$(($1 * 10))
    while [ ! -e "$2" ] && [ "$n" -gt 0 ]; do sleep 0.1; n=$((n - 1)); done
    [ -e "$2" ] && return 0
    fail "待ちの前提: ${3}（$2 ができなかった）"
    return 1
}
# wait_glob <秒> <glob> <何を待つか>: glob に一致するファイルができるまで待つ
wait_glob() {
    local n=$(($1 * 10)) f
    while [ "$n" -gt 0 ]; do
        for f in $2; do [ -e "$f" ] && return 0; done
        sleep 0.1
        n=$((n - 1))
    done
    fail "待ちの前提: ${3}（$2 ができなかった）"
    return 1
}
# wait_gone <秒> <pid>: プロセスが消えるまで待つ
wait_gone() {
    local n=$(($1 * 10))
    while kill -0 "$2" 2>/dev/null && [ "$n" -gt 0 ]; do sleep 0.1; n=$((n - 1)); done
    ! kill -0 "$2" 2>/dev/null
}
# try_slot: repo 側のロック（同じ slot ファイルを flock で取る）と同じ取り方で slot-0 を一瞬だけ試す。取れたら 0
try_slot() {
    mkdir -p "$HEAVY_LOCK_DIR"
    bash -c 'exec 9>>"$1/slot-0.lock"; lockf -s -t 0 9' _ "$HEAVY_LOCK_DIR" 2>/dev/null
}
# hold <名前>: heavy-lock で枠を持つ持ち主を起動する。$T/<名前>.held ができてから戻り、$T/<名前>.release を消すまで持つ
hold() {
    touch "$T/$1.release"
    bash "$HL" sh -c 'touch "$1.held"; while [ -e "$1.release" ]; do sleep 0.1; done # holder-'"$1-$MARK" _ "$T/$1" >/dev/null 2>&1 &
    HOLDER=$!
    wait_for 10 "$T/$1.held" "持ち主 $1 の起動"
}
release() { rm -f "$T/$1.release"; }
reset() {
    pkill -f "$MARK" 2>/dev/null || true
    sleep 0.2
    chmod -R u+rwx "$WORK" 2>/dev/null
    rm -rf "$HEAVY_LOCK_DIR" "$WORK/t"
    rm -f "$HEAVY_LOCK_CONFIG_DIR/lock.conf"
    mkdir -p "$WORK/t"
}

T="$WORK/t"

# --- HLK-1: 2 本は 1 本ずつ走る ---
reset
hold a
bash "$HL" sh -c 'if [ -e "$1/a.release" ]; then touch "$1/b.overlap"; else touch "$1/b.after"; fi' _ "$T" >/dev/null 2>&1 &
b=$!
wait_glob 10 "$HEAVY_LOCK_DIR/wait-*.info" "2 本目の待ち"
release a
wait "$HOLDER" "$b"
assert_eq "HLK-1 2 本目は 1 本目の終了後に始まる" "after" "$([ -e "$T/b.after" ] && echo after || echo overlap)"

# --- HLK-2: repo 側のロック（同じ slot ファイル・同じ flock）と取り合う ---
reset
mkdir -p "$HEAVY_LOCK_DIR"
touch "$T/r.release"
bash -c 'exec 9>>"$1/slot-0.lock"; lockf -s -t 0 9 || exit 9; touch "$2/r.held"; while [ -e "$2/r.release" ]; do sleep 0.1; done # '"$MARK" _ "$HEAVY_LOCK_DIR" "$T" &
repo=$!
wait_for 10 "$T/r.held" "repo 側の持ち主の起動"
bash "$HL" sh -c 'if [ -e "$1/r.release" ]; then touch "$1/overlap"; else touch "$1/after"; fi' _ "$T" >/dev/null 2>&1 &
c=$!
wait_glob 10 "$HEAVY_LOCK_DIR/wait-*.info" "heavy-lock の待ち"
rm -f "$T/r.release"
wait "$repo" "$c"
assert_eq "HLK-2a repo 側のロックが持つ間は待つ" "after" "$([ -e "$T/after" ] && echo after || echo overlap)"
hold h2
if try_slot; then r=taken; else r=blocked; fi
assert_eq "HLK-2b heavy-lock が持つ間は repo 側のロックが取れない" "blocked" "$r"
release h2
wait "$HOLDER"
if try_slot; then r=taken; else r=blocked; fi
assert_eq "HLK-2c 終わったら枠が空く" "taken" "$r"

# --- HLK-3: 時間切れは exit 75 で、持ち主と次の操作が分かる ---
reset
hold h3
err="$(HEAVY_LOCK_TIMEOUT=2 bash "$HL" true 2>&1 >/dev/null)"
rc=$?
assert_eq "HLK-3a 時間切れは exit 75" "75" "$rc"
assert_contains "HLK-3b 待っていた持ち主の cmd が出る" "$err" "holder-h3-$MARK"
assert_contains "HLK-3c 次の操作が出る" "$err" "ユーザーに状況を報告"
release h3
wait "$HOLDER"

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
if wait_for 10 "$T/ran" "絶対パスの LOCK での内側の起動"; then
    pass "HLK-6a 絶対パスの LOCK で内側が起動する"
fi
lp="$(cat "$T/lock.pid")"
assert_eq "HLK-6b 内側はロックと別のプロセスグループ" "differ" "$([ "$(cat "$T/inner.pgid" 2>/dev/null)" != "$lp" ] && echo differ || echo same)"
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
hold h9
HEAVY_LOCK_TIMEOUT=30 bash "$HL" sh -c 'true # waiter-'"$MARK" >/dev/null 2>&1 &
w9=$!
wait_glob 10 "$HEAVY_LOCK_DIR/wait-*.info" "待ち手の待ち"
st="$(bash "$HL" --status 2>&1)"
assert_contains "HLK-9a 持ち主の cmd が出る" "$st" "holder-h9-$MARK"
assert_contains "HLK-9b 待っている者の cmd が出る" "$st" "waiter-$MARK"
release h9
wait "$HOLDER" "$w9"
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

# --- HLK-11: 子の起動直後・trap の差し替えの前に親だけへ TERM が届いても、子へ転送する ---
reset
cat >"$T/child.sh" <<'EOF'
d="$1"
trap 'touch "$d/child.termed"; while [ -e "$d/child.release" ]; do sleep 0.1; done; exit 143' TERM
touch "$d/child.started"
while :; do sleep 0.1; done
EOF
touch "$T/child.release"
HEAVY_LOCK_TEST_SPAWN_DELAY="$T/spawned" bash "$HL" /bin/bash "$T/child.sh" "$T" "$MARK" >/dev/null 2>&1 &
lk=$!
if wait_for 10 "$T/spawned" "ロックが子を起動して trap の差し替えの前で止まる"; then
    kill -TERM "$lk"
    wait_for 10 "$T/child.termed" "子への TERM の転送" && pass "HLK-11a 差し替えの前の TERM が子のグループへ転送される"
    if try_slot; then r=taken; else r=blocked; fi
    assert_eq "HLK-11b TERM を受けた子が終わるまで枠を持つ" "blocked" "$r"
fi
rm -f "$T/child.release"
wait_gone 10 "$lk"
if try_slot; then r=taken; else r=blocked; fi
assert_eq "HLK-11c 子が終わったら枠が空く" "taken" "$r"

# --- HLK-12: 入れ子・lockf も flock も無い経路でも、先頭の代入を渡せる ---
reset
out="$(HEAVY_LOCK_HELD=1 bash "$HL" FOO=nested sh -c 'echo "$FOO"' 2>/dev/null)"
assert_eq "HLK-12a 入れ子で先頭の代入が子に入る" "nested" "$out"
mkdir -p "$T/nolockbin"
for c in sh env mkdir date cat sed sleep rm printf; do p="$(command -v "$c")" && ln -sf "$p" "$T/nolockbin/$c"; done
out="$(PATH="$T/nolockbin" /bin/bash "$HL" FOO=nolock sh -c 'echo "$FOO"' 2>/dev/null)"
assert_eq "HLK-12b lockf も flock も無い経路で先頭の代入が子に入る" "nolock" "$out"

# --- HLK-13: 置き場所の誤りは待たずに exit 78 で止まる ---
reset
mkdir -p "$T/ro"
chmod 500 "$T/ro"
for mode in run status; do
    if [ "$mode" = run ]; then
        err="$(HEAVY_LOCK_DIR="$T/ro/locks" HEAVY_LOCK_TIMEOUT=5 bash "$HL" true 2>&1)"
    else
        err="$(HEAVY_LOCK_DIR="$T/ro/locks" bash "$HL" --status 2>&1)"
    fi
    rc=$?
    assert_eq "HLK-13a 作れない置き場所は exit 78（${mode}）" "78" "$rc"
    assert_contains "HLK-13b 作れない置き場所を名指しする（${mode}）" "$err" "$T/ro/locks"
done
mkdir -p "$T/rw"
touch "$T/rw/slot-0.lock"
chmod 000 "$T/rw/slot-0.lock"
for mode in run status; do
    if [ "$mode" = run ]; then
        err="$(HEAVY_LOCK_DIR="$T/rw" HEAVY_LOCK_TIMEOUT=5 bash "$HL" true 2>&1)"
    else
        err="$(HEAVY_LOCK_DIR="$T/rw" bash "$HL" --status 2>&1)"
    fi
    rc=$?
    assert_eq "HLK-13c 開けない slot ファイルは exit 78（${mode}）" "78" "$rc"
    assert_contains "HLK-13d 開けない slot ファイルを名指しする（${mode}）" "$err" "$T/rw/slot-0.lock"
done
chmod 600 "$T/rw/slot-0.lock"

# --- HLK-14: lock.conf の読み方（コメント・\r・= の無い行）。相対の置き場所に化けても repo を汚さないよう一時ディレクトリで走らせる ---
reset
printf 'LOCK_DIR=%s   # repo 側のロックと同じ置き場所\n' "$T/c1" >"$HEAVY_LOCK_CONFIG_DIR/lock.conf"
st="$(cd "$T" && env -u HEAVY_LOCK_DIR bash "$HL" --status 2>&1 | head -1)"
assert_contains "HLK-14a 行末のコメントを落とす" "$st" "置き場所: $T/c1（"
printf 'LOCK_DIR=%s\r\n' "$T/c2" >"$HEAVY_LOCK_CONFIG_DIR/lock.conf"
st="$(cd "$T" && env -u HEAVY_LOCK_DIR bash "$HL" --status 2>&1 | head -1)"
assert_contains "HLK-14b 行末の \\r を落とす" "$st" "置き場所: $T/c2（"
printf 'LOCK_DIR\nSLOTS\n' >"$HEAVY_LOCK_CONFIG_DIR/lock.conf"
st="$(cd "$T" && env -u HEAVY_LOCK_DIR HOME="$T/home" bash "$HL" --status 2>&1 | head -1)"
assert_contains "HLK-14c = の無い行は無視して既定の置き場所" "$st" "置き場所: $T/home/.cache/gamonges-prompt/heavy-locks（"

# --- HLK-15: 待っている間の TERM はすぐ終わり、待ちの記録を残さない ---
reset
hold h15
HEAVY_LOCK_TIMEOUT=30 bash "$HL" true >/dev/null 2>&1 &
w15=$!
wait_glob 10 "$HEAVY_LOCK_DIR/wait-*.info" "待ち手の待ち"
kill -TERM "$w15"
if wait_gone 1 "$w15"; then r=gone; else r=alive; fi
assert_eq "HLK-15a 待ち中の TERM は 1 秒以内に終わる" "gone" "$r"
left=none
for f in "$HEAVY_LOCK_DIR"/wait-*.info; do [ -e "$f" ] && left="$f"; done
assert_eq "HLK-15b 待ちの記録が残らない" "none" "$left"
release h15
wait "$HOLDER"

# --- HLK-16: repo 側のロックが持つ間、古い owner を持ち主として出さない ---
reset
mkdir -p "$HEAVY_LOCK_DIR"
echo "12:00:00 pid=999999 lock=999999 cwd=/x cmd=stale16-$MARK" >"$HEAVY_LOCK_DIR/slot-0.owner"
touch "$T/r16.release"
bash -c 'exec 9>>"$1/slot-0.lock"; lockf -s -t 0 9 || exit 9; touch "$2/r16.held"; while [ -e "$2/r16.release" ]; do sleep 0.1; done # '"$MARK" _ "$HEAVY_LOCK_DIR" "$T" &
r16=$!
wait_for 10 "$T/r16.held" "repo 側の持ち主の起動"
st="$(bash "$HL" --status 2>&1)"
assert_contains "HLK-16a --status は heavy-lock 以外が持っていると出す" "$st" "heavy-lock 以外"
assert_not_contains "HLK-16b --status は古い owner を出さない" "$st" "stale16-$MARK"
err="$(HEAVY_LOCK_TIMEOUT=2 bash "$HL" true 2>&1 >/dev/null)"
assert_contains "HLK-16c 待ち・時間切れの表示も heavy-lock 以外と出す" "$err" "heavy-lock 以外"
assert_not_contains "HLK-16d 待ち・時間切れの表示に古い owner を出さない" "$err" "stale16-$MARK"
rm -f "$T/r16.release"
wait "$r16"

# --- HLK-17: 子が終わり孫だけが残る間も、heavy-lock の持ち主として出す ---
reset
touch "$T/g17.release"
bash "$HL" sh -c '(while [ -e "$1/g17.release" ]; do sleep 0.1; done) >/dev/null 2>&1 & touch "$1/g17.started"; exit 0 # gc17-'"$MARK" _ "$T" >/dev/null 2>&1 &
g17=$!
wait_for 10 "$T/g17.started" "孫を残す子の起動"
sleep 0.5
st="$(bash "$HL" --status 2>&1)"
assert_contains "HLK-17 孫だけが残る間も owner の cmd を出す" "$st" "gc17-$MARK"
rm -f "$T/g17.release"
wait "$g17"

# --- HLK-18: 子が終わった後に孫が残り続けても、上限で枠を返す ---
# 固まる実装では戻らないので、バックグラウンドで起動して 8 秒で見切り、見切ったら孫を解放して片付ける
reset
touch "$T/g18.release"
HEAVY_LOCK_GRANDCHILD_WAIT=2 bash "$HL" sh -c '(while [ -e "$1/g18.release" ]; do sleep 0.1; done) >/dev/null 2>&1 & exit 0 # gc18-'"$MARK" _ "$T" 2>"$T/g18.err" >/dev/null &
g18=$!
if wait_gone 8 "$g18"; then
    wait "$g18"
    rc=$?
    assert_eq "HLK-18a 孫が残っても上限で戻り、子の終了コードを返す" "0" "$rc"
    assert_contains "HLK-18b 枠を返すときに残ったプロセスを知らせる" "$(cat "$T/g18.err")" "残っています"
    if try_slot; then r=taken; else r=blocked; fi
    assert_eq "HLK-18c 戻った後は枠が空く" "taken" "$r"
else
    fail "HLK-18a 孫が残る間、上限を過ぎても戻らない"
fi
rm -f "$T/g18.release"
wait "$g18" 2>/dev/null

echo
echo "${pass_count} passed / ${fail_count} failed"
[[ "$fail_count" -eq 0 ]] || exit 1
