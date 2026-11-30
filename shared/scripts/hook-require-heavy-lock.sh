#!/usr/bin/env bash
# PreToolUse hook: 重い処理（型検査・vitest・build・cdk の synth など）を、マシン全体のロック（heavy-lock.sh）の外で
# 流そうとしたら deny して、ロックで包んだコマンドを案内する
# 公式: https://code.claude.com/docs/en/hooks
# matcher: "Bash" 限定で settings.json から登録
#
# 背景: 重い処理が worktree・セッションをまたいで同時に走ると、メモリ不足で PC が落ちる。何が重いかは repo ごとに
#   違う（repo 側のロックを既に通るものもある）ので、repo の外の設定で決める（公開 repo に製品名を書かない）。
#
# 設定: ${HEAVY_LOCK_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gamonges-prompt/heavy-lock}/<owner>__<repo>.conf
#   origin の owner・repo を小文字にした名前。HEAVY=<語の並び>（複数行可。各語は glob）。
#   正規化したコマンドの語の先頭が、語ごとの glob で一致すれば重い処理とみなす。
#
# 判定（python3）:
#   - ヒアドキュメントの本文を除き、コマンド置換の中身も読む（walk() は hook-confirm-destructive-git.sh の複製）
#   - セグメントごとに実行する場所を追う（cd・pushd・popd・サブシェル。起点は tool_input.workdir、無ければ cwd）。
#     行き先が決まらない cd は元の場所を候補に残す
#   - ロックで包んだセグメントは素通し。ただし包めるのは重いコマンドそのものだけで、シェルの -c・eval・git・curl を
#     包む形は deny（シェルの中では & で 1 枠の中に 2 本並走できる。git・curl は他の hook が前置きを読めず素通しになる）
#   - 包んでいない bash -c '<文字列>' は中身も読む
# 自動で包まない（updatedInput）: Codex は permissionDecision: allow と updatedInput に未対応で、挙動が分かれる。
# python3 が落ちたときは素通し。重い処理の枠であって安全のガードではないので、全 Bash を止めるより開く側に倒す。
# 既知の制限: 変数で組んだコマンド名・xargs・スクリプトファイルの中身は見ない。Codex で workdir が入力に無いとき、
#   場所は turn の作業ディレクトリになる。
# 抜け道: セグメントの先頭に HEAVY_LOCK_SKIP=1（ユーザーが許したときだけ）。

set -uo pipefail

INPUT=$(cat)
# オブジェクトでない入力（配列・tool_input が false 等）も止める。jq -e . は通し、後続の jq が exit 5 で落ちて素通しする
if ! echo "$INPUT" | jq -e 'type == "object" and ((.tool_input | type) | . == "object" or . == "null")' >/dev/null 2>&1; then
    echo "$(basename "$0"): malformed input JSON" >&2
    exit 2
fi
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // "" | strings')
[[ -n "$COMMAND" ]] || exit 0

SELF_DIR="$(cd "$(dirname "$0")" && pwd -P)"
LOCK_SCRIPT="$SELF_DIR/heavy-lock.sh"
CONFIG_DIR="${HEAVY_LOCK_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gamonges-prompt/heavy-lock}"

