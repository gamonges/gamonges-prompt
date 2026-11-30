#!/usr/bin/env python3
"""工程の証拠の報告ファイル（tmp/report.md）の CLI。

各工程の skill が終わるたびに節を 1 つ追記し（append）、検査（check）と判定（verdict）は
この CLI だけが報告ファイルを読む。書式の正典は shared/skills/brief/reference/report.md。

    evidence-report.py append  --skill <名前> [--artifact <p>]... (--cmd <c> --rc <n>)...|--no-cmd
                               [--claim "<[Read]|[grep]|[subagent]|[推測]> <文>"]... [--unverified <文>]...
                               [--title <題名>] [--plan <p> [--plan-hash <h>]] [--run <ID>]
                               [--verdict <値>] [--head <SHA>]
    evidence-report.py check   [--require a,b] [--verify] [--remote] [--summary]
    evidence-report.py verdict --skill review-plan --plan <p> --run <ID>
    evidence-report.py verdict --skill plan-lgtm --plan <p> [--after <ISO 8601>]
    evidence-report.py hash    --plan <p>
    evidence-report.py run-id
    evidence-report.py rotate

全サブコマンドに --file <path>（既定 tmp/report.md。相対パスは cwd から）。

終了コード: 0 成功 / 1 検査の欠け・該当なし / 2 引数不正 / 3 別のブランチの報告ファイル /
4 前提が成り立たない（detached HEAD・レビュー中に計画が変わった・検証役の HEAD や作業ツリー・
ls-remote の失敗）/ 5 想定外（捕まえていない例外。python の既定の rc=1 と取り違えないため）。理由は stderr に 1 行で、先頭に固定の語（欠け: / 該当なし: / 引数: /
別のブランチ: / 前提:）を置く。

/usr/bin/python3（3.9）でも動かす。標準ライブラリだけを使う。
"""

import argparse
import datetime
import fcntl
import hashlib
import os
import re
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
# /create-pr の要約で節の有無を並べる標準の工程
STANDARD = ("ask", "design", "review-plan", "plan-lgtm", "implement", "review", "fix-lgtm-implement")
KNOWN = STANDARD + ("verify",)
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
        self.f = open(self.path, "a+")
        fcntl.flock(self.f, self.mode)
        return self

    def __exit__(self, *exc):
        if self.f:
            fcntl.flock(self.f, fcntl.LOCK_UN)
            self.f.close()


# ============================================================ 読み取り


def read_text(path):
    try:
        with open(path, encoding="utf-8") as f:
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


def yaml_value(v):
    # knowledge.py の規則: 記号で始まる・`: `・` #` を含むときは '…' で引用する
    if not v or re.match(r"^[-?:,\[\]{}#&*!|>'\"%@`]", v) or ": " in v or " #" in v:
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


# ============================================================ append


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
    for c in a.claim:
        if clean(c) != "なし" and not clean(c).startswith(LABELS):
            die(2, "引数: --claim の先頭に照合度ラベル（{}）が無い（{}）".format(" ".join(LABELS), c))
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
    if skill == "verify":
        if a.no_cmd:
            die(2, "引数: verify は書いてあるコマンドを回した結果を書く。--no-cmd は使えない")
        if not a.head or not re.match(r"^[0-9a-f]{40}$", a.head):
            die(2, "引数: verify の --head は 40 桁の SHA（{}）".format(a.head))
        if a.verdict == "PASS" and any(r != 0 for r in rcs):
            die(2, "引数: 終了コードが 0 でないコマンドがあるのに PASS にしている")
    elif not arts:
        die(2, "引数: --artifact が要る（成果物のパス）")
    plan = None
    if skill in ("review-plan", "plan-lgtm", "fix-lgtm-implement"):
        if not a.plan:
            die(2, "引数: {} の節は --plan（対象の計画）が要る".format(skill))
        if skill == "review-plan" and (not a.plan_hash or not a.run):
            die(2, "引数: review-plan の節は --plan-hash（レビュー開始時の hash）と --run（実行 ID）が要る")
    if a.plan:
        rel = rel_to_root(root, a.plan, "--plan")
        h = sha256_file(os.path.join(root, rel))
        if a.plan_hash and a.plan_hash != h:
            die(4, "前提: 計画がレビューの開始後に変わった（開始時 {}… 今 {}…）。判定を記録しない"
                .format(a.plan_hash[:12], h[:12]))
        plan = (rel, h)
    return arts, rcs, plan


