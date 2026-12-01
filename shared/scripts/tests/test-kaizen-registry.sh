#!/usr/bin/env bash
# 有効性の確認の登録簿の CLI（shared/scripts/kaizen-registry.py）と、セッション開始の表示の hook
# （shared/scripts/hook-kaizen-due.sh）の挙動テスト。正典は shared/skills/series-retro/reference/registry.md。
#
# 守りたいのは次の 4 つで、どれも壊れても何も失敗しない（読み手が黙って拾い漏らすだけ）:
# - 読み出し（due・list・表示）が登録簿を書き換えない（非公開の repo の追跡ファイルを変えない）
# - 確認日・期日切れは読むときに日付から求める（due を一度も回さなかった行も拾う）
# - 同じ登録キーの add は冪等（中断の後の再実行で重ねて登録しない）
# - --commit は登録簿のファイルだけをコミットし、同時の書き込みが互いのコミットに混ざらない
#
# git は一時ディレクトリの偽の repo だけに使う。HOME は差し替えない（mise の shim が壊れるため）。
# CLI は /usr/bin/python3（3.9）でも動かす前提なので、python3 と /usr/bin/python3 が別物なら両方で回す。
#
# 起動: bash shared/scripts/tests/test-kaizen-registry.sh

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red で全件の失敗を確かめられない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
CLI="$REPO_ROOT/shared/scripts/kaizen-registry.py"
HOOK="$REPO_ROOT/shared/scripts/hook-kaizen-due.sh"
CANON="$REPO_ROOT/shared/skills/series-retro/reference/registry.md"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

pass_count=0
fail_count=0
LABEL=""

pass() { echo -e "${GREEN}[PASS]${NC} ${LABEL}$1"; pass_count=$((pass_count + 1)); }
fail() { echo -e "${RED}[FAIL]${NC} ${LABEL}$1"; fail_count=$((fail_count + 1)); }

BASE="$(cd "$(mktemp -d)" && pwd -P)"
cleanup() { rm -rf "$BASE"; }
trap cleanup EXIT

assert_rc() {  # $1=名前 $2=期待 $3=実際 $4=出力
    if [[ "$3" == "$2" ]]; then pass "$1"; else fail "$1（rc=$3、期待 $2）: ${4:0:400}"; fi
}
assert_eq() {  # $1=名前 $2=期待 $3=実際
    if [[ "$3" == "$2" ]]; then pass "$1"; else fail "$1（「$3」、期待「$2」）"; fi
}
assert_has() {  # $1=名前 $2=出力 $3=含むべき文字列
    if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1（「$3」が無い）: ${2:0:400}"; fi
}
assert_not_has() {  # $1=名前 $2=出力 $3=含まないはずの文字列
    if [[ "$2" != *"$3"* ]]; then pass "$1"; else fail "$1（「$3」がある）: ${2:0:400}"; fi
}

kr() { "$PY" "$CLI" "$@"; }

# 登録簿の表の行（K- で始まる行）の数
row_count() {
    if [[ -f "$1" ]]; then grep -c '^| K-' "$1" || true; else echo 0; fi
}

# JSON の配列から、ID ごとの求めた状態を「K-1=確認日 K-2=待ち」の形で並べる
states_of() {  # stdin=JSON
    "$PY" -c 'import json,sys; print(" ".join("%s=%s" % (r["id"], r["state"]) for r in json.load(sys.stdin)))'
}

# H-2 型の行（区分 有効性・manual）を足す。$1=ファイル $2=キー、残りは上書きの引数
add_row() {
    local file="$1" key="$2"
    shift 2
    kr --file "$file" --today 2026-12-01 add --key "$key" --kind "引継ぎの正本が曖昧" \
        --action "同期で追跡ファイルを上書きしない" --place "この repo" --class 有効性 \
        --count "作った worktree の追跡ファイルの差分の件数" --pass "5 本で 0 件" \
        --baseline "14 件（2026-11-24）" --check-date 2026-12-08 --deadline 2027-02-24 \
        --procedure manual --source "retro.md#$key" "$@"
}

# 採否の行（チームに出した提案）を足す
add_adopt_row() {  # $1=ファイル $2=キー
    kr --file "$1" --today 2026-12-01 add --key "$2" --kind "本番への適用に期限がない" \
        --action "再判定の手順をチームの判断フローに足す提案を出す" --place "運用" --class 採否 \
        --count "提案が採られたか" --pass "採られる" --baseline なし \
        --check-date 2026-12-15 --deadline 2027-02-28 --procedure manual --source "retro.md#$2"
}

# 偽の git repo（main ブランチ・初回コミットあり）を作る。stdout にパス
make_repo() {
    local dir
    dir="$(mktemp -d "$BASE/repo.XXXXXX")"
    git -C "$dir" init -q -b main
    git -C "$dir" config user.name test
    git -C "$dir" config user.email test@example.invalid
    echo seed > "$dir/seed.txt"
    git -C "$dir" add seed.txt
    git -C "$dir" commit -q -m seed
    echo "$dir"
}

# ============================================================ 正典との一致

run_canon_tests() {
    local want got
    # 正典の「### 列」の表の 1 列目（見出しと区切りの行を除く）
    want="$(awk '/^### 列/{f=1;next} f&&/^## /{f=0} f&&/^\| /{print}' "$CANON" \
        | sed -n '2,$p' | awk -F'|' '{gsub(/^ +| +$/,"",$2); print $2}' | paste -sd, -)"
    got="$(kr columns 2>&1)"
    assert_eq "C-1 CLI の列の並びが正典の列の表と一致する" "$want" "$got"
}

# ============================================================ add・check

