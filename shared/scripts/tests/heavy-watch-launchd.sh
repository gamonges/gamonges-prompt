#!/usr/bin/env bash
# heavy-watch.py を、一時の名前で本物の launchd の下に置いて確かめる（手で流す。1 分ほど）。
#
# 普段の登録（local.gamonges-prompt.heavy-watch）には触れない。plist・状態・記録・通知の偽物はすべて一時フォルダの
# 下に置き、~/Library/LaunchAgents には書かない。終わるときに必ず登録を外し、外れたと分かってから一時フォルダを消す。
# このスクリプトが途中で消えても登録が残らないよう、起動の行が毎回このスクリプトの生存を確かめ、居なければ自分で外れる。
# 起動: bash shared/scripts/tests/heavy-watch-launchd.sh
set -uo pipefail
[ "$(uname)" = Darwin ] || { echo "macOS だけの道具なので飛ばします"; exit 0; }
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$(basename "${BASH_SOURCE[0]}")"
LABEL="local.gamonges-prompt.heavy-watch-test.$$"
TARGET="gui/$(id -u)/$LABEL"
WORK="$(cd "$(mktemp -d "${HEAVY_WATCH_LAUNCHD_PARENT:-${TMPDIR:-/tmp}}/hw-launchd.XXXXXX")" && pwd -P)" || exit 1
pass_count=0 fail_count=0

check() {  # $1=名前, $2...=確かめるコマンド
    local name="$1"
    shift
    if "$@"; then
        echo "PASS $name"; pass_count=$((pass_count + 1))
    else
        echo "FAIL $name"; fail_count=$((fail_count + 1))
    fi
}
until_ok() {  # $1=秒, $2...=コマンド
    local i n=$(($1 * 2))
    shift
    for ((i = 0; i < n; i++)); do
        "$@" && return 0
        sleep 0.5
    done
    return 1
}
loaded() { launchctl print "gui/$(id -u)/$1" >/dev/null 2>&1; }
gone() { ! loaded "$1"; }
no_process() { ! ps -axo command= | grep -F -- "$1" | grep -vq '^grep '; }  # $1=フォルダ
logged() { grep -q -- "$1" "$WORK/log" 2>/dev/null; }

