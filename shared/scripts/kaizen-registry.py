#!/usr/bin/env python3
"""有効性の確認の登録簿の CLI。

振り返り（series-retro）で採った処置が効いたかを、期間を置いて確かめるための登録簿を読み書きする。
書式・状態・読み手の契約の正典は shared/skills/series-retro/reference/registry.md。

    kaizen-registry.py add    --key K --kind … --action … --place … --class 有効性|採否 --count … --pass …
                              --baseline … --check-date YYYY-MM-DD --deadline YYYY-MM-DD
                              --procedure manual|'script:<パス> [引数…]' --source … [--commit]
    kaizen-registry.py record --id K-n --by … (--verdict 合格|不合格 | --adopted yes|no) --value … [--commit]
    kaizen-registry.py record --id K-n --reviewed-by <slug> [--commit]
    kaizen-registry.py due    [--json]
    kaizen-registry.py list   [--state a,b] [--key K] [--unreviewed] [--json]
    kaizen-registry.py check
    kaizen-registry.py columns                 # 列の並び（テストが正典の表と照らす）

全サブコマンドの前に --file <パス>（既定は環境変数 KAIZEN_REGISTRY）と --today YYYY-MM-DD（テスト用）。

終了コード: 0 成功 / 1 欠け・該当なし / 2 引数不正 / 3 既にある・食い違う / 4 前提が成り立たない /
5 想定外。理由は stderr に 1 行で、先頭に固定の語（欠け: / 引数: / 既にある: / 前提: / 想定外:）を置く。

読み出し（due・list・check）は登録簿を書き換えない。確認日・期日切れはファイルに書かず、読むときに
日付から求める（表示のたびに非公開の repo の追跡ファイルを変えず、due を回さなかった行も拾うため）。

/usr/bin/python3（3.9）でも動かす。標準ライブラリだけを使う。
"""

import argparse
import datetime
import fcntl
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
from typing import NoReturn

COLUMNS = ["ID", "登録キー", "種類", "処置", "置き場", "区分", "何を数えるか", "合格の線", "基準値",
           "確認日", "期日", "手順", "状態", "見直し", "結果", "出典"]
OPTIONAL = ("見直し", "結果")
STORED_STATES = ("待ち", "合格", "不合格", "採用", "不採用")
COMPUTED_STATES = ("確認日", "期日切れ")
CLASSES = ("有効性", "採否")
UNREVIEWED_STATES = ("確認日", "期日切れ", "不合格", "不採用")
# add の引数と列の対応（同じキーの add で中身を照らす列）
ADD_FIELDS = [("kind", "種類"), ("action", "処置"), ("place", "置き場"), ("cls", "区分"),
              ("count", "何を数えるか"), ("pass_line", "合格の線"), ("baseline", "基準値"),
              ("check_date", "確認日"), ("deadline", "期日"), ("procedure", "手順"), ("source", "出典")]
JSON_KEYS = {"ID": "id", "登録キー": "key", "種類": "kind", "処置": "action", "置き場": "place",
             "区分": "class", "何を数えるか": "count", "合格の線": "pass", "基準値": "baseline",
             "確認日": "check_date", "期日": "deadline", "手順": "procedure", "状態": "stored_state",
             "見直し": "reviewed", "結果": "result", "出典": "source"}
DEADLINE_MONTHS = 3
SECTION = "## 行"
HEADER_TEXT = """---
type: Kaizen Registry
title: 有効性の確認の登録簿
description: 振り返りで採った処置が効いたかを、期間を置いて確かめるための登録簿（書き手は kaizen-registry.py だけ）
status: stable
---
# 有効性の確認の登録簿

書式と読み手の契約は gamonges-prompt の shared/skills/series-retro/reference/registry.md。手で書き換えない。

## 行

"""
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
ID_RE = re.compile(r"^K-(\d+)$")


class Fail(Exception):
    def __init__(self, rc, msg):
        super().__init__(msg)
        self.rc = rc
        self.msg = msg


def fail(rc, word, msg) -> NoReturn:
    raise Fail(rc, "%s %s" % (word, msg))


# ------------------------------------------------------------ 日付

