#!/usr/bin/env bash
# 値の意味の契約の検査（shared/scripts/value-contract.py）の挙動テスト。
#
# 検査は ask・design の証拠の節の append が内側で呼び、review-plan が計画に当てる。
# 壊れると「節を飛ばした調査・計画が通る」か「正しい調査が毎回止まる」かになり、どちらも何も失敗しない。
# CI の無いこの repo では、このテストが回帰を捉える唯一の手段になる。
#
# fixture（fixtures/value-contract/）は ask が実際に書く research.md・design の計画の形に節を埋め込んだもの。
# 欠けのケースは合格の fixture から 1 つの条件だけを崩して作る（2 つ崩すと、別の欠けで rc=1 になって通る）。
#
# 起動: bash shared/scripts/tests/test-value-contract.sh（bash 専用）

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red で全件の失敗を確かめられない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
VC="$REPO_ROOT/shared/scripts/value-contract.py"
FX="$SCRIPT_DIR/fixtures/value-contract"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

pass_count=0
fail_count=0
LABEL=""

pass() { echo -e "${GREEN}[PASS]${NC} ${LABEL}$1"; pass_count=$((pass_count + 1)); }
fail() { echo -e "${RED}[FAIL]${NC} ${LABEL}$1"; fail_count=$((fail_count + 1)); }

BASE="$(mktemp -d)"
cleanup() { rm -rf "$BASE"; }
trap cleanup EXIT

OUT=""
ERR=""
RC=0
vc() {
    local ef="$BASE/.stderr"
    OUT="$("$PY" "$VC" "$@" 2>"$ef")"; RC=$?
    ERR="$(cat "$ef")"
}

assert_rc() {  # $1=名前 $2=期待
    if [[ "$RC" == "$2" ]]; then pass "$1"; else fail "${1}（rc=${RC}、期待 ${2}）: out=${OUT:0:300} err=${ERR:0:300}"; fi
}
assert_has() {  # $1=名前 $2=本文 $3=含むべき語
    if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "${1}（「${3}」が無い）: ${2:0:400}"; fi
}

# 合格の fixture の反例のコマンド（--cmd に渡すもの。同じ保存値を、日付として読んだ値と時差 +9 の時刻として表示した値の 2 行で出す）
IFS= read -r APPLIES_CMD <<'CMDEOF'
printf '日付として: %s\n' 2026-04-01; TZ=Asia/Tokyo date -r "$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' 2026-04-01T00:00:00Z +%s)" '+時刻として: %Y-%m-%d %H:%M'
CMDEOF
SINGLE_CMD='python3 -c "print(1200 / 100)"'

