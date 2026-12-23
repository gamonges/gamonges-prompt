#!/usr/bin/env bash
# 工程の証拠の報告ファイル（tmp/report.md）の CLI（shared/scripts/evidence-report.py）の挙動テスト。
#
# CLI は 7 本の skill と plan-lgtm・series-run の判定の本体で、壊れると
# 「工程を飛ばしても・前の作業の残骸でも、完了と判定される」か「正しい作業が毎回止まる」かになる。
# どちらも何も失敗しないので、CI の無いこの repo ではこのテストが回帰を捉える唯一の手段になる。
#
# fixture は mktemp -d の下に git init した repo（ブランチ feat/x）。段 P のケースは
# 同じ repo から git worktree add --detach した 2 つ目の worktree を検証役の cwd にする
# （本番の経路: 新しい worktree の detached HEAD から、元の報告ファイルへ --file で書く）。
#
# CLI は /usr/bin/python3（3.9）でも動かす前提なので、python3 と /usr/bin/python3 が
# 別物なら両方で全件を回す。HOME は差し替えない（mise の shim が壊れるため）。
#
# 起動: bash shared/scripts/tests/test-evidence-report.sh（bash 専用。zsh では配列と local の扱いが違い動かない）

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red で全件の失敗を確かめられない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
ER="$REPO_ROOT/shared/scripts/evidence-report.py"
KN="$REPO_ROOT/shared/scripts/knowledge.py"
SK="$REPO_ROOT/shared/skills"
VFX="$SCRIPT_DIR/fixtures/value-contract"
# value-contract の合格の fixture の反例のコマンド（append の --cmd に入れるもの）
# 合格の fixture の反例（同じ保存値を、日付として読んだ値と時差 +9 の時刻として表示した値の 2 行で出す）
IFS= read -r APPLIES_CMD <<'CMDEOF'
printf '日付として: %s\n' 2026-04-01; TZ=Asia/Tokyo date -r "$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' 2026-04-01T00:00:00Z +%s)" '+時刻として: %Y-%m-%d %H:%M'
CMDEOF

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

# ============================================================ 共通の道具

OUT=""
ERR=""
RC=0
# er <args...>: cwd で CLI を回し、OUT・ERR・RC に結果を置く
er() {
    local ef="$BASE/.stderr"
    OUT="$("$PY" "$ER" "$@" 2>"$ef")"; RC=$?
    ERR="$(cat "$ef")"
}

assert_rc() {  # $1=名前 $2=期待
    if [[ "$RC" == "$2" ]]; then pass "$1"; else fail "${1}（rc=${RC}、期待 ${2}）: out=${OUT:0:300} err=${ERR:0:300}"; fi
}
assert_has() {  # $1=名前 $2=本文 $3=含むべき語
    if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "${1}（「${3}」が無い）: ${2:0:400}"; fi
}
assert_not_has() {  # $1=名前 $2=本文 $3=含まないはずの語
    if [[ "$2" != *"$3"* ]]; then pass "$1"; else fail "${1}（「${3}」がある）: ${2:0:400}"; fi
}
# count_outside_fence: コードフェンス（行頭の ```）の外で、行全体が $2 に一致する行の数を出す
# （正典の見出しと、返す形の雛形の同じ見出しを見分けるため）
count_outside_fence() {  # $1=ファイル $2=行
    awk -v want="$2" '/^```/{f=!f;next} !f && $0==want{n++} END{print n+0}' "$1"
}
assert_same_file() {  # $1=名前 $2=前の写し $3=今のファイル
    if cmp -s "$2" "$3"; then pass "$1"; else fail "${1}（ファイルが変わった）"; fi
}

N=0
# new_repo: feat/x のブランチとコミット 1 つを持つ repo を作り、R にパスを置いて cd する。
# $(...) で呼ぶと N の加算がサブシェルで消えて同じ repo を使い回すので、呼び出し元のシェルで動かす
new_repo() {
    N=$((N + 1))
    R="$BASE/r$N"
    mkdir -p "$R"
    cd "$R" || return 1
    git init -q -b feat/x
    git config user.email t@example.com
    git config user.name t
    echo a >a.txt
    mkdir -p tmp
    printf 'tmp/\n' >.gitignore
    git add a.txt .gitignore
    git commit -q -m init
    # macOS の mktemp は /var/…（/private/var への symlink）を返す。比べるパスはそろえる
    R="$(pwd -P)"
}

# vc_ok: ask・design の append が検査する主成果物（ask は tmp/research.md、design は tmp/plan.md）を、
# 値の意味の契約に合格する形にして VC_OK に置く。既にある主成果物は上書きせず、節が無いときだけ末尾に足す
# （tmp/plan.md は計画の hash の照合にも使うので、中身を作り直さない）
VC_OK=""
vc_ok() {  # $1=skill（既定 ask）
    if [[ "${1:-ask}" == design ]]; then VC_OK="tmp/plan.md"; else VC_OK="tmp/research.md"; fi
    if [[ ! -f "$VC_OK" ]]; then
        printf '# 調査\n\n## 値の意味の契約\n判定: 当たらない（読むだけ）\n' >"$VC_OK"
    elif ! grep -q '^## 値の意味の契約$' "$VC_OK"; then
        printf '\n## 値の意味の契約\n判定: 当たらない（読むだけ）\n' >>"$VC_OK"
    fi
}

# ok_append: 形のそろった節を 1 つ足す（cwd の repo。成果物は a.txt）。ask・design は主成果物を --artifact と --value-contract に渡す
ok_append() {  # $1=skill
    local -a vc=()
    if [[ "$1" == ask || "$1" == design ]]; then vc_ok "$1"; vc=(--artifact "$VC_OK" --value-contract "$VC_OK"); fi
    er append --skill "$1" --artifact a.txt ${vc[@]+"${vc[@]}"} --cmd "echo ok" --rc 0 --claim "[Read] a.txt がある（a.txt:L1）" --unverified なし
}

# rp_section: 今の tmp/plan.md を対象にした review-plan の節を書く（plan-lgtm の節の前提）
rp_section() {  # $1=実行 ID $2=判定
    local h; h="$("$PY" "$ER" hash --plan tmp/plan.md)"
    er append --skill review-plan --artifact tmp/plan.md --plan tmp/plan.md --plan-hash "$h" --run "$1" --verdict "$2" --no-cmd --claim "[Read] x" --unverified なし
}

# pl_section: 計画に review-plan と plan-lgtm の節を同じ判定で足す（$1=判定 $2=計画。既定 tmp/plan.md）
pl_section() {
    local plan="${2:-tmp/plan.md}" id h
    id="$("$PY" "$ER" run-id)"; h="$("$PY" "$ER" hash --plan "$plan")"
    er append --skill review-plan --artifact "$plan" --plan "$plan" --plan-hash "$h" --run "$id" --verdict "$1" --no-cmd --claim "[Read] x" --unverified なし
    er append --skill plan-lgtm --artifact "$plan" --plan "$plan" --run "$id" --verdict "$1" --no-cmd --claim "[Read] x" --unverified なし
}

# rng: 報告ファイルの今の節の数と範囲の hash を RK・RH に置く（段 P の検証役が最初に取る値）
RK=""; RH=""
rng() {  # $1=報告ファイル
    local line; line="$("$PY" "$ER" range --file "$1")"
    RK="${line%% *}"; RH="${line##* }"
}

# ============================================================ 本体

