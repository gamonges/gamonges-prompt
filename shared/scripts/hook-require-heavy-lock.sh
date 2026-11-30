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
#   origin の owner・repo を小文字にした名前。HEAVY=<語の並び>（複数行可。各語は glob。空白の後の # 以降はコメント）。
#   正規化したコマンドの語の先頭が、語ごとの glob で一致すれば重い処理とみなす。
#
# 判定（python3）:
#   - ヒアドキュメントの本文を除き、コマンド置換の中身も読む（walk() は hook-confirm-destructive-git.sh の複製）。
#     引用しないヒアドキュメントの本文の置換も読む
#   - 場所は経路ごとに追わず、コマンドの中で到達しうる場所の和集合（workdir・cwd と、cd・pushd・pnpm -C の決まる行き先）で
#     判定する。どれかの場所の repo の規則に一致すれば deny。取りこぼしより誤検出を選ぶ（止まっても包めば流せる）
#   - 複合文の予約語（do・then・{・! など）は語として来るので、先頭から外してからコマンドとして読む
#   - ロックで包んだセグメントは素通し。ただし包めるのは重いコマンドそのものだけで、シェルの -c・eval・git・curl を
#     包む形は deny（シェルの中では & で 1 枠の中に 2 本並走できる。git・curl は他の hook が前置きを読めず素通しになる）
#   - 包んでいない bash -c '<文字列>' は中身も読む
# 自動で包まない（updatedInput）: Codex は permissionDecision: allow と updatedInput に未対応で、挙動が分かれる。
# 案内は前置き（代入・timeout など）を組み直さない（shlex で組み直すと代入の引用と展開が壊れる）。前置きがあるときは文で指示する。
# python3 が落ちたときは素通し。重い処理の枠であって安全のガードではないので、全 Bash を止めるより開く側に倒す。
# 既知の制限: 変数で組んだコマンド名・xargs・スクリプトファイルの中身・case の中・引用で語を割った形は見ない。
# 抜け道: セグメントの先頭（env の中を含む）に HEAVY_LOCK_SKIP=1（ユーザーに確認して許可を得たときだけ）。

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
# 正規化は語を外す・選ぶだけなので、普通に書いたコマンドでは一致する規則の先頭の語が文字列のどこかにある
# （v''itest のように引用で語を割った形は拾わない。抜けようとする書き方までは防がない）。
# 先頭の語が glob の規則があるときは、文字列で探せないので足切りしない。行の読み方（空白・\r・コメント）は python と揃える
needed=0
[[ "$COMMAND" == *heavy-lock.sh* ]] && needed=1
if [[ $needed -eq 0 && -d "$CONFIG_DIR" ]]; then
    for conf in "$CONFIG_DIR"/*__*.conf; do
        [[ -f "$conf" ]] || continue
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"
            line="${line#"${line%%[![:space:]]*}"}"
            [[ "$line" == HEAVY=* ]] || continue
            read -r first _ <<<"${line#HEAVY=}"
            [[ -n "${first:-}" && "$first" != \#* ]] || continue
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
import fnmatch, json, os, re, shlex, subprocess

CMD = os.environ["CMD"]
CWD = os.environ.get("CWD") or os.getcwd()
WORKDIR = os.environ.get("WORKDIR") or ""
CONFIG_DIR = os.environ["CONFIG_DIR"]
SHELLS = {"bash", "sh", "zsh", "dash"}
WRAPPED_DENY = {"eval", "git", "curl"}
RESERVED_HEAD = {"{", "then", "do", "else", "elif", "if", "while", "until", "!"}
RESERVED_ONLY = {"}", "fi", "done", "esac"}
NOT_COMMAND = {"for", "select", "case"}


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


HERESTRINGS = []


def tokens(cmd):
    """区切り（; & | 改行）と括弧を記号にした語の並び。リダイレクトの記号と対象の語は捨てる（ヒア文字列の中身は
    HERESTRINGS に取っておく）。場所は和集合で判定するので、括弧（サブシェル）とプロセス置換は区切りとして扱う"""
    cmd = cmd.replace("\\\n", "").replace("\n", " ; ")
    cmd = re.sub(r"(?:(?<=[\s;&|()])|^)\d+(?=[<>])", "", cmd)
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    out, skip = [], None
    for t in lex:
        if skip:
            if skip == "<<<":
                HERESTRINGS.append(t)
            skip = None
        elif re.fullmatch(r"[<>]\(", t) or set(t) <= set(";&|()"):
            out.append(None)
        elif re.fullmatch(r"[<>&]*[<>][<>&]*", t):
            skip = t
        else:
            out.append(t)
    return out


def segments(cmd):
    segs, cur = [], []
    for t in tokens(cmd) + [None]:
        if t is None:
            if cur:
                segs.append(cur)
            cur = []
        else:
            cur.append(t)
    return segs


ORIGIN = re.compile(r"[:/]([^/:]+)/([^/]+?)(?:\.git)?/?$")
_rules = {}


def conf_words(line):
    line = line.strip()
    if not line.startswith("HEAVY="):
        return None
    words = []
    for w in line[len("HEAVY="):].split():
        if w.startswith("#"):
            break
        words.append(w)
    return words or None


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
                    words = conf_words(line)
                    if words:
                        rules.append(words)
        except OSError:
            pass
    _rules[d] = rules
    return rules


ASSIGN = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")


def strip_reserved(w):
    """複合文の予約語を先頭から外す。コマンドでないセグメント（for の語の並び・} だけ）は None"""
    i = 0
    while i < len(w) and w[i] in RESERVED_HEAD:
        i += 1
    w = w[i:]
    if not w or w[0] in NOT_COMMAND or all(x in RESERVED_ONLY for x in w):
        return None
    return w


def strip_front(w):
    """先頭の代入とラッパーを外す。戻り値: (外した語の数, SKIP の印があったか)"""
    i, skip = 0, False
    while i < len(w):
        t = w[i]
        if ASSIGN.match(t):
            skip = skip or t == "HEAVY_LOCK_SKIP=1"
            i += 1
        elif t in ("command", "nohup", "exec"):
            i += 1
        elif t == "time":
            i += 1
            while i < len(w) and w[i].startswith("-"):
                i += 1
        elif t == "env":
            i += 1
            while i < len(w) and (w[i].startswith("-") or ASSIGN.match(w[i])):
                skip = skip or w[i] == "HEAVY_LOCK_SKIP=1"
                i += 2 if w[i] in ("-u", "-C", "-S") else 1
        elif t == "sudo":
            i += 1
            while i < len(w) and w[i].startswith("-"):
                i += 2 if w[i] in ("-u", "-g", "-C", "-h", "-p") else 1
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
    return i, skip


def shell_script(args):
    # bash -c '<script>'（-lc などのまとめ書きを含む）の <script>。-c が無ければ None。-o・-O の値は読み飛ばす
    k = 0
    while k < len(args):
        a = args[k]
        if a == "--" or not (a.startswith("-") or a.startswith("+")):
            return None
        if a in ("-o", "+o", "-O", "+O"):
            k += 2
            continue
        if a.startswith("-") and not a.startswith("--") and "c" in a[1:]:
            return args[k + 1] if k + 1 < len(args) else ""
        k += 1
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


NODE_VALUE_OPTS = {"-r", "--require", "--import", "--loader", "--experimental-loader", "-C", "--conditions"}


def candidates(w):
    """正規化した語の並びの候補"""
    out = []
    if not w:
        return out
    head = os.path.basename(w[0]) if "/" in w[0] else w[0]
    rest = w[1:]
    if head in ("npx", "pnpx", "bunx"):
        k = 0
        while k < len(rest) and rest[k].startswith("-"):
            k += 2 if rest[k] in ("-p", "--package") else 1
        return candidates(rest[k:])
    if head == "node":
        k = 0
        while k < len(rest) and rest[k].startswith("-"):
            if rest[k] == "--":
                k += 1
                break
            k += 2 if rest[k] in NODE_VALUE_OPTS else 1
        if k < len(rest):
            out.extend(candidates(rest[k:]))
    if head in ("pnpm", "npm", "yarn"):
        def skip_opts(xs):
            k = 0
            while k < len(xs) and xs[k].startswith("-"):
                k += 2 if xs[k] in ("-C", "--dir", "--prefix", "--filter", "-F", "--workspace") else 1
            return xs[k:]
        sub = skip_opts(rest)
        if sub and sub[0] in ("exec", "dlx"):
            return candidates(sub[1:])
        if sub and sub[0] == "run":
            sub = skip_opts(sub[1:])
        if sub:
            out.append([head] + sub)
            out.extend(candidates(sub))
        return out
    out.append([head] + rest)
    return out


def pm_dirs(w):
    """pnpm|npm|yarn の -C/--dir/--prefix の行き先"""
    out = []
    if w and w[0] in ("pnpm", "npm", "yarn"):
        for k, x in enumerate(w[1:], 1):
            if x in ("-C", "--dir", "--prefix") and k + 1 < len(w):
                out.append(w[k + 1])
            elif x.startswith(("--dir=", "--prefix=")):
                out.append(x.split("=", 1)[1])
    return out


def matches(rule, cand):
    return len(cand) >= len(rule) and all(fnmatch.fnmatchcase(c, r) for r, c in zip(rule, cand))


def resolve(base, target):
    target = os.path.expanduser(target)
    return os.path.normpath(target if os.path.isabs(target) else os.path.join(base, target))


def decided(target):
    return target and target != "-" and not re.search(r"[$*?\[`]", target)


class Deny(Exception):
    def __init__(self, payload):
        self.payload = payload


def stdin_shell(rest):
    """標準入力からスクリプトを読むシェル（-c もスクリプトのパスも無い bash・sh -s など）か"""
    return (bool(rest) and os.path.basename(rest[0]) in SHELLS and lock_args(rest) is None
            and all(a.startswith(("-", "+")) for a in rest[1:]) and shell_script(rest[1:]) is None)


def texts(cmd, depth=0):
    """実行されるコマンドの文字列を並べる（本体・コマンド置換の中身・引用しないヒアドキュメントの本文の置換・
    bash -c の中身・eval の引数。標準入力から読むシェルがあれば、コマンドの全行とヒア文字列もスクリプトとして読む）"""
    if depth > 3:
        return []
    _, text, subs, bodies = walk(cmd)
    out = [text]
    for sub in subs:
        out.extend(texts(sub, depth + 1))
    for body in bodies:
        # 引用しないヒアドキュメントの本文では単一引用は文字なので、二重引用の中として読む
        _, _, bsubs, _ = walk(body, dq=True)
        for sub in bsubs:
            out.extend(texts(sub, depth + 1))
    for seg in segments(text):
        w = strip_reserved(seg)
        if not w:
            continue
        n, _ = strip_front(w)
        rest = w[n:]
        if rest and os.path.basename(rest[0]) in SHELLS and lock_args(rest) is None:
            script = shell_script(rest[1:])
            if script:
                out.extend(texts(script, depth + 1))
        if rest and rest[0] == "eval" and len(rest) > 1:
            out.extend(texts(" ".join(rest[1:]), depth + 1))
        if stdin_shell(rest):
            # ヒアドキュメント（引用の有無によらない）・ヒア文字列の中身はスクリプトとして実行されるので、
            # どの行が本文かを追わずに、元のコマンドの全行とヒア文字列を読む（誤検出を許す）
            for line in CMD.splitlines():
                out.extend(texts(line, depth + 1))
            for hs in list(HERESTRINGS):
                out.extend(texts(hs, depth + 1))
    return out


def places_of(all_texts):
    """到達しうる場所の和集合。相対の行き先は、それまでに集めた全ての場所に重ねる"""
    start = {os.path.normpath(CWD)}
    if WORKDIR:
        start.add(resolve(CWD, WORKDIR))
    places = set(start)
    for text in all_texts:
        for seg in segments(text):
            w = strip_reserved(seg)
            if not w:
                continue
            n, _ = strip_front(w)
            w = w[n:]
            targets = []
            if w and w[0] in ("cd", "pushd"):
                args = [a for a in w[1:] if not a.startswith("-")]
                if args and decided(args[0]):
                    targets.append(args[0])
            targets.extend(t for t in pm_dirs(w) if decided(t))
            for t in targets:
                places |= {resolve(p, t) for p in list(places)}
    return places


def check(seg, places):
    w = strip_reserved(seg)
    if not w:
        return
    n, skip = strip_front(w)
    if skip:
        return
    prefix, rest = w[:n], w[n:]
    if not rest:
        return
    wrapped = lock_args(rest)
    if wrapped is not None:
        m, _ = strip_front(wrapped)
        inner = wrapped[m:]
        # 入れ子の印を前置きに付けると、ロックは枠を取らずに走る（素通りになる）
        if any(x.startswith("HEAVY_LOCK_HELD=") for x in prefix + wrapped[:m]):
            raise Deny({"kind": "wrap", "segment": shlex.join(w)})
        if inner:
            h = os.path.basename(inner[0])
            if (h in SHELLS and shell_script(inner[1:]) is not None) or h in WRAPPED_DENY:
                raise Deny({"kind": "wrap", "segment": shlex.join(w)})
        return
    if os.path.basename(rest[0]) in SHELLS and shell_script(rest[1:]) is not None:
        return  # 中身は texts() が別に読む
    cands = candidates(rest)
    for p in sorted(places):
        for rule in rules_for(p):
            for c in cands:
                if matches(rule, c):
                    raise Deny({"kind": "heavy", "rule": " ".join(rule), "prefix": shlex.join(prefix), "cmd": shlex.join(rest)})


try:
    all_texts = texts(CMD)
    places = places_of(all_texts)
    for text in all_texts:
        for seg in segments(text):
            check(seg, places)
    print(json.dumps({"kind": "pass"}))
except Deny as e:
    print(json.dumps(e.payload, ensure_ascii=False))
except ValueError:
    # shlex が解析を諦める引用（$'a\'b' など。bash は受け付ける）でも素通しにしない。
    # 文字列を語に割り、起点の場所の規則の並びがどこかに現れれば止める
    words = re.findall(r"[^\s;&|()<>'\"`]+", CMD)
    hit = None
    for p in sorted({os.path.normpath(CWD)} | ({resolve(CWD, WORKDIR)} if WORKDIR else set())):
        for rule in rules_for(p):
            for i in range(len(words)):
                if matches(rule, words[i:]):
                    hit = hit or {"kind": "heavy", "rule": " ".join(rule), "prefix": "", "cmd": " ".join(words[i:i + len(rule)])}
    print(json.dumps(hit or {"kind": "parse"}, ensure_ascii=False))
PY

verdict=$(CMD="$COMMAND" CWD="$CWD" WORKDIR="$WORKDIR" CONFIG_DIR="$CONFIG_DIR" python3 -c "$CLASSIFY" 2>/dev/null) || verdict=""
kind=$(printf '%s' "$verdict" | jq -r '.kind // empty' 2>/dev/null)
if [[ "$kind" != heavy && "$kind" != wrap ]]; then
    if [[ -n "${CLAUDE_CODE_HOOK_TRACE:-}" && "$kind" != pass ]]; then
        mkdir -p ~/.claude/logs
        echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $(basename "$0") verdict=${verdict:-（python3 が失敗）}" >>~/.claude/logs/hook-trace.log
    fi
    exit 0
fi
field() { printf '%s' "$verdict" | jq -r --arg k "$1" '.[$k] // ""'; }

# 今の枠（2 秒で打ち切る。macOS に timeout は無いので perl の alarm）
status="$(perl -e 'alarm 2; exec @ARGV' bash "$LOCK_SCRIPT" --status 2>/dev/null | sed -n '2,6p' | sed 's/^ *//' | paste -sd ';' - | sed 's/;/; /g')"
[[ -n "$status" ]] || status="（取得できませんでした。bash ${LOCK_SCRIPT} --status で確かめられます）"
if [[ $IS_CODEX -eq 1 ]]; then
    wait_note="枠が空くまで待つので、待ちが長くなりうる前提で exec の timeout を長めにしてください。"
