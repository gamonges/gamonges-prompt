#!/bin/bash
# series-run の記録の CLI（series_record.py）の挙動テスト。
#
# 偽の状態ファイル（state-format.md の雛形から作る）・偽の gh・偽の worktree で CLI を実プロセスで呼ぶ。
# 末尾の SR-W は、手順書（SKILL.md・stage-type.md・state-format.md）が CLI を名指しする配線を見る。
# 過去の本物の失敗は形だけに抽象化して入れる（PUBLIC リポジトリなので、非公開の値は写さない）。
#
# 使い方: bash shared/scripts/tests/test-series-record.sh
# python3 と /usr/bin/python3（3.9）が別物なら、両方で全件を回す。

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO="$(cd "$SCRIPT_DIR/../../.." && pwd -P)"
SKILLD="$REPO/shared/skills/series-run"
REC="$SKILLD/scripts/series_record.py"
INBOX="$SKILLD/scripts/series_inbox.py"
FMT="$SKILLD/reference/state-format.md"
SKILLMD="$SKILLD/SKILL.md"
STAGEMD="$SKILLD/reference/stage-type.md"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

pass_count=0
fail_count=0
LABEL=""

pass() { echo -e "${GREEN}[PASS]${NC} ${LABEL}$1"; pass_count=$((pass_count + 1)); }
fail() { echo -e "${RED}[FAIL]${NC} ${LABEL}$1"; fail_count=$((fail_count + 1)); }

# /var と /private/var の別名で絶対パスの比較がずれないよう、実体のパスにする
BASE="$(cd "$(mktemp -d)" && pwd -P)"
WORK="$BASE"
cleanup() { rm -rf "$BASE"; }
trap cleanup EXIT

# 親の環境（git の hook など）が偽の worktree の git に漏れないように
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE

# ============================================================ 共通の道具

assert_rc() {  # $1=名前 $2=期待 $3=実際 $4=出力（失敗時に見せる）
    if [[ "$3" == "$2" ]]; then pass "$1"; else fail "$1（rc=$3、期待 $2）: ${4:0:400}"; fi
}
assert_has() {  # $1=名前 $2=出力 $3=含むべき文字列
    if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1（「$3」が無い）: ${2:0:400}"; fi
}
assert_not_has() {  # $1=名前 $2=出力 $3=含まないはずの文字列
    if [[ "$2" != *"$3"* ]]; then pass "$1"; else fail "$1（「$3」がある）: ${2:0:400}"; fi
}
assert_eq() {  # $1=名前 $2=期待 $3=実際
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1（期待「$2」、実際「$3」）"; fi
}
assert_same_file() {  # $1=名前 $2=期待のファイル $3=実際のファイル
    if cmp -s "$2" "$3"; then pass "$1"; else fail "$1: $(diff "$2" "$3" | head -12)"; fi
}

# 状態ファイルの表の行を読む道具（セルの `\|` は区切りにしない）と、雛形から作る偽の状態ファイルの変種
cat >"$BASE/tool.py" <<'PYEOF'
import hashlib
import os
import re
import sys


def split_cells(line):
    parts = re.split(r"(?<!\\)\|", line.strip())
    return [c.strip().replace("\\|", "|") for c in parts[1:-1]]


def find_row(path, rid):
    with open(path, encoding="utf-8") as f:
        for line in f.read().split("\n"):
            if line.startswith("| %s |" % rid):
                return line
    return None


def main():
    cmd = sys.argv[1]
    if cmd == "mode":
        print("%o" % (os.stat(sys.argv[2]).st_mode & 0o777))
        return
    if cmd == "sha12":
        with open(sys.argv[2], "rb") as f:
            print(hashlib.sha256(f.read()).hexdigest()[:12])
        return
    path, rid = sys.argv[2], sys.argv[3]
    line = find_row(path, rid)
    if line is None:
        print("NOROW")
        return
    cells = split_cells(line)
    if cmd == "row":
        print(line)
    elif cmd == "ncells":
        print(len(cells))
    elif cmd == "cell":
        print(cells[int(sys.argv[4]) - 1])
    elif cmd == "setstate":
        with open(path, encoding="utf-8") as f:
            text = f.read()
        new = "| " + " | ".join(cells[:-1] + [sys.argv[4]]) + " |"
        with open(path, "w", encoding="utf-8") as f:
            f.write(text.replace(line, new, 1))
    elif cmd == "drop6":
        with open(path, encoding="utf-8") as f:
            text = f.read()
        kept = cells[:5] + cells[6:]
        with open(path, "w", encoding="utf-8") as f:
            f.write(text.replace(line, "| " + " | ".join(kept) + " |", 1))


main()
PYEOF

cat >"$BASE/fx.py" <<'PYEOF'
import sys

path, variant = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as f:
    s = f.read()
H8 = ("| 番号 | 種別 | 作業単位 | 内容 | 推奨 | 前提と確かめ方 | 採択 | 状態 |\n"
      "|------|------|---------|------|------|--------------|------|------|\n")
H6 = ("| 番号 | 種別 | 作業単位 | 内容 | 推奨 | 状態 |\n"
      "|------|------|---------|------|------|------|\n")
assert H8 in s, "雛形の見出しの行が 8 列でない"
WAIT = "### 待っているもの\n"
if variant == "old6":
    s = s.replace(H8, H6)
elif variant == "nothread":
    s = s.replace("### thread の判断\n\n", "")
elif variant == "norepl":
    s = s.replace("### 外部への返信の下書き\n\n", "")
elif variant in ("rich", "q110"):
    s = s.replace(H8, H8 + "| R-1 | ④ | be2 | worktree be2 で /create-pr を打つ |  |  |  | 未提示 |\n")
    s = s.replace(WAIT, WAIT + "\n<!-- 待っているもの -->\n- be3: 完了 — 区分け\n"
                  "- Q-7・Q-8（be1）: 二つの問いを 1 行に並べた\n")
    if variant == "q110":
        rows = ("| Q-1 | ③ | be1 | 問い一 | 直さない | 前提（cmd: true） |  | 未提示 |\n"
                "| Q-10 | ③ | be1 | 問い十 | 直さない | 前提（cmd: true） |  | 未提示 |\n"
                "| Q-2 | ③ | be1 | 問い二 | 直さない | 前提（cmd: true） |  | 未提示 |\n")
        s = s.replace("| R-1 |", rows + "| R-1 |", 1)
        s = s.replace("- Q-7・Q-8（be1）: 二つの問いを 1 行に並べた\n",
                      "- Q-7・Q-8（be1）: 二つの問いを 1 行に並べた\n"
                      "- Q-1（be1）: 問い一 ／ 推奨: 直さない ／ 前提: 前提（cmd: true）\n"
                      "  | 指摘 | 場所 |\n"
                      "  |------|------|\n"
                      "- Q-10（be1）: 問い十 ／ 推奨: 直さない ／ 前提: 前提（cmd: true）\n")
elif variant == "fenced":
    fake = "```\n## ユーザーへの依頼\n\n" + H6 + "```\n\n"
    marker = "## ユーザーへの依頼\n\n" + H8
    assert marker in s
    s = s.replace(marker, fake + marker, 1)
else:
    assert variant == "new", variant
with open(path, "w", encoding="utf-8") as f:
    f.write(s)
PYEOF

tmpl() { awk 'f&&/^```/{exit} f{print} /^```markdown$/&&!f{f=1}' "$FMT"; }

ROW_HEADER8='| 番号 | 種別 | 作業単位 | 内容 | 推奨 | 前提と確かめ方 | 採択 | 状態 |'

# $1=名前 $2=変種（new|rich|q110|old6|nothread|norepl|fenced）。S を設定する
new_state() {
    S="$WORK/$1.md"
    tmpl >"$S"
    "$PY" "$BASE/fx.py" "$S" "$2"
}

tool() { "$PY" "$BASE/tool.py" "$@"; }
cell() { tool cell "$S" "$1" "$2"; }   # $1=番号 $2=列（1 始まり）
sect() {  # $1=ファイル $2=見出しの行。節の本文の空行でない行
    # 日本語の文字列の比較がロケールの照合で「等しい」になる awk があるので、バイトで比べる
    LC_ALL=C awk -v h="$2" '$0==h{f=1;next} f&&substr($0,1,1)=="#"{f=0} f' "$1" | grep -v '^$'
    return 0
}
WAITING='### 待っているもの'
ANSWERED='### 答えが出たもの'
THREADS='### thread の判断'
REPLIES='### 外部への返信の下書き'

# --- 偽の gh と偽の worktree -------------------------------------------------
GHDIR="$BASE/gh"
mkdir -p "$GHDIR" "$BASE/fakebin"
cat >"$BASE/fakebin/gh" <<'GHEOF'
#!/bin/sh
echo "$*" >> "$FAKE_GH_DIR/calls.log"
for a in "$@"; do
    case "$a" in
        -X|--method|-f|-F|--field|--raw-field|--input|--jq)
            echo "$*" >> "$FAKE_GH_DIR/mutations.log"
            exit 2 ;;
    esac
done
[ "$1" = api ] || exit 2
name=$(printf '%s' "$2" | sed 's#/#__#g')
if [ -n "${FAKE_GH_APPEND_TO:-}" ]; then
    printf '%s\n' '- 外から足した行' >> "$FAKE_GH_APPEND_TO"
fi
if [ -n "${FAKE_GH_SLEEP:-}" ]; then
    exec sleep "$FAKE_GH_SLEEP"
fi
if [ -f "$FAKE_GH_DIR/$name.json" ]; then
    cat "$FAKE_GH_DIR/$name.json"
    [ -n "${FAKE_GH_FAIL:-}" ] && exit 1
    exit 0
