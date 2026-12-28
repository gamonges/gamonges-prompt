#!/usr/bin/env bash
# PreToolUse hook: prisma migrate deploy の接続先が、その worktree のローカルの枠の PostgreSQL と確かめられなければ deny する
# 公式: https://code.claude.com/docs/en/hooks
# matcher: "Bash" 限定で settings.json から登録
#
# 背景: backend の prisma.config.ts は、環境変数 DB_HOST が無ければ v2/.env の値で接続する。.env が別ホストか踏み台のトンネルを
#   指していると、AI の実行がそのまま外の DB に届く。.env の中身を見て通すと、シェルの環境変数や設定の差し替えとずれるので、
#   通す書き方を「コマンドの直前に DB_HOST と DB_PORT を文字どおり書く」の 1 つに揃える。
#
# 通す条件（全部）:
#   - 同じセグメントの代入（先頭・オプションの無い env・make の引数）で、DB_HOST が localhost か 127.0.0.1、DB_PORT が枠のポート
#   - 枠が 1 つに決まる。枠のポートは project/dresscode-local-compose/.env の DC_LOCAL_POSTGRES_PORT（make slot-assign が書く）。
#     その .env が無ければ枠 0 で、隣の local-slot.mjs の既定
#   - そのポートで待ち受けているのが Docker だけ（踏み台のトンネルは任意のローカルポートで開ける）。待ち受けが無いのは通す
#   - 間に、環境を差し替えうる包み（docker・ssh・sudo・dotenv・オプション付きの env・知らないコマンド）や --config が無い
# 対象: prisma の直接の起動（npx・pnpm exec など）・package.json のスクリプト（本文に実引数をつないで再帰）・
#   make のターゲット（前提も辿り、単純な変数を展開する）。シェルの -c・eval・コマンド置換・シェルに渡すヒアドキュメントも読む。
# prisma のほかのサブコマンド（generate・migrate reset など）は見ない。
#
# 失敗したとき: 安全のガードなので閉じる側に倒す。引用を解析できなければ語に割り直して探し、python3 が落ちたら
#   prisma・migrate・make・パッケージマネージャーの語があるコマンドを止める。
# 抜け道の環境変数は置かない。枠の外へ流す必要があれば、ユーザーが自分の端末で流す。
# 既知の制限: スクリプトファイルの中身・変数で組んだコマンド名・引用で語を割った形・python などからの起動は見ない。

set -uo pipefail

INPUT=$(cat)
if ! echo "$INPUT" | jq -e 'type == "object" and ((.tool_input | type) | . == "object" or . == "null")' >/dev/null 2>&1; then
    echo "$(basename "$0"): malformed input JSON" >&2
    exit 2
fi
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // "" | strings')

# 足切り: deploy に届くコマンドには、prisma か、make・パッケージマネージャーの語がある（全 Bash で走るため）
TRIGGER='(^|[^A-Za-z0-9_])(prisma|migrate|make|gmake|pnpm|npm|npx|pnpx|yarn|bunx?)([^A-Za-z0-9_]|$)'
[[ "$COMMAND" =~ $TRIGGER ]] || exit 0

CWD=$(echo "$INPUT" | jq -r '.cwd // "" | strings')
WORKDIR=$(echo "$INPUT" | jq -r '.tool_input.workdir // "" | strings')

# プログラムはコマンド置換の外で読む（bash 3.2 は $(...) の中のヒアドキュメントにあるバッククォートで構文エラーになり、
# hook が何も出さずに終わる）
read -r -d '' CLASSIFY <<'PY' || true
import json, os, re, shlex, subprocess
from collections import namedtuple

