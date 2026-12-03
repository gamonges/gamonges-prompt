#!/usr/bin/env bash
# hook-pr-local-checks.sh（PR を作った後の型検査・起動スモーク）の挙動テスト。
#
# 守りたいのは次の 3 つ。どれも壊れても PR の作成は普通に通るので、普段の操作では気づけない:
#   - 対象外の Bash では何もしない（全 Bash で走る hook が無関係なコマンドで重い処理を起こさない）
#   - プロジェクトのロックの中で 1 組ずつ流し、時間切れでも子孫を残さずに枠を返す（PC が固まらない）
#   - 結果と計測の記録（JSONL）を、外の automation が読める形で残す
#
# 実物の型検査・DB・GitHub には触れない。gh・ロック・検査のコマンドはすべて偽物を使う。
# 偽のロックは対象プロジェクトの実物と同じ構成（子を別のプロセスグループで起動し、TERM を転送し、
# 子と孫が終わるまで枠を持つ）にする。停止順の不具合はこの構成でしか起きないため。
#
# 起動: bash shared/scripts/tests/test-pr-local-checks.sh

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red で全件の失敗を確かめられない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
HOOK="$REPO_ROOT/shared/scripts/hook-pr-local-checks.sh"
SETTINGS="$REPO_ROOT/claude/settings.json"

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

# 実パスに解決する（macOS の一時ディレクトリは /var → /private/var の symlink で、hook は pwd -P で比べるため）
WORK="$(cd "$(mktemp -d)" && pwd -P)"
cleanup() {
    # 残った偽のプロセス（テストの失敗で残りうる）を止める
    pkill -f "pr-local-checks-test-marker-$$" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

REAL_GIT="$(command -v git)"
REAL_JQ="$(command -v jq)"
[ -x "$REAL_GIT" ] || { echo "git が要る" >&2; exit 1; }
[ -x "$REAL_JQ" ] || { echo "jq が要る" >&2; exit 1; }
command -v lockf >/dev/null 2>&1 || { echo "lockf が要る（macOS 標準）" >&2; exit 1; }

BIN="$WORK/bin"
mkdir -p "$BIN"
CALLS="$WORK/calls.log"
MARK="pr-local-checks-test-marker-$$"

# 偽の gh: 呼ばれた引数を記録し、環境変数で振る舞いを変える
cat >"$BIN/gh" <<'EOF'
#!/bin/bash
echo "gh $*" >>"${FAKE_CALLS:?}"
case "$1 $2" in
  "pr view")
    [ -n "${FAKE_GH_PIDFILE:-}" ] && echo "$$" >"$FAKE_GH_PIDFILE"
    [ -n "${FAKE_GH_VIEW_SLEEP:-}" ] && sleep "$FAKE_GH_VIEW_SLEEP"
    case "${FAKE_GH_VIEW:-ok}" in
      fail) echo "HTTP 502" >&2; exit 1 ;;
      nopr) echo 'no pull requests found for branch "feat"' >&2; exit 1 ;;
      nourl) printf '{"number":12,"headRefOid":"%s","headRefName":"feat","isDraft":true,"state":"OPEN"}\n' "${FAKE_GH_HEAD:-$(git rev-parse HEAD)}"; exit 0 ;;
    esac
    # Ready の前後の引き直しは、呼ばれた順序で切り替える（1 回目の pr view = 検査の前・gh pr ready の後 = Ready の後・その間 = Ready の前）
    head="${FAKE_GH_HEAD:-$(git rev-parse HEAD)}"
    if [ "$(grep -c '^gh pr view' "$FAKE_CALLS")" -gt 1 ]; then
      if grep -q '^gh pr ready' "$FAKE_CALLS"; then
        [ "${FAKE_GH_VIEW_POST:-}" = fail ] && { echo "HTTP 502 post" >&2; exit 1; }
        head="${FAKE_GH_HEAD_POST:-${FAKE_GH_HEAD_AFTER:-$head}}"
      else
        [ "${FAKE_GH_VIEW2:-}" = fail ] && { echo "HTTP 502 view2" >&2; exit 1; }
        [ "${FAKE_GH_VIEW2:-}" = garbage ] && { echo '{"number":12}'; exit 0; }
        head="${FAKE_GH_HEAD_AFTER:-$head}"
      fi
    fi
    printf '{"number":%s,"headRefOid":"%s","headRefName":"feat","url":"https://github.com/%s/pull/%s","isDraft":%s,"state":"%s"}\n' \
      "${FAKE_GH_NUMBER:-12}" "$head" "${FAKE_GH_URL_REPO:-o/r}" "${FAKE_GH_NUMBER:-12}" "${FAKE_GH_DRAFT:-true}" "${FAKE_GH_STATE:-OPEN}"
    ;;
  "pr ready")
    if [ "${FAKE_GH_READY:-}" = fail ]; then echo "boom ready" >&2; exit 1; fi
    ;;
  "pr diff")
    [ -n "${FAKE_GH_DIFF_SLEEP:-}" ] && sleep "$FAKE_GH_DIFF_SLEEP"
    [ "${FAKE_GH_DIFF:-}" = fail ] && { echo "boom" >&2; exit 1; }
    printf '%s\n' ${FAKE_GH_DIFF:-}
    ;;
  *) exit 0 ;;
esac
EOF
# 偽の git: 呼ばれたことだけ記録して本物へ渡す（「無関係な Bash で外部コマンドを起こさない」を見るため）
cat >"$BIN/git" <<EOF
#!/bin/bash
echo "git \$*" >>"\${FAKE_CALLS:?}"
# worktree list だけを遅らせる（--gate の中断できない処理が長引いたときの見張りを確かめる）
case " \$* " in *" worktree list "*) [ -n "\${FAKE_GIT_WT_SLEEP:-}" ] && sleep "\$FAKE_GIT_WT_SLEEP" ;; esac
exec "$REAL_GIT" "\$@"
EOF
# 偽の検査: 開始・終了を時系列のファイルに書き、環境変数で秒数・出力・終了コードを変える
cat >"$BIN/fake-check.sh" <<'EOF'
#!/bin/bash
name="$1"
up=$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]')
eval "secs=\${FAKE_SLEEP_${up}:-0}; rc=\${FAKE_RC_${up}:-0}; out=\${FAKE_OUT_${up}:-}"
echo "start $name $(date +%s)" >>"${FAKE_TIMELINE:?}"
# 時間切れの後に走った回が、前の回の子孫を見ていないか（TERM を無視する子孫が残っていれば数える）
[ -n "${FAKE_CHECK_PGREP:-}" ] && echo "seen $(pgrep -f "$FAKE_CHECK_PGREP" | wc -l | tr -d ' ')" >>"$FAKE_TIMELINE"
# TERM を無視する子孫を起こしてから長く眠る（時間切れの停止順を確かめる）
if [ -n "${FAKE_STUBBORN:-}" ]; then
  bash -c 'trap "" TERM; while :; do sleep 1; done' "$FAKE_STUBBORN" &
  sleep 30
fi
# 走っている間に worktree を変える（検査の前後の照合を確かめる。cwd は WORKDIR）
[ "$name" = typecheck ] && [ -n "${FAKE_TYPECHECK_SIDE:-}" ] && bash -c "$FAKE_TYPECHECK_SIDE"
[ -n "$out" ] && printf '%b\n' "$out"
echo "$name ran in $(pwd)"
sleep "$secs"
echo "end $name $(date +%s)" >>"$FAKE_TIMELINE"
exit "$rc"
EOF
# 偽のロック: 対象プロジェクトの実物と同じ構成（lockf で 1 枠・子は別のプロセスグループ・TERM を転送・孫まで待つ）
cat >"$BIN/fake-lock.sh" <<'EOF'
#!/bin/bash
lockfile="${FAKE_LOCK_FILE:?}"
[ -n "${FAKE_LOCK_ARGS:-}" ] && echo "$*" >>"$FAKE_LOCK_ARGS"
[ -n "${FAKE_LOCK_EXIT:-}" ] && { echo "[fake-lock] 枠が空かないので中止します" >&2; exit "$FAKE_LOCK_EXIT"; }
# 内側の run_dir（最後の引数）を壊す: 範囲の観測が失敗したときの fail-closed を確かめる
for rd; do :; done
[ -n "${FAKE_LOCK_RM_SCOPE:-}" ] && rm -f "$rd/scope"
[ -n "${FAKE_LOCK_TOP:-}" ] && printf '%s' "$FAKE_LOCK_TOP" >"$rd/top"
while :; do
  exec 9>>"$lockfile"
  if lockf -s -t 0 9; then break; fi
  exec 9>&-
  sleep 0.2