cleanup() {
    trap - EXIT
    launchctl bootout "$TARGET" 2>/dev/null
    if ! until_ok 10 gone "$LABEL"; then
        echo "登録が外れません。次を流してください: launchctl bootout $TARGET（一時フォルダ: $WORK）"
        exit 1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

cp "$HERE/../heavy-watch.py" "$WORK/heavy-watch.py"
echo "60 1" >"$WORK/level"
cat >"$WORK/osascript" <<'EOF'
#!/bin/bash
echo "$*" >>"$(dirname "$0")/calls"
EOF
chmod +x "$WORK/osascript"

/usr/bin/python3 - "$WORK" "$LABEL" "$SELF" "$$" "$TARGET" <<'PY' || exit 1
import plistlib, shlex, subprocess, sys
work, label, me, pid, target = sys.argv[1:]
script = work + "/heavy-watch.py"
p = plistlib.loads(subprocess.check_output(["/usr/bin/python3", script, "plist"]))
assert p["ProgramArguments"][0] == "/usr/bin/python3" and p["ProgramArguments"][2:] == ["run"], p["ProgramArguments"]
# PID は使い回されるので、番号だけでなくスクリプトの名前も確かめる
line = (f"if ps -o command= -p {pid} | grep -qF {shlex.quote(me)}; then exec /usr/bin/python3 {shlex.quote(script)} run --root {pid}; "
        f"else exec launchctl bootout {target}; fi")
p.update(Label=label, ProgramArguments=["/bin/sh", "-c", line], ThrottleInterval=1,
         StandardOutPath=work + "/out", StandardErrorPath=work + "/out",
         EnvironmentVariables={"HEAVY_WATCH_STATE_DIR": work + "/state", "HEAVY_WATCH_LOG": work + "/log", "HEAVY_WATCH_INTERVAL": "0.5",
                               "HEAVY_WATCH_OSASCRIPT": work + "/osascript", "HEAVY_WATCH_LEVEL_FILE": work + "/level"})
with open(work + "/agent.plist", "wb") as f:
    plistlib.dump(p, f)
PY
status_ok() { HEAVY_WATCH_STATE_DIR="$WORK/state" HEAVY_WATCH_LOG="$WORK/log" /usr/bin/python3 "$WORK/heavy-watch.py" status | grep -q "動作中"; }

# (e) の子: 登録して起きたことを親に知らせ、終わらされるのを待つだけ
if [ -n "${HEAVY_WATCH_LAUNCHD_CHILD:-}" ]; then
    launchctl bootstrap "gui/$(id -u)" "$WORK/agent.plist" && until_ok 15 status_ok && echo "$LABEL" >"$HEAVY_WATCH_LAUNCHD_CHILD"
    sleep 60
    exit 0
fi

agents_before="$(/bin/ls "$HOME/Library/LaunchAgents" 2>/dev/null)"
launchctl bootstrap "gui/$(id -u)" "$WORK/agent.plist" || { echo "FAIL launchctl bootstrap"; exit 1; }
check "(a) 起きて status が動作中になる" until_ok 15 status_ok

burn='$end = time + 5; while (time < $end) {}'
(exec -a tsrs /usr/bin/perl -e "$burn") &
(exec -a vitest /usr/bin/perl -e "$burn") &
check "(b) 模擬の重なりが残る" until_ok 10 logged '"ev": "overlap_end"'
echo "5 1" >"$WORK/level.new" && mv "$WORK/level.new" "$WORK/level"
check "(b) 危ない水準が残り、通知を起こす" until_ok 10 logged '"ev": "notify", "rc": 0'
check "(b) 偽の通知が 1 回呼ばれる" [ "$(wc -l <"$WORK/calls" 2>/dev/null | tr -d ' ')" = 1 ]

starts() { [ "$(grep -c '"ev": "start"' "$WORK/log")" -ge "$1" ]; }
{ cat "$WORK/heavy-watch.py"; echo "# v2"; } >"$WORK/heavy-watch.py.new" && mv "$WORK/heavy-watch.py.new" "$WORK/heavy-watch.py"
check "(c) スクリプトを差し替えると、新しい版で起き直す" until_ok 20 starts 2
check "(c) 版が変わっている" [ "$(grep '"ev": "start"' "$WORK/log" | grep -o '"version": "[0-9a-f]*"' | sort -u | wc -l | tr -d ' ')" = 2 ]
check "(c) 起き直した後も動作中" until_ok 10 status_ok

# 終わらせる相手は、ここで起こして PID を控えた子だけ。子の一時フォルダはこのフォルダの下に作らせ、親が消す
mkdir "$WORK/child"
HEAVY_WATCH_LAUNCHD_PARENT="$WORK/child" HEAVY_WATCH_LAUNCHD_CHILD="$WORK/child-label" bash "$HERE/$SELF" >/dev/null 2>&1 &
child=$!
check "(e) 子が登録して起きる" until_ok 20 [ -s "$WORK/child-label" ]
child_label="local.gamonges-prompt.heavy-watch-test.$child"
check "(e) 前提: 子の登録がある" loaded "$child_label"
kill -KILL "$child"
wait "$child" 2>/dev/null
if until_ok 30 gone "$child_label"; then
    check "(e) 子が片づけずに消えても、登録が自分で外れる" true
else
    check "(e) 子が片づけずに消えても、登録が自分で外れる" false
    launchctl bootout "gui/$(id -u)/$child_label"
    until_ok 10 gone "$child_label" || echo "次を流してください: launchctl bootout gui/$(id -u)/$child_label"
fi
check "(e) 子のプロセスが残らない" until_ok 10 no_process "$WORK/child"

cleanup
check "(d) 登録が残らない" gone "$LABEL"
check "(d) プロセスが残らない" until_ok 10 no_process "$WORK"
check "(d) 一時フォルダが残らない" [ ! -e "$WORK" ]
check "(d) ~/Library/LaunchAgents が前後で同じ" [ "$agents_before" = "$(/bin/ls "$HOME/Library/LaunchAgents" 2>/dev/null)" ]
echo "$pass_count passed / $fail_count failed"
[ "$fail_count" -eq 0 ]
