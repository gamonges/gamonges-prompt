#!/usr/bin/env python3
"""series-run の状態ファイル（series-run.md）に、③の行・その答え・review thread の判断・
外部への返信の下書きを書く CLI。

呼び方と規則の正典は ../SKILL.md の「③の記録」と ../reference/state-format.md。
ここに書くのは実装上の判断だけ。

- 「推奨」と「採択」を別の欄に書く。推奨は書いた後に書き換えない。
- 推奨の前提ごとに確かめた方法（file:・query:・cmd:・未確認）を求め、欠けていれば書かない。
- 投稿者が bot か人かと指摘の SHA は、GitHub の API の応答から取る（gh api の GET だけ）。
- 失敗したら状態ファイルを変えない。CLI 同士は <状態ファイル>.lock の flock で直列にし、
  ロックを知らない書き手（coordinator の Edit）は stat の比較で検出する。

/usr/bin/python3（3.9）でも動かすため、標準ライブラリだけを使い、match 文や `X | None` の
注釈を使わない。3.9 は約 1,000 バイトを超える日本語の行で偽の Non-UTF-8 エラーを出すので、
長い文は短い行に分ける。

gh の時間切れは既定 30 秒（環境変数 SERIES_RECORD_GH_TIMEOUT で秒数を変えられる）。

終了コード: 0 成功 / 2 引数不正・前提の欠け / 3 衝突 / 4 取得元（gh・git）の失敗 / 5 想定外。
rc=1 は使わない（python が捕まえていない例外で返す値と取り違えないため）。
"""

import argparse
import datetime
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile

SECTION_REQ = "ユーザーへの依頼"
SECTION_LIST = "ユーザー向け: 質問と回答の一覧"
SUB_WAITING = "待っているもの"
SUB_ANSWERED = "答えが出たもの"
SUB_THREADS = "thread の判断"
SUB_REPLIES = "外部への返信の下書き"

HEADER8 = ["番号", "種別", "作業単位", "内容", "推奨", "前提と確かめ方", "採択", "状態"]
HEADER6 = ["番号", "種別", "作業単位", "内容", "推奨", "状態"]

AUTO_MARK = "推奨で進めた"
UNCERTAIN_MARK = "（前提に未確認あり）"
UNCONFIRMED = "未確認"
# 読み手（checks・完了の前の確認）がこの語で判定するので、形を固定する。K・段名の実在は見ない。
# 段名の文法は series-sync の series-format.md と同じ。
DECISION_RE = re.compile(r"(直す|直さない（K-[0-9]+）|後の段で配線される（[A-Za-z0-9][A-Za-z0-9_-]*）)\Z")
VERDICTS = ("推奨どおり", "覆した", "推奨なし")

FENCE_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")
FILE_RE = re.compile(r"^file:(.+):L(\d+)(-L(\d+))?$")
NOW_RE = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d(:\d\d)?[+-]\d\d:\d\d\Z")
DATE_RE = re.compile(r"^\d{4}-\d\d-\d\d\Z")
ID_RE = re.compile(r"^Q-(\d+)\Z")
SPLIT_CELL_RE = re.compile(r"(?<!\\)\|")

URL_FORMS = (
    ("discussion", re.compile(r"^https://github\.com/([^/\s]+)/([^/\s]+)/pull/(\d+)#discussion_r(\d+)\Z")),
    ("discussion", re.compile(r"^https://github\.com/([^/\s]+)/([^/\s]+)/pull/(\d+)/files#r(\d+)\Z")),
    ("review", re.compile(r"^https://github\.com/([^/\s]+)/([^/\s]+)/pull/(\d+)#pullrequestreview-(\d+)\Z")),
    ("issue", re.compile(r"^https://github\.com/([^/\s]+)/([^/\s]+)/pull/(\d+)#issuecomment-(\d+)\Z")),
)


