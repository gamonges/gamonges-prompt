#!/usr/bin/env python3
"""値の意味の契約（`## 値の意味の契約` の節）の形を検査する CLI。

正典は shared/skills/brief/reference/value-contract.md。evidence-report.py の append（ask・design）が
関数 check() を読み込んで同じ検査を内側で流し、review-plan はこの CLI を計画に当てる。

    value-contract.py check --doc <md> --block last|all [--cmd "<コマンド>"]...

--block last: frontmatter の後の、コードフェンスの外の最後の `---` 行より後（ask の追記型の research.md の今回のブロック）
--block all : frontmatter の後の全体（計画）
どちらもコードフェンス・HTML コメントの中は読まない（見本を実節と取り違えないため）。

終了コード: 0 合格（stdout なし。stderr に「合格: …」）/ 1 欠け（stdout に `欠け: …` を 1 件 1 行、stderr に件数）/
2 引数不正 / 4 前提（文書が無い・読めない）/ 5 想定外（python の既定の rc=1 と取り違えないため）。

検査が見るのは形（節・判定・表・反例の実行の記録）だけで、表の中身が正しいかは見ない。

/usr/bin/python3（3.9）でも動かす。標準ライブラリだけを使う。
"""

import argparse
import re
import sys

HEADING = "## 値の意味の契約"
COUNTER = "### 反例"
# 表の列は見出しの先頭の語で読む（「再編集（読み戻して…）」が「読み」を含むので、含むかでなく先頭で見る）
COLUMNS = ("入口", "書く値", "変換", "読み", "再編集")
VERDICT = re.compile(r"^判定:\s*(.*)$")
VERDICT_BODY = re.compile(r"^(\S+?)\s*[（(](.*)[）)]\s*$")
FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
SEPARATOR_CELL = re.compile(r"^:?-+:?$")
BACKTICKED = re.compile(r"`([^`]*)`")


class Fail(Exception):
    def __init__(self, rc, msg):
        super().__init__(msg)
        self.rc = rc
        self.msg = msg


def norm_cmd(c):
    # evidence-report.py の norm_cmd と同じ正規化（証拠の節に書かれる形で照合する）
    return re.sub(r"[\r\n\t]+", " ", c).strip().replace("`", "'")


def comment_start(s):
    """行の中の HTML コメントの開始の位置。バッククォートの span の中の <!-- は飛ばす（説明文の見本で以降を隠さないため）"""
    i = 0
    while i < len(s):
        if s[i] == "`":
            n = len(s) - len(s[i:].lstrip("`"))
            run = s[i:n]
            close = s.find(run, n)
            if close < 0:
                i = n
                continue
            i = close + len(run)
            continue
        if s.startswith("<!--", i):
            return i
        i += 1
    return -1


def visible_lines(text):
    """frontmatter の後の行を返す。コードフェンスの中の行は空にし、HTML コメントの部分は取り除く（行番号は保つ）"""
    lines = text.splitlines()
    start = 0
    if lines and lines[0].strip() == "---":
        for i in range(1, len(lines)):
            if lines[i].strip() == "---":
                start = i + 1
                break
    out = []
    fence = None  # 開いているフェンスの (文字, 長さ)
    in_comment = False
    for line in lines[start:]:
        if fence is not None:
            m = FENCE.match(line)
            run = m.group(1) if m else ""
            # 閉じるのは、開いたときと同じ文字で同じ長さ以上の並びだけの行
            if run and run[0] == fence[0] and len(run) >= fence[1] and not line.strip()[len(run):].strip():
                fence = None
            out.append("")
            continue
        if not in_comment:
            m = FENCE.match(line)
            if m:
                fence = (m.group(1)[0], len(m.group(1)))
                out.append("")
                continue
        kept = []
        rest = line
        while rest:
            if in_comment:
                j = rest.find("-->")
                if j < 0:
                    rest = ""
                else:
                    in_comment = False
                    rest = rest[j + 3:]
            else:
                j = comment_start(rest)
                if j < 0:
                    kept.append(rest)
                    rest = ""
                else:
                    kept.append(rest[:j])
                    in_comment = True
                    rest = rest[j + 4:]
        out.append("".join(kept))
    return out


