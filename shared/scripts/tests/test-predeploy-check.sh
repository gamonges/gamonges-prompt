#!/bin/bash
# 配備の前提の照合 CLI（series-run の predeploy_check.py）の挙動テスト。
#
# 偽の gh・aws を PATH の先頭に置き、受けた引数を記録して、規則（正規表現 → 標準出力・標準エラー・終了コード）で返す。
# CLI を実プロセスで呼び、表のセルと終了コードを見る。末尾の PD-W は、手順書（SKILL.md・predeploy.md）の配線を見る。
# 応答の形は gh・AWS CLI の実物の形に合わせる。PUBLIC リポジトリなので、製品の名前は写さない。
#
# 使い方: bash shared/scripts/tests/test-predeploy-check.sh
# python3 と /usr/bin/python3（3.9）が別物なら、両方で全件を回す。

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO="$(cd "$SCRIPT_DIR/../../.." && pwd -P)"
SKILLD="$REPO/shared/skills/series-run"
CLI="$SKILLD/scripts/predeploy_check.py"
SKILLMD="$SKILLD/SKILL.md"
DOC="$SKILLD/reference/predeploy.md"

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

S1=1111111111111111111111111111111111111111
S2=2222222222222222222222222222222222222222
TAGOBJ=ffffffffffffffffffffffffffffffffffffffff
M1=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
M2=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
NOW=2026-12-21T07:00:00Z

# --- 偽の gh・aws（1 つの python。先頭の引数で道具を分ける） ---
cat >"$BASE/fake.py" <<'PYEOF'
import json, os, re, sys, time
tool = sys.argv[1]
args = sys.argv[2:]
d = os.environ["FAKE_DIR"]
with open(os.path.join(d, "calls.log"), "a", encoding="utf-8") as f:
    f.write(tool + "\t" + json.dumps(args, ensure_ascii=False) + "\n")
key = " ".join(args)
path = os.path.join(d, tool + ".rules.json")
rules = json.load(open(path, encoding="utf-8")) if os.path.exists(path) else []
for r in rules:
    if re.search(r["m"], key):
        if r.get("sleep"):
            time.sleep(r["sleep"])
        out = r.get("out", "")
        if not isinstance(out, str):
            out = json.dumps(out, ensure_ascii=False)
        sys.stdout.write(out)
        sys.stderr.write(r.get("err", ""))
        sys.exit(r.get("rc", 0))
sys.stderr.write("fake: no rule for " + key + "\n")
sys.exit(1)
PYEOF

FAKEBIN="$BASE/bin"
mkdir -p "$FAKEBIN" "$BASE/nogh"
NO_AWS_BIN="$BASE/noaws"
mkdir -p "$NO_AWS_BIN"

make_fakes() {
    # $PY に固定した偽の gh・aws を作る（PATH の python に依らない）
    printf '#!/bin/sh\nexec "%s" "%s" gh "$@"\n' "$PY" "$BASE/fake.py" >"$FAKEBIN/gh"
    printf '#!/bin/sh\nexec "%s" "%s" aws "$@"\n' "$PY" "$BASE/fake.py" >"$FAKEBIN/aws"
    chmod +x "$FAKEBIN/gh" "$FAKEBIN/aws"
    # aws だけが無い PATH 用（gh はある）
    printf '#!/bin/sh\nexec "%s" "%s" gh "$@"\n' "$PY" "$BASE/fake.py" >"$NO_AWS_BIN/gh"
    chmod +x "$NO_AWS_BIN/gh"
}

# 1 ケースの作業場所を作る。rules は gh・aws の規則の JSON
new_case() {
    CASE="$WORK/$1"
    rm -rf "$CASE"
    mkdir -p "$CASE"
    export FAKE_DIR="$CASE"
}
gh_rules() { cat >"$FAKE_DIR/gh.rules.json"; }
aws_rules() { cat >"$FAKE_DIR/aws.rules.json"; }
ini() { cat >"$CASE/checks.ini"; }

# CLI を流す。OUT・ERR・RC に結果
run_cli() {
    local path="${RUN_PATH:-$FAKEBIN:/usr/bin:/bin}"
    OUT="$(PATH="$path" PREDEPLOY_CHECK_NOW="$NOW" "$PY" "$CLI" --checks "$CASE/checks.ini" "$@" 2>"$CASE/err")"
    RC=$?
    ERR="$(cat "$CASE/err")"
}

# 表の行の判定のセル（2 列目）を返す
cell() {
    printf '%s\n' "$OUT" | awk -F' \\| ' -v l="| $1" '$1 == l { print $2; exit }'
}
expect_cell() {
    # $1 ラベル・$2 期待する判定の前置き・$3 テスト名
    local got
    got="$(cell "$1")"
    case "$got" in
        "$2"*) pass "$3" ;;
        *) fail "$3（判定: '${got}'・期待: '$2'）" ;;
    esac
}
expect_rc() { if [[ "$RC" == "$1" ]]; then pass "$2"; else fail "$2（rc=${RC}・期待 $1・stderr: ${ERR:0:200}）"; fi; }
expect_out_has() { if grep -qF -- "$1" <<<"$OUT"; then pass "$2"; else fail "$2（出力に '$1' が無い）"; fi; }
calls_count() { if [[ -f "$FAKE_DIR/calls.log" ]]; then grep -c "$1" "$FAKE_DIR/calls.log"; else echo 0; fi; }
no_calls() {
    if [[ ! -s "$FAKE_DIR/calls.log" ]]; then pass "$1"; else fail "$1（外の呼び出し: $(head -2 "$FAKE_DIR/calls.log")）"; fi
}

# 共通の規則: o/infra の v1 は commit のタグ（S1）、v2 は注釈付きのタグ（TAGOBJ → S2）、v9 は無い
TAG_RULES='
  {"m": "^api repos/o/infra/git/ref/tags/v1$", "out": {"ref": "refs/tags/v1", "object": {"type": "commit", "sha": "'$S1'"}}},
  {"m": "^api repos/o/infra/git/ref/tags/v2$", "out": {"ref": "refs/tags/v2", "object": {"type": "tag", "sha": "'$TAGOBJ'"}}},
  {"m": "^api repos/o/infra/git/tags/'$TAGOBJ'$", "out": {"object": {"type": "commit", "sha": "'$S2'"}}},
  {"m": "^api repos/o/infra/git/ref/tags/v9$", "err": "gh: Not Found (HTTP 404)\n", "rc": 1},
  {"m": "^api repos/o/be/git/ref/tags/v1$", "out": {"object": {"type": "commit", "sha": "'$S1'"}}},
  {"m": "^api repos/o/fe/git/ref/tags/v1$", "out": {"object": {"type": "commit", "sha": "'$S2'"}}}'

# ============================================================
run_resolve_and_tag_tests() {
    # --- PD-1 対象の解決と tag-contains ---
    new_case tag
    gh_rules <<EOF
[ $TAG_RULES,
  {"m": "^pr view 10 --repo o/infra", "out": {"state": "MERGED", "mergeCommit": {"oid": "$M1"}}},
  {"m": "^pr view 11 --repo o/infra", "out": {"state": "MERGED", "mergeCommit": {"oid": "$M2"}}},
  {"m": "^pr view 12 --repo o/infra", "out": {"state": "OPEN", "mergeCommit": null}},
  {"m": "^api repos/o/infra/compare/$M1\\\\.\\\\.\\\\.$S1$", "out": {"status": "ahead", "behind_by": 0}},
  {"m": "^api repos/o/infra/compare/$M2\\\\.\\\\.\\\\.$S1$", "out": {"status": "ahead", "behind_by": 0}},
  {"m": "^api repos/o/infra/compare/$M1\\\\.\\\\.\\\\.$S2$", "out": {"status": "identical", "behind_by": 0}},
  {"m": "^api repos/o/infra/compare/$M2\\\\.\\\\.\\\\.$S2$", "out": {"status": "diverged", "behind_by": 164}}
]
EOF
    ini <<'EOF'
[premise:t-ok]
label = 含む
kind = tag-contains
repo = o/infra
ref = v1
prs = 10, 11

[premise:t-annot]
label = 注釈付きで欠ける
kind = tag-contains
repo = o/infra
ref = v2
prs = 10, 11

[premise:t-empty]
label = 対象が空
kind = tag-contains
repo = o/infra
ref =
prs = 10

[premise:t-notag]
label = タグが無い
kind = tag-contains
repo = o/infra
ref = v9
prs = 10

[premise:t-open]
label = 未マージ
kind = tag-contains
repo = o/infra
ref = v1
prs = 12

[premise:t-again]
label = 同じタグをもう一度
kind = tag-contains
repo = o/infra
ref = v1
prs = 10
EOF
    run_cli
    expect_cell "含む" "確認済み" "PD-1a 全 PR の merge が behind_by=0 なら確認済み"
    expect_cell "注釈付きで欠ける" "食い違い" "PD-1b 注釈付きのタグを剥がした SHA で比べ、behind_by>0 は食い違い"
    expect_out_has "#11" "PD-1c 欠けた PR を観測に書く"
    expect_cell "対象が空" "未確認（対象が未確定）" "PD-1d ref・sha が空なら未確認（対象が未確定）"
    expect_cell "タグが無い" "未確認（証跡なし（または権限なし））" "PD-1e タグが 404 なら未確認（証跡なし（または権限なし））"
    expect_cell "未マージ" "未確認" "PD-1f 未マージの PR は未確認"
    local n
    n="$(calls_count 'git/ref/tags/v1"')"
    if [[ "$n" == 1 ]]; then pass "PD-1g 同じ (repo, ref) の解決は 1 回"; else fail "PD-1g 同じ (repo, ref) の解決は 1 回（$n 回）"; fi
    expect_rc 1 "PD-1h 食い違いがあれば rc=1"
    expect_out_has "全体: 食い違い" "PD-1i 全体は食い違い"

    # --- PD-2 compare の 404 以外の失敗 ---
    new_case tagfail
    gh_rules <<EOF
[ $TAG_RULES,
  {"m": "^pr view 10 --repo o/infra", "out": {"state": "MERGED", "mergeCommit": {"oid": "$M1"}}},
  {"m": "^api repos/o/infra/compare/", "err": "gh: Server Error (HTTP 502)\n", "rc": 1}
]
EOF
    ini <<'EOF'
[premise:x]
label = 比較の失敗
kind = tag-contains
repo = o/infra
ref = v1
prs = 10
EOF
    run_cli
    expect_cell "比較の失敗" "未確認（取得の失敗" "PD-2a 404 以外の失敗は未確認（取得の失敗）"
    expect_rc 3 "PD-2b 未確認だけなら rc=3"
    expect_out_has "全体: 未確認" "PD-2c 全体は未確認"
}