else
    wait_note="枠が空くまで待ちます。待ちが Bash の timeout を超えるとバックグラウンドへ移るので、完了の通知を待ってください。"
fi
skip_note="ロックを通さずに流すのは、ユーザーに確認して許可を得たときだけです（そのときはセグメントの先頭に HEAVY_LOCK_SKIP=1）。"

if [[ "$kind" == wrap ]]; then
    reason="次の操作: 重いセグメントごとに前置き bash ${LOCK_SCRIPT} を付け、他のセグメントはそのまま書いて流し直してください。
理由: ロックで包めるのは重いコマンドそのものだけです（シェルの -c・eval・git・curl は包みません。シェルの中では 1 つの枠で複数の重い処理が並走でき、git・curl は他の検査が中身を読めなくなるため）。
対象: $(field segment)"
else
    cmd="$(field cmd)"
    prefix="$(field prefix)"
    if [[ -n "$prefix" ]]; then
        next="次の操作: 元のコマンドでコマンド本体より前にある部分（環境変数の代入・timeout などのラッパー）は元の書き方のまま残し、コマンド本体 ${cmd} の直前に bash ${LOCK_SCRIPT} を入れて流し直してください。"
    else
        next="次の操作: bash ${LOCK_SCRIPT} ${cmd}"
    fi
    reason="${next}
理由: 重い処理（規則: $(field rule)）をマシン全体のロックの外で流そうとしました。同時に走るとメモリ不足で PC が落ちます。
注意: 複合コマンドでは重いセグメントごとに前置きを付け、他のセグメントはそのまま書きます（bash -c などでコマンド全体を包まない）。${wait_note}
今の枠: ${status}
${skip_note}"
fi

jq -n --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
exit 0