fi
echo "gh: Not Found (HTTP 404)" >&2
echo '{"message":"Not Found"}'
exit 1
GHEOF
chmod +x "$BASE/fakebin/gh"
export FAKE_GH_DIR="$GHDIR"
export PATH="$BASE/fakebin:$PATH"

WT="$BASE/wt"
mkdir -p "$WT"
git -C "$WT" init -q
git -C "$WT" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
HEAD12="$(git -C "$WT" rev-parse HEAD | cut -c1-12)"
NOTREPO="$BASE/notrepo"
mkdir -p "$NOTREPO"

SHA_A="aaaaaaaaaaaa1111111111111111111111111111"
SHA_B="bbbbbbbbbbbb2222222222222222222222222222"
SHA_C="cccccccccccc3333333333333333333333333333"

# $1=ファイル名（gh の取得先を `/` → `__` にしたもの） $2=login $3=type $4=追加のキー（JSON の断片）
gh_json() {
    printf '{"user":{"login":"%s","type":"%s"}%s}\n' "$2" "$3" "$4" >"$GHDIR/$1.json"
}
GH_COMMENT=repos__acme__api__pulls__comments__1001
gh_comment_default() {
    gh_json "$GH_COMMENT" "review-bot[bot]" Bot \
        ",\"commit_id\":\"$SHA_B\",\"original_commit_id\":\"$SHA_A\",\"pull_request_url\":\"https://api.github.com/repos/acme/api/pulls/12\""
}
URL_C="https://github.com/acme/api/pull/12#discussion_r1001"

NOW1="2026-12-03T10:00+09:00"
NOW2="2026-12-03T11:30+09:00"

run_rec() {
    : >"$GHDIR/calls.log"
    OUT="$("$PY" "$REC" "$@" 2>"$WORK/err")"; RC=$?
    ERR="$(cat "$WORK/err")"
}

# 失敗する呼び出し: $1=名前 $2=期待の rc $3=stderr に含む語。以降=引数（--state を含める）
fc() {
    local name="$1" erc="$2" word="$3"
    shift 3
    cp "$S" "$WORK/snap.md"
    run_rec "$@"
    assert_rc "${name} rc" "$erc" "$RC" "$ERR"
    assert_has "${name} 理由" "$ERR" "$word"
    assert_same_file "${name} 状態ファイルが変わらない" "$WORK/snap.md" "$S"
}

# 成功する呼び出し（rc=0 を確かめ、stdout を OUT に残す）: $1=名前 以降=引数
okc() {
    local name="$1"
    shift
    run_rec "$@"
    assert_rc "${name} rc" 0 "$RC" "$ERR"
}

Q() { run_rec question --state "$S" --now "$NOW1" "$@"; }
D() { run_rec decide --state "$S" --now "$NOW1" "$@"; }

P_A="前提A::cmd:true"
P_FILE="前提B::file:src/a/create.ts:L40-L52"

# ============================================================ question（SR-1〜SR-7・SR-23・SR-27）

run_question_tests() {
    local c

    # 前提の assert: 雛形は 8 列・format: 2・返信の下書きの小節を持つ（雛形と CLI の食い違いをテストが拾う）
    new_state tmplcheck new
    assert_eq "AC-22 雛形の見出しの行が 8 列" 1 "$(grep -cxF "$ROW_HEADER8" "$S")"
    assert_eq "AC-22 雛形の format は 2 のまま" 1 "$(grep -cx 'format: 2' "$S")"
    assert_eq "AC-22 雛形に返信の下書きの小節がある" 1 "$(grep -cxF "$REPLIES" "$S")"

    # --- SR-1: 確かめた方法が空（「確かめない推奨」の形）---
    new_state sr1 rich
    c="確かめた方法が空"
    fc "SR-1 確かめた方法が空" 2 "$c" question --state "$S" --now "$NOW1" --unit be4 --content "H-1: 古い形式か" \
        --recommend "(a)" --premise "既定のブランチは古い形式を受け付ける::"
    assert_eq "SR-1 gh を呼ばない" "" "$(cat "$GHDIR/calls.log")"

    # --- SR-2 ---
    fc "SR-2 :: が無い" 2 '<前提>::<確かめた方法>' question --state "$S" --now "$NOW1" --unit be4 --content "問い" \
        --recommend "(a)" --premise "見た"
    fc "SR-2 前提が空" 2 '<前提>::<確かめた方法>' question --state "$S" --now "$NOW1" --unit be4 --content "問い" \
        --recommend "(a)" --premise "::cmd:true"
    fc "SR-2 形の外（見た）" 2 "形が読めない" question --state "$S" --now "$NOW1" --unit be4 --content "問い" \
        --recommend "(a)" --premise "前提::見た"
    fc "SR-2 file: に L が無い" 2 "形が読めない" question --state "$S" --now "$NOW1" --unit be4 --content "問い" \
        --recommend "(a)" --premise "前提::file:src/a.ts"
    fc "SR-2 cmd: の後が空" 2 "形が読めない" question --state "$S" --now "$NOW1" --unit be4 --content "問い" \
        --recommend "(a)" --premise "前提::cmd:"

    # --- SR-3 ---
    fc "SR-3 推奨あり・前提なし" 2 "前提が 1 つ以上要る" question --state "$S" --now "$NOW1" --unit be4 \
        --content "問い" --recommend "(a)"
    fc "SR-3 推奨なし・前提あり" 2 "推奨が無いのに" question --state "$S" --now "$NOW1" --unit be4 \
        --content "問い" --premise "$P_A"
    fc "SR-3 --auto に推奨が無い" 2 "--auto には推奨が要る" question --state "$S" --now "$NOW1" --unit be4 \
        --content "問い" --auto

    # --- SR-4: 未確認の前提 ---
    fc "SR-4 --auto で未確認" 2 "未確認の前提がある" question --state "$S" --now "$NOW1" --unit be4 --content "問い" \
        --recommend "直さない" --premise "外部の API の 403 は一時的な失敗でない::未確認" --auto
    new_state sr4 rich
    Q --unit be4 --content "問い" --recommend "(a)" --premise "外部の API の 403 は一時的な失敗でない::未確認"
    assert_rc "SR-4 --auto なしの未確認は通る" 0 "$RC" "$ERR"
    assert_eq "SR-4 推奨の欄の先頭に印" "（前提に未確認あり）(a)" "$(cell Q-1 5)"
    assert_eq "SR-4 前提の欄に（未確認）" "外部の API の 403 は一時的な失敗でない（未確認）" "$(cell Q-1 6)"

    # --- SR-5: 1 段目の成功を 2 回（表に R-1 の行がある版で）---
    new_state sr5 rich
    chmod 640 "$S"
    Q --unit be4 --content "H-1: 古い形式の行を受け付けるか" --recommend "(a)" \
        --premise "既定のブランチは古い形式を受け付ける::cmd:rg -n 'mode' src/a" --premise "$P_FILE"
    assert_rc "SR-5 1 回目 rc" 0 "$RC" "$ERR"
    assert_eq "SR-5 1 回目の stdout" "Q-1" "$OUT"
    assert_eq "SR-5 行が 8 セル" 8 "$(tool ncells "$S" Q-1)"
    assert_eq "SR-5 行が期待とちょうど一致" \
        "| Q-1 | ③ | be4 | H-1: 古い形式の行を受け付けるか | (a) | 既定のブランチは古い形式を受け付ける（cmd: rg -n 'mode' src/a）／前提B（file: src/a/create.ts:L40-L52） |  | 未提示 |" \
        "$(tool row "$S" Q-1)"
    assert_eq "SR-5 一覧の待っているものの末尾" \
        "- Q-1（be4）: H-1: 古い形式の行を受け付けるか ／ 推奨: (a) ／ 前提: 既定のブランチは古い形式を受け付ける（cmd: rg -n 'mode' src/a）・前提B（file: src/a/create.ts:L40-L52）" \
        "$(sect "$S" "$WAITING" | tail -1)"
    assert_eq "SR-5 timestamp が --now" 1 "$(grep -cx "timestamp: $NOW1" "$S")"
    assert_eq "SR-5 元の mode を保つ（行は足された）" "640 8" "$(tool mode "$S") $(tool ncells "$S" Q-1)"
    Q --unit be1 --content "二つ目の問い" --recommend "直さない" --premise "$P_A"
    assert_eq "SR-5 2 回目の stdout" "Q-2" "$OUT"
    assert_eq "SR-5 ④の行がそのまま残る" "| R-1 | ④ | be2 | worktree be2 で /create-pr を打つ |  |  |  | 未提示 |" "$(tool row "$S" R-1)"
    assert_eq "SR-5 2 行目が待っているものの末尾" \
        "- Q-2（be1）: 二つ目の問い ／ 推奨: 直さない ／ 前提: 前提A（cmd: true）" "$(sect "$S" "$WAITING" | tail -1)"
    assert_eq "SR-5 手で書いた行が残る" 1 "$(grep -cxF -- '- Q-7・Q-8（be1）: 二つの問いを 1 行に並べた' "$S")"

    # --- SR-6: --auto ---
    new_state sr6 rich
    Q --unit be3 --content "H-2: 直すか" --recommend "直さない" --premise "テストの層は既存と同じ::file:src/a/a.spec.ts:L10" \
        --auto --date 2026-12-03
    assert_rc "SR-6 rc" 0 "$RC" "$ERR"
    assert_eq "SR-6 状態" "推奨で進めた（2026-12-03）" "$(cell "$OUT" 8)"
    assert_eq "SR-6 答えが出たものの先頭の行" \
        "- Q-1（be3）: H-2: 直すか → 推奨で進めた（2026-12-03）: 直さない ／ 前提: テストの層は既存と同じ（file: src/a/a.spec.ts:L10）。確かめるか覆すなら Q-1 で答える" \
        "$(sect "$S" "$ANSWERED" | head -1)"
    assert_eq "SR-6 待っているものに無い" 0 "$(sect "$S" "$WAITING" | grep -c '^- Q-1（')"

    # --- SR-7 前半: 推奨なしの③ ---
    new_state sr7 rich
    Q --unit be4 --content "H-1: 古い形式の行を受け付けるか"
    assert_eq "SR-7 推奨なしの stdout" "Q-1" "$OUT"
    assert_eq "SR-7 推奨の欄が空" "" "$(cell Q-1 5)"
    assert_eq "SR-7 前提の欄が空" "" "$(cell Q-1 6)"
    assert_eq "SR-7 状態" "未提示" "$(cell Q-1 8)"
    assert_eq "SR-7 一覧は推奨なし" "- Q-1（be4）: H-1: 古い形式の行を受け付けるか ／ 推奨なし" "$(sect "$S" "$WAITING" | tail -1)"
    assert_eq "SR-7 前提: 待っているものに行がある" 1 "$(sect "$S" "$WAITING" | grep -c '^- Q-1（')"
    D --id Q-1 --adopted "(b)" --verdict 推奨なし --date 2026-11-20
    assert_rc "SR-7 decide rc" 0 "$RC" "$ERR"
    assert_eq "SR-7 採択" "(b)" "$(cell Q-1 7)"
    assert_eq "SR-7 状態" "回答済み（2026-11-20）" "$(cell Q-1 8)"
    assert_eq "SR-7 一覧が移る（待っているものから消える）" 0 "$(sect "$S" "$WAITING" | grep -c '^- Q-1（')"
    assert_eq "SR-7 一覧が移る（答えが出たものの先頭）" \
        "- Q-1（be4）: H-1: 古い形式の行を受け付けるか → 採択: (b)（推奨なし）" "$(sect "$S" "$ANSWERED" | head -1)"

    # --- SR-23: 入力の形 ---
    new_state sr23 rich
    fc "SR-23 文に改行" 2 "改行" question --state "$S" --now "$NOW1" --unit be4 --content $'a\nb'
    fc "SR-23 文にタブ" 2 "改行" question --state "$S" --now "$NOW1" --unit be4 --content $'a\tb'
    fc "SR-23 --now に時差が無い" 2 "--now" question --state "$S" --now "2026-12-03T10:00" --unit be4 --content "問い"
    fc "SR-23 --date が 2026/12/03" 2 "--date" question --state "$S" --now "$NOW1" --unit be4 --content "問い" \
        --date 2026/12/03
    run_rec question --state "$WORK/none.md" --now "$NOW1" --unit be4 --content "問い"
    assert_rc "SR-23 --state が実在しない rc" 2 "$RC" "$ERR"
    assert_has "SR-23 --state が実在しない 理由" "$ERR" "--state"
    assert_eq "SR-23 --state が実在しなくても作らない" "no" "$([[ -e "$WORK/none.md" ]] && echo yes || echo no)"

    fc "SR-23 --now が日時として不正" 2 "日時が読めない" question --state "$S" --now "2026-13-40T10:00+09:00" --unit be4 --content "問い"
    fc "SR-23 --args-file にパスが無い" 2 "--args-file にパスが要る" question --state "$S" --args-file
    fc "SR-23 --args-file が実在しない" 2 "--args-file を読めない" question --state "$S" --args-file "$WORK/no-such-args.txt"
    printf '\377\376\n' >"$WORK/bad-args.txt"
    fc "SR-23 --args-file が UTF-8 でない" 2 "--args-file を読めない" question --state "$S" --args-file "$WORK/bad-args.txt"

    # --- SR-5b: 番号は「表の最大の番号 + 1」（行の件数 + 1 ではない）---
    new_state sr5b q110
    Q --unit be4 --content "欠番のある表への問い"
    assert_rc "SR-5b rc" 0 "$RC" "$ERR"
    assert_eq "SR-5b 最大 10 の次の番号を stdout に出す" "Q-11" "$OUT"
    assert_eq "SR-5b 表に Q-11 の行が 1 つ" 1 "$(grep -c '^| Q-11 | ③ | be4 |' "$S")"

    # --- SR-29: 前後の空白・空の文・URL の末尾の改行 ---
    new_state sr29 rich
    Q --unit be4 --content "空白つきの問い" --recommend "(a)" --premise "$P_A"
    assert_eq "SR-29 1 回目は Q-1" "Q-1" "$OUT"
    Q --unit be4 --content "空白つきの問い　" --recommend " (a) " --premise "$P_A"
    assert_rc "SR-29 前後に空白のある同じ問い rc" 0 "$RC" "$ERR"
    assert_eq "SR-29 前後に空白があっても同じ番号" "Q-1" "$OUT"
    assert_has "SR-29 書いていない旨を出す" "$ERR" "既にある"
    assert_eq "SR-29 Q の行は 1 つだけ" 1 "$(grep -c '^| Q-[0-9]* | ③ |' "$S")"
    fc "SR-29 --recommend が空" 2 "--recommend が空" question --state "$S" --now "$NOW1" --unit be4 --content "別の問い" \
        --recommend "" --premise "$P_A" --auto
    fc "SR-29 --content が空白だけ" 2 "--content が空" question --state "$S" --now "$NOW1" --unit be4 --content "   "
    fc "SR-29 --url の末尾の改行" 2 "改行" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "${URL_C}"$'\n' --decision "直す" --worktree "$WT"

    # --- SR-27: 文に語 推奨で進めた ---
    new_state sr27 rich
    c="推奨で進めた は書けない"
    fc "SR-27 --content" 2 "$c" question --state "$S" --now "$NOW1" --unit be4 --content "推奨で進めた判断を見直すか"
    fc "SR-27 --recommend" 2 "$c" question --state "$S" --now "$NOW1" --unit be4 --content "問い" \
        --recommend "推奨で進めた" --premise "$P_A"
    fc "SR-27 --premise の前提の文" 2 "$c" question --state "$S" --now "$NOW1" --unit be4 --content "問い" \
        --recommend "(a)" --premise "推奨で進めた前提::cmd:true"
    fc "SR-27 --unit" 2 "$c" question --state "$S" --now "$NOW1" --unit "be4 推奨で進めた" --content "問い"
    new_state sr27b rich
    Q --unit be4 --content "問い" --recommend "(a)" --premise "$P_A"
    fc "SR-27 decide --adopted" 2 "$c" decide --state "$S" --now "$NOW1" --id Q-1 --verdict 覆した --adopted "推奨で進めた"
}