# ============================================================
run_file_tests() {
    new_case file
    gh_rules <<EOF
[ $TAG_RULES,
  {"m": "contents/lib/sub\\\\.ts\\\\?ref=v1$", "err": "ブランチ名で引いた\n", "rc": 1},
  {"m": "^api -H Accept: application/vnd.github.raw repos/o/infra/contents/lib/sub\\\\.ts\\\\?ref=$S1$", "out": "const p = [\n  'urn:x:a:',\n  'urn:x:b:',\n];\n"},
  {"m": "^api -H Accept: application/vnd.github.raw repos/o/infra/contents/lib/sub\\\\.ts\\\\?ref=$S2$", "out": "const p = [\n  'urn:x:a:',\n];\n"},
  {"m": "^api -H Accept: application/vnd.github.raw repos/o/infra/contents/lib/none\\\\.ts", "err": "gh: Not Found (HTTP 404)\n", "rc": 1},
  {"m": "^api -H Accept: application/vnd.github.raw repos/o/infra/contents/lib/empty\\\\.ts", "out": ""}
]
EOF
    ini <<'EOF'
[premise:f-ok]
label = 全部ある
kind = file-contains
repo = o/infra
ref = v1
path = lib/sub.ts
; 1 行 1 つ
patterns =
    'urn:x:a:'
    'urn:x:b:'

[premise:f-miss]
label = 一部無い
kind = file-contains
repo = o/infra
ref = v2
path = lib/sub.ts
patterns =
    'urn:x:a:'
    'urn:x:b:'

[premise:f-none]
label = ファイルが無い
kind = file-contains
repo = o/infra
ref = v1
path = lib/none.ts
patterns = 'urn:x:a:'

[premise:f-empty]
label = 本文が空
kind = file-contains
repo = o/infra
ref = v1
path = lib/empty.ts
patterns = 'urn:x:a:'
EOF
    run_cli
    expect_cell "全部ある" "確認済み" "PD-3a 解決した SHA のファイルに全部あれば確認済み（ref 名では引かない）"
    expect_cell "一部無い" "食い違い" "PD-3b 一部無ければ食い違い"
    expect_out_has "'urn:x:b:'" "PD-3c 無い pattern を観測に書く"
    expect_cell "ファイルが無い" "未確認（証跡なし（または権限なし））" "PD-3d ファイルが 404 なら未確認"
    expect_cell "本文が空" "未確認" "PD-3e 本文が空なら未確認（空の観測を合格にしない）"
}

