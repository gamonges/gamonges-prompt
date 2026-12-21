#!/usr/bin/env python3
"""工程の証拠の報告ファイル（tmp/report.md）の CLI。

各工程の skill が終わるたびに節を 1 つ追記し（append）、検査（check）と判定（verdict）は
この CLI だけが報告ファイルを読む。書式の正典は shared/skills/brief/reference/report.md。

    evidence-report.py append  --skill <名前> [--artifact <p>]... (--cmd <c> --rc <n>)...|--no-cmd
                               [--claim "<[Read]|[grep]|[subagent]|[推測]> <文>"]... [--unverified <文>]...
                               [--title <題名>] [--plan <p> [--plan-hash <h>]] [--run <ID>]
                               [--verdict <値>] [--head <SHA> --range <k> --range-hash <h>]（verify）
                               [--delegated <コマンド>]...（verify。回さず CI に委ねたもの。あれば --no-cmd も書ける）
                               [--head <SHA>]（review。レビューした版。check --verify-pr が段 P の HEAD と照合する）
                               --value-contract <文書>（ask・design は必須。値の意味の契約の検査に落ちたら節を書かない）
    evidence-report.py check   [--require a,b] [--verify] [--verify-pr] [--remote]
    evidence-report.py verdict --skill review-plan --plan <p> --run <ID> [--plan-hash <h>]
    evidence-report.py verdict --skill plan-lgtm --plan <p> [--plan-hash <h>] [--after <ISO 8601>]
    evidence-report.py hash    --plan <p>
    evidence-report.py range                     # 今の節の数 k と節 1〜k の hash（段 P の検証役が最初に取る）
    evidence-report.py ci-delegated --range <k> --range-hash <h>  # 節 1〜k のうち段 P が回さず CI に委ねるコマンド
    evidence-report.py run-id
    evidence-report.py rotate

全サブコマンドに --file <path>（既定 tmp/report.md。相対パスは cwd から）。

終了コード: 0 成功 / 1 検査の欠け・該当なし / 2 引数不正 / 3 別のブランチの報告ファイル /
4 前提が成り立たない（detached HEAD・レビュー中に計画が変わった・検証役の HEAD や作業ツリー・
ls-remote の失敗）/ 5 想定外（捕まえていない例外。python の既定の rc=1 と取り違えないため）。理由は stderr に 1 行で、先頭に固定の語（該当なし: / 引数: /
別のブランチ: / 前提: / 想定外:）を置く。check の欠けだけは 1 件 1 行で stdout に `欠け: …` と出し、件数を stderr に出す。

/usr/bin/python3（3.9）でも動かす。標準ライブラリだけを使う。
"""

import argparse
import datetime
import fcntl
import hashlib
import importlib.util
import os
import re
import shlex
import subprocess
import sys
import uuid

LABELS = ("[Read]", "[grep]", "[subagent]", "[推測]")
PLAN_VERDICTS = ("LGTM", "要修正", "要再設計")
VERDICTS = {
    "review-plan": PLAN_VERDICTS,
    "plan-lgtm": PLAN_VERDICTS,
    "fix-lgtm-implement": PLAN_VERDICTS,
    "verify": ("PASS", "FAIL"),
}
# 標準の工程（append で書ける名前の基本の集合）
STANDARD = ("ask", "design", "review-plan", "plan-lgtm", "implement", "review", "fix-lgtm-implement")
# grill は任意の工程なので標準の工程（STANDARD）には数えず、節を書けるようにだけする
KNOWN = STANDARD + ("verify", "grill")
# 証拠の節を書く前に、値の意味の契約（shared/skills/brief/reference/value-contract.md）を検査する工程と対象のブロック。
# ask の research.md は追記型なので今回のブロック、design の計画は全体を見る
VALUE_CONTRACT_BLOCK = {"ask": "last", "design": "all"}
# 値の意味の契約を検査する文書は工程の主成果物に固定する（合格した別の文書を検査させて、欠けた成果物を完了扱いにさせないため）
VALUE_CONTRACT_DOC = {"ask": "tmp/research.md", "design": "tmp/plan.md"}
DASH = " — "
HEADER = re.compile(r"^## (\S+) — (\S+) — (.+)$")


class Fail(Exception):
    def __init__(self, rc, msg):
        super().__init__(msg)
        self.rc = rc
        self.msg = msg


def die(rc, msg):
    raise Fail(rc, msg)


# ============================================================ git と パス


def git(cwd, *args):
    p = subprocess.run(["git", "-C", cwd] + list(args), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       universal_newlines=True)
    return p.returncode, p.stdout.strip()


def report_dir(path):
    return os.path.dirname(os.path.realpath(os.path.abspath(path)))


def existing_dir(d):
    # tmp/ がまだ無いときは、在る親で repo を探す
    while not os.path.isdir(d):
        parent = os.path.dirname(d)
        if parent == d:
            break
        d = parent
    return d


def repo_root(report):
    rc, out = git(existing_dir(report_dir(report)), "rev-parse", "--show-toplevel")
    if rc != 0 or not out:
        die(4, "前提: 報告ファイルの置き場が git の repo の中にない（{}）".format(report))
    return os.path.realpath(out)


def current_branch(root):
    rc, out = git(root, "branch", "--show-current")
    if rc != 0 or not out:
        die(4, "前提: ブランチが無い（detached HEAD）。報告ファイルの題材の鍵が作れない（{}）".format(root))
    return out


def head_of(cwd):
    rc, out = git(cwd, "rev-parse", "HEAD")
    if rc != 0:
        die(4, "前提: HEAD を読めない（{}）".format(cwd))
    return out


def rel_to_root(root, path, what):
    a = os.path.realpath(os.path.abspath(path))
    if a != root and not a.startswith(root + os.sep):
        die(2, "引数: {} が報告ファイルの repo の外にある（{}）".format(what, path))
    return os.path.relpath(a, root)