class Fail(Exception):
    def __init__(self, rc, msg):
        Exception.__init__(self, msg)
        self.rc = rc
        self.msg = msg


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise Fail(2, "引数: " + message)


# ---------------------------------------------------------------- 引数

def splice_args_file(argv):
    """`--args-file <パス>` を、1 行 1 引数のファイルの中身に差し替える。

    argparse の fromfile_prefix_chars は 3.9 でロケールの文字コードで読み、`@` で始まる値
    （メンションなど）も巻き込むので使わない。
    """
    out = []
    i = 0
    while i < len(argv):
        if argv[i] == "--args-file":
            if i + 1 >= len(argv):
                raise Fail(2, "引数: --args-file にパスが要る")
            try:
                with open(argv[i + 1], encoding="utf-8") as f:
                    lines = f.read().split("\n")
            except (OSError, UnicodeDecodeError) as e:
                raise Fail(2, "引数: --args-file を読めない（%s）" % e)
            while lines and lines[-1] == "":
                lines.pop()
            out.extend(lines)
            i += 2
        else:
            out.append(argv[i])
            i += 1
    return out


def build_parser():
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--state", required=True, help="状態ファイル（series-run.md）のパス")
    common.add_argument("--now", help="記録に書く時刻（ISO 8601。時差つき）")
    dated = argparse.ArgumentParser(add_help=False)
    dated.add_argument("--date", help="記録に書く日付（YYYY-MM-DD。既定は --now の日付）")

    ap = Parser(description="series-run の状態ファイルへの記録（--args-file で 1 行 1 引数のファイルも渡せる）")
    sub = ap.add_subparsers(dest="subcmd")
    sub.required = True

    q = sub.add_parser("question", parents=[common, dated], help="③の行を足す")
    q.add_argument("--unit", required=True)
    q.add_argument("--content", required=True)
    q.add_argument("--recommend")
    q.add_argument("--premise", action="append", default=[])
    q.add_argument("--auto", action="store_true")

    d = sub.add_parser("decide", parents=[common, dated], help="③の答えを書く")
    d.add_argument("--id", required=True)
    d.add_argument("--verdict", required=True, choices=VERDICTS)
    d.add_argument("--adopted")

    t = sub.add_parser("thread", parents=[common], help="review thread の判断を書く")
    t.add_argument("--unit", required=True)
    t.add_argument("--label", required=True)
    t.add_argument("--url", required=True)
    t.add_argument("--decision", required=True)
    t.add_argument("--worktree", required=True)

    r = sub.add_parser("reply", parents=[common], help="外部への返信の下書きを記録する（投稿はしない）")
    r.add_argument("--url", required=True)
    r.add_argument("--body-file", required=True)
    r.add_argument("--premise", action="append", default=[])
    return ap


def check_text(name, value, forbid_mark, strip=True):
    """検査した文を返す。前後の空白は落とす（状態ファイルの読み戻しが落とすので、残すと冪等の比較が崩れる）。"""
    if value is None:
        return None
    if "\n" in value or "\r" in value or "\t" in value:
        raise Fail(2, "引数: 文に改行・タブは書けない（%s）" % name)
    if forbid_mark and AUTO_MARK in value:
        raise Fail(2, "引数: 文に語 %s は書けない（受信箱がこの語で行を拾うため）（%s）" % (AUTO_MARK, name))
    if strip:
        value = value.strip()
    if not value:
        raise Fail(2, "引数: %s が空（空白だけの文は書けない）" % name)
    return value


def resolve_time(args):
    now = args.now
    if now is None:
        now = datetime.datetime.now().astimezone().isoformat(timespec="minutes")
    elif not NOW_RE.match(now):
        raise Fail(2, "引数: --now は時差つきの ISO 8601 で書く（例 2026-12-03T10:00+09:00）")
    else:
        try:
            datetime.datetime.fromisoformat(now)
        except ValueError:
            raise Fail(2, "引数: --now の日時が読めない（%s）" % now)
    args.now = now
    if hasattr(args, "date"):
        if args.date is None:
            args.date = now[:10]
        else:
            ok = DATE_RE.match(args.date) is not None
            if ok:
                try:
                    datetime.date.fromisoformat(args.date)
                except ValueError:
                    ok = False
            if not ok:
                raise Fail(2, "引数: --date は YYYY-MM-DD で書く（%s）" % args.date)


