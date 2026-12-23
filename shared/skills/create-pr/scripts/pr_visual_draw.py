"""検査済みのデータから、PR の図解の HTML を作る。pr_visual.py からだけ呼ぶ。

ファイルにもネットワークにも触れない。同じ入力からは、いつも同じバイト列を作る（投稿の前に sha256 で照らすため。
時計・乱数の種・辞書の順に依らない）。図を重ならずに描けないときは DrawError を投げ、崩れた図は返さない。

箱を行と列に置き、矢印は箱の間の線路だけを通す。書き手（モデル）が決めるのは箱の並び順だけで、座標は持たない。
"""

import heapq
import html
import random
import unicodedata

TAG = {"new": "新規", "mod": "変更", "other": "別の PR", "ext": "差分の外", "act": "利用者の操作", "same": "既存", "gone": "廃止"}
CHANGE = {"new": "新規", "mod": "変更", "": "前から"}
# 領域をまたぐ結合: (線の上の語, 表の語, 線の形)。{adapter} は adapter_name に替わる。
# 正典 reference/pr-visual.md の「結合の種類」の表と同じ語にする（test-pr-visual.sh が一致を見る）
VIA = {
    "adapter": ("{adapter}", "相手の {adapter} を呼ぶ（同期）", "solid"),
    "event": ("Event", "相手の Event を受け取る（非同期）", "dash"),
    "shared": ("共有", "共有の部分を使う", "dot"),
    "implements": ("実装", "相手のインターフェースを実装する", "dot"),
    "internal": ("中を直接", "{adapter} を通らず、相手の中のコードを使う", "double"),
    "read": ("テーブルを読む", "相手のテーブルを直接読む", "double"),
    "write": ("テーブルに書く", "相手のテーブルに直接書く", "double"),
    "fk": ("外部キー", "相手のテーブルへの外部キーを持つ", "double"),
}
PALETTE = {
    "bg": "#1b2027", "panel": "#222932", "band1": "#27303a", "band2": "#2d3743", "box": "#1b2129", "head": "#343f4d",
    "fg": "#dbe1e8", "mu": "#a3afbd", "line": "#8c9bab", "rule": "#4a5664",
    "new": "#79b8ff", "mod": "#f0a85c", "other": "#c8a5f5", "ext": "#a3afbd", "fail": "#ff9a92", "auto": "#7fd6a0",
}
MAX_WIDTH = 1086  # 幅 1,120 の画面の枠に収まる図の幅


class DrawError(Exception):
    def __init__(self, where, message):
        Exception.__init__(self, message)
        self.where = where
        self.message = message


def esc(s):
    return html.escape(s, quote=True)


# ---------- 文字 ----------
def units(s):
    """文字の幅の見積もり（全角 = 1）。フォントを測れないので、少し広めに見る。丸数字や矢印は、和文のフォントで全角になる"""
    n = 0
    for c in s:
        n += 1 if ord(c) > 0x2E7F or unicodedata.east_asian_width(c) in "WFA" else (.72 if c.isupper() or c in "MWmw@%" else .58)
    return n


def _latin(c):
    return c.isascii() and c.isalnum()


NO_HEAD = "、。）」？ー・』】］｝，．：；！々ぁぃぅぇぉっゃゅょァィゥェォッャュョ"  # 行頭に来ると読みにくい字
NO_TAIL = "（「『【［｛"  # 行末に来ると読みにくい字


def _split(t, px, size, words):
    """t の最後の字が 1 行に入らないときに、次の行を始める位置。前の行に 1 字は残し、守れる位置が無ければ最後の字から始める"""
    for whole in (True, False) if words else (False,):  # 英単語の途中では折り返さない（1 行より長い単語は除く）
        for k in range(len(t) - 1, 0, -1):
            if units(t[k:]) * size > px:
                break
            if t[k] not in NO_HEAD and t[k - 1] not in NO_TAIL and not (whole and _latin(t[k - 1]) and _latin(t[k])):
                return k
    return len(t) - 1


def _break(s, px, size, n):
    """n 行までに折り返す。戻り値は（行の並び, 入りきらなかったか）"""
    out, cur = [], ""
    for ch in s:
        if units(cur + ch) * size > px:
            k = _split(cur + ch, px, size, len(out) < n - 1)
            out.append((cur + ch)[:k])
            cur = (cur + ch)[k:]
            if len(out) == n:
                out[-1] = out[-1][:-1] + "…"
                return out, True
        else:
            cur += ch
    return (out + [cur] if cur else out), False


def wrap(s, px, size, n):
    """折り返し、入りきらなければ … で切る（全文は <title> に持つ箱だけに使う）"""
    out, cut = _break(s, px, size, n)
    while len(out) > 1 and units(out[-1]) < 3.2 and not cut and px > size * 4:  # 最後の行が短すぎるときは長さをそろえる
        px -= size / 2
        t, over = _break(s, px, size, n)
        if len(t) != len(out) or over:
            break
        out = t
    return out


def fit(where, s, px, size, n, lead=""):
    """折り返し、入りきらなければ止める（説明を黙って切らないため）。lead は、描く側が頭に足す印"""
    if _break(lead + s, px, size, n)[1]:
        raise DrawError(where, "長すぎて図に入らない（全角で %d 字まで）" % room(px, size, n, lead))
    return wrap(lead + s, px, size, n)


def room(px, size, n, lead=""):
    """n 行に入る全角の字数"""
    return int(px / size - units(lead)) + int(px / size) * (n - 1)


def short(where, s, px, size, n, cuts, lead=""):
    """折り返し、入りきらなければ … で切って cuts に残す（全文は <title> にある）。
    where は書き手のデータの名前。同じ名前が 2 か所に出るときは、狭い方の字数を残す。
    線を引き終えてから呼ぶこと（描き直しで捨てた図の分を残さない）"""
    if _break(lead + s, px, size, n)[1]:
        cuts[where] = min(cuts.get(where, 999), room(px, size, n, lead))
    return wrap(lead + s, px, size, n)


def text(x, y, lines, cls, size, lh=0, anchor="start"):
    return "".join('<text class="%s" x="%g" y="%g" font-size="%g" text-anchor="%s">%s</text>'
                   % (cls, x, y + i * lh, size, anchor, esc(t)) for i, t in enumerate(lines))


def svg(w, h, title, body, y=0, x0=0):
    # 幅の狭い画面では、主な道が最初に見える位置から始める（対応しないブラウザでは左端から）
    at = '<i class="at" style="left:%gpx"></i>' % x0 if x0 else ""
    return ('<div class="wrap">' + at + '<svg role="img" aria-label="' + esc(title)
            + '" viewBox="0 %g %g %g" width="%g" height="%g">' % (y, w, h - y, w, h - y) + body + "</svg></div>")


def note_list(marks, notes):
    if not notes:
        return ""
    return '<p class="lg">%s</p>' % "".join("<span><em>%s</em>%s</span>" % (m, esc(t)) for m, t in zip(marks, notes))


# ---------- 線路 ----------
def hit(a, b, m=0):
    return a[0] < b[2] + m and b[0] < a[2] + m and a[1] < b[3] + m and b[1] < a[3] + m


def rect(a, b):
    return (min(a[0], b[0]), min(a[1], b[1]), max(a[0], b[0]), max(a[1], b[1]))


def sign(v):
    return (v > 0) - (v < 0)


class Path:
    """引いた矢印 1 本。key が同じものだけが合流してよい（同じ行き先で同じ種類。領域をまたぐ矢印は 1 本ずつ別）"""

    def __init__(self, edge, pts, key):
        self.src, self.dst, self.label, self.cls = edge
        self.pts, self.key = pts, key

    def segments(self):
        return list(zip(self.pts, self.pts[1:]))