CMD = os.environ["CMD"]
CWD = os.environ.get("CWD") or os.getcwd()
WORKDIR = os.environ.get("WORKDIR") or ""
LOCK_CONF = os.environ["LOCK_CONF"]
MAX_DEPTH = 8
KEYS = ("DB_HOST", "DB_PORT")
SHELLS = {"bash", "sh", "zsh", "dash"}
MANAGERS = {"pnpm", "npm", "yarn", "bun"}
RUNNERS = {"npx", "pnpx", "bunx"}
MAKES = {"make", "gmake"}
# 引数のコマンドを、別の環境か、読めない形で起動するもの。空白を含む引数もスクリプトとして読む。
# 全コマンドには広げない（orca の連絡文や evidence-report.py --cmd の記録まで止まる）
LAUNCHERS = {"docker", "docker-compose", "podman", "ssh", "sudo", "su", "xargs", "find", "parallel", "watch", "script",
             "tmux", "screen", "flock", "concurrently", "nix-shell", "nix", "entr", "hyperfine", "nodemon", "expect", "git"}
# 引数を実行しないもの
READERS = {"echo", "printf", "rg", "grep", "egrep", "fgrep", "git", "gh", "orca", "cat", "sed", "awk", "head", "tail", "ls",
           "which", "type", "man", "cd", "pushd", "export", "test", "["}
RESERVED_HEAD = {"{", "then", "do", "else", "elif", "if", "while", "until", "!"}
RESERVED_ONLY = {"}", "fi", "done", "esac"}
NOT_COMMAND = {"for", "select", "case"}
REPLAY = {"for", "while", "until", "select", "function", "{"}
SEARCH = {"grep", "egrep", "fgrep", "rg", "ag"}
ENVS = {"env", "/usr/bin/env", "/bin/env"}
# makefile を読めないときに止めるターゲット
KNOWN_TARGETS = {"db-migrate", "init-db-skip-generate", "docker-run-dresscode-migration", "docker-run-dresscode-migration-only"}
ASSIGN = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)=(.*)", re.S)
DEPLOY_TEXT = re.compile(r"prisma\S*\s.*\bmigrate\b.*\bdeploy\b", re.S)

# env: 代入の並びで決まった環境変数。wrapped: 環境を確かめられない包みの中か。places: 場所の候補（None は決まらない行き先）
Ctx = namedtuple("Ctx", "env wrapped places depth")


class Deny(Exception):
    def __init__(self, why, port=None):
        self.why, self.port = why, port


# ---- シェルの読み取り（walk は hook-require-heavy-lock.sh の複製に、コメントの除去と全本文の返却を足したもの） ----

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
    """ヒアドキュメントの本文とコメントを除き、コマンド置換の中身を取り出す。
    戻り値: (読み終えた位置, 残りの文字列, 置換の中身の並び, ヒアドキュメントの (本文, 引用した終端か) の並び)"""
    out, subs, bodies, pending = [], [], [], []
    n, quote, depth, arith = len(s), ('"' if dq else None), 0, -1
    while i < n:
        c = s[i]
        if quote == "'":
            out.append(c)
            i += 1
            if c == "'":
                quote = None
            continue
        if c == "\\" and i + 1 < n:
            if s[i + 1] != "\n":
                out.append(s[i:i + 2])
            i += 2
            continue
        if c == "`":
            j = s.find("`", i + 1)
            end = n if j < 0 else j
            subs.append(s[i + 1:end])
            out.append("_")
            i = end + 1
            continue
        if s.startswith("$((", i):
            end = close_paren(s, i + 1)
            subs.extend(walk(s[i + 3:end], dq=True)[2])
            i = end + 1
            out.append("_")
            continue
        if s.startswith("$(", i):
            end, inner, inner_subs, inner_bodies = walk(s, i + 2, stop=True)
            subs.append(s[i + 2:end])
            out.append("$_")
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
        if c == "#" and (i == 0 or s[i - 1] in " \t\n;|&("):
            e = s.find("\n", i)
            i = n if e < 0 else e
            continue
        if s.startswith("((", i) and close_paren(s, i + 1) == close_paren(s, i) - 1:
            # (( … )) の中の << はシフト。((cd x); y) のような入れ子のサブシェルは内側が先に閉じるので当たらない
            arith = close_paren(s, i)
        if i < arith and s.startswith("<<", i):
            out.append(" ")
            i += 2
            continue
        if s.startswith("<<<", i):
            out.append("<<<")
            i += 3
            continue
        if s.startswith("<<", i):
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
            out.append(" ; ")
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
                bodies.append(("\n".join(body), quoted))
            pending = []
            continue
        if c == "\n":
            # 引用の外の改行だけを区切りにする（引用の中まで変えると、bash -c のコメントが次の行を飲み込む）
            out.append(" ; ")
            i += 1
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


