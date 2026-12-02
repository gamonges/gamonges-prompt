#!/usr/bin/env bash
# PreToolUse hook: Kaka の worker を、worker-spec.py が作っていない指示書（手書き）や、段 P を通っていない PR の後の
# 指示書で起こそうとしたら deny し、正しい手順（回すコマンド）を理由に出す
# 公式: https://code.claude.com/docs/en/hooks
# matcher: "Bash" 限定で settings.json から登録
#
# 背景: worker の手順（worker-spec.py の context・spec・gate・verify-spec。手順書は brief/reference/worker-launch.md）が
#   注意書きのままで守られず、手書きの指示書での起動と、段 P を飛ばした PR の後の工程が起きた。
#
# 判定:
#   - 対象は `orchestration worker-start` の `--spec-file` だけ。インラインの `--spec`（series-run・短い依頼）と
#     `--task`・`--retry-of` は見ない
#   - 語の分割は shlex。引用の中の語は 1 語になるので、インラインの依頼の本文や検索の引数の中の `--spec-file` は当たらない。
#     コマンド置換（`$(…)`・バッククォート）の中は、引用の中でも読み直す。コマンド名と場所（cd の後か）は見ない
#   - 指示書の判定は `worker-spec.py launch-check`（印の行・段 P の依頼文の形・起動先の worktree・PR の後なら段 P の PASS）
#   - `--spec-file` は絶対パス（`~`・`$HOME` の前置きは展開する）だけを受ける。相対パスは cd の後に別の場所で解決されうる。
#     `-`（標準入力）は中身を読めないので止める
#   - `--worktree` は `path:<絶対パス>` だけを起動先として渡す。ほかのセレクタ・無しは「path: で渡されていない」
# fail-closed: worker-spec.py が無い・python3 が落ちた・解析できない引用は deny（足切りで worker-start と --spec-file を
#   含むコマンドだけが来るので、開くと検査が黙って消える方が高くつく）。
# 既知の抜け道: インラインの `--spec "$(cat 指示書)"`・Bash 以外からの起動・印の行の写し。判断の記録は README の
#   「worker の起動の検査」。

set -uo pipefail

INPUT=$(cat)
if ! echo "$INPUT" | jq -e 'type == "object" and ((.tool_input | type) | . == "object" or . == "null")' >/dev/null 2>&1; then
    echo "$(basename "$0"): malformed input JSON" >&2
    exit 2
fi
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // "" | strings')
# 足切り（全 Bash で走るので、python を起動しない）
[[ "$COMMAND" == *worker-start* && "$COMMAND" == *--spec-file* ]] || exit 0

deny() {
    jq -n --arg r "$1" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
    exit 0
}

SELF_DIR="$(cd "$(dirname "$0")" && pwd -P)"
CLI="$SELF_DIR/worker-spec.py"
if [[ ! -f "$CLI" ]]; then
    deny "worker-start の指示書を検査できない: $CLI が無い。./setup.sh install が要る（scripts は実体コピーで、install するまで入らない）"
fi

# プログラムはコマンド置換の外で読む（bash 3.2 は $(...) の中のヒアドキュメントにあるバッククォートで構文エラーになる）
read -r -d '' PROG <<'PY' || true
import os, shlex, subprocess, sys

CMD = os.environ["CMD"]
CLI = os.environ["CLI"]
HOME = os.path.expanduser("~")
# worker-start --help の値を取るオプション（次の語は値として飛ばす）
VALUED = {"--task", "--spec", "--spec-file", "--on", "--worktree", "--task-title", "--deps", "--parent", "--model",
          "--effort", "--name", "--repo", "--base-branch", "--display-name", "--comment", "--setup", "--retry-of",
          "--timeout-ms", "--run", "--from", "--retry-request", "--item", "--for", "--agent", "--terminal",
          "--pairing-code", "--environment"}
CONTROL = {";", "&&", "||", "|", "&", "(", ")", "\n", ";;", "|&", "<", ">", "<<", ">>", "<<<", "<&", ">&"}


class Unparsable(Exception):
    pass


