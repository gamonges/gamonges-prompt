#!/usr/bin/env bash
# PostToolUse hook（asyncRewake）: PR を作った後に、その worktree で型検査と起動スモークを 1 組流す
# 公式: https://code.claude.com/docs/en/hooks
# 登録: settings.json の PostToolUse・matcher "Bash" に asyncRewake: true・timeout: 1800 で置く。
#   同じスクリプトの --gate を PreToolUse・matcher "Bash" の末尾に timeout: 60 で置く（下の「Ready の前の照合」）
#
# 目的: draft の PR では CI が skip されるため、段に固有の型エラー・DI のエラーが Ready の後に初めて
#   見つかる。PR を作った直後にローカルで流し、結果を PR を作ったセッションに返す。
#   ローカルで typecheck を流さない決まりの例外は、この hook と --run・--pre-ready だけ（同時に 1 組・プロジェクトのロックの中）。
#
# 発火: heredoc の本文を除いたコマンドのどれかのセグメント（置換の中を含む）が gh pr create / gh stack submit
#   （先頭の VAR=value は許す）で、stdout に https://github.com/<owner>/<repo>/pull/<n> があり、その owner/repo が
#   gh を打った場所の worktree の origin と一致し、設定ファイルがあるときだけ。場所は cwd から前の cd を順に追って求める。
#   読めない cd（変数・置換・-・~user・サブシェルやパイプの中）の後の候補と、cd のあるコマンドの置換の中の候補は拾わない。
#   候補が複数あれば順に照合し、最初に合った候補の worktree で検査する。実行されたか（false && gh pr create）は
#   判定せず、URL・origin・設定の 3 判定に任せる。python3 が使えなければ、最初の行の最初のセグメントだけを見る。
#   PR の番号と head は checkout 中のブランチの gh pr view から引き直す
#   （stack の stdout の URL の順序は仕様に無いので使わない）。
#
# 結果の返し方（asyncRewake）: 成功は exit 0（記録だけ。セッションを起こさない）。成功以外は stderr に結果を書いて
#   exit 2（idle のセッションも起こす）。Orca の supervised worker（ORCA_TERMINAL_HANDLE が structworker_ で始まる）
#   には coordinator に知らせる行を足す。-p（print）のセッションでは hook が終わるまでツールの結果が返らない（実測）。
#   Codex（入力に turn_id がある）は async を同期で走らせるので何もしない。
#   READY_ON_PASS=1 の repo では、passed でも Ready にできなかった回（下の ready が off・off-stack・done・already 以外）も起こす。
#
# Ready（READY_ON_PASS=1 のときだけ）: この回に作った PR（stdout の URL の番号）が検査した PR で、型検査と起動スモークが
#   両方 passed・検査の前後で HEAD と検査範囲（WORKDIR と FRESHNESS の元）が変わらず範囲に未コミットの変更が無い・
#   PR が OPEN で draft・PR の head が検査した HEAD と同じなら、gh pr ready <その PR> を打つ。外に出る操作はこの 1 つだけ。
#   stack（gh stack submit）と Codex は外（Codex は PR を作った後に --run で同じ判定を通す）。--run は URL が無いので
#   checkout 中のブランチの PR を対象にする。gh pr ready は期待する head を受け取れないので、引き直しと Ready の間の
#   push は防げず、Ready の後の引き直しで検出して done-head-changed で起こすだけ（Ready は戻さない）
#
# Ready の前（--gate / --pre-ready）: --gate は gh pr ready の PR の今の head に verified_head の記録があるかを照合し、
#   無ければ deny する（検査は流さない）。本体は子（--gate-inner）で走らせ、親が期限で打ち切って deny を返す（hook の
#   時間切れは操作を止めないため）。照合する repo は gh pr view の url で決める（推定は gh を呼ぶかを決めるだけ）。Codex で
#   workdir が届かず PR を暗黙に決める形（URL も、-R・先頭の GH_REPO= と番号も無い）は照合せずに止める。
#   --pre-ready [--pr N] [<dir>] は --run と同じ検査を TIMEOUT 420 秒以内で流し、trigger pre-ready で記録する
#   （--pr が checkout 中のブランチの PR と違えば pr-mismatch）。照合の判定は
#   ${PR_LOCAL_CHECKS_LOG_DIR:-$HOME/.claude/logs}/pr-ready-gate.jsonl に、設定のある repo の候補ごとに 1 行（decision は
#   allow-verified / allow-not-draft / allow-skip / allow-other-repo / deny-unverified / deny-error / deny-implicit。
#   deny-implicit は repo が分からないので repo が null で、設定の有無によらず 1 行）
#
# 設定: ${PR_LOCAL_CHECKS_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gamonges-prompt/pr-local-checks}/<owner>__<repo>.conf
#   KEY=VALUE。source しない（既知のキーだけを文字列として読む）。キー:
#     WORKDIR             worktree のルートからの相対パス（既定 .）。.. と絶対パスは拒否
#     LOCK                ロックの前置き（必須。語は空白で分ける）。<LOCK…> /bin/bash <この hook> --inner <run_dir> で起動する。
#                         「渡したコマンドを子として走らせ、終わるまで枠を持ち、TERM を子へ転送する」ロックを前提にする
#     TYPECHECK / SMOKE   検査のコマンド（bash -c、WORKDIR で実行。少なくとも片方）。ロックの中で走るので、
#                         内側で同じロックをもう一度取らない形で書く（枠 1 では自分で詰まる）
#     TYPECHECK_PRECHECK / SMOKE_PRECHECK  前提の確認（ロックを取った後、各検査の直前。非 0 で skipped-prereq）
#     TIMEOUT             ロックを取りに行く直前から内側が終わるまでの上限秒数（既定 1200、上限 1500）
#     FRESHNESS           <元> -> <生成物>（複数行可。worktree のルートからの相対パス）。生成物の一番古いファイルが元の一番新しい
#                         ファイルより古い、または生成物が無ければ、検査を流さず skipped-prereq にして理由を残す（worktree は書き換えない）。
#                         ブランチを行き来して時刻だけ新しくなった元も「古い」とみなす（流して誤検出するより飛ばす側に倒す）
#     READY_ON_PASS       1 で passed の後に Ready にする（上の「Ready」）。0 か未記入で無効。他の値は config-error
#
# 記録（外の automation が読む。キーを変えるときは README も直す）:
#   ${PR_LOCAL_CHECKS_LOG_DIR:-$HOME/.claude/logs}/pr-local-checks.jsonl に 1 回 2 行（event: start / end）。end が無い start は途中で殺された回。
#   end の行: {"schema":1,"event":"end","run_id":…,"trigger":"create|stack|manual|pre-ready","repo":"o/r","branch":…,"head":…,"pr":12,
#     "session_kind":"orca-worker|other","started_at":ISO8601,"lock_acquired_at":ISO8601|null,"ended_at":ISO8601,
#     "lock_wait_s":12,"total_s":191,"timeout_s":1200,"dirty":false,"lock_rc":0,
#     "typecheck":{"status":"passed|failed|skipped-prereq|not-configured|not-run","duration_s":48,"errors":3,"errors_in_diff":2},
#     "smoke":{"status":…,"duration_s":131},"outcome":"passed|failed|timeout|skipped-prereq|skipped-moved|lock-error|inner-error|no-pr|pr-mismatch|gh-error|config-error",
#     "phase":"lock-wait|typecheck-precheck|typecheck|smoke-precheck|smoke|unknown|null",
#     "skip_reason":"生成物・依存が古い: …|<kind>-precheck が失敗しました（…）|null",
#     "checked_head":"<検査した HEAD>|null","verified_head":"<検査した HEAD>|null",
#     "ready":"off|off-stack|done|already|done-head-changed|skipped-unbound|
#       skipped-incomplete|skipped-dirty|skipped-changed|skipped-head|skipped-closed|failed"}
#   checked_head: 内側がロックの中で見た HEAD（検査が走らなかった回は null）。head は終わった時点のローカルの HEAD
#   verified_head: Ready の条件（verify_checked）を満たした回だけ checked_head と同じ値。READY_ON_PASS によらず付き、--gate が読む
#   ready: off は設定で無効か outcome が passed でない回。値の意味は README の「PR 作成後のローカル検査」
#   lock_wait_s: ロックを取りに行ってから取れるまで。取れなかった回は諦めるまで（時間切れは止め始めるまで）。ロックまで行かなかった回は null
#   null になるもの: phase は outcome が timeout 以外のとき・pr は PR を引けなかったとき・lock_acquired_at はロックを取れなかったとき・
#     duration_s は検査が走らなかったとき・errors_in_diff は型エラーが 0 件のときか差分を取れなかったとき。unknown は timeout で段を特定できなかったとき
#   各回の出力は <LOG_DIR>/pr-local-checks/<run_id>/ に置き、完了した回を新しい方から 30 回分だけ残す
#
# 止める: ${PR_LOCAL_CHECKS_STATE_DIR:-$HOME/.local/state/pr-local-checks}/disabled を置く
# 手動の再実行: hook-pr-local-checks.sh --run [<dir>]（結果は stdout。passed かつ ready が off・done・already なら exit 0、それ以外は exit 1）

set -uo pipefail

# gh pr ready を含むか（読めない経路で止める側の判定。grep 自体が失敗したら含むとみなす）
has_pr_ready() {  # $1=デコード済みのコマンド
    # grep を起こす前に glob で絞る（grep が無い・失敗したときに無関係なコマンドまで止めない）
    case "$1" in *pr*ready*) ;; *) return 1 ;; esac
    printf '%s' "$1" | grep -Eq '(^|[^[:alnum:]_./-])gh[[:space:]]+pr[[:space:]]+ready([[:space:]]|$)'
    [ $? -ne 1 ]
}
# jq が無いときは入力を JSON のまま見るので、command の中のタブ・改行は \t・\n の 2 文字になっている
json_has_pr_ready() {  # $1=入力の JSON
    case "$1" in *pr*ready*) ;; *) return 1 ;; esac
    printf '%s' "$1" | grep -Eq 'gh([[:space:]]|\\[tnr])+pr([[:space:]]|\\[tnr])+ready'
    [ $? -ne 1 ]
}

# jq が無い環境では何もしない（全 Bash で走るので、入力を読めないまま exit 2 で毎回セッションを起こさない）
if [ "${1:-}" != "--inner" ] && ! command -v jq >/dev/null 2>&1; then
    case "${1:-}" in --run | --pre-ready) echo "[pr-local-checks] jq がありません"; exit 1 ;; esac
    if [ "${1:-}" = --gate ]; then
        # 入力を読めないので PR を確かめられない。gh pr ready だけは止める（PreToolUse の exit 2 はツールを止める）
        if json_has_pr_ready "$(cat)"; then
            echo "[pr-local-checks] jq が無いので Ready の前の検査の記録を確かめられません。jq を入れてから gh pr ready を打ち直す" >&2
            exit 2
        fi
    fi
    exit 0
fi