def segments(text):
    """区切り（; & | 改行・括弧）で割った語の並びと、ヒア文字列の中身。リダイレクトの記号と対象は捨てる"""
    text = re.sub(r"(?:(?<=[\s;&|()])|^)\d+(?=[<>])", "", text)
    lex = shlex.shlex(text, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    segs, cur, herestrings, skip = [], [], [], None
    for t in lex:
        if skip:
            if skip == "<<<":
                herestrings.append(t)
            skip = None
        elif t and (re.fullmatch(r"[<>]\(", t) or set(t) <= set(";&|()")):
            segs.append(cur)
            cur = []
        elif re.fullmatch(r"[<>&]*[<>][<>&]*", t):
            skip = t
        else:
            cur.append(t)
    segs.append(cur)
    return [x for x in segs if x], herestrings


def strip_reserved(w):
    i = 0
    while i < len(w) and w[i] in RESERVED_HEAD:
        i += 1
    w = w[i:]
    if not w or w[0] in NOT_COMMAND or all(x in RESERVED_ONLY for x in w):
        return []
    return w


def shell_script(args):
    """bash -c '<script>'（-lc などを含む）の <script>。-c が無ければ None"""
    k = 0
    while k < len(args):
        a = args[k]
        if a == "--" or not a.startswith(("-", "+")):
            return None
        if a in ("-o", "+o", "-O", "+O"):
            k += 2
            continue
        if a.startswith("-") and not a.startswith("--") and "c" in a[1:]:
            return args[k + 1] if k + 1 < len(args) else ""
        k += 1
    return None


# ---- 場所と枠 ----

def resolve(base, target):
    if base is None and not os.path.isabs(os.path.expanduser(target)):
        return None
    if not target or target == "-" or re.search(r"[$*?\[`]", target):
        return None
    target = os.path.expanduser(target)
    return os.path.normpath(target if os.path.isabs(target) else os.path.join(base, target))


def cd_target(w):
    """cd・pushd のセグメントなら行き先（引数なしは HOME）。違えば None"""
    w = strip_reserved(w)
    while w and (ASSIGN.fullmatch(w[0]) or w[0] in ("command", "builtin")):
        w = w[1:]
    if not w or w[0] not in ("cd", "pushd"):
        return None
    args = [a for a in w[1:] if a == "-" or not a.startswith("-")]
    return args[0] if args else "~"


def locate(segs, places):
    """コマンドの中の cd を反映した場所の候補。先頭の cd は起点を置き換え、後の cd は候補に足す"""
    for i, w in enumerate(segs):
        target = cd_target(w)
        if target is None:
            continue
        moved = {resolve(p, target) for p in places}
        places = moved if i == 0 else places | moved
    return frozenset(places)


def ancestors(d):
    while True:
        yield d
        up = os.path.dirname(d)
        if up == d:
            return
        d = up


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return None


def slot_port(d):
    """d から上へ探した、最も近い枠のポート。枠の仕組みが無ければ None"""
    for up in ancestors(d):
        for sub in ("project/dresscode-local-compose", "v2/project/dresscode-local-compose"):
            compose = os.path.join(up, sub)
            defaults = read(os.path.join(compose, "local-slot.mjs"))
            if defaults is None:
                continue
            if os.path.lexists(os.path.join(compose, ".env")):
                found = re.findall(r"^[ \t]*DC_LOCAL_POSTGRES_PORT[ \t]*=[ \t]*(.*?)[ \t]*$",
                                   read(os.path.join(compose, ".env")) or "", re.M)
                port = found[-1].strip("\"'") if found else ""
            else:
                m = re.search(r"\bDC_LOCAL_POSTGRES_PORT:\s*(\d+)", defaults)
                port = m.group(1) if m else ""
            if not re.fullmatch(r"[0-9]+", port):
                raise Deny("badport")
            return port
    return None


def listeners(port):
    """port で待ち受けているプロセスの名前。確かめられなければ None"""
    for exe in ("lsof", "/usr/sbin/lsof"):
        try:
            r = subprocess.run([exe, "-w", "-nP", "-iTCP:" + port, "-sTCP:LISTEN", "-Fc"],
                               capture_output=True, text=True, timeout=5)
        except FileNotFoundError:
            continue
        except (OSError, subprocess.SubprocessError):
            return None
        names = [x[1:] for x in r.stdout.splitlines() if x.startswith("c")]
        if r.returncode == 0 or names:
            return names or None
        return None if r.stderr.strip() else []
    return None


def verify(ctx, plain=True):
    """deploy を 1 つ見つけた。接続先を確かめられなければ Deny"""
    ports = {slot_port(p) for p in ctx.places if p is not None} - {None}
    port = ports.pop() if len(ports) == 1 and None not in ctx.places else None
    if ctx.wrapped:
        raise Deny("wrapped", port)
    if not plain:
        raise Deny("args", port)
    if port is None:
        raise Deny("place" if ports or None in ctx.places else "noslot")
    if ctx.env.get("DB_HOST") not in ("localhost", "127.0.0.1") or ctx.env.get("DB_PORT") != port:
        raise Deny("target", port)
    names = listeners(port)
    if names is None:
        raise Deny("lsof", port)
    if not all(re.match(r"(com\.docker|docker|OrbStack|vpnkit)", x, re.I) for x in names):
        raise Deny("listener", port)


# ---- コマンドの判定（deploy が確かめられなければ Deny。戻り値は deploy を見つけたか） ----

def scan_text(text, ctx):
    if ctx.depth > MAX_DEPTH:
        return False
    ctx = ctx._replace(depth=ctx.depth + 1)
    _, main, subs, bodies = walk(text)
    segs, herestrings = segments(main)
    here = ctx._replace(places=locate(segs, ctx.places))
    # 後ろの cd が効くのは、ループの次の回と、後で呼ぶ関数の中だけ
    replay = bool(re.search(r"\(\s*\)", main)) or any(w[0] in REPLAY for w in segs)
    found = False
    for i, w in enumerate(segs):
        found |= scan(w, here if replay else ctx._replace(places=locate(segs[:i], ctx.places)))
        if reads_stdin(w):
            # echo・printf の引数は、パイプで渡された文とみなす（どのセグメントにつながるかは追わない）
            piped = [" ".join(x[1:]) for x in map(strip_reserved, segs) if x and x[0] in ("echo", "printf")]
            for script in [b for b, _ in bodies] + herestrings + piped:
                found |= scan_text(script, here._replace(env={}))
    for body, quoted in bodies:
        if not quoted:
            # 引用しないヒアドキュメントの本文では引用符は文字なので、二重引用の中として読む
            subs.extend(walk(body, dq=True)[2])
    for sub in subs:
        found |= scan_text(sub, here._replace(env={}))
    return found


def reads_stdin(w):
    """標準入力からスクリプトを読むシェルか"""
    w = strip_reserved(w)
    k = next((i for i, x in enumerate(w) if os.path.basename(x) in SHELLS), None)
    if k is None:
        return False
    args = w[k + 1:]
    return shell_script(args) is None and ("-s" in args or all(a.startswith(("-", "+")) for a in args))


def scan(w, ctx):
    """1 セグメント。代入と、環境を変えない前置きを外してから、コマンドの種類で分ける"""
    w = strip_reserved(w)
    env, wrapped, i = dict(ctx.env), ctx.wrapped, 0
    while i < len(w):
        t = w[i]
        m = ASSIGN.fullmatch(t)
        if m:
            env[m.group(1)] = m.group(2)
            i += 1
        elif t in ("command", "nohup", "exec", "builtin"):
            i += 1
            if i < len(w) and w[i].startswith("-"):
                if t == "command" and w[i] in ("-v", "-V"):
                    return False
                wrapped = True
                i += 2 if w[i] == "-a" else 1
        elif t == "time":
            i += 1
            while i < len(w) and w[i].startswith("-"):
                i += 1
        elif t == "nice":
            i += 1
            if i < len(w) and w[i] == "-n":
                i += 2
            elif i < len(w) and re.fullmatch(r"-\d+", w[i]):
                i += 1
        elif t in ("timeout", "gtimeout"):
            i += 1
            while i < len(w) and w[i].startswith("-"):
                i += 2 if w[i] in ("-s", "-k", "--signal", "--kill-after") else 1
            i += 1
        elif t in ENVS:
            i += 1
            while i < len(w) and w[i].startswith("-"):
                # -i・-u は前置きを消せる。-S は残りを 1 語で渡せる
                wrapped = True
                if w[i] in ("-S", "--split-string") and i + 1 < len(w):
                    return scan_text(w[i + 1] + " " + shlex.join(w[i + 2:]), ctx._replace(env={}, wrapped=True))
                i += 2 if w[i] in ("-u", "-C", "--unset", "--chdir") else 1
        elif t == "mise" and w[i + 1:i + 2] and w[i + 1] in ("exec", "x") and "--" in w[i:]:
            end = w.index("--", i)
            wrapped = wrapped or any(x.startswith("-") for x in w[i + 2:end])
            i = end + 1
        elif lock_at(w, i):
            i = lock_at(w, i)
            wrapped = wrapped or lock_overrides()
        else:
            break
    rest = w[i:]
    if not rest:
        return False
    ctx = ctx._replace(env=env, wrapped=wrapped)
    head = os.path.basename(rest[0])
    if head in SHELLS:
        script = shell_script(rest[1:])
        # シェルの中へは前置きを引き継いだとみなさない（書き方を 1 つに揃える）
        return scan_text(script, ctx._replace(env={})) if script else False
    if head == "eval":
        return scan_text(" ".join(rest[1:]), ctx._replace(env={}))
    if head in READERS and not (head == "git" and {"rebase", "bisect"} & set(rest)):
        return False
    if is_prisma(rest[0]):
        return judge(rest[1:], ctx)
    if head == "node":
        # node のオプションの値は区別しない（-r x prisma/build/index.js は下で確かめられない包みとして止まる）
        k = next((k for k, x in enumerate(rest) if k and not x.startswith("-")), 0)
        if k and is_prisma(rest[k]):
            return judge(rest[k + 1:], ctx)
    if head in RUNNERS:
        return scan_runner(rest[1:], ctx)
    if head in MANAGERS:
        return scan_manager(head, rest[1:], ctx)
    if head in MAKES:
        return scan_make(rest[1:], ctx)
    inside, searching = ctx._replace(wrapped=True), False
    for k in range(1, len(rest)):
        x = rest[k]
        if os.path.basename(x) in SEARCH | SHELLS:
            # xargs grep '…' の文字列は検索の語。後ろに bash があれば、その文字列はスクリプト
            searching = os.path.basename(x) in SEARCH
        if is_prisma(x) or os.path.basename(x) in RUNNERS | MANAGERS | MAKES:
            if scan(rest[k:], inside):
                return True
        elif head in LAUNCHERS and not searching and re.search(r"\s", x) and scan_text(x, inside):
            return True
    return False


def is_prisma(word):
    base = os.path.basename(word)
    return base == "prisma" or base.startswith("prisma@") or word.endswith("prisma/build/index.js")


def judge(args, ctx):
    """prisma の引数。migrate deploy なら接続先を確かめる"""
    if "migrate" not in args or "deploy" not in args[args.index("migrate"):]:
        return False
    if args[args.index("migrate") + 1] in ("dev", "reset", "status", "diff", "resolve"):
        return False
    if "--help" in args or "-h" in args:
        return False
    words, k = [], 0
    while k < len(args):
        if args[k] == "--schema":
            k += 1
        elif not args[k].startswith("--schema=") and args[k] != "--":
            words.append(args[k])
        k += 1
    verify(ctx, plain=words == ["migrate", "deploy"])
    return True


def lock_at(w, i):
    """w[i] から heavy-lock.sh の起動なら、包んだコマンドの位置。違えば 0"""
    k = i
    if os.path.basename(w[k]) in SHELLS:
        k += 1
        while k < len(w) and w[k].startswith("-") and "c" not in w[k][1:]:
            k += 1
    return k + 1 if k < len(w) and os.path.basename(w[k]) == "heavy-lock.sh" else 0


def lock_overrides():
    """heavy-lock.sh が子に渡す CHILD_ENV に、接続先の環境変数があるか"""
    return bool(re.search(r"^\s*CHILD_ENV\s*=\s*DB_(HOST|PORT)=", read(LOCK_CONF) or "", re.M))


def scan_runner(args, ctx):
    k = 0
    while k < len(args) and args[k].startswith("-"):
        if args[k] in ("-c", "--call") and k + 1 < len(args):
            return scan_text(args[k + 1], ctx)
        k += 2 if args[k] in ("-p", "--package") else 1
    return scan(args[k:], ctx)


def scan_manager(head, args, ctx):
    k, dirs, starts, maybe_value = 0, [], [], False
    values = {"-C", "--dir", "--prefix", "--cwd", "--filter", "-F", "--workspace"} | ({"-w"} if head == "npm" else set())
    while k < len(args):
        a = args[k]
        if a.startswith("-"):
            name, eq, value = a.partition("=")
            maybe_value = a != "--" and not eq and name not in values
            if name in values and not eq:
                k += 1
                value = args[k] if k < len(args) else ""
            if name in ("-C", "--dir", "--prefix", "--cwd"):
                dirs.append(value)
        else:
            # 知らないオプションの次の語は、値ともコマンドとも読めるので、両方で判定する
            starts.append(k)
            if maybe_value:
                maybe_value = False
            elif a == "workspace":
                maybe_value = True
            elif a not in ("recursive", "multi", "m", "workspaces"):
                break
        k += 1
    for d in dirs:
        ctx = ctx._replace(places=frozenset(resolve(p, d) for p in ctx.places))
    found = False
    for k in starts:
        found |= scan_script(args[k:], ctx)
    return found


def scan_script(rest, ctx):
    """パッケージマネージャーのサブコマンドかスクリプト名から始まる語の並び"""
    if rest[0] in ("exec", "dlx", "x"):
        return scan_runner(rest[1:], ctx)
    if rest[0] in ("run", "run-script"):
        rest = rest[1:]
        while rest and rest[0].startswith("-"):
            rest = rest[1:]
        if not rest:
            return False
    name, extra = rest[0], [x for x in rest[1:] if x != "--"]
    found, known = False, False
    for p in sorted(x for x in ctx.places if x):
        pkg = next((d for d in ancestors(p) if os.path.isfile(os.path.join(d, "package.json"))), None)
        try:
            scripts = json.loads(read(os.path.join(pkg, "package.json")) or "{}").get("scripts", {}) if pkg else {}
            bodies = [scripts.get(x) for x in (name, "pre" + name, "post" + name)]
        except (ValueError, AttributeError):
            continue
        if not isinstance(bodies[0], str):
            continue
        known = True
        for text in [bodies[0] + " " + shlex.join(extra)] + [x for x in bodies[1:] if isinstance(x, str)]:
            found |= scan_text(text, ctx._replace(places=frozenset([pkg])))
    if known:
        return found
    if name.startswith("prisma:migrate") and "reset" not in name:
        verify(ctx)
        return True
    return scan(rest, ctx)


def scan_make(args, ctx):
    k, targets, variables, makefile = 0, [], {}, None
    env, places = dict(ctx.env), ctx.places
    while k < len(args):
        a = args[k]
        m = ASSIGN.fullmatch(a)
        if m:
            env[m.group(1)] = variables[m.group(1)] = m.group(2)
        elif a in ("--dry-run", "--just-print", "--recon", "--question", "--help", "--version"):
            return False
        elif a.startswith("--"):
            name, eq, value = a.partition("=")
            if name in ("--directory", "--file", "--makefile", "--include-dir", "--old-file", "--what-if", "--eval") and not eq:
                k += 1
                value = args[k] if k < len(args) else ""
            if name == "--directory":
                places = frozenset(resolve(p, value) for p in places)
            elif name in ("--file", "--makefile"):
                makefile = value
        elif a.startswith("-"):
            # 短いオプションの束。引数を取る文字の後ろは値なので、文字として読まない
            for j, c in enumerate(a[1:], 2):
                if c in "nqhv":
                    return False
                if c in "CfIoWE":
                    value = a[j:]
                    if not value:
                        k += 1
                        value = args[k] if k < len(args) else ""
                    if c == "C":
                        places = frozenset(resolve(p, value) for p in places)
                    elif c == "f":
                        makefile = value
                    break
                if c in "Ojl":
                    if c != "O" and not a[j:] and re.fullmatch(r"[\d.]+", args[k + 1] if k + 1 < len(args) else ""):
                        k += 1
                    break
        else:
            targets.append(a)
        k += 1
    ctx = ctx._replace(env=env, places=places)
    found = False
    for p in sorted(places, key=str):
        names = [makefile] if makefile else ["GNUmakefile", "makefile", "Makefile"]
        text = next((x for x in (read(os.path.join(p, n)) for n in names) if x is not None), None) if p else None
        if text is None:
            if KNOWN_TARGETS & set(targets):
                raise Deny("place")
            continue
        found |= scan_makefile(text, targets, variables, ctx._replace(places=frozenset([p])))
    return found


def scan_makefile(text, targets, given, ctx):
    variables, rules, current = {}, {}, []
    for line in text.replace("\\\n", " ").split("\n"):
        if line.startswith("\t"):
            for t in current:
                rules[t][1].append(line)
            continue
        m = re.match(r"(?:export\s+|override\s+)*([A-Za-z_][\w.-]*)\s*(?:\?|::?|\+)?=\s*(.*)$", line)
        if m:
            variables[m.group(1)] = m.group(2)
            continue
        m = re.match(r"([^\s#=:][^#=:]*?)\s*::?(?!=)(.*)$", line)
        if m:
            prereqs, _, inline = re.split(r"\s##?\s", m.group(2))[0].partition(";")
            current = expand(m.group(1), variables).split()
            for t in current:
                rule = rules.setdefault(t, ([], []))
                rule[0].append(prereqs)
                if inline.strip():
                    rule[1].append(inline)
    # make の変数は環境変数より優先される。ターゲット固有の変数（go: DB_PORT := …）も含めて行で探す
    if any(key not in given and re.search(r"^[^\t#]*\b" + key + r"\s*[:?+!]*=", text, re.M) for key in KEYS):
        ctx = ctx._replace(wrapped=True)
    variables.update(given)
    if not targets:
        # ターゲット無しの make は .DEFAULT_GOAL か、最初のターゲットを動かす
        goal = re.search(r"^\.DEFAULT_GOAL\s*[:?]*=\s*(\S+)", text, re.M)
        targets = [goal.group(1)] if goal else [t for t in rules if not t.startswith(".") and "%" not in t][:1]
    found, seen, queue = False, set(), list(targets)
    while queue:
        t = queue.pop()
        if t in seen or t not in rules:
            continue
        seen.add(t)
        prereqs, recipe = rules[t]
        # $(if …) はどちらの枝も前提とみなす（語を全部拾い、ターゲットにあるものだけを辿る）
        queue.extend(re.findall(r"[\w./-]+", expand(" ".join(prereqs), variables)))
        for line in recipe:
            line = re.sub(r"^[\s@+-]+", "", expand(line, variables)).replace("$$", "$")
            try:
                found |= scan_text(line, ctx)
            except ValueError:
                if DEPLOY_TEXT.search(line):
                    verify(ctx._replace(wrapped=True))
    return found


def expand(text, variables):
    for _ in range(5):
        new = re.sub(r"\$[({]([A-Za-z_][\w.-]*)[)}]",
                     lambda m: "make" if m.group(1) == "MAKE" else variables.get(m.group(1), "_"), text)
        if new == text:
            break
        text = new
    return text


def reason(d):
    port = d.port or "<枠のポート>"
    front = "DB_HOST=localhost DB_PORT=" + port
    example = f"例: {front} pnpm exec prisma migrate deploy（流そうとしたコマンドの直前に、同じ前置きを付ける）"
    form = f"次の操作: {front} を、prisma・pnpm・make などの起動の直前に文字どおり付けて流し直してください。\n{example}"
    why = {
        "target": f"{form}\n理由: 接続先が、この worktree のローカルの枠（localhost:{port}）と確かめられません。前置きが無いと .env の接続先に流れます。"
                  "前の export・変数の値・外側の bash -c の前置きは確かめられません。",
        "wrapped": f"次の操作: 包みを外し、{front} を起動の直前に付けて流してください。make のターゲットの中の docker のように外せない包みなら、"
                   f"通る形は無いのでユーザーに頼んでください。\n{example}\n"
                   "理由: docker・ssh・sudo・dotenv・オプション付きの env などの包みの中では、前置きの接続先が使われると確かめられません。",
        "args": f"次の操作: --schema 以外の引数を外してください（--config などは接続先を変えられます）。\n{example}\n"
                "理由: 余分な引数があると、前置きの接続先が使われると確かめられません。",
        "place": f"{form}\n理由: 実行する worktree の枠が 1 つに決まりません。コマンドの先頭に cd <その worktree の v2 の絶対パス> && を置いてください。",
        "noslot": "次の操作: backend の worktree の v2 で流してください（枠は make slot-assign で作り、make slot-show で確かめられます）。"
                  "別の repo の DB なら、通る形は無いのでユーザーに頼んでください。\n"
                  "理由: この場所にローカルの枠の設定（project/dresscode-local-compose/local-slot.mjs）が見つかりません。",
        "badport": "次の操作: make slot-show で枠を確かめてください。\n理由: 枠の設定の DC_LOCAL_POSTGRES_PORT がポート番号ではありません。",
        "listener": f"次の操作: localhost:{port} で待ち受けているものを lsof -nP -iTCP:{port} -sTCP:LISTEN で確かめ、ユーザーに報告してください。\n"
                    "理由: 枠のポートの待ち受けが Docker ではありません。踏み台のトンネルなら、外の DB に適用されます。",
        "lsof": f"次の操作: lsof -nP -iTCP:{port} -sTCP:LISTEN が動くかを確かめてください。\n理由: 枠のポートの待ち受けを確かめられません。",
    }[d.why]
    return why + "\nローカルの枠でない DB に流す必要があるときは、AI は流さず、ユーザーに自分の端末での実行を頼んでください。"


start = resolve(os.path.normpath(CWD), WORKDIR) if WORKDIR else os.path.normpath(CWD)
base = Ctx({}, False, frozenset([start]), 0)
try:
    try:
        scan_text(CMD, base)
    except ValueError:
        # shlex が解析を諦める引用（$'a\'b' など。bash は受け付ける）。語に割り直し、途中から始まる deploy を探す
        words = re.findall(r"[^\s;&|()<>'\"`]+", CMD)
        for i, x in enumerate(words):
            if is_prisma(x) or os.path.basename(x) in RUNNERS | MANAGERS | MAKES:
                scan(words[i:], base._replace(wrapped=True))
    print("PASS")
except Deny as d:
    print("DENY")
    print(reason(d))
PY

verdict=$(CMD="$COMMAND" CWD="$CWD" WORKDIR="$WORKDIR" \
    LOCK_CONF="${HEAVY_LOCK_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gamonges-prompt/heavy-lock}/lock.conf" \
    python3 -c "$CLASSIFY" 2>/dev/null) || verdict=""
case "$verdict" in
    PASS) exit 0 ;;
    DENY$'\n'*) reason="${verdict#DENY$'\n'}" ;;
    *) reason="理由: prisma migrate deploy の接続先の検査（$(basename "$0")）が動きませんでした。make やパッケージのスクリプトから deploy に届くかを確かめられないので止めています。
次の操作: python3 が動くかを確かめ、ユーザーに報告してください。" ;;
esac

jq -n --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
exit 0
