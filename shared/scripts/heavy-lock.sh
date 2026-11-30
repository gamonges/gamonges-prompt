#!/usr/bin/env bash
# マシン全体の重い処理のロック。型検査・vitest・build・cdk の synth のようにメモリを大量に使うコマンドを、
# リポジトリ・worktree・セッションをまたいで同時に N 本（既定 1 本）までに絞って実行する。
#
#   bash ~/.claude/scripts/heavy-lock.sh <command> [args...]   # 枠を取って子として実行。終了コードは子のもの
#   bash ~/.claude/scripts/heavy-lock.sh --status              # 枠ごとの持ち主（空き / 持ち主）と待っている者
#
# 設定: ${HEAVY_LOCK_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gamonges-prompt/heavy-lock}/lock.conf
#   KEY=VALUE。source しない（既知のキーだけを文字列として読む。空白の後の # 以降はコメント）。キー:
#     LOCK_DIR   ロックの置き場所（既定 ~/.cache/gamonges-prompt/heavy-locks）。repo 側のロックと枠を共有するときは、
#                その置き場所を書く。枠は <LOCK_DIR>/slot-<i>.lock を flock（macOS は lockf）で取るので、
#                同じ取り方の repo 側のロックとは同じ枠を取り合う
#     SLOTS      同時に走らせる本数（既定 1）
#     TIMEOUT    待つ秒数の上限（既定 1500。0 は無制限）。超えたら exit 75
#     CHILD_ENV  NAME=VALUE（複数行可）。子に渡す環境変数。repo 側のロックを子の中で取り直させない
#                （同じ枠を共有しているので、取り直すと枠 1 では自分で詰まる）ために使う
#   環境変数 HEAVY_LOCK_DIR・HEAVY_LOCK_TIMEOUT は設定ファイルより優先する
#   HEAVY_LOCK_GRANDCHILD_WAIT: 子が終わった後に、同じグループの孫の終了を待つ秒数の上限（既定 300）
#
# 終了コード: 子のもの / 75 = 待ちの時間切れ / 78 = 置き場所を作れない・slot ファイルを開けない / 64 = コマンドが無い
#
# 入れ子: 子には HEAVY_LOCK_HELD=1 を渡す。これがあれば枠を取らずに実行する（祖先が枠を持っている）。
#   印が祖先の枠なしに漏れる経路は、ロックの中から Claude などのセッションを起動したときだけ
#
# hook-pr-local-checks.sh の LOCK からも呼ばれる。その契約（子として走らせ、終わるまで枠を持ち、TERM を子へ転送する）を守る。
# lockf も flock も無ければ制限せずに実行する。
# 既知の制限: このスクリプトだけが KILL されると枠が外れ、別グループの子が残る。owner の PID の再利用は見分けない

set -u

CONFIG_DIR="${HEAVY_LOCK_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gamonges-prompt/heavy-lock}"
CONFIG_FILE="$CONFIG_DIR/lock.conf"

is_uint() { case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

c_lock_dir="" c_slots="" c_timeout=""
child_env=()
if [ -f "$CONFIG_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in *=*) ;; *) continue ;; esac
        key="$(trim "${line%%=*}")"
        case "$key" in '' | '#'*) continue ;; esac
        value="${line#*=}"
        # 空白の後の # 以降はコメント（値の中の # そのものは残す）
        case "$value" in *[[:space:]]'#'*) value="${value%%[[:space:]]#*}" ;; esac
        value="$(trim "$value")"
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

config_error() {
    echo "[heavy-lock] $1（lock.conf の LOCK_DIR か HEAVY_LOCK_DIR を確かめてください: ${CONFIG_FILE}）" >&2
    exit 78
}
ensure_lock_dir() {
    mkdir -p "$lock_dir" 2>/dev/null || config_error "ロックの置き場所を作れません: ${lock_dir}"
}
# open_slot <i>: fd 9 に slot ファイルを開く。開けなければ設定の誤りとして止める（待ち続けると原因が時間切れに化ける）
open_slot() {
    { exec 9>>"$lock_dir/slot-$1.lock"; } 2>/dev/null || config_error "slot ファイルを開けません: ${lock_dir}/slot-$1.lock"
}
pid_alive() { is_uint "$1" && kill -0 "$1" 2>/dev/null; }

