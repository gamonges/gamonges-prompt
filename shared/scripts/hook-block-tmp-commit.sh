#!/usr/bin/env bash
# PreToolUse hook: tmp/ コミット、および git add . / -A / --all を block する（確認は出さない。Claude・Codex とも deny）
# 公式: https://code.claude.com/docs/en/hooks
# matcher: "Bash" 限定で settings.json から登録
#
# scope 限定: 静的に判定可能な範囲のみ扱う。
#   - 直接の `git add ...` (含む `cd foo && git add ...`) は deny
#   - git commit の時点で、commit する repo の staged（パス指定ならそのパス）に tmp/ があれば deny
#   - 中身を読めない git add（bash -c / eval / xargs / 引数の $・glob）と git commit が同じ Bash 呼び出しにあれば deny。
#     PreToolUse は呼び出しの実行前に 1 回だけ走るので、同じ呼び出しで add した後の staged を確かめられない
#   - commit を含まない wrapper の git add は通す（commit の時点で確かめる）。実行先を確定できない commit は見ない

set -euo pipefail

INPUT=$(cat)
# malformed JSON は silent miss を生むため非ゼロ終了して可観測化
# オブジェクトでない入力（配列・tool_input が false 等）も止める。jq -e . は通し、後続の jq が exit 5 で落ちて素通しする
if ! echo "$INPUT" | jq -e 'type == "object" and ((.tool_input | type) | . == "object" or . == "null")' >/dev/null 2>&1; then
  echo "$(basename "$0"): malformed input JSON" >&2
  exit 2
fi
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // ""')

if [[ -z "$COMMAND" ]]; then
  exit 0
fi

# パターン照合はすべてここを通す。grep -q / head -1 のように読み手が早期終了すると、
# 書き手（echo）がまだ書いている途中なら SIGPIPE で死んで 141 を返し、set -o pipefail (:L12)
# がパイプライン全体を 141 にする。マッチしているのに if が偽になり、ガードが黙って開く。
# 実測では改行を含む 120 KB の COMMAND で tmp/ の git add が素通しした（パイプバッファは 64 KB）。
#
# 「echo は builtin だから SIGPIPE を受けない」は成立しない。bash はパイプラインの builtin も
# サブシェルとして fork するため、外部コマンドと同じく死ぬ。
# grep -c は入力を読み切るので SIGPIPE が起きず、|| true で「マッチ 0 件 = exit 1」も吸収する
matches() {  # $1=入力, $2=拡張正規表現
  [[ "$(printf '%s\n' "$1" | grep -cE "$2" || true)" -gt 0 ]]
}

# contract-link と同じ定義。git -C <path> add のように git とサブコマンドの間にグローバルオプションが入る形を拾うため
PATH_ARG='("[^"]*"|'"'"'[^'"'"']*'"'"'|(\\.|[^[:space:]\\])+)'
GIT_GLOBAL_OPT="(-[Cc][[:space:]]+$PATH_ARG|--[^[:space:]]+)"
GIT_ADD="git[[:space:]]+(${GIT_GLOBAL_OPT}[[:space:]]+)*add"

# 直接の git add の deny を先に判定する（add の時点で確定する deny）
# (1) 直接 git add コマンド (コマンド境界考慮: 先頭 or `;` `&&` `||` `|` の後)。git add の出現ごとの引数を
#     1 行ずつ取り出し（`&&` / `;` / `|` 境界で打ち切り、前後にスペースを付けて引数境界を統一）、まとめて判定する。
#     出現ごとにループすると 1 件あたり数プロセスを起動し、多数の句で hook の timeout に掛かる（= 素通し）
block=0
if matches "$COMMAND" "(^|[;&|]|&&|\\|\\|)[[:space:]]*${GIT_ADD}([[:space:]]|\$)"; then
  ARGS=$(echo "$COMMAND" | grep -oE "(^|[;&|]|&&|\\|\\|)[[:space:]]*${GIT_ADD}[^;&|]*" || true)
  ARGS=$(printf '%s\n' "$ARGS" | sed -E "s/^.*${GIT_ADD}[[:space:]]*/ /; s/\$/ /")
  # 以下のいずれかに該当すれば block:
  #   - tmp/ パスを含む (但し pathspec exclusion `:!tmp/` を含む git add は除外。除外は git add の出現ごと)
  #   - 引数に単独の . / -A / --all (全変更追加)
  tmp_hits=$(printf '%s\n' "$ARGS" | grep -E '(^|[[:space:]])tmp/' | grep -cvF ':!tmp/' || true)
  if [[ "${tmp_hits:-0}" -gt 0 ]] || matches "$ARGS" '[[:space:]](\.|-A|--all)[[:space:]]'; then
    block=1
  fi