class Grid:
    """箱を行と列に置き、矢印を列の隙間・行の隙間の線路に通す"""

    def __init__(self, cols, rows, gx, gy, left=0, top=0, xt=None, yt=None, prefer="v", tries=40):
        self.cols, self.rows, self.prefer, self.tries = cols, rows, prefer, tries
        self.X, self.Y, self.vx, self.hy = [], [], set(), set()
        xt = xt or list(range(12, gx - 9, 10))
        yt = yt or list(range(14, gy - 11, 10))
        x = left
        for w in cols:
            self.vx.update(x + t for t in xt)
            x += gx
            self.X.append(x)
            self.vx.update(x + w * f for f in (.25, .5, .75))
            x += w
        self.vx.update(x + t for t in xt)
        self.w = x + gx
        y = top
        for h in rows:
            self.hy.update(y + t for t in yt)
            y += gy
            self.Y.append(y)
            self.hy.update(y + h * f for f in (.28, .5, .72))
            y += h
        self.hy.update(y + t for t in yt)
        self.h = y + gy
        self.box, self.centered = {}, set()
        self.rules, self.frames, self.heads = [], [], []  # 帯の境目（横）・領域の枠（縦）・文字を置かない見出し
        self.cross = {}                                   # またぐ矢印の印 → 結合
        self.near, self.paths, self.used = {}, [], []
        self.labels, self.notes, self.pills = [], [], []
        self.hint = "図を分ける"  # 描けないときに案内する直し方

    def put(self, i, r, c, centered=False):
        self.box[i] = (self.X[c], self.Y[r], self.X[c] + self.cols[c], self.Y[r] + self.rows[r])
        if centered:
            self.centered.add(i)

    # ----- 道を探す -----
    def ports(self, i):
        x1, y1, x2, y2 = self.box[i]
        w, h = x2 - x1, y2 - y1
        out = []
        for f in (.5,) if i in self.centered else (.5, .25, .75):
            p = 0 if f == .5 else 6
            out += [(x1 + w * f, y2, 0, 1, p), (x1 + w * f, y1, 0, -1, p)]
        for f in (.5,) if i in self.centered else (.5, .28, .72):
            p = 0 if f == .5 else 6
            out += [(x2, y1 + h * f, 1, 0, p), (x1, y1 + h * f, -1, 0, p)]
        return out

    def taken(self, joining):
        """使い終わった口。合流してよい矢印の入り口と、束ねる例外の線の出口だけは分け合える"""
        out = []
        for q in self.paths:
            mine = q.key == self.key
            out += [] if mine and not joining and self.trunk(q.label) else [q.pts[0]]
            out += [] if mine and joining else [q.pts[-1]]
        return out

    def trunk(self, label):
        """例外の線の束。同じ箱から同じ理由で出るものは、道を分け合ってよい（番号は線の上でなく、箱の札に出す）"""
        return self.cross[label].get("trunk") if label in self.cross else None

    def seg_cost(self, a, b, src, dst):
        s = rect(a, b)
        near = self.near.get((a, b))
        if near is None:
            near = self.near[(a, b)] = [i for i, r in self.box.items() if hit(s, r, 6)]
        for i in near:
            if i not in (src, dst) or hit(s, self.box[i], -.5):
                return None
        cost, vert = s[2] - s[0] + s[3] - s[1], s[0] == s[2]
        for u, uv, key in self.used:
            same = key == self.key
            if uv == vert:
                k = 0 if vert else 1
                far = 0 if same else 1  # 別の線とは、端どうしで触れるのも不可（1 本に見える）。別の線の上で曲がる形も、曲がった先が重なるのでここで外れる
                if abs(u[k] - s[k]) < 6 and u[1 - k] < s[3 - k] + far and s[1 - k] < u[3 - k] + far:
                    if not same or abs(u[k] - s[k]) > .1:
                        return None
                    cost += 25
            elif hit(s, u, .01):
                # 別の線の曲がり角・端の上は通らない（交わってよいのは、線の途中どうしだけ）
                k = 0 if uv else 1
                if not same and min(abs(s[1 - k] - u[1 - k]), abs(s[1 - k] - u[3 - k])) < 6:
                    return None
                cost += 45
        return cost

    def route(self, src, dst):
        out, into = self.taken(False), self.taken(True)
        starts, ends = {}, {}
        for x, y, dx, dy, p in self.ports(src):
            if not any(abs(x - q[0]) < 1 and abs(y - q[1]) < 1 for q in out):
                side = (dx != 0) == (self.prefer == "v")
                starts[(x, y)] = (dx, dy, p + (12 if side and src not in self.centered else 0) + (60 if dy < 0 else 0))
        for x, y, dx, dy, p in self.ports(dst):
            if not any(abs(x - q[0]) < 1 and abs(y - q[1]) < 1 for q in into):
                side = (dx != 0) == (self.prefer == "v")
                ends[(x, y)] = (-dx, -dy, p + (12 if side else 0) + (60 if dy > 0 else 0))
        xs = sorted(self.vx | {p[0] for p in list(starts) + list(ends)})
        ys = sorted(self.hy | {p[1] for p in list(starts) + list(ends)})
        xi = {v: i for i, v in enumerate(xs)}
        yi = {v: i for i, v in enumerate(ys)}
        cache, seen, queue, n = {}, {}, [], 0
        for p, (dx, dy, c) in sorted(starts.items()):
            heapq.heappush(queue, (c, n, p, (dx, dy), None))
            n += 1
        while queue:
            c, _, p, d, prev = heapq.heappop(queue)
            if (p, d) in seen:
                continue
            seen[(p, d)] = prev
            if p in ends and ends[p][:2] == d and prev:
                pts, k = [], (p, d)
                while k:
                    pts.append(k[0])
                    k = seen[k]
                return self.clean(pts[::-1])
            for dx, dy in ((0, 1), (1, 0), (0, -1), (-1, 0)):
                if (dx, dy) == (-d[0], -d[1]) or (prev is None and (dx, dy) != d):
                    continue
                i, j = xi[p[0]] + dx, yi[p[1]] + dy
                if not (0 <= i < len(xs) and 0 <= j < len(ys)):
                    continue
                q = (xs[i], ys[j])
                key = (p, q) if p < q else (q, p)
                if key not in cache:
                    cache[key] = self.seg_cost(key[0], key[1], src, dst)
                step = cache[key]
                if step is None:
                    continue
                extra = ends[q][2] if q in ends and ends[q][:2] == (dx, dy) else 0
                heapq.heappush(queue, (c + step + (28 if (dx, dy) != d else 0) + extra, n, q, (dx, dy), (p, d)))
                n += 1
        return None

    @staticmethod
    def clean(pts):
        out = [pts[0]]
        for i in range(1, len(pts) - 1):
            a, b, c = out[-1], pts[i], pts[i + 1]
            if not (a[0] == b[0] == c[0] or a[1] == b[1] == c[1]):
                out.append(b)
        return out + [pts[-1]]

    def draw(self, edges, where):
        """edges = (from, to, 文字, class) の並び。通せない・文字を置けない矢印は、先頭に回して引き直す。
        回数だけで打ち切る（時計で打ち切ると、描くたびに結果が変わりうる）"""
        todo, mix, why, tried = list(edges), random.Random(0), "", {}
        for turn in range(self.tries):
            self.used, self.paths = [], []
            if turn and turn % 6 == 0:  # 同じ並びを行き来しないよう混ぜる。種を固定しているので、毎回同じ図になる
                mix.shuffle(todo)
            order = tuple(todo)
            if order in tried:  # 結果は並びだけで決まる。同じ並びは引き直さない
                k, why = tried[order]
                todo.insert(0, todo.pop(k))
                continue
            for k, edge in enumerate(todo):
                self.key = self.trunk(edge[2]) or (edge[1], edge[2] if edge[2] in self.cross else edge[3])
                pts = self.route(edge[0], edge[1])
                if pts is None:
                    why = "矢印 %s → %s の通り道が無い" % edge[:2]
                    break
                path = Path(edge, pts, self.key)
                self.paths.append(path)
                self.used += [(rect(p, q), p[0] == q[0], self.key) for p, q in path.segments()]
            else:
                miss = self.place()
                if miss is None:
                    return
                why = "矢印 %s → %s の%sを置く場所が無い" % (miss.src, miss.dst, "番号" if miss.label in self.cross else "文字")
                k = next(i for i, x in enumerate(todo) if x == (miss.src, miss.dst, miss.label, miss.cls))
            tried[order] = k, why
            todo.insert(0, todo.pop(k))
        raise DrawError(where, why + "。重ならずに描けないので、" + self.hint)

    # ----- 文字と番号を置く -----
    def busy(self, q, m=1):
        return any(hit(q, b, m) for b in self.box.values()) or any(hit(q, r[0]) for r in self.labels)

    def blocked(self, q):
        return q[0] < 2 or q[2] > self.w - 2 or q[1] < 0 or q[3] > self.h or any(hit(q, r) for r in self.heads)

    def others(self, q, path, m):
        return any(hit(q, rect(a, b), m) for p in self.paths if p is not path for a, b in p.segments())

    def place(self):
        """置けない矢印を返す。全部置けたら None"""
        self.labels, self.notes, self.pills = [], [], []
        cross = [p for p in self.paths if p.label in self.cross and not self.trunk(p.label)]
        for full in (True, False):  # まず「番号 + 種類」、置けなければ番号だけ（種類は下の表にある）
            for p in cross:
                if not any(x[1] is p for x in self.pills):
                    q = self.pill(p, full)
                    if q:
                        self.pills.append((q, p, full))
                        self.labels.append((q, "", p, -1))
        for p in cross:
            if not any(x[1] is p for x in self.pills):
                return p
        for p in self.paths:
            if p.label and p.label not in self.cross:
                r = self.words(p)
                if r is None:
                    return p
                self.labels.append(r)
        return None

    def long_first(self, p):
        return sorted(p.segments(), key=lambda q: -(abs(q[0][0] - q[1][0]) + abs(q[0][1] - q[1][1])))

    def pill_name(self, c, full):
        return c["no"] + (" " + c["word"] if full and c["word"] else "")

    def head_free(self, q):
        """番号が矢じりに重なると、どちら向きか読めない"""
        for p in self.paths:
            if p.label in self.cross:
                (ax, ay), (bx, by) = p.pts[-2:]
                if hit(q, rect((bx, by), (bx + sign(ax - bx) * 14, by + sign(ay - by) * 14)), 2):
                    return False
                (ax, ay), (bx, by) = p.pts[1], p.pts[0]
                if self.cross[p.label].get("kind") == "both" and hit(q, rect((bx, by), (bx + sign(ax - bx) * 14, by + sign(ay - by) * 14)), 2):
                    return False
        return True

    def pill(self, p, full):
        w = max(20, units(self.pill_name(self.cross[p.label], full)) * 11 + 14)
        for a, b in self.long_first(p):
            if abs(a[0] - b[0]) + abs(a[1] - b[1]) < (w + 16 if a[1] == b[1] else 34):
                continue
            for t in (.5, .42, .58, .34, .66, .26, .74, .18, .82, .1, .9):
                x, y = a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t
                q = (x - w / 2, y - 9, x + w / 2, y + 9)
                if not self.blocked(q) and not self.busy(q) and not self.others(q, p, 3) and self.head_free(q):
                    return q
        return None

    def words(self, p):
        w, best, spare = units(p.label) * 11.5 + 8, None, None
        # 流れの図では、分岐の文字を分かれ目の近くに置く
        for a, b in p.segments() if self.near_start else self.long_first(p):
            for t in (.5, .35, .65, .2, .8, .1, .9):
                x, y = a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t
                spots = [(x + 5, y - 8), (x - 5 - w, y - 8)] if a[0] == b[0] else [(x - w / 2, y - 18), (x - w / 2, y + 3)]
                for cx, cy in spots:
                    q = (cx, cy, cx + w, cy + 16)
                    if self.blocked(q) or self.busy(q) or any(hit(q, u[0], 1.5) for u in self.used):
                        continue
                    n, m = sum(1 for v in self.rules if q[1] < v < q[3]), sum(1 for v in self.frames if q[0] < v < q[2])
                    if m == 0 and (best is None or n < best[0]):
                        best = (n, q)
                    if spare is None or n + m < spare[0]:
                        spare = (n + m, q)
        if best:
            return (best[1], p.label, p, 0)
        for a, b in self.long_first(p):
            if abs(a[0] - b[0]) + abs(a[1] - b[1]) <= 22:
                continue
            for t in (.5, .4, .6, .3, .7, .2, .8):
                x, y = a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t
                q = (x - 9, y - 9, x + 9, y + 9)
                if not self.blocked(q) and not self.busy(q, 0) and not self.others(q, p, 3):
                    self.notes.append(p.label)
                    return (q, p.label, p, len(self.notes))
        return (spare[1], p.label, p, 0) if spare else None  # 番号も置けないときだけ、領域の枠に重ねる

    near_start = False

    # ----- SVG にする -----
    def marks(self):
        """図の下に並べる文字の印。またぐ結合の番号と混ざらないよう、その図では英字にする"""
        return [chr(97 + i) if self.cross else str(i + 1) for i in range(len(self.notes))]

    def span(self):
        ys = [v for b in self.box.values() for v in (b[1], b[3])] + [p[1] for q in self.paths for p in q.pts]
        ys += [v for r in self.labels for v in (r[0][1], r[0][3])]
        return min(ys), max(ys)

    @staticmethod
    def curve(pts):
        d = "M%g,%g" % pts[0]
        for (ax, ay), (bx, by), (cx, cy) in zip(pts, pts[1:], pts[2:]):
            r = min(6, (abs(ax - bx) + abs(ay - by)) / 2, (abs(cx - bx) + abs(cy - by)) / 2)
            d += "L%g,%gQ%g,%g %g,%g" % (bx - sign(bx - ax) * r, by - sign(by - ay) * r, bx, by,
                                        bx + sign(cx - bx) * r, by + sign(cy - by) * r)
        return d + "L%g,%g" % pts[-1]

    def svg_edges(self):
        s, trunks = [], {}
        thin = lambda p: p.label in self.cross and bool(self.cross[p.label]["allowed"])
        for p in self.paths:
            if thin(p):
                trunks.setdefault(self.trunk(p.label) or p.label, []).append('<path class="ed al" d="%s" marker-end="url(#al)"/>' % self.curve(p.pts))
        s += ['<g class="trunk">%s</g>' % "".join(v) for v in trunks.values()]
        for p in sorted(self.paths, key=lambda p: p.label in self.cross):
            d = self.curve(p.pts)
            c = self.cross.get(p.label)
            if thin(p):
                continue
            if not c:
                end = {"ed nw": "an", "ed fl": "af", "ed im": "ao"}.get(p.cls, "ar")
                s.append('<path class="%s" d="%s" marker-end="url(#%s)"/>' % (p.cls, d, end))
                continue
            k = c["change"] or "old"
            # 下に地の色の太い線を敷き、交わったところで手前の線が分かるようにする
            s.append('<path class="cs" d="%s"/><path class="x x-%s v-%s" d="%s"/>' % (d, k, c["shape"], d))
            if c["shape"] == "double":
                s.append('<path class="core" d="%s"/>' % d)
            s.append('<path class="tip" d="%s" marker-end="url(#x%s)"/>' % (d, k))
        return "".join(s)

    def svg_labels(self):
        s, marks = [], self.marks()
        for r, t, p, no in self.labels:
            if no > 0:
                s.append('<circle class="no" cx="%g" cy="%g" r="9"/>' % (r[0] + 9, r[1] + 9))
                s.append(text(r[0] + 9, r[1] + 13, [marks[no - 1]], "nt b", 10.5, 0, "middle"))
            elif no == 0:
                s.append(text(r[0] + 4, r[1] + 12, [t], ("el " + p.cls.replace("ed", "").strip()).strip(), 11.5))
        for q, p, full in self.pills:
            c = self.cross[p.label]
            s.append('<g class="p-%s%s"><rect class="pl" x="%g" y="%g" width="%g" height="18" rx="9"/>'
                     % (c["change"] or "old", " bad" if c["bad"] else "", q[0], q[1], q[2] - q[0]))
            s.append(text((q[0] + q[2]) / 2, q[1] + 13, [self.pill_name(c, full)], "pt b", 11, 0, "middle") + "</g>")
        return "".join(s)