def parse_premise(spec, allow_unconfirmed):
    """`<前提>::<確かめた方法>` を (前提, 見せる確かめた方法, 未確認か) にする。"""
    if "::" not in spec:
        raise Fail(2, "引数: 前提は `<前提>::<確かめた方法>` で書く（--premise）")
    text, method = spec.split("::", 1)
    text, method = text.strip(), method.strip()
    if not text:
        raise Fail(2, "引数: 前提は `<前提>::<確かめた方法>` で書く（前提が空）")
    if method == "":
        raise Fail(2, "引数: 前提「%s」の確かめた方法が空（file:L・query:・cmd:・未確認 のどれか）" % text)
    if method == UNCONFIRMED:
        if not allow_unconfirmed:
            raise Fail(2, "引数: 前提「%s」は未確認（外部へ出す文は全前提を確かめる）" % text)
        return text, UNCONFIRMED, True
    for head in ("query:", "cmd:"):
        if method.startswith(head):
            body = method[len(head):].strip()
            if body:
                return text, "%s %s" % (head, body), False
    m = FILE_RE.match(method)
    if m and m.group(1).strip():
        return text, "file: " + method[len("file:"):].strip(), False
    raise Fail(2, "引数: 前提「%s」の確かめた方法の形が読めない（file:<パス>:L<n>・query:・cmd:・未確認）" % text)


def parse_premises(specs, allow_unconfirmed):
    return [parse_premise(s, allow_unconfirmed) for s in specs]


def premise_cell(premises, sep):
    return sep.join("%s（%s）" % (t, m) for t, m, _ in premises)


def validate(args):
    """状態ファイルにも gh にも触れる前の検査。args に解釈した値を足す。"""
    sub = args.subcmd
    if not os.path.isfile(args.state):
        raise Fail(2, "引数: --state が実在しない（%s）" % args.state)
    for name in ("unit", "content", "recommend", "adopted", "decision", "label", "url", "worktree"):
        if hasattr(args, name):
            setattr(args, name, check_text("--" + name, getattr(args, name), name in ("content", "recommend", "adopted", "unit", "label"),
                                           strip=name != "worktree"))
    for spec in getattr(args, "premise", []):
        check_text("--premise", spec, True)
    resolve_time(args)

    if sub == "question":
        if args.recommend is not None and not args.premise:
            raise Fail(2, "引数: 推奨には前提が 1 つ以上要る（--premise '<前提>::<確かめた方法>'）")
        if args.recommend is None and args.premise:
            raise Fail(2, "引数: 推奨が無いのに前提がある（--recommend を付けるか前提を外す）")
        args.premises = parse_premises(args.premise, True)
        if args.auto:
            if args.recommend is None:
                raise Fail(2, "引数: --auto には推奨が要る")
            if any(u for _, _, u in args.premises):
                raise Fail(2, "引数: 未確認の前提がある推奨では進められない（--auto を外し、1 段目で聞く）")
    elif sub == "decide":
        if not ID_RE.match(args.id):
            raise Fail(2, "引数: --id は Q-<n> の形（<n> は数字）で書く（④の R-<n> は対象外）")
    elif sub == "thread":
        if not DECISION_RE.match(args.decision):
            raise Fail(2, "引数: --decision は 直す・直さない（K-<数字>）・後の段で配線される（<段名>） のどれかの形で書く")
        args.url_form = parse_url(args.url)
    elif sub == "reply":
        if not args.premise:
            raise Fail(2, "引数: 前提が 1 つ以上要る（--premise '<前提>::<確かめた方法>'）")
        args.premises = parse_premises(args.premise, False)
        args.url_form = parse_url(args.url)
        try:
            with open(args.body_file, "rb") as f:
                raw = f.read()
            text = raw.decode("utf-8")
        except (OSError, UnicodeDecodeError) as e:
            raise Fail(2, "引数: --body-file を読めない（%s）" % e)
        if not text.strip():
            raise Fail(2, "引数: --body-file が空（空白だけの本文は書けない）")
        args.body_sha = hashlib.sha256(raw).hexdigest()[:12]
        args.body_path = os.path.abspath(args.body_file)