# ============================================================
RUN_FIELDS='--limit 50 --json databaseId,displayTitle,status,conclusion,updatedAt,url,headSha'
run_deploy_tests() {
    new_case deploy
    gh_rules <<EOF
[ $TAG_RULES,
  {"m": "^run list --repo o/be --workflow deploy\\\\.yaml --commit $S1 ", "out": [
     {"databaseId": 7, "displayTitle": "Deploy production (migration:\`✓\`, seed:\`-\`)", "status": "completed", "conclusion": "success", "createdAt": "2026-12-21T06:00:00Z", "updatedAt": "2026-12-21T06:00:00Z", "url": "https://example.invalid/r/7", "headSha": "$S1"},
     {"databaseId": 5, "displayTitle": "Deploy production (migration:\`-\`, seed:\`-\`)", "status": "completed", "conclusion": "failure", "createdAt": "2026-12-20T06:00:00Z", "updatedAt": "2026-12-20T06:00:00Z", "url": "https://example.invalid/r/5", "headSha": "$S1"}
  ]},
  {"m": "^run list --repo o/infra --workflow deploy\\\\.yaml --commit $S1 ", "out": [
     {"databaseId": 8, "displayTitle": "Manual Deploy prd", "status": "completed", "conclusion": "success", "updatedAt": "2026-12-21T06:50:00Z", "url": "https://example.invalid/r/8", "headSha": "$S1"}
  ]},
  {"m": "^run list --repo o/infra --workflow deploy\\\\.yaml --commit $S2 ", "out": []},
  {"m": "^run list --repo o/infra --workflow fail\\\\.yaml --commit $S1 ", "out": [
     {"databaseId": 9, "displayTitle": "Manual Deploy prd", "status": "completed", "conclusion": "failure", "createdAt": "2026-12-21T05:00:00Z", "updatedAt": "2026-12-21T05:00:00Z", "url": "u9", "headSha": "$S1"},
     {"databaseId": 3, "displayTitle": "Manual Deploy prd", "status": "completed", "conclusion": "success", "createdAt": "2026-12-20T05:00:00Z", "updatedAt": "2026-12-20T05:00:00Z", "url": "u3", "headSha": "$S1"}
  ]},
  {"m": "^run list --repo o/infra --workflow prog\\\\.yaml --commit $S1 ", "out": [
     {"databaseId": 10, "displayTitle": "Manual Deploy prd", "status": "in_progress", "conclusion": "", "updatedAt": "2026-12-21T06:59:00Z", "url": "u10", "headSha": "$S1"}
  ]},
  {"m": "^run list --repo o/infra --workflow overlap\\\\.yaml --commit $S1 ", "out": [
     {"databaseId": 20, "displayTitle": "Manual Deploy prd", "status": "completed", "conclusion": "success", "createdAt": "2026-12-21T05:00:00Z", "updatedAt": "2026-12-21T06:30:00Z", "url": "u20", "headSha": "$S1"},
     {"databaseId": 21, "displayTitle": "Manual Deploy prd", "status": "in_progress", "conclusion": "", "createdAt": "2026-12-21T05:10:00Z", "updatedAt": "2026-12-21T05:10:00Z", "url": "u21", "headSha": "$S1"}
  ]},
  {"m": "^run list --repo o/infra --workflow reorder\\\\.yaml --commit $S1 ", "out": [
     {"databaseId": 22, "displayTitle": "Manual Deploy prd", "status": "completed", "conclusion": "success", "createdAt": "2026-12-21T05:00:00Z", "updatedAt": "2026-12-21T06:30:00Z", "url": "u22", "headSha": "$S1"},
     {"databaseId": 23, "displayTitle": "Manual Deploy prd", "status": "completed", "conclusion": "failure", "createdAt": "2026-12-21T05:10:00Z", "updatedAt": "2026-12-21T05:20:00Z", "url": "u23", "headSha": "$S1"}
  ]},
  {"m": "^run list --repo o/infra --workflow nocreated\\\\.yaml --commit $S1 ", "out": [
     {"databaseId": 24, "displayTitle": "Manual Deploy prd", "status": "completed", "conclusion": "success", "createdAt": "2026-12-21T05:00:00Z", "updatedAt": "2026-12-21T05:30:00Z", "url": "u24", "headSha": "$S1"},
     {"databaseId": 25, "displayTitle": "Manual Deploy prd", "status": "completed", "conclusion": "failure", "createdAt": "", "updatedAt": "2026-12-21T06:30:00Z", "url": "u25", "headSha": "$S1"}
  ]},
  {"m": "^run list --repo o/infra --workflow other\\\\.yaml --commit $S1 ", "out": [
     {"databaseId": 11, "displayTitle": "Manual Deploy prd", "status": "completed", "conclusion": "success", "updatedAt": "2026-12-21T06:00:00Z", "url": "u11", "headSha": "$S2"}
  ]},
  {"m": "^api repos/o/be/actions/runs/7/jobs --paginate --jq \\\\.jobs\\\\[\\\\]$", "out": "{\"name\": \"Deploy Application Service\", \"conclusion\": \"success\"}\n{\"name\": \"deploy / Deploy Worker Service\", \"conclusion\": \"success\"}\n{\"name\": \"Skipped Thing\", \"conclusion\": \"skipped\"}\n{\"name\": \"Broken Thing\", \"conclusion\": \"failure\"}\n"}
]
EOF
    ini <<'EOF'
[premise:d-mig]
label = migration
kind = deploy-run
repo = o/be
workflow = deploy.yaml
ref = v1
title = production.*migration:`✓`

[premise:d-15]
label = 15 分たった
kind = deploy-run
repo = o/infra
workflow = deploy.yaml
ref = v1
title = prd
min_age_minutes = 5

[premise:d-wait]
label = まだ 15 分たたない
kind = deploy-run
repo = o/infra
workflow = deploy.yaml
ref = v1
title = prd
min_age_minutes = 15

[premise:d-none]
label = run が無い
kind = deploy-run
repo = o/infra
workflow = deploy.yaml
ref = v2
title = prd

[premise:d-fail]
label = 最新が失敗
kind = deploy-run
repo = o/infra
workflow = fail.yaml
ref = v1
title = prd

[premise:d-prog]
label = 進行中
kind = deploy-run
repo = o/infra
workflow = prog.yaml
ref = v1
title = prd

[premise:d-job]
label = worker の job
kind = deploy-run
repo = o/be
workflow = deploy.yaml
ref = v1
title = production
job = Deploy Worker Service

[premise:d-skip]
label = skipped の job
kind = deploy-run
repo = o/be
workflow = deploy.yaml
ref = v1
title = production
job = Skipped Thing

[premise:d-jfail]
label = 失敗した job
kind = deploy-run
repo = o/be
workflow = deploy.yaml
ref = v1
title = production
job = Broken Thing

[premise:d-jnone]
label = job が無い
kind = deploy-run
repo = o/be
workflow = deploy.yaml
ref = v1
title = production
job = No Such Job

[premise:d-other-sha]
label = 別の SHA の run
kind = deploy-run
repo = o/infra
workflow = other.yaml
ref = v1
title = prd

[premise:d-overlap]
label = 後続が進行中
kind = deploy-run
repo = o/infra
workflow = overlap.yaml
ref = v1
title = prd

[premise:d-reorder]
label = 後続が失敗
kind = deploy-run
repo = o/infra
workflow = reorder.yaml
ref = v1
title = prd

[premise:d-nocreated]
label = 作成の時刻が無い
kind = deploy-run
repo = o/infra
workflow = nocreated.yaml
ref = v1
title = prd
EOF
    run_cli
    expect_cell "migration" "確認済み" "PD-4a 解決した SHA の title に当たる最新の run が success なら確認済み"
    expect_cell "15 分たった" "確認済み" "PD-4b 完了から min_age を超えていれば確認済み"
    expect_cell "まだ 15 分たたない" "未確認（待ち）" "PD-4c min_age に届かなければ未確認（待ち）"
    expect_cell "run が無い" "未確認（run が無い）" "PD-4d --commit で絞って 0 件なら未確認（別の SHA の古い run を拾わない）"
    expect_cell "最新が失敗" "食い違い" "PD-4e 最新の該当 run が failure なら食い違い（古い成功を拾わない）"
    expect_cell "進行中" "未確認（進行中）" "PD-4f 進行中は未確認（進行中）"
    expect_cell "worker の job" "確認済み" "PD-4g job の名前は ' / 名前' の末尾一致でも拾い、2 行目以降も読む"
    expect_cell "skipped の job" "食い違い" "PD-4h skipped の job は食い違い"
    expect_cell "失敗した job" "食い違い" "PD-4i failure の job は食い違い"
    expect_cell "job が無い" "未確認" "PD-4j job が無ければ未確認"
    expect_cell "別の SHA の run" "未確認（run が無い）" "PD-4l run の headSha が解決した SHA と違えば数えない（gh の絞り込みに頼り切らない）"
    expect_cell "後続が進行中" "未確認（進行中）" "PD-4m 同じ SHA の後続 run が進行中なら、先行 run の成功で確認済みにしない"
    expect_cell "後続が失敗" "食い違い" "PD-4n 最新は作成の時刻で選ぶ（先行 run が後で終わって updatedAt が新しくても選ばない）"
    expect_cell "作成の時刻が無い" "未確認（取得の失敗" "PD-4o 当たる run が 2 件以上で作成の時刻が欠けていれば、最新を決めず未確認"
    if [[ "$(calls_count '"overlap.yaml", "--commit", "'"$S1"'", "--limit", "50", "--json", "[^"]*createdAt')" -gt 0 ]]; then
        pass "PD-4p deploy-run の run list は --json に createdAt を求める"
    else
        fail "PD-4p deploy-run の run list は --json に createdAt を求める"
    fi
    if grep -q -- '--commit' "$FAKE_DIR/calls.log" && ! grep -q -- '--branch' "$FAKE_DIR/calls.log"; then
        pass "PD-4k run list は --commit で絞る（--branch では引かない）"
    else
        fail "PD-4k run list は --commit で絞る（--branch では引かない）"
    fi
}

# ============================================================
SUB_ARN='arn:aws:sns:ap-northeast-1:123456789012:topic:abcd-1234'
run_aws_tests() {
    new_case sns
    aws_rules <<EOF
[
  {"m": "--subscription-arn ${SUB_ARN} --profile ok ", "out": {"Attributes": {"FilterPolicyScope": "MessageAttributes", "FilterPolicy": "{\"eventType\": [{\"prefix\": \"urn:x:a:\"}, {\"prefix\": \"urn:x:b:\"}]}"}}},
  {"m": "--subscription-arn ${SUB_ARN} --profile miss ", "out": {"Attributes": {"FilterPolicyScope": "MessageAttributes", "FilterPolicy": "{\"eventType\": [{\"prefix\": \"urn:x:a:\"}]}"}}},
  {"m": "--subscription-arn ${SUB_ARN} --profile anything ", "out": {"Attributes": {"FilterPolicyScope": "MessageAttributes", "FilterPolicy": "{\"eventType\": [{\"prefix\": \"urn:x:a:\"}, {\"anything-but\": {\"prefix\": \"urn:x:b:\"}}]}"}}},
  {"m": "--subscription-arn ${SUB_ARN} --profile otherkey ", "out": {"Attributes": {"FilterPolicyScope": "MessageAttributes", "FilterPolicy": "{\"other\": [{\"prefix\": \"urn:x:a:\"}, {\"prefix\": \"urn:x:b:\"}]}"}}},
  {"m": "--subscription-arn ${SUB_ARN} --profile body ", "out": {"Attributes": {"FilterPolicyScope": "MessageBody", "FilterPolicy": "{\"eventType\": [{\"prefix\": \"urn:x:a:\"}, {\"prefix\": \"urn:x:b:\"}]}"}}},
  {"m": "--subscription-arn ${SUB_ARN} --profile nopolicy ", "out": {"Attributes": {"Protocol": "sqs"}}},
  {"m": "--subscription-arn ${SUB_ARN} --profile badjson ", "out": "not json"},
  {"m": "--subscription-arn ${SUB_ARN} --profile expired ", "err": "Error when retrieving token from sso: Token has expired and refresh failed\n", "rc": 255},
  {"m": "--subscription-arn ${SUB_ARN} --profile ssodenied ", "err": "An error occurred (AuthorizationError) when calling the GetSubscriptionAttributes operation: User: arn:aws:sts::123456789012:assumed-role/AWSReservedSSO_ReadOnly_abc/user is not authorized to perform: SNS:GetSubscriptionAttributes\n", "rc": 254},
  {"m": "--subscription-arn ${SUB_ARN} --profile bothdenied ", "err": "An error occurred (AccessDenied) when calling the GetSubscriptionAttributes operation: role session token has expired policy check (Token has expired)\n", "rc": 254},
  {"m": "--subscription-arn ${SUB_ARN} --profile exptoken ", "err": "An error occurred (ExpiredToken) when calling the GetSubscriptionAttributes operation: The security token included in the request is expired\n", "rc": 254},
  {"m": "--subscription-arn ${SUB_ARN} --profile ssosession ", "err": "The SSO session associated with this profile has expired or is otherwise invalid. To refresh this SSO session run aws sso login with the corresponding profile.\n", "rc": 255},
  {"m": "--subscription-arn ${SUB_ARN} --profile ssoload ", "err": "Error loading SSO Token: Token for x does not exist\n", "rc": 255},
  {"m": "--subscription-arn ${SUB_ARN} --profile ssoretrieve ", "err": "Error when retrieving token from sso: unknown\n", "rc": 255},
  {"m": "describe-services --cluster c1 --services s1 --profile ok ", "out": {"services": [{"deployments": [{"status": "PRIMARY", "taskDefinition": "arn:aws:ecs:ap-northeast-1:123456789012:task-definition/worker:12", "runningCount": 2, "rolloutState": "COMPLETED"}]}]}},
  {"m": "describe-services --cluster c1 --services s1 --profile oldonly ", "out": {"services": [{"deployments": [{"status": "PRIMARY", "taskDefinition": "arn:aws:ecs:ap-northeast-1:123456789012:task-definition/worker:11", "runningCount": 2, "rolloutState": "COMPLETED"}]}]}},
  {"m": "describe-services --cluster c1 --services s1 --profile oldrun ", "out": {"services": [{"deployments": [{"status": "PRIMARY", "taskDefinition": "arn:aws:ecs:ap-northeast-1:123456789012:task-definition/worker:12", "runningCount": 2, "rolloutState": "COMPLETED"}, {"status": "ACTIVE", "taskDefinition": "arn:aws:ecs:ap-northeast-1:123456789012:task-definition/worker:11", "runningCount": 1}]}]}},
  {"m": "describe-services --cluster c1 --services s1 --profile rolling ", "out": {"services": [{"deployments": [{"status": "PRIMARY", "taskDefinition": "arn:aws:ecs:ap-northeast-1:123456789012:task-definition/worker:12", "runningCount": 1, "rolloutState": "IN_PROGRESS"}]}]}},
  {"m": "describe-services --cluster c1 --services s1 --profile norollout ", "out": {"services": [{"deployments": [{"status": "PRIMARY", "taskDefinition": "arn:aws:ecs:ap-northeast-1:123456789012:task-definition/worker:12", "runningCount": 2}]}]}},
  {"m": "describe-services --cluster c1 --services s1 --profile failedroll ", "out": {"services": [{"deployments": [{"status": "PRIMARY", "taskDefinition": "arn:aws:ecs:ap-northeast-1:123456789012:task-definition/worker:12", "runningCount": 2, "rolloutState": "FAILED"}]}]}},
  {"m": "describe-services --cluster c1 --services s1 --profile expired ", "err": "Unable to locate credentials\n", "rc": 253}
]
EOF
    {
        for p in ok miss anything otherkey body nopolicy badjson expired ssodenied bothdenied exptoken ssosession ssoload ssoretrieve; do
            printf '[premise:sns-%s]\nlabel = sns %s\nkind = aws-sns-filter\nprofile = %s\nregion = ap-northeast-1\nsubscription_arn = %s\nkey = eventType\nprefixes =\n    urn:x:a:\n    urn:x:b:\n\n' "$p" "$p" "$p" "$SUB_ARN"
        done
        for p in ok oldonly oldrun rolling norollout expired failedroll; do
            printf '[premise:ecs-%s]\nlabel = ecs %s\nkind = aws-ecs-old\nprofile = %s\nregion = ap-northeast-1\ncluster = c1\nservice = s1\ntask_definition = worker:12\n\n' "$p" "$p" "$p"
        done
        printf '[premise:ecs-empty]\nlabel = ecs 期待が空\nkind = aws-ecs-old\nprofile = ok\nregion = ap-northeast-1\ncluster = c1\nservice = s1\ntask_definition =\n'
    } >"$CASE/checks.ini"
    run_cli
    expect_cell "sns ok" "確認済み" "PD-5a key の配列に全 prefix があれば確認済み"
    expect_cell "sns miss" "食い違い" "PD-5b prefix が欠ければ食い違い"
    expect_cell "sns anything" "食い違い" "PD-5c anything-but の中にだけある prefix は欠けとみなす"
    expect_cell "sns otherkey" "食い違い" "PD-5d 別のキーにある prefix は数えない"
    expect_cell "sns body" "食い違い" "PD-5e scope が違えば食い違い"
    expect_cell "sns nopolicy" "食い違い" "PD-5f FilterPolicy が無ければ食い違い"
    expect_cell "sns badjson" "未確認（取得の失敗" "PD-5g aws の stdout が JSON でなければ未確認"
    expect_cell "sns expired" "未確認（資格なし）" "PD-5h SSO の期限切れは未確認（資格なし）"
    expect_cell "sns ssodenied" "未確認（取得の失敗" "PD-18h 権限不足（SSO のロール名を含む）は資格なしにしない"
    expect_cell "sns bothdenied" "未確認（取得の失敗" "PD-18i 権限不足の語があれば、資格の定型文を含んでも取得の失敗（権限不足を先に見る）"
    expect_cell "sns exptoken" "未確認（資格なし）" "PD-5i ExpiredToken は資格なし"
    expect_cell "sns ssosession" "未確認（資格なし）" "PD-5j SSO のセッションの期限切れは資格なし"
    expect_cell "sns ssoload" "未確認（資格なし）" "PD-5k SSO のトークンが読めなければ資格なし"
    expect_cell "sns ssoretrieve" "未確認（資格なし）" "PD-5l SSO からトークンを取れなければ資格なし"
    expect_cell "ecs ok" "確認済み" "PD-6a PRIMARY が期待の版・旧 0・COMPLETED なら確認済み"
    expect_cell "ecs oldonly" "食い違い" "PD-6b 旧版が唯一の PRIMARY なら食い違い"
    expect_cell "ecs oldrun" "食い違い" "PD-6c PRIMARY 以外が動いていれば食い違い"
    expect_cell "ecs rolling" "未確認（入れ替え中）" "PD-6d IN_PROGRESS は未確認（入れ替え中）"
    expect_cell "ecs norollout" "未確認（取得の失敗" "PD-6e rolloutState が無ければ未確認（取得の失敗）（COMPLETED とみなさない）"
    expect_cell "ecs failedroll" "食い違い" "PD-6i rolloutState が FAILED なら食い違い（取得の失敗にしない）"
    expect_cell "ecs expired" "未確認（資格なし）" "PD-6f 資格が無ければ未確認（資格なし）"
    expect_cell "ecs 期待が空" "未確認（対象が未確定）" "PD-6g 期待のタスク定義が空なら未確認（対象が未確定）"

    # aws が PATH に無い
    new_case noaws
    printf '[premise:a]\nlabel = aws 無し\nkind = aws-ecs-old\nprofile = ok\nregion = ap-northeast-1\ncluster = c1\nservice = s1\ntask_definition = worker:12\n' >"$CASE/checks.ini"
    RUN_PATH="$NO_AWS_BIN:/usr/bin:/bin" run_cli
    expect_cell "aws 無し" "未確認（資格なし）" "PD-6h aws が無ければ未確認（資格なし）"
}

# ============================================================
run_record_tests() {
    new_case record
    cat >"$CASE/state.md" <<'EOF'
## 工程の記録
| 段 | 工程 | 要約 |
|----|------|------|
| be1 | verify | 2: migration が当たり、旧版の worker が 0 台。STG で試験の記録が Read Model に 1 行入る |
| be1 | verify | 試験の投影: env=stg ref=v0 count=1 at=2026-12-19T10:00:00+09:00 evidence=old |
| be1 | verify | 試験の投影: env=stg ref=v1 count=0 at=2026-12-20T10:00:00+09:00 evidence=q1 |
| be1 | verify | 試験の投影: env=stg ref=v1 count=1 at=2026-12-21T10:00:00+09:00 evidence=q2 |
| be1 | verify | 試験の投影: env=prd ref=v1 count=2 at=2026-12-21T11:00:00+09:00 evidence=q3 |
EOF
    cat >"$CASE/adr-only.md" <<'EOF'
| 2 | backend | migration が当たり、旧版の worker が 0 台になっている。STG で、SNS から送った試験の記録が Read Model に 1 行入る |
EOF
    ini <<EOF
[premise:r-ok]
label = 試験 ok
kind = record
file = $CASE/state.md
env = stg
ref = v1

[premise:r-count]
label = 試験 件数違い
kind = record
file = $CASE/state.md
env = prd
ref = v1

[premise:r-other]
label = 試験 別の ref だけ
kind = record
file = $CASE/state.md
env = stg
ref = v7

[premise:r-adr]
label = 試験 期待文だけ
kind = record
file = $CASE/adr-only.md
env = stg
ref = v1

[premise:r-nofile]
label = 試験 ファイル無し
kind = record
file = $CASE/none.md
env = stg
ref = v1

[premise:r-empty]
label = 試験 対象が空
kind = record
file = $CASE/state.md
env = stg
ref =
EOF
    run_cli
    expect_cell "試験 ok" "確認済み" "PD-7a 表のセルの中の書式の行で、env・ref が一致する最新の行が count=1 なら確認済み"
    expect_cell "試験 件数違い" "食い違い" "PD-7b count が期待と違えば食い違い"
    expect_cell "試験 別の ref だけ" "未確認（別の試行の記録だけ）" "PD-7c 別の ref の行しか無ければ未確認"
    expect_cell "試験 期待文だけ" "未確認（記録なし）" "PD-7d ADR の条件の文には当たらない"
    expect_cell "試験 ファイル無し" "未確認（記録なし）" "PD-7e ファイルが無ければ未確認"
    expect_cell "試験 対象が空" "未確認（対象が未確定）" "PD-7f ref・sha が空なら未確認"
    no_calls "PD-7g record は gh・aws を呼ばない"
}

# ============================================================
LOCK_OK="lockfileVersion: '9.0'

importers:

  apps/web:
    dependencies:
      '@s/api-contract':
        specifier: 0.0.12
        version: 0.0.12
  apps/admin:
    dependencies:
      '@s/api-contract':
        specifier: ^0.0.13
        version: 0.0.13(react@19.0.0)

packages:

  '@s/api-contract@0.0.12':
    resolution: {integrity: sha512-x}
"
run_contract_tests() {
    new_case contract
    local lock_ok lock_old lock_link
    lock_ok="$("$PY" -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$LOCK_OK")"
    lock_old="$("$PY" -c 'import json,sys; print(json.dumps(sys.argv[1].replace("0.0.12","0.0.10",2)))' "$LOCK_OK")"
    lock_link="$("$PY" -c 'import json,sys; print(json.dumps(sys.argv[1].replace("version: 0.0.13(react@19.0.0)","version: link:../../be/contract")))' "$LOCK_OK")"
    gh_rules <<EOF
[ $TAG_RULES,
  {"m": "^api repos/o/fe/git/ref/tags/v3$", "out": {"object": {"type": "commit", "sha": "3333333333333333333333333333333333333333"}}},
  {"m": "^api repos/o/fe/git/ref/tags/v4$", "out": {"object": {"type": "commit", "sha": "4444444444444444444444444444444444444444"}}},
  {"m": "^run list --repo o/be --workflow publish\\\\.yml --commit $M1 ", "out": [{"databaseId": 70, "status": "completed", "conclusion": "success", "url": "u70"}]},
  {"m": "^run list --repo o/be --workflow publish\\\\.yml --commit $M2 ", "out": [{"databaseId": 71, "status": "completed", "conclusion": "failure", "url": "u71"}]},
  {"m": "^run list --repo o/be --workflow nolog\\\\.yml --commit $M1 ", "out": [{"databaseId": 72, "status": "completed", "conclusion": "success", "url": "u72"}]},
  {"m": "^run list --repo o/be --workflow none\\\\.yml --commit $M1 ", "out": []},
  {"m": "^run view 70 --repo o/be --log$", "out": "Publish\tBump version\t2026-12-14T07:40:00Z Publishing 0.0.12\n"},
  {"m": "^run view 71 --repo o/be --log$", "out": "Publish\tBump version\t2026-12-14T07:40:00Z Publishing 0.0.12\nPublish\tPublish\terror\n"},
  {"m": "^run view 72 --repo o/be --log$", "out": "nothing here\n"},
  {"m": "repos/o/fe/contents/pnpm-lock\\\\.yaml\\\\?ref=$S2$", "out": $lock_ok},
  {"m": "repos/o/fe/contents/pnpm-lock\\\\.yaml\\\\?ref=3333333333333333333333333333333333333333$", "out": $lock_old},
  {"m": "repos/o/fe/contents/pnpm-lock\\\\.yaml\\\\?ref=4444444444444444444444444444444444444444$", "out": $lock_link}
]
EOF
    {
        for spec in "ok:publish.yml:$M1:v1" "old:publish.yml:$M1:v3" "link:publish.yml:$M1:v4" "runfail:publish.yml:$M2:v1" "nolog:nolog.yml:$M1:v1" "norun:none.yml:$M1:v1" "empty:publish.yml:$M1:"; do
            IFS=: read -r name wf sha ref <<<"$spec"
            printf '[premise:c-%s]\nlabel = 契約 %s\nkind = contract-version\nrepo = o/be\nworkflow = %s\ncommit = %s\npackage = @s/api-contract\nconsumer_repo = o/fe\nconsumer_ref = %s\nconsumer_lockfile = pnpm-lock.yaml\n\n' "$name" "$name" "$wf" "$sha" "$ref"
        done
    } >"$CASE/checks.ini"
    run_cli
    expect_cell "契約 ok" "確認済み" "PD-8a run が success で lockfile の最小の版が発行版以上なら確認済み"
    expect_cell "契約 old" "食い違い" "PD-8b importer の片方が古ければ（最小で比べて）食い違い"
    expect_cell "契約 link" "食い違い" "PD-8c link: は食い違い"
    expect_cell "契約 runfail" "食い違い" "PD-8d 発行の run が failure なら食い違い（log は読まない）"
    if [[ "$(calls_count '"view", "70"')" == 0 ]]; then fail "PD-8h の前提: 読まれる run 70 の呼び出しを数えられない"; fi
    if [[ "$(calls_count '"view", "71"')" == 0 ]]; then pass "PD-8h failure の run の log は読まない"; else fail "PD-8h failure の run の log を読んだ"; fi
    expect_cell "契約 nolog" "未確認" "PD-8e log に版が無ければ未確認"
    expect_cell "契約 norun" "未確認（run が無い）" "PD-8f commit の run が無ければ未確認"
    expect_cell "契約 empty" "未確認（対象が未確定）" "PD-8g 消費側の対象が空なら未確認"
}

