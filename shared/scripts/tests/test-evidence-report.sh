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
# 起動: bash shared/scripts/tests/test-evidence-report.sh

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red で全件の失敗を確かめられない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
ER="$REPO_ROOT/shared/scripts/evidence-report.py"
KN="$REPO_ROOT/shared/scripts/knowledge.py"
SK="$REPO_ROOT/shared/skills"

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

# ok_append: 形のそろった節を 1 つ足す（cwd の repo。成果物は a.txt）
ok_append() {  # $1=skill
    er append --skill "$1" --artifact a.txt --cmd "echo ok" --rc 0 --claim "[Read] a.txt がある（a.txt:L1）" --unverified なし
}

# ============================================================ 本体

run_all() {
    local R W S T O

    # ---------------------------------------------------- append の作成・追記（C-1）
    new_repo || return
    er append --skill ask --title "題材の名前" --artifact a.txt --no-cmd --claim "[Read] x" --unverified なし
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
    er append --skill ask --artifact a.txt --no-cmd --claim "$(printf '[Read] 1 行目\n## 偽の見出し')" --unverified なし
    assert_rc "改行の置換 rc=0" 0
    if grep -q '^## 偽の見出し' tmp/report.md; then fail "改行の置換 セルの改行が節を割った"; else pass "改行の置換 セルの改行は空白になる"; fi

    # ---------------------------------------------------- 引数不正（C-2）: その条件だけを崩す
    new_repo || return
    ok_append ask
    cp tmp/report.md "$BASE/arg.before"
    local -a bad_names=(
        "--cmd と --rc の数が違う"
        "--cmd と --no-cmd の両方"
        "--cmd も --no-cmd も無い"
        "--claim の照合度ラベルが無い"
        "--artifact が実在しない"
        "ask に --verdict"
        "review-plan に --run が無い"
        "plan-lgtm に --plan が無い"
        "verify の --head が 40 桁でない"
        "verify に --no-cmd"
        "verify の PASS で rc≠0"
        "root の外のパス"
        "知らない skill"
        "--rc が整数でない"
        "review-plan の --verdict が許す値でない"
        "ask に --artifact が無い"
        "--plan が読めない"
    )
    # 条件ごとの理由の語（どの検査が拒んだかを区別する。共通の「引数:」だけだと、別の検査で落ちても通る）
    local -a bad_words=(
        "の数が違う" "両方がある" "どちらかが要る" "照合度ラベル" "実在しない" "--verdict を持たない"
        "--plan-hash" "--plan（対象の計画）が要る" "40 桁" "--no-cmd は使えない" "PASS にしている" "repo の外"
        "知らない skill" "整数でない" "のどれか" "--artifact が要る" "読めないファイル"
    )
    local H; H="$(git rev-parse HEAD)"
    local i=0
    for args in \
        "--skill ask --artifact a.txt --cmd x --cmd y --rc 0 --claim [Read]_x" \
        "--skill ask --artifact a.txt --cmd x --rc 0 --no-cmd --claim [Read]_x" \
        "--skill ask --artifact a.txt --claim [Read]_x" \
        "--skill ask --artifact a.txt --no-cmd --claim ラベルなし" \
        "--skill ask --artifact no-such.txt --no-cmd --claim [Read]_x" \
        "--skill ask --artifact a.txt --no-cmd --claim [Read]_x --verdict LGTM" \
        "--skill review-plan --artifact a.txt --plan a.txt --plan-hash HASH --verdict LGTM --no-cmd --claim [Read]_x" \
        "--skill plan-lgtm --artifact a.txt --verdict LGTM --no-cmd --claim [Read]_x" \
        "--skill verify --head abc --verdict PASS --cmd x --rc 0 --claim [Read]_x" \
        "--skill verify --head $H --verdict PASS --no-cmd --claim [Read]_x" \
        "--skill verify --head $H --verdict PASS --cmd x --rc 1 --claim [Read]_x" \
        "--skill ask --artifact /etc/hosts --no-cmd --claim [Read]_x" \
        "--skill nosuch --artifact a.txt --no-cmd --claim [Read]_x" \
        "--skill ask --artifact a.txt --cmd x --rc zero --claim [Read]_x" \
        "--skill review-plan --artifact a.txt --plan a.txt --plan-hash HASH --run r1 --verdict OK --no-cmd --claim [Read]_x" \
        "--skill ask --no-cmd --claim [Read]_x" \
        "--skill plan-lgtm --artifact a.txt --plan no-plan.md --verdict LGTM --no-cmd --claim [Read]_x"; do
        local hash; hash="$("$PY" "$ER" hash --plan a.txt)"
        args="${args//HASH/$hash}"
        # 空白で区切って配列にする（zsh でも bash でも同じに分ける）。_ は空白に戻す
        local -a argv=()
        read -r -a argv <<<"$args"
        local j
        for j in "${!argv[@]}"; do argv[$j]="${argv[$j]//_/ }"; done
        er append "${argv[@]}"
        assert_rc "引数不正 ${bad_names[$i]} rc=2" 2
        assert_has "引数不正 ${bad_names[$i]} 理由の語" "$ERR" "引数:"
        assert_has "引数不正 ${bad_names[$i]} 条件の語" "$ERR" "${bad_words[$i]}"
        assert_same_file "引数不正 ${bad_names[$i]} ファイル不変" "$BASE/arg.before" tmp/report.md
        i=$((i + 1))
    done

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
    # 同名の回避: これから 3 秒ぶんの退避名を先に置き、どの秒に回っても衝突させる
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
    er append --skill plan-lgtm --artifact tmp/plan.md --plan tmp/plan.md --run x1 --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
    assert_rc "plan-lgtm append rc=0" 0
    er verdict --skill plan-lgtm --plan tmp/plan.md
    assert_has "verdict plan-lgtm 判定" "$OUT" "LGTM"
    sleep 1
    local t_after; t_after="$("$PY" -c 'import datetime;print(datetime.datetime.now().astimezone().isoformat(timespec="seconds"))')"
    sleep 1
    er verdict --skill plan-lgtm --plan tmp/plan.md --after "$t_after"
    assert_rc "verdict --after より前の節を数えない rc=1" 1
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
    er append --skill plan-lgtm --artifact tmp/plan.md --plan tmp/plan.md --verdict LGTM --no-cmd --claim "[Read] x" --unverified なし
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
    er append --file "$R/tmp/report.md" --skill verify --head "$H" --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify 検証役の worktree から書ける rc=0" 0
    assert_has "verify 確かめた範囲" "$(cat "$R/tmp/report.md")" "- 確かめた範囲: 節 1〜1"
    # 未追跡のファイルだけなら通る
    echo built >"$W/build.out"
    er append --file "$R/tmp/report.md" --skill verify --head "$H" --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify 未追跡のファイルだけなら通る rc=0" 0
    rm -f "$W/build.out"
    # 追跡しているファイルの変更は拒む
    cp "$R/tmp/report.md" "$BASE/vf.before"
    echo changed >"$W/a.txt"
    er append --file "$R/tmp/report.md" --skill verify --head "$H" --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
    assert_rc "verify 追跡しているファイルの変更 rc=4" 4
    assert_same_file "verify 追跡しているファイルの変更 ファイル不変" "$BASE/vf.before" "$R/tmp/report.md"
    git -C "$W" checkout -q -- a.txt
    # 検証役の HEAD が依頼と違う
    (cd "$W" && echo b >b.txt && git add b.txt && git commit -q -m b)
    er append --file "$R/tmp/report.md" --skill verify --head "$H" --verdict PASS --cmd "echo ok" --rc 0 --claim "[Read] x" --unverified なし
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
    # PASS の後にコミットする（HEAD が変わる）
    cp "$BASE/vp.good" tmp/report.md
    echo c >c.txt; git add c.txt; git commit -q -m c
    er check --verify; assert_rc "check --verify HEAD が変わった rc=1" 1; assert_has "check --verify HEAD 理由" "$OUT" "HEAD"
    # FAIL
    new_repo || return
    ok_append implement
    H="$(git rev-parse HEAD)"
    er append --skill verify --head "$H" --verdict FAIL --cmd "false" --rc 1 --claim "[Read] x" --unverified なし
    assert_rc "verify FAIL は書ける rc=0" 0
    er check --verify; assert_rc "check --verify FAIL rc=1" 1
    # 段 P の節が無い
    new_repo || return
    ok_append implement
    er check --verify; assert_rc "check --verify 段 P の節が無い rc=1" 1

    # ---------------------------------------------------- ロック（C-8）
    new_repo || return
    ok_append ask
    cp tmp/report.md "$BASE/lk.before"
    "$PY" -c '
import fcntl, sys, time
f = open(sys.argv[1], "a+")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(3)
' "$R/tmp/.report.lock" "$BASE/lk.held" &
    local holder=$!
    while [[ ! -e "$BASE/lk.held" ]]; do sleep 0.1; done
    ("$PY" "$ER" append --skill implement --artifact a.txt --no-cmd --claim "[Read] x" --unverified なし >/dev/null 2>&1) &
    local ap=$!
    sleep 1
    assert_same_file "ロック 持たれている間 append は書かない" "$BASE/lk.before" tmp/report.md
    ("$PY" "$ER" rotate >/dev/null 2>&1) &
    local rp=$!
    sleep 1
    if [[ -e tmp/report.md ]] && cmp -s "$BASE/lk.before" tmp/report.md; then pass "ロック 持たれている間 rotate も動かない"; else fail "ロック rotate が待たなかった: $(ls tmp)"; fi
    wait "$holder" "$ap" "$rp"
    # 離した後は両方とも済んでいる（順はどちらでもよいが、節は失われない）
    local all; all="$(cat tmp/report*.md)"
    assert_has "ロック 離した後に append が書いた" "$all" "## implement — "
    assert_has "ロック 離した後も前の節が残る" "$all" "## ask — "
    rm -f "$BASE/lk.held"

    # ---------------------------------------------------- summary・remote（C-9）
    new_repo || return
    ok_append implement
    er check --summary
    assert_rc "summary そろっている rc=0" 0
    assert_has "summary 工程の節の有無" "$OUT" "implement"
    assert_has "summary コマンドと終了コード" "$OUT" "echo ok"
    assert_has "summary 全文の場所" "$OUT" "tmp/report.md"
    sed -e 's/ → 終了コード 0$//' tmp/report.md >"$BASE/sm.tmp" && cp "$BASE/sm.tmp" tmp/report.md
    er check --summary
    assert_rc "summary 欠けがあると rc=1" 1
    assert_has "summary 欠けも本文に出す" "$OUT" "欠け"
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

# ============================================================ skill の配線（C-11）
# 壊れても何も失敗しない（skill の文言から CLI の呼び出しが落ちる・旧方式の判定が残る）ので、
# 最も安い独立のガードとして、正典と CLI の名前の存在と、旧方式の語の不在だけを見る。手順の中身は見ない

wiring() {
    LABEL="配線 "
    local f
    for f in ask design review-plan implement review plan-lgtm fix-lgtm-implement; do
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
    assert_has "create-pr が check --summary を回す" "$(cat "$SK/create-pr/SKILL.md")" "check --summary"
    assert_has "create-pr が check --remote を回す" "$(cat "$SK/create-pr/SKILL.md")" "check --remote"
    assert_has "create-pr の雛形に Verification" "$(cat "$SK/create-pr/reference/pr-description-template.md")" "## Verification"
    assert_has "正典がスクリプトの存在の確認を書く" "$(cat "$SK/brief/reference/report.md")" "test -f ~/.claude/scripts/evidence-report.py"
    LABEL=""
}

# ============================================================ 実行

PYS=(python3)
if [[ -x /usr/bin/python3 ]] && [[ "$(command -v python3)" != "/usr/bin/python3" ]]; then PYS+=(/usr/bin/python3); fi

for PY in "${PYS[@]}"; do
    LABEL="[$PY] "
    run_all
    cd "$REPO_ROOT" || exit 1
done
LABEL=""
wiring

echo
echo "PASS: $pass_count  FAIL: $fail_count"
[[ $fail_count == 0 ]]