fi

if [[ $block -eq 1 ]]; then
  cat <<EOF
{
  "hookSpecificOutput": {
    "hookEventName": "PreToolUse",
    "permissionDecision": "deny",
    "permissionDecisionReason": "tmp/ 配下、もしくは 'git add .' / 'git add -A' / 'git add --all' はコミット禁止です。対象ファイルを明示的に指定してください (CLAUDE.md の Git ルール準拠)。"
  }
}
EOF
  # opt-in trace: CLAUDE_CODE_HOOK_TRACE 環境変数が定義されている時のみログ出力
  if [[ -n "${CLAUDE_CODE_HOOK_TRACE:-}" ]]; then
    mkdir -p ~/.claude/logs
    echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $(basename "$0") matched=true decision=deny" >> ~/.claude/logs/hook-trace.log
  fi
  exit 0
fi

# (2) git commit の時点の検査。判定は python に任せる。
#     python の失敗は deny に倒す（tmp/ の commit 禁止は確認ではなく規則なので、読めないときは書き直してもらう）。
#     プログラムはコマンド置換の外で読む（bash 3.2 は $(...) の中のヒアドキュメントのバッククォートで構文エラーになる）。
#     python のソースの行に長い日本語を書かない（macOS の python 3.9 が偽の UTF-8 エラーを出す）
#     前段は緩く取る（引用符・バックスラッシュ・改行を除いて git と commit の語を含むか）。正規表現で絞ると、
#     /usr/bin/git commit・"git" commit・git -p commit が python に届かない。除くのは tr で行い、失敗したら python に回す
COMMIT_PROBE=$(printf '%s' "$COMMAND" | tr -d '\n"\\'"'") || COMMIT_PROBE="git commit"
if [[ "$COMMIT_PROBE" != *git* || "$COMMIT_PROBE" != *commit* ]]; then
  exit 0
fi
read -r -d '' CLASSIFY_COMMIT <<'PY' || true
import os, re, shlex, subprocess

# 実行先の解決（cd・-C・1 回だけの代入）と、walk()・segments() は hook-confirm-destructive-git.sh の複製。
# 共通ファイルを source しない方針のため、同じ入力の表（test-guardrails.sh の EXD_ROWS）を両方に当てて揃える
SEPARATORS = {";", "&", "&&", "|", "||", "(", ")"}
SHELL_KEYWORDS = {"if", "then", "elif", "else", "fi", "do", "done", "while", "until", "for", "case", "esac",
                  "{", "}", "!", "time"}
PREFIXES = {"nohup", "command"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "fish"}
WRAPPERS = {"sudo", "env", "command", "exec", "nohup", "nice", "timeout", "gtimeout", "caffeinate", "stdbuf",
            "unbuffer", "doas", "flock", "time"}
# git のグローバルオプションのうち、値を別の語に取るもの
GIT_VALUE_OPTS = {"-c", "--config-env", "--git-dir", "--work-tree", "--namespace", "--exec-path"}
# git commit のオプションのうち、値を別の語に取るもの（パス指定と取り違えない）
COMMIT_VALUE_OPTS = {"-m", "-F", "-C", "-c", "-t", "--message", "--file", "--reuse-message", "--reedit-message",
                     "--fixup", "--squash", "--author", "--date", "--cleanup", "--template", "--trailer",
                     "--pathspec-from-file"}
MAX_DEPTH = 5


class Block(Exception):
    pass


