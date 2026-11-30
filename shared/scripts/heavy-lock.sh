#!/usr/bin/env bash
# マシン全体の重い処理のロック。型検査・vitest・build・cdk の synth のようにメモリを大量に使うコマンドを、
# リポジトリ・worktree・セッションをまたいで同時に N 本（既定 1 本）までに絞って実行する。
#
#   bash ~/.claude/scripts/heavy-lock.sh <command> [args...]   # 枠を取って子として実行。終了コードは子のもの
#   bash ~/.claude/scripts/heavy-lock.sh --status              # 枠ごとの持ち主（空き / 持ち主）と待っている者
#
# 設定: ${HEAVY_LOCK_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gamonges-prompt/heavy-lock}/lock.conf
#   KEY=VALUE。source しない（既知のキーだけを文字列として読む）。キー:
#     LOCK_DIR   ロックの置き場所（既定 ~/.cache/gamonges-prompt/heavy-locks）。repo 側のロックと枠を共有するときは、
#                その置き場所を書く。枠は <LOCK_DIR>/slot-<i>.lock を flock（macOS は lockf）で取るので、
#                同じ取り方の repo 側のロックとは同じ枠を取り合う
#     SLOTS      同時に走らせる本数（既定 1）
#     TIMEOUT    待つ秒数の上限（既定 1500。0 は無制限）。超えたら exit 75
#     CHILD_ENV  NAME=VALUE（複数行可）。子に渡す環境変数。repo 側のロックを子の中で取り直させない
#                （同じ枠を共有しているので、取り直すと枠 1 では自分で詰まる）ために使う
#   環境変数 HEAVY_LOCK_DIR・HEAVY_LOCK_TIMEOUT は設定ファイルより優先する
#
# 入れ子: 子には HEAVY_LOCK_HELD=1 を渡す。これがあれば枠を取らずに実行する（祖先が枠を持っている）。
#   印が祖先の枠なしに漏れる経路は、ロックの中から Claude などのセッションを起動したときだけ
#
# hook-pr-local-checks.sh の LOCK からも呼ばれる。その契約（子として走らせ、終わるまで枠を持ち、TERM を子へ転送する）を守る。
# lockf も flock も無ければ制限せずに実行する。

set -u

CONFIG_DIR="${HEAVY_LOCK_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gamonges-prompt/heavy-lock}"
CONFIG_FILE="$CONFIG_DIR/lock.conf"