# ============================================================ decide（SR-8〜SR-12・SR-11）

run_decide_tests() {
    # --- SR-8: 不整合の組み合わせ ---
    new_state sr8 rich
    Q --unit be3 --content "問い一" --recommend "直さない" --premise "$P_A"
    Q --unit be3 --content "問い二"
    fc "SR-8 推奨のある行に 推奨なし" 2 "推奨がある" decide --state "$S" --now "$NOW1" --id Q-1 --verdict 推奨なし --adopted x
    fc "SR-8 推奨の無い行に 覆した" 2 "推奨が無い" decide --state "$S" --now "$NOW1" --id Q-2 --verdict 覆した --adopted x
    fc "SR-8 推奨の無い行に 推奨どおり" 2 "推奨が無い" decide --state "$S" --now "$NOW1" --id Q-2 --verdict 推奨どおり
    fc "SR-8 覆した で --adopted なし" 2 "--adopted が要る" decide --state "$S" --now "$NOW1" --id Q-1 --verdict 覆した
    fc "SR-8 推奨なし で --adopted なし" 2 "--adopted が要る" decide --state "$S" --now "$NOW1" --id Q-2 --verdict 推奨なし
    fc "SR-8 表に無い番号" 2 "Q-99 は表に無い" decide --state "$S" --now "$NOW1" --id Q-99 --verdict 推奨なし --adopted x
    fc "SR-8 ④の番号" 2 "Q-<n>" decide --state "$S" --now "$NOW1" --id R-1 --verdict 推奨なし --adopted x
    fc "SR-8 推奨と違う 推奨どおり" 2 "覆した で書く" decide --state "$S" --now "$NOW1" --id Q-1 --verdict 推奨どおり --adopted 直す
    fc "SR-8 知らない verdict" 2 "--verdict" decide --state "$S" --now "$NOW1" --id Q-1 --verdict 迷う --adopted x

    # --- SR-9: 「推奨と採択の衝突」の形 ---
    new_state sr9 rich
    Q --unit be3 --content "H-3: 直すか" --recommend "直さない（K-3）" --premise "$P_A"
    local pre5 pre6
    pre5="$(cell Q-1 5)"; pre6="$(cell Q-1 6)"
    assert_eq "SR-9 前提: 推奨の欄が入っている" "直さない（K-3）" "$pre5"
    assert_eq "SR-9 前提: 待っているものに行がある" 1 "$(sect "$S" "$WAITING" | grep -c '^- Q-1（')"
    D --id Q-1 --adopted "この PR で直す" --verdict 覆した --date 2026-11-16
    assert_rc "SR-9 rc" 0 "$RC" "$ERR"
    assert_eq "SR-9 推奨の欄が前と同じ" "$pre5" "$(cell Q-1 5)"
    assert_eq "SR-9 前提の欄が前と同じ" "$pre6" "$(cell Q-1 6)"
    assert_eq "SR-9 採択" "この PR で直す" "$(cell Q-1 7)"
    assert_eq "SR-9 状態" "回答済み（2026-11-16・覆した）" "$(cell Q-1 8)"
    assert_eq "SR-9 待っているものから消える" 0 "$(sect "$S" "$WAITING" | grep -c '^- Q-1（')"
    assert_eq "SR-9 答えが出たものの先頭" \
        "- Q-1（be3）: H-3: 直すか → 採択: この PR で直す（推奨: 直さない（K-3）・覆した）" "$(sect "$S" "$ANSWERED" | head -1)"

    # 推奨どおり: --adopted を省くと推奨の欄を写す（印は除く）。一致する --adopted も通る
    new_state sr9b rich
    Q --unit be3 --content "問い" --recommend "直さない" --premise "外部の 403 は一時的でない::未確認"
    D --id Q-1 --verdict 推奨どおり --date 2026-11-17
    assert_rc "SR-9b 推奨どおり rc" 0 "$RC" "$ERR"
    assert_eq "SR-9b 採択は推奨の写し（印を除く）" "直さない" "$(cell Q-1 7)"
    assert_eq "SR-9b 状態" "回答済み（2026-11-17）" "$(cell Q-1 8)"
    assert_eq "SR-9b 一覧" "- Q-1（be3）: 問い → 採択: 直さない（推奨: 直さない・推奨どおり）" "$(sect "$S" "$ANSWERED" | head -1)"
    new_state sr9c rich
    Q --unit be3 --content "問い" --recommend "直さない" --premise "$P_A"
    D --id Q-1 --verdict 推奨どおり --adopted 直さない --date 2026-11-17
    assert_rc "SR-9c 一致する --adopted は通る" 0 "$RC" "$ERR"

    # --- SR-10: 3 段目（推奨で進めた）の確かめ・覆し ---
    new_state sr10 rich
    Q --unit be3 --content "問い甲" --recommend "直さない" --premise "$P_FILE" --auto --date 2026-12-03
    Q --unit be3 --content "問い乙" --recommend "直す" --premise "$P_FILE" --auto --date 2026-12-03
    D --id Q-1 --verdict 推奨どおり --date 2026-12-05
    assert_rc "SR-10 確かめた rc" 0 "$RC" "$ERR"
    assert_eq "SR-10 採択は推奨と同じ" "直さない" "$(cell Q-1 7)"
    assert_eq "SR-10 状態" "回答済み（2026-12-05）" "$(cell Q-1 8)"
    assert_eq "SR-10 一覧の語（確かめた）" \
        "- Q-1（be3）: 問い甲 → 採択: 直さない（推奨: 直さない・推奨を確かめた（2026-12-05））" \
        "$(sect "$S" "$ANSWERED" | grep '^- Q-1（')"
    D --id Q-2 --verdict 覆した --adopted "直さない" --date 2026-12-06
    assert_rc "SR-10 覆した rc" 0 "$RC" "$ERR"
    assert_eq "SR-10 状態（覆した）" "回答済み（2026-12-06・覆した）" "$(cell Q-2 8)"
    assert_eq "SR-10 一覧の語（覆した）" \
        "- Q-2（be3）: 問い乙 → 採択: 直さない（推奨: 直す・覆した（2026-12-06））" \
        "$(sect "$S" "$ANSWERED" | grep '^- Q-2（')"
    assert_eq "SR-10 答えが出たものに 2 行ある" 2 "$(sect "$S" "$ANSWERED" | grep -c '^- Q-[12]（')"
    assert_eq "SR-10 一覧のどちらにも語 推奨で進めた が無い" 0 "$(sect "$S" "$ANSWERED" | grep -c '推奨で進めた')"
    assert_eq "SR-10 表のどちらにも語 推奨で進めた が無い" 0 "$(grep -E '^\| Q-[12] ' "$S" | grep -c '推奨で進めた')"

    # --- SR-11 ---
    new_state sr11 rich
    Q --unit be3 --content "問い" --recommend "直さない" --premise "$P_A"
    D --id Q-1 --verdict 覆した --adopted 直す --date 2026-11-16
    fc "SR-11 2 回目の decide" 3 "既に答えがある" decide --state "$S" --now "$NOW1" --id Q-1 --verdict 覆した --adopted 別
    Q --unit be3 --content "取り下げる問い"
    tool setstate "$S" Q-2 取り下げ
    fc "SR-11 取り下げた行" 3 "取り下げ" decide --state "$S" --now "$NOW1" --id Q-2 --verdict 推奨なし --adopted x
    Q --unit be3 --content "列が崩れた問い"
    tool drop6 "$S" Q-3
    assert_eq "SR-11 前提の確認（7 セルにした）" 7 "$(tool ncells "$S" Q-3)"
    fc "SR-11 列の崩れた行" 3 "列" decide --state "$S" --now "$NOW1" --id Q-3 --verdict 推奨なし --adopted x

    # --- SR-12: 一覧の Q-1 と Q-10 ---
    new_state sr12 q110
    local before after
    before="$(sect "$S" "$WAITING" | grep -c .)"
    D --id Q-1 --adopted 直す --verdict 覆した --date 2026-11-16
    assert_rc "SR-12 rc" 0 "$RC" "$ERR"
    assert_eq "SR-12 前提: 待っているものの行数" 7 "$before"
    assert_eq "SR-12 Q-1 の行だけが待っているものから消える" 0 "$(sect "$S" "$WAITING" | grep -c '^- Q-1（')"
    assert_eq "SR-12 Q-10 の行が残る" 1 "$(sect "$S" "$WAITING" | grep -c '^- Q-10（')"
    assert_eq "SR-12 ほかの行が残る（数える）" "$((before - 3))" "$(sect "$S" "$WAITING" | grep -c .)"
    assert_eq "SR-12 手で書いた行が残る" 1 "$(sect "$S" "$WAITING" | grep -cxF -- '- Q-7・Q-8（be1）: 二つの問いを 1 行に並べた')"
    assert_eq "SR-12 コメント行が残る" 1 "$(sect "$S" "$WAITING" | grep -cxF -- '<!-- 待っているもの -->')"
    assert_eq "SR-12 Q-1 に続く字下げの行も消える" 0 "$(grep -c '^  | 指摘 | 場所 |$' "$S")"
    assert_eq "SR-12 答えの行が答えが出たものの先頭" 1 "$(sect "$S" "$ANSWERED" | head -1 | grep -c '^- Q-1（be1）: 問い一 → 採択: 直す')"
    # 一覧に元の行が無くても失敗にしない（足すだけ）
    new_state sr12b new
    Q --unit be1 --content "問い"
    awk '$0 ~ /^- Q-1（/{next} {print}' "$S" >"$WORK/nolist.md" && cp "$WORK/nolist.md" "$S"
    D --id Q-1 --adopted x --verdict 推奨なし --date 2026-11-16
    assert_rc "SR-12 一覧に元の行が無くても rc=0" 0 "$RC" "$ERR"
    assert_eq "SR-12 元の行が無くても答えの行は足す" 1 "$(sect "$S" "$ANSWERED" | grep -c '^- Q-1（be1）')"
}

