#!/usr/bin/env python3
"""/review の観点の実行役に渡した正本のうち、読まれなかったものを数える。

使い方:
  python3 <review skill の base directory>/scripts/canon_gap.py --dir tmp/review

入力（どちらも --dir の下）:
  _canon.tsv          渡した正本。1 行 1 本で「観点名<TAB>パス」。メインが起動の前に書く
  <観点名>-review.md  観点の結果。「### 読んだ正本」の節だけを読む。無い観点（未実施か、_canon.tsv の
                      観点名の書き違い）は本数に数えず、名前を 1 行目の末尾に出す

出力: 1 行目は unified.md のヘッダにそのまま足す文言。読み残しがあれば 2 行目以降に内訳。
終了コード: 0 = 照合した（読み残しの有無によらない）。2 = 引数の誤り。
            4 = 照合できない（_canon.tsv が無い・形が不正、結果が読めない、どの観点の結果も無い。
                理由は stderr、stdout は空）

見るのは実行役の申告だけ。読んだとみなすのは、区切った句がちょうど「全文」で、未読を示す語が
一緒に無いとき。迷う書き方は「一部だけ」に倒す。決まった語を使わずに矛盾する申告
（「全文。後半は飛ばした」など）は見つけられない。
標準ライブラリだけで、python 3.9 で動く書き方にする（/usr/bin/python3 で動かす経路があるため）。
"""

import argparse
import os
import re
import sys

READ, PARTIAL, UNREAD, MISSING = "全文", "一部だけ", "未読", "未記載"
# 同じパスの行が複数あるときに採る順（前ほど良い）
ORDER = [READ, PARTIAL, UNREAD, MISSING]

SECTION_START = re.compile(r"^### 読んだ正本")
SECTION_END = re.compile(r"^#{1,3} ")
# パスはバッククォートの中か、区切りで切れた語
TOKEN = re.compile(r"`([^`]+)`|([^\s`、。・，,（）()]+)")
LINE_SUFFIX = re.compile(r":L\d.*$")
UNREAD_HEAD = re.compile(r"^(読んでいない|読んでいません|読まなかった|未読)")
# 「全文」と一緒に書かれていたら、読んだに数えない語
DENIED = re.compile(r"読(?!了|んだ)|未確認|未了|時間切れ")
# 語のうち、別の正本のパスとみなすもの
PATHLIKE = re.compile(r"/|\.\w+$")
# 並べ書き（`a.md`・`b.md`（全文））で、パスの間に入ってよい文字
JOINERS = " \u3000、。・，,と"
CLAUSE_SEP = re.compile(r"[。、・，,;；]")


class GapError(Exception):
    pass


