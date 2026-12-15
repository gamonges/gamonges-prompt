#!/usr/bin/env python3
"""シリーズの契約 series.md を検査・描画し、各 PR の本文の全体像を同期する。

契約の正典は ../reference/series-format.md。ここに書くのは実装上の判断だけ。

/usr/bin/python3（3.9）でも動かすため、標準ライブラリだけを使い、match 文や
`X | None` の注釈を使わない。3.9 は約 1,000 バイトを超える日本語の行で偽の
Non-UTF-8 エラーを出すので、メッセージは短い行に分ける。
"""

import argparse
import datetime
import fcntl
import hashlib
import itertools
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import unicodedata
from collections import Counter, defaultdict
from contextlib import ExitStack, contextmanager
from pathlib import Path, PurePosixPath

BEGIN = "<!-- series-overview:begin -->"
END = "<!-- series-overview:end -->"
# 異体字セレクタ U+FE0F の有無に依らず拾うため、地図の絵文字 U+1F5FA までで判定する
HEADING_PREFIX = "## \U0001F5FA"
BODY_LIMIT = 65536
# status が未登録の PR を探す件数の上限（gh pr list --limit）
PR_LIST_LIMIT = 100

STAGE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]*$")
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
STEP_ID_RE = re.compile(r"^[A-Za-z]+-?[0-9]+[a-z]?$")
STEP_NUM_RE = re.compile(r"^[0-9]+$")
PLACEHOLDER_RE = re.compile(r"\{\{([^{}]*)\}\}")
# 行頭のノードの定義だけを拾う。辺の行（A --> B["…"]）の中の定義は拾わない
NODE_DEF_RE = re.compile(r"^\s*([A-Za-z][A-Za-z0-9_]*)\s*[\[\(\{>]")
FENCE_RE = re.compile(r"^(`{3,}|~{3,})(.*)$")

STAGE_COLUMNS = ["段", "リポジトリ", "含むステップ", "base", "順序",
                 "worktree", "ブランチ", "PR"]
# 段の型（任意の列「型」）。空は pr と同じ。kaizen-draft は PR を持たない段（下書き・提案を出す）
STAGE_TYPES = ("", "pr", "kaizen-pr", "kaizen-draft")
NO_PR_TYPE = "kaizen-draft"


def has_no_pr(stage):
    """PR を持たない段（型 kaizen-draft）か。register の候補・write の引き継ぎ・check・status で同じ判定を使う。"""
    return stage.get("型", "") == NO_PR_TYPE

PROGRESS_HEADER = ("| 段 | リポジトリ | PR | 状態 | レビュー"
                   " | 未解決スレッド | ブランチ |")

MSG_HEADING_ONLY = ("heading-only: 目印の無い全体像がある。"
                    "--migrate で置き換えられる")
MSG_MARKERS = "markers: 目印が 1 組でない（手で直す）"
MSG_MIGRATE = ("migrate: 全体像の見出しの後に --- の行が無いか、"
               "間に別の ## 見出しがある")
MSG_TOO_LONG = "too-long: 置き換えた本文が 65536 字を超える"


class SeriesError(Exception):
    pass


class BodyError(Exception):
    pass


# ---------------------------------------------------------------- 解析

def split_lines(text):
    return text.split("\n")


def fence_open(line):
    """囲みの開始の行なら囲みの印（``` や ~~~）を、でなければ None を返す。

    CommonMark では、バッククォートの囲みの info string はバッククォートを含められない
    （```foo``` で始まる行はインラインのコードで、囲みを開始しない）。
    """
    m = FENCE_RE.match(line)
    if m is None or (m.group(1)[0] == "`" and "`" in m.group(2)):
        return None
    return m.group(1)


def scan_fences(lines):
    """行ごとの「囲みの外か」（囲みの行そのものは False）と、閉じていない囲みの印を返す。"""
    result = []
    fence = None
    for line in lines:
        if fence is None:
            fence = fence_open(line)
            result.append(fence is None)
        else:
            m = FENCE_RE.match(line)
            if m and m.group(1)[0] == fence[0] and len(m.group(1)) >= len(fence) \
                    and m.group(2).strip() == "":
                fence = None
            result.append(False)
    return result, fence


def outside_fences(lines):
    """行ごとに、コードの囲みの外なら True（囲みの行そのものは False）。

    本文の終わりまで閉じていない囲みがあれば、すべて True にする（囲みの後ろにある
    既存のブロックを見落として 2 つ目を足すより、囲みの中の目印を数える方が安全なため）。
    """
    result, fence = scan_fences(lines)
    if fence is not None:
        return [True] * len(lines)
    return result


def heading_indexes(lines):
    """コードの囲みの外にある `## ` 見出しの (行番号, 見出し名)。

    完成形の中にも `## 🗺️` があるため、囲みを追わずに数えると節が切れる。
    """
    outside = outside_fences(lines)
    return [(i, line[3:].strip()) for i, line in enumerate(lines)
            if outside[i] and line.startswith("## ")]


def section_span(lines, name):
    """節の本文の範囲 [start, end)（見出しの次の行から次の見出しの前まで）。"""
    heads = heading_indexes(lines)
    for k, (i, title) in enumerate(heads):
        if title == name:
            end = heads[k + 1][0] if k + 1 < len(heads) else len(lines)
            return i + 1, end
    return None


def parse_frontmatter(lines):
    fm = {}
    if not lines or lines[0].strip() != "---":
        return fm, 0
    for i in range(1, len(lines)):
        if lines[i].strip() == "---":
            return fm, i + 1
        if ":" in lines[i]:
            key, _, value = lines[i].partition(":")
            fm[key.strip()] = value.strip()
    return fm, 0


def split_row(line):
    s = line.strip()
    if s.startswith("|"):
        s = s[1:]
    if s.endswith("|"):
        s = s[:-1]
    # GFM の表では、セルの中の | を \| と書く。\| は区切りにせず、セルの文字列のまま持つ
    return [c.strip() for c in re.split(r"(?<!\\)\|", s)]


def parse_table(lines, span):
    """節の中の最初の表を (見出しの列, 行のリスト, 表の範囲) で返す。"""
    if span is None:
        return None
    start, end = span
    i = start
    while i < end and not lines[i].lstrip().startswith("|"):
        i += 1
    if i >= end:
        return None
    j = i
    while j < end and lines[j].lstrip().startswith("|"):
        j += 1
    header = split_row(lines[i])
    rows = [split_row(line) for line in lines[i + 2:j]]
    return header, rows, (i, j)


class Series(object):
    def __init__(self, path, text):
        self.path = path
        self.text = text
        self.lines = split_lines(text)
        self.fm, _ = parse_frontmatter(self.lines)
        self.stages = []
        self.emphasis = {}
        self.template = None
        self.errors = []
        self._parse()

    def _parse(self):
        table = parse_table(self.lines, section_span(self.lines, "段"))
        if table is None:
            self.errors.append("## 段 の表が無い")
        else:
            header, rows, _ = table
            missing = [c for c in STAGE_COLUMNS if c not in header]
            if missing:
                self.errors.append("## 段 の表に列が無い: " + ", ".join(missing))
            else:
                for row in rows:
                    if len(row) > len(header):
                        # 見出しの無いセルは持てず、register・write の書き直しで消えるので止める
                        self.errors.append("## 段 の行のセルが見出しより多い: 段 "
                                           + row[header.index("段")])
                        continue
                    # 必須でない列も行ごとに持つ（register・write が表を書き直すときに消さないため）
                    self.stages.append(dict(zip(header, row + [""] * len(header))))
        table = parse_table(self.lines, section_span(self.lines, "強調"))
        if table is not None:
            _, rows, _ = table
            for row in rows:
                if len(row) < 2:
                    continue
                nodes = [n.strip() for n in row[1].split(",") if n.strip()]
                self.emphasis[row[0]] = nodes
        self.template = extract_template(self.lines)
        if self.template is None:
            self.errors.append("## 全体像 に ````markdown の囲みが無い")

    def stage(self, name):
        for s in self.stages:
            if s["段"] == name:
                return s
        return None


def extract_template(lines):
    span = section_span(lines, "全体像")
    if span is None:
        return None
    start, end = span
    for i in range(start, end):
        if lines[i].startswith("````markdown"):
            for j in range(i + 1, len(lines)):
                if lines[j].rstrip() == "````":
                    return "\n".join(lines[i + 1:j])
            return None
    return None


def load(path):
    with open(path, encoding="utf-8") as f:
        return Series(path, f.read())


def mermaid_nodes(template):
    """mermaid の囲みの中でノードを定義した順の ID。"""
    nodes = []
    inside = False
    for line in split_lines(template):
        if not inside:
            if line.strip().startswith("```mermaid"):
                inside = True
            continue
        if line.strip().startswith("```"):
            inside = False
            continue
        m = NODE_DEF_RE.match(line)
        if m and m.group(1) not in nodes and m.group(1) not in (
                "classDef", "class", "flowchart", "graph", "subgraph", "end"):
            nodes.append(m.group(1))
    return nodes


# ---------------------------------------------------------------- 検査

def duplicate_prs(stages):
    """同じ (リポジトリ, PR) を持つ段の組を、問題の文として返す（register の twin の検査と同じ規則）。"""
    seen = {}
    problems = []
    for s in stages:
        if not s["PR"]:
            continue
        key = (s["リポジトリ"], s["PR"])
        if key in seen:
            problems.append("%s#%s が段 %s と段 %s の 2 つにある"
                            % (key[0], key[1], seen[key], s["段"]))
        else:
            seen[key] = s["段"]
    return problems