run_add_tests() {
    local d f out rc
    d="$BASE/add-$run_no"; mkdir -p "$d"; f="$d/registry.md"

    out="$(add_row "$f" R-1@t 2>&1)"; rc=$?
    assert_rc "A-1 ファイルが無くても add が作る" 0 "$rc" "$out"
    assert_eq "A-1 最初の ID は K-1" "K-1" "$out"
    out="$(add_adopt_row "$f" R-2@t 2>&1)"
    assert_eq "A-2 次の ID は K-2" "K-2" "$out"
    out="$(add_row "$f" R-3@t --kind "検査の開始が遅い" 2>&1)"
    assert_eq "A-3 3 件目は K-3" "K-3" "$out"
    out="$(kr --file "$f" check 2>&1)"; rc=$?
    assert_rc "A-4 3 件を足した登録簿は check が通る" 0 "$rc" "$out"
    assert_has "A-4 frontmatter の type" "$(head -3 "$f")" "type: Kaizen Registry"

    # 冪等: 同じキー・同じ中身 → 同じ ID、行は増えない
    out="$(add_row "$f" R-1@t 2>&1)"; rc=$?
    assert_rc "A-5 同じキーの add は rc=0" 0 "$rc" "$out"
    assert_eq "A-5 同じキーの add は既存の ID を返す" "K-1" "$out"
    assert_eq "A-5 行は 3 のまま" "3" "$(row_count "$f")"
    # 同じキー・違う中身 → rc=3
    out="$(add_row "$f" R-1@t --pass "5 本で 1 件以下" 2>&1)"; rc=$?
    assert_rc "A-6 中身の違う同じキーは rc=3" 3 "$rc" "$out"
    assert_has "A-6 理由は「既にある:」で違う列を名指す" "$out" "既にある:"
    assert_has "A-6 違う列（合格の線）を出す" "$out" "合格の線"

    # 引数の検査
    out="$(add_row "$f" R-9@t --deadline 2027-03-02 2>&1)"; rc=$?
    assert_rc "A-7 期日が登録日から 3 か月を超えると rc=2" 2 "$rc" "$out"
    assert_has "A-7 理由に期日の上限" "$out" "3 か月"
    out="$(add_row "$f" R-9@t --deadline 2027-03-01 2>&1)"; rc=$?
    assert_rc "A-8 期日がちょうど 3 か月後なら通る" 0 "$rc" "$out"
    out="$(add_row "$f" R-10@t --check-date 2027-03-01 --deadline 2027-02-01 2>&1)"; rc=$?
    assert_rc "A-9 確認日が期日より後は rc=2" 2 "$rc" "$out"
    assert_has "A-9 理由に確認日" "$out" "確認日"
    out="$(add_row "$f" R-10@t --procedure "script:$d/no-such-script.sh" 2>&1)"; rc=$?
    assert_rc "A-10 script: のパスが無いと rc=2" 2 "$rc" "$out"
    assert_has "A-10 理由に手順" "$out" "手順"
    out="$(add_row "$f" R-10@t --action "a|b" 2>&1)"; rc=$?
    assert_rc "A-11 セルに | を書くと rc=2" 2 "$rc" "$out"
    out="$(add_row "$f" R-10@t --class 様子見 2>&1)"; rc=$?
    assert_rc "A-12 区分が 有効性・採否 以外は rc=2" 2 "$rc" "$out"
    out="$(add_row "$f" R-10@t --check-date 2026-13-01 2>&1)"; rc=$?
    assert_rc "A-13 日付の形が崩れていると rc=2" 2 "$rc" "$out"
    assert_eq "A-14 拒んだ add は行を足さない" "4" "$(row_count "$f")"

    # check の欠け: 列を 1 つ落とした表
    cp "$f" "$d/broken.md"
    "$PY" - "$d/broken.md" <<'PY'
import sys
p = sys.argv[1]
lines = open(p, encoding="utf-8").read().split("\n")
out = []
for line in lines:
    if line.startswith("|"):
        cells = line.split("|")
        del cells[3]  # 「種類」の列を落とす
        line = "|".join(cells)
    out.append(line)
open(p, "w", encoding="utf-8").write("\n".join(out))
PY
    out="$(kr --file "$d/broken.md" check 2>&1)"; rc=$?
    assert_rc "A-15 列の欠けた表は check が rc=1" 1 "$rc" "$out"
    assert_has "A-15 理由は「欠け:」" "$out" "欠け:"
}

# ============================================================ 置き場

run_place_tests() {
    local d out rc
    d="$BASE/place-$run_no"; mkdir -p "$d"
    out="$(env -u KAIZEN_REGISTRY "$PY" "$CLI" due 2>&1)"; rc=$?
    assert_rc "P-1 KAIZEN_REGISTRY 未設定で --file も無ければ rc=4" 4 "$rc" "$out"
    assert_has "P-1 理由は「前提:」" "$out" "前提:"
    out="$(KAIZEN_REGISTRY="$d/no-such-dir/registry.md" "$PY" "$CLI" due 2>&1)"; rc=$?
    assert_rc "P-2 指す先のディレクトリが無ければ rc=4" 4 "$rc" "$out"
    out="$(KAIZEN_REGISTRY="$d/registry.md" "$PY" "$CLI" due --json 2>&1)"; rc=$?
    assert_rc "P-3 ディレクトリがありファイルが無ければ空の登録簿（rc=0）" 0 "$rc" "$out"
    assert_eq "P-3 空の配列" "[]" "$out"
    KAIZEN_REGISTRY="$d/registry.md" "$PY" "$CLI" --today 2026-12-01 add --key R-1@env --kind k --action a \
        --place p --class 有効性 --count c --pass p --baseline "0（2026-12-01）" --check-date 2026-12-02 \
        --deadline 2026-12-31 --procedure manual --source s >/dev/null 2>&1
    assert_eq "P-4 KAIZEN_REGISTRY の指す先に書く" "1" "$(row_count "$d/registry.md")"
    out="$(KAIZEN_REGISTRY="$d/other.md" "$PY" "$CLI" --file "$d/registry.md" --today 2026-12-03 due --json 2>&1 | states_of)"
    assert_eq "P-5 --file が KAIZEN_REGISTRY より優先" "K-1=確認日" "$out"
}

# ============================================================ 読み出しの状態（求めた状態と、書き換えないこと）

