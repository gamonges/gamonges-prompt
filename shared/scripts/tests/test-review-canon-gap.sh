#!/usr/bin/env bash
# /review の正本の読み残しの照合（shared/skills/review/scripts/canon_gap.py）の挙動テストと、
# review の手順書からの配線（観点ファイルの目印の行の書き出しが、読む側と書式の側で同じかを含む）。
#
# 照合が壊れても「なし」と出るだけでレビューは終わり、読み残しが消えたことに誰も気づけない。
# 条件ごとに、その条件だけを崩した入力を置く。
#
# スクリプトは /usr/bin/python3（3.9）でも動かす前提なので、python3 と /usr/bin/python3 が
# 別物なら両方で全件を回す。HOME は差し替えない（mise の shim が壊れるため）。
#
# 起動: bash shared/scripts/tests/test-review-canon-gap.sh

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red で全件の失敗を確かめられない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
SKILLS="$REPO_ROOT/shared/skills"
GAP="$SKILLS/review/scripts/canon_gap.py"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

pass_count=0
fail_count=0
LABEL=""

pass() { echo -e "${GREEN}[PASS]${NC} ${LABEL}$1"; pass_count=$((pass_count + 1)); }
fail() { echo -e "${RED}[FAIL]${NC} ${LABEL}$1"; fail_count=$((fail_count + 1)); }

assert_eq() {  # $1=名前 $2=期待 $3=実際
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1（期待「$2」、実際「$3」）"; fi
}

BASE="$(mktemp -d)"
cleanup() { rm -rf "$BASE"; }
trap cleanup EXIT

# ------------------------------------------------------------ fixture

new_dir() { DIR="$BASE/$1-$RUN"; mkdir -p "$DIR"; : >"$DIR/_canon.tsv"; }
canon() { printf '%s\t%s\n' "$1" "$2" >>"$DIR/_canon.tsv"; }  # $1=観点 $2=パス

# 観点の結果。標準入力が「### 読んだ正本」の節の中身
review() {  # $1=観点
    {
        printf -- '---\ntype: Review Report\n---\n# %s Review\n\n## レビュー結果\n\n### 読んだ正本\n\n' "$1"
        cat
        printf '\n### ✅ Good Points\n\n1. **良い実装** — 説明\n'
    } >"$DIR/$1-review.md"
}

gap() {  # 出力は OUT、rc は RC
    OUT="$("$PY" "$GAP" "$@" 2>"$BASE/stderr")"
    RC=$?
}

# 1 観点に docs/a.md だけを渡し、節の中身が標準入力のときの判定（内訳の行の状態。読み残し無しなら「なし」）
state_of() {
    new_dir "$1"
    canon lens docs/a.md
    review lens
    gap --dir "$DIR"
    case "$OUT" in
        "正本の読み残し: なし") echo "なし" ;;
        *) sed -n '2,$s/^- lens: `docs\/a\.md` — //p' <<<"$OUT" ;;
    esac
}

# ------------------------------------------------------------ 判定

