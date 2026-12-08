#!/usr/bin/env bash
# shared/scripts/stg-preflight.py（STG 検証の前に、組織・権限・所属・合成データ・配備を読みだけで 1 表に出す CLI）の挙動テスト。
#
# 守りたいのは「読みでない SQL・許可外の data source・ローカルでない gateway では 1 本も投げない」
# 「読み取り専用でない接続では残りを投げない」「クエリは直列で、期限切れの後は重ねない」
# 「承認外の組織は割当 0 でも OK にしない」「NG・ERR があれば rc=1（要確認だけなら rc=0）」。
# どれも壊れると共有の検証環境に書き込む・負荷を重ねる・検証の前提の不足を見逃すだけで、通常の動作では気づけない。
#
# 実物の Redash・gateway・gh には一切つながない。偽の gateway は fixtures/stg-preflight/fake_gateway.py
# （127.0.0.1 の空きポートで MCP の JSON-RPC を SSE で返す）、偽の gh は PATH の先頭に置く。
# python3 と /usr/bin/python3（3.9）の両方で流す。
#
# 起動: bash shared/scripts/tests/test-stg-preflight.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
PF="$REPO_ROOT/shared/scripts/stg-preflight.py"
FIX="$SCRIPT_DIR/fixtures/stg-preflight"
GWPY="$FIX/fake_gateway.py"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'
pass_count=0
fail_count=0
pass() { echo -e "${GREEN}[PASS]${NC} $1"; pass_count=$((pass_count + 1)); }
fail() { echo -e "${RED}[FAIL]${NC} $1"; fail_count=$((fail_count + 1)); }