# 足切り: 規則の先頭の語も heavy-lock.sh も文字列に無ければ、python を起動しない（全 Bash で走るため）。
# 正規化は語を外す・選ぶだけなので、一致する規則の先頭の語は必ず文字列のどこかにある。
# 先頭の語が glob の規則があるときは、文字列で探せないので足切りしない
needed=0
[[ "$COMMAND" == *heavy-lock.sh* ]] && needed=1
if [[ $needed -eq 0 && -d "$CONFIG_DIR" ]]; then
    for conf in "$CONFIG_DIR"/*__*.conf; do
        [[ -f "$conf" ]] || continue
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" == HEAVY=* ]] || continue
            read -r first _ <<<"${line#HEAVY=}"
            [[ -n "${first:-}" ]] || continue
            case "$first" in
                *[\*\?\[]*) needed=1 ;;
                *) [[ "$COMMAND" == *"$first"* ]] && needed=1 ;;
            esac
            [[ $needed -eq 1 ]] && break
        done <"$conf"
        [[ $needed -eq 1 ]] && break
    done
fi
[[ $needed -eq 1 ]] || exit 0

CWD=$(echo "$INPUT" | jq -r '.cwd // "" | strings')
WORKDIR=$(echo "$INPUT" | jq -r '.tool_input.workdir // "" | strings')
IS_CODEX=0
if echo "$INPUT" | jq -e 'has("turn_id")' >/dev/null 2>&1; then IS_CODEX=1; fi

# プログラムはコマンド置換の外で読む（bash 3.2 は $(...) の中のヒアドキュメントにあるバッククォートで構文エラーになり、
# hook が何も出さずに終わる）
read -r -d '' CLASSIFY <<'PY' || true
import fnmatch, glob, os, re, shlex, subprocess

CMD = os.environ["CMD"]
START = os.environ.get("WORKDIR") or os.environ.get("CWD") or ""
CONFIG_DIR = os.environ["CONFIG_DIR"]
SHELLS = {"bash", "sh", "zsh", "dash"}
WRAPPED_DENY = {"eval", "git", "curl"}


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


def walk(s, i=0, stop=False, dq=False):
    """hook-confirm-destructive-git.sh の walk() の複製。
    ヒアドキュメントの本文を除き、コマンド置換の中身を取り出す。
    戻り値: (読み終えた位置, 本文を除いた文字列, 置換の中身の並び, 引用無しのヒアドキュメントの本文の並び)"""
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
            subs.append(inner)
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
        if s.startswith("<<", i) and not s.startswith("<<<", i):
            j = i + 2
            dash = j < n and s[j] == "-"
            if dash:
                j += 1
            while j < n and s[j] in " \t":
                j += 1
            k = j
            while k < n and not s[k].isspace() and s[k] not in ";|&<>()":
                k += 1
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


def tokens(cmd):
    """区切り（; & | 改行）と括弧を 1 文字ずつの記号にした語の並び。リダイレクトの記号と対象の語は捨てる"""
    cmd = cmd.replace("\\\n", "").replace("\n", " ; ")
    cmd = re.sub(r"(?:(?<=[\s;&|()])|^)\d+(?=[<>])", "", cmd)
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    out, skip = [], False
    for t in lex:
        if skip:
            skip = False
        elif re.fullmatch(r"[<>&]*[<>][<>&]*", t):
            skip = True
        elif set(t) <= set(";&|()"):
            k = 0
            while k < len(t):
                if t[k] in "()":
                    out.append((t[k],))
                    k += 1
                else:
                    m = re.match(r"\|\||&&|[;&|]+", t[k:])
                    out.append(("sep", m.group(0)))
                    k += len(m.group(0))
        else:
            out.append(t)
    return out


ORIGIN = re.compile(r"[:/]([^/:]+)/([^/]+?)(?:\.git)?/?$")
_rules = {}


def rules_for(d):
    if d in _rules:
        return _rules[d]
    rules = []
    try:
        r = subprocess.run(["git", "-C", d, "remote", "get-url", "origin"], capture_output=True, text=True, timeout=5)
        m = ORIGIN.search(r.stdout.strip()) if r.returncode == 0 else None
    except (OSError, subprocess.SubprocessError):
        m = None
    if m:
        conf = os.path.join(CONFIG_DIR, f"{m.group(1).lower()}__{m.group(2).lower()}.conf")
        try:
            with open(conf, encoding="utf-8") as f:
                for line in f:
                    line = line.strip()
                    if line.startswith("HEAVY="):
                        words = line[len("HEAVY="):].split()
                        if words:
                            rules.append(words)
        except OSError:
            pass
    _rules[d] = rules
    return rules


ASSIGN = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")


def strip_front(w):
    """先頭の代入とラッパーを外す。戻り値: (残りの語, SKIP の印があったか)"""
    i, skip = 0, False
    while i < len(w):
        t = w[i]
        if ASSIGN.match(t):
            skip = skip or t == "HEAVY_LOCK_SKIP=1"
            i += 1
        elif t in ("time", "command", "nohup"):
            i += 1
        elif t == "env":
            i += 1
            while i < len(w) and (w[i].startswith("-") or ASSIGN.match(w[i])):
                i += 2 if w[i] in ("-u", "-C", "-S") else 1
        elif t == "nice":
            i += 1
            if i < len(w) and w[i] == "-n":
                i += 2
            elif i < len(w) and re.fullmatch(r"-\d+", w[i]):
                i += 1
        elif t == "timeout":
            i += 1
            while i < len(w) and w[i].startswith("-"):
                i += 2 if w[i] in ("-s", "-k", "--signal", "--kill-after") else 1
            i += 1
        else:
            break
    return w[i:], skip


def shell_script(args):
    # bash -c '<script>'（-lc などのまとめ書きを含む）の <script>。-c が無ければ None
    for idx, a in enumerate(args):
        if a == "--" or not a.startswith("-"):
            return None
        if not a.startswith("--") and "c" in a[1:]:
            return args[idx + 1] if idx + 1 < len(args) else ""
    return None


def lock_args(w):
    """heavy-lock.sh を起動するセグメントなら、包んだコマンドの語を返す。違えば None"""
    if not w:
        return None
    if os.path.basename(w[0]) == "heavy-lock.sh":
        return w[1:]
    if os.path.basename(w[0]) in SHELLS:
        k = 1
        while k < len(w) and w[k].startswith("-") and "c" not in w[k][1:]:
            k += 1
        if k < len(w) and os.path.basename(w[k]) == "heavy-lock.sh":
            return w[k + 1:]
    return None


def candidates(w):
    """正規化した語の並びの候補と、オプションで移る場所（pnpm -C）。戻り値: ([語の並び…], 場所 or None)"""
    out, where = [], None
    if not w:
        return out, where
    head = os.path.basename(w[0]) if "/" in w[0] else w[0]
    rest = w[1:]
    if head in ("npx", "pnpx", "bunx"):
        k = 0
        while k < len(rest) and rest[k].startswith("-"):
            k += 2 if rest[k] in ("-p", "--package") else 1
        return candidates(rest[k:])
    if head == "node" and rest and not rest[0].startswith("-"):
        sub, _ = candidates(rest)
        out.extend(sub)
    if head in ("pnpm", "npm", "yarn"):
        k = 0
        while k < len(rest) and rest[k].startswith("-"):
            o = rest[k]
            if o in ("-C", "--dir", "--prefix"):
                where = rest[k + 1] if k + 1 < len(rest) else None
                k += 2
            elif o in ("--filter", "-F", "--workspace"):
                k += 2
            elif o.startswith(("--dir=", "--prefix=")):
                where = o.split("=", 1)[1]
                k += 1
            else:
                k += 1
        sub = rest[k:]
        if sub and sub[0] in ("exec", "dlx"):
            inner, _ = candidates(sub[1:])
            return inner, where
        if sub and sub[0] == "run":
            sub = sub[1:]
        if sub:
            out.append([w[0] if "/" not in w[0] else head] + sub)
            inner, _ = candidates(sub)
            out.extend(inner)
        return out, where
    out.append([head] + rest)
    return out, where


def matches(rule, cand):
    return len(cand) >= len(rule) and all(fnmatch.fnmatchcase(c, r) for r, c in zip(rule, cand))


def resolve(base, target):
    target = os.path.expanduser(target)
    return os.path.normpath(target if os.path.isabs(target) else os.path.join(base, target))


class Deny(Exception):
    pass


def check_words(w, places, depth):
    w, skip = strip_front(w)
    if skip or not w:
        return
    wrapped = lock_args(w)
    if wrapped is not None:
        inner, _ = strip_front(wrapped)
        if inner:
            h = os.path.basename(inner[0])
            if (h in SHELLS and shell_script(inner[1:]) is not None) or h in WRAPPED_DENY:
                raise Deny("WRAP\t" + shlex.join(w))
        return
    if os.path.basename(w[0]) in SHELLS:
        script = shell_script(w[1:])
        if script is not None and depth < 2:
            scan(script, places, depth + 1)
            return
    cands, where = candidates(w)
    ps = {resolve(p, where) for p in places} if where else places
    for p in ps:
        for rule in rules_for(p):
            for c in cands:
                if matches(rule, c):
                    raise Deny("HEAVY\t" + " ".join(rule) + "\t" + shlex.join(w))


def scan(cmd, places, depth=0):
    _, text, subs, _ = walk(cmd)
    for sub in subs:
        scan(sub, places, depth)
    stack = []  # サブシェルの入れ子ごとの (場所, pushd のスタック)
    dirs = []
    cur, prev_sep = [], None
    toks = tokens(text) + [("sep", ";")]
    for t in toks:
        if isinstance(t, str):
            cur.append(t)
            continue
        if cur:
            head = cur[0]
            if head in ("cd", "pushd"):
                args = [a for a in cur[1:] if not a.startswith("-") or a == "-"]
                target = args[0] if args else "~"
                if head == "pushd":
                    dirs.append(places)
                if target == "-" or re.search(r"[$*?\[`]", target) or prev_sep == "||":
                    pass  # 行き先が決まらないので元の場所を残す
                else:
                    places = {resolve(p, target) for p in places}
            elif head == "popd":
                if dirs:
                    places = dirs.pop()
            else:
                check_words(cur, places, depth)
            cur = []
        if t == ("(",):
            stack.append((places, list(dirs)))
        elif t == (")",):
            if stack:
                places, dirs = stack.pop()
        else:
            prev_sep = t[1]


try:
    scan(CMD, {os.path.normpath(START)} if START else {os.getcwd()})
    print("pass")
except Deny as e:
    print(e)
except ValueError as e:
    print(f"PARSE\t{e}")
PY

verdict=$(CMD="$COMMAND" CWD="$CWD" WORKDIR="$WORKDIR" CONFIG_DIR="$CONFIG_DIR" python3 -c "$CLASSIFY" 2>/dev/null) || verdict="FAIL"
kind="${verdict%%$'\t'*}"
if [[ "$kind" != HEAVY && "$kind" != WRAP ]]; then
    if [[ -n "${CLAUDE_CODE_HOOK_TRACE:-}" && "$kind" != pass ]]; then
        mkdir -p ~/.claude/logs
        echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $(basename "$0") verdict=${verdict%%$'\n'*}" >>~/.claude/logs/hook-trace.log
    fi
    exit 0
fi

# 今の枠（2 秒で打ち切る。macOS に timeout は無いので perl の alarm）
status="$(perl -e 'alarm 2; exec @ARGV' bash "$LOCK_SCRIPT" --status 2>/dev/null | sed -n '2,6p' | tr '\n' ' ')"
[[ -n "$status" ]] || status="（取得できませんでした）"
if [[ $IS_CODEX -eq 1 ]]; then
    wait_note="枠が空くまで待つので、待ちが長くなりうる前提で exec の timeout を長めにしてください。"
else
    wait_note="枠が空くまで待ちます。待ちが Bash の timeout を超えるとバックグラウンドへ移るので、完了の通知を待ってください。"
fi

if [[ "$kind" == WRAP ]]; then
    seg="${verdict#WRAP$'\t'}"
    reason="ロックで包めるのは重いコマンドそのものだけです（シェルの -c・eval・git・curl は包みません。シェルの中では 1 つの枠で複数の重い処理が並走でき、git・curl は他の検査が中身を読めなくなるため）。重いセグメントごとに前置き bash ${LOCK_SCRIPT} を付け、他のセグメントはそのまま書いてください。対象: ${seg}"
else
    rest="${verdict#HEAVY$'\t'}"
    rule="${rest%%$'\t'*}"
    seg="${rest#*$'\t'}"
    reason="重い処理（${seg}。規則: ${rule}）をマシン全体のロックの外で流そうとしました。同時に走るとメモリ不足で PC が落ちます。重いコマンドだけをロックで包んで流し直してください: bash ${LOCK_SCRIPT} ${seg}（複合コマンドでは重いセグメントごとに前置きを付け、他のセグメントはそのまま。bash -c などでコマンド全体を包まない）。${wait_note}今の枠: ${status}。ロックを通さずに流すのはユーザーが許したときだけで、そのときはセグメントの先頭に HEAVY_LOCK_SKIP=1 を付けます。"
fi

jq -n --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}' |
    sed 's/"permissionDecision":"deny"/"permissionDecision": "deny"/'
exit 0