def git(d, *args):
    # 失敗は例外にせず値で返す（hook は必ず exit 0 で終える）
    try:
        r = subprocess.run(["git", "-C", d, *args], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None, ""
    return r.returncode, r.stdout


def close_paren(s, k):
    # s[k] は "(" 。算術式の中は引用もヒアドキュメントも無いので、括弧だけを数える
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
    """ヒアドキュメントの本文を除き、コマンド置換の中身を取り出す。
    戻り値: (読み終えた位置, 本文を除いた文字列, 置換の中身の並び, 引用無しのヒアドキュメントの本文の並び)。
    ヒアドキュメントの本文は実行されない。先に除かないと、コミットメッセージの行を push と読む。
    コマンド置換は二重引用の中でも実行されるが、shlex では 1 つの語になるので、中身を取り出して読む。
    stop は $( の中を読むとき（対応する ) で止まる）。dq は二重引用の中として読む"""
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
                # 終端の行が無ければ、bash と同じく入力の終わりまでを本文にする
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


def segments(cmd):
    # 行の継続はシェルの意味どおり語をつなぐ（空白にすると pu\⏎sh が 2 語に分かれる）。改行もコマンドの区切り
    cmd = cmd.replace("\\\n", "").replace("\n", " ; ")
    # fd はリダイレクトの記号と隣り合うときだけ。shlex の後では隣り合っていたかが分からず、refspec の数字を捨ててしまう
    cmd = re.sub(r"(?:(?<=[\s;&|()])|^)\d+(?=[<>])", "", cmd)
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    # 語の途中の # をコメントにしない（feat#x main の main を捨てない）
    lex.commenters = ""
    segs, cur, skip = [], [], False
    for t in lex:
        if skip:
            skip = False
        elif re.fullmatch(r"[<>&]*[<>][<>&]*", t):
            skip = True
        elif t in SEPARATORS or set(t) <= set(";&|()"):
            segs.append(cur); cur = []
        else:
            cur.append(t)
    segs.append(cur)
    return segs


def assignment(t):
    m = re.fullmatch(r"([A-Za-z_][A-Za-z0-9_]*)=.*", t, re.S)
    return m.group(1) if m else None


def shell_script(args):
    # bash -c '<script>'（-lc などのまとめ書きを含む）の <script>。-c が無ければ None
    for idx, a in enumerate(args):
        if a == "--" or not a.startswith("-"):
            return None
        if not a.startswith("--") and "c" in a[1:]:
            return args[idx + 1] if idx + 1 < len(args) else None
    return None


def literal_vars(cmd):
    # コマンド中でちょうど 1 回、単独の代入（NAME=値・export NAME=値）で値に $ やバッククォートを含まないものだけ。
    # for・read・select で回す名前と、+= で足す名前は展開しない（実行時の値が代入と違いうる）
    counts, values = {}, {}
    try:
        segs = segments(walk(cmd)[1])
    except ValueError:
        return {}
    for seg in segs:
        words = seg[1:] if seg and seg[0] in ("export", "local", "declare", "typeset", "readonly") else seg
        if not words or not all(assignment(w) for w in words):
            continue
        for w in words:
            name, _, value = w.partition("=")
            counts[name] = counts.get(name, 0) + 1
            values[name] = value
    out = {}
    for name, n in counts.items():
        value = values[name]
        if n != 1 or re.search(r"[$`]", value) or name.endswith("+"):
            continue
        if re.search(rf"(^|[\s;&|(])(for|read|select)\s+(-\S+\s+)*{re.escape(name)}\b", cmd):
            continue
        out[name] = value
    return out


VARS = {}


def expand(t):
    # $NAME・${NAME} を VARS で展開する。展開できない $・バッククォートが残れば None
    t = re.sub(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)",
               lambda m: VARS.get(m.group(1) or m.group(2), m.group(0)), t)
    if re.search(r"[$`]", t):
        return None
    return os.path.expanduser(t)


def move(here, target, keep):
    # here: 実行先の候補の集合（None は不明）。keep はサブシェル・パイプで移動の有無が 2 通りありうるとき
    t = expand(target) if target not in (None, "-") else None
    if t is None:
        return None
    if os.path.isabs(t):
        new = {os.path.normpath(t)}
    elif here is None:
        return None
    else:
        new = {os.path.normpath(os.path.join(h, t)) for h in here}
    if keep:
        return None if here is None else frozenset(here | new)
    return frozenset(new)




# cd を確定とみなさない制御の語（中の cd は実行されないことがある）
CONTROL = {"if", "then", "elif", "else", "while", "until", "for", "case", "do", "{"}


def segments_seps(cmd):
    # segments() と同じ分け方で、各セグメントの直前の区切り（先頭は None。改行は ;）も返す
    cmd = cmd.replace("\\\n", "").replace("\n", " ; ")
    cmd = re.sub(r"(?:(?<=[\s;&|()])|^)\d+(?=[<>])", "", cmd)
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    segs, cur, skip, sep = [], [], False, None
    for t in lex:
        if skip:
            skip = False
        elif re.fullmatch(r"[<>&]*[<>][<>&]*", t):
            skip = True
        elif t in SEPARATORS or set(t) <= set(";&|()"):
            segs.append((sep, cur))
            cur, sep = [], t
        else:
            cur.append(t)
    segs.append((sep, cur))
    return segs


def is_tmp(rel):
    return rel == "tmp" or rel.startswith("tmp/")