# ---------------------------------------------------------------- 状態ファイルの解析

def outside_fences(lines):
    """行ごとに、コードの囲みの外なら True（囲みの行そのものは False）。

    series_inbox.py と同じ規則（同じ状態ファイルを 2 つのスクリプトが別の規則で読まない）。
    閉じていない囲みは全部を外とみなす。
    """
    result = []
    fence = None
    for line in lines:
        m = FENCE_RE.match(line)
        if fence is None:
            if m and not (m.group(1)[0] == "`" and "`" in m.group(2)):
                fence = m.group(1)
            result.append(fence is None)
        else:
            if m and m.group(1)[0] == fence[0] and len(m.group(1)) >= len(fence) \
                    and m.group(2).strip() == "":
                fence = None
            result.append(False)
    if fence is not None:
        return [True] * len(lines)
    return result


def find_section(lines, outside, prefix, name, start=0, end=None):
    """囲みの外の見出し `<prefix> <name>` の本文の範囲 (開始, 終了)。次の同じ深さ以上の見出しの前まで。"""
    end = len(lines) if end is None else end
    level = len(prefix)
    begin = None
    for i in range(start, end):
        if not outside[i]:
            continue
        m = re.match(r"^(#{1,6}) (.*)$", lines[i])
        if not m:
            continue
        if begin is not None and len(m.group(1)) <= level:
            return begin, i
        if begin is None and m.group(1) == prefix and m.group(2).strip() == name:
            begin = i + 1
    if begin is None:
        return None
    return begin, end


def split_cells(line):
    parts = SPLIT_CELL_RE.split(line.strip())
    return [c.strip().replace("\\|", "|") for c in parts[1:-1]]


def escape_cell(text):
    return text.replace("|", "\\|")


def render_row(cells):
    return "| " + " | ".join(escape_cell(c) for c in cells) + " |"