def block_of(lines, block):
    if block == "all":
        return lines
    last = None
    for i, line in enumerate(lines):
        if line.strip() == "---":
            last = i
    return lines if last is None else lines[last + 1:]


def section_of(lines):
    """`## 値の意味の契約` から次の `#`・`##` の見出しの手前まで。複数あれば最後のもの"""
    found = None
    for i, line in enumerate(lines):
        if line.rstrip() == HEADING:
            found = i
    if found is None:
        return None
    body = []
    for line in lines[found + 1:]:
        if re.match(r"^#{1,2} ", line):
            break
        body.append(line)
    return body


def split_cells(line):
    """GFM の表と同じく、\\| だけをセルの中の | として扱う（バッククォートの中の素の | も区切り）"""
    s = line.strip()
    if s.startswith("|"):
        s = s[1:]
    if s.endswith("|") and not s.endswith("\\|"):
        s = s[:-1]
    cells = re.split(r"(?<!\\)\|", s)
    return [c.replace("\\|", "|").strip() for c in cells]


def first_table(lines):
    rows = []
    for line in lines:
        if line.lstrip().startswith("|"):
            rows.append(split_cells(line))
        elif rows:
            break
    return rows


def check_table(lines, problems):
    rows = first_table(lines)
    if not rows:
        problems.append("欠け: 表が無い")
        return 0
    header = rows[0]
    idx = {}
    for name in COLUMNS:
        for j, cell in enumerate(header):
            if cell.startswith(name):
                idx[name] = j
                break
    missing = [n for n in COLUMNS if n not in idx]
    if missing:
        problems.append("欠け: 表の列が足りない（無い列: {}）".format("・".join(missing)))
    # 区切り行はヘッダの直後で、列数がヘッダと同じで、全セルが区切りの記号のものだけ（位置で決める。全セルが - のデータ行を落とさない）
    sep = rows[1] if len(rows) > 1 else None
    if sep is None or len(sep) != len(header) or not all(SEPARATOR_CELL.match(c) for c in sep):
        problems.append("欠け: 表の区切り行が無い")
        data = rows[1:]
    else:
        data = rows[2:]
    for n, row in enumerate(data, 1):
        if len(row) != len(header):
            # 列がずれると、空のセルが隣の値で埋まって見える
            problems.append("欠け: 表の行の列数がヘッダと違う（行 {}・{} 列、ヘッダは {} 列）".format(n, len(row), len(header)))
    if len(data) < 2:
        problems.append("欠け: 表の行が 2 未満（{} 行）".format(len(data)))
    for n, row in enumerate(data, 1):
        for name in COLUMNS:
            j = idx.get(name)
            if j is not None and (j >= len(row) or not row[j]):
                problems.append("欠け: 表のセルが空（行 {}・列「{}」）".format(n, name))
    return len(data)


def check_counter(lines, cmds, problems):
    start = None
    for i, line in enumerate(lines):
        if line.rstrip() == COUNTER:
            start = i
            break
    if start is None:
        problems.append("欠け: 反例の節（{}）が無い".format(COUNTER))
        return 0
    body = []
    for line in lines[start + 1:]:
        if re.match(r"^#{1,3} ", line):
            break
        body.append(line)
    execs = []
    has_result = False
    for line in body:
        m = re.match(r"^実行:\s*(.*)$", line.strip())
        if m and m.group(1).strip():
            v = m.group(1).strip()
            b = BACKTICKED.search(v)
            execs.append(b.group(1) if b else v)
        m = re.match(r"^結果:\s*(.*)$", line.strip())
        if m and m.group(1).strip():
            has_result = True
    if not execs:
        problems.append("欠け: 反例の 実行: が無い")
    if not has_result:
        problems.append("欠け: 反例の 結果: が無い")
    if cmds is not None:
        known = {norm_cmd(c) for c in cmds}
        for e in execs:
            if norm_cmd(e) not in known:
                problems.append("欠け: 反例のコマンドが --cmd に無い（`{}`）".format(norm_cmd(e)))
    return len(execs)


