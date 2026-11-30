#!/usr/bin/env bash
# PreToolUse hook: 外部へ本文・ファイル・認証情報を送る curl を ask 昇格する（本文なしの GET は通す）
# 公式: https://code.claude.com/docs/en/hooks
# matcher: "Bash" 限定で settings.json から登録
# permissions.ask の Bash(curl:*) は「localhost なら許可」を表せない（ルールに否定が無く、ask は allow より先に
# 評価される）ので、ask から外して本 hook で見る。送信・認証の印が無い（本文なしの GET）か、宛先がすべて
# ローカルなら何も出さず素通しにする。heredoc の本文と、シェル系以外の引用の中の「curl」は起動と読まない

set -euo pipefail

INPUT=$(cat)
# malformed JSON は silent miss を生むため非ゼロ終了して可観測化
# オブジェクトでない入力（配列・tool_input が false 等）も止める。jq -e . は通し、後続の jq が exit 5 で落ちて素通しする
if ! echo "$INPUT" | jq -e 'type == "object" and ((.tool_input | type) | . == "object" or . == "null")' >/dev/null 2>&1; then
  echo "$(basename "$0"): malformed input JSON" >&2
  exit 2
fi
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // ""')

# Codex は permissionDecision: "ask"（確認プロンプト）に未対応で、未対応の値は hook の失敗として
# 扱われ、操作が続行する（= ガードが黙って開く）。Codex の PreToolUse 入力は turn_id を持つ
# （Claude Code の入力には無い）ので、それで見分けて ask を deny に変え、確認をユーザーに戻す。
# 共通ファイルを source しない: source が失敗すると exit コードが 2 以外になり、ガードが黙って開く。
# 同じ関数を ask を返す hook に複製し、verify-skills.sh の対称性 check が存在を確かめる
decide_ask_or_deny() {  # $1=理由, $2=Codex で止めたときの次の行動（省略可）
  local decision="ask" reason="$1"
  if echo "$INPUT" | jq -e 'has("turn_id")' >/dev/null 2>&1; then
    decision="deny"
    reason="[要確認] ${reason} — Codex は確認プロンプトに未対応のため止めました。${2:-ユーザーに確認し、ユーザー自身に実行してもらってください。}"
  fi
  # trace に実際の判定を記録するため（Codex では deny）
  LAST_DECISION="$decision"
  jq -n --arg decision "$decision" --arg reason "$reason" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: $decision,
      permissionDecisionReason: $reason
    }
  }'
}

# curl の語を含まないコマンドは解析しない（日常の大半をここで返す）
if [[ "$COMMAND" != *curl* ]]; then
  exit 0
fi

# 既定の設定ファイル（curl が -q の無いときに読む）。送信・認証を足しうるので、あれば外部への curl を今どおり確かめる。
# 場所は CLAUDE_GUARDRAIL_CURLRC_PATHS（コロン区切り）で差し替えられる（テストで実ファイルに依存しないため）
CURLRC=""
if [[ -n "${CLAUDE_GUARDRAIL_CURLRC_PATHS+x}" ]]; then
  RC_CANDIDATES="$CLAUDE_GUARDRAIL_CURLRC_PATHS"
else
  RC_CANDIDATES="${CURL_HOME:+$CURL_HOME/.curlrc}:${XDG_CONFIG_HOME:+$XDG_CONFIG_HOME/curlrc}:${HOME:+$HOME/.curlrc}"
fi
while IFS= read -r rc_path; do
  if [[ -n "$rc_path" && -f "$rc_path" ]]; then
    CURLRC="$rc_path"
    break
  fi
done < <(printf '%s\n' "$RC_CANDIDATES" | tr ':' '\n')

# 判定は python3 の shlex で行う（引用・オプションの値を正規表現で追うと、値の中の語を宛先と取り違える）。
# 出力は pass か ask の理由の 1 行。python3 が落ちたときは ask に倒す（素通しにするとガードが黙って開く）。
# プログラムはコマンド置換の外で読む。bash 3.2 は $(...) の中のヒアドキュメントにあるバッククォートで
# 構文エラーになり、hook 全体が何も出さずに終わる（= 全件素通し）。
# python のソースの行に長い日本語を書かない（macOS の python 3.9 が偽の UTF-8 エラーを出す）
read -r -d '' CLASSIFY <<'PY' || true
import os, re, shlex