def build_section(a, arts, rcs, plan, sections):
    out = ["## {}{}{}{}{}".format(a.skill, DASH, now_iso(), DASH, session_name())]
    if a.skill == "verify":
        out.append("- HEAD: {}".format(a.head))
        k = len(sections)
        out.append("- 確かめた範囲: 節 1〜{}(sha256: {})".format(k, range_hash(sections, k)))
    else:
        out.append("- 成果物: " + ", ".join("`{}`".format(clean(p)) for p in arts))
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
            out.append("  - `{}` → 終了コード {}".format(clean(c).replace("`", "'"), r))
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
        if a.skill == "verify":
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
    idx = [i for i, s in enumerate(sections) if s["skill"] == "verify"]
    if not idx:
        return ["段 P の節（verify）が無い"]
    last = sections[idx[-1]]
    out = []
    v = last["fields"].get("判定", {}).get("value")
    if v != "PASS":
        out.append("段 P の判定が PASS でない（{}）".format(v))
    h = last["fields"].get("HEAD", {}).get("value")
    now = head_of(root)
    if h != now:
        out.append("段 P の HEAD（{}）が今の HEAD（{}）と違う。段 P の後に変更がある".format((h or "")[:12], now[:12]))
    k, rh = range_of(last)
    if k is None or k > idx[-1]:
        out.append("段 P の確かめた範囲を読めない")
    elif range_hash(sections, k) != rh:
        out.append("段 P の確かめた範囲（節 1〜{}）の中身が、段 P の後に書き換わった".format(k))
    else:
        after = [s for s in sections[k:] if s["skill"] != "verify"]
        if after:
            out.append("段 P の後に証拠の節が足された（{}）。段 P をやり直す".format(", ".join(s["skill"] or "?" for s in after)))
    return out


def remote_problems(root):
    b = current_branch(root)
    p = subprocess.run(["git", "-C", root, "ls-remote", "origin", "refs/heads/" + b], stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, universal_newlines=True)
    if p.returncode != 0:
        die(4, "前提: git ls-remote origin が失敗した（{}）".format(clean(p.stderr)[:200]))
    line = p.stdout.strip().split("\n")[0] if p.stdout.strip() else ""
    if not line:
        return ["リモートにブランチ {} が無い（push していない）".format(b)]
    sha = line.split()[0]
    now = head_of(root)
    if sha != now:
        return ["リモートのブランチの head（{}）がローカルの HEAD（{}）と違う。PR の中身と要約の版がずれる".format(sha[:12], now[:12])]
    return []


def summary(sections, problems, verify_on, root):
    out = ["### 工程の節", "", "| 工程 | 節 |", "|---|---|"]
    for name in STANDARD:
        n = sum(1 for s in sections if s["skill"] == name)
        out.append("| {} | {} |".format(name, "あり（{}）".format(n) if n else "なし"))
    out += ["", "### コマンドと終了コード", ""]
    any_cmd = False
    for s in sections:
        c = s["fields"].get("コマンド")
        if c and c["items"]:
            for item in c["items"]:
                out.append("- {}: {}".format(s["skill"] or "?", item))
                any_cmd = True
    if not any_cmd:
        out.append("- なし")
    out += ["", "### 段 P", ""]
    vs = [s for s in sections if s["skill"] == "verify"]
    if vs:
        last = vs[-1]
        out.append("- 判定: {}（HEAD: {}）".format(last["fields"].get("判定", {}).get("value", "?"),
                                              last["fields"].get("HEAD", {}).get("value", "?")[:12]))
    else:
        out.append("- 段 P の節なし")
    out += ["", "### 欠け", ""]
    out += ["- " + p for p in problems] if problems else ["- なし"]
    out += ["", "証拠の全文は作業した worktree の `tmp/report.md`（PR には含めない）"]
    return "\n".join(out)


def cmd_check(a):
    report = a.file
    root = repo_root(report)
    with Lock(report, exclusive=False):
        fm, sections = load(report, root)
        problems = []
        if sections is None:
            problems.append("報告ファイルが無い（{}）".format(report))
            sections = []
        for i, s in enumerate(sections, 1):
            problems += section_problems(i, s, root)
        for r in [x.strip() for x in (a.require or "").split(",") if x.strip()]:
            if not any(s["skill"] == r for s in sections):
                problems.append("工程 {} の節が無い".format(r))
        if a.verify and sections:
            problems += verify_problems(sections, root)
        if a.remote:
            problems += remote_problems(root)
    if a.summary:
        print(summary(sections, problems, a.verify, root))
    else:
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
    with Lock(report, exclusive=False):
        fm, sections = load(report, root)
    found = None
    for s in sections or []:
        if s["skill"] != a.skill:
            continue
        if plan_field(s) != (rel, h):
            continue
        if a.run and s["fields"].get("実行 ID", {}).get("value") != a.run:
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

    cp = sub.add_parser("check")
    common(cp)
    cp.add_argument("--require")
    cp.add_argument("--verify", action="store_true")
    cp.add_argument("--remote", action="store_true")
    cp.add_argument("--summary", action="store_true")

    vp = sub.add_parser("verdict")
    common(vp)
    vp.add_argument("--skill", required=True)
    vp.add_argument("--plan", required=True)
    vp.add_argument("--run")
    vp.add_argument("--after")

    hp = sub.add_parser("hash")
    common(hp)
    hp.add_argument("--plan", required=True)

    rp = sub.add_parser("run-id")
    common(rp)
    op = sub.add_parser("rotate")
    common(op)

    a = p.parse_args(argv)
    fn = {"append": cmd_append, "check": cmd_check, "verdict": cmd_verdict, "hash": cmd_hash,
          "run-id": cmd_run_id, "rotate": cmd_rotate}[a.subcmd]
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