# ============================================================ thread・reply（SR-13〜SR-18・SR-M）

run_thread_tests() {
    local c rowexp

    # --- SR-13: bot を人と記録しない・指摘の SHA は original_commit_id ---
    gh_comment_default
    new_state sr13 rich
    run_rec thread --state "$S" --now "$NOW1" --unit be1 --label triage --url "$URL_C" --decision "直さない（K-3）" --worktree "$WT"
    assert_rc "SR-13 rc" 0 "$RC" "$ERR"
    rowexp="- be1・triage | thread $URL_C: 直さない（K-3）・投稿者 review-bot[bot]（bot）・指摘の SHA aaaaaaaaaaaa・判断の時点の HEAD ${HEAD12}・${NOW1}"
    assert_eq "SR-13 thread の判断の行がちょうど一致" "$rowexp" "$(sect "$S" "$THREADS")"
    assert_not_has "SR-13 commit_id の先頭 12 文字が行に無い" "$(sect "$S" "$THREADS")" "bbbbbbbbbbbb"
    assert_eq "SR-13 gh は GET の 1 回だけ" "api repos/acme/api/pulls/comments/1001" "$(cat "$GHDIR/calls.log")"
    assert_eq "SR-13 timestamp が --now" 1 "$(grep -cx "timestamp: $NOW1" "$S")"
    run_rec thread --state "$S" --now "$NOW2" --unit be1 --label "recheck（1）" --url "$URL_C" --decision "直す" --worktree "$WT"
    assert_rc "SR-13 2 回目 rc" 0 "$RC" "$ERR"
    assert_eq "SR-13 2 行目は末尾に足す" 1 "$(sect "$S" "$THREADS" | tail -1 | grep -c '^- be1・recheck（1） | thread')"
    assert_eq "SR-13 1 行目が残る" "$rowexp" "$(sect "$S" "$THREADS" | head -1)"

    # --- SR-14: 区分 ---
    for c in "Copilot|Bot|bot" "x[bot]|User|bot" "alice|User|人" "acme-org|Organization|人" "ghost[bot]|Mannequin|bot"; do
        local login="${c%%|*}" rest="${c#*|}"
        local type="${rest%%|*}" want="${rest#*|}"
        gh_json "$GH_COMMENT" "$login" "$type" ",\"commit_id\":\"$SHA_B\",\"original_commit_id\":\"$SHA_A\",\"pull_request_url\":\"https://api.github.com/repos/acme/api/pulls/12\""
        new_state sr14 new
        okc "SR-14 ${login}/${type}" thread --state "$S" --now "$NOW1" --unit be1 --label triage --url "$URL_C" --decision "直す" --worktree "$WT"
        assert_has "SR-14 ${login}/${type} は（${want}）" "$(sect "$S" "$THREADS")" "投稿者 ${login}（${want}）"
    done

    # --- SR-14b: type が欠けた・想定外の応答は「人」と記録せず取得の失敗（rc=4）---
    PRU='"pull_request_url":"https://api.github.com/repos/acme/api/pulls/12"'
    new_state sr14b new
    printf '{"user":{"login":"alice"},"original_commit_id":"%s",%s}\n' "$SHA_A" "$PRU" >"$GHDIR/$GH_COMMENT.json"
    fc "SR-14b type が欠けた" 4 "user.type" thread --state "$S" --now "$NOW1" --unit be1 --label triage --url "$URL_C" \
        --decision "直す" --worktree "$WT"
    printf '{"user":{"login":"alice","type":null},"original_commit_id":"%s",%s}\n' "$SHA_A" "$PRU" >"$GHDIR/$GH_COMMENT.json"
    fc "SR-14b type が null" 4 "user.type" thread --state "$S" --now "$NOW1" --unit be1 --label triage --url "$URL_C" \
        --decision "直す" --worktree "$WT"
    gh_json "$GH_COMMENT" ghost Mannequin ",\"original_commit_id\":\"$SHA_A\",$PRU"
    fc "SR-14b type が Mannequin" 4 "Mannequin" thread --state "$S" --now "$NOW1" --unit be1 --label triage --url "$URL_C" \
        --decision "直す" --worktree "$WT"
    printf '{"user":{"login":"x[bot]"},"original_commit_id":"%s",%s}\n' "$SHA_A" "$PRU" >"$GHDIR/$GH_COMMENT.json"
    okc "SR-14b type が欠けても login が [bot] で終わるなら bot" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "$URL_C" --decision "直す" --worktree "$WT"
    assert_has "SR-14b type が欠けた [bot] は（bot）" "$(sect "$S" "$THREADS" | tail -1)" "投稿者 x[bot]（bot）"

    # --- SR-15: URL の形 ---
    gh_comment_default
    new_state sr15 new
    okc "SR-15 /files#r" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "https://github.com/acme/api/pull/12/files#r1001" --decision "直す" --worktree "$WT"
    assert_eq "SR-15 /files#r の取得先" "api repos/acme/api/pulls/comments/1001" "$(cat "$GHDIR/calls.log")"
    gh_json repos__acme__api__pulls__12__reviews__2001 alice User ",\"commit_id\":\"$SHA_C\",\"pull_request_url\":\"https://api.github.com/repos/acme/api/pulls/12\""
    okc "SR-15 pullrequestreview" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "https://github.com/acme/api/pull/12#pullrequestreview-2001" --decision "直す" --worktree "$WT"
    assert_eq "SR-15 review の取得先" "api repos/acme/api/pulls/12/reviews/2001" "$(cat "$GHDIR/calls.log")"
    assert_has "SR-15 review の SHA は commit_id" "$(sect "$S" "$THREADS" | tail -1)" "指摘の SHA cccccccccccc"
    gh_json repos__acme__api__pulls__12__reviews__2001 alice User ",\"commit_id\":null,\"pull_request_url\":\"https://api.github.com/repos/acme/api/pulls/12\""
    okc "SR-15 review の commit_id が null" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "https://github.com/acme/api/pull/12#pullrequestreview-2001" --decision "直す" --worktree "$WT"
    assert_has "SR-15 review の SHA が無いとき" "$(sect "$S" "$THREADS" | tail -1)" "指摘の SHA なし（review）"
    gh_json repos__acme__api__issues__comments__3001 alice User ",\"issue_url\":\"https://api.github.com/repos/acme/api/issues/12\""
    okc "SR-15 issuecomment" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "https://github.com/acme/api/pull/12#issuecomment-3001" --decision "直す" --worktree "$WT"
    assert_eq "SR-15 issue comment の取得先" "api repos/acme/api/issues/comments/3001" "$(cat "$GHDIR/calls.log")"
    assert_has "SR-15 issue comment の SHA" "$(sect "$S" "$THREADS" | tail -1)" "指摘の SHA なし（issue comment）"
    assert_has "SR-15 issue comment の区分" "$(sect "$S" "$THREADS" | tail -1)" "投稿者 alice（人）"
    fc "SR-15 知らない形" 2 "URL の形" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "https://github.com/acme/api/pull/12" --decision "直す" --worktree "$WT"
    assert_eq "SR-15 知らない形は gh を呼ばない" "" "$(cat "$GHDIR/calls.log")"

    # --- SR-16: 取得元の失敗・応答の照合 ---
    new_state sr16 new
    rm -f "$GHDIR/$GH_COMMENT.json"
    fc "SR-16 gh が 404" 4 "取得元:" thread --state "$S" --now "$NOW1" --unit be1 --label triage --url "$URL_C" \
        --decision "直す" --worktree "$WT"
    gh_comment_default
    fc "SR-16 worktree が git の repo でない" 4 "取得元:" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "$URL_C" --decision "直す" --worktree "$NOTREPO"
    gh_json "$GH_COMMENT" "review-bot[bot]" Bot ",\"original_commit_id\":\"$SHA_A\",\"pull_request_url\":\"https://api.github.com/repos/acme/api/pulls/99\""
    fc "SR-16 応答の PR が URL と違う" 4 "取得元:" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "$URL_C" --decision "直す" --worktree "$WT"
    printf '{"user":null,"original_commit_id":"%s","pull_request_url":"https://api.github.com/repos/acme/api/pulls/12"}\n' "$SHA_A" >"$GHDIR/$GH_COMMENT.json"
    fc "SR-16 user が null" 4 "取得元:" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "$URL_C" --decision "直す" --worktree "$WT"
    printf 'これは JSON でない\n' >"$GHDIR/$GH_COMMENT.json"
    fc "SR-16 stdout が JSON でない" 4 "取得元:" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "$URL_C" --decision "直す" --worktree "$WT"
    gh_comment_default
    FAKE_GH_FAIL=1 fc "SR-16 gh の rc が 1 なら stdout が JSON でも成功にしない" 4 "取得元:" thread --state "$S" --now "$NOW1" \
        --unit be1 --label triage --url "$URL_C" --decision "直す" --worktree "$WT"
    FAKE_GH_SLEEP=3 SERIES_RECORD_GH_TIMEOUT=1 fc "SR-16 gh の時間切れ" 4 "時間切れ" thread --state "$S" --now "$NOW1" \
        --unit be1 --label triage --url "$URL_C" --decision "直す" --worktree "$WT"
    # --- SR-16b: --decision は 3 つの形に全体で一致するものだけ（K・段名の実在は見ない）---
    for d in "迷う" "直さない" "直さない（K-）" "直さない（K-x）" "直さない（K-１）" "直す。" "直す（K-1）" \
        "後の段で配線される" "後の段で配線される（）" "後の段で配線される（ ）" "後の段で配線される（be 2）" \
        "後の段で配線される（推奨で進めた）" "後の段で配線される（_x）"; do
        fc "SR-16b --decision の形が違う: ${d}" 2 "直さない（K-<数字>）" thread --state "$S" --now "$NOW1" \
            --unit be1 --label triage --url "$URL_C" --decision "$d" --worktree "$WT"
        assert_eq "SR-16b ${d} は gh を呼ばない" "" "$(cat "$GHDIR/calls.log")"
    done
    printf '[1, 2]\n' >"$GHDIR/$GH_COMMENT.json"
    fc "SR-16 応答が配列（オブジェクトでない）" 4 "オブジェクトでない" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "$URL_C" --decision "直す" --worktree "$WT"
    gh_json "$GH_COMMENT" "review-bot[bot]" Bot ",\"commit_id\":\"$SHA_B\",\"pull_request_url\":\"https://api.github.com/repos/acme/api/pulls/12\""
    fc "SR-16 応答に original_commit_id が無い（commit_id があっても退避しない）" 4 "original_commit_id が無い" thread --state "$S" --now "$NOW1" --unit be1 \
        --label triage --url "$URL_C" --decision "直す" --worktree "$WT"
    gh_comment_default
    mkdir -p "$WORK/emptybin"
    cp "$S" "$WORK/snap.md"
    OUT="$(PATH="$WORK/emptybin" "$PY" "$REC" thread --state "$S" --now "$NOW1" --unit be1 --label triage --url "$URL_C" \
        --decision "直す" --worktree "$WT" 2>"$WORK/err")"; RC=$?
    ERR="$(cat "$WORK/err")"
    assert_rc "SR-16 gh が PATH に無い rc" 4 "$RC" "$ERR"
    assert_has "SR-16 gh が PATH に無い 理由" "$ERR" "gh を起動できない"
    assert_same_file "SR-16 gh が PATH に無いとき状態ファイルが変わらない" "$WORK/snap.md" "$S"
    okc "SR-16 後の段で配線される で始まる判断は通る" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "$URL_C" --decision "後の段で配線される（be2）" --worktree "$WT"
    # K・段名が状態ファイルに無くても、形が正しければ通る（実在は確かめない）
    for d in "直す" "直さない（K-3）" "直さない（K-17）" "後の段で配線される（be9）" "後の段で配線される（be-9_x）"; do
        okc "SR-16b 形が正しい判断は通る: ${d}" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
            --url "$URL_C" --decision "$d" --worktree "$WT"
        assert_has "SR-16b ${d} が行に入る" "$(sect "$S" "$THREADS" | tail -1)" "thread $URL_C: ${d}・"
    done

    # --- SR-27b: --label にも語 推奨で進めた は書けない（取得元の応答がある場所で、検査が gh より前に効くことを見る）---
    gh_comment_default
    fc "SR-27b --label" 2 "推奨で進めた は書けない" thread --state "$S" --now "$NOW1" --unit be1 --label "推奨で進めた" \
        --url "$URL_C" --decision "直す" --worktree "$WT"
    assert_eq "SR-27b --label は gh を呼ばない" "" "$(cat "$GHDIR/calls.log")"
}