run_all() {
    # ---------------------------------------------------- 合格（C-1）
    vc check --doc "$FX/research-applies.md" --block last --cmd "$APPLIES_CMD"
    assert_rc "当たる・表 3 行・反例・--cmd 一致 rc=0" 0
    if [[ -z "$OUT" ]]; then pass "合格は stdout が空"; else fail "合格の stdout: $OUT"; fi
    assert_has "合格の要約が stderr" "$ERR" "合格: 当たる（表 3 行・反例の実行 1）"
    # 要約の件数は反例の 実行: の行の数（数えていない値を出さない）
    sed 's/^\(結果: .*\)$/\1\n実行: `echo second`\n結果: second/' "$FX/research-applies.md" >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last --cmd "$APPLIES_CMD" --cmd "echo second"
    assert_has "反例の実行が 2 行なら要約は 2" "$ERR" "合格: 当たる（表 3 行・反例の実行 2）"
    vc check --doc "$FX/research-not-applies.md" --block last
    assert_rc "当たらない＋理由 rc=0" 0
    assert_has "当たらないの要約" "$ERR" "合格: 当たらない"
    vc check --doc "$FX/research-single-entry.md" --block last --cmd "$SINGLE_CMD"
    assert_rc "入口が 1 つ（変更前・変更後・境界値の反例。追記の区切りが無く frontmatter の後の全体を見る）rc=0" 0
    vc check --doc "$FX/research-applies.md" --block all
    assert_rc "--cmd なしは照合しない rc=0" 0

    # ---------------------------------------------------- 欠け（C-2）: 合格の fixture から 1 つだけ崩す
    # 名前|欠けの語|sed の式（research-applies.md に当てる）
    local CASES
    CASES="$(cat <<'CASEEOF'
節が無い|値の意味の契約の節が無い（対象: 最後の追記ブロック）|s/^## 値の意味の契約$/## 値の意味/
判定の行が無い|判定の行が無い|/^判定: /d
判定が当たる・当たらない以外|判定が 当たる・当たらない のどちらでもない|s/^判定: 当たる（/判定: たぶん（/
判定の括弧の中が空|判定の括弧の中が空|s/^判定: 当たる（.*）$/判定: 当たる（）/
表が無い|表が無い|/^|/d
表の列が足りない|表の列が足りない（無い列: 再編集）|s/ | 再編集（読み戻して保存した値） |$/ |/
表の行が 2 未満|表の行が 2 未満（1 行）|/^| 外部の同期 |/d;/^| 一括取込/d
表のセルが空|表のセルが空（行 2・列「再編集」）|s/^\(| 外部の同期 |.*\) | 画面が日付に丸めて.* |$/\1 |  |/
反例の節が無い|反例の節（### 反例）が無い|s/^### 反例$/反例:/
実行が無い|反例の 実行: が無い|/^実行: /d
結果が無い|反例の 結果: が無い|/^結果: /d
CASEEOF
)"
    local name word expr
    while IFS='|' read -r name word expr; do
        # expr に | を含むものがある（表の行）。read は最後の変数に残りを入れる
        sed "$expr" "$FX/research-applies.md" >"$BASE/case.md"
        if cmp -s "$BASE/case.md" "$FX/research-applies.md"; then fail "欠け ${name}: sed が何も変えていない（${expr}）"; continue; fi
        vc check --doc "$BASE/case.md" --block last --cmd "$APPLIES_CMD"
        assert_rc "欠け ${name} rc=1" 1
        assert_has "欠け ${name} の行" "$OUT" "欠け: ${word}"
    done <<<"$CASES"

    sed 's/^判定: 当たらない（.*）$/判定: 当たらない（）/' "$FX/research-not-applies.md" >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last
    assert_rc "当たらないの理由が空 rc=1" 1
    assert_has "当たらないの理由が空の行" "$OUT" "欠け: 判定の括弧の中が空"

    # 過去の失敗の形（AC-4）: 開始日を数量との対としてだけ扱い、節の無い調査
    vc check --doc "$FX/research-past-failure.md" --block last
    assert_rc "過去の失敗の形 rc=1" 1
    assert_has "過去の失敗の形は節が無い" "$OUT" "欠け: 値の意味の契約の節が無い"
    vc check --doc "$FX/research-past-failure.md" --block all
    assert_rc "過去の失敗の形 --block all rc=1" 1
    assert_has "--block all の対象の書き方" "$OUT" "（対象: 全体）"

    # 調査は当たらない・計画は当たるで表なし（AC-11）
    vc check --doc "$FX/plan-applies-no-table.md" --block all
    assert_rc "計画で当たるのに表が無い rc=1" 1
    assert_has "計画で当たるのに表が無い の行" "$OUT" "欠け: 表が無い"

    # 欠けは 1 件 1 行で stdout、件数は stderr
    sed '/^実行: /d;/^結果: /d' "$FX/research-applies.md" >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last
    if [[ "$(printf '%s\n' "$OUT" | grep -c '^欠け: ')" == 2 ]]; then pass "欠け 2 件は 2 行"; else fail "欠け 2 件の行数: $OUT"; fi
    assert_has "件数が stderr" "$ERR" "2 件"

    # ---------------------------------------------------- 表のセルの | と区切り行（GFM の表と同じ読み）
    # セル内の \| は区切りでない（今の値がそのまま 1 セル）
    sed 's/^| 画面の作成・編集 | 2026-04-01T00:00:00Z |/| 画面の作成・編集 | 2026-04-01T00:00:00Z \\| 日付 |/' "$FX/research-applies.md" >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last --cmd "$APPLIES_CMD"
    assert_rc "セル内の \\| は 1 セルのまま rc=0" 0
    sed 's/^| 画面の作成・編集 | 2026-04-01T00:00:00Z | \(.*\) | 同じ値 |$/| 画面の作成・編集 | 2026-04-01T00:00:00Z \\| 日付 | \1 |  |/' "$FX/research-applies.md" >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last --cmd "$APPLIES_CMD"
    assert_rc "セル内の \\| があっても空の再編集は欠け rc=1" 1
    assert_has "セル内の \\| と空の再編集 の行" "$OUT" "欠け: 表のセルが空（行 1・列「再編集」）"
    # バッククォートの中の素の | は GFM と同じく区切り（列がずれて欠けになる）
    sed 's/^| 画面の作成・編集 | 2026-04-01T00:00:00Z | 日付の入力を UTC の 0 時にする |/| 画面の作成・編集 | 2026-04-01T00:00:00Z | `string | null` |/' "$FX/research-applies.md" >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last --cmd "$APPLIES_CMD"
    assert_rc "バッククォートの中の素の | は区切り rc=1" 1
    assert_has "バッククォートの中の素の | は列数の欠け" "$OUT" "欠け: 表の行の列数がヘッダと違う（行 1・"
    # 区切り行はヘッダの直後・同じ列数・全セルが区切りの記号
    local SEPL='^|------|------------------------|'
    sed "/${SEPL}/d" "$FX/research-applies.md" >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last --cmd "$APPLIES_CMD"
    assert_rc "区切り行が無い rc=1" 1
    assert_has "区切り行が無い の行" "$OUT" "欠け: 表の区切り行が無い"
    sed "s/${SEPL}.*/| x |  |  |  |  |/" "$FX/research-applies.md" >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last --cmd "$APPLIES_CMD"
    assert_has "2 行目が空セルを含む行なら区切り行でない" "$OUT" "欠け: 表の区切り行が無い"
    sed "s/${SEPL}.*/|---|---|/" "$FX/research-applies.md" >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last --cmd "$APPLIES_CMD"
    assert_has "列の少ない区切り行は区切り行でない" "$OUT" "欠け: 表の区切り行が無い"
    # 全セルが - のデータ行は区切りでなくデータ行に数える（- は空でない）
    sed '/^| 一括取込/d;/^| 外部の同期 /s/.*/| - | - | - | - | - |/' "$FX/research-applies.md" >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last --cmd "$APPLIES_CMD"
    assert_rc "全セルが - のデータ行も行に数える（2 行）rc=0" 0

    # ---------------------------------------------------- --cmd との照合（C-3）
    vc check --doc "$FX/research-applies.md" --block last --cmd "echo other"
    assert_rc "反例のコマンドが --cmd に無い rc=1" 1
    assert_has "反例のコマンドが --cmd に無い の行" "$OUT" "欠け: 反例のコマンドが --cmd に無い（"
    vc check --doc "$FX/research-applies.md" --block last --cmd "echo other" --cmd "$APPLIES_CMD"
    assert_rc "--cmd の 2 つ目と一致 rc=0" 0
    # 空白とバッククォートだけ違う（証拠の節の正規化: 改行・タブを空白に、バッククォートを ' に）
    vc check --doc "$FX/research-applies.md" --block last --cmd "$(printf '  %s\t' "$APPLIES_CMD")"
    assert_rc "前後の空白・タブだけ違う --cmd は一致 rc=0" 0
    sed "s/^実行: .*/実行: \`echo 'a'\`/" "$FX/research-applies.md" >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last --cmd 'echo `a`'
    assert_rc "バッククォートは ' に正規化して照合 rc=0" 0

    # ---------------------------------------------------- 追記ブロック（C-4）
    vc check --doc "$FX/research-append-old-only.md" --block last --cmd "$APPLIES_CMD"
    assert_rc "古いブロックだけに節 rc=1" 1
    assert_has "古いブロックだけに節 は節が無い" "$OUT" "欠け: 値の意味の契約の節が無い（対象: 最後の追記ブロック）"
    vc check --doc "$FX/research-append-old-only.md" --block all --cmd "$APPLIES_CMD"
    assert_rc "同じ文書を --block all なら古いブロックの節で rc=0" 0
    vc check --doc "$FX/research-append-new-no-table.md" --block last
    assert_rc "古いは当たらない・今回は当たるで表が無い rc=1" 1
    assert_has "今回のブロックの判定で見る" "$OUT" "欠け: 表が無い"
    vc check --doc "$FX/research-append-two-cmds.md" --block last --cmd "$SINGLE_CMD"
    assert_rc "古いブロックの反例が --cmd に無くても今回が一致 rc=0" 0
    # フェンスの中の --- は区切りに取らない（今回のブロックの後ろに --- を含むフェンスを足す）
    { cat "$FX/research-applies.md"; printf '\n```text\n---\n```\n'; } >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last --cmd "$APPLIES_CMD"
    assert_rc "フェンスの中の --- は区切りでない rc=0" 0

    # 節の後ろの水平線で今回のブロックが切れたときは、既存の文言の後ろに区切りの案内を出す
    { cat "$FX/research-applies.md"; printf '\n---\n\n## 補足\n'; } >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last --cmd "$APPLIES_CMD"
    assert_rc "節の後ろの水平線 rc=1" 1
    assert_has "節の後ろの水平線 既存の文言" "$OUT" "欠け: 値の意味の契約の節が無い（対象: 最後の追記ブロック）"
    assert_has "節の後ろの水平線 区切りの案内" "$OUT" "最後の --- 行より後だけを見る"
    vc check --doc "$FX/research-past-failure.md" --block all
    if [[ "$OUT" != *"最後の --- 行"* ]]; then pass "--block all には区切りの案内を出さない"; else fail "--block all に区切りの案内: $OUT"; fi
    # インラインコードの中の <!-- はコメントの開始ではない（以降を隠さない）
    sed 's/^## 前提の判定$/## 前提の判定\n見本は `<!--` で囲む/' "$FX/research-applies.md" >"$BASE/case.md"
    vc check --doc "$BASE/case.md" --block last --cmd "$APPLIES_CMD"
    assert_rc "インラインコードの中の <!-- は以降を隠さない rc=0" 0

    # ---------------------------------------------------- 見本（C-5）
    vc check --doc "$FX/plan-sample-only.md" --block all
    assert_rc "フェンス・コメントの中だけ --block all rc=1" 1
    assert_has "見本だけは節が無い" "$OUT" "欠け: 値の意味の契約の節が無い"
    vc check --doc "$FX/plan-sample-only.md" --block last
    assert_rc "フェンス・コメントの中だけ --block last rc=1" 1

    # ---------------------------------------------------- 引数・前提（C-6）
    vc check --block last
    assert_rc "--doc が無い rc=2" 2
    assert_has "引数の語" "$ERR" "引数:"
    vc check --doc "$FX/research-applies.md"
    assert_rc "--block が無い rc=2" 2
    vc check --doc "$FX/research-applies.md" --block first
    assert_rc "--block の値が違う rc=2" 2
    vc
    assert_rc "サブコマンドが無い rc=2" 2
    vc check --doc "$BASE/no-such.md" --block last
    assert_rc "ファイルが無い rc=4" 4
    assert_has "前提の語" "$ERR" "前提:"
    vc check --doc "$BASE" --block last
    assert_rc "--doc がディレクトリ rc=4" 4
    vc check --doc "$BASE/$(printf 'x%.0s' {1..300}).md" --block last
    assert_rc "--doc の名前が長すぎて開けない rc=4（想定外にしない）" 4
}

PYS=(python3)
if [[ -x /usr/bin/python3 ]] && [[ "$(command -v python3)" != "/usr/bin/python3" ]]; then PYS+=(/usr/bin/python3); fi

for PY in "${PYS[@]}"; do
    LABEL="[$PY] "
    run_all
done
LABEL=""

echo
echo "PASS: $pass_count  FAIL: $fail_count"
[[ $fail_count == 0 ]]
