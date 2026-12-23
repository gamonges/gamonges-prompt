#!/usr/bin/env python3
"""PR の図解（1 枚の HTML）を作り、GitHub の Pull Request Artifacts に載せる。手順は ../reference/pr-visual.md。

facts   … PR の版・差分の一覧・状態の定義の前後の中身を GitHub から読む
build   … 書き手のデータを検査し、HTML を作る。ネットワークに触れない。stdout は HTML の sha256
publish … build と同じ検査と描画をやり直し、sha256 が同じときだけ投稿する。stdout は図解の URL

終了コード: 0 成功 / 2 引数 / 3 データ / 4 前提 / 5 想定外 / 6 投稿 / 7 投稿はできたが本文の案内を書けない
"""

import sys

sys.dont_write_bytecode = True  # repo の中から import するので、__pycache__ を残さない

import argparse
import hashlib
import importlib.util
import json
import os
import re
import subprocess
import tempfile
import traceback
import unicodedata
from urllib.parse import quote

import pr_visual_draw as draw

NAME = "pr-visual"
BEGIN, END = "<!-- pr-visual:begin -->", "<!-- pr-visual:end -->"
PR_URL = re.compile(r"https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/pull/([1-9][0-9]*)\Z")
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+")
OWN = ("new", "mod")  # この PR の差分を持つ箱
KINDS = ("new", "mod", "other", "ext")
SIDES = ("show", "act")  # 画面の PR の 2 枚。表示の図と、操作の図
MAX_FIGURES = 8


class Stop(Exception):
    """rc を持って終わる。where はデータの中の場所。message にデータや GitHub の応答の値を入れない"""

    def __init__(self, rc, where, message):
        Exception.__init__(self, message)
        self.rc, self.where, self.message = rc, where, message


def bad(where, message):
    raise Stop(3, where, message)


def say(message):
    sys.stderr.write(message + "\n")


def write_atomic(path, text):
    """失敗したときに、前からある出力を壊さない"""
    tmp = None
    try:
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)))
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        os.replace(tmp, path)
    except OSError as x:
        if tmp and os.path.exists(tmp):
            os.remove(tmp)
        raise Stop(2, "--out", "書けない（%s）" % type(x).__name__)


# ---------------------------------------------------------------- GitHub
class GhError(Exception):
    def __init__(self, status, message):
        Exception.__init__(self, message)
        self.status, self.message = status, message


def gh(endpoint, *args, **kw):
    """gh api の stdout。手元の checkout と GH_HOST に依らないよう、host と repo をいつも明示する"""
    data = kw.get("data")
    cmd = ["gh", "api", "--hostname", "github.com"] + list(args)
    if data is not None:
        cmd += ["--input", "-"]
    limit = int(os.environ.get("PR_VISUAL_GH_TIMEOUT") or 60)
    try:
        r = subprocess.run(cmd + [endpoint], input=json.dumps(data).encode() if data is not None else b"",
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=limit)
    except subprocess.TimeoutExpired:
        raise GhError(None, "時間切れ（%d 秒）" % limit)
    except OSError:
        raise GhError(None, "gh を起動できない")
    if r.returncode:
        m = re.search(rb"HTTP (\d{3})", r.stderr)
        raise GhError(int(m.group(1)) if m else None, "HTTP " + m.group(1).decode() if m else "gh が失敗した（認証と接続を確かめる）")
    return r.stdout.decode("utf-8", "replace")


def misshapen(what):
    raise Stop(4, what, "GitHub から読めない: 応答の形が違う")


def read(what, endpoint, *args):
    """読み取りの失敗は、どれも「前提を確かめられない」（rc=4）。読めなかったものを「無い」とみなさない"""
    try:
        return json.loads(gh(endpoint, *args))
    except GhError as x:
        hint = "。Pull Request Artifacts の preview が無効か、権限が無い" if what == "図解の一覧" and x.status == 404 else ""
        raise Stop(4, what, "GitHub から読めない: %s%s" % (x.message, hint))
    except ValueError:
        raise Stop(4, what, "GitHub から読めない: 応答が JSON でない")


def read_pages(what, endpoint):
    pages = read(what, endpoint, "--paginate", "--slurp")
    if not isinstance(pages, list) or not all(isinstance(p, list) and all(isinstance(x, dict) for x in p) for p in pages):
        misshapen(what)
    return [x for p in pages for x in p]


def read_pr(root):
    p = read("PR", root)
    try:
        if not isinstance(p["body"], (str, type(None))):
            misshapen("PR")
        return {"state": p["state"], "merged": bool(p.get("merged")), "title": p["title"], "body": p["body"] or "", "changed": p["changed_files"], "head_sha": p["head"]["sha"],
                "head_ref": p["head"]["ref"], "base_sha": p["base"]["sha"], "base_ref": p["base"]["ref"]}
    except (KeyError, TypeError):
        misshapen("PR")


FILE_KEYS = ("filename", "status", "additions", "deletions", "sha", "previous_filename")


def read_files(root):
    files = [{k: f.get(k) for k in FILE_KEYS} for f in read_pages("差分の一覧", root + "/files?per_page=100")]
    if not all(isinstance(f["filename"], str) for f in files):
        misshapen("差分の一覧")
    return sorted(files, key=lambda f: f["filename"])


def read_merge_base(repo, pr):
    """base のブランチの先頭ではなく、分かれたコミット。先頭と比べると、ほかの PR の変更が混ざる"""
    c = read("分岐元", "repos/%s/compare/%s...%s?per_page=1" % (repo, pr["base_sha"], pr["head_sha"]))
    try:
        return c["merge_base_commit"]["sha"]
    except (KeyError, TypeError):
        misshapen("分岐元")


# ---------------------------------------------------------------- facts
def listing_like(text, path):
    """ディレクトリかサブモジュールを読んだときに返る JSON の形か。同じ形の中身を持つファイルもありうる"""
    try:
        v = json.loads(text)
    except ValueError:
        return False
    if isinstance(v, dict):
        return v.get("type") == "submodule" and v.get("path") == path
    return isinstance(v, list) and bool(v) and all(isinstance(x, dict) and str(x.get("path")).startswith(path + "/") for x in v)


def read_content(repo, path, sha, may_lack):
    url = "repos/%s/contents/%s?ref=%s" % (repo, quote(path), sha)
    try:
        text = gh(url, "-H", "Accept: application/vnd.github.raw+json")
    except GhError as x:
        if x.status == 404:
            return None if may_lack else False
        raise Stop(4, "--state-file", "%s を読めない: %s" % (path, x.message))
    if listing_like(text, path):
        got = read("--state-file", url, "-H", "Accept: application/vnd.github.object+json")
        if not isinstance(got, dict) or "type" not in got:
            misshapen("--state-file")
        if got["type"] != "file":
            raise Stop(2, "--state-file", "%s はファイルではない" % path)
    return text


def state_file(repo, path, files, head, base):
    f = next((x for x in files if x["filename"] == path), None)
    moved = any(x["status"] == "renamed" and x["previous_filename"] == path for x in files)
    status = f["status"] if f else ""
    before = f["previous_filename"] if status == "renamed" else path
    new = read_content(repo, path, head, status == "removed" or moved)
    old = read_content(repo, before, base, status in ("added", "copied"))
    if not isinstance(new, str) and not isinstance(old, str):
        raise Stop(2, "--state-file", "%s が、変更の前にも後にも無い" % path)
    if new is False or old is False:
        # 読めなかっただけの側を「無い」とみなすと、全部の値が新規か廃止と出る
        raise Stop(4, "--state-file", "%s の片方の版が無く、差分の一覧とも合わない" % path)
    return {"path": path, "head": new, "base": old}