is_uint() { case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
trim() { printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }

c_lock_dir="" c_slots="" c_timeout=""
child_env=()
if [ -f "$CONFIG_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in '' | '#'*) continue ;; esac
        key="$(trim "${line%%=*}")"
        value="$(trim "${line#*=}")"
        case "$key" in
            LOCK_DIR) c_lock_dir="$value" ;;
            SLOTS) c_slots="$value" ;;
            TIMEOUT) c_timeout="$value" ;;
            CHILD_ENV)
                name="${value%%=*}"
                if [[ "$value" == *=* && "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
                    child_env+=("$value")
                fi
                ;;
        esac
    done <"$CONFIG_FILE"
fi

lock_dir="${HEAVY_LOCK_DIR:-${c_lock_dir:-$HOME/.cache/gamonges-prompt/heavy-locks}}"
# 設定の値の先頭の ~ を文字として照らして展開する（設定ファイルはシェルで展開されない）
# shellcheck disable=SC2088
case "$lock_dir" in "~/"*) lock_dir="$HOME/${lock_dir#\~/}" ;; esac
slots="${c_slots:-1}"
{ is_uint "$slots" && [ "$slots" -ge 1 ]; } || slots=1
timeout="${HEAVY_LOCK_TIMEOUT:-${c_timeout:-1500}}"
is_uint "$timeout" || timeout=1500

if command -v lockf >/dev/null 2>&1; then
    try_lock() { lockf -s -t 0 9; }
elif command -v flock >/dev/null 2>&1; then
    try_lock() { flock -n 9; }
else
    try_lock() { return 2; }
fi
have_lock_cmd() { command -v lockf >/dev/null 2>&1 || command -v flock >/dev/null 2>&1; }

# --status: 空きの判定は flock で行う（owner ファイルは持ち主が止められても残るので、表示にだけ使う）
show_status() {
    local i owner f pid
    mkdir -p "$lock_dir" 2>/dev/null
    echo "[heavy-lock] 置き場所: ${lock_dir}（同時 ${slots} 本まで）"
    i=0
    while [ "$i" -lt "$slots" ]; do
        exec 9>>"$lock_dir/slot-$i.lock"
        if try_lock 2>/dev/null; then
            echo "  枠 $i: 空き"
        else
            owner="$(cat "$lock_dir/slot-$i.owner" 2>/dev/null)"
            echo "  枠 $i: 実行中 ${owner:-（持ち主の記録なし）}"
        fi
        exec 9>&-
        i=$((i + 1))
    done
    for f in "$lock_dir"/wait-*.info; do
        [ -f "$f" ] || continue
        pid="${f##*/wait-}"
        pid="${pid%.info}"
        if is_uint "$pid" && kill -0 "$pid" 2>/dev/null; then
            echo "  待ち: $(cat "$f" 2>/dev/null)"
        fi
    done
}

if [ "${1:-}" = "--status" ]; then
    have_lock_cmd || { echo "[heavy-lock] lockf / flock が無いので枠を判定できません"; exit 0; }
    show_status
    exit 0
fi

if [ "$#" -eq 0 ]; then
    echo "[heavy-lock] 実行するコマンドを指定してください" >&2
    exit 64
fi

if [ "${HEAVY_LOCK_HELD:-}" = "1" ]; then
    exec "$@"
fi

if ! have_lock_cmd; then
    echo "[heavy-lock] lockf / flock が無いため同時実行を制限せずに実行します" >&2
    exec "$@"
fi

mkdir -p "$lock_dir"
wait_file="$lock_dir/wait-$$.info"

# 枠を持ったまま子を走らせる。
# - 子は exec で渡さない: fd 9 を子に渡すと、子が fd を閉じたときに枠が外れる（型検査のネイティブ化で起きた）。
#   逆に閉じずに渡すと、長く残る孫（turbo のデーモンなど）が枠を持ち続ける。fd はこのシェルだけが持つ
# - 子は別のプロセスグループに置き、止めるときはグループごと止める（型検査・lint は node → node → ネイティブと孫を作る）。
#   別グループでも子が枠の外に残らないのは、Claude Code の TaskStop が別グループの子にも TERM を送り、
#   hook-pr-local-checks.sh の時間切れも内側のグループを先に止めるため
# - 子が先に終わっても孫が残っていれば、枠を持ったまま全員の終了を待つ
run_holding_lock() {
    local slot=$1 child status
    shift
    exec 3<&0
    set -m
    env HEAVY_LOCK_HELD=1 ${child_env[@]+"${child_env[@]}"} "$@" <&3 3<&- 9>&- &
    child=$!
    set +m
    printf '%s pid=%s cwd=%s cmd=%s\n' "$(date '+%H:%M:%S')" "$child" "$PWD" "$*" >"$lock_dir/slot-$slot.owner"
    trap 'kill -TERM -- "-$child" 2>/dev/null' TERM HUP
    # グループが分かれたので、端末の Ctrl+C（SIGINT）は子に届かない。こちらから転送する
    trap 'kill -INT -- "-$child" 2>/dev/null' INT
    status=0
    wait "$child" || status=$?
    # trap で wait が早く戻った場合に備え、子が終わるまで待ち直す
    while kill -0 "$child" 2>/dev/null; do
        status=0
        wait "$child" || status=$?
    done
    while kill -0 -- "-$child" 2>/dev/null; do
        sleep 1
    done
    exit "$status"
}

trap 'rm -f "$wait_file"; exit 143' TERM HUP
trap 'rm -f "$wait_file"; exit 130' INT
started=$SECONDS
next_notice=0
while :; do
    i=0
    while [ "$i" -lt "$slots" ]; do
        exec 9>>"$lock_dir/slot-$i.lock"
        if try_lock; then
            rm -f "$wait_file"
            if [ "$next_notice" -gt 0 ]; then
                echo "[heavy-lock] $((SECONDS - started)) 秒待って枠を取得しました" >&2
            fi
            run_holding_lock "$i" "$@"
        fi
        exec 9>&-
        i=$((i + 1))
    done

    waited=$((SECONDS - started))
    if [ "$timeout" -gt 0 ] && [ "$waited" -ge "$timeout" ]; then
        rm -f "$wait_file"
        echo "[heavy-lock] ${timeout} 秒待っても枠が空かないので中止します。実行中:" >&2
        i=0
        while [ "$i" -lt "$slots" ]; do
            sed 's/^/  /' "$lock_dir/slot-$i.owner" >&2 2>/dev/null
            i=$((i + 1))
        done
        exit 75
    fi
    if [ "$waited" -ge "$next_notice" ]; then
        [ -f "$wait_file" ] || printf '%s pid=%s cwd=%s cmd=%s\n' "$(date '+%H:%M:%S')" "$$" "$PWD" "$*" >"$wait_file"
        echo "[heavy-lock] 重い処理の枠が空くのを待っています（${waited} 秒経過・上限 ${timeout} 秒・同時 ${slots} 本まで）。実行中:" >&2
        i=0
        while [ "$i" -lt "$slots" ]; do
            sed 's/^/  /' "$lock_dir/slot-$i.owner" >&2 2>/dev/null
            i=$((i + 1))
        done
        next_notice=$((waited + 30))
    fi
    sleep 2
done