def words(text):
    lex = shlex.shlex(text, posix=True, punctuation_chars="();<>|&\n")
    lex.whitespace = " \t\r"
    lex.whitespace_split = True
    lex.commenters = ""
    try:
        return list(lex)
    except ValueError as e:
        raise Unparsable(str(e))


def substitutions(word):
    """語の中のコマンド置換の中身（$(…) とバッククォート）。引用の中でも実行されるので読み直す"""
    out = []
    i = 0
    while i < len(word):
        if word.startswith("$(", i):
            depth, j = 0, i + 1
            while j < len(word):
                if word[j] == "(":
                    depth += 1
                elif word[j] == ")":
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            out.append(word[i + 2:j])
            i = j + 1
        elif word[i] == "`":
            j = word.find("`", i + 1)
            if j < 0:
                break
            out.append(word[i + 1:j])
            i = j + 1
        else:
            i += 1
    return out


def launches(text, depth=0):
    """[(spec-file の値のリスト, worktree の値)] を起動ごとに返す"""
    if depth > 5:
        raise Unparsable("コマンド置換の入れ子が深い")
    ws = words(text)
    found = []
    for w in ws:
        if "$(" in w or "`" in w:
            for inner in substitutions(w):
                found += launches(inner, depth + 1)
    i = 0
    while i < len(ws):
        if ws[i] == "worker-start" and i > 0 and ws[i - 1] == "orchestration":
            specs, wt = [], None
            j = i + 1
            while j < len(ws) and ws[j] not in CONTROL:
                w = ws[j]
                name, eq, val = w.partition("=")
                if w.startswith("--") and eq and name in VALUED:
                    opt, value = name, val
                elif w in VALUED:
                    opt, value = w, ws[j + 1] if j + 1 < len(ws) and ws[j + 1] not in CONTROL else ""
                    j += 1
                else:
                    opt, value = None, None
                if opt == "--spec-file":
                    specs.append(value)
                elif opt == "--worktree":
                    wt = value
                j += 1
            if specs:
                found.append((specs, wt))
            i = j
        i += 1
    return found


def expand(p):
    for pre in ("$HOME", "${HOME}"):
        if p == pre or p.startswith(pre + "/"):
            return HOME + p[len(pre):]
    if p == "~" or p.startswith("~/"):
        return HOME + p[1:]
    return p


def main():
    try:
        found = launches(CMD)
    except Unparsable as e:
        return "worker-start のコマンドを解析できない（{}）。引用を閉じて、指示書は CLI が出したコマンドのまま起こす".format(e)
    for specs, wt in found:
        where = "-"
        if wt is not None and wt.startswith("path:"):
            p = expand(wt[len("path:"):])
            where = p if os.path.isabs(p) else "-"
        for raw in specs:
            if raw in ("", "-"):
                return ("worker-start の --spec-file に標準入力（-）は使えない（中身を検査できない）。"
                        "指示書は worker-spec.py spec で書き、stdout の起動コマンドで起こす")
            path = expand(raw)
            if ("$" in path or "`" in path) and not os.path.exists(path):
                return "worker-start の --spec-file（{}）の展開を再現できない。指示書は絶対パスで渡す".format(raw)
            if not os.path.isabs(path):
                return ("worker-start の --spec-file（{}）は絶対パスで渡す（cd の後の相対パスは別の場所で解決されうる）。"
                        "worker-spec.py spec が出す起動コマンドのまま起こす".format(raw))
            p = subprocess.run([sys.executable, CLI, "launch-check", "--spec-file", path, "--launch-worktree", where],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
            if p.returncode != 0:
                detail = "\n".join(x for x in (p.stdout.strip(), p.stderr.strip()) if x)
                return "worker-start の指示書を止めた（{}。launch-check rc={}）:\n{}".format(path, p.returncode, detail)
    return ""


print(main(), end="")
PY

reason="$(CMD="$COMMAND" CLI="$CLI" python3 -c "$PROG" 2>&1)"
rc=$?
if [[ $rc -ne 0 ]]; then
    deny "worker-start の指示書を検査できない（python3 が rc=$rc で終わった: ${reason:0:300}）。検査が通るまで起動しない"
fi
[[ -n "$reason" ]] && deny "$reason"
exit 0