def check(series):
    errors = list(series.errors)
    if not series.fm.get("outline"):
        errors.append("frontmatter に outline が無い")
    if scan_fences(series.lines)[1] is not None:
        errors.append("閉じていないコードの囲みがある")
    if section_span(series.lines, "進捗") is None:
        errors.append("## 進捗 の節が無い（status が書く先）")
    names = [s["段"] for s in series.stages]
    for s in series.stages:
        name = s["段"]
        if not STAGE_RE.match(name):
            errors.append("段名が文法に合わない: " + name)
        if not REPO_RE.match(s["リポジトリ"]):
            errors.append("段 %s のリポジトリが owner/repo でない" % name)
        if s["PR"] and not s["PR"].isdigit():
            errors.append("段 %s の PR が数字でない" % name)
        typ = s.get("型", "")
        if typ not in STAGE_TYPES:
            errors.append("段 %s の型が %s のどれでもない（空も可）: %s"
                          % (name, "・".join(t for t in STAGE_TYPES if t), typ))
        elif has_no_pr(s) and s["PR"]:
            errors.append("段 %s は型 %s（PR を持たない段）なのに PR がある: %s" % (name, NO_PR_TYPE, s["PR"]))
    for name in set(names):
        if names.count(name) > 1:
            errors.append("段名が重複している: " + name)
    errors.extend(duplicate_prs(series.stages))
    template = series.template
    if template is None:
        return errors
    first = next((l for l in split_lines(template) if l.strip()), "")
    if not first.startswith(HEADING_PREFIX):
        errors.append("完成形の最初の行が ## 🗺️ 全体像 で始まらない")
    if "series-overview:" in template:
        errors.append("完成形に目印の文字列がある")
    classes = [l for l in split_lines(template) if l.strip() == "{{classes}}"]
    if len(classes) != 1:
        errors.append("{{classes}} の行が 1 つでない（%d 個）" % len(classes))
    elif template.count("{{classes}}") != 1:
        errors.append("{{classes}} が行の途中にある（行単独で書く）")
    for m in PLACEHOLDER_RE.finditer(template):
        token = m.group(1)
        if token in ("this", "classes"):
            continue
        kind, sep, stage = token.partition(":")
        if not sep or kind not in ("pr", "num", "mark", "prcell"):
            errors.append("未知の置換子: {{%s}}" % token)
        elif stage not in names:
            errors.append("置換子が存在しない段を指す: {{%s}}" % token)
    for name in names:
        if "{{mark:%s}}" % name not in template:
            errors.append("段 %s の {{mark:%s}} が無い（表に載らない）"
                          % (name, name))
    defined = mermaid_nodes(template)
    owner = {}
    for stage, nodes in series.emphasis.items():
        if stage not in names:
            errors.append("## 強調 の段が ## 段 に無い: " + stage)
        for node in nodes:
            if node not in defined:
                errors.append("段 %s のノード %s が mermaid の行頭で"
                              "定義されていない" % (stage, node))
            if node in owner and owner[node] != stage:
                errors.append("ノード %s が 2 つの段（%s・%s）にある"
                              % (node, owner[node], stage))
            owner.setdefault(node, stage)
    for name in names:
        if not series.emphasis.get(name):
            errors.append("段 %s の ## 強調 にノードが無い（PR に黄色が出ない）" % name)
    for s in series.stages:
        for step in re.split(r"[・,、\s]+", s["含むステップ"]):
            if STEP_ID_RE.match(step):
                pattern = r"(?<![A-Za-z0-9])%s(?![A-Za-z0-9])" % re.escape(step)
            elif STEP_NUM_RE.match(step):
                # 数字だけでは PR 番号や順序に当たるので、plan.md のステップ名の形で探す
                pattern = r"ステップ\s*%s(?![0-9])" % step
            else:
                continue
            if re.search(pattern, template):
                errors.append("完成形に計画の内部 ID がある: " + step)
    return errors


# ---------------------------------------------------------------- 描画

def short_repo(repo):
    return repo.split("/", 1)[1]


def render_block(series, target):
    t = series.stage(target)
    if t is None:
        raise SeriesError("段が無い: " + target)
    defined = mermaid_nodes(series.template)

    def pr_ref(stage, label):
        s = series.stage(stage)
        if not s["PR"]:
            return None
        if s["リポジトリ"] == t["リポジトリ"]:
            return "#" + s["PR"]
        repo = short_repo(s["リポジトリ"]) if label else s["リポジトリ"]
        return repo + "#" + s["PR"]

    def replace(m):
        token = m.group(1)
        if token == "this":
            return "#" + t["PR"] if t["PR"] else "（未作成）"
        kind, _, stage = token.partition(":")
        if kind == "mark":
            return "👉" if stage == target else ""
        if kind == "num":
            return pr_ref(stage, True) or "未作成"
        ref = pr_ref(stage, False)
        if ref is None:
            return "（未作成）"
        if kind == "prcell" and stage == target:
            return "**" + ref + "**"
        return ref

    out = []
    for line in split_lines(series.template):
        if line.strip() == "{{classes}}":
            indent = line[:len(line) - len(line.lstrip())]
            cur = [n for n in defined if n in series.emphasis.get(target, [])]
            other = [n for n in defined
                     if any(n in nodes for st, nodes in series.emphasis.items()
                            if st != target)]
            if cur:
                out.append("%sclass %s cur" % (indent, ",".join(cur)))
            if other:
                out.append("%sclass %s other" % (indent, ",".join(other)))
            continue
        out.append(PLACEHOLDER_RE.sub(replace, line))
    while out and not out[-1].strip():
        out.pop()
    while out and not out[0].strip():
        out.pop(0)
    return "\n".join([BEGIN] + out + ["", "---", END])


def apply_block(body, block, migrate):
    """本文に全体像のブロックを当てる。(新しい本文, insert|replace|migrate)。

    目印の外はバイト単位で変えない。当てられないときは BodyError。
    """
    body = body or ""
    # 行末を行ごとに保つ（LF と CRLF が混ざった本文でも、目印の外の行末を変えない）。
    # 足すブロックと区切りの行は、本文に CRLF が 1 つでもあれば CRLF にする
    raw = body.splitlines(True)
    eol = "\r\n" if "\r\n" in body else "\n"
    lines = [l.rstrip("\r\n") for l in raw]
    ends_of = [l[len(s):] for l, s in zip(raw, lines)]
    outside = outside_fences(lines)
    begins = [i for i, l in enumerate(lines) if outside[i] and l.strip() == BEGIN]
    ends = [i for i, l in enumerate(lines) if outside[i] and l.strip() == END]
    block_lines = [l + eol for l in block.split("\n")]

    def join(head, mid, tail_from):
        # head は元の行（行末つき）、mid は新しく足す行、tail_from 以降は元の行のまま
        return "".join(raw[:head]) + "".join(mid) + "".join(raw[tail_from:])

    if begins or ends:
        if len(begins) != 1 or len(ends) != 1 or begins[0] > ends[0]:
            raise BodyError(MSG_MARKERS)
        e = ends[0]
        block_end = block_lines[:-1] + [block_lines[-1].rstrip("\r\n") + ends_of[e]]
        result = join(begins[0], block_end, e + 1)
        action = "replace"
    else:
        heads = [i for i, l in enumerate(lines)
                 if outside[i] and l.startswith(HEADING_PREFIX)]
        if heads and not migrate:
            raise BodyError(MSG_HEADING_ONLY)
        if heads:
            h = heads[0]
            stop = None
            # 古い図の mermaid の front-matter（---）や囲みの中の ## では止めない
            for k in range(h + 1, len(lines)):
                if not outside[k]:
                    continue
                if lines[k].strip() == "---":
                    stop = k
                    break
                if lines[k].startswith("## "):
                    break
            if stop is None:
                raise BodyError(MSG_MIGRATE)
            block_end = block_lines[:-1] + [block_lines[-1].rstrip("\r\n") + ends_of[stop]]
            result = join(h, block_end, stop + 1)
            action = "migrate"
        elif body == "":
            result = block.replace("\n", eol)
            action = "insert"
        elif lines[0].startswith("ref "):
            first = raw[0] if ends_of[0] else raw[0] + eol
            if len(lines) > 1 and lines[1].strip() == "":
                # ref の後の空行は目印の外の行なので、空白を含めてそのまま残す
                head = first + raw[1]
                if not ends_of[1]:
                    head += eol
                rest = raw[2:]
            else:
                head = first + eol
                rest = raw[1:]
            result = head + "".join(block_lines) + eol + "".join(rest)
            action = "insert"
        else:
            result = "".join(block_lines) + eol + body
            action = "insert"
    if len(result) > BODY_LIMIT:
        raise BodyError(MSG_TOO_LONG)
    return result, action


# ---------------------------------------------------------------- 書き込み

class Lock(object):
    """series.md の隣の .lock を flock で取る。読み・書き換え・書き込みをこの中で行う。"""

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


def atomic_write(path, text):
    # ロックを取らない読み手（check・render・plan）が書きかけを読まないよう、置き換えで書く
    d = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".series-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        # mkstemp は 0600 で作るので、置き換えで元の権限を失わないよう写す
        mode = os.stat(path).st_mode & 0o777 if os.path.exists(path) else 0o644
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.remove(tmp)