def commit_paths(args):
    # 戻り値: (--include の有無, パス指定)。パス指定は無ければ None、読めない形（$・glob・ファイルからの指定）は "?"
    paths, i, include = [], 0, False
    while i < len(args):
        a = args[i]
        if a == "--":
            paths.extend(args[i + 1:])
            break
        if a.startswith("--"):
            name = a.partition("=")[0]
            if name == "--pathspec-from-file":
                return include, "?"
            include = include or name == "--include"
            if name in COMMIT_VALUE_OPTS and "=" not in a:
                i += 1
        elif a.startswith("-") and len(a) > 1:
            # -am x・-mx のまとめ書き。値を取る文字の後ろが空なら次の語が値
            for j, ch in enumerate(a[1:], start=1):
                include = include or ch == "i"
                if "-" + ch in COMMIT_VALUE_OPTS:
                    if j == len(a) - 1:
                        i += 1
                    break
        else:
            paths.append(a)
        i += 1
    if not paths:
        return include, None
    if any(re.search(r"[$`*?\[]", p) for p in paths):
        return include, "?"
    return include, paths


def check_commit(where, args):
    # 実行先が不明な commit は見ない（確定できないことでは止めない）
    if not where:
        return
    include, paths = commit_paths(args)
    for c in sorted(where):
        rc, top = git(c, "rev-parse", "--show-toplevel")
        if rc != 0 or not top.strip():
            continue
        top = top.strip()
        rc, prefix = git(c, "rev-parse", "--show-prefix")
        prefix = prefix.strip() if rc == 0 else ""
        if isinstance(paths, list):
            # パスは実行先から repo のルート相対に直し、ルート直下と実行先の直下の両方で照合する
            for p in paths:
                # realpath で揃える（macOS の /var と /private/var のような symlink の違いで、ルートの外と読まない）
                rel = os.path.relpath(os.path.realpath(os.path.join(c, p)), os.path.realpath(top))
                if not rel.startswith(".."):
                    hit_tmp(rel, prefix)
            # --include は指定したパスに加えて staged も commit する。パス指定だけなら staged の他のファイルは入らない
            if not include:
                continue
        rc, names = git(top, "diff", "--cached", "--name-only", "-z")
        if rc != 0:
            raise Block("FAIL:git diff --cached")
        for name in names.split("\0"):
            if name:
                hit_tmp(name, prefix)


def hit_tmp(name, prefix):
    # name は repo のルート相対。ルート直下の tmp/ と、commit したディレクトリ（prefix）の直下の tmp/ を止める
    if is_tmp(name) or (prefix and name.startswith(prefix) and is_tmp(name[len(prefix):])):
        raise Block(f"TMP:{name}")


def git_args(seg, k):
    # git の後ろのグローバルオプションを読み、(サブコマンドの位置, -C の並び) を返す
    i, cs = k + 1, []
    while i < len(seg) and seg[i].startswith("-"):
        if seg[i] == "-C" and i + 1 < len(seg):
            cs.append(seg[i + 1])
            i += 2
        elif seg[i] in GIT_VALUE_OPTS:
            i += 2
        else:
            i += 1
    return i, cs