done
set -m
"$@" 9>&- </dev/null &
child=$!
set +m
trap 'kill -TERM -- "-$child" 2>/dev/null' TERM HUP
status=0
wait "$child" || status=$?
while kill -0 "$child" 2>/dev/null; do status=0; wait "$child" || status=$?; done
while kill -0 -- "-$child" 2>/dev/null; do sleep 0.2; done
# 子が最後まで走った後にロックだけが失敗する回（outcome inner-error）を作る
[ -n "${FAKE_LOCK_RC_AFTER:-}" ] && status="$FAKE_LOCK_RC_AFTER"
exit "$status"
EOF
chmod +x "$BIN"/*

# --- fixture ---
# new_case: 1 ケース分の HOME・記録・設定・偽 repo を作り、変数 C_* に入れる
case_n=0
new_case() {  # $1=origin の URL（既定 git@github.com:o/r.git）
    case_n=$((case_n + 1))
    C="$WORK/c$case_n"
    mkdir -p "$C/home" "$C/config" "$C/logs" "$C/state" "$C/repo/v2"
    C_REPO="$C/repo"
    C_LOG="$C/logs"
    C_JSONL="$C/logs/pr-local-checks.jsonl"
    C_TIMELINE="$C/timeline"
    : >"$C_TIMELINE"
    : >"$CALLS"
    (
        cd "$C_REPO" || exit 1
        "$REAL_GIT" init -q -b feat
        "$REAL_GIT" config user.email t@example.com
        "$REAL_GIT" config user.name t
        echo a >v2/a.txt
        "$REAL_GIT" add v2/a.txt
        "$REAL_GIT" commit -qm init
        "$REAL_GIT" remote add origin "${1:-git@github.com:o/r.git}"
    )
    C_LOCKFILE="$C/slot.lock"
    conf_base | write_conf o__r
}
conf_base() {  # 既定の設定の本文（WORKDIR・LOCK・TYPECHECK・SMOKE）。差分の行は呼び出し側で足す
    cat <<EOF
WORKDIR=v2
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
SMOKE=fake-check.sh smoke
EOF
}
write_conf() {  # $1=ファイル名の幹（<owner>__<repo>）。本文は stdin
    cat >"$C/config/$1.conf"
}

input_json() {  # $1=command $2=stdout $3=cwd [$4=turn_id]
    if [ -n "${4:-}" ]; then
        "$REAL_JQ" -cn --arg c "$1" --arg o "$2" --arg d "$3" --arg t "$4" \
            '{hook_event_name:"PostToolUse",tool_name:"Bash",tool_input:{command:$c},tool_response:{stdout:$o,stderr:""},cwd:$d,session_id:"s",turn_id:$t}'
    else
        "$REAL_JQ" -cn --arg c "$1" --arg o "$2" --arg d "$3" \
            '{hook_event_name:"PostToolUse",tool_name:"Bash",tool_input:{command:$c},tool_response:{stdout:$o,stderr:""},cwd:$d,session_id:"s"}'
    fi
}

# hook_env: hook を走らせる環境。env -i で外の環境（ORCA_* など）を持ち込まない
hook_env() {
    env -i PATH="$BIN:/usr/bin:/bin:/usr/sbin:/sbin:$(dirname "$REAL_JQ")" HOME="$C/home" \
        PR_LOCAL_CHECKS_CONFIG_DIR="$C/config" PR_LOCAL_CHECKS_LOG_DIR="$C_LOG" PR_LOCAL_CHECKS_STATE_DIR="$C/state" \
        FAKE_CALLS="$CALLS" FAKE_TIMELINE="$C_TIMELINE" FAKE_LOCK_FILE="$C_LOCKFILE" \
        TEST_MARKER="$MARK" "$@"
}

# run_hook: 入力を渡して hook を走らせる。結果は RC・OUT・ERR に入る。追加の環境変数は引数で渡す
run_hook() {  # $1=入力の JSON、以降 KEY=VALUE
    local input="$1"
    shift
    printf '%s' "$input" | hook_env "$@" bash "$HOOK" >"$C/out" 2>"$C/err"
    RC=$?
    OUT="$(cat "$C/out")"
    ERR="$(cat "$C/err")"
}
pr_input() {  # $1=command（既定 gh pr create）$2=stdout（既定 PR の URL）
    input_json "${1:-gh pr create --title t --body b --draft}" "${2:-https://github.com/o/r/pull/12}" "$C_REPO"
}
end_record() { grep '"event":"end"' "$C_JSONL" 2>/dev/null | tail -1; }
jq_end() { end_record | "$REAL_JQ" -r "$1"; }

# ============================================================
# 入力の検査・発火の判定・PR の特定・設定の読み込み
# ============================================================

# --- IN: オブジェクトでない入力は exit 2、{} と tool_input: null は exit 0（既存の hook と同じ）---
new_case
for inp in '[]' '{"tool_input":false}'; do
    run_hook "$inp"
    assert_eq "IN-1 ${inp} は exit 2（素通しにしない）" "2" "$RC"
done
for inp in '{}' '{"tool_input":null}'; do
    run_hook "$inp"
    assert_eq "IN-2 ${inp} は exit 0" "0" "$RC"
done

# --- T2-P: 陽性。PR の URL を出した gh pr create / gh stack submit で検査が走る ---
new_case
run_hook "$(pr_input)"
assert_eq "T2-P1 gh pr create で検査が走り、成功は exit 0" "0" "$RC"
assert_eq "T2-P1 trigger=create" "create" "$(jq_end .trigger)"
assert_eq "T2-P1 PR 番号は gh pr view から（12）" "12" "$(jq_end .pr)"

new_case
run_hook "$(pr_input 'GH_PROMPT_DISABLED=1 gh pr create --fill')"
assert_eq "T2-P2 先頭の環境変数の代入は許す" "create" "$(jq_end .trigger)"

new_case
run_hook "$(pr_input 'gh stack submit --auto' "$(printf 'Created https://github.com/o/r/pull/12\nCreated https://github.com/o/r/pull/13')")" FAKE_GH_NUMBER=11
assert_eq "T2-P3 gh stack submit は trigger=stack" "stack" "$(jq_end .trigger)"
assert_eq "T2-P3 stack の PR は stdout の最後の URL（13）ではなく checkout 中のブランチ（11）" "11" "$(jq_end .pr)"

# --- T2-N: 陰性。何もしない（exit 0・stderr 空・記録なし）---
# 陰性のケースはそれぞれ新しい fixture で流す（記録は累積するので、共有すると 1 件の誤りが後のケースに連鎖する）
neg() {  # $1=名前 $2=入力
    run_hook "$2"
    assert_eq "T2-N $1: exit 0" "0" "$RC"
    assert_eq "T2-N $1: stderr 空" "" "$ERR"
    assert_eq "T2-N $1: 記録なし" "no" "$([ -s "$C_JSONL" ] && echo yes || echo no)"
}
new_case; neg "gh pr view（URL を出す）" "$(pr_input 'gh pr view 12')"
new_case; neg "cd 先が git でない" "$(pr_input 'cd /tmp && gh pr create --fill')"
new_case; neg "echo gh pr create" "$(pr_input 'echo gh pr create')"
new_case; neg "echo の引数（区切りの後）" "$(pr_input 'echo x && echo gh pr create')"
new_case; neg "引用された ; は区切りにしない" "$(pr_input "echo ';' gh pr create --fill")"
new_case; neg "stdout に URL が無い" "$(pr_input 'gh pr create --fill' 'some error')"
new_case; neg "URL が別の repo" "$(pr_input 'gh pr create --fill' 'https://github.com/o/other/pull/12')"
new_case; neg "Codex の入力（turn_id あり）" "$(input_json 'gh pr create --fill' 'https://github.com/o/r/pull/12' "$C_REPO" turn-1)"
new_case; : >"$C/state/disabled"; neg "disabled のファイルがある" "$(pr_input)"
new_case; neg "cwd が git でない" "$(input_json 'gh pr create --fill' 'https://github.com/o/r/pull/12' "$WORK")"
new_case; rm -f "$C/config/o__r.conf"; neg "設定ファイルが無い" "$(pr_input)"
# セグメントの区切りの直前で終わる gh pr create は拾う（区切りで切ってから語に分けるため）
new_case
run_hook "$(pr_input 'gh pr create&&echo done')"
assert_eq "T2-P4 区切りが詰まっていても gh pr create を拾う" "create" "$(jq_end .trigger)"

# --- T2-P5〜: 最初のセグメント以外の gh pr create / gh stack submit を拾う ---
# add_wt2: C_REPO と同じ origin の別 worktree（ブランチ other）を $C/wt2 に作る
add_wt2() { "$REAL_GIT" -C "$C_REPO" worktree add -q -b other "$C/wt2" >/dev/null 2>&1; }
# add_other: origin の違う別の git repo を $C/other に作る
add_other() {
    mkdir -p "$C/other"
    "$REAL_GIT" -C "$C/other" init -q -b main
    "$REAL_GIT" -C "$C/other" remote add origin git@github.com:o/zz.git
}
# 回帰: 本文ファイルを heredoc で書き、push の後に gh pr create を流す 1 呼び出し。本文にも gh pr create がある
P5_CMD="S=/tmp/pr-body-x && cat > \$S/body.md <<'EOF'
本文に gh pr create と書いた行
EOF
git push -u origin x 2>&1 | tail -3 && gh pr create --title t --body-file \$S/body.md --draft 2>&1 | tail -3"
new_case
run_hook "$(pr_input "$P5_CMD")"
assert_eq "T2-P5 heredoc と push の後の gh pr create を拾う（回帰）" "create" "$(jq_end .trigger)"

new_case
run_hook "$(pr_input "cd $C_REPO && gh pr create --fill")"
assert_eq "T2-P6 cd の後の gh pr create を拾う" "create" "$(jq_end .trigger)"

new_case
run_hook "$(input_json "cd $C_REPO && gh pr create --fill" 'https://github.com/o/r/pull/12' "$WORK")"
assert_eq "T2-P7 cwd が git でなくても cd 先の repo で走る" "create" "$(jq_end .trigger)"
assert_eq "T2-P7 記録の repo は cd 先の origin" "o/r" "$(jq_end .repo)"

new_case
run_hook "$(pr_input 'url=$(gh pr create --fill) && echo "$url"')"
assert_eq "T2-P8 置換の中の gh pr create を拾う（外に cd なし）" "create" "$(jq_end .trigger)"

new_case
run_hook "$(pr_input 'git push && gh stack submit --auto')"
assert_eq "T2-P9 && の後の gh stack submit を拾う" "stack" "$(jq_end .trigger)"

new_case
add_wt2
run_hook "$(pr_input "cd $C/wt2 && gh pr create --fill")"
assert_eq "T2-P10 同じ origin の別 worktree へ cd したら、その worktree で検査する" "other" "$(jq_end .branch)"

new_case
add_other
run_hook "$(pr_input "cd $C/other && gh pr create --fill; cd $C_REPO && gh pr create --fill")"
assert_eq "T2-P11 origin の合わない候補を飛ばし、後ろの候補を採る" "create" "$(jq_end .trigger)"
assert_eq "T2-P11 採った候補の repo" "o/r" "$(jq_end .repo)"

new_case
run_hook "$(pr_input "cat > f <<'END DOC'
x
END DOC
gh pr create --fill")"
assert_eq "T2-P12 空白を含む heredoc の区切り語の後の gh pr create を拾う" "create" "$(jq_end .trigger)"

new_case
run_hook "$(pr_input 'gh pr  create --fill')"
assert_eq "T2-P13 空白 2 つの gh pr  create を拾う" "create" "$(jq_end .trigger)"
new_case
run_hook "$(pr_input "$(printf 'gh\tpr\tcreate --fill')")"
assert_eq "T2-P14 タブで区切った gh pr create を拾う" "create" "$(jq_end .trigger)"

# 本文を置換の中の heredoc で渡す形（旧判定が拾っていた形。置換の中の本文を除いた後に区切りを読み違えない）
new_case
run_hook "$(pr_input "gh pr create --title t --body \"\$(cat <<'EOF'
## 概要
; gh stack submit (x)
EOF
)\" --draft")"
assert_eq "T2-P15 --body の置換の中の heredoc を渡す gh pr create を拾う" "create" "$(jq_end .trigger)"
# 置換より後ろの gh pr create（python3 が使えないときの判定では拾えない位置。本文の括弧・; で区切りを読み違えない）
new_case
run_hook "$(pr_input "B=\"\$(cat <<'EOF'
本文 (x) ; y)
EOF
)\" && gh pr create --title t --body \"\$B\"")"
assert_eq "T2-P16 置換の中の heredoc の後ろの gh pr create を拾う" "create" "$(jq_end .trigger)"
new_case
add_wt2
run_hook "$(input_json "cd wt2 && gh pr create --fill" 'https://github.com/o/r/pull/12' "$C")"
assert_eq "T2-P17 相対パスの cd は今の場所から解決する" "other" "$(jq_end .branch)"
new_case
add_wt2
run_hook "$(pr_input "cd ~/../wt2 && gh pr create --fill")"
assert_eq "T2-P18 ~/ の cd は HOME から解決する" "other" "$(jq_end .branch)"
new_case
add_wt2
run_hook "$(pr_input "cd $C/wt2 >/dev/null 2>&1 && gh pr create --fill")"
assert_eq "T2-P19 リダイレクトの & は区切りにしない（cd を読める）" "other" "$(jq_end .branch)"
new_case
add_wt2
run_hook "$(pr_input "cd $C/wt2 && gh pr create --fill; cd $C_REPO && gh pr create --fill")"
assert_eq "T2-P20 両方の候補が合うときは最初の候補を採る" "other" "$(jq_end .branch)"
new_case
run_hook "$(pr_input "x=\$(cd /tmp && pwd); gh pr create --fill")"
assert_eq "T2-P21 置換の中の cd は外の場所を変えない" "create" "$(jq_end .trigger)"

# pos_create: 新しい fixture で流し、trigger=create を確かめる（$1=名前 $2=command）
pos_create() {
    new_case
    run_hook "$(pr_input "$2")"
    assert_eq "$1" "create" "$(jq_end .trigger)"
}
# シェルのコメント: 語の先頭の # から行末は読まない（中の ' や << を引用・heredoc と読まない）
pos_create "T2-P22 コメントの ' の後ろの行の gh pr create を拾う" "# don't do this
gh pr create --fill"
pos_create "T2-P23 空白の直後のコメントを読み飛ばす" "echo x # it's
gh pr create --fill"
pos_create "T2-P24 改行の直後のコメントを読み飛ばす" "echo x
# it's
gh pr create --fill"
pos_create "T2-P25 コメントの中の << を heredoc と読まない" "# see <<EOF
gh pr create --fill"
pos_create "T2-P26 ; の直後のコメントを読み飛ばす" "echo x;# it's
gh pr create --fill"
pos_create "T2-P27 語の途中の # はコメントでない" 'echo a#b; gh pr create --fill'
pos_create "T2-P28 \$# はコメントでない" 'echo $#; gh pr create --fill'
pos_create "T2-P29 引用の中の # はコメントでない" "echo '# x'; gh pr create --fill"
# 複合コマンドの先頭語・builtin・command・time は外す
pos_create "T2-P30 { } の中の gh pr create を拾う" '{ gh pr create --fill; }'
pos_create "T2-P31 if の then の後の gh pr create を拾う" 'if true; then gh pr create --fill; fi'
pos_create "T2-P32 while の do の後の gh pr create を拾う" 'while true; do gh pr create --fill; done'
pos_create "T2-P33 ! の後の gh pr create を拾う" '! gh pr create --fill'
pos_create "T2-P34 time の後の gh pr create を拾う" 'time gh pr create --fill'
pos_create "T2-P35 command の後の gh pr create を拾う" 'command gh pr create --fill'
pos_create "T2-P36 builtin の後の gh pr create を拾う" 'builtin gh pr create --fill'
pos_create "T2-P37 elif の then の後の gh pr create を拾う" 'if false; then :; elif gh pr create --fill; then :; fi'
pos_create "T2-P38 else の後の gh pr create を拾う" 'if false; then :; else gh pr create --fill; fi'
pos_create "T2-P39 until の後の gh pr create を拾う" 'until gh pr create --fill; do :; done'
pos_create "T2-P40 VAR= の後の time の後の gh pr create を拾う" 'FOO=1 time gh pr create --fill'
new_case
add_wt2
run_hook "$(pr_input "{ cd $C/wt2 && gh pr create --fill; }")"
assert_eq "T2-P41 { } の中の cd は外に効く" "other" "$(jq_end .branch)"

# 3 判定（URL・origin・設定）に任せた既知の誤発火: 実行されなかった create の後に同じ repo の URL が出ると発火する
new_case
run_hook "$(pr_input 'false && gh pr create --fill; gh pr view')"
assert_eq "T2-P42 実行されなかった create の後に同じ repo の URL が出ると発火する（既知の誤発火）" "create" "$(jq_end .trigger)"

# --- T2-N（続き）: 拾わない形 ---
new_case; neg "heredoc の本文だけ" "$(pr_input "cat > f <<'EOF'
gh pr create --fill
EOF
gh pr view")"
new_case; neg "読めない cd（変数）" "$(pr_input 'cd "$D" && gh pr create --fill')"
new_case; add_other; neg "cd で別の repo" "$(pr_input "cd $C/other && gh pr create --fill")"
new_case; add_wt2; neg "サブシェルの cd" "$(pr_input "(cd $C/wt2); gh pr create --fill")"
new_case; add_wt2; neg "パイプの中の cd" "$(pr_input "cd $C/wt2 | true; gh pr create --fill")"
new_case; neg "読めない cd の後に読める cd が来ても拾わない" "$(pr_input "cd - && cd $C_REPO && gh pr create --fill")"
new_case; add_wt2; neg "バックグラウンドの cd" "$(pr_input "cd $C/wt2 & gh pr create --fill")"
new_case; neg "コメントの中だけ" "$(pr_input "# gh pr create --fill
gh pr view")"
new_case; add_wt2; neg "pushd は読めない cd" "$(pr_input "pushd $C/wt2 && gh pr create --fill")"
new_case; neg "popd は読めない cd" "$(pr_input 'popd && gh pr create --fill')"
new_case; neg "nohup の後は拾わない" "$(pr_input 'nohup gh pr create --fill')"
new_case; add_wt2; neg "置換の中の候補と外の cd" "$(pr_input "cd $C/wt2 && url=\$(gh pr create --fill)")"
# python3 が使えないときは、最初のセグメントだけを見る（stderr を出さない）
for py in /nonexistent/python3 false; do
    new_case
    run_hook "$(pr_input "$P5_CMD")" PR_LOCAL_CHECKS_PYTHON="$py"
    assert_eq "T2-N python3 が使えない（${py}）: 実例の形は拾わない" "no" "$([ -s "$C_JSONL" ] && echo yes || echo no)"
    assert_eq "T2-N python3 が使えない（${py}）: stderr 空" "" "$ERR"
    new_case
    run_hook "$(pr_input 'gh pr create --fill')" PR_LOCAL_CHECKS_PYTHON="$py"
    assert_eq "T2-P43 python3 が使えない（${py}）: 素の gh pr create は拾う" "create" "$(jq_end .trigger)"
    new_case
    run_hook "$(pr_input 'gh pr  create --fill')" PR_LOCAL_CHECKS_PYTHON="$py"
    assert_eq "T2-P44 python3 が使えない（${py}）: 空白 2 つも拾う" "create" "$(jq_end .trigger)"
done

# gh を含む（早期の抜けを通る）が対象でないコマンドで、trigger の判定より先に git・gh を起こさない
new_case
: >"$CALLS"
run_hook "$(pr_input 'gh pr view 12')"
assert_eq "T2-N 対象でない gh のコマンドは git も gh も起こさない" "" "$(cat "$CALLS")"
new_case
: >"$CALLS"
run_hook "$(input_json 'ls -la' '' "$C_REPO")"
assert_eq "T2-N gh を含まないコマンドも git・gh を起こさない" "" "$(cat "$CALLS")"

# --- T2-G: PR を引けない ---
new_case
run_hook "$(pr_input)" FAKE_GH_VIEW=fail
assert_eq "T2-G1 gh pr view の失敗は exit 2" "2" "$RC"
assert_contains "T2-G1 gh-error と知らせる" "$ERR" "gh-error"
assert_eq "T2-G1 gh-error を記録する" "gh-error" "$(jq_end .outcome)"
new_case
run_hook "$(pr_input)" FAKE_GH_VIEW=nopr
assert_eq "T2-G2 PR が無いのは exit 2" "2" "$RC"
assert_contains "T2-G2 no-pr と知らせる" "$ERR" "no-pr"

# --- T2-C: 設定の不正は config-error（exit 2）---
conf_err() {  # $1=名前。設定の本文は stdin
    new_case
    write_conf o__r
    run_hook "$(pr_input)"
    assert_eq "T2-C $1: exit 2" "2" "$RC"
    assert_contains "T2-C $1: config-error と知らせる" "$ERR" "config-error"
    assert_eq "T2-C $1: 検査は流れない" "" "$(cat "$C_TIMELINE")"
}
conf_err "LOCK が無い" <<EOF
TYPECHECK=fake-check.sh typecheck
EOF
conf_err "TYPECHECK も SMOKE も無い" <<EOF
LOCK=bash $BIN/fake-lock.sh
EOF
conf_err "WORKDIR=../x" <<EOF
WORKDIR=../x
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
EOF
conf_err "WORKDIR=v2/../../x" <<EOF
WORKDIR=v2/../../x
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
EOF
conf_err "WORKDIR が絶対パス" <<EOF
WORKDIR=/tmp
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
EOF
conf_err "WORKDIR が無いディレクトリ（値は source しない）" <<EOF
WORKDIR=\$(touch $WORK/pwned)
UNKNOWN=\$(touch $WORK/pwned2)
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
EOF
assert_eq "T2-C 設定の値は実行されない（source しない）" "no" "$([ -e "$WORK/pwned" ] || [ -e "$WORK/pwned2" ] && echo yes || echo no)"

# --- T2-O: origin の https 形・ssh:// 形・大文字小文字も同じ設定ファイル ---
new_case "ssh://git@github.com/o/r.git"
run_hook "$(pr_input)"
assert_eq "T2-O ssh:// の origin でも o__r.conf を使う" "passed" "$(jq_end .outcome)"
new_case "https://github.com/O/R.git"
run_hook "$(pr_input 'gh pr create --fill' 'https://github.com/O/R/pull/12')"
assert_eq "T2-O https の origin・大文字でも o__r.conf を使う" "passed" "$(jq_end .outcome)"

# ============================================================
# ロックの中での直列の実行と記録
# ============================================================

new_case
run_hook "$(pr_input)"
assert_eq "T3-1 passed は exit 0" "0" "$RC"
assert_eq "T3-1 passed は stderr 空（セッションを起こさない）" "" "$ERR"
assert_eq "T3-1 passed は stdout 空" "" "$OUT"
assert_eq "T3-1 記録は start と end の 2 行" "2" "$(wc -l <"$C_JSONL" | tr -d ' ')"
assert_eq "T3-1 outcome=passed" "passed" "$(jq_end .outcome)"
assert_eq "T3-1 typecheck.status=passed" "passed" "$(jq_end .typecheck.status)"
assert_eq "T3-1 smoke.status=passed" "passed" "$(jq_end .smoke.status)"
assert_eq "T3-1 schema=1" "1" "$(jq_end .schema)"
assert_eq "T3-1 lock_wait_s は数値" "number" "$(jq_end '.lock_wait_s | type')"
assert_eq "T3-1 total_s >= lock_wait_s" "true" "$(jq_end '.total_s >= .lock_wait_s')"
assert_eq "T3-1 session_kind=other（ORCA_TERMINAL_HANDLE なし）" "other" "$(jq_end .session_kind)"
assert_eq "T3-1 repo・branch・head を記録する" "o/r feat $(git -C "$C_REPO" rev-parse HEAD)" "$(jq_end '"\(.repo) \(.branch) \(.head)"')"
assert_eq "T3-1 started_at・ended_at は ISO 8601（UTC）" "true" "$(jq_end '(.started_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$")) and (.ended_at | test("Z$"))')"
assert_eq "T3-1 未コミットの変更が無ければ dirty=false" "false" "$(jq_end .dirty)"
assert_eq "T3-1 timeout_s は既定の 1200" "1200" "$(jq_end .timeout_s)"
assert_eq "T3-1 キーの集合が README の例と同じ" "$(sed -n 's/^  {"schema":1,"event":"end"/{"schema":1,"event":"end"/p' "$REPO_ROOT/README.md" | "$REAL_JQ" -c 'keys')" "$(jq_end 'keys | tostring')"
assert_eq "T3-1 start の行に run_id" "true" "$(grep '"event":"start"' "$C_JSONL" | "$REAL_JQ" -r '.run_id | length > 0')"
assert_contains "T3-1 検査は WORKDIR で走る" "$(cat "$C_LOG"/pr-local-checks/*/typecheck.log)" "ran in $C_REPO/v2"
assert_eq "T3-1 型検査 → スモークの順" "typecheck smoke" "$(awk '$1=="start"{printf "%s%s", s, $2; s=" "}' "$C_TIMELINE")"