def parse_date(text, what) -> datetime.date:
    if not DATE_RE.match(text or ""):
        fail(2, "引数:", "%s が YYYY-MM-DD でない: %s" % (what, text))
    try:
        return datetime.date.fromisoformat(text) if hasattr(datetime.date, "fromisoformat") \
            else datetime.datetime.strptime(text, "%Y-%m-%d").date()
    except ValueError:
        fail(2, "引数:", "%s が日付でない: %s" % (what, text))


def add_months(day, months):
    """月を足す。足した月に同じ日が無ければ、その月の末日にする（1/31 + 1 か月 = 2/28）。"""
    month0 = day.month - 1 + months
    year = day.year + month0 // 12
    month = month0 % 12 + 1
    for d in (day.day, 30, 29, 28):
        try:
            return datetime.date(year, month, min(day.day, d))
        except ValueError:
            continue
    raise AssertionError("unreachable")


# ------------------------------------------------------------ 置き場

def resolve_path(args):
    path = args.file or os.environ.get("KAIZEN_REGISTRY", "")
    if not path:
        fail(4, "前提:", "登録簿の置き場が無い（--file も KAIZEN_REGISTRY も無い）")
    path = os.path.abspath(os.path.expanduser(path))
    if not os.path.isdir(os.path.dirname(path)):
        fail(4, "前提:", "登録簿の置き場が無い（ディレクトリが無い: %s）" % os.path.dirname(path))
    return path


# ------------------------------------------------------------ 読み書き

class Registry:
    def __init__(self, path):
        self.path = path
        self.head = HEADER_TEXT
        self.rows = []
        self.problems = []
        if os.path.exists(path):
            self._parse(open(path, encoding="utf-8").read())

    def _parse(self, text):
        lines = text.split("\n")
        try:
            start = lines.index(SECTION)
        except ValueError:
            self.problems.append("見出し「%s」が無い" % SECTION)
            return
        self.head = "\n".join(lines[:start + 1]) + "\n\n"
        table = [ln for ln in lines[start + 1:] if ln.startswith("|")]
        if len(table) < 2:
            self.problems.append("表が無い")
            return
        header = split_row(table[0])
        if header != COLUMNS:
            self.problems.append("列が正典と違う: %s" % ", ".join(header))
            return
        for ln in table[2:]:
            cells = split_row(ln)
            if len(cells) != len(COLUMNS):
                self.problems.append("セルの数が列と違う行: %s" % ln[:60])
                continue
            self.rows.append(dict(zip(COLUMNS, cells)))

    def text(self):
        out = [self.head.rstrip("\n") + "\n", "| " + " | ".join(COLUMNS) + " |",
               "|" + "---|" * len(COLUMNS)]
        for r in self.rows:
            out.append("| " + " | ".join(r[c] for c in COLUMNS) + " |")
        return "\n".join(out) + "\n"

    def write(self):
        d = os.path.dirname(self.path)
        fd, tmp = tempfile.mkstemp(prefix=".kaizen-registry.", dir=d)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(self.text())
            os.replace(tmp, self.path)
        except BaseException:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise

    def by_id(self, rid):
        for r in self.rows:
            if r["ID"] == rid:
                return r
        return None

    def by_key(self, key):
        for r in self.rows:
            if r["登録キー"] == key:
                return r
        return None

    def next_id(self):
        nums = [int(m.group(1)) for m in (ID_RE.match(r["ID"]) for r in self.rows) if m]
        return "K-%d" % (max(nums) + 1 if nums else 1)


def split_row(line):
    s = line.strip()
    if s.startswith("|"):
        s = s[1:]
    if s.endswith("|"):
        s = s[:-1]
    return [c.strip() for c in s.split("|")]


def require_readable(reg):
    if reg.problems:
        fail(1, "欠け:", "登録簿が読めない（%s）: %s" % ("; ".join(reg.problems), reg.path))


class Lock:
    """登録簿ごとの排他ロック。書き換えとコミットまでを包む。

    ロックファイルは一時ディレクトリに置く（登録簿の隣に置くと、非公開の repo に未追跡のファイルが残る）。"""

    def __init__(self, path):
        digest = hashlib.sha1(os.path.realpath(path).encode("utf-8")).hexdigest()[:16]
        self.f = open(os.path.join(tempfile.gettempdir(), "kaizen-registry-%s.lock" % digest), "a")

    def __enter__(self):
        fcntl.flock(self.f, fcntl.LOCK_EX)
        return self

    def __exit__(self, *exc):
        fcntl.flock(self.f, fcntl.LOCK_UN)
        self.f.close()