run_state_tests() {
    assert_eq "全文と書けば読んだ" "なし" "$(state_of s1 <<<'- `docs/a.md`（全文）')"
    assert_eq "全文の後に補足があっても読んだ" "なし" "$(state_of s2 <<<'- `docs/a.md`（全文。差分に当たる節は無し）')"
    assert_eq "全文が後ろの句でも読んだ" "なし" "$(state_of s3 <<<'- `docs/a.md`（慣習の比較。全文）')"
    assert_eq "括弧の無い書き方でも読んだ" "なし" "$(state_of s4 <<<'- `docs/a.md` 全文')"
    assert_eq "範囲だけなら一部だけ" "一部だけ" "$(state_of s5 <<<'- `docs/a.md`（L1-60 のみ）')"
    assert_eq "全文は読んでいない、は一部だけ" "一部だけ" "$(state_of s6 <<<'- `docs/a.md`（全文は読んでいない。冒頭だけ）')"
    assert_eq "状態が無ければ一部だけ" "一部だけ" "$(state_of s7 <<<'- `docs/a.md`')"
    assert_eq "読んでいない、は未読" "未読" "$(state_of s8 <<<'- `docs/a.md`（読んでいない: 観点に関わらない）')"
    assert_eq "未読の理由に全文があっても未読" "未読" "$(state_of s9 <<<'- `docs/a.md`（読んでいない: 規約の話。全文）')"
    assert_eq "行が無ければ未記載" "未記載" "$(state_of s10 <<<'- `docs/other.md`（全文）')"
    assert_eq "1 行に 2 本なら後ろの括弧を読む" "なし" "$(state_of s11 <<<'- `docs/a.md`・`docs/b.md`（全文）')"
    assert_eq "1 行に 2 本で状態が別なら自分の括弧を読む" "一部だけ" "$(state_of s12 <<<'- `docs/a.md`（L1-30）・`docs/b.md`（全文）')"
    assert_eq "複数行なら良い方（読んだ）を採る" "なし" "$(state_of s13 <<<$'- `docs/a.md`（L1-30）\n- `docs/a.md`（全文）')"
    assert_eq "複数行なら未読より一部だけを採る" "一部だけ" "$(state_of s14 <<<$'- `docs/a.md`（読んでいない: 後回し）\n- `docs/a.md`（L1-30）')"
    # 「全文」と書いてあっても、読んでいない所を言っていれば読んだに数えない。語ごとに、その語だけの入力で突く
    assert_eq "全文でも、未読の範囲があれば一部だけ" "一部だけ" "$(state_of n1 <<<'- `docs/a.md`（全文。L30 以降は未読）')"
    assert_eq "全文でも、読めずがあれば一部だけ" "一部だけ" "$(state_of n2 <<<'- `docs/a.md`（全文。L30 以降は読めず）')"
    assert_eq "全文でも、未確認があれば一部だけ" "一部だけ" "$(state_of n3 <<<'- `docs/a.md`（全文。L30 以降は未確認）')"
    assert_eq "全文でも、未了があれば一部だけ" "一部だけ" "$(state_of n4 <<<'- `docs/a.md`（全文。L30 以降は未了）')"
    assert_eq "全文でも、時間切れがあれば一部だけ" "一部だけ" "$(state_of n5 <<<'- `docs/a.md`（全文。時間切れ）')"
    assert_eq "全文と読了なら読んだ" "なし" "$(state_of n6 <<<'- `docs/a.md`（全文。読了）')"
    assert_eq "全文と読んだなら読んだ" "なし" "$(state_of n7 <<<'- `docs/a.md`（全文。2 回読んだ）')"
    assert_eq "全文の後ろに続きがある句は一部だけ" "一部だけ" "$(state_of n8 <<<'- `docs/a.md`（全文: 冒頭のみ）')"
    assert_eq "全文の後ろに空白があっても続きがあれば一部だけ" "一部だけ" "$(state_of n9 <<<'- `docs/a.md`（全文 のうち冒頭）')"
    # 括弧の範囲
    assert_eq "入れ子の括弧の後ろの未読を読む" "一部だけ" "$(state_of b1 <<<'- `docs/a.md`（全文。補足（確認済み）。L30 以降は未読）')"
    assert_eq "閉じていない括弧は行末まで読む" "なし" "$(state_of b2 <<<'- `docs/a.md`（全文')"
    # ほかの正本の行の括弧の中に名前が出ただけのもの
    assert_eq "別の行の理由に名前が出ても未読のまま" "未読" "$(state_of r1 <<<$'- `docs/a.md`（読んでいない: 後回し）\n- `docs/b.md`（`docs/a.md` の索引から選んだ。全文、当たる節は 2 つ）')"
    assert_eq "別の行の理由に名前が出ただけなら未記載" "未記載" "$(state_of r2 <<<'- `docs/b.md`（`docs/a.md` の索引から選んだ。全文、当たる節は 2 つ）')"
    assert_eq "閉じた括弧の後ろの 2 本目は数える" "なし" "$(state_of r3 <<<'- `docs/b.md`（全文）・`docs/a.md`（全文）')"
    # 1 行に 2 本。間に自分の状態が書いてあれば、後ろの括弧を借りない
    assert_eq "2 本目の全文を借りない" "一部だけ" "$(state_of t1 <<<'- `docs/a.md` L1-30 のみ、`docs/b.md`（全文）')"
    assert_eq "2 本目にバッククォートが無くても借りない" "一部だけ" "$(state_of t2 <<<'- `docs/a.md` L1-30 のみ、docs/b.md（全文）')"
    assert_eq "「と」の並べ書きは 2 本とも読んだ" "なし" "$(state_of t3 <<<'- `docs/a.md` と `docs/b.md`（全文）')"
    assert_eq "括弧の中の別のパスでは切らない" "なし" "$(state_of t4 <<<'- `docs/a.md`（全文。差分は `x/y/` のログの写しだけで、当たる項目は無かった）')"
    # パスの境
    assert_eq "別のディレクトリの同名は当てない" "未記載" "$(state_of p1 <<<'- `other-docs/a.md`（全文）')"
    assert_eq "相対で書かれた下の階層の同名は当てない" "未記載" "$(state_of p5 <<<'- `packages/x/docs/a.md`（全文）')"
    assert_eq "後ろに続く別の拡張子は当てない" "未記載" "$(state_of p2 <<<'- `docs/a.md.old`（全文）')"
    assert_eq "正規表現の . を文字として読む" "未記載" "$(state_of p3 <<<'- `docs/aXmd`（全文）')"
    assert_eq "絶対パスで書かれていれば当てる" "なし" "$(state_of p4 <<<'- `/Users/x/repo/docs/a.md`（全文）')"
    assert_eq "行番号付きで書かれていれば当てる" "なし" "$(state_of p6 <<<'- `docs/a.md:L1-60`（全文）')"
    assert_eq "./ から書かれていれば当てる" "なし" "$(state_of p7 <<<'- `./docs/a.md`（全文）')"

    # 節の外の行は読んだに数えない（前の節・後の節）
    new_dir sec1; canon lens docs/a.md
    printf '## レビュー結果\n\n- `docs/a.md`（全文）\n\n### 読んだ正本\n\nなし\n\n### ✅ Good Points\n\n- `docs/a.md`（全文）\n' >"$DIR/lens-review.md"
    gap --dir "$DIR"
    assert_eq "節の外の全文は数えない" '- lens: `docs/a.md` — 未記載' "$(sed -n 2p <<<"$OUT")"
    # 節の中の深い見出しでは終わらない
    assert_eq "節の中の #### の後も読む" "なし" "$(state_of sec2 <<<$'#### 規約\n\n- `docs/a.md`（全文）')"
    new_dir sec3; canon lens docs/a.md
    printf '## レビュー結果\n\n指摘なし\n' >"$DIR/lens-review.md"
    gap --dir "$DIR"
    assert_eq "節が無ければ未記載" '- lens: `docs/a.md` — 未記載' "$(sed -n 2p <<<"$OUT")"

    # 指摘の中で同じ見出しを引用した返り。引用がどこにあっても、本物の未読を「なし」にしない
    local real quote
    real=$'### 読んだ正本\n\n- `docs/a.md`（読んでいない: 後回し）\n'
    quote=$'```markdown\n### 読んだ正本\n\n- `docs/a.md`（全文）\n```\n'
    new_dir q1; canon lens docs/a.md
    printf '%s\n%s\n### ✅ Good Points\n' "$quote" "$real" >"$DIR/lens-review.md"
    gap --dir "$DIR"
    assert_eq "引用が前にあっても未読" '- lens: `docs/a.md` — 未読' "$(sed -n 2p <<<"$OUT")"
    new_dir q2; canon lens docs/a.md
    printf '%s\n### ✅ Good Points\n\n%s' "$real" "$quote" >"$DIR/lens-review.md"
    gap --dir "$DIR"
    assert_eq "引用が後ろにあっても未読" '- lens: `docs/a.md` — 未読' "$(sed -n 2p <<<"$OUT")"
    new_dir q3; canon lens docs/a.md
    printf '%s\n%s' "$real" "$quote" >"$DIR/lens-review.md"
    gap --dir "$DIR"
    assert_eq "引用が直後に続いても未読" '- lens: `docs/a.md` — 未読' "$(sed -n 2p <<<"$OUT")"

    # 一覧の側の ./ は外して比べ、表示は渡されたまま
    new_dir d1; canon lens ./docs/a.md; review lens <<<'- `./docs/a.md`（全文）'
    gap --dir "$DIR"
    assert_eq "一覧が ./ 付きでも当てる" "正本の読み残し: なし" "$OUT"
    review lens <<<'- `docs/a.md`（L1-30）'
    gap --dir "$DIR"
    assert_eq "内訳は渡されたパスのまま" '- lens: `./docs/a.md` — 一部だけ' "$(sed -n 2p <<<"$OUT")"
}

