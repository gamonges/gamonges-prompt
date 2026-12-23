#!/usr/bin/env bash
# PR の図解（shared/skills/create-pr/scripts/pr_visual.py・pr_visual_draw.py）の挙動テストと、skill の配線の検査。
#
# 偽の gh を PATH の先頭に置き、facts → build → publish を実際の入口から流す。GitHub には触れない。
# 壊れても「それらしい図」が出るので、通常の動作確認では気づけないものを見る: 差分と合わない箱・
# 違う版への投稿・秘密の混入・失敗した PR に残る嘘の案内・線や文字の重なり。
# 重なりは、出た SVG の座標を読み直して数える（描画の中の判定を使い回すと、判定の誤りが見えない）。
#
# スクリプトは /usr/bin/python3（3.9）でも動かす前提なので、python3 と /usr/bin/python3 の両方で全件を回す。
#
# 起動: bash shared/scripts/tests/test-pr-visual.sh [名前の一部]   引数があれば、その語を含む組だけを回す
#       PR_VISUAL_KEEP=<dir> を付けると、見た目の確認に使う HTML をそこへ残す

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
BASE="$(mktemp -d)"
cleanup() { rm -rf "$BASE"; }
trap cleanup EXIT

# 解決した実体を固定する（mise の shim は cwd と HOME で別の版になる）
PY_MAIN="$(python3 -c 'import sys; print(sys.executable)')"
RUNNER="$BASE/runner.py"

cat > "$BASE/gh" <<'PY'
import json, os, re, sys, time
from urllib.parse import unquote
P = os.environ["FAKE_GH_STATE"]
S = json.load(open(P, encoding="utf-8"))
A = sys.argv[1:]


def done(body=None, status=200, raw=None):
    json.dump(S, open(P, "w", encoding="utf-8"), ensure_ascii=False)
    if status >= 400:
        print(json.dumps({"message": "error"}))
        sys.stderr.write("gh: error (HTTP %d)\n" % status)
        sys.exit(1)
    sys.stdout.write(raw if raw is not None else json.dumps(body, ensure_ascii=False))
    sys.exit(0)


def opt(name):
    return A[A.index(name) + 1] if name in A else None


if A[:1] != ["api"] or opt("--hostname") != "github.com":
    S["log"].append("BAD " + " ".join(A))
    done(status=599)
skip, ends = False, []
for a in A[1:]:
    if skip:
        skip = False
    elif a in ("--hostname", "--method", "--input", "-H", "--jq"):
        skip = True
    elif not a.startswith("-"):
        ends.append(a)
url, method = ends[0], opt("--method") or ("POST" if ends[0] == "graphql" else "GET")
data = json.loads(sys.stdin.read()) if opt("--input") == "-" else None
path, _, query = url.partition("?")
root = "repos/%s/pulls/%d" % (S["repo"], S["pr"]["number"])
kind = {root: "pr", root + "/files": "files", root + "/artifacts": "list", "user": "user", "graphql": "edits"}.get(path)
if path.startswith("repos/%s/compare/" % S["repo"]):
    kind = "compare"
elif path.startswith("repos/%s/contents/" % S["repo"]):
    kind = "contents"
elif path == root + "/artifacts/pr-visual":
    kind = "artifact"
if kind is None:
    S["log"].append("BAD " + url)
    done(status=404)
kind = method + " " + kind
S["log"].append(kind)
S["count"][kind] = S["count"].get(kind, 0) + 1


def edited(body):
    """本文の編集の履歴（新しい順に全文。最初の編集のときに、元の本文も版として入る）"""
    S["edits"] = [body] + (S["edits"] or [S["pr"]["body"]])
    S["pr"]["body"] = body


# 「何回目の読み取りの前に、何が変わるか」
for k, v in (S["change"].get("%s:%d" % (kind, S["count"][kind])) or {}).items():
    if k == "pr" and "body" in v:
        edited(v["body"])
    S[k].update(v) if isinstance(v, dict) else S.__setitem__(k, v)
fail = S["fail"].get(kind)
if fail:
    f = fail.pop(0) if isinstance(fail, list) else fail
    if f == "sleep":
        json.dump(S, open(P, "w", encoding="utf-8"), ensure_ascii=False)
        time.sleep(20)
    elif f and f != "late":
        done(status=f)
if kind in S["raw"]:  # 200 なのに、期待と違う中身
    done(raw=S["raw"][kind])

if kind == "GET pr":
    p = S["pr"]
    done({"number": p["number"], "state": p["state"], "title": p["title"], "body": p["body"], **({"merged": p["merged"]} if "merged" in p else {}),
          "changed_files": p.get("changed_files", len(S["files"])), "head": {"sha": p["head"], "ref": p["head_ref"]},
          "base": {"sha": p["base"], "ref": p["base_ref"]}})
if kind == "GET files":
    n = int(re.search(r"per_page=(\d+)", query).group(1))
    pages = [S["files"][i:i + n] for i in range(0, len(S["files"]), n)] or [[]]
    if "--paginate" not in A:
        done(pages[0])
    done(pages if "--slurp" in A else None, raw=None if "--slurp" in A else "".join(json.dumps(p) for p in pages))
if kind == "GET compare":
    b, h = unquote(path.split("/compare/")[1]).split("...")
    done({"merge_base_commit": {"sha": S["merge"]}, "files": []}) if h == S["pr"]["head"] and b == S["pr"]["base"] else done(status=404)
if kind == "GET contents":
    ref = re.search(r"ref=([0-9a-f]+)", query).group(1)
    if any("object" in a for a in A):  # 中身ではなく、種類だけを見る読み方
        done({"type": S["types"].get(unquote(path.split("/contents/")[1]), "file")})
    t = S["contents"].get({S["pr"]["head"]: "head", S["merge"]: "base"}.get(ref, "?") + ":" + unquote(path.split("/contents/")[1]))
    done(status=404) if t is None else done(raw=t) if any("raw" in a for a in A) else done({"content": "x"})
if kind == "GET user":
    done({"login": S["login"]})
if kind == "GET list":
    done([S["artifacts"][:1], S["artifacts"][1:]])
if kind == "PUT artifact":
    S["puts"].append(data)
    old = [a for a in S["artifacts"] if a["name"] == "pr-visual" and (a["creator"] or {}).get("login") == S["login"]]
    if not old:
        old = [{"name": "pr-visual", "number": 7, "creator": {"login": S["login"]}}]
        S["artifacts"] += old
    r = {"number": old[0]["number"], "name": "pr-visual", "type": data["type"], "commit_oid": None, "body": data["body"]}
    r.update(S["answer"])
    done(r)
if kind == "PATCH pr":
    S["patches"].append(data)
    edited(data["body"])
    if fail and f == "late":  # 書き込みは届いたが、応答が返らない
        json.dump(S, open(P, "w", encoding="utf-8"), ensure_ascii=False)
        time.sleep(20)
    done({})
if kind == "POST edits":
    owner, name = S["repo"].split("/")
    if "userContentEdits" not in data["query"] or data["variables"] != {"owner": owner, "name": name, "number": S["pr"]["number"]}:
        done(status=400)
    done({"data": {"repository": {"pullRequest": {"userContentEdits": {"nodes": [{"diff": x} for x in S["edits"][:10]]}}}}})
done(status=405)
PY

cat > "$RUNNER" <<'PY'
import copy, hashlib, json, os, re, select, shutil, signal, stat, subprocess, sys, tempfile, unicodedata
import xml.etree.ElementTree as ET

ROOT, BASE, PY, LABEL, ONLY = sys.argv[1:6]
SK = os.path.join(ROOT, "shared/skills")
SCRIPTS = os.path.join(SK, "create-pr/scripts")
TOOL = os.path.join(SCRIPTS, "pr_visual.py")
KEEP = os.environ.get("PR_VISUAL_KEEP")
BIN = os.path.join(BASE, "bin")
os.makedirs(BIN, exist_ok=True)
with open(os.path.join(BIN, "gh"), "w") as f:
    f.write("#!%s\n" % sys.executable + open(os.path.join(BASE, "gh")).read())
os.chmod(os.path.join(BIN, "gh"), 0o755)
ELSE = os.path.join(BASE, "elsewhere")  # 別の repo の checkout のつもりの cwd
os.makedirs(ELSE, exist_ok=True)
URL = "https://github.com/acme/shop/pull/7"
HEAD, MERGE, TIP = "a" * 40, "b" * 40, "c" * 40
P = F = 0


def cached():
    """repo の __pycache__ の中身。ほかの道具が作ったものは残っていてよいので、前後で比べる"""
    d = os.path.join(SCRIPTS, "__pycache__")
    return sorted((x, os.stat(os.path.join(d, x)).st_mtime_ns) for x in os.listdir(d)) if os.path.isdir(d) else []


CACHED = cached()


def ok(name, cond, info=""):
    global P, F
    if cond:
        P += 1
        print("\033[0;32m[PASS]\033[0m %s%s" % (LABEL, name))
    else:
        F += 1
        print("\033[0;31m[FAIL]\033[0m %s%s %s" % (LABEL, name, str(info)[:600]))


# ---------------------------------------------------------------- fixture（題材も領域の名前も架空）
def entry(path, status="modified", prev=None):
    r = {"filename": path, "status": status, "additions": 3, "deletions": 0 if status == "added" else 1, "sha": hashlib.sha1(path.encode()).hexdigest()}
    if prev:
        r["previous_filename"] = prev
    return r


MARK = "<!-- pr-visual:begin --><!-- pr-visual:end -->"
BODY = "**要するに**: 直した\r\n\r\n- **変更点の概要**: 照合を足した" + MARK + "\r\n\r\n## 動作確認\r\n"