class Doc(object):
    """読んだ状態ファイルと、書く場所（節の範囲）。"""

    def __init__(self, text):
        self.lines = text.split("\n")
        self.reparse()

    def reparse(self):
        self.outside = outside_fences(self.lines)

    def span(self, prefix, name, start=0, end=None):
        return find_section(self.lines, self.outside, prefix, name, start, end)

    def need(self, prefix, name, start=0, end=None):
        sp = self.span(prefix, name, start, end)
        if sp is None:
            raise Fail(3, "衝突: 節が読めない（%s %s）" % (prefix, name))
        return sp

    def check_shape(self):
        """見出しの行が 8 列で、書き込み先の節がそろっているか。"""
        req = self.need("##", SECTION_REQ)
        header = None
        for i in range(*req):
            if self.outside[i] and self.lines[i].strip().startswith("|"):
                header = split_cells(self.lines[i])
                break
        if header == HEADER6:
            raise Fail(3, "衝突: 旧い表（6 列）なので今までどおり手で書く（新しいシリーズから使う）")
        if header != HEADER8:
            raise Fail(3, "衝突: 節が読めない（## %s の表の見出しの行）" % SECTION_REQ)
        self.need("###", SUB_THREADS)
        self.need("###", SUB_REPLIES)
        lst = self.need("##", SECTION_LIST)
        self.need("###", SUB_WAITING, *lst)
        self.need("###", SUB_ANSWERED, *lst)

    def table_rows(self):
        """(行番号, セル) の並び。見出しの行・区切りの行は除く。"""
        req = self.need("##", SECTION_REQ)
        rows = []
        for i in range(*req):
            line = self.lines[i].strip()
            if not self.outside[i] or not line.startswith("|"):
                continue
            cells = split_cells(line)
            is_header = bool(cells) and cells[0] == "番号"
            is_separator = set("".join(cells)) <= set("-: ")
            if is_header or is_separator:
                continue
            rows.append((i, cells))
        return rows

    def list_span(self, sub):
        lst = self.need("##", SECTION_LIST)
        return self.need("###", sub, *lst)

    def append_table_row(self, row):
        req = self.need("##", SECTION_REQ)
        last = None
        for i in range(*req):
            if self.outside[i] and self.lines[i].strip().startswith("|"):
                last = i
        self.lines[last + 1:last + 1] = [row]
        self.reparse()

    def append_to(self, span, entries):
        """節の最後の内容の行の後に足す。節が空なら、空行・足す行・（後ろに続くなら）空行にする。"""
        begin, end = span
        last = None
        for i in range(end - 1, begin - 1, -1):
            if self.lines[i].strip():
                last = i
                break
        if last is None:
            new = [""] + entries
            if end < len(self.lines):
                new.append("")
            self.lines[begin:end] = new
        else:
            self.lines[last + 1:last + 1] = entries
        self.reparse()

    def prepend_to(self, span, entries):
        begin, end = span
        first = None
        for i in range(begin, end):
            if self.lines[i].strip():
                first = i
                break
        if first is None:
            self.append_to(span, entries)
            return
        self.lines[first:first] = entries
        self.reparse()

    def drop_question_lines(self, qid):
        """一覧の両方の小節から、行頭が `- <qid>（` の行と、それに続く字下げの行を消す。"""
        head = "- %s（" % qid
        for sub in (SUB_WAITING, SUB_ANSWERED):
            begin, end = self.list_span(sub)
            i = begin
            while i < end:
                if self.lines[i].startswith(head):
                    j = i + 1
                    while j < end and re.match(r"^(  |\t)", self.lines[j]):
                        j += 1
                    del self.lines[i:j]
                    end -= j - i
                    continue
                i += 1
            self.reparse()

    def set_timestamp(self, now):
        if not self.lines or self.lines[0].strip() != "---":
            return
        for i in range(1, len(self.lines)):
            if self.lines[i].strip() == "---":
                return
            if self.lines[i].startswith("timestamp:"):
                self.lines[i] = "timestamp: " + now
                return

    def text(self):
        lines = self.lines
        if lines and lines[-1] != "":
            lines = lines + [""]
        return "\n".join(lines)


# ---------------------------------------------------------------- 読み書き（ロック・変化の検出）

def signature(st):
    return (st.st_mtime_ns, st.st_size, st.st_ino)


class Lock(object):
    """<状態ファイル>.lock を flock で取る。読みから置き換えまでをこの中で行う。"""

    def __init__(self, path):
        self.path = path + ".lock"
        self.f = None

    def __enter__(self):
        self.f = open(self.path, "a")
        fcntl.flock(self.f, fcntl.LOCK_EX)
        return self

    def __exit__(self, *exc):
        fcntl.flock(self.f, fcntl.LOCK_UN)
        self.f.close()


def read_state(path):
    """読む前の fstat を控え、読み終えた後の stat と比べる。違えば衝突（読む間に入った手の編集）。"""
    fd = os.open(path, os.O_RDONLY)
    with os.fdopen(fd, "rb") as f:
        before = signature(os.fstat(f.fileno()))
        data = f.read()
    if signature(os.stat(path)) != before:
        raise Fail(3, "衝突: 読んだ後に変わった（状態ファイルを読み直して同じコマンドをやり直す）")
    return data.decode("utf-8"), before