# ------------------------------------------------------------ 状態

def effective_state(row, today):
    if row["状態"] != "待ち":
        return row["状態"]
    try:
        check = parse_date(row["確認日"], "確認日")
        deadline = parse_date(row["期日"], "期日")
    except Fail:
        return row["状態"]
    if today > deadline:
        return "期日切れ"
    if today >= check:
        return "確認日"
    return "待ち"


def to_json(row, today):
    out = {JSON_KEYS[c]: row[c] for c in COLUMNS}
    out["state"] = effective_state(row, today)
    return out


# ------------------------------------------------------------ git

def git(repo, *argv):
    return subprocess.run(["git", "-C", repo] + list(argv), stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, universal_newlines=True)


class Committer:
    """--commit の前提を確かめ（書き換えより前）、書き換えの後に登録簿のファイルだけをコミットする。"""

    def __init__(self, path):
        self.path = path
        d = os.path.dirname(path)
        r = git(d, "rev-parse", "--show-toplevel")
        if r.returncode != 0:
            fail(4, "前提:", "登録簿のディレクトリが git の repo でない: %s" % d)
        self.repo = r.stdout.strip()
        self.rel = os.path.relpath(os.path.realpath(path), os.path.realpath(self.repo))

    def precheck(self):
        want = os.environ.get("KAIZEN_REGISTRY_BRANCH") or "main"
        branch = git(self.repo, "branch", "--show-current").stdout.strip()
        if branch != want:
            fail(4, "前提:", "今のブランチ %s が KAIZEN_REGISTRY_BRANCH（%s）と違う" % (branch or "(detached)", want))
        staged = [p for p in git(self.repo, "diff", "--cached", "--name-only").stdout.split("\n") if p]
        others = [p for p in staged if p != self.rel]
        if others:
            fail(4, "前提:", "登録簿のほかに staged の変更がある: %s" % ", ".join(others[:5]))

    def dirty(self):
        return bool(git(self.repo, "status", "--porcelain", "--", self.rel).stdout.strip())

    def commit(self, message):
        r = git(self.repo, "add", "--", self.rel)
        if r.returncode == 0:
            r = git(self.repo, "commit", "-q", "-m", message, "--", self.rel)
        if r.returncode != 0:
            fail(4, "前提:", "コミットに失敗（登録簿は書き換え済みで未コミット。同じ引数でやり直せる）: %s"
                 % (r.stderr.strip().splitlines() or [""])[-1])


# ------------------------------------------------------------ サブコマンド

def check_cell(value, what):
    if "|" in value or "\n" in value or "\r" in value:
        fail(2, "引数:", "%s に | と改行は書けない" % what)
    if not value.strip():
        fail(2, "引数:", "%s が空" % what)
    return value.strip()


def check_procedure(proc):
    if proc == "manual":
        return proc
    if not proc.startswith("script:"):
        fail(2, "引数:", "手順は manual か script:<パス> [引数…]: %s" % proc)
    try:
        words = shlex.split(proc[len("script:"):])
    except ValueError:
        words = []
    if not words or not os.path.isfile(os.path.expanduser(words[0])):
        fail(2, "引数:", "手順の script: のパスが無い: %s" % proc)
    return proc