run_all() {
    local R W T O

    # ---------------------------------------------------- append の作成・追記（C-1）
    new_repo || return
    vc_ok
    er append --skill ask --title "題材の名前" --artifact a.txt --artifact "$VC_OK" --value-contract "$VC_OK" --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "append 作成 rc=0" 0
    T="$(cat tmp/report.md)"
    assert_has "append 作成 frontmatter に branch" "$T" "branch: feat/x"
    assert_has "append 作成 type" "$T" "type: Evidence Report"
    assert_has "append 作成 title" "$T" "title: 題材の名前"
    assert_has "append 作成 節の見出し" "$T" "## ask — "
    assert_has "append 作成 コマンドなし" "$T" "- コマンド: なし"
    # knowledge.py の規則（tmp/ の md の frontmatter）に通る
    O="$("$PY" "$KN" check --path "$R/tmp/report.md" --op write <tmp/report.md 2>&1)"; local krc=$?
    if [[ $krc == 0 ]]; then pass "append 作成 knowledge の規則に通る"; else fail "append 作成 knowledge の規則（rc=${krc}）: $O"; fi
    cp tmp/report.md "$BASE/fm.before"
    ok_append implement
    assert_rc "append 追記 rc=0" 0
    T="$(cat tmp/report.md)"
    if [[ "$(grep -c '^type: Evidence Report$' tmp/report.md)" == 1 ]]; then pass "append 追記 frontmatter を書き直さない"; else fail "append 追記 frontmatter が 2 つ"; fi
    assert_has "append 追記 2 つ目の節" "$T" "## implement — "
    assert_has "append 追記 コマンドと終了コード" "$T" '`echo ok` → 終了コード 0'
    if head -c "$(wc -c <"$BASE/fm.before")" tmp/report.md | cmp -s - "$BASE/fm.before"; then pass "append 追記 前の節を変えない"; else fail "append 追記 前の節が変わった"; fi

    # title 無しならブランチ名が title
    new_repo || return
    ok_append ask
    assert_has "append title の既定はブランチ名" "$(cat tmp/report.md)" "title: feat/x"

    # セッション名の既定（env が無ければ unknown）
    new_repo || return
    ORCA_AGENT_SESSION_ID="" CLAUDE_CODE_SESSION_ID="" ok_append ask
    assert_has "セッション名 env が無ければ unknown" "$(cat tmp/report.md)" "— unknown"
    ORCA_AGENT_SESSION_ID="orca-123" ok_append design
    assert_has "セッション名 ORCA_AGENT_SESSION_ID を使う" "$(cat tmp/report.md)" "— orca-123"

    # ---------------------------------------------------- 改行の置換（C-2）
    new_repo || return
    vc_ok
    er append --skill ask --artifact a.txt --artifact "$VC_OK" --value-contract "$VC_OK" --no-cmd --claim "$(printf '[Read] 1 行目\n## 偽の見出し')" --unverified なし
    assert_rc "改行の置換 rc=0" 0
    if grep -q '^## 偽の見出し' tmp/report.md; then fail "改行の置換 セルの改行が節を割った"; else pass "改行の置換 セルの改行は空白になる"; fi

    # ---------------------------------------------------- 引数不正（C-2）: その条件だけを崩す
    new_repo || return
    ok_append ask
    cp tmp/report.md "$BASE/arg.before"
    # 1 行 1 条件: 名前|条件の語（どの検査が拒んだかを区別する。共通の「引数:」だけだと、別の検査で落ちても通る）|引数（_ は空白）
    local BAD
    BAD="$(cat <<'BADEOF'
--cmd と --rc の数が違う|の数が違う|--skill ask --artifact a.txt --cmd x --cmd y --rc 0 --claim [Read]_x
--cmd と --no-cmd の両方|両方がある|--skill ask --artifact a.txt --cmd x --rc 0 --no-cmd --claim [Read]_x
--cmd も --no-cmd も無い|どちらかが要る|--skill ask --artifact a.txt --claim [Read]_x
--claim の照合度ラベルが無い|照合度ラベル|--skill ask --artifact a.txt --no-cmd --claim ラベルなし
--artifact が実在しない|実在しない|--skill ask --artifact no-such.txt --no-cmd --claim [Read]_x
ask に --verdict|--verdict を持たない|--skill ask --artifact a.txt --no-cmd --claim [Read]_x --verdict LGTM
review-plan に --run が無い|--plan-hash|--skill review-plan --artifact a.txt --plan a.txt --plan-hash HASH --verdict LGTM --no-cmd --claim [Read]_x
plan-lgtm に --plan が無い|--plan（対象の計画）が要る|--skill plan-lgtm --artifact a.txt --verdict LGTM --no-cmd --claim [Read]_x
verify の --head が 40 桁でない|40 桁|--skill verify --head abc --verdict PASS --cmd x --rc 0 --claim [Read]_x
review の --head が 40 桁でない|review の --head は 40 桁|--skill review --artifact a.txt --head abc --no-cmd --claim [Read]_x
ask に --head|--head は verify と review の節だけ|--skill ask --artifact a.txt --head HEADSHA --no-cmd --claim [Read]_x
verify に --no-cmd|--no-cmd は使えない|--skill verify --head HEADSHA --verdict PASS --no-cmd --claim [Read]_x
verify の PASS で期待と違う rc|期待 0 と違う|--skill verify --head HEADSHA --range RK --range-hash RH --verdict PASS --cmd x --rc 1 --claim [Read]_x
root の外のパス|repo の外|--skill ask --artifact /etc/hosts --no-cmd --claim [Read]_x
知らない skill|知らない skill|--skill nosuch --artifact a.txt --no-cmd --claim [Read]_x
--rc が整数でない|整数でない|--skill ask --artifact a.txt --cmd x --rc zero --claim [Read]_x
review-plan の --verdict が許す値でない|のどれか|--skill review-plan --artifact a.txt --plan a.txt --plan-hash HASH --run r1 --verdict OK --no-cmd --claim [Read]_x
ask に --artifact が無い|--artifact が要る|--skill ask --no-cmd --claim [Read]_x
--plan が読めない|読めないファイル|--skill plan-lgtm --artifact a.txt --plan no-plan.md --run r0 --verdict LGTM --no-cmd --claim [Read]_x
BADEOF
)"
    local H; H="$(git rev-parse HEAD)"
    local name word args
    while IFS='|' read -r name word args; do
        local hash; hash="$("$PY" "$ER" hash --plan a.txt)"
        args="${args//HASH/$hash}"; args="${args//HEADSHA/$H}"
        rng tmp/report.md
        args="${args//RK/$RK}"; args="${args//RH/$RH}"
        # 空白で区切って配列にする（zsh でも bash でも同じに分ける）。_ は空白に戻す
        local -a argv=()
        read -r -a argv <<<"$args"
        local j
        for j in "${!argv[@]}"; do argv[$j]="${argv[$j]//_/ }"; done
        er append "${argv[@]}"
        assert_rc "引数不正 ${name} rc=2" 2
        assert_has "引数不正 ${name} 理由の語" "$ERR" "引数:"
        assert_has "引数不正 ${name} 条件の語" "$ERR" "$word"
        assert_same_file "引数不正 ${name} ファイル不変" "$BASE/arg.before" tmp/report.md
    done <<<"$BAD"

    # ---------------------------------------------------- 値の意味の契約の検査（ask・design の append）
    new_repo || return
    ok_append implement
    cp tmp/report.md "$BASE/vc.before"
    local vs
    for vs in ask design; do
        er append --skill "$vs" --artifact a.txt --no-cmd --claim "[Read] x" --unverified なし
        assert_rc "値の意味 ${vs} に --value-contract が無い rc=2" 2
        assert_has "値の意味 ${vs} に --value-contract が無い 理由" "$ERR" "--value-contract が要る"
        assert_same_file "値の意味 ${vs} に --value-contract が無い ファイル不変" "$BASE/vc.before" tmp/report.md
    done
    # 主成果物が無い: 成果物の実在の検査が先に止める
    er append --skill ask --artifact tmp/research.md --value-contract tmp/research.md --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "値の意味 主成果物が実在しない rc=2" 2
    assert_has "値の意味 主成果物が実在しない 理由" "$ERR" "--artifact が実在しない"
    # 検査する文書は工程の主成果物に限る。合格した別の文書を検査させて、欠けた成果物を完了扱いにさせない
    cp "$VFX/research-past-failure.md" tmp/research.md
    printf '## 値の意味の契約\n判定: 当たらない（読むだけ）\n' >tmp/ok.md
    er append --skill ask --artifact tmp/research.md --artifact tmp/ok.md --value-contract tmp/ok.md --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "値の意味 ask で主成果物でない文書を検査させる rc=2" 2
    assert_has "値の意味 ask で主成果物でない文書 理由" "$ERR" "--value-contract は tmp/research.md"
    assert_same_file "値の意味 ask で主成果物でない文書 ファイル不変" "$BASE/vc.before" tmp/report.md
    er check --require ask
    assert_rc "値の意味 主成果物でない文書の試行の後 check --require ask rc=1" 1
    cp "$VFX/research-past-failure.md" tmp/plan.md
    er append --skill design --artifact tmp/plan.md --artifact tmp/ok.md --value-contract tmp/ok.md --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "値の意味 design で主成果物でない文書を検査させる rc=2" 2
    assert_has "値の意味 design で主成果物でない文書 理由" "$ERR" "--value-contract は tmp/plan.md"
    assert_same_file "値の意味 design で主成果物でない文書 ファイル不変" "$BASE/vc.before" tmp/report.md
    # 主成果物を --value-contract に渡しても、--artifact に無ければ節に記録されないので止める
    er append --skill ask --artifact tmp/ok.md --value-contract tmp/research.md --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "値の意味 主成果物が --artifact に無い rc=2" 2
    assert_has "値の意味 主成果物が --artifact に無い 理由" "$ERR" "--artifact にも"
    # 別表記は同じ文書として扱う（検査は欠けで止まる）
    er append --skill ask --artifact ./tmp/research.md --value-contract tmp/research.md --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "値の意味 主成果物の別表記は一致として検査に進む rc=1" 1
    er append --skill ask --artifact tmp/research.md --value-contract ./tmp/research.md --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "値の意味 --value-contract の別表記も一致として検査に進む rc=1" 1
    # 通常ファイルでない主成果物は開かずに止める（名前付きパイプなら open がロックの中で待つ）
    rm -f tmp/research.md; mkdir tmp/research.md
    er append --skill ask --artifact tmp/research.md --value-contract tmp/research.md --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "値の意味 主成果物がディレクトリ rc=2" 2
    assert_has "値の意味 主成果物がディレクトリ 理由" "$ERR" "通常ファイル"
    rmdir tmp/research.md
    printf '\xff\xfe\n' >tmp/research.md
    er append --skill ask --artifact tmp/research.md --value-contract tmp/research.md --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "値の意味 文字コードの壊れた文書は前提 rc=4" 4
    assert_same_file "値の意味 文字コードの壊れた文書 ファイル不変" "$BASE/vc.before" tmp/report.md
    er append --skill implement --artifact a.txt --value-contract "$VFX/research-applies.md" --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "値の意味 ask・design 以外に --value-contract rc=2" 2
    assert_has "値の意味 ask・design 以外に --value-contract 理由" "$ERR" "ask・design の節だけ"
    # 欠けのある文書: 節を書かず、落ちた試行の後で完了の照合も通らない（AC-20）
    cp "$VFX/research-past-failure.md" tmp/research.md
    er append --skill ask --artifact tmp/research.md --value-contract tmp/research.md --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "値の意味 欠けのある文書 rc=1" 1
    assert_has "値の意味 欠けの行が stdout" "$OUT" "欠け: 値の意味の契約の節が無い（対象: 最後の追記ブロック）"
    assert_same_file "値の意味 欠けのある文書 ファイル不変" "$BASE/vc.before" tmp/report.md
    er check --require ask
    assert_rc "値の意味 落ちた試行の後 check --require ask rc=1" 1
    # 反例のコマンドを --cmd に入れ忘れる・--no-cmd（当たるのに実行の記録が無い）
    cp "$VFX/research-applies.md" tmp/research.md
    er append --skill ask --artifact tmp/research.md --value-contract tmp/research.md --cmd "rg -n x src" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "値の意味 反例のコマンドの入れ忘れ rc=1" 1
    assert_has "値の意味 反例のコマンドの入れ忘れ の行" "$OUT" "欠け: 反例のコマンドが --cmd に無い"
    er append --skill ask --artifact tmp/research.md --value-contract tmp/research.md --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "値の意味 当たるのに --no-cmd rc=1" 1
    assert_same_file "値の意味 入れ忘れ ファイル不変" "$BASE/vc.before" tmp/report.md
    # ask は今回の追記ブロックだけを見る（古いブロックだけに節）
    cp "$VFX/research-append-old-only.md" tmp/research.md
    er append --skill ask --artifact tmp/research.md --value-contract tmp/research.md --cmd "$APPLIES_CMD" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "値の意味 ask は最後の追記ブロック rc=1" 1
    # design は全体を見る（節の後ろに水平線がある計画）。同じ文書は ask なら落ちる
    { cat "$VFX/research-applies.md"; printf '\n---\n\n## 実装ステップ\n'; } >tmp/plan.md
    cp tmp/plan.md tmp/research.md
    er append --skill ask --artifact tmp/research.md --value-contract tmp/research.md --cmd "$APPLIES_CMD" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "値の意味 水平線の後に節が無い文書は ask で rc=1" 1
    er append --skill design --artifact tmp/plan.md --value-contract tmp/plan.md --cmd "$APPLIES_CMD" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "値の意味 design は全体を見る rc=0" 0
    # 合格: 節を書き、完了の照合が通る
    cp "$VFX/research-applies.md" tmp/research.md
    er append --skill ask --artifact tmp/research.md --value-contract tmp/research.md --cmd "rg -n x src" --rc 0 --cmd "$APPLIES_CMD" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "値の意味 合格の文書 rc=0" 0
    assert_has "値の意味 合格の文書 節を書く" "$(cat tmp/report.md)" "## ask — "
    er check --require ask,design
    assert_rc "値の意味 合格の後 check --require ask,design rc=0" 0
    # value-contract.py が同じディレクトリに無い（install の取りこぼし）
    mkdir -p "$BASE/solo"; cp "$ER" "$BASE/solo/evidence-report.py"
    cp tmp/report.md "$BASE/vc.before2"
    OUT="$("$PY" "$BASE/solo/evidence-report.py" append --skill ask --artifact tmp/research.md --value-contract tmp/research.md --cmd "$APPLIES_CMD" --rc 0 --claim "[Read] x" --unverified なし 2>"$BASE/.stderr")"; RC=$?
    ERR="$(cat "$BASE/.stderr")"
    assert_rc "値の意味 value-contract.py が無い rc=4" 4
    assert_has "値の意味 value-contract.py が無い 理由" "$ERR" "value-contract.py が無い"
    assert_same_file "値の意味 value-contract.py が無い ファイル不変" "$BASE/vc.before2" tmp/report.md

    # ---------------------------------------------------- ブランチ違い・detached・rotate（C-3）
    new_repo || return
    ok_append ask
    git checkout -q -b feat/other
    cp tmp/report.md "$BASE/br.before"
    ok_append implement
    assert_rc "ブランチ違い append rc=3" 3
    assert_has "ブランチ違い append 理由の語" "$ERR" "別のブランチ:"
    assert_same_file "ブランチ違い append ファイル不変" "$BASE/br.before" tmp/report.md
    er check
    assert_rc "ブランチ違い check rc=3" 3
    er rotate
    assert_rc "rotate rc=0" 0
    assert_has "rotate 退避先のパス" "$OUT" "tmp/report-"
    if [[ ! -e tmp/report.md && -e "$OUT" ]]; then pass "rotate 元は無くなり退避先がある"; else fail "rotate 後のファイル: $(ls tmp)"; fi
    ok_append implement
    assert_rc "rotate の後の append rc=0" 0
    assert_has "rotate の後の append は今のブランチ" "$(cat tmp/report.md)" "branch: feat/other"
    # 同名の回避: これから 4 秒ぶんの退避名を先に置き、どの秒に回っても衝突させる
    local stamp
    for stamp in $("$PY" -c 'import datetime as d;n=d.datetime.now();print(" ".join((n+d.timedelta(seconds=i)).strftime("%Y%m%dT%H%M%S") for i in range(4)))'); do
        echo "前の退避 $stamp" >"tmp/report-$stamp.md"
    done
    er rotate
    if [[ "$OUT" == *-2.md && -e "$OUT" ]]; then pass "rotate 同名があれば -2 を付ける"; else fail "rotate 同名: $OUT"; fi
    local kept; kept="$(grep -l '^前の退避' tmp/report-*.md 2>/dev/null | wc -l | tr -d ' ')"
    if [[ "$kept" == 4 ]]; then pass "rotate 同名の前の退避を 4 つとも上書きしない"; else fail "rotate 前の退避が上書きされた（残り ${kept}/4）"; fi
    # 退避名の種類の推定（knowledge.py の TYPES の report-*.md）
    O="$(printf '' | "$PY" "$KN" check --path "$R/tmp/report-20261130T000000.md" --op write 2>&1)"
    assert_has "退避名は Evidence Report と推定される" "$O" "type: Evidence Report"

    new_repo || return
    ok_append ask
    git checkout -q --detach
    cp tmp/report.md "$BASE/det.before"
    ok_append implement
    assert_rc "detached append rc=4" 4
    assert_has "detached 理由の語" "$ERR" "前提:"
    assert_same_file "detached ファイル不変" "$BASE/det.before" tmp/report.md

    # ---------------------------------------------------- review-plan の節と verdict（C-4）
    new_repo || return
    printf '# 計画 A\n' >tmp/plan.md
    local id1 id2 h1 h2
    er run-id; id1="$OUT"
    if [[ "$id1" =~ ^[0-9a-f]{32}$ ]]; then pass "run-id は 32 桁"; else fail "run-id: $id1"; fi
    er run-id; id2="$OUT"
    if [[ "$id1" != "$id2" ]]; then pass "run-id は毎回違う"; else fail "run-id が同じ"; fi
    er hash --plan tmp/plan.md; h1="$OUT"
    if [[ "$h1" =~ ^[0-9a-f]{64}$ ]]; then pass "hash は 64 桁"; else fail "hash: $h1"; fi
    # 古い計画（A）への LGTM を、別の実行 ID で書いておく
    er append --skill review-plan --artifact tmp/plan.md --plan tmp/plan.md --plan-hash "$h1" --run "$id1" --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "review-plan append rc=0" 0
    assert_has "review-plan 節に実行 ID" "$(cat tmp/report.md)" "- 実行 ID: $id1"
    assert_has "review-plan 節に対象の計画と hash" "$(cat tmp/report.md)" "(sha256: $h1)"
    er verdict --skill review-plan --plan tmp/plan.md --run "$id1"
    assert_rc "verdict 一致 rc=0" 0
    assert_has "verdict 一致 判定" "$OUT" "LGTM"
    er verdict --skill review-plan --plan tmp/plan.md --run "$id2"
    assert_rc "verdict 別の実行 ID（並行セッション）rc=1" 1
    assert_has "verdict 該当なしの語" "$ERR" "該当なし:"
    printf '# 計画 B\n' >tmp/plan.md
    er verdict --skill review-plan --plan tmp/plan.md --run "$id1"
    assert_rc "verdict 計画が変わった（hash 違い）rc=1" 1
    # レビュー開始時の hash（A）のまま、今の計画（B）で書こうとする
    cp tmp/report.md "$BASE/rp.before"
    er append --skill review-plan --artifact tmp/plan.md --plan tmp/plan.md --plan-hash "$h1" --run "$id2" --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "review-plan 開始後に計画が変わった rc=4" 4
    assert_has "review-plan 開始後の変更 理由の語" "$ERR" "前提:"
    assert_same_file "review-plan 開始後の変更 ファイル不変" "$BASE/rp.before" tmp/report.md
    er hash --plan tmp/plan.md; h2="$OUT"
    er append --skill review-plan --artifact tmp/plan.md --plan tmp/plan.md --plan-hash "$h2" --run "$id2" --verdict 要修正 --no-cmd --claim "[Read] x" --unverified なし
    er verdict --skill review-plan --plan tmp/plan.md --run "$id2"
    assert_has "verdict 今回の ID と hash の判定" "$OUT" "要修正"
    # rotate の後でも ID で引けるのは、rotate 後の新しいファイルに書いた節だけ（旧ファイルは見ない）
    er rotate
    er verdict --skill review-plan --plan tmp/plan.md --run "$id2"
    assert_rc "verdict rotate の後は旧ファイルの節を数えない rc=1" 1

    # ---------------------------------------------------- plan-lgtm の verdict・--after・パスの正規化（C-5）
    new_repo || return
    printf '# 計画\n' >tmp/plan.md
    rp_section x1 LGTM
    er append --skill plan-lgtm --artifact tmp/plan.md --plan tmp/plan.md --run x1 --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "plan-lgtm append rc=0" 0
    er verdict --skill plan-lgtm --plan tmp/plan.md
    assert_has "verdict plan-lgtm 判定" "$OUT" "LGTM"
    sleep 1
    local t_after; t_after="$("$PY" -c 'import datetime;print(datetime.datetime.now().astimezone().isoformat(timespec="seconds"))')"
    sleep 1
    er verdict --skill plan-lgtm --plan tmp/plan.md --after "$t_after"
    assert_rc "verdict --after より前の節を数えない rc=1" 1
    rp_section x2 要修正
    er append --skill plan-lgtm --artifact tmp/plan.md --plan tmp/plan.md --run x2 --verdict 要修正 --no-cmd --claim "[Read] x" --unverified なし
    er verdict --skill plan-lgtm --plan tmp/plan.md --after "$t_after"
    assert_rc "verdict --after より後の節 rc=0" 0
    assert_has "verdict --after より後の節の判定" "$OUT" "要修正"
    er verdict --skill plan-lgtm --plan tmp/plan.md --after "2026-11-30T18:00:00"
    assert_rc "verdict --after 時差の無い時刻 rc=2" 2
    er verdict --skill plan-lgtm --plan tmp/plan.md --after "きのう"
    assert_rc "verdict --after 読めない時刻 rc=2" 2
    # 別の cwd から、--file と絶対パスで引く（series-run の coordinator の経路）
    cd "$BASE" || return
    er verdict --skill plan-lgtm --plan "$R/tmp/plan.md" --file "$R/tmp/report.md"
    assert_rc "パスの正規化 別の cwd から絶対パスで引ける rc=0" 0
    assert_has "パスの正規化 判定" "$OUT" "要修正"
    cd "$R" || return
    assert_has "パスの正規化 節には root からの相対で書く" "$(cat tmp/report.md)" '- 対象の計画: `tmp/plan.md`'

    # verdict・rotate・入口の引数
    er verdict --skill design --plan tmp/plan.md
    assert_rc "verdict の --skill が review-plan・plan-lgtm でない rc=2" 2
    er verdict --skill review-plan --plan tmp/plan.md
    assert_rc "verdict review-plan に --run が無い rc=2" 2
    er nosuch
    assert_rc "知らないサブコマンド rc=2" 2
    assert_has "知らないサブコマンド 理由の語" "$ERR" "引数:"
    rm -f tmp/report.md
    er rotate
    assert_rc "rotate 報告ファイルが無い rc=1" 1

    # ---------------------------------------------------- check の各欠け・--require（C-6）
    new_repo || return
    ok_append ask
    ok_append implement
    er check
    assert_rc "check そろっている rc=0" 0
    er check --require ask,implement
    assert_rc "check --require そろっている rc=0" 0
    er check --require ask,design,implement
    assert_rc "check --require の欠け rc=1" 1
    assert_has "check --require の欠け 理由" "$OUT" "design"
    # --since: 工程は節 k+1 以降だけで数える（回し直しで前回の節を数えない）。節は ask・implement・design の 3 つ
    ok_append design
    er check --require ask,design --since 2
    assert_rc "check --since 範囲の外の工程を数えない rc=1" 1
    assert_has "check --since 範囲の外の工程 理由" "$OUT" "工程 ask の節が無い"
    assert_not_has "check --since 範囲の中の工程は欠けにしない" "$OUT" "工程 design"
    er check --require ask,design --since 0
    assert_rc "check --since 0 は全節 rc=0" 0
    er check --require ask,design
    assert_rc "check --since なしは全節 rc=0" 0
    er check --require ask,design --since 3
    assert_rc "check --since が節の数と同じ 範囲が空 rc=1" 1
    er check --require ask --since -1
    assert_rc "check --since 負の数 rc=2" 2
    assert_has "check --since 負の数 理由" "$ERR" "--since は 0 以上の整数"
    er check --require ask --since x
    assert_rc "check --since 整数でない rc=2" 2
    assert_has "check --since 整数でない 理由" "$ERR" "--since は 0 以上の整数"
    er check --require ask --since 9
    assert_rc "check --since が節の数より大きい rc=4" 4
    assert_has "check --since が節の数より大きい 理由の語" "$ERR" "前提:"
    cp tmp/report.md "$BASE/since.good"
    # 範囲の外（節 1）の形の欠けも検出する。工程はそろえたまま形だけ崩す
    awk '!d && /^- 成果物: `a.txt`$/ { print "- 成果物: `no-such.txt`"; d = 1; next } { print }' "$BASE/since.good" >tmp/report.md
    er check --require design --since 2
    assert_rc "check --since でも範囲の外の形の欠けを検出 rc=1" 1
    assert_has "check --since 範囲の外の形の欠け 理由" "$OUT" "no-such.txt"
    cp "$BASE/since.good" tmp/report.md
    er check --require design --since 2
    assert_rc "check --since 範囲の中に工程がそろう rc=0" 0

    # ---------------------------------------------------- check --require-lgtm（regression: plan-lgtm は中断のときも節を書く）
    new_repo || return
    printf 'plan\n' >tmp/plan.md
    pl_section 要修正
    er check --require plan-lgtm
    assert_rc "require-lgtm なしは従来どおり（節があれば通る）rc=0" 0
    er check --require plan-lgtm --require-lgtm plan-lgtm=tmp/plan.md
    assert_rc "regression require-lgtm 中断（要修正）だけ rc=1" 1
    assert_has "regression require-lgtm 中断の理由" "$OUT" "plan-lgtm の判定が LGTM でない（要修正）"
    pl_section LGTM
    er check --require plan-lgtm --require-lgtm plan-lgtm=tmp/plan.md
    assert_rc "require-lgtm 要修正の後に LGTM rc=0" 0
    pl_section 要再設計
    er check --require plan-lgtm --require-lgtm plan-lgtm=tmp/plan.md
    assert_rc "require-lgtm 最後が要再設計 rc=1" 1
    assert_has "require-lgtm 最後が要再設計 理由" "$OUT" "（要再設計）"
    pl_section LGTM
    rng tmp/report.md
    ok_append design
    er check --require-lgtm plan-lgtm=tmp/plan.md --since "$RK"
    assert_rc "require-lgtm 範囲に plan-lgtm の節が無い rc=1" 1
    assert_has "require-lgtm 範囲に節が無い 理由" "$OUT" "工程 plan-lgtm の節が無い"
    assert_not_has "require-lgtm 範囲に節が無いときは判定の欠けを重ねない" "$OUT" "判定が LGTM でない"
    # 別の計画に付いた LGTM
    printf 'other\n' >tmp/other.md
    pl_section LGTM tmp/other.md
    er check --require-lgtm plan-lgtm=tmp/plan.md
    assert_rc "require-lgtm 別の計画の LGTM rc=1" 1
    assert_has "require-lgtm 別の計画の LGTM 理由" "$OUT" "対象の計画が tmp/other.md（tmp/plan.md のはず）"
    er check --require-lgtm plan-lgtm=tmp/other.md
    assert_rc "require-lgtm 計画のパスが一致 rc=0" 0
    # 判定の欄が無い最後の節（古い LGTM はある）は rc=5 にならない
    cp tmp/report.md "$BASE/lgtm.good"
    awk '{ l[NR] = $0 } /^- 判定: / { last = NR } END { for (i = 1; i <= NR; i++) if (i != last) print l[i] }' "$BASE/lgtm.good" >tmp/report.md
    er check --require-lgtm plan-lgtm=tmp/other.md
    assert_rc "require-lgtm 判定の欄が無い rc=1" 1
    assert_has "require-lgtm 判定の欄が無い 理由" "$OUT" "（判定なし）"
    cp "$BASE/lgtm.good" tmp/report.md
    er check --require-lgtm plan-lgtm
    assert_rc "require-lgtm 値の形が不正 rc=2" 2
    assert_has "require-lgtm 値の形が不正 理由" "$ERR" "<工程>=<計画のパス>"
    er check --require-lgtm design=tmp/plan.md
    assert_rc "require-lgtm 判定を持たない工程 rc=2" 2
    assert_has "require-lgtm 判定を持たない工程 理由" "$ERR" "plan-lgtm・fix-lgtm-implement"

    # ---------------------------------------------------- check --since-hash・--after（起動の後の節だけで数える）
    new_repo || return
    ok_append ask
    ok_append design
    rng tmp/report.md
    ok_append implement
    er check --require implement --since "$RK" --since-hash "$RH"
    assert_rc "since-hash 一致 rc=0" 0
    cp tmp/report.md "$BASE/sh.good"
    # 節 1 の主張だけを書き換える（節の数は同じ）
    awk '!d && /a\.txt がある/ { sub(/a\.txt がある/, "差し替えた主張"); d = 1 } { print }' "$BASE/sh.good" >tmp/report.md
    if cmp -s "$BASE/sh.good" tmp/report.md; then fail "since-hash の fixture が書き換わっていない"; fi
    er check --require implement --since "$RK" --since-hash "$RH"
    assert_rc "since-hash 節の数の同じ差し替え rc=4" 4
    assert_has "since-hash 差し替えの理由" "$ERR" "差し替えられた"
    cp "$BASE/sh.good" tmp/report.md
    er check --require implement --since-hash "$RH"
    assert_rc "since-hash だけ（--since なし）rc=2" 2
    assert_has "since-hash だけ 理由" "$ERR" "--since と一緒に"
    er check --require implement --since "$RK" --since-hash xyz
    assert_rc "since-hash の形が不正 rc=2" 2
    assert_has "since-hash の形が不正 理由" "$ERR" "64 桁の 16 進"
    local itime; itime="$(grep '^## implement — ' tmp/report.md | tail -1 | awk -F' — ' '{print $2}')"
    er check --require implement --after "$itime"
    assert_rc "after 同じ秒の節は数える rc=0" 0
    er check --require implement --after "2999-01-01T00:00:00+09:00"
    assert_rc "after より前の節は数えない rc=1" 1
    assert_has "after より前の節は数えない 理由" "$OUT" "工程 implement の節が無い"
    er check --require implement --after "2026-11-30T10:00:00"
    assert_rc "after 時差が無い rc=2" 2
    assert_has "after 時差が無い 理由" "$ERR" "--after に時差が無い"
    cp tmp/report.md "$BASE/ck.good"
    # 見出しの形を崩す
    sed -e 's/^## implement — .*/## implement/' "$BASE/ck.good" >tmp/report.md
    er check; assert_rc "check 見出しの形の欠け rc=1" 1; assert_has "check 見出しの形 理由" "$OUT" "欠け:"
    # 必須の欄（未確認）を消す
    awk 'BEGIN{n=0} /^## implement/{n=1} !(n==1 && /^- 未確認/){print}' "$BASE/ck.good" >tmp/report.md
    er check; assert_rc "check 欄の欠け rc=1" 1; assert_has "check 欄の欠け 理由" "$OUT" "未確認"
    # 成果物のパスを実在しないものにする
    sed -e 's/^- 成果物: `a.txt`/- 成果物: `gone.txt`/' "$BASE/ck.good" >tmp/report.md
    er check; assert_rc "check 成果物のパスの欠け rc=1" 1; assert_has "check 成果物のパス 理由" "$OUT" "gone.txt"
    # コマンドの終了コードを消す
    sed -e 's/ → 終了コード 0$//' "$BASE/ck.good" >tmp/report.md
    er check; assert_rc "check 終了コードの欠け rc=1" 1; assert_has "check 終了コード 理由" "$OUT" "終了コード"
    # 知らない skill の節
    sed -e 's/^## implement — /## nosuch — /' "$BASE/ck.good" >tmp/report.md
    er check; assert_rc "check 知らない skill の節 rc=1" 1; assert_has "check 知らない skill 理由" "$OUT" "知らない skill"
    # grill の節は知っている skill として数える（grill の証拠の節。KNOWN にだけ足す）
    sed -e 's/^## implement — /## grill — /' "$BASE/ck.good" >tmp/report.md
    er check; assert_rc "check grill の節 rc=0" 0; assert_not_has "check grill の節は知らない skill でない" "$OUT" "知らない skill"
    # 見出しの日時を読めない
    sed -E 's/^## implement — [^ ]+ — /## implement — きのう — /' "$BASE/ck.good" >tmp/report.md
    er check; assert_rc "check 見出しの日時を読めない rc=1" 1; assert_has "check 日時 理由" "$OUT" "日時を読めない"
    # コマンドの項目が無い（「- コマンド:」だけ残す）
    awk '!/^  - `echo ok`/' "$BASE/ck.good" >tmp/report.md
    er check; assert_rc "check コマンドの項目が無い rc=1" 1; assert_has "check コマンドの項目 理由" "$OUT" "コマンドの項目が無い"
    # 主張に照合度ラベルが無い
    sed -e 's/^  - \[Read\] a.txt がある/  - a.txt がある/' "$BASE/ck.good" >tmp/report.md
    er check; assert_rc "check 主張にラベルが無い rc=1" 1; assert_has "check 主張 理由" "$OUT" "照合度ラベルが無い"
    cp "$BASE/ck.good" tmp/report.md
    er check; assert_rc "check 戻すと rc=0" 0
    # 対象の計画の形・判定の値（plan-lgtm の節）
    printf '# 計画\n' >tmp/plan.md
    rp_section x3 LGTM
    er append --skill plan-lgtm --artifact tmp/plan.md --plan tmp/plan.md --run x3 --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    cp tmp/report.md "$BASE/ck.plan"
    sed -E 's/^(- 対象の計画: `tmp\/plan.md`)\(sha256: [0-9a-f]+\)/\1(sha256: 壊れた)/' "$BASE/ck.plan" >tmp/report.md
    er check; assert_rc "check 対象の計画の形 rc=1" 1; assert_has "check 対象の計画 理由" "$OUT" "対象の計画の形"
    sed -e 's/^- 判定: LGTM$/- 判定: たぶん/' "$BASE/ck.plan" >tmp/report.md
    er check; assert_rc "check 判定の値 rc=1" 1; assert_has "check 判定 理由" "$OUT" "判定の値"
    cp "$BASE/ck.good" tmp/report.md
    # 報告ファイルが無い
    rm tmp/report.md
    er check; assert_rc "check 報告ファイルが無い rc=1" 1

    # 想定外の例外は rc=5（python の既定の rc=1 を「欠け」と取り違えないため）
    new_repo || return
    mkdir -p tmp/report.md
    er check
    assert_rc "想定外の例外 rc=5" 5
    assert_has "想定外の例外 理由の語" "$ERR" "想定外:"

    # ---------------------------------------------------- 段 P（C-7）
    new_repo || return
    ok_append implement
    H="$(git rev-parse HEAD)"
    W="$BASE/w$N"
    git worktree add -q --detach "$W" "$H"
    W="$(cd "$W" && pwd -P)"
    cd "$W" || return
    rng "$R/tmp/report.md"
    er append --file "$R/tmp/report.md" --skill verify --head "$H" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify 検証役の worktree から書ける rc=0" 0
    assert_has "verify 確かめた範囲" "$(cat "$R/tmp/report.md")" "- 確かめた範囲: 節 1〜1"
    # 未追跡のファイルだけなら通る
    echo built >"$W/build.out"
    rng "$R/tmp/report.md"
    er append --file "$R/tmp/report.md" --skill verify --head "$H" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify 未追跡のファイルだけなら通る rc=0" 0
    rm -f "$W/build.out"
    # 追跡しているファイルの変更は拒む
    cp "$R/tmp/report.md" "$BASE/vf.before"
    echo changed >"$W/a.txt"
    rng "$R/tmp/report.md"
    er append --file "$R/tmp/report.md" --skill verify --head "$H" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify 追跡しているファイルの変更 rc=4" 4
    assert_same_file "verify 追跡しているファイルの変更 ファイル不変" "$BASE/vf.before" "$R/tmp/report.md"
    git -C "$W" checkout -q -- a.txt
    # 検証役の HEAD が依頼と違う
    (cd "$W" && echo b >b.txt && git add b.txt && git commit -q -m b)
    rng "$R/tmp/report.md"
    er append --file "$R/tmp/report.md" --skill verify --head "$H" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify 検証役の HEAD が違う rc=4" 4
    cd "$R" || return
    er check --verify
    assert_rc "check --verify PASS・HEAD 一致・範囲不変 rc=0" 0
    cp tmp/report.md "$BASE/vp.good"
    # 範囲の節を書き換える
    awk 'NR==1,/^## verify/{sub(/\[Read\] a.txt がある/,"[Read] 書き換えた")}{print}' "$BASE/vp.good" >tmp/report.md
    er check --verify; assert_rc "check --verify 範囲の節を書き換えた rc=1" 1; assert_has "check --verify 範囲 理由" "$OUT" "確かめた範囲"
    # 確かめた範囲の欄が壊れた
    sed -e 's/^- 確かめた範囲: 節 1〜[0-9]*(/- 確かめた範囲: 節 ぜんぶ(/' "$BASE/vp.good" >tmp/report.md
    er check --verify; assert_rc "check --verify 範囲の欄を読めない rc=1" 1; assert_has "check --verify 範囲の欄 理由" "$OUT" "範囲を読めない"
    # PASS の後に節を足す
    cp "$BASE/vp.good" tmp/report.md
    ok_append review
    er check --verify; assert_rc "check --verify PASS の後に節を足した rc=1" 1; assert_has "check --verify 後の節 理由" "$OUT" "段 P の後"
    # 段 P の後に grill を回しても同じ（grill の節も段 P のやり直しを求める）
    cp "$BASE/vp.good" tmp/report.md
    ok_append grill
    er check --verify; assert_rc "check --verify PASS の後に grill を足した rc=1" 1; assert_has "check --verify 後の grill 理由" "$OUT" "段 P の後に証拠の節が足された（grill）"
    # PASS の後にコミットする（HEAD が変わる）
    cp "$BASE/vp.good" tmp/report.md
    echo c >c.txt; git add c.txt; git commit -q -m c
    er check --verify; assert_rc "check --verify HEAD が変わった rc=1" 1; assert_has "check --verify HEAD 理由" "$OUT" "HEAD"
    # FAIL
    new_repo || return
    ok_append implement
    H="$(git rev-parse HEAD)"
    rng tmp/report.md
    er append --skill verify --head "$H" --range "$RK" --range-hash "$RH" --verdict FAIL --cmd "false" --rc 1 --claim "[Read] x" --unverified なし
    assert_rc "verify FAIL は書ける rc=0" 0
    er check --verify; assert_rc "check --verify FAIL rc=1" 1
    # 段 P の節が無い
    new_repo || return
    ok_append implement
    er check --verify; assert_rc "check --verify 段 P の節が無い rc=1" 1

    # ---------------------------------------------------- ロック（C-8）
    # holder は合図のファイルが置かれるまでロックを持ち続ける（時間に頼ると、遅い起動で偽の Green・負荷で偽の Red になる）。
    # append と rotate の 2 つの待ちの順序には依存しない（順序は OS が決める。正しさはロックが専用のファイルにあることで保つ）
    new_repo || return
    ok_append ask
    cp tmp/report.md "$BASE/lk.before"
    rm -f "$BASE/lk.held" "$BASE/lk.release"
    "$PY" -c '