# 値を取るオプション。値を宛先と数えないために飛ばす
SHORT_VALUE = set("AbcCdDeEFHmoPQrtTuUwXyYz")
LONG_VALUE = {
    "--data", "--data-ascii", "--data-binary", "--data-raw", "--data-urlencode", "--json",
    "--header", "--proxy-header", "--request", "--user", "--user-agent", "--referer",
    "--output", "--output-dir", "--upload-file", "--dump-header", "--cookie", "--cookie-jar",
    "--form", "--form-string", "--write-out", "--max-time", "--connect-timeout", "--retry",
    "--retry-delay", "--retry-max-time", "--range", "--continue-at", "--cacert", "--capath",
    "--cert", "--key", "--cert-type", "--key-type", "--pass", "--oauth2-bearer",
    "--interface", "--local-port", "--limit-rate", "--max-filesize", "--max-redirs",
    "--trace", "--trace-ascii", "--stderr", "--unix-socket", "--abstract-unix-socket",
    "--aws-sigv4", "--variable", "--expect100-timeout", "--keepalive-time", "--quote",
    "--happy-eyeballs-timeout-ms", "--time-cond", "--speed-limit", "--speed-time",
    "--url-query", "--proxy-user", "--netrc-file", "--proxy-cert", "--proxy-key", "--proxy-pass",
}
# 宛先をローカルの外へ向け直せるオプション（値を取る）
REDIRECT = {"--proxy", "--preproxy", "--socks4", "--socks4a", "--socks5", "--socks5-hostname",
            "--connect-to", "--resolve", "--doh-url", "--dns-servers"}
# 本文・ファイルを送るもの
SEND_LONG = {"--data", "--data-ascii", "--data-binary", "--data-raw", "--data-urlencode", "--json",
             "--form", "--form-string", "--upload-file", "--url-query"}
SEND_SHORT = set("dFT")
# 認証情報を付けるもの
AUTH_LONG = {"--user", "--proxy-user", "--oauth2-bearer", "--aws-sigv4", "--cert", "--key",
             "--proxy-cert", "--proxy-key", "--proxy-pass",
             "--netrc", "--netrc-file", "--netrc-optional", "--cookie"}
AUTH_SHORT = set("uUEbn")
LOCATION = {"--location", "--location-trusted"}
# 秘密の名前の語。名前を camelCase・_・- で語に分け、語のどれかが一致すれば秘密（部分一致にしない。keyword・design・
# X-Author を止めないため）。ヘッダーとクエリで同じ表を使う
SECRET_WORDS = {"key", "apikey", "token", "secret", "password", "passwd", "auth", "authorization", "session", "sig",
                "signature", "cookie", "bearer", "jwt", "credential", "credentials"}
# 後ろに別のコマンドを取るもの。読み飛ばして、その後ろの curl・シェルを探す
WRAPPERS = {"sudo", "env", "command", "exec", "time", "nohup", "nice", "xargs",
            "timeout", "gtimeout", "caffeinate", "stdbuf", "unbuffer", "doas", "flock"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "fish"}
# 中の文字列をコマンドとして実行するもの（引用の中を読み直すのはこれだけ）
REMOTE = {"ssh", "su", "watch"}
SEPARATORS = {";", "&", "&&", "|", "||", "(", ")"}
MAX_DEPTH = 5


class Ask(Exception):
    pass


def is_local(host):
    host = host.lower().strip("[]")
    return (host == "localhost" or host.endswith(".localhost")
            or re.fullmatch(r"127(\.\d{1,3}){3}", host) is not None
            or host in ("::1", "0.0.0.0"))


def split_url(target):
    # (host or None, userinfo の有無, クエリの文字列)。$ や glob を含む host は解決できないので None
    rest = re.sub(r"^[A-Za-z][A-Za-z0-9+.-]*://", "", target)
    head, _, tail = rest.partition("?")
    query = tail.split("#", 1)[0]
    auth = re.split(r"[/#]", head, maxsplit=1)[0]
    if auth.count("@") > 1:
        return None, True, query
    userinfo = "@" in auth
    hostport = auth.rsplit("@", 1)[-1]
    if hostport.startswith("["):
        host = hostport.split("]", 1)[0] + "]"
    else:
        host = hostport.split(":", 1)[0]
    if not host or re.search(r"[$`{}\[\]*?]", host.strip("[]") if host.startswith("[") else host):
        return None, userinfo, query
    return host, userinfo, query