def check(text, block, cmds=None):
    """欠けの文言のリストと、合格の要約を返す。

    cmds が None なら反例のコマンドを照合しない。リスト（空も含む）なら、反例の実行のコマンドが
    そのどれかと一致することを求める（append は --no-cmd でも空のリストで照合する）。
    """
    if block not in ("last", "all"):
        raise Fail(2, "引数: --block は last か all（{}）".format(block))
    lines = block_of(visible_lines(text), block)
    sec = section_of(lines)
    if sec is None:
        if block == "last":
            # 今回のブロックの中に水平線を書くと、そこが追記の区切りに見えて節が範囲の外に出る
            return ["欠け: 値の意味の契約の節が無い（対象: 最後の追記ブロック）。最後の --- 行より後だけを見る（今回のブロックの中に --- を書かない）"], ""
        return ["欠け: 値の意味の契約の節が無い（対象: 全体）"], ""
    problems = []
    verdict = None
    for line in sec:
        m = VERDICT.match(line.strip())
        if m:
            verdict = m.group(1).strip()
            break
    if verdict is None:
        return ["欠け: 判定の行が無い（判定: 当たる（…）か 判定: 当たらない（…））"], ""
    m = VERDICT_BODY.match(verdict)
    word = m.group(1) if m else verdict
    if word not in ("当たる", "当たらない"):
        return ["欠け: 判定が 当たる・当たらない のどちらでもない（{}）".format(verdict)], ""
    if not m or not m.group(2).strip():
        return ["欠け: 判定の括弧の中が空（当たるならどの値の何が変わるか、当たらないなら理由）"], ""
    if word == "当たらない":
        return [], "合格: 当たらない"
    rows = check_table(sec, problems)
    execs = check_counter(sec, cmds, problems)
    unconfirmed = sum(1 for row in first_table(sec)[1:] for c in row if "未確認" in c)
    note = "（未確認のセル {}）".format(unconfirmed) if unconfirmed else ""
    return problems, "合格: 当たる（表 {} 行・反例の実行 {}）{}".format(rows, execs, note)


def read_doc(path):
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except FileNotFoundError:
        raise Fail(4, "前提: 文書が無い（{}）".format(path))
    except (OSError, UnicodeDecodeError) as e:
        raise Fail(4, "前提: 文書が読めない（{}: {}）".format(path, type(e).__name__))


def cmd_check(a):
    problems, summary = check(read_doc(a.doc), a.block, a.cmd if a.cmd else None)
    if problems:
        for p in problems:
            print(p)
        print("欠け: 値の意味の契約に {} 件".format(len(problems)), file=sys.stderr)
        return 1
    print(summary, file=sys.stderr)
    return 0


class Parser(argparse.ArgumentParser):
    def error(self, message):
        print("引数: " + message, file=sys.stderr)
        sys.exit(2)


def main(argv):
    p = Parser(prog="value-contract.py")
    sub = p.add_subparsers(dest="subcmd")
    sub.required = True
    cp = sub.add_parser("check")
    cp.add_argument("--doc", required=True)
    cp.add_argument("--block", required=True, choices=("last", "all"))
    cp.add_argument("--cmd", action="append", default=[])
    a = p.parse_args(argv)
    try:
        return cmd_check(a)
    except Fail as e:
        print(e.msg, file=sys.stderr)
        return e.rc
    except Exception as e:  # noqa: BLE001
        print("想定外: {}: {}".format(type(e).__name__, e), file=sys.stderr)
        return 5


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