def sha256_file(path):
    try:
        with open(path, "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()
    except OSError:
        die(2, "引数: 読めないファイル（{}）".format(path))


def clean(text):
    return re.sub(r"[\r\n\t]+", " ", text).strip()


def now_iso():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def parse_iso(text, what):
    if text.endswith("Z"):
        # 3.9 の fromisoformat は末尾の Z を読めない
        text = text[:-1] + "+00:00"
    try:
        t = datetime.datetime.fromisoformat(text)
    except ValueError:
        die(2, "引数: {} を ISO 8601 として読めない（{}）".format(what, text))
    if t.tzinfo is None:
        die(2, "引数: {} に時差が無い（{}）。+09:00 などを付ける".format(what, text))
    return t


def session_name():
    for k in ("ORCA_AGENT_SESSION_ID", "CLAUDE_CODE_SESSION_ID"):
        v = os.environ.get(k, "").strip()
        if v:
            return clean(v)
    return "unknown"


# ============================================================ ロック


class Lock:
    """報告ファイルと同じディレクトリの .report.lock を取る。

    報告ファイルの本体にロックを取らないのは、rotate で改名されると、待っていた追記が
    退避済みのファイルに書いてしまうため。取った後に元のパスを開き直す。
    """

    def __init__(self, report, exclusive):
        self.path = os.path.join(report_dir(report), ".report.lock")
        self.mode = fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH
        self.f = None

    def __enter__(self):
        d = os.path.dirname(self.path)
        if self.mode == fcntl.LOCK_SH and not os.path.isdir(d):
            return self
        os.makedirs(d, exist_ok=True)
        for _ in range(3):
            self.f = open(self.path, "a+")
            fcntl.flock(self.f, self.mode)
            # 取るまでの間にロックファイルが置き換わっていたら、別の inode を取っている。開き直す
            try:
                if os.fstat(self.f.fileno()).st_ino == os.stat(self.path).st_ino:
                    return self
            except FileNotFoundError:
                pass
            fcntl.flock(self.f, fcntl.LOCK_UN)
            self.f.close()
            self.f = None
        die(4, "前提: ロックファイル（{}）が取るたびに置き換わる".format(self.path))

    def __exit__(self, *exc):
        if self.f:
            fcntl.flock(self.f, fcntl.LOCK_UN)
            self.f.close()


# ============================================================ 読み取り


def read_text(path):
    try:
        with open(path, encoding="utf-8-sig") as f:
            return f.read()
    except FileNotFoundError:
        return None


def split_report(text):
    """(frontmatter の dict, 節の前の行, 節の list) を返す。節は {skill, time, session, raw, fields, lines}"""
    lines = text.split("\n")
    fm = {}
    i = 0
    if lines and lines[0] == "---":
        i = 1
        while i < len(lines) and lines[i] != "---":
            m = re.match(r"^([A-Za-z_]+):\s*(.*)$", lines[i])
            if m:
                fm[m.group(1)] = unquote(m.group(2))
            i += 1
        i += 1
    sections = []
    cur = None
    for line in lines[i:]:
        if line.startswith("## "):
            if cur:
                sections.append(cur)
            cur = {"head": line, "body": []}
        elif cur is not None:
            cur["body"].append(line)
    if cur:
        sections.append(cur)
    for s in sections:
        s["raw"] = "\n".join([s["head"]] + s["body"]).rstrip("\n")
        m = HEADER.match(s["head"])
        s["skill"], s["time"], s["session"] = (m.group(1), m.group(2), m.group(3)) if m else (None, None, None)
        s["fields"] = parse_fields(s["body"])
    return fm, sections


def parse_fields(body):
    """`- 名前: 値` と、その下の `  - 項目` を dict にする（値は str、項目は list）"""
    fields = {}
    key = None
    for line in body:
        m = re.match(r"^- ([^:：]+):\s?(.*)$", line)
        if m:
            key = m.group(1)
            fields[key] = {"value": m.group(2).strip(), "items": []}
            continue
        m = re.match(r"^  - (.*)$", line)
        if m and key:
            fields[key]["items"].append(m.group(1))
    return fields


def unquote(v):
    v = v.strip()
    if len(v) >= 2 and v[0] == "'" and v[-1] == "'":
        return v[1:-1].replace("''", "'")
    if len(v) >= 2 and v[0] == '"' and v[-1] == '"':
        return v[1:-1]
    return v


# knowledge.py の NEEDS_QUOTE と同じ規則（import しないのは、install 先で 2 つの配置がずれても動くため。
# 一致はテストで見る）
NEEDS_QUOTE = re.compile(r"""^$|^[\s\-?:,\[\]{}#&*!|>'"%@`]|: | #|[:\s]$""")


def yaml_value(v):
    if NEEDS_QUOTE.search(v):
        return "'" + v.replace("'", "''") + "'"
    return v


def load(report, root):
    """報告ファイルを読み、ブランチを確かめる。無ければ (None, None)"""
    text = read_text(report)
    if text is None:
        return None, None
    fm, sections = split_report(text)
    b = current_branch(root)
    if fm.get("branch") != b:
        die(3, "別のブランチ: 報告ファイルはブランチ {} の作業のもの（今は {}）。rotate で退避するかキャンセルする"
            .format(fm.get("branch") or "（無し）", b))
    return fm, sections


def plan_field(sec):
    """対象の計画の (パス, hash)。無ければ (None, None)"""
    f = sec["fields"].get("対象の計画")
    if not f:
        return None, None
    m = re.match(r"^`([^`]+)`\(sha256: ([0-9a-f]{64})\)$", f["value"])
    return (m.group(1), m.group(2)) if m else (None, None)


def range_of(sec):
    f = sec["fields"].get("確かめた範囲")
    if not f:
        return None, None
    m = re.match(r"^節 1〜(\d+)\(sha256: ([0-9a-f]{64})\)$", f["value"])
    return (int(m.group(1)), m.group(2)) if m else (None, None)


def range_hash(sections, k):
    joined = "\n".join(s["raw"] for s in sections[:k])
    return hashlib.sha256(joined.encode("utf-8")).hexdigest()


def norm_cmd(c):
    # 節に書くときと同じ形（照合も同じ形で行う）
    return clean(c).replace("`", "'")


CMD_ITEM = re.compile(r"^`(.*)` → 終了コード (-?\d+)$")

# 段 P が回さず CI に委ねる型検査: origin の owner/repo（小文字）→ 型検査を回すディレクトリ。
# backend は CI の PR の検査（pull-request-check-v2.yaml の typecheck）と hook-pr-local-checks の TYPECHECK が v2 の
# `pnpm run typecheck` を回し、worker-rules はローカルで型検査を流さないと決めている（メモリ不足）。hook は Claude Code の
# create-pr の後と、hook を経る gh pr ready の gate（今の head の検査記録を求める）で走る。Codex（hook が走らない）で作った
# PR・GitHub の画面から Ready にした PR では、Ready の後の CI まで型検査が走らないことがある（残るリスク）。
# 形を広げるときは、委ねる先が同じ形を回すことを確かめる（引数・置換・別のディレクトリは委ねる先が回していない）。
# 外から変える口（設定ファイル・環境変数）は置かない（段 P の照合を弱める口を増やさない）
CI_DELEGATED = {"standandforce/dresscode-backend": "v2"}
DELEGATED_FIELD = "CI に委ねた"
# verify の FAIL のうち、検証用の環境の不足（DB・設定）で落ちたコマンド。製品の欠陥の FAIL と分けて数えるための内訳で、
# 判定（PASS・FAIL）と期待の計算には使わない
ENV_FAILURE_FIELD = "環境の失敗"
# 許す語は委ねる先（CI・hook）が回すときの語に限る。同名の別スクリプト・委ねる先が付けない環境変数は、委ねる先と
# 違うものを回しうる。heavy-task-lock.sh は backend の v2 の script なので、cd v2 の後だけ
HEAVY_LOCK = "~/.claude/scripts/heavy-lock.sh"
LOCK_WRAPPERS = (HEAVY_LOCK, os.path.expanduser(HEAVY_LOCK))
CD_LOCK_WRAPPERS = ("scripts/heavy-task-lock.sh",)
# CI は CI=true の環境で、hook は設定の TYPECHECK=DRESSCODE_HEAVY_LOCK=0 pnpm run typecheck で回す
DELEGATED_ENV = ("CI=true", "DRESSCODE_HEAVY_LOCK=0")


def origin_slug(root):
    """origin の URL の小文字の owner/repo。github.com の ssh・https の形でなければ None"""
    rc, url = git(root, "remote", "get-url", "origin")
    if rc != 0 or not url:
        return None
    url = url.rstrip("/")
    if url.endswith(".git"):
        url = url[:-4]
    m = re.match(r"^(?:git@github\.com:|ssh://git@github\.com/|https://github\.com/)([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)$", url)
    return m.group(1).lower() if m else None


def delegable(root):
    """報告ファイルの repo が型検査を CI に委ねるなら、その型検査を回すディレクトリ。委ねないなら None"""
    return CI_DELEGATED.get(origin_slug(root) or "")


def ci_delegated(cmd, workdir):
    """cmd が workdir の `pnpm run typecheck` だけを回す形か（委ねる先が回す形に限る）"""
    # 置換・引用・エスケープは委ねない（引用の中の && を区切りと読み違えないため。節の形ではバッククォートが ' になる）
    if workdir is None or re.search(r"[$`'\"\\]", cmd):
        return False
    try:
        lx = shlex.shlex(cmd, posix=True, punctuation_chars=";&|")
        lx.whitespace_split = True
        # シェルの '#' は語の頭でだけコメントで、typecheck#x は別の script 名。捨てずに語に残し、形の照合で弾く
        lx.commenters = ""
        words = list(lx)
    except ValueError:
        return False
    parts = [[]]
    for w in words:
        if w == "&&":
            parts.append([])
        elif w and set(w) <= set(";&|"):
            return False
        else:
            parts[-1].append(w)
    if len(parts) > 2 or any(not p for p in parts):
        return False
    cd = len(parts) == 2
    if cd and parts[0] != ["cd", workdir]:
        return False
    last = parts[-1]
    while last and last[0] in DELEGATED_ENV:
        last = last[1:]
    wrappers = LOCK_WRAPPERS + (CD_LOCK_WRAPPERS if cd else ())
    if len(last) >= 2 and last[0] == "bash" and last[1] in wrappers:
        last = last[2:]
        if last and last[0].startswith("-"):
            return False
    if cd:
        return last in (["pnpm", "run", "typecheck"], ["pnpm", "typecheck"])
    return last in (["pnpm", "--dir", workdir, "run", "typecheck"], ["pnpm", "-C", workdir, "run", "typecheck"])


def delegated_of(sec):
    """verify の節の「CI に委ねた」の項目（コマンドの文字列）。未確認の欄は読まない"""
    out = []
    for item in sec["fields"].get(DELEGATED_FIELD, {}).get("items", []):
        m = re.match(r"^`(.*)`$", item)
        if m:
            out.append(m.group(1))
    return out


# 段 P が回すコマンドと、verify の PASS の期待を取る節。同じ集合にする（回す対象と期待の出どころがずれると、
# 回さない節の記録が期待になる）。verify の節は段 P の結果で、期待にしない（環境の不足の FAIL が次の期待になるため）
STAGE_P_SKILLS = ("implement", "fix-lgtm-implement")


def stage_p_cmds(sections):
    """段 P が回す対象の implement・fix-lgtm-implement のコマンド（重複を除いて出現順）"""
    return list(dict.fromkeys(c for sk, c, _ in recorded_cmds(sections) if sk in STAGE_P_SKILLS))


def expected_rcs(sections):
    """段 P の期待の終了コード {コマンド: 終了コード}。implement 系の節だけで、同じコマンドは最後の記録"""
    return {c: r for sk, c, r in recorded_cmds(sections) if sk in STAGE_P_SKILLS}


def recorded_cmds(sections):
    """[(skill, コマンド, 終了コード)] を節の順に返す"""
    out = []
    for s in sections:
        for item in s["fields"].get("コマンド", {}).get("items", []):
            m = CMD_ITEM.match(item)
            if m:
                out.append((s["skill"], m.group(1), int(m.group(2))))
    return out


def find_review_plan(sections, run):
    found = None
    for s in sections:
        if s["skill"] == "review-plan" and s["fields"].get("実行 ID", {}).get("value") == run:
            found = s
    return found


# ============================================================ append

# 未展開のプレースホルダ: <…>・<...>・ASCII 以外を含む <…>。2>&1・<(cmd)・Array<string> は通す。
# 引用の中は検索の文字列（展開済みのリテラル）とみなして見ない。引用の中に置いた未展開は見逃す。
# 改行・|・;・& をまたぐ <…> と、`< 入力 > 出力` の形（< の直後か > の直前が空白で、> の後に出力先がある）は
# リダイレクトとみなす。出力先の無い `< パス >` と、空白なしの `<資料.txt>out` は未展開として拒む
PLACEHOLDER = re.compile(r"<[^<>\n|;&]*(?:…|\.\.\.|[^\x00-\x7f])[^<>\n|;&]*>")
REDIRECT_TARGET = re.compile(r"\s*[^\s<>|;&]")
QUOTED = re.compile(r"'[^']*'|\"[^\"]*\"")


def has_placeholder(cmd):
    s = QUOTED.sub("''", cmd)
    for m in PLACEHOLDER.finditer(s):
        t = m.group(0)
        spaced = t[1].isspace() or t[-2].isspace()
        if not (spaced and REDIRECT_TARGET.match(s, m.end())):
            return True
    return False


def reject_placeholder(cmd):
    if has_placeholder(cmd):
        die(2, "引数: 未展開のプレースホルダがある（段 P が回せない。展開したコマンドを書く）（{}）".format(norm_cmd(cmd)))


def validate_append(a, root):
    skill = a.skill
    if skill not in KNOWN:
        die(2, "引数: 知らない skill（{}）。{} のどれか".format(skill, ", ".join(KNOWN)))
    if a.no_cmd and a.cmd:
        die(2, "引数: --cmd と --no-cmd の両方がある")
    if not a.no_cmd and not a.cmd:
        die(2, "引数: --cmd（と --rc）か --no-cmd のどちらかが要る")
    if len(a.cmd) != len(a.rc):
        die(2, "引数: --cmd（{} 個）と --rc（{} 個）の数が違う".format(len(a.cmd), len(a.rc)))
    rcs = []
    for r in a.rc:
        if not re.match(r"^-?\d+$", r):
            die(2, "引数: --rc が整数でない（{}）".format(r))
        rcs.append(int(r))
    for c in a.cmd:
        if not clean(c):
            die(2, "引数: --cmd が空")
        reject_placeholder(c)
    # 節に書くときに改行は空白に潰れる。潰れて委ねる形になると、別のコマンド列が段 P で回されずに CI に委ねられる
    workdir = delegable(root) if any(re.search(r"[\r\n]", c) for c in a.cmd + a.delegated) else None
    for c in a.cmd + a.delegated:
        if workdir and re.search(r"[\r\n]", c) and ci_delegated(norm_cmd(c), workdir):
            die(2, "引数: 改行を含むコマンドは、節で空白に潰れて CI に委ねる形になる。1 行で書く（{}）".format(norm_cmd(c)))
    for c in a.claim:
        c2 = clean(c)
        if c2 == "なし":
            continue
        if not c2.startswith(LABELS):
            die(2, "引数: --claim の先頭に照合度ラベル（{}）が無い（{}）".format(" ".join(LABELS), c))
        if c2 in LABELS:
            die(2, "引数: --claim が照合度ラベルだけで、主張の本文が無い（{}）".format(c))
    for u in a.unverified:
        if not clean(u):
            die(2, "引数: --unverified が空（無ければ「なし」）")
        # 委ねた記録は専用の欄だけに置く。未確認にも書くと記録が 2 か所になり、どちらが正か読み手が迷う
        if skill == "verify" and clean(u).startswith(DELEGATED_FIELD):
            die(2, "引数: 委ねた記録は --delegated だけに書く（未確認に二重に書かない）（{}）".format(clean(u)))
    for p in a.artifact + ([a.plan] if a.plan else []):
        if re.search(r"[`\r\n\t]", p):
            die(2, "引数: パスにバッククォート・改行・タブがある（節の形が壊れる）（{!r}）".format(p))
    allowed = VERDICTS.get(skill)
    if a.verdict is not None and not allowed:
        die(2, "引数: {} の節は --verdict を持たない".format(skill))
    if allowed and a.verdict not in allowed:
        die(2, "引数: {} の --verdict は {} のどれか（{}）".format(skill, "／".join(allowed), a.verdict))
    arts = []
    for p in a.artifact:
        rel = rel_to_root(root, p, "--artifact")
        if not os.path.exists(os.path.join(root, rel)):
            die(2, "引数: --artifact が実在しない（{}）".format(p))
        arts.append(rel)
    if a.delegated and skill != "verify":
        die(2, "引数: --delegated は verify の節だけが持つ")
    for c in a.delegated:
        if not clean(c):
            die(2, "引数: --delegated が空")
        reject_placeholder(c)
    if a.env_failure and skill != "verify":
        die(2, "引数: --env-failure は verify の節だけが持つ")
    for c in a.env_failure:
        if not clean(c):
            die(2, "引数: --env-failure が空")
    if a.env_failure and a.verdict != "FAIL":
        die(2, "引数: --env-failure は FAIL の節だけ（環境の不足で落ちたコマンドを書く）")
    if skill == "verify":
        if a.no_cmd and not a.delegated:
            die(2, "引数: verify は書いてあるコマンドを回した結果を書く。CI に委ねたもの（--delegated）が無ければ --no-cmd は使えない")
        if not a.head or not re.match(r"^[0-9a-f]{40}$", a.head):
            die(2, "引数: verify の --head は 40 桁の SHA（{}）".format(a.head))
        extra = [n for n, v in (("--artifact", a.artifact), ("--plan", a.plan), ("--plan-hash", a.plan_hash),
                                ("--run", a.run)) if v]
        if extra:
            die(2, "引数: verify の節は {} を持たない".format("・".join(extra)))
        if a.range is None or not re.match(r"^\d+$", a.range) or not a.range_hash \
                or not re.match(r"^[0-9a-f]{64}$", a.range_hash):
            die(2, "引数: verify は --range <節の数> と --range-hash <64 桁>（検証役が最初に `range` で取った値）が要る")
    elif a.range is not None or a.range_hash:
        die(2, "引数: --range・--range-hash は verify の節だけが持つ")
    if skill == "review" and a.head is not None and not re.match(r"^[0-9a-f]{40}$", a.head):
        die(2, "引数: review の --head は 40 桁の SHA（{}）".format(a.head))
    if skill not in ("verify", "review") and a.head is not None:
        die(2, "引数: --head は verify と review の節だけが持つ")
    if skill != "verify" and not arts:
        die(2, "引数: --artifact が要る（成果物のパス）")
    if skill in VALUE_CONTRACT_BLOCK:
        if not a.value_contract:
            die(2, "引数: ask・design は --value-contract が要る（値の意味の契約を検査する文書。tmp/research.md か tmp/plan.md）")
        doc = VALUE_CONTRACT_DOC[skill]
        if rel_to_root(root, a.value_contract, "--value-contract") != doc:
            die(2, "引数: {} の --value-contract は {}（工程の主成果物。{}）".format(skill, doc, a.value_contract))
        if doc not in arts:
            die(2, "引数: --value-contract の {} を --artifact にも渡す（検査した文書を節に成果物として記録するため）".format(doc))
        if not os.path.isfile(os.path.join(root, doc)):
            # 名前付きパイプ・ディレクトリは開かない（open が報告ファイルのロックの中で待つ・失敗するため）
            die(2, "引数: --value-contract は通常ファイル（{}）".format(a.value_contract))
    elif a.value_contract:
        die(2, "引数: --value-contract は ask・design の節だけが持つ")
    plan = None
    if skill in ("review-plan", "plan-lgtm", "fix-lgtm-implement"):
        if not a.plan:
            die(2, "引数: {} の節は --plan（対象の計画）が要る".format(skill))
        if skill == "review-plan" and (not a.plan_hash or not a.run):
            die(2, "引数: review-plan の節は --plan-hash（レビュー開始時の hash）と --run（実行 ID）が要る")
        if skill == "plan-lgtm" and not a.run:
            die(2, "引数: plan-lgtm の節は --run（最後の review-plan の実行 ID）が要る")
        if skill == "fix-lgtm-implement" and not a.plan_hash:
            die(2, "引数: fix-lgtm-implement の節は --plan-hash（plan-lgtm を確かめたときに控えた hash）が要る")
    if a.plan:
        rel = rel_to_root(root, a.plan, "--plan")
        h = sha256_file(os.path.join(root, rel))
        if skill == "fix-lgtm-implement":
            # implement は計画のチェックボックスを書き換えるので、今の hash とは比べない。
            # 実装を始める前に控えた hash（承認された計画）で記録し、その hash の plan-lgtm の節と照合する
            return arts, rcs, (rel, a.plan_hash)
        if a.plan_hash and a.plan_hash != h:
            die(4, "前提: 計画が控えた hash の後に変わった（控え {}… 今 {}…）。判定を記録しない"
                .format(a.plan_hash[:12], h[:12]))
        plan = (rel, h)
    return arts, rcs, plan


def load_value_contract():
    # install 先でも同じディレクトリに並ぶ（setup.sh が shared/scripts/*.py を実体コピーする）
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "value-contract.py")
    if not os.path.isfile(path):
        die(4, "前提: value-contract.py が無い（{}）。./setup.sh install が要る".format(path))
    spec = importlib.util.spec_from_file_location("value_contract", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def value_contract_problems(a):
    """値の意味の契約の欠けを返す。照合するコマンドは同じ呼び出しの --cmd のすべて（--no-cmd なら空で照合する）"""
    vc = load_value_contract()
    try:
        # 読めない文書（文字コード・権限）は検査の CLI と同じく前提（rc=4）にする
        text = vc.read_doc(a.value_contract)
        problems, _ = vc.check(text, VALUE_CONTRACT_BLOCK[a.skill], list(a.cmd))
    except vc.Fail as e:
        die(e.rc, e.msg)
    return problems


def build_section(a, arts, rcs, plan, sections):
    out = ["## {}{}{}{}{}".format(a.skill, DASH, now_iso(), DASH, session_name())]
    if a.skill == "verify":
        out.append("- HEAD: {}".format(a.head))
        k = int(a.range)
        out.append("- 確かめた範囲: 節 1〜{}(sha256: {})".format(k, range_hash(sections, k)))
    else:
        out.append("- 成果物: " + ", ".join("`{}`".format(clean(p)) for p in arts))
        if a.skill == "review" and a.head:
            out.append("- HEAD: {}".format(a.head))
    if a.run:
        out.append("- 実行 ID: {}".format(clean(a.run)))
    if plan:
        out.append("- 対象の計画: `{}`(sha256: {})".format(plan[0], plan[1]))
    if a.verdict is not None:
        out.append("- 判定: {}".format(a.verdict))
    if a.no_cmd:
        out.append("- コマンド: なし")
    else:
        out.append("- コマンド:")
        for c, r in zip(a.cmd, rcs):
            out.append("  - `{}` → 終了コード {}".format(norm_cmd(c), r))
    if a.delegated:
        out.append("- {}:".format(DELEGATED_FIELD))
        out.extend("  - `{}`".format(c) for c in dict.fromkeys(norm_cmd(c) for c in a.delegated))
    if a.env_failure:
        out.append("- {}:".format(ENV_FAILURE_FIELD))
        out.extend("  - `{}`".format(c) for c in dict.fromkeys(norm_cmd(c) for c in a.env_failure))
    claims = [clean(c) for c in a.claim if clean(c) != "なし"]
    if claims:
        out.append("- 主張:")
        out.extend("  - " + c for c in claims)
    else:
        out.append("- 主張: なし")
    unv = [clean(u) for u in a.unverified if clean(u) != "なし"]
    if unv:
        out.append("- 未確認:")
        out.extend("  - " + u for u in unv)
    else:
        out.append("- 未確認: なし")
    return "\n".join(out) + "\n"


def cmd_append(a):
    report = a.file
    root = repo_root(report)
    with Lock(report, exclusive=True):
        text = read_text(report)
        b = current_branch(root)
        if text is not None:
            fm, sections = split_report(text)
            if fm.get("branch") != b:
                die(3, "別のブランチ: 報告ファイルはブランチ {} の作業のもの（今は {}）。rotate で退避するかキャンセルする"
                    .format(fm.get("branch") or "（無し）", b))
        else:
            sections = []
        arts, rcs, plan = validate_append(a, root)
        if a.skill in VALUE_CONTRACT_BLOCK:
            # 検査に落ちた試行で節が残ると、節の有無で見る完了の照合（worker-spec.py）を通ってしまう。節を書く CLI が検査を持つ
            problems = value_contract_problems(a)
            if problems:
                for p in problems:
                    print(p)
                die(1, "欠け: 値の意味の契約に {} 件。証拠の節は書かない（{} か --cmd・--rc を直して流し直す）".format(len(problems), a.value_contract))
        if a.skill == "plan-lgtm":
            # plan-lgtm の節は今回の review-plan の節を写したもの。照合せずに書くと、判定の後に差し替わった計画に LGTM が付く
            rp = find_review_plan(sections, clean(a.run))
            if rp is None or plan_field(rp) != plan or rp["fields"].get("判定", {}).get("value") != a.verdict:
                die(4, "前提: 今回の review-plan の節（実行 ID {}）と、計画・判定が一致しない。判定を記録しない".format(clean(a.run)))
        if a.skill == "fix-lgtm-implement":
            pl = [s for s in sections if s["skill"] == "plan-lgtm" and plan_field(s) == plan]
            if not pl or pl[-1]["fields"].get("判定", {}).get("value") != a.verdict:
                die(4, "前提: 控えた hash の計画を対象にした plan-lgtm の節と判定が一致しない（承認されていない計画で実装した）。判定を記録しない")
        if a.skill == "review" and a.head and head_of(root) != a.head:
            # 節の HEAD は check --verify-pr が段 P の HEAD と照合する。レビューした版と今の版がずれた節を書かない
            die(4, "前提: 今の HEAD（{}）が --head（{}）と違う。レビューした版の後にコミットがある".format(head_of(root)[:12], a.head[:12]))
        if a.skill == "verify":
            k = int(a.range)
            if k > len(sections):
                die(2, "引数: --range {} が今の節の数（{}）より大きい".format(k, len(sections)))
            if range_hash(sections, k) != a.range_hash:
                die(4, "前提: 検証役が読んだ後に、節 1〜{} の中身が変わった（差し替え・書き換え）".format(k))
            if a.delegated:
                # 委ねてよいのは、範囲の implement・fix-lgtm-implement の記録にあり、委ねる repo の委ねる形で、回していないものだけ
                recorded = set(stage_p_cmds(sections[:k]))
                ran = {norm_cmd(c) for c in a.cmd}
                workdir = delegable(root)
                for d in (norm_cmd(c) for c in a.delegated):
                    if d not in recorded:
                        die(2, "引数: --delegated が節 1〜{} の implement・fix-lgtm-implement の記録に無い（{}）".format(k, d))
                    if not ci_delegated(d, workdir):
                        die(2, "引数: --delegated は CI に委ねる repo の委ねる形だけ（ci-delegated が出すもの）（{}）".format(d))
                    if d in ran:
                        die(2, "引数: --delegated と --cmd の両方にある（回したなら --cmd だけに書く）（{}）".format(d))
            expect = expected_rcs(sections[:k])
            if a.env_failure:
                got = {}
                for c, r in zip(a.cmd, rcs):
                    got.setdefault(norm_cmd(c), []).append(r)
                for e in (norm_cmd(c) for c in a.env_failure):
                    if e not in got:
                        die(2, "引数: --env-failure が --cmd に無い（回して落ちたコマンドだけを書く）（{}）".format(e))
                    if all(r == expect.get(e, 0) for r in got[e]):
                        die(2, "引数: --env-failure は期待と違う終了コードのコマンドだけ（{}）".format(e))
            if a.verdict == "PASS":
                for c, r in zip(a.cmd, rcs):
                    e = expect.get(norm_cmd(c), 0)
                    if r != e:
                        die(2, "引数: PASS なのに終了コード {} が期待 {} と違う（{}）".format(r, e, norm_cmd(c)))
            cwd = os.getcwd()
            if head_of(cwd) != a.head:
                die(4, "前提: 検証役の worktree の HEAD（{}）が依頼された SHA（{}）と違う".format(head_of(cwd)[:12], a.head[:12]))
            rc, st = git(cwd, "status", "--porcelain", "--untracked-files=no")
            if rc != 0 or st:
                die(4, "前提: 検証役の worktree で追跡しているファイルが変わっている（検証した版がコミット済みの SHA でない）")
        section = build_section(a, arts, rcs, plan, sections)
        chunk = ""
        if text is None:
            title = clean(a.title) if a.title else b
            chunk = ("---\ntype: Evidence Report\ntitle: {}\ndescription: 工程ごとの証拠の節（追記だけ）\n"
                     "status: stable\nbranch: {}\n---\n# 証拠の報告: {}\n").format(yaml_value(title), yaml_value(b), title)
        elif not text.endswith("\n"):
            chunk = "\n"
        with open(report, "a", encoding="utf-8") as f:
            f.write(chunk + "\n" + section)
    return 0


# ============================================================ check


REQUIRED = ("成果物", "コマンド", "主張", "未確認")
EXTRA = {
    "review-plan": ("実行 ID", "対象の計画", "判定"),
    "plan-lgtm": ("対象の計画", "判定"),
    "fix-lgtm-implement": ("対象の計画", "判定"),
}
VERIFY_REQUIRED = ("HEAD", "確かめた範囲", "判定", "コマンド", "主張", "未確認")


def section_problems(i, s, root):
    name = "節 {}（{}）".format(i, s["head"][3:] if s["head"].startswith("## ") else s["head"])
    if not s["skill"]:
        return ["{}: 見出しの形が `## <skill> — <日時> — <セッション>` でない".format(name)]
    out = []
    if s["skill"] not in KNOWN:
        out.append("{}: 知らない skill".format(name))
    try:
        parse_iso(s["time"], "見出しの日時")
    except Fail:
        out.append("{}: 見出しの日時を読めない".format(name))
    need = VERIFY_REQUIRED if s["skill"] == "verify" else REQUIRED + EXTRA.get(s["skill"], ())
    for k in need:
        if k not in s["fields"]:
            out.append("{}: 欄「{}」が無い".format(name, k))
    f = s["fields"]
    if "成果物" in f:
        for p in re.findall(r"`([^`]+)`", f["成果物"]["value"]):
            if not os.path.exists(os.path.join(root, p)):
                out.append("{}: 成果物 {} が無い".format(name, p))
    if "コマンド" in f:
        c = f["コマンド"]
        if c["value"] != "なし":
            if not c["items"]:
                out.append("{}: コマンドの項目が無い".format(name))
            for item in c["items"]:
                if not re.search(r" → 終了コード -?\d+$", item):
                    out.append("{}: コマンドに終了コードが無い（{}）".format(name, item))
    if "主張" in f and f["主張"]["value"] != "なし":
        for item in f["主張"]["items"]:
            if not item.startswith(LABELS):
                out.append("{}: 主張に照合度ラベルが無い（{}）".format(name, item))
    if s["skill"] in EXTRA and "対象の計画" in f and plan_field(s) == (None, None):
        out.append("{}: 対象の計画の形が `<パス>`(sha256: <64 桁>) でない".format(name))
    if s["skill"] in VERDICTS and "判定" in f and f["判定"]["value"] not in VERDICTS[s["skill"]]:
        out.append("{}: 判定の値が {} のどれでもない".format(name, "／".join(VERDICTS[s["skill"]])))
    return out


def verify_problems(sections, root):
    """段 P の検査の欠けと、CI に委ねて欠けから外したコマンド"""
    idx = [i for i, s in enumerate(sections) if s["skill"] == "verify"]
    if not idx:
        return ["段 P の節（verify）が無い"], []
    last = sections[idx[-1]]
    out = []
    v = last["fields"].get("判定", {}).get("value")
    if v != "PASS":
        out.append("段 P の判定が PASS でない（{}）".format(v))
    h = last["fields"].get("HEAD", {}).get("value")
    now = head_of(root)
    if h != now:
        out.append("段 P の HEAD（{}）が今の HEAD（{}）と違う。段 P の後に変更がある".format((h or "")[:12], now[:12]))
    k, problems, delegated = range_problems(sections, idx[-1], root)
    out += problems
    if k is not None:
        after = [s for s in sections[k:] if s["skill"] != "verify"]
        if after:
            out.append("段 P の後に証拠の節が足された（{}）。段 P をやり直す".format(", ".join(s["skill"] or "?" for s in after)))
    return out, delegated


def range_problems(sections, v, root):
    """最後の verify の節（位置 v）が確かめた範囲 k と、範囲の検査の欠けと、CI に委ねて欠けから外したコマンド。
    範囲を読めない・中身が変わったなら k は None"""
    last = sections[v]
    k, rh = range_of(last)
    if k is None or k > v:
        return None, ["段 P の確かめた範囲を読めない"], []
    if range_hash(sections, k) != rh:
        return None, ["段 P の確かめた範囲（節 1〜{}）の中身が、段 P の後に書き換わった".format(k)], []
    ran = {c for _, c, _ in recorded_cmds([last])}
    missing = [c for c in stage_p_cmds(sections[:k]) if c not in ran]
    # 回していないもののうち、委ねる repo の委ねる形で、検証役が委ねたと記録したものだけを外す（表は毎回今のもので判定する）
    workdir = delegable(root) if missing else None
    recorded = set(delegated_of(last))
    delegated = [c for c in missing if c in recorded and ci_delegated(c, workdir)]
    missing = [c for c in missing if c not in delegated]
    problems = ["段 P で回していないコマンドがある（{}）".format("、".join(missing))] if missing else []
    # append の照合を通っていない PASS（旧版の CLI・手で書いた節）もここで止める。期待は append と同じ
    # （implement 系の最後の記録、無ければ 0）。旧版の規則でだけ通る報告は、段 P のやり直しを求める側に倒す
    if last["fields"].get("判定", {}).get("value") == "PASS":
        expect = expected_rcs(sections[:k])
        wrong = ["{}: {}、期待 {}".format(c, r, expect.get(c, 0))
                 for _, c, r in recorded_cmds([last]) if r != expect.get(c, 0)]
        if wrong:
            problems.append("段 P の PASS の終了コードが期待と違う（{}）。段 P をやり直す".format("／".join(wrong)))
    return k, problems, delegated


def verify_pr_problems(sections, root):
    """PR の後の工程の前提: 段 P の PASS が今の HEAD に届いているか（worker-spec.py の spec・launch-check が呼ぶ）。
    PR の後の巡は必ず review から始まるので、段 P の直後の節で「PR の後の巡」と「段 P の後の PR の前の直し」を分ける"""
    idx = [i for i, s in enumerate(sections) if s["skill"] == "verify"]
    if not idx:
        return ["段 P の節（verify）が無い"], []
    v = idx[-1]
    last = sections[v]
    out = []
    verdict = last["fields"].get("判定", {}).get("value")
    if verdict != "PASS":
        out.append("段 P の判定が PASS でない（{}）".format(verdict))
    k, problems, delegated = range_problems(sections, v, root)
    out += problems
    if k is not None:
        # append は範囲の hash が合えば、範囲を取った後に足された節があっても書ける。その節は段 P が見ていない
        between = [s for s in sections[k:v] if s["skill"] != "verify"]
        if between:
            out.append("段 P の確かめた範囲の後、段 P の前に証拠の節が足された（{}）。段 P をやり直す".format(
                ", ".join(s["skill"] or "?" for s in between)))
    h = last["fields"].get("HEAD", {}).get("value") or ""
    now = head_of(root)
    nxt = [s for s in sections[v + 1:] if s["skill"] != "verify"][:1]
    if not nxt:
        if h != now:
            out.append("段 P の HEAD（{}）が今の HEAD（{}）と違う。段 P の後に変更がある".format(h[:12], now[:12]))
    elif nxt[0]["skill"] == "review":
        # 段 P の後・初回 review の前のコミットは、祖先の判定だけでは PR の後の直しと区別できない。
        # 段 P の直後の review が段 P と同じ版を見たことを先に確かめる
        rh = nxt[0]["fields"].get("HEAD", {}).get("value")
        redo = "段 P を今の HEAD でやり直す（review を回し直しても段 P の直後の節は変わらないので通らない）"
        if not rh:
            out.append("段 P の直後の review の節に HEAD が無い（HEAD を記録する前の review）。" + redo)
        elif rh != h:
            out.append("段 P の直後の review（{}）が段 P の HEAD（{}）と違う。段 P の後・PR の後の review の前にコミットがある。{}"
                       .format(rh[:12], h[:12], redo))
        else:
            # 2 巡目以降の PR の後は fix で HEAD が進む。段 P の版から辿れればよい（SHA が無い rc=128 も止める側）
            rc, _ = git(root, "merge-base", "--is-ancestor", h, now) if re.fullmatch(r"[0-9a-f]{40}", h) else (1, "")
            if rc != 0:
                out.append("段 P の HEAD（{}）が今の HEAD（{}）の祖先でない（または SHA が無い）".format(h[:12], now[:12]))
    else:
        out.append("段 P の後に PR の前の工程の節（{}）がある。段 P をやり直す".format(nxt[0]["skill"] or "?"))
    return out, delegated


def remote_problems(root):
    b = current_branch(root)
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0")
    try:
        limit = float(os.environ.get("EVIDENCE_REPORT_REMOTE_TIMEOUT", "30"))
    except ValueError:
        limit = 30.0
    try:
        p = subprocess.run(["git", "-C", root, "ls-remote", "origin", "refs/heads/" + b], stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, universal_newlines=True, env=env, timeout=limit)
    except subprocess.TimeoutExpired:
        die(4, "前提: git ls-remote origin が {} 秒で終わらない".format(limit))
    if p.returncode != 0:
        die(4, "前提: git ls-remote origin が失敗した（{}）".format(clean(p.stderr)[:200]))
    line = p.stdout.strip().split("\n")[0] if p.stdout.strip() else ""
    if not line:
        return ["リモートにブランチ {} が無い（push していない）".format(b)]
    sha = line.split()[0]
    now = head_of(root)
    if sha != now:
        return ["リモートのブランチの head（{}）がローカルの HEAD（{}）と違う。PR の中身と報告の版がずれる".format(sha[:12], now[:12])]
    return []


def cmd_check(a):
    report = a.file
    since = 0
    if a.since is not None:
        if not re.fullmatch(r"[0-9]+", a.since):
            die(2, "引数: --since は 0 以上の整数（{}）".format(a.since))
        since = int(a.since)
    if a.since_hash is not None:
        if a.since is None:
            die(2, "引数: --since-hash は --since と一緒に渡す")
        if not re.fullmatch(r"[0-9a-f]{64}", a.since_hash):
            die(2, "引数: --since-hash は 64 桁の 16 進（{}）".format(a.since_hash))
    after = parse_iso(a.after, "--after") if a.after else None
    # --until <k>:<節 1〜k の hash>: 範囲の終わりの候補（gate が、同じ worktree で後に起こした指示書の印から渡す）
    untils = []
    for v in a.until or []:
        k, sep, h = v.partition(":")
        if not sep or not re.fullmatch(r"[0-9]+", k) or not re.fullmatch(r"[0-9a-f]{64}", h):
            die(2, "引数: --until は <節の数>:<64 桁の 16 進の hash>（{}）".format(v))
        untils.append((int(k), h))
    if untils and a.since is None:
        die(2, "引数: --until は --since と一緒に渡す")
    lgtm = []
    for v in a.require_lgtm or []:
        step, sep, plan = v.partition("=")
        if not sep or not step.strip() or not plan.strip():
            die(2, "引数: --require-lgtm は <工程>=<計画のパス>（{}）".format(v))
        if step.strip() not in ("plan-lgtm", "fix-lgtm-implement"):
            die(2, "引数: --require-lgtm の工程は plan-lgtm・fix-lgtm-implement のどれか（{}）".format(step))
        lgtm.append((step.strip(), plan.strip()))
    root = repo_root(report)
    with Lock(report, exclusive=False):
        fm, sections = load(report, root)
        problems = []
        exists = sections is not None
        if not exists:
            problems.append("報告ファイルが無い（{}）".format(report))
            sections = []
        for i, s in enumerate(sections, 1):
            problems += section_problems(i, s, root)
        if since > len(sections):
            # 起動時に控えた k より節が少ない: 報告ファイルが退避・差し替えされた
            die(4, "前提: --since {} が今の節の数 {} より大きい（報告ファイルが退避・差し替えされた）".format(since, len(sections)))
        if a.since_hash is not None and range_hash(sections, since) != a.since_hash:
            die(4, "前提: 節 1〜{} が起動時と違う（報告ファイルが差し替えられた）".format(since))
        # 範囲の終わり: 節 1〜k が今の報告ファイルと合う候補の最小。合わない候補（退避の前の指示書・節の足りない報告
        # ファイル）と、範囲を空にする候補は捨てる。捨てると終わり無し＝今までの判定に倒れる（検査を弱めない）
        ends = [k for k, h in untils if since < k <= len(sections) and range_hash(sections, k) == h]
        end = min(ends) if ends else len(sections)

        def counted(s):
            return after is None or (s["time"] and parse_iso(s["time"], "見出しの日時") >= after)
        # 工程は節 since+1〜end で、見出しの時刻が --after 以降のものだけで数える（回し直しや、
        # 戻された昔の報告ファイルの節を数えない。同じ秒は数える）。形の検査は全節に当てる
        scope = [s for s in sections[since:end] if counted(s)]
        tail = [s for s in sections[end:] if counted(s)]
        required = [x.strip() for x in (a.require or "").split(",") if x.strip()]
        for r in required + [st for st, _ in lgtm if st not in required]:
            if not any(s["skill"] == r for s in scope):
                problems.append("工程 {} の節が無い".format(r))
        # plan-lgtm は中断のときも要修正・要再設計で節を書くので、節があるだけでは承認を意味しない。
        # 最後の節の判定と対象の計画で見る
        for st, plan in lgtm:
            want = rel_to_root(root, plan, "--require-lgtm の計画")
            # 範囲の後ろでも、同じ工程・同じ計画の節は数える（終わりを先に作った指示書が、同じ計画の後の要修正を隠さない）。
            # 隠すのは、後の工程が別の計画（PR の後の fix-plan.md など）を対象にした節だけ
            last = ([s for s in scope if s["skill"] == st] + [s for s in tail if s["skill"] == st and plan_field(s)[0] == want])[-1:]
            if not last:
                continue
            verdict = last[0]["fields"].get("判定", {}).get("value") or "判定なし"
            if verdict != "LGTM":
                problems.append("{} の判定が LGTM でない（{}）".format(st, verdict))
            got = plan_field(last[0])[0]
            if got != want:
                problems.append("{} の対象の計画が {}（{} のはず）".format(st, got or "なし", want))
        delegated = []
        if a.verify and exists:
            p, d = verify_problems(sections, root)
            problems += p
            delegated += d
        if a.verify_pr and exists:
            p, d = verify_pr_problems(sections, root)
            problems += p
            delegated += d
    if a.remote:
        # ネットワーク待ちの間に append・rotate を待たせないよう、ロックの外で呼ぶ（読むのは git の refs だけ）
        problems += remote_problems(root)
    for c in dict.fromkeys(delegated):
        # stdout は欠けの行だけに保つ（worker-spec.py の stage_p_problems が stdout の「欠け:」と rc を読む）
        print("注記: CI に委ねて段 P で回していない: " + c, file=sys.stderr)
    for p in problems:
        print("欠け: " + p)
    if problems:
        print("欠け: {} 件".format(len(problems)), file=sys.stderr)
        return 1
    return 0


# ============================================================ verdict・hash・run-id・rotate


def cmd_verdict(a):
    report = a.file
    root = repo_root(report)
    if a.skill not in ("review-plan", "plan-lgtm"):
        die(2, "引数: verdict の --skill は review-plan か plan-lgtm")
    if a.skill == "review-plan" and not a.run:
        die(2, "引数: review-plan の verdict は --run（実行 ID）が要る")
    after = parse_iso(a.after, "--after") if a.after else None
    rel = rel_to_root(root, a.plan, "--plan")
    h = sha256_file(os.path.join(root, rel))
    if a.plan_hash and a.plan_hash != h:
        # 呼ぶ側が控えた hash と今の計画が違う（hash を取ってから節を探す間に計画が変わった）
        die(1, "該当なし: 控えた hash（{}…）と今の計画（{}…）が違う".format(a.plan_hash[:12], h[:12]))
    run = clean(a.run) if a.run else None
    with Lock(report, exclusive=False):
        fm, sections = load(report, root)
    found = None
    for s in sections or []:
        if s["skill"] != a.skill:
            continue
        if plan_field(s) != (rel, h):
            continue
        if run and s["fields"].get("実行 ID", {}).get("value") != run:
            continue
        if not s["fields"].get("判定", {}).get("value"):
            continue
        if after:
            try:
                if parse_iso(s["time"], "見出しの日時") <= after:
                    continue
            except Fail:
                continue
        found = s
    if not found:
        die(1, "該当なし: 今の計画（{}）を対象にした {} の節が無い".format(rel, a.skill))
    print(found["fields"].get("判定", {}).get("value", ""))
    return 0


def cmd_hash(a):
    print(sha256_file(a.plan))
    return 0


def cmd_range(a):
    report = a.file
    root = repo_root(report)
    with Lock(report, exclusive=False):
        fm, sections = load(report, root)
    sections = sections or []
    print("{} {}".format(len(sections), range_hash(sections, len(sections))))
    return 0


def cmd_ci_delegated(a):
    """節 1〜k の implement・fix-lgtm-implement のコマンドのうち、段 P が回さず CI に委ねるもの（検証役が最初に引く）"""
    report = a.file
    if not re.fullmatch(r"[0-9]+", a.range):
        die(2, "引数: --range は 0 以上の整数（{}）".format(a.range))
    if not re.fullmatch(r"[0-9a-f]{64}", a.range_hash):
        die(2, "引数: --range-hash は 64 桁の 16 進（{}）".format(a.range_hash))
    k = int(a.range)
    root = repo_root(report)
    with Lock(report, exclusive=False):
        fm, sections = load(report, root)
    if sections is None:
        die(4, "前提: 報告ファイルが無い（{}）".format(report))
    if k > len(sections):
        die(2, "引数: --range {} が今の節の数（{}）より大きい".format(k, len(sections)))
    if range_hash(sections, k) != a.range_hash:
        die(4, "前提: 検証役が読んだ後に、節 1〜{} の中身が変わった（差し替え・書き換え）".format(k))
    workdir = delegable(root)
    for c in stage_p_cmds(sections[:k]):
        if ci_delegated(c, workdir):
            print(c)
    return 0


def cmd_run_id(a):
    print(uuid.uuid4().hex)
    return 0


def cmd_rotate(a):
    report = a.file
    with Lock(report, exclusive=True):
        if not os.path.exists(report):
            die(1, "該当なし: 報告ファイルが無い（{}）".format(report))
        d = os.path.dirname(os.path.abspath(report))
        stamp = datetime.datetime.now().strftime("%Y%m%dT%H%M%S")
        dest = os.path.join(d, "report-{}.md".format(stamp))
        n = 2
        while os.path.exists(dest):
            dest = os.path.join(d, "report-{}-{}.md".format(stamp, n))
            n += 1
        os.rename(report, dest)
    print(os.path.relpath(dest) if not os.path.isabs(report) else dest)
    return 0


# ============================================================ 入口


class Parser(argparse.ArgumentParser):
    def error(self, message):
        print("引数: " + message, file=sys.stderr)
        sys.exit(2)


def main(argv):
    p = Parser(prog="evidence-report.py")
    sub = p.add_subparsers(dest="subcmd")
    sub.required = True

    def common(sp):
        sp.add_argument("--file", default="tmp/report.md")

    ap = sub.add_parser("append")
    common(ap)
    ap.add_argument("--skill", required=True)
    ap.add_argument("--artifact", action="append", default=[])
    ap.add_argument("--cmd", action="append", default=[])
    ap.add_argument("--rc", action="append", default=[])
    ap.add_argument("--no-cmd", action="store_true")
    ap.add_argument("--claim", action="append", default=[])
    ap.add_argument("--unverified", action="append", default=[])
    ap.add_argument("--title")
    ap.add_argument("--plan")
    ap.add_argument("--plan-hash")
    ap.add_argument("--run")
    ap.add_argument("--verdict")
    ap.add_argument("--head")
    ap.add_argument("--range")
    ap.add_argument("--range-hash")
    ap.add_argument("--value-contract")
    ap.add_argument("--delegated", action="append", default=[])
    ap.add_argument("--env-failure", action="append", default=[])

    cp = sub.add_parser("check")
    common(cp)
    cp.add_argument("--require")
    cp.add_argument("--since")
    cp.add_argument("--since-hash")
    cp.add_argument("--after")
    cp.add_argument("--require-lgtm", action="append")
    cp.add_argument("--until", action="append")
    cp.add_argument("--verify", action="store_true")
    cp.add_argument("--verify-pr", action="store_true")
    cp.add_argument("--remote", action="store_true")

    vp = sub.add_parser("verdict")
    common(vp)
    vp.add_argument("--skill", required=True)
    vp.add_argument("--plan", required=True)
    vp.add_argument("--run")
    vp.add_argument("--after")
    vp.add_argument("--plan-hash")

    hp = sub.add_parser("hash")
    common(hp)
    hp.add_argument("--plan", required=True)

    gp = sub.add_parser("range")
    common(gp)
    dp = sub.add_parser("ci-delegated")
    common(dp)
    dp.add_argument("--range", required=True)
    dp.add_argument("--range-hash", required=True)
    rp = sub.add_parser("run-id")
    common(rp)
    op = sub.add_parser("rotate")
    common(op)

    a = p.parse_args(argv)
    fn = {"append": cmd_append, "check": cmd_check, "verdict": cmd_verdict, "hash": cmd_hash,
          "range": cmd_range, "ci-delegated": cmd_ci_delegated, "run-id": cmd_run_id, "rotate": cmd_rotate}[a.subcmd]
    try:
        return fn(a)
    except Fail as e:
        print(e.msg, file=sys.stderr)
        return e.rc
    except Exception as e:  # noqa: BLE001
        # 捕まえない例外は python が rc=1 で終わり、「欠け・該当なし」と取り違えられる。別の rc にする
        print("想定外: {}: {}".format(type(e).__name__, e), file=sys.stderr)
        return 5


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