def mentioned(path, text):
    """計画の文面に、パスの全体か末尾の 2 区切りが出てくるか。名前だけでは SKILL.md などが別の計画に当たる"""
    parts = path.split("/")
    for p in {path, "/".join(parts[-2:])}:
        left = r"(?<![0-9A-Za-z_./-])" if "/" not in p else r"(?<![0-9A-Za-z_.-])"
        if p in text and re.search(left + re.escape(p) + r"(?![0-9A-Za-z_/-])", text):
            return True
    return False


def table_cells(line):
    """表の 1 行のセル。行末の | は省いてよい書き方なので、無ければ最後の文字までを読む"""
    cells = [c.replace("\\|", "|").strip() for c in re.split(r"(?<!\\)\|", line.strip())]
    return cells[1:len(cells) - (cells[-1] == "")] if line.strip().startswith("|") else []


def read_transitions(text):
    """計画の「## 状態の移り変わり」の表から、対象ごとに番号と種別だけを写す（図との食い違いを build が伝えるため。
    表の決まりは design/reference/state-transitions.md）。番号を読めない行があっても止めず、数だけを unread に残す"""
    out, fence, inside, cols = [], "", False, None
    for line in text.split("\n"):
        m = re.match(r" {0,3}(`{3,}|~{3,})", line)
        if fence:
            fence = "" if m and m.group(1).startswith(fence) else fence
            continue
        if m:
            fence, cols = m.group(1), None
        elif re.match(r"##? ", line):
            inside, cols = line[2:].strip() == "状態の移り変わり" and line.startswith("## "), None
        elif inside and line.startswith("### "):
            out.append({"title": line[4:].strip(), "rows": [], "unread": 0})
            cols = None
        elif inside and out:
            cells = table_cells(line)
            if not cells:
                cols = None
            elif "番号" in cells and "種別" in cells:
                cols = cells.index("番号"), cells.index("種別")
            elif cols and len(cells) > max(cols) and re.match(r"[0-9]{1,4}\Z", cells[cols[0]]):
                out[-1]["rows"].append({"no": int(cells[cols[0]]), "by": cells[cols[1]]})
            elif cols and not all(re.match(r":?-+:?\Z", c) for c in cells):  # 見出しの下の区切りの行は数えない
                out[-1]["unread"] += 1
    return out


def read_plan(path, files):
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except (OSError, ValueError) as x:
        raise Stop(2, "--plan", "%s を読めない（%s）" % (path, type(x).__name__))
    front = re.match(r"---\n(.*?\n)??---\n", text, re.S)
    m = front and re.search(r"^title: *(.+)$", front.group(1) or "", re.M) or re.search(r"^# +(.+)$", text[front.end() if front else 0:], re.M)
    return {"path": path, "title": m.group(1).strip().strip("\"'") if m else "", "matched": sum(mentioned(f["filename"], text) for f in files), "files": len(files),
            "transitions": read_transitions(text)}


# 箱のまとまりを考えるときに先に外すもの。材料の表示だけに使い、箱の割り当てには使わない
ASIDE = (("テスト・見本", re.compile(r"(^|/)(__tests__|tests?|mocks|fixtures)/|\.(test|spec|stories)\.[^/]*\Z|_test\.[^/]*\Z")),
         ("文言", re.compile(r"(^|/)(i18n|locales|translations)/")),
         ("生成物", re.compile(r"(^|/)generated/|\.gen\.[^/]*\Z|\.snap\Z|(^|/)([^/]+\.lock|pnpm-lock\.yaml|package-lock\.json|go\.sum)\Z")))


def groups(names):
    """戻り値は（まとまり → 件数の並び, 別に数えたもの → 件数）。件数の多いディレクトリだけを下へ割るので、どのファイルも 1 か所に 1 回だけ数える"""
    aside, body, out = {}, [], []
    for name in names:
        kind = next((k for k, pat in ASIDE if pat.search(name)), None)
        if kind:
            aside[kind] = aside.get(kind, 0) + 1
        else:
            body.append(name)
    most = max(12, len(body) // 6)

    def split(prefix, inside):
        kids, here = {}, 0
        for name in inside:
            head, slash, _ = name[len(prefix):].partition("/")
            if slash:
                kids.setdefault(prefix + head + "/", []).append(name)
            else:
                here += 1
        if not kids or (prefix and len(inside) <= most):
            here, kids = len(inside), {}
        if here:
            out.append({"prefix": prefix, "files": here})
        for k in sorted(kids):
            split(k, kids[k])
    split("", body)
    return out, aside


def cmd_facts(a):
    m = PR_URL.match(a.pr)
    if not m:
        raise Stop(2, "--pr", "https://github.com/<owner>/<repo>/pull/<番号> の形で渡す")
    if any(not p or p.endswith("/") for p in a.state_file):
        raise Stop(2, "--state-file", "ファイルのパスを渡す（空と、/ で終わるパスは使えない）")
    repo, number = m.group(1) + "/" + m.group(2), int(m.group(3))
    root = "repos/%s/pulls/%d" % (repo, number)
    pr = read_pr(root)
    files = read_files(root)
    if len(files) != pr["changed"]:  # API が返すのは 3,000 件まで。欠けた一覧と照らすと、差分にあるファイルを「無い」と誤る
        raise Stop(4, "差分の一覧", "PR の変更は %d 件なのに、一覧は %d 件" % (pr["changed"], len(files)))
    merge = read_merge_base(repo, pr)
    states = [state_file(repo, p, files, pr["head_sha"], merge) for p in a.state_file]
    again = read_pr(root)
    if any(pr[k] != again[k] for k in ("head_sha", "head_ref", "base_sha", "base_ref")):
        raise Stop(4, "PR", "読んでいる途中で head か base が変わった。facts からやり直す")
    parts, aside = groups([f["filename"] for f in files])
    out = {"repo": repo, "number": number, "state": again["state"], "title": pr["title"], "head_sha": pr["head_sha"], "head_ref": pr["head_ref"],
           "base_sha": pr["base_sha"], "base_ref": pr["base_ref"], "merge_base": merge, "files": files, "groups": parts, "aside": aside,
           "plans": [read_plan(p, files) for p in a.plan], "state_files": states}
    write_atomic(a.out, json.dumps(out, ensure_ascii=False, indent=1) + "\n")
    say("%s #%d（%s）: 変更 %d ファイル" % (repo, number, again["state"], len(files)))
    for p in out["plans"]:
        say("計画 %s: 差分の %d ファイルのうち %d が出てくる" % (p["path"], len(files), p["matched"]))
    if again["state"] != "open":  # HTML だけを見る用途があるので止めない。止めるのは publish（GitHub を読み直して決める）
        say("警告: この PR は%s、図解を載せられない（build までは作れる）" % ("マージ済みで" if again["merged"] else "閉じていて"))


# ---------------------------------------------------------------- データの検査: 読む・秘密
def no_repeat(pairs):
    d = dict(pairs)
    if len(d) != len(pairs):
        raise Stop(3, "data", "同じ欄が 2 つある")
    return d


def load_json(path, name, rc, hook=None):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f, object_pairs_hook=hook)
    except json.JSONDecodeError as x:
        raise Stop(rc, name, "JSON の誤り（%d 行 %d 桁）" % (x.lineno, x.colno))
    except (OSError, ValueError) as x:
        raise Stop(2, "--" + name, "読めない（%s）" % type(x).__name__)


def load_facts(path):
    f = load_json(path, "facts", 4)
    try:
        m = PR_URL.match("https://github.com/%s/pull/%d" % (f["repo"], f["number"]))
        shas = [f["head_sha"], f["merge_base"]]
        ok = m and all(re.match(r"[0-9a-f]{40}\Z", s) for s in shas) and all(isinstance(x["filename"], str) for x in f["files"])
        ok = ok and isinstance(f["title"], str) and f["base_ref"] and all("head" in s and "base" in s for s in f["state_files"])
        ok = ok and isinstance(f["plans"], list) and all(isinstance(p["matched"], int) and isinstance(p["transitions"], list) for p in f["plans"])
        ok = ok and all(isinstance(t["title"], str) and isinstance(t["unread"], int) and all(isinstance(r["no"], int) and isinstance(r["by"], str) for r in t["rows"]) for p in f["plans"] for t in p["transitions"])
    except (KeyError, TypeError):
        ok = False
    if not ok:
        raise Stop(4, "facts", "形が違う。facts からやり直す")
    return f