import fcntl, os, sys, time
f = open(sys.argv[1], "a+")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
for _ in range(100):
    if os.path.exists(sys.argv[3]):
        break
    time.sleep(0.1)
' "$R/tmp/.report.lock" "$BASE/lk.held" "$BASE/lk.release" &
    local holder=$! waited=0
    while [[ ! -e "$BASE/lk.held" && $waited -lt 50 ]]; do sleep 0.1; waited=$((waited + 1)); done
    if [[ -e "$BASE/lk.held" ]]; then pass "ロック holder がロックを取った"; else fail "ロック holder が 5 秒で取れない"; fi
    ("$PY" "$ER" append --skill implement --artifact a.txt --no-cmd --claim "[Read] x" --unverified なし >/dev/null 2>&1) &
    local ap=$!
    ("$PY" "$ER" rotate >/dev/null 2>&1) &
    local rp=$!
    sleep 1
    if kill -0 "$ap" 2>/dev/null; then pass "ロック 持たれている間 append は待っている"; else fail "ロック append が待たずに終わった"; fi
    if kill -0 "$rp" 2>/dev/null; then pass "ロック 持たれている間 rotate も待っている"; else fail "ロック rotate が待たずに終わった"; fi
    assert_same_file "ロック 持たれている間 ファイル不変" "$BASE/lk.before" tmp/report.md
    touch "$BASE/lk.release"
    wait "$holder" "$ap" "$rp"
    # 離した後は両方とも済んでいる（どちらが先でも、節は失われない）
    local all; all="$(cat tmp/report*.md)"
    assert_has "ロック 離した後に append が書いた" "$all" "## implement — "
    assert_has "ロック 離した後も前の節が残る" "$all" "## ask — "
    if [[ "$(ls tmp/report-*.md 2>/dev/null | wc -l | tr -d ' ')" == 1 ]]; then pass "ロック 離した後に rotate が退避した"; else fail "ロック rotate の退避: $(ls tmp)"; fi

    # ---------------------------------------------------- summary の削除・remote（C-9）
    new_repo || return
    ok_append implement
    # PR 本文用の要約（--summary）は消した。オプションが戻ると公開の本文に工程の記録を出す経路が戻る
    er check --summary
    assert_rc "summary 消したオプションは rc=2" 2
    assert_has "summary rc=2 は未知のオプションの拒否" "$ERR" "unrecognized arguments: --summary"
    # grill は append でき、標準の工程（STANDARD）には数えない
    er append --skill grill --artifact a.txt --no-cmd --claim "[Read] 試作 2 本を回した（tmp/proto/x-a-1.sh、rc=0）" --unverified なし
    assert_rc "append grill rc=0" 0
    er check
    assert_rc "check grill の節があっても rc=0" 0
    # remote
    new_repo || return
    ok_append implement
    git init -q --bare "$BASE/origin$N.git"
    git remote add origin "$BASE/origin$N.git"
    er check --remote
    assert_rc "remote リモートにブランチが無い rc=1" 1
    git push -q origin feat/x 2>/dev/null
    er check --remote
    assert_rc "remote 一致 rc=0" 0
    echo d >d.txt; git add d.txt; git commit -q -m d
    er check --remote
    assert_rc "remote push していないコミット rc=1" 1
    assert_has "remote ずれの理由" "$OUT" "リモート"
    git remote set-url origin "$BASE/no-such.git"
    er check --remote
    assert_rc "remote ls-remote の失敗 rc=4" 4
}

# ============================================================ --until（次の指示書の印で範囲を閉じる）