def write_state(path, text, before):
    """一時ファイルの準備を終えた後、置き換えの直前にもう一度 stat を比べる。"""
    d = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".series-record-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        os.chmod(tmp, os.stat(path).st_mode & 0o777)
        if signature(os.stat(path)) != before:
            raise Fail(3, "衝突: 読んだ後に変わった（状態ファイルを読み直して同じコマンドをやり直す）")
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.remove(tmp)


# ---------------------------------------------------------------- 取得元（gh・git）

def parse_url(url):
    for kind, rx in URL_FORMS:
        m = rx.match(url)
        if m:
            return kind, m.group(1), m.group(2), m.group(3), m.group(4), url
    raise Fail(2, "引数: URL の形が読めない（#discussion_r・/files#r・#pullrequestreview-・#issuecomment-）")


def gh_timeout():
    try:
        return float(os.environ.get("SERIES_RECORD_GH_TIMEOUT", "30"))
    except ValueError:
        return 30.0


def gh_get(path):
    """`gh api <path>` の GET だけ。成功は rc だけで決める（gh は失敗でも stdout に JSON を出す）。"""
    try:
        p = subprocess.run(["gh", "api", path], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           universal_newlines=True, timeout=gh_timeout())
    except subprocess.TimeoutExpired:
        raise Fail(4, "取得元: gh api %s が時間切れ" % path)
    except OSError as e:
        raise Fail(4, "取得元: gh を起動できない（%s）" % e)
    if p.returncode != 0:
        detail = (p.stderr.strip().split("\n") or [""])[0]
        raise Fail(4, "取得元: gh api %s が失敗（rc=%d）: %s" % (path, p.returncode, detail))
    try:
        data = json.loads(p.stdout)
    except ValueError:
        raise Fail(4, "取得元: gh api %s の応答が JSON でない" % path)
    if not isinstance(data, dict):
        raise Fail(4, "取得元: gh api %s の応答がオブジェクトでない" % path)
    return data


def fetch_comment(form):
    """(投稿者の login, bot|人, 指摘の SHA の欄) を、API の応答から取る。"""
    kind, owner, repo, num, cid, _ = form
    if kind == "discussion":
        path = "repos/%s/%s/pulls/comments/%s" % (owner, repo, cid)
        url_key, tail = "pull_request_url", "/repos/%s/%s/pulls/%s" % (owner, repo, num)
    elif kind == "review":
        path = "repos/%s/%s/pulls/%s/reviews/%s" % (owner, repo, num, cid)
        url_key, tail = "pull_request_url", "/repos/%s/%s/pulls/%s" % (owner, repo, num)
    else:
        path = "repos/%s/%s/issues/comments/%s" % (owner, repo, cid)
        url_key, tail = "issue_url", "/repos/%s/%s/issues/%s" % (owner, repo, num)
    data = gh_get(path)
    user = data.get("user")
    if not isinstance(user, dict) or not isinstance(user.get("login"), str) or not user["login"]:
        raise Fail(4, "取得元: gh api %s の応答に user が無い" % path)
    got = data.get(url_key)
    if not isinstance(got, str) or not got.lower().endswith(tail.lower()):
        raise Fail(4, "取得元: gh api %s の応答の PR が URL の PR と合わない（%s）" % (path, got))
    login = user["login"]
    utype = user.get("type")
    if utype == "Bot" or login.endswith("[bot]"):
        kind_cell = "bot"
    elif utype in ("User", "Organization"):
        kind_cell = "人"
    else:
        raise Fail(4, "取得元: gh api %s の応答の user.type が無い・想定外（%r）" % (path, utype))
    if kind == "discussion":
        sha = data.get("original_commit_id")
        if not isinstance(sha, str) or not sha:
            raise Fail(4, "取得元: gh api %s の応答に original_commit_id が無い" % path)
        sha_cell = sha[:12]
    elif kind == "review":
        sha = data.get("commit_id")
        sha_cell = sha[:12] if isinstance(sha, str) and sha else "指摘の SHA なし（review）"
    else:
        sha_cell = "指摘の SHA なし（issue comment）"
    return login, kind_cell, sha_cell