def read_text(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def format_row(cells):
    return "| " + " | ".join(cells) + " |"


def replace_stage_table(text, stages):
    lines = split_lines(text)
    _, _, (i, j) = parse_table(lines, section_span(lines, "段"))
    header = split_row(lines[i])
    rows = []
    for s in stages:
        rows.append(format_row([s.get(c, "") for c in header]))
    return "\n".join(lines[:i + 2] + rows + lines[j:])


def replace_section(text, name, body_lines):
    lines = split_lines(text)
    span = section_span(lines, name)
    if span is None:
        return text
    start, end = span
    return "\n".join(lines[:start] + body_lines + lines[end:])


def section_lines(text, name):
    lines = split_lines(text)
    span = section_span(lines, name)
    if span is None:
        return None
    return lines[span[0]:span[1]]


def set_frontmatter(text, key, value):
    lines = split_lines(text)
    _, end = parse_frontmatter(lines)
    for i in range(1, max(end - 1, 1)):
        if lines[i].split(":", 1)[0].strip() == key:
            lines[i] = "%s: %s" % (key, value)
            return "\n".join(lines)
    if end:
        lines.insert(end - 1, "%s: %s" % (key, value))
    return "\n".join(lines)


def cmd_register(args):
    # 表のセルに書く値なので、表を壊す文字（| と改行）を受け付けない
    for name, value in (("--branch", args.branch), ("--worktree", args.worktree or "")):
        if "|" in value or "\n" in value:
            print("error: %s に | か改行がある: %s" % (name, value))
            return 1
    if not args.branch.strip():
        # detached HEAD では空になる。空のブランチ列の段すべてに当たるので受け付けない
        print("error: --branch が空")
        return 1
    if not REPO_RE.match(args.repo):
        print("error: --repo が owner/repo でない: " + args.repo)
        return 1
    with Lock(args.series):
        series = load(args.series)
        if series.errors:
            for e in series.errors:
                print("error: " + e)
            return 1
        refused_mixed = False
        if args.stage:
            row = series.stage(args.stage)
            if row is None:
                print("error: 段が無い: " + args.stage)
                return 1
            if row["リポジトリ"] != args.repo:
                print("conflict: 段 %s のリポジトリは %s（%s ではない）"
                      % (args.stage, row["リポジトリ"], args.repo))
                return 3
            if has_no_pr(row):
                print("conflict: 段 %s は型 %s（PR を持たない段）なので PR を登録しない" % (args.stage, NO_PR_TYPE))
                return 3
            candidates = [row]
        else:
            # PR を持たない段（kaizen-draft）は候補にしない。/create-pr は --stage なしで呼ぶので、
            # 同じリポジトリ・同じ worktree の下書きの段に PR が入りうる
            repo_stages = [s for s in series.stages if s["リポジトリ"] == args.repo]
            mixed = any(has_no_pr(s) for s in repo_stages)
            same = [s for s in repo_stages if not has_no_pr(s)]
            candidates = [s for s in same
                          if s["ブランチ"] == args.branch or s["PR"] == str(args.pr)]
            matched = bool(candidates)
            if not candidates:
                candidates = [s for s in same if not s["PR"]]
            if args.worktree:
                narrowed = [s for s in candidates if s["worktree"] == args.worktree]
                if narrowed:
                    candidates = narrowed
                elif mixed and not matched:
                    # 改善の段が混ざるリポジトリでは推測で段を選ばない。下書きの段の worktree から
                    # 打った・worktree の列が空（handoff）のときに、別の worktree の段へ PR を付けないため
                    candidates = []
                    refused_mixed = True
            elif mixed and not matched:
                candidates = []
                refused_mixed = True
        if len(candidates) != 1:
            if refused_mixed:
                print("ambiguous: %s には PR を持たない段（%s）が混ざるので、ブランチか worktree で"
                      "段が 1 つに決まらないときは登録しない。--stage で段を指定する" % (args.repo, NO_PR_TYPE))
            elif not candidates:
                print("ambiguous: 候補なし（%s の空いた段が無い）" % args.repo)
            else:
                print("ambiguous: 段が 1 つに決まらない。候補:")
                for s in candidates:
                    print("  %s %s ブランチ=%s PR=%s" % (
                        s["段"], s["リポジトリ"], s["ブランチ"] or "-",
                        s["PR"] or "-"))
            return 3
        row = candidates[0]
        pr = str(args.pr)
        twin = [s for s in series.stages if s is not row
                and s["リポジトリ"] == args.repo and s["PR"] == pr]
        if twin:
            print("conflict: %s#%s は段 %s に登録済み" % (args.repo, pr, twin[0]["段"]))
            return 3
        if row["PR"] and row["PR"] != pr:
            print("conflict: 段 %s には PR #%s が登録済み" % (row["段"], row["PR"]))
            return 3
        if row["ブランチ"] and row["ブランチ"] != args.branch:
            print("conflict: 段 %s のブランチは %s" % (row["段"], row["ブランチ"]))
            return 3
        before = dict(row)
        row["PR"] = pr
        row["ブランチ"] = args.branch
        if not row["worktree"] and args.worktree:
            row["worktree"] = args.worktree
        label = "段 %s %s#%s" % (row["段"], args.repo, pr)
        if row == before:
            print("unchanged: " + label)
            return 0
        atomic_write(args.series, replace_stage_table(series.text, series.stages))
        print("registered: %s（ブランチ %s）" % (label, args.branch))
        return 0


def cmd_write(args):
    draft = load(args.from_)
    errors = check(draft)
    if errors:
        for e in errors:
            print("error: " + e)
        return 1
    drop = set(args.drop or [])
    with Lock(args.series):
        if not os.path.exists(args.series):
            atomic_write(args.series, draft.text)
            print("written: " + args.series)
            return 0
        cur = load(args.series)
        if cur.errors:
            for e in cur.errors:
                print("error: 今の series.md: " + e)
            return 1
        conflicts = []
        inherited = []
        dropped = []
        reset = []
        for row in draft.stages:
            old = cur.stage(row["段"])
            if old is None:
                continue
            if old["リポジトリ"] != row["リポジトリ"]:
                if old["PR"]:
                    conflicts.append("段 %s のリポジトリが変わった（%s → %s）が、PR %s#%s が登録済み"
                                     % (row["段"], old["リポジトリ"], row["リポジトリ"],
                                        old["リポジトリ"], old["PR"]))
                elif old["ブランチ"]:
                    # 古いリポジトリのブランチなので、新しいリポジトリの行には引き継がない
                    reset.append("段 %s のブランチ %s（%s のもの）を引き継がない"
                                 % (row["段"], old["ブランチ"], old["リポジトリ"]))
                continue
            if has_no_pr(row) and old["PR"]:
                conflicts.append("段 %s を型 %s（PR を持たない段）にするが、PR %s#%s が登録済み"
                                 % (row["段"], NO_PR_TYPE, old["リポジトリ"], old["PR"]))
                continue
            took = []
            # worktree は series-init の持ち分なので、引き継がずに下書きの値（空を含む）を書く。
            # ブランチ・PR は register の持ち分なので、古い写しでの上書きを止める
            for col in ("ブランチ", "PR"):
                if not row[col]:
                    if old[col]:
                        row[col] = old[col]
                        took.append(col)
                elif old[col] and old[col] != row[col]:
                    conflicts.append("段 %s の %s が今の値（%s）と違う: %s"
                                     % (row["段"], col, old[col], row[col]))
            if took:
                inherited.append("%s（%s）" % (row["段"], "・".join(took)))
        for old in cur.stages:
            if draft.stage(old["段"]) is not None or not old["PR"]:
                continue
            ref = "%s %s#%s" % (old["段"], old["リポジトリ"], old["PR"])
            if old["段"] in drop:
                dropped.append(ref)
            else:
                conflicts.append("下書きに無い段に PR が登録済み: " + ref)
        # 下書きの check は引き継ぐ前の表に当たるので、引き継いだ後の表でもう一度見る
        conflicts.extend(duplicate_prs(draft.stages))
        if conflicts:
            for c in conflicts:
                print("conflict: " + c)
            return 3
        text = replace_stage_table(draft.text, draft.stages)
        for name in ("進捗", "メモ"):
            body = section_lines(cur.text, name)
            if body is None:
                continue
            if section_span(split_lines(text), name) is not None:
                text = replace_section(text, name, body)
            else:
                # ## メモ は人の任意の節なので、下書きに無くても今の内容を残す
                # （## 進捗 は check が下書きにも求めるので、ここには来ない）
                text = text.rstrip("\n") + "\n\n## " + name + "\n" + "\n".join(body)
        # timestamp は status の持ち分で、引き継いだ ## 進捗 の取得時刻と対になる
        if cur.fm.get("timestamp"):
            text = set_frontmatter(text, "timestamp", cur.fm["timestamp"])
        atomic_write(args.series, text)
    print("written: " + args.series)
    for item in inherited:
        print("inherited: " + item)
    for item in reset:
        print("reset: " + item)
    for item in dropped:
        print("dropped: " + item)
    return 0


# ---------------------------------------------------------------- GitHub

def gh(args):
    proc = subprocess.run(["gh"] + args, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, check=False)
    if proc.returncode != 0:
        # plan の理由は 1 行 1 件で出すので、複数行の stderr を 1 行にまとめる
        err = " ".join(proc.stderr.decode("utf-8", "replace").split())
        raise RuntimeError("gh %s: %s" % (" ".join(args[:3]), err))
    try:
        return json.loads(proc.stdout.decode("utf-8"))
    except ValueError:
        raise RuntimeError("gh %s: JSON でない応答" % " ".join(args[:3]))


def get_pull(repo, number):
    return gh(["api", "repos/%s/pulls/%s" % (repo, number)])


GRAPHQL = ("query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r)"
           "{pullRequest(number:$n){state isDraft mergedAt headRefName"
           " baseRefName reviewDecision reviewThreads(first:100)"
           "{totalCount nodes{isResolved}}}}}")


def pull_state(pull):
    if pull.get("merged_at"):
        return "merged"
    if pull.get("state") == "closed":
        return "closed"
    return "draft" if pull.get("draft") else "open"


def now_iso():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


# ---------------------------------------------------------------- 引き継ぎ（読み取り専用）

HANDOFF_PR = ("repository", "pullRequest")
HANDOFF_PR_QUERY = "repository(owner:$o,name:$r){pullRequest(number:$n){%s}}"
HANDOFF_VARS = "$o:String!,$r:String!,$n:Int!"
HANDOFF_PAGE = "pageInfo{hasNextPage endCursor}"
HANDOFF_REVIEWS = "nodes{id state body commit{oid} url} " + HANDOFF_PAGE
HANDOFF_COMMENTS = "nodes{id url body} " + HANDOFF_PAGE
HANDOFF_THREADS = "nodes{id isResolved comments(first:20){%s}} %s" % (HANDOFF_COMMENTS, HANDOFF_PAGE)
HANDOFF_QUERIES = {
    "First": "query HandoffFirst(%s){%s}" % (HANDOFF_VARS, HANDOFF_PR_QUERY % (
        "headRefOid reviews(first:100){%s} reviewThreads(first:100){%s}" %
        (HANDOFF_REVIEWS, HANDOFF_THREADS))),
    "Head": "query HandoffHead(%s){%s}" % (HANDOFF_VARS, HANDOFF_PR_QUERY % "headRefOid"),
    "Reviews": "query HandoffReviews(%s,$after:String!){%s}" % (
        HANDOFF_VARS, HANDOFF_PR_QUERY % ("reviews(first:100,after:$after){%s}" % HANDOFF_REVIEWS)),
    "Threads": "query HandoffThreads(%s,$after:String!){%s}" % (
        HANDOFF_VARS, HANDOFF_PR_QUERY % ("reviewThreads(first:100,after:$after){%s}" % HANDOFF_THREADS)),
    "Comments": ("query HandoffComments($id:ID!,$after:String!){node(id:$id)"
                 "{... on PullRequestReviewThread{comments(first:100,after:$after){%s}}}}"
                 % HANDOFF_COMMENTS),
}
OID_RE = re.compile(r"[0-9a-fA-F]{40}")


def full_oid(value):
    return value.lower() if isinstance(value, str) and OID_RE.fullmatch(value) else None


def quote(value):
    encoded = json.dumps(value, ensure_ascii=False, default=str)
    return "".join(ascii(char)[1:-1] if unicodedata.category(char)[0] in "CZ"
                   and char != " " else char for char in encoded)


def field(data, *path):
    for key in path:
        data = data.get(key) if isinstance(data, dict) else None
    return data


class HandoffResponse:
    def __init__(self, payload=None, rc=0, stderr="", problem=None, roots=()):
        self.data = field(payload, "data")
        self.errors = []
        errors = field(payload, "errors")
        if isinstance(payload, dict) and "errors" in payload and not isinstance(errors, list):
            self.errors.append(((), "GraphQL errors の形式不正"))
        for error in errors if isinstance(errors, list) else ():
            path = field(error, "path")
            localized = isinstance(path, list) and path and any(
                tuple(path[:min(len(path), len(root))]) == root[:len(path)] for root in roots)
            message = field(error, "message") or "GraphQL エラー"
            if rc:
                message = f"gh rc={rc} {message}"
            self.errors.append((tuple(path) if localized else (), message))
        if problem:
            self.errors.append(((), problem))
        if rc and not self.errors:
            self.errors.append(((), "gh rc=%s %s" % (rc, stderr)))

    def problems(self, path, delegated_indexes=()):
        messages = []
        for error_path, reason in self.errors:
            shared = min(len(path), len(error_path))
            if any(type(actual) is not type(expected) or actual != expected
                   for actual, expected in zip(error_path[:shared], path[:shared])):
                continue
            tail = error_path[len(path):]
            if (len(tail) >= 3 and tail[0] == "nodes" and tail[2] == "comments"
                    and type(tail[1]) is int and tail[1] in delegated_indexes):
                continue
            messages.append("%s %s" % (".".join(map(str, error_path)), reason) if error_path else reason)
        return messages


def handoff_query(operation, key, after=None, parent=None):
    if operation == "Comments":
        args = ["-f", "id=" + parent]
        roots = [("node", "comments")]
    else:
        repo, number = key
        owner, name = repo.split("/")
        args = ["-f", "o=" + owner, "-f", "r=" + name, "-F", "n=" + number]
        roots = [HANDOFF_PR + (field_name,) for field_name in {
            "First": ("headRefOid", "reviews", "reviewThreads"), "Head": ("headRefOid",),
            "Reviews": ("reviews",), "Threads": ("reviewThreads",),
        }[operation]]
    if after is not None:
        args += ["-f", "after=" + after]
    try:
        proc = subprocess.run(["gh", "api", "graphql", "-f", "query=" + HANDOFF_QUERIES[operation]] + args,
                              capture_output=True, check=False)
    except (OSError, ValueError) as error:
        return HandoffResponse(problem=str(error))
    stderr = proc.stderr.decode("utf-8", "replace").strip()
    try:
        payload = json.loads(proc.stdout)
    except (ValueError, RecursionError):
        return HandoffResponse(problem="JSON 不正（gh rc=%d） %s" % (proc.returncode, stderr))
    return HandoffResponse(payload, proc.returncode, stderr, roots=roots)


class HandoffConnection:
    def __init__(self):
        self.nodes = {}
        self.unconfirmed_nodes = []
        self.pages = 0
        self.problems = []
        self.cursors = set()
        self.after = None

    def add(self, node):
        identity = field(node, "id")
        if not isinstance(identity, str) or not identity:
            self.problems.append("ノードの ID 欠落")
            if isinstance(node, dict):
                self.unconfirmed_nodes.append(node)
        elif self.nodes.setdefault(identity, node) != node:
            self.problems.append("同じ ID の内容が不一致 %s" % identity)
            self.unconfirmed_nodes.append(node)

    def read(self, connection, problems, visit=None, embedded=False):
        self.problems.extend(problems)
        nodes = field(connection, "nodes")
        if not isinstance(nodes, list):
            self.problems.append("接続または nodes 未取得・形式不正")
            return
        self.pages += 1
        for index, node in enumerate(nodes):
            if visit is None:
                self.add(node)
            else:
                visit(index, node)
        info = field(connection, "pageInfo")
        has_next = field(info, "hasNextPage")
        cursor = field(info, "endCursor")
        if not isinstance(has_next, bool) or (not has_next and "endCursor" not in info):
            self.problems.append("pageInfo 形式不正")
        elif has_next:
            if not isinstance(cursor, str) or not cursor:
                self.problems.append("カーソル欠落")
            elif cursor not in self.cursors:
                if embedded and self.after is not None:
                    self.problems.append("親の再登場時にコメントのカーソルが不一致")
                else:
                    self.cursors.add(cursor)
                    self.after = cursor
            elif not embedded:
                self.problems.append("カーソル循環")
        elif not embedded:
            self.after = None

    def more(self):
        return self.after is not None and not self.problems


class HandoffReviews:
    def __init__(self):
        self.before = self.after = None
        self.head_problems = []
        self.reviews = HandoffConnection()
        self.threads = HandoffConnection()
        self.comments = defaultdict(HandoffConnection)
        self.comments_without_parent = []

    def read_head(self, response):
        path = HANDOFF_PR + ("headRefOid",)
        problems = response.problems(path)
        oid = full_oid(field(response.data, *path))
        self.head_problems.extend(problems or ([] if oid else ["headRefOid 未取得・形式不正"]))
        return oid if not problems else None

    def read_reviews(self, response):
        path = HANDOFF_PR + ("reviews",)

        def visit(index, node):
            self.reviews.add(node)
            if isinstance(node, dict) and not (isinstance(node.get("state"), str)
                                              and isinstance(node.get("body"), str)):
                self.reviews.problems.append(f"レビュー nodes[{index}] の状態・本文が不明")

        self.reviews.read(field(response.data, *path), response.problems(path), visit)

    def read_threads(self, response):
        path = HANDOFF_PR + ("reviewThreads",)
        connection = field(response.data, *path)
        nodes = field(connection, "nodes")
        delegated = set()
        if isinstance(nodes, list):
            delegated = {index for index, node in enumerate(nodes) if isinstance(node, dict)}

        def visit(index, node):
            identity = field(node, "id")
            if not isinstance(identity, str) or not identity:
                self.threads.add(node)
                if index not in delegated:
                    return
                comments = HandoffConnection()
                self.comments_without_parent.append(comments)
            else:
                self.threads.add({"id": identity, "isResolved": node.get("isResolved")})
                comments = self.comments[identity]
            child = path + ("nodes", index, "comments")
            comments.read(field(node, "comments"), response.problems(child), embedded=True)

        self.threads.read(connection, response.problems(path, delegated), visit)

    def summary(self):
        approvals = sum(node.get("state") == "APPROVED" and isinstance(node.get("body"), str)
                        and bool(node["body"].strip()) for node in self.reviews.nodes.values())
        resolutions = Counter(node.get("isResolved") if isinstance(node.get("isResolved"), bool) else None
                              for node in self.threads.nodes.values())
        comments = HandoffConnection()
        for child in itertools.chain(self.comments.values(), self.comments_without_parent):
            for node in child.nodes.values():
                comments.add(node)
            comments.unconfirmed_nodes.extend(child.unconfirmed_nodes)
        return approvals, resolutions, comments


def fetch_handoff_reviews(key):
    result = HandoffReviews()
    first = handoff_query("First", key)
    result.before = result.read_head(first)
    result.read_reviews(first)
    result.read_threads(first)
    while result.reviews.more():
        result.read_reviews(handoff_query("Reviews", key, result.reviews.after))
    while result.threads.more():
        result.read_threads(handoff_query("Threads", key, result.threads.after))
    for parent, connection in result.comments.items():
        while connection.more():
            page = handoff_query("Comments", key, connection.after, parent)
            path = ("node", "comments")
            connection.read(field(page.data, *path), page.problems(path))
    result.after = result.read_head(handoff_query("Head", key))
    return result


def print_connection(name, connection):
    state = ("部分取得" if connection.pages else "未取得") if connection.problems else "取得完了"
    print("  %s %s ページ%d 既知%d%s" % (name, state, connection.pages, len(connection.nodes),
          " 理由 " + quote(connection.problems) if connection.problems else ""))


def print_handoff_reviews(key, stages, result):
    approvals, resolutions, comments = result.summary()
    incomplete_comments = result.threads.problems or comments.problems or any(
        child.problems for child in result.comments.values())
    stable = result.before is not None and result.before == result.after
    version = "版不明" if not (result.before and result.after) else "一致" if stable else "再確認"
    print("%s %s#%s 取得時点 %s head=%s → %s %s" % (
        ", ".join(stages), *key, now_iso(), result.before or "不明", result.after or "不明", version))
    if result.head_problems:
        print("  対象版", quote(result.head_problems))
    print("  %s本文付き承認%d  %sスレッド%d（解決%d・未解決%d・不明%d）  %s行コメント%d" % (
        "レビュー総数保留・既知 " if result.reviews.problems else "", approvals,
        "スレッド総数保留・既知 " if result.threads.problems else "", len(result.threads.nodes),
        resolutions[True], resolutions[False], resolutions[None],
        "行コメント総数保留・既知 " if incomplete_comments else "", len(comments.nodes)))
    print_connection("レビュー", result.reviews)
    print_connection("スレッド", result.threads)
    approvals_by_revision = Counter()
    for node in [*result.reviews.nodes.values(), *result.reviews.unconfirmed_nodes]:
        identity = node.get("id")
        oid = full_oid(field(node, "commit", "oid"))
        revision = "版不明" if not oid or version == "版不明" else (
            "現行" if oid == result.before else "旧版") if stable else "再確認"
        body = node.get("body")
        confirmed = isinstance(identity, str) and result.reviews.nodes.get(identity) is node
        if confirmed and node.get("state") == "APPROVED" and isinstance(body, str) and body.strip():
            approvals_by_revision[revision] += 1
        if not confirmed:
            revision += "・集計保留"
        print("  review %s %s %s %s %s 引用%s" % (quote(identity or "ID不明"), quote(node.get("state")), revision,
              oid or "不明", quote(node["url"]) if node.get("url") else "URL不明",
              quote(body) if isinstance(body, str) and body.strip() else "（空本文・本文不明）"))
    if approvals_by_revision:
        print("  承認本文の版別件数", quote(dict(approvals_by_revision)))
    for parent, child in result.comments.items():
        resolved = field(result.threads.nodes, parent, "isResolved")
        status = "解決" if resolved is True else "未解決" if resolved is False else "不明"
        print_connection(f"行コメント 親 {quote(parent)} {status}", child)
    for child in result.comments_without_parent:
        print_connection("行コメント 親 ID不明", child)
    for node in comments.nodes.values():
        print("  comment %s %s 引用%s" % (quote(node["id"]), quote(node.get("url")), quote(node.get("body"))))
    for node in comments.unconfirmed_nodes:
        print("  comment %s 集計保留 %s 引用%s" % (quote(node.get("id") or "ID不明"),
                                                  quote(node.get("url")), quote(node.get("body"))))
    if comments.problems:
        print("  行コメント", quote(comments.problems))
    return stable and not (result.reviews.problems or incomplete_comments)


HANDOFF_CONTINUATIONS = ("段", "作業単位", "工程の記録")
HANDOFF_SPLITS = frozenset("表の分断 " + name for name in HANDOFF_CONTINUATIONS)


def table_separator(cells):
    return all(re.fullmatch(r":?-{3,}:?", cell) for cell in cells)


def handoff_tables(lines, names):
    outside, unclosed = scan_fences(lines)
    heads = [(i, line[3:].strip()) for i, line in enumerate(lines) if outside[i] and line.startswith("## ")]
    spans = defaultdict(list)
    for (start, name), (end, _) in zip(heads, heads[1:] + [(len(lines), "")]):
        if name in names:
            spans[name].append((start, end))
    tables = {}
    problems = []
    if unclosed:
        problems.append((None, len(lines), "閉じていないコードの囲み"))
    for name in names:
        if len(spans[name]) != 1:
            problems.append((None, spans[name][-1][0] + 1 if spans[name] else 1, "節の欠落・重複 " + name))
            continue
        start, end = spans[name][0]
        end = next((i for i in range(start + 1, end)
                    if outside[i] and re.match(r"^#{3,6} ", lines[i])), end)
        for i in range(start + 1, end):
            if outside[i] and lines[i].lstrip().startswith("|"):
                parsed = parse_table(lines, (i, end))
                header, rows, (_, stop) = parsed
                separator = split_row(lines[i + 1]) if i + 1 < stop else []
                if len(separator) != len(header) or not table_separator(separator):
                    problems.append((None, i + 2, "表の区切り不正 " + name))
                else:
                    numbered_rows = list(enumerate(rows, i + 3))
                    split_at = None
                    request = name == "ユーザーへの依頼"
                    if request or name in HANDOFF_CONTINUATIONS:
                        for j in range(stop, end):
                            if not outside[j] or not lines[j].strip():
                                continue
                            if not lines[j].lstrip().startswith("|"):
                                if request:
                                    continue
                                break
                            cells = split_row(lines[j])
                            if (not request and cells != header and j + 1 < end and outside[j + 1]
                                    and lines[j + 1].lstrip().startswith("|")):
                                separator = split_row(lines[j + 1])
                                if len(separator) == len(cells) and table_separator(separator):
                                    break
                            data_row = cells != header and not table_separator(cells)
                            if not request and not data_row:
                                continue
                            if split_at is None:
                                split_at = j + 1
                            if data_row:
                                numbered_rows.append((j + 1, cells))
                        if request and split_at is not None:
                            problems.append((None, split_at, "表の分断 " + name))
                    tables[name] = (header, numbered_rows, i + 1, split_at if not request else None)
                break
        if name not in tables and not any(problem[2].endswith(name) for problem in problems):
            problems.append((None, start + 1, "表の欠落 " + name))
    return tables, problems


def handoff_stages(series):
    tables, problems = handoff_tables(series.lines, ("段",))
    header, rows, line, split_at = tables.get("段", ([], [], 1, None))
    if len(set(header)) != len(header) or not set(STAGE_COLUMNS).issubset(header):
        return {}, {}, problems + [(None, line, "段の表の見出し不正")]
    stages = {}
    unavailable = {}
    width = len(header)
    name_col = header.index("段")
    names = Counter((row + [""] * width)[name_col] for _, row in rows if len(row) <= width)
    for line, row in rows:
        if split_at is not None and line >= split_at:
            name = row[name_col] if name_col < len(row) else ""
            problems.append((name if names[name] == 1 and STAGE_RE.fullmatch(name) else None,
                             line, "表の分断 段"))
        if len(row) > width:
            problems.append((None, line, "段の行の列数不正"))
            continue
        stage = dict(zip(header, row + [""] * width))
        name, repo, number = stage["段"], stage["リポジトリ"], stage["PR"]
        if not STAGE_RE.fullmatch(name) or names[name] > 1 or stage.get("型", "") not in STAGE_TYPES:
            problems.append((None, line, "段名・型の不正または段名重複 " + name))
            continue
        stages[name] = stage
        if has_no_pr(stage):
            unavailable[name] = "PR対象外（下書き）"
            if number:
                problems.append((name, line, "下書きの段に PR 番号がある"))
        elif not REPO_RE.fullmatch(repo) or any(part in (".", "..") for part in repo.split("/")):
            unavailable[name] = "リポジトリ不正"
        elif not number:
            unavailable[name] = "PR未登録"
        elif not re.fullmatch(r"[1-9][0-9]{0,9}", number) or int(number) > 2147483647:
            unavailable[name] = "PR番号不正"
        if unavailable.get(name, "").endswith("不正"):
            problems.append((name, line, unavailable[name]))
    return stages, unavailable, problems


WORK_COLUMNS = ["worktree", "担当の段", "工程の現在地", "待っている相手", "次"]
ATTEMPT_COLUMNS = ["担当の段", "worktree", "工程", "試行", "工程の基準の HEAD", "起動時の HEAD",
                   "起動時刻", "成否", "完了報告の要約", "成果物の場所"]
REQUEST_COLUMNS = ["番号", "種別", "作業単位", "内容", "推奨"]
REQUEST_HEADERS = [REQUEST_COLUMNS + ["状態"], REQUEST_COLUMNS + ["前提と確かめ方", "採択", "状態"]]
STATE_TABLES = {"作業単位": [WORK_COLUMNS], "工程の記録": [ATTEMPT_COLUMNS], "ユーザーへの依頼": REQUEST_HEADERS}
WAITING_ACTIONS = {("③", "未提示"): "問いと推奨を提示する", ("③", "未回答"): "回答を待つ",
                   ("④", "未提示"): "作業場所と操作を案内する", ("④", "依頼中"): "実施の証拠を確かめる"}
COMPLETED_QUESTION = r"(?:回答済み（\d{4}-\d{2}-\d{2}(?:・覆した)?）|推奨で進めた（\d{4}-\d{2}-\d{2}）)"
DECIDED_QUESTION = re.compile(r"(?<![\w-])(Q-[1-9][0-9]*)（(?:推奨どおり|覆した|推奨なし)）")
HANDOFF_ARTIFACTS = {"design": "tmp/plan.md", "plan-lgtm": "tmp/report.md",
                     "checks": "tmp/checks.md", "review": "tmp/review/unified.md"}
HANDOFF_INITIAL_ARTIFACTS = (*HANDOFF_ARTIFACTS.values(), "tmp/plan-review.md", "tmp/verify.md")
COMMON_WORKER_STEPS = {"design", "plan-lgtm"}
PR_WORKER_STEPS = {"implement", "review", "fix", "fix-light", "recheck"}
PR_STEPS = COMMON_WORKER_STEPS | PR_WORKER_STEPS | {"pr", "checks", "triage"}
STEPS_BY_STAGE_TYPE = {"": PR_STEPS, "pr": PR_STEPS,
                       "kaizen-pr": PR_STEPS | {"merge", "verify", "register"},
                       "kaizen-draft": COMMON_WORKER_STEPS | {"draft", "submit", "register"}}
WORKER_STEPS = COMMON_WORKER_STEPS | PR_WORKER_STEPS | {"verify", "draft"}
SHA256_RE = re.compile(r"[a-f0-9]{64}")
RUN_KEY_RE = re.compile(r"uuid4:[a-f0-9]{12}4[a-f0-9]{3}[89ab][a-f0-9]{15}")
ORIGIN_RE = re.compile(r"(?:https?://|ssh://(?:git@)?|git@)github\.com[:/]([^/]+)/([^/]+?)(?:\.git)?/?$")
RUN_FIELDS = ("run", "sha", "scope", "kind")
SGR_RE = re.compile(r"\x1b\[[0-9;:]*m")
TEST_TOTAL = re.compile(r"Tests\s+(.+?)\s*\((\d+)\)")
TEST_PART = re.compile(r"(\d+) (passed|failed|skipped)")


@contextmanager
def handoff_open(path, root=None):
    with ExitStack() as stack:
        directory = None
        if root is not None:
            parts = PurePosixPath(path).parts
            if not parts or parts[0] != "tmp" or len(parts) < 2 or ".." in parts or "\\" in path:
                raise ValueError("範囲外のパス")
            # 各ディレクトリを開いた FD から次を解決し、確認後の symlink 差し替えも追わない。
            for part in (root, *parts[:-1]):
                directory = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
                stack.callback(os.close, directory)
            path = parts[-1]
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
        stream = stack.enter_context(os.fdopen(fd, "rb"))
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("通常ファイルではない")
        yield stream, info


def handoff_snapshot(path, root=None, keep_bytes=False):
    try:
        with handoff_open(path, root) as (stream, info):
            if keep_bytes:
                data = stream.read()
                digest = hashlib.sha256(data).hexdigest()
            else:
                data = None
                digest = hashlib.sha256()
                for block in iter(lambda: stream.read(65536), b""):
                    digest.update(block)
                digest = digest.hexdigest()
            return (digest, info.st_mtime_ns), data
    except FileNotFoundError:
        return ("なし", None), None
    except (OSError, ValueError) as error:
        return ("読取不能 %s" % error, None), None


def state_rows(lines, stages):
    tables, problems = handoff_tables(lines, STATE_TABLES)
    result = {key: [] for key in STATE_TABLES}
    for key, (header, rows, header_line, split_at) in tables.items():
        if header not in STATE_TABLES[key]:
            problems.append((None, header_line, "見出し不正 " + key))
            continue
        stage_col = "作業単位" if key == "ユーザーへの依頼" else "担当の段"
        column = header.index(stage_col)
        for line, cells in rows:
            name = cells[column] if column < len(cells) and cells[column] in stages else None
            if split_at is not None and line >= split_at:
                problems.append((name, line, "表の分断 " + key))
            if len(cells) != len(header):
                problems.append((name, line, "列数不正 " + key))
            elif name is None:
                problems.append((None, line, "段を照合できない " + key))
            else:
                result[key].append((name, line, dict(zip(header, cells))))
    return result, problems


def recorded_decisions(lines, attempts):
    """依頼表より先に転記する正本から、採択の照合に使う番号を拾う。"""
    decisions = set()
    for _, _, row in attempts:
        summary = row["完了報告の要約"]
        if "（送信前）" in summary:
            decisions.update(DECIDED_QUESTION.findall(summary))

    tables, _ = handoff_tables(lines, ("ユーザーの決定", "直さないと決めた指摘"))
    headers = {
        "ユーザーの決定": ["日付", "内容", "効く作業単位", "配布済み"],
        "直さないと決めた指摘": ["番号", "作業単位", "出どころ", "指摘の要旨", "直さない理由", "根拠", "PR 本文"],
    }
    for section, (header, rows, _, _) in tables.items():
        if header != headers[section]:
            continue
        for _, cells in rows:
            if len(cells) != len(header):
                continue
            row = dict(zip(header, cells))
            if section == "ユーザーの決定":
                match = DECIDED_QUESTION.match(row["内容"])
                if match:
                    decisions.add(match[1])
            else:
                decisions.update(DECIDED_QUESTION.findall(row["出どころ"]))
                confirmed = re.search(r"③ (Q-[1-9][0-9]*)（推奨を確かめた）$", row["出どころ"])
                canceled = re.fullmatch(r"取り消し（(Q-[1-9][0-9]*) で覆した）", row["PR 本文"])
                for match in (confirmed, canceled):
                    if match:
                        decisions.add(match[1])
    return decisions


def git_value(root, *args):
    try:
        proc = subprocess.run(["git", "--no-optional-locks", "-C", str(root), *args],
                              capture_output=True, check=False)
    except (OSError, ValueError):
        return None
    return os.fsdecode(proc.stdout.rstrip(b"\r\n")) if proc.returncode == 0 else None


def verified_worktree(path, repo):
    if not os.path.isabs(path) or "\0" in path or os.path.realpath(path) != path:
        return None
    if git_value(path, "rev-parse", "--show-toplevel") != path:
        return None
    remote = ORIGIN_RE.fullmatch(git_value(path, "remote", "get-url", "origin") or "")
    if remote is None or "/".join(remote.groups()).lower() != repo.lower():
        return None
    return Path(path)


def read_time(value):
    try:
        instant = datetime.datetime.fromisoformat(value)
        return instant if instant.tzinfo else None
    except ValueError:
        return None


def terminal_test_count(text):
    match = TEST_TOTAL.fullmatch(text)
    if not match:
        return None
    parts = {}
    for token in re.split(r"\s*\|\s*", match[1]):
        item = TEST_PART.fullmatch(token)
        if not item or item[2] in parts:
            return None
        parts[item[2]] = int(item[1])
    if sum(parts.values()) != int(match[2]):
        return None
    return parts.get("passed", 0) + parts.get("failed", 0)


def read_handoff_log(root, path, claim):
    candidate, line, metadata = None, None, None
    summaries, terminal = 0, False
    digest = hashlib.sha256()
    with handoff_open(path, root) as (stream, info):
        for number, raw in enumerate(stream, 1):
            digest.update(raw)
            text = SGR_RE.sub("", raw.decode("utf-8", "replace")).strip()
            if number == 1 and text.startswith("試験="):
                try:
                    metadata = json.loads(text[3:])
                except (ValueError, RecursionError):
                    pass
            if re.match(r"Tests(?:\s|$)", text):
                summaries += 1
                try:
                    candidate = terminal_test_count(text)
                except ValueError:
                    candidate = None
                line = number
                terminal = raw.endswith(b"\n")
            elif text and not re.match(r"(?:Start at|Duration)\s", text):
                terminal = False
    if any(field(metadata, key) != claim[key] for key in RUN_FIELDS):
        candidate, reason = None, "ログ先頭と試験条件の対応を照合できない"
    elif summaries != 1 or not terminal or candidate is None:
        candidate, reason = None, "終端の集計が一つに確定しない"
    else:
        reason = None
    return candidate, digest.hexdigest(), line, reason, info


def run_index(cell, marker):
    match = re.search(r"(?:^| )" + re.escape(marker), cell)
    if match is None:
        return None
    try:
        runs = json.loads(cell[match.end():])
        if not isinstance(runs, list):
            raise ValueError
        result = {}
        for run in runs:
            key = field(run, "run")
            if not isinstance(key, str) or not key.strip() or key in result:
                raise ValueError
            result[key] = run
        return result
    except (ValueError, RecursionError):
        raise ValueError("%s の JSON・実行キー不正" % marker) from None


def valid_claim(claim):
    run = claim["run"]
    return ((not run.startswith("uuid4:") or RUN_KEY_RE.fullmatch(run) is not None)
            and full_oid(claim.get("sha")) is not None
            and all(isinstance(claim.get(key), str) and claim[key].strip() for key in ("scope", "kind"))
            and type(claim.get("count")) is int and claim["count"] >= 0 and type(claim.get("rc")) is int)


def handoff_delta(before, after):
    return "%+d" % (after - before)


class HandoffLocal:
    def __init__(self, series, stages):
        self.path = Path(series.path).absolute().with_name("series-run.md")
        self.snapshot, data = handoff_snapshot(self.path, keep_bytes=True)
        self.stages = stages
        self.units, self.worktrees, self.artifacts = {}, {}, {}
        self.attempts, self.requests, self.measurements = [], [], []
        self.holds = defaultdict(set)
        self.proofs = {}
        self.changed_proofs = set()
        self.decisions = set()
        self.log_uses = Counter()
        self.run_uses = Counter()
        self.legacy_log_content = Counter()
        self.attempts_by_step = {}
        self.message = "状態なし" if self.snapshot[0] == "なし" else "状態読取不能"
        if data is not None:
            self.read_state(data, Path(series.path).absolute())
        for name, stage in stages.items():
            unit = self.units.get(name)
            worktree = unit[1]["worktree"] if unit else stage["worktree"] if self.message == "状態なし" else ""
            root = None if "作業単位の重複" in self.holds[name] else verified_worktree(worktree, stage["リポジトリ"])
            if root is None:
                self.holds[name].add("作業場所を照合できない" if worktree else "作業場所なし")
            else:
                self.worktrees[name] = root
                self.read_artifacts(name, root)
        self.read_attempts()

    def problem(self, name, line, reason):
        print("  series-run.md:L%d %s %s" % (line, name or "対象範囲不明", quote(reason)))
        self.holds[name].add(reason)

    def read_state(self, data, path):
        try:
            lines = split_lines(data.decode("utf-8"))
        except UnicodeError:
            return
        front, end = parse_frontmatter(lines)
        front_keys = Counter(line.partition(":")[0].strip() for line in lines[1:end - 1] if ":" in line)
        if not end or front_keys["series"] != 1 or front.get("series") != str(path):
            self.message = "別シリーズまたは参照不明（状態の series: を照合）"
            return
        if "format" not in front:
            self.message = "分割前（分割前の再開手順を確認）"
            self.holds[None].add("分割前")
        elif front["format"] != "2" or front_keys["format"] != 1:
            self.message = "未知形式（format を確認）"
            return
        else:
            self.message = "状態あり"
        rows, problems = state_rows(lines, self.stages)
        self.attempts, self.requests = rows["工程の記録"], rows["ユーザーへの依頼"]
        if any("採択" in row for _, _, row in self.requests):
            self.decisions = recorded_decisions(lines, self.attempts)
        for name, line, row in rows["作業単位"]:
            if name in self.units:
                problems.append((name, line, "作業単位の重複"))
            self.units[name] = line, row
        for name, line, reason in problems:
            self.problem(name, line, reason)

    def read_artifacts(self, name, root):
        paths = list(HANDOFF_INITIAL_ARTIFACTS) + ["tmp/drafts/" + name + ".md"]
        self.artifacts[name] = {}
        for path in paths:
            snapshot, data = handoff_snapshot(path, root, keep_bytes=True)
            self.proofs[name, path] = snapshot
            self.artifacts[name][path] = (snapshot, data)

    def read_attempts(self):
        keys = Counter((name, row["工程"], row["試行"], row["起動時刻"]) for name, _, row in self.attempts)
        for name, line, row in self.attempts:
            self.attempts_by_step[name, row["工程"]] = line, row
            key = name, row["工程"], row["試行"], row["起動時刻"]
            try:
                claims = run_index(row["完了報告の要約"], "試験=")
                refs = run_index(row["成果物の場所"], "根拠=") or {}
            except ValueError as error:
                self.problem(name, line, str(error))
                continue
            if not claims:
                self.measurements.append((name, line, row, None, None, None, None,
                                          "未実施または旧記録（文面の出典のみ、実測比較保留）"))
                continue
            if refs.keys() - claims.keys():
                self.problem(name, line, "申告のない根拠キー")
            root = self.worktrees.get(name)
            valid_attempt = (keys[key] == 1 and bool(key[1] and key[2] and read_time(key[3]))
                             and root is not None and str(root) == row["worktree"])
            for run, claim in claims.items():
                log = field(refs.get(run), "log")
                path = log if isinstance(log, str) else None
                expected = field(refs.get(run), "sha256")
                if valid_attempt and path:
                    self.log_uses[root, PurePosixPath(path)] += 1
                if valid_attempt and run.startswith("uuid4:") and valid_claim(claim):
                    self.run_uses[run] += 1
                count, total_line, reason = self.read_measurement(name, root, valid_attempt, claim, path, expected)
                self.measurements.append((name, line, row, claim, path, count, total_line, reason))

    def read_measurement(self, name, root, valid_attempt, claim, path, expected):
        if not valid_attempt or not valid_claim(claim):
            return None, None, "試行・条件・作業場所の照合不足"
        if not isinstance(path, str) or not isinstance(expected, str) or not SHA256_RE.fullmatch(expected):
            return None, None, "ログ参照または SHA-256 欠落"
        try:
            count, digest, line, reason, info = read_handoff_log(root, path, claim)
        except (OSError, ValueError) as error:
            return None, None, "ログ参照不能 %s" % error
        key = name, str(PurePosixPath(path))
        snapshot = (digest, info.st_mtime_ns)
        if self.proofs.setdefault(key, snapshot) != snapshot:
            self.changed_proofs.add(key)
        if digest != expected:
            return None, None, "ログのハッシュ不一致"
        if reason is None and not claim["run"].startswith("uuid4:"):
            self.legacy_log_content[digest] += 1
        return count, line, reason

    def print_requests(self):
        numbers = Counter(row["番号"] for _, _, row in self.requests)
        for name, line, row in self.requests:
            kind, status, number = row["種別"], row["状態"], row["番号"]
            prefix = {"③": "Q", "④": "R"}.get(kind)
            if not prefix or not re.fullmatch(prefix + r"-[1-9][0-9]*", number) or numbers[number] > 1:
                self.problem(name, line, "依頼の番号・種別不正または重複 " + number)
                continue
            answered = kind == "③" and re.fullmatch(
                COMPLETED_QUESTION + (r"(?::\s+.+)?" if "採択" not in row else ""), status)
            action = WAITING_ACTIONS.get((kind, status))
            missing_adoption = row.get("採択") == "" and (
                (answered and status.startswith("回答済み（")) or ((answered or action) and number in self.decisions))
            if missing_adoption:
                self.problem(name, line, "採択欠落 " + number)
                continue
            if action:
                self.holds[name].add("判断待ち" if kind == "③" else "操作待ち")
                print("  %s %s %s %s 内容%s 推奨%s 出典 series-run.md:L%d" % (
                    name, number, status, action, quote(row["内容"]), quote(row["推奨"]), line))
            elif status == "取り下げ" or (kind == "④" and status == "済み"):
                continue
            elif answered:
                continue
            else:
                self.problem(name, line, "依頼の状態未確認 %s %s" % (number, status))

    def print_measurements(self, changed):
        comparisons = defaultdict(list)
        for name, line, row, claim, path, measured, log_line, reason in self.measurements:
            origin = "series-run.md:L%d" % line
            label = "%s %s 試行%s" % (name, quote(row["工程"]), quote(row["試行"]))
            if claim is None:
                print("  %s %s %s" % (label, reason, origin))
                continue
            root = self.worktrees.get(name)
            if isinstance(path, str):
                key = name, str(PurePosixPath(path))
                proof = self.proofs.get(key)
                if key in changed:
                    measured, reason = None, "根拠変更・再確認"
                elif self.log_uses[root, PurePosixPath(path)] > 1:
                    measured, reason = None, "ログの使い回し"
                elif self.run_uses[claim["run"]] > 1:
                    measured, reason = None, "実行キーの衝突"
                elif measured is not None and proof and self.legacy_log_content[proof[0]] > 1:
                    measured, reason = None, "旧形式のログから実行を区別できない"
            if reason:
                self.holds[name].add("試験の根拠に要確認あり")
            source = "%s / %s" % (origin, quote(path)) if path else origin
            print("  %s %s 実行%s 申告%s rc=%s %s 出典 %s" % (
                label, quote(claim.get("kind")), quote(claim["run"]), quote(claim.get("count")), quote(claim.get("rc")),
                "未測定（%s）" % quote(reason) if measured is None else
                "実測%d 実測−申告 %s" % (measured, handoff_delta(claim["count"], measured)),
                source + (":L%d" % log_line if measured is not None else "")))
            if valid_claim(claim):
                group = name, full_oid(claim["sha"]), claim["scope"], claim["kind"]
                comparisons[group].append((read_time(row["起動時刻"]), line, measured))
        for (name, sha, scope, kind), runs in comparisons.items():
            if (len(runs) == 2 and all(at and count is not None for at, _, count in runs)
                    and runs[0][0] != runs[1][0] and runs[0][1] != runs[1][1]):
                original, rerun = sorted(runs)
                print("  %s %s %s %s 追試実測−元実測 %s（series-run.md:L%d → L%d）" % (
                    name, sha, quote(scope), quote(kind), handoff_delta(original[2], rerun[2]), original[1], rerun[1]))
            else:
                print("  %s %s %s %s 比較保留（同条件の比較元を一意に照合できない）" % (
                    name, sha, quote(scope), quote(kind)))

    def stage_evidence(self, name, head):
        root = self.worktrees.get(name)
        unit = self.units.get(name)
        if unit is None:
            if root is not None:
                print("  %s 確認材料 %s HEAD=%s upstream=%s" % (
                    name, quote({path: snapshot[0] for path, (snapshot, _) in self.artifacts[name].items()}),
                    full_oid(git_value(root, "rev-parse", "HEAD")) or "不明",
                    full_oid(git_value(root, "rev-parse", "@{u}")) or "不明"))
            return
        location = unit[1]["工程の現在地"]
        step, _, state = location.partition(": ")
        if location in ("未着手", "worktree 待ち", "対象外", "完了") or re.fullmatch(r"ユーザーの操作待ち（.+）", location):
            return
        stage = self.stages[name]
        steps = STEPS_BY_STAGE_TYPE[stage.get("型", "")]
        valid_state = (state in ("済み", "判断待ち")
                       or (state == "確認中" and step == "checks")
                       or (state in ("作業中", "枠待ち") and step in WORKER_STEPS))
        if step not in steps or not valid_state:
            self.problem(name, unit[0], "未知の現在地")
            return
        if state in ("判断待ち", "枠待ち"):
            self.holds[name].add(state)
        if root is None or state != "済み" or step not in ("design", "checks", "review"):
            return
        record = self.attempts_by_step.get((name, step))
        path = HANDOFF_ARTIFACTS[step]
        snapshot, data = self.artifacts[name][path]
        line, row = record or (unit[0], {})
        if HANDOFF_SPLITS & (self.holds[name] | self.holds[None]):
            print("  %s %s 証拠保留（表の分断） %s / series-run.md:L%d" % (name, step, path, line))
            return
        start = read_time(row.get("起動時刻", ""))
        matches = bool(data and row.get("worktree") == str(root))
        if step == "checks" and matches:
            front, end = parse_frontmatter(split_lines(data.decode("utf-8", "replace")))
            matches = bool(end and head and full_oid(front.get("head")) == head == full_oid(row.get("起動時の HEAD")))
        else:
            matches = bool(matches and start and row.get("成否") == "成功"
                           and snapshot[1] / 1e9 > start.timestamp())
        if matches and step == "design" and has_no_pr(stage):
            lines = split_lines(data.decode("utf-8", "replace"))
            outside, _ = scan_fences(lines)
            matches = any(visible and line.rstrip() == "## 下書きの構成" for line, visible in zip(lines, outside))
        print("  %s %s %s %s / series-run.md:L%d" % (name, step, "証拠一致" if matches else "証拠の欠落・不一致", path, line))
        if not matches:
            self.holds[name].add("完了の証拠不一致")

    def finish(self, heads, incomplete_reviews, series_changed):
        state_changed = handoff_snapshot(self.path)[0] != self.snapshot
        changed = self.changed_proofs.copy()
        if series_changed or state_changed:
            reason = "シリーズ変更" if series_changed else "状態変更"
            self.holds[None].add(reason + "・再確認")
            print(reason + "・再確認")
        else:
            for (name, path), snapshot in self.proofs.items():
                if handoff_snapshot(path, self.worktrees[name])[0] != snapshot:
                    changed.add((name, path))
            for name, path in changed:
                self.holds[name].add("根拠変更・再確認 " + quote(path))
            print(self.message)
            self.print_requests()
            self.print_measurements(changed)
        changed_stages = {name for name, _ in changed}
        for name in self.stages:
            if not (series_changed or state_changed):
                unit = self.units.get(name)
                if unit:
                    line, row = unit
                    print("  %s 現在地%s 待ち%s 次%s 出典 series-run.md:L%d" % (
                        name, quote(row["工程の現在地"]), quote(row["待っている相手"]), quote(row["次"]), line))
                if name not in changed_stages:
                    self.stage_evidence(name, heads.get(name))
            reasons = self.holds[name] | self.holds[None]
            if self.message not in ("状態あり", "状態なし"):
                reasons.add(self.message)
            if name in incomplete_reviews:
                reasons.add("PRの取得範囲・版または割当を再確認")
            print("  %s 再開候補 %s" % (
                name, "保留 " + quote(sorted(reasons)) if reasons else "要確認（段の型の完了の証拠と次の操作）"))


def cmd_handoff(args):
    snapshot, data = handoff_snapshot(args.series, keep_bytes=True)
    if data is None:
        print("シリーズ読取不能", quote(snapshot[0]))
        return 1
    try:
        series = Series(args.series, data.decode("utf-8"))
    except UnicodeError:
        print("シリーズ読取不能（UTF-8 不正）")
        return 1
    stages, unavailable, problems = handoff_stages(series)
    for _, line, reason in problems:
        print("series.md:L%d %s" % (line, quote(reason)))
    if not stages:
        return 1
    local = HandoffLocal(series, stages)
    for name, _, reason in problems:
        local.holds[name].add(reason if reason in HANDOFF_SPLITS else "シリーズの段の記録を再確認")
    keys = defaultdict(list)
    for name, stage in stages.items():
        if name in unavailable:
            reason = unavailable[name]
            print(name, reason)
            if reason.endswith("不正"):
                local.holds[name].add(reason)
        else:
            keys[stage["リポジトリ"].lower(), stage["PR"]].append(name)
    heads, incomplete = {}, set()
    for key, names in keys.items():
        if len(names) > 1:
            print("PRの重複割当", ", ".join(names))
        result = fetch_handoff_reviews(key)
        complete = print_handoff_reviews(key, names, result)
        if len(names) == 1 and result.before == result.after:
            heads[names[0]] = result.after
        if not complete or len(names) > 1:
            incomplete.update(names)
    local.finish(heads, incomplete, handoff_snapshot(args.series)[0] != snapshot)
    return 0


def cmd_status(args):
    series = load(args.series)
    if series.errors:
        for e in series.errors:
            print("error: " + e)
        return 1
    rows = []
    warnings = []
    try:
        for s in series.stages:
            if has_no_pr(s):
                # PR を持たない段なので、段ごとの PR の探索をしない（接頭辞での探索は下で今までどおり）
                rows.append([s["段"], s["リポジトリ"], "—", "PR なし（下書きの段）", "—", "—",
                             s["ブランチ"] or "—"])
                continue
            if not s["PR"]:
                rows.append([s["段"], s["リポジトリ"], "—", "未作成", "—", "—",
                             s["ブランチ"] or "—"])
                if s["ブランチ"]:
                    found = gh(["pr", "list", "-R", s["リポジトリ"], "--head",
                                s["ブランチ"], "--state", "all", "--json", "number"])
                    for p in found:
                        warnings.append("段 %s のブランチ %s に未登録の PR %s#%s がある"
                                        % (s["段"], s["ブランチ"], s["リポジトリ"],
                                           p["number"]))
                continue
            owner, name = s["リポジトリ"].split("/", 1)
            data = gh(["api", "graphql", "-f", "query=" + GRAPHQL,
                       "-f", "o=" + owner, "-f", "r=" + name, "-F", "n=" + s["PR"]])
            try:
                pr = data["data"]["repository"]["pullRequest"]
                pr["state"]
            except (KeyError, TypeError):
                raise RuntimeError("%s#%s の PR を読めない" % (s["リポジトリ"], s["PR"]))
            if pr["state"] == "MERGED":
                state = "merged（%s）" % (pr.get("mergedAt") or "")[:10]
            elif pr["state"] == "CLOSED":
                state = "closed"
            else:
                state = "draft" if pr.get("isDraft") else "open"
            threads = pr.get("reviewThreads") or {}
            unresolved = len([n for n in threads.get("nodes", [])
                              if not n.get("isResolved")])
            # 取るのは先頭の 100 件だけなので、それを超えたら下限であることを示す
            count = str(unresolved)
            if threads.get("totalCount", 0) > len(threads.get("nodes", [])):
                count += "+"
            rows.append([s["段"], s["リポジトリ"], "#" + s["PR"], state,
                         pr.get("reviewDecision") or "—", count,
                         pr.get("headRefName") or "—"])
            if s["ブランチ"] and pr.get("headRefName") != s["ブランチ"]:
                warnings.append("段 %s のブランチ列（%s）と PR のブランチ（%s）が違う"
                                % (s["段"], s["ブランチ"], pr.get("headRefName")))
        prefixes = [p.strip() for p in series.fm.get("branch_prefix", "").split(",")
                    if p.strip()]
        repos = []
        for s in series.stages:
            if s["リポジトリ"] not in repos:
                repos.append(s["リポジトリ"])
        for repo in repos:
            known = set(s["PR"] for s in series.stages
                        if s["リポジトリ"] == repo and s["PR"])
            for prefix in prefixes:
                found = gh(["pr", "list", "-R", repo, "--search", "head:" + prefix,
                            "--state", "all", "--json", "number,headRefName",
                            "--limit", str(PR_LIST_LIMIT)])
                if len(found) >= PR_LIST_LIMIT:
                    warnings.append("%s の %s の PR が %d 件以上あり、それ以降は調べていない"
                                    % (repo, prefix, PR_LIST_LIMIT))
                for p in found:
                    # head: の検索は前方一致より広く当たるので、接頭辞で絞り直す
                    if not p.get("headRefName", "").startswith(prefix):
                        continue
                    if str(p["number"]) in known:
                        continue
                    warnings.append("段に未登録の PR: %s#%s（ブランチ %s）"
                                    % (repo, p["number"], p["headRefName"]))
    except RuntimeError as e:
        print("error: GitHub の読み取りに失敗: %s" % e)
        return 1
    stamp = now_iso()
    table = [PROGRESS_HEADER,
             "|----|-----------|----|------|----------|----------------|---------|"]
    table += [format_row(r) for r in rows]
    body = ["", "<!-- series-sync status が GitHub から実測して書き換える。"
                "手で編集しない -->", "", "取得: " + stamp, ""] + table + [""]
    with Lock(args.series):
        text = read_text(args.series)
        if section_span(split_lines(text), "進捗") is None:
            print("error: ## 進捗 の節が無い")
            return 1
        text = replace_section(text, "進捗", body)
        text = set_frontmatter(text, "timestamp", stamp)
        atomic_write(args.series, text)
    print("取得: " + stamp)
    for line in table:
        print(line)
    for w in warnings:
        print("warning: " + w)
    return 0


def sha256(text):
    return hashlib.sha256((text or "").encode("utf-8")).hexdigest()


def make_dir(base):
    path = base
    n = 2
    while True:
        try:
            os.makedirs(path)
            return path
        except FileExistsError:
            path = "%s-%d" % (base, n)
            n += 1


def file_key(repo, number):
    return "%s__%s" % (repo.replace("/", "__"), number)


def write_file(path, text):
    with open(path, "w", encoding="utf-8", newline="") as f:
        f.write(text)


def cmd_plan(args):
    series = load(args.series)
    errors = check(series)
    if errors:
        for e in errors:
            print("error: " + e)
        return 1
    # dir: の行は常に絶対パスにする。相対のまま出すと、cwd の変わった次の apply で解決できない。
    # 既定の DIR は生ログの置き場 _runs/ の下（tmp/ の文書と分ける）
    if args.out:
        base = os.path.abspath(args.out.rstrip("/"))
    else:
        stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        base = os.path.join(os.path.dirname(os.path.abspath(args.series)),
                            "_runs", "series-sync", stamp)
    out = make_dir(base)
    items = []
    changes = 0
    errs = 0
    for s in series.stages:
        if not s["PR"]:
            continue
        repo, number = s["リポジトリ"], s["PR"]
        key = file_key(repo, number)
        item = {"stage": s["段"], "repo": repo, "number": int(number),
                "state": "", "action": "", "reason": "",
                "before_sha256": "", "before": None, "after": None}
        try:
            pull = get_pull(repo, number)
        except RuntimeError as e:
            item.update(action="error", reason="gh: %s" % e)
            items.append(item)
            errs += 1
            continue
        before = pull.get("body") or ""
        item["state"] = pull_state(pull)
        item["before_sha256"] = sha256(before)
        item["before"] = key + ".before.md"
        write_file(os.path.join(out, item["before"]), before)
        try:
            after, action = apply_block(before, render_block(series, s["段"]),
                                        args.migrate)
        except BodyError as e:
            item.update(action="error", reason=str(e))
            items.append(item)
            errs += 1
            continue
        item["after"] = key + ".after.md"
        write_file(os.path.join(out, item["after"]), after)
        item["action"] = "none" if after == before else action
        if item["action"] != "none":
            changes += 1
        items.append(item)
    with open(os.path.join(out, "plan.json"), "w", encoding="utf-8") as f:
        json.dump({"series": os.path.abspath(args.series), "items": items}, f,
                  ensure_ascii=False, indent=2)
    for it in items:
        line = "%s#%s %s %s" % (it["repo"], it["number"], it["state"] or "-",
                                it["action"])
        if it["reason"]:
            line += " " + it["reason"]
        print(line)
    print("changes: %d / errors: %d" % (changes, errs))
    print("dir: " + out)
    return 1 if errs else 0


def cmd_apply(args):
    # --plan は DIR と DIR/plan.json のどちらでも受ける。正規化は入口の 1 回だけにし、
    # 以降の参照（plan.json・after・patch.json）はすべて正規化した DIR を使う
    plan_dir = os.path.abspath(args.plan)
    if os.path.basename(plan_dir) == "plan.json":
        plan_dir = os.path.dirname(plan_dir)
    args.plan = plan_dir
    if not os.path.exists(os.path.join(args.plan, "plan.json")):
        print("error: plan.json が無い: " + args.plan)
        return 1
    with open(os.path.join(args.plan, "plan.json"), encoding="utf-8") as f:
        plan = json.load(f)
    items = plan["items"]
    refs = ["%s#%s" % (it["repo"], it["number"]) for it in items]
    for ref in args.only or []:
        if ref not in refs:
            print("error: plan に無い PR: " + ref)
            return 1
    bad = 0
    for it in items:
        ref = "%s#%s" % (it["repo"], it["number"])
        if args.only and ref not in args.only:
            continue
        if it["action"] not in ("insert", "replace", "migrate"):
            continue
        with open(os.path.join(args.plan, os.path.basename(it["after"])),
                  encoding="utf-8", newline="") as f:
            after = f.read()
        try:
            current = get_pull(it["repo"], it["number"]).get("body") or ""
            # やり直しの apply で、書き終えた PR を二重に書かず skipped にもしないため、
            # sha より先に after と比べる
            if current == after:
                print("unchanged: %s 本文がすでに after と同じ" % ref)
                continue
            if sha256(current) != it["before_sha256"]:
                print("skipped: %s 本文が plan の後に変わった" % ref)
                bad += 1
                continue
            patch = os.path.join(args.plan, file_key(it["repo"], it["number"])
                                 + ".patch.json")
            with open(patch, "w", encoding="utf-8") as f:
                json.dump({"body": after}, f, ensure_ascii=False)
            gh(["api", "-X", "PATCH", "repos/%s/pulls/%s" % (it["repo"], it["number"]),
                "--input", patch])
            reread = get_pull(it["repo"], it["number"]).get("body") or ""
        except RuntimeError as e:
            print("failed: %s %s" % (ref, e))
            bad += 1
            continue
        if reread != after:
            print("mismatch: %s 書き込み後の本文が一致しない" % ref)
            bad += 1
            continue
        print("written: " + ref)
    return 1 if bad else 0


def cmd_check(args):
    errors = check(load(args.series))
    for e in errors:
        print("error: " + e)
    return 1 if errors else 0


def cmd_render(args):
    series = load(args.series)
    errors = check(series)
    if errors:
        for e in errors:
            print("error: " + e)
        return 1
    if series.stage(args.stage) is None:
        print("error: 段が無い: " + args.stage)
        return 1
    block = render_block(series, args.stage)
    if not args.body_file:
        sys.stdout.write(block + "\n")
        return 0
    with open(args.body_file, encoding="utf-8", newline="") as f:
        body = f.read()
    try:
        result, _ = apply_block(body, block, args.migrate)
    except BodyError as e:
        print("error: " + str(e))
        return 1
    sys.stdout.buffer.write(result.encode("utf-8"))
    return 0


def main(argv):
    p = argparse.ArgumentParser(prog="series_sync.py")
    sub = p.add_subparsers(dest="cmd")
    sub.required = True
    c = sub.add_parser("check")
    c.add_argument("series")
    c = sub.add_parser("render")
    c.add_argument("series")
    c.add_argument("--stage", required=True)
    c.add_argument("--body-file")
    c.add_argument("--migrate", action="store_true")
    c = sub.add_parser("register")
    c.add_argument("series")
    c.add_argument("--repo", required=True)
    c.add_argument("--branch", required=True)
    c.add_argument("--pr", required=True, type=int)
    c.add_argument("--stage")
    c.add_argument("--worktree")
    c = sub.add_parser("write")
    c.add_argument("series")
    c.add_argument("--from", dest="from_", required=True)
    c.add_argument("--drop", action="append")
    c = sub.add_parser("status")
    c.add_argument("series")
    c = sub.add_parser("handoff")
    c.add_argument("series")
    c = sub.add_parser("plan")
    c.add_argument("series")
    c.add_argument("--out")
    c.add_argument("--migrate", action="store_true")
    c = sub.add_parser("apply")
    c.add_argument("--plan", required=True)
    c.add_argument("--only", action="append")
    args = p.parse_args(argv)
    for path in (getattr(args, "series", None), getattr(args, "from_", None),
                 getattr(args, "body_file", None)):
        # write の series.md は初回に無いのが正常なので、series と --from だけを見る
        if path and not os.path.exists(path) and not (
                args.cmd == "write" and path == args.series):
            print("error: ファイルが無い: " + path)
            return 1
    handler = {"check": cmd_check, "render": cmd_render, "register": cmd_register,
               "write": cmd_write, "status": cmd_status, "handoff": cmd_handoff, "plan": cmd_plan,
               "apply": cmd_apply}[args.cmd]
    return handler(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