def load_canon(path):
    """渡した正本を [(観点, [パス, …])] にする。順は書かれた順で、重複は 1 本に数える"""
    try:
        with open(path, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except (OSError, UnicodeDecodeError) as e:
        raise GapError("%s を読めません: %s" % (path, e))
    passed = {}
    for n, line in enumerate(lines, 1):
        if not line.strip():
            continue
        cols = [c.strip() for c in line.split("\t")]
        if len(cols) != 2 or not all(cols):
            raise GapError("%s の %d 行目が「観点名<TAB>パス」の形でない: %s" % (path, n, line[:120]))
        paths = passed.setdefault(cols[0], [])
        if cols[1] not in paths:
            paths.append(cols[1])
    return list(passed.items())


def canon_sections(text):
    """「### 読んだ正本」の節（次の 3 段までの見出しの前まで）ごとの行。

    指摘が同じ見出しをコードブロックに引用すると複数になる。囲みは解釈せずに全部返す
    （囲みは返りの中で壊れやすく、読み違えると本物の節を飛ばす）。
    """
    sections, current = [], None
    for line in text.splitlines():
        if SECTION_START.match(line):
            current = []
            sections.append(current)
        elif SECTION_END.match(line):
            current = None
        elif current is not None:
            current.append(line)
    return sections


def drop_dot(path):
    return path[2:] if path.startswith("./") else path


def same_path(token, path):
    token, path = drop_dot(LINE_SUFFIX.sub("", token)), drop_dot(path)
    # 実行役は repo の中のパスを絶対パスで書くことがある。相対の別のディレクトリの同名は別物
    return token == path or (token[:1] in "/~" and token.endswith("/" + path))


def inside_paren(before):
    """別の正本の説明の中に名前が出ただけか（その語より前に、閉じていない括弧がある）"""
    return len(re.findall(r"[（(]", before)) > len(re.findall(r"[）)]", before))


def split_paren(rest):
    """最初の括弧の前と、対応する閉じ括弧までの中身。閉じていなければ行末まで"""
    start = re.search(r"[（(]", rest)
    if not start:
        return rest, ""
    depth = 0
    for i in range(start.start(), len(rest)):
        if rest[i] in "（(":
            depth += 1
        elif rest[i] in "）)":
            depth -= 1
            if depth == 0:
                return rest[: start.start()], rest[start.end() : i]
    return rest[: start.start()], rest[start.end() :]


def own_part(before):
    """(自分の状態の文字列, 次のパスの前で切ったか)。

    「`a.md` L1-30 のみ、`b.md`（全文）」の括弧は b.md のもの。「`a.md`・`b.md`（全文）」は両方のもの。
    """
    pos = 0
    for m in TOKEN.finditer(before):
        if PATHLIKE.search(m.group(1) or m.group(2)):
            if before[pos : m.start()].strip(JOINERS):
                return before[: m.start()], True
            pos = m.end()
    return before, False


def state_after(rest):
    """行の中のパスの後ろの文字列から、そのパスの状態を読む"""
    before, inner = split_paren(rest)
    before, cut = own_part(before)
    parts = [before.strip(" \u3000—–-:："), "" if cut else inner.strip()]
    if any(UNREAD_HEAD.match(p) for p in parts):
        return UNREAD
    if any(DENIED.search(p) for p in parts):
        return PARTIAL
    if any(c.strip() == "全文" for p in parts for c in CLAUSE_SEP.split(p)):
        return READ
    return PARTIAL


def state_in(section, path):
    found = [
        state_after(line[m.end() :])
        for line in section
        for m in TOKEN.finditer(line)
        if same_path(m.group(1) or m.group(2), path) and not inside_paren(line[: m.start()])
    ]
    return min(found, key=ORDER.index) if found else MISSING


def state_of(sections, path):
    """節が複数なら最も悪い状態を採る（引用の「全文」で、本物の節の未読を消さない）"""
    return max((state_in(s, path) for s in sections), key=ORDER.index, default=MISSING)


def collect(directory):
    """(渡した本数, [(観点, [(パス, 状態), …])], [結果の無い観点]) を返す。2 つ目は読み残しのある観点だけ"""
    canon = load_canon(os.path.join(directory, "_canon.tsv"))
    gaps, absent = [], []
    for lens, paths in canon:
        report = os.path.join(directory, lens + "-review.md")
        if not os.path.lexists(report):
            absent.append(lens)
            continue
        try:
            with open(report, encoding="utf-8") as f:
                sections = canon_sections(f.read())
        except (OSError, UnicodeDecodeError) as e:
            raise GapError("%s を読めません: %s" % (report, e))
        states = [(p, state_of(sections, p)) for p in paths]
        left = [(p, s) for p, s in states if s != READ]
        if left:
            gaps.append((lens, left))
    if canon and len(absent) == len(canon):
        raise GapError("どの観点の結果も無い（%s）。_canon.tsv の観点名を <観点名>-review.md と比べる" % ", ".join(absent))
    return sum(len(paths) for _, paths in canon), gaps, absent


def header(total, gaps, absent):
    if total == 0:
        return "正本の読み残し: 対象なし（渡した正本 0 本）"
    tail = "（結果が無く照合していない: %s）" % ", ".join(absent) if absent else ""
    if not gaps:
        return "正本の読み残し: なし" + tail
    parts = []
    for lens, left in gaps:
        partial = sum(1 for _, s in left if s == PARTIAL)
        parts.append("%s %d 本" % (lens, len(left)) + ("（うち一部だけ %d 本）" % partial if partial else ""))
    return "正本の読み残し: " + ", ".join(parts) + tail


def main():
    ap = argparse.ArgumentParser(description="渡した正本のうち、読まれなかったものを数える")
    ap.add_argument("--dir", required=True, help="レビューの出力先（tmp/review。--eval では tmp/review-eval）")
    args = ap.parse_args()
    try:
        total, gaps, absent = collect(args.dir)
    except GapError as e:
        sys.stderr.write("canon_gap: %s\n" % e)
        return 4
    print(header(total, gaps, absent))
    for lens, left in gaps:
        for path, state in left:
            print("- %s: `%s` — %s" % (lens, path, state))
    return 0


if __name__ == "__main__":
    sys.exit(main())