def secret_name(name):
    words = re.split(r"[_\-.\s]+", re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", name))
    return any(w.lower() in SECRET_WORDS for w in words if w)


def secret_query(query):
    return any(secret_name(p.split("=", 1)[0]) for p in query.split("&") if p)


def secret_header(value):
    if value.startswith("@"):
        return True
    name = value.split(":", 1)[0].strip()
    return "$" in name or secret_name(name)


HEREDOC_MARK = re.compile(r"__HD\d+__")


def check_curl(args, curlrc):
    # heredoc の目印（walk() が本文の代わりに置いた語）は宛先と数えない
    args = [a for a in args if not HEREDOC_MARK.fullmatch(a)]
    send = auth = location = False
    redirect, targets, i = None, [], 0
    disabled = bool(args) and args[0] in ("-q", "--disable")
    while i < len(args):
        a = args[i]
        if a == "--":
            targets.extend(args[i + 1:])
            break
        if a.startswith("--"):
            name, eq, value = a.partition("=")
            takes = name in LONG_VALUE or name in REDIRECT or name in ("--url", "--config")
            if takes and not eq:
                value = args[i + 1] if i + 1 < len(args) else ""
                i += 1
            # --expand- 付きは展開の値で宛先・クエリ・本文・ヘッダーが決まり、hook からは読めない
            if name.startswith("--expand-"):
                raise Ask("curl の --expand- 付きのオプションは送る内容を読めません")
            if name == "--config":
                raise Ask("curl の --config は送る内容を読めません")
            if name == "--url":
                targets.append(value)
            if name in REDIRECT:
                redirect = redirect or name
                if name == "--proxy" and "@" in value:
                    auth = True
            if name in SEND_LONG:
                send = True
            if name == "--request" and value.upper() not in ("GET", "HEAD"):
                send = True
            if name in AUTH_LONG:
                auth = True
            if name in ("--header", "--proxy-header") and secret_header(value):
                auth = True
            if name in LOCATION:
                location = True
        elif a.startswith("-") and len(a) > 1:
            for j, ch in enumerate(a[1:], start=1):
                if ch == "K":
                    raise Ask("curl の -K は送る内容を読めません")
                if ch in AUTH_SHORT:
                    auth = True
                if ch == "L":
                    location = True
                if ch in SHORT_VALUE or ch == "x":
                    value = a[j + 1:]
                    if not value:
                        value = args[i + 1] if i + 1 < len(args) else ""
                        i += 1
                    if ch in SEND_SHORT:
                        send = True
                    elif ch == "X" and value.upper() not in ("GET", "HEAD"):
                        send = True
                    elif ch == "H" and secret_header(value):
                        auth = True
                    elif ch == "x":
                        redirect = redirect or "-x"
                        auth = auth or "@" in value
                    break
        else:
            targets.append(a)
        i += 1
    hosts = []
    for t in targets:
        host, userinfo, query = split_url(t)
        auth = auth or userinfo or secret_query(query)
        hosts.append((t, host))
    remote = [t for t, h in hosts if h is None or not is_local(h)]
    if not (send or auth):
        if remote and curlrc and not disabled:
            raise Ask("RC:" + remote[0])
        return
    if not remote and not redirect and not location:
        return
    kind = "SEND" if send else "AUTH"
    if remote:
        raise Ask(f"{kind}:{remote[0]}")
    raise Ask(f"{kind}-REDIRECT:{redirect or '-L'}")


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
    """hook-confirm-destructive-git.sh の walk() の複製。heredoc の本文を除き、置換の中身を取り出す。
    本文は位置の目印 __HDn__ に置き換え、(本文, 引用の有無) を並べて返す（シェルに渡す本文だけを読むため）"""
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
                pending.append((delim, word != delim, dash, len(bodies) + len(pending)))
            out.append(f" __HD{len(bodies) + len(pending) - 1}__ " if delim else s[i:k])
            i = k
            continue
        if c == "\n" and pending:
            out.append(c)
            i += 1
            for delim, quoted, dash, _ in pending:
                body = []
                while i < n:
                    e = s.find("\n", i)
                    line = s[i:] if e < 0 else s[i:e]
                    i = n if e < 0 else e + 1
                    if (line.lstrip("\t") if dash else line) == delim:
                        break
                    body.append(line.lstrip("\t") if dash else line)
                bodies.append(("\n".join(body), quoted))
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


def segments(cmd):
    cmd = cmd.replace("\\\n", "").replace("\n", " ; ")
    cmd = re.sub(r"(?:(?<=[\s;&|()])|^)\d+(?=[<>])", "", cmd)
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    segs, cur, skip = [], [], False
    for t in lex:
        if skip:
            skip = False
        elif re.fullmatch(r"[<>&]*[<>][<>&]*", t):
            skip = True
        elif t in SEPARATORS or set(t) <= set(";&|()"):
            segs.append(cur)
            cur = []
        else:
            cur.append(t)
    segs.append(cur)
    return segs


def shell_script(args):
    # bash -c '<script>'（-lc などのまとめ書きを含む）の <script>。-c が無ければ None
    for idx, a in enumerate(args):
        if a == "--" or not a.startswith("-"):
            return None
        if not a.startswith("--") and "c" in a[1:]:
            return args[idx + 1] if idx + 1 < len(args) else None
    return None


def scan(cmd, curlrc, depth=0):
    if depth > MAX_DEPTH:
        raise Ask("curl を含むコマンドの入れ子が深すぎて解析できません")
    _, stripped, subs, bodies = walk(cmd)
    for sub in subs:
        scan(sub, curlrc, depth + 1)
    for body, quoted in bodies:
        # 引用無しの本文の中の置換は実行される
        if not quoted:
            for sub in walk(body, dq=True)[2]:
                scan(sub, curlrc, depth + 1)
    for seg in segments(stripped):
        k = 0
        while k < len(seg) and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", seg[k], re.S):
            k += 1
        names = [os.path.basename(w) for w in seg]
        # ラッパーを読み飛ばす（値を取るオプションを持つので、後ろの curl・シェルを名前で探す）
        via = []
        while k < len(seg) and names[k] in WRAPPERS:
            via.append(names[k])
            k = next((m for m in range(k + 1, len(seg))
                      if names[m] in ({"curl"} | SHELLS | REMOTE | {"eval"} | WRAPPERS)), len(seg))
        if k >= len(seg):
            continue
        head, rest = names[k], seg[k + 1:]
        if head == "curl":
            if "xargs" in via:
                raise Ask("xargs で起動する curl は宛先が標準入力から決まります")
            check_curl(rest, curlrc)
        elif head in SHELLS:
            script = shell_script(rest)
            if script is not None:
                if "xargs" in via and re.search(r"(^|[^\w-])curl([^\w-]|$)", script):
                    raise Ask("xargs で起動するシェルの中の curl は引数が標準入力から決まります")
                scan(script, curlrc, depth + 1)
            for w in rest:
                m = re.fullmatch(r"__HD(\d+)__", w)
                if m and int(m.group(1)) < len(bodies):
                    scan(bodies[int(m.group(1))][0], curlrc, depth + 1)
        elif head == "eval":
            scan(" ".join(rest), curlrc, depth + 1)
        elif head in REMOTE:
            # watch -n 1 curl …・ssh host curl … のように、別々の語で書いた curl もある
            if "curl" in names[k + 1:]:
                idx = names.index("curl", k + 1)
                check_curl(seg[idx + 1:], curlrc)
            for w in rest:
                if re.search(r"(^|[^\w-])curl([^\w-]|$)", w):
                    scan(w, curlrc, depth + 1)
        elif head == "find" and "curl" in names:
            idx = names.index("curl")
            end = next((n for n in range(idx, len(seg)) if seg[n] in (";", "+", "{}")), len(seg))
            check_curl([w for w in seg[idx + 1:end] if w != "{}"], curlrc)


try:
    scan(os.environ["CMD"], os.environ.get("CURLRC", ""))
except Ask as e:
    print(e)
except ValueError as e:
    print(f"PARSE:{e}")
else:
    print("pass")
PY
if ! verdict=$(CMD="$COMMAND" CURLRC="$CURLRC" python3 -c "$CLASSIFY" 2>/dev/null) || [[ -z "$verdict" ]]; then
  verdict="FAIL:"
fi

# 理由文は bash で組み立てる（python のソースに長い日本語を置かない）
SUFFIX="外部への送信・認証つきの curl は事前にユーザー確認が必要です（本文なしの GET とローカル宛ては確認なしで通します）。"
case "$verdict" in
  pass) exit 0 ;;
  SEND:*) REASON="curl が外部（${verdict#SEND:}）へ本文・ファイルを送ります。${SUFFIX}" ;;
  AUTH:*) REASON="curl が外部（${verdict#AUTH:}）へ認証情報を付けて送ります。${SUFFIX}" ;;
  SEND-REDIRECT:*|AUTH-REDIRECT:*) REASON="curl の ${verdict#*-REDIRECT:} は、送信・認証つきの要求をローカルの外へ向け直せます。${SUFFIX}" ;;
  RC:*) REASON="curl の既定の設定ファイル（${CURLRC}）が送信・認証を足しうるので、外部（${verdict#RC:}）への curl を確かめられません（-q で設定ファイルを読まなければ通します）。${SUFFIX}" ;;
  PARSE:*) REASON="curl を含むコマンドを解析できません（${verdict#PARSE:}）。${SUFFIX}" ;;
  FAIL:*) REASON="curl を含むコマンドの判定に失敗しました。${SUFFIX}" ;;
  *) REASON="${verdict}。${SUFFIX}" ;;
esac
decide_ask_or_deny "$REASON"
# opt-in trace: CLAUDE_CODE_HOOK_TRACE 環境変数が定義されている時のみログ出力
if [[ -n "${CLAUDE_CODE_HOOK_TRACE:-}" ]]; then
  mkdir -p ~/.claude/logs
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $(basename "$0") matched=true decision=${LAST_DECISION:-ask}" >> ~/.claude/logs/hook-trace.log
fi

exit 0