# ---------- 処理の流れ ----------
LANES = {"side": "別の道", "main": "主な道", "fail": "失敗したとき"}


def flow(d, where):
    """別の道を左・主な道を中央・失敗を右に置く。行は、書いた順と矢印の向きから決める"""
    nodes, edges = d["nodes"], d["edges"]
    by = {n["id"]: n for n in nodes}
    order = {n["id"]: i for i, n in enumerate(nodes)}
    lane = {n["id"]: "fail" if n["type"] == "fail" else n.get("lane", "main") for n in nodes}
    lanes = [x for x in LANES if x in lane.values()]
    row, last, texts = {}, {}, {}
    for i, n in enumerate(nodes):
        r = last.get(lane[n["id"]], -1) + 1
        for ed in edges:
            if ed["to"] == n["id"] and order[ed["from"]] < i:
                p = ed["from"]
                beside = by[p]["type"] == "decision" and lane[p] != lane[n["id"]]
                r = max(r, row[p] + (0 if beside else 1))
        row[n["id"]] = last[lane[n["id"]]] = r
        at = "%s.nodes[%d]" % (where, i)
        px, lines = {"start": (196, 1), "end": (196, 1), "decision": (146, 2), "step": (152, 2), "fail": (206, 2)}[n["type"]]
        label = fit(at + ".label", n["label"], px, 13, lines, "✕ " if n["type"] == "fail" else "")
        texts[n["id"]] = (label, fit(at + ".body", n.get("body", ""), 206, 11.5, 3))

    def high(n):
        a, b = texts[n["id"]]
        return {"start": 40, "end": 48, "decision": 92}.get(n["type"], 20 + 16 * len(a) + 16 * len(b))

    hs = [max(high(n) for n in nodes if row[n["id"]] == r) for r in range(max(row.values()) + 1)]
    g = Grid([232] * len(lanes), hs, 84, 46, top=14 if len(lanes) > 1 else 0)
    g.near_start = True
    g.hint = "箱を減らすか、枝をまとめるか、脇の道に lane を使う"
    for n in nodes:
        g.put(n["id"], row[n["id"]], lanes.index(lane[n["id"]]), n["type"] in ("decision", "start", "end"))
        x1, y1, x2, y2 = g.box[n["id"]]
        m, half = (y1 + y2) / 2, high(n) / 2
        g.box[n["id"]] = (x1, m - half, x2, m + half)
        g.hy.add(m)
    if len(lanes) > 1:
        g.heads = [(0, 0, g.w, 26)]
        g.hy = {y for y in g.hy if y > 30}
    # 主な道を先に通し、戻る矢印を最後にする
    rank = lambda ed: (order[ed["to"]] < order[ed["from"]], lane[ed["from"]] != lane[ed["to"]])
    g.draw([(x["from"], x["to"], x.get("label", ""), "ed fl" if lane[x["to"]] == "fail" else "ed")
            for x in sorted(edges, key=rank)], where)
    s = []
    if len(lanes) > 1:
        s += [text(g.X[i] + 116, 18, [LANES[x]], "mu", 12, 0, "middle") for i, x in enumerate(lanes)]
    s.append(g.svg_edges())
    for n in nodes:
        x1, y1, x2, y2 = g.box[n["id"]]
        cx, cy, t, k = (x1 + x2) / 2, (y1 + y2) / 2, n["type"], n.get("kind", "ext")
        label, body = texts[n["id"]]
        s.append('<g class="n %s t-%s"><title>%s</title>' % (k, t, esc((n["label"] + " " + n.get("body", "")).strip())))
        if t in ("start", "end"):
            s.append('<rect x="%g" y="%g" width="%g" height="%g" rx="%g"/>' % (x1, y1, x2 - x1, y2 - y1, (y2 - y1) / 2))
            if t == "end":
                s.append('<rect class="in" x="%g" y="%g" width="%g" height="%g" rx="%g"/>'
                         % (x1 + 4, y1 + 4, x2 - x1 - 8, y2 - y1 - 8, (y2 - y1) / 2 - 4))
            s.append(text(cx, cy + 4.5, label, "fg b", 13, 0, "middle"))
        elif t == "decision":
            s.append('<path d="M%g,%gL%g,%gL%g,%gL%g,%gz"/>' % (cx, y1, x2, cy, cx, y2, x1, cy))
            s.append(text(cx, cy + .5 - (len(label) - 1) * 8, label, "fg b", 13, 16, "middle"))
            s.append(text(cx, cy + 28, [TAG[k]], "tg", 10.5, 0, "middle"))
        elif t == "fail":
            c = 12
            s.append('<path d="M%g,%gH%gL%g,%gV%gL%g,%gH%gL%g,%gV%gL%g,%gz"/>' % (
                x1 + c, y1, x2 - c, x2, y1 + c, y2 - c, x2 - c, y2, x1 + c, x1, y2 - c, y1 + c, x1 + c, y1))
            s.append(text(x1 + 14, y1 + 21, label, "fl b", 13, 16))
            s.append(text(x1 + 14, y1 + 22 + 16 * len(label), body, "fg", 11.5, 16))
        else:
            s.append('<rect x="%g" y="%g" width="%g" height="%g" rx="4"/>' % (x1, y1, x2 - x1, y2 - y1))
            s.append(text(x1 + 12, y1 + 21, label, "fg b", 13, 16))
            s.append(text(x2 - 10, y1 + 20, [TAG[k]], "tg", 10.5, 0, "end"))
            s.append(text(x1 + 12, y1 + 22 + 16 * len(label), body, "fg", 11.5, 16))
        s.append("</g>")
    s.append(g.svg_labels())
    shapes = [("s-pill", "始まり・終わり（二重線が終わり）"), ("s-rect", "処理")]
    shapes += [("s-dia", "判断")] if any(n["type"] == "decision" for n in nodes) else []
    shapes += [("s-oct", "失敗の行き先")] if "fail" in lanes else []
    legend = '<p class="lg">%s</p>' % "".join('<span><i class="%s"></i>%s</span>' % x for x in shapes)
    low, high_y = g.span()
    return (legend + svg(g.w, high_y + 12, "処理の流れ", "".join(s), 0 if len(lanes) > 1 else low - 12,
                         g.X[lanes.index("main")] - 60) + note_list(g.marks(), g.notes))


# ---------- モジュールのつながり ----------
def count_tag(n):
    return TAG[n["kind"]] + (" · %d ファイル" % n["files"] if n.get("files") else "")


def first_path(paths):
    return paths[0] + (" ほか" if len(paths) > 1 else "") if paths else "差分の外"


def runs(numbers):
    """続く番号は「1〜4」、離れた番号は「1・3」"""
    out = []
    for v in sorted(int(x) for x in numbers):
        if out and v == out[-1][1] + 1:
            out[-1][1] = v
        else:
            out.append([v, v])
    return "・".join("%d" % a if a == b else ("%d・%d" if b == a + 1 else "%d〜%d") % (a, b) for a, b in out)


def exceptions(numbers, px, size):
    """例外の番号の札。番号はここにしか出ないので、入らなければ区切りを狭くする（またぐ矢印は 10 本までなので、最も狭い箱にも入る）"""
    out = "例外 " + runs(numbers)
    return out if units(out) * size <= px else out.replace("・", ",")


def draw_box(g, n, at, w, right, up, size, cuts):
    """つながりの図の箱。right = 名前の左右の余白の合計、up = 札の下からの高さ"""
    x1, y1, _, y2 = g.box[n["id"]]
    s = ['<g class="n %s"><title>%s</title><rect x="%g" y="%g" width="%g" height="72" rx="%d"/>' % (n["kind"], esc(n["label"]), x1, y1, w, 18 if n["kind"] == "act" else 5)]
    s.append(text(x1 + 10, y1 + 20, short(at + ".label", n["label"], w - right, 12.5, 2, cuts), "fg b", 12.5, 16))
    if n.get("spot"):
        s.append(text(x1 + 10, y1 + 50, short(at + ".place", n["spot"], w - right, 10.5, 1, cuts, "場所: "), "mu", 10.5))
    tag, mine = count_tag(n), [c["no"] for c in g.cross.values() if c["trunk"] and c["from"] == n["id"]]
    if mine and n.get("spot"):
        both = tag + " · 例外 " + runs(mine)
        tag = both if units(both) * size <= w - right else exceptions(mine, w - right, size)
    elif mine:
        s.append(text(x1 + 10, y1 + 50, short(at + ".label（例外の番号）", exceptions(mine, w - right, 10.5), w - right, 10.5, 1, cuts), "tg", 10.5))
    return "".join(s) + text(x1 + 10, y2 - up, short(at + ".label（札）", tag, w - right, size, 1, cuts), "tg", size) + "</g>"