# --- ロック待ちを測る ---
new_case
lockf -k "$C_LOCKFILE" sleep 4 &
holder=$!
sleep 0.5
run_hook "$(pr_input)"
wait "$holder" 2>/dev/null
assert_eq "T3-2 ロック待ちが測れる（2 秒以上）" "true" "$(jq_end '.lock_wait_s >= 2')"
assert_eq "T3-2 lock_acquired_at がある" "true" "$(jq_end '.lock_acquired_at | length > 0')"

# --- 2 本を同時に起動しても重ならない ---
new_case
for i in 1 2; do
    printf '%s' "$(pr_input)" | hook_env FAKE_SLEEP_TYPECHECK=1 FAKE_SLEEP_SMOKE=1 bash "$HOOK" >/dev/null 2>&1 &
done
wait
overlap=$(awk '
  $1=="start" { if (open) bad=1; open=1 }
  $1=="end"   { open=0 }
  END { print (bad ? "yes" : "no") }' "$C_TIMELINE")
assert_eq "T3-3 2 本の検査の区間が交わらない" "no" "$overlap"
assert_eq "T3-3 4 つの検査がすべて走った" "4" "$(grep -c '^start' "$C_TIMELINE")"

# --- 型検査が失敗してもスモークは流す ---
new_case
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1
assert_eq "T3-4 型検査の失敗は exit 2" "2" "$RC"
assert_eq "T3-4 outcome=failed" "failed" "$(jq_end .outcome)"
assert_eq "T3-4 スモークも流れた" "passed" "$(jq_end .smoke.status)"
assert_contains "T3-4 1 行目に PR と outcome" "$(printf '%s\n' "$ERR" | head -1)" "PR #12"
assert_contains "T3-4 1 行目に failed" "$(printf '%s\n' "$ERR" | head -1)" "failed"

# --- 片方だけ設定 ---
new_case
write_conf o__r <<EOF
WORKDIR=v2
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
EOF
run_hook "$(pr_input)"
assert_eq "T3-5 SMOKE が無ければ not-configured" "not-configured" "$(jq_end .smoke.status)"
assert_eq "T3-5 型検査だけで passed" "passed" "$(jq_end .outcome)"

# --- ロックが内側を起動しない ---
new_case
run_hook "$(pr_input)" FAKE_LOCK_EXIT=75
assert_eq "T3-6 lock-error は exit 2" "2" "$RC"
assert_eq "T3-6 outcome=lock-error" "lock-error" "$(jq_end .outcome)"
assert_eq "T3-6 ロックの終了コードを記録する" "75" "$(jq_end .lock_rc)"
assert_eq "T3-6 検査は流れない" "" "$(cat "$C_TIMELINE")"

# --- 出力のログと掃除 ---
new_case
base="$C_LOG/pr-local-checks"
mkdir -p "$base"
for i in $(seq -w 1 30); do mkdir -p "$base/20000101-0000$i-1"; : >"$base/20000101-0000$i-1/done"; done
mkdir -p "$base/20000101-000000-dead" "$base/20000101-000000-alive"
echo 999999 >"$base/20000101-000000-dead/inner.pgid"
echo "$(ps -o pgid= -p $$ | tr -d ' ')" >"$base/20000101-000000-alive/inner.pgid"
touch -t 202001010000 "$base/20000101-000000-dead" "$base/20000101-000000-alive"
run_hook "$(pr_input)" FAKE_OUT_TYPECHECK='hello-typecheck-out'
assert_contains "T3-7 型検査の出力が run_dir に残る" "$(cat "$base"/2*-*[0-9]/typecheck.log 2>/dev/null)" "hello-typecheck-out"
assert_eq "T3-7 done のある dir は 30 個に保つ" "30" "$(ls -d "$base"/*/done 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "T3-7 一番古い done の dir が消える" "no" "$([ -d "$base/20000101-000001-1" ] && echo yes || echo no)"
assert_eq "T3-7 内側が死んだ古い未完了の dir は消える" "no" "$([ -d "$base/20000101-000000-dead" ] && echo yes || echo no)"
assert_eq "T3-7 内側が生きている未完了の dir は残る" "yes" "$([ -d "$base/20000101-000000-alive" ] && echo yes || echo no)"

# --- 2 プロジェクトから同時に書いても全行が JSON ---
new_case
C1="$C"
for i in 1 2 3; do
    printf '%s' "$(pr_input)" | hook_env bash "$HOOK" >/dev/null 2>&1 &
done
new_case "git@github.com:o/s.git"
cp "$C/config/o__r.conf" "$C/config/o__s.conf"
C_LOG="$C1/logs"; C_JSONL="$C1/logs/pr-local-checks.jsonl"
for i in 1 2 3; do
    printf '%s' "$(input_json 'gh pr create --fill' 'https://github.com/o/s/pull/12' "$C_REPO")" | hook_env bash "$HOOK" >/dev/null 2>&1 &
done
wait
assert_eq "T3-8 6 回分の 12 行" "12" "$(wc -l <"$C_JSONL" | tr -d ' ')"
assert_eq "T3-8 全行が JSON として読める" "12" "$("$REAL_JQ" -c . "$C_JSONL" 2>/dev/null | wc -l | tr -d ' ')"

# ============================================================
# 時間切れの停止順（検査の子孫が消えるまで枠を外さない）
# ============================================================
fast_kill=(PR_LOCAL_CHECKS_KILL_GRACE=1 PR_LOCAL_CHECKS_LOCK_GRACE=1)
conf_timeout() {  # $1=TIMEOUT
    { conf_base; echo "TIMEOUT=$1"; } | write_conf o__r
}

# --- TERM を無視する子孫がいても残さない ---
new_case
conf_timeout 3
t0=$(date +%s)
run_hook "$(pr_input)" "${fast_kill[@]}" FAKE_STUBBORN="$MARK-stubborn1"
t1=$(date +%s)
assert_eq "T4-1 時間切れは exit 2" "2" "$RC"
assert_eq "T4-1 outcome=timeout" "timeout" "$(jq_end .outcome)"
assert_eq "T4-1 phase=typecheck" "typecheck" "$(jq_end .phase)"
assert_eq "T4-1 20 秒以内に終わる（検査の sleep 30 を待たない）" "true" "$([ $((t1 - t0)) -lt 20 ] && echo true || echo false)"
assert_eq "T4-1 TERM を無視する子孫が残っていない" "0" "$(pgrep -f "$MARK-stubborn1" | wc -l | tr -d ' ')"
assert_contains "T4-1 時間切れを知らせる" "$ERR" "timeout"

# --- 子孫が消えるまで次の回は始まらない ---
new_case
conf_timeout 3
printf '%s' "$(pr_input)" | hook_env "${fast_kill[@]}" FAKE_STUBBORN="$MARK-stubborn2" bash "$HOOK" >/dev/null 2>&1 &
a_pid=$!
# 1 本目が型検査に入ってから 2 本目を起こす
for _ in $(seq 1 50); do grep -q '^start typecheck' "$C_TIMELINE" && break; sleep 0.1; done
# 2 本目は待つ側なので上限を延ばす（1 本目は設定を読み終えている）。同じ上限だとロック待ちの間に 2 本目も切れる
conf_timeout 60
printf '%s' "$(pr_input)" | hook_env FAKE_CHECK_PGREP="$MARK-stubborn2" bash "$HOOK" >/dev/null 2>&1 &
b_pid=$!
wait "$a_pid" "$b_pid"
assert_eq "T4-2 2 本目の検査が始まった時点で、1 本目の子孫は残っていない" "seen 0" "$(grep '^seen' "$C_TIMELINE" | head -1)"
assert_eq "T4-2 2 本目の検査は走った" "true" "$([ "$(grep -c '^seen' "$C_TIMELINE")" -ge 1 ] && echo true || echo false)"

# --- ロック待ちの間に切れる ---
new_case
conf_timeout 2
lockf -k "$C_LOCKFILE" sleep 8 &
holder=$!
sleep 0.5
t0=$(date +%s)
run_hook "$(pr_input)" "${fast_kill[@]}"
t1=$(date +%s)
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
assert_eq "T4-3 ロック待ちの時間切れは outcome=timeout" "timeout" "$(jq_end .outcome)"
assert_eq "T4-3 phase=lock-wait" "lock-wait" "$(jq_end .phase)"
assert_eq "T4-3 lock_acquired_at は null" "null" "$(jq_end .lock_acquired_at)"
assert_eq "T4-3 ロックの持ち主を待たずに終わる" "true" "$([ $((t1 - t0)) -lt 7 ] && echo true || echo false)"
assert_eq "T4-3 検査は流れない" "" "$(cat "$C_TIMELINE")"

# --- 途中で殺された回は start だけが残る ---
new_case
# hook_env は関数なので、パイプラインの $! は hook ではなく関数のサブシェルを指す。hook 自身に pid を書かせる
printf '%s' "$(pr_input)" | hook_env FAKE_SLEEP_TYPECHECK=3 bash -c 'echo $$ >"$0"; exec bash "$1"' "$C/hook.pid" "$HOOK" >/dev/null 2>&1 &
bg=$!
for _ in $(seq 1 50); do grep -q '^start typecheck' "$C_TIMELINE" && break; sleep 0.1; done
kill -KILL "$(cat "$C/hook.pid")" 2>/dev/null
wait "$bg" 2>/dev/null
# ロックと内側は別のグループで走り切る。内側の最後の印を待つ（上限 15 秒）
for _ in $(seq 1 150); do ls "$C_LOG"/pr-local-checks/*/inner_outcome >/dev/null 2>&1 && break; sleep 0.1; done
assert_eq "T4-4 殺された回は start だけ" "1 0" "$(grep -c '"event":"start"' "$C_JSONL") $(grep -c '"event":"end"' "$C_JSONL")"

# ============================================================
# 結果の通知（成功は黙る・成功以外は起こす・worker には知らせる行）
# ============================================================
new_case
run_hook "$(pr_input)" FAKE_RC_SMOKE=1
assert_contains "T5-1 failed は次にすることを書く" "$ERR" "次にすること:"
assert_contains "T5-1 失敗したスモークの出力の末尾を載せる" "$ERR" "smoke ran in"
assert_eq "T5-1 成功以外も stdout は空" "" "$OUT"
assert_not_contains "T5-1 worker でなければ coordinator の行は無い" "$ERR" "coordinator"
new_case
run_hook "$(pr_input)" FAKE_RC_SMOKE=1 ORCA_TERMINAL_HANDLE=structworker_abc
assert_contains "T5-2 Orca の worker には coordinator に知らせる行を足す" "$ERR" "coordinator に orca orchestration send で知らせる"
assert_eq "T5-2 session_kind=orca-worker" "orca-worker" "$(jq_end .session_kind)"
new_case
run_hook "$(pr_input)" FAKE_RC_SMOKE=1 ORCA_TERMINAL_HANDLE=term_1
assert_not_contains "T5-3 Orca の worker でないハンドルには足さない" "$ERR" "coordinator"
assert_eq "T5-3 session_kind=other" "other" "$(jq_end .session_kind)"
new_case
run_hook "$(pr_input)" ORCA_TERMINAL_HANDLE=structworker_abc
assert_eq "T5-4 worker でも成功は exit 0" "0" "$RC"
assert_eq "T5-4 worker でも成功は stderr 空" "" "$ERR"
for oc in lock-error gh-error; do
    new_case
    case "$oc" in
        lock-error) run_hook "$(pr_input)" FAKE_LOCK_EXIT=75 ORCA_TERMINAL_HANDLE=structworker_abc ;;
        gh-error) run_hook "$(pr_input)" FAKE_GH_VIEW=fail ORCA_TERMINAL_HANDLE=structworker_abc ;;
    esac
    assert_contains "T5-5 ${oc} も次にすることを書く" "$ERR" "次にすること:"
    assert_contains "T5-5 ${oc} も worker なら coordinator に知らせる" "$ERR" "coordinator"
done
new_case
run_hook "$(pr_input)" FAKE_GH_VIEW=nopr
assert_contains "T5-6 PR が分からない回は PR（不明）" "$(printf '%s\n' "$ERR" | head -1)" "PR（不明）"

# ============================================================
# 前提の確認と HEAD の確認
# ============================================================
conf_pre() {  # $1=TYPECHECK_PRECHECK $2=SMOKE_PRECHECK
    { conf_base; echo "TYPECHECK_PRECHECK=$1"; echo "SMOKE_PRECHECK=$2"; } | write_conf o__r
}
new_case
conf_pre "true" "false"
run_hook "$(pr_input)"
assert_eq "T6-1 SMOKE_PRECHECK が失敗したらスモークは skipped-prereq" "skipped-prereq" "$(jq_end .smoke.status)"
assert_eq "T6-1 型検査は流れる" "passed" "$(jq_end .typecheck.status)"
assert_eq "T6-1 outcome=skipped-prereq（成功ではないので起こす）" "skipped-prereq 2" "$(jq_end .outcome) $RC"
assert_eq "T6-1 スモークは走っていない" "typecheck" "$(awk '$1=="start"{printf "%s", $2}' "$C_TIMELINE")"
new_case
conf_pre "false" "true"
run_hook "$(pr_input)"
assert_eq "T6-2 TYPECHECK_PRECHECK も対称" "skipped-prereq passed" "$(jq_end .typecheck.status) $(jq_end .smoke.status)"
new_case
conf_pre "test -e $C/released" ""
lockf -k "$C_LOCKFILE" bash -c "sleep 2; touch $C/released" &
holder=$!
sleep 0.5
run_hook "$(pr_input)"
wait "$holder"
assert_eq "T6-3 前提の確認はロックを取った後に流れる" "passed" "$(jq_end .typecheck.status)"
new_case
conf_pre "sleep 10" ""
t0=$(date +%s)
run_hook "$(pr_input)" PR_LOCAL_CHECKS_PRECHECK_TIMEOUT=1
t1=$(date +%s)
assert_eq "T6-4 前提の確認の上限を超えたら skipped-prereq" "skipped-prereq" "$(jq_end .typecheck.status)"
assert_eq "T6-4 上限で止める" "true" "$([ $((t1 - t0)) -lt 8 ] && echo true || echo false)"
# 上限が前提の確認の途中で切れても、確認のプロセスを残さない（内側のグループの外に出さない）
new_case
write_conf o__r <<EOF
WORKDIR=v2
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
TYPECHECK_PRECHECK=sleep 30; : $MARK-pre
TIMEOUT=2
EOF
run_hook "$(pr_input)" "${fast_kill[@]}"
assert_eq "T6-7 前提の確認の途中の時間切れは timeout" "timeout" "$(jq_end .outcome)"
assert_eq "T6-7 phase=typecheck-precheck" "typecheck-precheck" "$(jq_end .phase)"
assert_eq "T6-7 前提の確認のプロセスが残っていない" "0" "$(pgrep -f "$MARK-pre" | wc -l | tr -d ' ')"
new_case
run_hook "$(pr_input)" FAKE_GH_HEAD=0123456789abcdef0123456789abcdef01234567
assert_eq "T6-5 HEAD が PR の head と違えば skipped-moved" "skipped-moved" "$(jq_end .outcome)"
assert_eq "T6-5 検査は流れない" "" "$(cat "$C_TIMELINE")"
assert_contains "T6-5 push してから流し直すと書く" "$ERR" "push してから"
new_case
echo x >"$C_REPO/v2/untracked.txt"
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1
assert_eq "T6-6 未コミットの変更は dirty=true" "true" "$(jq_end .dirty)"
assert_contains "T6-6 未コミットの変更を知らせる" "$ERR" "未コミットの変更あり"

# ============================================================
# 型エラーの抜き出し・差分の印・手動の再実行
# ============================================================
TS_OUT='src/a.ts(3,5): error TS2322: msg one\nsrc/b.ts:7:1 - error TS2345: msg two\n\x1b[31msrc/c.ts(1,1): error TS1005: colored\x1b[0m\nFound 3 errors.'
new_case
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1 FAKE_OUT_TYPECHECK="$TS_OUT" FAKE_GH_DIFF="v2/src/a.ts v2/src/c.ts"
assert_contains "T7-1 tsc の (line,col) 形を正規化" "$ERR" "v2/src/a.ts: error TS2322: msg one"
assert_contains "T7-1 :line:col - 形を正規化" "$ERR" "v2/src/b.ts: error TS2345: msg two"
assert_contains "T7-1 色の制御文字を落とす" "$ERR" "v2/src/c.ts: error TS1005: colored"
assert_eq "T7-1 errors=3" "3" "$(jq_end .typecheck.errors)"
assert_eq "T7-1 errors_in_diff=2" "2" "$(jq_end .typecheck.errors_in_diff)"
assert_contains "T7-1 差分の内外の件数を書く" "$ERR" "PR の差分のファイル 2 件・差分の外 1 件"
new_case
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1 FAKE_OUT_TYPECHECK="$TS_OUT" FAKE_GH_DIFF=fail
assert_eq "T7-2 差分が取れなくても outcome は failed のまま" "failed" "$(jq_end .outcome)"
assert_eq "T7-2 errors_in_diff は null" "null" "$(jq_end .typecheck.errors_in_diff)"
assert_contains "T7-2 差分を取れなかったと書く" "$ERR" "差分を取れなかった"
new_case
write_conf o__r <<EOF
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
EOF
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1 FAKE_OUT_TYPECHECK="$TS_OUT"
assert_contains "T7-3 WORKDIR=. なら前に付けない" "$ERR" "
  src/a.ts: error TS2322: msg one"

# 実物の型検査（tsrs）の出力の形: npm script の行・tsc と同じ (line,col) 形・字下げの続きの行（数えない）
REAL_OUT='$ bash scripts/lock.sh tsrs --noEmit --incremental -p tsconfig.json\nproject/tools/x/index.ts(180,22): error TS2345: Argument of type '"'"'A'"'"' is not assignable to parameter of type '"'"'B'"'"'.\n  Type '"'"'"C"'"'"' is not assignable to type '"'"'B'"'"'.\nFound 1 error in project/tools/x/index.ts:180'
new_case
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1 FAKE_OUT_TYPECHECK="$REAL_OUT"
assert_eq "T7-6 実物の形: 続きの行は数えない" "1" "$(jq_end .typecheck.errors)"
assert_contains "T7-6 実物の形を正規化" "$ERR" "v2/project/tools/x/index.ts: error TS2345: Argument of type 'A' is not assignable to parameter of type 'B'."

# --- --run を相対パスで（別の repo の WORKDIR=v2）---
new_case
( cd "$REPO_ROOT" && hook_env bash shared/scripts/hook-pr-local-checks.sh --run "$C_REPO" ) >"$C/out" 2>"$C/err"
RC=$?
assert_eq "T7-4 --run の成功は exit 0" "0" "$RC"
assert_contains "T7-4 --run は結果を stdout に出す" "$(cat "$C/out")" "[pr-local-checks] PR #12"
assert_eq "T7-4 trigger=manual" "manual" "$(jq_end .trigger)"
assert_eq "T7-4 相対パスの起動でも内側が走る" "passed" "$(jq_end .typecheck.status)"
( cd "$REPO_ROOT" && hook_env FAKE_RC_TYPECHECK=1 bash shared/scripts/hook-pr-local-checks.sh --run "$C_REPO" ) >"$C/out" 2>"$C/err"
assert_eq "T7-5 --run の失敗は exit 1" "1" "$?"

# ============================================================
# 上限の丸め・表示の上限・記録の失敗・gh の時間切れ・--run のエラー・outcome の優先順位
# ============================================================
for pair in "abc:1200" "9999:1500" "300:300"; do
    new_case
    write_conf o__r <<EOF
WORKDIR=v2
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
TIMEOUT=${pair%%:*}
EOF
    run_hook "$(pr_input)"
    assert_eq "TX-1 TIMEOUT=${pair%%:*} は ${pair#*:} 秒として扱う" "${pair#*:}" "$(jq_end .timeout_s)"
done
new_case
write_conf o__r <<EOF
TIMEOUT=abc
TYPECHECK=fake-check.sh typecheck
EOF
run_hook "$(pr_input)"
assert_eq "TX-2 設定が不正で TIMEOUT も数値でなくても記録は残る（timeout_s=null）" "config-error null" "$(jq_end '"\(.outcome) \(.timeout_s)"')"

many=""
for i in $(seq 1 25); do many="${many}src/e$i.ts(1,1): error TS2322: e$i\n"; done
new_case
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1 FAKE_OUT_TYPECHECK="$many"
assert_eq "TX-3 型エラーは 25 件と数える" "25" "$(jq_end .typecheck.errors)"
assert_eq "TX-3 表示は 20 件まで" "20" "$(printf '%s\n' "$ERR" | grep -c '^  v2/src/e[0-9]*\.ts: error')"
assert_contains "TX-3 全件のログの場所を書く" "$ERR" "…（全件は"

lines=""
for i in $(seq 1 50); do lines="${lines}smoke-line-$i\n"; done
new_case
run_hook "$(pr_input)" FAKE_RC_SMOKE=1 FAKE_OUT_SMOKE="$lines"
assert_not_contains "TX-4 失敗したスモークの出力は末尾 30 行だけ（先頭は載せない）" "$ERR" "smoke-line-1
"
assert_contains "TX-4 末尾の行は載せる" "$ERR" "smoke-line-50"

# 記録を書けない（jsonl の場所がディレクトリ）: 成功でも黙らずに知らせる
new_case
mkdir -p "$C_JSONL"
run_hook "$(pr_input)"
assert_eq "TX-5 記録を書けなければ成功でも exit 2" "2" "$RC"
assert_contains "TX-5 記録を書けなかったと書く" "$ERR" "記録（"

new_case
t0=$(date +%s)
run_hook "$(pr_input)" FAKE_GH_VIEW_SLEEP=10 PR_LOCAL_CHECKS_GH_TIMEOUT=1
t1=$(date +%s)
assert_eq "TX-6 gh pr view の時間切れは gh-error" "gh-error" "$(jq_end .outcome)"
assert_eq "TX-6 gh の上限で止める" "true" "$([ $((t1 - t0)) -lt 8 ] && echo true || echo false)"
new_case
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1 FAKE_OUT_TYPECHECK="$TS_OUT" FAKE_GH_DIFF_SLEEP=10 PR_LOCAL_CHECKS_GH_TIMEOUT=1
assert_eq "TX-7 gh pr diff の時間切れは印なし（errors_in_diff=null）で failed のまま" "failed null" "$(jq_end '"\(.outcome) \(.typecheck.errors_in_diff)"')"

new_case
( hook_env bash "$HOOK" --run "$WORK" ) >"$C/out" 2>&1
assert_eq "TX-8 --run: git でない dir は exit 1" "1" "$?"
( cd "$C_REPO" && "$REAL_GIT" remote remove origin )
( hook_env bash "$HOOK" --run "$C_REPO" ) >"$C/out" 2>&1
assert_eq "TX-8 --run: origin が無ければ exit 1" "1" "$?"
assert_contains "TX-8 --run: origin を読めないと書く" "$(cat "$C/out")" "origin を読めません"
new_case
rm -f "$C/config/o__r.conf"
( hook_env bash "$HOOK" --run "$C_REPO" ) >"$C/out" 2>&1
assert_eq "TX-8 --run: 設定が無ければ exit 1" "1" "$?"
assert_contains "TX-8 --run: 設定が無いと書く" "$(cat "$C/out")" "設定がありません"

new_case
conf_pre "" "false"
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1
assert_eq "TX-9 failed と skipped-prereq が並べば failed" "failed" "$(jq_end .outcome)"

# ============================================================
# 生成物・依存の鮮度（FRESHNESS=<元> -> <生成物>）。古ければ検査を流さず skipped-prereq と理由を残す
# ============================================================
conf_fresh() {  # 本文は FRESHNESS の行（stdin）
    { conf_base; cat; } | write_conf o__r
}
mk_pair() {  # $1=元の時刻 $2=生成物の時刻（touch -t の形）
    mkdir -p "$C_REPO/v2/schema" "$C_REPO/v2/gen"
    echo s >"$C_REPO/v2/schema/a.prisma"; echo s >"$C_REPO/v2/schema/b.prisma"
    echo g >"$C_REPO/v2/gen/x.ts"; echo g >"$C_REPO/v2/gen/y.ts"
    touch -t "$1" "$C_REPO/v2/schema/a.prisma" "$C_REPO/v2/schema/b.prisma"
    touch -t "$2" "$C_REPO/v2/gen/x.ts" "$C_REPO/v2/gen/y.ts"
}
new_case
mk_pair 202611270900 202611271000
conf_fresh <<EOF
FRESHNESS=v2/schema -> v2/gen
EOF
run_hook "$(pr_input)"
assert_eq "TF-1 生成物が元より新しければ検査を流す" "passed" "$(jq_end .outcome)"
assert_eq "TF-1 流した回は skip_reason=null" "null" "$(jq_end .skip_reason)"

new_case
mk_pair 202611271000 202611270900
conf_fresh <<EOF
FRESHNESS=v2/schema -> v2/gen
EOF
run_hook "$(pr_input)"
assert_eq "TF-2 生成物が元より古ければ skipped-prereq" "skipped-prereq" "$(jq_end .outcome)"
assert_eq "TF-2 検査は流れない" "" "$(cat "$C_TIMELINE")"
assert_eq "TF-2 型検査もスモークも skipped-prereq" "skipped-prereq skipped-prereq" "$(jq_end '"\(.typecheck.status) \(.smoke.status)"')"
assert_contains "TF-2 理由に古い組を書く" "$(jq_end .skip_reason)" "v2/gen"
assert_contains "TF-2 理由に元を書く" "$(jq_end .skip_reason)" "v2/schema"
assert_eq "TF-2 起こす（exit 2）" "2" "$RC"
assert_contains "TF-2 結果の文に理由を書く" "$ERR" "古い"
assert_eq "TF-2 worktree を書き換えない（生成物の時刻はそのまま）" "202611270900" "$(stat -f %Sm -t %Y%m%d%H%M "$C_REPO/v2/gen/x.ts")"

# 生成物の中に 1 つでも元より古いファイルがあれば古い（一部だけ生成し直した状態を新しいとみなさない）
new_case
mk_pair 202611271000 202611271100
touch -t 202611270800 "$C_REPO/v2/gen/y.ts"
conf_fresh <<EOF
FRESHNESS=v2/schema -> v2/gen
EOF
run_hook "$(pr_input)"
assert_eq "TF-3 生成物の一番古いファイルで比べる" "skipped-prereq" "$(jq_end .outcome)"

# 単一のファイルの組（lockfile と install の記録）
new_case
echo l >"$C_REPO/lock.yaml"; mkdir -p "$C_REPO/nm"; echo l >"$C_REPO/nm/lock.yaml"
touch -t 202611271200 "$C_REPO/lock.yaml"; touch -t 202611271100 "$C_REPO/nm/lock.yaml"
conf_fresh <<EOF
FRESHNESS=v2/schema -> v2/gen
FRESHNESS=lock.yaml -> nm/lock.yaml
EOF
mk_pair 202611270900 202611271000
run_hook "$(pr_input)"
assert_eq "TF-4 2 つ目の組（ファイル同士）が古ければ飛ばす" "skipped-prereq" "$(jq_end .outcome)"
assert_contains "TF-4 理由は 2 つ目の組" "$(jq_end .skip_reason)" "nm/lock.yaml"

new_case
mkdir -p "$C_REPO/v2/schema"; echo s >"$C_REPO/v2/schema/a.prisma"
conf_fresh <<EOF
FRESHNESS=v2/schema -> v2/gen
EOF
run_hook "$(pr_input)"
assert_eq "TF-5 生成物が無ければ skipped-prereq" "skipped-prereq" "$(jq_end .outcome)"
assert_contains "TF-5 理由に生成物が無いと書く" "$(jq_end .skip_reason)" "ありません"

conf_fresh_err() {  # $1=名前 $2=FRESHNESS の行
    new_case
    mk_pair 202611270900 202611271000
    printf '%s\n' "$2" | conf_fresh
    run_hook "$(pr_input)"
    assert_eq "TF-6 $1: config-error" "config-error" "$(jq_end .outcome)"
}
conf_fresh_err "元が無い" "FRESHNESS=v2/nope -> v2/gen"
conf_fresh_err "矢印が無い" "FRESHNESS=v2/schema v2/gen"
conf_fresh_err ".. を含む" "FRESHNESS=../x -> v2/gen"
conf_fresh_err "絶対パス" "FRESHNESS=v2/schema -> /tmp"

# 前提の確認の失敗にも理由を残す（外の automation が数える）
new_case
conf_pre "false" ""
run_hook "$(pr_input)"
assert_contains "TF-7 前提の確認の失敗は skip_reason に書く" "$(jq_end .skip_reason)" "typecheck-precheck"

# ============================================================
# 途中で止まった回・記録の失敗・ロック待ちの定義・孫の停止・鮮度の未設定・jq 不在・WORKDIR の書き方
# ============================================================
# 内側がロック取得後に死ぬ（検査のコマンドから親 = 内側を KILL）と、成功にせず inner-error で起こす
new_case
write_conf o__r <<EOF
WORKDIR=v2
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=kill -KILL \$PPID; sleep 1
SMOKE=fake-check.sh smoke
EOF
run_hook "$(pr_input)" ORCA_TERMINAL_HANDLE=structworker_abc
assert_eq "TI-1 内側が途中で死んだ回は exit 2" "2" "$RC"
assert_eq "TI-1 outcome=inner-error" "inner-error" "$(jq_end .outcome)"
assert_contains "TI-1 内側が途中で終わったと書く" "$ERR" "内側が途中で終わりました"
assert_contains "TI-1 次にすることを書く" "$ERR" "次にすること:"
assert_contains "TI-1 worker なら coordinator に知らせる" "$ERR" "coordinator"

# 外側が TERM で止められたら、ロックと検査を止めてから終わる（end の行は書かない = 途中で殺された回）
new_case
printf '%s' "$(pr_input)" | hook_env FAKE_STUBBORN="$MARK-outer" PR_LOCAL_CHECKS_KILL_GRACE=1 PR_LOCAL_CHECKS_LOCK_GRACE=1 \
    bash -c 'echo $$ >"$0"; exec bash "$1"' "$C/hook.pid" "$HOOK" >/dev/null 2>&1 &
bg=$!
for _ in $(seq 1 50); do grep -q '^start typecheck' "$C_TIMELINE" && break; sleep 0.1; done
kill -TERM "$(cat "$C/hook.pid")" 2>/dev/null
t0=$(date +%s)
wait "$bg" 2>/dev/null
for _ in $(seq 1 100); do [ "$(pgrep -f "$MARK-outer" | wc -l | tr -d ' ')" = 0 ] && break; sleep 0.1; done
assert_eq "TO-1 外側が TERM で止められても検査の子孫が残らない" "0" "$(pgrep -f "$MARK-outer" | wc -l | tr -d ' ')"
assert_eq "TO-1 外側は 15 秒以内に終わる" "true" "$([ $(( $(date +%s) - t0 )) -lt 15 ] && echo true || echo false)"
assert_eq "TO-1 ロックが外れている" "yes" "$(lockf -t 0 "$C_LOCKFILE" true 2>/dev/null && echo yes || echo no)"
assert_eq "TO-1 end の行は書かない（start だけ）" "1 0" "$(grep -c '"event":"start"' "$C_JSONL") $(grep -c '"event":"end"' "$C_JSONL")"
pkill -KILL -f "$MARK-outer" 2>/dev/null

# 記録の失敗の変数を外から持ち込まない
new_case
run_hook "$(pr_input)" JSONL_FAILED=1
assert_eq "TJ-1 外から JSONL_FAILED を持ち込んでも、書けた回の成功は exit 0" "0" "$RC"
# end の行を作る jq が失敗したら、空の行を書かずに知らせる
new_case
mkdir -p "$C/jqbin"
printf '%s\n' '#!/bin/bash' 'case "$*" in *event:\"end\"*) exit 5 ;; esac' "exec \"$REAL_JQ\" \"\$@\"" >"$C/jqbin/jq"
chmod +x "$C/jqbin/jq"
run_hook "$(pr_input)" PATH="$C/jqbin:$BIN:/usr/bin:/bin:/usr/sbin:/sbin"
assert_eq "TJ-2 end の行を作れなければ空の行を書かない" "0" "$(grep -c '^$' "$C_JSONL")"
assert_eq "TJ-2 end の行を作れなければ成功でも exit 2" "2" "$RC"
assert_contains "TJ-2 記録を書けなかったと書く" "$ERR" "記録（"

# ロック待ちの定義: 取りに行ってから取れるまで（gh の時間を混ぜない）・ロック前に終わった回は null
new_case
run_hook "$(pr_input)" FAKE_GH_VIEW_SLEEP=2
assert_eq "TW-1 gh pr view の時間をロック待ちに混ぜない" "true" "$(jq_end '.lock_wait_s < 2')"
new_case
run_hook "$(pr_input)" FAKE_GH_VIEW=fail
assert_eq "TW-2 ロックまで行かなかった回の lock_wait_s は null" "null" "$(jq_end .lock_wait_s)"
new_case
conf_timeout 2
lockf -k "$C_LOCKFILE" sleep 8 &
holder=$!
sleep 0.5
run_hook "$(pr_input)" "${fast_kill[@]}"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
assert_eq "TW-3 ロックを取れずに切れた回は諦めるまでの秒数（1 以上）" "true" "$(jq_end '.lock_wait_s >= 1')"

# 前提確認の締切で孫まで止める
new_case
write_conf o__r <<EOF
WORKDIR=v2
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
TYPECHECK_PRECHECK=bash -c "bash -c 'sleep 30; : $MARK-grand' & wait"
EOF
t0=$(date +%s)
run_hook "$(pr_input)" PR_LOCAL_CHECKS_PRECHECK_TIMEOUT=1
assert_eq "TG-1 前提確認の締切で孫のプロセスまで止める" "0" "$(pgrep -f "$MARK-grand" | wc -l | tr -d ' ')"
assert_eq "TG-1 孫を待たずに終わる" "true" "$([ $(( $(date +%s) - t0 )) -lt 15 ] && echo true || echo false)"
pkill -KILL -f "$MARK-grand" 2>/dev/null

# 鮮度で飛ばした回でも、設定していない検査は not-configured
new_case
mk_pair 202611271000 202611270900
write_conf o__r <<EOF
WORKDIR=v2
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
FRESHNESS=v2/schema -> v2/gen
EOF
run_hook "$(pr_input)"
assert_eq "TF-8 鮮度で飛ばしても未設定のスモークは not-configured" "skipped-prereq not-configured" "$(jq_end '"\(.typecheck.status) \(.smoke.status)"')"

# jq が無ければ何もしない（全 Bash で起こさない）
new_case
printf '%s' "$(pr_input)" | env -i PATH=/var/empty HOME="$C/home" /bin/bash "$HOOK" >"$C/out" 2>"$C/err"
assert_eq "TQ-1 jq が無ければ exit 0" "0" "$?"
assert_eq "TQ-1 jq が無ければ stderr 空" "" "$(cat "$C/err")"

# WORKDIR の書き方（./v2/）で差分の印が外れない
new_case
write_conf o__r <<EOF
WORKDIR=./v2/
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
EOF
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1 FAKE_OUT_TYPECHECK="$TS_OUT" FAKE_GH_DIFF="v2/src/a.ts v2/src/c.ts"
assert_eq "TD-1 WORKDIR=./v2/ でも差分の印が付く" "2" "$(jq_end .typecheck.errors_in_diff)"

# 内側は外側が run_dir に写したスクリプトで起動する
new_case
run_hook "$(pr_input)" FAKE_LOCK_ARGS="$C/lockargs"
assert_contains "TV-1 内側は run_dir の写しで起動する" "$(cat "$C/lockargs")" "/hook.sh --inner"

# ============================================================
# Ready（READY_ON_PASS=1）: 作った PR 1 本が両方 passed・draft・検査の前後で変わらず・head が同じときだけ gh pr ready
# 各ケースは R1 から条件を 1 つだけ崩す
# ============================================================
conf_ready() {  # $1=設定の値（既定 1）。conf_base に READY_ON_PASS を足す
    { conf_base; echo "READY_ON_PASS=${1:-1}"; } | write_conf o__r
}
ready_calls() { grep -c '^gh pr ready' "$CALLS" 2>/dev/null; }
# ready_case: 名前・hook の rc・ready の値・gh pr ready の回数をまとめて見る
ready_case() {  # $1=名前 $2=期待 rc $3=期待 ready $4=期待回数
    assert_eq "$1: rc" "$2" "$RC"
    assert_eq "$1: ready" "$3" "$(jq_end .ready)"
    assert_eq "$1: gh pr ready の回数" "$4" "$(ready_calls)"
}

new_case; conf_ready
run_hook "$(pr_input)"
ready_case "R1 両方 passed・draft・head 同じ・範囲がきれい" 0 "done" 1
assert_eq "R1 打つ相手は作った PR（12）" "gh pr ready 12" "$(grep '^gh pr ready' "$CALLS")"
assert_eq "R1 stderr 空（起こさない）" "" "$ERR"
assert_eq "R1 checked_head は検査した HEAD" "$("$REAL_GIT" -C "$C_REPO" rev-parse HEAD)" "$(jq_end .checked_head)"

new_case
run_hook "$(pr_input)"
ready_case "R2 設定キー無し" 0 off 0

new_case; conf_ready
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1
ready_case "R3 型検査が failed" 2 off 0
assert_contains "R3 型検査の結果は今と同じく書く" "$ERR" "- 型検査: failed"
assert_contains "R3 直して --run で流し直すと書く" "$ERR" "passed なら hook が Ready にする"

new_case
mk_pair 202611271000 202611270900
{ conf_base; echo "READY_ON_PASS=1"; echo "FRESHNESS=v2/schema -> v2/gen"; } | write_conf o__r
run_hook "$(pr_input)"
ready_case "R4 生成物が古い（skipped-prereq）" 2 off 0

new_case; conf_ready
run_hook "$(pr_input)" FAKE_GH_HEAD_AFTER=0000000000000000000000000000000000000000
ready_case "R5 検査の後に PR の head が動いた" 2 skipped-head 0
assert_contains "R5 Ready にしなかったと理由を書く" "$ERR" "Ready にしなかった（skipped-head）"

new_case; conf_ready
run_hook "$(pr_input)" FAKE_GH_DRAFT=false
ready_case "R6 既に Ready" 0 already 0

new_case; conf_ready
run_hook "$(pr_input)" FAKE_GH_READY=fail
ready_case "R7 gh pr ready が失敗" 2 failed 1
assert_contains "R7 gh の stderr を添える" "$ERR" "boom ready"

new_case; conf_ready
echo changed >>"$C_REPO/v2/a.txt"
run_hook "$(pr_input)"
ready_case "R8 WORKDIR の中に未コミットの変更" 2 skipped-dirty 0

new_case; conf_ready
mkdir -p "$C_REPO/.claude"; echo x >"$C_REPO/.claude/local.json"
run_hook "$(pr_input)"
ready_case "R9 WORKDIR の外だけの未コミットの変更では止めない" 0 "done" 1
assert_eq "R9 記録の dirty は worktree 全体のまま" "true" "$(jq_end .dirty)"

new_case; conf_ready
run_hook "$(pr_input)" FAKE_GH_STATE=CLOSED
ready_case "R10 PR が閉じている" 2 skipped-closed 0

new_case; conf_ready yes
run_hook "$(pr_input)"
assert_eq "R11 READY_ON_PASS=yes は config-error" "config-error" "$(jq_end .outcome)"
ready_case "R11 不正な値" 2 off 0

new_case; conf_ready
( cd "$REPO_ROOT" && hook_env bash shared/scripts/hook-pr-local-checks.sh --run "$C_REPO" ) >"$C/out" 2>"$C/err"
RC=$?
assert_eq "R12 --run で Ready にできれば 0" "0" "$RC"
assert_eq "R12 --run でも gh pr ready を 1 回" "1" "$(ready_calls)"
assert_contains "R12 --run の stdout に Ready の行" "$(cat "$C/out")" "- Ready: done"
new_case; conf_ready
( cd "$REPO_ROOT" && hook_env FAKE_GH_HEAD_AFTER=0000000000000000000000000000000000000000 bash shared/scripts/hook-pr-local-checks.sh --run "$C_REPO" ) >"$C/out" 2>"$C/err"
RC=$?
assert_eq "R12 --run で Ready にできなければ 1" "1" "$RC"
assert_eq "R12 --run で head が違えば打たない" "0" "$(ready_calls)"

new_case; conf_ready
run_hook "$(pr_input)" FAKE_GH_VIEW2=fail
ready_case "R13 Ready の前の引き直しが失敗" 2 failed 0

new_case; conf_ready
run_hook "$(pr_input)" FAKE_GH_VIEW2=garbage
ready_case "R23 Ready の前の引き直しが成功しても出力を読めない" 2 failed 0

new_case; conf_ready
run_hook "$(pr_input 'gh pr create --head other --fill' 'https://github.com/o/r/pull/13')"
ready_case "R14 作った PR（13）と検査した PR（12）が違う" 2 skipped-unbound 0

new_case; conf_ready
run_hook "$(pr_input 'gh stack submit --auto')"
ready_case "R15 stack は Ready にしない" 0 off-stack 0

new_case
write_conf o__r <<EOF2
WORKDIR=v2
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
READY_ON_PASS=1
EOF2
run_hook "$(pr_input)"
assert_eq "R16 型検査だけで outcome は passed" "passed" "$(jq_end .outcome)"
ready_case "R16 起動スモークが設定に無い" 2 skipped-incomplete 0

new_case; conf_ready
run_hook "$(pr_input)" FAKE_TYPECHECK_SIDE='echo changed >>a.txt'
ready_case "R17 検査の間に範囲の中のファイルが変わった" 2 skipped-changed 0

new_case; conf_ready
run_hook "$(pr_input)" FAKE_TYPECHECK_SIDE='git commit -q --allow-empty -m moved'
ready_case "R18 検査の間に HEAD が動いた" 2 skipped-changed 0

new_case; conf_ready
run_hook "$(pr_input)" FAKE_GH_HEAD_POST=1111111111111111111111111111111111111111
ready_case "R19 Ready の直後に head が動いた" 2 done-head-changed 1
assert_contains "R19 未検査の head を知らせる" "$ERR" "11111111"

new_case; conf_ready
run_hook "$(pr_input)" FAKE_LOCK_TOP="$C/home"
ready_case "R20 範囲の git status が失敗（fail-closed）" 2 skipped-dirty 0
new_case; conf_ready
run_hook "$(pr_input)" FAKE_LOCK_RM_SCOPE=1
ready_case "R20 範囲のファイルが読めない（fail-closed）" 2 skipped-dirty 0

new_case
mkdir -p "$C_JSONL"
( cd "$REPO_ROOT" && hook_env bash shared/scripts/hook-pr-local-checks.sh --run "$C_REPO" ) >"$C/out" 2>"$C/err"
assert_eq "R21 設定キー無し・記録を書けない --run の passed は 0（今と同じ）" "0" "$?"

new_case; conf_ready
run_hook "$(pr_input)" FAKE_GH_VIEW_POST=fail
ready_case "R22 Ready の後の引き直しが失敗しても done" 0 "done" 1

# ============================================================
# verified_head: Ready の条件（outcome passed・両方 passed・検査中に変化なし・範囲がきれい）を満たした回だけ
# 検査した HEAD を書く。READY_ON_PASS によらず付く（gate が読む）
# ============================================================
head_of() { "$REAL_GIT" -C "$C_REPO" rev-parse HEAD; }

new_case
run_hook "$(pr_input)"
assert_eq "V-1 両方 passed・範囲がきれい → verified_head は検査した HEAD" "$(head_of)" "$(jq_end .verified_head)"

new_case; conf_ready
run_hook "$(pr_input)"
assert_eq "V-1b READY_ON_PASS=1 の done の回も verified_head が付く" "$(head_of)" "$(jq_end .verified_head)"

new_case
echo changed >>"$C_REPO/v2/a.txt"
run_hook "$(pr_input)"
assert_eq "V-2 範囲に未コミットの変更 → verified_head は null" "null" "$(jq_end .verified_head)"
assert_eq "V-2 outcome は passed のまま（Ready の条件だけが満たない）" "passed" "$(jq_end .outcome)"

new_case
run_hook "$(pr_input)" FAKE_TYPECHECK_SIDE='git commit -q --allow-empty -m moved'
assert_eq "V-3 検査の間に HEAD が動いた → null" "null" "$(jq_end .verified_head)"

new_case
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1
assert_eq "V-4 型検査が failed → null" "null" "$(jq_end .verified_head)"
new_case
write_conf o__r <<EOF2
WORKDIR=v2
LOCK=bash $BIN/fake-lock.sh
TYPECHECK=fake-check.sh typecheck
EOF2
run_hook "$(pr_input)"
assert_eq "V-4b 起動スモークが設定に無い → null" "null" "$(jq_end .verified_head)"

new_case
run_hook "$(pr_input)" FAKE_LOCK_RC_AFTER=3
assert_eq "V-5 両方の status を書いた後にロックが rc≠0 → outcome inner-error" "inner-error" "$(jq_end .outcome)"
assert_eq "V-5 inner-error の回は verified_head が null" "null" "$(jq_end .verified_head)"

# ============================================================
# Ready の前の検査（--pre-ready）: --run と同じ流れを trigger pre-ready・上限 420 秒で流す。
# exit 0 は passed・verified・Ready の条件 OK・記録を書けた回だけ（gate がその記録で通すため）
# ============================================================
pre_ready() {  # 引数は --pre-ready の後ろ（例: --pr 12 <dir>）。環境変数は PRE_ENV（配列）で足す
    ( cd "$REPO_ROOT" && hook_env "${PRE_ENV[@]+"${PRE_ENV[@]}"}" bash shared/scripts/hook-pr-local-checks.sh --pre-ready "$@" ) >"$C/out" 2>"$C/err"
    RC=$?
    OUT="$(cat "$C/out")"
}
PRE_ENV=()

new_case
pre_ready --pr 12 "$C_REPO"
assert_eq "P-1 passed・範囲がきれい → exit 0" "0" "$RC"
assert_eq "P-1 trigger=pre-ready（作成時の回と区別できる）" "pre-ready" "$(jq_end .trigger)"
assert_eq "P-1 verified_head は検査した HEAD" "$(head_of)" "$(jq_end .verified_head)"
assert_contains "P-1 stdout に Ready の前の検査の結果" "$OUT" "Ready の前の検査: 通った"

for pair in "1200:420" "300:300"; do
    new_case
    { conf_base; echo "TIMEOUT=${pair%%:*}"; } | write_conf o__r
    pre_ready --pr 12 "$C_REPO"
    assert_eq "P-2 TIMEOUT=${pair%%:*} の --pre-ready は ${pair#*:} 秒" "${pair#*:}" "$(jq_end .timeout_s)"
done
new_case
{ conf_base; echo "TIMEOUT=1200"; } | write_conf o__r
run_hook "$(pr_input)"
assert_eq "P-2b 作成時の回の上限は変えない（1200）" "1200" "$(jq_end .timeout_s)"

new_case
echo changed >>"$C_REPO/v2/a.txt"
pre_ready --pr 12 "$C_REPO"
assert_eq "P-3 範囲に未コミットの変更 → exit 1" "1" "$RC"
assert_contains "P-3 理由を出す" "$OUT" "検査範囲に未コミットの変更がある"

new_case
PRE_ENV=(FAKE_GH_HEAD=0000000000000000000000000000000000000000)
pre_ready --pr 12 "$C_REPO"
PRE_ENV=()
assert_eq "P-4 PR の head がローカルの HEAD と違う → skipped-moved" "skipped-moved" "$(jq_end .outcome)"
assert_eq "P-4 exit 1" "1" "$RC"

new_case; conf_ready
pre_ready --pr 12 "$C_REPO"
assert_eq "P-5 READY_ON_PASS=1 では hook が Ready にして exit 0" "0" "$RC"
assert_eq "P-5 gh pr ready を 1 回" "gh pr ready 12" "$(grep '^gh pr ready' "$CALLS")"

new_case; conf_ready
PRE_ENV=(FAKE_LOCK_ARGS="$C/lockargs")
pre_ready --pr 13 "$C_REPO"
PRE_ENV=()
assert_eq "P-6 --pr が checkout 中のブランチの PR と違う → pr-mismatch" "pr-mismatch" "$(jq_end .outcome)"
assert_eq "P-6 exit 1" "1" "$RC"
assert_eq "P-6 READY_ON_PASS=1 でも gh pr ready を打たない" "0" "$(ready_calls)"
assert_eq "P-6 ロックを起動しない" "no" "$([ -e "$C/lockargs" ] && echo yes || echo no)"
assert_eq "P-6 検査を流さない" "" "$(cat "$C_TIMELINE")"
assert_contains "P-6 両方の番号を出す" "$OUT" "#13"
assert_contains "P-6 両方の番号を出す（checkout 中の PR）" "$OUT" "#12"

new_case
mkdir -p "$C_JSONL"
pre_ready --pr 12 "$C_REPO"
assert_eq "P-7 記録を書けない回は passed でも exit 1" "1" "$RC"

new_case
( cd "$REPO_ROOT" && env -i PATH="$BIN:/bin" HOME="$C/home" PR_LOCAL_CHECKS_CONFIG_DIR="$C/config" \
    PR_LOCAL_CHECKS_LOG_DIR="$C_LOG" FAKE_CALLS="$CALLS" /bin/bash shared/scripts/hook-pr-local-checks.sh --pre-ready --pr 12 "$C_REPO" ) >"$C/out" 2>"$C/err"
assert_eq "P-8 jq が無ければ exit 1" "1" "$?"

for bad in 'abc' ''; do
    new_case
    if [ -n "$bad" ]; then pre_ready --pr "$bad" "$C_REPO"; else pre_ready --pr; fi
    assert_eq "P-9 --pr の値が「${bad:-なし}」なら exit 1" "1" "$RC"
    assert_contains "P-9 --pr の値が「${bad:-なし}」なら番号を求める" "$OUT" "PR の番号を渡します"
    assert_eq "P-9 --pr の値が「${bad:-なし}」なら検査を流さない" "" "$(cat "$C_TIMELINE")"
done

new_case; conf_ready
PRE_ENV=(FAKE_GH_READY=fail)
pre_ready --pr 12 "$C_REPO"
PRE_ENV=()
assert_eq "P-10 READY_ON_PASS=1 で gh pr ready が失敗した回は exit 1" "1" "$RC"
assert_eq "P-10 記録は passed（gate は通す）" "passed" "$(jq_end .outcome)"

# ============================================================
# Ready の前の照合（--gate。PreToolUse）: gh pr ready の PR の今の head に verified_head の記録が無ければ deny する
# ============================================================
GATE_JSONL_NAME=pr-ready-gate.jsonl
gate_input() {  # $1=command $2=cwd [$3=turn_id] [$4=tool_input.workdir]
    "$REAL_JQ" -cn --arg c "$1" --arg d "$2" --arg t "${3:-}" --arg w "${4:-}" \
        '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:({command:$c} + (if $w == "" then {} else {workdir:$w} end)),cwd:$d,session_id:"s"}
         + (if $t == "" then {} else {turn_id:$t} end)'
}
run_gate() {  # $1=入力の JSON、以降 KEY=VALUE
    local input="$1"
    shift
    printf '%s' "$input" | hook_env "$@" bash "$HOOK" --gate >"$C/out" 2>"$C/err"
    RC=$?
    OUT="$(cat "$C/out")"
    ERR="$(cat "$C/err")"
}
gate_decision() {  # 出力なしは通す（PreToolUse の既定）
    if [ -z "$OUT" ]; then echo allow; return; fi
    printf '%s' "$OUT" | "$REAL_JQ" -r '.hookSpecificOutput.permissionDecision // "allow"' 2>/dev/null || echo "unparsable"
}
gate_reason() { printf '%s' "$OUT" | "$REAL_JQ" -r '.hookSpecificOutput.permissionDecisionReason // ""' 2>/dev/null; }
gate_log_last() { tail -1 "$C_LOG/$GATE_JSONL_NAME" 2>/dev/null | "$REAL_JQ" -r "$1"; }
gh_calls() { grep -c '^gh ' "$CALLS" 2>/dev/null; }
write_end() {  # $1=repo $2=pr $3=verified_head（null は空）$4=checked_head
    mkdir -p "$C_LOG"
    "$REAL_JQ" -cn --arg r "$1" --argjson p "$2" --arg v "$3" --arg c "$4" \
        '{schema:1,event:"end",run_id:"manual-1",trigger:"create",repo:$r,pr:$p,outcome:"passed",checked_head:$c,
          verified_head:(if $v == "" then null else $v end),ready:"off"}' >>"$C_JSONL"
}
clear_calls() { : >"$CALLS"; : >"$C_TIMELINE"; }

# --- 通す: 作成時の回（実際の create の記録）で今の head が verified ---
new_case
run_hook "$(pr_input)"
clear_calls
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")"
assert_eq "G-1 作成時から head が変わっていなければ通す（出力なし）" "allow" "$(gate_decision)"
assert_eq "G-1 rc 0" "0" "$RC"
assert_eq "G-1 検査を流さない" "" "$(cat "$C_TIMELINE")"
assert_eq "G-1 gh は pr view の 1 回だけ" "1" "$(gh_calls)"
assert_eq "G-1 判定を記録する" "allow-verified" "$(gate_log_last .decision)"
assert_eq "G-1 合った回の run_id を残す" "$(jq_end .run_id)" "$(gate_log_last .run_id)"

# --- 入口から出口まで（AC-3）: 記録なしで止まる → --pre-ready → 同じ head で通る ---
new_case
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")"
assert_eq "G-1b 記録なしは deny" "deny" "$(gate_decision)"
pre_ready --pr 12 "$C_REPO"
assert_eq "G-1b --pre-ready は exit 0" "0" "$RC"
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")"
assert_eq "G-1b --pre-ready の記録で通す" "allow" "$(gate_decision)"

# --- 止める: 記録なし（Claude Code と Codex の入力の両方。Codex は workdir が届いた形。届かない形は G-32）---
for tid in "" "t-1"; do
    new_case
    run_gate "$(gate_input 'gh pr ready 12' "$C_REPO" "$tid" "${tid:+$C_REPO}")"
    assert_eq "G-2 記録なしは deny（turn_id=${tid:-なし}）" "deny" "$(gate_decision)"
    assert_eq "G-2 deny でも rc 0（JSON で伝える）" "0" "$RC"
    assert_contains "G-2 理由に --pre-ready --pr 12" "$(gate_reason)" "--pre-ready --pr 12"
    assert_contains "G-2 理由に PR のブランチの worktree（引用つき）" "$(gate_reason)" "--pre-ready --pr 12 '$C_REPO'"
    assert_eq "G-2 判定を記録する" "deny-unverified" "$(gate_log_last .decision)"
done

new_case
write_end o/r 12 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")"
assert_eq "G-3 古い head の記録だけなら deny" "deny" "$(gate_decision)"
assert_contains "G-3 古い head の記録だけと書く" "$(gate_reason)" "古い head"

# #13512 型: 作成時に型検査が落ち、直したコミットが未検査のまま
new_case
run_hook "$(pr_input)" FAKE_RC_TYPECHECK=1
"$REAL_GIT" -C "$C_REPO" commit -q --allow-empty -m fix
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")"
assert_eq "G-3b 作成時 failed → 直した head は未検査で deny（AC-11）" "deny" "$(gate_decision)"

new_case
write_end o/r 12 "" "$(head_of)"
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")"
assert_eq "G-4 verified_head が null の回（旧形式・条件を満たさない回）だけなら deny" "deny" "$(gate_decision)"
assert_contains "G-4 条件を満たさない回だけと書く" "$(gate_reason)" "条件を満たさない"

new_case
write_end o/r 99 "$(head_of)" "$(head_of)"
write_end x/y 12 "$(head_of)" "$(head_of)"
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")"
assert_eq "G-5 別の PR・別の repo の記録は効かない" "deny" "$(gate_decision)"

for tc in "READY_ON_PASS=1:hook が Ready にする" "READY_ON_PASS=0:gh pr ready を打ち直す"; do
    new_case
    { conf_base; echo "${tc%%:*}"; } | write_conf o__r
    run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")"
    assert_contains "G-17 ${tc%%:*} の手順" "$(gate_reason)" "${tc#*:}"
done

# --- PR を確かめられない・期限・draft でない・抜け道 ---
new_case
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")" FAKE_GH_VIEW=fail
assert_eq "G-8 gh pr view が失敗したら deny（fail-closed）" "deny" "$(gate_decision)"
assert_contains "G-8 確かめられないと書く" "$(gate_reason)" "確かめられない"
assert_eq "G-8 判定を記録する" "deny-error" "$(gate_log_last .decision)"

new_case
t0=$(date +%s)
run_gate "$(gate_input 'gh pr ready 12; gh pr ready 12' "$C_REPO")" FAKE_GH_VIEW_SLEEP=20 PR_LOCAL_CHECKS_GATE_DEADLINE=2
t1=$(date +%s)
assert_eq "G-21 全体の期限を超えたら deny" "deny" "$(gate_decision)"
assert_eq "G-21 2 つの候補でも期限 + 数秒で返る" "true" "$([ $((t1 - t0)) -le 10 ] && echo true || echo "false($((t1 - t0)) 秒)")"

# ログのロックを他者が握っていても、期限 + 数秒で deny を返す（hook の時間切れは操作を止めない）
new_case
mkdir -p "$C_LOG"
lockf -k "$C_LOG/$GATE_JSONL_NAME.lock" sleep 30 &
holder=$!
sleep 0.5
t0=$(date +%s)
run_gate "$(gate_input 'gh pr ready 12; gh pr ready 12' "$C_REPO")" PR_LOCAL_CHECKS_GATE_DEADLINE=6
t1=$(date +%s)
pkill -P "$holder" 2>/dev/null; kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
assert_eq "G-21b ログのロックが握られていても deny" "deny" "$(gate_decision)"
assert_eq "G-21b ログのロック待ちで期限を超えない" "true" "$([ $((t1 - t0)) -le 10 ] && echo true || echo "false($((t1 - t0)) 秒)")"

# 中断できない処理（git worktree list）が長引いても、期限で deny を返す
new_case
t0=$(date +%s)
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")" FAKE_GIT_WT_SLEEP=30 PR_LOCAL_CHECKS_GATE_DEADLINE=4
t1=$(date +%s)
assert_eq "G-21c 案内の git が長引いても deny" "deny" "$(gate_decision)"
assert_contains "G-21c 期限内に照合できなかったと書く" "$(gate_reason)" "期限"
assert_eq "G-21c 期限 + 数秒で返る" "true" "$([ $((t1 - t0)) -le 8 ] && echo true || echo "false($((t1 - t0)) 秒)")"

# 見張りが本体を打ち切ったとき、本体が起こした gh を残さない
new_case
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")" FAKE_GH_VIEW_SLEEP=30 FAKE_GH_PIDFILE="$C/ghpid" \
    PR_LOCAL_CHECKS_GATE_DEADLINE=2 PR_LOCAL_CHECKS_GATE_INNER_DEADLINE=30
assert_eq "G-21d 見張りの打ち切りで deny" "deny" "$(gate_decision)"
sleep 3
ghpid="$(cat "$C/ghpid" 2>/dev/null)"
assert_eq "G-21d gh を起動していた（打ち切りの前に gh まで進んだ）" "true" "$([ -n "$ghpid" ] && echo true || echo false)"
assert_eq "G-21d 打ち切った後に gh が残らない" "gone" "$({ [ -n "$ghpid" ] && kill -0 "$ghpid" 2>/dev/null; } && echo "alive($ghpid)" || echo gone)"

new_case
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")" FAKE_GH_DRAFT=false
assert_eq "G-11 draft でない PR は通す" "allow" "$(gate_decision)"
assert_eq "G-11 判定を記録する" "allow-not-draft" "$(gate_log_last .decision)"

new_case
run_gate "$(gate_input 'PR_LOCAL_CHECKS_READY_GATE=skip gh pr ready 12' "$C_REPO")"
assert_eq "G-12 抜け道の代入は通す" "allow" "$(gate_decision)"
assert_eq "G-12 抜け道は記録に残す" "allow-skip" "$(gate_log_last .decision)"

# --- 対象外は何もしない（gh を呼ばない）---
for cmd in 'gh pr ready 12 --undo' 'echo gh pr ready' 'gh pr create --fill' 'gh pr view 12' 'ls ready'; do
    new_case
    run_gate "$(gate_input "$cmd" "$C_REPO")"
    assert_eq "G-7/15 「${cmd}」は通す" "allow" "$(gate_decision)"
    assert_eq "G-7/15 「${cmd}」で gh を呼ばない" "0" "$(gh_calls)"
done
new_case
rm -f "$C/config/o__r.conf"
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")"
assert_eq "G-6 設定の無い repo は通す" "allow" "$(gate_decision)"
assert_eq "G-6 設定の無い repo で gh を呼ばない" "0" "$(gh_calls)"
new_case
touch "$C/state/disabled"
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")"
assert_eq "G-13 止めている間は通す" "allow" "$(gate_decision)"
assert_eq "G-13 止めている間は gh を呼ばない" "0" "$(gh_calls)"

# --- repo の決め方（gh と同じ順: -R・URL・GH_REPO の代入・環境の GH_REPO・workdir・cd の先）---
new_case
run_hook "$(pr_input)"
H="$(head_of)"
clear_calls
run_gate "$(gate_input 'gh pr ready 12 -R o/r' "$C/home")" FAKE_GH_HEAD="$H"
assert_eq "G-9 git でない場所からの -R o/r でも記録で通す" "allow" "$(gate_decision)"
assert_contains "G-9 gh pr view に -R を渡す" "$(cat "$CALLS")" "-R o/r"
new_case
for cmd in 'gh pr ready 12 -R o/r' 'gh pr ready 12 --repo=O/R' 'gh pr ready https://github.com/o/r/pull/12' 'GH_REPO=o/r gh pr ready 12' "cd $C_REPO && gh pr ready 12"; do
    run_gate "$(gate_input "$cmd" "$C/home")" FAKE_GH_HEAD="$(head_of)"
    assert_eq "G-9/10/16/18 「${cmd}」は o/r の設定で判定（記録なしで deny）" "deny/deny-unverified" "$(gate_decision)/$(gate_log_last .decision)"
done
for gr in o/r github.com/o/r; do
    run_gate "$(gate_input 'gh pr ready 12' "$C/home")" FAKE_GH_HEAD="$(head_of)" GH_REPO="$gr"
    assert_eq "G-19 環境の GH_REPO=${gr} で判定" "deny/deny-unverified" "$(gate_decision)/$(gate_log_last .decision)"
done
run_gate "$(gate_input 'gh pr ready 12' "$C/home" t-1 "$C_REPO")"
assert_eq "G-20 Codex の workdir の repo で判定" "deny/deny-unverified" "$(gate_decision)/$(gate_log_last .decision)"
run_gate "$(gate_input 'gh pr ready 12' "$C/home")"
assert_eq "G-20b repo が決まらなければ通す（gh も決められない）" "allow" "$(gate_decision)"
run_gate "$(gate_input 'GH_REPO=GitHub.com/o/r gh pr ready 12' "$C/home")" FAKE_GH_HEAD="$(head_of)"
assert_eq "G-18b host が大文字の GH_REPO でも o/r で判定" "deny/deny-unverified" "$(gate_decision)/$(gate_log_last .decision)"

# --- gh が Ready にする PR とそろえる（URL は -R より優先・推定した repo を補わない・gh の url を正とする）---
new_case
clear_calls
run_gate "$(gate_input 'gh pr ready https://github.com/o/r/pull/12 -R x/y' "$C/home")" FAKE_GH_HEAD="$(head_of)"
assert_eq "G-28 URL のセレクタは -R より優先（o/r の設定で判定）" "deny/deny-unverified/o/r" "$(gate_decision)/$(gate_log_last .decision)/$(gate_log_last .repo)"
new_case
run_gate "$(gate_input 'gh pr ready -R o/r' "$C/home")"
assert_eq "G-29 セレクタ無しの -R は通す（gh 自身が拒否する形）" "allow" "$(gate_decision)"
assert_eq "G-29 セレクタ無しの -R で gh を呼ばない" "0" "$(gh_calls)"
new_case
conf_base | write_conf u__v
write_end o/r 12 "$(head_of)" "$(head_of)"
clear_calls
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")" FAKE_GH_URL_REPO=u/v FAKE_GH_HEAD="$(head_of)"
assert_eq "G-30 gh が別の repo（u/v）に解決したら u/v の記録で照合する" "deny/deny-unverified/u/v" "$(gate_decision)/$(gate_log_last .decision)/$(gate_log_last .repo)"
assert_not_contains "G-30 推定した repo を -R に補わない" "$(grep '^gh pr view' "$CALLS")" "-R"
assert_not_contains "G-30c origin が違う worktree の具体的なコマンドは出さない" "$(gate_reason)" "--pre-ready --pr 12 '$C_REPO'"
assert_contains "G-30c 要る worktree の条件（origin が u/v）を書く" "$(gate_reason)" "origin が u/v"
new_case
write_end o/r 12 "$(head_of)" "$(head_of)"
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")" FAKE_GH_URL_REPO=u/v FAKE_GH_HEAD="$(head_of)"
assert_eq "G-30b gh が解決した repo に設定が無ければ通す" "allow/allow-other-repo/u/v" "$(gate_decision)/$(gate_log_last .decision)/$(gate_log_last .repo)"
assert_contains "G-30b 照合を試みた repo を detail に残す" "$(gate_log_last .detail)" "o/r"
new_case
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")" FAKE_GH_VIEW=nourl
assert_eq "G-31 gh pr view の出力に url が無ければ deny-error" "deny/deny-error" "$(gate_decision)/$(gate_log_last .decision)"

# --- Codex で workdir が届かないとき、PR を暗黙に決める形は止める（どの worktree の PR か確かめられない）---
for cmd in 'gh pr ready 12' 'gh pr ready' 'GH_REPO=o/r gh pr ready' 'PR_LOCAL_CHECKS_READY_GATE=skip gh pr ready 12' 'gh pr ready -R o/r'; do
    new_case
    run_gate "$(gate_input "$cmd" "$C_REPO" t-1)"
    assert_eq "G-32/32b/32e/32f 「${cmd}」は deny-implicit" "deny/deny-implicit" "$(gate_decision)/$(gate_log_last .decision)"
    assert_eq "G-32 「${cmd}」で gh を呼ばない" "0" "$(gh_calls)"
    assert_contains "G-32 「${cmd}」の理由に URL" "$(gate_reason)" "pull/<番号>"
    assert_contains "G-32 「${cmd}」の理由に -R" "$(gate_reason)" "-R <owner>/<repo>"
    assert_eq "G-32 「${cmd}」の記録の repo は null（分からない）" "null" "$(gate_log_last .repo)"
done
# 見張りの一時ディレクトリを作れなければ、照合できないので止める
new_case
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")" TMPDIR="$C/no-such-dir"
assert_eq "G-34 一時ディレクトリを作れなければ deny" "deny" "$(gate_decision)"
assert_contains "G-34 理由に TMPDIR" "$(gate_reason)" "TMPDIR"
assert_eq "G-34 gh を呼ばない" "0" "$(gh_calls)"
new_case
rm -f "$C/config/o__r.conf"
run_gate "$(gate_input 'gh pr ready 12' "$C/home" t-1)"
assert_eq "G-32c git でない場所・設定なしでも止める" "deny/deny-implicit" "$(gate_decision)/$(gate_log_last .decision)"
new_case
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO" t-1)" PR_LOCAL_CHECKS_PYTHON=false
assert_eq "G-32d python3 が使えなくても Codex の暗黙の形は deny-implicit" "deny/deny-implicit" "$(gate_decision)/$(gate_log_last .decision)"
for cmd in 'gh pr ready 12 --undo' 'gh pr ready --help'; do
    new_case
    run_gate "$(gate_input "$cmd" "$C_REPO" t-1)"
    assert_eq "G-32g Codex でも「${cmd}」は通す" "allow" "$(gate_decision)"
done
for cmd in 'gh pr ready https://github.com/o/r/pull/12' 'gh pr ready 12 -R o/r' 'GH_REPO=o/r gh pr ready 12'; do
    new_case
    run_gate "$(gate_input "$cmd" "$C/home" t-1)" FAKE_GH_HEAD="$(head_of)"
    assert_eq "G-33/33b Codex でも「${cmd}」は照合する" "deny/deny-unverified" "$(gate_decision)/$(gate_log_last .decision)"
done
# 読めない cd・pushd・cd のあるコマンドの置換の中でも、-R・URL で repo が決まれば照合する（場所が読めないだけで通さない）
for cmd in 'cd - && gh pr ready 12 -R o/r' 'pushd /tmp && gh pr ready 12 -R o/r' '(cd /tmp && gh pr ready https://github.com/o/r/pull/12)' 'cd /tmp && echo $(gh pr ready 12 -R o/r)'; do
    new_case
    run_gate "$(gate_input "$cmd" "$C_REPO")" FAKE_GH_HEAD="$(head_of)"
    assert_eq "G-25 「${cmd}」は -R・URL の repo で判定" "deny/deny-unverified" "$(gate_decision)/$(gate_log_last .decision)"
done
new_case
run_gate "$(gate_input 'cd - && gh pr ready 12' "$C_REPO")"
assert_eq "G-25b 読めない cd の後で repo の指定も無ければ通す（gh も場所を決められない）" "allow" "$(gate_decision)"
new_case
run_gate "$(gate_input 'gh pr ready --help' "$C_REPO")"
assert_eq "G-26 --help は通す" "allow" "$(gate_decision)"
assert_eq "G-26 --help で gh を呼ばない" "0" "$(gh_calls)"
new_case
printf 'READY_ON_PASS=2\n' >>"$C/config/o__r.conf"
run_gate "$(gate_input 'gh pr ready 12' "$C_REPO")" FAKE_GH_HEAD="$(head_of)"
assert_eq "G-27 設定が不正でも止める" "deny" "$(gate_decision)"
assert_contains "G-27 理由に設定の誤りを書く（--pre-ready は config-error で通らない）" "$(gate_reason)" "READY_ON_PASS は 0 か 1"

# --- 依存が欠けても素通しにしない ---
new_case
for pair in 'gh pr ready 12:2' 'ls:0'; do
    printf '%s' "$(gate_input "${pair%:*}" "$C_REPO")" | env -i PATH="$BIN:/bin" HOME="$C/home" \
        PR_LOCAL_CHECKS_CONFIG_DIR="$C/config" PR_LOCAL_CHECKS_LOG_DIR="$C_LOG" FAKE_CALLS="$CALLS" \
        /bin/bash "$HOOK" --gate >"$C/out" 2>"$C/err"
    assert_eq "G-22 jq が無いとき「${pair%:*}」は rc ${pair##*:}" "${pair##*:}" "$?"
done
# 入力は JSON のままなので、command の中のタブは \t の 2 文字になる
TABCMD="$(printf 'true; gh\tpr\tready 12')"
printf '%s' "$(gate_input "$TABCMD" "$C_REPO")" | env -i PATH="$BIN:/bin" HOME="$C/home" \
    PR_LOCAL_CHECKS_CONFIG_DIR="$C/config" PR_LOCAL_CHECKS_LOG_DIR="$C_LOG" FAKE_CALLS="$CALLS" \
    /bin/bash "$HOOK" --gate >"$C/out" 2>"$C/err"
assert_eq "G-22b jq が無いときタブ区切りの gh pr ready も rc 2" "2" "$?"
new_case
run_gate "$(gate_input 'true && gh  pr  ready 12 -R o/r' "$C/home")" PR_LOCAL_CHECKS_PYTHON=false
assert_eq "G-23d python3 が使えず後ろに多重空白の gh pr ready → deny" "deny" "$(gate_decision)"
assert_contains "G-23d 理由に python3" "$(gate_reason)" "python3"
new_case
run_hook "$(pr_input)"
H="$(head_of)"
run_gate "$(gate_input 'gh pr ready 12 -R o/r && gh pr ready 13' "$C/home")" FAKE_GH_HEAD="$H" PR_LOCAL_CHECKS_PYTHON=false
assert_eq "G-23e python3 が使えず先頭は読めても後ろに gh pr ready があれば deny" "deny" "$(gate_decision)"
assert_contains "G-23e 理由に python3" "$(gate_reason)" "python3"
new_case
run_gate "$(gate_input 'gh pr ready 12 -R o/r' "$C/home")" FAKE_GH_HEAD="$(head_of)" PR_LOCAL_CHECKS_PYTHON=false
assert_eq "G-23 python3 が使えなくても最初のセグメントの -R で判定" "deny/deny-unverified" "$(gate_decision)/$(gate_log_last .decision)"
# python3 が使えないとき、最初のセグメントに無い gh pr ready は読めないので止める
new_case
run_gate "$(gate_input 'git push && gh pr ready 12' "$C/home")" PR_LOCAL_CHECKS_PYTHON=false
assert_eq "G-23b python3 が使えず先頭以外の gh pr ready → deny" "deny" "$(gate_decision)"
assert_contains "G-23b 理由に python3" "$(gate_reason)" "python3"
new_case
run_gate "$(gate_input 'gh pr ready "12" -R o/r' "$C/home")" FAKE_GH_HEAD="$(head_of)" PR_LOCAL_CHECKS_PYTHON=false
assert_contains "G-23c python3 が使えなくても引用を外して gh に渡す" "$(cat "$CALLS")" "pr view 12 -R o/r"
for bad in '[]' '{"tool_input":' '{"tool_input":"x"}'; do
    new_case
    run_gate "$bad"
    assert_eq "G-24 壊れた入力（${bad}）は exit 2" "2" "$RC"
    assert_contains "G-24 壊れた入力（${bad}）の理由" "$ERR" "malformed"
done

# ============================================================
# settings.json の登録の形
# ============================================================
reg="$("$REAL_JQ" -c '[.hooks.PostToolUse[] | select(.matcher == "Bash") | .hooks[] | select(.command | endswith("/hook-pr-local-checks.sh"))]' "$SETTINGS")"
assert_eq "T8-1 PostToolUse の Bash に 1 本" "1" "$(printf '%s' "$reg" | "$REAL_JQ" length)"
assert_eq "T8-1 asyncRewake: true（同期だと PR 作成のターンを数分止める）" "true" "$(printf '%s' "$reg" | "$REAL_JQ" '.[0].asyncRewake')"
assert_eq "T8-1 timeout >= 1800（hook 自身の上限より長い）" "true" "$(printf '%s' "$reg" | "$REAL_JQ" '.[0].timeout >= 1800')"

echo
echo "pass: $pass_count  fail: $fail_count"
[ "$fail_count" -eq 0 ]