# ============================================================
run_definition_error_tests() {
    local -a bad=(
        "kind = no-such-kind"$'\n'"repo = o/infra"
        "kind = tag-contains"$'\n'"repo = o/infra"$'\n'"ref = v1"
        "kind = tag-contains"$'\n'"repo = o/infra"$'\n'"ref = v1"$'\n'"prs = 1"$'\n'"color = red"
        "kind = file-contains"$'\n'"repo = o/infra"$'\n'"ref = v1"$'\n'"path = a.ts"$'\n'"patterns ="
        "kind = tag-contains"$'\n'"repo = o/infra x"$'\n'"ref = v1"$'\n'"prs = 1"
        "kind = tag-contains"$'\n'"repo = o/infra"$'\n'"ref = ../v1"$'\n'"prs = 1"
        "kind = tag-contains"$'\n'"repo = o/infra"$'\n'"ref = -v1"$'\n'"prs = 1"
        "kind = tag-contains"$'\n'"repo = o/infra"$'\n'"ref = v1 ; 行末のコメント"$'\n'"prs = 1"
        "kind = tag-contains"$'\n'"repo = o/infra"$'\n'"ref = v1"$'\n'"sha = $S1"$'\n'"prs = 1"
        "kind = tag-contains"$'\n'"repo = o/infra"$'\n'"sha = abc"$'\n'"prs = 1"
        "kind = deploy-run"$'\n'"repo = o/be"$'\n'"workflow = deploy;rm.yaml"$'\n'"ref = v1"$'\n'"title = x"
        "kind = deploy-run"$'\n'"repo = o/be"$'\n'"workflow = deploy.yaml"$'\n'"ref = v1"$'\n'"title = ("
        "kind = aws-sns-filter"$'\n'"profile = p"$'\n'"region = r"$'\n'"subscription_arn = arn:aws:sns:x"$'\n'"key = k"$'\n'"prefixes = a"
        "kind = aws-ecs-old"$'\n'"profile = p"$'\n'"region = r"$'\n'"cluster = c"$'\n'"service = s"$'\n'"task_definition = worker"
        "kind = aws-sns-filter"$'\n'"profile = p"$'\n'"region = r"$'\n'"subscription_arn = $SUB_ARN"$'\n'"key = k"$'\n'"scope = Header"$'\n'"prefixes = a"
    )
    local names=("知らない kind" "足りないキー" "知らないキー" "空の patterns" "repo の空白" "ref の .." "ref の先頭の -" "行末のコメント" "ref と sha の両方" "短い sha" "workflow の ;" "title の不正な正規表現" "ARN の形" "task_definition の形" "scope の値")
    local i
    for i in "${!bad[@]}"; do
        new_case "bad$i"
        printf '[premise:x]\n%s\n' "${bad[$i]}" >"$CASE/checks.ini"
        run_cli
        if [[ "$RC" == 2 && "$ERR" == 定義:* ]]; then pass "PD-9.$i 定義の誤り（${names[$i]}）は rc=2・stderr は「定義:」"; else fail "PD-9.$i 定義の誤り（${names[$i]}）は rc=2（rc=${RC}・stderr: ${ERR:0:160}）"; fi
        no_calls "PD-9.$i 定義の誤り（${names[$i]}）では外を呼ばない"
    done
    new_case bad-nosec
    printf '; 節が無い\n' >"$CASE/checks.ini"
    run_cli
    expect_rc 2 "PD-9n 節が 0 個なら rc=2"
    new_case bad-sec
    printf '[other]\nkind = tag-contains\n' >"$CASE/checks.ini"
    run_cli
    expect_rc 2 "PD-9o premise: で始まらない節は rc=2"
    # 誤りは 2 節目にあり、1 節目は正しい → 1 本も投げない
    new_case bad-second
    gh_rules <<<"[ $TAG_RULES ]"
    printf '[premise:a]\nkind = tag-contains\nrepo = o/infra\nref = v1\nprs = 1\n\n[premise:b]\nkind = nope\n' >"$CASE/checks.ini"
    run_cli
    expect_rc 2 "PD-9p 後ろの節の誤りでも rc=2"
    no_calls "PD-9q 定義を読み切る前に外を呼ばない"
}