def cmd_add(args, today):
    values = {}
    for attr, col in ADD_FIELDS:
        values[col] = check_cell(getattr(args, attr), col)
    key = check_cell(args.key, "登録キー")
    if values["区分"] not in CLASSES:
        fail(2, "引数:", "区分は %s のどれか: %s" % ("・".join(CLASSES), values["区分"]))
    check = parse_date(values["確認日"], "確認日")
    deadline = parse_date(values["期日"], "期日")
    if check > deadline:
        fail(2, "引数:", "確認日 %s が期日 %s より後" % (check, deadline))
    limit = add_months(today, DEADLINE_MONTHS)
    if deadline > limit:
        fail(2, "引数:", "期日 %s が登録日から 3 か月（%s）を超える" % (deadline, limit))
    check_procedure(values["手順"])

    path = resolve_path(args)
    committer = Committer(path) if args.commit else None
    with Lock(path):
        reg = Registry(path)
        require_readable(reg)
        existing = reg.by_key(key)
        if existing is not None:
            diff = [col for _, col in ADD_FIELDS if existing[col] != values[col]]
            if diff:
                fail(3, "既にある:", "登録キー %s の %s は %s で、中身が違う: %s"
                     % (key, existing["ID"], "登録済み", "・".join(diff)))
            if committer is not None and committer.dirty():
                committer.precheck()
                print(existing["ID"])
                committer.commit("kaizen: %s を登録（%s）" % (existing["ID"], key))
            else:
                print(existing["ID"])
            return 0
        if committer is not None:
            committer.precheck()
        row = {c: "" for c in COLUMNS}
        row.update(values)
        row["ID"] = reg.next_id()
        row["登録キー"] = key
        row["状態"] = "待ち"
        reg.rows.append(row)
        reg.write()
        print(row["ID"])
        sys.stdout.flush()
        if committer is not None:
            committer.commit("kaizen: %s を登録（%s）" % (row["ID"], key))
    return 0


def cmd_record(args, today):
    path = resolve_path(args)
    slug = value = by = ""
    if args.reviewed_by is not None:
        slug = check_cell(args.reviewed_by, "見直し")
    else:
        if args.value is None or args.by is None:
            fail(2, "引数:", "結果を書くには --value と --by が要る")
        value = check_cell(args.value, "結果の値")
        by = check_cell(args.by, "測った人")
    committer = Committer(path) if args.commit else None
    with Lock(path):
        reg = Registry(path)
        require_readable(reg)
        row = reg.by_id(args.id)
        if row is None:
            fail(1, "欠け:", "ID が無い: %s" % args.id)
        if args.reviewed_by is not None:
            row["見直し"] = "%s %s" % (slug, today.isoformat())
            message = "kaizen: %s を見直し（%s）" % (row["ID"], slug)
        else:
            if row["区分"] == "有効性":
                if args.adopted is not None:
                    fail(2, "引数:", "区分 有効性 の行には --verdict を使う（--adopted は採否の行）")
                if args.verdict not in ("合格", "不合格"):
                    fail(2, "引数:", "区分 有効性 の行には --verdict 合格|不合格 が要る")
                new_state = args.verdict
            else:
                if args.verdict is not None:
                    fail(2, "引数:", "区分 採否 の行には --adopted を使う（--verdict は有効性の行）")
                if args.adopted not in ("yes", "no"):
                    fail(2, "引数:", "区分 採否 の行には --adopted yes|no が要る")
                new_state = "採用" if args.adopted == "yes" else "不採用"
            if row["状態"] != "待ち":
                fail(3, "既にある:", "%s には結果がある（状態 %s）" % (row["ID"], row["状態"]))
            row["状態"] = new_state
            row["結果"] = "%s（%s・%s）" % (value, today.isoformat(), by)
            message = "kaizen: %s を%s" % (row["ID"], new_state)
        if committer is not None:
            committer.precheck()
        reg.write()
        if committer is not None:
            committer.commit(message)
    return 0


def read_rows(args):
    path = resolve_path(args)
    reg = Registry(path)
    require_readable(reg)
    return reg.rows


def print_rows(rows, today, as_json):
    if as_json:
        print(json.dumps([to_json(r, today) for r in rows], ensure_ascii=False))
        return
    for r in rows:
        print("\t".join((r["ID"], effective_state(r, today), r["処置"], r["何を数えるか"])))


def cmd_due(args, today):
    rows = [r for r in read_rows(args) if effective_state(r, today) in COMPUTED_STATES]
    print_rows(rows, today, args.json)
    return 0


def cmd_list(args, today):
    rows = read_rows(args)
    if args.state:
        want = set(s for s in args.state.split(",") if s)
        bad = want - set(STORED_STATES + COMPUTED_STATES)
        if bad:
            fail(2, "引数:", "状態の名前が無い: %s" % "・".join(sorted(bad)))
        rows = [r for r in rows if effective_state(r, today) in want]
    if args.key:
        rows = [r for r in rows if r["登録キー"] == args.key]
    if args.unreviewed:
        rows = [r for r in rows if not r["見直し"] and effective_state(r, today) in UNREVIEWED_STATES]
    print_rows(rows, today, args.json)
    return 0