class World:
    """偽の GitHub 1 つと、作業ディレクトリ"""

    def __init__(self, files, contents=None, **pr):
        self.dir = tempfile.mkdtemp(dir=BASE)
        self.state = os.path.join(self.dir, "gh.json")
        s = {"repo": "acme/shop", "login": "owner", "files": files, "contents": contents or {}, "merge": MERGE, "log": [], "count": {},
             "change": {}, "fail": {}, "artifacts": [], "puts": [], "patches": [], "answer": {}, "raw": {}, "edits": [], "types": {},
             "pr": dict({"number": 7, "state": "open", "title": "注文の取込の重なりを防ぐ", "body": BODY, "head": HEAD, "head_ref": "feat/dedupe",
                         "base": TIP, "base_ref": "main"}, **pr)}
        self.save(s)

    def load(self):
        return json.load(open(self.state, encoding="utf-8"))

    def save(self, s):
        json.dump(s, open(self.state, "w", encoding="utf-8"), ensure_ascii=False)

    def set(self, **kw):
        s = self.load()
        for k, v in kw.items():
            s[k].update(v) if isinstance(v, dict) and isinstance(s[k], dict) and k in ("pr",) else s.__setitem__(k, v)
        s["count"], s["log"] = {}, []
        self.save(s)

    def p(self, name):
        return os.path.join(self.dir, name)

    def run(self, *args, **kw):
        env = dict(os.environ, PATH=kw.get("path", BIN + os.pathsep + os.environ["PATH"]), FAKE_GH_STATE=self.state, GH_HOST="ghe.invalid", PR_VISUAL_GH_TIMEOUT=str(kw.get("limit", 60)))
        r = subprocess.run([PY, kw.get("tool", TOOL)] + list(args), env=env, cwd=kw.get("cwd", ELSE), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.out, self.err = r.stdout.decode(), r.stderr.decode()
        return r.returncode

    def facts(self, *more, **kw):
        return self.run("facts", "--pr", URL, "--out", self.p("facts.json"), *more, **kw)

    def planned(self, *more):
        """差分のファイルが全部出てくる計画を渡した facts"""
        with open(self.p("plan.md"), "w", encoding="utf-8") as f:
            f.write("# 計画\n" + "".join("- `%s`\n" % x["filename"] for x in self.load()["files"]))
        return self.facts("--plan", self.p("plan.md"), *more)

    def write(self, data):
        with open(self.p("data.json"), "w", encoding="utf-8") as f:
            f.write(data if isinstance(data, str) else json.dumps(data, ensure_ascii=False))

    def build(self, data=None, **kw):
        if data is not None:
            self.write(data)
        rc = self.run("build", "--facts", self.p("facts.json"), "--data", self.p("data.json"), "--out", self.p("visual.html"), **kw)
        self.sha = self.out.strip()
        return rc

    def html(self):
        return open(self.p("visual.html"), encoding="utf-8").read() if os.path.exists(self.p("visual.html")) else ""

    def publish(self, *more, **kw):
        return self.run("publish", "--facts", self.p("facts.json"), "--data", self.p("data.json"), "--sha256", kw.pop("sha", self.sha), *more, **kw)


STATUS_NEW = "export const S = {\n  ACCEPTED: 'ACCEPTED',\n  IMPORTING: 'IMPORTING',\n  FAILED: 'FAILED',\n}\n"
STATUS_OLD = "export const S = {\n  ACCEPTED: 'ACCEPTED',\n  IMPORTING: 'IMPORTING',\n  PAUSED: 'PAUSED',\n}\n"
SERVER_FILES = [entry("src/api/import/handler.ts"), entry("src/api/import/route.ts"), entry("src/usecase/import.ts"),
                entry("src/usecase/status.ts", "added"), entry("src/domain/dedupe.ts", "added"), entry("src/domain/status.ts"),
                entry("src/infrastructure/record.ts", "added"), entry("src/infrastructure/order-db.ts"), entry("docs/import.md"), entry("test/import.test.ts", "added")]


def flow_full():
    return {"nodes": [
        {"id": "s", "type": "start", "label": "注文ファイルが届く"},
        {"id": "p1", "type": "step", "label": "取込を受け付ける", "body": "取込の記録を「受付」で作る", "kind": "mod"},
        {"id": "d1", "type": "decision", "label": "ファイルの形は正しいか", "kind": "ext"},
        {"id": "f1", "type": "fail", "label": "取込を断る", "body": "行番号と理由を返す。何も保存しない"},
        {"id": "d2", "type": "decision", "label": "同じ注文番号が既にあるか", "kind": "new"},
        {"id": "p2", "type": "step", "lane": "side", "label": "差分だけ直す", "body": "変わった明細だけを書き換える", "kind": "new"},
        {"id": "p3", "type": "step", "label": "明細を登録する", "body": "無い明細だけを書く", "kind": "mod"},
        {"id": "d3", "type": "decision", "label": "保存できたか", "kind": "new"},
        {"id": "f2", "type": "fail", "label": "「失敗」で止める", "body": "書きかけを取り消し、担当者に通知する"},
        {"id": "p4", "type": "step", "label": "完了を通知する", "body": "在庫の引き当てを依頼する", "kind": "mod"},
        {"id": "e", "type": "end", "label": "取込の完了"}],
        "edges": [{"from": a, "to": b, **({"label": t} if t else {})} for a, b, t in (
            ("s", "p1", ""), ("p1", "d1", ""), ("d1", "d2", "はい"), ("d1", "f1", "いいえ"), ("d2", "p2", "ある"), ("d2", "p3", "ない"),
            ("p2", "d3", ""), ("p3", "d3", ""), ("d3", "p4", "はい"), ("d3", "f2", "いいえ"), ("f2", "p1", "やり直す"), ("p4", "e", ""))]}


def flow_tangled():
    """決まりには合うが、枝が多くて重ならずに描けない流れ"""
    out = {1: (10, 5, 6), 2: (1, 8, 4), 3: (12, 11, 1), 5: (2, 6, 9), 6: (13, 8, 3), 7: (5, 6, 4), 8: (9, 10, 11), 9: (7, 12, 6)}
    kind = lambda i: "start" if i == 0 else "decision" if i in out else "step" if i == 4 else "fail" if i == 10 else "end"
    return {"nodes": [dict({"id": "n%d" % i, "type": kind(i), "label": "箱 %d" % i}, **({"kind": "new"} if kind(i) in ("step", "decision") else {})) for i in range(14)],
            "edges": [{"from": "n0", "to": "n2"}, {"from": "n4", "to": "n3"}] + [{"from": "n%d" % a, "to": "n%d" % b, "label": "条件が %d 件そろう" % b} for a in out for b in out[a]]}


def flow_small():
    return {"nodes": [{"id": "s", "type": "start", "label": "画面を開く"}, {"id": "p", "type": "step", "label": "一覧を絞る", "kind": "mod"},
                      {"id": "q", "type": "step", "label": "件数を出す", "kind": "new"}, {"id": "e", "type": "end", "label": "表示"}],
            "edges": [{"from": "s", "to": "p"}, {"from": "p", "to": "q"}, {"from": "q", "to": "e"}]}


L4 = [("api", "API 層", "api"), ("uc", "ユースケース層", "usecase"), ("dom", "ドメイン層", "domain"), ("inf", "インフラストラクチャ層", "infrastructure")]


def server():
    return {
        "source": "plan", "why": {"problem": "同じ注文ファイルを 2 回取り込むと、明細が二重に登録される", "goal": "何度取り込んでも、明細が 1 つに保たれる"},
        "method": [{"title": "取り込む前に注文番号で照合する", "body": "無い分だけ書く"}, {"title": "取込の状態を持つ"}], "flow": flow_full(),
        "layer_basis": "docs/architecture.md の「4 つの層」", "layers": [{"id": i, "name": n, "paths": ["src/%s/" % p]} for i, n, p in L4],
        "views": [{"title": "全体", "nodes": [
            {"id": "a1", "layer": "api", "label": "取込の受付 API", "kind": "mod", "paths": ["src/api/import/"]},
            {"id": "u1", "layer": "uc", "label": "注文を取り込む", "kind": "mod", "paths": ["src/usecase/import.ts"]},
            {"id": "u2", "layer": "uc", "label": "取込の状況を調べる", "kind": "new", "paths": ["src/usecase/status.ts"]},
            {"id": "m1", "layer": "dom", "label": "重複の照合の規則", "kind": "new", "paths": ["src/domain/dedupe.ts"]},
            {"id": "m2", "layer": "dom", "label": "取込の状態", "kind": "mod", "paths": ["src/domain/status.ts"]},
            {"id": "m3", "layer": "dom", "label": "注文の保管のインターフェース", "kind": "ext"},
            {"id": "i1", "layer": "inf", "label": "取込の記録の保存", "kind": "new", "paths": ["src/infrastructure/record.ts"]},
            {"id": "i2", "layer": "inf", "label": "注文の DB への保存", "kind": "mod", "paths": ["src/infrastructure/order-db.ts"]}],
            "edges": [{"from": "a1", "to": "u1", "label": "取込を頼む"}, {"from": "a1", "to": "u2", "label": "状況を聞く"}, {"from": "u1", "to": "m1", "label": "照合する"},
                      {"from": "u1", "to": "m2", "label": "状態を進める"}, {"from": "u2", "to": "i1", "label": "記録を読む"}, {"from": "u1", "to": "m3", "label": "保存を頼む"},
                      {"from": "i2", "to": "m3", "label": "実装", "type": "implements"}]}],
        "states": [{"title": "取込の記録", "files": ["src/domain/status.ts"], "nodes": [
            {"id": "a", "label": "受付", "value": "ACCEPTED"}, {"id": "b", "label": "取込中", "value": "IMPORTING"},
            {"id": "c", "label": "失敗", "value": "FAILED"}, {"id": "x", "label": "中断", "value": "PAUSED"}],
            "moves": [{"no": 1, "from": "create", "to": ["a"], "by": "event", "trigger": "ファイルが届く"}, {"no": 2, "from": ["a"], "to": ["b"], "by": "time", "trigger": "取込を始める"},
                      {"no": 3, "from": ["b"], "to": ["c"], "by": "event", "trigger": "保存に失敗", "change": "new"},
                      {"no": 4, "from": ["c"], "to": ["b"], "by": "hand", "trigger": "やり直す", "change": "new"}, {"no": 5, "from": ["b"], "to": ["x"], "by": "hand", "trigger": "中断する"}]}],
        "sequences": [{"title": "保存の確定と在庫の引き当て", "actors": [
            {"id": "w", "label": "取込の処理", "kind": "mod"}, {"id": "db", "label": "注文の DB", "kind": "ext"}, {"id": "q", "label": "待ち行列", "kind": "ext"}, {"id": "s", "label": "在庫の処理", "kind": "mod"}],
            "steps": [{"from": "w", "to": "db", "label": "取込の記録に鍵をかける"},
                      {"from": "w", "to": "db", "label": "明細を書く", "after": [1], "reason": "鍵の前に書くと、同時の取込と明細が重なる"},
                      {"from": "w", "to": "db", "label": "確定する"},
                      {"from": "w", "to": "q", "label": "引き当てを依頼する", "type": "async", "after": [3], "reason": "確定の前に頼むと、在庫の処理が古い明細を読む"},
                      {"from": "q", "to": "s", "label": "依頼を渡す", "type": "async"}, {"from": "s", "to": "db", "label": "確定した明細を読む"},
                      {"from": "s", "to": "s", "label": "在庫を引き当てる", "after": [6], "reason": "数量は読んだ明細から決まる"}]}],
        "omitted": {}, "changes_from_plan": ["再実行の回数の上限は付けなかった"]}


def world_server(**pr):
    w = World(SERVER_FILES, {"head:src/domain/status.ts": STATUS_NEW, "base:src/domain/status.ts": STATUS_OLD}, **pr)
    w.rc = w.planned("--state-file", "src/domain/status.ts")
    return w


OMIT = {"states": "値の移り変わる欄が無い", "sequences": "入れ替えると壊れる手順が無い", "fail": "失敗の行き先が変わらない"}
LAYERS = [{"id": i, "name": n, "paths": ["src/*/%s/" % p]} for i, n, p in L4]


def domain_base(doms, nodes, edges, rule=True):
    """nodes: (id, 領域, 層, 名前, kind, ファイル数)。edges: (from, to, 文字, via, change)"""
    names = {"sales": "販売", "stock": "在庫", "bill": "請求", "ship": "配送", "shared": "共有", "reg": "登録"}
    sub = {i: p for i, _, p in L4}
    files, ns, own = [], [], {}
    for i, dom, layer, label, kind, n in nodes:
        d = {"id": i, "layer": layer, "label": label, "kind": kind}
        if kind in ("new", "mod"):
            base = "src/%s/%s/%s/" % (dom, sub[layer], i)
            fs = [entry(base + "f%d.ts" % k, "added" if kind == "new" else "modified") for k in range(n)]
            files += fs
            own[i] = fs[0]["filename"]
            d["paths"] = [base]
        else:
            d["domain"] = dom
        ns.append(d)
    es = []
    for a, b, label, via, change in edges:
        ed = {"from": a, "to": b, "label": label}
        if via:
            ed["via"] = via
        if change:
            ed["change"], ed["at"] = change, [own[a]]
        es.append(ed)
    d = {"source": "plan", "why": {"problem": "返品のたびに手で在庫を直している", "goal": "返品の受付だけで在庫と請求がそろう"}, "method": [{"title": "返品の Event を受けて直す"}],
         "flow": flow_small(), "layer_basis": "docs/architecture.md の「4 つの層」", "layers": copy.deepcopy(LAYERS),
         "domain_basis": "src/ の直下のディレクトリ（docs/modules.md の一覧）",
         "domains": [dict({"id": x, "name": names[x], "paths": ["src/%s/" % x]}, **({"shared": True} if x == "shared" else {})) for x in doms],
         "views": [{"title": "全体", "nodes": ns, "edges": es}], "omitted": dict(OMIT)}
    if rule:
        d["domain_rule"] = {"basis": "docs/modules.md の「ほかの領域は Adapter から使う」", "forbids": ["internal", "read", "write"]}
    return d, files


def eight():
    """領域 3 つ・8 種類の結合が 1 本ずつ"""
    return domain_base(["sales", "stock", "shared"], [
        ("a1", "sales", "api", "注文の API", "mod", 4), ("u1", "sales", "uc", "注文を確定する", "mod", 6), ("m1", "sales", "dom", "注文と、注文の Event の形", "mod", 3),
        ("i1", "sales", "inf", "注文一覧の検索", "mod", 2), ("i4", "sales", "inf", "注文のテーブルと保存", "mod", 3),
        ("a2", "stock", "api", "引き当ての Adapter", "new", 3), ("u2", "stock", "uc", "在庫を引き当てる", "new", 4), ("m2", "stock", "dom", "在庫の数の決まり", "ext", 0),
        ("i2", "stock", "inf", "取消の Event の受け口", "new", 3), ("i3", "stock", "inf", "在庫のテーブル", "mod", 2),
        ("u3", "shared", "uc", "承認の仕組み", "ext", 0), ("m3", "shared", "dom", "操作の記録のインターフェース", "ext", 0)], [
        ("a1", "u1", "確定を頼む", "", ""), ("u1", "m1", "状態を進める", "", ""), ("a2", "u2", "渡す", "", ""), ("u2", "m2", "数を確かめる", "", ""), ("i2", "u2", "引き当てを戻す", "", ""),
        ("u1", "a2", "確定のときに在庫を引き当てる", "adapter", "new"), ("i2", "m1", "注文の取消を受けて、引き当てを戻す", "event", "new"),
        ("u1", "u3", "金額が大きい注文の承認を求める", "shared", ""), ("u2", "m3", "引き当ての操作を記録に残す", "implements", "new"),
        ("i1", "i3", "一覧に残りの数を出す", "read", "mod"), ("m1", "m2", "数の単位の変換を使う", "internal", ""),
        ("i4", "i3", "取り置きの印を書き換える", "write", ""), ("i4", "i3", "注文の行が、商品の行を指す", "fk", "new")])


def busy():
    """領域 5 つ・箱 12・またぐ結合 10 本"""
    return domain_base(["sales", "stock", "bill", "ship", "shared"], [
        ("a1", "sales", "api", "返品の API", "new", 5), ("u1", "sales", "uc", "返品を受け付ける", "new", 9), ("m1", "sales", "dom", "返品と、返品の Event の形", "new", 7),
        ("a2", "stock", "api", "在庫の Adapter", "mod", 4), ("i2", "stock", "inf", "返品の Event の受け口", "new", 6), ("a3", "bill", "api", "請求の Adapter", "ext", 0),
        ("u3", "bill", "uc", "返金を計算する", "new", 8), ("i3", "bill", "inf", "返金の受け口と、返金のテーブル", "new", 5), ("u4", "ship", "uc", "引き取りを手配する", "mod", 6),
        ("i4", "ship", "inf", "配送の一覧の検索", "mod", 3), ("u5", "shared", "uc", "承認の仕組み", "ext", 0), ("m5", "shared", "dom", "操作の記録のインターフェース", "mod", 2)], [
        ("a1", "u1", "受付を頼む", "", ""), ("u1", "m1", "返品を作る", "", ""), ("i3", "u3", "計算を頼む", "", ""),
        ("u1", "a2", "返品できる数を確かめる", "adapter", "new"), ("u1", "a3", "請求が済んだかを確かめる", "adapter", "new"),
        ("i2", "m1", "返品の確定を受けて、在庫を戻す", "event", "new"), ("i3", "m1", "返品の確定を受けて、返金を始める", "event", "new"),
        ("u4", "m1", "引き取りの要否の決まりを使う", "internal", "mod"), ("i4", "a2", "倉庫の名前を引く", "adapter", ""),
        ("u3", "u5", "返金の承認を求める", "shared", "new"), ("u3", "m5", "返金の操作を記録に残す", "implements", "new"),
        ("u4", "u5", "手配の承認を求める", "shared", ""), ("i4", "i3", "請求の状態を一覧に出す", "read", "mod")])


W_FILES = [entry("web/routes/orders/index.tsx"), entry("web/screens/orders/OrdersPage.tsx"), entry("web/screens/orders/toRows.ts", "added"), entry("web/screens/orders/useOrdersFilter.ts", "added"),
           entry("web/features/orders/parts/OrderTable.tsx"), entry("web/features/orders/useOrders.ts"), entry("web/features/orders/format.ts"), entry("web/features/orders/api/fetchOrders.ts"),
           entry("web/features/stock/parts/StockBadge.tsx", "added"), entry("web/features/stock/useStock.ts", "added"), entry("web/features/stock/api/fetchStock.ts", "added"),
           entry("web/shared/ui/Badge.tsx"), entry("web/shared/api/client.ts"), entry("web/tests/orders.test.ts", "added")]


def front():
    """画面の PR。hook と変換が機能・画面の両方に、API が 2 か所にある。表示の図に 6、操作の図に 7、どちらにも入らないものが 1"""
    lay = lambda i, name, side, *paths: {"id": i, "name": name, "side": side, "paths": list(paths)}
    box = lambda i, layer, label, kind, *paths: {"id": i, "layer": layer, "label": label, "kind": kind, "paths": list(paths)}
    d = domain_base([], [], [], rule=False)[0]
    d.update({
        "layer_basis": "画面のファイルの役割", "domain_basis": "web/features/ の直下のディレクトリ",
        "layers": [lay("rt", "ルート", "show", "web/routes/**/index.*"), lay("pg", "ページ", "show", "web/routes/", "web/screens/"), lay("pt", "ドメイン側のコンポーネント", "show", "web/features/*/parts/"),
                   lay("ui", "共通コンポーネント", "show", "web/shared/ui/"), lay("op", "操作", "act"), lay("hk", "hook", "act", "web/**/use*", "web/features/"), lay("ap", "API アクセス", "act", "web/features/*/api/", "web/shared/api/")],
        "domains": [{"id": "order", "name": "注文", "paths": ["web/routes/orders/", "web/screens/orders/", "web/features/orders/"]}, {"id": "stock", "name": "在庫", "paths": ["web/features/stock/"]},
                    {"id": "common", "name": "共通", "paths": ["web/shared/"], "shared": True}],
        "views": [
            {"title": "注文の一覧に在庫を出す", "side": "show", "nodes": [
                box("r1", "rt", "注文の一覧のルート", "mod", "web/routes/orders/"), box("g1", "pg", "注文の一覧のページ", "mod", "web/screens/orders/"), box("p1", "pt", "注文の表", "mod", "web/features/orders/parts/"),
                box("p2", "pt", "在庫の札", "new", "web/features/stock/"), box("c1", "ui", "札", "mod", "web/shared/ui/")],
             "edges": [{"from": "r1", "to": "g1", "label": "開く"}, {"from": "g1", "to": "p1", "label": "並べる"},
                       {"from": "g1", "to": "p2", "label": "在庫の数を出す", "via": "adapter", "change": "new", "at": ["web/screens/orders/OrdersPage.tsx"]},
                       {"from": "p2", "to": "c1", "label": "札の見た目を使う", "via": "shared", "change": "new", "at": ["web/features/stock/parts/StockBadge.tsx"]}]},
            {"title": "絞り込みと在庫の取得", "side": "act", "nodes": [
                {"id": "o1", "layer": "op", "label": "条件で絞り込む", "kind": "act", "place": "g1"}, {"id": "o2", "layer": "op", "label": "在庫を確かめる", "kind": "act", "place": "p2"},
                box("h0", "hk", "絞り込みの条件", "new", "web/screens/orders/"), box("h1", "hk", "注文の取得", "mod", "web/features/orders/"), box("h2", "hk", "在庫の取得", "new", "web/features/stock/"),
                box("a1", "ap", "注文の API", "mod", "web/features/orders/api/"), box("a2", "ap", "在庫の API", "new", "web/features/stock/api/"), box("a3", "ap", "通信の共通部分", "mod", "web/shared/api/")],
             "edges": [{"from": "o1", "to": "h0", "label": "条件を渡す"}, {"from": "h0", "to": "h1", "label": "取り直す"}, {"from": "h1", "to": "a1", "label": "呼ぶ"}, {"from": "o2", "to": "h2", "label": "開く"}, {"from": "h2", "to": "a2", "label": "呼ぶ"},
                       {"from": "o1", "to": "h2", "label": "絞った注文の在庫を取り直す", "via": "adapter", "change": "new", "at": ["web/screens/orders/OrdersPage.tsx"]},
                       {"from": "a1", "to": "a3", "label": "通信する", "via": "shared"}, {"from": "a2", "to": "a3", "label": "通信する", "via": "shared", "change": "new", "at": ["web/features/stock/api/fetchStock.ts"]}]}]})
    return d, copy.deepcopy(W_FILES)


def world(d_files):
    d, files = d_files
    w = World(files)
    w.rc = w.planned()
    return w, d


def screen():
    files = [entry("app/pages/orders.tsx"), entry("app/parts/filter.tsx", "added"), entry("app/hooks/use-orders.ts")]
    d = server()
    d.update({"flow": flow_small(), "layer_basis": "app/ の直下のディレクトリの役割", "states": [], "sequences": [], "omitted": dict(OMIT), "changes_from_plan": [],
              "layers": [{"id": "p", "name": "画面", "paths": ["app/pages/"]}, {"id": "c", "name": "部品", "paths": ["app/parts/"]}, {"id": "h", "name": "取得と条件", "paths": ["app/hooks/"]}],
              "views": [{"title": "全体", "nodes": [{"id": "a", "layer": "p", "label": "注文の一覧", "kind": "mod", "paths": ["app/pages/"]},
                                                  {"id": "b", "layer": "c", "label": "絞り込み", "kind": "new", "paths": ["app/parts/filter.tsx"]},
                                                  {"id": "c", "layer": "h", "label": "一覧の取得", "kind": "mod", "paths": ["app/hooks/use-orders.ts"]}],
                         "edges": [{"from": "a", "to": "b", "label": "表示する"}, {"from": "a", "to": "c", "label": "取得する"}]}]})
    return d, files


# ---------------------------------------------------------------- 描いた座標を読み直す（描画の側の判定は使わない）
def svgs(page):
    out = []
    for m in re.finditer(r'<svg role="img".*?</svg></div>', page, re.S):
        out.append(ET.fromstring(m.group(0)[:-6]))
    return out


def width(s, size):
    """テストの側の文字の幅（全角・記号 = 1、半角 = 0.6、大文字 = 0.7）"""
    return sum(1 if ord(c) > 0x2E7F or unicodedata.east_asian_width(c) in "WFA" else .7 if c.isupper() else .55 for c in s) * size


def points(d):
    """パスの角（丸めた角は、丸める前の角に戻す）"""
    pts, x, y = [], 0, 0
    for cmd, args in re.findall(r"([MLHVQhvqz])([^MLHVQhvqz]*)", d):
        v = [float(n) for n in re.findall(r"-?\d+(?:\.\d+)?(?:e-?\d+)?", args)]
        if cmd in "ML":
            x, y = v
        elif cmd == "H":
            x = v[0]
        elif cmd == "V":
            y = v[0]
        elif cmd == "h":
            x += v[0]
        elif cmd == "v":
            y += v[0]
        elif cmd == "Q":
            pts[-1] = (v[0], v[1])
            x, y = v[2], v[3]
            pts.append((x, y))
            continue
        elif cmd == "q":
            x, y = x + v[2], y + v[3]
        elif cmd == "z":
            continue
        pts.append((x, y))
    out = []
    for p in pts:
        if out and abs(out[-1][0] - p[0]) + abs(out[-1][1] - p[1]) < .01:
            continue
        while len(out) > 1 and ((abs(out[-1][0] - out[-2][0]) < .01 and abs(p[0] - out[-1][0]) < .01) or (abs(out[-1][1] - out[-2][1]) < .01 and abs(p[1] - out[-1][1]) < .01)):
            out.pop()
        out.append(p)
    return out


def bbox(el):
    if el.tag == "rect":
        x, y, w, h = (float(el.get(k)) for k in ("x", "y", "width", "height"))
        return (x, y, x + w, y + h)
    ps = points(el.get("d"))
    return (min(p[0] for p in ps), min(p[1] for p in ps), max(p[0] for p in ps), max(p[1] for p in ps))


def tbox(el):
    size, x, y = float(el.get("font-size")), float(el.get("x")), float(el.get("y"))
    w = width(el.text or "", size)
    x -= {"start": 0, "middle": w / 2, "end": w}[el.get("text-anchor")]
    return (x, y - size * .85, x + w, y + size * .2)


def over(a, b, m=0.):
    return min(a[2], b[2]) - max(a[0], b[0]) > m and min(a[3], b[3]) - max(a[1], b[1]) > m


def has_word(classes, c):
    return c in classes.split()


def has(el, c):
    return has_word(el.get("class") or "", c)


class Pic:
    def __init__(self, svg):
        self.name = svg.get("aria-label")
        self.view = [float(v) for v in svg.get("viewBox").split()]
        self.boxes, self.lines, self.words, self.pills, self.dots, self.frames, self.heads, self.halo, self.zones = [], [], [], [], [], [], [], [], []
        for el in svg:
            c = el.get("class") or ""
            if el.tag == "g" and has(el, "n"):
                words = [t for t in el if t.tag == "text"]
                name = el[0].text if el[0].tag == "title" else words[0].text
                self.boxes.append((bbox(next(x for x in el if x.tag in ("rect", "path"))), [tbox(t) for t in words], name, c, [t.text for t in words]))
            elif el.tag == "rect" and has(el, "ob"):
                self.boxes.append((bbox(el), [], "", c, []))
            elif el.tag == "g" and has(el, "domain"):
                self.frames.append((bbox(el[2]), el[3].text, el[4].text))
            elif el.tag == "g" and has(el, "layer"):
                self.heads.append((bbox(el[1]), "".join(t.text for t in el if t.tag == "text" and has(t, "fg"))))
            elif el.tag == "g" and has(el, "trunk"):  # 同じ箱・同じ理由の例外の線。道を分け合ってよい
                b = "ed al b%d" % len(self.lines)
                self.lines += [(points(x.get("d")), b) for x in el]
            elif el.tag == "g" and has(el, "fr"):  # 枠: 四角・見出しの文字・見出しの番号
                self.zones.append((bbox(el[1]), (tbox(el[2]), el[2].text), [(bbox(x[0]), x[1].text, x.get("class")) for x in el[3:]]))
            elif el.tag == "g" and has(el, "mk"):  # 「作る」「消える」（丸と、外の文字）・「どの値からも」（箱と、中の文字）
                shape, word = el[1], el[-1]
                r = [float(shape.get(k)) for k in ("cx", "cy", "r")] if shape.tag == "circle" else None
                self.boxes.append(((r[0] - r[2], r[1] - r[2], r[0] + r[2], r[1] + r[2]) if r else bbox(shape), [] if r else [tbox(word)], el[0].text, c, [word.text]))
                self.words += [(tbox(word), word.text)] if r else []
            elif el.tag == "path" and (has(el, "ed") or has(el, "tip") or has(el, "mv")):
                self.lines.append((points(el.get("d")), c))
            elif el.tag == "g" and c.startswith(("p-", "q-")):
                self.pills.append((bbox(el[0]), el[1].text, c))
            elif el.tag == "circle":
                x, y, r = (float(el.get(k)) for k in ("cx", "cy", "r"))
                self.dots.append((x - r, y - r, x + r, y + r))
            elif el.tag == "text" and has(el, "el"):
                self.words.append((tbox(el), el.text))
            elif el.tag == "text" and has(el, "hl"):
                self.halo.append((tbox(el), el.text))

    def target(self, pts):
        x, y = pts[-1]
        for i, b in enumerate(self.boxes):
            if b[0][0] - 1 <= x <= b[0][2] + 1 and b[0][1] - 1 <= y <= b[0][3] + 1:
                return i
        for i, z in enumerate(self.zones):
            if z[0][0] - 1 <= x <= z[0][2] + 1 and z[0][1] - 1 <= y <= z[0][3] + 1:
                return ("枠", i)

    def framed(self, segs):
        """枠と線・箱の重なり。線の端が枠の中の箱なら枠に入ってよい。枠が端の線は、縁で止まる"""
        bad, within = [], lambda p, z: z[0] + 2 < p[0] < z[2] - 2 and z[1] + 2 < p[1] < z[3] - 2
        for z, head, marks in self.zones:
            names = [head[0]] + [q for q, _, _ in marks]
            bad += ["枠の見出しが枠の外"] * sum(1 for q in names if q[0] < z[0] or q[2] > z[2] or q[1] < z[1] or q[3] > z[3])
            bad += ["枠の見出しどうしが重なる" for i, q in enumerate(names) for o in names[i + 1:] if over(q, o)]
            bad += ["枠の見出しに箱が重なる" for q in names for b in self.boxes if over(q, b[0])]
            bad += ["枠の見出しに番号が重なる" for q in names for o, _, _ in self.pills if over(q, o)]
            bad += ["枠の縁に箱が重なる: %s" % b[2] for b in self.boxes if over(z, b[0]) and not (within(b[0][:2], z) and within(b[0][2:], z))]
            for i, _, s, vert in segs:
                bad += ["枠の見出しに線が重なる" for q in names if over((s[0] - .5, s[1] - .5, s[2] + .5, s[3] + .5), q)]
                pts = self.lines[i][0]
                if over((s[0] - .5, s[1] - .5, s[2] + .5, s[3] + .5), z, 2) and not (within(pts[0], z) or within(pts[-1], z)):
                    bad.append("関係の無い線が枠に入る")
                k = 0 if vert else 1
                bad += ["枠の縁の上を走る線" for v in (z[k], z[k + 2]) if abs(s[k] - v) < 3 and min(s[3 - k], z[3 - k]) - max(s[1 - k], z[1 - k]) > 4]
        bad += ["枠どうしが重なる" for i, z in enumerate(self.zones) for o in self.zones[i + 1:] if over(z[0], o[0])]
        return bad

    def problems(self):
        """線路を探す図（流れ・つながり・状態・関係）の重なりを数える"""
        bad, segs = [], []
        for i, (pts, c) in enumerate(self.lines):
            t = self.target(pts)
            if t is None:
                bad.append("行き先が箱でない線")
            if has_word(c, "both") and self.target(pts[::-1]) is None:
                bad.append("両向きの線の始点が箱でない")
            key = ("x", i) if "tip" in c or "mv" in c else c if " b" in c else t
            for a, b in zip(pts, pts[1:]):
                segs.append((i, key, (min(a[0], b[0]), min(a[1], b[1]), max(a[0], b[0]), max(a[1], b[1])), abs(a[0] - b[0]) < .01))
        fat = lambda s, m: (s[0] - m, s[1] - m, s[2] + m, s[3] + m)
        for i, _, s, _ in segs:
            bad += ["線が箱の中: %s" % b[2] for b in self.boxes if over(fat(s, .5), b[0], 1.2) or (over(fat(s, .5), fat(b[0], -1)))]
        for x in range(len(segs)):
            for y in range(x + 1, len(segs)):
                a, b = segs[x], segs[y]
                if a[0] != b[0] and a[1] != b[1] and a[3] == b[3] and over(fat(a[2], .5), fat(b[2], .5)):
                    bad.append("線どうしが重なる")
        for i, (pts, _) in enumerate(self.lines):
            for px, py in pts:
                bad += ["角が別の線の上" for j, key, s, _ in segs if j != i and key != [q for q in segs if q[0] == i][0][1] and over((px - .5, py - .5, px + .5, py + .5), fat(s, .5))]
        marks = [(q, "番号 " + t) for q, t, _ in self.pills] + [(q, "丸") for q in self.dots] + [(q, "文字 " + (t or "")) for q, t in self.words]
        for k, (q, name) in enumerate(marks):
            bad += [name + " が箱に重なる" for b in self.boxes if over(q, b[0])]
            bad += [name + " が " + n2 + " に重なる" for q2, n2 in marks[k + 1:] if over(q, q2)]
            cx, cy = (q[0] + q[2]) / 2, (q[1] + q[3]) / 2
            own = {i for i, _, s, _ in segs if over((cx - 1, cy - 1, cx + 1, cy + 1), fat(s, .5))} if not name.startswith("文字") else set()
            if not name.startswith("文字") and not own:
                bad.append(name + " が線の上に無い")
            near = {i for i, _, s, _ in segs if over(fat(q, 2.5 if name.startswith("番号") else 0), fat(s, .5)) and i not in own}
            bad += [name + " が別の線に重なる"] * len(near)
            if q[0] < 0 or q[2] > self.view[2] or q[1] < self.view[1] or q[3] > self.view[1] + self.view[3]:
                bad.append(name + " が枠の外")
        for q, t, _ in self.pills:  # 番号が矢じりに重なると、どちら向きか読めない
            for pts, c in self.lines + [(x[::-1], c) for x, c in self.lines if has_word(c, "both")]:
                (ax, ay), (bx, by) = pts[-2:]
                back = min(12, abs(ax - bx) + abs(ay - by))
                tip = (bx, by, bx + ((ax > bx) - (ax < bx)) * back, by + ((ay > by) - (ay < by)) * back)
                if ("tip" in c or "mv" in c) and over(q, (min(tip[0], tip[2]) - 1, min(tip[1], tip[3]) - 1, max(tip[0], tip[2]) + 1, max(tip[1], tip[3]) + 1)):
                    bad.append("番号 " + t + " が矢じりに重なる")
        bad += self.framed(segs)
        for f, _, _ in self.frames:
            for v in (f[0], f[2]):
                bad += ["文字 %s が領域の枠に重なる" % t for q, t in self.words if q[0] < v < q[2] and q[1] < f[3] and q[3] > f[1]]
                bad += ["領域の枠の上を走る線" for _, _, s, vert in segs if vert and abs(s[0] - v) < 3 and s[3] - s[1] > 8]
        return bad + self.inside()

    def inside(self):
        """箱の中の文字が箱に収まり、箱が枠に収まるか"""
        bad = []
        for b, texts, title, c, words in self.boxes:
            m = (b[2] - b[0]) * .12 if "t-decision" in c else 0
            for t in texts:
                if t[0] < b[0] + m or t[2] > b[2] - m or t[1] < b[1] or t[3] > b[3]:
                    bad.append("箱からはみ出す文字: %s" % title)
            bad += ["単語の途中で折り返す: %s" % title for a, n in zip(words, words[1:]) if re.search(r"[A-Za-z0-9]\Z", a) and re.match(r"[a-z0-9]", n)]
            for i in range(len(texts)):
                bad += ["箱の中で文字が重なる: %s" % title for j in range(i + 1, len(texts)) if over(texts[i], texts[j])]
            if b[0] < 0 or b[2] > self.view[2] or b[1] < self.view[1] or b[3] > self.view[1] + self.view[3]:
                bad.append("枠の外の箱: %s" % title)
        return bad


def pics(page):
    return [Pic(s) for s in svgs(page)]


def keep(w, name):
    if KEEP and LABEL == "[python3] ":
        os.makedirs(KEEP, exist_ok=True)
        shutil.copy(w.p("visual.html"), os.path.join(KEEP, name + ".html"))


def refuse(w, base, name, change, where, word, rc=3):
    """base の写しを 1 か所だけ崩し、その場所と理由で止まることを見る（別の理由で偶然止まったものを通さない）"""
    d = copy.deepcopy(base)
    r = change(d)
    if os.path.exists(w.p("visual.html")):
        os.remove(w.p("visual.html"))
    got = w.build(r if isinstance(r, str) and r.startswith("{") else d)
    ok(name, got == rc and where in w.err and word in w.err and not w.html(), "rc=%d err=%s" % (got, w.err))


def mixed(w, name):
    """同じ終点に、種類の違う矢じりが 2 つ以上あるところ"""
    ends = {}
    for pts, c in next(p for p in pics(w.html()) if p.name == name).lines:
        ends.setdefault((round(pts[-1][0]), round(pts[-1][1])), []).append(c)
    return [v for v in ends.values() if len(set(v)) > 1]


def node(d, i, v=0):
    return next(n for n in d["views"][v]["nodes"] if n["id"] == i)


def edge(d, a, b, v=0):
    return next(x for x in d["views"][v]["edges"] if (x["from"], x["to"]) == (a, b))


# ---------------------------------------------------------------- facts
def t_facts():
    """材料"""
    w = world_server()
    f = json.load(open(w.p("facts.json"), encoding="utf-8")) if w.rc == 0 else {}
    ok("facts: PR の版と分岐元を読む", f.get("head_sha") == HEAD and f.get("merge_base") == MERGE and len(f.get("files", [])) == 10, w.err)
    ok("facts: gh の呼び出しがすべて github.com を指す", not [x for x in w.load()["log"] if x.startswith("BAD")], w.load()["log"])
    big = World([entry("src/a/f%03d.ts" % i) for i in range(270)])
    ok("facts: 3 頁にまたがる 270 件を平らに読む", big.facts() == 0 and len(json.load(open(big.p("facts.json")))["files"]) == 270, big.err)
    w = World(SERVER_FILES, changed_files=11)
    ok("facts: 一覧が欠けていれば rc=4", w.facts() == 4 and not os.path.exists(w.p("facts.json")), w.err)
    for name, ch in (("head が変わる", {"pr": {"head": "d" * 40}}), ("base が付け替わる", {"pr": {"base_ref": "topic"}})):
        w = World(SERVER_FILES)
        w.set(change={"GET pr:2": ch})
        ok("facts: 読む途中で %s と rc=4" % name, w.facts() == 4 and not os.path.exists(w.p("facts.json")), w.err)
    # open でない PR。欄の無い応答は、マージ済みとみなさない
    MERGED, CLOSED = "警告: この PR はマージ済みで、図解を載せられない", "警告: この PR は閉じていて、図解を載せられない"
    for name, pr, later, want in (
            ("open", {}, None, ""), ("マージ済み", {"state": "closed", "merged": True}, None, MERGED), ("取り下げ", {"state": "closed", "merged": False}, None, CLOSED),
            ("閉じていて merged の欄が無い", {"state": "closed"}, None, CLOSED), ("読む途中でマージされた", {}, {"state": "closed", "merged": True}, MERGED)):
        w = World(SERVER_FILES, **pr)
        if later:
            w.set(change={"GET pr:2": {"pr": later}})
        rc = w.facts()
        got = json.load(open(w.p("facts.json"), encoding="utf-8")) if rc == 0 else {}
        ok("facts: %s の PR は rc=0 で、載せられるかを伝える" % name, rc == 0 and [x for x in (MERGED, CLOSED) if x in w.err] == ([want] if want else [])
           and got.get("state") == ("closed" if want else "open") and ("（%s）" % got.get("state")) in w.err, "rc=%d %s" % (rc, w.err))
    for name, kind, raw in (("JSON でない PR", "GET pr", "<html>"), ("欄の無い PR", "GET pr", "{}"), ("一覧でない差分", "GET files", "{}"), ("平らな一覧", "GET files", '[{"filename": "a"}]'),
                            ("要素が辞書でない一覧", "GET files", '[["a"]]'), ("ファイル名が文字列でない一覧", "GET files", '[[{"filename": 1}]]'),
                            ("本文が文字列でない PR", "GET pr", json.dumps({"state": "open", "title": "x", "body": 1, "changed_files": 10, "head": {"sha": HEAD, "ref": "x"}, "base": {"sha": TIP, "ref": "main"}})), ("分岐元の無い比較", "GET compare", "{}")):
        w = World(SERVER_FILES)
        w.set(raw={kind: raw})
        ok("facts: 応答が%sなら rc=4" % name, w.facts() == 4 and "GitHub から読めない: 応答" + ("が JSON でない" if raw == "<html>" else "の形が違う") in w.err and not os.path.exists(w.p("facts.json")), w.err)
    w = World(SERVER_FILES)
    ok("facts: gh が無ければ rc=4", w.facts(path=w.dir) == 4 and "gh を起動できない" in w.err, w.err)
    ok("facts: 書けない --out は rc=2", w.run("facts", "--pr", URL, "--out", w.p("none/facts.json")) == 2 and "--out" in w.err, w.err)
    for bad in ("7", "https://github.com/acme/shop/issues/7", "https://ghe.invalid/acme/shop/pull/7", "https://github.com/acme/shop/pull/7\n"):
        r = World(SERVER_FILES)
        ok("facts: PR の URL でなければ rc=2 (%r)" % bad[:40], r.run("facts", "--pr", bad, "--out", r.p("f.json")) == 2 and not r.load()["log"], r.err)

    # 状態のファイルの 404 を「無い」と認めるのは、差分の一覧と合うときだけ
    sf = "src/domain/status.ts"
    both = {"head:" + sf: STATUS_NEW, "base:" + sf: STATUS_OLD}
    for name, files, cont, want in (
            ("変更したファイルの head だけが 404", [entry(sf)], {"base:" + sf: "x"}, 4), ("変更したファイルの分岐元だけが 404", [entry(sf)], {"head:" + sf: "x"}, 4),
            ("足したファイルの分岐元が 404", [entry(sf, "added")], {"head:" + sf: "x"}, 0), ("消したファイルの head が 404", [entry(sf, "removed")], {"base:" + sf: "x"}, 0),
            ("改名したファイルを前の名前で読む", [entry(sf, "renamed", "src/domain/old.ts")], {"head:" + sf: "x", "base:src/domain/old.ts": "y"}, 0),
            ("差分に無いファイルの片方が 404", [entry("a.ts")], {"head:" + sf: "x"}, 4), ("どちらにも無いパス", [entry("a.ts")], {}, 2)):
        w = World(files, cont)
        rc = w.facts("--state-file", sf)
        ok("facts: 状態のファイル — " + name + " は rc=%d" % want, rc == want and os.path.exists(w.p("facts.json")) == (want == 0), "rc=%d %s" % (rc, w.err))
    w = World([entry(sf)], both)
    w.set(fail={"GET contents": 500})
    ok("facts: 状態のファイルの読み取りの失敗は rc=4", w.facts("--state-file", sf) == 4, w.err)

    # ファイルでないパス。中身の形だけでは、同じ形の JSON のファイルと区別できない
    for name, path in (("空", ""), ("/ で終わる", "src/domain/")):
        w = World([entry(sf)], both)
        ok("facts: 状態のファイルのパスが%sなら、読む前に rc=2" % name, w.facts("--state-file", path) == 2 and "--state-file" in w.err and "GET contents" not in w.load()["log"], w.err)
    for name, path, body, kind in (("ディレクトリ", "src/domain", [{"path": "src/domain/a.ts", "type": "file"}], "dir"), ("サブモジュール", "vendor/x", {"path": "vendor/x", "type": "submodule"}, "submodule")):
        w = World([entry("a.ts")], {side + ":" + path: json.dumps(body) for side in ("head", "base")})
        w.set(types={path: kind})
        ok("facts: 状態のファイルが%sなら rc=2" % name, w.facts("--state-file", path) == 2 and "ファイルではない" in w.err, w.err)
        w.set(types={})
        ok("facts: %sと同じ形の中身のファイルは読める" % name, w.facts("--state-file", path) == 0, w.err)
        w.set(fail={"GET contents": [0, 500]})
        ok("facts: %sかを確かめる読み取りの失敗は rc=4" % name, w.facts("--state-file", path) == 4, w.err)

    # 計画が今の差分のものか
    w = World([entry("shared/skills/create-pr/SKILL.md"), entry("src/a/deep/file.ts")])
    for n, t in (("full.md", "# 計画 A\n`shared/skills/create-pr/SKILL.md` と deep/file.ts を直す\n"), ("other.md", "---\ntitle: 計画 B\n---\n`shared/skills/review/SKILL.md` を直す。SKILL.md の話\n")):
        open(w.p(n), "w", encoding="utf-8").write(t)
    rc = w.facts("--plan", w.p("full.md"), "--plan", w.p("other.md"))
    pl = json.load(open(w.p("facts.json"), encoding="utf-8"))["plans"] if rc == 0 else [{}, {}]
    ok("facts: 計画に出てくるファイルを、全体か末尾 2 区切りで数える", pl[0].get("matched") == 2 and pl[0].get("title") == "計画 A", pl)
    ok("facts: 同じ名前の別のファイルだけの計画は 0 件", pl[1].get("matched") == 0 and pl[1].get("title") == "計画 B", pl)
    open(w.p("body.md"), "w", encoding="utf-8").write("---\ntype: Plan\n---\n# 計画 C\ntitle: 本文の行\n---\n")
    rc = w.facts("--plan", w.p("body.md"))
    ok("facts: 計画の題名を、frontmatter の外の title: から取らない", rc == 0 and json.load(open(w.p("facts.json"), encoding="utf-8"))["plans"][0]["title"] == "計画 C", w.err)
    # /design・/revise が上書きの前に残した写し（knowledge.py snapshot の印つき）も、計画として読める
    kept = "---\ntype: Implementation Plan\ntitle: 計画 D\nstatus: deprecated\nsuperseded_by: tmp/plan.md\narchived_reason: 別の作業の計画に置き換え\n---\n# 実装計画\n`shared/skills/create-pr/SKILL.md` を直す\n"
    open(w.p("plan.archived-20260101-0900-別の作業の計画に置き換え.md"), "w", encoding="utf-8").write(kept)
    rc = w.facts("--plan", w.p("plan.archived-20260101-0900-別の作業の計画に置き換え.md"))
    pl = json.load(open(w.p("facts.json"), encoding="utf-8"))["plans"] if rc == 0 else [{}]
    ok("facts: 退避された計画の写しも、題名と matched を読める", (pl[0].get("title"), pl[0].get("matched")) == ("計画 D", 1), (rc, pl, w.err))
    ok("facts: 無い計画は rc=2", w.facts("--plan", w.p("none.md")) == 2, w.err)


# ---------------------------------------------------------------- build
def t_five():
    """5 つの内容"""
    w = world_server()
    ok("build: 4 つの層・状態・順番のある PR", w.build(server()) == 0, w.err)
    h = w.html()
    keep(w, "server")
    for name, words in (("課題", ["課題から目的まで", "明細が二重に登録される"]), ("目的", ["明細が 1 つに保たれる"]), ("解決の方法", ["取り込む前に注文番号で照合する", "無い分だけ書く"]),
                        ("処理の流れ", ["処理の流れ", "取込を受け付ける"]), ("つながり", ["モジュールのつながり", "重複の照合の規則"]), ("PR と版", ["acme/shop #7", HEAD, ">aaaaaaa<"]),
                        ("何から書いたか", ["計画と差分から書いた"]), ("計画から変えたこと", ["再実行の回数の上限は付けなかった"]), ("箱ごとのファイル数", ["変更 · 2 ファイル"])):
        ok("build: %s が読める" % name, all(x in h for x in words), [x for x in words if x not in h])
    ok("build: script・外部の読み込み・リンクが無い", not re.search(r"<script|<link|<img|<iframe|\bsrc=|\bhref=|@import|url\((?!#)|https?:", h), re.findall(r"<script|href=|https?:", h))
    ok("build: CSP がある", "default-src 'none'; style-src 'unsafe-inline'" in h)
    ok("build: stdout は HTML の sha256 だけ", w.sha == hashlib.sha256(h.encode()).hexdigest(), w.out)
    first = w.sha
    w.build()
    ok("build: 同じ入力からは同じ HTML", w.sha == first)
    ok("build: 図に入っているファイルの数を stderr に出す", "図に入っているファイル: 8 / 10" in w.err, w.err)
    ok("build: 入らないファイルが末尾に並ぶ", "図に入れていないファイル 2 件" in h and "docs/import.md" in h and "test/import.test.ts" in h)
    w.set()
    ok("build: ネットワークに触れない", w.build() == 0 and w.load()["log"] == [], w.load()["log"])
    w2 = world_server()
    w2.write(server())
    for name, args, rc, word in (("無い facts は rc=2", ("none.json", "data.json"), 2, "--facts"), ("無いデータは rc=2", ("facts.json", "none.json"), 2, "--data"), ("形の違う facts は rc=4", ("data.json", "data.json"), 4, "facts からやり直す")):
        got = w2.run("build", "--facts", w2.p(args[0]), "--data", w2.p(args[1]), "--out", w2.p("visual.html"))
        ok("build: " + name, got == rc and word in w2.err and not w2.html(), "rc=%d %s" % (got, w2.err))
    w2.write("{\"source\": \"plan\",\n  \"why\": }")
    ok("build: JSON の誤りは行だけを出して rc=3", w2.build() == 3 and "2 行" in w2.err and "plan" not in w2.err, w2.err)
    open(w2.p("broken.json"), "w").write("{")
    ok("build: JSON の壊れた facts は rc=4", w2.run("build", "--facts", w2.p("broken.json"), "--data", w2.p("data.json"), "--out", w2.p("visual.html")) == 4 and "JSON の誤り" in w2.err, w2.err)
    # 想定外の例外: 検査をすり抜けた形の facts。値を出さずに、名前と場所だけで止まる
    f = json.load(open(w2.p("facts.json"), encoding="utf-8"))
    for x in f["files"]:
        x["status_" + "himitsu"] = x.pop("status")
    json.dump(f, open(w2.p("odd.json"), "w", encoding="utf-8"))
    w2.write(server())
    got = w2.run("build", "--facts", w2.p("odd.json"), "--data", w2.p("data.json"), "--out", w2.p("visual.html"))
    ok("build: 想定外の例外は rc=5 で、入力の中身を出さない", got == 5 and re.search(r"想定外の例外 \w+（pr_visual\.py:L\d+）\n\Z", w2.err) and "Traceback" not in w2.err and "himitsu" not in w2.err, "rc=%d %s" % (got, w2.err))
    base = server()
    for name, ch, where, word in (
            ("文字列でない値", lambda d: d["why"].update(goal=3), "why.goal", "文字列"), ("見えない制御文字", lambda d: d["why"].update(goal="a" + chr(0x200B)), "why.goal", "制御文字"),
            ("id の形の違い", lambda d: node(d, "a1").update(id="a 1"), "views[0].nodes[0].id", "英数字"), ("範囲の外の整数", lambda d: node(d, "a1").update(col=4), "views[0].nodes[0].col", "0〜3"),
            ("整数でなく真偽の値", lambda d: node(d, "a1").update(col=True), "views[0].nodes[0].col", "0〜3"),
            ("知らない欄", lambda d: d["why"].update(x=1), "why", "知らない"), ("欠けた欄", lambda d: d.pop("method"), "method", "無い"),
            ("型の違い", lambda d: d.update(method="a"), "method", "並び"), ("空の文字", lambda d: d["why"].update(goal=" "), "why.goal", "空"),
            ("改行", lambda d: d["why"].update(goal="a\nb"), "why.goal", "改行"), ("長すぎる本文", lambda d: d["why"].update(goal="あ" * 161), "why.goal", "160"),
            ("同じ欄が 2 つ", lambda d: json.dumps(d, ensure_ascii=False).replace('"source": "plan"', '"source": "plan", "source": "diff"'), "data", "2 つ"),
            ("計画ありで課題が空", lambda d: d["why"].update(problem=""), "why.problem", "空"),
            ("真偽の値の型", lambda d: d["states"][0]["moves"][0].update(skip="yes"), "states[0].moves[0].skip", "true")):
        refuse(w, base, "build: %s は rc=3" % name, ch, where, word)


def t_diff():
    """差分との照合"""
    w = world_server()
    for name, ch, where, word in (
            ("差分に無いパスの箱", lambda d: node(d, "u1").update(paths=["src/usecase/none.ts"]), "views[0].nodes[1].paths", "差分に"),
            ("変更のファイルを含む new の箱", lambda d: node(d, "u2").update(paths=["src/usecase/status.ts", "docs/import.md"]), "views[0].nodes[2]", "新規でない"),
            ("同じパスを持つ 2 つの箱", lambda d: node(d, "u2").update(paths=["src/usecase/import.ts"]), "views[0].nodes[2].paths", "同じ指定"),
            ("ext の箱のパス", lambda d: node(d, "m3").update(paths=["docs/"]), "views[0].nodes[5].paths", "書けない"),
            ("パスの無い mod の箱", lambda d: node(d, "u1").pop("paths"), "views[0].nodes[1].paths", "無い"),
            ("repo の外を指すパス", lambda d: node(d, "u1").update(paths=["../x/"]), "views[0].nodes[1].paths", "相対"),
            ("** を名前の一部に使うパス", lambda d: node(d, "u1").update(paths=["src/use**/import.ts"]), "views[0].nodes[1].paths", "** は"),
            ("** で終わるディレクトリ", lambda d: node(d, "u1").update(paths=["src/usecase/**/"]), "views[0].nodes[1].paths", "** は"),
            ("** で終わる指定", lambda d: node(d, "u1").update(paths=["src/usecase/**"]), "views[0].nodes[1].paths", "** は"),
            ("無い層を指す箱", lambda d: node(d, "u1").update(layer="zz"), "views[0].nodes[1].layer", "その id の層"),
            ("領域が無いのに domain のある箱", lambda d: node(d, "m3").update(domain="sales"), "views[0].nodes[5].domain", "domains が無い"),
            ("無い箱を指す矢印", lambda d: edge(d, "a1", "u1").update(to="zz"), "views[0].edges[0].to", "無い"),
            ("同じ id の 2 つの箱", lambda d: d["views"][0]["nodes"].append(dict(node(d, "u2"))), "views[0].nodes[8].id", "同じ id"),
            ("自分へ向かう矢印", lambda d: edge(d, "a1", "u1").update(to="a1"), "views[0].edges[0]", "自分へ"),
            ("同じ向きの 2 本の矢印", lambda d: d["views"][0]["edges"].append({"from": "a1", "to": "u1"}), "views[0].edges[", "同じ向き")):
        refuse(w, server(), "照合: %s は rc=3" % name, ch, where, word)
    w.write(dict(server(), views=[dict(server()["views"][0], nodes=[dict(server()["views"][0]["nodes"][0], paths=["zz/"])] + server()["views"][0]["nodes"][1:])]))
    ok("照合: publish でも同じ検査で止まり、PUT が 0 回", w.publish(sha="0" * 64) == 3 and not w.load()["puts"], w.err)
    # より詳しい指定が勝つ
    d = server()
    node(d, "a1")["paths"] = ["src/api/"]
    d["views"][0]["nodes"].append({"id": "a9", "layer": "api", "label": "経路の表", "kind": "mod", "paths": ["src/api/import/route.ts"]})
    ok("照合: 1 つのファイルは、最も詳しい指定の箱に 1 回だけ入る", w.build(d) == 0 and "図に入っているファイル: 8 / 10" in w.err and w.html().count("変更 · 2 ファイル") == 0, w.err)


def t_big():
    """大きな PR"""
    files, boxes, layers = [], [], [{"id": i, "name": n, "paths": ["src/*/%s/" % p]} for i, n, p in L4]
    for k, (i, n, p) in enumerate(L4):
        for j in range(3):
            files += [entry("src/m%d/%s/f%02d.ts" % (j, p, x)) for x in range(20)]
            boxes.append({"id": "b%d%d" % (k, j), "layer": i, "label": "まとまり %d の%s" % (j + 1, n), "kind": "mod", "paths": ["src/m%d/%s/" % (j, p)]})
    files += [entry("gen/out/%02d.ts" % x) for x in range(30)]
    w = World(files)
    w.planned()
    edges = [{"from": "b%d%d" % (k, j), "to": "b%d%d" % (k + 1, j), "label": "呼ぶ"} for k in range(3) for j in range(3)]
    d = dict(server(), layers=layers, views=[{"title": "全体", "nodes": boxes, "edges": edges}], states=[], sequences=[], omitted={"states": "x", "sequences": "x"})
    one = lambda j: {"title": "段 %d" % j, "nodes": [b for b in boxes if b["id"][2] == str(j % 3)], "edges": [e for e in edges if e["from"][2] == str(j % 3)]}
    full = copy.deepcopy(d)
    full["views"] += [one(j) for j in range(5)]
    full["flow"] = flow_full()
    ok("270 ファイル: 描ける", w.build(full) == 0, w.err)
    keep(w, "big")
    h = w.html()
    inside = sum(int(n) for n in re.findall(r"変更 · (\d+) ファイル", h.split("<details>")[0]))
    rest = int((re.findall(r"図に入れていないファイル (\d+) 件", h) or [0])[0])
    ok("270 ファイル: 箱の数と入れていない数の合計が 270", (inside, rest) == (240, 30), (inside, rest))
    ok("270 ファイル: 2 枚目からは畳まれる", h.count("<details>") == 5 and h.count('<svg role="img"') == 7, h.count("<details>"))
    ok("270 ファイル: 図の幅が枠に収まる", max([p.view[2] for p in pics(h)] or [9999]) <= 1086, [p.view[2] for p in pics(h)])
    ok("270 ファイル: 重なりが無い", h and not sum((p.problems() for p in pics(h)), []), sum((p.problems() for p in pics(h)), [])[:5])

    def thirteen(x):
        x["views"][0]["nodes"].append({"id": "z", "layer": "api", "label": "13 個目", "kind": "ext"})
    refuse(w, d, "上限: 13 箱は rc=3", thirteen, "views[0].nodes", "12")
    refuse(w, d, "上限: 層の図 7 枚は rc=3", lambda x: x["views"].extend(one(j) for j in range(6)), "views", "6")

    def many(x):
        have = {(e["from"], e["to"]) for e in x["views"][0]["edges"]}
        for a in boxes:
            for b in boxes:
                if len(have) < 17 and a["layer"] != b["layer"] and (a["id"], b["id"]) not in have:
                    have.add((a["id"], b["id"]))
                    x["views"][0]["edges"].append({"from": a["id"], "to": b["id"]})
    refuse(w, d, "上限: 矢印 17 本は rc=3", many, "views[0].edges", "16")
    s = world_server()
    nine = server()
    nine["views"] = [dict(copy.deepcopy(nine["views"][0]), title="図 %d" % i) for i in range(6)]
    nine["sequences"] *= 2
    refuse(s, nine, "上限: 図が合わせて 9 枚以上なら rc=3", lambda x: x["states"].pop() and x.update(omitted={"states": "x"}), "図の合計", "8")

    many_rest = World([entry("a/f%d.ts" % i) for i in range(1)] + [entry("z/g%03d.ts" % i) for i in range(230)])
    many_rest.planned()
    dd, _ = screen()
    dd["layers"] = [{"id": "p", "name": "画面", "paths": ["a/"]}]
    dd["views"] = [{"title": "全体", "nodes": [{"id": "a", "layer": "p", "label": "一覧", "kind": "mod", "paths": ["a/"]}, {"id": "b", "layer": "p", "label": "相手", "kind": "ext"}], "edges": []}]
    ok("入れていないファイルは 200 件まで並べ、残りは件数", many_rest.build(dd) == 0 and "ほか 30 件" in many_rest.html() and many_rest.html().count("<li><code>") == 200, many_rest.err)


SECRETS = (("トークンの形", "ghp_" + "Ab1" * 8), ("引用符つきの値", 'password="' + "hunter2xyz" + '"'), ("メールアドレス", "someone@example" + ".com"), ("URL", "https://" + "intra.example/x"))


def t_secret():
    """秘密"""
    w = world_server()
    places = (("箱の名前", lambda d, v: node(d, "u1").update(label=v), "views[0].nodes[1].label"), ("流れの本文", lambda d, v: d["flow"]["nodes"][1].update(body=v), "flow.nodes[1].body"),
              ("矢印の文字", lambda d, v: edge(d, "a1", "u1").update(label=v), "views[0].edges[0].label"), ("キー", lambda d, v: d["why"].update({v: "x"}), "why"))
    for kind, v in SECRETS:
        for place, put, where in places:
            d = server()
            put(d, v)
            rc = w.build(d)
            ok("秘密: %sの%sは rc=3 で、値を出さない" % (place, kind), rc == 3 and where in w.err and "秘密" in w.err and v not in w.err + w.out and v.split("@")[0].strip('"') not in w.err and not w.html(), "rc=%d %s" % (rc, w.err))
            rc = w.publish(sha="0" * 64)
            ok("秘密: %sの%sは publish でも止まり、PUT が 0 回" % (place, kind), rc == 3 and not w.load()["puts"] and v not in w.err, "rc=%d %s" % (rc, w.err))
    d = server()
    d["source_note"], d["extra"] = SECRETS[0][1], 1
    ok("秘密: 形の誤りより先に見る", w.build(d) == 3 and "秘密" in w.err and "extra" not in w.err, w.err)
    t = world_server(title="鍵を替える " + SECRETS[0][1])
    ok("秘密: PR の題名も見る", t.build(server()) == 3 and "秘密" in t.err and SECRETS[0][1] not in t.err, t.err)
    # ファイル名の @ は、メールアドレスの形に見える。差分の名前と同じパスの欄の値だけは止めない
    x, files = eight()
    home = node(x, "m1")["paths"][0]
    png, folder = home + "box@2x.png", home + "kit@2.x/"
    node(x, "m1")["paths"] += [png, folder]
    edge(x, "m1", "m2").update(change="mod", at=[png])
    f, x = world((x, files + [entry(png), entry(folder + "a.ts")]))
    leak, _ = world((x, files + [entry(png), entry(folder + "a.ts"), entry(home + SECRETS[0][1])]))
    ok("秘密: 差分のファイル名とディレクトリに @ があっても、paths と at に書ける", f.build(x) == 0, f.err)
    for name, ch, where in (("名前の欄", lambda y: node(y, "m1").update(label=png), ".label"), ("欄の名前", lambda y: y["why"].update({png: "x"}), "why"), ("パスでない一覧", lambda y: y.update(changes_from_plan=[png]), "changes_from_plan[0]"),
                            ("差分に無い名前", lambda y: node(y, "m1")["paths"].append(home + "ghost@3x.png"), ".paths[3]"), ("秘密の形の、差分にあるファイル名", lambda y: node(y, "m1")["paths"].append(home + SECRETS[0][1]), "views[0].nodes[2].paths[3]")):
        at = leak if name.startswith("秘密") else f
        refuse(at, x, "秘密: @ のあるファイル名を許しても、%sは rc=3" % name, ch, where, "秘密")
        ok("秘密: %sの値を stderr に出さない" % name, "2x.png" not in at.err and "ghost" not in at.err and SECRETS[0][1] not in at.err, at.err)
    name = "src/domain/state@2x.ts"
    f = World(SERVER_FILES + [entry(name)], {"head:" + name: " ".join(VALS), "base:" + name: " ".join(VALS)})
    f.planned("--state-file", name)
    x = values([move(1, "create", ["V0"], "hand", "作る"), move(2, ["V0"], ["V1"], "hand", "変える"), move(3, ["V1"], ["V2"], "hand", "変える")])
    x["states"][0]["files"] = [name]
    ok("秘密: @ のあるファイル名は、状態の図の files にも書ける", f.build(x) == 0, f.err)
    # 検査の関数が読めない版の組（worker-spec.py の無い写し）
    lone = os.path.join(BASE, "lone-" + str(os.getpid()), "skills/create-pr/scripts")
    if not os.path.isdir(lone):
        shutil.copytree(SCRIPTS, lone, ignore=shutil.ignore_patterns("__pycache__")) if os.path.isdir(SCRIPTS) else os.makedirs(lone)
    rc = w.build(server(), tool=os.path.join(lone, "pr_visual.py"))
    ok("秘密: 検査の関数が読めなければ rc=4 で描かない", rc == 4 and not w.html(), "rc=%d %s" % (rc, w.err))
    # 状態の定義のファイルの中身は検査を通っていないので、候補の値そのものは出さない
    v = SECRETS[0][1]
    s = World(SERVER_FILES, {"head:src/domain/status.ts": STATUS_NEW + "const K = '%s'\n" % v, "base:src/domain/status.ts": STATUS_OLD})
    s.planned("--state-file", "src/domain/status.ts")
    ok("秘密: 状態のファイルだけにある値は、どこにも出ない", s.build(server()) == 0 and v not in s.err + s.out + s.html() and "src/domain/status.ts:L6" in s.err, s.err)


def t_noplan():
    """計画なし"""
    d, files = screen()
    w = World(files)
    w.facts()
    d["source"] = "diff"
    ok("計画なし: 描けて、計画なしと出る", w.build(d) == 0 and "計画なし。コミットと差分から書いた" in w.html(), w.err)
    d["why"]["problem"] = ""
    ok("計画なし: 課題が読み取れなければ、箱を省く", w.build(d) == 0 and "<b>課題</b>" not in w.html() and "<b>目的</b>" in w.html(), w.err)
    d["source"], d["source_note"], d["why"]["problem"] = "plans", "在庫の段は差分から書いた", "重なる"
    with open(w.p("other.md"), "w", encoding="utf-8") as f:
        f.write("# 別の作業\n")
    for name, more in (("を渡していない", ()), ("が差分に 1 つも当たらない", ("--plan", w.p("other.md")))):
        w.facts(*more)
        for src in ("plan", "plans"):
            refuse(w, d, "計画なし: 計画%sのに source が %s なら rc=3" % (name, src), lambda x: x.update(source=src), "source", "計画を渡すか")
    w.planned("--plan", w.p("other.md"))
    ok("計画あり: 1 つでも差分に当たれば、計画から書いたと書ける", w.build(dict(d, source="plan")) == 0, w.err)
    facts = json.load(open(w.p("facts.json"), encoding="utf-8"))
    for name, plans in (("無い", None), ("並びでない", {}), ("数が無い", [{"path": "x"}])):
        old = dict(facts, plans=plans)
        if plans is None:
            old.pop("plans")
        with open(w.p("facts.json"), "w", encoding="utf-8") as f:
            json.dump(old, f)
        ok("計画あり: facts の計画の欄が%sなら rc=4" % name, w.build(dict(d, source="plan")) == 4 and "facts からやり直す" in w.err, w.err)
    w.planned()
    ok("段ごとの計画: 補った所が出る", w.build(d) == 0 and "段ごとの計画と差分から書いた（在庫の段は差分から書いた）" in w.html(), w.err)


def t_escape():
    """エスケープ"""
    w = world_server()
    d = server()
    evil = '</style><script>alert("x")</script>&amp;'
    node(d, "u1")["label"] = evil
    d["why"]["problem"] = evil
    d["states"][0]["title"] = '"><q>'
    long = "ReconcileImportedOrderLinesAgainstTheExistingLedgerEntriesXY"
    node(d, "m1")["label"] = long
    ok("エスケープ: 描ける", w.build(d) == 0, w.err)
    h = w.html()
    ok("エスケープ: 名前が HTML として働かない", "<script" not in h and h.count("</style>") == 1 and "&lt;script&gt;" in h and '"><q>' not in h)
    b = [b for p in pics(h) for b in p.boxes if b[2] == long]
    ok("エスケープ: 60 字の英字は 2 行で省略し、全文は title にある", len(long) == 60 and len(b) == 1 and len(b[0][4]) == 3 and b[0][4][1].endswith("…"), b)
    ok("エスケープ: 省略した名前も箱に収まる", not [x for p in pics(h) for x in p.inside() if long not in x or "折り返す" not in x], sum((p.inside() for p in pics(h)), []))


def t_colors():
    """配色"""
    w = world_server()
    w.build(server())
    h = w.html()
    css = (re.findall(r"<style>(.*?)</style>", h, re.S) or [""])[0]
    root = dict(re.findall(r"--(\w+):(#[0-9a-f]{6})", css.split("}")[0]))
    ok("配色: 暗い配色 1 つだけ", "prefers-color-scheme" not in h and "#fff" not in h.lower() and "white" not in h.lower() and re.findall(r"color-scheme:([\w ]+)", h) == ["dark"] and css.count(":root") == 1)
    ok("配色: 図の枠の左右に余白を足さない（幅 1,086 の図が横に動かないように）", ".wrap{" in css and "padding:10px 0}" in css.split(".wrap{")[1].split("\n")[0])
    ok("配色: 背景が html 要素に付く", re.search(r"html\{[^}]*background:var\(--bg\)", css) is not None)
    ok("配色: 色は表からだけ取る", root and not re.findall(r"#[0-9a-f]{3,6}\b|rgb|hsl", css.split("}", 1)[1]), re.findall(r"#[0-9a-f]{3,6}\b", css.split("}", 1)[-1]))

    def lum(c):
        v = [int(c[i:i + 2], 16) / 255 for i in (1, 3, 5)]
        v = [x / 12.92 if x <= .03928 else ((x + .055) / 1.055) ** 2.4 for x in v]
        return .2126 * v[0] + .7152 * v[1] + .0722 * v[2]

    def ratio(a, b):
        x, y = sorted((lum(root[a]), lum(root[b])), reverse=True)
        return (x + .05) / (y + .05)
    faces = ("bg", "panel", "band1", "band2", "box", "head")
    if not root:
        return ok("配色: 表が読める", False)
    ok("配色: 面の輝度が 0.1 以下", max(lum(root[k]) for k in faces) <= .1, {k: round(lum(root[k]), 3) for k in faces})
    text = [(a, b) for a in ("fg", "mu") for b in faces] + [(a, b) for a in ("new", "mod", "other", "ext", "fail") for b in ("bg", "panel", "band1", "band2", "box")]
    text += [("bg", "new"), ("bg", "mod"), ("bg", "fg")]
    low = [(a, b, round(ratio(a, b), 2)) for a, b in text if ratio(a, b) < 4.5]
    ok("配色: 文字と面の比が 4.5 以上", not low, low)
    low = [(a, b, round(ratio(a, b), 2)) for a in ("line", "new", "mod", "fg", "fail") for b in ("panel", "band1", "band2") if ratio(a, b) < 3]
    ok("配色: 線と面の比が 3 以上", not low, low)


def t_flow():
    """フロー図"""
    w = world_server()
    w.build(server())
    p = next((p for p in pics(w.html()) if p.name == "処理の流れ"), None)
    ok("流れ: 図がある", p is not None)
    if not p:
        return
    el = [g for s in svgs(w.html()) if s.get("aria-label") == "処理の流れ" for g in s if g.tag == "g" and has(g, "n")]
    shape = {}
    for g in el:
        t = re.search(r"t-(\w+)", g.get("class")).group(1)
        r = g[1]
        shape.setdefault(t, set()).add((r.tag, "pill" if r.tag == "rect" and float(r.get("rx")) > 15 else "", len(points(r.get("d"))) if r.tag == "path" else 0, sum(1 for x in g if has(x, "in"))))
    ok("流れ: 5 つの種類が別々の形", len(shape) == 5 and all(len(v) == 1 for v in shape.values()) and len({next(iter(v)) for v in shape.values()}) == 5, shape)
    ok("流れ: 形の凡例がある", all(x in w.html() for x in ("始まり・終わり（二重線が終わり）", "失敗の行き先", 's-dia"></i>判断')))
    ok("流れ: 別の道は左・失敗は右", [b[0][0] for b in p.boxes if "差分だけ直す" in b[2]][0] < [b[0][0] for b in p.boxes if "明細を登録" in b[2]][0] < [b[0][0] for b in p.boxes if "取込を断る" in b[2]][0])
    ok("流れ: 重なりが無い", not p.problems(), p.problems()[:5])
    n = lambda d, i: next(x for x in d["flow"]["nodes"] if x["id"] == i)
    e = lambda d, a, b: next(x for x in d["flow"]["edges"] if (x["from"], x["to"]) == (a, b))

    def drop_fail(d):
        d["flow"] = flow_small()
    for name, ch, where, word in (
            ("文字の無い分岐", lambda d: e(d, "d1", "d2").pop("label"), "flow.edges[2].label", "分岐"),
            ("行き止まりの処理", lambda d: d["flow"]["edges"].remove(e(d, "p4", "e")), "flow.nodes[9]", "出る矢印"),
            ("始まりから届かない箱", lambda d: d["flow"]["nodes"].insert(5, {"id": "z", "type": "step", "label": "離れた処理", "kind": "new"}) or d["flow"]["edges"].append({"from": "z", "to": "e"}), "flow.nodes[5]", "届かない"),
            ("終わりに届かない輪", lambda d: d["flow"]["nodes"].insert(10, {"id": "r1", "type": "step", "label": "輪 1", "kind": "new"}) or d["flow"]["nodes"].insert(11, {"id": "r2", "type": "step", "label": "輪 2", "kind": "new"})
             or d["flow"]["edges"].extend([{"from": "d2", "to": "r1", "label": "ほか"}, {"from": "r1", "to": "r2"}, {"from": "r2", "to": "r1"}]), "flow.nodes[10]", "終わりにも失敗の行き先にも"),
            ("失敗が無いのに理由も無い", drop_fail, "omitted.fail", "理由"), ("失敗があるのに省いた理由がある", lambda d: d["omitted"].update(fail="x"), "omitted.fail", "ある"),
            ("入りきらない説明", lambda d: n(d, "p1").update(body="あ" * 80), "flow.nodes[1].body", "長すぎて"), ("入りきらない名前", lambda d: n(d, "d1").update(label="あ" * 40), "flow.nodes[2].label", "長すぎて"),
            ("始まりが 2 つ", lambda d: n(d, "p1").update(type="start") or [n(d, "p1").pop(k) for k in ("kind", "body")] and None, "flow.nodes", "start"),
            ("先へ進む失敗", lambda d: e(d, "f2", "p1").update(to="p4"), "flow.edges[10]", "前の箱"), ("分岐が 1 本", lambda d: d["flow"]["edges"].remove(e(d, "d1", "f1")) or d["flow"]["nodes"].remove(n(d, "f1")), "flow.nodes[2]", "2〜3"),
            ("始まりに kind", lambda d: n(d, "s").update(kind="new"), "flow.nodes[0].kind", "書けない"), ("箱が 15 個", lambda d: d["flow"]["nodes"].extend({"id": "y%d" % i, "type": "end", "label": "x"} for i in range(4)), "flow.nodes", "14")):
        refuse(w, server(), "流れ: %sは rc=3" % name, ch, where, word)
    refuse(w, dict(server(), flow=flow_tangled()), "流れ: 描けなければ、流れの図でできる直し方を出す", lambda d: None, "flow", "箱を減らすか、枝をまとめるか、脇の道に lane を使う")
    ok("流れ: 描けないときの案内に、できない直し方（図を分ける）を出さない", "図を分ける" not in w.err, w.err)


def t_kinsoku():
    """禁則"""
    head, tail = "、。）」？ー・』】］｝，．：；！々ぁぃぅぇぉっゃゅょァィゥェォッャュョ", "「『【（［｛"
    # 4 列に並べた箱の名前は 1 行に全角 11 字。12 字目に行頭の禁則の字、11 字目に行末の禁則の字を置く。続けて並ぶもの・英単語のとなりも入れる
    names = ["箱の名前を長めに書いた" + c + "続きの語" for c in head] + ["箱の名前を長めに書い" + c + "続きの語です" for c in tail]
    names += ["箱の名前を長めに書いた」）を続ける", "箱の名前を長めに書い）」、続ける", "箱の名前を長めに書（「続ける語句", "箱の名前を長め（OrderImport）", "箱の名前の OrderLine、続きの語"]
    f = [entry("b/c%d.ts" % i) for i in range(12)]
    w = World(f)
    w.planned()
    lines = {}
    for k in range(0, len(names), 8):
        part = names[k:k + 8]
        d, _ = screen()
        d["layers"] = [{"id": "b", "name": "中身", "paths": ["b/"]}]
        d["views"] = [{"title": "全体", "nodes": [{"id": "b%d" % i, "layer": "b", "label": t, "kind": "mod", "paths": ["b/c%d.ts" % i]} for i, t in enumerate(part)] + [{"id": "z%d" % i, "layer": "b", "label": "相手", "kind": "ext"} for i in range(8 - len(part))], "edges": []}]
        w.build(d)
        lines.update({b[2]: b[4][:-1] for p in pics(w.html()) if p.name == "全体" for b in p.boxes})
    got = [lines.get(t, []) for t in names]
    ok("禁則: どの名前も、切れずに 2 行になる", all(len(x) == 2 and "".join(x) == t for x, t in zip(got, names)), [x for x, t in zip(got, names) if len(x) != 2 or "".join(x) != t])
    ok("禁則: 行頭に来てはいけない字が、行頭に来ない", not [x for x in got if x and x[-1][0] in head], [x for x in got if x and x[-1][0] in head])
    ok("禁則: 行末に来てはいけない字が、行末に来ない", not [x for x in got if x and x[0][-1] in tail], [x for x in got if x and x[0][-1] in tail])
    ok("禁則: 送った先で英単語を割らない", not [x for x in got if len(x) == 2 and re.search(r"[A-Za-z]\Z", x[0]) and re.match(r"[A-Za-z]", x[1])], got[-2:])


def t_letters():
    """字数"""
    w = world_server()
    places = (("流れの名前", "flow.nodes[1].label", lambda d: d["flow"]["nodes"][1], "label"), ("流れの説明", "flow.nodes[1].body", lambda d: d["flow"]["nodes"][1], "body"),
              ("失敗の行き先の名前", "flow.nodes[3].label", lambda d: d["flow"]["nodes"][3], "label"), ("状態の名前", "states[0].nodes[1].label", lambda d: d["states"][0]["nodes"][1], "label"),
              ("順番の手順", "sequences[0].steps[0].label", lambda d: d["sequences"][0]["steps"][0], "label"), ("順番の理由", "sequences[0].steps[1].reason", lambda d: d["sequences"][0]["steps"][1], "reason"))

    def put(place, v):
        d = server()
        place[2](d)[place[3]] = v
        return w.build(d)
    for x in places:
        rc = put(x, "あ" * 60)
        m = re.search(r"全角で (\d+) 字", w.err)
        n = int(m.group(1)) if m else 0
        ok("字数: %sが長すぎれば、場所と入る数を出す" % x[0], rc == 3 and x[1] in w.err and n > 3, w.err)
        ok("字数: %sは、案内された数なら入り、1 字多ければ入らない" % x[0], (put(x, "あ" * n), put(x, "あ" * (n + 1))) == (0, 3), "%d 字 %s" % (n, w.err))
    ok("字数: 丸数字と矢印を全角として数え、入らない名前を止める", put(places[0], "①→" * 12) == 3 and places[0][1] in w.err, w.err)
    ok("字数: 丸数字と矢印の名前が、箱からはみ出さない", put(places[0], "①→" * 10) == 0 and not sum((p.problems() for p in pics(w.html()) if p.name == "処理の流れ"), []), w.err)


def t_cut():
    """名前の切れ"""
    CUT = re.compile(r"警告: (\S+): 図の中で名前が切れた（全角で (\d+) 字まで）")
    said = lambda w: CUT.findall(w.err)
    long = "あ" * 60
    w = world_server()
    e, ed = world(eight())
    four = domain_base(["sales", "stock", "bill", "ship"], [("a", "sales", "uc", "受付", "new", 1), ("b", "stock", "uc", "在庫", "new", 1), ("c", "bill", "uc", "請求", "new", 1), ("h", "ship", "uc", "配送", "new", 1)],
                       [("a", "b", "頼む", "adapter", "new"), ("c", "h", "頼む", "adapter", "new")])
    four[0]["layers"] = four[0]["layers"][1:2]
    r, rd = world(four)
    for name, ww, base in (("領域の無い図", w, server()), ("領域のある図", e, ed), ("領域どうしの関係つきの図", r, rd)):
        ok("切れ: %s — 入る名前では、警告が出ない" % name, ww.build(base) == 0 and "名前が切れた" not in ww.err, ww.err)
    for name, ww, base, where, put in (
            ("領域の無い図の箱", w, server(), "views[0].nodes[1].label", lambda d, v: node(d, "u1").update(label=v)), ("領域の無い図の層", w, server(), "layers[2].name", lambda d, v: d["layers"][2].update(name=v)),
            ("領域のある図の箱", r, rd, "views[0].nodes[1].label", lambda d, v: node(d, "b").update(label=v)), ("領域のある図の層", r, rd, "layers[0].name", lambda d, v: d["layers"][0].update(name=v)),
            ("領域", r, rd, "domains[1].name", lambda d, v: d["domains"][1].update(name=v)), ("関係の図にも出る領域", r, rd, "domains[2].name", lambda d, v: d["domains"][2].update(name=v))):
        d = copy.deepcopy(base)
        put(d, long)
        rc = ww.build(d)
        got = said(ww)
        n = int(got[0][1]) if got else 0
        ok("切れ: %sの名前が長ければ、場所と入る字数を 1 回だけ出し、止めない" % name, rc == 0 and [x[0] for x in got] == [where] and 3 < n < 60, "rc=%d %s" % (rc, ww.err))
        for k, want in ((n, []), (n + 1, [(where, str(n))])):
            put(d, "あ" * k)
            ok("切れ: %sの名前は、案内された数%s" % (name, "なら切れない" if not want else "より 1 字多ければ切れる"), ww.build(d) == 0 and said(ww) == want, "%d 字 %s" % (n, ww.err))
    # 列を減らして描き直す図: 描けなかった回の警告を残さない
    b, d = world(busy())
    node(d, "u1")["label"] = long
    ok("切れ: 描き直した図でも、同じ場所の警告は 1 回", b.build(d) == 0 and [x[0] for x in said(b)] == ["views[0].nodes[1].label"], b.err)
    deep = "src/very_long_directory_name_for_the_api_layer/and_one_more_level_below/"
    p = World([entry(deep + "a.ts"), entry("src/usecase/b.ts")])
    p.planned()
    d, _ = screen()
    d["layers"] = [{"id": "a", "name": "API 層", "paths": [deep]}, {"id": "b", "name": "処理", "paths": ["src/usecase/"]}]
    d["views"] = [{"title": "全体", "nodes": [{"id": "a", "layer": "a", "label": "入口", "kind": "mod", "paths": [deep]}, {"id": "b", "layer": "b", "label": "処理", "kind": "mod", "paths": ["src/usecase/"]}], "edges": [{"from": "a", "to": "b"}]}]
    ok("切れ: 層のディレクトリの行が切れても、名前の警告は出さない", p.build(d) == 0 and "…" in p.html() and "名前が切れた" not in p.err, p.err)


def t_layers():
    """層"""
    w = world_server()
    w.build(server())
    p = next((p for p in pics(w.html()) if p.name == "全体"), None)
    ok("層: 図がある", p is not None)
    if not p:
        return
    ok("層: 4 つの層が上から順に並ぶ", [h[1] for h in sorted(p.heads, key=lambda h: h[0][1])] == [n for _, n, _ in L4], p.heads)
    where = {"取込の受付 API": 0, "注文を取り込む": 1, "重複の照合の規則": 2, "注文の保管のインターフェース": 2, "注文の DB への保存": 3}
    bands = [h[0] for h in sorted(p.heads, key=lambda h: h[0][1])]
    ok("層: 箱が自分の層の帯の中にある", all(bands[i][1] <= b[0][1] and b[0][3] <= bands[i][3] for b in p.boxes for t, i in where.items() if b[2] == t) and len(p.boxes) == 8)
    ok("層: 重なりが無い", not p.problems(), p.problems()[:5])
    ok("層: 何から決めたかが出る", "層の決め方: docs/architecture.md" in w.html())
    ok("層: 呼び出しと実装の線が違う", "l-as\"></i>インターフェースの実装" in w.html() and any("im" in c.split() for _, c in p.lines))
    refuse(w, server(), "層: 差分のファイルがどれも詳しい箱に入る箱は rc=3", lambda d: node(d, "m3").update(kind="mod", paths=["src/domain/"]), "views[0].nodes[5].paths", "残らない")
    six = server()
    six["layers"] += [{"id": "l5", "name": "文書", "paths": ["docs/"]}, {"id": "l6", "name": "テスト", "paths": ["test/"]}]
    refuse(w, six, "層: 1 枚に 6 つの層は rc=3", lambda d: d["views"][0]["nodes"].extend([{"id": "x5", "layer": "l5", "label": "手順", "kind": "ext"}, {"id": "x6", "layer": "l6", "label": "確認", "kind": "ext"}]), "views[0].nodes", "層は 5 つまで")
    mix = server()
    mix["views"][0].update(
        nodes=[{"id": i, "layer": l, "label": t + "の処理", "kind": "ext"} for i, l, t in (("a", "api", "完了"), ("b", "uc", "保存"), ("c", "uc", "確認待ち"), ("d", "uc", "受付"), ("e", "dom", "保存"), ("f", "dom", "失敗"), ("g", "inf", "照合"), ("h", "inf", "失敗"))],
        edges=[{"from": a, "to": b, "label": t, "type": k} for a, b, t, k in (("b", "g", "保存に失敗", "call"), ("c", "g", "中断する", "implements"), ("b", "c", "中断する", "call"), ("g", "h", "やり直す", "call"))])
    ok("層: 呼び出しと実装の矢印が、同じ終点で合流しない", w.build(mix) == 0 and not mixed(w, "全体"), w.err + str(w.html() and mixed(w, "全体")))
    d, files = screen()
    s = World(files)
    s.planned()
    ok("層: 画面の PR が描ける", s.build(d) == 0, s.err)
    keep(s, "screen")
    h = s.html()
    ok("層: 書いた層だけが出て、4 つの層の名前は出ない", [x for _, x in sorted((q[0][1], q[1]) for p in pics(h) if p.name == "全体" for q in p.heads)] == ["画面", "部品", "取得と条件"] and not [n for _, n, _ in L4 if n in h])
    for base, pre in ((server, ""), (None, "領域つき: ")):
        if base:
            ww, bd = w, server()
            wrong = lambda d: node(d, "m1").update(paths=["src/infrastructure/record.ts"]) or node(d, "i1").update(kind="ext") or node(d, "i1").pop("paths")
            none = lambda d: d["layers"][2].update(paths=["src/none/"])
        else:
            ww, bd = world(eight())
            wrong = lambda d: node(d, "m1").update(paths=["src/sales/infrastructure/i1/"]) or d["views"][0]["nodes"].remove(node(d, "i1")) or d["views"][0]["edges"].remove(edge(d, "i1", "i3"))
            none = lambda d: d["layers"][2].update(paths=["src/*/none/"])
        refuse(ww, bd, pre + "層: ドメイン層の箱にインフラのファイルなら rc=3 で、正しい層を出す", wrong, "views[0].nodes", "インフラストラクチャ層")
        refuse(ww, bd, pre + "層: どの層にも無いファイルの箱は rc=3", none, "views[0].nodes", "どの層にも")
        refuse(ww, bd, pre + "層: 使わない層は rc=3", lambda d: d["layers"].append({"id": "zz", "name": "余り", "paths": ["src/zz/"]}), "layers[4]", "使わない")
    refuse(w, server(), "層: 同じ詳しさで 2 つの層に当たれば rc=3", lambda d: d["layers"][0].update(paths=["src/api/", "src/*/"]) or d["layers"][1].update(paths=["*/usecase/"]), "views[0].nodes", "2 つの層")
    refuse(w, server(), "層: paths の無い層に変更の箱があれば rc=3", lambda d: d["layers"][2].update(paths=[]), "layers[2].paths", "空")
    star = World([entry("src/modules/order/domain/a.ts"), entry("src/modules/order/api/b.ts")])
    star.planned()
    d["layers"] = [{"id": "a", "name": "API 層", "paths": ["src/modules/*/api/"]}, {"id": "b", "name": "ドメイン層", "paths": ["src/modules/*/domain/"]}]
    d["views"][0] = {"title": "全体", "nodes": [{"id": "a", "layer": "a", "label": "入口", "kind": "mod", "paths": ["src/modules/order/api/"]}, {"id": "b", "layer": "b", "label": "決まり", "kind": "mod", "paths": ["src/modules/order/domain/"]}], "edges": [{"from": "a", "to": "b"}]}
    ok("層: * を含む指定で層が決まる", star.build(d) == 0, star.err)
    refuse(star, d, "層: * の指定でも食い違いを見つける", lambda x: node(x, "b").update(layer="a") or node(x, "a").update(layer="b"), "views[0].nodes[0]", "API 層")
    # 列の指定と、1 つの層に 5 個以上
    d = server()
    node(d, "u1")["col"], node(d, "u2")["col"] = 2, 0
    ok("層: 列を指定できる", w.build(d) == 0 and (lambda q: q["注文を取り込む"][0] > q["取込の状況を調べる"][0])({b[2]: b[0] for p in pics(w.html()) if p.name == "全体" for b in p.boxes}), w.err)
    refuse(w, d, "層: 列が重なれば rc=3", lambda x: node(x, "u2").update(col=2), "views[0].nodes[2].col", "重なる")
    refuse(w, server(), "層: 領域が無いのに領域の欄があれば rc=3", lambda x: edge(x, "a1", "u1").update(via="adapter"), "views[0].edges[0].via", "domains")
    refuse(w, server(), "層: 領域が無いのに adapter_name があれば rc=3", lambda x: x.update(adapter_name="公開 API"), "adapter_name", "domains")
    wide = World([entry("a/b%d.ts" % i) for i in range(4)] + [entry("b/c%d.ts" % i) for i in range(8)])
    wide.planned()
    d, _ = screen()
    d["layers"] = [{"id": "a", "name": "入口", "paths": ["a/"]}, {"id": "b", "name": "中身", "paths": ["b/"]}]
    d["views"] = [{"title": "全体", "nodes": [{"id": "a%d" % i, "layer": "a", "label": "入口 %d" % i, "kind": "mod", "paths": ["a/b%d.ts" % i]} for i in range(4)] + [{"id": "b%d" % i, "layer": "b", "label": "中身 %d" % i, "kind": "mod", "paths": ["b/c%d.ts" % i]} for i in range(8)],
                   "edges": [{"from": "a%d" % (i % 4), "to": "b%d" % i, "label": "呼ぶ"} for i in range(8)] + [{"from": "b0", "to": "b1", "label": "となりの箱に渡す"}]}]
    ok("層: 1 つの層の 8 箱は 4 つで折り返し、重ならず、枠に収まる", wide.build(d) == 0 and not sum((p.problems() for p in pics(wide.html())), []) and max(p.view[2] for p in pics(wide.html())) <= 1086, wide.err or sum((p.problems() for p in pics(wide.html())), [])[:5])
    keep(wide, "fold")
    refuse(wide, d, "層: 1 つの層に 9 箱は rc=3", lambda x: x["views"][0]["nodes"].append({"id": "b8", "layer": "b", "label": "余り", "kind": "ext"}) or x["views"][0]["nodes"].pop(0) and x["views"][0].update(edges=[]), "views[0].nodes", "8 つまで")
    refuse(wide, d, "層: 5 つ以上の箱がある層で列を指定すれば rc=3", lambda x: node(x, "b0").update(col=0), "views[0].nodes[4].col", "5 つ以上")
    # 線を引く場所が足りず、別の線の端に触れる道や、別の線の上で曲がる道が近道になる並び（重なりを許すと、この図で重なる）
    tight = World([entry("l%d/b%d.ts" % (i, j)) for i in range(4) for j in range(3)])
    tight.planned()
    d, _ = screen()
    d["layers"] = [{"id": "l%d" % i, "name": "層 %d" % i, "paths": ["l%d/" % i]} for i in range(4)]
    d["views"] = [{"title": "全体", "nodes": [{"id": "n%d%d" % (i, j), "layer": "l%d" % i, "label": "箱", "kind": "mod", "paths": ["l%d/b%d.ts" % (i, j)]} for i in range(4) for j in range(3)],
                   "edges": [{"from": "n" + a, "to": "n" + b, "label": t} for a, b, t in (
                       ("00", "10", "記録を読む"), ("01", "10", "呼ぶ"), ("01", "12", "状態を進める"), ("02", "30", "条件を付けて頼む"), ("11", "21", "条件を付けて頼む"),
                       ("11", "32", "条件を付けて頼む"), ("12", "30", "状態を進める"), ("21", "32", "状態を進める"), ("22", "30", "完了を伝える"), ("22", "31", "条件を付けて頼む"))]}]
    ok("層: 線が混み合っても、別の線に重ねない", tight.build(d) == 0 and not sum((p.problems() for p in pics(tight.html())), []), tight.err or sum((p.problems() for p in pics(tight.html())), [])[:5])
    # 2 つの層の間に 12 本: 文字を重ねずに置く場所が無い
    full = World([entry("l%d/b%d.ts" % (i, j)) for i in range(2) for j in range(4)])
    full.planned()
    d["layers"] = d["layers"][:2]
    d["views"][0].update(nodes=[{"id": "n%d%d" % (i, j), "layer": "l%d" % i, "label": "箱", "kind": "mod", "paths": ["l%d/b%d.ts" % (i, j)]} for i in range(2) for j in range(4)],
                         edges=[{"from": "n" + a, "to": "n" + b, "label": t} for a, b, t in (
                             ("00", "11", "完了を伝える"), ("00", "12", "完了を伝える"), ("01", "10", "条件を付けて頼む"), ("01", "11", "完了を伝える"), ("01", "12", "記録を読む"), ("01", "13", "条件を付けて頼む"),
                             ("02", "10", "呼ぶ"), ("02", "11", "記録を読む"), ("02", "12", "完了を伝える"), ("02", "13", "記録を読む"), ("03", "11", "記録を読む"), ("03", "12", "呼ぶ"))])
    refuse(full, d, "層: 重ならずに描けなければ、崩れた図を出さずに rc=3", lambda x: None, "views[0]", "図を分ける")


def move(no, src, dst, by, trigger, **more):
    return dict({"no": no, "from": src, "to": dst, "by": by, "trigger": trigger}, **more)


VALS = ["V%d" % i for i in range(8)]


def values(moves, n=3, title="貸出の可否"):
    """値 V0〜 の図だけを差し替えた題材"""
    d = server()
    d["states"] = [{"title": title, "files": ["src/domain/status.ts"], "nodes": [{"id": v, "label": "状態 " + v, "value": v} for v in VALS[:n]], "moves": moves}]
    return d


def world_values():
    m = World(SERVER_FILES, {"head:src/domain/status.ts": " ".join(VALS), "base:src/domain/status.ts": " ".join(VALS)})
    m.planned("--state-file", "src/domain/status.ts")
    return m


def figure(w, name="貸出の可否"):
    return next((p for p in pics(w.html()) if p.name == name), None)


def rows_of(w):
    """図の下の移り変わりの表。(番号, どこから, きっかけ, 種別, 条件, どこへ, その後, この PR)"""
    t = re.search(r'<table class="mt9">.*?</table>', w.html(), re.S)
    return [[re.sub(r"<[^>]+>", "", c) for c in re.findall(r"<td[^>]*>(.*?)</td>", r)] for r in re.findall(r"<tr[^>]*><td.*?</tr>", t.group(0), re.S)] if t else []


def numbers(p):
    """図の札と、枠の見出しに出ている番号"""
    return {int(n) for t in [t for _, t, _ in p.pills] + [t for z in p.zones for _, t, _ in z[2]] for n in t.split(" ")[0].split("・")}


def t_states():
    """状態"""
    w = world_server()
    w.build(server())
    p = figure(w, "取込の記録")
    ok("状態: 図がある", p is not None, w.err)
    if not p:
        return
    tag = {b[2]: b[4][-1] for b in p.boxes}
    ok("状態: 新規・既存・廃止がファイルの前後から決まる", (tag["FAILED"], tag["IMPORTING"], tag["PAUSED"], tag["ACCEPTED"]) == ("新規", "既存", "終わり · 廃止", "既存"), tag)
    ok("状態: 足した移り変わりだけ、番号の縁が新規の色", {t.split(" ")[0]: c.split()[0] for _, t, c in p.pills} == {"1": "q-old", "2": "q-old", "3": "q-new", "4": "q-new", "5": "q-old"} and ".q-new .pl{stroke:var(--new)" in w.html() and ".q-mod .pl{stroke:var(--mod)" in w.html(), p.pills)
    ok("状態: 自動だけが緑の太線で、手で変えるものは細い", sorted(c for _, c in p.lines) == ["mv auto"] * 3 + ["mv hand"] * 2 and ".mv.auto{stroke:var(--auto);stroke-width:3" in w.html(), p.lines)
    ok("状態: 重なりが無い", not p.problems(), p.problems()[:5])
    st = lambda d: d["states"][0]
    for name, ch, where, word in (
            ("ファイルに無い値", lambda d: st(d)["nodes"][2].update(value="BROKEN"), "states[0].nodes[2].value", "無い"),
            ("別の語の一部としてだけ現れる値", lambda d: st(d)["nodes"][2].update(value="FAIL"), "states[0].nodes[2].value", "無い"),
            ("省いた理由が無い", lambda d: d.update(states=[]), "omitted.states", "理由"), ("描いたのに理由がある", lambda d: d["omitted"].update(states="x"), "omitted.states", "ある"),
            ("廃止の状態への新しい移り変わり", lambda d: st(d)["moves"][4].update(change="new"), "states[0].moves[4]", "廃止"), ("作る行が無い", lambda d: st(d)["moves"].pop(0) and None, "states[0].moves", "create"),
            ("始まりから届かない状態", lambda d: st(d)["moves"].pop() and None, "states[0].nodes[3]", "届かない"),
            ("新規・既存を書いた", lambda d: st(d)["nodes"][0].update(kind="new"), "states[0].nodes[0]", "知らない"), ("facts に渡していないファイル", lambda d: st(d).update(files=["src/api/import/route.ts"]), "states[0].files[0]", "--state-file"),
            ("前の形の edges", lambda d: st(d).update(edges=[]), "states[0]", "知らない"),
            ("消えるから出る行", lambda d: st(d)["moves"][1].update({"from": "gone"}), "states[0].moves[1].from", "create"), ("無いから消えるへの行", lambda d: st(d)["moves"][1].update({"from": "create", "to": "gone"}), "states[0].moves[1]", "移り変わりではない"), ("作るへ向かう行", lambda d: st(d)["moves"][1].update(to="create"), "states[0].moves[1].to", "gone"),
            ("create を並びの中に書いた行", lambda d: st(d)["moves"][1].update({"from": ["create"]}), "states[0].moves[1].from[0]", "無い"),
            ("無い id から", lambda d: st(d)["moves"][1].update({"from": ["a", "zz"]}), "states[0].moves[1].from[1]", "無い"), ("無い id へ", lambda d: st(d)["moves"][1].update(to=["zz"]), "states[0].moves[1].to[0]", "無い"),
            ("並びの中の重複", lambda d: st(d)["moves"][1].update({"from": ["a", "a"]}), "states[0].moves[1].from[1]", "2 つ"), ("同じ 1 つの値への行", lambda d: st(d)["moves"][3].update({"from": ["b"]}), "states[0].moves[3]", "同じ"),
            ("種別が無い", lambda d: st(d)["moves"][1].pop("by") and None, "states[0].moves[1].by", "無い"), ("種別が 3 語でない", lambda d: st(d)["moves"][1].update(by="auto"), "states[0].moves[1].by", "使えない語"),
            ("きっかけが無い", lambda d: st(d)["moves"][1].pop("trigger") and None, "states[0].moves[1].trigger", "無い"), ("同じ番号", lambda d: st(d)["moves"][2].update(no=2), "states[0].moves[2].no", "2 つ"),
            ("作る行が 5 つ", lambda d: st(d)["moves"].extend(move(10 + i, "create", ["a"], "hand", "登録 %d" % i) for i in range(4)), "states[0].moves", "4"),
            ("作る行を除いて 13 行", lambda d: st(d)["moves"].extend(move(10 + i, ["a"], ["b"], "hand", "進める %d" % i) for i in range(9)), "states[0].moves", "12")):
        refuse(w, server(), "状態: %sは rc=3" % name, ch, where, word)
    d = server()
    st(d)["nodes"].pop(2)
    st(d)["moves"] = [x for x in st(d)["moves"] if "c" not in x["from"] and "c" not in x["to"] or x["from"] == "create"]
    ok("状態: 図に無い値が足されていれば、止めずに場所を出す", w.build(d) == 0 and "図に無い値の候補: 1 件" in w.err and "src/domain/status.ts:L4" in w.err and "FAILED" not in w.err, w.err)
    r = World([entry("src/domain/status.ts", "renamed", "src/domain/old.ts")] + SERVER_FILES[:5] + SERVER_FILES[6:], {"head:src/domain/status.ts": STATUS_NEW, "base:src/domain/old.ts": STATUS_OLD})
    r.planned("--state-file", "src/domain/status.ts")
    ok("状態: 改名しても、前からの値は既存のまま", r.build(server()) == 0 and {b[2]: b[4][-1] for b in figure(r, "取込の記録").boxes}.get("IMPORTING") == "既存", r.err)
    d = server()
    d["states"], d["omitted"] = [], {"states": "値の移り変わる欄が無い"}
    ok("状態: 無い PR では見出しも出さず、理由を stderr に出す", w.build(d) == 0 and "状態の移り変わり" not in w.html() and "値の移り変わる欄が無い" in w.err and "値の移り変わる欄が無い" not in w.html(), w.err)

    # 段が多いときは上から下へ並べる
    m = world_values()
    pairs = [(0, 1), (1, 2), (2, 3), (3, 4), (4, 5), (1, 6), (2, 6), (3, 7), (4, 2), (5, 1), (0, 6), (7, 4)]
    most = values([move(1, "create", ["V0"], "hand", "登録")] + [move(i + 2, ["V%d" % a], ["V%d" % b], ("hand", "time", "event")[i % 3], "条件が %d 件そろう" % (a + b)) for i, (a, b) in enumerate(pairs)], 8)
    ok("状態: 8 つの状態・作る行と 12 本でも重ならない", m.build(most) == 0 and not figure(m).problems() and numbers(figure(m)) == set(range(1, 14)), m.err or figure(m).problems()[:5])
    keep(m, "states-many")

    # 値が 9 つ以上あり、始まりから離れた移り変わりだけが変わる
    part = "取込の記録（一部）"
    skip = {"no": 2, "from": ["V0"], "to": ["V1"], "skip": True}
    far = values([move(1, "create", ["V0"], "hand", "登録"), skip, move(3, ["V1"], ["V2"], "event", "進む", change="new")], 3, part)
    ok("状態: 間の状態を省いた矢印で、始まりから離れた移り変わりを描ける", m.build(far) == 0 and "間の状態を省いた" in m.html() and sorted(c for _, c in figure(m, part).lines) == ["mv auto", "mv hand", "mv skip"] and rows_of(m)[1][3] == "間を省いた", m.err)
    for name, ch, at, word in (("省いた矢印も無く、始まりから届かない", lambda d: st(d)["moves"].pop(1) and None, "states[0].nodes[1]", "届かない"), ("省いた矢印を、足した移り変わりにする", lambda d: st(d)["moves"][1].update(change="new"), "states[0].moves[1]", "change と"),
                               ("省いた矢印に種別を書く", lambda d: st(d)["moves"][1].update(by="hand"), "states[0].moves[1].by", "skip"), ("省いたのに、題名に「一部」が無い", lambda d: st(d).update(title="取込の記録"), "states[0].title", "一部")):
        refuse(m, far, "状態: %sなら rc=3" % name, ch, at, word)
    ok("状態: 省いた矢印が無い図に、省いたという凡例は出ない", m.build(values([move(1, "create", ["V0"], "hand", "登録"), move(2, ["V0"], ["V1", "V2"], "hand", "進む")])) == 0 and "間の状態を省いた" not in m.html() and "人の操作で移る" in m.html() and "時刻や出来事で" not in m.html(), m.err)


def t_frames():
    """枠と自動の矢印"""
    m, ABC = world_values(), VALS[:3]
    base = [move(1, "create", ABC, "hand", "担当者が登録"), move(2, ABC, ABC, "hand", "担当者が変更")]
    loan = values(base + [move(3, ["V0"], ["V1"], "time", "期限切れ", when="期限日の翌日 0:00 を過ぎた", then="期限切れの日を残す", change="new"), move(4, ["V0"], "gone", "event", "本人と判明", change="mod"),
                          move(5, ABC, "gone", "hand", "削除"), move(6, ABC, "gone", "event", "備品の廃棄")])
    ok("枠: 描ける", m.build(loan) == 0, m.err)
    keep(m, "frames")
    p = figure(m)
    if not p:
        return
    inside = lambda z: {b[2] for b in p.boxes if z[0][0] < b[0][0] and b[0][2] < z[0][2] and z[0][1] < b[0][1] and b[0][3] < z[0][3]}
    ok("枠: 手で互いに変えられる 3 つの値が、1 つの枠に入る", len(p.zones) == 1 and inside(p.zones[0]) == {"V0", "V1", "V2"} and "手で互いに変えられる" in p.zones[0][1][1] and [t for _, t, _ in p.zones[0][2]] == ["2"], p.zones)
    ok("枠: 「作る」と「消える」の印がある", {b[2] for b in p.boxes if "mk" in b[3].split()} == {"作る", "消える"} and {"作る", "消える"} <= {t for _, t in p.words}, p.boxes)
    ok("枠: 全部の番号が図に出る", numbers(p) == {1, 2, 3, 4, 5, 6}, p.pills)
    ok("枠: 番号の縁の色が、この PR での変更と合う", {t.split(" ")[0]: c.split()[0] for _, t, c in p.pills} == {"1": "q-old", "3": "q-new", "4": "q-mod", "5": "q-old", "6": "q-old"}, p.pills)
    ok("枠: 自動の札には、置ければきっかけの語も出て、手動には出ない", {"3 期限切れ", "4 本人と判明"} <= {t for _, t, _ in p.pills} and {c.split()[-1] for _, t, c in p.pills if " " in t} == {"auto"}, p.pills)
    ok("枠: 重なりが無い", not p.problems(), p.problems()[:5])
    ok("枠: 表が、行ごとに 1 対 1 で並ぶ", rows_of(m) == [
        ["1", "（無い）", "担当者が登録", "手動", "", "どの値でも", "", "前から"], ["2", "どの値でも", "担当者が変更", "手動", "", "どの値でも", "", "前から"],
        ["3", "状態 V0", "期限切れ", "自動（時刻）", "期限日の翌日 0:00 を過ぎた", "状態 V1", "期限切れの日を残す", "新規"], ["4", "状態 V0", "本人と判明", "自動（出来事）", "", "（消える）", "", "変更"],
        ["5", "どの値でも", "削除", "手動", "", "（消える）", "", "前から"], ["6", "どの値でも", "備品の廃棄", "自動（出来事）", "", "（消える）", "", "前から"]], rows_of(m))
    ok("枠: 凡例は、使った線と縁だけ", all(x in m.html() for x in ("時刻や出来事で、自動に移る", "人の操作で移る", "番号の縁が青 = この PR で足した", "番号の縁が橙 = この PR で変えた")) and "二重線の枠 = 終わり" not in m.html() and "間の状態を省いた" not in m.html())
    m.build(values(base + [move(3, ["V0"], ["V1"], "time", "期限切れ")]))
    ok("枠: 前からの行だけなら、縁の色の凡例は出ない", "番号の縁が" not in m.html() and m.html() != "")

    hand = lambda no, a, b, **k: move(no, a, b, "hand", "変える %d" % no, **k)
    auto = lambda no, a, b, **k: move(no, a, b, "time", "期限切れ", **k)
    born = lambda k, n: [hand(i + 1, "create", VALS[:n]) for i in range(k)] + [hand(k + 1, VALS[:n], VALS[:n])]
    one = lambda n: [hand(1, "create", VALS[:n]), hand(2, VALS[:n], VALS[:n])]
    lines = lambda q, kind: [x for x, c in q.lines if kind in c.split()]
    for name, n, moves, autos, zones in (
            ("枠の全部 → 中の 1 つ（値 2 つ）", 2, one(2) + [auto(3, VALS[:2], ["V1"])], 1, 1), ("枠の全部 → 中の 1 つ（値 3 つ）", 3, one(3) + [auto(3, ABC, ["V1"])], 2, 1),
            ("枠の全部 → 中の 1 つ（値 4 つ）", 4, one(4) + [auto(3, VALS[:4], ["V1"])], 1, 1), ("枠の全部 → 同じ全部", 3, one(3) + [auto(3, ABC, ABC)], 3, 1),
            ("枠の中の 1 つ → 枠の全部", 3, one(3) + [auto(3, ["V0"], ABC)], 2, 1),
            ("一方通行", 4, [hand(1, "create", ["V0"]), auto(2, ["V0"], ["V1"]), auto(3, ["V1"], ["V2"]), auto(4, ["V1"], ["V3"]), hand(5, ["V3"], ["V0"]), hand(6, ["V0", "V1"], ["V3"])], 3, 0),
            ("枠の縁に沿う線路しか近くに無い", 3, [hand(1, "create", ["V0"], change="mod"), hand(2, ABC, ABC, change="mod"), hand(3, ["V0"], ["V1"], change="mod"), move(4, ["V0"], ["V2"], "event", "取り込みが済む"), auto(5, ["V0"], ["V2"], change="new"), auto(6, ABC, ["V0"], change="mod")], 4, 1),
            ("始まりが、並びの先頭の値でない", 2, [hand(1, "create", ["V1"]), auto(2, ["V1"], ["V0"])], 1, 0),
            ("枠と一方通行", 5, [hand(1, "create", ["V0"]), auto(2, ["V0"], ["V1"]), hand(3, VALS[1:4], VALS[1:4]), auto(4, ["V1"], ["V2"]), auto(5, VALS[1:4], ["V4"]), auto(6, ["V4"], "gone")], 4, 1),
            ("作る行が 3 本と枠（値 2 つ）", 2, born(3, 2), 0, 1), ("作る行が 3 本と枠（値 3 つ）", 3, born(3, 3), 0, 1), ("作る行が 3 本と枠（値 4 つ）", 4, born(3, 4), 0, 1), ("作る行が 3 本と枠（値 8 つ）", 8, born(3, 8), 0, 1),
            ("作る行が 4 本と枠（値 2 つ）", 2, born(4, 2), 0, 1), ("作る行が 4 本と枠（値 3 つ）", 3, born(4, 3), 0, 1), ("作る行が 4 本と枠（値 4 つ）", 4, born(4, 4), 0, 1), ("作る行が 4 本と枠（値 8 つ）", 8, born(4, 8), 0, 1),
            ("枠 2 つ", 4, [hand(1, "create", VALS[:2]), hand(2, VALS[:2], VALS[:2]), hand(3, VALS[2:4], VALS[2:4]), auto(4, VALS[:2], VALS[2:4]), hand(5, VALS[2:4], VALS[:2])], 1, 2),
            ("枠の無い 3 つの値の全部 → 消える", 3, [hand(1, "create", ["V0"]), auto(2, ["V0"], ["V1"]), auto(3, ["V1"], ["V2"]), auto(4, ABC, "gone")], 3, 0),
            ("値 8 つと 12 行（枠つき）", 8, [hand(1, "create", ["V0"]), hand(2, VALS[1:4], VALS[1:4]), auto(3, ["V0"], ["V1"]), auto(4, ["V1"], ["V2"]), auto(5, VALS[1:4], ["V4"]), hand(6, ["V4"], ["V5"]), auto(7, ["V5"], ["V6"]), hand(8, ["V5"], ["V7"]),
                                               auto(9, ["V6"], "gone"), auto(10, ["V7"], "gone"), hand(11, ["V6"], ["V5"]), hand(12, ["V4"], ["V1"])], 6, 1)):
        rc = m.build(values(moves, n))
        q = figure(m)
        ok("枠: %s — 描けて、番号がそろい、重ならない" % name, rc == 0 and numbers(q) == set(range(1, len(moves) + 1)) and not q.problems() and len(q.zones) == zones and len(rows_of(m)) == len(moves), m.err or (numbers(q), q.problems()[:4], len(q.zones)))
        ok("枠: %s — 自動の線の数" % name, rc == 0 and len(lines(q, "auto")) == autos, q and q.lines)
    m.build(values(one(4) + [auto(3, VALS[:4], ["V1"])], 4))
    ok("枠: 3 つ以上の値から出る行は、「どの値からも」の印から 1 本", marks_of(figure(m)) == {"どの値からも"}, figure(m).boxes)
    m.build(values([hand(1, "create", ["V0"]), auto(2, ["V0"], ["V1"]), auto(3, ["V1"], ["V2"]), auto(4, ["V2"], ["V3"]), auto(5, ABC, "gone")], 4))
    ok("枠: 全部の値でなければ、「3 個の値から」と出る", marks_of(figure(m)) == {"3 個の値から"}, figure(m).boxes)

    # 束ねるのは、同じ 2 点の間で、種別と change が両方同じ行だけ
    two = lambda *more: values(one(3) + list(more))
    for name, more, want in (("種別も change も同じ", [auto(3, ["V0"], ["V1"], change="new"), move(4, ["V0"], ["V1"], "event", "取り消し", change="new")], {"3・4"}), ("手動と自動", [auto(3, ["V0"], ["V1"]), hand(4, ["V0"], ["V1"])], {"3 期限切れ", "4"}),
                             ("新規と変更", [auto(3, ["V0"], ["V1"], change="new"), auto(4, ["V0"], ["V1"], change="mod")], {"3 期限切れ", "4 期限切れ"})):
        rc = m.build(two(*more))
        got = {t for _, t, _ in figure(m).pills if not t.startswith("1")} if rc == 0 else m.err
        ok("枠: %sの行は、%s" % (name, "1 本に束ねる" if len(want) == 1 else "別の線にする"), {x.split(" ")[0] for x in got} == {x.split(" ")[0] for x in want} and not figure(m).problems(), got)
    m.build(values([hand(1, "create", ABC), hand(2, ABC, ABC), hand(3, ABC, ABC, change="new"), hand(4, ABC, ABC, change="new")]))
    ok("枠: まったく同じ値の行は 1 つの枠にまとめ、見出しの番号にも縁の色が付く", [(t, c.split()[0]) for _, t, c in figure(m).zones[0][2]] == [("2", "q-old"), ("3・4", "q-new")], figure(m).zones)
    part = copy.deepcopy(loan)
    part["states"][0]["moves"].append(hand(7, VALS[:2], VALS[:2]))
    ok("枠: 枠だった組も、値を一部だけ分け合う組が足されれば、両向きの線になる", m.build(part) == 0 and not figure(m).zones and numbers(figure(m)) == set(range(1, 8)) and len(lines(figure(m), "both")) == 3 and not figure(m).problems(), m.err or figure(m).problems()[:4])
    ok("枠: 自動の行だけでは枠にならない", m.build(values([hand(1, "create", ABC), auto(2, ABC, ABC)])) == 0 and not figure(m).zones, m.err)

    # 行を黙って落とさない（描く側の誤りで線が消えたときの歯止め）
    code = ("import sys\nsys.dont_write_bytecode = True\nsys.path.insert(0, sys.argv[1])\nimport pr_visual_draw as D\nold = D.move_links\n"
            "def lose(*args):\n    f, a, links = old(*args)\n    links.pop(next(k for k, v in links.items() if v[0]['no'] == 2))\n    return f, a, links\nD.move_links = lose\n"
            "try:\n    D.states({'title': 't', 'nodes': [{'id': i, 'label': i, 'value': i, 'kind': 'same'} for i in 'ab'], 'moves': [{'no': 1, 'from': 'create', 'to': ['a', 'b'], 'by': 'hand', 'trigger': 'x'}, {'no': 2, 'from': ['a'], 'to': ['b'], 'by': 'hand', 'trigger': 'x'}]}, 'states[0]')\n"
            "except D.DrawError as x:\n    print(x.message)\n")
    r = subprocess.run([PY, "-c", code, SCRIPTS], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    ok("枠: 図に出ない行があれば、描かずに止める", r.stdout.decode().startswith("図に出ない行がある"), r.stdout.decode() + r.stderr.decode()[-300:])
    some = code.replace("for i in 'ab']", "for i in 'abc']").replace("'to': ['a', 'b']", "'to': ['a', 'b', 'c']").replace("'from': ['a'], 'to': ['b']", "'from': ['a', 'b'], 'to': ['c']")
    r = subprocess.run([PY, "-c", some, SCRIPTS], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    ok("枠: 番号は残っていて、2 本の線の片方だけが消えても、描かずに止める", some != code and r.stdout.decode().startswith("図に出ない行がある"), r.stdout.decode() + r.stderr.decode()[-300:])

    # 値はコードの語なので、書き手が短くできない。長い値があるときだけ箱が広がる
    wide = World(SERVER_FILES, {"head:src/domain/status.ts": "V0 AWAITING_APPROVAL_X", "base:src/domain/status.ts": "V0"})
    wide.planned("--state-file", "src/domain/status.ts")
    x = values([hand(1, "create", ["V0"]), auto(2, ["V0"], ["V1"])], 2)
    x["states"][0]["nodes"][1]["value"] = "AWAITING_APPROVAL_X"
    size = lambda f: {b[0][2] - b[0][0] for b in f.boxes if "st" in b[3].split()}
    ok("枠: 長い値（大文字の英字で 19 字）でも止まらずに描け、短い値だけの図は狭いまま", wide.build(x) == 0 and size(figure(wide)) == {160} and not figure(wide).problems()
       and m.build(loan) == 0 and size(figure(m)) == {146}, wide.err or size(figure(wide)))

    # 描けないときの案内
    code = ("import sys\nsys.dont_write_bytecode = True\nsys.path.insert(0, sys.argv[1])\nimport pr_visual_draw as D\n"
            "def no(self, edges, where):\n    raise D.DrawError(where, '矢印 %s → %s の通り道が無い。x' % edges[-1][:2])\nD.Frames.draw = no\n"
            "try:\n    D.states({'title': 't', 'nodes': [{'id': i, 'label': i, 'value': i, 'kind': 'same'} for i in 'ab'], 'moves': [{'no': 1, 'from': 'create', 'to': ['a', 'b'], 'by': 'hand', 'trigger': 'x'}, {'no': 2, 'from': ['a', 'b'], 'to': ['a', 'b'], 'by': 'hand', 'trigger': 'x'}]}, 'states[0]')\n"
            "except D.DrawError as x:\n    print(x.message)\n")
    r = subprocess.run([PY, "-c", code, SCRIPTS], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    ok("枠: 描けない線は、作る・枠などの名前で伝える", r.stdout.decode().startswith("矢印 作る → 枠 の通り道が無い。"), r.stdout.decode() + r.stderr.decode()[-300:])
    code = ("import sys\nsys.dont_write_bytecode = True\nsys.path.insert(0, sys.argv[1])\nimport pr_visual_draw as D\nD.MAX_WIDTH = 100\n"
            "try:\n    D.states({'title': 't', 'nodes': [{'id': 'a', 'label': 'a', 'value': 'a', 'kind': 'same'}, {'id': 'b', 'label': 'b', 'value': 'b', 'kind': 'same'}], 'moves': [{'no': 1, 'from': 'create', 'to': ['a', 'b'], 'by': 'hand', 'trigger': 'x'}]}, 'states[0]')\n"
            "except D.DrawError as x:\n    print(x.where, x.message)\n")
    r = subprocess.run([PY, "-c", code, SCRIPTS], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    ok("枠: 描けないときは、値を絞ることを案内する", "states[0]" in r.stdout.decode() and "値を絞り、題名に「一部」と書く" in r.stdout.decode() and "図を分ける" not in r.stdout.decode(), r.stdout.decode() + r.stderr.decode()[-300:])


def marks_of(q):
    """「どの値からも」「どの値へも」などの印の名前"""
    return {b[2] for b in q.boxes if "any" in b[3].split()}


def t_fans():
    """作る行の広がり"""
    m = world_values()
    hand = lambda no, a, b, **k: move(no, a, b, "hand", "変える %d" % no, **k)
    # 「作る」から多くの値へ広がる図。どの置き方でも描けないときだけ、行き先を印にまとめる。
    # 3・4・6・8 はまとめないと決まっている。5・7 は今の置き方で描けないだけなので、描けるようになったら期待値を直してよい
    for n in range(3, 9):
        fan = [hand(1, "create", VALS[:n]), hand(2, ["V0"], ["V1"])]
        for rows in (fan, fan + [hand(3, "create", VALS[:n], change="new")]):
            rc, q = m.build(values(rows, n)), figure(m)
            ok("広がり: 作る %d 行が %d 個の値へ広がっても描ける" % (len(rows) - 1, n), rc == 0 and numbers(q) == set(range(1, len(rows) + 1)) and not q.problems() and marks_of(q) <= {"どの値へも"}, m.err or (numbers(q), marks_of(q), q.problems()[:4]))
            if rows is fan:
                ok("広がり: %d 個の値へ広がる 1 行は、%s" % (n, "「どの値へも」の印に入れる" if n in (5, 7) else "印にまとめず、値ごとに線を引く"), rc == 0 and marks_of(q) == ({"どの値へも"} if n in (5, 7) else set()), m.err or marks_of(q))
                keep(m, "fan-%d" % n) if n not in (5, 7) else None
    code = ("import sys, re\nsys.dont_write_bytecode = True\nsys.path.insert(0, sys.argv[1])\nimport pr_visual_draw as D\nold = D.draw_moves\n"
            "def only_gathered(d, where, wide, fold, gap, gather=False):\n    if not gather:\n        raise D.DrawError(where, 'x')\n    return old(d, where, wide, fold, gap, gather)\nD.draw_moves = only_gathered\n"
            "V = 'abcdefgh'\n"
            "def show(*rows):\n    moves = [dict({'no': i + 1, 'from': 'create', 'to': list(to), 'by': 'hand', 'trigger': 'x'}, **({'change': c} if c else {})) for i, (to, c) in enumerate(rows)] + [{'no': 9, 'from': ['a'], 'to': ['b'], 'by': 'hand', 'trigger': 'x'}]\n"
            "    h = D.states({'title': 't', 'nodes': [{'id': i, 'label': i, 'value': i, 'kind': 'same'} for i in V], 'moves': moves}, 'states[0]')\n"
            "    print(re.findall(r'class=\"mk any\"><title>(.*?)</title>', h), h.count('<path class=\"mv '))\n"
            "show(('abcde', ''))\nshow(('abcde', ''), ('edcba', 'new'))\nshow(('abcde', ''), ('defgh', ''))\nshow(('abcde', ''), ('abcde', 'new'), ('abcde', 'mod'), ('defgh', ''))\n")
    r = subprocess.run([PY, "-c", code, SCRIPTS], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    ok("広がり: 印は行き先の組ごとに 1 つ。同じ組へは change ごとに別の線で入り、別の組は件数が同じでも別の印", r.stdout.decode().split("\n")[:4] == ["['5 個の値へ'] 2", "['5 個の値へ'] 3", "['5 個の値へ', '5 個の値へ'] 3", "['5 個の値へ', '5 個の値へ'] 5"], r.stdout.decode() + r.stderr.decode()[-300:])


def t_swaps():
    """両向きの線"""
    m = world_values()
    hand = lambda no, a, b, **k: move(no, a, b, "hand", "変える %d" % no, **k)
    auto = lambda no, a, b, **k: move(no, a, b, "time", "期限切れ", **k)
    lines = lambda q, kind: [x for x, c in q.lines if kind in c.split()]
    # 値を一部だけ分け合う組は、枠を重ねられないので、値の対ごとの両向きの線にする
    swap = lambda no, *v, **k: hand(no, ["V%d" % i for i in v], ["V%d" % i for i in v], **k)
    for name, n, rows, both, zones in (
            ("2 つと 2 つが 1 つを分け合う", 3, [swap(2, 0, 1), swap(3, 2, 1)], 2, 0), ("3 つの組が、2 つの組を含む", 3, [swap(2, 0, 1, 2), swap(3, 0, 1, change="new")], 4, 0),
            ("3 つと 3 つが 2 つを分け合う", 4, [swap(2, 0, 1, 2), swap(3, 1, 2, 3)], 5, 0), ("重なる組と、重ならない枠", 5, [swap(2, 0, 1), swap(3, 1, 2), swap(4, 3, 4), auto(5, ["V2"], ["V3"])], 2, 1)):
        rc, q = m.build(values([hand(1, "create", ["V0"])] + rows, n)), figure(m)
        ok("両向き: %s — 両向きの線で描け、重ならない" % name, rc == 0 and len(lines(q, "both")) == both == m.html().count('marker-start="url(#sb)"') and len(q.zones) == zones and numbers(q) == set(range(1, len(rows) + 2)) and not q.problems(), m.err or (q.lines, len(q.zones), numbers(q), q.problems()[:4]))
        ok("両向き: %s — 凡例は、使った形だけ" % name, "両向きの矢印 = 手で互いに変えられる" in m.html() and ("枠 = 手で互いに変えられる値" in m.html()) == bool(zones), m.err)
    ok("両向き: 同じ対の両向きの線は、change が同じ行だけ 1 本に束ねる", m.build(values([hand(1, "create", ["V0"]), swap(2, 0, 1, 2), swap(3, 0, 1), swap(4, 0, 1, change="new")])) == 0 and sorted(t for _, t, _ in figure(m).pills) == ["1", "2", "2", "2・3", "4"], m.err or figure(m).pills)
    # 描けない組み合わせ。前の行は、作る行を印にまとめて試し直しても描けない。後の行は、1 つの箱から 13 本出る（出入り口は 12）
    refuse(m, values([hand(1, "create", VALS[:5]), swap(2, *range(5)), swap(3, 0, 1)], 5), "両向き: 印にまとめても描けなければ、値を絞るよう案内して rc=3", lambda d: None, "states[0]", "値を絞り、題名に「一部」と書く")
    code = ("import sys\nsys.dont_write_bytecode = True\nsys.path.insert(0, sys.argv[1])\nimport pr_visual_draw as D\n"
            "def stop(d, where, *how):\n    raise D.DrawError(where, '矢印 '.join(['', D.CREATE + '、', D.GONE + '、', '\\nframe1、', '\\nany12、', D.INTO + '1 が引けない']))\nD.draw_moves = stop\n"
            "try:\n    D.states({'title': 't', 'nodes': [{'id': i, 'label': i, 'value': i, 'kind': 'same'} for i in 'abc'], 'moves': [{'no': 1, 'from': 'create', 'to': ['a', 'b', 'c'], 'by': 'hand', 'trigger': 'x'}]}, 'states[0]')\n"
            "except D.DrawError as x:\n    print(x.message)\n")
    r = subprocess.run([PY, "-c", code, SCRIPTS], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    ok("両向き: 描けないときの案内は、図の中だけの印を読める名前に直す", r.stdout.decode().startswith("矢印 作る、矢印 消える、矢印 枠、矢印 印、矢印 印 が引けない。"), r.stdout.decode() + r.stderr.decode()[-300:])
    refuse(m, values([hand(1, "create", ["V0"]), swap(2, *range(8)), swap(3, *range(7), change="new")], 8), "両向き: 1 つの箱の出入り口より線が多ければ、rc=3", lambda d: None, "states[0]", "1 つの箱に集まる線が多すぎる")


TABLE = """
| 番号 | どこから | きっかけ | 種別 | 条件 | どこへ | その後に起きること | この PR | 根拠 |
|---|---|---|---|---|---|---|---|---|
"""


def plan_rows(*rows):
    """計画の表。rows = (番号, 種別)"""
    return TABLE + "".join("| %s | V0 | a \\| b | %s | | V1 | | 新規 | x |\n" % r for r in rows) + "\n"


def t_transitions():
    """計画の表"""
    m = world_values()
    d = values([move(1, "create", ["V0"], "hand", "登録"), move(2, ["V0"], ["V1"], "time", "期限切れ"), move(3, ["V1"], ["V0"], "event", "取り消し")], 2)
    P = lambda name, text: open(m.p(name), "w", encoding="utf-8").write(text) and m.p(name)
    files = "# 計画\n\nsrc/domain/status.ts\n\n"

    def told(*plans, **kw):
        """計画を facts に渡し、pick の計画の表と比べた結果"""
        args = [x for i, t in enumerate(plans) for x in ("--plan", P("plan%d.md" % i, t))]
        rc = m.facts("--state-file", "src/domain/status.ts", *args)
        x = copy.deepcopy(kw.get("data", d))
        x["states"][0]["plan_table"] = {"plan": kw.get("pick", 0), "title": kw.get("title", "貸出の可否")}
        return rc, m.build(x), [l for l in m.err.split("\n") if "計画の表" in l]
    good = files + "## 状態の移り変わり\n\n### 貸出の可否\n" + plan_rows((1, "手動"), (2, "自動（時刻）"), (3, "自動（出来事）"))
    rc, built, said = told(good)
    facts = json.load(open(m.p("facts.json"), encoding="utf-8"))
    ok("計画の表: facts が、番号と種別だけを写す", facts["plans"][0].get("transitions") == [{"title": "貸出の可否", "rows": [{"no": 1, "by": "手動"}, {"no": 2, "by": "自動（時刻）"}, {"no": 3, "by": "自動（出来事）"}], "unread": 0}], facts["plans"])
    ok("計画の表: 図と合えば、何も言わない", (rc, built, said) == (0, 0, []), (rc, built, m.err))
    for name, text, want in (
            ("計画だけにある番号", good.replace("| 3 |", "| 3 |").rstrip("\n") + "\n| 4 | V1 | x | 手動 | | V0 | | 新規 | x |\n", "図に無い番号: 4"),
            ("図だけにある番号", files + "## 状態の移り変わり\n\n### 貸出の可否\n" + plan_rows((1, "手動"), (2, "自動（時刻）")), "計画に無い番号: 3"),
            ("種別の違う番号", good.replace("自動（時刻）", "手動"), "種別が違う番号: 2")):
        rc, built, said = told(text)
        ok("計画の表: %sを、止めずに伝える" % name, (rc, built) == (0, 0) and len(said) == 1 and want in said[0] and "states[0]" in said[0], (rc, built, m.err))
    skip = copy.deepcopy(d)
    skip["states"][0].update(title="貸出の可否（一部）")
    skip["states"][0]["moves"][1:] = [{"no": 9, "from": ["V0"], "to": ["V1"], "skip": True}]
    rc, built, said = told(good, data=skip)
    ok("計画の表: 「一部」の図では、図に無い番号は件数だけにし、省いた行は比べない", (rc, built) == (0, 0) and len(said) == 1 and "図に無い行: 2 件" in said[0] and "9" not in said[0], m.err)
    other = good.replace("自動（時刻）", "手動").replace("| 3 |", "| 8 |")
    ok("計画の表: 同じ見出しが 2 つの計画にあっても、選んだ計画とだけ比べる", told(other, good, pick=1)[1:] == (0, []) and len(told(other, good, pick=0)[2]) == 3, m.err)
    fenced = files + "```\n## 状態の移り変わり\n### 貸出の可否\n" + plan_rows((7, "手動")) + "```\n\n### 貸出の可否\n" + plan_rows((8, "手動")) + good[len(files):] + "## 次の節\n\n### 貸出の可否\n" + plan_rows((9, "手動"))
    ok("計画の表: コードの囲みの中と、節の外は読まない", told(fenced)[1:] == (0, []), m.err)
    odd = good.replace("| 3 | V0", "| 3a | V0").replace("### 貸出の可否\n", "### 貸出の可否\n\n| 呼び名 | 値 |\n|---|---|\n| 5 | x |\n")
    rc, built, said = told(odd)
    ok("計画の表: 値の一覧の表は数えず、番号を読めない行は件数を伝え、番号が計画に無いとは言わない", (rc, built) == (0, 0) and len(said) == 1 and "番号を読めない行: 1 件" in said[0], m.err)
    twice = good.rstrip("\n") + "\n| 3 | V1 | x | 手動 | | V0 | | 新規 | x |\n"
    rc, built, said = told(twice)
    ok("計画の表: 同じ番号が 2 つあれば伝え、種別は比べない", (rc, built) == (0, 0) and len(said) == 1 and "同じ番号が 2 つ以上ある: 3" in said[0], m.err)
    open_end = files + "## 状態の移り変わり\n\n### 貸出の可否\n\n| 番号 | 種別\n|:---:|---\n| 1 | 手動\n| 2 | 自動（時刻）\n| 3 | 自動（出来事）\n"
    ok("計画の表: 行末の | が無くても、最後の列まで読む", told(open_end) == (0, 0, []), m.err)
    for name, plans, kw, where, word in (
            ("計画に無い見出し", (good,), {"title": "別の表"}, "states[0].plan_table.title", "無い"), ("渡していない計画", (good,), {"pick": 1}, "states[0].plan_table.plan", "無い"),
            ("同じ見出しが 1 つの計画に 2 つ", (good + good[len(files) + len("## 状態の移り変わり\n\n"):],), {}, "states[0].plan_table.title", "2 つ")):
        rc, built, _ = told(*plans, **kw)
        ok("計画の表: %sは rc=3" % name, rc == 0 and built == 3 and where in m.err and word in m.err, (rc, built, m.err))
    told(good)
    for name, ch in (("無い", lambda p: p.pop("transitions")), ("形が違う", lambda p: p.update(transitions=[{"title": "x"}])), ("前の版（読めない行の数が無い）", lambda p: p["transitions"][0].pop("unread"))):
        f = json.load(open(m.p("facts.json"), encoding="utf-8"))
        ch(f["plans"][0])
        old = open(m.p("facts.json"), encoding="utf-8").read()
        open(m.p("facts.json"), "w", encoding="utf-8").write(json.dumps(f))
        ok("計画の表: facts の transitions が%sなら rc=4" % name, m.build(d) == 4 and "facts からやり直す" in m.err, m.err)
        open(m.p("facts.json"), "w", encoding="utf-8").write(old)
    # 正典の見本が、そのまま読めるか
    canon = read(CANON)
    block = (re.findall(r"````markdown\n(.*?)````", canon, re.S) or [""])[0]
    m.facts("--plan", P("plan0.md", files + block), "--state-file", "src/domain/status.ts")
    got = json.load(open(m.p("facts.json"), encoding="utf-8"))["plans"][0]["transitions"]
    ok("計画の表: 正典の見本の番号と種別が読める", len(got) == 1 and len(got[0]["rows"]) >= 4 and {r["by"] for r in got[0]["rows"]} == {"手動", "自動（時刻）", "自動（出来事）"}, got)


def t_front():
    """画面"""
    w, d = world(front())
    ok("画面: 表示と操作の 2 枚が描ける", w.build(d) == 0 and "名前が切れた" not in w.err, w.err)
    keep(w, "front")
    h = w.html()
    ps = {p.name: p for p in pics(h)}
    if len(ps) != 3:
        return ok("画面: 流れと合わせて 3 枚ある", False, list(ps))
    show, act = ps["注文の一覧に在庫を出す"], ps["絞り込みと在庫の取得"]
    part = h.split("<h2>モジュールのつながり</h2>")[1]
    ok("画面: 2 枚とも開いていて、「表示: 」「操作: 」と見出しが付く", part.index("<h3>表示: 注文の一覧に在庫を出す</h3>") < part.index("<h3>操作: 絞り込みと在庫の取得</h3>") and "<details>" not in part and "<summary>注文の" not in part)
    count = lambda p: {b[2]: int(m.group(1)) for b in p.boxes for m in [re.search(r"(\d+) ファイル", b[4][-1])] if m}
    ok("画面: 画面のディレクトリの変換はページの箱、hook は操作の図の箱に入る", count(show) == {"注文の一覧のルート": 1, "注文の一覧のページ": 2, "注文の表": 1, "在庫の札": 1, "札": 1}, count(show))
    ok("画面: 機能のディレクトリの変換は hook の箱に入り、部品と API は入らない", count(act) == {"絞り込みの条件": 1, "注文の取得": 2, "在庫の取得": 1, "注文の API": 1, "在庫の API": 1, "通信の共通部分": 1}, count(act))
    ok("画面: 2 枚に入った数と、入れていない数の合計が、差分の件数と合う", "図に入っているファイル: 13 / 14" in w.err and "図に入れていないファイル 1 件" in h and "web/tests/orders.test.ts" in h.split("図に入れていないファイル")[1], w.err)
    ok("画面: 層が決めた順に並ぶ", [[x[1] for x in sorted(p.heads, key=lambda x: x[0][1])] for p in (show, act)] == [["ルート", "ページ", "ドメイン側のコンポーネント", "共通コンポーネント"], ["操作", "hook", "API アクセス"]], [p.heads for p in (show, act)])
    ops = {b[2]: (b[0], b[3], b[4]) for b in act.boxes if "act" in b[3].split()}
    ok("画面: 操作の箱に、利用者の操作であることと、場所の箱の名前が出る", {k: v[2][-2:] for k, v in ops.items()} == {"条件で絞り込む": ["場所: 注文の一覧のページ", "利用者の操作"], "在庫を確かめる": ["場所: 在庫の札", "利用者の操作"]}, ops)
    frame = {f[1]: f[0] for f in act.frames}
    ok("画面: 操作の箱は、場所の箱と同じ領域の列に入る", len(ops) == 2 and all(frame[f][0] <= ops[k][0][0] and ops[k][0][2] <= frame[f][2] for k, f in (("条件で絞り込む", "注文"), ("在庫を確かめる", "在庫"))), (ops, frame))
    round_ = {has(g, "act"): float(g[1].get("rx")) for s in svgs(h) if s.get("aria-label") == act.name for g in s if g.tag == "g" and has(g, "n")}
    ok("画面: 操作の箱は、色と角の丸さで見分けられる", round_[True] > 2 * round_[False] and ".act{--c:var(--auto)}" in h, round_)
    leg = [x for x in re.findall(r'<span>色 = (.*?)</span>', h)]
    ok("画面: 凡例の「利用者の操作」は、使った図にだけ出る", ["利用者の操作" in x for x in leg] == [False, True], leg)
    ok("画面: 重なりが無い", not show.problems() + act.problems(), (show.problems() + act.problems())[:5])
    ok("画面: 別の機能の hook へ向かう操作は、またぐ結合として表に出る", ["注文 → 在庫|条件で絞り込む → 在庫の取得" in "|".join(r[2]).replace("||", "|") or "絞った注文の在庫を取り直す" in r[2][3] for r in table(h)].count(True) == 1 and len(table(h)) == 5, table(h))

    V, A = 0, 1
    n = lambda x, i, v=A: node(x, i, v)
    for name, ch, where, word in (
            ("操作の図が先", lambda x: x["views"].reverse(), "views", "show・act の順"), ("表示の図が 2 枚", lambda x: x["views"][1].update(side="show"), "views", "show・act の順"),
            ("side のある図が 3 枚目", lambda x: x["views"].insert(0, x["views"].pop()) or x["views"][0].pop("side") and None, "views", "show・act の順"),
            ("図の無い side の層", lambda x: x["views"].pop() and x["omitted"].update(act="x"), "layers[4].side", "その side の図"),
            ("片方しか無いのに理由が無い", lambda x: x.update(views=x["views"][:1], layers=x["layers"][:4]), "omitted.act", "理由"), ("両方あるのに理由がある", lambda x: x["omitted"].update(show="x"), "omitted.show", "ある"),
            ("表示の図に操作の層の箱", lambda x: x["views"][0]["nodes"].append({"id": "z", "layer": "hk", "label": "x", "kind": "ext", "domain": "order"}), "views[0].nodes[5].layer", "side"),
            ("表示の図に操作の箱", lambda x: n(x, "g1", V).update(kind="act") or n(x, "g1", V).pop("paths") and None, "views[0].nodes[1].kind", "操作の図"),
            ("操作の図に操作の箱が無い", lambda x: x["views"][1].update(nodes=x["views"][1]["nodes"][2:], edges=[e for e in x["views"][1]["edges"] if e["from"] not in ("o1", "o2")]) or x["layers"].pop(4) and None, "views[1].nodes", "1 個以上"),
            ("操作の箱に paths", lambda x: n(x, "o1").update(paths=["web/screens/orders/"]), "views[1].nodes[0].paths", "書けない"), ("操作の箱に place が無い", lambda x: n(x, "o1").pop("place"), "views[1].nodes[0].place", "無い"),
            ("表示の図に無い place", lambda x: n(x, "o1").update(place="h1"), "views[1].nodes[0].place", "表示の図"), ("place のある箱に domain", lambda x: n(x, "o1").update(domain="order"), "views[1].nodes[0].domain", "place"),
            ("操作でない箱に place", lambda x: n(x, "h1").update(place="g1"), "views[1].nodes[3].place", "act の箱"),
            ("別の side のファイルしか無い箱", lambda x: x["views"][0]["nodes"].append({"id": "z", "layer": "pg", "label": "x", "kind": "new", "paths": ["web/screens/orders/useOrdersFilter.ts"]}), "views[0].nodes[5].paths", "残らない"),
            ("操作の at が、場所の箱のファイルでない", lambda x: edge(x, "o1", "h2", 1).update(at=["web/features/orders/useOrders.ts"]), "views[1].edges[5].at[0]", "操作する場所"),
            ("同じ詳しさで 2 つの層に当たるファイル", lambda x: x["layers"][2]["paths"].append("web/features/*/api/"), "views[", "2 つの層")):
        refuse(w, d, "画面: %sは rc=3" % name, ch, where, word)
    refuse(w, dict(server(), flow=flow_small(), omitted={"fail": "x"}, states=[], sequences=[]), "画面: 流れの図では act を使えない", lambda x: x["flow"]["nodes"][1].update(kind="act"), "flow.nodes[1].kind", "使えない語")
    s, sd = world(eight())
    refuse(s, sd, "画面: side の無い図では act を使えない", lambda x: node(x, "u3").update(kind="act"), "views[0].nodes[10].kind", "操作の図")
    refuse(s, sd, "画面: side を使わない図では、omitted.show を書けない", lambda x: x["omitted"].update(show="x"), "omitted.show", "side")

    # 場所がこの PR で変わっていない（差分の外の箱）なら、操作から出る結合は前からのもの
    old = copy.deepcopy(d)
    old["views"][0]["nodes"].append({"id": "g9", "layer": "pg", "domain": "order", "label": "注文の詳細", "kind": "ext"})
    n(old, "o1")["place"] = "g9"
    refuse(w, old, "画面: 差分の外の場所からの結合に change を付けたら、前からの結合だと伝える", lambda x: None, "views[1].edges[5].at[0]", "change を書かない")
    [edge(old, "o1", "h2", 1).pop(k) for k in ("change", "at")]
    ok("画面: 差分の外の場所からの結合は、change なしで描ける", w.build(old) == 0, w.err)

    # 場所の箱が新設なら、そこから出る結合も、この PR で新しくできたもの
    ruled = copy.deepcopy(d)
    ruled["domain_rule"] = {"basis": "web/AGENTS.md", "forbids": ["internal"]}
    stock = ["web/features/stock/parts/StockBadge.tsx"]
    link = lambda x, src, **k: x["views"][1]["edges"].append(dict({"from": src, "to": "h1" if src == "o2" else "h2", "label": "中を直接読む", "via": "internal"}, **k))
    refuse(w, ruled, "画面: 新設の場所からの結合に change が無ければ rc=3（「前から」に数えない）", lambda x: link(x, "o2"), "views[1].edges[8].change", "new にする")
    refuse(w, ruled, "画面: 新設の場所からの結合は mod にもできない", lambda x: link(x, "o2", change="mod", at=stock), "views[1].edges[8].change", "new にする")
    new = copy.deepcopy(ruled)
    link(new, "o2", change="new", at=stock)
    ok("画面: 新設の場所からの結合は、new なら描けて「新規」に数える", w.build(new) == 0 and "規約の外: 新規 1・変更 0・前から 0" in w.err, w.err)
    link(ruled, "o1")
    ok("画面: 前からある場所からの結合は、change なしで「前から」に数える", w.build(ruled) == 0 and "規約の外: 新規 0・変更 0・前から 1" in w.err, w.err)

    # 領域が 5 つだと箱が狭い。例外の番号は箱の札にしか出ないので、切らずに残す
    five, five_files = front()
    five["domain_rule"] = {"basis": "web/AGENTS.md", "forbids": ["internal"]}
    edges = five["views"][1]["edges"]
    edge(five, "o1", "h2", 1).update(via="internal", allowed="移行が終わるまで許す")
    for i in range(2):
        five["domains"].insert(2, {"id": "x%d" % i, "name": "機能 %d" % i, "paths": ["web/x%d/" % i]})
        five["views"][1]["nodes"] += [{"id": "e%d%s" % (i, k), "layer": k, "label": "ほかの機能 %d" % i, "kind": "ext", "domain": "x%d" % i} for k in ("hk", "ap")]
        edges.insert(6, {"from": "o1", "to": "e%dhk" % i, "label": "読む", "via": "internal", "allowed": "移行が終わるまで許す"})
    edges.insert(6, {"from": "o1", "to": "e0ap", "label": "読む", "via": "internal", "allowed": "移行が終わるまで許す"})
    v, five = world((five, five_files))
    said = lambda: [t for p in pics(v.html()) for b in p.boxes if b[2] == "条件で絞り込む" for t in b[4] if "例外" in t]
    ok("画面: 領域が 5 つでも、操作の箱の札で例外の番号が全部読める", v.build(five) == 0 and said() == ["例外 1〜4"], v.err or said())
    code = ("import sys, itertools\nsys.dont_write_bytecode = True\nsys.path.insert(0, sys.argv[1])\nimport pr_visual_draw as D\n"
            "bad = [c for n in range(1, 11) for c in itertools.combinations(range(1, 11), n) if D.units(D.exceptions(c, 117, 10.5)) * 10.5 > 117]\n"
            "print(len(bad), D.exceptions((1, 3, 5, 7, 9, 10), 117, 10.5), D.exceptions((1, 3), 117, 10.5))\n")
    r = subprocess.run([PY, "-c", code, SCRIPTS], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    ok("画面: 1〜10 のどの番号の組でも、領域が 5 つの箱の幅に入る（入る間は・で区切る）", r.stdout.decode().strip() == "0 例外 1,3,5,7,9,10 例外 1・3", r.stdout.decode() + r.stderr.decode()[-300:])

    # 片方の図だけの PR
    only = copy.deepcopy(d)
    only.update(views=only["views"][1:], layers=only["layers"][4:])
    only["omitted"]["show"] = "画面の部品は変わらない"
    for x in ("o1", "o2"):
        n(only, x, 0).pop("place")
        n(only, x, 0)["domain"] = "order"
    n(only, "h0", 0)["paths"] = ["web/screens/orders/use*"]
    [edge(only, "o1", "h2").pop(k) for k in ("change", "at")]
    only["views"][0]["edges"].remove(edge(only, "o2", "h2"))
    ok("画面: hook や API だけを変えた PR は、操作の図だけを、理由つきで出す", w.build(only) == 0 and "図にしなかったもの show: 画面の部品は変わらない" in w.err and "<h3>操作: " in w.html() and "<h3>表示: " not in w.html() and "場所: " not in w.html(), w.err)
    refuse(w, only, "画面: 表示の図が無いのに place があれば rc=3", lambda x: n(x, "o1", 0).update(place="g1"), "views[0].nodes[0].place", "表示の図が無い")
    refuse(w, only, "画面: 表示の図が無い操作の箱には domain が要る", lambda x: n(x, "o1", 0).pop("domain"), "views[0].nodes[0].domain", "無い")

    # サーバーの箱が 3 枚目だけにある PR
    m, md = world((d, W_FILES + [entry("server/api/orders.ts"), entry("server/api/stock.ts", "added")]))
    md = copy.deepcopy(md)
    md["layers"].append({"id": "sv", "name": "サーバーの API 層", "paths": ["server/api/"]})
    md["domains"][0]["paths"].append("server/api/orders.ts")
    md["domains"][1]["paths"].append("server/api/stock.ts")
    md["views"].append({"title": "サーバー", "nodes": [{"id": "s1", "layer": "sv", "label": "注文を返す", "kind": "mod", "paths": ["server/api/orders.ts"]}, {"id": "s2", "layer": "sv", "label": "在庫を返す", "kind": "new", "paths": ["server/api/stock.ts"]},
                                                     {"id": "s0", "layer": "ap", "label": "注文の API", "kind": "mod", "paths": ["web/features/orders/api/"]}], "edges": [{"from": "s0", "to": "s1", "label": "HTTP で呼ぶ"}]})
    ok("画面: 3 枚目だけにあるサーバーの箱も、2 枚に出たファイルも、1 回ずつ数える", m.build(md) == 0 and "図に入っているファイル: 15 / 16" in m.err and "図に入れていないファイル 1 件" in m.html(), m.err)
    ok("画面: 3 枚目からは畳む", m.html().split("<h2>モジュールのつながり</h2>")[-1].count("<details><summary>サーバー</summary>") == 1 and m.html().count("<h3>表示: ") == 1)

    # 領域が 6 つの画面は、入らない領域を 3 枚目に分ける
    names = ["会員", "返品", "請求"]
    more = [entry("web/features/x%d/parts/P.tsx" % i) for i in range(3)]
    s, sd = world((d, W_FILES + more))
    sd = copy.deepcopy(sd)
    sd["domains"][2:2] = [{"id": "x%d" % i, "name": t, "paths": ["web/features/x%d/" % i]} for i, t in enumerate(names)]
    boxes = [{"id": "q%d" % i, "layer": "pt", "label": "札 %d" % i, "kind": "mod", "paths": ["web/features/x%d/parts/" % i]} for i in range(3)]
    six = copy.deepcopy(sd)
    six["views"][0]["nodes"] += boxes
    refuse(s, six, "画面: 1 枚に領域 6 つは rc=3", lambda x: None, "views[0].nodes", "領域は 5 つまで")
    sd["views"].append({"title": "ほかの機能", "nodes": boxes, "edges": []})
    ok("画面: 入らない領域は、side の無い 3 枚目に分けて描ける", s.build(sd) == 0 and "図に入っているファイル: 16 / 17" in s.err, s.err)
    # 領域を分けない画面の repo
    flat = copy.deepcopy(d)
    for k in ("domains", "domain_basis"):
        flat.pop(k)
    for v in flat["views"]:
        v["edges"] = [{k: e[k] for k in ("from", "to", "label")} for e in v["edges"]]
    ok("画面: 領域を分けない repo でも、2 枚と操作の箱が描ける", w.build(flat) == 0 and w.html().count("場所: 注文の一覧の") == 1 and not sum((p.problems() for p in pics(w.html())), []), w.err or sum((p.problems() for p in pics(w.html())), [])[:4])


def t_globs():
    """指定の当て方"""
    # 1 つの箱に 1 つの指定を持たせ、箱のファイル数で、どの指定に入ったかを見る
    def owned(files, specs):
        w = World([entry(f) for f in files])
        w.planned()
        d, _ = screen()
        top = sorted({f.split("/")[0] + "/" for f in files})
        d["layers"] = [{"id": "a", "name": "全部", "paths": top}]
        d["views"] = [{"title": "全体", "nodes": [{"id": "n%d" % i, "layer": "a", "label": "箱 %d" % i, "kind": "mod", "paths": [p]} for i, p in enumerate(specs)] + [{"id": "z", "layer": "a", "label": "相手", "kind": "ext"}], "edges": []}]
        rc = w.build(d)
        return rc, [int(re.search(r"(\d+) ファイル", b[4][-1]).group(1)) for p in pics(w.html()) if p.name == "全体" for b in p.boxes if "ファイル" in b[4][-1]], w.err
    for name, files, specs, want in (
            ("** は 0 区切りにも 2 区切りにも当たる", ["s/useA.ts", "s/x/y/useB.ts", "s/x/other.ts"], ["s/**/use*"], [2]),
            ("** の後のディレクトリの指定は、その下の全部に当たる", ["s/a/parts/x.ts", "s/parts/y/z.ts", "s/a/z.ts"], ["s/**/parts/"], [2]),
            ("区切りの一部の * は、区切りをまたがない", ["s/index.tsx", "s/index.d/x.ts", "s/sub/index.ts"], ["s/index.*"], [1]),
            ("角括弧はただの文字", ["s/[id]/page.ts", "s/i/page.ts", "s/d/page.ts"], ["s/[id]/"], [1]),
            ("角括弧と * を並べても、ただの文字", ["s/[id].ts", "s/[id]x.ts", "s/i.ts"], ["s/[id]*"], [2]),
            ("点は、どの字でもよい印ではない", ["s/aXts", "s/a.ts"], ["s/a.*"], [1]),
            ("完全一致は、** の指定より先", ["s/x/useA.ts", "s/x/useB.ts"], ["s/**/use*", "s/x/useA.ts"], [1, 1]),
            ("名前の指定は、深いディレクトリの指定より先", ["s/a/b/c/useA.ts", "s/a/b/c/x.ts"], ["s/**/use*", "s/a/b/c/"], [1, 1]),
            ("深さが同じなら、文字だけの区切りが多い方", ["s/a/x/f.ts", "s/b/x/f.ts"], ["s/*/x/", "s/a/x/"], [1, 1]),
            ("深さに ** は数えない", ["s/a/x/f.ts", "s/q/w/x/f.ts"], ["s/**/x/", "s/a/x/"], [1, 1]),
            ("** を足しても、深い指定にはならない", ["s/a/x/f.ts", "s/q/x/f.ts"], ["s/**/x/", "s/a/"], [1, 1]),
            ("文字だけの区切りの数も同じなら、* の少ない方", ["s/useAForm.ts", "s/useB.ts"], ["s/use*", "s/use*Form*"], [1, 1])):
        rc, got, err = owned(files, specs)
        if name.endswith("* の少ない方"):  # 2 つ目は * が多いので、両方が 1 つ目に入り、2 つ目は空で止まる
            ok("指定: %s" % name, rc == 3 and "views[0].nodes[1].paths" in err and "残らない" in err, (rc, got, err))
        else:
            ok("指定: %s" % name, rc == 0 and got == want, (rc, got, err))
    rc, _, err = owned(["s/a/x/f.ts"], ["s/*/x/", "s/a/*/"])
    ok("指定: 同じ詳しさで 2 つに当たれば、止める", rc == 3 and "同じ詳しさで 2 つの箱" in err, (rc, err))
    # 見た目が同じで、文字の形だけが違う名前
    rc, _, err = owned(["s/\u304b\u3099.ts"], ["s/\u304c.ts"])
    ok("指定: 濁点の持ち方だけが違うファイル名は、写し直すよう案内する", rc == 3 and "facts のファイル名をそのまま写す" in err, (rc, err))
    rc, _, err = owned(["s/\u304b\u3099.ts"], ["s/\u304e.ts"])
    ok("指定: 別の名前なら、その案内は出ない", rc == 3 and "当たるファイルが無い" in err and "そのまま写す" not in err, (rc, err))
    # * の多い指定。照合の時間を、別のプロセスで区切って測る（固まってもテストが止まらない）
    code = ("import sys, time\nsys.dont_write_bytecode = True\nsys.path.insert(0, sys.argv[1])\nimport pr_visual as V\nt = time.time()\n"
            "got = [V.matches('**/*a*a*a/' * 3, 'a' * 40 + '/' + '/'.join(['a' * 30] * 12) + '/b'), V.matches('*a' * 20 + 'b', 'a' * 200)]\nprint(got, time.time() - t < 1)\n")
    try:
        out = subprocess.run([PY, "-c", code, SCRIPTS], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10).stdout.decode().strip()
    except subprocess.TimeoutExpired:
        out = "10 秒で終わらない"
    ok("指定: * の多い指定でも、照合がすぐ終わる", out == "[True, False] True", out)
    # 意味は、正規表現で書いた決まりと同じ
    code = r"""
import random, re, sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import pr_visual as V
def rule(spec):
    out = "".join("(?:[^/]+/)*" if p == "**" else ("[^/]+" if p == "*" else "[^/]*".join(re.escape(x) for x in p.split("*"))) + "/" for p in spec.rstrip("/").split("/"))
    return re.compile((out + ".+" if spec.endswith("/") else out[:-1]) + r"\Z", re.S)
r, hit, diff = random.Random(11), 0, []
word = lambda s, a, b: "".join(r.choice(s) for _ in range(r.randint(a, b)))
for _ in range(20000):
    name = "/".join(word("ab.[", 1, 4) for _ in range(r.randint(1, 5)))
    parts = [r.choice(["**", "*", word("ab*", 1, 5), word("ab.[*", 1, 4)]) for _ in range(r.randint(1, 4))]
    end = r.choice(["", "/"])
    if parts[-1] == "**" and not end:
        parts[-1] = "*"
    spec = "/".join(parts) + end
    want = rule(spec).match(name) is not None
    hit += want
    if V.matches(spec, name) != want:
        diff.append((spec, name, want))
print(hit, len(diff), diff[:2])
"""
    r = subprocess.run([PY, "-c", code, SCRIPTS], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    n = r.stdout.decode().split(" ", 2)
    ok("指定: 無作為の 2 万組で、当たる・当たらないが決まりと同じ", len(n) == 3 and 2000 < int(n[0]) < 18000 and n[1] == "0", r.stdout.decode()[:300] + r.stderr.decode()[-300:])
    # 今までの書き方（** も、区切りの一部の * も使わない）では、どの指定が勝つかが変わらない
    code = (r"""
import random, sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import pr_visual as V
def matches(spec, name):
    a, b = spec.rstrip("/").split("/"), name.split("/")
    return (len(a) < len(b) if spec.endswith("/") else len(a) == len(b)) and all(x in ("*", y) for x, y in zip(a, b))
def before(items, name):
    best, out = None, []
    for x in items:
        for spec in x["paths"]:
            if matches(spec, name):
                k = (spec.rstrip("/").count("/"), -spec.count("*"))
                if best is None or k > best:
                    best, out = k, [x]
                elif k == best and x not in out:
                    out.append(x)
    return out
r, hit, many, diff = random.Random(7), 0, 0, []
for _ in range(1000):
    name = "/".join(r.choice("ab") for _ in range(r.randint(1, 4)))
    items = [{"id": i, "paths": ["/".join(r.choice(["a", "b", "*"]) for _ in range(r.randint(1, 4))) + r.choice(["", "/"]) for _ in range(3)]} for i in range(4)]
    old, new = before(items, name), V.owners(items, name)
    hit, many = hit + bool(old), many + (len(old) > 1)
    if old != new:
        diff.append((name, items))
print(hit, many, len(diff), diff[:1])
""")
    r = subprocess.run([PY, "-c", code, SCRIPTS], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    n = r.stdout.decode().split(" ", 3)
    ok("指定: 今までの書き方では、無作為の 1,000 組の割り当てが前と同じ", len(n) == 4 and int(n[0]) > 500 and int(n[1]) > 50 and n[2] == "0", r.stdout.decode()[:300] + r.stderr.decode()[-300:])


def t_groups():
    """まとまり"""
    def grouped(names):
        w = World([entry(x) for x in names])
        w.facts()
        f = json.load(open(w.p("facts.json"), encoding="utf-8"))
        return {g["prefix"]: g["files"] for g in f["groups"]}, f.get("aside")
    deep = ["app/src/features/%s/f%d.ts" % (k, i) for k, n in (("orders", 9), ("stock", 9), ("returns", 8)) for i in range(n)]
    odd = ["app/src/features/orders/__tests__/a.ts", "app/src/features/orders/b.test.ts", "app/src/c.stories.tsx", "app/mocks/d.ts", "svc/e_test.go", "app/src/i18n/ja.json", "app/src/routes.gen.ts", "pnpm-lock.yaml", "app/x.snap"]
    g, aside = grouped(deep + odd + ["app/src/main.ts"])
    ok("まとまり: 1 か所に集まる差分は、件数の多い所だけを下へ割る", g == {"app/src/": 1, "app/src/features/orders/": 9, "app/src/features/returns/": 8, "app/src/features/stock/": 9}, g)
    ok("まとまり: テスト・文言・生成物は、別に件数で出す", aside == {"テスト・見本": 5, "文言": 1, "生成物": 3}, aside)
    ok("まとまり: まとまりと別に数えたものの合計が、差分の件数と合う", aside is not None and sum(g.values()) + sum(aside.values()) == 36, (g, aside))
    g, aside = grouped(["a.ts", "docs/b.md", "src/c.ts", "src/x/d.ts"])
    ok("まとまり: 浅く小さい差分は、いちばん上のディレクトリまで", g == {"": 1, "docs/": 1, "src/": 2} and aside == {}, (g, aside))
    g, aside = grouped(["src/contest/latest.ts", "src/i18next.ts", "lib/testing.ts"])
    # 残り 120 件なら 20 件までのディレクトリは割らない。12 件で割ると、大きい差分でまとまりが細かくなりすぎる
    big = ["svc/m%d/f%d.ts" % (k, i) for k in range(5) for i in range(20)] + ["lib/a/f%d.ts" % i for i in range(10)] + ["lib/b/f%d.ts" % i for i in range(10)]
    ok("まとまり: 大きい差分では、割らずに残す件数も増える", grouped(big)[0] == dict([("lib/", 20)] + [("svc/m%d/" % k, 20) for k in range(5)]), grouped(big))
    w = World(SERVER_FILES + [entry("src/api/import/handler.test.ts", "added")], {"head:src/domain/status.ts": STATUS_NEW, "base:src/domain/status.ts": STATUS_OLD})
    w.planned("--state-file", "src/domain/status.ts")
    ok("まとまり: 別に数えたテストも、箱のディレクトリにあれば箱の件数に入る", w.build(server()) == 0 and "図に入っているファイル: 9 / 11" in w.err, w.err)
    ok("まとまり: 名前の一部が似ているだけのファイルは、別に数えない", aside == {} and sum(g.values()) == 3, (g, aside))


def t_sequence():
    """順番"""
    w = world_server()
    w.build(server())
    h = w.html()
    ok("順番: 番号・主体・約束・理由が出る", all(x in h for x in ("3 の後に 4", "在庫の処理が古い明", "待ち行列", "依頼だけ（待たない）", "順番の約束")), h.count("の後に"))

    def clean(page, title):
        s = next(x for x in svgs(page) if x.get("aria-label") == title)
        p, bad = Pic(s), []
        notes = [bbox(r) for r in s if r.tag == "rect" and has(r, "rn")]
        free = [(q, t) for q, t in p.halo]
        bad += ["手順の文字どうし %s / %s" % (a[1], b[1]) for i, a in enumerate(free) for b in free[i + 1:] if over(a[0], b[0])]
        bad += ["手順の文字と番号 " + t for q, t in free for c in p.dots if over(q, c)]
        bad += ["手順の文字と約束の欄 " + t for q, t in free for r in notes if over(q, r)]
        bad += ["手順の文字と主体 " + t for q, t in free for b in p.boxes if over(q, b[0])]
        bad += ["約束の欄どうし" for i, a in enumerate(notes) for b in notes[i + 1:] if over(a, b)]
        texts = [tbox(t) for t in s if t.tag == "text" and not has(t, "hl") and not has(t, "nt")]
        for r in notes:
            mine = [t for t in texts if over(t, r)]
            bad += ["約束の欄からはみ出す" for t in mine if t[0] < r[0] or t[2] > r[2] or t[1] < r[1] or t[3] > r[3] + .5]
        for pts, _ in p.lines:
            for a, b in zip(pts, pts[1:]):
                seg = (min(a[0], b[0]) - .5, min(a[1], b[1]) - .5, max(a[0], b[0]) + .5, max(a[1], b[1]) + .5)
                bad += ["線と手順の文字 " + t for q, t in free if over(q, seg)]
                bad += ["線と約束の欄" for r in notes if over(r, seg)]
        bad += ["枠の外" for q in [q for q, _ in free] + notes + texts if q[0] < 0 or q[2] > p.view[2] or q[3] > p.view[3] or q[1] < 0]
        return bad + p.inside()
    ok("順番: 右端の主体が自分を呼んでも重ならない", not clean(h, "保存の確定と在庫の引き当て"), clean(h, "保存の確定と在庫の引き当て")[:5])
    sq = lambda d: d["sequences"][0]
    for name, ch, where, word in (
            ("守る順番が無い", lambda d: [s.pop("after", 0) and s.pop("reason") for s in sq(d)["steps"]] and None, "sequences[0].steps", "after"),
            ("後の手順を指す after", lambda d: sq(d)["steps"][1].update(after=[3]), "sequences[0].steps[1].after", "前"), ("理由の無い after", lambda d: sq(d)["steps"][1].pop("reason"), "sequences[0].steps[1].reason", "無い"),
            ("after の無い理由", lambda d: sq(d)["steps"][0].update(reason="x"), "sequences[0].steps[0].reason", "after"), ("省いた理由が無い", lambda d: d.update(sequences=[]), "omitted.sequences", "理由"),
            ("無い主体", lambda d: sq(d)["steps"][0].update(to="zz"), "sequences[0].steps[0].to", "その id の主体"),
            ("使わない主体", lambda d: sq(d)["actors"].append({"id": "z", "label": "余り", "kind": "ext"}), "sequences[0].actors[4]", "使わない"), ("入りきらない理由", lambda d: sq(d)["steps"][1].update(reason="あ" * 70), "sequences[0].steps[1].reason", "長すぎて")):
        refuse(w, server(), "順番: %sは rc=3" % name, ch, where, word)
    d = server()
    d["sequences"], d["omitted"] = [], {"sequences": "入れ替えると壊れる手順が無い"}
    ok("順番: 無い PR では見出しが出ない", w.build(d) == 0 and "処理の順番" not in w.html() and "入れ替えると壊れる手順が無い" in w.err, w.err)
    # 主体 5・手順 12 で、文字がどれも収まる上限に近い長さ
    ids = "abcde"
    d = server()
    steps = []
    for i in range(12):
        a, b = ids[i % 5], ids[(i + 1) % 5] if i % 4 else ids[i % 5]
        st = {"from": a, "to": b, "label": "あ" * (14 if a == b else 18)}
        if i:
            st["after"], st["reason"] = [i], "理由を書ける長さの上限に近い" + "い" * 38
        steps.append(st)
    d["sequences"] = [{"title": "上限の図", "actors": [{"id": x, "label": "主体の名前が長い" + x * 6, "kind": "mod"} for x in ids], "steps": steps}]
    ok("順番: 主体 5・手順 12 の上限の長さが描ける", w.build(d) == 0, w.err)
    if w.html():
        ok("順番: 上限の長さでも重ならず、枠に収まる", not clean(w.html(), "上限の図"), clean(w.html(), "上限の図")[:5])
        keep(w, "sequence-max")


def t_domains():
    """領域"""
    w, d = world(eight())
    ok("領域: 描ける", w.build(d) == 0, w.err)
    keep(w, "eight")
    p = next((p for p in pics(w.html()) if p.name == "全体"), None)
    if not p:
        return ok("領域: 図がある", False)
    ok("領域: 名前とディレクトリが列の上に並ぶ", [(f[1], f[2]) for f in sorted(p.frames)] == [("販売", "src/sales/"), ("在庫", "src/stock/"), ("共有", "src/shared/")], p.frames)
    dom = {"注文の API": "販売", "在庫を引き当てる": "在庫", "在庫の数の決まり": "在庫", "承認の仕組み": "共有", "注文のテーブルと保存": "販売"}
    frame = {f[1]: f[0] for f in p.frames}
    inside = lambda b, f: f[0] <= b[0] and b[2] <= f[2] and f[1] <= b[1] and b[3] <= f[3]
    ok("領域: どの箱も自分の領域の列の枠の中", len(p.boxes) == 12 and all(inside(b[0], frame[dom[b[2]]]) for b in p.boxes if b[2] in dom) and all(sum(inside(b[0], f) for f in frame.values()) == 1 for b in p.boxes))
    rows = {h[1]: h[0] for h in p.heads}
    lay = {"注文の API": "API 層", "在庫を引き当てる": "ユースケース層", "在庫の数の決まり": "ドメイン層", "承認の仕組み": "ユースケース層", "注文のテーブルと保存": "インフラストラクチャ層"}
    ok("領域と層: 層の名前が左端に上から並び、箱が層の行にある", [h[1] for h in sorted(p.heads, key=lambda h: h[0][1])] == [n for _, n, _ in L4] and all(rows[lay[b[2]]][1] <= b[0][1] and b[0][3] <= rows[lay[b[2]]][3] for b in p.boxes if b[2] in lay) and all(h[0][2] < min(f[0] for f in frame.values()) for h in p.heads), p.heads)
    ok("領域: 重なりが無い", not p.problems(), p.problems()[:5])
    ok("領域: 何から決めたかが出る", "領域の決め方: src/ の直下" in w.html())
    s = world_server()
    s.build(server())
    ok("領域: 無い repo では、区切り・表・凡例が出ない", s.html() and not re.search(r'class="d[ht]|<th>依存する側|領域|Event は', s.html()))
    for name, ch, where, word in (
            ("1 つの箱に 2 つの領域", lambda x: node(x, "a1").update(paths=["src/sales/api/a1/", "src/stock/api/a2/"], kind="mod") or x["views"][0]["nodes"].remove(node(x, "a2")) or x["views"][0].update(edges=[e for e in x["views"][0]["edges"] if "a2" not in (e["from"], e["to"])]), "views[0].nodes[0]", "領域ごとに分ける"),
            ("どの領域にも無いファイル", lambda x: x["domains"][1].update(paths=["src/zz/"]), "views[0].nodes", "どの領域にも"), ("mod の箱に domain", lambda x: node(x, "a1").update(domain="sales"), "views[0].nodes[0].domain", "書けない"),
            ("ext の箱に domain が無い", lambda x: node(x, "u3").pop("domain"), "views[0].nodes[10].domain", "無い"), ("無い領域を指す箱", lambda x: node(x, "u3").update(domain="zz"), "views[0].nodes[10].domain", "その id の領域"), ("domain_basis が無い", lambda x: x.pop("domain_basis"), "domain_basis", "無い"),
            ("使わない領域", lambda x: x["domains"].append({"id": "z", "name": "余り", "paths": ["src/zz/"]}), "domains[3]", "使わない"), ("列の指定", lambda x: node(x, "a1").update(col=1), "views[0].nodes[0].col", "domains")):
        refuse(w, d, "領域: %sは rc=3" % name, ch, where, word)
    two = copy.deepcopy(d)
    node(two, "a1")["paths"] = ["src/sales/api/a1/", "src/stock/api/a2/"]
    two["views"][0]["nodes"].remove(node(two, "a2"))
    two["views"][0]["edges"] = [e for e in two["views"][0]["edges"] if "a2" not in (e["from"], e["to"])]
    w.build(two)
    ok("領域: 2 つの領域の名前と件数を出す", "販売 4" in w.err and "在庫 3" in w.err, w.err)
    # 領域の中の矢印の文字が長く、線の横に置くと必ず領域の枠に掛かる
    wide = domain_base(["sales", "stock"], [("a", "sales", "api", "受付", "new", 1), ("b", "sales", "uc", "処理", "new", 1), ("c", "stock", "uc", "在庫", "new", 1)],
                       [("a", "b", "とても長い矢印の文字をここに書いておくと、箱の幅よりもずっと広くなる", "", ""), ("b", "c", "頼む", "adapter", "new")])
    wide[0]["layers"] = wide[0]["layers"][:2]
    ww, wd = world(wide)
    q = next((p for p in pics(ww.html()) if p.name == "全体"), None) if ww.build(wd) == 0 else None
    ok("領域: 文字の置き場所が領域の枠の上しか無ければ、番号にして下に書く", q and not q.words and len(q.dots) == 1 and not q.problems() and "とても長い矢印" in ww.html(), ww.err or (q.words, q.problems()))
    d2, files = eight()
    files.append(entry("db/tables/stock_items.sql"))
    d2["domains"][1]["paths"].append("db/tables/stock_items.sql")
    d2["layers"][3]["paths"].append("db/tables/")
    node(d2, "i3")["paths"].append("db/tables/stock_items.sql")
    w2 = World(files)
    w2.planned()
    ok("領域: src の外のテーブルの定義も、書いた領域の列に入る", w2.build(d2) == 0 and "変更 · 3 ファイル" in w2.html() and any(inside(b[0], f[0]) and f[1] == "在庫" for p in pics(w2.html()) for f in p.frames for b in p.boxes if b[2] == "在庫のテーブル"), w2.err)


VIA_WORDS = {"adapter": "相手の Adapter を呼ぶ（同期）", "event": "相手の Event を受け取る（非同期）", "shared": "共有の部分を使う", "implements": "相手のインターフェースを実装する",
             "internal": "Adapter を通らず、相手の中のコードを使う", "read": "相手のテーブルを直接読む", "write": "相手のテーブルに直接書く", "fk": "相手のテーブルへの外部キーを持つ"}
SHAPE = {"adapter": "solid", "event": "dash", "shared": "dot", "implements": "dot", "internal": "double", "read": "double", "write": "double", "fk": "double"}
SHORT = {"adapter": "Adapter", "event": "Event", "shared": "共有", "implements": "実装", "internal": "中を直接", "read": "テーブルを読む", "write": "テーブルに書く", "fk": "外部キー"}


def table(h):
    out = []
    for cls, row in re.findall(r'<tr class="([^"]+)">(.*?)</tr>', h, re.S):
        shape = re.search(r"v-(\w+)", row).group(1)
        cells = [re.sub(r"<[^>]+>", "|", c).strip("|") for c in re.findall(r"<td[^>]*>(.*?)</td>", row, re.S)]
        out.append((cls, shape, cells))
    return out


def t_cross():
    """またぐ結合"""
    w, d = world(eight())
    w.build(d)
    h, rows = w.html(), table(w.html())
    want = [e for e in d["views"][0]["edges"] if "via" in e]
    ok("またぐ: 表が 8 行で、番号の順", [r[2][0] for r in rows] == [str(i) for i in range(1, 9)], rows)
    ok("またぐ: 結合のしかた・線の形・何のためが種類のとおり", len(rows) == 8 and all(VIA_WORDS[e["via"]] in r[2][2] and r[1] == SHAPE[e["via"]] and r[2][3] == e["label"] for e, r in zip(want, rows)), rows)
    ok("またぐ: Event は受け取る側が左（依存する側）", rows and rows[1][2][1].replace("|", "").startswith("在庫 → 販売取消の Event の受け口 → 注文と"), rows[1:2])
    p = next(p for p in pics(h) if p.name == "全体") if h else None
    names = {t.split(" ")[0]: t for _, t, _ in p.pills} if p else {}
    ok("またぐ: 8 本とも線の上に番号がある", sorted(names) == [str(i) for i in range(1, 9)], names)
    ok("またぐ: 番号に付く語が種類のとおり（置けなければ番号だけ）", names and all(t in (n, n + " " + SHORT[want[int(n) - 1]["via"]]) for n, t in names.items()) and sum(" " in t for t in names.values()) >= 4, names)
    css = re.search(r"<style>(.*?)</style>", h, re.S).group(1) if h else ""
    thin = [float(x) for x in re.findall(r"\.ed\{[^}]*stroke-width:([\d.]+)", css)]
    thick = [float(x) for x in re.findall(r"\.(?:x|v-dot|v-double)\{[^}]*stroke-width:([\d.]+)", css)]
    ok("またぐ: 領域の中の矢印より太い", thin == [1.4] and min(thick or [0]) >= 2.6, (thin, thick))
    ok("またぐ: 凡例に、矢印の向きと Event の向きの意味がある", "矢印 = 依存する側 → される側" in h and "Event は、受け取る側 → 出す側。データの流れとは逆" in h)
    leg = h.split("領域をまたぐ結合（番号は下の表）")[1].split("</p>")[0] if "領域をまたぐ結合（番号は下の表）" in h else ""
    ok("またぐ: 凡例に、図に出てくる種類が並ぶ", all(">%s</span>" % x in leg for x in SHORT.values()), leg[:200])
    one = copy.deepcopy(d)
    one["views"][0]["edges"] = [e for e in one["views"][0]["edges"] if e.get("via") in (None, "adapter")]
    for n in ("u3", "m3"):
        one["views"][0]["nodes"].remove(node(one, n))
    one["domains"].pop()
    w.build(one)
    leg = w.html().split("領域をまたぐ結合（番号は下の表）")[-1].split("</p>")[0]
    ok("またぐ: 図に無い種類と Event の注記は、凡例に出ない", "Adapter</span>" in leg and "Event" not in leg and "外部キー" not in leg, leg)
    zero = copy.deepcopy(one)
    zero["views"][0]["edges"] = [e for e in zero["views"][0]["edges"] if "via" not in e]
    ok("またぐ: 1 本も無ければ、表も凡例も出ない", w.build(zero) == 0 and "<table" not in w.html() and "領域をまたぐ" not in w.html(), w.err)
    # repo の言葉に合わせる
    named = dict(copy.deepcopy(d), adapter_name="公開 API")
    ok("またぐ: adapter_name で Adapter の語が替わる", w.build(named) == 0 and "相手の 公開 API を呼ぶ（同期）" in w.html() and "公開 API を通らず" in w.html() and any(t == "1 公開 API" for p in pics(w.html()) for _, t, _ in p.pills) and "相手の Adapter" not in w.html() and "Adapter を通らず" not in w.html(), w.err)
    refuse(w, d, "またぐ: 長すぎる adapter_name は rc=3", lambda x: x.update(adapter_name="あ" * 17), "adapter_name", "16")
    i = lambda x, a, b: "views[0].edges[%d]" % x["views"][0]["edges"].index(edge(x, a, b))
    for name, ch, word, at in (
            ("via の無いまたぐ矢印", lambda x: edge(x, "u1", "a2").pop("via"), "via", i(d, "u1", "a2")), ("領域の中の矢印に via", lambda x: edge(x, "a1", "u1").update(via="internal"), "領域の中", i(d, "a1", "u1")),
            ("label の無いまたぐ矢印", lambda x: edge(x, "u1", "a2").pop("label"), "label", i(d, "u1", "a2")), ("共有でない行き先の shared", lambda x: edge(x, "u1", "a2").update(via="shared"), "共有", i(d, "u1", "a2")),
            ("共有へ向かう read", lambda x: edge(x, "u1", "u3").update(via="read"), "共有", i(d, "u1", "u3")), ("またぐ矢印に type", lambda x: edge(x, "u1", "a2").update(type="call"), "type", i(d, "u1", "a2")),
            ("知らない種類", lambda x: edge(x, "u1", "a2").update(via="port"), "via", i(d, "u1", "a2"))):
        refuse(w, d, "またぐ: %sは rc=3" % name, ch, at, word)
    sharp = copy.deepcopy(d)
    edge(sharp, "a1", "u1")["label"] = "#1"
    q = next((p for p in pics(w.html()) if p.name == "全体"), None) if w.build(sharp) == 0 else None
    ok("またぐ: 領域の中の矢印の文字が「#1」でも、またぐ結合の番号と混ざらない", q and len(q.pills) == 8 and any(t == "#1" for _, t in q.words), q and (len(q.pills), q.words))
    # 同じ箱へ入る線が多く、合流を許すと、番号の違う線が 1 つの矢じりにまとまる並び
    hub, files = domain_base(["sales", "stock", "bill", "ship"], [
        ("a", "sales", "uc", "受付", "new", 1), ("b", "stock", "uc", "在庫", "new", 1), ("c", "bill", "uc", "請求", "new", 1), ("h", "ship", "uc", "配送", "new", 1),
        ("a2", "sales", "dom", "決まり", "new", 1), ("b2", "stock", "dom", "数", "new", 1), ("c2", "bill", "dom", "金額", "new", 1)],
        [(a, b, "頼む", "adapter", "new") for a, b in (("c2", "h"), ("a", "b"), ("a2", "h"), ("c", "h"), ("b2", "h"), ("a2", "b2"), ("c", "b2"))])
    hub["layers"] = hub["layers"][1:3]
    w3, hub = world((hub, files))
    ends = {p.name: [tuple(round(v) for v in pts[-1]) for pts, c in p.lines if "tip" in c] for p in pics(w3.html())} if w3.build(hub) == 0 else {}
    ok("またぐ: 番号の違う線は、同じ箱に入っても合流しない", [len(ends.get(k, [])) for k in ("全体", "領域どうしの関係")] == [7, 5] and all(len(set(v)) == len(v) for v in ends.values() if v), (w3.err, ends))


def t_change():
    """増えた結合"""
    w, d = world(eight())
    w.build(d)
    rows = table(w.html())
    ok("増えた: 表の語と色が、新規・変更・前からで違う", rows and [(r[0].split()[0], r[2][4]) for r in rows] == [("p-new", "新規"), ("p-new", "新規"), ("p-old", "前から"), ("p-new", "新規"), ("p-mod", "変更"), ("p-old", "前から"), ("p-old", "前から"), ("p-new", "新規")], rows)
    p = next((p for p in pics(w.html()) if p.name == "全体"), None)
    ok("増えた: 図の番号の色も同じ", p and {t.split(" ")[0]: c.split()[0] for _, t, c in p.pills} == {r[2][0]: r[0].split()[0] for r in rows}, p and p.pills)
    css = w.html().split("</style>")[0]
    ok("増えた: 新規と変更は塗り、前からは白抜き", ".p-new .pl{fill:var(--new)" in css and ".p-mod .pl{fill:var(--mod)" in css and ".p-old .pl{stroke:var(--fg)}" in css and ".pl{stroke-width:1.6;fill:var(--box)}" in css)
    at = lambda a, b: "views[0].edges[%d]" % d["views"][0]["edges"].index(edge(d, a, b))
    for name, ch, where, word in (
            ("at の無い change", lambda x: edge(x, "i1", "i3").pop("at"), at("i1", "i3") + ".at", "無い"), ("差分に無い at", lambda x: edge(x, "i1", "i3").update(at=["src/sales/none.ts"]), at("i1", "i3") + ".at[0]", "差分に"),
            ("依存される側のファイルの at", lambda x: edge(x, "i1", "i3").update(at=["src/stock/infrastructure/i3/f0.ts"]), at("i1", "i3") + ".at[0]", "依存する側"),
            ("新しい箱から出る、前からの結合", lambda x: [edge(x, "i2", "m1").pop(k) for k in ("change", "at")] and None, at("i2", "m1") + ".change", "new"), ("change の無い at", lambda x: edge(x, "u1", "u3").update(at=["src/sales/usecase/u1/f0.ts"]), at("u1", "u3") + ".at", "change")):
        refuse(w, d, "増えた: %sは rc=3" % name, ch, where, word)
    d2, files = eight()
    files = [dict(f, status="removed") if f["filename"].endswith("/i1/f0.ts") else f for f in files]
    w2 = World(files)
    w2.planned()
    refuse(w2, d2, "増えた: 消したファイルの at は rc=3", lambda x: None, at("i1", "i3") + ".at[0]", "消した")


def t_rule():
    """規約の外"""
    w, d = world(eight())
    ok("規約の外: 止めずに描く", w.build(d) == 0, w.err)
    rows = table(w.html())
    bad = {r[2][0]: r[2][4] for r in rows if "規約の外" in r[2][2] and "bad" in r[0]}
    ok("規約の外: 変えたものにも前からのものにも印が付く", bad == {"5": "変更", "6": "前から", "7": "前から"}, bad)
    ok("規約の外: 図の番号にも赤い縁が付く", {t.split(" ")[0] for p in pics(w.html()) for _, t, c in p.pills if "bad" in c} == {"5", "6", "7"} and "赤い縁 = 規約の外" in w.html())
    ok("規約の外: 件数を stderr に出す", "規約の外: 新規 0・変更 1・前から 2" in w.err, w.err)
    # 名前も文字も同じ結合が 2 本。片方を黙って落とさない
    x = copy.deepcopy(d)
    node(x, "i4")["label"] = node(x, "i1")["label"]
    edge(x, "i4", "i3").update(via="read", label=edge(x, "i1", "i3")["label"])
    ok("規約の外: 同じ図の中の同じ見た目の結合は、1 本ずつ数える", w.build(x) == 0 and "規約の外: 新規 0・変更 1・前から 2" in w.err, w.err)
    edge(x, "i4", "i3").update(change="mod", at=[node(d, "i4")["paths"][0] + "f0.ts"])
    ok("規約の外: 領域・名前・種類・文字・change が全部同じでも、同じ図の中なら 1 本ずつ数える", w.build(x) == 0 and "規約の外: 新規 0・変更 2・前から 1" in w.err, w.err)
    x = copy.deepcopy(d)
    node(x, "m1")["label"] = node(x, "m2")["label"]
    x["views"].append({"title": "逆向き", "nodes": [copy.deepcopy(node(x, i)) for i in ("m1", "m2")], "edges": [dict(edge(x, "m1", "m2"), **{"from": "m2", "to": "m1"})]})
    ok("規約の外: 別の図にあって領域だけが違う結合は、別の結合に数える", w.build(x) == 0 and "規約の外: 新規 0・変更 1・前から 3" in w.err, w.err)
    more = copy.deepcopy(edge(d, "m1", "m2"))
    x = copy.deepcopy(d)
    x["views"].append({"title": "詳細", "nodes": [copy.deepcopy(node(d, i)) for i in ("m1", "m2")], "edges": [more]})
    ok("規約の外: 詳細の図に同じ結合をもう一度描いても、1 本と数える", w.build(x) == 0 and "規約の外: 新規 0・変更 1・前から 2" in w.err, w.err)
    more.update(change="new", at=[node(d, "m1")["paths"][0] + "f0.ts"])
    ok("規約の外: 詳細の図だけにある新規の結合は、同じ名前の前からの結合に紛れない", w.build(x) == 0 and "規約の外: 新規 1・変更 1・前から 2" in w.err, w.err)
    a = copy.deepcopy(d)
    edge(a, "m1", "m2")["allowed"] = "移行が終わるまで許す"
    w.build(a)
    r = {r[2][0]: r for r in table(w.html())}.get("6")
    ok("規約の外: 例外なら印が消え、理由が出る", r and "bad" not in r[0] and "例外: 移行が終わるまで許す" in r[2][2] and "規約の外: 新規 0・変更 1・前から 1" in w.err, r)
    refuse(w, d, "規約の外: 当たらない結合の allowed は rc=3", lambda x: edge(x, "u1", "a2").update(allowed="x"), ".allowed", "当たらない")
    s = copy.deepcopy(d)
    s["domain_rule"]["forbids"] = ["from-shared"]
    s["views"][0]["edges"].append({"from": "u3", "to": "m1", "label": "承認の結果を書き込む", "via": "internal"})
    w.build(s)
    ok("規約の外: from-shared は、共有から出る結合だけに付く", [r[2][0] for r in table(w.html()) if "bad" in r[0]] == ["9"], w.err)
    n = copy.deepcopy(d)
    n.pop("domain_rule")
    w.build(n)
    ok("規約の外: 規約を書かなければ、二重線のまま印は無い", [r[1] for r in table(w.html())][4:] == ["double"] * 4 and "規約の外" not in w.html() + w.err, w.err)
    b, bd = world(busy())
    b.build(bd)
    marked = [sorted(t.split(" ")[0] for _, t, c in p.pills if "bad" in c) for p in pics(b.html()) if p.pills]
    ok("規約の外: 領域どうしの関係の図にも、つながりの図と同じ印が付く", len(marked) == 2 and marked[0] == marked[1] == sorted(r[2][0] for r in table(b.html()) if "bad" in r[0]) and len(marked[0]) == 2, marked)
    refuse(w, d, "規約の外: 知らない語の forbids は rc=3", lambda x: x["domain_rule"].update(forbids=["port"]), "domain_rule.forbids[0]", "使えない")


def registry(more=()):
    """登録簿から 4 つの領域の中へ、規約が許す例外が出る"""
    doms = ["sales", "stock", "bill", "ship"]
    d, files = domain_base(["reg"] + doms, [("r", "reg", "uc", "登録簿", "mod", 2)] + [(x + l, x, l, "%s %s" % (x, l), "mod", 1) for x in doms for l in ("api", "uc")],
                           [("r", x + "uc", "登録する", "internal", "new" if x == "ship" else "") for x in doms] + list(more))
    d["layers"] = [x for x in d["layers"] if x["id"] in ("api", "uc")]
    for x in doms:
        edge(d, "r", x + "uc")["allowed"] = "登録簿だけは中を直接使う"
    return d, files


def t_allowed():
    """例外の線"""
    al = lambda p: [(pts, c) for pts, c in p.lines if "al" in c.split()]
    fig = lambda w: next(p for p in pics(w.html()) if p.frames)
    tags = lambda p: {b[2]: [t for t in b[4] if "例外" in t] for b in p.boxes if any("例外" in t for t in b[4])}
    ends = lambda p: [[(a, b) for a, b in zip(x, x[1:])][0] for x, _ in al(p)]
    # 同じ所から出て、同じ向きに進む線の組の数
    shared = lambda p: sum(1 for i, (a, b) in enumerate(ends(p)) for c, _ in ends(p)[i + 1:] if a == c)
    w, d = world(registry([("salesuc", "stockapi", "在庫を頼む", "adapter", "new"), ("billuc", "stockapi", "在庫を頼む", "adapter", "")]))
    ok("例外の線: 描ける", w.build(d) == 0 and "名前が切れた" not in w.err, w.err)
    keep(w, "allowed")
    p = fig(w)
    ok("例外の線: 細い灰色の実線で 4 本、行き先も 4 つ", len(al(p)) == 4 and len({p.target(x) for x, _ in al(p)}) == 4 and ".ed.al{stroke:var(--ext);stroke-width:1.2}" in w.html(), al(p))
    ok("例外の線: 線の上に例外の番号が無く、ほかの番号は残る", {t.split(" ")[0] for _, t, _ in p.pills} == {"5", "6"}, p.pills)
    ok("例外の線: 出どころの箱の札に番号が出る", tags(p) == {"登録簿": ["例外 1〜4"]}, tags(p))
    ok("例外の線: 表には全部の行が、番号・新規・理由つきで残る", [(r[2][0], r[2][4], "例外: 登録簿だけは中を直接使う" in r[2][2]) for r in table(w.html())] == [("1", "前から", True), ("2", "前から", True), ("3", "前から", True), ("4", "新規", True), ("5", "新規", False), ("6", "前から", False)], table(w.html()))
    ok("例外の線: 重なりが無い", not sum((x.problems() for x in pics(w.html())), []), sum((x.problems() for x in pics(w.html())), [])[:5])
    ok("例外の線: 凡例に、使ったときだけ出る", "細い灰色 = 規約が許す例外" in w.html())
    o = next(p for p in pics(w.html()) if p.name == "領域どうしの関係")
    ok("例外の線: 関係の図では、全部が例外の組だけを細くし、番号は残す", len(al(o)) == 4 and {t.split(" ")[0] for _, t, _ in o.pills} == {"1", "2", "3", "4", "5", "6"}, (o.lines, o.pills))

    two = copy.deepcopy(d)
    edge(two, "r", "stockuc")["allowed"] = "移行が終わるまで許す"
    w.build(two)
    p, by = fig(w), {}
    for x, c in al(p):
        by.setdefault(c, []).append(x)
    ok("例外の線: 理由が違えば束ねない", sorted(len(v) for v in by.values()) == [1, 3] and not p.problems() and len({x[0] for x in by[next(k for k, v in by.items() if len(v) == 1)]} & {x[0] for v in by.values() if len(v) == 3 for x in v}) == 0, (by, p.problems()[:4]))
    ok("例外の線: 番号は、理由によらず箱の札にまとめる", tags(p) == {"登録簿": ["例外 1〜4"]}, tags(p))

    mix = copy.deepcopy(d)
    edge(mix, "r", "stockuc").pop("allowed")
    ok("例外の線: 描ける（例外でないものと混ざる）", w.build(mix) == 0, w.err)
    p = fig(w)
    ok("例外の線: 例外でない internal は、二重線のまま番号つきで、札は続かない番号を・でつなぐ", tags(p) == {"登録簿": ["例外 1・3・4"]} and [c for _, t, c in p.pills if t.startswith("2")] == ["p-old bad"] and len(al(p)) == 3 and [r[1] for r in table(w.html())][1] == "double" and 'class="core"' in w.html(), (tags(p), p.pills))
    ok("例外の線: 例外でないものと混ざっても、重なりが無い", not p.problems(), p.problems()[:5])
    pair = copy.deepcopy(d)
    pair["views"][0]["edges"].insert(1, {"from": "r", "to": "salesapi", "label": "頼む", "via": "adapter"})
    w.build(pair)
    o = next(p for p in pics(w.html()) if p.name == "領域どうしの関係")
    ok("例外の線: 関係の図では、例外でないものが混ざる組は細くしない", len(al(o)) == 3 and any(t.startswith("1・2") for _, t, _ in o.pills), (o.lines, o.pills))

    many = [("salesuc", "stockapi"), ("billuc", "stockapi"), ("shipuc", "billapi"), ("salesuc", "billapi")]
    miss = []
    for n in range(len(many) + 1):
        x, xd = world(registry([(a, b, "頼む", "adapter", "new") for a, b in many[:n]]))
        if x.build(xd) or fig(x).problems():
            miss.append((n, x.err))
    ok("例外の線: ほかの結合が 0〜4 本あっても描ける", not miss, miss)
    full = copy.deepcopy(d)
    full["views"][0]["edges"] += [dict(edge(d, "r", x + "uc"), to=x + "api") for x in ("sales", "stock", "bill", "ship")]
    ok("例外の線: 例外が 8 本でも描け、同じ理由の線は道を分け合う", w.build(full) == 0 and not fig(w).problems() and shared(fig(w)) > 0, (w.err, shared(fig(w)), fig(w).problems()[:3]))
    for i, e in enumerate(x for x in full["views"][0]["edges"] if x.get("allowed")):
        e["allowed"] = "理由 %d" % i
    ok("例外の線: 8 本の理由がどれも違えば、道を分け合わない", w.build(full) == 0 and not fig(w).problems() and shared(fig(w)) == 0, (w.err, shared(fig(w)), fig(w).problems()[:3]))
    b, bd = world(busy())
    edge(bd, "u4", "m1")["allowed"] = "引き取りの決まりだけは共有する"
    ok("例外の線: 込み入った図に混ざっても描ける", b.build(bd) == 0 and tags(fig(b)) == {"引き取りを手配する": ["例外 5"]} and not fig(b).problems(), b.err or (tags(fig(b)), fig(b).problems()[:4]))


def t_busy():
    """込み入った領域"""
    w, d = world(busy())
    ok("領域 5・またぐ 10: 描ける", w.build(d) == 0, w.err)
    keep(w, "busy")
    first = w.sha
    ps = {p.name: p for p in pics(w.html())}
    ok("領域 5: 関係の図と、領域と層の図の両方が出る", "領域どうしの関係" in ps and "全体" in ps and "省いた" not in w.err, (list(ps), w.err))
    if len(ps) == 3:
        nums = sorted(int(n) for _, t, _ in ps["領域どうしの関係"].pills for n in t.split(" ")[0].split("・"))
        ok("領域 5: 2 つの図が同じ番号を使う", nums == list(range(1, 11)) and {int(t.split(" ")[0]) for _, t, _ in ps["全体"].pills} == set(nums), nums)
        ok("領域 5: 同じ 2 つの領域の同じ向きは 1 本に束ねる", len(ps["領域どうしの関係"].lines) == 9 and sorted(t for _, t, _ in ps["領域どうしの関係"].pills if "・" in t) == ["7・8"], len(ps["領域どうしの関係"].lines))
        for n in ps:
            ok("領域 5: 「%s」に重なりが無い" % n, not ps[n].problems(), ps[n].problems()[:5])
        ok("領域 5: 幅が枠に収まる", max(p.view[2] for p in ps.values()) <= 1086)
    w.build()
    ok("領域 5: 引き直しを含めて、同じ入力から同じ sha256", w.sha == first)
    e, ed = world(eight())
    e.build(ed)
    ok("領域 3: 関係の図は出ない", e.html() and "領域どうしの関係" not in e.html())

    def eleven(x):
        x["views"][0]["edges"].append({"from": "i3", "to": "a2", "label": "もう 1 本", "via": "adapter", "change": "new", "at": ["src/bill/infrastructure/i3/f0.ts"]})
    refuse(w, d, "領域 5: またぐ結合 11 本は rc=3", eleven, "views[0].edges", "10")

    def six(x):
        x["domains"].append({"id": "z", "name": "会員", "paths": ["src/member/"]})
        node(x, "a3")["domain"] = "z"
        x["views"][0]["nodes"].append({"id": "q", "layer": "api", "label": "x", "kind": "ext", "domain": "bill"})
        x["views"][0]["nodes"].remove(node(x, "a1"))
        x["views"][0]["edges"] = [e for e in x["views"][0]["edges"] if e["from"] != "a1"]
    refuse(w, d, "領域 5: 1 枚に領域 6 つは rc=3", six, "views[0].nodes", "5")


def t_stack():
    """スタック"""
    files = [entry("src/api/import/handler.ts"), entry("src/usecase/import.ts")]
    w = World(files)
    w.planned()
    d, _ = screen()
    d["layers"] = [{"id": "a", "name": "API 層", "paths": ["src/api/"]}, {"id": "b", "name": "ユースケース層", "paths": ["src/usecase/"]}]
    d["views"] = [{"title": "全体", "nodes": [{"id": "a", "layer": "a", "label": "入口", "kind": "mod", "paths": ["src/api/"]}, {"id": "b", "layer": "b", "label": "処理", "kind": "other"}], "edges": [{"from": "a", "to": "b"}]}]
    out = []
    for kinds in (("mod", "other"), ("other", "new")):
        x = copy.deepcopy(d)
        x["flow"]["nodes"][1]["kind"], x["flow"]["nodes"][2]["kind"] = kinds
        ok("スタック: 別のレイヤーの段を other で描ける", w.build(x) == 0 and "別の PR" in w.html(), w.err)
        p = next((p for p in pics(w.html()) if p.name == "処理の流れ"), None)
        out.append(p and [(b[0], b[2]) for b in p.boxes])
    ok("スタック: 同じ流れなら、強調だけが変わり、箱の場所は同じ", out[0] and out[0] == out[1])


# ---------------------------------------------------------------- publish
def ready(**pr):
    w = world_server(**pr)
    if w.build(server()):
        raise RuntimeError("投稿の前の準備に失敗: " + w.err)
    return w


LINK = "https://github.com/acme/shop/pull/7/artifacts/7"


def t_publish():
    """投稿"""
    w = ready()
    ok("投稿: rc=0 で、stdout は URL の 1 行", w.publish("--require-marker") == 0 and w.out == LINK + "\n", w.out + w.err)
    s = w.load()
    ok("投稿: 固定の種別で送り、紐づけの欄を送らない", len(s["puts"]) == 1 and set(s["puts"][0]) == {"type", "body"} and s["puts"][0]["type"] == "embedded_html", [list(p) for p in s["puts"]])
    ok("投稿: 送った中身が、見た HTML と同じ", s["puts"] and hashlib.sha256(s["puts"][0]["body"].encode()).hexdigest() == w.sha)
    a, b = BODY.split(MARK)
    got = s["pr"]["body"]
    ok("投稿: 目印の間だけに案内が入り、外は 1 バイトも変わらない", got.startswith(a + "<!-- pr-visual:begin -->（[") and got.endswith("<!-- pr-visual:end -->" + b) and LINK in got and "Feature Preview" in got and got.count(LINK) == 1, got)
    ok("投稿: gh の呼び出しがすべて github.com を指す", not [x for x in s["log"] if x.startswith("BAD")])
    ok("投稿: 作ったと伝える", "作成" in w.err, w.err)
    w.set()
    ok("投稿: もう一度流しても図解は 1 つで、本文は書かない", w.publish("--require-marker") == 0 and len(w.load()["artifacts"]) == 1 and len(w.load()["patches"]) == 1 and w.load()["pr"]["body"] == got and "更新" in w.err, w.err)
    w.set(answer={"body": "整えられた本文"})
    ok("投稿: 応答の本文が違うだけなら、警告して続ける", w.publish() == 0 and "警告" in w.err and w.out == LINK + "\n", w.err)
    # 既存の PR。cwd は別の repo・GH_HOST は別のホスト・スクリプトは worktree の絶対パス
    e = ready(body="人が書いた本文\n")
    ok("既存の PR: 目印が無ければ本文に触れずに載せる", e.publish() == 0 and e.out == LINK + "\n" and not e.load()["patches"] and e.load()["pr"]["body"] == "人が書いた本文\n" and "目印が無い" in e.err, e.err)
    e.set()
    ok("既存の PR: --require-marker で目印が無ければ rc=7 で、URL は出る", e.publish("--require-marker") == 7 and e.out == LINK + "\n" and not e.load()["patches"], e.err)
    # 続きの読み取りが返らない間に止められても、投稿できた図解の URL は読める
    h = ready()
    h.set(fail={"GET pr": [0, "sleep"]})
    r = subprocess.Popen([PY, TOOL, "publish", "--facts", h.p("facts.json"), "--data", h.p("data.json"), "--sha256", h.sha], cwd=ELSE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True,
                         env=dict(os.environ, PATH=BIN + os.pathsep + os.environ["PATH"], FAKE_GH_STATE=h.state))
    try:
        line = r.stdout.readline().decode() if select.select([r.stdout], [], [], 15)[0] else ""
        alive = r.poll() is None
    finally:
        os.killpg(r.pid, signal.SIGKILL)  # 自分が起こしたグループだけ
        r.wait()
        r.stdout.close()
    ok("投稿: 続きの読み取りを待つ間に、URL が先に出ている", line == LINK + "\n" and alive, (line, alive))
    n = ready(body=None)
    ok("既存の PR: 本文が空でも載せられる", n.publish() == 0 and not n.load()["patches"], n.err)


def t_seen():
    """見た HTML"""
    w = ready()
    d = server()
    d["why"]["goal"] = d["why"]["goal"][:-1] + "う"
    w.write(d)
    ok("見た HTML: 1 字でも変わっていれば rc=4 で、PUT が 0 回", w.publish() == 4 and not w.load()["puts"] and "sha256" in w.err, w.err)
    w.write(server())
    for name, args in (("無い", []), ("形が違う", ["--sha256", "abc"])):
        rc = w.run("publish", "--facts", w.p("facts.json"), "--data", w.p("data.json"), *args)
        ok("見た HTML: --sha256 が%sなら rc=2" % name, rc == 2 and not w.load()["puts"], "rc=%d %s" % (rc, w.err))
    rc = w.run("publish", "--facts", w.p("facts.json"), "--data", w.p("data.json"), "--sha256", w.sha, "--html", w.p("visual.html"))
    ok("見た HTML: 出来合いの HTML を渡す引数は無い", rc == 2 and not w.load()["puts"], rc)


def t_stale():
    """前提"""
    other = copy.deepcopy(SERVER_FILES)
    other[0]["sha"] = "f" * 40
    for name, kw, word in (
            ("head が変わった", {"pr": {"head": "d" * 40}}, "facts"), ("base が付け替わった", {"pr": {"base_ref": "topic"}}, "facts"), ("一覧の中身だけが変わった", {"files": other}, "facts"),
            ("分岐元のコミットだけが変わった", {"merge": "e" * 40}, "facts"), ("PR が閉じた", {"pr": {"state": "closed"}}, "open"),
            ("別の投稿者の図解がある", {"artifacts": [{"name": "x", "number": 1, "creator": {"login": "owner"}}, {"name": "pr-visual", "number": 3, "creator": {"login": "other"}}]}, "投稿者"),
            ("投稿者が分からない図解がある", {"artifacts": [{"name": "pr-visual", "number": 3, "creator": None}]}, "投稿者"),
            ("ログイン名が分からない", {"login": None}, "投稿者"), ("図解の一覧が読めない", {"fail": {"GET list": 500}}, "読め"), ("投稿の直前の読み取りが失敗する", {"fail": {"GET files": 500}}, "読め")):
        w = ready()
        w.set(**kw)
        rc = w.publish()
        ok("前提: %sら rc=4 で、PUT が 0 回" % name if name.endswith("た") else "前提: %sなら rc=4 で、PUT が 0 回" % name, rc == 4 and not w.load()["puts"] and word in w.err, "rc=%d %s" % (rc, w.err))
    w = ready()
    w.set(pr={"base": "9" * 40})
    ok("前提: base のブランチが進んだだけなら投稿できる", w.publish() == 0 and len(w.load()["puts"]) == 1, w.err)


def t_fail():
    """投稿の失敗"""
    for st, word in ((404, "Pull Request Artifacts"), (409, "種別"), (422, "422"), (429, "時間を置いて"), (500, "再実行"), (503, "時間を置いて"), ("sleep", "時間切れ")):
        w = ready()
        w.set(fail={"PUT artifact": st})
        rc = w.publish("--require-marker", limit=6 if st == "sleep" else 60)
        ok("投稿の失敗: %s は rc=6 で理由が出て、本文に案内が無い" % st, rc == 6 and word in w.err and not w.out and w.load()["pr"]["body"] == BODY, "rc=%d %s" % (rc, w.err))
    for name, ans in (("番号が無い", {"number": None}), ("種別が違う", {"type": "markdown"}), ("コミットに紐づいた", {"commit_oid": HEAD}), ("番号が 0", {"number": 0})):
        w = ready()
        w.set(answer=ans)
        ok("投稿の失敗: 応答の%s なら rc=6" % name, w.publish() == 6 and w.load()["pr"]["body"] == BODY, w.err)
    w = ready()
    w.set(fail={"GET list": 404})
    ok("投稿の失敗: 図解の一覧の 404 は rc=4 で、preview と権限を案内する", w.publish() == 4 and "図解の一覧" in w.err and "preview が無効か、権限が無い" in w.err and not w.load()["puts"], w.err)
    for name, kw in (("ログイン名が辞書でない", {"raw": {"GET user": '["owner"]'}}), ("一覧の要素が辞書でない", {"raw": {"GET list": '[["x"]]'}}), ("投稿者が辞書でない", {"artifacts": [{"name": "pr-visual", "number": 7, "creator": ["owner"]}]})):
        w = ready()
        w.set(**kw)
        ok("投稿の失敗: %sなら rc=4 で、PUT が 0 回" % name, w.publish() == 4 and "応答の形が違う" in w.err and not w.load()["puts"], w.err)
    w = ready()
    w.set(raw={"PUT artifact": "<html>"})
    ok("投稿の失敗: 応答が JSON でなければ rc=6", w.publish() == 6 and "JSON でない" in w.err and not w.out and w.load()["pr"]["body"] == BODY, w.err)
    w = ready()
    w.set(fail={"PUT artifact": [500]})
    rcs = [w.publish("--require-marker")]
    empty = w.load()["pr"]["body"] == BODY
    rcs.append(w.publish("--require-marker"))
    once = w.load()
    rcs.append(w.publish("--require-marker"))
    s = w.load()
    ok("失敗してやり直す: 1 回目の後は目印の間が空", rcs[0] == 6 and empty, rcs)
    ok("失敗してやり直す: 2 回目で案内が入る", rcs[1] == 0 and LINK in once["pr"]["body"], rcs)
    ok("失敗してやり直す: 3 回目も図解は 1 つで、本文は増えない", rcs[2] == 0 and len(s["artifacts"]) == 1 and len(s["patches"]) == 1 and s["pr"]["body"] == once["pr"]["body"], (rcs, len(s["patches"])))


def t_marker():
    """案内の失敗"""
    b, e = "<!-- pr-visual:begin -->", "<!-- pr-visual:end -->"
    said = []  # rc=7 のときの stderr。手順書の表と照らす
    for name, body in (("始まりだけ", "x" + b), ("終わりだけ", "x" + e), ("2 組", MARK + "\n" + MARK), ("逆順", e + b)):
        w = ready(body=body)
        ok("案内: 目印が%sなら rc=7 で、本文に書かず URL は出す" % name, w.publish() == 7 and w.out == LINK + "\n" and not w.load()["patches"], w.err)
        said.append(w.err)
    w = ready(body="人が書いた本文\n")
    w.publish("--require-marker")
    said.append(w.err)
    w = ready()
    w.set(fail={"GET pr": [0, 500]})
    ok("案内: 本文を読めなければ rc=7 で、URL は出る", w.publish() == 7 and w.out == LINK + "\n", w.err)
    said.append(w.err)
    w = ready()
    w.set(change={"GET pr:2": {"pr": {"body": 1}}})
    ok("案内: 本文が文字列でなければ rc=7 で、URL は出る", w.publish() == 7 and w.out == LINK + "\n" and "応答の形が違う" in w.err, w.err)
    w = ready()
    w.set(fail={"PATCH pr": 500})
    ok("案内: 本文の更新の失敗は rc=7 で、URL は出る", w.publish() == 7 and w.out == LINK + "\n", w.err)
    said.append(w.err)
    w.set(fail={})
    ok("案内: やり直せばそろう", w.publish() == 0 and LINK in w.load()["pr"]["body"], w.err)
    # 投稿の中の PR の読み取り: 1=前提の照合 2=本文 3=書く直前 4=取り直しの後の書く直前（書き換わらなければ、書いた後の読み直し）
    w = ready()
    w.set(change={"GET pr:3": {"pr": {"body": "人の追記\n" + BODY}}})
    ok("案内: 直前に 1 回書き換わったら、その内容を残して入る", w.publish() == 0 and w.load()["pr"]["body"].startswith("人の追記\n") and LINK in w.load()["pr"]["body"], w.err)
    w = ready()
    w.set(change={"GET pr:3": {"pr": {"body": "1\n" + BODY}}, "GET pr:4": {"pr": {"body": "2\n" + BODY}}, "GET pr:5": {"pr": {"body": "3\n" + BODY}}})
    ok("案内: 続けて書き換わったら rc=7 で、上書きしない", w.publish() == 7 and not w.load()["patches"] and w.out == LINK + "\n", w.err)
    said.append(w.err)
    w = ready()
    w.set(change={"GET pr:4": {"pr": {"body": "別の内容"}}})
    ok("案内: 書いた後の読み直しで内容が違えば rc=7 で、URL は出る", w.publish() == 7 and "読み直すと" in w.err and len(w.load()["patches"]) == 1 and w.out == LINK + "\n" and "上書きした" not in w.err, w.err)
    said.append(w.err)

    # 最後の読み取り（GET pr:3）と書き込みの間に入った編集は防げない。消したことは、本文の編集の履歴から分かる
    LOST, UNSURE, MINE = "別の編集を上書きした", "確かめられなかった", "人だけが知る追記"
    w = ready()
    w.publish()
    done = w.load()["pr"]["body"]
    ok("案内: ふだんの投稿では、上書きの警告を出さない", LOST not in w.err and UNSURE not in w.err and w.load()["log"].count("POST edits") == 1, w.err)
    lost = {"PATCH pr:1": {"pr": {"body": MINE + "\n" + BODY}}}
    edits = lambda *v: {"change": {"POST edits:1": {"edits": list(v)}}}
    for name, kw, rc, yes, no in (
            ("書く直前の編集を消したら、伝えて rc=7", {"change": lost}, 7, (LOST, "編集履歴"), (UNSURE,)),
            ("その後に別の編集が入っても、消したことを伝える", {"change": dict(lost, **{"GET pr:4": {"pr": {"body": "次の追記\n" + done}}})}, 7, (LOST, "読み直すと"), ()),
            ("書き込みの応答だけが返らなくても、消したことを伝える", {"change": lost, "fail": {"PATCH pr": "late"}}, 7, (LOST, "時間切れ"), ()),
            ("消した上に読み直せなくても、消したことを伝える", {"change": lost, "fail": {"GET pr": [0, 0, 0, 500]}}, 7, (LOST, "GitHub から読めない"), ()),
            ("何も消していなければ、応答が返らないことだけを伝える", {"fail": {"PATCH pr": "late"}}, 7, ("更新に失敗した",), (LOST, UNSURE)),
            ("断られた書き込みでは、履歴を読まない", {"fail": {"PATCH pr": 403}}, 7, ("更新に失敗した",), (LOST, UNSURE)),
            ("届いたか分からず履歴にも無ければ、両方を伝える", {"fail": {"PATCH pr": 500}}, 7, ("更新に失敗した", UNSURE), (LOST,)),
            ("履歴を読めないだけなら、成功のまま警告する", {"fail": {"POST edits": 500}}, 0, (UNSURE,), (LOST,)),
            ("履歴の形が違えば、警告する", {"raw": {"POST edits": '{"data": {"repository": null}}'}}, 0, (UNSURE,), (LOST,)),
            ("履歴が JSON でなければ、警告する", {"raw": {"POST edits": "<html>"}}, 0, (UNSURE,), (LOST,)),
            ("書く前の本文が履歴に無ければ、消したと決めつけない", edits(done, "もっと前の本文"), 0, (UNSURE,), (LOST,)),
            ("書いた本文が履歴に無ければ、警告する", edits(BODY), 0, (UNSURE,), (LOST,)),
            ("履歴が空なら、警告する", edits(), 0, (UNSURE,), (LOST,)),
            ("間の版の中身が消されていれば、警告する", edits(done, None, BODY), 0, (UNSURE,), (LOST,))):
        w = ready()
        w.set(**kw)
        got = w.publish(limit=6 if "late" in kw.get("fail", {}).values() else 60)
        s = w.load()
        ok("案内: %s" % name, got == rc and w.out == LINK + "\n" and all(x in w.err for x in yes) and not [x for x in no if x in w.err] and MINE not in w.err
           and s["log"].count("POST edits") == (0 if 403 in kw.get("fail", {}).values() else 1), "rc=%d %s %s" % (got, w.err, s["log"]))
        if rc == 7:
            said.append(w.err)
        if kw == {"change": lost}:
            w.set(change={})
            ok("案内: 消した後に同じ投稿を流しても、本文を書かない", w.publish() == 0 and len(w.load()["patches"]) == 1, w.err)
    words = [k for x in re.findall(r"^\| ([^|]+?) \|", section(read(GUIDE), "### rc=7 の理由と次の行動"), re.M)[1:] for k in re.split("・", x)]
    ok("案内: rc=7 の理由のどれにも、手順書に次の行動がある", words and not [x for x in said if not any(k in x for k in words)], said)
    ok("案内: 手順書に並べた rc=7 の理由が、どれも実際に出る", words and not [k for k in words if not any(k in x for x in said)], words)
    for name, deco in (("囲みの中", "```html\n%s\n```\n"), ("長い囲みの中", "````\n```\n%s\n```\n````\n"), ("行の中の引用", "例は `%s` と書く\n")):
        w = ready(body=deco % MARK + BODY)
        ok("案内: %sの目印は数えない" % name, w.publish("--require-marker") == 0 and w.load()["pr"]["body"].startswith(deco % MARK) and LINK in w.load()["pr"]["body"], w.err)


# ---------------------------------------------------------------- 配線
def read(rel):
    p = os.path.join(ROOT, rel)
    return open(p, encoding="utf-8").read() if os.path.exists(p) else ""


def section(text, head):
    """見出し head で始まる行から、同じか上の段の次の見出しまで（コードの囲みの中は数えない）"""
    out, level, fence = [], 0, ""
    for line in text.split("\n"):
        m = re.match(r"\s*(`{3,}|~{3,})", line)
        if m:
            fence = "" if fence and line.strip().startswith(fence) else fence or m.group(1)
        h = re.match(r"(#+) ", line) if not fence else None
        if level and h and len(h.group(1)) <= level:
            break
        if not level and h and line.startswith(head):
            level = len(h.group(1))
        if level:
            out.append(line)
    return "\n".join(out)


CANON = "shared/skills/design/reference/state-transitions.md"
FRONT = "shared/skills/create-pr/reference/pr-visual-frontend.md"
GUIDE = "shared/skills/create-pr/reference/pr-visual.md"


def t_guide():
    """手順の正典"""
    g = read(GUIDE)
    ok("正典: ある", bool(g))
    block = re.findall(r"```json\n(.*?)```", g, re.S)
    sample = json.loads(block[0]) if block else {}
    files = [entry("src/sales/api/import/handler.ts"), entry("src/sales/domain/dedupe.ts", "added"), entry("src/sales/domain/import-status.ts"), entry("docs/import.md")]
    w = World(files, {"head:src/sales/domain/import-status.ts": "IMPORTING FAILED", "base:src/sales/domain/import-status.ts": "IMPORTING"})
    w.planned("--state-file", "src/sales/domain/import-status.ts")
    ok("正典: データの見本がそのまま描ける", sample and w.build(sample) == 0, w.err)
    cmds = re.findall(r"^python3 <skill>/scripts/pr_visual\.py (\w+) .*$", g, re.M)
    f = read(FRONT)
    block = re.findall(r"```json\n(.*?)```", f, re.S)
    sample = json.loads(block[0]) if block else {}
    w = World([entry("web/pages/orders/OrderPage.tsx"), entry("web/pages/orders/toRows.ts"), entry("web/features/stock/components/StockBadge.tsx", "added"), entry("web/features/stock/useStock.ts", "added"),
               entry("web/features/stock/api/getStock.ts", "added"), entry("web/features/stock/format.ts", "added"), entry("web/components/Badge.tsx"), entry("web/tests/OrderPage.test.tsx")])
    w.planned()
    ok("正典: 画面の見本がそのまま描ける", sample and w.build(sample) == 0 and "名前が切れた" not in w.err and "図に入れていないファイル 1 件" in w.html(), w.err)
    ok("正典: 画面の見本は重ならず、表示と操作の 2 枚が出る", sample and not sum((p.problems() for p in pics(w.html())), []) and "<h3>表示: " in w.html() and "<h3>操作: " in w.html())
    ok("正典: 画面の層の名前と並びが決めたとおり", re.findall(r"^\| (表示|操作) \| ([^|]+?) \|", section(f, "## 層"), re.M) == [("表示", "ルート"), ("表示", "ページ"), ("表示", "ドメイン側のコンポーネント"), ("表示", "共通コンポーネント"), ("操作", "操作"), ("操作", "hook"), ("操作", "API アクセス")], section(f, "## 層")[:400])
    for head, words in (("## 層", ["`web/**/use*`", "規約はディレクトリの割り当てに使う"]), ("## 領域", ["業務の機能ごと", "共通", "最も多く使う機能", "画面の名前が指す機能", "`domain_basis`"]), ("## 変換・定数・型のファイル", ["持つ側の箱", "件数"]),
                        ("## またぐ結合", ["`adapter`", "`internal`", "`shared`", "`place` の箱のファイル"]), ("## 図の出し方", ["表示だけ", "操作だけ", "`omitted.show`", "`omitted.act`", "サーバーの図を 3 枚目から"])):
        s = section(f, head)
        ok("正典: 画面の「%s」に要る決まりがある" % head.strip("# "), s and all(x in s for x in words), [x for x in words if x not in s])
    first = section(g, "## 層の決め方")
    ok("正典: 画面の PR は、規約の層より先に、画面の手順へ回す", 0 < first.find("`./pr-visual-frontend.md`") < first.find("1. repo の規約") and "画面の repo なら「画面" not in g, first[:300])
    ok("正典: 3 つのコマンドの形がある", set(cmds) == {"facts", "build", "publish"}, cmds)
    for line in re.findall(r"^python3 <skill>/scripts/pr_visual\.py .*$", g, re.M):
        line = line.split(" #")[0]
        sub = line.split()[2]
        given = set(re.findall(r"--[a-z0-9-]+", line))
        r = World(files)
        r.run(sub, "--help")
        ok("正典: %s の引数が実物にある" % sub, given and all(o in r.out for o in given), (given, r.out[:300]))
    kinds = section(g, "## 結合の種類")
    rows = {m[0]: m[1:] for m in re.findall(r"^\| `(\w+)` \| ([^|]+?) \| ([^|]+?) \| ([^|]+?) \|", kinds, re.M) if m[0] != "via"}
    line = {"solid": "実線", "dash": "破線", "dot": "点線", "double": "二重線"}
    ok("正典: 結合の種類の表が、図に出る語・線と同じ", rows == {k: (SHORT[k], VIA_WORDS[k], line[SHAPE[k]]) for k in SHORT}, rows)
    for head, words in (
            ("## 手順", ["mktemp -d tmp/pr-visual/", "git show <SHA>:<パス>", "作業ツリーのファイルは読まない", "10 分", "sha256", "--require-marker", "changes_from_plan", "`## 状態の移り変わり`", "`plan_table`"]),
            ("## 計画の選び方", ["`tmp/plan.archived-*.md`", "`tmp/plan.md` が当たらないときだけ", "名前の日時が最も新しい 1 つ", "`tmp/fix-plan*.md` は入れない", "写しの名前は書かない", "`matched`", "`plan`", "`plans`", "`diff`", "`--plan` なしで `facts`"]), ("### topic の PR の計画の集め方", ["tmp/plan.archived-*.md", "--state merged", "リポジトリが同じ", "同じ worktree", "worktree が空", "`source_note`"]),
            ("## 層の決め方", ["repo の規約（`CLAUDE.md`・`AGENTS.md`・`docs/` の設計の文書）が層を名付けている", "4 つをそろえるために足さない", "`layer_basis`", "`infrastructure`・`infra`・`persistence`・`adapters`"]), ("## 領域の決め方", ["repo の規約か検査の設定が、領域の一覧かディレクトリの分け方を書いている", "`domains` を書かない", "`shared`", "`adapter_name`"]),
            ("## またぐ結合の拾い方", ["依存する側 → される側", "Event は、受け取る側が依存する側", "規約が例外として許す結合は、`allowed` に理由を書く"]), ("## 状態と順番の図を出す条件", ["問い 1", "問い 2", "`omitted`", "`../../design/reference/state-transitions.md`"]), ("## 大きな PR", ["12 箱", "lockfile"]),
            ("## スタックの PR", ["`flow.json`", "`other`", "gh stack view --json", "`--visual`"]), ("## 作らない場合", ["文言・依存の版・設定値だけ", "`--visual`"]), ("## 載せ直す場合", ["テストの追加", "守る順番"]), ("## 書かないもの", ["社内の固有名", "オーナーの許可を取って削除する"]),
            ("## 終了コード", ["| 3 |", "| 4 |", "| 6 |", "| 7 |"])):
        s = section(g, head)
        ok("正典: 「%s」に要る決まりがある" % head.strip("# "), s and all(x in s for x in words), [x for x in words if x not in s])


def t_template():
    """雛形"""
    t = read("shared/skills/create-pr/reference/pr-description-template.md")
    tpl = (re.findall(r"^テンプレート構成:\n\n```markdown\n(.*?)^```", t, re.S | re.M) or [""])[0]
    ok("雛形: 目印が 1 組だけある", tpl.count(MARK) == 1 and tpl.count("pr-visual:begin") == 1, tpl[:200])
    ok("雛形: 概要の 1 行に目印が付く", re.search(r"^- \*\*変更点の概要\*\*: .*" + re.escape(MARK) + "$", tpl, re.M) is not None)
    ok("雛形: 目的の種別が無い", "**目的**" not in tpl and "機能追加" not in tpl)
    ok("雛形: 単独の PR の Mermaid の見本が無い", "```mermaid" not in t and "単独の PR の例" not in t)
    ok("雛形: 核の並びが決めたとおり", [x for x in re.findall(r"^(\*\*要するに\*\*|\*\*読む順番\*\*|> \*\*レビューで見てほしい点\*\*|## [^\n]+)", tpl, re.M)][:4] == ["**要するに**", "> **レビューで見てほしい点**", "**読む順番**", "## 📝 PR 概要 📝"], tpl[:400])
    ok("雛形: シリーズの全体像の決まりが残る", all(x in section(t, "## 全体像ブロック") for x in (
        "classDef cur fill:#ffe082,stroke:#f57f17,stroke-width:3px,color:#000", "classDef other fill:#eceff1,stroke:#90a4ae,color:#455a64", "classDef ext fill:#ffffff,stroke:#bdbdbd,stroke-dasharray:4 3,color:#616161",
        "**表（シリーズのみ）**", "**注記（シリーズのみ）**", "series-overview:begin")))
    own = section(t, "## repo のテンプレートがあるとき")
    ok("雛形: 概要の欄が無いテンプレートでの目印の置き場所がある", "概要に当たる欄が無ければ" in own and "冒頭の 3 つの直後" in own, own[:300])
    ok("雛形: 図解への案内は外のページへのリンクの例外", "図解への案内を除く" in section(t, "## 書かないもの"))


def t_wiring():
    """配線"""
    c = read("shared/skills/create-pr/SKILL.md")
    desc = c.split("---")[1] if c else ""
    ok("create-pr: description に --visual がある", "--visual" in desc)
    v = section(c, "## 図解だけを載せる（`--visual`）")
    ok("create-pr: --visual の入口が、PR が既にあるときの停止より前にある", v and 0 < c.index("## 図解だけを載せる") < c.index("## Execution Conditions") and "./reference/pr-visual.md" in v and "Phase 0〜8 を行わ" in v and "当てない" in v, v[:200])
    s65, s66, s8 = section(c, "### Phase 6.5"), section(c, "### Phase 6.6"), section(c, "### Phase 8")
    ok("create-pr: 6.5 の節から Phase 7 へ直行しない", s65 and "Phase 7 へ" not in s65 and s65.count("Phase 6.6 へ進む") >= 3, s65.count("Phase 6.6 へ進む"))
    ok("create-pr: 6.5 を行わない PR も 6.6 を通る", "6.5 を行わない PR も" in s66)
    ok("create-pr: 6.6 が手順の正典と --require-marker を指す", "./reference/pr-visual.md" in s66 and "--require-marker" in s66)
    ok("create-pr: どの終了コードでも Phase 7 へ進む", "どの終了コードでも Phase 7 へ進む" in s66)
    ok("create-pr: 6.6 は gh pr create の後・7 の前", c and c.index("gh pr create \\") < c.index("### Phase 6.5") < c.index("### Phase 6.6") < c.index("### Phase 7"))
    ok("create-pr: 報告に、図解の URL・理由・やり直しの 1 行がある", "図解" in s8 and "/create-pr --visual <PR の URL>" in s8)
    told = next((x for x in s8.split("\n") if x.startswith("- 図解（Phase 6.6）")), "")
    ok("create-pr: 報告に、計画の表との食い違いの行も入れる（スクリプトが出す語と同じ）", "「計画の表と違う」" in told and "計画の表と違う — " in read("shared/skills/create-pr/scripts/pr_visual.py"), told)
    ok("create-pr: 単独の PR の図を本文に入れない", "本文に図を入れない。図解は Phase 6.6" in c and "`./reference/pr-description-template.md` の「全体像ブロック」の形で図を入れる" not in c)
    ok("create-pr: 条件付きで読む表に正典がある", re.search(r"^\| `\./reference/pr-visual\.md` \|.*Phase 6\.6.*--visual", c, re.M) is not None)
    t = read("shared/skills/stack-pr-submit/SKILL.md")
    s55, s56, s6 = section(t, "### 5.5"), section(t, "### 5.6"), section(t, "### 6.")
    ok("stack-pr-submit: 5.5 の節からステップ 6 へ直行しない", s55 and "ステップ 6 へ" not in s55 and "ステップ 5.6 へ進む" in s55)
    ok("stack-pr-submit: 5.6 が新しい PR だけを対象に、正典の手順を行う", "../create-pr/reference/pr-visual.md" in s56 and "新しく作った PR" in s56 and "--require-marker" in s56)
    ok("stack-pr-submit: 1 本の失敗で止めない", "次のレイヤーへ進む" in s56 and "共通の流れ" in s56 and "flow.json" in s56)
    ok("stack-pr-submit: 報告に図解がある", "図解" in s6 and "--visual" in s6)
    ok("stack-pr-submit: 報告に、図解の警告と、計画の表との食い違いの行も入れる", any("「警告:」" in x and "「計画の表と違う」" in x and "図解" in x for x in s6.split("\n")) and "警告: " in read("shared/skills/create-pr/scripts/pr_visual.py"))
    ok("配線: 2 つの skill が、rc=7 の次の行動を手順書の表に任せる", all("rc=7 の理由と次の行動" in x for x in (c, t)))
    i = section(read("shared/skills/implement/SKILL.md"), "### Phase 7")
    ok("implement: 構造が変わった修正の後の載せ直しを案内する", "/create-pr --visual" in i and "載せ直す場合" in i)
    over = section(read("shared/skills/design/reference/phase-details.md"), "## フェーズ 1.5")
    ok("design: 計画の上書きは、写しを残してから行う", "knowledge.py snapshot ./tmp/plan.md" in over and "破棄" not in over, over)
    ok("design: 書いてよい物の例外に、上書きの前の写しがある", "`./tmp/plan.archived-*.md`" in read("shared/skills/design/SKILL.md").split("## 補助ドキュメントへの参照")[0])
    canon = read(CANON)
    head = lambda t: re.findall(r"^\| 番号 \| どこから \|.*\|$", t, re.M)
    first = [x.strip() for x in (head(canon) or [""])[0].strip("|").split("|")]
    ok("状態の表: 正典の列の並びが、ひな形と、図の下の表に合う", len(first) == 9 and set(head(canon)) == set(head(read("shared/skills/design/reference/plan-template.md"))) and len(set(head(canon))) == 1
       and '"%s"' % '", "'.join(first[:8]) in read("shared/skills/create-pr/scripts/pr_visual_draw.py"), first)
    for h, words in (("## いつ書くか", ["同じ 1 件が、時間とともに決まった値の間を移る欄があるか", "2 つとも「はい」"]), ("## 表", ["手動", "自動（時刻）", "自動（出来事）", "（無い）", "（消える）", "どの値でも"]),
                     ("## 抜けの点検", ["終わりでよいか", "失敗・取り消し・時間切れ", "終わりに届くか", "届かない値"]), ("## 欠けの重さ", ["Warning", "`Fix Plan`", "`fix-plan.md`"])):
        ok("状態の表: 正典の「%s」に要る決まりがある" % h.strip("# "), all(x in section(canon, h) for x in words), [x for x in words if x not in section(canon, h)])
    for rel, ref in (("design/SKILL.md", "./reference/state-transitions.md"), ("design/reference/phase-details.md", "./state-transitions.md"), ("design/reference/plan-template.md", "state-transitions.md"),
                     ("review-plan/SKILL.md", "../design/reference/state-transitions.md"), ("state-machine/SKILL.md", "../design/reference/state-transitions.md"), ("create-pr/reference/pr-visual.md", "../../design/reference/state-transitions.md")):
        text = read("shared/skills/" + rel)
        ok("状態の表: %s が正典を指し、列の並びを写していない" % rel, "`%s`" % ref in text and (rel.endswith("plan-template.md") or not head(text)), rel)
    r = next((x for x in read("shared/skills/review-plan/SKILL.md").split("\n") if x.startswith("- [ ] **状態の移り変わり**")), "")
    ok("状態の表: review-plan は、修正計画に当てない", "修正計画には当てない" in r and "`Fix Plan`" in r and "`fix-plan.md`" in r, r)
    sm = read("shared/skills/state-machine/SKILL.md")
    ok("状態の表: /state-machine は後付けの入口で、自動では起動しない", "disable-model-invocation: true" in sm.split("---")[1] and "後付け" in sm and "/plan-lgtm" in sm and "┌" not in sm and "Phase" not in sm, sm[:300])
    # 行番号の参照が、指す行の中身と合っているか（ずれても何も失敗しないため）
    lines = c.split("\n")
    for rel, word in (("shared/skills/series-run/SKILL.md", "`Skill` ツールで呼べない"), ("shared/skills/series-run/reference/stage-type.md", "gh pr create")):
        m = re.search(r"create-pr/SKILL\.md:L(\d+)(?:-(\d+))?", read(rel))
        a = int(m.group(1)) if m else 0
        z = int(m.group(2) or a) if m else 0
        ok("行番号の参照: %s が指す行に「%s」がある" % (rel.split("/")[-1], word), a and word in "\n".join(lines[a - 1:z]), "\n".join(lines[a - 1:z])[:200])


def t_terms():
    """用語"""
    old = ["窓" + "口", "知ら" + "せ", "取り" + "決め", "表の" + "参照", "表を" + "読む", "表に" + "書く"]
    for rel in (GUIDE, "shared/skills/create-pr/scripts/pr_visual.py", "shared/skills/create-pr/scripts/pr_visual_draw.py", "shared/scripts/tests/test-pr-visual.sh"):
        t = read(rel)
        ok("用語: %s に直す前の語が無い" % os.path.basename(rel), t and not [x for x in old if x in t], [(x, t.count(x)) for x in old if x in t])
    w, d = world(eight())
    w.build(d)
    ok("用語: できた HTML に直す前の語が無く、直した語がある", w.html() and not [x for x in old if x in w.html()] and all(x in w.html() for x in ("Adapter", "Event", "インターフェース", "テーブル", "外部キー")))


TESTS = [t_facts, t_five, t_diff, t_big, t_secret, t_noplan, t_escape, t_colors, t_flow, t_kinsoku, t_letters, t_cut, t_layers, t_front, t_globs, t_groups, t_states, t_frames, t_fans, t_swaps, t_transitions, t_sequence, t_domains, t_cross, t_change, t_rule, t_allowed, t_busy, t_stack,
         t_publish, t_seen, t_stale, t_fail, t_marker, t_guide, t_template, t_wiring, t_terms]
for t in TESTS:
    if ONLY in t.__doc__:
        try:
            t()
        except Exception as x:  # 1 組が落ちても残りを回す（Red で全件の失敗を見るため）
            import traceback
            ok("%s: テストが途中で落ちた" % t.__doc__, False, traceback.format_exc()[-700:].replace("\n", " "))
ok("スクリプトが repo に __pycache__ を作らない", cached() == CACHED, cached())
print("%s%d passed, %d failed" % (LABEL, P, F))
sys.exit(1 if F else 0)
PY

status=0
run_with() {
    "$PY_MAIN" "$RUNNER" "$REPO_ROOT" "$BASE" "$1" "[$2] " "${3:-}" || status=1
}
run_with "$PY_MAIN" python3 "${1:-}"
if [ -x /usr/bin/python3 ] && [ "$(/usr/bin/python3 -c 'import sys; print(sys.executable)')" != "$PY_MAIN" ]; then
    run_with /usr/bin/python3 /usr/bin/python3 "${1:-}"
else
    echo "[SKIP] /usr/bin/python3 が別に無いので 1 種だけで回した"
fi
exit "$status"