# ============================================================
# 取得の失敗・応答の形が不正な分岐（どれも合格に倒さない）。観測の語で分岐を区別する
run_failure_branch_tests() {
    local verdicts
    verdicts="$(PATH="$FAKEBIN:/usr/bin:/bin" FAKE_DIR="$WORK" "$PY" - "$CLI" <<'PYEOF'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("pc", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
r = m.Runner(5)
for args in (["api", "--method=POST", "repos/o/x"], ["api", "-XPOST", "repos/o/x"], ["api", "-fa=b", "repos/o/x"],
             ["api", "--field=a=b", "repos/o/x"], ["api", "--input=f", "repos/o/x"], ["api", "repos/o/x", "repos/o/y"], ["api", "repos/o/x", "-H"],
             ["api", "-H", "Accept: x", "--paginate", "--jq", ".a", "repos/o/x"]):
    try:
        r.run_gh(args); print("ran")
    except m.Unexpected:
        print("blocked")
    except m.Fetch:
        print("ran")
PYEOF
)"
    if [[ "$verdicts" == $'blocked\nblocked\nblocked\nblocked\nblocked\nblocked\nblocked\nran' ]]; then
        pass "PD-17n gh api は許可した語（-H・--paginate・--jq とパス 1 つ）だけを通し、つなげた書き込みのフラグも止める"
    else
        fail "PD-17n gh api の許可リスト（結果: $(tr '\n' ' ' <<<"$verdicts")）"
    fi
    new_case fb-gh
    gh_rules <<EOF
[ $TAG_RULES,
  {"m": "^api repos/o/infra/git/ref/tags/v5$", "out": {"object": {"type": "tree", "sha": "$S1"}}},
  {"m": "^api repos/o/infra/git/ref/tags/v6$", "out": "not json"},
  {"m": "^pr view 20 --repo o/infra", "err": "gh: Server Error (HTTP 502)\n", "rc": 1},
  {"m": "^pr view 21 --repo o/infra", "out": {"state": "MERGED", "mergeCommit": {"oid": "$M1"}}},
  {"m": "^api repos/o/infra/compare/$M1\\\\.\\\\.\\\\.$S1$", "out": {"status": "weird", "behind_by": 0}},
  {"m": "^run list --repo o/infra --workflow listfail\\\\.yaml ", "err": "gh: Server Error (HTTP 502)\n", "rc": 1},
  {"m": "^run list --repo o/infra --workflow notlist\\\\.yaml ", "out": {"runs": []}},
  {"m": "^run list --repo o/infra --workflow badjobs\\\\.yaml ", "out": [
     {"databaseId": 12, "displayTitle": "Manual Deploy prd", "status": "completed", "conclusion": "success", "updatedAt": "2026-12-21T06:00:00Z", "url": "u12", "headSha": "$S1"}]},
  {"m": "^run list --repo o/infra --workflow notime\\\\.yaml ", "out": [
     {"databaseId": 13, "displayTitle": "Manual Deploy prd", "status": "completed", "conclusion": "success", "updatedAt": "", "url": "u13", "headSha": "$S1"}]},
  {"m": "^api repos/o/infra/actions/runs/12/jobs ", "out": "not json\n"}
]
EOF
    ini <<'EOF'
[premise:t-tree]
label = タグが木
kind = tag-contains
repo = o/infra
ref = v5
prs = 1

[premise:t-notjson]
label = タグの応答が JSON でない
kind = tag-contains
repo = o/infra
ref = v6
prs = 1

[premise:t-prfail]
label = PR の取得の失敗
kind = tag-contains
repo = o/infra
ref = v1
prs = 20

[premise:t-cmpbad]
label = 比較の応答が不正
kind = tag-contains
repo = o/infra
ref = v1
prs = 21

[premise:d-listfail]
label = run list の失敗
kind = deploy-run
repo = o/infra
workflow = listfail.yaml
ref = v1
title = prd

[premise:d-notlist]
label = run list が配列でない
kind = deploy-run
repo = o/infra
workflow = notlist.yaml
ref = v1
title = prd

[premise:d-badjobs]
label = jobs が読めない
kind = deploy-run
repo = o/infra
workflow = badjobs.yaml
ref = v1
title = prd
job = Deploy Worker Service