def layer_view(d, view, where, cuts):
    """領域の無い repo の図。層を横の帯にして上から並べる"""
    names = [x for x in d["layers"] if any(n["layer"] == x["id"] for n in view["nodes"])]
    head, rows, pos = 172, [], {}
    for x in names:
        ns = [n for n in view["nodes"] if n["layer"] == x["id"]]
        for i, n in enumerate(ns):
            pos[n["id"]] = (len(rows) + i // 4, n.get("col", i % 4))
        rows += [x] * -(-len(ns) // 4)
    ncol = max(c for _, c in pos.values()) + 1
    room = MAX_WIDTH - head - 36
    w = 186 if ncol * (186 + 36) <= room else 160
    # 横に並ぶ箱どうしの矢印に文字があれば、枠に収まる範囲で列の間を広げる（足りなければ番号になる）
    side = [units(ed.get("label", "")) * 11.5 + 24 for ed in view["edges"] if pos[ed["from"]][0] == pos[ed["to"]][0]]
    gx = int(min(max([36] + side), room // ncol - w))
    g = Grid([w] * ncol, [72] * len(rows), gx, 62, left=head - gx + 36, top=-14)
    g.hy = {y for y in g.hy if y > 6}
    for i, p in pos.items():
        g.put(i, *p)
    g.rules = [g.Y[i] - 31 for i in range(1, len(rows)) if rows[i] is not rows[i - 1]]
    g.heads = [(0, 0, head, g.h)]
    far = lambda ed: tuple(abs(pos[ed["from"]][i] - pos[ed["to"]][i]) for i in (0, 1))
    g.draw([(x["from"], x["to"], x.get("label", ""), "ed im" if x.get("type") == "implements" else "ed")
            for x in sorted(view["edges"], key=far)], where)
    s, r, bottom = [], 0, g.h - 14
    for i, x in enumerate(names):
        y1 = g.Y[r] - 30 if i else 2
        r += sum(1 for v in rows if v is x)
        y2 = g.Y[r] - 32 if r < len(rows) else bottom
        s.append('<g class="layer"><title>%s</title><rect class="bd%d" x="2" y="%g" width="%g" height="%g" rx="6"/>'
                 % (esc(x["name"] + " " + "・".join(x["paths"])), i % 2 + 1, y1, g.w - 4, y2 - y1))
        s.append('<rect class="hd" x="2" y="%g" width="6" height="%g" rx="3"/>' % (y1, y2 - y1))
        name = short("layers[%d].name" % d["layers"].index(x), x["name"], 148, 13, 2, cuts)
        cy = (y1 + y2) / 2 - 4
        s.append(text(18, cy - (len(name) - 1) * 8, name, "fg b", 13, 17))
        s.append(text(18, cy + 18 + (len(name) - 1) * 9, wrap(first_path(x["paths"]), 146, 10.5, 2), "mu", 10.5, 13) + "</g>")
    s.append(g.svg_edges())
    for i, n in enumerate(view["nodes"]):
        s.append(draw_box(g, n, "%s.nodes[%d]" % (where, i), w, 18, 9, 11, cuts))
    s.append(g.svg_labels())
    return svg(g.w, bottom + 4, view["title"], "".join(s)) + note_list(g.marks(), g.notes)


def number_cross(view, adapter):
    """領域をまたぐ矢印に番号を振る（書いた順）。印は文字の欄に入れて運ぶ（改行で始める。
    検査済みの文字には改行が無いので、書き手の文字と混ざらない）"""
    cross = {}
    for ed in view["edges"]:
        if ed.get("via"):
            no = str(len(cross) + 1)
            word, phrase, shape = VIA[ed["via"]]
            cross["\n" + no] = {"no": no, "from": ed["from"], "to": ed["to"], "label": ed["label"], "change": ed.get("change", ""),
                               "bad": ed["bad"], "allowed": ed.get("allowed", ""),
                               "trunk": (ed["from"], ed["allowed"]) if ed.get("allowed") else None, "via": ed["via"], "shape": shape,
                               "word": word.format(adapter=adapter), "phrase": phrase.format(adapter=adapter)}
    return cross


def domain_view(d, view, where, adapter, cuts):
    """領域を列・層を行にした表の形。列を広く取って描けなければ、箱を縦に積んだ置き方でやり直す"""
    cross = number_cross(view, adapter)
    least = max(len({n["domain"] for n in view["nodes"]}), 2)
    for cols in range(5, least - 1, -1):
        try:
            return _domain_view(d, view, where, cols, cross, cuts), cross
        except DrawError as x:
            last = x
    raise last


def _domain_view(d, view, where, cols, cross, cuts):
    nodes = view["nodes"]
    names = [x for x in d["layers"] if any(n["layer"] == x["id"] for n in nodes)]
    doms = [x for x in d["domains"] if any(n["domain"] == x["id"] for n in nodes)]
    ids = [x["id"] for x in doms]
    cell = lambda layer, x: [n for n in nodes if n["layer"] == layer["id"] and n["domain"] == x]
    most = {x: max(len(cell(layer, x)) for layer in names) for x in ids}
    wide = {x: 1 for x in ids}
    while sum(wide.values()) < cols and any(most[x] > wide[x] for x in ids):  # 箱の多い領域から列を増やす
        wide[max(ids, key=lambda x: most[x] / wide[x])] += 1
    first, ncol = {}, 0
    for x in ids:
        first[x] = ncol
        ncol += wide[x]
    rows, pos = [], {}
    for layer in names:
        for x in ids:
            for i, n in enumerate(cell(layer, x)):
                pos[n["id"]] = (len(rows) + i // wide[x], first[x] + i % wide[x])
        rows += [layer] * max(-(-len(cell(layer, x)) // wide[x]) for x in ids)
    head = 118
    gx = 50 if ncol > 4 else 56 if ncol == 4 else 70
    w = min(186, int((MAX_WIDTH - 2 - head - (ncol + 1) * gx) / ncol))
    # 領域の枠線と同じ位置には線路を置かない
    g = Grid([w] * ncol, [72] * len(rows), gx, 64, left=head - 14, top=12, tries=24,
             xt=[6] + list(range(18, gx - 16, 7)) + [gx - 6], yt=list(range(10, 58, 8)))
    g.cross = cross
    for i, p in pos.items():
        g.put(i, *p)
    g.hy = {y for y in g.hy if y > g.Y[0] - 22}
    g.rules = [g.Y[i] - 32 for i in range(1, len(rows)) if rows[i] is not rows[i - 1]]
    left = {x: g.X[first[x]] - 12 for x in ids}
    right = {x: g.X[first[x] + wide[x] - 1] + w + 12 for x in ids}
    top = g.Y[0] - 26
    g.heads = [(0, 0, g.w, top), (0, 0, head - 6, g.h)]
    g.frames = [v for x in ids for v in (left[x], right[x])]
    marks = iter(cross)
    edges = [(ed, next(marks) if ed.get("via") else ed.get("label", "")) for ed in view["edges"]]
    far = lambda x: (x[1] in cross, sum(abs(pos[x[0]["from"]][i] - pos[x[0]["to"]][i]) for i in (0, 1)))
    g.draw([(ed["from"], ed["to"], mark, "ed im" if ed.get("type") == "implements" else "ed") for ed, mark in sorted(edges, key=far)], where)
    s, r, bottom = [], 0, g.h - 16
    for i, layer in enumerate(names):
        y1 = g.Y[r] - 30 if i else top
        r += sum(1 for v in rows if v is layer)
        y2 = g.Y[r] - 34 if r < len(rows) else bottom
        for a, b in [(left[x], right[x]) for x in ids] + [(2, head - 8)]:
            s.append('<rect class="bd%d" x="%g" y="%g" width="%g" height="%g"/>' % (i % 2 + 1, a, y1, b - a, y2 - y1))
        s.append('<g class="layer"><title>%s</title><rect class="hd" x="2" y="%g" width="5" height="%g" rx="2.5"/>'
                 % (esc(layer["name"] + " " + "・".join(layer["paths"])), y1, y2 - y1))
        name = short("layers[%d].name" % d["layers"].index(layer), layer["name"], 92, 13, 3, cuts)
        s.append(text(15, (y1 + y2) / 2 + 4 - (len(name) - 1) * 8, name, "fg b", 13, 17) + "</g>")
    for x in doms:
        a, span = left[x["id"]], right[x["id"]] - left[x["id"]]
        s.append('<g class="domain"><title>%s</title><path class="dt" d="M%g,%gv-41q0,-7 7,-7h%gq7,0 7,7v41z"/>'
                 % (esc(x["name"] + " " + "・".join(x["paths"])), a, top, span - 14))
        s.append('<rect class="dh%s" x="%g" y="2" width="%g" height="%g" rx="7"/>' % (" sh" if x.get("shared") else "", a, span, bottom - 2))
        s.append(text(a + 12, 23, short("domains[%d].name" % d["domains"].index(x), x["name"], span - 20, 15, 1, cuts), "fg b", 15))
        s.append(text(a + 12, 40, wrap(first_path(x["paths"]), span - 20, 10.5, 1), "mu", 10.5) + "</g>")
    s.append(g.svg_edges())
    for i, n in enumerate(nodes):
        s.append(draw_box(g, n, "%s.nodes[%d]" % (where, i), w, 16, 8, 10.5, cuts))
    s.append(g.svg_labels())
    return svg(g.w, bottom + 2, view["title"], "".join(s)) + note_list(g.marks(), g.notes)


def overview(d, view, cross, where, cuts):
    """領域どうしの関係だけの図。同じ 2 つの領域の同じ向きの結合は 1 本に束ねる（書き手は何も足さない）"""
    doms = [x for x in d["domains"] if any(n["domain"] == x["id"] for n in view["nodes"])]
    dom = {n["id"]: n["domain"] for n in view["nodes"]}
    pairs = {}
    for c in cross.values():
        pairs.setdefault((dom[c["from"]], dom[c["to"]]), []).append(c)
    up = (len(doms) + 1) // 2
    g = Grid([210] * up, [56] * 2, 116, 96, left=-70, top=-40, xt=list(range(18, 100, 9)), yt=list(range(14, 84, 9)), tries=24)
    for i, x in enumerate(doms):
        g.put(x["id"], i // up, i % up)
    edges = []
    for i, ((a, b), cs) in enumerate(pairs.items()):
        changes = {c["change"] for c in cs}
        g.cross["\n%d" % i] = {"no": "・".join(c["no"] for c in cs), "word": cs[0]["word"] if len(cs) == 1 else "",
                              "change": "new" if "new" in changes else "mod" if "mod" in changes else "", "bad": any(c["bad"] for c in cs),
                              "allowed": all(c["allowed"] for c in cs),
                              "shape": cs[0]["shape"] if len({c["shape"] for c in cs}) == 1 else "solid"}
        edges.append((a, b, "\n%d" % i, "ed"))
    g.draw(edges, where)
    s = [g.svg_edges()]
    for x in doms:
        x1, y1, _, _ = g.box[x["id"]]
        files = sum(n.get("files", 0) for n in view["nodes"] if n["domain"] == x["id"])
        s.append('<rect class="ob%s" x="%g" y="%g" width="210" height="56" rx="7"/>' % (" sh" if x.get("shared") else "", x1, y1))
        s.append(text(x1 + 14, y1 + 24, short("domains[%d].name" % d["domains"].index(x), x["name"], 180, 15, 1, cuts), "fg b", 15))
        s.append(text(x1 + 14, y1 + 43, ["この PR で %d ファイル" % files if files else "差分の外"], "mu", 11.5))
    s.append(g.svg_labels())
    low, high = g.span()
    return svg(g.w, high + 12, "領域どうしの関係", "".join(s), low - 12)


def sample(shape, k="old"):
    core = '<path class="core" d="M1,5H33"/>' if shape == "double" else ""
    return '<svg class="ls" width="34" height="10" aria-hidden="true"><path class="x x-%s v-%s" d="M1,5H33"/>%s</svg>' % (k, shape, core)


def cross_table(d, view, cross):
    name = {x["id"]: x["name"] for x in d["domains"]}
    by = {n["id"]: n for n in view["nodes"]}
    rows = []
    for c in cross.values():
        a, b, k = by[c["from"]], by[c["to"]], c["change"] or "old"
        mark = '<small class="w">規約の外</small>' if c["bad"] else "<small>例外: %s</small>" % esc(c["allowed"]) if c["allowed"] else ""
        rows.append('<tr class="p-%s%s"><td><span class="pn">%s</span></td>' % (k, " bad" if c["bad"] else "", c["no"])
                    + "<td><b>%s</b> → <b>%s</b><small>%s → %s</small></td>"
                    % tuple(esc(v) for v in (name[a["domain"]], name[b["domain"]], a["label"], b["label"]))
                    + "<td>%s%s%s</td>" % (sample(c["shape"], k), esc(c["phrase"]), mark)
                    + '<td>%s</td><td class="ch">%s</td></tr>' % (esc(c["label"]), CHANGE[c["change"]]))
    return ('<div class="wrap tb"><table><thead><tr><th></th><th>依存する側 → される側</th><th>結合のしかた</th><th>何のため</th>'
            "<th>この PR</th></tr></thead><tbody>%s</tbody></table></div>" % "".join(rows))


def view_legend(view, cross):
    kinds = [k for k in ("new", "mod", "other", "ext", "act") if any(n["kind"] == k for n in view["nodes"])]
    out = '<span>色 = %s</span>' % "".join('<i class="k-%s"></i>%s' % (k, TAG[k]) for k in kinds)
    inner = [ed for ed in view["edges"] if not ed.get("via")]
    if any(ed.get("type") != "implements" for ed in inner):
        out += '<span><i class="l-old"></i>%s</span>' % ("領域の中の呼び出し" if cross else "呼び出し")
    if any(ed.get("type") == "implements" for ed in inner):
        out += '<span><i class="l-as"></i>インターフェースの実装（先が白抜き）</span>'
    out = '<p class="lg">%s<span>矢印 = 依存する側 → される側</span></p>' % out
    if cross:
        seen = {}
        for c in cross.values():
            if not c["allowed"]:
                seen.setdefault(c["via"], c)
        thin = any(c["allowed"] for c in cross.values())
        out += '<p class="lg"><span>領域をまたぐ結合（番号は下の表）:</span>%s%s%s%s</p>' % (
            "".join("<span>%s%s</span>" % (sample(seen[v]["shape"]), esc(seen[v]["word"])) for v in VIA if v in seen),
            '<span><i class="l-al"></i>細い灰色 = 規約が許す例外（番号は出どころの箱）</span>' if thin else "",
            "<span>Event は、受け取る側 → 出す側。データの流れとは逆</span>" if any(c["via"] == "event" for c in cross.values()) else "",
            '<span class="rd">赤い縁 = 規約の外</span>' if any(c["bad"] for c in cross.values()) else "")
    return out


def connection(d, view, where, warn, cuts):
    if not d.get("domains"):
        return view_legend(view, {}) + layer_view(d, view, where, cuts)
    adapter = d.get("adapter_name") or "Adapter"
    body, cross = domain_view(d, view, where, adapter, cuts)
    out = view_legend(view, cross)
    if cross and len({n["domain"] for n in view["nodes"]}) >= 4:
        try:
            out += "<h3>領域どうしの関係</h3>" + overview(d, view, cross, where, cuts) + "<h3>領域と層</h3>"
        except DrawError as x:
            # 同じ内容が下の表にあるので、この図だけのために全体を止めない
            warn.append("%s: 領域どうしの関係の図は省いた（%s）" % (where, x.message.split("。")[0]))
    return out + body + (cross_table(d, view, cross) if cross else "")


# ---------- 状態の移り変わり ----------
BY = {"hand": "手動", "time": "自動（時刻）", "event": "自動（出来事）"}
CREATE, GONE, INTO = "\ncreate", "\ngone", "\ninto"  # 図の中だけの印。値の id には改行が無いので、混ざらない
LAYOUTS = ((True, 1, 86), (True, 1, 62), (True, 2, 86), (False, 3, 86), (False, 2, 110), (False, 4, 70), (True, 3, 62), (True, 2, 140), (True, 4, 140))  # 左から右か・段の中の折り返し・列の間


class Frames(Grid):
    """枠を端に持てる線路。枠が端の線は枠の縁で止まり、枠と関係の無い線は枠に入らない。枠の見出しと縁の上には、どの線も通さない"""

    def __init__(self, *args, **kw):
        Grid.__init__(self, *args, **kw)
        self.zones, self.inside, self.bars = {}, {}, []

    def ports(self, i):
        if i not in self.zones:
            return Grid.ports(self, i)
        x1, y1, x2, y2 = self.zones[i]
        out = []
        for f in (.5, .3, .7, .15, .85):
            p = 0 if f == .5 else 6
            x = min(self.vx, key=lambda v: abs(v - x1 - (x2 - x1) * f))
            y = min(self.hy, key=lambda v: abs(v - y1 - (y2 - y1) * f))
            out += [(x, y2, 0, 1, p), (x, y1, 0, -1, p), (x2, y, 1, 0, p), (x1, y, -1, 0, p)]
        return out

    def seg_cost(self, a, b, src, dst):
        s = rect(a, b)
        k = 0 if s[0] == s[2] else 1
        for z, r in self.zones.items():
            if hit(s, r, -.5 if z in (src, dst) else 6) and src not in self.inside[z] and dst not in self.inside[z]:
                return None
            if any(abs(s[k] - v) < 4 for v in (r[k], r[k + 2])) and s[1 - k] < r[3 - k] and s[3 - k] > r[1 - k]:
                return None
        if any(hit(s, r, 2) for r in self.bars):
            return None
        return Grid.seg_cost(self, a, b, src, dst)


def mutual(m):
    """互いに手で変えられる値。これだけが枠になる"""
    return m.get("by") == "hand" and isinstance(m["from"], list) and isinstance(m["to"], list) and len(m["from"]) > 1 and set(m["from"]) == set(m["to"])


def boxed(d, m):
    """枠で描く行か。ほかの組と値を一部だけ分け合う組は、枠を重ねられないので、値の対ごとの両向きの線にする"""
    mine = set(m["from"])
    return mutual(m) and not any(mutual(o) and set(o["from"]) != mine and set(o["from"]) & mine for o in d["moves"])


def move_kind(m):
    return "skip" if m.get("skip") else "both" if mutual(m) else "hand" if m["by"] == "hand" else "auto"


def move_links(d, gather=False):
    """行を、枠・印・線に分ける。戻り値は（枠 → 中の値, 印 → まとめた値, (端, 端, 種別, change) → 行の並び）。
    gather なら、3 つ以上の行き先へ「作る」行も印にまとめる"""
    frames, marks, links = {}, {}, {}
    order = [n["id"] for n in d["nodes"]]
    for m in d["moves"]:
        if boxed(d, m) and not any(set(v) == set(m["from"]) for v in frames.values()):
            frames["\nframe%d" % len(frames)] = m["from"]
    home = {i: z for z, v in frames.items() for i in v}

    def side(v):
        """枠の値が全部そろっていれば、枠を端にする"""
        full = [z for z, x in frames.items() if set(x) <= set(v)]
        return full + [i for i in v if home.get(i) not in full]
    for m in d["moves"]:
        if mutual(m):
            pair = sorted(m["from"], key=order.index) if not boxed(d, m) else []
            for i, a in enumerate(pair):
                for b in pair[i + 1:]:
                    links.setdefault((a, b, "both", m.get("change", "")), []).append(m)
            continue
        src = [CREATE] if m["from"] == "create" else side(m["from"])
        dst = [GONE] if m["to"] == "gone" else side(m["to"])
        # 枠と、その中の値の間に線は引けない。同じ枠の中で動く行は、枠からではなく値から引く
        both = {home.get(i, i) for i in src} & {home.get(i, i) for i in dst}
        src, dst = ([i for z in v for i in (frames[z] if z in both and z in frames else [z])] for v in (src, dst))
        if len(dst) == 1:
            src = [i for i in src if i != dst[0]]
        if len(src) > 2:
            marks["\nany%d" % m["no"]] = m["from"]
            src = ["\nany%d" % m["no"]]
        if gather and src == [CREATE] and len(dst) > 2:
            mark = next((k for k, v in marks.items() if k.startswith(INTO) and set(v) == set(m["to"])), INTO + str(m["no"]))
            marks[mark], dst = m["to"], [mark]
        for a in src:
            for b in dst:
                if a != b:
                    links.setdefault((a, b, move_kind(m), m.get("change", "")), []).append(m)
    return frames, marks, links


def move_grid(d, wide, fold, gap, gather=False):
    """「作る」からの段の順に、枠を 1 まとまりとして置く。段の中は fold 個で折り返す"""
    frames, marks, links = move_links(d, gather)
    ids = [n["id"] for n in d["nodes"]]
    unit = {i: next((z for z, v in frames.items() if i in v), i) for i in ids}
    up = lambda i: unit.get(i, i)
    ways = [q for a, b, kind, _ in links for q in ([(a, b), (b, a)] if kind == "both" else [(a, b)])]
    ways += [(k, i) for k, v in marks.items() if k.startswith(INTO) for i in v]
    rank, todo = {CREATE: 0}, [CREATE]
    while todo:
        a = todo.pop(0)
        for x, y in ways:
            if up(x) == a and up(y) not in rank and y != GONE:
                rank[up(y)] = rank[a] + 1
                todo.append(up(y))
    clumps = list(dict.fromkeys(unit[i] for i in ids))
    for u in clumps:
        rank.setdefault(u, 1)
    for k, v in marks.items():
        if not k.startswith(INTO):
            rank[k] = max(rank[unit[i]] for i in v)
    if any(b == GONE for _, b, _, _ in links):
        rank[GONE] = max(rank.values()) + 1
    place, sizes, most = {}, [], 0
    for r in sorted(set(rank.values())):
        at, depth = 0, 1
        for u in [CREATE] + clumps + list(marks) + [GONE]:
            if rank.get(u) == r:
                inner = frames.get(u, [u])
                for k, i in enumerate(inner):
                    place[i] = (len(sizes) + k // fold, at + k % fold)
                    depth = max(depth, k // fold + 1)
                at += min(len(inner), fold)
        most = max(most, at)
        sizes += [30 if r in (rank[CREATE], rank.get(GONE)) else None] * depth
    # 値はコードの語で、書き手が短くできない。長いものがあるときだけ箱を広げる（いつも広げると、幅に収まらない図が増える）
    w, h = 160 if any(units(n["value"]) * 10.5 > 136 for n in d["nodes"]) else 146, 62
    g = (Frames([x or w for x in sizes], [h] * most, gap, 60, prefer="h", tries=24) if wide
         else Frames([w] * most, [x or h for x in sizes], gap, 60, tries=24))
    for i, (main, cross) in place.items():
        g.put(i, *((cross, main) if wide else (main, cross)))
    # 「作る」「消える」は、ほかの箱の真ん中にそろえる
    real = [g.box[i] for i in place if i not in (CREATE, GONE)]
    cx, cy = (min(b[0] for b in real) + max(b[2] for b in real)) / 2, (min(b[1] for b in real) + max(b[3] for b in real)) / 2
    for i in (CREATE, GONE):
        if i in g.box:
            b = g.box[i]
            g.box[i] = (b[0], cy - 15, b[0] + 30, cy + 15) if wide else (cx - 15, b[1], cx + 15, b[1] + 30)
    for k in marks:
        b, dy = g.box[k], 0 if k.startswith(INTO) else 16  # 入る線が 3 本まで並ぶ印は、番号が重ならないよう低くしない
        g.box[k] = (b[0] + 15, b[1] + dy, b[2] - 15, b[3] - dy)
    for z, v in frames.items():
        bs = [g.box[i] for i in v]
        g.zones[z] = (min(b[0] for b in bs) - 20, min(b[1] for b in bs) - 24, max(b[2] for b in bs) + 20, max(b[3] for b in bs) + 18)
        g.inside[z] = v
    return g, frames, marks, links


def frame_marks(d, zone, inside):
    """枠の見出しの右に並べる番号。同じ change の行は 1 つの札にまとめる"""
    out, x = [], zone[0] + 126
    for change in ("", "mod", "new"):
        same = [str(m["no"]) for m in d["moves"] if boxed(d, m) and set(m["from"]) == set(inside) and m.get("change", "") == change]
        if same:
            w = max(20, units("・".join(same)) * 11 + 12)
            out.append(((x, zone[1] + 4, x + w, zone[1] + 20), "・".join(same), change))
            x += w + 5
    return out


def outer_word(g, i, word):
    """「作る」「消える」の文字。線の出ていない側に置く"""
    x1, y1, x2, y2 = g.box[i]
    w = units(word) * 11 + 4
    cx, cy = (x1 + x2) / 2, (y1 + y2) / 2
    for q in ((cx - w / 2, y2 + 4, cx + w / 2, y2 + 20), (cx - w / 2, y1 - 20, cx + w / 2, y1 - 4), (x1 - w - 5, cy - 8, x1 - 5, cy + 8), (x2 + 5, cy - 8, x2 + w + 5, cy + 8)):
        if not g.blocked(q) and not g.busy(q) and not g.others(q, None, 2) and not any(hit(q, z) for z in g.zones.values()):
            return q
    return None


def draw_moves(d, where, wide, fold, gap, gather=False):
    """1 つの置き方で線と札を置く。戻り値は（線路, 枠の番号, 「作る」「消える」の文字, 印）"""
    g, frames, marks, links = move_grid(d, wide, fold, gap, gather)
    if g.w > MAX_WIDTH:
        raise DrawError(where, "幅が枠に収まらない")
    tags = {z: frame_marks(d, r, frames[z]) for z, r in g.zones.items()}
    for z, r in g.zones.items():
        if any(i not in frames[z] and hit(b, r) for i, b in g.box.items()) or any(o != z and hit(r, q) for o, q in g.zones.items()) or tags[z][-1][0][2] > r[2] - 4:
            raise DrawError(where, "枠を置く場所が無い")
        g.bars.append((r[0] + 6, r[1] + 3, tags[z][-1][0][2], r[1] + 21))
    g.heads = list(g.bars)
    # 状態の図の線は口を分け合わない。口の数を超えていれば、引いてみるまでもなく描けない
    if any(sum(i in x[:2] for x in links) > len(g.ports(i)) for i in list(g.box) + list(g.zones)):
        raise DrawError(where, "1 つの箱に集まる線が多すぎる")
    edges = []
    for n, ((a, b, kind, change), ms) in enumerate(links.items()):
        # 札には、自動の行が 1 つのときだけ、きっかけも出す（置けなければ番号だけ。きっかけは下の表にある）
        g.cross["\n%d" % n] = {"no": "・".join(str(m["no"]) for m in ms), "word": ms[0]["trigger"] if kind == "auto" and len(ms) == 1 else "", "kind": kind, "change": change}
        edges.append((a, b, "\n%d" % n, "mv " + kind))
    g.draw(sorted(edges, key=lambda e: e[3] != "mv auto"), where)
    words = {}
    for i, word in ((CREATE, "作る"), (GONE, "消える")):
        if i in g.box:
            words[i] = outer_word(g, i, word)
            if words[i] is None:
                raise DrawError(where, "「%s」の文字を置く場所が無い" % word)
            g.labels.append((words[i], "", None, -1))
    # 行を黙って落とさない。番号だけでなく、どこからどこへの組も、描いた線と枠からそろうかを見る
    inside = lambda i: frames.get(i) or marks.get(i) or [i]
    want = {(m["no"], a, b) for m in d["moves"] for a in ([CREATE] if m["from"] == "create" else m["from"]) for b in ([GONE] if m["to"] == "gone" else m["to"]) if a != b}
    drawn = {(int(n), a, b) for p in g.paths for n in g.cross[p.label]["no"].split("・") for a in inside(p.src) for b in inside(p.dst)}
    drawn |= {(n, b, a) for n, a, b in drawn if any(m["no"] == n and mutual(m) for m in d["moves"])}
    drawn |= {(int(n), a, b) for z, v in tags.items() for _, t, _ in v for n in t.split("・") for a in frames[z] for b in frames[z]}
    if {x for x in drawn if x[1] != x[2]} != want:
        raise DrawError(where, "図に出ない行がある")
    return g, tags, words, marks


def edge_pill(q, name, change, kind):
    return ('<g class="q-%s q %s"><rect class="pl" x="%g" y="%g" width="%g" height="%g" rx="%g"/>' % (change or "old", kind, q[0], q[1], q[2] - q[0], q[3] - q[1], (q[3] - q[1]) / 2)
            + text((q[0] + q[2]) / 2, (q[1] + q[3]) / 2 + 4, [name], "pt b", 11, 0, "middle") + "</g>")


def states(d, where):
    """互いに手で変えられる値を枠でまとめ、自動の移動だけを太い矢印で目立たせる"""
    nodes = d["nodes"]
    texts = [(fit("%s.nodes[%d].label" % (where, i), n["label"], 131, 13, 1), fit("%s.nodes[%d].value" % (where, i), n["value"], 148, 10.5, 1)) for i, n in enumerate(nodes)]
    # 「作る」行を印にまとめるのは、どの置き方でも描けないときだけ（まとめると、行き先を図の線で追えない）
    fans = any(m["from"] == "create" and len(m["to"]) > 2 for m in d["moves"])
    for how in LAYOUTS + tuple(x + (True,) for x in LAYOUTS if fans):
        try:
            g, tags, words, marks = draw_moves(d, where, *how)
            break
        except DrawError as x:
            last = x.message.split("。")[0]
            for mark, name in [(CREATE, "作る"), (GONE, "消える")] + [("\nframe%d" % i, "枠") for i in range(4)] + [("\nany%d" % no, "印") for no in range(99, 0, -1)] + [(INTO + str(no), "印") for no in range(99, 0, -1)]:
                last = last.replace(mark, name)
    else:
        raise DrawError(where, last + "。重ならずに描けないので、値を絞り、題名に「一部」と書く")
    s = []
    for z, r in g.zones.items():
        s.append('<g class="fr"><title>手で互いに変えられる</title><rect x="%g" y="%g" width="%g" height="%g" rx="10"/>' % (r[0], r[1], r[2] - r[0], r[3] - r[1]))
        s.append(text(r[0] + 10, r[1] + 16, ["手で互いに変えられる"], "fg", 11) + "".join(edge_pill(q, t, change, "hand") for q, t, change in tags[z]) + "</g>")
    both = lambda p: g.cross[p.label]["kind"] == "both"
    for p in sorted(g.paths, key=lambda p: g.cross[p.label]["kind"] == "auto"):
        s.append('<path class="%s" d="%s" %smarker-end="url(#%s)"/>' % (p.cls, g.curve(p.pts), 'marker-start="url(#sb)" ' if both(p) else "", {"auto": "sa", "skip": "ar"}.get(g.cross[p.label]["kind"], "sh")))
    out = {i for m in d["moves"] if m["from"] != "create" for i in m["from"]}
    for n, (label, value) in zip(nodes, texts):
        x1, y1, x2, y2 = g.box[n["id"]]
        s.append('<g class="n %s st"><title>%s</title><rect x="%g" y="%g" width="%g" height="%g" rx="20"/>' % (n["kind"], esc(n["value"]), x1, y1, x2 - x1, y2 - y1))
        if n["id"] not in out:
            s.append('<rect class="in" x="%g" y="%g" width="%g" height="%g" rx="16"/>' % (x1 + 4, y1 + 4, x2 - x1 - 8, y2 - y1 - 8))
        s.append(text((x1 + x2) / 2, y1 + 23, label, "fg b", 13, 0, "middle") + text((x1 + x2) / 2, y1 + 38, value, "mu", 10.5, 0, "middle"))
        s.append(text((x1 + x2) / 2, y1 + 52, [("" if n["id"] in out else "終わり · ") + TAG[n["kind"]]], "tg", 10.5, 0, "middle") + "</g>")
    for i, q in words.items():
        x1, y1, x2, y2 = g.box[i]
        cx, cy = (x1 + x2) / 2, (y1 + y2) / 2
        name = "作る" if i == CREATE else "消える"
        s.append('<g class="mk %s"><title>%s</title><circle cx="%g" cy="%g" r="15"/>' % ("ini" if i == CREATE else "fin", name, cx, cy)
                 + ('<circle class="core2" cx="%g" cy="%g" r="9"/>' % (cx, cy) if i == GONE else "") + text((q[0] + q[2]) / 2, q[1] + 12, [name], "mu", 11, 0, "middle") + "</g>")
    for i, v in marks.items():
        x1, y1, x2, y2 = g.box[i]
        into = i.startswith(INTO)
        name = ("どの値へも" if into else "どの値からも") if len(v) == len(nodes) else ("%d 個の値へ" if into else "%d 個の値から") % len(v)
        s.append('<g class="mk any"><title>%s</title><rect x="%g" y="%g" width="%g" height="%g" rx="4"/>' % (name, x1, y1, x2 - x1, y2 - y1) + text((x1 + x2) / 2, (y1 + y2) / 2 + 4, [name], "fg", 11.5, 0, "middle") + "</g>")
    for q, p, full in g.pills:
        c = g.cross[p.label]
        s.append(edge_pill(q, g.pill_name(c, full), c["change"], c["kind"]))
    low, high = g.span()
    low, high = min([low] + [r[1] for r in g.zones.values()]), max([high] + [r[3] for r in g.zones.values()])
    return move_legend(d, out) + svg(g.w, high + 12, d["title"], "".join(s), low - 12) + move_table(d)


def move_legend(d, out):
    kinds, changes = {move_kind(m) for m in d["moves"] if not boxed(d, m)}, {m.get("change") for m in d["moves"]}
    items = [("l-au", "時刻や出来事で、自動に移る", "auto" in kinds), ("l-ha", "人の操作で移る", "hand" in kinds), ("l-ha", "両向きの矢印 = 手で互いに変えられる", "both" in kinds), ("l-rp", "間の状態を省いた（直接の移り変わりではない）", "skip" in kinds),
             ("k-fr", "枠 = 手で互いに変えられる値", any(boxed(d, m) for m in d["moves"])), ("k-new s-pill", "番号の縁が青 = この PR で足した", "new" in changes), ("k-mod s-pill", "番号の縁が橙 = この PR で変えた", "mod" in changes)]
    return '<p class="lg">%s%s<span>番号は下の表</span></p>' % ("".join('<span><i class="%s"></i>%s</span>' % (c, t) for c, t, used in items if used),
                                                          "<span>二重線の枠 = 終わりの状態</span>" if any(n["id"] not in out for n in d["nodes"]) else "")


def move_table(d):
    label = {n["id"]: n["label"] for n in d["nodes"]}
    side = lambda v: "（無い）" if v == "create" else "（消える）" if v == "gone" else "どの値でも" if set(v) == set(label) else "・".join(label[i] for i in v)
    rows = []
    for m in d["moves"]:
        cells = [side(m["from"]), m.get("trigger", ""), "間を省いた" if m.get("skip") else BY[m["by"]], m.get("when", ""), side(m["to"]), m.get("then", "")]
        rows.append('<tr class="q-%s %s"><td><span class="pn">%d</span></td>%s<td class="ch">%s</td></tr>' % (
            m.get("change") or "old", move_kind(m), m["no"], "".join('<td%s>%s</td>' % (' class="by"' if i == 2 else "", esc(c)) for i, c in enumerate(cells)), CHANGE[m.get("change", "")]))
    return ('<div class="wrap tb"><table class="mt9"><thead><tr>%s</tr></thead><tbody>%s</tbody></table></div>'
            % ("".join("<th>%s</th>" % x for x in ("番号", "どこから", "きっかけ", "種別", "条件", "どこへ", "その後に起きること", "この PR")), "".join(rows)))


# ---------- 処理の順番 ----------
def sequence(d, where):
    """線路は探さず、主体ごとの縦線の間の決まった位置に置く"""
    actors, steps = d["actors"], d["steps"]
    n = len(actors)
    colw, note = max(140, min(190, 730 // n)), 244
    x = {a["id"]: 40 + colw * i + colw / 2 for i, a in enumerate(actors)}
    right, y, ys, labels, whys = 40 + colw * n, 106, [], [], []
    for i, st in enumerate(steps):
        at = "%s.steps[%d]" % (where, i)
        apart = abs(x[st["from"]] - x[st["to"]])
        label = fit(at + ".label", st["label"], apart - 28 if apart else colw - 52, 12, 2)
        why = fit(at + ".reason", st["reason"], note - 24, 11.5, 3) if st.get("after") else []
        y += (len(label) - 1) * 15
        ys.append(y)
        labels.append(label)
        whys.append(why)
        y += max(46 if apart else 56, 32 + len(why) * 15 if why else 0)
    bottom = y - 18
    s = ['<path class="ll" d="M%g,70V%g"/>' % (x[a["id"]], bottom) for a in actors]
    for i, st in enumerate(steps):
        a, b, yy, label = x[st["from"]], x[st["to"]], ys[i], labels[i]
        cls = {"call": "ed", "async": "ed as", "reply": "ed rp"}[st.get("type", "call")]
        if a == b:
            q = -1 if a == max(x.values()) else 1  # 右端の主体は、右の約束の欄に当たるので左へ折り返す
            s.append('<path class="%s" marker-end="url(#ar)" d="M%g,%gh%dv16h%d"/>' % (cls, a + 10 * q, yy, 20 * q, -20 * q))
            s.append(text(a + 36 * q, yy + 12 - (len(label) - 1) * 8, label, "fg hl", 12, 15, "start" if q > 0 else "end"))
        else:
            s.append('<path class="%s" marker-end="url(#ar)" d="M%g,%gH%g"/>' % (cls, a + (12 if b > a else -12), yy, b))
            s.append(text((a + b) / 2, yy - 6 - (len(label) - 1) * 15, label, "fg hl", 12, 15, "middle"))
        s.append('<circle class="no" cx="%g" cy="%g" r="10"/>' % (a, yy))
        s.append(text(a, yy + 4, [str(i + 1)], "nt b", 11, 0, "middle"))
    s.append(text(right + 34, 30, ["順番の約束（入れ替えると困る）"], "mu", 12))
    for i, st in enumerate(steps):
        if st.get("after"):
            s.append('<rect class="rn" x="%g" y="%g" width="%g" height="%g" rx="5"/>' % (right + 30, ys[i] - 15, note, 26 + 15 * len(whys[i])))
            s.append(text(right + 40, ys[i] + 2, ["%s の後に %d" % ("・".join(str(v) for v in st["after"]), i + 1)], "fl b", 12))
            s.append(text(right + 40, ys[i] + 18, whys[i], "fg", 11.5, 15))
    for i, a in enumerate(actors):
        label = fit("%s.actors[%d].label" % (where, i), a["label"], colw - 24, 12.5, 2)
        s.append('<g class="n %s"><rect x="%g" y="8" width="%g" height="62" rx="5"/>' % (a["kind"], x[a["id"]] - colw / 2 + 6, colw - 12))
        s.append(text(x[a["id"]], 34 - (len(label) - 1) * 8, label, "fg b", 12.5, 16, "middle"))
        s.append(text(x[a["id"]], 61, [TAG[a["kind"]]], "tg", 10.5, 0, "middle") + "</g>")
    used = {st.get("type", "call") for st in steps}
    words = [("call", "l-old", "呼び出し（終わるまで待つ）"), ("async", "l-as", "依頼だけ（待たない）"), ("reply", "l-rp", "返事")]
    legend = '<p class="lg">%s<span>数字 = 起きる順</span></p>' % "".join(
        '<span><i class="%s"></i>%s</span>' % (c, t) for k, c, t in words if k in used)
    return legend + svg(right + 30 + note + 8, bottom + 4, d["title"], "".join(s))


# ---------- ページ ----------
CSS = """
*{box-sizing:border-box}html{background:var(--bg);color:var(--fg);color-scheme:dark}
body{margin:0 auto;max-width:1120px;padding:24px 16px 48px;font:15px/1.65 -apple-system,BlinkMacSystemFont,"Hiragino Sans","Noto Sans JP",sans-serif}
h1{font-size:22px;line-height:1.4;margin:0 0 4px;overflow-wrap:anywhere}h2{font-size:17px;margin:32px 0 8px}h3{font-size:14px;margin:14px 0 4px}
p{margin:6px 0}.mt{color:var(--mu);font-size:13px;overflow-wrap:anywhere}
.at{position:absolute;top:0;width:1px;height:1px;scroll-initial-target:nearest}
.wrap{position:relative;overflow-x:auto;background:var(--panel);border:1px solid var(--rule);border-radius:8px;padding:10px 0}
svg{display:block;margin:0 auto}svg text{font-family:inherit}svg.df{position:absolute}
.row{display:flex;gap:8px;align-items:stretch}.row>.c{flex:1 1 0;min-width:0;background:var(--box);border:1px solid var(--rule);border-radius:6px;padding:10px 12px;overflow-wrap:anywhere}
.c b{display:block}.c ol{margin:4px 0 0;padding-left:20px}.c.goal{border-color:var(--new);border-width:2px}.c.prob{border-color:var(--fail);border-width:2px}.a{align-self:center;color:var(--mu)}
.fg{fill:var(--fg)}.mu{fill:var(--mu)}.fl{fill:var(--fail)}.b{font-weight:600}
.n rect,.n path{fill:var(--box);stroke:var(--c);stroke-width:2}.n .in{fill:none;stroke-width:1.2}.n .tg{fill:var(--c)}
.new{--c:var(--new)}.mod{--c:var(--mod)}.other{--c:var(--other)}.act{--c:var(--auto)}.ext,.same{--c:var(--ext)}.gone{--c:var(--fail)}.n.t-fail{--c:var(--fail)}
.n.ext rect,.n.ext path{stroke-dasharray:5 4;stroke-width:1.4}.n.same rect{stroke-width:1.4}.n.gone rect{stroke-dasharray:2 3}
.n.t-start rect,.n.t-end rect{stroke:var(--fg);stroke-dasharray:none;stroke-width:1.6}.n.t-end .in{stroke-width:1}.n.t-fail path{stroke-dasharray:none;stroke-width:2}
.ed{fill:none;stroke:var(--line);stroke-width:1.4}.ed.nw{stroke:var(--new);stroke-width:2.4}.ed.fl{stroke:var(--fail)}.ed.im,.ed.as{stroke-dasharray:6 4}.ed.rp{stroke-dasharray:2 3}.ed.al{stroke:var(--ext);stroke-width:1.2}.aa{fill:var(--ext)}
.el{fill:var(--fg)}.el.nw{fill:var(--new);font-weight:600}.el.fl{fill:var(--fail)}.hl{paint-order:stroke;stroke:var(--panel);stroke-width:5px;stroke-linejoin:round}
.bd1{fill:var(--band1)}.bd2{fill:var(--band2)}.hd{fill:var(--mu)}
.mv{fill:none;stroke:var(--fg);stroke-width:1.3}.mv.auto{stroke:var(--auto);stroke-width:3.2}.mv.skip{stroke:var(--line);stroke-dasharray:2 3}.sa{fill:var(--auto)}.sh{fill:var(--fg)}
.fr>rect{fill:var(--band2);stroke:var(--mu);stroke-dasharray:7 4;stroke-width:1.4}.mk circle{fill:var(--fg)}.mk.fin circle{fill:var(--panel);stroke:var(--fg);stroke-width:1.6}.mk.fin .core2{fill:var(--fg)}.mk rect{fill:var(--box);stroke:var(--mu);stroke-dasharray:2 3}
.q .pl{fill:var(--box);stroke:var(--fg)}.q.auto .pl{stroke:var(--auto)}.q.skip .pl{stroke:var(--line)}.q .pt{fill:var(--fg)}.q.q-new .pl{stroke:var(--new);stroke-width:3}.q.q-mod .pl{stroke:var(--mod);stroke-width:3}
.ll{stroke:var(--rule);stroke-width:1.5;stroke-dasharray:4 4;fill:none}.no{fill:var(--fg)}.nt{fill:var(--bg)}.rn{fill:var(--box);stroke:var(--fail);stroke-width:1.2}
.ah{fill:var(--line)}.an{fill:var(--new)}.af{fill:var(--fail)}.ao{fill:var(--panel);stroke:var(--line);stroke-width:1.4}
.x{fill:none;stroke-width:2.6}.x-new{stroke:var(--new)}.x-mod{stroke:var(--mod)}.x-old{stroke:var(--fg)}.tip{fill:none;stroke:none}
.v-dash{stroke-dasharray:9 5}.v-dot{stroke-dasharray:1 6;stroke-linecap:round;stroke-width:3.6}.v-double{stroke-width:6}
.core{fill:none;stroke:var(--panel);stroke-width:2.4}.cs{fill:none;stroke:var(--band1);stroke-width:9}
.mx-new{fill:var(--new)}.mx-mod{fill:var(--mod)}.mx-old{fill:var(--fg)}
.pl{stroke-width:1.6;fill:var(--box)}.p-new .pl{fill:var(--new);stroke:var(--new)}.p-mod .pl{fill:var(--mod);stroke:var(--mod)}.p-old .pl{stroke:var(--fg)}
.p-new .pt,.p-mod .pt{fill:var(--bg)}.p-old .pt{fill:var(--fg)}.bad .pl{stroke:var(--fail);stroke-width:3}
.dh{fill:none;stroke:var(--mu);stroke-width:1.6}.dt{fill:var(--head)}.ob{fill:var(--head);stroke:var(--mu);stroke-width:1.6}.dh.sh,.ob.sh{stroke-dasharray:7 4}
.tb{margin-top:8px;padding:0}table{border-collapse:collapse;width:100%;min-width:760px;font-size:13px;line-height:1.5}
th,td{text-align:left;padding:6px 10px;border-top:1px solid var(--rule);vertical-align:top}th{color:var(--mu);font-weight:600;border-top:0}
td small{display:block;color:var(--mu)}td small.w{color:var(--fail);font-weight:600}
.pn{display:inline-block;min-width:22px;text-align:center;border-radius:10px;border:1.6px solid var(--fg);font-weight:600;line-height:18px;font-size:12px}
.p-new .pn{background:var(--new);border-color:var(--new);color:var(--bg)}.p-mod .pn{background:var(--mod);border-color:var(--mod);color:var(--bg)}
.bad .pn{border-color:var(--fail);box-shadow:0 0 0 1.4px var(--fail)}.p-new .ch{color:var(--new);font-weight:600}.p-mod .ch{color:var(--mod);font-weight:600}
.mt9 .auto .pn{border-color:var(--auto)}.mt9 .auto .by{color:var(--auto);font-weight:600}.mt9 .q-new .pn{border-color:var(--new);border-width:3px}.mt9 .q-mod .pn{border-color:var(--mod);border-width:3px}.mt9 .q-new .ch{color:var(--new);font-weight:600}.mt9 .q-mod .ch{color:var(--mod);font-weight:600}
svg.ls{display:inline-block;margin:0 8px 0 0;vertical-align:middle}.rd{color:var(--fail)}
.lg{display:flex;flex-wrap:wrap;gap:4px 18px;color:var(--mu);font-size:12.5px;margin:4px 0 8px}.lg span{display:inline-flex;align-items:center;gap:6px}
.lg em{font-style:normal;font-size:11px;font-weight:600;background:var(--fg);color:var(--bg);border-radius:9px;min-width:18px;text-align:center}
.lg i{display:inline-block;width:22px;height:13px;border:1.6px solid var(--fg)}.lg .s-pill{border-radius:8px}.lg .s-rect{border-radius:2px}.lg .s-dia{width:12px;height:12px;transform:rotate(45deg);margin:0 5px}.lg .s-oct{border-color:var(--fail);border-radius:5px}
.lg .k-new{border-color:var(--new)}.lg .k-mod{border-color:var(--mod)}.lg .k-other{border-color:var(--other)}.lg .k-ext{border-color:var(--ext);border-style:dashed}.lg .k-act{border-color:var(--auto);border-radius:6px}
.lg .l-new,.lg .l-old,.lg .l-as,.lg .l-rp,.lg .l-al,.lg .l-au,.lg .l-ha{height:0;border:0;border-top:2.4px solid var(--new)}.lg .l-old{border-top:1.7px solid var(--line)}.lg .l-as{border-top:1.7px dashed var(--line)}.lg .l-rp{border-top:1.7px dotted var(--line)}.lg .l-al{border-top:1.2px solid var(--ext)}.lg .l-au{border-top:3.2px solid var(--auto)}.lg .l-ha{border-top:1.3px solid var(--fg)}.lg .k-fr{border:1.4px dashed var(--mu);border-radius:3px}
details{margin:10px 0}summary{cursor:pointer;font-weight:600}li{overflow-wrap:anywhere}code{font-size:12.5px}
@media(max-width:600px){.row{flex-direction:column}.row .a{transform:rotate(90deg)}svg{margin:0}}
"""


def markers():
    def one(i, size, cls):
        return ('<marker id="%s" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="%d" markerHeight="%d" markerUnits="userSpaceOnUse" orient="auto">'
                '<path class="%s" d="M0.5,0.5L9.5,5L0.5,9.5z"/></marker>' % (i, size, size, cls))
    inner = [one("ar", 10, "ah"), one("an", 11, "an"), one("af", 10, "af"), one("ao", 13, "ao"), one("al", 9, "aa"), one("sa", 13, "sa"), one("sh", 10, "sh")]
    inner.append('<marker id="sb" viewBox="0 0 10 10" refX="1" refY="5" markerWidth="10" markerHeight="10" markerUnits="userSpaceOnUse" orient="auto"><path class="sh" d="M9.5,0.5L0.5,5L9.5,9.5z"/></marker>')
    inner += [one("x" + k, 14, "mx-" + k) for k in ("new", "mod", "old")]
    return '<svg class="df" width="0" height="0" aria-hidden="true"><defs>%s</defs></svg>' % "".join(inner)


SOURCE = {"plan": "計画と差分から書いた", "plans": "段ごとの計画と差分から書いた", "diff": "計画なし。コミットと差分から書いた"}
REST_MAX = 200


def rest_section(rest):
    """1 枚目の図に入らなかったファイル。箱の数と合わせて、差分の全部が 1 回ずつ数えられる"""
    if not rest:
        return ""
    groups = {}
    for f in rest:
        groups.setdefault("/".join(f.split("/")[:-1][:3]) + "/" if "/" in f else "（直下）", []).append(f)
    out = '<details class="rest"><summary>図に入れていないファイル %d 件</summary><p class="mt">%s</p><ul>%s</ul>' % (
        len(rest), esc("・".join("%s %d 件" % (k, len(v)) for k, v in sorted(groups.items()))),
        "".join("<li><code>%s</code></li>" % esc(f) for f in rest[:REST_MAX]))
    return out + ("<p>ほか %d 件</p>" % (len(rest) - REST_MAX) if len(rest) > REST_MAX else "") + "</details>"


def why_section(d):
    arrow = '<span class="a" aria-hidden="true">→</span>'
    how = "".join("<li>%s%s</li>" % (esc(m["title"]), "<br>" + esc(m["body"]) if m.get("body") else "") for m in d["method"])
    boxes = ['<div class="c prob"><b>課題</b>%s</div>' % esc(d["why"]["problem"])] if d["why"]["problem"] else []
    boxes += ['<div class="c"><b>解決の方法</b><ol>%s</ol></div>' % how, '<div class="c goal"><b>目的</b>%s</div>' % esc(d["why"]["goal"])]
    return '<div class="row">%s</div>' % arrow.join(boxes)


def folded(items, still=1):
    """先頭の still 枚だけを開いておき、残りは畳む"""
    return "".join(h if i < still else "<details><summary>%s</summary>%s</details>" % (esc(t), h) for i, (t, h) in enumerate(items))


SIDE = {"show": "表示", "act": "操作"}


def view_section(d, warn, cuts):
    """画面の PR は、表示と操作の 2 枚を、どちらも見出しつきで開いておく"""
    items = []
    for i, v in enumerate(d["views"]):
        head = "<h3>%s: %s</h3>" % (SIDE[v["side"]], esc(v["title"])) if v.get("side") else ""
        items.append((v["title"], head + connection(d, v, "views[%d]" % i, warn, cuts)))
    return folded(items, max(1, sum(1 for v in d["views"] if v.get("side"))))


def render(d, pr):
    """d = 検査済みのデータ、pr = PR の情報。戻り値は（HTML, 添える文の並び）"""
    warn, cuts = [], {}
    body = ["<h1>%s</h1>" % esc(pr["title"]),
            '<p class="mt">%s #%d · 対象コミット <span title="%s">%s</span> · 変更 %d ファイル · %s%s</p>' % (
                esc(pr["repo"]), pr["number"], pr["head_sha"], pr["head_sha"][:7], pr["total"], SOURCE[d["source"]],
                "（%s）" % esc(d["source_note"]) if d.get("source_note") else ""),
            "<h2>課題から目的まで</h2>", why_section(d), "<h2>処理の流れ</h2>", flow(d["flow"], "flow"), "<h2>モジュールのつながり</h2>"]
    body.append(view_section(d, warn, cuts))
    basis = ["層の決め方: " + d["layer_basis"]]
    basis += ["領域の決め方: " + d["domain_basis"]] if d.get("domains") else []
    basis += ["規約の外の基準: " + d["domain_rule"]["basis"]] if d.get("domain_rule") else []
    body.append('<p class="mt">%s</p>' % " ／ ".join(esc(b) for b in basis))
    for key, name, draw in (("states", "状態の移り変わり", states), ("sequences", "処理の順番", sequence)):
        items = [(x["title"], draw(x, "%s[%d]" % (key, i))) for i, x in enumerate(d[key])]
        if items:
            body.append("<h2>%s: %s</h2>" % (name, esc(items[0][0])) + folded(items))
    if d["changes_from_plan"]:
        body.append("<h2>計画から変えたこと</h2><ul>%s</ul>" % "".join("<li>%s</li>" % esc(x) for x in d["changes_from_plan"]))
    body.append(rest_section(pr["rest"]))
    warn += ["警告: %s: 図の中で名前が切れた（全角で %d 字まで）" % x for x in cuts.items()]
    css = ":root{%s}" % ";".join("--%s:%s" % kv for kv in PALETTE.items()) + CSS
    return ('<!doctype html><html lang="ja"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
            '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'">'
            "<title>" + esc(pr["title"]) + "</title><style>" + css + "</style></head><body>" + markers() + "\n".join(body) + "</body></html>\n"), warn