run_reply_tests() {
    gh_comment_default
    local body="$WORK/reply-1001.md" sha
    printf '返信の本文\n' >"$body"
    new_state sr17 rich

    # --- SR-17 ---
    fc "SR-17 確かめ方なしの全称の主張" 2 "確かめた方法が空" reply --state "$S" --now "$NOW1" --url "$URL_C" --body-file "$body" \
        --premise "X の後に作られた行は、すべて対象から漏れる::"
    fc "SR-17 前提に 未確認" 2 "未確認" reply --state "$S" --now "$NOW1" --url "$URL_C" --body-file "$body" \
        --premise "確かめた前提::cmd:true" --premise "別の前提::未確認"
    fc "SR-17 前提なし" 2 "前提が 1 つ以上要る" reply --state "$S" --now "$NOW1" --url "$URL_C" --body-file "$body"
    fc "SR-17 --body-file が無い" 2 "body-file" reply --state "$S" --now "$NOW1" --url "$URL_C" --body-file "$WORK/none.md" \
        --premise "前提::cmd:true"
    fc "SR-17 --body-file がディレクトリ" 2 "body-file" reply --state "$S" --now "$NOW1" --url "$URL_C" --body-file "$WORK" \
        --premise "前提::cmd:true"
    printf '\377\376\n' >"$WORK/bad.bin"
    fc "SR-17 --body-file が UTF-8 でない" 2 "body-file" reply --state "$S" --now "$NOW1" --url "$URL_C" \
        --body-file "$WORK/bad.bin" --premise "前提::cmd:true"
    : >"$WORK/empty.md"
    fc "SR-17 --body-file が空（0 バイト）" 2 "--body-file が空" reply --state "$S" --now "$NOW1" --url "$URL_C" \
        --body-file "$WORK/empty.md" --premise "前提::cmd:true"
    printf '  \n\t\n' >"$WORK/blank.md"
    fc "SR-17 --body-file が空白と改行だけ" 2 "--body-file が空" reply --state "$S" --now "$NOW1" --url "$URL_C" \
        --body-file "$WORK/blank.md" --premise "前提::cmd:true"
    printf '\343\200\200\n' >"$WORK/wide-blank.md"
    fc "SR-17 --body-file が全角空白だけ" 2 "--body-file が空" reply --state "$S" --now "$NOW1" --url "$URL_C" \
        --body-file "$WORK/wide-blank.md" --premise "前提::cmd:true"
    fc "SR-17 URL の形が表の外" 2 "URL の形" reply --state "$S" --now "$NOW1" --url "https://github.com/acme/api/pull/12" \
        --body-file "$body" --premise "前提::cmd:true"
    rm -f "$GHDIR/$GH_COMMENT.json"
    fc "SR-17 gh の失敗は rc=4" 4 "取得元:" reply --state "$S" --now "$NOW1" --url "$URL_C" --body-file "$body" \
        --premise "前提::cmd:true"

    # --- SR-18: 確かめた前提 2 つ ---
    gh_comment_default
    sha="$(tool sha12 "$body")"
    run_rec reply --state "$S" --now "$NOW1" --url "$URL_C" --body-file "$body" \
        --premise "入力の日時は日の始まりに丸められる::file:src/t/context.ts:L88" --premise "仕様の記述がある::query:仕様書の該当の節"
    assert_rc "SR-18 rc" 0 "$RC" "$ERR"
    assert_eq "SR-18 返信の下書きの行" \
        "- 返信先 $URL_C: 投稿者 review-bot[bot]（bot）・前提: 入力の日時は日の始まりに丸められる（file: src/t/context.ts:L88）／仕様の記述がある（query: 仕様書の該当の節）・本文 ${body}（sha256 ${sha}）・${NOW1}" \
        "$(sect "$S" "$REPLIES")"
    assert_eq "SR-18 gh は GET の 1 回だけ" "api repos/acme/api/pulls/comments/1001" "$(cat "$GHDIR/calls.log")"
}