run_read_tests() {
    local d f out before
    d="$BASE/read-$run_no"; mkdir -p "$d"; f="$d/registry.md"
    add_row "$f" R-1@t >/dev/null                                   # 確認日 12-08・期日 02-24
    add_row "$f" R-2@t --check-date 2026-12-20 --deadline 2027-01-10 >/dev/null
    add_row "$f" R-3@t --check-date 2026-12-02 --deadline 2026-12-05 >/dev/null
    before="$d/before.md"; cp "$f" "$before"

    out="$(kr --file "$f" --today 2026-12-07 due --json | states_of)"
    assert_eq "R-1 確認日の前の行は due に出ず、期日を過ぎた行は期日切れ" "K-3=期日切れ" "$out"
    out="$(kr --file "$f" --today 2026-12-08 due --json | states_of)"
    assert_eq "R-2 確認日の当日は確認日" "K-1=確認日 K-3=期日切れ" "$out"
    out="$(kr --file "$f" --today 2026-12-07 list --json | states_of)"
    assert_eq "R-3 list は待ちも含めて求めた状態を出す" "K-1=待ち K-2=待ち K-3=期日切れ" "$out"
    out="$(kr --file "$f" --today 2027-01-11 list --state 期日切れ --json | states_of)"
    assert_eq "R-4 --state で絞る" "K-2=期日切れ K-3=期日切れ" "$out"
    if cmp -s "$before" "$f"; then pass "R-5 due・list の後も登録簿は 1 バイトも変わらない"
    else fail "R-5 due・list が登録簿を書き換えた: $(diff "$before" "$f" | head -6)"; fi
    assert_has "R-6 ファイルの状態は待ちのまま（求めた状態を書かない）" "$(grep '^| K-3' "$f")" "| 待ち |"

    # due を一度も回さずに日付だけを進めても、次の振り返りが拾う
    out="$(kr --file "$f" --today 2026-12-21 list --unreviewed --json | states_of)"
    assert_eq "R-7 due を回さなくても --unreviewed が確認日・期日切れを拾う" "K-1=確認日 K-2=確認日 K-3=期日切れ" "$out"
    assert_eq "R-8 --key で登録キーから引く（日付は今日）" "K-2=待ち" "$(kr --file "$f" --today 2026-12-01 list --key R-2@t --json | states_of)"

    # 見直し: 取り上げた行は --unreviewed に出ない
    out="$(kr --file "$f" --today 2026-12-21 record --id K-3 --reviewed-by sample-series 2>&1)"
    assert_has "R-9 見直しの列に slug と日付" "$(grep '^| K-3' "$f")" "sample-series 2026-12-21"
    out="$(kr --file "$f" --today 2026-12-21 list --unreviewed --json | states_of)"
    assert_eq "R-10 見直しを書いた行は --unreviewed に出ない" "K-1=確認日 K-2=確認日" "$out"
}

# ============================================================ record

run_record_tests() {
    local d f out rc
    d="$BASE/record-$run_no"; mkdir -p "$d"; f="$d/registry.md"
    add_row "$f" R-1@t >/dev/null
    add_adopt_row "$f" R-2@t >/dev/null
    add_row "$f" R-3@t >/dev/null

    out="$(kr --file "$f" --today 2026-12-10 record --id K-1 --verdict 合格 --value "15 本で 0 件" --by owner 2>&1)"; rc=$?
    assert_rc "D-1 有効性の行に合格を書く" 0 "$rc" "$out"
    assert_eq "D-1 状態が合格" "K-1=合格" "$(kr --file "$f" --today 2026-12-10 list --key R-1@t --json | states_of)"
    assert_has "D-1 結果に値・日付・測った人" "$(grep '^| K-1' "$f")" "15 本で 0 件（2026-12-10・owner）"
    out="$(kr --file "$f" --today 2026-12-10 record --id K-1 --verdict 不合格 --value x --by owner 2>&1)"; rc=$?
    assert_rc "D-2 結果のある行への record は rc=3" 3 "$rc" "$out"
    out="$(kr --file "$f" --today 2026-12-10 record --id K-2 --verdict 合格 --value x --by owner 2>&1)"; rc=$?
    assert_rc "D-3 採否の行に --verdict は rc=2" 2 "$rc" "$out"
    out="$(kr --file "$f" --today 2026-12-10 record --id K-1 --adopted yes --value x --by owner 2>&1)"; rc=$?
    assert_rc "D-4 有効性の行に --adopted は rc=2" 2 "$rc" "$out"
    out="$(kr --file "$f" --today 2026-12-16 record --id K-2 --adopted no --value "見送りと回答" --by owner 2>&1)"; rc=$?
    assert_rc "D-5 採否の行に不採用を書く" 0 "$rc" "$out"
    out="$(kr --file "$f" --today 2026-12-16 list --unreviewed --json | states_of)"
    assert_eq "D-6 不採用と確認日の行を次の振り返りが拾い、合格は拾わない" "K-2=不採用 K-3=確認日" "$out"
    out="$(kr --file "$f" record --id K-99 --verdict 合格 --value x --by owner 2>&1)"; rc=$?
    assert_rc "D-7 無い ID は rc=1" 1 "$rc" "$out"
    out="$(kr --file "$f" record --id K-3 --value x --by owner 2>&1)"; rc=$?
    assert_rc "D-8 有効性の行で --verdict が無いと rc=2" 2 "$rc" "$out"
}

# ============================================================ script の契約（Kaka が回す手順）

# Kaka と同じ手順: due --json の script: の行を回し、0 → 合格・1 → 不合格・それ以外 → 記録しない
kaka_round() {  # $1=ファイル $2=今日。record の失敗は KAKA_FAILS に数える
    local file="$1" today="$2" id proc rc out value verdict
    KAKA_FAILS=0
    while IFS=$'\t' read -r id proc; do
        [[ "$proc" == script:* ]] || continue
        # スクリプトは 1 回だけ回し、出力と rc を同じ実行から取る（状態を持つ計測を 2 回回さない）
        out="$(bash -c "${proc#script:}" 2>/dev/null)"; rc=$?
        value="${out%%$'\n'*}"
        case "$rc" in
            0) verdict=合格 ;;
            1) verdict=不合格 ;;
            *) continue ;;
        esac
        kr --file "$file" --today "$today" record --id "$id" --verdict "$verdict" --value "$value" --by kaka >/dev/null 2>&1 \
            || KAKA_FAILS=$((KAKA_FAILS + 1))
    done < <(kr --file "$file" --today "$today" due --json \
        | "$PY" -c 'import json,sys; [print("%s\t%s" % (r["id"], r["procedure"])) for r in json.load(sys.stdin)]')
}