# 節 1〜K に tmp/plan.md の plan-lgtm（LGTM）、その後ろに PR の後の fix の中の tmp/fix-plan.md の plan-lgtm（LGTM）。
# gate のかけ直しが後ろの節を拾って「対象の計画が tmp/fix-plan.md」で落ちた形（review-critical-repro の報告ファイル）
run_until() {
    new_repo || return
    printf 'plan\n' >tmp/plan.md
    ok_append design
    rng tmp/report.md
    local K1="$RK" H1="$RH"
    pl_section LGTM
    ok_append implement
    rng tmp/report.md
    local K="$RK" H="$RH"
    printf 'fix\n' >tmp/fix-plan.md
    # 範囲の後ろの節だけが持つ成果物（b.txt）。形の検査が範囲の後ろにも当たるかを、これだけを消して確かめる
    echo b >b.txt; git add b.txt; git commit -q -m b
    er append --skill review --artifact b.txt --cmd "echo ok" --rc 0 --claim "[Read] b.txt がある（b.txt:L1）" --unverified なし
    pl_section LGTM tmp/fix-plan.md
    er check --require design,plan-lgtm,implement --since 0 --require-lgtm plan-lgtm=tmp/plan.md
    assert_rc "until なしは後ろの別の計画の節を拾う rc=1" 1
    assert_has "until なし 理由" "$OUT" "plan-lgtm の対象の計画が tmp/fix-plan.md（tmp/plan.md のはず）"
    er check --require design,plan-lgtm,implement --since 0 --until "$K:$H" --require-lgtm plan-lgtm=tmp/plan.md
    assert_rc "regression until で閉じると後ろの別の計画の節を数えない rc=0" 0
    # 工程の有無も閉じた範囲で数える（review は範囲の後ろにだけある）
    er check --require review --since 0 --until "$K:$H"
    assert_rc "until 範囲の後ろにだけある工程は数えない rc=1" 1
    assert_has "until 範囲の後ろにだけある工程 理由" "$OUT" "工程 review の節が無い"
    # 合わない候補は捨てる（終わり無し＝今と同じ判定）
    local BADH; BADH="$(printf '%064d' 0)"
    er check --require design,plan-lgtm,implement --since 0 --until "$K:$BADH" --require-lgtm plan-lgtm=tmp/plan.md
    assert_rc "until hash の合わない候補は捨てる rc=1" 1
    assert_has "until hash の合わない候補 理由" "$OUT" "tmp/fix-plan.md（tmp/plan.md のはず）"
    er check --require design,plan-lgtm,implement --since 0 --until "99:$H" --require-lgtm plan-lgtm=tmp/plan.md
    assert_rc "until 節の数より大きい候補は捨てる rc=1" 1
    er check --require design --since "$K" --since-hash "$H" --until "$K:$H"
    assert_rc "until since 以下の候補は捨てる（範囲を空にしない）rc=1" 1
    assert_has "until since 以下の候補 理由" "$OUT" "工程 design の節が無い"
    er check --require review --since "$K" --since-hash "$H" --until "$K:$H"
    assert_rc "until since と同じ候補は捨てて後ろを数える rc=0" 0
    # 候補が複数: 合わない小さい候補と合う大きい候補は、合う方で閉じる
    rng tmp/report.md
    local K2="$RK" H2="$RH"
    er check --require design,plan-lgtm,implement --since 0 --until "1:$BADH" --until "$K:$H" --require-lgtm plan-lgtm=tmp/plan.md
    assert_rc "until 合わない小さい候補と合う大きい候補 rc=0" 0
    # 合う候補 2 つは小さい方で閉じる（review は小さい方と大きい方の間にだけある）
    er check --require review --since 0 --until "$K2:$H2" --until "$K:$H"
    assert_rc "until 合う候補 2 つは小さい方で閉じる rc=1" 1
    assert_has "until 合う候補 2 つ 理由" "$OUT" "工程 review の節が無い"
    er check --require review --since 0 --until "$K2:$H2"
    assert_rc "until 大きい候補だけなら間の工程を数える rc=0" 0
    # Decision 2: 範囲の後ろの同じ計画の要修正は、閉じても承認の判定に数える
    pl_section 要修正
    er check --require plan-lgtm --since 0 --until "$K:$H" --require-lgtm plan-lgtm=tmp/plan.md
    assert_rc "until 範囲の後ろの同じ計画の要修正は数える rc=1" 1
    assert_has "until 範囲の後ろの同じ計画の要修正 理由" "$OUT" "plan-lgtm の判定が LGTM でない（要修正）"
    pl_section LGTM
    er check --require plan-lgtm --since 0 --until "$K:$H" --require-lgtm plan-lgtm=tmp/plan.md
    assert_rc "until 範囲の後ろの同じ計画の LGTM が最後なら rc=0" 0
    # 後ろの同じ計画の節は承認の判定にだけ数え、工程の有無には数えない
    er check --require plan-lgtm --since 0 --until "$K1:$H1" --require-lgtm plan-lgtm=tmp/plan.md
    assert_rc "until 範囲の中に節が無い工程は後ろの同じ計画の節で埋めない rc=1" 1
    assert_has "until 範囲の中に節が無い工程 理由" "$OUT" "工程 plan-lgtm の節が無い"
    # 形の検査は閉じても全節に当てる（範囲の後ろの節だけが持つ成果物が消えた）
    git rm -q b.txt
    er check --since 0 --until "$K:$H"
    assert_rc "until 閉じても形の検査は範囲の後ろの節にも当てる rc=1" 1
    assert_has "until 形の検査 理由" "$OUT" "成果物 b.txt が無い"
    git checkout -q HEAD -- b.txt
    # 形の不正は rc=2
    local v
    for v in "$K" "x:$H" "$K:abc" ":$H" "$K:"; do
        er check --since 0 --until "$v"
        assert_rc "until 形の不正（${v}）rc=2" 2
        assert_has "until 形の不正（${v}）理由" "$ERR" "--until"
    done
    er check --until "$K:$H"
    assert_rc "until は --since と一緒に渡す rc=2" 2
    assert_has "until --since なし 理由" "$ERR" "--until は --since と一緒に渡す"
}

# ============================================================ 修正（PR #60 のレビュー）

# vp_pass: implement の節（echo ok）を書き、今の HEAD で段 P の PASS を足す（cwd の repo）
vp_pass() {
    ok_append implement
    local hd; hd="$(git rev-parse HEAD)"
    rng tmp/report.md
    er append --skill verify --head "$hd" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
}

# rv_append: 今の HEAD を --head に渡した review の節（PR の後の巡の最初の review）
rv_append() {
    er append --skill review --artifact a.txt --head "$(git rev-parse HEAD)" --cmd "echo ok" --rc 0 --claim "[Read] a.txt がある（a.txt:L1）" --unverified なし
}

# check --verify-pr: PR の後の工程の前提（段 P の PASS が今の HEAD に届いているか）
run_verify_pr() {
    # review の --head: 節に HEAD を書く。今の HEAD と違えば書かない。省いたら今までどおり書ける（install の前の review）
    new_repo || return
    rv_append; assert_rc "review --head rc=0" 0
    assert_has "review --head 節に HEAD" "$(cat tmp/report.md)" "- HEAD: $(git rev-parse HEAD)"
    cp tmp/report.md "$BASE/rvh.before"
    local old; old="$(git rev-parse HEAD)"
    echo r >r.txt; git add r.txt; git commit -q -m r
    er append --skill review --artifact a.txt --head "$old" --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "review --head 今の HEAD と違う rc=4" 4; assert_has "review --head 違う 理由" "$ERR" "レビューした版"
    assert_same_file "review --head 違う ファイル不変" "$BASE/rvh.before" tmp/report.md
    ok_append review; assert_rc "review --head を省く rc=0" 0
    # (a) 段 P の節が無い。(h) --verify-pr を付けなければ今までどおり通る
    new_repo || return
    ok_append implement
    er check --verify-pr; assert_rc "verify-pr (a) 段 P の節が無い rc=1" 1; assert_has "verify-pr (a) 理由" "$OUT" "段 P の節（verify）が無い"
    er check; assert_rc "verify-pr (h) 付けない check は通る rc=0" 0
    # (b) FAIL
    new_repo || return
    ok_append implement
    rng tmp/report.md
    er append --skill verify --head "$(git rev-parse HEAD)" --range "$RK" --range-hash "$RH" --verdict FAIL --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
    er check --verify-pr; assert_rc "verify-pr (b) FAIL rc=1" 1; assert_has "verify-pr (b) 理由" "$OUT" "PASS でない"
    # (c) PASS・HEAD 同じ・後の節なし（1 巡目の PR の後）
    new_repo || return
    vp_pass
    er check --verify-pr; assert_rc "verify-pr (c) PASS・HEAD 同じ rc=0" 0
    cp tmp/report.md "$BASE/vpr.good"
    # (g) 範囲の節を書き換える
    awk 'NR==1,/^## verify/{sub(/\[Read\] a.txt がある/,"[Read] 書き換えた")}{print}' "$BASE/vpr.good" >tmp/report.md
    er check --verify-pr; assert_rc "verify-pr (g) 範囲の節を書き換えた rc=1" 1; assert_has "verify-pr (g) 理由" "$OUT" "確かめた範囲"
    cp "$BASE/vpr.good" tmp/report.md
    # (d) PASS の後にコミット・後の節なし（段 P の後に直して PR にした）
    echo d >d.txt; git add d.txt; git commit -q -m d
    er check --verify-pr; assert_rc "verify-pr (d) 段 P の後のコミット・後の節なし rc=1" 1; assert_has "verify-pr (d) 理由" "$OUT" "段 P の後に変更がある"
    # (e) PASS(A) → review(HEAD=A) → コミット（2 巡目の PR の後）
    new_repo || return
    vp_pass
    rv_append
    echo e >e.txt; git add e.txt; git commit -q -m e
    er check --verify-pr; assert_rc "verify-pr (e) review の後のコミット rc=0" 0
    # (l) PASS(A) → コミット B → review(HEAD=B)（段 P の後・PR の後の review の前にコミット）
    new_repo || return
    vp_pass
    echo l >l.txt; git add l.txt; git commit -q -m l
    rv_append
    er check --verify-pr; assert_rc "verify-pr (l) review の HEAD が段 P と違う rc=1" 1
    assert_has "verify-pr (l) 理由" "$OUT" "段 P の HEAD"
    assert_has "verify-pr (l) 回す工程" "$OUT" "段 P を今の HEAD でやり直す"
    # (m) PASS(A) → HEAD の無い review（HEAD を記録する前の review）
    new_repo || return
    vp_pass
    ok_append review
    er check --verify-pr; assert_rc "verify-pr (m) review に HEAD が無い rc=1" 1
    assert_has "verify-pr (m) 理由" "$OUT" "HEAD が無い"
    assert_has "verify-pr (m) 回す工程" "$OUT" "段 P を今の HEAD でやり直す"
    # (f) 段 P の HEAD が今の HEAD の祖先でない（段 P の後に履歴を書き換えた）
    new_repo || return
    echo f1 >f.txt; git add f.txt; git commit -q -m f1
    vp_pass
    rv_append
    git reset -q --hard HEAD~1; echo f2 >f.txt; git add f.txt; git commit -q -m f2
    er check --verify-pr; assert_rc "verify-pr (f) 祖先でない rc=1" 1; assert_has "verify-pr (f) 理由" "$OUT" "祖先でない"
    # (i) PASS → implement → review（段 P の後に PR の前の工程を挟んだ）
    new_repo || return
    vp_pass
    ok_append implement
    ok_append review
    er check --verify-pr; assert_rc "verify-pr (i) 段 P の直後が implement rc=1" 1; assert_has "verify-pr (i) 理由" "$OUT" "PR の前の工程の節（implement）"
    # (j) 範囲を取る → implement を足す → PASS（範囲と段 P の間の節）
    new_repo || return
    ok_append implement
    rng tmp/report.md
    local k="$RK" h="$RH"
    ok_append implement
    er append --skill verify --head "$(git rev-parse HEAD)" --range "$k" --range-hash "$h" --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify-pr (j) 範囲の後の節があっても verify は書ける rc=0" 0
    er check --verify-pr; assert_rc "verify-pr (j) 範囲と段 P の間の節 rc=1" 1; assert_has "verify-pr (j) 理由" "$OUT" "段 P の前に証拠の節が足された"
    # (k) implement のコマンドを 1 つ回していない
    new_repo || return
    er append --skill implement --artifact a.txt --cmd "echo ok" --rc 0 --cmd "bash u.sh" --rc 0 --claim "[Read] x" --unverified なし
    rng tmp/report.md
    er append --skill verify --head "$(git rev-parse HEAD)" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
    er check --verify-pr; assert_rc "verify-pr (k) 回していないコマンド rc=1" 1; assert_has "verify-pr (k) 理由" "$OUT" "bash u.sh"
}