def scan(cmd, depth=0, here=None):
    # 戻り値: (読めない git add の形 or None, git commit の (実行先, 引数) の並び)
    if depth > MAX_DEPTH:
        raise Block("FAIL:入れ子が深い")
    _, stripped, subs, bodies = walk(cmd)
    opaque, commits = None, []
    for sub in subs:
        o, c = scan(sub, depth + 1, here)
        opaque, commits = opaque or o, commits + c
    for body in bodies:
        for sub in walk(body, dq=True)[2]:
            o, c = scan(sub, depth + 1, here)
            opaque, commits = opaque or o, commits + c
    keep = bool(re.search(r"[()]|(?<![|&>])[|&](?![|&>])", stripped))
    pairs = segments_seps(stripped)
    # cd を確定とみなすのは、列の先頭か ; の後の cd で、制御の語と || が無いときだけ（destructive-git と同じ規則）
    control = any(sep == "||" for sep, _ in pairs) or any(t in CONTROL for _, seg in pairs for t in seg)
    for sep, seg in pairs:
        k = 0
        while k < len(seg) and (assignment(seg[k]) or seg[k] in SHELL_KEYWORDS
                                or (seg[k] in PREFIXES and k + 1 < len(seg) and not seg[k + 1].startswith("-"))):
            k += 1
        if k >= len(seg):
            continue
        head, rest = os.path.basename(seg[k]), seg[k + 1:]
        if head in ("cd", "pushd", "popd"):
            sure = sep in (None, ";") and not control and not keep
            here = None if head == "popd" else move(here, rest[0] if rest else None, not sure)
            continue
        if head in SHELLS or head == "eval":
            script = shell_script(rest) if head in SHELLS else " ".join(rest)
            if script is not None:
                o, c = scan(script, depth + 1, here)
                commits += c
                opaque = opaque or o
                if re.search(r"(^|[\s;&|(])git\s+(\S+\s+)*add(\s|$)", script):
                    opaque = opaque or (f"{head} -c" if head in SHELLS else "eval")
            continue
        words = [os.path.basename(w) for w in seg[k:]]
        if head == "xargs":
            if "git" in words and "add" in words[words.index("git"):]:
                opaque = opaque or "xargs"
            continue
        while k < len(seg) and words[0] in WRAPPERS:
            # ラッパー（sudo・env・timeout 等）の後ろの git を探す（値を取るオプションを持つので名前で探す）
            nxt = next((m for m in range(k + 1, len(seg)) if os.path.basename(seg[m]) == "git"), None)
            if nxt is None:
                break
            k = nxt
            words = [os.path.basename(w) for w in seg[k:]]
        if not words or words[0] != "git":
            continue
        i, cs = git_args(seg, k)
        sub = seg[i] if i < len(seg) else ""
        if sub == "add":
            if any(re.search(r"[$`*?\[]", w) for w in seg[i + 1:]):
                opaque = opaque or "git add の引数の展開"
        elif sub == "commit":
            where = here
            for p in cs:
                where = move(where, p, False)
            commits.append((where, seg[i + 1:]))
    return opaque, commits


try:
    CMD, CWD, CODEX = os.environ["CMD"], os.environ.get("CWD", ""), os.environ.get("IS_CODEX") == "1"
    VARS = literal_vars(CMD)
    # Codex の workdir は見えないが、commit の検査は cwd の repo も見る（見る repo が増えても通すものは増えない）。
    # push の判定（hook-confirm-destructive-git.sh）は通す側なので、Codex の初期値は None のまま
    opaque, commits = scan(CMD, here=None if not CWD else frozenset({os.path.normpath(CWD)}))
    if commits and opaque:
        raise Block(f"OPAQUE:{opaque}")
    for where, args in commits:
        check_commit(where, args)
except Block as e:
    print(e)
except ValueError as e:
    print(f"FAIL:{e}")
else:
    print("pass")
PY
CWD=$(echo "$INPUT" | jq -r '.cwd // ""')
IS_CODEX=0
if echo "$INPUT" | jq -e 'has("turn_id")' >/dev/null 2>&1; then IS_CODEX=1; fi
if ! verdict=$(CMD="$COMMAND" CWD="$CWD" IS_CODEX="$IS_CODEX" python3 -c "$CLASSIFY_COMMIT" 2>/dev/null) \
  || [[ -z "$verdict" ]]; then
  verdict="FAIL:python3"
fi
case "$verdict" in
  pass) exit 0 ;;
  OPAQUE:*) REASON="git add の対象を読めない形（${verdict#OPAQUE:}）と git commit が同じ Bash 呼び出しにあります。PreToolUse は実行前に 1 回だけ判定するので、add した後の staged を確かめられません。add と commit を別々の Bash 呼び出しに分けてください（commit の時点で staged の tmp/ を確かめます）。" ;;
  TMP:*) REASON="commit する repo の staged に tmp/ のファイルがあります（${verdict#TMP:}）。tmp/ はコミット禁止です。git restore --staged <path> で外してから commit してください (CLAUDE.md の Git ルール準拠)。" ;;
  *) REASON="tmp/ の commit の判定に失敗しました（${verdict#FAIL:}）。cd と git commit を分けるなど、単純な形に書き直してください。" ;;
esac
jq -n --arg reason "$REASON" '{
  hookSpecificOutput: {
    hookEventName: "PreToolUse",
    permissionDecision: "deny",
    permissionDecisionReason: $reason
  }
}'
# opt-in trace: CLAUDE_CODE_HOOK_TRACE 環境変数が定義されている時のみログ出力
if [[ -n "${CLAUDE_CODE_HOOK_TRACE:-}" ]]; then
  mkdir -p ~/.claude/logs
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $(basename "$0") matched=true decision=deny reason=${verdict%%:*}" >> ~/.claude/logs/hook-trace.log
fi
exit 0