# ============================================================ 旧い表・外からの変更・ロック・args-file・受信箱（SR-19〜SR-22・SR-24〜SR-25）

run_state_tests() {
    local body="$WORK/reply-old.md" i out

    # --- SR-19: 旧い 6 列の表 ---
    gh_comment_default
    printf '本文\n' >"$body"
    new_state sr19 old6
    fc "SR-19 question" 3 "旧い表" question --state "$S" --now "$NOW1" --unit be4 --content "問い"
    fc "SR-19 decide" 3 "旧い表" decide --state "$S" --now "$NOW1" --id Q-1 --verdict 推奨なし --adopted x
    fc "SR-19 thread" 3 "旧い表" thread --state "$S" --now "$NOW1" --unit be1 --label triage --url "$URL_C" \
        --decision "直す" --worktree "$WT"
    assert_eq "SR-19 thread は gh を呼ばない" "" "$(cat "$GHDIR/calls.log")"
    fc "SR-19 reply" 3 "旧い表" reply --state "$S" --now "$NOW1" --url "$URL_C" --body-file "$body" --premise "前提::cmd:true"
    assert_eq "SR-19 reply は gh を呼ばない" "" "$(cat "$GHDIR/calls.log")"

    # --- SR-19b: 依頼の表の見出しが 6 列でも 8 列でもない ---
    new_state sr19b new
    "$PY" -c 'import sys
p, h = sys.argv[1], sys.argv[2]
s = open(p, encoding="utf-8").read()
assert s.count(h) == 1
open(p, "w", encoding="utf-8").write(s.replace(h, h + " 余り |"))' "$S" "$ROW_HEADER8"
    fc "SR-19b 見出しが 8 列でない" 3 "の表の見出しの行" question --state "$S" --now "$NOW1" --unit be4 --content "問い"

    # --- SR-20: 読んだ後に外から変わった ---
    new_state sr20 rich
    cp "$S" "$WORK/before20.md"
    { cat "$WORK/before20.md"; printf '%s\n' '- 外から足した行'; } >"$WORK/expect20.md"
    FAKE_GH_APPEND_TO="$S" run_rec thread --state "$S" --now "$NOW1" --unit be1 --label triage --url "$URL_C" \
        --decision "直す" --worktree "$WT"
    assert_rc "SR-20 rc" 3 "$RC" "$ERR"
    assert_has "SR-20 理由" "$ERR" "読んだ後に変わった"
    assert_same_file "SR-20 外から足した 1 行だけが残り thread の行は無い" "$WORK/expect20.md" "$S"

    # --- SR-21: 別のプロセスが .lock を持つ間は待つ（並べて打っても行を失わない）---
    new_state sr21 rich
    cp "$S" "$WORK/before21.md"
    rm -f "$WORK/lock.ready"
    "$PY" -c '
import fcntl, sys, time
f = open(sys.argv[1] + ".lock", "a")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(float(sys.argv[3]))
' "$S" "$WORK/lock.ready" 2.5 &
    local hold=$!
    for i in $(seq 1 50); do [[ -f "$WORK/lock.ready" ]] && break; sleep 0.1; done
    "$PY" "$REC" question --state "$S" --now "$NOW1" --unit be4 --content "ロックを待つ問い" >"$WORK/lock.out" 2>"$WORK/lock.err" &
    local qpid=$!
    sleep 1
    if kill -0 "$qpid" 2>/dev/null; then pass "SR-21 ロックを持たれている間は CLI が待つ"; else fail "SR-21 CLI がロックを待たずに終わった"; fi
    assert_same_file "SR-21 待っている間は状態ファイルが前と同じ" "$WORK/before21.md" "$S"
    wait "$hold" 2>/dev/null
    wait "$qpid"; out=$?
    assert_rc "SR-21 放された後に rc=0" 0 "$out" "$(cat "$WORK/lock.err")"
    assert_eq "SR-21 放された後に行がある" "ロックを待つ問い" "$(cell Q-1 4)"

    # --- SR-22: --args-file でシェルの特殊文字を通す ---
    new_state sr22 rich
    local mark="$WORK/injected" argf="$WORK/q.args" content premise
    content='H-1: a|b `x` $(touch '"$mark"') '"'"'q'"'"' "d"'
    premise='前提|A `b`::query:何か $(touch '"$mark"')'
    printf '%s\n' --state "$S" --now "$NOW1" --unit be4 --content "$content" --recommend "(a)" --premise "$premise" >"$argf"
    run_rec question --args-file "$argf"
    assert_rc "SR-22 rc" 0 "$RC" "$ERR"
    assert_eq "SR-22 行を \\| で区切らずに分けると 8 セル" 8 "$(tool ncells "$S" Q-1)"
    assert_eq "SR-22 問いのセルがそのままの文字" "$content" "$(cell Q-1 4)"
    assert_has "SR-22 表では | を \\| に直す" "$(tool row "$S" Q-1)" 'a\|b'
    assert_has "SR-22 バッククォートがそのまま" "$(cell Q-1 4)" '`x`'
    assert_has "SR-22 \$( がそのまま" "$(cell Q-1 4)" '$(touch'
    assert_eq "SR-22 注入が起きていない" "no" "$([[ -e "$mark" ]] && echo yes || echo no)"
    D --id Q-1 --verdict 推奨どおり --date 2026-12-04
    assert_rc "SR-22 続く decide が \\| の行を読める" 0 "$RC" "$ERR"
    assert_eq "SR-22 採択は推奨の写し" "(a)" "$(cell Q-1 7)"

    # --- SR-24: 要る節が無い・囲みの中の偽の見出し ---
    new_state sr24a nothread
    fc "SR-24 thread の判断の見出しが無い" 3 "節が読めない" thread --state "$S" --now "$NOW1" --unit be1 --label triage \
        --url "$URL_C" --decision "直す" --worktree "$WT"
    new_state sr24b norepl
    fc "SR-24 返信の下書きの見出しが無い" 3 "節が読めない" question --state "$S" --now "$NOW1" --unit be4 --content "問い"
    new_state sr24c fenced
    okc "SR-24 囲みの中の偽の 6 列の見出しは見出しにしない" question --state "$S" --now "$NOW1" --unit be4 --content "問い"
    assert_eq "SR-24 行は本物の表の見出しの直下に入る" "|------|------|---------|------|------|--------------|------|------|" \
        "$(grep -B1 -F '| Q-1 |' "$S" | head -1)"
    assert_eq "SR-24 囲みの中は変えない" 1 "$(grep -cxF '| 番号 | 種別 | 作業単位 | 内容 | 推奨 | 状態 |' "$S")"

    # --- SR-28: 想定外の例外は rc=5（rc=1 を使わない）---
    new_state sr28 rich
    printf '\377\376 UTF-8 でない\n' >>"$S"
    fc "SR-28 UTF-8 でない状態ファイル" 5 "想定外:" question --state "$S" --now "$NOW1" --unit be4 --content "問い"

    # --- SR-30: 状態ファイルが symlink でも、置き換えがリンクを潰さず実体が更新される ---
    new_state sr30 rich
    local real="$WORK/sr30real" link="$WORK/sr30link"
    mkdir -p "$real" "$link"
    mv "$S" "$real/s.md"
    ln -s "$real/s.md" "$link/s.md"
    S="$real/s.md"
    run_rec question --state "$link/s.md" --now "$NOW1" --unit be4 --content "リンク越しの問い"
    assert_rc "SR-30 rc" 0 "$RC" "$ERR"
    assert_eq "SR-30 Q-1 を出す" "Q-1" "$OUT"
    assert_eq "SR-30 リンクが symlink のまま" "yes" "$([[ -L "$link/s.md" ]] && echo yes || echo no)"
    assert_eq "SR-30 実体が更新される" "リンク越しの問い" "$(cell Q-1 4)"
    assert_eq "SR-30 ロックは実体の側にできる" "yes" "$([[ -e "$real/s.md.lock" ]] && echo yes || echo no)"
    assert_eq "SR-30 ロックはリンクの側にできない" "no" "$([[ -e "$link/s.md.lock" ]] && echo yes || echo no)"
}