run_fix() {
    local h1 h2 line T O

    # ---------------------------------------------------- 計画の承認と review-plan の節（ステップ 1）
    new_repo || return
    printf '# 計画 A\n' >tmp/plan.md
    rp_section r1 LGTM
    printf '# 計画 B\n' >tmp/plan.md
    cp tmp/report.md "$BASE/f1.before"
    er append --skill plan-lgtm --artifact tmp/plan.md --plan tmp/plan.md --run r1 --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "plan-lgtm 判定の後に計画が変わった rc=4" 4
    assert_has "plan-lgtm 判定の後に計画が変わった 理由の語" "$ERR" "一致しない"
    assert_same_file "plan-lgtm 判定の後に計画が変わった ファイル不変" "$BASE/f1.before" tmp/report.md
    printf '# 計画 A\n' >tmp/plan.md
    er append --skill plan-lgtm --artifact tmp/plan.md --plan tmp/plan.md --run r1 --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "plan-lgtm 計画が review-plan のときのまま rc=0" 0
    er append --skill plan-lgtm --artifact tmp/plan.md --plan tmp/plan.md --run r9 --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "plan-lgtm --run の review-plan の節が無い rc=4" 4
    er append --skill plan-lgtm --artifact tmp/plan.md --plan tmp/plan.md --run r1 --verdict 要修正 --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "plan-lgtm 判定が review-plan の節と違う rc=4" 4
    # verdict --plan-hash: 控えた hash と今の計画が違えば判定を返さない
    h1="$("$PY" "$ER" hash --plan tmp/plan.md)"
    er verdict --skill plan-lgtm --plan tmp/plan.md --plan-hash "$h1"
    assert_rc "verdict --plan-hash 一致 rc=0" 0
    printf '# 計画 B\n' >tmp/plan.md
    er verdict --skill plan-lgtm --plan tmp/plan.md --plan-hash "$h1"
    assert_rc "verdict --plan-hash 控えの後に計画が変わった rc=1" 1
    assert_has "verdict --plan-hash 理由の語" "$ERR" "控えた hash"
    printf '# 計画 A\n' >tmp/plan.md
    # fix-lgtm-implement の束ねの節
    er append --skill fix-lgtm-implement --artifact tmp/plan.md --plan tmp/plan.md --plan-hash "$h1" --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "fix-lgtm-implement plan-lgtm の節と一致 rc=0" 0
    er append --skill fix-lgtm-implement --artifact tmp/plan.md --plan tmp/plan.md --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "fix-lgtm-implement --plan-hash が無い rc=2" 2
    assert_has "fix-lgtm-implement --plan-hash が無い 理由の語" "$ERR" "--plan-hash"
    printf '# 計画 C\n' >tmp/plan.md
    er append --skill fix-lgtm-implement --artifact tmp/plan.md --plan tmp/plan.md --plan-hash "$h1" --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    # implement は計画のチェックボックスを書き換えるので、実装の後に計画が変わっていても、控えた hash が承認されていれば書ける
    assert_rc "fix-lgtm-implement 実装が計画を書き換えても、控えた hash が承認済みなら rc=0" 0
    assert_has "fix-lgtm-implement 節には承認された hash を書く" "$(tail -12 tmp/report.md)" "(sha256: $h1)"
    h2="$("$PY" "$ER" hash --plan tmp/plan.md)"
    er append --skill fix-lgtm-implement --artifact tmp/plan.md --plan tmp/plan.md --plan-hash "$h2" --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "fix-lgtm-implement 控えた hash の plan-lgtm の節が無い（承認されていない計画）rc=4" 4
    assert_has "fix-lgtm-implement 承認されていない計画 理由の語" "$ERR" "承認されていない"

    # ---------------------------------------------------- 段 P の範囲と期待の終了コード（ステップ 2）
    new_repo || return
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 0 --cmd "rg x" --rc 1 --claim "[Read] x" --unverified なし
    line="$("$PY" "$ER" range)"
    if [[ "$line" =~ ^1\ [0-9a-f]{64}$ ]]; then pass "range は「k hash」"; else fail "range: $line"; fi
    rng tmp/report.md
    local K1="$RK" H1="$RH" HD; HD="$(git rev-parse HEAD)"
    # 検証役が読んだ後に節が足される
    ok_append review
    er append --skill verify --head "$HD" --range "$K1" --range-hash "$H1" --verdict PASS --cmd "bash t.sh" --rc 0 --cmd "rg x" --rc 1 --claim "[Read] x" --unverified なし
    assert_rc "verify 読んだ後に節が足されても、読んだ範囲で書ける rc=0" 0
    assert_has "verify 範囲は読んだ時点の節の数" "$(cat tmp/report.md)" "- 確かめた範囲: 節 1〜1"
    er check --verify
    assert_rc "check --verify 範囲の後の節で止まる rc=1" 1
    assert_has "check --verify 範囲の後の節 理由" "$OUT" "段 P の後"
    er append --skill verify --head "$HD" --range 9 --range-hash "$H1" --verdict PASS --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify --range が節の数より大きい rc=2" 2
    assert_has "verify --range が節の数より大きい 理由の語" "$ERR" "大きい"
    # 同じ節の数で中身の違う報告ファイルに差し替える
    er rotate
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 0 --claim "[Read] 差し替えた" --unverified なし
    cp tmp/report.md "$BASE/f2.before"
    er append --skill verify --head "$HD" --range "$K1" --range-hash "$H1" --verdict PASS --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify 同じ節の数への差し替え rc=4" 4
    assert_has "verify 差し替え 理由の語" "$ERR" "中身が変わった"
    assert_same_file "verify 差し替え ファイル不変" "$BASE/f2.before" tmp/report.md
    # 期待の終了コード: 範囲に rc=1 と記録されたコマンドは rc=1 で PASS
    new_repo || return
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 0 --cmd "rg x" --rc 1 --claim "[Read] x" --unverified なし
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 --cmd "rg x" --rc 1 --claim "[Read] x" --unverified なし
    assert_rc "verify 記録どおりの rc=1 で PASS rc=0" 0
    er check --verify
    assert_rc "check --verify implement のコマンドをすべて回した rc=0" 0
    # implement のコマンドを 1 つ回していない
    new_repo || return
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 0 --cmd "bash u.sh" --rc 0 --claim "[Read] x" --unverified なし
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    er check --verify
    assert_rc "check --verify implement のコマンドを回していない rc=1" 1
    assert_has "check --verify 回していないコマンド 理由" "$OUT" "bash u.sh"
    # 同じコマンドが 2 回（1 → 0）なら、最後の記録（0）が期待値
    new_repo || return
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 1 --claim "[Read] x" --unverified なし
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 1 --claim "[Read] x" --unverified なし
    assert_rc "verify 同じコマンドは最後の記録が期待値（1 では PASS できない）rc=2" 2
    assert_has "verify 最後の記録 理由の語" "$ERR" "期待 0"
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify 最後の記録どおりの 0 で PASS rc=0" 0
    # 前の段 P の FAIL（環境の不足で rc=1）は次の段 P の期待にならない。期待は implement 系の記録だけ
    new_repo || return
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict FAIL --cmd "bash t.sh" --rc 1 --claim "[Read] 検証用の DB に表が無い" --unverified なし
    assert_rc "verify 環境の不足の FAIL を書ける rc=0" 0
    rng tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify 前の段 P の FAIL は期待にならず、implement の記録どおりの 0 で PASS rc=0" 0
    er check --verify
    assert_rc "check --verify 前の FAIL の後の PASS rc=0" 0
    # regression: append の照合を通っていない誤った PASS（旧版の CLI・手書き）もゲートで止める。
    # 新版の append は誤った PASS を拒むので、FAIL の節を書いてから判定だけを PASS に書き換えて旧版の出力を模す
    # （verify の節は確かめた範囲の外なので range-hash は変わらない。「書き換わった」で止まっていないことも見る）
    local gp gcase gcmd gcmds greview
    for gcase in \
        "implement 系の記録と違う rc|bash t.sh|--cmd bash_t.sh --rc 1" \
        "記録の無いコマンドの rc≠0|rg x|--cmd bash_t.sh --rc 0 --cmd rg_x --rc 1" \
        "review の記録だけの rc は期待にならない|rg x|--cmd bash_t.sh --rc 0 --cmd rg_x --rc 1|review"; do
        IFS='|' read -r gp gcmd gcmds greview <<<"$gcase"
        new_repo || return
        er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
        [[ -n "$greview" ]] && er append --skill review --artifact a.txt --cmd "rg x" --rc 1 --claim "[Read] x" --unverified なし
        HD="$(git rev-parse HEAD)"; rng tmp/report.md
        local -a gargv=(); read -r -a gargv <<<"$gcmds"
        local gj; for gj in "${!gargv[@]}"; do gargv[$gj]="${gargv[$gj]//_/ }"; done
        er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict FAIL "${gargv[@]}" --claim "[Read] x" --unverified なし
        sed -e 's/^- 判定: FAIL$/- 判定: PASS/' tmp/report.md >"$BASE/gp.tmp" && cp "$BASE/gp.tmp" tmp/report.md
        assert_has "ゲート ${gp} 判定を PASS に書き換えた" "$(cat tmp/report.md)" "- 判定: PASS"
        local gate
        for gate in --verify --verify-pr; do
            er check "$gate"
            assert_rc "ゲート ${gp} check ${gate} rc=1" 1
            assert_has "ゲート ${gp} check ${gate} 理由の語" "$OUT" "終了コードが期待と違う"
            assert_has "ゲート ${gp} check ${gate} コマンド" "$OUT" "${gcmd}:"
            assert_not_has "ゲート ${gp} check ${gate} 範囲は崩れていない" "$OUT" "書き換わった"
        done
    done
    # 陰性の対照: implement の記録が rc=1 のコマンドを rc=1 で回した PASS は両ゲートを通る
    new_repo || return
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 1 --claim "[Read] x" --unverified なし
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 1 --claim "[Read] x" --unverified なし
    assert_rc "ゲート 期待どおりの rc=1 の PASS を書ける rc=0" 0
    er check --verify
    assert_rc "ゲート 期待どおりの rc=1 の PASS check --verify rc=0" 0
    er check --verify-pr
    assert_rc "ゲート 期待どおりの rc=1 の PASS check --verify-pr rc=0" 0
    # ask・design・review の記録も期待にしない（段 P が回す集合と同じ implement 系だけ）
    new_repo || return
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    er append --skill review --artifact a.txt --cmd "rg x" --rc 1 --claim "[Read] x" --unverified なし
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    cp tmp/report.md "$BASE/a2.before"
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 --cmd "rg x" --rc 1 --claim "[Read] x" --unverified なし
    assert_rc "verify review の記録（rc=1）は期待にならない rc=2" 2
    assert_has "verify review の記録は期待にならない 理由の語" "$ERR" "期待 0 と違う（rg x）"
    assert_same_file "verify review の記録は期待にならない ファイル不変" "$BASE/a2.before" tmp/report.md
    # fix-lgtm-implement の記録は期待になる（implement の後に直した記録が最後の記録）
    new_repo || return
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    printf '# 計画\n' >tmp/plan.md
    pl_section LGTM
    local fh; fh="$("$PY" "$ER" hash --plan tmp/plan.md)"
    er append --skill fix-lgtm-implement --artifact tmp/plan.md --plan tmp/plan.md --plan-hash "$fh" --verdict LGTM --cmd "bash t.sh" --rc 1 --claim "[Read] x" --unverified なし
    assert_rc "verify fix-lgtm-implement の節を書ける rc=0" 0
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify fix-lgtm-implement の最後の記録（1）と違う 0 では PASS できない rc=2" 2
    assert_has "verify fix-lgtm-implement の記録が期待 理由の語" "$ERR" "期待 1"
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 1 --claim "[Read] x" --unverified なし
    assert_rc "verify fix-lgtm-implement の最後の記録どおりの 1 で PASS rc=0" 0
    er check --verify
    assert_rc "check --verify fix-lgtm-implement の記録どおりの PASS rc=0" 0

    # ---------------------------------------------------- 未展開のプレースホルダ（R-14 B）
    new_repo || return
    ok_append implement
    cp tmp/report.md "$BASE/ph.before"
    local ph
    # 未展開: 空白なしの日本語 1 語・出力先の無い空白入り・空白なしで後ろに語が続くもの（リダイレクトの形の受理と 1 条件ずつ対にする）
    for ph in "pnpm vitest run <変更 54 ファイル>" "rg x <…>" "rg x <...>" "pnpm test <パス>" "pnpm test < パス >" "rg x <パス> file" "cmd <資料>out"; do
        er append --skill implement --artifact a.txt --cmd "$ph" --rc 0 --claim "[Read] x" --unverified なし
        assert_rc "プレースホルダ ${ph} rc=2" 2
        assert_has "プレースホルダ ${ph} 理由の語" "$ERR" "未展開のプレースホルダ"
        assert_same_file "プレースホルダ ${ph} ファイル不変" "$BASE/ph.before" tmp/report.md
    done
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "echo ok" --rc 0 --delegated "pnpm run typecheck <…>" --claim "[Read] x" --unverified なし
    assert_rc "プレースホルダ --delegated rc=2" 2
    assert_has "プレースホルダ --delegated 理由の語" "$ERR" "未展開のプレースホルダ"
    assert_same_file "プレースホルダ --delegated ファイル不変" "$BASE/ph.before" tmp/report.md
    # 展開済みの正当な書き方は通す（リダイレクト・プロセス置換・引用の中の検索の文字列）
    er append --skill implement --artifact a.txt --cmd "bash t.sh 2>&1" --rc 0 --cmd "diff <(ls a) <(ls b)" --rc 0 \
        --cmd "rg 'Array<string>'" --rc 0 --cmd "rg -n '<!-- BEGIN gamonges-prompt: skills 共通規約 -->' x" --rc 0 \
        --cmd 'rg -n "<!-- 日本語 -->" x' --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "プレースホルダ 展開済みの書き方は通す rc=0" 0
    T="$(cat tmp/report.md)"
    assert_has "プレースホルダ 2>&1 をそのまま書く" "$T" '`bash t.sh 2>&1` → 終了コード 0'
    assert_has "プレースホルダ プロセス置換をそのまま書く" "$T" '`diff <(ls a) <(ls b)` → 終了コード 0'
    assert_has "プレースホルダ 引用の中の日本語をそのまま書く" "$T" "\`rg -n '<!-- BEGIN gamonges-prompt: skills 共通規約 -->' x\` → 終了コード 0"
    # regression: 別々のリダイレクトの間の日本語を未展開と誤認しない（空白で区切られ、> の後に出力先がある・演算子をまたぐ）
    local rd
    for rd in "sort < 資料.txt > out.txt" "sort <資料.txt >out.txt" "sort < AGENTS.md | rg 日本語 > /dev/null"; do
        er append --skill implement --artifact a.txt --cmd "$rd" --rc 0 --claim "[Read] x" --unverified なし
        assert_rc "プレースホルダ リダイレクト ${rd} は通す rc=0" 0
        assert_has "プレースホルダ リダイレクト ${rd} をそのまま書く" "$(cat tmp/report.md)" "\`${rd}\` → 終了コード 0"
    done

    # ---------------------------------------------------- 環境の失敗の欄（R-14 C）
    new_repo || return
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 0 --cmd "bash u.sh" --rc 0 --claim "[Read] x" --unverified なし
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    cp tmp/report.md "$BASE/ef.before"
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 1 --env-failure "bash t.sh" --claim "[Read] x" --unverified なし
    assert_rc "環境の失敗 implement で rc=2" 2
    assert_has "環境の失敗 implement 理由の語" "$ERR" "--env-failure は verify の節だけ"
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 --cmd "bash u.sh" --rc 0 --env-failure "bash t.sh" --claim "[Read] x" --unverified なし
    assert_rc "環境の失敗 PASS と併用 rc=2" 2
    assert_has "環境の失敗 PASS と併用 理由の語" "$ERR" "--env-failure は FAIL の節だけ"
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict FAIL --cmd "bash u.sh" --rc 1 --env-failure "bash t.sh" --claim "[Read] x" --unverified なし
    assert_rc "環境の失敗 --cmd に無い rc=2" 2
    assert_has "環境の失敗 --cmd に無い 理由の語" "$ERR" "--env-failure が --cmd に無い"
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict FAIL --cmd "bash t.sh" --rc 0 --cmd "bash u.sh" --rc 1 --env-failure "bash t.sh" --claim "[Read] x" --unverified なし
    assert_rc "環境の失敗 実測が期待どおりのコマンド rc=2" 2
    assert_has "環境の失敗 実測が期待どおり 理由の語" "$ERR" "期待と違う終了コードのコマンドだけ"
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict FAIL --cmd "bash u.sh" --rc 1 --env-failure " " --claim "[Read] x" --unverified なし
    assert_rc "環境の失敗 空の値 rc=2" 2
    assert_has "環境の失敗 空の値 理由の語" "$ERR" "--env-failure が空"
    assert_same_file "環境の失敗 拒否はファイル不変" "$BASE/ef.before" tmp/report.md
    # 成功と失敗が混ざった FAIL: 落ちたコマンドだけを書ける。同じ値を 2 回渡しても項目は 1 つ
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict FAIL --cmd "bash t.sh" --rc 0 --cmd "bash u.sh" --rc 1 \
        --env-failure "bash u.sh" --env-failure "bash u.sh" --claim "[Read] 検証用の DB に表が無い" --unverified なし
    assert_rc "環境の失敗 FAIL で落ちたコマンド rc=0" 0
    T="$(sed -n '/^## verify/,$p' tmp/report.md)"
    assert_has "環境の失敗 欄が出る" "$T" "- 環境の失敗:"
    assert_has "環境の失敗 落ちたコマンドの項目" "$T" '  - `bash u.sh`'
    if [[ "$(grep -c '^  - `bash u.sh`$' <<<"$T")" == 1 ]]; then pass "環境の失敗 重複は 1 つ"; else fail "環境の失敗 項目の数: $(grep -c '^  - `bash u.sh`$' <<<"$T")"; fi
    assert_not_has "環境の失敗 成功したコマンドは入らない" "$T" '  - `bash t.sh`'$'\n'
    # 同じコマンドを 2 回回し、1 回だけ期待と違った（環境の不足で 1 回落ちた）なら書ける
    rng tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict FAIL --cmd "bash t.sh" --rc 0 --cmd "bash t.sh" --rc 1 \
        --env-failure "bash t.sh" --claim "[Read] 2 回目だけ落ちた" --unverified なし
    assert_rc "環境の失敗 同じコマンドの 1 回だけ期待と違う rc=0" 0
    er check
    assert_rc "環境の失敗 欄つきの節で check rc=0" 0

    # ---------------------------------------------------- 節 0 個の --verify（ステップ 4）
    new_repo || return
    printf -- '---\ntype: Evidence Report\ntitle: x\ndescription: x\nstatus: stable\nbranch: feat/x\n---\n# 証拠の報告: x\n' >tmp/report.md
    er check --verify
    assert_rc "check --verify 節が 0 個 rc=1" 1
    assert_has "check --verify 節が 0 個 理由" "$OUT" "段 P の節"
    rm tmp/report.md
    er check --verify
    assert_rc "check --verify 報告ファイルが無い rc=1" 1
    assert_has "check --verify 報告ファイルが無いときは 1 件" "$ERR" "欠け: 1 件"

    # ---------------------------------------------------- 入力の硬さ（ステップ 6）
    new_repo || return
    ok_append ask
    cp tmp/report.md "$BASE/f6.before"
    local -a bad6=(
        '--skill ask --artifact a`b.txt --no-cmd --claim [Read]_x|バッククォート'
        '--skill ask --artifact a.txt --cmd _ --rc 0 --claim [Read]_x|--cmd が空'
        '--skill ask --artifact a.txt --no-cmd --claim [Read]|ラベルだけ'
        '--skill ask --artifact a.txt --no-cmd --claim [Read]_x --unverified _|--unverified が空'
    )
    local item args word
    for item in "${bad6[@]}"; do
        args="${item%|*}"; word="${item##*|}"
        local -a argv=(); read -r -a argv <<<"$args"
        local j; for j in "${!argv[@]}"; do argv[$j]="${argv[$j]//_/ }"; done
        er append "${argv[@]}"
        assert_rc "入力 ${word} rc=2" 2
        assert_has "入力 ${word} 理由の語" "$ERR" "$word"
        assert_same_file "入力 ${word} ファイル不変" "$BASE/f6.before" tmp/report.md
    done
    er append --skill ask --artifact "$(printf 'a\nb')" --no-cmd --claim "[Read] x"
    assert_rc "入力 パスの改行 rc=2" 2
    assert_has "入力 パスの改行 理由の語" "$ERR" "改行"
    printf '# 計画\n' >tmp/plan.md
    er append --skill plan-lgtm --artifact tmp/plan.md --plan tmp/plan.md --verdict LGTM --no-cmd --claim "[Read] x"
    assert_rc "入力 plan-lgtm に --run が無い rc=2" 2
    assert_has "入力 plan-lgtm に --run が無い 理由の語" "$ERR" "--run"
    HD="$(git rev-parse HEAD)"
    er append --skill verify --head "$HD" --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x"
    assert_rc "入力 verify に --range が無い rc=2" 2
    assert_has "入力 verify に --range が無い 理由の語" "$ERR" "--range"
    er append --skill verify --head "$HD" --range 1 --range-hash abc --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x"
    assert_rc "入力 verify の --range-hash が 64 桁でない rc=2" 2
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --artifact a.txt --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x"
    assert_rc "入力 verify に --artifact rc=2" 2
    assert_has "入力 verify に --artifact 理由" "$ERR" "持たない"
    er append --skill ask --artifact a.txt --range 1 --no-cmd --claim "[Read] x"
    assert_rc "入力 verify 以外に --range rc=2" 2
    # --after の Z
    printf '# 計画\n' >tmp/plan.md
    rp_section z1 LGTM
    er append --skill plan-lgtm --artifact tmp/plan.md --plan tmp/plan.md --run z1 --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    er verdict --skill plan-lgtm --plan tmp/plan.md --after "2000-01-01T00:00:00Z"
    assert_rc "verdict --after の Z を受ける rc=0" 0
    # --run の空白
    er verdict --skill review-plan --plan tmp/plan.md --run " z1 "
    assert_rc "verdict --run の前後の空白を同じに扱う rc=0" 0
    # 判定の欄が空の節は候補にしない
    sed -e 's/^- 判定: LGTM$/- 判定: /' tmp/report.md >"$BASE/f6.tmp" && cp "$BASE/f6.tmp" tmp/report.md
    er verdict --skill plan-lgtm --plan tmp/plan.md
    assert_rc "verdict 判定の欄が空の節を拾わない rc=1" 1
    # yaml_value は knowledge.py と同じ判定
    O="$("$PY" - "$ER" "$KN" <<'PYEOF'
import importlib.util, sys
def load(p, n):
    s = importlib.util.spec_from_file_location(n, p); m = importlib.util.module_from_spec(s); s.loader.exec_module(m); return m
er = load(sys.argv[1], "er"); kn = load(sys.argv[2], "kn")
cases = ["進捗:", "a: b", "a #b", "-x", " x", "x ", "", "普通", "feat/x", "'q", "100%"]
bad = [c for c in cases if (er.yaml_value(c) != c) != bool(kn.NEEDS_QUOTE.search(c))]
print("ok" if not bad else "bad " + repr(bad))
PYEOF
)"
    assert_has "yaml_value の引用は knowledge.py の NEEDS_QUOTE と同じ" "$O" "ok"
    new_repo || return
    vc_ok
    er append --skill ask --title "進捗:" --artifact a.txt --artifact "$VC_OK" --value-contract "$VC_OK" --no-cmd --claim "[Read] x" --unverified なし
    assert_has "title の末尾の : は引用する" "$(cat tmp/report.md)" "title: '進捗:'"
    # BOM 付きの報告ファイル
    { printf '\xef\xbb\xbf'; cat tmp/report.md; } >"$BASE/f6.bom" && cp "$BASE/f6.bom" tmp/report.md
    er check
    assert_rc "BOM 付きの報告ファイルを読める rc=0" 0
    # --remote: ls-remote が眠っても append は待たない・時間切れは rc=4
    new_repo || return
    ok_append implement
    git init -q --bare "$BASE/origin-f$N.git"; git remote add origin "$BASE/origin-f$N.git"
    mkdir -p "$BASE/fakegit$N"
    local realgit; realgit="$(command -v git)"
    printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = ls-remote ] && { sleep 5; exit 0; }; done\nexec "%s" "$@"\n' "$realgit" >"$BASE/fakegit$N/git"
    chmod +x "$BASE/fakegit$N/git"
    (PATH="$BASE/fakegit$N:$PATH" EVIDENCE_REPORT_REMOTE_TIMEOUT=3 "$PY" "$ER" check --remote >"$BASE/f6.remote" 2>&1; echo "rc=$?" >>"$BASE/f6.remote") &
    local rp=$!
    sleep 1
    local t0=$SECONDS
    ok_append review
    if [[ "$RC" == 0 && $((SECONDS - t0)) -le 1 ]]; then pass "remote ls-remote の間も append は待たない"; else fail "remote append が待たされた（rc=$RC、$((SECONDS - t0)) 秒）"; fi
    wait "$rp"
    assert_has "remote 時間切れは rc=4" "$(cat "$BASE/f6.remote")" "rc=4"
    # 時間切れの値が数値でなければ既定に戻す（落ちない）
    git push -q origin feat/x 2>/dev/null
    EVIDENCE_REPORT_REMOTE_TIMEOUT=abc er check --remote
    if [[ "$RC" == 0 || "$RC" == 1 ]]; then pass "remote 時間切れの値が数値でなくても落ちない"; else fail "remote 時間切れの値 abc で rc=$RC: $ERR"; fi
    assert_has "remote 時間切れの理由" "$(cat "$BASE/f6.remote")" "終わらない"

    # ---------------------------------------------------- ブランチ違いの verdict（ステップ 7 の I-3）
    new_repo || return
    printf '# 計画\n' >tmp/plan.md
    rp_section b1 LGTM
    git checkout -q -b feat/other
    er verdict --skill review-plan --plan tmp/plan.md --run b1
    assert_rc "verdict ブランチ違い rc=3" 3
}

