#!/bin/bash
#
# hook-precompact-keep.sh
# -----------------------
# PreCompact hook（手動の /compact と自動の圧縮の両方）。stdout は要約の指示になるので、要約の先頭に
# 「## 圧縮で残す項目」の節を置き、オーナーの決定・禁止・未決・今の状態ファイルのパスと現在地・次の一手を
# 書かせる。状態ファイルの書式の正典は shared/skills/brief/reference/state-file.md。
#
# 設計上の制約:
# - 内部で何が失敗しても常に exit 0 で指示を出す。exit 2 と decision:block は出さない（自動の圧縮を止めると、
#   窓が溢れたまま作業が止まる）
# - 状態ファイルのパスの解決は hook-compact-state.sh と同じ関数を複製して持つ（共通ファイルを source すると、
#   source の失敗で黙って何も出さなくなる）。一致は test-compact-hooks.sh が見る
# - Codex には写さない（Codex の PreCompact は plain stdout を捨てる。setup.sh・verify-skills.sh の claudeonly）
#
# 使い方: settings.json の PreCompact hook から起動される

set -uo pipefail

NAME="hook-precompact-keep.sh"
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
state_path="（解決できない）"
if cwd="$(json_field "$input" cwd)" && [ -n "$cwd" ]; then
    if p="$(resolve_state_path "$cwd")"; then
        state_path="$p"
    else
        log_line "error=resolve"
    fi
else
    log_line "error=input"
fi

# 指示は printf で出す（bash 3.2 のヒアドキュメントは一時ファイルを使い、作れないと黙って空になる）
if ! printf '%s\n' \
    '要約の先頭に「## 圧縮で残す項目」の節を置き、次の 5 つを書く。会話に無い項目は「無し」と書き、推測で埋めない。' \
    '' \
    '## 圧縮で残す項目' \
    '1. オーナーの決定: 原文のまま引用し、日時と出どころ（誰から・どのメッセージか）を付ける。言い換えない' \
    '2. 禁止: 指示書・オーナーが禁じたことを原文で' \
    '3. 未決: 何が決まっていないか・誰の答え待ちか' \
    '4. 今の状態ファイルのパス（'"$state_path"'）と現在地: 今の工程・ブランチ・最後に済んだこと' \
    '5. 次の一手: 再開したら最初にすること' \
    '' \
    'この節は要約の他の部分より優先し、短くするときも削らない。圧縮の後には状態ファイルが読み直されるので、要約と状態ファイルが食い違うときは新しい方を書く。'; then
    log_line "error=output"
fi
exit 0