run_script_tests() {
    local d f s out
    d="$BASE/script-$run_no"; mkdir -p "$d"; f="$d/registry.md"
    for s in 0 1 2; do
        printf '#!/bin/bash\necho "measured-%s"\nexit %s\n' "$s" "$s" > "$d/m$s.sh"
        chmod +x "$d/m$s.sh"
        add_row "$f" "R-$s@s" --procedure "script:$d/m$s.sh" >/dev/null
    done
    kaka_round "$f" 2026-12-08
    assert_eq "S-1 record はどれも失敗しない" "0" "$KAKA_FAILS"
    out="$(kr --file "$f" --today 2026-12-08 list --json | states_of)"
    assert_eq "S-1 スクリプトの 0・1・それ以外が 合格・不合格・待ち（記録しない）になる" "K-1=合格 K-2=不合格 K-3=確認日" "$out"
    assert_has "S-2 結果に標準出力の 1 行目" "$(grep '^| K-1' "$f")" "measured-0"
}

# ============================================================ 同時の add

run_concurrent_tests() {
    local d f i
    d="$BASE/conc-$run_no"; mkdir -p "$d"; f="$d/registry.md"
    for i in 1 2 3 4 5 6; do
        add_row "$f" "R-$i@c" >/dev/null 2>&1 &
    done
    wait
    assert_eq "N-1 同時に 6 つ add しても行が欠けない" "6" "$(row_count "$f")"
    assert_eq "N-1 ID が重ならない" "6" "$(grep -o '^| K-[0-9]*' "$f" | sort -u | wc -l | tr -d ' ')"
}

# ============================================================ --commit

run_commit_tests() {
    local repo f out rc c
    repo="$(make_repo)"; f="$repo/registry.md"

    out="$(add_row "$f" R-1@g --commit 2>&1)"; rc=$?
    assert_rc "G-1 add --commit が通る" 0 "$rc" "$out"
    assert_eq "G-1 コミットは登録簿のファイルだけ" "registry.md" "$(git -C "$repo" show --name-only --format= HEAD)"
    assert_eq "G-1 作業ツリーはきれい" "" "$(git -C "$repo" status --porcelain)"

    # ほかの staged の変更があると、書き換えもしない
    echo other > "$repo/other.txt"; git -C "$repo" add other.txt
    cp "$f" "$repo/before.md"
    out="$(add_row "$f" R-2@g --commit 2>&1)"; rc=$?
    assert_rc "G-2 ほかの staged の変更があると rc=4" 4 "$rc" "$out"
    assert_has "G-2 理由は「前提:」" "$out" "前提:"
    if cmp -s "$repo/before.md" "$f"; then pass "G-2 登録簿は書き換えない"; else fail "G-2 登録簿を書き換えた"; fi
    git -C "$repo" reset -q other.txt; rm -f "$repo/other.txt" "$repo/before.md"

    # KAIZEN_REGISTRY_BRANCH と違うブランチ（別の repo で。ブランチを戻すと登録簿の中身も戻るため）
    local repo2
    repo2="$(make_repo)"
    git -C "$repo2" switch -q -c topic
    out="$(add_row "$repo2/registry.md" R-3@g --commit 2>&1)"; rc=$?
    assert_rc "G-3 KAIZEN_REGISTRY_BRANCH（既定 main）と違うブランチは rc=4" 4 "$rc" "$out"
    assert_eq "G-3 書き換えもしない" "0" "$(row_count "$repo2/registry.md")"
    out="$(KAIZEN_REGISTRY_BRANCH=topic add_row "$repo2/registry.md" R-3@g --commit 2>&1)"; rc=$?
    assert_rc "G-4 KAIZEN_REGISTRY_BRANCH で別のブランチを指せる" 0 "$rc" "$out"
    # origin/HEAD の無い repo（偽の repo には origin が無い）でも main で通ったことは G-1 が見ている

    # コミットの失敗 → ファイルは残り未コミット → 同じキーでやり直すとコミットだけやり直す
    printf '#!/bin/sh\nexit 1\n' > "$repo/.git/hooks/pre-commit"; chmod +x "$repo/.git/hooks/pre-commit"
    out="$(add_row "$f" R-5@g --commit 2>/dev/null)"; rc=$?
    assert_rc "G-5 コミットに失敗すると rc=4" 4 "$rc" "$out"
    assert_eq "G-5 失敗しても ID を stdout に出す" "K-2" "$out"
    assert_has "G-5 ファイルは書き換わり未コミット" "$(git -C "$repo" status --porcelain)" "registry.md"
    rm -f "$repo/.git/hooks/pre-commit"
    out="$(add_row "$f" R-5@g --commit 2>&1)"; rc=$?
    assert_rc "G-6 同じキーのやり直しは rc=0" 0 "$rc" "$out"
    assert_eq "G-6 同じ ID" "K-2" "$out"
    assert_eq "G-6 行は 1 つのまま（2 行）" "2" "$(row_count "$f")"
    assert_eq "G-6 コミットされて作業ツリーがきれい" "" "$(git -C "$repo" status --porcelain)"

    # 同時の add --commit: 各コミットに自分の行だけが入る
    add_row "$f" R-6@g --commit >/dev/null 2>&1 &
    add_row "$f" R-7@g --commit >/dev/null 2>&1 &
    wait
    assert_eq "G-7 同時の add --commit で行が欠けない" "4" "$(row_count "$f")"
    for c in HEAD HEAD~1; do
        assert_eq "G-7 コミット $c が足した行は 1 つだけ" "1" \
            "$(git -C "$repo" show "$c" -- registry.md | grep -c '^+| K-')"
    done
    assert_eq "G-7 作業ツリーはきれい" "" "$(git -C "$repo" status --porcelain)"

    # record --commit
    out="$(kr --file "$f" --today 2026-12-10 record --id K-1 --verdict 合格 --value "0 件" --by owner --commit 2>&1)"; rc=$?
    assert_rc "G-8 record --commit が通る" 0 "$rc" "$out"
    assert_eq "G-8 record も登録簿だけをコミット" "registry.md" "$(git -C "$repo" show --name-only --format= HEAD)"
}