[premise:d-notime]
label = 完了時刻が空
kind = deploy-run
repo = o/infra
workflow = notime.yaml
ref = v1
title = prd
min_age_minutes = 5
EOF
    run_cli
    expect_cell "タグが木" "未確認（取得の失敗" "PD-17a タグがコミットに解決しなければ未確認（取得の失敗）"
    expect_out_has "タグ v5 がコミットに解決しない" "PD-17b 観測にコミットに解決しないことを書く"
    expect_cell "タグの応答が JSON でない" "未確認（取得の失敗" "PD-17c gh の応答が JSON でなければ未確認（取得の失敗）"
    expect_cell "PR の取得の失敗" "未確認（取得の失敗" "PD-17d pr view の失敗は未確認（取得の失敗）"
    expect_out_has "#20: gh: Server Error (HTTP 502)" "PD-17e pr view の失敗の観測に PR 番号と gh の 1 行目"
    expect_cell "比較の応答が不正" "未確認（取得の失敗" "PD-17f compare の status が想定外なら未確認（behind_by=0 でも確認済みにしない）"
    expect_cell "run list の失敗" "未確認（取得の失敗" "PD-17g run list の失敗は未確認（取得の失敗）"
    expect_cell "run list が配列でない" "未確認（取得の失敗" "PD-17h run list が配列でなければ未確認（取得の失敗）"
    expect_cell "jobs が読めない" "未確認（取得の失敗" "PD-17i jobs の行が JSON でなければ未確認（取得の失敗）"
    expect_cell "完了時刻が空" "未確認（取得の失敗" "PD-17j min_age があり完了時刻が読めなければ未確認（待ちを飛ばさない）"
    expect_rc 3 "PD-17k 未確認だけなら rc=3"

    # 捕まえない例外（pr view が配列を返す）は rc=5（1 の「食い違い」と衝突させない）
    new_case fb-unexpected
    gh_rules <<EOF
[ $TAG_RULES,
  {"m": "^pr view 30 --repo o/infra", "out": []}
]
EOF
    printf '[premise:a]\nkind = tag-contains\nrepo = o/infra\nref = v1\nprs = 30\n' >"$CASE/checks.ini"
    run_cli
    if [[ "$RC" == 5 && "$ERR" == 想定外:* ]]; then pass "PD-17l 捕まえない例外は rc=5・stderr は「想定外:」"; else fail "PD-17l 捕まえない例外は rc=5（rc=${RC}・${ERR:0:200}）"; fi

    # gh が実行できない（存在しない解釈系）→ 未確認（取得の失敗）
    new_case fb-oserror
    mkdir -p "$CASE/badbin"
    printf '#!/no/such/interpreter\n' >"$CASE/badbin/gh"
    chmod +x "$CASE/badbin/gh"
    printf '[premise:a]\nlabel = gh が起動しない\nkind = tag-contains\nrepo = o/infra\nref = v1\nprs = 1\n' >"$CASE/checks.ini"
    RUN_PATH="$CASE/badbin" run_cli
    expect_cell "gh が起動しない" "未確認（取得の失敗" "PD-17m gh が起動できなければ未確認（取得の失敗）"

    # --- aws ---
    new_case fb-aws
    aws_rules <<EOF
[
  {"m": "--subscription-arn ${SUB_ARN} --profile badpolicy ", "out": {"Attributes": {"FilterPolicyScope": "MessageAttributes", "FilterPolicy": "{not json"}}},
  {"m": "--subscription-arn ${SUB_ARN} --profile noattrs ", "out": {"Protocol": "sqs"}},
  {"m": "--subscription-arn ${SUB_ARN} --profile denied ", "err": "An error occurred (InvalidParameter) when calling the GetSubscriptionAttributes operation\n", "rc": 254},
  {"m": "describe-services --cluster c1 --services s1 --profile noservice ", "out": {"services": []}},
  {"m": "describe-services --cluster c1 --services s1 --profile noprimary ", "out": {"services": [{"deployments": [{"status": "ACTIVE", "taskDefinition": "worker:12", "runningCount": 1}]}]}},
  {"m": "describe-services --cluster c1 --services s1 --profile twoprimary ", "out": {"services": [{"deployments": [{"status": "PRIMARY", "taskDefinition": "worker:12", "runningCount": 1, "rolloutState": "COMPLETED"}, {"status": "PRIMARY", "taskDefinition": "worker:12", "runningCount": 1, "rolloutState": "COMPLETED"}]}]}}
]
EOF
    {
        for p in badpolicy noattrs denied; do
            printf '[premise:sns-%s]\nlabel = sns %s\nkind = aws-sns-filter\nprofile = %s\nregion = ap-northeast-1\nsubscription_arn = %s\nkey = eventType\nprefixes =\n    urn:x:a:\n\n' "$p" "$p" "$p" "$SUB_ARN"
        done
        for p in noservice noprimary twoprimary; do
            printf '[premise:ecs-%s]\nlabel = ecs %s\nkind = aws-ecs-old\nprofile = %s\nregion = ap-northeast-1\ncluster = c1\nservice = s1\ntask_definition = worker:12\n\n' "$p" "$p" "$p"
        done
    } >"$CASE/checks.ini"
    run_cli
    expect_cell "sns badpolicy" "未確認（取得の失敗" "PD-18a FilterPolicy の値が JSON でなければ未確認（取得の失敗）"
    expect_out_has "FilterPolicy が JSON でない" "PD-18b 観測に FilterPolicy の不正を書く（stdout の不正と区別）"
    expect_cell "sns noattrs" "未確認（取得の失敗" "PD-18c Attributes が無ければ未確認（取得の失敗）"
    expect_cell "sns denied" "未確認（取得の失敗" "PD-18d 資格以外の aws の失敗は未確認（取得の失敗）（資格なしにしない）"
    expect_cell "ecs noservice" "未確認（証跡なし（または権限なし））" "PD-18e サービスが無ければ未確認（証跡なし）"
    expect_cell "ecs noprimary" "未確認（取得の失敗" "PD-18f PRIMARY が 0 個なら未確認（取得の失敗）"
    expect_cell "ecs twoprimary" "未確認（取得の失敗" "PD-18g PRIMARY が 2 個なら未確認（取得の失敗）"

    # --- contract ---
    new_case fb-contract
    local lock_nopkg lock_badver
    lock_nopkg="$("$PY" -c 'import json,sys; print(json.dumps(sys.argv[1].replace("@s/api-contract","@s/other")))' "$LOCK_OK")"
    lock_badver="$("$PY" -c 'import json,sys; print(json.dumps(sys.argv[1].replace("version: 0.0.12\n","version: 0.0.12-beta\n",1)))' "$LOCK_OK")"
    local lock_nover lock_far
    # 1 つ目の importer の package に version: が無く、すぐ下に別の package の version がある
    lock_nover="$("$PY" -c 'import json,sys; print(json.dumps(sys.argv[1]))' "lockfileVersion: '9.0'

importers:

  apps/web:
    dependencies:
      '@s/api-contract':
        specifier: 0.0.12
      '@s/other':
        version: 9.9.9
")"
    # version: がキーから 4 行目にある
    lock_far="$("$PY" -c 'import json,sys; print(json.dumps(sys.argv[1]))' "lockfileVersion: '9.0'

importers:

  apps/web:
    dependencies:
      '@s/api-contract':
        specifier: 0.0.12
        optional: false
        dev: false
        version: 0.0.12
")"
    gh_rules <<EOF