# slot_holder <i>: 持たれている枠の持ち主の 1 行。owner の生存は heavy-lock 自身の PID（lock=）で見る
# （子が終わっても孫が残る間は枠を持つ）。lock= の無い行（repo 側のロックが書いた形）は pid= で見る
slot_holder() {
    local line lp cp
    line="$(cat "$lock_dir/slot-$1.owner" 2>/dev/null)"
    lp="$(printf '%s' "$line" | sed -n 's/.* lock=\([0-9]*\).*/\1/p')"
    cp="$(printf '%s' "$line" | sed -n 's/.* pid=\([0-9]*\).*/\1/p')"
    if { [ -n "$lp" ] && pid_alive "$lp"; } || { [ -z "$lp" ] && [ -n "$cp" ] && pid_alive "$cp"; }; then
        printf '%s\n' "$line"
    else
        echo "heavy-lock 以外（repo 側のロックなど）が持っています"
    fi
}
# show_holders: 持たれている枠の持ち主を並べる（待ち・時間切れで使う）
show_holders() {
    local i=0
    while [ "$i" -lt "$slots" ]; do
        echo "  枠 $i: $(slot_holder "$i")"
        i=$((i + 1))
    done
}

# --status: 空きの判定は flock で行う（owner ファイルは持ち主が止められても残るので、表示にだけ使う）
show_status() {
    local i f pid
    ensure_lock_dir
    echo "[heavy-lock] 置き場所: ${lock_dir}（同時 ${slots} 本まで）"
    i=0
    while [ "$i" -lt "$slots" ]; do
        open_slot "$i"
        if try_lock 2>/dev/null; then
            echo "  枠 $i: 空き"
        else
            echo "  枠 $i: 実行中 $(slot_holder "$i")"
        fi
        exec 9>&-
        i=$((i + 1))
    done
    for f in "$lock_dir"/wait-*.info; do
        [ -f "$f" ] || continue
        pid="${f##*/wait-}"
        pid="${pid%.info}"
        if pid_alive "$pid"; then
            echo "  待ち: $(cat "$f" 2>/dev/null)"
        else
            rm -f "$f"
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

# 枠を取らない経路も、枠を取る経路と同じく env 経由で起動する（先頭の NAME=value を子に渡せるように）
if [ "${HEAVY_LOCK_HELD:-}" = "1" ]; then
    exec env "$@"
fi

if ! have_lock_cmd; then
    echo "[heavy-lock] lockf / flock が無いため同時実行を制限せずに実行します" >&2
    exec env "$@"
fi

ensure_lock_dir
wait_file="$lock_dir/wait-$$.info"

# 枠を持ったまま子を走らせる。
# - 子は exec で渡さない: fd 9 を子に渡すと、子が fd を閉じたときに枠が外れる（型検査のネイティブ化で起きた）。
#   逆に閉じずに渡すと、長く残る孫（turbo のデーモンなど）が枠を持ち続ける。fd はこのシェルだけが持つ
# - 子は別のプロセスグループに置き、止めるときはグループごと止める（型検査・lint は node → node → ネイティブと孫を作る）。
#   別グループでも子が枠の外に残らないのは、Claude Code の TaskStop が別グループの子にも TERM を送り、
#   hook-pr-local-checks.sh の時間切れも内側のグループを先に止めるため
# - 子の起動から転送の trap の差し替えまでに届いたシグナルは保留し、差し替えた直後に子のグループへ送る
#   （親だけが終わると、別グループの子が枠の外に残る）
# - 子が先に終わっても孫が残っていれば、枠を持ったまま全員の終了を待つ。ただし上限（HEAVY_LOCK_GRANDCHILD_WAIT）を
#   過ぎたら、残ったプロセスを知らせて枠を返す（デーモン・監視のように残り続ける孫が、枠を持ち続けて全セッションを
#   時間切れにしないため。重い処理の孫は子の後すぐ終わる）
run_holding_lock() {
    local slot=$1 child status pending="" cmdline
    shift
    trap 'pending=TERM' TERM HUP
    trap 'pending=INT' INT
    # owner は 1 行の形で読むので、コマンドの改行は空白にする。子の起動の前に書く（前の持ち主の行が残っていると、
    # 取った直後の --status が「heavy-lock 以外」と出る）。子の PID は起動の後に書き直す
    cmdline="$*"
    cmdline="${cmdline//$'\n'/ }"
    printf '%s pid=- lock=%s cwd=%s cmd=%s\n' "$(date '+%H:%M:%S')" "$$" "$PWD" "$cmdline" >"$lock_dir/slot-$slot.owner"
    # 子は別グループ（端末の前景ではない）なので、端末を読むと SIGTTIN で止まり、枠を持ったまま動かなくなる。
    # 標準入力が端末なら子には渡さない（対話のコマンドは包まない前提）
    if [ -t 0 ]; then exec 3</dev/null; else exec 3<&0; fi
    set -m
    env HEAVY_LOCK_HELD=1 ${child_env[@]+"${child_env[@]}"} "$@" <&3 3<&- 9>&- &
    child=$!
    set +m
    printf '%s pid=%s lock=%s cwd=%s cmd=%s\n' "$(date '+%H:%M:%S')" "$child" "$$" "$PWD" "$cmdline" >"$lock_dir/slot-$slot.owner"
    if [ -n "${HEAVY_LOCK_TEST_SPAWN_DELAY:-}" ]; then
        # テスト専用: 差し替えの前の隙間を広げ、そこに居ることを目印で知らせる
        touch "$HEAVY_LOCK_TEST_SPAWN_DELAY"
        sleep 1
    fi
    trap 'kill -TERM -- "-$child" 2>/dev/null' TERM HUP
    # グループが分かれたので、端末の Ctrl+C（SIGINT）は子に届かない。こちらから転送する
    trap 'kill -INT -- "-$child" 2>/dev/null' INT
    [ -n "$pending" ] && kill "-$pending" -- "-$child" 2>/dev/null
    status=0
    wait "$child" || status=$?
    # trap で wait が早く戻った場合に備え、子が終わるまで待ち直す
    while kill -0 "$child" 2>/dev/null; do
        status=0
        wait "$child" || status=$?
    done
    local gwait="${HEAVY_LOCK_GRANDCHILD_WAIT:-300}" gstart=$SECONDS
    is_uint "$gwait" || gwait=300
    while kill -0 -- "-$child" 2>/dev/null; do
        if [ $((SECONDS - gstart)) -ge "$gwait" ]; then
            echo "[heavy-lock] 子は終わりましたが、同じグループのプロセスが ${gwait} 秒たっても残っています。枠を返します: $(pgrep -g "$child" 2>/dev/null | tr '\n' ' ')" >&2
            break
        fi
        sleep 1
    done
    exit "$status"
}

sleep_pid=""
on_wait_signal() {
    [ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null
    rm -f "$wait_file"
    exit "$1"
}
trap 'on_wait_signal 143' TERM HUP
trap 'on_wait_signal 130' INT
started=$SECONDS
next_notice=0
while :; do
    i=0
    while [ "$i" -lt "$slots" ]; do
        open_slot "$i"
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
        {
            echo "[heavy-lock] ${timeout} 秒待っても枠が空かないので中止します。実行中:"
            show_holders
            echo "[heavy-lock] 次の操作: 持ち主の処理が終わるのを待って再実行するか、ユーザーに状況を報告してください（ロックを通さずに流さない）"
        } >&2
        exit 75
    fi
    if [ "$waited" -ge "$next_notice" ]; then
        [ -f "$wait_file" ] || printf '%s pid=%s cwd=%s cmd=%s\n' "$(date '+%H:%M:%S')" "$$" "$PWD" "$*" >"$wait_file"
        {
            echo "[heavy-lock] 重い処理の枠が空くのを待っています（${waited} 秒経過・上限 ${timeout} 秒・同時 ${slots} 本まで）。実行中:"
            show_holders
        } >&2
        next_notice=$((waited + 30))
    fi
    # 前景の sleep の間は trap が遅れるので、バックグラウンドにして wait で待つ（TERM ですぐ戻る）
    sleep 2 &
    sleep_pid=$!
    wait "$sleep_pid"
    sleep_pid=""
done