SELF="$(cd "$(dirname "$0")" && pwd -P)/$(basename "$0")"
CONFIG_DIR="${PR_LOCAL_CHECKS_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gamonges-prompt/pr-local-checks}"
LOG_DIR="${PR_LOCAL_CHECKS_LOG_DIR:-$HOME/.claude/logs}"
STATE_DIR="${PR_LOCAL_CHECKS_STATE_DIR:-$HOME/.local/state/pr-local-checks}"
JSONL="$LOG_DIR/pr-local-checks.jsonl"
GATE_JSONL="$LOG_DIR/pr-ready-gate.jsonl"
RUNS_DIR="$LOG_DIR/pr-local-checks"
KEEP_RUNS=30
# 以下はテストで短くするための値（README には書かない）
PRECHECK_TIMEOUT="${PR_LOCAL_CHECKS_PRECHECK_TIMEOUT:-60}"
KILL_GRACE="${PR_LOCAL_CHECKS_KILL_GRACE:-10}"
LOCK_GRACE="${PR_LOCAL_CHECKS_LOCK_GRACE:-5}"
GH_TIMEOUT="${PR_LOCAL_CHECKS_GH_TIMEOUT:-30}"
PYTHON="${PR_LOCAL_CHECKS_PYTHON:-python3}"
# Ready の前の検査（--pre-ready）の TIMEOUT の上限。要件は 1 回 10 分以内で、TIMEOUT の外に gh の時間切れ（各 GH_TIMEOUT 30 秒）が
# 最大 5 回（PR の引き直し・差分・Ready の前の引き直し・gh pr ready・Ready の後の引き直し）と停止の猶予 15 秒が足されるので、
# 420 + 165 = 585 秒で全部が重なっても 10 分に収まる
PRE_READY_TIMEOUT_CAP=420
# --gate の全体の期限（settings.json の timeout 60 秒の内側）。本体（--gate-inner）を子で走らせ、親がこの期限で打ち切る。
# 子は少し短い持ち時間の中で gh とログのロックの待ちを配分し、普段は自分で期限切れを判定して返る
GATE_DEADLINE="${PR_LOCAL_CHECKS_GATE_DEADLINE:-45}"
GATE_INNER_DEADLINE="${PR_LOCAL_CHECKS_GATE_INNER_DEADLINE:-$((GATE_DEADLINE - 2))}"
# 1 のとき with_deadline は子を別のプロセスグループにしない（--gate-inner が立てる。親の打ち切りで一緒に止まるように）
WD_SAME_GROUP=0

is_uint() { case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
trim() { printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }
conf_path() { printf '%s/%s__%s.conf' "$CONFIG_DIR" "${1%%/*}" "${1#*/}"; }  # $1=owner/repo
iso() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

# with_deadline <秒> <cmd…>: 秒数を超えたらグループごと止めて 124 を返す（短い外部コマンド用。macOS に timeout は無い）
with_deadline() {
    local secs="$1" pid waited=0 rc
    shift
    if [ "$WD_SAME_GROUP" = 1 ]; then
        "$@" </dev/null &
        pid=$!
    else
        set -m
        "$@" </dev/null &
        pid=$!
        set +m
    fi
    # 経過は 0.1 秒単位で数える（gh が速く終わる回に 1 秒の刻みを待たせない）
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$waited" -ge "$((secs * 10))" ]; then
            kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
            sleep 1
            kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
            return 124
        fi
        sleep 0.2
        waited=$((waited + 2))
    done
    wait "$pid"
    rc=$?
    return "$rc"
}

group_alive() { [ -n "$1" ] && kill -0 -- "-$1" 2>/dev/null; }

# kill_tree <pid> <signal>: 子孫を先に、本体を最後に送る（pkill -P は直接の子しか止めない）
kill_tree() {
    local c
    for c in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$c" "$2"; done
    kill "-$2" "$1" 2>/dev/null
}

# with_deadline_same_group <秒> <cmd…>: 内側で使う版。別のグループにしない（ロックが子孫の終了まで枠を持てるように、
# 内側のグループの外へ出さない）。締切では子孫を先に止めてから本体を止める
with_deadline_same_group() {
    local secs="$1" pid waited=0 rc
    shift
    "$@" </dev/null &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$waited" -ge "$secs" ]; then
            kill_tree "$pid" TERM
            sleep 1
            kill_tree "$pid" KILL
            wait "$pid" 2>/dev/null
            return 124
        fi
        sleep 1
        waited=$((waited + 1))
    done
    wait "$pid"
    rc=$?
    return "$rc"
}

# パスの下のファイルの更新時刻（epoch 秒）を 1 行ずつ出す。ファイルならそれ自身
mtimes() {  # $1=パス
    find "$1" -type f -print0 2>/dev/null | xargs -0 stat -f %m 2>/dev/null ||
        find "$1" -type f -print0 2>/dev/null | xargs -0 stat -c %Y 2>/dev/null
}

# 鮮度の判定。古い組があれば理由を 1 行出す（無ければ何も出さない）
stale_reason() {  # $1=worktree のルート $2=「元<TAB>生成物」の行のファイル
    local top="$1" src art s_new a_old
    while IFS='	' read -r src art; do
        [ -z "$src" ] && continue
        if [ ! -e "$top/$art" ] || [ -z "$(mtimes "$top/$art" | head -1)" ]; then
            printf '生成物・依存が古い: %s がありません（元: %s）。生成し直す・install してから流し直す' "$art" "$src"
            return
        fi
        s_new="$(mtimes "$top/$src" | sort -n | tail -1)"
        a_old="$(mtimes "$top/$art" | sort -n | head -1)"
        if [ -n "$s_new" ] && [ "$a_old" -lt "$s_new" ]; then
            printf '生成物・依存が古い: %s が %s より古い（生成物の一番古いファイル %s・元の一番新しいファイル %s）。生成し直す・install してから流し直す' \
                "$art" "$src" "$(iso "$a_old")" "$(iso "$s_new")"
            return
        fi
    done <"$2"
}

# 検査範囲の git status --porcelain を出す。範囲のファイル（$rd/scope）か worktree のルート（$rd/top）が読めない・git が失敗したら 1
scope_status() {  # $1=run_dir
    local top p
    local -a paths=()
    top="$(cat "$1/top" 2>/dev/null)" || return 1
    [ -n "$top" ] && [ -s "$1/scope" ] || return 1
    while IFS= read -r p; do [ -n "$p" ] && paths+=("$p"); done <"$1/scope"
    [ "${#paths[@]}" -gt 0 ] || return 1
    git -C "$top" status --porcelain -- "${paths[@]}" 2>/dev/null
}

# ============================================================
# 内側: ロックを取った後に、ロックのスクリプトの子として走る
# ============================================================
inner_main() {
    local rd="$1" kind cmd pre rc t0 t1 head pr_head
    cd "$(cat "$rd/workdir")" || exit 70
    # inner.pgid を lock_acquired より先に書く。lock_acquired だけが見えた時点で時間切れになると、
    # 外側は内側を止められずにロックごと止め、検査が残ったまま枠が外れる
    ps -o pgid= -p $$ | tr -d ' ' >"$rd/inner.pgid"
    date +%s >"$rd/lock_acquired"
    # 検査は内側と同じプロセスグループで走らせる。ロックは内側のグループが消えるまで枠を持つので、
    # 検査の子孫もその範囲に入る（別のグループにすると、子孫が生きているうちに枠が外れて次の回と重なる）。
    # 時間切れのとき、外側はこのグループごと TERM → KILL する
    trap 'exit 143' TERM HUP INT

    # ロック待ちの間に HEAD が動いていたら流さない（別のコミットの結果を PR の結果として返さないため）
    head="$(git rev-parse HEAD 2>/dev/null)"
    pr_head="$(cat "$rd/pr_head")"
    echo "$head" >"$rd/head"
    if [ "$head" != "$pr_head" ]; then
        echo moved >"$rd/inner_outcome"
        exit 0
    fi
    if [ -n "$(git status --porcelain 2>/dev/null | head -1)" ]; then echo true >"$rd/dirty"; fi
    # 検査範囲（WORKDIR と FRESHNESS の元）の状態を検査の前に控える。Ready の判断に使う（記録の dirty は worktree 全体のまま）。
    # 観測できなければ unknown（Ready は止まる側に倒す）
    if scope_status "$rd" >"$rd/scope_before"; then
        if [ -s "$rd/scope_before" ]; then echo dirty >"$rd/scope_state"; else echo clean >"$rd/scope_state"; fi
    else
        echo unknown >"$rd/scope_state"
    fi

    local stale
    stale="$(stale_reason "$(cat "$rd/top")" "$rd/cfg.freshness")"
    if [ -n "$stale" ]; then
        printf '%s' "$stale" >"$rd/skip_reason"
        for kind in typecheck smoke; do
            if [ -s "$rd/cfg.$kind" ]; then echo skipped-prereq >"$rd/$kind.status"; else echo not-configured >"$rd/$kind.status"; fi
        done
        echo ran >"$rd/inner_outcome"
        exit 0
    fi

    for kind in typecheck smoke; do
        cmd="$(cat "$rd/cfg.$kind")"
        pre="$(cat "$rd/cfg.$kind.precheck")"
        if [ -z "$cmd" ]; then
            echo not-configured >"$rd/$kind.status"
            continue
        fi
        if [ -n "$pre" ]; then
            echo "$kind-precheck" >"$rd/phase"
            with_deadline_same_group "$PRECHECK_TIMEOUT" bash -c "$pre" >"$rd/$kind-precheck.log" 2>&1
            rc=$?
            if [ "$rc" -ne 0 ]; then
                echo skipped-prereq >"$rd/$kind.status"
                printf '%s%s-precheck が失敗しました（rc=%s。出力は %s）' "$( [ -s "$rd/skip_reason" ] && printf '%s / ' "$(cat "$rd/skip_reason")")" \
                    "$kind" "$rc" "$rd/$kind-precheck.log" >"$rd/skip_reason.new" && mv "$rd/skip_reason.new" "$rd/skip_reason"
                continue
            fi
        fi
        echo "$kind" >"$rd/phase"
        t0=$(date +%s)
        bash -c "$cmd" </dev/null >"$rd/$kind.log" 2>&1 &
        wait $!
        rc=$?
        t1=$(date +%s)
        echo $((t1 - t0)) >"$rd/$kind.duration"
        if [ "$rc" -eq 0 ]; then echo passed >"$rd/$kind.status"; else echo failed >"$rd/$kind.status"; fi
    done
    # 検査の後にもう一度見る。型検査と起動スモークの間の checkout・編集を見逃すと、検査が見た中身と PR の中身が違いうる。
    # 範囲は前が clean のときだけ取り直す（dirty・unknown なら Ready は skipped-dirty で必ず止まる）
    if [ "$(git rev-parse HEAD 2>/dev/null)" != "$head" ]; then
        : >"$rd/changed_during"
    elif [ "$(cat "$rd/scope_state")" = clean ]; then
        if ! scope_status "$rd" >"$rd/scope_after" || ! cmp -s "$rd/scope_before" "$rd/scope_after"; then
            : >"$rd/changed_during"
        fi
    fi
    rm -f "$rd/phase"
    echo ran >"$rd/inner_outcome"
    exit 0
}

if [ "${1:-}" = "--inner" ]; then
    inner_main "$2"
fi

# ============================================================
# 外側
# ============================================================

# origin の URL から小文字の owner/repo を取る（ssh・https、.git の有無）
origin_slug() {  # $1=ディレクトリ
    local url
    url="$(git -C "$1" remote get-url origin 2>/dev/null)" || return 1
    url="${url%.git}"
    url="${url%/}"
    case "$url" in
        git@github.com:*) url="${url#git@github.com:}" ;;
        ssh://git@github.com/*) url="${url#ssh://git@github.com/}" ;;
        https://github.com/*) url="${url#https://github.com/}" ;;
        *) return 1 ;;
    esac
    printf '%s' "$url" | tr '[:upper:]' '[:lower:]'
}

bad_relpath() {  # $1=パス。絶対パスか .. を含めば 0
    case "/$1/" in //* | */../*) return 0 ;; *) return 1 ;; esac
}

# FRESHNESS の 1 行を「元<TAB>生成物」で C_FRESHNESS に足す。書式の誤りは CONF_ERR に入れる
add_freshness() {  # $1=値
    local src art
    case "$1" in *"->"*) ;; *) CONF_ERR="FRESHNESS は <元> -> <生成物> の形で書きます（${1}）"; return ;; esac
    src="$(trim "${1%%->*}")"
    art="$(trim "${1#*->}")"
    if [ -z "$src" ] || [ -z "$art" ] || bad_relpath "$src" || bad_relpath "$art"; then
        CONF_ERR="FRESHNESS のパスは worktree のルートからの相対パスで、.. と絶対パスは使えません（${1}）"
        return
    fi
    C_FRESHNESS="${C_FRESHNESS}${src}	${art}
"
}