# ============================================================ セッション開始の表示の hook

run_hook_tests() {
    local d f out rc today check deadline before
    d="$BASE/hook-$run_no"; mkdir -p "$d"; f="$d/registry.md"
    today="$("$PY" -c 'import datetime; print(datetime.date.today().isoformat())')"
    deadline="$("$PY" -c 'import datetime; print((datetime.date.today()+datetime.timedelta(days=30)).isoformat())')"
    check="$("$PY" -c 'import datetime; print((datetime.date.today()+datetime.timedelta(days=7)).isoformat())')"
    local claude_in='{"session_id":"s","hook_event_name":"SessionStart","source":"startup","cwd":"/tmp"}'
    local codex_in='{"session_id":"s","turn_id":"t","hook_event_name":"SessionStart","cwd":"/tmp"}'

    # 届いた行が無い（確認日が 7 日後）→ 何も出さない
    "$PY" "$CLI" --file "$f" add --key R-1@h --kind k --action "まだ先の処置" --place p --class 有効性 \
        --count c --pass p --baseline "0（${today}）" --check-date "$check" --deadline "$deadline" \
        --procedure manual --source s >/dev/null
    out="$(echo "$claude_in" | KAIZEN_REGISTRY="$f" bash "$HOOK" 2>&1)"; rc=$?
    assert_rc "H-1 届いた行が無いときも rc=0" 0 "$rc" "$out"
    assert_eq "H-1 届いた行が無ければ何も出さない" "" "$out"

    # 届いた行がある → additionalContext に件数と ID・処置・何を数えるか
    "$PY" "$CLI" --file "$f" add --key R-2@h --kind k --action "同期で上書きしない" --place p --class 有効性 \
        --count "追跡ファイルの差分" --pass p --baseline "14（${today}）" --check-date "$today" --deadline "$deadline" \
        --procedure manual --source s >/dev/null
    before="$d/before.md"; cp "$f" "$before"
    for input in "$claude_in" "$codex_in"; do
        out="$(echo "$input" | KAIZEN_REGISTRY="$f" bash "$HOOK" 2>/dev/null)"; rc=$?
        assert_rc "H-2 届いた行があっても rc=0" 0 "$rc" "$out"
        assert_has "H-2 SessionStart の additionalContext を返す" "$out" '"hookEventName": "SessionStart"'
        assert_has "H-2 届いた行の ID と処置" "$out" "K-2"
        assert_has "H-2 何を数えるか" "$out" "追跡ファイルの差分"
        assert_not_has "H-2 まだ先の行は出さない" "$out" "まだ先の処置"
        assert_has "H-2 record の案内" "$out" "kaizen-registry.py record"
    done
    if cmp -s "$before" "$f"; then pass "H-3 表示の hook は登録簿を書き換えない"
    else fail "H-3 表示の hook が登録簿を書き換えた"; fi

    # 置き場が無い・壊れた登録簿
    out="$(echo "$claude_in" | env -u KAIZEN_REGISTRY bash "$HOOK" 2>&1)"; rc=$?
    assert_rc "H-4 KAIZEN_REGISTRY 未設定でも rc=0" 0 "$rc" "$out"
    assert_eq "H-4 KAIZEN_REGISTRY 未設定なら何も出さない" "" "$out"
    out="$(echo "$claude_in" | KAIZEN_REGISTRY="$d/no-dir/registry.md" bash "$HOOK" 2>&1)"; rc=$?
    assert_rc "H-5 指す先のディレクトリが無くても rc=0" 0 "$rc" "$out"
    assert_eq "H-5 指す先のディレクトリが無ければ何も出さない" "" "$out"
    printf -- '---\ntype: Kaizen Registry\n---\n# x\n\n## 行\n\n| ID | 壊れた |\n|---|---|\n| K-1 | x |\n' > "$d/broken.md"
    out="$(echo "$claude_in" | KAIZEN_REGISTRY="$d/broken.md" bash "$HOOK" 2>/dev/null)"; rc=$?
    assert_rc "H-6 壊れた登録簿でも rc=0" 0 "$rc" "$out"
    assert_has "H-6 壊れた登録簿は「読めない」の 1 行を出す（黙って 0 件にしない）" "$out" "読めない"
    # 読めない実ファイル（不正な UTF-8）は「読めない」を出す
    cp "$f" "$d/badutf8.md"; printf '\xff\xfe\n' >> "$d/badutf8.md"
    out="$(echo "$claude_in" | KAIZEN_REGISTRY="$d/badutf8.md" bash "$HOOK" 2>/dev/null)"; rc=$?
    assert_rc "H-8 不正な UTF-8 の登録簿でも rc=0" 0 "$rc" "$out"
    assert_has "H-8 不正な UTF-8 の登録簿は「読めない」を出す" "$out" "読み取りに失敗"
    # CLI の想定外の失敗（rc=5）は登録簿のせいと言えないので黙る（偽の CLI を hook の隣に置いたコピーで）
    mkdir -p "$d/fakecli"; cp "$HOOK" "$d/fakecli/hook-kaizen-due.sh"
    printf 'import sys\nprint("x")\nsys.exit(5)\n' > "$d/fakecli/kaizen-registry.py"
    out="$(echo "$claude_in" | KAIZEN_REGISTRY="$f" bash "$d/fakecli/hook-kaizen-due.sh" 2>&1)"; rc=$?
    assert_rc "H-9 CLI が rc=5 で落ちても rc=0" 0 "$rc" "$out"
    assert_eq "H-9 CLI が rc=5 で落ちたら何も出さない" "" "$out"
    # CDPATH があっても、相対パスでの起動で届いた行が出る
    out="$(cd "$REPO_ROOT/shared" && echo "$claude_in" | CDPATH=. KAIZEN_REGISTRY="$f" bash scripts/hook-kaizen-due.sh 2>/dev/null)"
    assert_has "H-10 CDPATH=. の相対パスの起動でも届いた行が出る" "$out" "K-2"

    # python3 だけが無い PATH（hook が使う cat・dirname はある）で、command -v python3 の分岐を通す
    mkdir -p "$d/nopy"
    ln -sf "$(command -v cat)" "$d/nopy/cat"; ln -sf "$(command -v dirname)" "$d/nopy/dirname"
    out="$(echo "$claude_in" | KAIZEN_REGISTRY="$f" PATH="$d/nopy" /bin/bash "$HOOK" 2>&1)"; rc=$?
    assert_rc "H-7 python3 が見つからなくても rc=0" 0 "$rc" "$out"
    assert_eq "H-7 python3 が見つからなければ何も出さない" "" "$out"
}