run_inbox_tests() {
    local dir="$WORK/inbox-state" view
    new_state sr25 rich
    Q --unit be4 --content "待つ問い" --recommend "(a)" --premise "$P_A"
    Q --unit be3 --content "進めた問い" --recommend "直さない" --premise "$P_A" --auto --date 2026-12-03
    SERIES_RUN_STATE_DIR="$dir" "$PY" "$INBOX" register --state "$S" --terminal term_x --title "記録の結合" >/dev/null 2>&1
    SERIES_RUN_STATE_DIR="$dir" "$PY" "$INBOX" render >/dev/null 2>&1
    view="$(cat "$dir/inbox.html" 2>/dev/null)"
    assert_has "SR-25 1 段目の問いの行が出る" "$view" "Q-1（be4）: 待つ問い"
    assert_has "SR-25 推奨で進めたものに印が付く" "$view" "<mark>- Q-2（be3）: 進めた問い"
    D --id Q-2 --verdict 推奨どおり --date 2026-12-05
    assert_rc "SR-25 decide rc" 0 "$RC" "$ERR"
    SERIES_RUN_STATE_DIR="$dir" "$PY" "$INBOX" render >/dev/null 2>&1
    view="$(cat "$dir/inbox.html" 2>/dev/null)"
    assert_not_has "SR-25 答えた後は推奨で進めたものに出ない" "$view" "<mark>- Q-"
    assert_has "SR-25 待っている問いは残る" "$view" "Q-1（be4）: 待つ問い"
}

# ============================================================ 同じ問いの再実行（SR-26・SR-26b）

run_idempotent_tests() {
    local a="$WORK/idem-after1.md" first

    # --- SR-26 ---
    new_state sr26a rich
    Q --unit be4 --content "同じ問い" --recommend "(a)" --premise "$P_A"
    first="$OUT"
    cp "$S" "$a"
    Q --unit be4 --content "同じ問い" --recommend "(a)" --premise "前提が違っても書き換えない::query:別の確かめ"
    assert_rc "SR-26 1 段目の 2 回目 rc" 0 "$RC" "$ERR"
    assert_eq "SR-26 1 段目の 2 回目は同じ番号" "$first" "$OUT"
    assert_has "SR-26 1 段目の 2 回目は既にある" "$ERR" "既にある"
    assert_same_file "SR-26 1 段目の 2 回目は書かない" "$a" "$S"

    new_state sr26b rich
    Q --unit be4 --content "進めた問い" --recommend "直さない" --premise "$P_A" --auto --date 2026-12-03
    first="$OUT"
    cp "$S" "$a"
    Q --unit be4 --content "進めた問い" --recommend "直さない" --premise "$P_A" --auto --date 2026-12-04
    assert_rc "SR-26 --auto の 2 回目 rc" 0 "$RC" "$ERR"
    assert_eq "SR-26 --auto の 2 回目は同じ番号" "$first" "$OUT"
    assert_has "SR-26 --auto の 2 回目は既にある" "$ERR" "既にある"
    assert_same_file "SR-26 --auto の 2 回目は書かない" "$a" "$S"

    new_state sr26c rich
    Q --unit be4 --content "推奨なしの問い"
    Q --unit be4 --content "推奨なしの問い"
    assert_eq "SR-26 推奨なしの 2 回目も同じ番号" "Q-1" "$OUT"
    assert_has "SR-26 推奨なしの 2 回目は既にある" "$ERR" "既にある"

    new_state sr26d rich
    Q --unit be4 --content "取り下げる問い" --recommend "(a)" --premise "$P_A"
    tool setstate "$S" Q-1 取り下げ
    Q --unit be4 --content "取り下げる問い" --recommend "(a)" --premise "$P_A"
    assert_rc "SR-26 取り下げの後の同じ問い rc" 0 "$RC" "$ERR"
    assert_eq "SR-26 取り下げの後は新しい番号" "Q-2" "$OUT"
    assert_eq "SR-26 取り下げの後は行が足される" "(a)" "$(cell Q-2 5)"

    new_state sr26e rich
    Q --unit be4 --content "別の作業単位でも出る問い" --recommend "(a)" --premise "$P_A"
    Q --unit be5 --content "別の作業単位でも出る問い" --recommend "(a)" --premise "$P_A"
    assert_eq "SR-26 別の作業単位なら新しい番号" "Q-2" "$OUT"

    # 答えが出た行（採択が埋まった行）も同じ問いとして数えない
    new_state sr26f rich
    Q --unit be4 --content "答えが出た問い" --recommend "(a)" --premise "$P_A"
    D --id Q-1 --verdict 推奨どおり --date 2026-12-05
    Q --unit be4 --content "答えが出た問い" --recommend "(a)" --premise "$P_A"
    assert_eq "SR-26 答えが出た行は新しい番号" "Q-2" "$OUT"

    # --- SR-26b: 同じ問いが別の形で残っている ---
    new_state sr26b1 rich
    Q --unit be4 --content "同じ文の問い" --recommend "直さない" --premise "$P_A" --auto --date 2026-12-03
    fc "SR-26b --auto の行がある所へ 1 段目" 3 "別の形で残っている" question --state "$S" --now "$NOW1" --unit be4 \
        --content "同じ文の問い" --recommend "直さない" --premise "$P_A"
    assert_has "SR-26b 残っている番号と状態（推奨で進めた）" "$ERR" "Q-1・推奨で進めた（"

    new_state sr26b2 rich
    Q --unit be4 --content "同じ文の問い" --recommend "直さない" --premise "$P_A"
    fc "SR-26b 推奨だけが違う 1 段目" 3 "別の形で残っている" question --state "$S" --now "$NOW1" --unit be4 \
        --content "同じ文の問い" --recommend "直す" --premise "$P_A"
    assert_has "SR-26b 残っている番号と状態（未提示）" "$ERR" "Q-1・未提示"
    fc "SR-26b 1 段目の行に --auto" 3 "別の形で残っている" question --state "$S" --now "$NOW1" --unit be4 \
        --content "同じ文の問い" --recommend "直さない" --premise "$P_A" --auto
    assert_has "SR-26b --auto を足そうとしたときの状態" "$ERR" "Q-1・未提示"

    # | を含む問いは、セルの \| を戻して比べるので同じ形の 2 回目が「既にある」になる
    new_state sr26b3 rich
    Q --unit be4 --content 'H-1: a|b を受け付けるか' --recommend "(a)" --premise "$P_A"
    cp "$S" "$a"
    Q --unit be4 --content 'H-1: a|b を受け付けるか' --recommend "(a)" --premise "$P_A"
    assert_rc "SR-26b | を含む問いの 2 回目 rc" 0 "$RC" "$ERR"
    assert_has "SR-26b | を含む問いの 2 回目は既にある" "$ERR" "既にある"
    assert_same_file "SR-26b | を含む問いの 2 回目は書かない" "$a" "$S"
}

# ============================================================ 配線（SR-W。ステップ 9 まで Red）

has_f() {  # $1=名前 $2=ファイル $3=含むべき文字列
    if grep -qF -- "$3" "$2"; then pass "$1"; else fail "$1（「$3」が $(basename "$2") に無い）"; fi
}
no_f() {  # $1=名前 $2=ファイル $3=無いはずの文字列
    if grep -qF -- "$3" "$2"; then fail "$1（「$3」が $(basename "$2") に残っている）"; else pass "$1"; fi
}