# ------------------------------------------------------------ 出力と終了コード

run_output_tests() {
    local p
    new_dir o1
    for p in docs/a.md docs/b.md docs/c.md docs/d.md; do canon pm-reviewer "$p"; done
    for p in docs/a.md docs/b.md docs/c.md; do canon backend-reviewer "$p"; done
    review pm-reviewer <<<$'- `docs/a.md`（全文）\n- `docs/b.md`（冒頭 60 行）\n- `docs/d.md`（読んでいない: 観点に関わらない）'
    review backend-reviewer <<<$'- `docs/a.md`（全文）\n- `docs/b.md`（全文）\n- `docs/c.md`（全文）'
    gap --dir "$DIR"
    assert_eq "読み残しがあっても rc=0" 0 "$RC"
    assert_eq "本数と内訳" '正本の読み残し: pm-reviewer 3 本（うち一部だけ 1 本）
- pm-reviewer: `docs/b.md` — 一部だけ
- pm-reviewer: `docs/c.md` — 未記載
- pm-reviewer: `docs/d.md` — 未読' "$OUT"

    # 一部だけが 0 なら括弧を書かない。観点は渡した順に並ぶ
    review pm-reviewer <<<$'- `docs/a.md`（全文）\n- `docs/b.md`（全文）\n- `docs/c.md`（全文）'
    review backend-reviewer <<<$'- `docs/a.md`（全文）\n- `docs/b.md`（L1-3）'
    gap --dir "$DIR"
    assert_eq "複数の観点" '正本の読み残し: pm-reviewer 1 本, backend-reviewer 2 本（うち一部だけ 1 本）' "$(sed -n 1p <<<"$OUT")"

    # 結果の無い観点（未実施か、一覧の観点名の書き違い）は本数に数えず、照合していないことを出す
    rm "$DIR/pm-reviewer-review.md"
    gap --dir "$DIR"
    assert_eq "結果の無い観点は数えない" '正本の読み残し: backend-reviewer 2 本（うち一部だけ 1 本）（結果が無く照合していない: pm-reviewer）' "$(sed -n 1p <<<"$OUT")"
    review backend-reviewer <<<$'- `docs/a.md`（全文）\n- `docs/b.md`（全文）\n- `docs/c.md`（全文）'
    gap --dir "$DIR"
    assert_eq "残りが全部読まれていても、照合していない観点を出す" '正本の読み残し: なし（結果が無く照合していない: pm-reviewer）' "$OUT"

    # 同じ行が 2 度書かれても 1 本に数える
    new_dir o2; canon lens docs/a.md; canon lens docs/a.md
    review lens <<<'なし'
    gap --dir "$DIR"
    assert_eq "重複した記録は 1 本" '正本の読み残し: lens 1 本' "$(sed -n 1p <<<"$OUT")"

    new_dir o3
    gap --dir "$DIR"
    assert_eq "渡した正本が 0 本" '0|正本の読み残し: 対象なし（渡した正本 0 本）' "$RC|$OUT"

    # 照合できないときに「なし」と出さない
    new_dir e1; rm "$DIR/_canon.tsv"
    gap --dir "$DIR"
    assert_eq "一覧が無ければ rc=4 で stdout は空" '4|' "$RC|$OUT"
    new_dir e2; canon lens docs/a.md; echo 'lens docs/b.md' >>"$DIR/_canon.tsv"; review lens <<<'- `docs/a.md`（全文）'
    gap --dir "$DIR"
    assert_eq "タブの無い行は rc=4" '4|' "$RC|$OUT"
    new_dir e3; canon lens docs/a.md; canon lens ''; review lens <<<'- `docs/a.md`（全文）'
    gap --dir "$DIR"
    assert_eq "パスが空の行は rc=4" '4|' "$RC|$OUT"
    # 観点名の書き違いで 1 つも照合できない
    new_dir e5; canon lens docs/a.md; review lens-reviewer <<<'- `docs/a.md`（L1-3）'
    gap --dir "$DIR"
    assert_eq "どの観点の結果も無ければ rc=4" '4|' "$RC|$OUT"
    # 読めない結果（ファイルの代わりにディレクトリ）
    new_dir e4; canon lens docs/a.md; mkdir "$DIR/lens-review.md"
    gap --dir "$DIR"
    assert_eq "読めない結果は rc=4" '4|' "$RC|$OUT"
    gap
    assert_eq "引数が無ければ rc=2" 2 "$RC"
}