def secret_finder():
    """秘密の形の正典は worker-spec.py。検査できないまま先へは進まない"""
    here = os.path.dirname(os.path.realpath(__file__))
    try:
        spec = importlib.util.spec_from_file_location("worker_spec", os.path.join(here, "../../../scripts/worker-spec.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        mod.find_secret("")
        return mod.find_secret
    except Exception as x:
        raise Stop(4, "worker-spec.py", "秘密の検査の関数を読めない（%s）" % type(x).__name__)


def join(where, key):
    return key if where == "data" else where + "." + key


def scan(v, where, found):
    """全部の文字列とキーを見る。当たった値は、どこにも出さない"""
    if isinstance(v, str) and found(v):
        bad(where, "秘密・メールアドレス・URL の形がある")
    elif isinstance(v, list):
        for i, x in enumerate(v):
            scan(x, "%s[%d]" % (where, i), found)
    elif isinstance(v, dict):
        for k in v:
            if found(k):
                bad(where, "欄の名前に、秘密・メールアドレス・URL の形がある")
        for k, x in v.items():
            scan(x, join(where, k), found)


# ---------------------------------------------------------------- データの検査: 形
def S(most, empty=False):
    def check(v, where):
        if not isinstance(v, str):
            bad(where, "文字列で書く")
        if not v.strip() and not empty:
            bad(where, "空")
        if "\n" in v or "\r" in v:
            bad(where, "改行がある")
        if any(unicodedata.category(c) in ("Cc", "Cf", "Cs", "Zl", "Zp") for c in v):
            bad(where, "制御文字がある")
        if len(v) > most:
            bad(where, "長い（%d 字まで。今は %d 字）" % (most, len(v)))
    return check


def L(item, least, most):
    def check(v, where):
        if not isinstance(v, list):
            bad(where, "並び（[]）で書く")
        if not least <= len(v) <= most:
            bad(where, "%s%d〜%d 個にする（今は %d 個）" % ("空。" if not v else "", least, most, len(v)))
        for i, x in enumerate(v):
            item(x, "%s[%d]" % (where, i))
    return check


def O(need, more=None):
    more = more or {}

    def check(v, where):
        if not isinstance(v, dict):
            bad(where, "{} で書く")
        for k in v:
            if k not in need and k not in more:
                bad(where, "知らない欄がある: %s" % k)
        for k in need:
            if k not in v:
                bad(join(where, k), "無い")
        for k, x in v.items():
            (need.get(k) or more[k])(x, join(where, k))
    return check


def E(*words):
    def check(v, where):
        if v not in words:
            bad(where, "使えない語（使えるのは %s）" % "・".join(words))
    return check


def B(v, where):
    if not isinstance(v, bool):
        bad(where, "true か false で書く")


def N(least, most):
    def check(v, where):
        if isinstance(v, bool) or not isinstance(v, int) or not least <= v <= most:
            bad(where, "%d〜%d の整数で書く" % (least, most))
    return check


def ident(v, where):
    if not isinstance(v, str) or not re.match(r"[A-Za-z0-9_-]{1,40}\Z", v):
        bad(where, "英数字と - _ の 40 字までで書く")


def path(v, where):
    S(300)(v, where)
    parts = (v[:-1] if v.endswith("/") else v).split("/")
    if any(p in ("", ".", "..") for p in parts):
        bad(where, "repo の直下からの相対パスで書く")
    if any("**" in p and p != "**" for p in parts) or parts[-1] == "**":
        bad(where, "** は、区切り 1 つの全体にだけ使え、最後の区切りには書けない")


def sides_of(word):
    """移り変わりの行の端。create（まだ無い）は from だけ、gone（消える）は to だけに、単独で書く"""
    def check(v, where):
        if isinstance(v, str) and v != word:
            bad(where, '"%s" か、値の id の並び（[]）で書く' % word)
        if v != word:
            L(ident, 1, 8)(v, where)
    return check


LABEL, LINE = S(60), S(160)
LAYER = O({"id": ident, "name": LABEL, "paths": L(path, 0, 30)}, {"side": E(*SIDES)})
DOMAIN = O({"id": ident, "name": LABEL, "paths": L(path, 1, 30)}, {"shared": B})
FLOW = O({"nodes": L(O({"id": ident, "type": E("start", "step", "decision", "fail", "end"), "label": LABEL},
                       {"body": LINE, "kind": E(*KINDS), "lane": E("main", "side")}), 4, 14),
          "edges": L(O({"from": ident, "to": ident}, {"label": LABEL}), 3, 30)})
VIEW = O({"title": LABEL,
          "nodes": L(O({"id": ident, "layer": ident, "label": LABEL, "kind": E("act", *KINDS)},
                       {"paths": L(path, 1, 30), "domain": ident, "col": N(0, 3), "place": ident}), 2, 12),
          "edges": L(O({"from": ident, "to": ident},
                       {"label": LABEL, "type": E("call", "implements"), "via": E(*draw.VIA), "change": E("new", "mod"),
                        "at": L(path, 1, 5), "allowed": S(80)}), 0, 16)}, {"side": E(*SIDES)})
STATES = O({"title": LABEL, "files": L(path, 1, 5),
            "nodes": L(O({"id": ident, "label": LABEL, "value": LABEL}), 2, 8),
            "moves": L(O({"no": N(1, 99), "from": sides_of("create"), "to": sides_of("gone")},
                         {"by": E(*draw.BY), "trigger": LABEL, "when": LINE, "then": LINE, "change": E("new", "mod"), "skip": B}), 1, 25)},
           {"plan_table": O({"plan": N(0, 99), "title": LABEL})})
SEQUENCE = O({"title": LABEL, "actors": L(O({"id": ident, "label": LABEL, "kind": E(*KINDS)}), 2, 5),
              "steps": L(O({"from": ident, "to": ident, "label": LABEL},
                           {"type": E("call", "async", "reply"), "after": L(N(1, 12), 1, 5), "reason": LINE}), 2, 12)})
DATA = O({"source": E("plan", "plans", "diff"), "why": O({"problem": S(160, True), "goal": LINE}),
          "method": L(O({"title": LABEL}, {"body": S(160, True)}), 1, 4), "flow": FLOW, "layer_basis": S(120), "layers": L(LAYER, 1, 12),
          "views": L(VIEW, 1, 6)},
         {"source_note": S(120, True), "domain_basis": S(120), "domains": L(DOMAIN, 1, 8),
          "domain_rule": O({"basis": S(120), "forbids": L(E("from-shared", *draw.VIA), 1, 9)}), "adapter_name": S(16),
          "states": L(STATES, 0, 2), "sequences": L(SEQUENCE, 0, 2),
          "omitted": O({}, dict.fromkeys(("states", "sequences", "fail") + SIDES, LINE)), "changes_from_plan": L(LINE, 0, 10)})


def unique(items, where):
    seen = {}
    for i, x in enumerate(items):
        if x["id"] in seen:
            bad("%s[%d].id" % (where, i), "同じ id が 2 つある")
        seen[x["id"]] = x
    return seen


def ends(edges, by, where, repeat=lambda ed: False):
    seen = set()
    for i, ed in enumerate(edges):
        for k in ("from", "to"):
            if ed[k] not in by:
                bad("%s[%d].%s" % (where, i, k), "その id の箱が無い")
        if ed["from"] == ed["to"]:
            bad("%s[%d]" % (where, i), "自分へ向かう矢印は描けない。箱の文に書く")
        if (ed["from"], ed["to"]) in seen and not repeat(ed):
            bad("%s[%d]" % (where, i), "同じ向きの矢印が 2 つある。1 本にまとめて文字に並べる")
        seen.add((ed["from"], ed["to"]))


def reach(start, pairs):
    seen, todo = set(start), list(start)
    while todo:
        a = todo.pop()
        for x, y in pairs:
            if x == a and y not in seen:
                seen.add(y)
                todo.append(y)
    return seen


def check_flow(f):
    nodes, edges = f["nodes"], f["edges"]
    by = unique(nodes, "flow.nodes")
    ends(edges, by, "flow.edges")
    if sum(n["type"] == "start" for n in nodes) != 1 or not any(n["type"] == "end" for n in nodes):
        bad("flow.nodes", "start はちょうど 1 つ、end は 1 つ以上にする")
    order = {n["id"]: i for i, n in enumerate(nodes)}
    for i, n in enumerate(nodes):
        at, t = "flow.nodes[%d]" % i, n["type"]
        shown = {"step": ("kind", "lane", "body"), "decision": ("kind",), "fail": ("body",)}.get(t, ())
        for k in ("kind", "lane", "body"):
            if k in n and k not in shown:
                bad(at + "." + k, "%s の箱には書けない" % t)
        if t in ("step", "decision") and "kind" not in n:
            bad(at + ".kind", "無い")
        out = [j for j, ed in enumerate(edges) if ed["from"] == n["id"]]
        if t == "decision":
            if not 2 <= len(out) <= 3:
                bad(at, "判断から出る矢印は 2〜3 本にする（今は %d 本）" % len(out))
            for j in out:
                if not edges[j].get("label"):
                    bad("flow.edges[%d].label" % j, "無い。分岐の矢印には、どの場合かを書く")
        elif t == "fail":
            if len(out) > 1 or any(order[edges[j]["to"]] >= i for j in out):
                bad("flow.edges[%d]" % out[0], "失敗から出せるのは、前の箱へ戻る 1 本だけ")
        elif len(out) != (0 if t == "end" else 1):
            bad(at, "%s から出る矢印は %d 本にする（今は %d 本）" % (t, 0 if t == "end" else 1, len(out)))
    pairs = [(ed["from"], ed["to"]) for ed in edges]
    fore = reach([n["id"] for n in nodes if n["type"] == "start"], pairs)
    back = reach([n["id"] for n in nodes if n["type"] in ("end", "fail")], [(b, a) for a, b in pairs])
    for i, n in enumerate(nodes):
        if n["id"] not in fore:
            bad("flow.nodes[%d]" % i, "始まりから届かない")
        if n["id"] not in back:
            bad("flow.nodes[%d]" % i, "終わりにも失敗の行き先にも届かない")


def check_sides(d):
    """side を使うなら、views の先頭に表示・操作の順で各 1 枚まで。戻り値は、使った side"""
    sides = [v.get("side") for v in d["views"]]
    used = [s for s in sides if s]
    if used and (sides[:len(used)] != used or used not in (["show"], ["act"], ["show", "act"])):
        bad("views", "side のある図は、先頭に show・act の順で各 1 枚までにする")
    for i, x in enumerate(d["layers"]):
        if x.get("side") and x["side"] not in used:
            bad("layers[%d].side" % i, "その side の図が無い")
    return used


def check_omitted(d, used):
    lacks = {"states": not d["states"], "sequences": not d["sequences"], "fail": not any(n["type"] == "fail" for n in d["flow"]["nodes"])}
    for k in SIDES:
        if used:
            lacks[k] = k not in used
        elif k in d["omitted"]:
            bad("omitted." + k, "side を使わない図では書けない")
    for k, lack in lacks.items():
        if lack and k not in d["omitted"]:
            bad("omitted." + k, "図に無いので、無い理由を 1 行書く")
        if not lack and k in d["omitted"]:
            bad("omitted." + k, "図にあるので、理由は書けない")


def check_shape(d):
    DATA(d, "data")
    for k, v in (("states", []), ("sequences", []), ("omitted", {}), ("changes_from_plan", []), ("source_note", "")):
        d.setdefault(k, v)
    if not d["why"]["problem"].strip() and d["source"] != "diff":
        bad("why.problem", "空。空にできるのは source が diff のときだけ")
    total = 1 + len(d["views"]) + len(d["states"]) + len(d["sequences"])
    if total > MAX_FIGURES:
        bad("図の合計", "%d 枚ある。流れを含めて %d 枚までにする" % (total, MAX_FIGURES))
    check_flow(d["flow"])
    check_omitted(d, check_sides(d))
    if "domains" in d:
        if "domain_basis" not in d:
            bad("domain_basis", "無い。domains があるときは要る")
    else:
        for k in ("domain_basis", "domain_rule", "adapter_name"):
            if k in d:
                bad(k, "domains が無いときは書けない")


# ---------------------------------------------------------------- データの検査: 差分との照合
def part_fits(spec, name):
    """1 つの区切りの照合。* だけなら何でもよい（空は無い）。間の文字列は左から順に、最初に見つかった所を取る"""
    if spec == "*":
        return bool(name)
    head, *rest = spec.split("*")
    if not rest:
        return name == head
    tail = rest.pop()
    at, end = len(head), len(name) - len(tail)
    if at > end or not name.startswith(head) or not name.endswith(tail):
        return False
    for x in rest:
        at = name.find(x, at, end)
        if at < 0:
            return False
        at += len(x)
    return True


def matches(spec, name):
    """** は 0 個以上の区切り、* は 1 つの区切りの中。ほかの字は、[id] の角括弧も含めて、ただの文字（fnmatch は角括弧を特別に扱う）。
    正規表現にすると、* の多い指定で後戻りが増えて終わらないので、届く位置の集合を 1 区切りずつ進める"""
    names, at = name.split("/"), {0}
    for p in spec.rstrip("/").split("/"):
        if p == "**":
            at = set(range(min(at), len(names))) if at else at
        else:
            at = {i + 1 for i in at if i < len(names) and part_fits(p, names[i])}
    return any(i < len(names) for i in at) if spec.endswith("/") else len(names) in at


def detail(spec):
    """指定の詳しさ。大きい方が勝つ: ファイルの指定 > 深さ（** を除く）> 文字だけの区切りの数 > * の少なさ"""
    parts = [p for p in spec.rstrip("/").split("/") if p != "**"]
    return (not spec.endswith("/"), len(parts), sum("*" not in p for p in parts), -spec.count("*"))


def owners(items, name):
    """最も詳しい指定を持つもの。同点なら 2 つ以上を返す"""
    best, out = None, []
    for x in items:
        for spec in x.get("paths", []):
            if matches(spec, name):
                k = detail(spec)
                if best is None or k > best:
                    best, out = k, [x]
                elif k == best and x not in out:
                    out.append(x)
    return out


def on_side(view, layers, name):
    """side のある図で数えるファイルか。画面のディレクトリを指す箱が、表示の図では部品、操作の図では hook だけを数えるようにする。
    層が無い・1 つに決まらないファイルは残し、箱の層を確かめるところで止める"""
    got = owners(layers, name) if view.get("side") else []
    return len(got) != 1 or got[0].get("side") == view["side"]


def assign(view, where, files, layers):
    """差分のファイルを、1 つの図の中で 1 つの箱にだけ割り当てる"""
    specs = {}
    for i, n in enumerate(view["nodes"]):
        at = "%s.nodes[%d].paths" % (where, i)
        if n["kind"] in OWN and "paths" not in n:
            bad(at, "無い。new・mod の箱には、差分のファイルが要る")
        if n["kind"] not in OWN and "paths" in n:
            bad(at, "%s の箱には書けない" % n["kind"])
        for p in n.get("paths", []):
            if p in specs:
                bad(at, "同じ指定が別の箱（か同じ箱）にもある")
            specs[p] = i
            if not any(matches(p, f) for f in files):
                flat = lambda s: unicodedata.normalize("NFC", s)
                alike = any(matches(flat(p), flat(f)) for f in files)  # 濁点などの持ち方だけが違う名前。見た目では気づけない
                bad(at, "差分に当たるファイルが無い指定がある" + ("（見た目は同じで、文字の形が違う）。facts のファイル名をそのまま写す" if alike else ""))
    own = {n["id"]: [] for n in view["nodes"]}
    for f in files:
        got = owners(view["nodes"], f)
        if got and not on_side(view, layers, f):
            continue
        if len(got) > 1:
            bad(where + ".nodes", "1 つのファイルが、同じ詳しさで 2 つの箱に当たる")
        if got:
            own[got[0]["id"]].append(f)
    for i, n in enumerate(view["nodes"]):
        at = "%s.nodes[%d]" % (where, i)
        n["files"] = len(own[n["id"]])
        if n["kind"] in OWN and not own[n["id"]]:
            bad(at + ".paths", "差分に当たるファイルが残らない（どれも、より詳しい指定の箱か、別の side の層に入る）")
        if n["kind"] == "new" and any(files[f]["status"] != "added" for f in own[n["id"]]):
            bad(at, "kind が new なのに、新規でないファイルを含む。mod にするか、箱を分ける")
    return own


def place_of(items, names, at, what):
    """箱のファイルがある層・領域。名前 → 件数"""
    count = {}
    for f in names:
        got = owners(items, f)
        if not got:
            bad(at, "どの%sにも当たらないファイルを含む。%sの paths に足すか、箱から外す" % (what, what))
        if len(got) > 1:
            bad(at, "ファイルが、同じ詳しさで 2 つの%sに当たる: %s" % (what, "・".join(x["name"] for x in got)))
        count.setdefault(got[0]["id"], []).append(f)
    return {k: len(v) for k, v in count.items()}


def check_acts(d, view, where, shown):
    """操作の箱。領域は、操作する場所の箱と同じにする（書き手が別の領域を書けると、またぐ結合が領域の中の扱いになり、検査を抜ける）"""
    acts = 0
    for i, n in enumerate(view["nodes"]):
        at = "%s.nodes[%d]" % (where, i)
        if n["kind"] != "act":
            if "place" in n:
                bad(at + ".place", "act の箱にだけ書ける")
            continue
        acts += 1
        if view.get("side") != "act":
            bad(at + ".kind", "act は、操作の図（side が act）だけで使える")
        if shown is None:
            if "place" in n:
                bad(at + ".place", "表示の図が無いときは書けない")
            continue
        if "place" not in n:
            bad(at + ".place", "無い。操作する場所の、表示の図の箱の id を書く")
        if n["place"] not in shown:
            bad(at + ".place", "その id の箱が、表示の図に無い")
        if "domain" in n:
            bad(at + ".domain", "place があるときは書けない（場所の箱と同じ領域になる）")
        n["spot"], n["fresh"] = shown[n["place"]]["label"], shown[n["place"]]["kind"] == "new"
        if "domains" in d:
            n["domain"] = shown[n["place"]]["domain"]
    if view.get("side") == "act" and not acts:
        bad(where + ".nodes", "操作の図には、操作（act）の箱が 1 個以上要る")


def check_boxes(d, view, where, own):
    layers = {x["id"]: x for x in d["layers"]}
    doms = {x["id"]: x for x in d.get("domains", [])}
    per = {}
    for i, n in enumerate(view["nodes"]):
        at = "%s.nodes[%d]" % (where, i)
        if n["layer"] not in layers:
            bad(at + ".layer", "その id の層が無い")
        if view.get("side") and layers[n["layer"]].get("side") != view["side"]:
            bad(at + ".layer", "この図と side の違う層の箱は置けない")
        per.setdefault(n["layer"], []).append((at, n))
        if doms:
            if "col" in n:
                bad(at + ".col", "domains があるときは書けない（列は領域で決まる）")
            if n["kind"] in OWN and "domain" in n:
                bad(at + ".domain", "new・mod の箱には書けない（ファイルのパスから決まる）")
            if n["kind"] not in OWN and "domain" not in n:
                bad(at + ".domain", "無い。ファイルを持たない箱には、領域の id が要る")
            if n.get("domain", next(iter(doms))) not in doms:
                bad(at + ".domain", "その id の領域が無い")
        elif "domain" in n:
            bad(at + ".domain", "domains が無いときは書けない")
        if n["kind"] not in OWN:
            continue
        if not layers[n["layer"]]["paths"]:
            bad("layers[%d].paths" % d["layers"].index(layers[n["layer"]]), "空。差分のファイルを持つ箱がある層には要る")
        wrong = [k for k in place_of(d["layers"], own[n["id"]], at, "層") if k != n["layer"]]
        if wrong:
            bad(at + ".layer", "ファイルの場所と合わない。正しい層: %s" % layers[wrong[0]]["name"])
        if doms:
            count = place_of(d["domains"], own[n["id"]], at, "領域")
            if len(count) > 1:
                # 1 つに寄せると、またぐ結合が箱の中に隠れる
                bad(at, "2 つ以上の領域のファイルを含む。箱を領域ごとに分ける: %s" % "・".join("%s %d" % (doms[k]["name"], v) for k, v in count.items()))
            n["domain"] = next(iter(count))
    if len(per) > 5:
        bad(where + ".nodes", "1 枚に出せる層は 5 つまで（今は %d）" % len(per))
    for ns in per.values():
        if len(ns) > 8:
            bad(where + ".nodes", "1 つの層の箱は 8 つまで（今は %d）" % len(ns))
        cols = {}
        for k, (at, n) in enumerate(ns):
            if "col" in n and len(ns) > 4:
                bad(at + ".col", "1 つの層に 5 つ以上の箱があるときは書けない")
            c = n.get("col", k)
            if c in cols and len(ns) <= 4:
                bad(at + ".col", "同じ層の別の箱と列が重なる")
            cols[c] = n
    if doms and len({n["domain"] for n in view["nodes"]}) > 5:
        bad(where + ".nodes", "1 枚に出せる領域は 5 つまで。2 枚目以降に分ける")


def check_edges(d, view, where, own, files, spots):
    """spots = 表示の図の、箱 → ファイル。操作の箱はファイルを持たず、結合が書いてあるのは場所の箱のファイル"""
    by = {n["id"]: n for n in view["nodes"]}
    shared = {x["id"] for x in d.get("domains", []) if x.get("shared")}
    forbids = d.get("domain_rule", {}).get("forbids", [])
    crosses = 0
    for i, ed in enumerate(view["edges"]):
        at, a, b = "%s.edges[%d]" % (where, i), by[ed["from"]], by[ed["to"]]
        if a.get("domain") == b.get("domain"):
            for k in ("via", "change", "at", "allowed"):
                if k in ed:
                    bad(at + "." + k, "領域の中の矢印には書けない" if "domains" in d else "domains が無いときは書けない")
            continue
        crosses += 1
        if "via" not in ed:
            bad(at + ".via", "無い。領域をまたぐ矢印には、結合の種類 via が要る")
        if "type" in ed:
            bad(at + ".type", "領域をまたぐ矢印には書けない（via で決まる）")
        if "label" not in ed:
            bad(at + ".label", "無い。領域をまたぐ矢印には、何のための結合かが要る")
        S(40)(ed["label"], at + ".label")
        if ed["via"] == "shared" and b["domain"] not in shared:
            bad(at + ".via", "shared の行き先は、共有の領域だけ")
        if b["domain"] in shared and ed["via"] not in ("shared", "implements", "event"):
            bad(at + ".via", "共有の領域へ向かう矢印に使えるのは shared・implements・event だけ")
        if "change" in ed and "at" not in ed:
            bad(at + ".at", "無い。増えた・変えた結合には、それが書いてあるファイルが要る")
        if "at" in ed and "change" not in ed:
            bad(at + ".at", "change が無いとき（前からの結合）は書けない")
        if (a["kind"] == "new" or a.get("fresh")) and ed.get("change") != "new":
            bad(at + ".change", "new にする。新しい箱（操作の箱なら、新しい場所）から、前からの結合は出ない")
        for k, p in enumerate(ed.get("at", [])):
            if p not in files:
                bad("%s.at[%d]" % (at, k), "差分に無いファイル")
            if files[p]["status"] == "removed":
                bad("%s.at[%d]" % (at, k), "この PR で消したファイル")
            if a["kind"] == "act" and p not in spots.get(a.get("place"), []):
                bad("%s.at[%d]" % (at, k), "操作する場所（place）の箱のファイルでない。場所をこの PR で変えていなければ前からの結合なので、change を書かない")
            if a["kind"] != "act" and p not in own[ed["from"]]:
                bad("%s.at[%d]" % (at, k), "依存する側の箱のファイルでない")
        ed["bad"] = ed["via"] in forbids or ("from-shared" in forbids and a["domain"] in shared)
        if "allowed" in ed:
            if not ed["bad"]:
                bad(at + ".allowed", "規約の外に当たらない結合には書けない")
            ed["bad"] = False
    if crosses > 10:
        bad(where + ".edges", "領域をまたぐ矢印は 1 枚に 10 本まで（今は %d）。領域ごとの図に分ける" % crosses)


def check_views(d, files):
    """戻り値は、1 枚目の図に入らないファイル。画面の PR（side のある図）では、どの図にも入らないファイル"""
    unique(d["layers"], "layers")
    unique(d.get("domains", []), "domains")
    whole, seen, spots, shown = any(v.get("side") for v in d["views"]), set(), {}, None
    for i, view in enumerate(d["views"]):
        where = "views[%d]" % i
        by = unique(view["nodes"], where + ".nodes")
        # 領域をまたぐ結合は、同じ 2 つの箱の間に種類の違うものが 2 本ありうる
        ends(view["edges"], by, where + ".edges", lambda ed: "via" in ed)
        check_acts(d, view, where, shown)
        own = assign(view, where, files, d["layers"])
        check_boxes(d, view, where, own)
        check_edges(d, view, where, own, files, spots)
        if view.get("side") == "show":
            shown, spots = by, own
        if i == 0 or whole:
            seen.update(f for v in own.values() for f in v)
    for key, field, what in (("layers", "layer", "層"), ("domains", "domain", "領域")):
        used = {n.get(field) for v in d["views"] for n in v["nodes"]}
        for i, x in enumerate(d.get(key, [])):
            if x["id"] not in used:
                bad("%s[%d]" % (key, i), "どの図にも使わない%sは書けない" % what)
    return [f for f in files if f not in seen]


def has_word(value, text):
    return text is not None and re.search(r"(?<![0-9A-Za-z_])%s(?![0-9A-Za-z_])" % re.escape(value), text) is not None


def new_words(sf):
    """変更の後だけにある、引用符つきの語と大文字の語 → 最初に出る行"""
    pat = re.compile(r"[\"'`]([A-Za-z0-9_.:-]{2,})[\"'`]|(?<![0-9A-Za-z_])([A-Z][A-Z0-9_]+)(?![0-9A-Za-z_])")
    words = lambda t: [(i + 1, m.group(1) or m.group(2)) for i, line in enumerate((t or "").split("\n")) for m in pat.finditer(line)]
    old, out = {w for _, w in words(sf["base"])}, {}
    for line, w in words(sf["head"]):
        if w not in old:
            out.setdefault(w, line)
    return out


def check_moves(st, where):
    """移り変わりの行。どの行を図のどこに置くかは描く側が決めるので、ここでは行として成り立つかだけを見る"""
    by, seen = unique(st["nodes"], where + ".nodes"), set()
    born = [m for m in st["moves"] if m["from"] == "create"]
    if not 1 <= len(born) <= 4:
        bad(where + ".moves", "作る行（from が create）は 1〜4 行にする（今は %d 行）" % len(born))
    if not 1 <= len(st["moves"]) - len(born) <= 12:
        bad(where + ".moves", "作る行を除いて 1〜12 行にする（今は %d 行）" % (len(st["moves"]) - len(born)))
    for j, m in enumerate(st["moves"]):
        at = "%s.moves[%d]" % (where, j)
        if m["no"] in seen:
            bad(at + ".no", "同じ番号が 2 つある")
        seen.add(m["no"])
        for k in ("from", "to"):
            for n, i in enumerate(m[k] if isinstance(m[k], list) else []):
                if i not in by:
                    bad("%s.%s[%d]" % (at, k, n), "その id の値が無い")
                if i in m[k][:n]:
                    bad("%s.%s[%d]" % (at, k, n), "同じ値が 2 つある")
        if m["from"] == "create" and m["to"] == "gone":
            bad(at, "まだ無いものが消えるだけなので、移り変わりではない")
        if m["from"] == m["to"] and len(m["from"]) == 1:
            bad(at, "どこからとどこへが同じ 1 つの値なので、移り変わりではない")
        if m.get("skip"):
            if "change" in m:
                bad(at, "change と skip は一緒に書けない。skip は間の状態を省いた印で、実在する移り変わりではない")
            if "by" in m:
                bad(at + ".by", "skip の行には書けない（省いた間の種別は 1 つに決まらない）")
            if "一部" not in st["title"]:
                bad(where + ".title", "間の状態を省いた（skip）ので、題名に「一部」と書く")
        for k in ("by", "trigger") if not m.get("skip") else ():
            if k not in m:
                bad("%s.%s" % (at, k), "無い")
    pairs = [(a, b) for m in st["moves"] for a in ([""] if m["from"] == "create" else m["from"]) for b in ([] if m["to"] == "gone" else m["to"])]
    live = reach([""], pairs)
    for j, n in enumerate(st["nodes"]):
        if n["id"] not in live:
            bad("%s.nodes[%d]" % (where, j), "始まり（create の行）から届かない")
    return by


def compare_plan(st, where, plans, notes):
    """計画の表との食い違いを伝える。計画は意図、図は差分で、食い違いが正しいこともあるので止めない"""
    at, part = where + ".plan_table", "一部" in st["title"]
    if st["plan_table"]["plan"] >= len(plans):
        bad(at + ".plan", "facts に、その位置の計画が無い")
    tables = [t for t in plans[st["plan_table"]["plan"]]["transitions"] if t["title"] == st["plan_table"]["title"]]
    if len(tables) != 1:
        bad(at + ".title", "その計画の「状態の移り変わり」に、同じ見出しが 2 つ以上ある" if tables else "その計画の「状態の移り変わり」に、その見出しが無い")
    plan, unread = {}, tables[0]["unread"]
    for r in tables[0]["rows"]:
        plan.setdefault(r["no"], []).append(r["by"])
    here = {m["no"]: draw.BY[m["by"]] for m in st["moves"] if not m.get("skip")}  # skip は図だけの合成の行
    lack, more, other = sorted(set(plan) - set(here)), sorted(set(here) - set(plan)), sorted(n for n in here if len(plan.get(n, [])) == 1 and plan[n][0] != here[n])
    say_ = lambda text: notes.append("%s: 計画の表と違う — %s" % (where, text))
    if lack:
        say_("図に無い行: %d 件" % len(lack) if part else "図に無い番号: " + "・".join(map(str, lack)))
    if unread:
        say_("番号を読めない行: %d 件" % unread)
    if any(len(v) > 1 for v in plan.values()):
        say_("同じ番号が 2 つ以上ある: " + "・".join(str(n) for n in sorted(plan) if len(plan[n]) > 1))
    if more and not unread:  # 読めない行にあるかもしれないときは、無いと言わない
        say_("計画に無い番号: " + "・".join(map(str, more)))
    if other:
        say_("種別が違う番号: " + "・".join(map(str, other)))


def check_states(d, facts, notes):
    known = {s["path"]: s for s in facts["state_files"]}
    for i, st in enumerate(d["states"]):
        where = "states[%d]" % i
        by = check_moves(st, where)
        if "plan_table" in st:
            compare_plan(st, where, facts["plans"], notes)
        for j, p in enumerate(st["files"]):
            if p not in known:
                bad("%s.files[%d]" % (where, j), "facts の --state-file に渡していない")
        texts = [known[p] for p in st["files"]]
        for j, n in enumerate(st["nodes"]):
            head, base = (any(has_word(n["value"], t[k]) for t in texts) for k in ("head", "base"))
            if not head and not base:
                bad("%s.nodes[%d].value" % (where, j), "files の中に無い")
            n["kind"] = "same" if head and base else "new" if head else "gone"
        for j, m in enumerate(st["moves"]):
            if m.get("change") == "new" and any(by[x]["kind"] == "gone" for k in ("from", "to") if isinstance(m[k], list) for x in m[k]):
                bad("%s.moves[%d]" % (where, j), "この PR で廃止した状態に、足した移り変わりはつなげない")
        drawn = {n["value"] for n in st["nodes"]}
        more = ["%s:L%d" % (t["path"], line) for t in texts for w, line in new_words(t).items() if w not in drawn]
        if more:
            # 定義のファイルの中身は秘密の検査を通っていないので、語そのものは出さない
            notes.append("%s: 図に無い値の候補: %d 件（%s）" % (where, len(more), "・".join(more[:10]) + (" ほか" if len(more) > 10 else "")))


def check_sequences(d):
    for i, sq in enumerate(d["sequences"]):
        where = "sequences[%d]" % i
        by = unique(sq["actors"], where + ".actors")
        for j, st in enumerate(sq["steps"]):
            at = "%s.steps[%d]" % (where, j)
            for k in ("from", "to"):
                if st[k] not in by:
                    bad(at + "." + k, "その id の主体が無い")
            if any(v > j for v in st.get("after", [])):
                bad(at + ".after", "自分より前の手順の番号だけを書く")
            if "after" in st and "reason" not in st:
                bad(at + ".reason", "無い。入れ替えると何が困るかを書く")
            if "reason" in st and "after" not in st:
                bad(at + ".reason", "after が無い手順には書けない")
        if not any("after" in st for st in sq["steps"]):
            bad(where + ".steps", "守る順番（after）が 1 つも無い。順番の図は要らない")
        used = {st[k] for st in sq["steps"] for k in ("from", "to")}
        for j, a in enumerate(sq["actors"]):
            if a["id"] not in used:
                bad("%s.actors[%d]" % (where, j), "どの手順にも使わない主体は書けない")


# ---------------------------------------------------------------- build
def outside(d):
    """規約の外の結合の数。1 枚の図の中では 1 本ずつ数える。図をまたぐと同じ結合かを決める手がかりが無いので、
    両端の領域と名前・種類・文字・change が全部同じなら、同じ結合をもう一度描いたものとみなす"""
    most = {}
    for v in d["views"]:
        ends_, here = {n["id"]: (n.get("domain"), n["label"]) for n in v["nodes"]}, {}
        for ed in v["edges"]:
            if ed.get("bad"):
                k = (ed.get("change", ""), ends_[ed["from"]], ends_[ed["to"]], ed["via"], ed["label"])
                here[k] = here.get(k, 0) + 1
        for k, n in here.items():
            most[k] = max(n, most.get(k, 0))
    count = lambda change: sum(n for k, n in most.items() if k[0] == change)
    return "規約の外: 新規 %d・変更 %d・前から %d" % (count("new"), count("mod"), count(""))


def unnamed(v, names, key=""):
    """パスの欄（paths・at・files）の値から、差分のファイル名と同じものを除いた写し。box@2x.png の @ はメールアドレスの形に見える"""
    if isinstance(v, dict):
        return {k: unnamed(x, names, k) for k, x in v.items()}
    if isinstance(v, list):
        return ["" if key in ("paths", "at", "files") and isinstance(x, str) and x in names else unnamed(x, names) for x in v]
    return v


def make(facts_path, data_path):
    """検査して描く。戻り値は（facts, HTML, 添える文の並び）。検査の順は変えない: 秘密を先に見ないと、後の理由の文に値が混ざる"""
    facts = load_facts(facts_path)
    data = load_json(data_path, "data", 3, no_repeat)
    secret = secret_finder()
    scan(data, "data", lambda s: secret(s) or "://" in s)
    parts = [f["filename"].split("/") for f in facts["files"]]
    scan(unnamed(data, {"/".join(p[:i]) + ("/" if i < len(p) else "") for p in parts for i in range(1, len(p) + 1)}), "data", EMAIL.search)
    # 題名とファイル名は PR の画面に既に出ている。URL の形は誤検知になるので、秘密だけを見る
    scan({"title": facts["title"], "files": [f["filename"] for f in facts["files"]]}, "facts", secret)
    check_shape(data)
    if data["source"] != "diff" and not any(p["matched"] for p in facts["plans"]):
        bad("source", "差分に当たる計画を facts に渡していない。計画を渡すか、diff にする")
    files = {f["filename"]: f for f in facts["files"]}
    rest = check_views(data, files)
    notes = ["図に入っているファイル: %d / %d" % (len(files) - len(rest), len(files))]
    if data.get("domain_rule"):
        notes.append(outside(data))
    check_states(data, facts, notes)
    check_sequences(data)
    notes += ["図にしなかったもの %s: %s" % kv for kv in sorted(data["omitted"].items())]
    try:
        page, warn = draw.render(data, {"title": facts["title"], "repo": facts["repo"], "number": facts["number"], "head_sha": facts["head_sha"],
                                        "total": len(files), "rest": rest})
    except draw.DrawError as x:
        raise Stop(3, x.where, x.message)
    return facts, page, notes + warn


def digest(page):
    return hashlib.sha256(page.encode("utf-8")).hexdigest()


def cmd_build(a):
    _, page, notes = make(a.facts, a.data)
    write_atomic(a.out, page)
    for n in notes:
        say(n)
    print(digest(page))


# ---------------------------------------------------------------- publish
def code_free(body):
    """コードの囲みと行の中のコードを、同じ長さの空白にする（目印を説明する本文の、例の目印を数えない）"""
    out, fence = [], ""
    for line in body.splitlines(True):
        m = re.match(r"[\s>]*(`{3,}|~{3,})([^\r\n]*)", line)
        if fence:
            if m and m.group(1).startswith(fence) and not m.group(2).strip():
                fence = ""
            line = " " * len(line)
        elif m and not (m.group(1)[0] == "`" and "`" in m.group(2)):
            fence, line = m.group(1), " " * len(line)
        else:
            line = re.sub(r"(?<!`)(`+)(?!`).+?(?<!`)\1(?!`)", lambda x: " " * len(x.group(0)), line)
        out.append(line)
    return "".join(out)


def with_link(body, url):
    """目印の間だけを差し替える。目印が無ければ None"""
    plain = code_free(body)
    a, b = plain.count(BEGIN), plain.count(END)
    if a == b == 0:
        return None
    i, j = plain.find(BEGIN) + len(BEGIN), plain.find(END)
    if (a, b) != (1, 1) or i > j:
        raise Stop(7, "PR の本文", "目印が 1 組でない（片方だけ・複数・逆順）。本文を直してから、同じコマンドを再実行する")
    link = "（[課題・流れ・つながりの図解](%s)。開けないときは GitHub の Feature Preview で Pull Request Artifacts を有効にする）" % url
    return body[:i] + link + body[j:]


EDITS = ("query($owner: String!, $name: String!, $number: Int!) { repository(owner: $owner, name: $name) "
         "{ pullRequest(number: $number) { userContentEdits(first: 10) { nodes { diff } } } } }")


def overwrote(root, body, new):
    """body を読んでから new を書くまでの間に入った編集を、消したか。履歴から決まらなければ None"""
    _, owner, name, _, number = root.split("/")
    try:
        got = json.loads(gh("graphql", data={"query": EDITS, "variables": {"owner": owner, "name": name, "number": int(number)}}))
        seen = [x["diff"] for x in got["data"]["repository"]["pullRequest"]["userContentEdits"]["nodes"]]  # 新しい順。diff は各版の全文
    except (GhError, ValueError, KeyError, TypeError):
        return None
    if new not in seen or not all(isinstance(x, str) for x in seen):
        return None
    older = seen[seen.index(new) + 1:]
    return older[0] != body if body in older else None


def put_body(root, body, new):
    """PR の更新には条件つきの書き込みが無く、最後の読み取りとの間に入った編集は防げない。消したことを、履歴から伝える"""
    why = ""
    try:
        gh(root, "--method", "PATCH", data={"body": new})
        if read_pr(root)["body"] != new:
            why = "書いた後に読み直すと、内容が違う"
    except GhError as x:
        why = "更新に失敗した: %s" % x.message
        if x.status and x.status < 500:  # 断られたので、何も書かれていない
            raise Stop(7, "PR の本文", why)
    except Stop as x:
        why = x.message
    lost, unsure = overwrote(root, body, new), "別の編集を上書きしていないかは、確かめられなかった"
    if lost:  # 同じ publish の再実行は rc=0 になるので、ここで伝えないと気づけない
        raise Stop(7, "PR の本文", "書く直前に入った別の編集を上書きした。PR の本文の編集履歴から、消えた分を戻す" + ("。" + why if why else ""))
    if why:
        raise Stop(7, "PR の本文", why + ("。" + unsure if lost is None else ""))
    if lost is None:
        say("警告: " + unsure)


def write_link(root, url, must):
    try:
        body = read_pr(root)["body"]
        for _ in range(2):
            new = with_link(body, url)
            if new is None:
                if must:
                    raise Stop(7, "PR の本文", "目印が無いので、案内を書けない")
                say("本文に目印が無いので、案内は足していない")
                return
            if new == body:
                return
            now = read_pr(root)["body"]  # 書く直前にもう一度読み、その間の編集は取り込んでから書く
            if now == body:
                return put_body(root, body, new)
            body = now
    except Stop as x:
        raise Stop(7, x.where, x.message)
    raise Stop(7, "PR の本文", "続けて書き換えられているので、上書きしなかった")


PUT_HINT = {404: "Pull Request Artifacts の preview が無効か、権限が無い", 409: "同じ名前で、種別の違う図解がある",
            429: "時間を置いて同じコマンドを再実行する", 503: "時間を置いて同じコマンドを再実行する"}


def check_owner(root):
    """同じ名前の図解が別の人のものなら触らない。戻り値は、自分の図解が既にあるか"""
    listed = read_pages("図解の一覧", root + "/artifacts?commit_oid=all&per_page=100")
    user = read("ログイン名", "user")
    if not isinstance(user, dict):
        misshapen("ログイン名")
    me, mine = user.get("login"), [x for x in listed if x.get("name") == NAME]
    if not all(isinstance(x.get("creator"), (dict, type(None))) for x in mine):
        misshapen("図解の一覧")
    if not me or any((x.get("creator") or {}).get("login") != me for x in mine):
        raise Stop(4, "図解の一覧", "同じ名前の図解の投稿者が、今のログインと違う（か分からない）")
    return bool(mine)


def check_fresh(root, facts):
    """差分が facts のときのままか。base の先頭が進んだだけでは差分は変わらないので、base.sha は比べない"""
    files = read_files(root)
    pr = read_pr(root)
    if pr["state"] != "open":
        raise Stop(4, "PR", "open でない")
    same = files == facts["files"] and all(pr[k] == facts[k] for k in ("head_sha", "base_ref"))
    # head も一覧も同じまま、分岐元だけが変わることがある。状態の新規・廃止は分岐元の中身から決めている
    if not same or read_merge_base(facts["repo"], pr) != facts["merge_base"]:
        raise Stop(4, "PR", "head・base・差分の一覧・分岐元のどれかが facts と違う。facts からやり直す")


def cmd_publish(a):
    if not re.match(r"[0-9a-f]{64}\Z", a.sha256):
        raise Stop(2, "--sha256", "build が出した 64 桁を渡す")
    facts, page, notes = make(a.facts, a.data)
    if digest(page) != a.sha256:
        raise Stop(4, "--sha256", "描き直した HTML が、渡された sha256 と違う。build からやり直し、見直してから渡す")
    repo, root = facts["repo"], "repos/%s/pulls/%d" % (facts["repo"], facts["number"])
    had = check_owner(root)
    check_fresh(root, facts)
    try:
        answer = json.loads(gh("%s/artifacts/%s" % (root, NAME), "--method", "PUT", data={"type": "embedded_html", "body": page}))
    except GhError as x:
        raise Stop(6, "投稿", "%s。%s" % (x.message, PUT_HINT.get(x.status, "直らなければ、同じコマンドを再実行する")))
    except ValueError:
        raise Stop(6, "投稿", "応答が JSON でない。同じコマンドを再実行する")
    number = answer.get("number") if isinstance(answer, dict) else None
    if isinstance(number, bool) or not isinstance(number, int) or number < 1 or answer.get("type") != "embedded_html" or answer.get("commit_oid") is not None:
        raise Stop(6, "投稿", "応答の番号・種別・紐づけが、期待と違う")
    if answer.get("body") != page:
        say("警告: 応答の本文が、送った HTML と違う。画面で確かめる")
    for n in notes:
        say(n)
    url = "https://github.com/%s/pull/%d/artifacts/%d" % (repo, facts["number"], number)
    print(url, flush=True)  # 続きの読み取りの途中で止められても、投稿した先は分かるようにする
    say("図解を%sした" % ("更新" if had else "作成"))
    write_link(root, url, a.require_marker)


def main():
    p = argparse.ArgumentParser(description="PR の図解を作り、Pull Request Artifacts に載せる", allow_abbrev=False)
    sub = p.add_subparsers(dest="cmd", required=True)
    f = sub.add_parser("facts", allow_abbrev=False)
    f.add_argument("--pr", required=True)
    f.add_argument("--out", required=True)
    f.add_argument("--plan", action="append", default=[])
    f.add_argument("--state-file", action="append", default=[])
    f.set_defaults(run=cmd_facts)
    b = sub.add_parser("build", allow_abbrev=False)
    u = sub.add_parser("publish", allow_abbrev=False)
    for x in (b, u):
        x.add_argument("--facts", required=True)
        x.add_argument("--data", required=True)
    b.add_argument("--out", required=True)
    b.set_defaults(run=cmd_build)
    u.add_argument("--sha256", required=True)
    u.add_argument("--require-marker", action="store_true")
    u.set_defaults(run=cmd_publish)
    a = p.parse_args()
    try:
        a.run(a)
    except Stop as x:
        say("pr_visual: %s: %s" % (x.where, x.message))
        return x.rc
    except Exception as x:  # 例外の文には入力の値が入りうるので、名前と場所だけを出す
        at = traceback.extract_tb(x.__traceback__)[-1]
        say("pr_visual: 想定外の例外 %s（%s:L%d）" % (type(x).__name__, os.path.basename(at.filename), at.lineno))
        return 5
    return 0


if __name__ == "__main__":
    sys.exit(main())