def cmd_check(args, today):
    path = resolve_path(args)
    reg = Registry(path)
    gaps = list(reg.problems)
    seen_ids, seen_keys = set(), set()
    for r in reg.rows:
        rid = r["ID"] or "(ID なし)"
        for c in COLUMNS:
            if c not in OPTIONAL and not r[c]:
                gaps.append("%s の %s が空" % (rid, c))
        if not ID_RE.match(r["ID"]):
            gaps.append("%s の ID が K-<連番> でない" % rid)
        if r["ID"] in seen_ids:
            gaps.append("%s の ID が重なる" % rid)
        if r["登録キー"] in seen_keys:
            gaps.append("%s の登録キーが重なる: %s" % (rid, r["登録キー"]))
        seen_ids.add(r["ID"])
        seen_keys.add(r["登録キー"])
        if r["状態"] not in STORED_STATES:
            gaps.append("%s の状態が %s のどれでもない: %s" % (rid, "・".join(STORED_STATES), r["状態"]))
        if r["区分"] not in CLASSES:
            gaps.append("%s の区分が %s のどれでもない: %s" % (rid, "・".join(CLASSES), r["区分"]))
        for c in ("確認日", "期日"):
            if not DATE_RE.match(r[c]):
                gaps.append("%s の %s が YYYY-MM-DD でない: %s" % (rid, c, r[c]))
    for g in gaps:
        print("欠け: " + g)
    if gaps:
        print("欠け: %d 件" % len(gaps), file=sys.stderr)
        return 1
    return 0


def cmd_columns(args, today):
    print(",".join(COLUMNS))
    return 0


# ------------------------------------------------------------ 入口

def build_parser():
    p = argparse.ArgumentParser(prog="kaizen-registry.py", description="有効性の確認の登録簿")
    p.add_argument("--file", help="登録簿のパス（既定は KAIZEN_REGISTRY）")
    p.add_argument("--today", help="今日の日付 YYYY-MM-DD（テスト用）")
    sub = p.add_subparsers(dest="command")

    a = sub.add_parser("add")
    a.add_argument("--key", required=True)
    a.add_argument("--kind", required=True)
    a.add_argument("--action", required=True)
    a.add_argument("--place", required=True)
    a.add_argument("--class", dest="cls", required=True)
    a.add_argument("--count", required=True)
    a.add_argument("--pass", dest="pass_line", required=True)
    a.add_argument("--baseline", required=True)
    a.add_argument("--check-date", dest="check_date", required=True)
    a.add_argument("--deadline", required=True)
    a.add_argument("--procedure", required=True)
    a.add_argument("--source", required=True)
    a.add_argument("--commit", action="store_true")

    r = sub.add_parser("record")
    r.add_argument("--id", required=True)
    r.add_argument("--verdict")
    r.add_argument("--adopted")
    r.add_argument("--value")
    r.add_argument("--by")
    r.add_argument("--reviewed-by", dest="reviewed_by")
    r.add_argument("--commit", action="store_true")

    d = sub.add_parser("due")
    d.add_argument("--json", action="store_true")

    li = sub.add_parser("list")
    li.add_argument("--state")
    li.add_argument("--key")
    li.add_argument("--unreviewed", action="store_true")
    li.add_argument("--json", action="store_true")

    sub.add_parser("check")
    sub.add_parser("columns")
    return p


def main(argv):
    parser = build_parser()
    try:
        args = parser.parse_args(argv)
    except SystemExit as e:
        # argparse の rc=2 は「引数不正」と同じ意味なのでそのまま返す
        return 2 if e.code else 0
    if not args.command:
        parser.print_usage(sys.stderr)
        print("引数: サブコマンドが無い", file=sys.stderr)
        return 2
    today = parse_date(args.today, "--today") if args.today else datetime.date.today()
    handler = {"add": cmd_add, "record": cmd_record, "due": cmd_due, "list": cmd_list,
               "check": cmd_check, "columns": cmd_columns}[args.command]
    return handler(args, today)


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Fail as e:
        print(e.msg, file=sys.stderr)
        sys.exit(e.rc)
    except SystemExit:
        raise
    except BaseException as e:  # noqa: BLE001 — 捕まえていない例外は rc=5 にして、rc=1（欠け）と取り違えない
        print("想定外: %s: %s" % (type(e).__name__, e), file=sys.stderr)
        sys.exit(5)