# ------------------------------------------------------------ 手順書からの配線

run_wiring_tests() {
    local skill="$SKILLS/review/SKILL.md" write call ref range marker
    write="$(grep -n '_canon\.tsv' "$skill" | head -1 | cut -d: -f1)"
    call="$(grep -n 'scripts/canon_gap\.py' "$skill" | head -1 | cut -d: -f1)"
    if [[ -n "$write" && -n "$call" && "$write" -lt "$call" ]]; then
        pass "SKILL.md は一覧を書いてから照合を呼ぶ"
    else
        fail "SKILL.md は一覧を書いてから照合を呼ぶ（書く行「${write}」、呼ぶ行「${call}」）"
    fi
    if grep '^\*\*観点の状態\*\*:' "$SKILLS/review/reference/unified-report-template.md" | grep -q '正本の読み残し'; then
        pass "ヘッダの観点の状態の行に読み残しがある"
    else
        fail "ヘッダの観点の状態の行に読み残しがある"
    fi
    # series-run が行番号で指す範囲。SKILL.md の前の方に行を足すと、失敗せずに別の行を指す
    ref="$(grep -oE 'review/SKILL\.md:L[0-9]+-[0-9]+' "$SKILLS/series-run/reference/stage-type.md" | head -1)"
    range="${ref##*:L}"
    if [[ -n "$range" ]] && sed -n "${range%-*},${range#*-}p" "$skill" | grep -q 'No PR found'; then
        pass "stage-type.md の行の参照が PR の検査を指す"
    else
        fail "stage-type.md の行の参照が PR の検査を指す（参照「${ref}」）"
    fi
    # CI が lint を流さない repo の目印。判定する側の書き出しを取り出し、書式の案内の行と比べる。
    # 片方だけ変わると、どこも失敗せずに error の違反が載らなくなる。旧表記がほかの説明に残っても
    # 通らないように、ファイル全体では探さない
    marker="$(sed -n 's/.*`## 機械で止まる決まり` に `\(- [^`]*\)` で始まる行.*/\1/p' "$SKILLS/review/reference/review-core.md")"
    if [[ -n "$marker" ]] && grep '次の書き出しのまま' "$SKILLS/pr-explain/reference/repo-lenses.md" | grep -qF -- ": ${marker}"; then
        pass "観点ファイルの目印の書き出しが、判定する側と書式の側で同じ"
    else
        fail "観点ファイルの目印の書き出しが、判定する側と書式の側で同じ（判定する側「${marker}」）"
    fi
}

# ============================================================ 実行

PYS=(python3)
if [[ -x /usr/bin/python3 ]] && \
    [[ "$(/usr/bin/python3 -c 'import sys; print(sys.version)')" != "$(python3 -c 'import sys; print(sys.version)')" ]]; then
    PYS+=(/usr/bin/python3)
fi

RUN=0
for PY in "${PYS[@]}"; do
    RUN=$((RUN + 1))
    # mise の shim は cwd で解決先が変わるので、実体に固定する
    PY="$("$PY" -c 'import sys; print(sys.executable)')"
    LABEL="[$("$PY" -c 'import sys; print("py%d.%d" % sys.version_info[:2])')] "
    echo "== ${PY}（$("$PY" --version 2>&1)）=="
    run_state_tests
    run_output_tests
done
LABEL=""
run_wiring_tests

echo
echo "${pass_count} passed / ${fail_count} failed（python: ${PYS[*]}）"
[[ "$fail_count" -eq 0 ]] || exit 1