# ============================================================ 読み込みの検証（壊れた表を書き戻さない）

# 登録簿の行のセルを 1 つ書き換える。$1=ファイル $2=ID $3=列名 $4=値
set_cell() {
    "$PY" - "$1" "$2" "$3" "$4" <<'PY'
import sys
p, rid, col, val = sys.argv[1:5]
lines = open(p, encoding="utf-8").read().split("\n")
header = None
for i, ln in enumerate(lines):
    if not ln.startswith("|"):
        continue
    cells = [c.strip() for c in ln.strip().strip("|").split("|")]
    if header is None:
        header = cells
        continue
    if cells[0] == rid:
        cells[header.index(col)] = val
        lines[i] = "| " + " | ".join(cells) + " |"
open(p, "w", encoding="utf-8").write("\n".join(lines))
PY
}

run_structure_tests() {
    local d f out rc
    d="$BASE/struct-${run_no}"; mkdir -p "$d"

    # 区切り行の欠けた 1 件入りの登録簿
    f="$d/nosep.md"; add_row "$f" R-1@x >/dev/null
    grep -v '^|---' "$f" > "$d/tmp.md" && mv "$d/tmp.md" "$f"; cp "$f" "$d/before.md"
    out="$(kr --file "$f" check 2>&1)"; rc=$?
    assert_rc "V-1 区切り行の欠けた登録簿は check が rc=1" 1 "$rc" "$out"
    assert_has "V-1 理由は区切り行" "$out" "区切り行"
    out="$(add_row "$f" R-2@x 2>&1)"; rc=$?
    assert_rc "V-2 区切り行の欠けた登録簿への add は rc=1" 1 "$rc" "$out"
    if cmp -s "$d/before.md" "$f"; then pass "V-2 元のファイルは変わらない"; else fail "V-2 元のファイルを書き換えた"; fi

    # 表の後ろの注記
    f="$d/note.md"; add_row "$f" R-1@x >/dev/null
    printf '\nメモ: 手で足した注記\n' >> "$f"; cp "$f" "$d/before.md"
    out="$(kr --file "$f" check 2>&1)"; rc=$?
    assert_rc "V-3 表の後ろに注記がある登録簿は check が rc=1" 1 "$rc" "$out"
    assert_has "V-3 理由は表の外の行" "$out" "表の外"
    out="$(kr --file "$f" --today 2026-12-10 record --id K-1 --verdict 合格 --value v --by owner 2>&1)"; rc=$?
    assert_rc "V-4 注記のある登録簿への record は rc=1" 1 "$rc" "$out"
    if cmp -s "$d/before.md" "$f"; then pass "V-4 注記は消えない"; else fail "V-4 注記のある登録簿を書き換えた"; fi
    f="$d/blank.md"; add_row "$f" R-1@x >/dev/null; printf '\n\n' >> "$f"
    out="$(kr --file "$f" check 2>&1)"; rc=$?
    assert_rc "V-5 表の後ろが空行だけなら通る" 0 "$rc" "$out"

    # 保存済みの日付の異常: check と due の両方が rc=1
    local case_ val
    for case_ in "期日=2027-02-30" "確認日=2027-02-25" "確認日=２０２６-12-08"; do
        f="$d/date-${run_no}-$(printf '%s' "$case_" | cksum | cut -d' ' -f1).md"
        add_row "$f" R-1@x >/dev/null
        set_cell "$f" K-1 "${case_%%=*}" "${case_#*=}"
        out="$(kr --file "$f" check 2>&1)"; rc=$?
        assert_rc "V-6 保存済みの ${case_} は check が rc=1" 1 "$rc" "$out"
        out="$(kr --file "$f" --today 2027-03-10 due --json 2>&1)"; rc=$?
        assert_rc "V-6 保存済みの ${case_} は due も rc=1（黙って待ち・期日切れにしない）" 1 "$rc" "$out"
    done

    # 手で書いた「採否＋script:」の行
    f="$d/adopt-script.md"; add_adopt_row "$f" R-1@x >/dev/null
    set_cell "$f" K-1 手順 "script:/bin/true"
    out="$(kr --file "$f" check 2>&1)"; rc=$?
    assert_rc "V-7 手で書いた採否＋script: の行は check が rc=1" 1 "$rc" "$out"
    assert_has "V-7 理由は採否と script" "$out" "採否"

    # 読めない登録簿は理由つきの rc=1（rc=5 にしない）
    f="$d/badutf8.md"; add_row "$f" R-1@x >/dev/null; printf '\xff\xfe\n' >> "$f"
    out="$(kr --file "$f" check 2>&1)"; rc=$?
    assert_rc "V-8 不正な UTF-8 の登録簿は check が rc=1" 1 "$rc" "$out"
    assert_has "V-8 理由は読み取りの失敗" "$out" "読み取りに失敗"
    f="$d/noperm.md"; add_row "$f" R-1@x >/dev/null; chmod 000 "$f"
    out="$(kr --file "$f" check 2>&1)"; rc=$?
    assert_rc "V-9 読み取り権限の無い登録簿は check が rc=1" 1 "$rc" "$out"
    chmod 600 "$f"

    # 権限: 新しいファイルは 0600、既存の 0644 は保つ
    f="$d/perm-new.md"; add_row "$f" R-1@x >/dev/null
    assert_eq "V-10 新しく作った登録簿は 0600" "600" "$(stat -f '%Lp' "$f")"
    chmod 644 "$f"; add_row "$f" R-2@x >/dev/null
    assert_eq "V-11 既存の 0644 は書き戻しの後も 0644" "644" "$(stat -f '%Lp' "$f")"
}