[ $TAG_RULES,
  {"m": "^api repos/o/fe/git/ref/tags/v7$", "out": {"object": {"type": "commit", "sha": "7777777777777777777777777777777777777777"}}},
  {"m": "^api repos/o/fe/git/ref/tags/v8$", "out": {"object": {"type": "commit", "sha": "8888888888888888888888888888888888888888"}}},
  {"m": "^run list --repo o/be --workflow listfail\\\\.yml ", "err": "gh: Server Error (HTTP 502)\n", "rc": 1},
  {"m": "^run list --repo o/be --workflow prog\\\\.yml ", "out": [{"databaseId": 80, "status": "in_progress", "conclusion": "", "url": "u80"}]},
  {"m": "^run list --repo o/be --workflow viewfail\\\\.yml ", "out": [{"databaseId": 81, "status": "completed", "conclusion": "success", "url": "u81"}]},
  {"m": "^run list --repo o/be --workflow publish\\\\.yml ", "out": [{"databaseId": 70, "status": "completed", "conclusion": "success", "url": "u70"}]},
  {"m": "^run list --repo o/be --workflow multi\\\\.yml ", "out": [{"databaseId": 82, "status": "completed", "conclusion": "success", "url": "u82"}]},
  {"m": "^run view 82 --repo o/be --log$", "out": "Publish\tA\t2026-12-14T07:40:00Z Publishing 1.0.0\nPublish\tB\t2026-12-14T07:41:00Z Publishing 0.0.12\n"},
  {"m": "^run list --repo o/be --workflow other\\\\.yml ", "out": [{"databaseId": 83, "status": "completed", "conclusion": "success", "url": "u83"}]},
  {"m": "^run view 83 --repo o/be --log$", "out": "Publish\tA\t2026-12-14T07:40:00Z Publishing 0.0.1 of @other/pkg\n"},
  {"m": "^run list --repo o/be --workflow named\\\\.yml ", "out": [{"databaseId": 84, "status": "completed", "conclusion": "success", "url": "u84"}]},
  {"m": "^run view 84 --repo o/be --log$", "out": "Publish\tA\t2026-12-14T07:40:00Z Publishing 0.0.1 of @other/pkg\nPublish\tB\t2026-12-14T07:41:00Z Publishing 0.0.12 of @s/api-contract\n"},
  {"m": "^run list --repo o/be --workflow before\\\\.yml ", "out": [{"databaseId": 85, "status": "completed", "conclusion": "success", "url": "u85"}]},
  {"m": "^run view 85 --repo o/be --log$", "out": "Publish\tA\t2026-12-14T07:40:00Z @other/pkg: Publishing 0.0.12\n"},
  {"m": "^run list --repo o/be --workflow tgtbefore\\\\.yml ", "out": [{"databaseId": 86, "status": "completed", "conclusion": "success", "url": "u86"}]},
  {"m": "^run view 86 --repo o/be --log$", "out": "Publish\tA\t2026-12-14T07:40:00Z @s/api-contract: Publishing 0.0.12\n"},
  {"m": "^run list --repo o/be --workflow jobname\\\\.yml ", "out": [{"databaseId": 87, "status": "completed", "conclusion": "success", "url": "u87"}]},
  {"m": "^run view 87 --repo o/be --log$", "out": "Publish @s/api-contract\tA\t2026-12-14T07:40:00Z @other/pkg: Publishing 0.0.12\n"},
  {"m": "^run list --repo o/be --workflow tabbody\\\\.yml ", "out": [{"databaseId": 88, "status": "completed", "conclusion": "success", "url": "u88"}]},
  {"m": "^run view 88 --repo o/be --log$", "out": "Publish\tA\t2026-12-14T07:40:00Z @other/pkg:\tPublishing 0.0.12\n"},
  {"m": "^run view 81 --repo o/be --log$", "err": "gh: Server Error (HTTP 502)\n", "rc": 1},
  {"m": "^run view 70 --repo o/be --log$", "out": "Publish\tBump version\t2026-12-14T07:40:00Z Publishing 0.0.12\n"},
  {"m": "repos/o/fe/contents/pnpm-lock\\\\.yaml\\\\?ref=$S2$", "err": "gh: Server Error (HTTP 502)\n", "rc": 1},
  {"m": "repos/o/fe/contents/pnpm-lock\\\\.yaml\\\\?ref=7777777777777777777777777777777777777777$", "out": $lock_nopkg},
  {"m": "repos/o/fe/contents/pnpm-lock\\\\.yaml\\\\?ref=8888888888888888888888888888888888888888$", "out": $lock_badver},
  {"m": "^api repos/o/fe/git/ref/tags/v10$", "out": {"object": {"type": "commit", "sha": "aaaa000000000000000000000000000000000010"}}},
  {"m": "^api repos/o/fe/git/ref/tags/v11$", "out": {"object": {"type": "commit", "sha": "aaaa000000000000000000000000000000000011"}}},
  {"m": "repos/o/fe/contents/pnpm-lock\\\\.yaml\\\\?ref=aaaa000000000000000000000000000000000010$", "out": $lock_nover},
  {"m": "repos/o/fe/contents/pnpm-lock\\\\.yaml\\\\?ref=aaaa000000000000000000000000000000000011$", "out": $lock_far}
]
EOF
    {
        for spec in "listfail:listfail.yml:v1" "prog:prog.yml:v1" "viewfail:viewfail.yml:v1" "lockfail:publish.yml:v1" "nopkg:publish.yml:v7" "badver:publish.yml:v8" "nover:publish.yml:v10" "far:publish.yml:v11" "multi:multi.yml:v11" "otherpkg:other.yml:v11" "named:named.yml:v11" "before:before.yml:v11" "tgtbefore:tgtbefore.yml:v11" "jobname:jobname.yml:v11" "tabbody:tabbody.yml:v11"; do
            IFS=: read -r name wf ref <<<"$spec"
            printf '[premise:c-%s]\nlabel = 契約 %s\nkind = contract-version\nrepo = o/be\nworkflow = %s\ncommit = %s\npackage = @s/api-contract\nconsumer_repo = o/fe\nconsumer_ref = %s\nconsumer_lockfile = pnpm-lock.yaml\n\n' "$name" "$name" "$wf" "$M1" "$ref"
        done
    } >"$CASE/checks.ini"
    run_cli
    expect_cell "契約 listfail" "未確認（取得の失敗" "PD-19a 発行の run list の失敗は未確認（取得の失敗）"
    expect_cell "契約 prog" "未確認（進行中）" "PD-19b 発行の run が進行中なら未確認（進行中）"
    expect_cell "契約 viewfail" "未確認（取得の失敗" "PD-19c run view の失敗は未確認（取得の失敗）"
    expect_cell "契約 lockfail" "未確認（取得の失敗" "PD-19d lockfile の取得の失敗は未確認（取得の失敗）"
    expect_cell "契約 nopkg" "未確認（証跡なし（または権限なし））" "PD-19e lockfile に package が無ければ未確認（証跡なし）"
    expect_cell "契約 badver" "未確認（取得の失敗" "PD-19f 数字でない版は比べず未確認（取得の失敗）"
    expect_cell "契約 nover" "未確認（証跡なし（または権限なし））" "PD-19g package に version: が無ければ、下の別の package の版を拾わない"
    expect_cell "契約 far" "確認済み" "PD-19h version: がキーから離れていても、同じエントリの中なら読む"
    expect_cell "契約 multi" "未確認（取得の失敗" "PD-19i log の Publishing の版が 2 つ以上なら、最初の版を採らず未確認"
    expect_out_has "版が 1 つに決まらない" "PD-19j 観測に版が決まらないことを書く"
    expect_cell "契約 otherpkg" "未確認（証跡なし（または権限なし））" "PD-19k 別のパッケージ名の Publishing の行だけなら版に採らない（確認済みにしない）"
    expect_cell "契約 named" "確認済み" "PD-19l 対象のパッケージ名の行の版を採り、別のパッケージの行は数えない"
    expect_cell "契約 before" "未確認（証跡なし（または権限なし））" "PD-19m 別のパッケージ名が版の前にある行も版に採らない"
    expect_cell "契約 tgtbefore" "確認済み" "PD-19n 対象のパッケージ名が版の前にある行の版を採る"
    expect_cell "契約 jobname" "未確認（証跡なし（または権限なし））" "PD-19o ジョブ名の対象名で、本文の別のパッケージの版を採らない"
    expect_cell "契約 tabbody" "未確認（証跡なし（または権限なし））" "PD-19p 本文がタブを含んでも、本文の別のパッケージ名を落とさない"

    # --- 引数・時刻（rc=2。外を呼ばない） ---
    new_case fb-args
    printf '[premise:a]\nkind = tag-contains\nrepo = o/infra\nref = v1\nprs = 1\n' >"$CASE/checks.ini"
    run_cli --timeout 0
    if [[ "$RC" == 2 && "$ERR" == 引数:* ]]; then pass "PD-20a --timeout 0 は rc=2・stderr は「引数:」"; else fail "PD-20a --timeout 0 は rc=2（rc=${RC}・${ERR}）"; fi
    run_cli --no-such-flag
    if [[ "$RC" == 2 && "$ERR" == *"引数: 引数が不正"* ]]; then pass "PD-20b 知らない引数は rc=2"; else fail "PD-20b 知らない引数は rc=2（rc=${RC}・${ERR}）"; fi
    NOW=yesterday run_cli
    if [[ "$RC" == 2 && "$ERR" == 定義:*PREDEPLOY_CHECK_NOW* ]]; then pass "PD-20c PREDEPLOY_CHECK_NOW が読めなければ rc=2"; else fail "PD-20c PREDEPLOY_CHECK_NOW が読めなければ rc=2（rc=${RC}・${ERR}）"; fi
    no_calls "PD-20d 引数・時刻の誤りでは外を呼ばない"
}

# ============================================================
run_misc_tests() {
    # --- 前提（rc=4） ---
    new_case nochecks
    OUT="$(PATH="$FAKEBIN:/usr/bin:/bin" "$PY" "$CLI" --checks "$CASE/none.ini" 2>"$CASE/err")"; RC=$?; ERR="$(cat "$CASE/err")"
    if [[ "$RC" == 4 && "$ERR" == 前提:* ]]; then pass "PD-10a --checks が無ければ rc=4・stderr は「前提:」"; else fail "PD-10a --checks が無ければ rc=4（rc=${RC}・${ERR}）"; fi
    new_case nogh
    printf '[premise:a]\nkind = tag-contains\nrepo = o/infra\nref = v1\nprs = 1\n' >"$CASE/checks.ini"
    RUN_PATH="$BASE/nogh" run_cli
    if [[ "$RC" == 4 && "$ERR" == 前提:* ]]; then
        pass "PD-10b gh が無ければ rc=4"
    else
        fail "PD-10b gh が無ければ rc=4（rc=${RC}・${ERR}）"
    fi
    # record だけなら gh が無くても動く
    new_case nogh-record
    printf '試験の投影: env=stg ref=v1 count=1 at=x evidence=y\n' >"$CASE/s.md"
    printf '[premise:a]\nlabel = gh 無しの record\nkind = record\nfile = %s\nenv = stg\nref = v1\n' "$CASE/s.md" >"$CASE/checks.ini"
    RUN_PATH="$BASE/nogh:/usr/bin:/bin" run_cli
    expect_rc 0 "PD-10c gh を使わない定義は gh が無くても流れ、全部確認済みなら rc=0"
    expect_out_has "全体: 確認済み" "PD-10d 全体は確認済み"

    # --- --out ---
    new_case out
    printf '試験の投影: env=stg ref=v1 count=1 at=x evidence=y\n' >"$CASE/s.md"
    printf '[premise:a]\nlabel = 出力\nkind = record\nfile = %s\nenv = stg\nref = v1\n\n[premise:b]\nlabel = 未確定\nkind = record\nfile = %s\nenv = stg\nref =\n' "$CASE/s.md" "$CASE/s.md" >"$CASE/checks.ini"
    run_cli --out "$CASE/result.md"
    local first
    first="$(cat "$CASE/result.md" 2>/dev/null)"
    if [[ -n "$first" ]] && [[ "$(grep -v '^# ' <<<"$first")" == "$(grep -v '^# ' <<<"$OUT")" ]]; then pass "PD-11a --out に stdout と同じ表を書く"; else fail "PD-11a --out に stdout と同じ表を書く"; fi
    NOW=2026-12-21T08:00:00Z run_cli --out "$CASE/result.md"
    if [[ "$(grep -v '^# ' "$CASE/result.md")" == "$(grep -v '^# ' <<<"$first")" ]]; then pass "PD-11b 2 回流すと取得時刻の行を除いて同じ（冪等）"; else fail "PD-11b 2 回流すと取得時刻の行を除いて同じ"; fi
    run_cli --out "$CASE/no/such/dir/result.md"
    if [[ "$RC" == 3 && "$ERR" == *"前提: --out に書けない"* ]] && grep -qF "| 出力 | 確認済み" <<<"$OUT"; then
        pass "PD-11c --out に書けなくても表は stdout・stderr に前提・rc は表の結論（3）"
    else
        fail "PD-11c --out に書けない（rc=${RC}・stderr: ${ERR}）"
    fi

    mkdir -p "$CASE/outdir/result.md"
    run_cli --out "$CASE/outdir/result.md"
    if [[ "$RC" == 3 && "$ERR" == *"前提: --out に書けない"* ]] && [[ -z "$(ls -A "$CASE/outdir" | grep '^\.predeploy-')" ]]; then
        pass "PD-11d --out の置き換えに失敗しても一時ファイルを残さない"
    else
        fail "PD-11d --out の置き換えに失敗（rc=${RC}・残り: $(ls -A "$CASE/outdir")）"
    fi

    # --- 時間切れ ---
    new_case timeout
    gh_rules <<EOF
[ {"m": "git/ref/tags/v1$", "sleep": 5, "out": {"object": {"type": "commit", "sha": "$S1"}}} ]
EOF
    printf '[premise:a]\nlabel = 遅い\nkind = tag-contains\nrepo = o/infra\nref = v1\nprs = 1\n' >"$CASE/checks.ini"
    local t0 t1
    t0=$(date +%s)
    run_cli --timeout 1
    t1=$(date +%s)
    expect_cell "遅い" "未確認（取得の失敗）" "PD-12a 1 呼び出しが --timeout を超えたら未確認（取得の失敗）"
    expect_out_has "時間切れ（1 秒）" "PD-12c 観測に時間切れと書く"
    if (( t1 - t0 < 5 )); then pass "PD-12b 時間切れで待たずに進む（$((t1 - t0)) 秒）"; else fail "PD-12b 時間切れで待たずに進む（$((t1 - t0)) 秒）"; fi

    # --- セルの | と改行 ---
    new_case pipe
    gh_rules <<'EOF'
[ {"m": "git/ref/tags/v1$", "err": "bad | thing\nsecond line\n", "rc": 1} ]
EOF
    printf '[premise:a]\nlabel = 縦棒\nkind = tag-contains\nrepo = o/infra\nref = v1\nprs = 1\n' >"$CASE/checks.ini"
    run_cli
    local row cols
    row="$(grep -F '| 縦棒 |' <<<"$OUT")"
    cols="$(awk -F'|' '{print NF}' <<<"$row")"
    if [[ -n "$row" && "$cols" == 7 ]] && ! grep -q 'second line' <<<"$OUT"; then pass "PD-13 観測の | と改行で表の列が崩れない"; else fail "PD-13 観測の | と改行で表の列が崩れない（列 ${cols}・行: ${row}）"; fi

    # --- 全部確認済みは rc=0・食い違い＋未確認は rc=1 ---
    new_case mixed
    printf '試験の投影: env=stg ref=v1 count=2 at=x evidence=y\n' >"$CASE/s.md"
    printf '[premise:a]\nlabel = 食い違い側\nkind = record\nfile = %s\nenv = stg\nref = v1\n\n[premise:b]\nlabel = 未確認側\nkind = record\nfile = %s\nenv = stg\nref =\n' "$CASE/s.md" "$CASE/s.md" >"$CASE/checks.ini"
    run_cli
    expect_rc 1 "PD-14a 食い違いと未確認が混ざれば rc=1"
    expect_out_has "全体: 食い違い（食い違い 1・未確認 1・確認済み 0）" "PD-14b 全体の行に件数"
}