run_wiring_tests() {
    local w s p blk f n
    # (1) SKILL.md が CLI の呼び方を持つ
    for w in 'series_record.py question' 'question --auto' 'series_record.py decide' '--verdict 推奨なし' 'series_record.py reply' '--args-file'; do
        has_f "SR-W (1) SKILL.md に ${w}" "$SKILLMD" "$w"
    done
    # (2) stage-type.md が decide と question --auto を持つ
    has_f "SR-W (2) stage-type.md に series_record.py decide" "$STAGEMD" 'series_record.py decide'
    has_f "SR-W (2) stage-type.md に question --auto" "$STAGEMD" 'question --auto'
    # (3) thread の判断を書く箇所は、どれも CLI を名指しする（読み手の 2 行を除く）
    n=0
    for f in "$SKILLMD" "$STAGEMD"; do
        while IFS= read -r p; do
            [[ -z "$p" ]] && continue
            if [[ "$p" == *'series_record.py thread'* || "$p" == *'でない thread だけを対象にする'* || "$p" == *'直した後も残る thread とは'* ]]; then
                :
            else
                fail "SR-W (3) thread の判断を含む行が CLI を名指ししない（$(basename "$f")）: ${p:0:80}"
                n=$((n + 1))
            fi
        done < <(grep -F 'thread の判断' "$f")
    done
    [[ "$n" -eq 0 ]] && pass "SR-W (3) thread の判断を含む行は全部 CLI を名指しする（読み手の行を除く）"
    n="$({ grep -F 'series_record.py thread' "$SKILLMD"; grep -F 'series_record.py thread' "$STAGEMD"; } | wc -l | tr -d ' ')"
    if [[ "$n" -ge 5 ]]; then pass "SR-W (3) series_record.py thread を含む行が 5 以上（${n}）"; else fail "SR-W (3) series_record.py thread を含む行が 5 未満（${n}）"; fi
    # (4) 手で答えを書く旧い言い回しが 2 ファイルに残らない
    for w in 'のその行を `回答済み` にする' 'の状態を `回答済み` にし' '③を `回答済み` にする' '③を `回答済み（<日付>・覆した）` にし'; do
        no_f "SR-W (4) SKILL.md に旧い言い回し無し: ${w}" "$SKILLMD" "$w"
        no_f "SR-W (4) stage-type.md に旧い言い回し無し: ${w}" "$STAGEMD" "$w"
    done
    # (5) state-format.md が 4 つのサブコマンドを名指しする
    for w in 'series_record.py question' 'series_record.py decide' 'series_record.py thread' 'series_record.py reply'; do
        has_f "SR-W (5) state-format.md に ${w}" "$FMT" "$w"
    done
    # (6) 「③の記録」の段落の規則の語
    blk="$(awk '/^\*\*③の記録\*\*/{f=1;print;next} f&&(/^\*\*/||/^#/){exit} f{print}' "$SKILLMD")"
    if [[ -z "$blk" ]]; then fail "SR-W (6) SKILL.md に「③の記録」の段落が無い"; fi
    for w in 'Q-<n>（<区分>）' '後続の記録を先に' 'rc=0 になるまで' '並べて打たない' 'reply を打ち直す' '--adopted を付けない' '別の形で残っている'; do
        if [[ "$blk" == *"$w"* ]]; then pass "SR-W (6) 「③の記録」に ${w}"; else fail "SR-W (6) 「③の記録」に「${w}」が無い"; fi
    done
    p="$(grep -F 'format: 2' "$SKILLMD" | grep -F '未処理の出来事' || true)"
    if [[ "$p" == *'Q-<n>（<区分>）'* ]]; then pass "SR-W (6) 0 の再開の行に Q-<n>（<区分>）"; else fail "SR-W (6) 0 の再開の行（format: 2 と未処理の出来事を含む行）に Q-<n>（<区分>）が無い"; fi
    for w in 'を打つ前に' '届いたかを見てから'; do
        if [[ "$p" == *"$w"* ]]; then pass "SR-W (6) 0 の再開の行に語 ${w} が入っている（文の存在だけを見る。経路ごとの正しさは見ない）"; else fail "SR-W (6) 0 の再開の行に「${w}」が無い"; fi
    done
    has_f "SR-W (6) stage-type.md の再設計の印" "$STAGEMD" '`Q-<n>（<区分>）`: 再設計を選んだ（送信前）'
    has_f "SR-W (6) stage-type.md の中断の印" "$STAGEMD" '`Q-<n>（<区分>）`: 中断を選んだ（送信前）'
    has_f "SR-W (6) stage-type.md の fix-light の起動に rc=0 になるまで" "$STAGEMD" 'rc=0 になるまで fix-light を起動しない'
    run_model_default_tests
}

# SR-MD: 工程の既定のモデル。古い ID・節名は残っていても何も失敗しないので、ここで止める
run_model_default_tests() {
    local blk hits rc n w
    # (a) 既定の 5 行
    blk="$(grep -E '^  - (design|plan-lgtm|implement・fix・fix-light|review|recheck): `claude-' "$FMT")"
    n="$(grep -c . <<<"$blk")"
    if [[ "$n" -eq 5 ]]; then pass "SR-MD (a) 既定の行が 5 行"; else fail "SR-MD (a) 既定の行が ${n} 行（期待 5）"; fi
    if [[ -n "$blk" && "$blk" != *advisor* ]]; then pass "SR-MD (a) 既定の行に advisor が無い"; else fail "SR-MD (a) 既定の行に advisor が残っている（か、行が無い）"; fi
    if grep -qE '^  - implement・fix・fix-light: `claude-opus-5-6`・effort `medium`$' <<<"$blk"; then
        pass "SR-MD (a) implement は claude-opus-5-6・medium"
    else
        fail "SR-MD (a) implement の既定が claude-opus-5-6・medium でない"
    fi
    # (b) 5.5 の ID。古い状態ファイルを見分ける規則の行だけは旧 ID を書く
    hits="$(grep -rnE 'claude-(opus|sonnet)-5-5' "$REPO/shared/skills" "$REPO/shared/agents" "$REPO/claude/settings.json")"; rc=$?
    if [[ "$rc" -gt 1 ]]; then
        fail "SR-MD (b) grep が失敗した（rc=${rc}）"
    else
        hits="$(grep -vF '**古い advisor の指定の置き換え**' <<<"$hits" | grep . || true)"
        if [[ -z "$hits" ]]; then pass "SR-MD (b) 5.5 の ID が残っていない"; else fail "SR-MD (b) 5.5 の ID が残っている: $(cut -d: -f1,2 <<<"$hits" | tr '\n' ' ')"; fi
    fi
    # (c) 節名と参照
    hits="$(grep -rnF 'worker のモデルと advisor' "$REPO/shared/skills")"; rc=$?
    if [[ "$rc" -eq 1 ]]; then pass "SR-MD (c) 旧い節名への参照が無い"; else fail "SR-MD (c) 旧い節名が残っているか grep が失敗した（rc=${rc}）: $(cut -d: -f1,2 <<<"$hits" | tr '\n' ' ')"; fi
    n="$(grep -cxF '## worker のモデルと effort' "$STAGEMD")"
    if [[ "$n" -eq 1 ]]; then pass "SR-MD (c) 新しい節の見出しが 1 つ"; else fail "SR-MD (c) 新しい節の見出しが ${n} 個（期待 1）"; fi
    # (d) 古い advisor の指定の片付けの範囲。前置きの語まで見る（「advisor だけを消し」は claude の工程の文にもある）
    has_f "SR-MD (d) codex の工程の起動では節の手順を当てない" "$STAGEMD" 'agent が codex の工程の起動では、1〜3 のどれも当てない'
    has_f "SR-MD (d) codex の工程は advisor だけを消す" "$STAGEMD" 'agent が codex の工程は advisor だけを消し'
    blk="$(grep -F 'この節の③（1 と 3）を待つ間は' "$STAGEMD" || true)"
    for w in '古い版が advisor について立てた③' 'どう答えても advisor なしで進む' '起動し直さずに `<工程>: 作業中` に戻す'; do
        if [[ "$blk" == *"$w"* ]]; then pass "SR-MD (d) ③の段落に ${w}"; else fail "SR-MD (d) ③の段落に「${w}」が無い"; fi
    done
}

# ============================================================ 実行

# python3 と /usr/bin/python3 が別物なら両方で全件を回す（3.9 で動くことの検証）
PYS=(python3)
if [[ -x /usr/bin/python3 ]] && \
    [[ "$(/usr/bin/python3 -c 'import sys; print(sys.version)')" != "$(python3 -c 'import sys; print(sys.version)')" ]]; then
    PYS+=(/usr/bin/python3)
fi

if [[ ! -f "$REC" ]]; then
    echo "test-series-record.sh: 検査対象が見つからない: $REC" >&2
fi

run_no=0
for PY0 in "${PYS[@]}"; do
    run_no=$((run_no + 1))
    # cd したサブシェルで mise の shim が別の python に解決されないよう、実体に固定する
    PY="$("$PY0" -c 'import sys; print(sys.executable)')"
    WORK="$BASE/run-$run_no"
    mkdir -p "$WORK"
    rm -f "$GHDIR/mutations.log" "$GHDIR"/*.json
    LABEL="[$("$PY" -c 'import sys; print("py%d.%d" % sys.version_info[:2])')] "
    echo "== ${PY0}（$("$PY" --version 2>&1)）=="
    run_question_tests
    run_decide_tests
    run_thread_tests
    run_reply_tests
    run_state_tests
    run_inbox_tests
    run_idempotent_tests
    # --- SR-M: どの経路でも gh に書き込みの引数を渡していない ---
    if [[ -s "$GHDIR/mutations.log" ]]; then
        fail "SR-M gh に書き込みの引数を渡した: $(head -3 "$GHDIR/mutations.log")"
    else
        pass "SR-M gh は GET だけ（mutations.log が無いか空）"
    fi
done

LABEL=""
run_wiring_tests

echo
echo "${pass_count} passed / ${fail_count} failed（python: ${PYS[*]}）"
[[ "$fail_count" -eq 0 ]] || exit 1