WORK="$(mktemp -d)"
GWPID=""
cleanup() { [[ -n "$GWPID" ]] && kill "$GWPID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

# 偽の gh: gh run list --repo R --workflow W --branch B --limit N --json …
# $FAKE_GH_DIR/<workflow>.json を返し、<workflow>.rc があればその終了コードで落ちる
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'EOF2'
#!/usr/bin/env bash
echo "gh $*" >> "$FAKE_GH_DIR/calls.log"
[[ "$1 $2" == "run list" ]] || { echo "fake gh: 想定外: $*" >&2; exit 2; }
wf=""
while [[ $# -gt 0 ]]; do
  case "$1" in --workflow) wf="$2"; shift 2 ;; *) shift ;; esac
done
if [[ -f "$FAKE_GH_DIR/$wf.rc" ]]; then echo "gh: failed" >&2; exit "$(cat "$FAKE_GH_DIR/$wf.rc")"; fi
cat "$FAKE_GH_DIR/$wf.json"
EOF2
chmod +x "$WORK/bin/gh"

OK_RUN='[{"databaseId":2,"status":"completed","conclusion":"success","headSha":"a1b2c3d4e5f60718"}]'
BUSY_RUN='[{"databaseId":3,"status":"in_progress","conclusion":null,"headSha":"ffffffffffff"},{"databaseId":2,"status":"completed","conclusion":"success","headSha":"a1b2c3d4e5f60718"}]'

# 全部 OK の既定シナリオ（割当 0・合成の人 5・所属 1・権限 1）
OK_RULES='[{"match":"assignments","default":0},{"match":"synthetic_people","default":5},{"match":"memberships","default":1},{"match":"permissions","default":1}]'

# new_case <名前>: 設定・gh・シナリオを既定で作り、ケースのディレクトリを D に入れる
new_case() {
  D="$WORK/$1"
  mkdir -p "$D/conf" "$D/gh"
  cat > "$D/conf/acme__api.conf" <<EOF2
# 見本の conf（固有名なし）
REDASH_DATA_SOURCE=7
ALLOW_DATA_SOURCES=7
APPROVED_ORGS=org-a,org-b,org-c,org-d
DEPLOY_TARGETS=acme/api:deploy-a.yaml:main,acme/api:deploy-b.yaml:main
VERIFIER_EMAIL=verifier@example.com
COMMON_CHECKS=$FIX/common.ini
UNKNOWN_KEY=ignored
EOF2
  echo "$OK_RUN" > "$D/gh/deploy-a.yaml.json"
  echo "$OK_RUN" > "$D/gh/deploy-b.yaml.json"
  echo "{\"rules\":$OK_RULES}" > "$D/scenario.json"
  cp "$FIX/checks.ini" "$D/checks.ini"
}

# run_pf <名前（new_case 済み）> <引数…>: 偽の gateway を立てて CLI を流す。RC・OUT・ERR・LOG を残す
run_pf() {
  local d="$WORK/$1"; shift
  rm -f "$d/port" "$d/log" "$d/log.max"
  python3 "$GWPY" "$d/scenario.json" "$d/port" "$d/log" &
  GWPID=$!
  local i
  for i in $(seq 1 100); do [[ -s "$d/port" ]] && break; sleep 0.05; done
  local gw="http://127.0.0.1:$(cat "$d/port")/mcp"
  STG_PREFLIGHT_CONFIG_DIR="$d/conf" FAKE_GH_DIR="$d/gh" PATH="${PF_PATH:-$WORK/bin:$PATH}" \
    "$PY" "$PF" ${PF_SCRIPT:+"$PF_SCRIPT"} --product acme/api --gateway "$gw" "$@" >"$d/out" 2>"$d/err"
  RC=$?
  kill "$GWPID" 2>/dev/null; wait "$GWPID" 2>/dev/null; GWPID=""
  OUT="$(cat "$d/out")"; ERR="$(cat "$d/err")"
  LOG="$d/log"; touch "$LOG"
}

# run_pf_raw: gateway を立てずに流す（gateway の URL は呼び出し側で渡す）
run_pf_raw() {
  local d="$WORK/$1"; shift
  STG_PREFLIGHT_CONFIG_DIR="$d/conf" FAKE_GH_DIR="$d/gh" PATH="$WORK/bin:$PATH" \
    "$PY" "$PF" --product acme/api "$@" >"$d/out" 2>"$d/err"
  RC=$?
  OUT="$(cat "$d/out")"; ERR="$(cat "$d/err")"
}

count_calls() { grep -c "\"tool\": \"$1\"" "$LOG" 2>/dev/null || true; }
total_calls() { grep -c '' "$LOG" 2>/dev/null || true; }
row() { printf '%s\n' "$OUT" | grep -F "| $1 |" | head -1; }

assert_rc() { # <名> <期待> 
  if [[ "${RC}" == "$2" ]]; then pass "$1 (rc=$2)"; else fail "$1: rc=${RC}（期待 $2）stderr: ${ERR}"; fi
}
assert_has() { # <名> <文字列> [<対象。既定 OUT>]
  local hay="${3-$OUT}"
  if printf '%s' "$hay" | grep -qF -- "$2"; then pass "$1"; else fail "$1: 「$2」が無い"; fi
}
assert_lacks() {
  local hay="${3-$OUT}"
  if printf '%s' "$hay" | grep -qF -- "$2"; then fail "$1: 「$2」がある"; else pass "$1"; fi
}
assert_eq() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1: 「$2」≠「$3」"; fi; }

for PY in python3 /usr/bin/python3; do
  echo "== $PY"
  P="[$PY] "

  # ---------------------------------------------------------------- AC-13 全部 OK
  new_case ok
  run_pf ok --checks "$D/checks.ini" --org org-a --org org-b --org org-c --org org-d
  assert_rc "${P}全部 OK" 0
  assert_has "${P}表の見出しが確かめ × 組織" "| 確かめ | 問い | org-a | org-b | org-c | org-d |"
  assert_has "${P}割当の行が組織ごとに OK" "| 割当の件数 = 0 | P-1 | OK | OK | OK | OK |"
  assert_has "${P}共通の checks（所属）も流れる" "| 検証ユーザーの所属 | P-4 | OK | OK | OK | OK |"
  assert_has "${P}検証用の組織の行" "| 検証用の組織 | — | OK | OK | OK | OK |"
  assert_has "${P}ブラウザの接続は要確認の固定行" "| ブラウザの接続 | — | 要確認 |"
  assert_has "${P}配備の行は最新の成功 run の SHA と進行中なし" "OK（最新の成功 run の SHA a1b2c3d・進行中なし）"
  assert_has "${P}配備の行は経路ごと" "| 配備 acme/api:deploy-b.yaml |"
  assert_has "${P}読み取り専用の接続 OK" "| 読み取り専用の接続 | — | OK |"
  assert_eq "${P}クエリは直列（同時 1）" "$(cat "$D/log.max")" "1"
  # 保存済みクエリは確かめごとに 1 本（組織数で増やさない）: 固定 1 + 確かめ 4
  assert_eq "${P}保存済みクエリは確かめごとに 1 本" "$(count_calls create_redash_query)" "5"
  assert_eq "${P}実行は固定 1 + 確かめ 4 × 組織 4" "$(count_calls execute_redash_query)" "17"
  assert_has "${P}組織は Redash のパラメータで渡す" '"parameters": {"org": "org-a"' "$(cat "$LOG")"
  assert_has "${P}SQL の置換子は Redash のパラメータに書き換える" "{{org}}" "$(cat "$LOG")"
  assert_lacks "${P}置換前の {org} は送らない" "'{org}'" "$(cat "$LOG")"

  # ---------------------------------------------------------------- --out
  run_pf ok --checks "$D/checks.ini" --org org-a --out "$D/result.md"
  assert_rc "${P}--out" 0
  if [[ -s "$D/result.md" ]] && diff -q "$D/out" "$D/result.md" >/dev/null; then pass "${P}--out は stdout と同じ表をファイルにも書く"; else fail "${P}--out のファイルが stdout の表と違う"; fi

  # ---------------------------------------------------------------- AC-15 12/1 の状態の形
  new_case bad
  echo '{"rules":[{"match":"assignments","default":12},{"match":"synthetic_people","default":1},{"match":"memberships","default":0},{"match":"permissions","default":0}]}' > "$D/scenario.json"
  run_pf bad --checks "$D/checks.ini" --org org-a --org org-b
  assert_rc "${P}12/1 の状態の形は rc=1" 1
  assert_has "${P}割当あり → NG" "| 割当の件数 = 0 | P-1 | NG（12） | NG（12） |"
  assert_has "${P}権限なし → NG" "| データ連携の権限 | P-2 | NG（0） | NG（0） |"
  assert_has "${P}合成の人 1 → NG" "| 合成の人 >= 5 | P-3 | NG（1） | NG（1） |"
  assert_has "${P}未所属 → NG" "| 検証ユーザーの所属 | P-4 | NG（0） | NG（0） |"
  assert_has "${P}ブラウザは要確認" "| ブラウザの接続 | — | 要確認 |"
  assert_has "${P}NG・要確認の一覧が最後に出る" "NG・ERR・要確認:"

  # ---------------------------------------------------------------- AC-21 承認外の組織
  new_case approve
  sed -i.bak 's/^APPROVED_ORGS=.*/APPROVED_ORGS=org-a/' "$D/conf/acme__api.conf"
  run_pf approve --checks "$D/checks.ini" --org org-a --org org-b
  assert_has "${P}承認外の組織は割当 0 でも要確認" "| 検証用の組織 | — | OK | 要確認 |"
  assert_has "${P}割当 0 の行自体は OK" "| 割当の件数 = 0 | P-1 | OK | OK |"
  assert_rc "${P}要確認だけなら rc=0" 0
  sed -i.bak '/^APPROVED_ORGS=/d' "$D/conf/acme__api.conf"
  run_pf approve --checks "$D/checks.ini" --org org-a
  assert_has "${P}APPROVED_ORGS が無ければすべて要確認" "| 検証用の組織 | — | 要確認 |"

  # ---------------------------------------------------------------- AC-22 読み取り専用の確かめ
  new_case ro
  echo "{\"readonly\":{\"su\":false,\"ro\":\"off\",\"w\":3},\"rules\":$OK_RULES}" > "$D/scenario.json"
  run_pf ro --checks "$D/checks.ini" --org org-a --org org-b
  assert_rc "${P}書き込める接続は rc=1" 1
  assert_has "${P}読み取り専用の接続が NG" "| 読み取り専用の接続 | — | NG"
  assert_eq "${P}残りの確かめを投げない（execute は 1 本）" "$(count_calls execute_redash_query)" "1"
  assert_has "${P}それでも表は出す" "| 確かめ | 問い |"
  echo "{\"readonly\":{\"su\":true,\"ro\":\"on\",\"w\":0},\"rules\":$OK_RULES}" > "$D/scenario.json"
  run_pf ro --checks "$D/checks.ini" --org org-a
  assert_rc "${P}superuser は NG" 1
  assert_eq "${P}superuser でも残りを投げない" "$(count_calls execute_redash_query)" "1"
  echo "{\"readonly\":{\"su\":false,\"ro\":\"off\",\"w\":0},\"rules\":$OK_RULES}" > "$D/scenario.json"
  run_pf ro --checks "$D/checks.ini" --org org-a
  assert_rc "${P}書ける表が 0 なら ro が off でも OK" 0

  # ---------------------------------------------------------------- AC-14 投げる前の拒否
  # 1 本の checks.ini を作って流し、rc=2・gateway への要求 0・stderr に当たった語、を確かめる
  reject_sql() { # <名> <SQL> <stderr に出るはずの語>
    new_case rej
    printf '[check:x]\nlabel = x\nscope = org\nsql = %s\nexpect = ==0\n' "$2" > "$D/c.ini"
    run_pf rej --checks "$D/c.ini" --org org-a
    if [[ "${RC}" == 2 && "$(total_calls)" == 0 ]] && printf '%s' "${ERR}" | grep -qiF -- "$3"; then
      pass "${P}拒否: $1"
    else
      fail "${P}拒否: $1（rc=${RC}・要求 $(total_calls)・stderr: ${ERR}）"
    fi
  }
  reject_sql "SELECT でも WITH でもない" "UPDATE t SET a = 1" "SELECT"
  reject_sql "文の途中の ;" "SELECT 1 AS n; SELECT 2 AS n" ";"
  reject_sql "data-modifying CTE" "WITH d AS (DELETE FROM t RETURNING 1) SELECT count(*) AS n FROM d" "DELETE"
  reject_sql "FOR UPDATE" "SELECT count(*) AS n FROM t FOR UPDATE" "UPDATE"
  reject_sql "FOR SHARE" "SELECT count(*) AS n FROM t FOR SHARE" "FOR SHARE"
  reject_sql "SELECT INTO" "SELECT 1 AS n INTO x FROM t" "INTO"
  reject_sql "pg_terminate_backend" "SELECT pg_terminate_backend(1) AS n" "pg_terminate_backend"
  reject_sql "pg_advisory_lock" "SELECT pg_advisory_lock(1) AS n" "pg_advisory"
  reject_sql "set_config" "SELECT set_config('a','b',false) AS n" "set_config"
  reject_sql "nextval" "SELECT nextval('s') AS n" "nextval"
  reject_sql "dblink" "SELECT dblink_exec('x','y') AS n" "dblink"
  reject_sql "lo_ 関数" "SELECT lo_unlink(1) AS n" "lo_"
  reject_sql "ドル引用符で隠した本文" "SELECT \$\$x\$\$ AS n" "ドル"
  reject_sql "引用識別子で隠した関数名" 'SELECT "pg_terminate_backend"(1) AS n' "pg_terminate_backend"
  reject_sql "引用識別子で隠した nextval" "SELECT \"nextval\"('s') AS n" "nextval"
  reject_sql "E 文字列（脱出の解釈が分かれる）" "SELECT count(*) AS n FROM t WHERE a = E'x' AND b = 1" "E'"
  reject_sql "U& 文字列" "SELECT U&'a' AS n" "U&"
  reject_sql "数字を含むタグのドル引用符" "SELECT \$a1\$'\$a1\$ AS n" "ドル"
  reject_sql "バックスラッシュ" "SELECT count(*) AS n FROM t WHERE a = 'x\\'" "バックスラッシュ"
  reject_sql "pg_sleep" "SELECT pg_sleep(100) AS n" "pg_sleep"
  reject_sql "WITH RECURSIVE" "WITH RECURSIVE r AS (SELECT 1 AS n) SELECT count(*) AS n FROM r" "RECURSIVE"
  reject_sql "置換子が文字列リテラルの外" "SELECT count(*) AS n FROM t LIMIT {org}" "文字列リテラル"
  reject_sql "未知の置換子" "SELECT count(*) AS n FROM t WHERE a = '{foo}'" "{foo}"
  reject_sql "Redash の二重波括弧" "SELECT count(*) AS n FROM t WHERE a = '{{org}}'" "{"
  # 文字列リテラル・コメントの中の語は誤検知しない（dry-run で通る）
  new_case lit
  printf "[check:x]\nlabel = x\nscope = org\nsql = SELECT count(*) AS n FROM t WHERE note = 'DELETE me' -- UPDATE here\nexpect = ==0\n" > "$D/c.ini"
  run_pf lit --checks "$D/c.ini" --org org-a --dry-run
  assert_rc "${P}リテラル・コメントの中の禁止語は通す" 0
  # 末尾の ; は許す
  printf "[check:x]\nlabel = x\nscope = org\nsql = SELECT count(*) AS n FROM t;\nexpect = ==0\n" > "$D/c.ini"
  run_pf lit --checks "$D/c.ini" --org org-a --dry-run
  assert_rc "${P}末尾の ; は許す" 0

  new_case rej2
  run_pf rej2 --checks "$D/checks.ini" --org "org';--"
  if [[ "${RC}" == 2 && "$(total_calls)" == 0 ]]; then pass "${P}拒否: 形の崩れた組織 ID"; else fail "${P}拒否: 組織 ID（rc=${RC}）"; fi
  sed -i.bak 's/^VERIFIER_EMAIL=.*/VERIFIER_EMAIL=a b@x/' "$D/conf/acme__api.conf"
  run_pf rej2 --checks "$D/checks.ini" --org org-a
  if [[ "${RC}" == 2 && "$(total_calls)" == 0 ]]; then pass "${P}拒否: 形の崩れたメール"; else fail "${P}拒否: メール（rc=${RC}）"; fi

  new_case rej3
  sed -i.bak 's/^REDASH_DATA_SOURCE=.*/REDASH_DATA_SOURCE=1/' "$D/conf/acme__api.conf"
  run_pf rej3 --checks "$D/checks.ini" --org org-a
  if [[ "${RC}" == 2 && "$(total_calls)" == 0 ]]; then pass "${P}拒否: 許可の一覧に無い data source"; else fail "${P}拒否: data source（rc=${RC}）"; fi
  assert_has "${P}  理由に ALLOW_DATA_SOURCES" "ALLOW_DATA_SOURCES" "${ERR}"
  sed -i.bak '/^ALLOW_DATA_SOURCES=/d' "$D/conf/acme__api.conf"
  sed -i.bak 's/^REDASH_DATA_SOURCE=.*/REDASH_DATA_SOURCE=7/' "$D/conf/acme__api.conf"
  run_pf rej3 --checks "$D/checks.ini" --org org-a
  if [[ "${RC}" == 2 && "$(total_calls)" == 0 ]]; then pass "${P}拒否: ALLOW_DATA_SOURCES が無い（拒否リストのように開かない）"; else fail "${P}拒否: ALLOW なし（rc=${RC}）"; fi
  echo "ALLOW_DATA_SOURCES=" >> "$D/conf/acme__api.conf"
  run_pf rej3 --checks "$D/checks.ini" --org org-a
  if [[ "${RC}" == 2 && "$(total_calls)" == 0 ]]; then pass "${P}拒否: ALLOW_DATA_SOURCES が空"; else fail "${P}拒否: ALLOW 空（rc=${RC}）"; fi

  new_case rej4
  run_pf_raw rej4 --checks "$D/checks.ini" --org org-a --gateway http://example.com/mcp
  assert_rc "${P}拒否: ローカルでない gateway" 2
  run_pf_raw rej4 --checks "$D/checks.ini" --org org-a --gateway http://127.0.0.1.example.com/mcp
  assert_rc "${P}拒否: 127.0.0.1 で始まるだけのホスト" 2

  # ---------------------------------------------------------------- AC-16 前提・部分的な失敗
  new_case down
  run_pf_raw down --checks "$D/checks.ini" --org org-a --gateway http://127.0.0.1:1/mcp
  assert_rc "${P}gateway に届かない" 4
  assert_has "${P}  起動の案内" "redash-gateway/start.sh" "${ERR}"
  echo '{"serverInfo":false}' > "$D/scenario.json"
  run_pf down --checks "$D/checks.ini" --org org-a
  assert_rc "${P}initialize が serverInfo を返さない" 4
  new_case noconf
  rm -f "$D/conf/acme__api.conf"
  run_pf noconf --checks "$D/checks.ini" --org org-a
  assert_rc "${P}conf が無い" 4
  assert_eq "${P}  conf が無ければ要求を投げない" "$(total_calls)" "0"

  new_case err
  echo "{\"rules\":[{\"match\":\"assignments\",\"default\":0,\"error\":\"iserror\"},{\"match\":\"synthetic_people\",\"default\":5},{\"match\":\"memberships\",\"default\":1},{\"match\":\"permissions\",\"default\":1}]}" > "$D/scenario.json"
  run_pf err --checks "$D/checks.ini" --org org-a --org org-b
  assert_rc "${P}isError はそのセルだけ ERR で rc=1" 1
  assert_has "${P}  割当の行が ERR" "| 割当の件数 = 0 | P-1 | ERR（"
  assert_has "${P}  他の確かめは続く" "| 合成の人 >= 5 | P-3 | OK | OK |"
  sed -i.bak 's/"iserror"/"rpc"/' "$D/scenario.json"
  run_pf err --checks "$D/checks.ini" --org org-a
  assert_rc "${P}JSON-RPC の error もそのセルだけ ERR" 1
  assert_has "${P}  割当の行が ERR（rpc）" "| 割当の件数 = 0 | P-1 | ERR（"

  new_case gh
  echo 1 > "$D/gh/deploy-b.yaml.rc"
  run_pf gh --checks "$D/checks.ini" --org org-a
  assert_rc "${P}gh の失敗は rc=1" 1
  assert_has "${P}  失敗した経路だけ ERR" "| 配備 acme/api:deploy-b.yaml | — | ERR（gh"
  assert_has "${P}  もう片方は OK" "| 配備 acme/api:deploy-a.yaml | — | OK（"
  rm -f "$D/gh/deploy-b.yaml.rc"
  echo "$BUSY_RUN" > "$D/gh/deploy-b.yaml.json"
  run_pf gh --checks "$D/checks.ini" --org org-a
  assert_rc "${P}片方だけ進行中なら rc=1" 1
  assert_has "${P}  進行中の経路は NG" "| 配備 acme/api:deploy-b.yaml | — | NG（進行中 1"
  assert_has "${P}  進行中でない経路は OK" "| 配備 acme/api:deploy-a.yaml | — | OK（"
  echo '[]' > "$D/gh/deploy-b.yaml.json"
  run_pf gh --checks "$D/checks.ini" --org org-a
  assert_has "${P}成功 run が無い経路は要確認" "| 配備 acme/api:deploy-b.yaml | — | 要確認（成功 run なし"
  assert_has "${P}gh は経路ごとの workflow・branch で呼ぶ" "--workflow deploy-a.yaml --branch main" "$(cat "$D/gh/calls.log")"

  # ---------------------------------------------------------------- AC-17 直列・期限
  new_case slow
  echo "{\"rules\":[{\"match\":\"assignments\",\"default\":0,\"delay\":3},{\"match\":\"synthetic_people\",\"default\":5},{\"match\":\"memberships\",\"default\":1},{\"match\":\"permissions\",\"default\":1}]}" > "$D/scenario.json"
  run_pf slow --checks "$D/checks.ini" --org org-a --org org-b --timeout 1
  assert_rc "${P}期限切れは rc=1" 1
  assert_has "${P}  期限切れのセル" "ERR（期限）"
  assert_has "${P}  以降のセルは先行のクエリが残る" "ERR（先行のクエリが残る）"
  # 固定 1 + 所属 2 + 権限 2 + 期限切れの 1 本 = 6。以降は投げない
  assert_eq "${P}  期限切れの後は execute を投げない" "$(count_calls execute_redash_query)" "6"
  assert_lacks "${P}  期限切れの後は新しい保存済みクエリも作らない" "synthetic_people" "$(cat "$LOG")"
  assert_eq "${P}  遅い応答があっても同時に処理した要求は 1" "$(cat "$D/log.max")" "1"
  sleep 2.5

  # ---------------------------------------------------------------- 保存済みクエリの使い回し
  new_case reuse
  run_pf reuse --checks "$D/checks.ini" --org org-a
  "$PY" - "$LOG" "$D/scenario.json" <<'EOF2'
import json, sys
existing, rid = [], 500
for line in open(sys.argv[1]):
    e = json.loads(line)
    if e.get("tool") == "create_redash_query":
        a = e["args"]
        existing.append({"id": rid, "name": a["name"], "query": a["query"]})
        rid += 1
sc = json.load(open(sys.argv[2]))
sc["existing"] = existing
json.dump(sc, open(sys.argv[2], "w"))
EOF2
  run_pf reuse --checks "$D/checks.ini" --org org-a
  assert_rc "${P}同じ名前の保存済みクエリがあれば使い回して rc=0" 0
  assert_eq "${P}  使い回せば作らない" "$(count_calls create_redash_query)" "0"
  assert_has "${P}  既存の ID で実行する" '"query_id": 500' "$(cat "$LOG")"
  assert_has "${P}  名前は [preflight] で始まる" "[preflight] acme/api" "$(cat "$D/scenario.json")"

  # ---------------------------------------------------------------- 複数行・プロキシ・使い回しの照合
  new_case multi
  echo '{"rules":[{"match":"assignments","raw_rows":[{"n":0},{"n":9}]},{"match":"synthetic_people","default":5},{"match":"memberships","default":1},{"match":"permissions","default":1}]}' > "$D/scenario.json"
  run_pf multi --checks "$D/checks.ini" --org org-a
  assert_has "${P}複数行を返す確かめは先頭行だけで OK にしない" "| 割当の件数 = 0 | P-1 | ERR（複数行"
  new_case proxy
  http_proxy=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 run_pf proxy --checks "$D/checks.ini" --org org-a
  assert_rc "${P}環境変数のプロキシを使わずローカルの gateway に届く" 0
  new_case stale
  run_pf stale --checks "$D/checks.ini" --org org-a
  "$PY" - "$LOG" "$D/scenario.json" <<'EOF2'
import json, sys
existing, rid = [], 500
for line in open(sys.argv[1]):
    e = json.loads(line)
    if e.get("tool") == "create_redash_query":
        a = e["args"]
        existing.append({"id": rid, "name": a["name"], "query": a["query"] + " OR 1=1", "data_source_id": 7})
        rid += 1
sc = json.load(open(sys.argv[2]))
sc["existing"] = existing
json.dump(sc, open(sys.argv[2], "w"))
EOF2
  run_pf stale --checks "$D/checks.ini" --org org-a
  assert_eq "${P}同名でも SQL が違う保存済みクエリは使い回さず作り直す" "$(count_calls create_redash_query)" "5"
  assert_lacks "${P}  書き換えられたクエリの ID では実行しない" '"query_id": 500' "$(cat "$LOG")"

  # ---------------------------------------------------------------- 配備の経路が無い・組織に依存しない行・最新の成功 run
  new_case nodep
  sed -i.bak '/^DEPLOY_TARGETS=/d' "$D/conf/acme__api.conf"
  run_pf nodep --checks "$D/checks.ini" --org org-a --org org-b
  assert_has "${P}DEPLOY_TARGETS が無ければ見ていないことを要確認で出す" "| 配備 | — | 要確認（DEPLOY_TARGETS が無い"
  echo "{\"readonly\":{\"su\":false,\"ro\":\"off\",\"w\":3},\"rules\":$OK_RULES}" > "$D/scenario.json"
  run_pf nodep --checks "$D/checks.ini" --org org-a --org org-b
  assert_has "${P}組織に依存しない行の問題は（組織なし）と出す" "- 読み取り専用の接続（組織なし）"
  new_case newest
  echo '[{"databaseId":9,"status":"completed","conclusion":"failure","headSha":"1111111aaaa"},{"databaseId":8,"status":"completed","conclusion":"success","headSha":"2222222bbbb"},{"databaseId":7,"status":"completed","conclusion":"success","headSha":"3333333cccc"}]' > "$D/gh/deploy-a.yaml.json"
  run_pf newest --checks "$D/checks.ini" --org org-a
  assert_has "${P}最新の成功 run の SHA（失敗 run と古い成功 run は選ばない）" "最新の成功 run の SHA 2222222・"

  # ---------------------------------------------------------------- 境界値・状態語・SQL を変えたときの保存済みクエリ
  new_case edge
  echo '{"rules":[{"match":"assignments","by_org":{"org-a":1},"default":0},{"match":"synthetic_people","by_org":{"org-a":4},"default":5},{"match":"memberships","by_org":{"org-a":0},"default":1},{"match":"permissions","default":1}]}' > "$D/scenario.json"
  run_pf edge --checks "$D/checks.ini" --org org-a --org org-b
  assert_has "${P}境界: ==0 は 1 で NG・0 で OK" "| 割当の件数 = 0 | P-1 | NG（1） | OK |"
  assert_has "${P}境界: >=5 は 4 で NG・5 で OK" "| 合成の人 >= 5 | P-3 | NG（4） | OK |"
  assert_has "${P}境界: >=1 は 0 で NG・1 で OK" "| 検証ユーザーの所属 | P-4 | NG（0） | OK |"
  new_case busy
  for st in queued in_progress waiting requested pending; do
    echo "[{\"databaseId\":9,\"status\":\"$st\",\"conclusion\":null,\"headSha\":\"abcdef1234\"}]" > "$D/gh/deploy-a.yaml.json"
    run_pf busy --checks "$D/checks.ini" --org org-a
    assert_has "${P}進行中の状態語 $st は NG" "| 配備 acme/api:deploy-a.yaml | — | NG（進行中 1"
  done
  new_case changed
  run_pf changed --checks "$D/checks.ini" --org org-a
  "$PY" - "$LOG" "$D/scenario.json" <<'EOF2'
import json, sys
existing, rid = [], 500
for line in open(sys.argv[1]):
    e = json.loads(line)
    if e.get("tool") == "create_redash_query":
        a = e["args"]
        existing.append({"id": rid, "name": a["name"], "query": a["query"]})
        rid += 1
sc = json.load(open(sys.argv[2]))
sc["existing"] = existing
json.dump(sc, open(sys.argv[2], "w"))
EOF2
  sed -i.bak "s/FROM assignments WHERE/FROM assignments a WHERE/" "$D/checks.ini"
  run_pf changed --checks "$D/checks.ini" --org org-a
  assert_eq "${P}SQL を変えた確かめだけ新しく作る（hash が変わる）" "$(count_calls create_redash_query)" "1"

  # ---------------------------------------------------------------- 見本が読める
  new_case example
  cp "$REPO_ROOT/shared/scripts/stg-preflight.example/product.conf" "$D/conf/acme__api.conf"
  sed -i.bak "s|^COMMON_CHECKS=.*|COMMON_CHECKS=$FIX/common.ini|" "$D/conf/acme__api.conf"
  run_pf example --checks "$REPO_ROOT/shared/scripts/stg-preflight.example/checks.ini" --org example_org_a --dry-run
  assert_rc "${P}見本の conf・checks.ini は --dry-run が通る" 0
  assert_eq "${P}  見本の dry-run は要求を投げない" "$(total_calls)" "0"

  # ---------------------------------------------------------------- --dry-run・--help・引数
  new_case dry
  run_pf dry --checks "$D/checks.ini" --org org-a --dry-run
  assert_rc "${P}--dry-run" 0
  assert_eq "${P}  --dry-run は gateway に何も投げない" "$(total_calls)" "0"
  assert_has "${P}  置換後の SQL を出す" "org_id = 'org-a'"
  assert_has "${P}  メールも置換される" "verifier@example.com"
  assert_has "${P}  接続先の検査結果" "data source 7"
  run_pf_raw dry
  assert_rc "${P}引数なしは rc=2" 2
  run_pf_raw dry --checks "$D/checks.ini"
  assert_rc "${P}--org なしは rc=2" 2
  run_pf_raw dry --org org-a
  assert_rc "${P}--checks なしは rc=2" 2
  run_pf_raw dry --help
  assert_rc "${P}--help" 0
  assert_has "${P}  --help に見本の場所" "stg-preflight.example" "$OUT"
  # conf のコメント行の中の既知のキーは読まれない（許可の一覧をコメントで残しても開かない）
  new_case cmt
  sed -i.bak 's/^ALLOW_DATA_SOURCES=.*/# ALLOW_DATA_SOURCES=7/' "$D/conf/acme__api.conf"
  run_pf cmt --checks "$D/checks.ini" --org org-a
  if [[ "${RC}" == 2 && "$(total_calls)" == 0 ]]; then pass "${P}コメントの中のキーは読まれない"; else fail "${P}コメントのキーが読まれた（rc=${RC}）"; fi

  # ---------------------------------------------------------------- checks.ini・引数・設定の不正（投げる前に止まる）
  bad_checks() { # <名> <期待 rc> <ini の本文>
    new_case bc
    printf '%b' "$3" > "$D/c.ini"
    run_pf bc --checks "$D/c.ini" --org org-a
    if [[ "${RC}" == "$2" && "$(total_calls)" == 0 ]]; then pass "${P}checks.ini: $1"; else fail "${P}checks.ini: $1（rc=${RC}・要求 $(total_calls)・${ERR}）"; fi
  }
  bad_checks "sql が無い" 2 '[check:x]\nlabel = x\nexpect = ==0\n'
  bad_checks "expect が無い" 2 '[check:x]\nlabel = x\nsql = SELECT 1 AS n\n'
  bad_checks "expect の形が違う" 2 '[check:x]\nsql = SELECT 1 AS n\nexpect = about 3\n'
  bad_checks "scope が違う" 2 '[check:x]\nsql = SELECT 1 AS n\nexpect = ==0\nscope = all\n'
  bad_checks "構文が壊れている" 2 'sql = SELECT 1\n'
  bad_checks "共通の checks と名前が重複" 2 '[check:member]\nsql = SELECT 1 AS n\nexpect = ==0\n'

  bad_checks "scope = global なのに {org}" 2 "[check:x]\\nsql = SELECT count(*) AS n FROM t WHERE o = '{org}'\\nexpect = ==0\\nscope = global\\n"
  bad_checks "UTF-8 でない" 2 '[check:x]\nlabel = \xff\xfe\nsql = SELECT 1 AS n\nexpect = ==0\n'
  new_case nochk
  sed -i.bak '/^COMMON_CHECKS=/d' "$D/conf/acme__api.conf"
  printf '[checks:x]\nsql = SELECT 1 AS n\nexpect = ==0\n' > "$D/c.ini"
  run_pf nochk --checks "$D/c.ini" --org org-a
  if [[ "${RC}" == 2 && "$(total_calls)" == 0 ]]; then pass "${P}check が 1 つも無い（セクションの綴りの誤り）は rc=2"; else fail "${P}check 0 件（rc=${RC}）"; fi
  new_case bc2
  run_pf bc2 --checks "$D/none.ini" --org org-a
  if [[ "${RC}" == 4 && "$(total_calls)" == 0 ]]; then pass "${P}checks.ini が無い"; else fail "${P}checks.ini が無い（rc=${RC}）"; fi
  run_pf bc2 --checks "$D/checks.ini" --org org-a --timeout 0
  assert_rc "${P}--timeout 0 は rc=2" 2
  run_pf_raw bc2 --checks "$D/checks.ini" --org org-a --product 'bad product'
  assert_rc "${P}--product の形が違う" 2
  sed -i.bak 's/^APPROVED_ORGS=.*/APPROVED_ORGS=org a/' "$D/conf/acme__api.conf"
  run_pf bc2 --checks "$D/checks.ini" --org org-a
  assert_rc "${P}conf の APPROVED_ORGS の形が違う" 2
  new_case bc3
  sed -i.bak 's/^DEPLOY_TARGETS=.*/DEPLOY_TARGETS=acme\/api:deploy-a.yaml/' "$D/conf/acme__api.conf"
  run_pf bc3 --checks "$D/checks.ini" --org org-a
  assert_rc "${P}conf の DEPLOY_TARGETS の形が違う" 2
  new_case bc4
  sed -i.bak '/^VERIFIER_EMAIL=/d' "$D/conf/acme__api.conf"
  run_pf bc4 --checks "$D/checks.ini" --org org-a
  if [[ "${RC}" == 2 && "$(total_calls)" == 0 ]] && printf '%s' "${ERR}" | grep -q VERIFIER_EMAIL; then pass "${P}{email} を使うのに VERIFIER_EMAIL が無い"; else fail "${P}VERIFIER_EMAIL なし（rc=${RC}）"; fi
  new_case bc5
  printf '\xff\xfe=1\n' >> "$D/conf/acme__api.conf"
  run_pf bc5 --checks "$D/checks.ini" --org org-a
  assert_rc "${P}conf が UTF-8 でない（読めない）は rc=4" 4
  # 想定外の例外は rc=5（配備の読みで subprocess.run が想定外の例外を投げる状況を作る）
  new_case bc6
  PF_SCRIPT="$PF" PF="$FIX/run_with_boom.py" run_pf bc6 --checks "$D/checks.ini" --org org-a
  assert_rc "${P}想定外の例外は rc=5" 5
  assert_has "${P}  rc=5 は想定外の語で始まる" "想定外:" "${ERR}"

  # ---------------------------------------------------------------- 応答の形の崩れ・確かめられない時
  new_case shape
  echo '{"rules":[{"match":"assignments","raw_rows":[]},{"match":"synthetic_people","raw_rows":[{"n":"abc"}]},{"match":"memberships","error":"badtext"},{"match":"permissions","default":1}]}' > "$D/scenario.json"
  run_pf shape --checks "$D/checks.ini" --org org-a
  assert_rc "${P}形の崩れた応答は rc=1" 1
  assert_has "${P}  行なし → ERR" "| 割当の件数 = 0 | P-1 | ERR（行なし）"
  assert_has "${P}  n が数でない → OK に倒さず ERR" "| 合成の人 >= 5 | P-3 | ERR（n が数でない）"
  assert_has "${P}  本文が JSON でない → ERR" "| 検証ユーザーの所属 | P-4 | ERR（"
  assert_has "${P}  他の確かめは続く" "| データ連携の権限 | P-2 | OK |"
  new_case rot
  echo "{\"readonly_delay\":3,\"rules\":$OK_RULES}" > "$D/scenario.json"
  run_pf rot --checks "$D/checks.ini" --org org-a --timeout 1
  assert_rc "${P}読み取り専用の確かめの期限切れは rc=1" 1
  assert_has "${P}  読み取り専用の行が ERR（期限）" "| 読み取り専用の接続 | — | ERR（期限）"
  assert_eq "${P}  確かめられなければ残りを投げない" "$(count_calls execute_redash_query)" "1"
  sleep 2.5
  echo "{\"readonly_error\":\"iserror\",\"rules\":$OK_RULES}" > "$D/scenario.json"
  run_pf rot --checks "$D/checks.ini" --org org-a
  assert_rc "${P}読み取り専用の確かめの error は rc=1" 1
  assert_eq "${P}  error でも残りを投げない" "$(count_calls execute_redash_query)" "1"
  new_case lst
  echo "{\"list_error\":true,\"rules\":$OK_RULES}" > "$D/scenario.json"
  run_pf lst --checks "$D/checks.ini" --org org-a
  assert_rc "${P}list_redash_queries の失敗は握って新しく作る" 0
  assert_eq "${P}  全部作り直す" "$(count_calls create_redash_query)" "5"

  # ---------------------------------------------------------------- gh の失敗の形・--out・gh の呼び方
  new_case ghx
  echo 'not json' > "$D/gh/deploy-a.yaml.json"
  run_pf ghx --checks "$D/checks.ini" --org org-a
  assert_has "${P}gh の出力が JSON でない → その行だけ ERR" "| 配備 acme/api:deploy-a.yaml | — | ERR（gh の出力の形）"
  assert_has "${P}gh は直近 20 件を読む" "--limit 20" "$(cat "$D/gh/calls.log")"
  mkdir -p "$WORK/pybin"; ln -sf "$(command -v "$PY")" "$WORK/pybin/$(basename "$PY")"
  PF_PATH="$WORK/pybin" run_pf ghx --checks "$D/checks.ini" --org org-a
  assert_has "${P}gh が無い → その行だけ ERR" "ERR（gh が無い）"
  run_pf ghx --checks "$D/checks.ini" --org org-a --out "$D/no/such/dir/r.md"
  assert_rc "${P}--out に書けない" 4
  assert_has "${P}  それでも表は stdout に出る" "| 確かめ | 問い |"
done

echo
echo "pass=$pass_count fail=$fail_count"
[[ "$fail_count" == 0 ]]