def git_head12(worktree):
    try:
        p = subprocess.run(["git", "-C", worktree, "rev-parse", "HEAD"], stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, universal_newlines=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise Fail(4, "取得元: git -C %s rev-parse HEAD を実行できない（%s）" % (worktree, e))
    head = p.stdout.strip()
    if p.returncode != 0 or not re.match(r"^[0-9a-f]{12,}$", head):
        raise Fail(4, "取得元: git -C %s rev-parse HEAD が失敗（rc=%d）" % (worktree, p.returncode))
    return head[:12]


# ---------------------------------------------------------------- サブコマンド

def strip_mark(text):
    return text[len(UNCERTAIN_MARK):] if text.startswith(UNCERTAIN_MARK) else text


def next_question_number(rows):
    top = 0
    for _, cells in rows:
        m = ID_RE.match(cells[0]) if cells else None
        if m:
            top = max(top, int(m.group(1)))
    return top + 1


def do_question(doc, args):
    rows = doc.table_rows()
    want_rec = args.recommend if args.recommend is not None else ""
    for _, cells in rows:
        if len(cells) != 8 or not ID_RE.match(cells[0]):
            continue
        if cells[2] != args.unit or cells[3] != args.content or cells[6] != "" or cells[7] == "取り下げ":
            continue
        if args.auto:
            same = cells[7].startswith(AUTO_MARK + "（")
        else:
            same = cells[7] in ("未提示", "未回答")
        if same and strip_mark(cells[4]) == want_rec:
            sys.stderr.write("既にある: %s（書いていない）\n" % cells[0])
            return cells[0], False
        raise Fail(3, "衝突: 同じ問いが別の形で残っている（%s・%s）。扱いは SKILL.md の③の記録"
                   % (cells[0], cells[7]))
    qid = "Q-%d" % next_question_number(rows)
    marked = any(u for _, _, u in args.premises)
    if args.recommend is None:
        rec_cell, prem_cell, prem_list = "", "", ""
    else:
        rec_cell = (UNCERTAIN_MARK if marked else "") + args.recommend
        prem_cell = premise_cell(args.premises, "／")
        prem_list = premise_cell(args.premises, "・")
    state = "%s（%s）" % (AUTO_MARK, args.date) if args.auto else "未提示"
    doc.append_table_row(render_row([qid, "③", args.unit, args.content, rec_cell, prem_cell, "", state]))
    head = "- %s（%s）: %s" % (qid, args.unit, args.content)
    if args.auto:
        line = "%s → %s（%s）: %s ／ 前提: %s。確かめるか覆すなら %s で答える" % (
            head, AUTO_MARK, args.date, rec_cell, prem_list, qid)
        doc.prepend_to(doc.list_span(SUB_ANSWERED), [line])
    elif args.recommend is None:
        doc.append_to(doc.list_span(SUB_WAITING), [head + " ／ 推奨なし"])
    else:
        doc.append_to(doc.list_span(SUB_WAITING), ["%s ／ 推奨: %s ／ 前提: %s" % (head, rec_cell, prem_list)])
    return qid, True


def replace_cells(line, updates):
    """行のセルのうち updates（添字 → 文）だけを差し替える。ほかのセルは書いてある文字のまま残す。"""
    parts = SPLIT_CELL_RE.split(line)
    for idx, text in updates.items():
        parts[idx + 1] = " %s " % escape_cell(text)
    return "|".join(parts)


def do_decide(doc, args):
    target = None
    for i, cells in doc.table_rows():
        if cells and cells[0] == args.id:
            target = (i, cells)
            break
    if target is None:
        raise Fail(2, "引数: %s は表に無い" % args.id)
    i, cells = target
    if len(cells) != 8:
        raise Fail(3, "衝突: %s の行の列が 8 でない（%d 列。手で直してからやり直す）" % (args.id, len(cells)))
    state, adopted_now = cells[7], cells[6]
    if state == "取り下げ":
        raise Fail(3, "衝突: %s は取り下げた行" % args.id)
    if state.startswith("回答済み") or adopted_now != "":
        raise Fail(3, "衝突: %s には既に答えがある" % args.id)
    rec = strip_mark(cells[4])
    verdict = args.verdict
    if verdict == "推奨なし":
        if rec:
            raise Fail(2, "引数: %s には推奨がある（推奨どおり か 覆した で答える）" % args.id)
        if not args.adopted:
            raise Fail(2, "引数: 推奨なし には --adopted が要る")
        adopted = args.adopted
    else:
        if not rec:
            raise Fail(2, "引数: %s には推奨が無い（推奨なし で答える）" % args.id)
        if verdict == "覆した":
            if not args.adopted:
                raise Fail(2, "引数: 覆した には --adopted が要る")
            adopted = args.adopted
        else:
            if args.adopted is not None and args.adopted != rec:
                raise Fail(2, "引数: 推奨と違う採択は 覆した で書く")
            adopted = rec
    new_state = "回答済み（%s%s）" % (args.date, "・覆した" if verdict == "覆した" else "")
    was_auto = state.startswith(AUTO_MARK + "（")
    unit, content = cells[2], cells[3]
    doc.lines[i] = replace_cells(doc.lines[i], {6: adopted, 7: new_state})
    head = "- %s（%s）: %s → 採択: %s" % (args.id, unit, content, adopted)
    if verdict == "推奨なし":
        line = head + "（推奨なし）"
    elif was_auto:
        word = "推奨を確かめた" if verdict == "推奨どおり" else "覆した"
        line = "%s（推奨: %s・%s（%s））" % (head, rec, word, args.date)
    else:
        line = "%s（推奨: %s・%s）" % (head, rec, verdict)
    doc.reparse()
    doc.drop_question_lines(args.id)
    doc.prepend_to(doc.list_span(SUB_ANSWERED), [line])
    return args.id


def do_thread(doc, args):
    login, kind, sha = fetch_comment(args.url_form)
    head = git_head12(args.worktree)
    line = "- %s・%s | thread %s: %s・投稿者 %s（%s）・指摘の SHA %s・判断の時点の HEAD %s・%s" % (
        args.unit, args.label, args.url, args.decision, login, kind, sha, head, args.now)
    doc.append_to(doc.need("###", SUB_THREADS), [line])


def do_reply(doc, args):
    login, kind, _ = fetch_comment(args.url_form)
    line = "- 返信先 %s: 投稿者 %s（%s）・前提: %s・本文 %s（sha256 %s）・%s" % (
        args.url, login, kind, premise_cell(args.premises, "／"), args.body_path, args.body_sha, args.now)
    doc.append_to(doc.need("###", SUB_REPLIES), [line])


def run(args):
    validate(args)
    # 状態ファイルが symlink でも、置き換えがリンクを潰さないよう、ロック・読み・書きを実体のパスで行う
    path = os.path.realpath(args.state)
    with Lock(path):
        text, before = read_state(path)
        doc = Doc(text)
        doc.check_shape()
        out = None
        if args.subcmd == "question":
            out, wrote = do_question(doc, args)
            if not wrote:
                return out
        elif args.subcmd == "decide":
            do_decide(doc, args)
        elif args.subcmd == "thread":
            do_thread(doc, args)
        else:
            do_reply(doc, args)
        doc.set_timestamp(args.now)
        write_state(path, doc.text(), before)
        return out


def main(argv):
    try:
        args = build_parser().parse_args(splice_args_file(argv))
        out = run(args)
        if out:
            sys.stdout.write(out + "\n")
        return 0
    except Fail as e:
        sys.stderr.write(e.msg + "\n")
        return e.rc
    except SystemExit:
        raise
    except BaseException as e:
        sys.stderr.write("想定外: %s: %s\n" % (type(e).__name__, e))
        return 5


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
