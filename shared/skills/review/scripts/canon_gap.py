#!/usr/bin/env python3
"""/review の観点の実行役に渡した正本のうち、読まれなかったものを数える。

使い方:
  python3 <review skill の base directory>/scripts/canon_gap.py --dir tmp/review

入力（どちらも --dir の下）:
  _canon.tsv          渡した正本。1 行 1 本で「観点名<TAB>パス」。メインが起動の前に書く
  <観点名>-review.md  観点の結果。「### 読んだ正本」の節だけを読む。無い観点は未実施なので数えない

出力: 1 行目は unified.md のヘッダにそのまま足す文言。読み残しがあれば 2 行目以降に内訳。
終了コード: 0 = 照合した（読み残しの有無によらない）。2 = 引数の誤り。
            4 = 照合できない（_canon.tsv が無い・形が不正、結果が読めない。理由は stderr、stdout は空）

見るのは実行役の申告だけで、「全文」と書いてあれば読んだとみなす。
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
PAREN = re.compile(r"[（(]([^）)]*)")
UNREAD_HEAD = re.compile(r"^(読んでいない|読んでいません|読まなかった|未読)")
# 「全文は読んでいない」を読んだに数えないように、直後が区切りのときだけ当てる
READ_CLAUSE = re.compile(r"^全文(?:$|[\s（(:：])")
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


def canon_section(text):
    """「### 読んだ正本」の節の行（次の 3 段までの見出しの前まで）"""
    out, inside = [], False
    for line in text.splitlines():
        if SECTION_START.match(line):
            inside = True
        elif inside and SECTION_END.match(line):
            break
        elif inside:
            out.append(line)
    return out


def same_path(token, path):
    token = LINE_SUFFIX.sub("", token)
    if token.startswith("./"):
        token = token[2:]
    # 実行役は repo の中のパスを絶対パスで書くことがある。相対の別のディレクトリの同名は別物
    return token == path or (token[:1] in "/~" and token.endswith("/" + path))


def state_after(rest):
    """行の中のパスの後ろの文字列から、そのパスの状態を読む"""
    paren = PAREN.search(rest)
    before = rest[: paren.start()] if paren else rest
    parts = [before.strip(" \u3000—–-:："), paren.group(1).strip() if paren else ""]
    if any(UNREAD_HEAD.match(p) for p in parts):
        return UNREAD
    if any(READ_CLAUSE.match(c.strip()) for p in parts for c in CLAUSE_SEP.split(p)):
        return READ
    return PARTIAL


def state_of(section, path):
    found = [
        state_after(line[m.end() :])
        for line in section
        for m in TOKEN.finditer(line)
        if same_path(m.group(1) or m.group(2), path)
    ]
    return min(found, key=ORDER.index) if found else MISSING


def collect(directory):
    """(渡した本数, [(観点, [(パス, 状態), …])]) を返す。読み残しのある観点だけを載せる"""
    canon = load_canon(os.path.join(directory, "_canon.tsv"))
    gaps = []
    for lens, paths in canon:
        report = os.path.join(directory, lens + "-review.md")
        if not os.path.lexists(report):
            continue
        try:
            with open(report, encoding="utf-8") as f:
                section = canon_section(f.read())
        except (OSError, UnicodeDecodeError) as e:
            raise GapError("%s を読めません: %s" % (report, e))
        states = [(p, state_of(section, p)) for p in paths]
        left = [(p, s) for p, s in states if s != READ]
        if left:
            gaps.append((lens, left))
    return sum(len(paths) for _, paths in canon), gaps


def header(total, gaps):
    if total == 0:
        return "正本の読み残し: 対象なし（渡した正本 0 本）"
    if not gaps:
        return "正本の読み残し: なし"
    parts = []
    for lens, left in gaps:
        partial = sum(1 for _, s in left if s == PARTIAL)
        parts.append("%s %d 本" % (lens, len(left)) + ("（うち一部だけ %d 本）" % partial if partial else ""))
    return "正本の読み残し: " + ", ".join(parts)


def main():
    ap = argparse.ArgumentParser(description="渡した正本のうち、読まれなかったものを数える")
    ap.add_argument("--dir", required=True, help="レビューの出力先（tmp/review。--eval では tmp/review-eval）")
    args = ap.parse_args()
    try:
        total, gaps = collect(args.dir)
    except GapError as e:
        sys.stderr.write("canon_gap: %s\n" % e)
        return 4
    print(header(total, gaps))
    for lens, left in gaps:
        for path, state in left:
            print("- %s: `%s` — %s" % (lens, path, state))
    return 0


if __name__ == "__main__":
    sys.exit(main())