# ============================================================
run_example_tests() {
    # 手順書の INI の例をそのまま読ませる（値は偽の値に置き換えたもの）。rc=2 にならず、空の ref の節が未確認になる
    new_case example
    gh_rules <<<"[ $TAG_RULES ]"
    "$PY" - "$DOC" "$CASE/checks.ini" <<'PYEOF'
import re, sys
doc = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"<!-- predeploy-example -->\s*```ini\n(.*?)```", doc, re.S)
open(sys.argv[2], "w", encoding="utf-8").write(m.group(1) if m else "")
PYEOF
    if [[ ! -s "$CASE/checks.ini" ]]; then
        fail "PD-15 手順書に INI の例（<!-- predeploy-example --> の直後の ini）が無い"
        return
    fi
    run_cli
    if [[ "$RC" != 2 && "$RC" != 4 && "$RC" != 5 ]]; then pass "PD-15a 手順書の INI の例は定義の誤りにならない（rc=${RC}）"; else fail "PD-15a 手順書の INI の例が rc=${RC}（${ERR:0:200}）"; fi
    if grep -q '未確認（対象が未確定）' <<<"$OUT"; then pass "PD-15b 例の空の ref の節が未確認（対象が未確定）"; else fail "PD-15b 例の空の ref の節が未確認（対象が未確定）"; fi
}

# ============================================================
check_read_only() {
    # 全ケースの外の呼び出しを集めて、書き込みの引数・操作が無いことを見る
    local all="$WORK/all-calls.log"
    cat "$WORK"/*/calls.log >"$all" 2>/dev/null || true
    if [[ ! -s "$all" ]]; then fail "PD-16 外の呼び出しの記録が空（検査が空振り）"; return; fi
    "$PY" - "$all" <<'PYEOF'
import json, sys
bad = []
n = 0
for line in open(sys.argv[1], encoding="utf-8"):
    tool, raw = line.rstrip("\n").split("\t", 1)
    a = json.loads(raw)
    n += 1
    if tool == "gh":
        if a[:1] == ["api"]:
            if any(x in ("-X", "--method", "-f", "-F", "--field", "--raw-field", "--input") for x in a):
                bad.append(a)
        elif a[:2] not in (["run", "list"], ["run", "view"], ["pr", "view"]):
            bad.append(a)
    elif tool == "aws":
        if a[:2] not in (["sns", "get-subscription-attributes"], ["ecs", "describe-services"]):
            bad.append(a)
print("%d %d" % (n, len(bad)))
for b in bad[:3]:
    print(b)
PYEOF
}

run_wiring_tests() {
    # --- PD-W: 手順書の配線 ---
    if [[ ! -f "$DOC" ]]; then fail "PD-W0 reference/predeploy.md が無い"; return; fi
    local n
    n="$(grep -c 'reference/predeploy.md' "$SKILLMD")"
    if (( n >= 4 )); then pass "PD-W1 SKILL.md が predeploy.md を 4 か所以上で名指しする（${n}）"; else fail "PD-W1 SKILL.md が predeploy.md を 4 か所以上で名指しする（${n}）"; fi
    if grep -q '^| `./reference/predeploy.md` |' "$SKILLMD"; then pass "PD-W2 補助ドキュメントの表に行がある"; else fail "PD-W2 補助ドキュメントの表に行がある"; fi
    # 4 の「配備の依頼」が、出来事の処理の節の中にあり、④を書く前に流すと書く
    if awk '/^### 4\. 出来事の処理/{in4=1} /^### 5\./{in4=0} in4 && /\*\*配備の依頼\*\*/ && /predeploy.md/ && /④/ && /前に/' "$SKILLMD" | grep -q .; then
        pass "PD-W3 4 の「配備の依頼」が④を書く前に照合を流すと書く"
    else
        fail "PD-W3 4 の「配備の依頼」が④を書く前に照合を流すと書く"
    fi
    if awk '/^### 2\. 監督の開始/{in2=1} /^### 3\./{in2=0} in2 && /predeploy.md/' "$SKILLMD" | grep -q .; then pass "PD-W4 2 の監督の開始から名指しする"; else fail "PD-W4 2 の監督の開始から名指しする"; fi
    if awk '/^### 7\. 終わり/{in7=1} /^## 書かないもの/{in7=0} in7 && /predeploy.md/' "$SKILLMD" | grep -q .; then pass "PD-W5 7 の終わりから名指しする"; else fail "PD-W5 7 の終わりから名指しする"; fi
    if grep -q 'series-run は本番の状態を判定しない' "$SKILLMD"; then pass "PD-W6 「series-run は本番の状態を判定しない」を保つ"; else fail "PD-W6 「series-run は本番の状態を判定しない」を保つ"; fi
    local w
    for w in 'scripts/predeploy_check.py' 'rc=0' 'rc=1' 'rc=3' 'rc=2' 'rc=4' 'rc=5' '試験の投影: env=' 'result-<YYYYMMDD-HHMMSS>.md' '前提: --out に書けない'; do
        if grep -qF -- "$w" "$DOC"; then pass "PD-W7 predeploy.md が「${w}」を書く"; else fail "PD-W7 predeploy.md が「${w}」を書く"; fi
    done
}

# ============================================================
PYS=(python3)
if [[ -x /usr/bin/python3 ]] && \
    [[ "$(/usr/bin/python3 -c 'import sys; print(sys.version)')" != "$(python3 -c 'import sys; print(sys.version)')" ]]; then
    PYS+=(/usr/bin/python3)
fi

run_no=0
for PY0 in "${PYS[@]}"; do
    run_no=$((run_no + 1))
    PY="$("$PY0" -c 'import sys; print(sys.executable)')"
    WORK="$BASE/run-$run_no"
    mkdir -p "$WORK"
    make_fakes
    LABEL="[$("$PY" -c 'import sys; print("py%d.%d" % sys.version_info[:2])')] "
    echo "== ${PY0}（$("$PY" --version 2>&1)）=="
    if [[ ! -f "$CLI" ]]; then
        fail "PD-0 CLI が無い: $CLI"
        continue
    fi
    run_resolve_and_tag_tests
    run_file_tests
    run_deploy_tests
    run_aws_tests
    run_record_tests
    run_contract_tests
    run_definition_error_tests
    run_failure_branch_tests
    run_misc_tests
    run_example_tests
    read -r ncalls nbad < <(check_read_only | head -1)
    if [[ "${ncalls:-0}" -gt 0 && "${nbad:-1}" == 0 ]]; then
        pass "PD-16 外の呼び出し ${ncalls} 件はすべて読みだけ"
    else
        fail "PD-16 外の呼び出しに書き込みがある・記録が空（${ncalls:-?} 件中 ${nbad:-?} 件）: $(check_read_only | sed -n 2,4p)"
    fi
done

LABEL=""
run_wiring_tests

echo
echo "${pass_count} passed / ${fail_count} failed（python: ${PYS[*]}）"
[[ "$fail_count" -eq 0 ]] || exit 1