# 設定を読む。値は文字列のまま（source しない）。エラーは CONF_ERR に入れて 1 を返す
read_conf() {  # $1=ファイル
    local line key value
    C_WORKDIR="."; C_LOCK=""; C_TYPECHECK=""; C_SMOKE=""; C_TYPECHECK_PRECHECK=""; C_SMOKE_PRECHECK=""; C_TIMEOUT=1200
    C_FRESHNESS=""
    C_READY_ON_PASS=0
    CONF_ERR=""
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in '' | '#'* | [[:space:]]'#'*) continue ;; *=*) ;; *) continue ;; esac
        key="${line%%=*}"
        key="$(printf '%s' "$key" | tr -d '[:space:]')"
        value="${line#*=}"
        # 行の後ろの「 #」以降はコメント。前後の空白を落とす
        value="${value%% \#*}"
        value="$(trim "$value")"
        case "$key" in
            WORKDIR) C_WORKDIR="$value" ;;
            LOCK) C_LOCK="$value" ;;
            TYPECHECK) C_TYPECHECK="$value" ;;
            SMOKE) C_SMOKE="$value" ;;
            TYPECHECK_PRECHECK) C_TYPECHECK_PRECHECK="$value" ;;
            SMOKE_PRECHECK) C_SMOKE_PRECHECK="$value" ;;
            TIMEOUT) C_TIMEOUT="$value" ;;
            FRESHNESS) add_freshness "$value" ;;
            READY_ON_PASS) C_READY_ON_PASS="$value" ;;
        esac
    done <"$1"
    # ./v2/ と v2 を同じにする（差分のファイル名と突き合わせる前置きがずれないように）
    while :; do case "$C_WORKDIR" in ./*) C_WORKDIR="${C_WORKDIR#./}" ;; *) break ;; esac; done
    while :; do case "$C_WORKDIR" in */) C_WORKDIR="${C_WORKDIR%/}" ;; *) break ;; esac; done
    [ -z "$C_WORKDIR" ] && C_WORKDIR="."
    if [ -z "$CONF_ERR" ]; then
        case "/$C_WORKDIR/" in
            //*) CONF_ERR="WORKDIR に絶対パスは使えません（${C_WORKDIR}）" ;;
            */../*) CONF_ERR="WORKDIR に .. は使えません（${C_WORKDIR}）" ;;
        esac
    fi
    # 黙って既定値に直すと、opt-in の打ち間違いで Ready が黙って止まる
    if [ -z "$CONF_ERR" ]; then
        case "$C_READY_ON_PASS" in 0 | 1) ;; *) CONF_ERR="READY_ON_PASS は 0 か 1 で書きます（${C_READY_ON_PASS}）" ;; esac
    fi
    [ -z "$CONF_ERR" ] && [ -z "$C_LOCK" ] && CONF_ERR="LOCK がありません"
    [ -z "$CONF_ERR" ] && [ -z "$C_TYPECHECK" ] && [ -z "$C_SMOKE" ] && CONF_ERR="TYPECHECK と SMOKE のどちらもありません"
    if [ -z "$CONF_ERR" ]; then
        is_uint "$C_TIMEOUT" || C_TIMEOUT=1200
        [ "$C_TIMEOUT" -gt 1500 ] && C_TIMEOUT=1500
    fi
    [ -z "$CONF_ERR" ]
}

append_jsonl() {  # $1=1 行の JSON [$2=書き先（既定 $JSONL）] [$3=ロックの待ちの秒数（既定 10）]。複数プロジェクトの hook が同時に書くので短いロックで直列化する
    local f="${2:-$JSONL}"
    # 行を作る jq が失敗すると空になる。空の行を書いて成功にすると、記録の欠けが黙る
    [ -n "$1" ] || return 1
    mkdir -p "$LOG_DIR" 2>/dev/null || return 1
    lockf -k -t "${3:-10}" "$f.lock" /bin/sh -c 'printf "%s\n" "$1" >>"$2"' _ "$1" "$f" 2>/dev/null
}

file_or() { if [ -s "$1" ]; then cat "$1"; else printf '%s' "$2"; fi; }

# 型検査の出力から「path: error TSxxxx: message」を抜き出す（(line,col) を除き、repo のルートからのパスにする）
extract_ts_errors() {  # $1=ログ $2=WORKDIR
    local prefix=""
    [ "$2" != "." ] && prefix="${2%/}/"
    LC_ALL=C sed -e 's/\x1b\[[0-9;]*m//g' "$1" 2>/dev/null |
        LC_ALL=C sed -nE \
            -e 's/^([^[:space:]][^(]*)\([0-9]+,[0-9]+\): error (TS[0-9]+): (.*)$/\1: error \2: \3/p' \
            -e 's/^([^[:space:]][^:]*):[0-9]+:[0-9]+ - error (TS[0-9]+): (.*)$/\1: error \2: \3/p' |
        while IFS= read -r l; do printf '%s%s\n' "$prefix" "$l"; done
}

# 掃除: 完了した回は新しい方から KEEP_RUNS 個だけ残す。未完了の回は、内側のグループが死んでいて 1 日以上前のものだけ消す
cleanup_runs() {
    local d g n=0
    [ -d "$RUNS_DIR" ] || return 0
    while IFS= read -r d; do
        [ -e "$d/done" ] || continue
        n=$((n + 1))
        [ "$n" -gt "$KEEP_RUNS" ] && rm -rf "${RUNS_DIR:?}/$(basename "$d")"
    done < <(find "$RUNS_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -r)
    find "$RUNS_DIR" -mindepth 1 -maxdepth 1 -type d -mtime +0 2>/dev/null | while IFS= read -r d; do
        [ -e "$d/done" ] && continue
        g="$(file_or "$d/inner.pgid" "")"
        group_alive "$g" && continue
        rm -rf "${RUNS_DIR:?}/$(basename "$d")"
    done
}

# 時間切れの停止: 内側（と検査）のグループを先に止め、それが消えてからロックを止める。
# 逆にすると、ロックが KILL で死んで枠が外れ、検査が枠の外で動き続けて次の回と重なる
stop_locked() {  # $1=ロックの pid（= グループ） $2=run_dir
    local lp="$1" rd="$2" ig i
    ig="$(file_or "$rd/inner.pgid" "")"
    if [ -n "$ig" ] && [ "$ig" != "$(ps -o pgid= -p $$ | tr -d ' ')" ]; then
        kill -TERM -- "-$ig" 2>/dev/null
        i=0
        while group_alive "$ig" && [ "$i" -lt "$KILL_GRACE" ]; do sleep 1; i=$((i + 1)); done
        group_alive "$ig" && kill -KILL -- "-$ig" 2>/dev/null
        # KILL の後も残るのは回収待ちのときだけ。待ちきれなくても hook は終わらせる（上限 10 秒）
        i=0
        while group_alive "$ig" && [ "$i" -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
        i=0
        while kill -0 "$lp" 2>/dev/null && [ "$i" -lt "$LOCK_GRACE" ]; do sleep 1; i=$((i + 1)); done
    fi
    if kill -0 "$lp" 2>/dev/null; then
        kill -TERM -- "-$lp" 2>/dev/null || kill -TERM "$lp" 2>/dev/null
        i=0
        while kill -0 "$lp" 2>/dev/null && [ "$i" -lt "$LOCK_GRACE" ]; do sleep 1; i=$((i + 1)); done
        kill -KILL -- "-$lp" 2>/dev/null || kill -KILL "$lp" 2>/dev/null
    fi
}

# 外側が TERM・HUP・INT で止められたとき（Claude Code の timeout・セッションの終了）。ロックと内側は別のグループで
# 監視なしに走り続けるので、止めてから終わる。end の行は書かない（start だけ = 途中で殺された回）
on_signal() {
    trap - TERM HUP INT
    if [ -n "${LOCK_PID:-}" ] && [ -n "${RUN_DIR:-}" ]; then
        stop_locked "$LOCK_PID" "$RUN_DIR"
    elif [ -n "${LOCK_SUB:-}" ]; then
        kill_tree "$LOCK_SUB" TERM
    fi
    exit 143
}

# verify_checked: 検査した HEAD が Ready の条件（outcome passed・両方 passed・検査の間に HEAD と範囲が変わらない・
# 範囲がきれい）を満たしたかを決める。結果を VERIFY（verified か理由のコード）と VERIFY_NOTE に入れる。
# 自動の Ready（try_ready）と Ready の前の照合（--gate が読む記録の verified_head）の条件はここだけで決める
verify_checked() {  # $1=run_dir $2=型検査の status $3=起動スモークの status
    local rd="$1"
    VERIFY=verified
    VERIFY_NOTE=""
    if [ "$OUTCOME" != passed ]; then
        VERIFY=not-passed
        VERIFY_NOTE="outcome が passed でない（${OUTCOME}）"
    elif [ "$2" != passed ] || [ "$3" != passed ]; then
        VERIFY=skipped-incomplete
        VERIFY_NOTE="型検査と起動スモークの両方が passed でない（型検査: $2・起動スモーク: $3）"
    elif [ -e "$rd/changed_during" ]; then
        VERIFY=skipped-changed
        VERIFY_NOTE="検査の間に HEAD か検査範囲（$(tr '\n' ' ' <"$rd/scope" 2>/dev/null)）の中身が変わった"
    else
        case "$(file_or "$rd/scope_state" "")" in
            clean) ;;
            dirty)
                VERIFY=skipped-dirty
                VERIFY_NOTE="検査範囲に未コミットの変更がある: $(head -5 "$rd/scope_before" | tr '\n' ' ')"
                ;;
            *)
                VERIFY=skipped-dirty
                VERIFY_NOTE="検査範囲の状態を確かめられなかった"
                ;;
        esac
    fi
}

# try_ready: passed の回に、検査した PR を Ready にするかを決めて打つ。結果を READY（記録の ready の値）と READY_NOTE に入れる。
# 外に出る操作は、この回に作って検査した PR 1 本への gh pr ready だけ（--undo・push・コメントはしない）
try_ready() {  # $1=trigger $2=worktree のルート $3=PR 番号 $4=run_dir（verify_checked を先に呼んでおく）
    local trigger="$1" top="$2" pr="$3" rd="$4" checked view rc st draft h
    READY=off
    READY_NOTE=""
    [ "${C_READY_ON_PASS:-0}" = 1 ] && [ "$OUTCOME" = passed ] || return 0
    if [ "$trigger" = stack ]; then
        READY=off-stack  # 本文の上書きが submit の後に来る・検査するのは checkout 中のレイヤーだけ
        return 0
    fi
    if [ "$trigger" = create ]; then
        case "
${URL_PRS:-}
" in
            *"
$pr
"*) ;;
            *)
                READY=skipped-unbound
                READY_NOTE="検査した PR #${pr}（checkout 中のブランチの PR）が、作った PR（$(printf '%s' "${URL_PRS:-}" | tr '\n' ' ')）の中にない"
                return 0
                ;;
        esac
    fi
    if [ "$VERIFY" != verified ]; then
        READY="$VERIFY"
        READY_NOTE="$VERIFY_NOTE"
        return 0
    fi
    checked="$(file_or "$rd/head" "")"
    view="$(cd "$top" && with_deadline "$GH_TIMEOUT" gh pr view "$pr" --json isDraft,headRefOid,state 2>"$rd/ready.err")"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        READY=failed
        READY_NOTE="gh pr view ${pr} が失敗した（rc=${rc}）: $(head -c 300 "$rd/ready.err")"
        return 0
    fi
    st="$(printf '%s' "$view" | jq -r '.state // empty' 2>/dev/null)"
    draft="$(printf '%s' "$view" | jq -r '.isDraft' 2>/dev/null)"
    h="$(printf '%s' "$view" | jq -r '.headRefOid // empty' 2>/dev/null)"
    if [ -z "$st" ] || [ -z "$h" ] || { [ "$draft" != true ] && [ "$draft" != false ]; }; then
        READY=failed
        READY_NOTE="gh pr view ${pr} の出力を読めなかった"
        return 0
    fi
    if [ "$st" != OPEN ]; then
        READY=skipped-closed
        READY_NOTE="PR の状態が ${st}"
        return 0
    fi
    # Ready かどうかによらず、head が動いた PR は検査の結果がその PR を表していないので先に見る
    if [ -z "$checked" ] || [ "$h" != "$checked" ]; then
        READY=skipped-head
        READY_NOTE="PR の head（$(printf '%s' "$h" | cut -c1-8)）が検査した HEAD（$(printf '%s' "$checked" | cut -c1-8)）と違う"
        return 0
    fi
    if [ "$draft" = false ]; then
        READY=already
        return 0
    fi
    (cd "$top" && with_deadline "$GH_TIMEOUT" gh pr ready "$pr") >/dev/null 2>"$rd/ready.err"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        READY=failed
        READY_NOTE="gh pr ready ${pr} が失敗した（rc=${rc}）: $(head -c 300 "$rd/ready.err")"
        return 0
    fi
    # gh pr ready は期待する head を受け取れないので、引き直しとの間の push は防げない。後から検出して起こす（Ready は戻さない）
    h="$(cd "$top" && with_deadline "$GH_TIMEOUT" gh pr view "$pr" --json headRefOid 2>/dev/null | jq -r '.headRefOid // empty' 2>/dev/null)"
    if [ -z "$h" ]; then
        READY="done"
        READY_NOTE="Ready の後の head を確かめられなかった"
    elif [ "$h" != "$checked" ]; then
        READY=done-head-changed
        READY_NOTE="Ready にしたが、直後に head が $(printf '%s' "$h" | cut -c1-8) に動いた（未検査）。CI の結果を見る"
    else
        READY="done"
    fi
}

# run_checks: 1 回分を流して記録し、結果の文を MSG に、outcome を OUTCOME に入れる
run_checks() {  # $1=trigger $2=worktree のルート $3=repo の slug
    local trigger="$1" top="$2" slug="$3" conf run_id rd started lock_pid rc timed_out=0 now waited
    local pr="" pr_head="" branch head workdir_abs lock_acq lock_rc=0 view session_kind
    local tc_status sm_status tc_dur sm_dur errs="" err_count=0 in_diff="null" diff_note="" dirty=false
    JSONL_FAILED=""
    # try_ready が前の回の判定を読まないように、この回の verify_checked の前に空にする
    VERIFY="" VERIFY_NOTE=""
    LOCK_PID=""
    LOCK_SUB=""
    RUN_DIR=""
    local lock_start=""
    conf="$(conf_path "$slug")"
    session_kind=other
    case "${ORCA_TERMINAL_HANDLE:-}" in structworker_*) session_kind=orca-worker ;; esac
    branch="$(git -C "$top" branch --show-current 2>/dev/null)"
    run_id="$(date +%Y%m%d-%H%M%S)-$$"
    rd="$RUNS_DIR/$run_id"
    mkdir -p "$rd"
    RUN_DIR="$rd"
    started=$(date +%s)
    append_jsonl "$(jq -cn --arg r "$run_id" --arg t "$trigger" --arg s "$slug" --arg b "$branch" --arg a "$(iso "$started")" --arg k "$session_kind" \
        '{schema:1,event:"start",run_id:$r,trigger:$t,repo:$s,branch:$b,started_at:$a,session_kind:$k}')" || JSONL_FAILED=1

    OUTCOME=""
    PHASE="null"
    if ! read_conf "$conf"; then
        OUTCOME=config-error
        DETAIL="設定 ${conf} が不正です: ${CONF_ERR}"
    elif [ ! -d "$top/$C_WORKDIR" ]; then
        OUTCOME=config-error
        DETAIL="WORKDIR（${C_WORKDIR}）が ${top} にありません"
    else
        local fsrc _fart
        while IFS='	' read -r fsrc _fart; do
            [ -z "$fsrc" ] && continue
            if [ ! -e "$top/$fsrc" ]; then
                OUTCOME=config-error
                DETAIL="FRESHNESS の元（${fsrc}）が ${top} にありません"
                break
            fi
        done <<<"$C_FRESHNESS"
    fi
    # 設定が読めた回だけ C_TIMEOUT は数値
    if [ -z "$OUTCOME" ] && [ "$trigger" = pre-ready ] && [ "$C_TIMEOUT" -gt "$PRE_READY_TIMEOUT_CAP" ]; then
        C_TIMEOUT=$PRE_READY_TIMEOUT_CAP
    fi

    if [ -z "$OUTCOME" ]; then
        view="$(cd "$top" && with_deadline "$GH_TIMEOUT" gh pr view --json number,headRefOid,headRefName,url 2>"$rd/gh.err")"
        rc=$?
        if [ "$rc" -ne 0 ]; then
            if grep -qi "no pull requests found" "$rd/gh.err" 2>/dev/null; then
                OUTCOME=no-pr
                DETAIL="checkout 中のブランチ（${branch}）に PR がありません"
            else
                OUTCOME=gh-error
                DETAIL="gh pr view が失敗しました（rc=${rc}）: $(head -c 300 "$rd/gh.err")"
            fi
        else
            pr="$(printf '%s' "$view" | jq -r '.number // empty')"
            pr_head="$(printf '%s' "$view" | jq -r '.headRefOid // empty')"
            if [ -z "$pr" ] || [ -z "$pr_head" ]; then
                OUTCOME=gh-error
                DETAIL="gh pr view の出力を読めませんでした"
            elif [ -n "${WANT_PR:-}" ] && [ "$pr" != "$WANT_PR" ]; then
                # 別の PR の検査結果で Ready にしない（READY_ON_PASS=1 なら try_ready が checkout 中のブランチの PR を Ready にする）
                OUTCOME=pr-mismatch
                DETAIL="指定した PR #${WANT_PR} が、${top} で checkout 中のブランチ（${branch}）の PR #${pr} と違うので流しませんでした"
            fi
        fi
    fi

    if [ -z "$OUTCOME" ]; then
        workdir_abs="$(cd "$top/$C_WORKDIR" && pwd -P)"
        printf '%s' "$workdir_abs" >"$rd/workdir"
        printf '%s' "$pr_head" >"$rd/pr_head"
        printf '%s' "$C_TYPECHECK" >"$rd/cfg.typecheck"
        printf '%s' "$C_SMOKE" >"$rd/cfg.smoke"
        printf '%s' "$C_TYPECHECK_PRECHECK" >"$rd/cfg.typecheck.precheck"
        printf '%s' "$C_SMOKE_PRECHECK" >"$rd/cfg.smoke.precheck"
        printf '%s' "$C_FRESHNESS" >"$rd/cfg.freshness"
        printf '%s' "$top" >"$rd/top"
        { printf '%s\n' "$C_WORKDIR"; printf '%s' "$C_FRESHNESS" | cut -f1; } >"$rd/scope"
        # 内側は写しで起動する（ロック待ちの間に install で置き換わっても、外側と同じ版で走る）
        cp "$SELF" "$rd/hook.sh"
        local -a lockw
        read -r -a lockw <<<"$C_LOCK"
        (
            cd "$workdir_abs" || exit 70
            set -m
            "${lockw[@]}" /bin/bash "$rd/hook.sh" --inner "$rd" </dev/null >"$rd/lock.log" 2>&1 &
            echo $! >"$rd/lock.pid"
            wait $!
        ) &
        local sub=$!
        LOCK_SUB=$sub
        lock_start=$(date +%s)
        while [ ! -s "$rd/lock.pid" ] && kill -0 "$sub" 2>/dev/null; do sleep 0.1; done
        lock_pid="$(file_or "$rd/lock.pid" "")"
        LOCK_PID="$lock_pid"
        while kill -0 "$sub" 2>/dev/null; do
            now=$(date +%s)
            if [ $((now - lock_start)) -ge "$C_TIMEOUT" ]; then
                timed_out=1
                PHASE="$(file_or "$rd/phase" "")"
                [ -s "$rd/lock_acquired" ] || PHASE=lock-wait
                [ -z "$PHASE" ] && PHASE=unknown
                [ -n "$lock_pid" ] && stop_locked "$lock_pid" "$rd"
                break
            fi
            sleep 1
        done
        local stop_at=""
        [ "$timed_out" -eq 1 ] && stop_at=$now
        wait "$sub"
        lock_rc=$?
        LOCK_SUB=""
        LOCK_PID=""
        if [ "$timed_out" -eq 1 ]; then
            OUTCOME=timeout
            DETAIL="上限 ${C_TIMEOUT} 秒を超えたので止めました（${PHASE}）"
        elif [ ! -s "$rd/lock_acquired" ]; then
            OUTCOME=lock-error
            DETAIL="ロックのコマンドが内側を起動せずに終わりました（rc=${lock_rc}）: $(tail -c 300 "$rd/lock.log")"
        elif [ "$(file_or "$rd/inner_outcome" "")" = moved ]; then
            OUTCOME=skipped-moved
            DETAIL="ロックを取った時点の HEAD（$(file_or "$rd/head" "" | cut -c1-8)）が PR の head（$(printf '%s' "$pr_head" | cut -c1-8)）と違うので流しませんでした"
        elif [ "$(file_or "$rd/inner_outcome" "")" != ran ] || [ "$lock_rc" -ne 0 ] ||
            { [ -n "$C_TYPECHECK" ] && [ ! -s "$rd/typecheck.status" ]; } ||
            { [ -n "$C_SMOKE" ] && [ ! -s "$rd/smoke.status" ]; }; then
            # 内側が最後まで走った印が無い回は、検査が走っていなくても印の無い status が passed に落ちるので成功にしない
            OUTCOME=inner-error
            DETAIL="内側が途中で終わりました（rc=${lock_rc}・最後の段: $(file_or "$rd/phase" 不明)）"
        fi
    fi

    tc_status="$(file_or "$rd/typecheck.status" not-run)"
    sm_status="$(file_or "$rd/smoke.status" not-run)"
    tc_dur="$(file_or "$rd/typecheck.duration" null)"
    sm_dur="$(file_or "$rd/smoke.duration" null)"
    [ -s "$rd/dirty" ] && dirty=true
    if [ -z "$OUTCOME" ]; then
        case "$tc_status $sm_status" in
            *failed*) OUTCOME=failed ;;
            *skipped-prereq*) OUTCOME=skipped-prereq ;;
            *) OUTCOME=passed ;;
        esac
        DETAIL=""
    fi

    if [ "$tc_status" = failed ] || [ "$tc_status" = passed ]; then
        errs="$(extract_ts_errors "$rd/typecheck.log" "$C_WORKDIR")"
        [ -n "$errs" ] && err_count=$(printf '%s\n' "$errs" | wc -l | tr -d ' ')
        if [ "$err_count" -gt 0 ]; then
            if (cd "$top" && with_deadline "$GH_TIMEOUT" gh pr diff "$pr" --name-only) >"$rd/diff-files" 2>/dev/null; then
                in_diff=$(printf '%s\n' "$errs" | awk -F': error ' 'NR == FNR { if ($0 != "") f[$0] = 1; next } ($1 in f) { c++ } END { print c + 0 }' "$rd/diff-files" -)
            else
                diff_note="（PR の差分を取れなかったので、差分のファイルかどうかの印はありません）"
            fi
        fi
    fi

    verify_checked "$rd" "$tc_status" "$sm_status"
    try_ready "$trigger" "$top" "$pr" "$rd"
    case "$READY" in off | off-stack | done | already) READY_OK=1 ;; *) READY_OK="" ;; esac
    # 検査した HEAD: 検査が 1 つでも走った回だけ（ロック待ちで動いた回・鮮度で飛ばした回は null）
    local checked_head="" verified_head=""
    case "$tc_status $sm_status" in *passed* | *failed*) checked_head="$(file_or "$rd/head" "")" ;; esac
    [ "$VERIFY" = verified ] && verified_head="$checked_head"

    # ロック待ち = ロックを取りに行ってから取れるまで。取れなかった回は諦めるまで（時間切れなら止め始めるまで）。
    # ロックまで行かなかった回は null
    local ended lock_acq_iso="null" lock_wait=null
    ended=$(date +%s)
    lock_acq="$(file_or "$rd/lock_acquired" "")"
    if [ -n "$lock_acq" ]; then
        lock_acq_iso="\"$(iso "$lock_acq")\""
        [ -n "$lock_start" ] && lock_wait=$((lock_acq - lock_start))
    elif [ -n "$lock_start" ]; then
        lock_wait=$(( ${stop_at:-$ended} - lock_start ))
    fi
    head="$(git -C "$top" rev-parse HEAD 2>/dev/null)"
    local phase_json="null" timeout_json="null" skip_reason=""
    skip_reason="$(file_or "$rd/skip_reason" "")"
    # 設定が不正な回は TIMEOUT が数値に直される前に抜けるので、数値のときだけ入れる（--argjson が失敗すると行ごと消える）
    is_uint "${C_TIMEOUT:-}" && timeout_json="$C_TIMEOUT"
    [ "$OUTCOME" = timeout ] && phase_json="\"$PHASE\""
    append_jsonl "$(jq -cn --arg r "$run_id" --arg t "$trigger" --arg s "$slug" --arg b "$branch" --arg h "$head" \
        --argjson pr "${pr:-null}" --arg k "$session_kind" --arg a "$(iso "$started")" --argjson la "$lock_acq_iso" \
        --arg e "$(iso "$ended")" --argjson lw "$lock_wait" --argjson tt $((ended - started)) --argjson d "$dirty" \
        --argjson lr "$lock_rc" --argjson to "$timeout_json" --arg sr "$skip_reason" --arg ts "$tc_status" --argjson td "$tc_dur" --argjson ec "$err_count" --argjson ed "$in_diff" \
        --arg ss "$sm_status" --argjson sd "$sm_dur" --arg o "$OUTCOME" --argjson ph "$phase_json" --arg ch "$checked_head" --arg vh "$verified_head" --arg rdy "$READY" \
        '{schema:1,event:"end",run_id:$r,trigger:$t,repo:$s,branch:$b,head:$h,pr:$pr,session_kind:$k,started_at:$a,
          lock_acquired_at:$la,ended_at:$e,lock_wait_s:$lw,total_s:$tt,timeout_s:$to,dirty:$d,lock_rc:$lr,
          typecheck:{status:$ts,duration_s:$td,errors:$ec,errors_in_diff:$ed},smoke:{status:$ss,duration_s:$sd},
          outcome:$o,phase:$ph,skip_reason:(if $sr == "" then null else $sr end),
          checked_head:(if $ch == "" then null else $ch end),verified_head:(if $vh == "" then null else $vh end),ready:$rdy}')" || JSONL_FAILED=1
    : >"$rd/done"
    cleanup_runs

    # --- 結果の文（モデルが読む）---
    local short_head pr_label
    short_head="$(printf '%s' "$head" | cut -c1-8)"
    if [ -n "$pr" ]; then pr_label="PR #${pr}"; else pr_label="PR（不明）"; fi
    MSG="[pr-local-checks] ${pr_label}（${branch} @ ${short_head}）の型検査・起動スモークの結果: ${OUTCOME}"
    [ -n "$DETAIL" ] && MSG="${MSG}
- ${DETAIL}"
    [ -n "$skip_reason" ] && MSG="${MSG}
- 飛ばした理由: ${skip_reason}"
    if [ "$tc_status" != not-run ]; then
        local tline="- 型検査: ${tc_status}"
        [ "$tc_dur" != null ] && tline="${tline}（${tc_dur} 秒"
        if [ "$err_count" -gt 0 ]; then
            tline="${tline}・エラー ${err_count} 件"
            [ "$in_diff" != null ] && tline="${tline}。PR の差分のファイル ${in_diff} 件・差分の外 $((err_count - in_diff)) 件"
        fi
        [ "$tc_dur" != null ] && tline="${tline}）"
        MSG="${MSG}
${tline}${diff_note}"
        if [ "$err_count" -gt 0 ]; then
            MSG="${MSG}
$(printf '%s\n' "$errs" | head -20 | sed 's/^/  /')"
            [ "$err_count" -gt 20 ] && MSG="${MSG}
  …（全件は ${rd}/typecheck.log）"
        elif [ "$tc_status" = failed ]; then
            MSG="${MSG}
$(tail -n 30 "$rd/typecheck.log" | sed 's/^/  /')"
        fi
    fi
    if [ "$sm_status" != not-run ]; then
        local sline="- 起動スモーク: ${sm_status}"
        [ "$sm_dur" != null ] && sline="${sline}（${sm_dur} 秒）"
        MSG="${MSG}
${sline}"
        [ "$sm_status" = failed ] && MSG="${MSG}
$(tail -n 30 "$rd/smoke.log" | sed 's/^/  /')（全件は ${rd}/smoke.log）"
    fi
    case "$READY" in
        off) ;;
        done | already | off-stack)
            local rline="- Ready: ${READY}"
            case "$READY" in
                done) rline="${rline}（gh pr ready を打った）" ;;
                already) rline="${rline}（PR は既に Ready）" ;;
                off-stack) rline="${rline}（stack の PR は hook が Ready にしない）" ;;
            esac
            [ -n "$READY_NOTE" ] && rline="${rline}。${READY_NOTE}"
            MSG="${MSG}
${rline}"
            ;;
        done-head-changed)
            MSG="${MSG}
- Ready: ${READY}。${READY_NOTE}"
            ;;
        *)
            MSG="${MSG}
- Ready にしなかった（${READY}）: ${READY_NOTE}。直したら push してから --run を流し直す（passed なら hook が Ready にする）。自分で Ready にしない"
            ;;
    esac
    if [ "$trigger" = pre-ready ]; then
        if [ "$OUTCOME" = passed ] && [ "$VERIFY" = verified ]; then
            case "$READY" in
                done | already) MSG="${MSG}
- Ready の前の検査: 通った（head ${short_head}）。hook が Ready にした／既に Ready" ;;
                *) MSG="${MSG}
- Ready の前の検査: 通った（head ${short_head}）。gh pr ready を打てる" ;;
            esac
        elif [ "$OUTCOME" = passed ]; then
            MSG="${MSG}
- Ready の前の検査: Ready の条件を満たさない（${VERIFY}）: ${VERIFY_NOTE}"
        else
            MSG="${MSG}
- Ready の前の検査: 通らなかった（${OUTCOME}）"
        fi
    fi
    [ -n "$lock_acq" ] && MSG="${MSG}
- ロック待ち: ${lock_wait} 秒 / 合計: $((ended - started)) 秒"
    [ "$dirty" = true ] && MSG="${MSG}
- 作業ツリー: 未コミットの変更あり（PR の中身と違いうる）"
    [ -n "${JSONL_FAILED:-}" ] && MSG="${MSG}
- 記録（${JSONL}）を書けませんでした"
    if [ "$OUTCOME" != passed ]; then
        local next
        case "$OUTCOME" in
            failed) next="失敗が PR の変更によるものなら、この PR のブランチで直して push する。差分の外のエラーはベースから来ている可能性がある（ベースでは流していない）。" ;;
            skipped-moved) next="push してから流し直す。" ;;
            skipped-prereq) next="前提（生成コード・依存の install・DB など）を揃えてから流し直す（hook は worktree を書き換えない）。前提の確認の出力は ${rd}/ にある。" ;;
            timeout) next="ロック待ちか検査が長すぎた。他の重い処理が動いていないか確かめてから流し直す。" ;;
            inner-error) next="内側が途中で終わった（強制終了・メモリ不足など）。${rd}/lock.log と各ログを確かめてから流し直す。" ;;
            pr-mismatch) next="指定した PR のブランチを checkout した worktree を渡して流し直す。" ;;
            *) next="設定・gh・ロックを確かめる。" ;;
        esac
        if [ "${C_READY_ON_PASS:-0}" = 1 ]; then
            case "$OUTCOME" in failed | skipped-prereq) next="${next}直して push し、--run で流し直す。passed なら hook が Ready にする。自分で Ready にしない。" ;; esac
        fi
        MSG="${MSG}
次にすること: ${next}確かめ直すなら ${SELF} --run を Bash の run_in_background で 1 回だけ流す（同じロックで順番待ちする。push する前に流すと skipped-moved になる）。typecheck を直接、並べて流さない。"
    fi
    # passed でも Ready にできなかった PR は人の番なので、coordinator が拾えるように同じ行を出す
    if [ "$session_kind" = orca-worker ] && { [ "$OUTCOME" != passed ] || [ -z "$READY_OK" ]; }; then
        MSG="${MSG}
このセッションは Orca の worker なので、この結果を coordinator に orca orchestration send で知らせる（PR 番号・outcome・ready・直すかどうか）。"
    fi
}

# ============================================================
# 手動の再実行
# ============================================================
if [ "${1:-}" = "--run" ] || [ "${1:-}" = "--pre-ready" ]; then
    mode="$1"
    shift
    WANT_PR=""
    if [ "$mode" = --pre-ready ] && [ "${1:-}" = --pr ]; then
        WANT_PR="${2:-}"
        is_uint "$WANT_PR" || { echo "[pr-local-checks] --pr には PR の番号を渡します（${WANT_PR}）"; exit 1; }
        shift 2
    fi
    dir="${1:-$PWD}"
    top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || { echo "[pr-local-checks] ${dir} は git の worktree ではありません"; exit 1; }
    slug="$(origin_slug "$top")" || { echo "[pr-local-checks] origin を読めません（${top}）"; exit 1; }
    conf="$(conf_path "$slug")"
    [ -f "$conf" ] || { echo "[pr-local-checks] 設定がありません（${conf}）"; exit 1; }
    trap on_signal TERM HUP INT
    if [ "$mode" = --run ]; then
        run_checks manual "$top" "$slug"
        printf '%s\n' "$MSG"
        # passed でも Ready にできなかった回（skipped-*・failed・done-head-changed）は 1。記録の失敗は入れない
        [ "$OUTCOME" = passed ] && [ -n "$READY_OK" ]
        exit $?
    fi
    run_checks pre-ready "$top" "$slug"
    printf '%s\n' "$MSG"
    # 0 は --gate がこの回の記録で gh pr ready を通せるときだけ（記録を書けなかった回は、gate が記録なしで止める）
    [ "$OUTCOME" = passed ] && [ "$VERIFY" = verified ] && [ -n "$READY_OK" ] && [ -z "${JSONL_FAILED:-}" ]
    exit $?
fi

# ============================================================
# hook
# ============================================================

# 発火の候補を探す判定。出力は 1 候補 1 行の「<create|stack><TAB><gh を打った場所の絶対パス>」（コマンドの中の順）。
# プログラムはコマンド置換の外で読む（bash 3.2 は $(...) の中のヒアドキュメントにあるバッククォートで構文エラーになる）
read -r -d '' FIND_TRIGGER <<'PY' || true
import json, os, re, shlex

ASSIGN = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")
# { } と if・while の中は今のシェルで走るので、外した後の cd は外に効く
PREFIX = {"{", "!", "if", "then", "else", "elif", "do", "while", "until", "time", "builtin", "command"}
REDIR = re.compile(r"(\d+|&)?(>>|>&|<&|>\||<>|<<<|<<-?|>|<)(.*)", re.S)
KINDS = {("gh", "pr", "create"): "create", ("gh", "stack", "submit"): "stack", ("gh", "pr", "ready"): "ready"}


def close_paren(s, k):
    depth = 0
    for j in range(k, len(s)):
        if s[j] == "(":
            depth += 1
        elif s[j] == ")":
            depth -= 1
            if depth == 0:
                return j
    return len(s)


def heredoc_word(s, j):
    # 区切り語の終わり。引用の中の空白は語に含める（<<'END DOC'）
    n, q = len(s), None
    while j < n:
        c = s[j]
        if q:
            if c == q:
                q = None
        elif c in "'\"":
            q = c
        elif c == "\\" and j + 1 < n:
            j += 1
        elif c.isspace() or c in ";|&<>()":
            break
        j += 1
    return j


def walk(s, i=0, stop=False, dq=False):
    """hook-confirm-destructive-git.sh の walk() の複製。
    ヒアドキュメントの本文を除き、コマンド置換の中身を取り出す。
    戻り値: (読み終えた位置, 本文を除いた文字列, 置換の中身の並び, 引用無しの本文の並び)。
    複製で直した点: 区切り語を引用の中の空白を含めて読む（heredoc_word）。
    語の先頭の # から行末をコメントとして読み飛ばす。
    $(...) の中身は本文を除く前の文字列で返す（読む側で walk し直す。
    本文を除いた後の文字列を walk し直すと、残った << の印が後ろの行を本文として食べる）"""
    out, subs, bodies, pending = [], [], [], []
    n, quote, depth = len(s), ('"' if dq else None), 0
    while i < n:
        c = s[i]
        if quote == "'":
            out.append(c)
            i += 1
            if c == "'":
                quote = None
            continue
        if c == "\\" and i + 1 < n:
            out.append(s[i:i + 2])
            i += 2
            continue
        if c == "`":
            j = s.find("`", i + 1)
            end = n if j < 0 else j
            subs.append(s[i + 1:end])
            out.append(s[i:end + 1])
            i = end + 1
            continue
        if s.startswith("$((", i):
            end = close_paren(s, i + 1)
            out.append(s[i:end + 1])
            i = end + 1
            continue
        if s.startswith("$(", i):
            end, inner, _, inner_bodies = walk(s, i + 2, stop=True)
            subs.append(s[i + 2:end])
            bodies.extend(inner_bodies)
            out.append("$(" + inner + ")")
            i = end + 1
            continue
        if c == '"':
            if not dq:
                quote = None if quote == '"' else '"'
            out.append(c)
            i += 1
            continue
        if quote == '"':
            out.append(c)
            i += 1
            continue
        if c == "'":
            quote = "'"
            out.append(c)
            i += 1
            continue
        if c == "#" and (i == 0 or s[i - 1] in " \t\n;|&()"):
            # 語の先頭の # から行末はコメント（中の ' や << を引用・heredoc と読まない）
            e = s.find("\n", i)
            i = n if e < 0 else e
            continue
        if s.startswith("<<", i) and not s.startswith("<<<", i):
            j = i + 2
            dash = j < n and s[j] == "-"
            if dash:
                j += 1
            while j < n and s[j] in " \t":
                j += 1
            k = heredoc_word(s, j)
            word = s[j:k]
            delim = re.sub(r"[\"'\\]", "", word)
            if delim:
                pending.append((delim, word != delim, dash))
            out.append(s[i:k])
            i = k
            continue
        if c == "\n" and pending:
            out.append(c)
            i += 1
            for delim, quoted, dash in pending:
                body = []
                while i < n:
                    e = s.find("\n", i)
                    line = s[i:] if e < 0 else s[i:e]
                    i = n if e < 0 else e + 1
                    if (line.lstrip("\t") if dash else line) == delim:
                        break
                    body.append(line)
                if not quoted:
                    bodies.append("\n".join(body))
            pending = []
            continue
        if stop and c == "(":
            depth += 1
        elif stop and c == ")":
            if depth == 0:
                return i, "".join(out), subs, bodies
            depth -= 1
        out.append(c)
        i += 1
    return n, "".join(out), subs, bodies


def close_sub(s, k):
    # 本文を除いた文字列の中の $( の閉じ括弧。引用と括弧だけを数える
    n, q, depth = len(s), None, 0
    while k < n:
        c = s[k]
        if q == "'":
            q = None if c == "'" else q
        elif c == "\\":
            k += 1
        elif q == '"':
            q = None if c == '"' else q
        elif c in "'\"":
            q = c
        elif c == "(":
            depth += 1
        elif c == ")":
            if depth == 0:
                return k
            depth -= 1
        k += 1
    return n


def split(s):
    """本文を除いた文字列を、引用の外の区切りで分ける。
    戻り値: [(セグメントの文字列, 括弧の深さ, 直前の区切り, 直後の区切り)]。
    置換（$(...)・バッククォート）は 1 つの語 $_SUB_ に置き換える（中は区切らない）。
    リダイレクトの & （2>&1・>&2・&>）は区切りにしない"""
    segs, cur, n, i, q, depth, prev = [], [], len(s), 0, None, 0, ""

    def cut(sep, d):
        segs.append(("".join(cur), d, prev, sep))
        cur.clear()

    while i < n:
        c = s[i]
        if q == "'":
            cur.append(c)
            q = None if c == "'" else q
            i += 1
            continue
        if c == "\\" and i + 1 < n:
            cur.append(s[i:i + 2])
            i += 2
            continue
        if c == "`":
            j = s.find("`", i + 1)
            cur.append("$_SUB_")
            i = n if j < 0 else j + 1
            continue
        if s.startswith("$((", i):
            end = close_paren(s, i + 1)
            cur.append(s[i:end + 1])
            i = end + 1
            continue
        if s.startswith("$(", i):
            end = close_sub(s, i + 2)
            cur.append("$_SUB_")
            i = end + 1
            continue
        if c == '"':
            q = None if q == '"' else '"'
            cur.append(c)
            i += 1
            continue
        if q == '"':
            cur.append(c)
            i += 1
            continue
        if c == "'":
            q = "'"
            cur.append(c)
            i += 1
            continue
        two = s[i:i + 2]
        if two in ("&&", "||"):
            sep, step = two, 2
        elif two == "|&":
            sep, step = "|", 2
        elif c in ";|\n":
            sep, step = c, 1
        elif c == "&":
            if (i > 0 and s[i - 1] in "<>") or s[i + 1:i + 2] == ">":
                cur.append(c)
                i += 1
                continue
            sep, step = "&", 1
        elif c in "()":
            cut(c, depth)
            prev = c
            depth += 1 if c == "(" else -1
            i += 1
            continue
        else:
            cur.append(c)
            i += 1
            continue
        cut(sep, depth)
        prev = sep
        i += step
    cut("", depth)
    return segs


def words(seg):
    # 先頭の VAR=value とリダイレクト（2>&1・> f など。cd の引数に数えない）を外した語
    try:
        raw = shlex.split(seg)
    except ValueError:
        return []
    w, skip = [], False
    for t in raw:
        if skip:
            skip = False
            continue
        m = REDIR.fullmatch(t)
        if m:
            skip = m.group(3) == ""
            continue
        w.append(t)
    while w and (w[0] in PREFIX or ASSIGN.match(w[0])):
        w.pop(0)
    return w


def lead_assigns(seg):
    # セグメントの先頭の VAR=value（--gate が GH_REPO と抜け道の代入を読む）
    try:
        raw = shlex.split(seg)
    except ValueError:
        return {}
    out = {}
    for t in raw:
        if t in PREFIX:
            continue
        if not ASSIGN.match(t):
            break
        k, v = t.split("=", 1)
        out[k] = v
    return out


def resolve(args, here):
    # cd の行き先。読めなければ None（変数・置換・glob・-・~user・引数なし・引数が 2 つ以上）
    while args and args[0] in ("-L", "-P", "--"):
        args = args[1:]
    if len(args) != 1:
        return None
    a = args[0]
    if a == "-" or any(ch in a for ch in "$`*?["):
        return None
    if a == "~" or a.startswith("~/"):
        home = os.environ.get("HOME", "")
        if not home:
            return None
        a = home + a[1:]
    elif a.startswith("~"):
        return None
    return os.path.normpath(os.path.join(here, a))


def scan(s, here, allow_cd):
    """戻り値: (候補の並び, cd があったか, 置換の中身の並び)。読めない cd の後の create・stack は出さない。
    ready は場所を空（""）にして出す（gate では拾わないと通すことになる。-R・URL で repo が決まれば照合する）"""
    # 引用無しの heredoc の本文の中の置換は読まない（拾わない形）
    _, body, subs, unquoted_bodies = walk(s)
    out, saw_cd = [], False
    for seg, depth, prev, nxt in split(body):
        w = words(seg)
        if not w:
            continue
        if w[0] in ("pushd", "popd"):
            saw_cd = True
            here = None
            continue
        if w[0] == "cd":
            saw_cd = True
            piped = "|" in (prev, nxt) or "&" in (prev, nxt)
            if here is not None:
                here = resolve(w[1:], here) if allow_cd and depth == 0 and not piped else None
            continue
        kind = KINDS.get(tuple(w[:3]))
        if here is None and kind != "ready":
            continue
        if kind == "ready":
            a = lead_assigns(seg)
            out.append((kind, here or "", json.dumps({"args": w[3:], "skip": a.get("PR_LOCAL_CHECKS_READY_GATE") == "skip",
                                                "gh_repo": a.get("GH_REPO", "")})))
        elif kind:
            out.append((kind, here, None))
    return out, saw_cd, subs


def find(s, here):
    out, saw_cd, subs = scan(s, here, True)
    # 置換の位置を持たないので、cd のあるコマンドでは置換の中の場所を読まない（ready だけ場所を空にして拾う）
    stack = [(x, saw_cd) for x in subs]
    while stack:
        sub, lost = stack.pop(0)
        got, sub_cd, more = scan(sub, None if lost else here, False)
        out.extend(got)
        stack.extend((x, lost or sub_cd) for x in more)
    return out


for kind, where, extra in find(os.environ.get("PRLC_CMD", ""), os.environ.get("PRLC_CWD", "")):
    # 出力の区切り（タブ・改行）を含む場所は出さない（拾わない側に倒す）。ready は 3 つ目の欄に JSON（区切りを含まない）
    if "\t" not in where and "\n" not in where:
        print(kind + "\t" + where + ("\t" + extra if extra else ""))
PY

# ============================================================
# Ready の前の照合（--gate。PreToolUse・matcher Bash）
# ============================================================
# gh pr ready を見つけたら、PR の今の head に verified_head の記録（verify_checked を満たした回）があるかを見る。
# あれば通す（作成時から head が変わっていなければ何も流さない）。無ければ deny し、--pre-ready を流す手順を理由に書く。
# 検査そのものはここで流さない（最長 10 分セッションを固めるため。--pre-ready はロックの中で 1 組）。
# 設定のある repo で PR を確かめられない（gh の失敗・期限切れ）ときは止める。repo が決まらないとき（gh も決められない）・
# 設定の無い repo・--undo・止めているとき（disabled）は通す。判定は $GATE_JSONL に 1 行残す（設定のある repo だけ）

# repo の指定（[HOST/]OWNER/REPO・https://HOST/OWNER/REPO）を小文字の owner/repo にする。github.com 以外は空
norm_repo() {  # $1=値
    local v n
    # host の大文字小文字（GitHub.com など）で判定が割れないよう、先に全体を小文字にする
    v="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    v="${v#https://}"
    v="${v#http://}"
    v="${v%/}"
    v="${v%.git}"
    n="$(printf '%s' "$v" | awk -F/ '{ print NF }')"
    case "$n" in
        2) ;;
        3) case "$v" in github.com/*) v="${v#*/}" ;; *) return 0 ;; esac ;;
        *) return 0 ;;
    esac
    case "$v" in */*) printf '%s' "$v" ;; esac
}

# python3 が使えないときの候補: 最初の行・最初のセグメントだけを見る（先頭の VAR=value を読み、残りを空白で分ける）
gate_fallback_candidates() {  # $1=command $2=場所
    local first gh_repo="" skip=false
    first="$(printf '%s\n' "$1" | head -1 | sed -E 's/(\&\&|\|\||;|\|).*$//')"
    set -f
    # shellcheck disable=SC2086
    set -- $first
    set +f
    while [ $# -gt 0 ]; do
        case "$1" in
            GH_REPO=*) gh_repo="${1#GH_REPO=}"; shift ;;
            PR_LOCAL_CHECKS_READY_GATE=skip) skip=true; shift ;;
            [A-Za-z_]*=*) shift ;;
            *) break ;;
        esac
    done
    [ "${1:-} ${2:-} ${3:-}" = "gh pr ready" ] || return 0
    shift 3
    # 引用は外すだけ（引用の中の空白は扱わない。PR の番号・URL・owner/repo は空白を含まない）
    local a
    local -a plain=()
    for a in "$@"; do plain+=("$(printf '%s' "$a" | tr -d "\"'")"); done
    set -- ${plain[@]+"${plain[@]}"}
    # 引数は 1 行の中から取ったので改行を含まない。--args だと -R などを jq 自身のオプションと読む
    printf 'ready\t%s\t%s\n' "$G_WHERE_FALLBACK" \
        "$({ [ $# -gt 0 ] && printf '%s\n' "$@"; } | jq -R . | jq -cs --arg g "$gh_repo" --argjson s "$skip" '{args: ., skip: $s, gh_repo: $g}')"
}

# hook の時間切れは操作を止めない（non-blocking）ので、判定を返す前に持ち時間をログのロック待ちで使い切らない
gate_left() { echo $((GATE_INNER_DEADLINE - ($(date +%s) - GATE_STARTED))); }
gate_log() {  # $1=slug（空は null）$2=pr $3=head $4=decision $5=run_id $6=detail
    local w
    w="$(gate_left)"
    [ "$w" -gt 10 ] && w=10
    [ "$w" -lt 0 ] && w=0
    append_jsonl "$(jq -cn --arg at "$(iso "$(date +%s)")" --arg r "$1" --arg p "$2" --arg h "$3" --arg d "$4" --arg id "$5" --arg dt "$6" \
        '{schema:1,at:$at,repo:(if $r == "" then null else $r end),pr:(if $p == "" then null else ($p | tonumber? // null) end),head:(if $h == "" then null else $h end),
          decision:$d,run_id:(if $id == "" then null else $id end),detail:(if $dt == "" then null else $dt end)}')" "$GATE_JSONL" "$w" || true
}

# PR のブランチを checkout している worktree（場所の repo の worktree の中から）。無ければ空
gate_worktree_of() {  # $1=場所 $2=ブランチ名
    git -C "$1" worktree list --porcelain 2>/dev/null |
        awk -v b="branch refs/heads/$2" '/^worktree / { w = substr($0, 10) } $0 == b { print w; exit }'
}

gate_deny() {  # $1=理由
    jq -n --arg r "$1" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
}

gate_command_of() {  # $1=入力の JSON。壊れていれば exit 2
    if ! printf '%s' "$1" | jq -r 'if type == "object" and ((.tool_input | type) | . == "object" or . == "null")
            then (.tool_input.command // "") else error("malformed") end' 2>/dev/null; then
        echo "$(basename "$0") --gate: malformed input JSON" >&2
        exit 2
    fi
}

# hook の時間切れは操作を止めない（non-blocking）。中断できない処理（python・grep・jq・git）が長引いても判定を返すため、
# 本体を子（--gate-inner）で走らせ、親が期限で子のプロセスグループごと打ち切って deny を返す
gate_main() {
    local input cmd started tmpd cpid waited=0 rc
    started=$(date +%s)
    input="$(cat)"
    cmd="$(gate_command_of "$input")" || exit 2
    # 全 Bash で走るので、ready を含まないコマンドは子を起こさずに抜ける
    case "$cmd" in *ready*) ;; *) exit 0 ;; esac
    [ -e "$STATE_DIR/disabled" ] && exit 0
    tmpd="$(mktemp -d "${TMPDIR:-/tmp}/pr-ready-gate.XXXXXX")" || {
        gate_deny "[pr-local-checks] 一時ディレクトリを作れず、Ready の前の検査の記録を照合できないので止めました。TMPDIR を確かめてから gh pr ready を打ち直す"
        exit 0
    }
    trap 'rm -rf "$tmpd"' EXIT
    printf '%s' "$input" >"$tmpd/in"
    set -m
    PRLC_GATE_STARTED="$started" "$BASH" "$SELF" --gate-inner "$tmpd/in" </dev/null >"$tmpd/out" 2>"$tmpd/err" &
    cpid=$!
    set +m
    while kill -0 "$cpid" 2>/dev/null; do
        if [ "$waited" -ge "$((GATE_DEADLINE * 10))" ]; then
            kill -TERM -- "-$cpid" 2>/dev/null || kill -TERM "$cpid" 2>/dev/null
            sleep 1
            kill -KILL -- "-$cpid" 2>/dev/null || kill -KILL "$cpid" 2>/dev/null
            wait "$cpid" 2>/dev/null
            # ログは書かない（ロックで待つと期限の内に返せない）
            gate_deny "[pr-local-checks] 期限（${GATE_DEADLINE} 秒）内に Ready の前の検査の記録を照合できなかったので止めました。少し待って gh pr ready を打ち直す。続くなら gh auth status と回線・ログのロックを確かめる"
            exit 0
        fi
        sleep 0.2
        waited=$((waited + 2))
    done
    wait "$cpid"
    rc=$?
    cat "$tmpd/out"
    cat "$tmpd/err" >&2
    exit "$rc"
}

gate_inner() {  # $1=入力のファイル
    local input cmd cwd tid wd cands line kind where extra parsed sel repo undo gh_repo skip slug url_pr conf top explicit
    local left t view rc num h hname draft st url vslug match why deny_msg="" wt run first line1 rest
    # 子の gh は同じグループに残す（親の打ち切りで一緒に止まる。コマンド置換は捕まえたシグナルの trap を既定に戻すので trap では道連れにできない）
    WD_SAME_GROUP=1
    GATE_STARTED="${PRLC_GATE_STARTED:-$(date +%s)}"
    input="$(cat "$1")"
    cmd="$(gate_command_of "$input")" || exit 2
    # Codex の exec_command は workdir を持つ（入力に届けばそれを起点にする）。turn_id があれば Codex
    IFS=$'\037' read -r tid wd cwd <<EOF
$(printf '%s' "$input" | jq -r '[(.turn_id // "" | tostring), (.tool_input.workdir // ""), (.cwd // "")] | join("\u001f")')
EOF
    [ -n "$wd" ] && cwd="$wd"
    [ -n "$cwd" ] || cwd="$PWD"
    if ! cands="$(PRLC_CMD="$cmd" PRLC_CWD="$cwd" "$PYTHON" -c "$FIND_TRIGGER" 2>/dev/null)"; then
        G_WHERE_FALLBACK="$cwd"
        cands="$(gate_fallback_candidates "$cmd")"
        # 最初のセグメントの外の gh pr ready は読めない。読まずに通すと黙って開くので止める（jq が無いときと同じ扱い）。
        # 後ろにあれば先頭の候補も照合しない（一部だけ通さない）
        line1="$(printf '%s\n' "$cmd" | head -1)"
        first="$(printf '%s\n' "$line1" | sed -E 's/(\&\&|\|\||;|\|).*$//')"
        rest="${line1:${#first}}
$(printf '%s\n' "$cmd" | tail -n +2)"
        if has_pr_ready "$rest" || { [ -z "$cands" ] && has_pr_ready "$cmd"; }; then
            gate_deny "[pr-local-checks] python3（${PYTHON}）が使えず、gh pr ready を含むコマンドを読めないので止めました。gh pr ready を単独の Bash 呼び出しで打ち直す（最初のセグメントなら読める）。python3 を直すのが先"
            exit 0
        fi
    fi
    while IFS= read -r line; do
        kind="${line%%"$TAB"*}"
        [ "$kind" = ready ] || continue
        # 期限を過ぎたら残りの候補は読まずに止める
        if [ "$(gate_left)" -le 0 ]; then
            [ -z "$deny_msg" ] && deny_msg="[pr-local-checks] 期限（${GATE_DEADLINE} 秒）内に Ready の前の検査の記録を照合できなかったので止めました。少し待って gh pr ready を打ち直す。続くなら gh auth status と回線・ログのロックを確かめる"
            break
        fi
        where="${line#*"$TAB"}"
        extra="${where#*"$TAB"}"
        where="${where%%"$TAB"*}"
        # 引数の読み: 最初の非オプションがセレクタ（番号・URL・ブランチ）。-R/--repo の値・--undo
        parsed="$(printf '%s' "$extra" | jq -r '
            .args as $a
            | reduce range(0; $a | length) as $i ({sel: null, repo: null, undo: false, skip_next: false};
                if .skip_next then .skip_next = false
                else $a[$i] as $t
                | if $t == "--undo" or $t == "--help" or $t == "-h" then .undo = true
                  elif $t == "-R" or $t == "--repo" then (.repo = $a[$i + 1]) | (.skip_next = true)
                  elif ($t | startswith("--repo=")) then .repo = ($t | sub("^--repo="; ""))
                  elif ($t | startswith("-R")) then .repo = ($t | .[2:])
                  elif ($t | startswith("-")) then .
                  elif .sel == null then .sel = $t
                  else . end
                end)
            | [(.sel // ""), (.repo // ""), (if .undo then "1" else "" end)] | join("\u001f")' 2>/dev/null)" || parsed=""
        gh_repo="$(printf '%s' "$extra" | jq -r '.gh_repo // ""' 2>/dev/null)"
        skip="$(printf '%s' "$extra" | jq -r '.skip // false' 2>/dev/null)"
        IFS=$'\037' read -r sel repo undo <<EOF
$parsed
EOF
        [ -n "$undo" ] && continue  # --undo・--help は Ready にしない
        url_pr=""
        case "$sel" in
            https://github.com/*/pull/*)
                url_pr="$(printf '%s' "$sel" | sed -E 's#^https://github\.com/[^/]+/[^/]+/pull/([0-9]+).*#\1#')"
                ;;
        esac
        # Codex は workdir を hook に渡さず cwd はターンの作業ディレクトリなので、暗黙の PR は別の worktree のものを照合しうる。
        # 黙って通さず明示（URL、または -R・先頭の GH_REPO= と番号）を求める。環境の GH_REPO は exec のシェルと同じとは限らないので数えない
        if [ -n "$tid" ] && [ -z "$wd" ]; then
            explicit=""
            if [ -n "$url_pr" ]; then
                explicit=1
            elif [ -n "$sel" ] && { [ -n "$repo" ] || [ -n "$gh_repo" ]; }; then
                explicit=1
            fi
            if [ -z "$explicit" ]; then
                gate_log "" "$sel" "" deny-implicit "" "Codex の入力に workdir が無い・PR の URL も repo の明示と番号も無い"
                [ -z "$deny_msg" ] && deny_msg="[pr-local-checks] Codex では gh pr ready を打った場所（workdir）が hook に届かないので、どの PR を Ready にするかを確かめられず止めました。PR の URL（gh pr ready https://github.com/<owner>/<repo>/pull/<番号>）か、番号と -R（gh pr ready <番号> -R <owner>/<repo>）で打ち直す"
                continue
            fi
        fi
        # -R だけ（セレクタ無し）は gh 自身が引数のエラーで拒否する
        [ -n "$repo" ] && [ -z "$sel" ] && continue
        # 設定があるか（gh を呼ぶか）を決めるための推定。URL のセレクタは -R より優先（gh の Find）。
        # 暗黙の repo は gh が set-default・fork の親で決めるので、照合は gh pr view の url の repo を正とする
        slug=""
        if [ -n "$url_pr" ]; then
            slug="$(norm_repo "$(printf '%s' "$sel" | sed -E 's#/pull/.*$##')")"
        elif [ -n "$repo" ]; then
            slug="$(norm_repo "$repo")"
        elif [ -n "$gh_repo" ]; then
            slug="$(norm_repo "$gh_repo")"
        elif [ -n "${GH_REPO:-}" ]; then
            slug="$(norm_repo "$GH_REPO")"
        elif [ -n "$where" ] && top="$(git -C "$where" rev-parse --show-toplevel 2>/dev/null)"; then
            slug="$(origin_slug "$top")" || slug=""
        fi
        [ -n "$slug" ] || continue
        conf="$(conf_path "$slug")"
        [ -f "$conf" ] || continue
        if [ "$skip" = true ]; then
            gate_log "$slug" "${url_pr:-$sel}" "" allow-skip "" "PR_LOCAL_CHECKS_READY_GATE=skip"
            continue
        fi
        C_READY_ON_PASS=0 CONF_ERR=""
        read_conf "$conf" >/dev/null 2>&1 || C_READY_ON_PASS=0
        left="$(gate_left)"
        if [ "$left" -le 0 ]; then
            view="" rc=124
        else
            t="$GH_TIMEOUT"
            [ "$left" -lt "$t" ] && t="$left"
            # gh に渡すのは入力にあったものだけ（推定した repo を足すと gh の set-default・fork の親での解決を上書きする）
            local -a ghargs=(pr view)
            [ -n "$sel" ] && ghargs+=("$sel")
            [ -n "$repo" ] && ghargs+=(-R "$repo")
            ghargs+=(--json number,headRefOid,headRefName,isDraft,state,url)
            view="$(cd "${where:-/}" 2>/dev/null || cd /; GH_REPO="${gh_repo:-${GH_REPO:-}}" with_deadline "$t" gh "${ghargs[@]}" 2>/dev/null)"
            rc=$?
        fi
        num="$(printf '%s' "$view" | jq -r '.number // empty' 2>/dev/null)"
        h="$(printf '%s' "$view" | jq -r '.headRefOid // empty' 2>/dev/null)"
        hname="$(printf '%s' "$view" | jq -r '.headRefName // empty' 2>/dev/null)"
        draft="$(printf '%s' "$view" | jq -r '.isDraft' 2>/dev/null)"
        st="$(printf '%s' "$view" | jq -r '.state // empty' 2>/dev/null)"
        url="$(printf '%s' "$view" | jq -r '.url // empty' 2>/dev/null)"
        vslug=""
        case "$url" in */pull/*) vslug="$(norm_repo "${url%%/pull/*}")" ;; esac
        if [ "$rc" -ne 0 ] || ! is_uint "$num" || [ -z "$h" ] || [ -z "$vslug" ] || { [ "$draft" != true ] && [ "$draft" != false ]; }; then
            why="PR（${sel:-checkout 中のブランチ}・${slug}）の状態を確かめられない（gh pr view の rc=${rc}$([ "$rc" = 124 ] && echo '・期限切れ')）"
            gate_log "$slug" "${url_pr:-$sel}" "" deny-error "" "$why"
            [ -z "$deny_msg" ] && deny_msg="[pr-local-checks] ${why}。Ready の前の検査の記録を照合できないので止めました。少し待って gh pr ready を打ち直す。続くなら gh auth status と回線を確かめる"
            continue
        fi
        if [ "$vslug" != "$slug" ]; then
            if [ ! -f "$(conf_path "$vslug")" ]; then
                gate_log "$vslug" "$num" "$h" allow-other-repo "" "推定した ${slug} ではなく gh が ${vslug} に解決した（設定なし）"
                continue
            fi
            slug="$vslug"
            conf="$(conf_path "$slug")"
            C_READY_ON_PASS=0 CONF_ERR=""
            read_conf "$conf" >/dev/null 2>&1 || C_READY_ON_PASS=0
        fi
        if [ "$draft" = false ] || [ "$st" != OPEN ]; then
            gate_log "$slug" "$num" "$h" allow-not-draft "" "isDraft=${draft} state=${st}"
            continue
        fi
        # 今の head の verified の記録（head の sha で絞ってから jq。壊れた行は飛ばす）
        match="$(grep -F "\"verified_head\":\"$h\"" "$JSONL" 2>/dev/null |
            jq -rR --arg s "$slug" --argjson p "$num" 'fromjson? | select(.event == "end" and .repo == $s and .pr == $p) | .run_id' 2>/dev/null | tail -1)"
        if [ -n "$match" ]; then
            gate_log "$slug" "$num" "$h" allow-verified "$match" ""
            continue
        fi
        why="$(grep -E "\"pr\":${num}[,}]" "$JSONL" 2>/dev/null |
            jq -rR --arg s "$slug" --argjson p "$num" --arg h "$h" 'fromjson? | select(.event == "end" and .repo == $s and .pr == $p)
                | if .checked_head == $h then "same" else "other" end' 2>/dev/null | sort -u | tr '\n' ' ')"
        case "$why" in
            *same*) why="今の head で流した回はあるが、Ready の条件を満たさない回だけ（範囲の未コミットの変更・検査中の変化・片方の検査が無い・passed でない）" ;;
            *other*) why="古い head の記録だけ（作成時の後にコミットが積まれている）" ;;
            *) why="この PR の検査の記録がありません" ;;
        esac
        gate_log "$slug" "$num" "$h" deny-unverified "" "$why"
        if [ -z "$deny_msg" ]; then
            # --pre-ready は worktree の origin で記録のキーを決めるので、origin が照合した repo の worktree だけを名指しする
            wt=""
            [ -d "$where" ] && [ -n "$hname" ] && wt="$(gate_worktree_of "$where" "$hname")"
            if [ -n "$wt" ] && [ "$(origin_slug "$wt" 2>/dev/null)" = "$slug" ]; then
                run="'${SELF}' --pre-ready --pr ${num} '${wt}' を 1 回流す"
            else
                run="origin が ${slug} で、PR のブランチ（${hname}）を checkout した worktree で '${SELF}' --pre-ready --pr ${num} <その worktree> を 1 回流す"
            fi
            if [ "${C_READY_ON_PASS:-0}" = 1 ]; then
                next="passed なら hook が Ready にする（gh pr ready を打ち直さない）"
            else
                next="passed（exit 0）なら gh pr ready を打ち直す"
            fi
            [ -n "${CONF_ERR:-}" ] && next="${next}。ただし設定 ${conf} に誤りがあり、直すまで --pre-ready は config-error で通らない: ${CONF_ERR}"
            deny_msg="[pr-local-checks] PR #${num}（${slug}）の今の head（$(printf '%s' "$h" | cut -c1-8)）で型検査と起動スモークが通った記録がないので、Ready にする前に止めました: ${why}。
次にすること: push 済みであることを確かめ、${run}（Claude Code は Bash の run_in_background で。Codex はそのまま。同じロックで順番待ちする）。${next}。typecheck を直接・並べて流さない。
急ぎで検査を飛ばすときは、オーナーに確かめたうえで PR_LOCAL_CHECKS_READY_GATE=skip gh pr ready … と打つ（記録に残る）"
        fi
    done <<EOF
$cands
EOF
    [ -n "$deny_msg" ] && gate_deny "$deny_msg"
    exit 0
}

if [ "${1:-}" = "--gate" ]; then
    TAB="$(printf '\t')"
    gate_main
fi
if [ "${1:-}" = "--gate-inner" ]; then
    TAB="$(printf '\t')"
    gate_inner "${2:-}"
fi

INPUT="$(cat)"
# 入力の検査と command の取り出しを 1 回の jq で行う（全 Bash で走るので、大きい stdout を何度も読まない）
if ! COMMAND="$(printf '%s' "$INPUT" | jq -r 'if type == "object" and ((.tool_input | type) | . == "object" or . == "null")
        then (.tool_input.command // "") else error("malformed") end' 2>/dev/null)"; then
    echo "$(basename "$0"): malformed input JSON" >&2
    exit 2
fi
# 全 Bash で走るので、gh を含まないコマンドは外部コマンドを起こさずに抜ける
case "$COMMAND" in *gh*) ;; *) exit 0 ;; esac
TURN_ID="$(printf '%s' "$INPUT" | jq -r '.turn_id // ""')"
[ -n "$TURN_ID" ] && exit 0

# python3 が使えないときの判定: 最初の行・最初のセグメントの、先頭の VAR=value を外した語だけを見る
first_segment_trigger() {  # $1=command。create / stack / 空 を出す
    local first
    first="$(printf '%s\n' "$1" | head -1 | sed -E 's/(\&\&|\|\||;|\|).*$//')"
    set -f
    # shellcheck disable=SC2086
    set -- $first
    set +f
    while [ $# -gt 0 ]; do
        case "$1" in [A-Za-z_]*=*) shift ;; *) break ;; esac
    done
    case "${1:-} ${2:-} ${3:-}" in
        "gh pr create") echo create ;;
        "gh stack submit") echo stack ;;
    esac
}

# URL の無い Bash では python を起こさない（安い判定を先に置く）
STDOUT="$(printf '%s' "$INPUT" | jq -r '.tool_response.stdout // ""')"
URL_SLUGS="$(printf '%s\n' "$STDOUT" | grep -oE 'https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+' |
    sed -E 's#https://github\.com/([^/]+/[^/]+)/pull/.*#\1#' | tr '[:upper:]' '[:lower:]')"
[ -z "$URL_SLUGS" ] && exit 0

CWD="$(printf '%s' "$INPUT" | jq -r '.cwd // ""')"
[ -n "$CWD" ] || exit 0

TAB="$(printf '\t')"
CANDS="$(PRLC_CMD="$COMMAND" PRLC_CWD="$CWD" "$PYTHON" -c "$FIND_TRIGGER" 2>/dev/null)"
rc=$?
if [ "$rc" -ne 0 ]; then
    CANDS="$(first_segment_trigger "$COMMAND")"
    [ -n "$CANDS" ] && CANDS="${CANDS}${TAB}${CWD}"
fi

# 候補を順に、gh を打った場所の worktree の origin と URL で照合し、最初に合ったものを採る
TRIGGER="" TOP="" SLUG=""
while IFS= read -r line; do
    kind="${line%%"$TAB"*}"
    where="${line#*"$TAB"}"
    [ "$where" != "$line" ] || continue
    case "$kind" in create | stack) ;; *) continue ;; esac
    case "$where" in /*) ;; *) continue ;; esac
    top="$(git -C "$where" rev-parse --show-toplevel 2>/dev/null)" || continue
    slug="$(origin_slug "$top")" || continue
    case "
$URL_SLUGS
" in *"
$slug
"*) TRIGGER="$kind" TOP="$top" SLUG="$slug"; break ;; esac
done <<EOF
$CANDS
EOF
[ -z "$TRIGGER" ] && exit 0
# 作った PR の番号（Ready の対象を、この回に作った PR に結び付ける。--head に別のブランチを渡すと checkout 中のブランチの PR と違いうる）
URL_PRS="$(printf '%s\n' "$STDOUT" | grep -oE 'https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+' |
    sed -E 's#https://github\.com/([^/]+/[^/]+)/pull/([0-9]+)#\1 \2#' | awk -v s="$SLUG" 'tolower($1) == s { print $2 }')"
[ -e "$STATE_DIR/disabled" ] && exit 0
[ -f "$(conf_path "$SLUG")" ] || exit 0

trap on_signal TERM HUP INT
run_checks "$TRIGGER" "$TOP" "$SLUG"
# 成功は起こさない。ただし記録を書けなかった回は、計測が黙って欠けるので成功でも知らせる。
# passed でも Ready にできなかった回（ready が off・off-stack・done・already 以外）は人の番なので起こす
if [ "$OUTCOME" = passed ] && [ -z "${JSONL_FAILED:-}" ] && [ -n "$READY_OK" ]; then
    exit 0
fi
printf '%s\n' "$MSG" >&2
exit 2