# ============================================================ skill の配線（C-11）
# 壊れても何も失敗しない（skill の文言から CLI の呼び出しが落ちる・旧方式の判定が残る）ので、
# 最も安い独立のガードとして、正典と CLI の名前の存在と、旧方式の語の不在だけを見る。手順の中身は見ない

# 見出しの行（行全体の一致）から、次の同じ深さ以上の見出しの手前までを出す。節の外の同じ語に当たらないよう、節に絞って見るため
section_of() {  # $1=ファイル $2=見出しの行頭（# の並びと空白を含む）
    awk -v h="$2" '
        index($0, h) == 1 && !on { on = 1; split(h, a, " "); lvl = length(a[1]); print; next }
        on && /^#+ / { split($0, b, " "); if (length(b[1]) <= lvl) exit }
        on { print }
    ' "$1"
}

# PR 本文の雛形と、それを書く・読む手順の配線（レビュアー向けの本文。工程の記録を本文に出さない）
pr_description_wiring() {
    local tpl="$SK/create-pr/reference/pr-description-template.md" cp="$SK/create-pr/SKILL.md" sec line
    assert_not_has "create-pr の雛形に Verification が無い" "$(cat "$tpl")" "## Verification"
    assert_not_has "create-pr の雛形が CLI の名前を書かない" "$(cat "$tpl")" "evidence-report.py"
    # 冒頭の 3 つと新しい欄。見出しと枠は行全体で、本文の行は行頭で縛る（1 か所消したら落ちるように）
    for line in "> [!IMPORTANT]" "> **レビューで見てほしい点**" "## 既知の軽い点"; do
        if grep -q -x -F -e "$line" "$tpl"; then pass "雛形の行: $line"; else fail "雛形に $line の行が無い"; fi
    done
    for line in "**要するに**: " "**読む順番**:" "- **テストで確かめたこと**:"; do
        if grep -q -F -e "$line" <(cut -c1-"${#line}" "$tpl"); then pass "雛形の行頭: $line"; else fail "雛形に $line で始まる行が無い"; fi
    done
    # 4.5.5 は報告ファイルの検査をゲートとして持つ（Phase 6 の check --remote に当たらないよう節に絞る）
    sec="$(section_of "$cp" "#### 4.5.5")"
    assert_has "create-pr 4.5.5 が報告ファイルの検査の節" "$(printf '%s\n' "$sec" | head -1)" "報告ファイルの検査"
    if printf '%s\n' "$sec" | grep -F -e 'evidence-report.py check' | grep -v -e '--summary' -e '--remote' | grep -q .; then
        pass "create-pr 4.5.5 が要約なしの check を回す"
    else
        fail "create-pr 4.5.5 に要約なしの evidence-report.py check の行が無い"
    fi
    assert_has "create-pr 4.5.5 が rc=1 を確かめる" "$sec" "rc=1"
    assert_has "create-pr 4.5.5 が rc=3 を確かめる" "$sec" "rc=3"
    assert_has "create-pr 4.5.5 が push を確かめる" "$sec" "@{u}"
    assert_has "series-format の表が details に畳まれる" "$(grep -x -F -e '<details><summary>この対応の PR の一覧</summary>' "$SK/series-sync/reference/series-format.md")" "<details>"
    # 図と凡例は畳まない（全体を掴む入口なので開かずに見える）。完成形の例で、mermaid の囲みと凡例が details より前にある
    local sf="$SK/series-sync/reference/series-format.md" ld lm ll
    ld="$(grep -n -x -F -e '<details><summary>この対応の PR の一覧</summary>' "$sf" | head -1 | cut -d: -f1)"
    lm="$(grep -n -x -F -e '```mermaid' "$sf" | head -1 | cut -d: -f1)"
    ll="$(grep -n -F -e '**この PR（{{this}}）が担う部分を黄色で示しています。**' "$sf" | head -1 | cut -d: -f1)"
    if [[ -n "$ld" && -n "$lm" && -n "$ll" && "$lm" -lt "$ld" && "$ll" -lt "$ld" ]]; then pass "series-format の図と凡例は details の外"; else fail "series-format の図（L${lm}）・凡例（L${ll}）が details（L${ld}）より前にない"; fi
    assert_has "meaning-card の (b) を create-pr が写す" "$(grep -F -e '/create-pr` が PR 本文に写す' "$SK/series-run/reference/meaning-card.md")" "(b)"
    local rp; rp="$(cat "$SK/brief/reference/report.md")"
    assert_not_has "report.md に --summary が無い" "$rp" "--summary"
    assert_has "report.md が主張に秘密を書かないと書く" "$rp" "主張・未確認には秘密を書かない"
    assert_has "report.md が remote の時間切れを書く" "$rp" "EVIDENCE_REPORT_REMOTE_TIMEOUT"
    # 既知の軽い点: fix-plan の印 → implement の Phase 7.5 → PR 本文。series-run の節も同じ名前
    if grep -q -x -F -e "## 直さないと決めた指摘" "$SK/fix/reference/fix-plan-template.md"; then pass "fix-plan の雛形に直さないと決めた指摘の節"; else fail "fix-plan の雛形に ## 直さないと決めた指摘 の行が無い"; fi
    sec="$(section_of "$SK/implement/SKILL.md" "### Phase 7.5")"
    for line in "fix-plan.md" "series:" "@{u}" "## 既知の軽い点" "PR 本文の更新"; do
        assert_has "implement の Phase 7.5 が $line を見る" "$sec" "$line"
    done
    assert_has "stage-type に既知の軽い点の節" "$(cat "$SK/series-run/reference/stage-type.md")" "### 節「既知の軽い点」"
    # 旧い節名は、既存の PR の本文に足す互換の 1 行にだけ残る（範囲は skill。このテスト自身の文字列を数えない）
    local old="意図した挙動""・受け入れた残差" hits
    hits="$(grep -rn -F -e "$old" "$SK")"
    if [[ "$(printf '%s' "$hits" | grep -c .)" == 1 && "$hits" == "$SK/series-run/reference/stage-type.md:"*"既存の PR"* ]]; then
        pass "旧い節名は stage-type の互換の 1 行だけ"
    else
        fail "旧い節名の残り: $(printf '%s' "$hits" | grep -c .) 件"
    fi
    assert_has "stage-type のカードの書き直しが (b) も反映する" "$(grep -F -e '意味のカードを書き直す' "$SK/series-run/reference/stage-type.md")" "(b)"
}

# /review の Critical の再現（critical-repro.md）を書く側と読む側（fix・implement・fix-lgtm 系）の語の一致。
# 文書だけの契約で、片側だけ言い換えても何も失敗しないので、ファイルごとに期待する語を並べて見る
critical_repro_wiring() {
    local rel w t
    words_in() {  # $1=skill からの相対パス 残り=含むべき語
        rel="$1"; shift
        if [[ ! -r "$SK/$rel" ]]; then fail "${rel} が読めない"; return; fi
        t="$(cat "$SK/$rel")"
        for w in "$@"; do assert_has "${rel} が「${w}」を書く" "$t" "$w"; done
    }
    words_in fix/SKILL.md "直すステップ 0 件"
    words_in fix/reference/fix-plan-template.md "直すステップ 0 件" "要確認" "証明 — "
    words_in fix-lgtm-implement/SKILL.md "直すステップ 0 件"
    words_in fix/reference/category-examples.md "要確認" "証明 — " \
        "未証明（再現せず）" "未証明（回せず）" "未証明（手段なし）" "判定できず"
    words_in implement/SKILL.md "再現: 要確認"
    words_in implement/reference/tdd-policy.md "再現: 要確認"
    words_in review/reference/critical-repro.md \
        "未証明（再現せず）" "未証明（回せず）" "未証明（手段なし）" "判定できず"
    # 「証明」は「未証明（…）」の部分文字列なので、判定表の行で見る
    assert_has "critical-repro の判定表に証明の行がある" "$(grep -F -e '| `証明` |' "$SK/review/reference/critical-repro.md")" "| \`証明\` |"
    # テンプレートは理由を「未証明（再現せず｜回せず｜手段なし）」とまとめて書く
    words_in review/reference/unified-report-template.md "判定できず" "未証明（" "再現せず" "回せず" "手段なし"
    # 要確認のステップの分岐: 明示の指示の印（書く側 2・読む側 1）と、結果の語（implement の 2 か所と、写す fix-lgtm-implement）
    words_in fix/reference/fix-plan-template.md "**明示の指示**:"
    words_in fix/reference/category-examples.md "明示の指示: あり"
    words_in implement/reference/tdd-policy.md "明示の指示: あり" \
        "Red を確かめて直した" "明示の指示で直した" "Red を確かめられず直した" "Red が出ず直さなかった"
    words_in implement/SKILL.md "明示の指示で直した" "Red を確かめられず直した" "Red が出ず直さなかった"
    words_in fix-lgtm-implement/SKILL.md "明示の指示で直した" "Red を確かめられず直した" "Red が出ず直さなかった"
    # 0 件の停止: fix が先頭行で返し（書く側）、fix-lgtm・fix-lgtm-implement が先頭行で分ける（読む側）
    words_in fix-lgtm/SKILL.md "直すステップ 0 件" "修正計画を生成しました:"
    words_in fix-lgtm-implement/SKILL.md "修正計画を生成しました:"
    words_in fix/SKILL.md "修正計画を生成しました:"
    words_in fix/reference/fix-plan-template.md "修正計画を生成しました:"
    # fix の前の hash の控えは外した（無いとき rc=2・同じ内容の再生成を残骸と取り違える）。フェーズ 3 の hash は要るので、フェーズ 1 の節だけで見る
    assert_not_has "fix-lgtm-implement のフェーズ 1 が fix の前に hash を控えない" \
        "$(section_of "$SK/fix-lgtm-implement/SKILL.md" "### フェーズ 1")" "evidence-report.py hash"
    # 出どころを手元で開けない指摘の札と欄。裸の「要確認」は fix-plan の再現欄の値でもあるので、括弧付きで見る
    for rel in review/SKILL.md review/reference/review-core.md review/reference/unified-report-template.md \
        review/reference/codex-reviewer.md review/reference/edge-case-reverification.md \
        review/reference/critical-repro.md fix/SKILL.md fix/reference/category-examples.md \
        fix/reference/fix-plan-template.md ../agents/04-quality-security/pr-lens-reviewer.md; do
        words_in "$rel" "(要確認)" "確かめ方"
    done
    # 語は雛形にも出るので、段 0・段 1 と fix の表は節・行に絞って見る
    local basis step0
    basis="$(section_of "$SK/review/SKILL.md" "### 根拠の確認と重さの確定")"
    step0="$(grep -E '^0\. ' <<<"$basis")"
    assert_has "段 0 が、手元で開けないと書いた項目を対象にする" "$step0" "手元で開けない"
    assert_has "段 0 が、path:L の無い名前だけの出どころも対象にする" "$step0" '`path:L` が無く'
    assert_has "段 1 が (要確認) の項目を Info に移さない" "$basis" '`(要確認)` を付けた項目を除く'
    local unsure
    unsure="$(section_of "$SK/fix/reference/category-examples.md" "### (要確認) の指摘")"
    assert_has "fix が、まだ開けず明示も無い (要確認) の指摘に直すステップを作らない" \
        "$(grep -E '^\| [0-9] \| まだ開けず' <<<"$unsure")" "直すステップを作らない"
    # 明示の指示があっても先に確かめる。確かめずに直してよいのは、開けなかったときだけ
    assert_has "fix が、最初の行で確かめ方を試す" "$(grep -E '^\| 1 \|' <<<"$unsure")" '`**確かめ方**:` を試し'
    assert_has "fix が、試して違った指摘は明示があっても直さない" \
        "$(grep -E '^\| [0-9] \| 試して、違った（直すと明示されたものを含む）' <<<"$unsure")" "直すステップを作らない"
    local forced
    forced="$(grep -E '^\| [0-9] \|.*直すと明示.*\| 直すステップを作る。' <<<"$unsure")"
    assert_has "fix が、まだ開けないが直すと明示された指摘を直す" "$forced" "まだ開けない"
    if grep -qv 'まだ開けない' <<<"$forced"; then
        fail "fix が、直すと明示された指摘を確かめずに直すのは開けないときだけ: $forced"
    else pass "fix が、直すと明示された指摘を確かめずに直すのは開けないときだけ"; fi
    # 再現の手順（critical-repro.md）。語は他の節にも出るので、その行に絞る
    local cr="$SK/review/reference/critical-repro.md"
    assert_has "critical-repro の判定表の再現せずが借りた生成物の対応を条件にする" \
        "$(grep -F -e '| `未証明（再現せず）` |' "$cr")" "借りた生成物"
    assert_has "critical-repro の手順 2 が借りた生成物と HEAD の対応を確かめる" \
        "$(grep -E -e '^2\. 依存は' "$cr")" "借りた生成物と HEAD の対応を確かめられない"
    # 元の worktree の前後の比較（手順 3・7）は ignore 対象の中の増減まで見る。撤去（git -C <wt>）の行は対象外
    assert_has "critical-repro の手順 3 が ignore 対象まで控える" "$(grep -E -e '^3\. 回す前に' "$cr")" "元の worktree> status --porcelain --ignored --untracked-files=all"
    assert_has "critical-repro の手順 7 が ignore 対象まで比べる" "$(grep -E -e '^7\. 回した後に' "$cr")" "元の worktree> status --porcelain --ignored --untracked-files=all"
    assert_not_has "critical-repro に ignore 対象を見ない前後の比較が残っていない" \
        "$(grep -F -e '元の worktree> status --porcelain' "$cr" | grep -v -F -e 'status --porcelain --ignored --untracked-files=all')" "status --porcelain"
    assert_not_has "critical-repro の手順 7 が旧い比較の書き方で書かない" "$(cat "$cr")" '元の worktree の `git status --porcelain`'
    assert_has "critical-repro の時間の上限が 1 つの単位" "$(grep -E -e '^6\. 同じ手段を' "$cr")" "2 回の合計で 10 分"
}