# ============================================================ やり直しと引数の組み合わせ

run_retry_tests() {
    local repo f out rc
    repo="$(make_repo)"; f="$repo/registry.md"
    add_row "$f" R-1@r --commit >/dev/null 2>&1

    # record --commit の失敗 → 別の日に同じ引数でやり直す
    printf '#!/bin/sh\nexit 1\n' > "$repo/.git/hooks/pre-commit"; chmod +x "$repo/.git/hooks/pre-commit"
    out="$(kr --file "$f" --today 2026-12-10 record --id K-1 --verdict 合格 --value "0 件" --by owner --commit 2>&1)"; rc=$?
    assert_rc "Y-1 record のコミットに失敗すると rc=4" 4 "$rc" "$out"
    assert_has "Y-1 結果は書かれて未コミット" "$(git -C "$repo" status --porcelain)" "registry.md"
    rm -f "$repo/.git/hooks/pre-commit"
    # ほかの staged の変更がある間は、やり直しでもコミットしない
    echo other > "$repo/other.txt"; git -C "$repo" add other.txt
    out="$(kr --file "$f" --today 2026-12-11 record --id K-1 --verdict 合格 --value "0 件" --by owner --commit 2>&1)"; rc=$?
    assert_rc "Y-2 やり直しでも precheck が効く（ほかの staged で rc=4）" 4 "$rc" "$out"
    git -C "$repo" reset -q other.txt; rm -f "$repo/other.txt"
    out="$(kr --file "$f" --today 2026-12-11 record --id K-1 --verdict 合格 --value "0 件" --by owner --commit 2>&1)"; rc=$?
    assert_rc "Y-3 同じ引数のやり直しは rc=0" 0 "$rc" "$out"
    assert_eq "Y-3 コミットされて作業ツリーがきれい" "" "$(git -C "$repo" status --porcelain)"
    assert_has "Y-3 結果の日付は最初の日のまま" "$(grep '^| K-1' "$f")" "0 件（2026-12-10・owner）"
    out="$(kr --file "$f" --today 2026-12-11 record --id K-1 --verdict 不合格 --value "0 件" --by owner 2>&1)"; rc=$?
    assert_rc "Y-4 違う判定での再実行は rc=3" 3 "$rc" "$out"
    out="$(kr --file "$f" --today 2026-12-11 record --id K-1 --verdict 合格 --value "1 件" --by owner 2>&1)"; rc=$?
    assert_rc "Y-5 違う値での再実行は rc=3" 3 "$rc" "$out"

    # 測った人の禁止文字
    add_row "$f" R-2@r --commit >/dev/null 2>&1
    out="$(kr --file "$f" --today 2026-12-10 record --id K-2 --verdict 合格 --value v --by "B（2026-12-01・C" 2>&1)"; rc=$?
    assert_rc "Y-6 測った人に（・を含めると rc=2" 2 "$rc" "$out"
    assert_has "Y-6 理由は測った人" "$out" "測った人"

    # 見直しのやり直し
    out="$(kr --file "$f" --today 2026-12-10 record --id K-2 --reviewed-by s1 --commit 2>&1)"; rc=$?
    assert_rc "Y-7 見直しを書く" 0 "$rc" "$out"
    out="$(kr --file "$f" --today 2026-12-12 record --id K-2 --reviewed-by s1 --commit 2>&1)"; rc=$?
    assert_rc "Y-8 同じ slug の見直しのやり直しは rc=0" 0 "$rc" "$out"
    assert_has "Y-8 見直しの日付は最初の日のまま" "$(grep '^| K-2' "$f")" "s1 2026-12-10"
    out="$(kr --file "$f" --today 2026-12-12 record --id K-2 --reviewed-by s2 2>&1)"; rc=$?
    assert_rc "Y-9 違う slug での見直しの上書きは rc=3" 3 "$rc" "$out"
    out="$(kr --file "$f" --today 2026-12-12 record --id K-2 --reviewed-by s1 --verdict 合格 2>&1)"; rc=$?
    assert_rc "Y-10 --reviewed-by と --verdict の併用は rc=2" 2 "$rc" "$out"
    assert_has "Y-10 理由に併用の引数" "$out" "--verdict"

    # 採否＋script: の add は、ほかの引数を完全にそろえて区分の組み合わせだけを崩す
    printf '#!/bin/sh\nexit 0\n' > "$repo/m.sh"; chmod +x "$repo/m.sh"
    out="$(kr --file "$f" --today 2026-12-01 add --key R-9@r --kind k --action a --place p --class 採否 \
        --count c --pass p --baseline なし --check-date 2026-12-15 --deadline 2027-02-28 \
        --procedure "script:$repo/m.sh" --source s 2>&1)"; rc=$?
    assert_rc "Y-11 採否の行に script: の手順は rc=2" 2 "$rc" "$out"
    assert_has "Y-11 理由は区分と手順の組み合わせ" "$out" "区分 採否"
    out="$(kr --file "$f" --today 2026-12-01 add --key R-9@r --kind k --action a --place p --class 有効性 \
        --count c --pass p --baseline "0（2026-12-01）" --check-date 2026-12-15 --deadline 2027-02-28 \
        --procedure "script:$repo/m.sh" --source s 2>&1)"; rc=$?
    assert_rc "Y-12 同じ引数で区分が有効性なら通る" 0 "$rc" "$out"
}