wiring() {
    LABEL="配線 "
    critical_repro_wiring
    local f
    for f in ask design review-plan implement review plan-lgtm fix-lgtm-implement grill; do
        local t; t="$(cat "$SK/$f/SKILL.md")"
        assert_has "$f が CLI を呼ぶ" "$t" "evidence-report.py"
        assert_has "$f が正典を参照する" "$t" "brief/reference/report.md"
    done
    assert_has "review-plan が --run を受ける" "$(cat "$SK/review-plan/SKILL.md")" "--run"
    assert_not_has "plan-lgtm に mtime の判定が残っていない" "$(cat "$SK/plan-lgtm/SKILL.md")" "mtime"
    assert_has "plan-lgtm が verdict --skill review-plan で判定する" "$(cat "$SK/plan-lgtm/SKILL.md")" "verdict --skill review-plan"
    for f in "fix-lgtm-implement/SKILL.md" "fix-lgtm/SKILL.md" "series-init/SKILL.md" "series-run/reference/stage-type.md"; do
        assert_has "$f が verdict --skill plan-lgtm で判定する" "$(cat "$SK/$f")" "verdict --skill plan-lgtm"
        assert_not_has "$f に「計画より新しい」の判定が残っていない" "$(cat "$SK/$f")" "plan-review.md が計画より新しい"
    done
    assert_not_has "stage-type の plan-lgtm の行に旧判定が残っていない" "$(grep '^| plan-lgtm |' "$SK/series-run/reference/stage-type.md")" "plan.md より新しい"
    assert_not_has "create-pr が check --summary を回さない" "$(cat "$SK/create-pr/SKILL.md")" "check --summary"
    assert_has "create-pr が check --remote を回す" "$(cat "$SK/create-pr/SKILL.md")" "check --remote"
    # 試作の正典・4 問・reframe への参照（D-5・D-7・D-8）。参照元のディレクトリから解いたパスが実在する（壊れても何も失敗しない配線）
    local pair src ref
    for pair in "ask/SKILL.md|../brief/reference/prototype.md" "grill/SKILL.md|../brief/reference/prototype.md" \
        "design/SKILL.md|../brief/reference/prototype.md" "sharpen/SKILL.md|../brief/reference/prototype.md" \
        "reframe/SKILL.md|../brief/reference/prototype.md" "ask/SKILL.md|../sharpen/SKILL.md" \
        "brief/reference/modes/concept.md|../../../reframe/SKILL.md" "ask/SKILL.md|../reframe/SKILL.md" \
        "grill/SKILL.md|../brief/reference/goal-first.md" "design/SKILL.md|../brief/reference/goal-first.md" \
        "design/reference/plan-template.md|../../brief/reference/goal-first.md" \
        "ask/SKILL.md|../brief/reference/value-contract.md" "design/SKILL.md|../brief/reference/value-contract.md" \
        "design/reference/phase-details.md|../../brief/reference/value-contract.md" \
        "design/reference/plan-template.md|../../brief/reference/value-contract.md" \
        "review-plan/SKILL.md|../brief/reference/value-contract.md" \
        "brief/reference/value-contract.md|./derive-or-store.md" "brief/reference/value-contract.md|./report.md" \
        "brief/reference/value-contract.md|../../design/reference/plan-template.md"; do
        src="${pair%%|*}"; ref="${pair#*|}"
        assert_has "$src が $ref を指す" "$(cat "$SK/$src")" "$ref"
        if [[ -f "$(dirname "$SK/$src")/$ref" ]]; then pass "$src から $ref が解ける"; else fail "$src から $ref が解けない"; fi
    done
    # 見出しの語は手順の文と雛形にも出るので、行全体の一致で縛る（1 か所を消したら落ちるように）
    # 値の意味の契約（段 r1）: ask・design の append が --value-contract を渡し、review-plan が検査の CLI を名指しする
    assert_has "ask の append が --value-contract を渡す" "$(cat "$SK/ask/SKILL.md")" "--skill ask --artifact tmp/research.md --value-contract tmp/research.md"
    assert_has "design の append が --value-contract を渡す" "$(cat "$SK/design/SKILL.md")" "--skill design --artifact tmp/plan.md --value-contract tmp/plan.md"
    assert_has "review-plan が value-contract.py の check を当てる" "$(cat "$SK/review-plan/SKILL.md")" "value-contract.py check --doc"
    if grep -q -x -F -e "## プロならここまで" "$SK/ask/SKILL.md"; then pass "ask が 4 問の答えの節を書く（雛形の行）"; else fail "ask の雛形に ## プロならここまで の行が無い"; fi
    # sharpen の ## 4 問 は正典の見出しと、コードフェンスの中の返す形の雛形の 2 か所にある。ask が読むのは正典の見出し
    if [[ "$(count_outside_fence "$SK/sharpen/SKILL.md" "## 4 問")" == 1 ]]; then pass "sharpen が 4 問の節を持つ（フェンスの外の見出し）"; else fail "sharpen のフェンスの外に ## 4 問 の見出しが 1 つでない"; fi
    assert_has "ask が事実確認型にも毎回当てると書く" "$(cat "$SK/ask/SKILL.md")" "事実確認型の軽い問いにも毎回当てる"
    assert_has "design が ask の 4 問の出典を書く" "$(cat "$SK/design/SKILL.md")" "（ask の 4 問から）"
    # reframe を ask で毎回当てる（工程の中では正典の節をパスで読み、subagent に渡す）。concept の観点の reframe は同じ 1 本で満たす
    if grep -q -x -F -e "## 専門用語と隣の分野" "$SK/ask/SKILL.md"; then pass "ask が reframe の答えの節を書く（雛形の行）"; else fail "ask の雛形に ## 専門用語と隣の分野 の行が無い"; fi
    assert_has "ask が reframe も毎回当てると書く" "$(cat "$SK/ask/SKILL.md")" "reframe も毎回当てる"
    assert_has "ask がリンクを確かめられない経路の出力を書く" "$(cat "$SK/ask/SKILL.md")" "リンク未確認"
    assert_has "concept の観点が ask の 1 本で満たすと書く" "$(cat "$SK/brief/reference/modes/concept.md")" "ask の reframe の 1 本"
    # 目的と方向（goal-first.md）。grill は手順 2 と resume の照合の 2 か所、design はフェーズ 1、plan は必須の節
    if grep -q -x -F -e "## 目的と方向" "$SK/design/reference/plan-template.md"; then pass "plan-template が ## 目的と方向 の節を持つ"; else fail "plan-template に ## 目的と方向 の行が無い"; fi
    # 「2. 」で始まる行は Phase 0 の判定の帰結にもあるので、ワークフローの節の中の手順 2 に絞る
    assert_has "grill の手順 2 が根の分岐の未決の語を書く" \
        "$(awk '/^## ワークフロー/{f=1; next} f && /^## /{f=0} f && /^2\. /' "$SK/grill/SKILL.md")" "目的と方向の比較が無い"
    assert_has "grill の resume の照合が根の分岐の未決の語を書く" \
        "$(awk '/^\*\*resume での状態の決定の照合\*\*/{f=1} /^## コア原則/{f=0} f' "$SK/grill/SKILL.md")" "目的と方向の比較が無い"
    assert_has "design のフェーズ 1 が目的と方向を立てる" \
        "$(awk '/^### フェーズ 1:/{f=1; print; next} f && /^###/{f=0} f' "$SK/design/SKILL.md")" "目的と方向"
    # sharpen・reframe はモデルから呼べる（frontmatter だけを見る。本文に語があっても反応しない）。openai.yaml の不在は verify-skills の check 9 が組みで見る
    local fm_skill
    for fm_skill in sharpen reframe; do
        assert_not_has "$fm_skill の frontmatter に disable-model-invocation が無い" \
            "$(awk 'NR==1 && /^---$/{f=1; next} f && /^---$/{exit} f' "$SK/$fm_skill/SKILL.md")" "disable-model-invocation"
    done
    # reframe は自身で試作せず、試作して確かめる候補を添える（/reframe は会話に返すだけ）。手順 4 の行で見る
    local rf4; rf4="$(grep -F -e '4. **書き直し**' "$SK/reframe/SKILL.md")"
    assert_has "reframe の手順 4 が試作の候補を添える" "$rf4" "試作して確かめる候補"
    assert_not_has "reframe の手順 4 で自身が試作しない" "$rf4" "試作して推す（"
    assert_has "grill が段 P のやり直しを書く" "$(cat "$SK/grill/SKILL.md")" "段 P をやり直す必要がある"
    # grill は証拠の節の rc≠0 で止めない（決定は grill.md にあり、明示中断は即終了の契約）。正典の表の下の例外と、grill の段落
    assert_has "report.md が grill の例外を書く" "$(cat "$SK/brief/reference/report.md")" "grill だけは、append の rc が 0 以外"
    assert_has "report.md の grill の例外は止めず問いも足さない" "$(cat "$SK/brief/reference/report.md")" "でも止めず、問いも足さない"
    assert_has "grill が rc≠0 でも止めず問いも足さない" "$(cat "$SK/grill/SKILL.md")" "でも止めず問いも足さず、「証拠の節を書けなかった"
    pr_description_wiring
    assert_has "正典がスクリプトの存在の確認を書く" "$(cat "$SK/brief/reference/report.md")" "test -f ~/.claude/scripts/evidence-report.py"
    # CLI を呼ぶすべての skill が、呼ぶ前の存在の確認と、正典の終了コードの表を書く
    # （書き漏れると、無いスクリプトの rc=2 を引数不正と取り違えるか、rc=3・5 を「LGTM なし」で続ける）
    local caller rel
    while IFS= read -r caller; do
        rel="${caller#"$SK"/}"
        # 検証役への依頼文・worker の指示書は skill の手順ではない（CLI の名前を書くだけ）
        [[ "$rel" == brief/reference/verify-request.md || "$rel" == brief/reference/worker-request.md ]] && continue
        assert_has "$rel が呼ぶ前に CLI の存在を確かめる" "$(cat "$caller")" "test -f ~/.claude/scripts/evidence-report.py"
        [[ "$rel" == brief/reference/report.md ]] && continue
        if grep -q -E '終了コードの(表|扱いは正典の表)' "$caller"; then pass "$rel が正典の終了コードの表に従う"; else fail "$rel が正典の終了コードの表を参照していない"; fi
    done < <(grep -rl 'evidence-report.py' "$SK" | sort)
    # review-plan は run-id を作る前に存在を確かめる
    local tf ri
    tf="$(grep -n 'test -f ~/.claude/scripts/evidence-report.py' "$SK/review-plan/SKILL.md" | head -1 | cut -d: -f1)"
    ri="$(grep -n 'evidence-report.py run-id' "$SK/review-plan/SKILL.md" | head -1 | cut -d: -f1)"
    if [[ -n "$tf" && -n "$ri" && "$tf" -lt "$ri" ]]; then pass "review-plan は run-id の前に存在を確かめる"; else fail "review-plan の存在の確認（L${tf}）が run-id（L${ri}）より後"; fi
    ci_delegated_wiring
    LABEL=""
}

# 段 P の CI に委ねる型検査: 検証役の依頼文と正典が、委ねる分を除いた集合で書かれ、段 P の依頼文の見分けが壊れない
ci_delegated_wiring() {
    local vr="$SK/brief/reference/verify-request.md" fence
    fence="$(awk '/^```/{f=!f; next} f' "$vr")"
    assert_has "依頼文が ci-delegated を範囲の hash つきで引く" "$fence" \
        "evidence-report.py ci-delegated --file {報告ファイルの絶対パス} --range <k> --range-hash <控えた hash>"
    assert_has "依頼文の append が --delegated を書く" "$fence" "--delegated \"<委ねたコマンド>\""
    assert_has "依頼文が委ねたものを回さない" "$fence" "ci-delegated\` が出したコマンドをローカルで回さない"
    assert_not_has "依頼文が未確認に委ねた記録を書かせない" "$fence" "--unverified \"CI に委ねた"
    assert_not_has "依頼文に旧文「すべて回した」が残っていない" "$fence" "ですべて回した（回せないものは FAIL"
    assert_has "依頼文の PASS は回したコマンドだけ" "$fence" "PASS は、回したすべてのコマンドの終了コード"
    # 期待は implement 系の記録だけ（前の段 P の FAIL を期待にしない）。CLI だけ直すと検証役が依頼文どおり FAIL を選ぶ
    assert_has "依頼文の期待は implement 系の記録" "$fence" "implement・fix-lgtm-implement の節に記録された終了コード"
    assert_has "依頼文の期待に前の段 P の結果を使わない" "$fence" "前の段 P の verify の節の結果は期待にしない"
    assert_has "依頼文の append が --env-failure を書く" "$fence" "--env-failure \"<環境の不足で落ちたコマンド>\""
    # 段 P の依頼文の見分け（worker-spec.py の VERIFY_HEAD）は ## 目標 の 1 文目の接頭部で行う。置換子を埋めた依頼文に当てる
    local got
    got="$("$PY" - "$REPO_ROOT/shared/scripts/worker-spec.py" "$vr" <<'PYEOF'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^VERIFY_HEAD = re\.compile\(r"(.*)"\)$', src, re.M)
text = open(sys.argv[2], encoding="utf-8").read()
body = text.split("```markdown\n", 1)[1].split("\n```", 1)[0]
body = body.replace("{ブランチ}", "feat/x").replace("{HEAD の SHA}", "a" * 40).replace("{報告ファイルの絶対パス}", "/abs/wt/tmp/report.md")
print("ok" if m and re.compile(m.group(1)).match(body) else "ng")
PYEOF
)"
    if [[ "$got" == ok ]]; then pass "依頼文の ## 目標 が VERIFY_HEAD に合う"; else fail "依頼文の ## 目標 が VERIFY_HEAD に合わない（$got）"; fi
    local rp; rp="$(cat "$SK/brief/reference/report.md")"
    assert_has "正典の CLI の一覧に ci-delegated" "$rp" "evidence-report.py ci-delegated --range <k> --range-hash <h>"
    assert_has "正典の verify の append に --delegated" "$rp" "--verdict PASS|FAIL [--delegated <コマンド>]…"
    assert_has "正典の段 P の手順 4 が委ねるコマンドを回さない" "$rp" "**CI に委ねるコマンドは回さない**"
    assert_not_has "正典が未確認に委ねた記録を書かせない" "$rp" "--unverified \"CI に委ねた"
    assert_has "正典の段 P の手順 5 が注記を書く" "$rp" "注記: CI に委ねて段 P で回していない"
}

# ============================================================ 段 P で CI に委ねる型検査（backend の v2 の typecheck）

BE_URL="git@github.com:standandforce/dresscode-backend.git"
TC="cd v2 && pnpm run typecheck"
# be_repo: new_repo に origin を付ける（check --remote は使わないので到達しない URL でよい）
be_repo() {  # $1=origin の URL（空なら付けない）
    new_repo || return 1
    if [[ -n "${1:-}" ]]; then git remote add origin "$1"; fi
    return 0
}
# be_impl: implement の節に typecheck と bash t.sh を記録し、HD・RK・RH を取る
be_impl() {
    er append --skill implement --artifact a.txt --cmd "$TC" --rc 0 --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
}

run_ci_delegated() {
    local u
    # (a) backend で typecheck を委ね、bash t.sh を回した
    be_repo "$BE_URL" || return
    be_impl
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 \
        --delegated "$TC" --claim "[Read] x" --unverified なし
    assert_rc "委ねる (a) verify --delegated rc=0" 0
    assert_has "委ねる (a) 節に欄" "$(cat tmp/report.md)" "- CI に委ねた:"
    assert_has "委ねる (a) 節に項目" "$(cat tmp/report.md)" "  - \`$TC\`"
    er check --verify; assert_rc "委ねる (a) check --verify rc=0" 0
    assert_not_has "委ねる (a) 欠けなし" "$OUT" "欠け:"
    assert_has "委ねる (a) 注記" "$ERR" "注記: CI に委ねて段 P で回していない: $TC"
    # (b) 同じ記録で --verify-pr
    er check --verify-pr; assert_rc "委ねる (b) check --verify-pr rc=0" 0
    assert_has "委ねる (b) 注記" "$ERR" "注記: CI に委ねて段 P で回していない: $TC"
    # (c) 型検査だけの報告（回すコマンドが 0 件）
    be_repo "$BE_URL" || return
    er append --skill implement --artifact a.txt --cmd "$TC" --rc 0 --claim "[Read] x" --unverified なし
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --no-cmd --delegated "$TC" \
        --claim "[Read] x" --unverified なし
    assert_rc "委ねる (c) --no-cmd --delegated rc=0" 0
    er check --verify; assert_rc "委ねる (c) check --verify rc=0" 0
    er check --verify-pr; assert_rc "委ねる (c) check --verify-pr rc=0" 0
    # (c2) 委ねた記録は欄だけ。未確認に「CI に委ねた」で始まる文を書く verify は、--delegated の有無によらず拒む
    local before
    be_repo "$BE_URL" || return
    be_impl
    before="$(cat tmp/report.md)"
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 \
        --delegated "$TC" --claim "[Read] x" --unverified "CI に委ねた: $TC"
    assert_rc "委ねる (c2) 二重記載 rc=2" 2
    assert_has "委ねる (c2) 二重記載 引数" "$ERR" "引数:"
    assert_has "委ねる (c2) 二重記載 --delegated" "$ERR" "--delegated"
    assert_has "委ねる (c2) 二重記載 理由の語" "$ERR" "二重に書かない"
    assert_has "委ねる (c2) 二重記載 ファイル不変" "$([[ "$(cat tmp/report.md)" == "$before" ]] && echo same)" "same"
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 \
        --claim "[Read] x" --unverified "CI に委ねた: $TC"
    assert_rc "委ねる (c2) 欄の代わりに未確認 rc=2" 2
    assert_has "委ねる (c2) 欄の代わりに未確認 --delegated" "$ERR" "--delegated"
    assert_has "委ねる (c2) 欄の代わりに未確認 理由の語" "$ERR" "二重に書かない"
    assert_has "委ねる (c2) 欄の代わりに未確認 ファイル不変" "$([[ "$(cat tmp/report.md)" == "$before" ]] && echo same)" "same"
    # 境目: implement の未確認・「CI に委ねた」で始まらない verify の未確認は書ける
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified "CI に委ねた: $TC"
    assert_rc "委ねる (c2) implement の未確認 rc=0" 0
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 \
        --delegated "$TC" --claim "[Read] x" --unverified "型検査は CI に委ねた"
    assert_rc "委ねる (c2) 文中の語の未確認 rc=0" 0
    # (d) origin の URL の変種
    for u in "https://github.com/standandforce/dresscode-backend" "https://github.com/StandAndForce/Dresscode-Backend.git/" \
        "ssh://git@github.com/standandforce/dresscode-backend.git"; do
        be_repo "$u" || return
        be_impl
        er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 \
            --delegated "$TC" --claim "[Read] x" --unverified なし
        assert_rc "委ねる (d) $u verify rc=0" 0
        er check --verify; assert_rc "委ねる (d) $u check --verify rc=0" 0
    done
    # (e) 委ねる repo でない: 別 owner の同名・別 repo・origin なし・github.com 以外
    for u in "git@github.com:other/dresscode-backend.git" "git@github.com:standandforce/other.git" "" \
        "git@example.com:standandforce/dresscode-backend.git"; do
        be_repo "$u" || return
        be_impl
        cp tmp/report.md "$BASE/cid-e.before"
        er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 \
            --delegated "$TC" --claim "[Read] x" --unverified なし
        assert_rc "委ねない (e) ${u:-origin なし} --delegated rc=2" 2
        assert_has "委ねない (e) ${u:-origin なし} 理由の語" "$ERR" "引数:"
        assert_same_file "委ねない (e) ${u:-origin なし} ファイル不変" "$BASE/cid-e.before" tmp/report.md
        er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 \
            --claim "[Read] x" --unverified なし
        er check --verify; assert_rc "委ねない (e) ${u:-origin なし} check --verify rc=1" 1
        assert_has "委ねない (e) ${u:-origin なし} typecheck が欠け" "$OUT" "段 P で回していないコマンドがある（${TC}）"
    done
    # (f) backend でも、委ねた記録が無ければ外さない
    be_repo "$BE_URL" || return
    be_impl
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    er check --verify; assert_rc "委ねない (f) 記録なし rc=1" 1
    assert_has "委ねない (f) typecheck が欠け" "$OUT" "段 P で回していないコマンドがある（${TC}）"
    assert_not_has "委ねない (f) 注記なし" "$ERR" "注記:"
    # (g) 委ねても、ほかのコマンドの欠けは残る
    be_repo "$BE_URL" || return
    be_impl
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --no-cmd --delegated "$TC" --claim "[Read] x" --unverified なし
    er check --verify; assert_rc "委ねる (g) ほかの欠け rc=1" 1
    assert_has "委ねる (g) bash t.sh だけが欠け" "$OUT" "段 P で回していないコマンドがある（bash t.sh）"
    assert_not_has "委ねる (g) typecheck は欠けでない" "$OUT" "typecheck"
    # (h) 検証役が typecheck を回したなら、注記を出さない
    be_repo "$BE_URL" || return
    be_impl
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "$TC" --rc 0 --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
    er check --verify; assert_rc "委ねる (h) 回した rc=0" 0
    assert_not_has "委ねる (h) 注記なし" "$ERR" "注記:"
    # (i) --delegated の拒否
    be_repo "$BE_URL" || return
    er append --skill implement --artifact a.txt --cmd "$TC" --rc 0 --cmd "bash t.sh" --rc 0 --cmd "cd v2 && pnpm run typecheck:watch" --rc 0 \
        --claim "[Read] x" --unverified なし
    HD="$(git rev-parse HEAD)"; rng tmp/report.md
    cp tmp/report.md "$BASE/cid-i.before"
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 \
        --delegated "pnpm --dir v2 run typecheck" --claim "[Read] x" --unverified なし
    assert_rc "委ねない (i) 範囲に記録の無いコマンド rc=2" 2
    assert_same_file "委ねない (i) 範囲に記録なし ファイル不変" "$BASE/cid-i.before" tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 \
        --delegated "cd v2 && pnpm run typecheck:watch" --claim "[Read] x" --unverified なし
    assert_rc "委ねない (i) 委ねない形 rc=2" 2
    assert_same_file "委ねない (i) 委ねない形 ファイル不変" "$BASE/cid-i.before" tmp/report.md
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "$TC" --rc 0 \
        --delegated "$TC" --claim "[Read] x" --unverified なし
    assert_rc "委ねない (i) --cmd と同じ rc=2" 2
    assert_same_file "委ねない (i) --cmd と同じ ファイル不変" "$BASE/cid-i.before" tmp/report.md
    er append --skill implement --artifact a.txt --cmd "bash t.sh" --rc 0 --delegated "$TC" --claim "[Read] x" --unverified なし
    assert_rc "委ねない (i) verify 以外 rc=2" 2
    assert_same_file "委ねない (i) verify 以外 ファイル不変" "$BASE/cid-i.before" tmp/report.md
    # (j) --no-cmd で --delegated も無い verify は今までどおり拒む
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "委ねない (j) --no-cmd だけ rc=2" 2
    assert_same_file "委ねない (j) ファイル不変" "$BASE/cid-i.before" tmp/report.md
    # (k)・(l) check は委ねる repo と形を毎回判定し直す: append を通さず verify の節に「CI に委ねた」欄を差し込んでも、
    # 委ねる repo でない（k）・委ねない形（l）なら欠けから外さない（append の拒否だけに頼らない）
    local kl url cmdx
    for kl in "k|git@github.com:other/dresscode-backend.git|$TC" "l|$BE_URL|cd v2 && pnpm run typecheck:watch"; do
        IFS='|' read -r _ url cmdx <<<"$kl"
        be_repo "$url" || return
        er append --skill implement --artifact a.txt --cmd "$cmdx" --rc 0 --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
        HD="$(git rev-parse HEAD)"; rng tmp/report.md
        er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 --claim "[Read] x" --unverified なし
        assert_rc "委ねない (${kl%%|*}) 前提 verify rc=0" 0
        er check --verify
        assert_has "委ねない (${kl%%|*}) 差し込む前の欠け" "$OUT" "段 P で回していないコマンドがある（${cmdx}）"
        # 最後の節の「主張」の前に、CLI が書くのと同じ形の欄を差し込む（範囲の hash は節 1〜k だけなので崩れない）
        "$PY" - tmp/report.md "$cmdx" <<'PYEOF'
import sys
p, c = sys.argv[1], sys.argv[2]
t = open(p, encoding="utf-8").read()
i = t.rindex("- 主張:")
open(p, "w", encoding="utf-8").write(t[:i] + "- CI に委ねた:\n  - `" + c + "`\n" + t[i:])
PYEOF
        assert_has "委ねない (${kl%%|*}) 欄を差し込んだ" "$(cat tmp/report.md)" "- CI に委ねた:"
        local flag
        for flag in --verify --verify-pr; do
            er check "$flag"
            assert_rc "委ねない (${kl%%|*}) 差し込んだ欄 check $flag rc=1" 1
            assert_has "委ねない (${kl%%|*}) 差し込んだ欄 check $flag の欠け" "$OUT" "段 P で回していないコマンドがある（${cmdx}）"
            assert_not_has "委ねない (${kl%%|*}) 差し込んだ欄 check $flag 注記なし" "$ERR" "注記:"
        done
    done
    # (m) 改行は保存で空白に潰れる。潰れて委ねる形になる改行入りの --cmd・--delegated は書かない（別のコマンド列が委ねる形に化けるため）
    be_repo "$BE_URL" || return
    be_impl
    cp tmp/report.md "$BASE/cid-m.before"
    local nl
    for nl in $'cd v2 && pnpm run\ntypecheck' $'cd v2 && pnpm run\rtypecheck'; do
        er append --skill implement --artifact a.txt --cmd "$nl" --rc 0 --claim "[Read] x" --unverified なし
        assert_rc "委ねない (m) 改行で委ねる形に潰れる --cmd rc=2" 2
        assert_has "委ねない (m) --cmd 理由の語" "$ERR" "引数: 改行"
        assert_same_file "委ねない (m) --cmd ファイル不変" "$BASE/cid-m.before" tmp/report.md
    done
    er append --skill verify --head "$HD" --range "$RK" --range-hash "$RH" --verdict PASS --cmd "bash t.sh" --rc 0 \
        --delegated $'cd v2 && pnpm run\ntypecheck' --claim "[Read] x" --unverified なし
    assert_rc "委ねない (m) 改行で委ねる形に潰れる --delegated rc=2" 2
    assert_has "委ねない (m) --delegated 理由の語" "$ERR" "引数: 改行"
    assert_same_file "委ねない (m) --delegated ファイル不変" "$BASE/cid-m.before" tmp/report.md
    # 潰れても委ねる形にならない改行入り・委ねない repo の改行入りは、今までどおり書ける
    er append --skill implement --artifact a.txt --cmd $'bash t.sh\nbash u.sh' --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "委ねる形にならない改行入りは書ける rc=0" 0
    be_repo "git@github.com:other/dresscode-backend.git" || return
    er append --skill implement --artifact a.txt --cmd $'cd v2 && pnpm run\ntypecheck' --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "委ねない repo の改行入りは書ける rc=0" 0

    # ---------------------------------------------------- ci-delegated
    # implement・fix-lgtm-implement の委ねる形だけを、重複を除いて出す。review の節と範囲の外は出さない
    be_repo "$BE_URL" || return
    be_impl
    printf '# 計画 A\n' >tmp/plan.md
    pl_section LGTM
    local h1; h1="$("$PY" "$ER" hash --plan tmp/plan.md)"
    er append --skill fix-lgtm-implement --artifact tmp/plan.md --plan tmp/plan.md --plan-hash "$h1" --verdict LGTM --cmd "$TC" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "ci-delegated 前提 fix-lgtm-implement rc=0" 0
    er append --skill review --artifact a.txt --cmd "pnpm -C v2 run typecheck" --rc 0 --claim "[Read] x" --unverified なし
    rng tmp/report.md
    local k="$RK" h="$RH"
    er append --skill implement --artifact a.txt --cmd "pnpm --dir v2 run typecheck" --rc 0 --claim "[Read] x" --unverified なし
    er ci-delegated --range "$k" --range-hash "$h"
    assert_rc "ci-delegated 一覧 rc=0" 0
    if [[ "$OUT" == "$TC" ]]; then pass "ci-delegated 一覧は typecheck の 1 行だけ"; else fail "ci-delegated 一覧が違う: ${OUT:0:300}"; fi
    # 形の境目: 委ねる形は 1 行ずつ出る。委ねない形は出ない
    local -a yes=('cd v2 && pnpm run typecheck' 'cd v2 && pnpm typecheck' 'pnpm --dir v2 run typecheck' 'pnpm -C v2 run typecheck'
        'cd v2 && DRESSCODE_HEAVY_LOCK=0 pnpm run typecheck' 'bash ~/.claude/scripts/heavy-lock.sh pnpm --dir v2 run typecheck'
        'cd v2 && bash ~/.claude/scripts/heavy-lock.sh pnpm run typecheck' 'cd v2 && bash scripts/heavy-task-lock.sh pnpm run typecheck'
        'cd v2 && CI=true pnpm run typecheck' 'cd v2&&pnpm run typecheck' "cd v2 && bash $HOME/.claude/scripts/heavy-lock.sh pnpm run typecheck")
    local -a no=('pnpm run typecheck' 'cd v1 && pnpm run typecheck' 'pnpm --dir /x run typecheck' 'cd v2 && pnpm run typecheck:watch'
        'cd v2 && pnpm run typecheck:src' 'cd v2 && pnpm run typecheck --noEmit' 'cd v2 && pnpm run typecheck $(bash t.sh)'
        'cd v2 && pnpm run typecheck `bash t.sh`' 'cd v2 && X=$(bash t.sh) pnpm run typecheck' 'cd v2 && pnpm run typecheck && bash t.sh'
        'cd v2 && pnpm run typecheck | tail' 'cd v2 && pnpm run typecheck || true' 'cd v2 && cd v2 && pnpm run typecheck'
        'cd v2 && pnpm exec tsrs --noEmit -p tsconfig.typecheck.json' 'cd v2 && tsc --noEmit' 'cd v2 && pnpm exec vitest run src/typecheck.spec.ts'
        'bash scripts/heavy-task-lock.sh --if-env X pnpm run typecheck' "cd 'v2 && pnpm run typecheck"
        'cd v2 && bash ~/.claude/scripts/heavy-lock.sh --if-env X pnpm run typecheck'
        # 委ねる先が回す語だけ: '#' はコメントでなく語の一部・同名の別スクリプト・委ねる先が付けない環境変数
        'cd v2 && pnpm run typecheck#x' 'cd v2 && pnpm run typecheck # c'
        'cd v2 && bash /tmp/x/heavy-lock.sh pnpm run typecheck' 'cd v2 && bash x/scripts/heavy-task-lock.sh pnpm run typecheck'
        'bash scripts/heavy-task-lock.sh pnpm --dir v2 run typecheck'
        'cd v2 && NODE_OPTIONS=--max-old-space-size=1 pnpm run typecheck' 'cd v2 && DRESSCODE_HEAVY_LOCK=1 pnpm run typecheck'
        # 区切り・引用・エスケープ・リダイレクト・パスの別の書き方
        'cd v2 ; pnpm run typecheck' 'cd v2 && pnpm run typecheck &' 'cd v2 &&' '&& pnpm run typecheck'
        'cd v2 && pnpm run "typecheck"' 'cd v2 && pnpm run type\check' 'cd v2 && pnpm run typecheck > /dev/null'
        'cd v2 && pnpm run typecheck 2>&1' 'cd v2/ && pnpm run typecheck' 'pnpm --dir=v2 run typecheck')
    local -a args=()
    local c
    be_repo "$BE_URL" || return
    for c in "${yes[@]}"; do args+=(--cmd "$c" --rc 0); done
    er append --skill implement --artifact a.txt "${args[@]}" --claim "[Read] x" --unverified なし
    rng tmp/report.md
    er ci-delegated --range "$RK" --range-hash "$RH"
    assert_rc "ci-delegated 委ねる形 rc=0" 0
    if [[ "$OUT" == "$(printf '%s\n' "${yes[@]}")" ]]; then pass "ci-delegated 委ねる形を 1 行ずつ出す"; else fail "ci-delegated 委ねる形の出力が違う: ${OUT:0:600}"; fi
    be_repo "$BE_URL" || return
    for c in "${no[@]}"; do
        er append --skill implement --artifact a.txt --cmd "$c" --rc 0 --claim "[Read] x" --unverified なし
        rng tmp/report.md
        er ci-delegated --range "$RK" --range-hash "$RH"
        # 報告は累積するので、前の入力の誤判定に引きずられないよう、出力にこの入力の行があるかで見る
        # pass・fail は echo -e なので、名前の \ を重ねる（type\check の \c で出力が切れる）
        local cn="${c//\\/\\\\}"
        if [[ "$RC" == 0 ]] && ! grep -qxF -- "$c" <<<"$OUT"; then pass "ci-delegated 委ねない形 $cn"; else fail "ci-delegated 委ねない形 ${cn}（rc=${RC}）: ${OUT:0:300}"; fi
    done
    # 委ねる repo でない報告は空
    for u in "git@github.com:other/dresscode-backend.git" "git@github.com:standandforce/other.git" ""; do
        be_repo "$u" || return
        be_impl
        er ci-delegated --range "$RK" --range-hash "$RH"
        if [[ "$RC" == 0 && -z "$OUT" ]]; then pass "ci-delegated ${u:-origin なし} は空"; else fail "ci-delegated ${u:-origin なし}（rc=${RC}）: ${OUT:0:300}"; fi
    done
    # 控えた hash と違う（同じ節の数の別の報告に差し替えた）
    be_repo "$BE_URL" || return
    be_impl
    k="$RK"; h="$RH"
    er rotate
    er append --skill implement --artifact a.txt --cmd "$TC" --rc 0 --claim "[Read] 差し替えた" --unverified なし
    er ci-delegated --range "$k" --range-hash "$h"
    assert_rc "ci-delegated 差し替え rc=4" 4; assert_has "ci-delegated 差し替え 理由の語" "$ERR" "前提:"
    if [[ -z "$OUT" ]]; then pass "ci-delegated 差し替え stdout 空"; else fail "ci-delegated 差し替え stdout: ${OUT:0:300}"; fi
    # 引数の誤り
    rng tmp/report.md
    er ci-delegated --range abc --range-hash "$RH"; assert_rc "ci-delegated --range が整数でない rc=2" 2; assert_has "ci-delegated --range abc 語" "$ERR" "引数:"
    er ci-delegated --range 9 --range-hash "$RH"; assert_rc "ci-delegated --range が節の数より大きい rc=2" 2; assert_has "ci-delegated 大きい 語" "$ERR" "引数:"
    er ci-delegated --range "$RK" --range-hash xyz; assert_rc "ci-delegated --range-hash の形 rc=2" 2; assert_has "ci-delegated hash の形 語" "$ERR" "引数:"
    er ci-delegated --range "$RK"; assert_rc "ci-delegated --range-hash なし rc=2" 2; assert_has "ci-delegated hash なし 語" "$ERR" "引数:"
    er ci-delegated --file tmp/none.md --range 0 --range-hash "$RH"; assert_rc "ci-delegated 報告ファイルが無い rc=4" 4; assert_has "ci-delegated ファイル無し 語" "$ERR" "前提:"
}

# ============================================================ 実行

PYS=(python3)
if [[ -x /usr/bin/python3 ]] && [[ "$(command -v python3)" != "/usr/bin/python3" ]]; then PYS+=(/usr/bin/python3); fi

for PY in "${PYS[@]}"; do
    LABEL="[$PY] "
    run_all
    run_fix
    run_verify_pr
    run_until
    run_ci_delegated
    cd "$REPO_ROOT" || exit 1
done
LABEL=""
wiring

echo
echo "PASS: $pass_count  FAIL: $fail_count"
[[ $fail_count == 0 ]]