# ============================================================ 見直し済みの行・境界

run_due_boundary_tests() {
    local d f out
    d="$BASE/due-${run_no}"; mkdir -p "$d"; f="$d/registry.md"
    add_row "$f" R-1@b --check-date 2026-12-02 --deadline 2026-12-05 >/dev/null
    add_row "$f" R-2@b --check-date 2026-12-02 --deadline 2026-12-05 >/dev/null
    out="$(kr --file "$f" --today 2026-12-05 due --json | states_of)"
    assert_eq "B-1 期日の当日は確認日（期日切れではない）" "K-1=確認日 K-2=確認日" "$out"
    kr --file "$f" --today 2026-12-06 record --id K-1 --reviewed-by s >/dev/null
    out="$(kr --file "$f" --today 2026-12-06 due --json | states_of)"
    assert_eq "B-2 見直し済みの期日切れの行は due に出ない" "K-2=期日切れ" "$out"
    out="$(kr --file "$f" --today 2026-12-06 list --json | states_of)"
    assert_eq "B-3 list には見直し済みの行も出る" "K-1=期日切れ K-2=期日切れ" "$out"

    # 月末からの 3 か月の上限
    out="$(add_row "$f" R-3@b 2>/dev/null >/dev/null; kr --file "$f" --today 2026-12-31 add --key R-4@b --kind k --action a --place p --class 有効性 --count c --pass p --baseline "0（2026-12-31）" --check-date 2027-01-10 --deadline 2027-03-31 --procedure manual --source s 2>&1)"
    assert_has "B-4 12/31 からは 3/31 まで通る" "$out" "K-"
    out="$(kr --file "$f" --today 2026-12-31 add --key R-5@b --kind k --action a --place p --class 有効性 --count c --pass p --baseline "0（2026-12-31）" --check-date 2027-01-10 --deadline 2027-04-01 --procedure manual --source s 2>&1)"; local rc=$?
    assert_rc "B-5 12/31 からの 4/1 は rc=2" 2 "$rc" "$out"
    out="$(kr --file "$f" --today 2026-11-30 add --key R-6@b --kind k --action a --place p --class 有効性 --count c --pass p --baseline "0（2026-11-30）" --check-date 2026-12-10 --deadline 2027-02-28 --procedure manual --source s 2>&1)"; rc=$?
    assert_rc "B-6 11/30 からは 2/28 まで通る（2 月の末日に丸める）" 0 "$rc" "$out"
    out="$(kr --file "$f" --today 2026-11-30 add --key R-7@b --kind k --action a --place p --class 有効性 --count c --pass p --baseline "0（2026-11-30）" --check-date 2026-12-10 --deadline 2027-03-01 --procedure manual --source s 2>&1)"; rc=$?
    assert_rc "B-7 11/30 からの 3/1 は rc=2" 2 "$rc" "$out"
}

# ============================================================ ロック（TMPDIR に依存しない）

run_lock_tests() {
    local d f lp holder marker
    d="$BASE/lock-${run_no}"; mkdir -p "$d/locks" "$d/t1" "$d/t2"; f="$d/registry.md"
    export KAIZEN_REGISTRY_LOCK_DIR="$d/locks"
    lp="$(kr --file "$f" lock-path)"
    marker="$d/held"
    "$PY" -c 'import fcntl,sys,time; f=open(sys.argv[1],"a"); fcntl.flock(f,fcntl.LOCK_EX); open(sys.argv[2],"w").close(); time.sleep(2)' "$lp" "$marker" &
    holder=$!
    # ロックを握れなかった（lock-path が無いなど）ときに固まらないよう、待ちは 5 秒で打ち切る
    local i=0
    while [[ ! -f "$marker" ]] && (( i < 50 )); do sleep 0.1; i=$((i + 1)); done
    if [[ ! -f "$marker" ]]; then
        fail "L-0 テストがロックを握れない（lock-path: ${lp}）"
        kill "$holder" 2>/dev/null; wait 2>/dev/null
        unset KAIZEN_REGISTRY_LOCK_DIR
        return
    fi
    TMPDIR="$d/t1" add_row "$f" R-1@l >/dev/null 2>&1 &
    TMPDIR="$d/t2" add_row "$f" R-2@l >/dev/null 2>&1 &
    sleep 1
    assert_eq "L-1 ロックを握っている間は、TMPDIR の違う書き手も書かない" "0" "$(row_count "$f")"
    wait
    assert_eq "L-2 解放の後に両方の行が入る" "2" "$(row_count "$f")"
    unset KAIZEN_REGISTRY_LOCK_DIR
}

# ============================================================ 実行

PYS=(python3)
if [[ -x /usr/bin/python3 ]] && [[ "$(command -v python3)" != "/usr/bin/python3" ]]; then
    PYS+=(/usr/bin/python3)
fi

if [[ ! -f "$CLI" ]]; then
    echo "test-kaizen-registry.sh: 検査対象が見つからない: $CLI" >&2
fi

run_no=0
for PY in "${PYS[@]}"; do
    run_no=$((run_no + 1))
    LABEL="[$("$PY" -c 'import sys; print("py%d.%d" % sys.version_info[:2])')] "
    echo "== ${PY}（$("$PY" --version 2>&1)）=="
    run_canon_tests
    run_add_tests
    run_place_tests
    run_read_tests
    run_record_tests
    run_script_tests
    run_concurrent_tests
    run_commit_tests
    run_structure_tests
    run_retry_tests
    run_due_boundary_tests
    run_lock_tests
done
# hook は python3 を PATH から呼ぶので 1 回だけ回す
LABEL="[hook] "
PY=python3
run_no=hook
run_hook_tests

echo
echo "${pass_count} passed / ${fail_count} failed（python: ${PYS[*]}）"
[[ "$fail_count" -eq 0 ]] || exit 1
