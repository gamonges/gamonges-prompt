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

# 偽の gh: gh run list --repo R --workflow W [--branch B] [--status S] --limit N --json …
# $FAKE_GH_DIR/<workflow>.json の run を --status（status か conclusion）・--branch（headBranch。欠けた run はどのブランチにも
# 一致しない）で絞り、--limit で先頭 N 件に切って返す。必須の引数が欠ければ rc=2。フィクスチャが JSON でなければ絞らず生のまま返す。
# <workflow>.rc があればその終了コードで落ちる。<workflow>.transition（{"id","from","to","after_calls"}）は、その workflow への
# 呼び出しが after_calls 回を超えたら run の状態を from から to に変える（照会の間の状態の遷移を再現する）
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'EOF2'
#!/usr/bin/env bash
echo "gh $*" >> "$FAKE_GH_DIR/calls.log"
[[ "$1 $2" == "run list" ]] || { echo "fake gh: 想定外: $*" >&2; exit 2; }
wf=""
for ((i=1; i<=$#; i++)); do [[ "${!i}" == "--workflow" ]] && { j=$((i+1)); wf="${!j}"; }; done
for need in --repo --workflow --limit --json; do
  [[ " $* " == *" $need "* ]] || { echo "fake gh: $need が無い: $*" >&2; exit 2; }
done
if [[ -f "$FAKE_GH_DIR/$wf.rc" ]]; then echo "gh: failed" >&2; exit "$(cat "$FAKE_GH_DIR/$wf.rc")"; fi
prior=$(( $(grep -c -- "--workflow $wf " "$FAKE_GH_DIR/calls.log") - 1 ))
# <workflow>.rc_after は N を持ち、その workflow への N+1 回目以降の呼び出しだけ落とす（途中からの失敗を再現する）
if [[ -f "$FAKE_GH_DIR/$wf.rc_after" ]] && (( prior >= $(cat "$FAKE_GH_DIR/$wf.rc_after") )); then echo "gh: failed late" >&2; exit 1; fi
python3 - "$FAKE_GH_DIR/$wf.json" "$FAKE_GH_DIR/$wf.transition" "$prior" "$@" <<'EOF3'
import json, os, sys
path, trans, prior = sys.argv[1], sys.argv[2], int(sys.argv[3])
args = sys.argv[4:]
raw = open(path, encoding="utf-8").read()
try:
    runs = json.loads(raw)
except ValueError:
    sys.stdout.write(raw)
    sys.exit(0)
def opt(name):
    return args[args.index(name) + 1] if name in args else None
if os.path.exists(trans):
    tr = json.load(open(trans))
    if prior >= tr["after_calls"]:
        for r in runs:
            if r["databaseId"] == tr["id"] and r["status"] == tr["from"]:
                r["status"] = tr["to"]
st, br = opt("--status"), opt("--branch")
if st:
    runs = [r for r in runs if r.get("status") == st or r.get("conclusion") == st]
if br:
    runs = [r for r in runs if r.get("headBranch") == br]
print(json.dumps(runs[: int(opt("--limit"))]))
EOF3
EOF2
chmod +x "$WORK/bin/gh"

OK_RUN='[{"databaseId":2,"status":"completed","conclusion":"success","headSha":"a1b2c3d4e5f60718","headBranch":"main"}]'
BUSY_RUN='[{"databaseId":3,"status":"in_progress","conclusion":null,"headSha":"ffffffffffff","headBranch":"main"},{"databaseId":2,"status":"completed","conclusion":"success","headSha":"a1b2c3d4e5f60718","headBranch":"main"}]'

# 全部 OK の既定シナリオ（割当 0・合成の人 5・所属 1・権限 1）
OK_RULES='[{"match":"assignments","default":0},{"match":"synthetic_people","default":5},{"match":"memberships","default":1},{"match":"permissions","default":1}]'

# new_case <名前>: 設定・gh・シナリオを既定で作り、ケースのディレクトリを D に入れる
new_case() {
  D="$WORK/$1"
  rm -rf "$D"   # 2 本目の python では同じ名前のケースが前の run の calls.log・transition を引き継がないように、毎回作り直す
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
  reject_sql "query_to_xml（リテラルの中の SQL を実行する）" "SELECT query_to_xml('select 1', true, false, '') AS n" "query_to_xml"
  reject_sql "cursor_to_xml" "SELECT cursor_to_xml('c', 1, true, false, '') AS n" "cursor_to_xml"
  reject_sql "table_to_xml" "SELECT table_to_xml('t', true, false, '') AS n" "table_to_xml"
  reject_sql "ts_stat" "SELECT count(*) AS n FROM ts_stat('select 1')" "ts_stat"
  reject_sql "pg_reload_conf" "SELECT pg_reload_conf() AS n" "pg_reload_conf"
  reject_sql "pg_rotate_logfile" "SELECT pg_rotate_logfile() AS n" "pg_rotate_logfile"
  reject_sql "pg_switch_wal" "SELECT pg_switch_wal() AS n" "pg_switch_wal"
  reject_sql "pg_create_restore_point" "SELECT pg_create_restore_point('x') AS n" "pg_create_restore_point"
  reject_sql "pg_promote" "SELECT pg_promote() AS n" "pg_promote"
  reject_sql "pg_drop_replication_slot（pg_drop_ の前方一致）" "SELECT pg_drop_replication_slot('x') AS n" "pg_drop_replication_slot"
  reject_sql "pg_replication_origin_advance" "SELECT pg_replication_origin_advance('x', '0/0') AS n" "pg_replication_origin_advance"
  reject_sql "pg_wal_replay_pause" "SELECT pg_wal_replay_pause() AS n" "pg_wal_replay_pause"
  reject_sql "pg_backup_start" "SELECT pg_backup_start('x') AS n" "pg_backup_start"
  reject_sql "pg_stat_statements_reset" "SELECT pg_stat_statements_reset() AS n" "pg_stat_statements_reset"
  reject_sql "pg_file_write" "SELECT pg_file_write('f', 'x', true) AS n" "pg_file_write"
  reject_sql "pg_export_snapshot" "SELECT pg_export_snapshot() AS n" "pg_export_snapshot"
  reject_sql "WITH RECURSIVE" "WITH RECURSIVE r AS (SELECT 1 AS n) SELECT count(*) AS n FROM r" "RECURSIVE"
  reject_sql "置換子が文字列リテラルの外" "SELECT count(*) AS n FROM t LIMIT {org}" "文字列リテラル"
  reject_sql "未知の置換子" "SELECT count(*) AS n FROM t WHERE a = '{foo}'" "{foo}"
  reject_sql "Redash の二重波括弧" "SELECT count(*) AS n FROM t WHERE a = '{{org}}'" "{"
  reject_sql "制御文字（垂直タブ）" "SELECT count(*) AS n"$'\x0b'"FROM t" "制御文字"
  reject_sql "制御文字（SOH）" "SELECT count(*) AS n"$'\x01'"FROM t" "制御文字"
  # 文字列リテラル・コメントの中の語は誤検知しない（dry-run で通る）
  new_case lit
  printf "[check:x]\nlabel = x\nscope = org\nsql = SELECT count(*) AS n FROM t WHERE note = 'DELETE me' -- UPDATE here\nexpect = ==0\n" > "$D/c.ini"
  run_pf lit --checks "$D/c.ini" --org org-a --dry-run
  assert_rc "${P}リテラル・コメントの中の禁止語は通す" 0
  # 拒否の拡張が、カタログの参照・列名を誤検知しない
  printf "[check:x]\nlabel = x\nscope = org\nsql = SELECT count(*) AS n FROM pg_catalog.pg_tables WHERE created_at IS NULL\nexpect = ==0\n" > "$D/c.ini"
  run_pf lit --checks "$D/c.ini" --org org-a --dry-run
  assert_rc "${P}pg_catalog.pg_tables・列名 created_at は誤検知しない" 0
  # 末尾の ; は許す
  printf "[check:x]\nlabel = x\nscope = org\nsql = SELECT count(*) AS n FROM t;\nexpect = ==0\n" > "$D/c.ini"
  run_pf lit --checks "$D/c.ini" --org org-a --dry-run
  assert_rc "${P}末尾の ; は許す" 0

  # 検査した SQL をそのまま送る（改行を詰めて `--` の行コメントが後続の条件を吸うのを防ぐ）
  new_case nl
  printf "[check:x]\nlabel = x\nscope = org\nsql = SELECT count(*) AS n FROM assignments -- 説明\n  WHERE org_id = '{org}'\nexpect = ==0\n" > "$D/c.ini"
  run_pf nl --checks "$D/c.ini" --org org-a
  assert_rc "${P}継続行の SQL（行コメントの後ろに条件）" 0
  assert_has "${P}  行コメントと次の行の間の改行を保って送る" '-- 説明\nWHERE org_id' "$(cat "$LOG")"
  assert_lacks "${P}  改行を空白に詰めて送らない" '-- 説明 WHERE' "$(cat "$LOG")"
  run_pf nl --checks "$D/c.ini" --org org-a --dry-run
  if printf '%s\n' "$OUT" | grep -qxF "  WHERE org_id = 'org-a'"; then pass "${P}  --dry-run は複数行の SQL を行ごとに出す"; else fail "${P}  --dry-run の行分け: $OUT"; fi
  new_case ws
  printf "[check:x]\nlabel = x\nscope = org\nsql = SELECT count(*) AS n FROM t WHERE note = 'a  b' AND o = '{org}'\nexpect = ==0\n" > "$D/c.ini"
  run_pf ws --checks "$D/c.ini" --org org-a
  assert_has "${P}文字列リテラルの中の連続空白は詰めずに送る" "note = 'a  b'" "$(cat "$LOG")"
  # 連続空白のある SQL は名前の hash が変わる（空白を詰めなくなったため。意図した変更）。1 空白の SQL は詰めの有無で変わらない
  create_name() { "$PY" -c 'import json,sys
for l in open(sys.argv[1]):
    e=json.loads(l)
    if e.get("tool")=="create_redash_query" and "preflight" in e["args"]["name"] and "x " in e["args"]["name"]: print(e["args"]["name"]); break' "$LOG"; }
  NAME_DOUBLE="$(create_name)"
  printf "[check:x]\nlabel = x\nscope = org\nsql = SELECT count(*) AS n FROM t WHERE note = 'a b' AND o = '{org}'\nexpect = ==0\n" > "$D/c.ini"
  run_pf ws --checks "$D/c.ini" --org org-a
  NAME_SINGLE="$(create_name)"
  if [[ -n "$NAME_DOUBLE" && -n "$NAME_SINGLE" && "$NAME_DOUBLE" != "$NAME_SINGLE" ]]; then pass "${P}連続空白のある SQL は保存済みクエリの名前が変わる"; else fail "${P}名前: 「${NAME_DOUBLE}」「${NAME_SINGLE}」"; fi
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
  assert_has "${P}  起動は coordinator が行う（worker は起動しない）" "起動は coordinator が行う" "${ERR}"
  if [[ "${ERR}" == 前提:* ]]; then pass "${P}  stderr は前提: で始まる"; else fail "${P}  stderr の先頭: ${ERR}"; fi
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
        existing.append({"id": rid, "name": a["name"], "query": a["query"], "data_source_id": 7})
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
  assert_has "${P}  作り直す理由を stderr に出す（SQL が違う）" "使い回さず作り直す（理由: SQL が一覧と違う）" "${ERR}"
  assert_lacks "${P}  書き換えられたクエリの ID では実行しない" '"query_id": 500' "$(cat "$LOG")"

  # 使い回しは data_source_id が今のものと一致するときだけ（欠け・別の番号は作り直す。型の揺れは一致とみなす）
  reuse_with_ds() { # <ケース名> <data_source_id の python 式。None なら項目ごと省く>
    new_case "$1"
    run_pf "$1" --checks "$D/checks.ini" --org org-a
    "$PY" - "$LOG" "$D/scenario.json" "$2" <<'EOF2'
import json, sys
existing, rid = [], 500
for line in open(sys.argv[1]):
    e = json.loads(line)
    if e.get("tool") == "create_redash_query":
        a = e["args"]
        item = {"id": rid, "name": a["name"], "query": a["query"]}
        ds = eval(sys.argv[3])
        if ds is not None:
            item["data_source_id"] = ds
        existing.append(item)
        rid += 1
sc = json.load(open(sys.argv[2]))
sc["existing"] = existing
json.dump(sc, open(sys.argv[2], "w"))
EOF2
    run_pf "$1" --checks "$D/checks.ini" --org org-a
  }
  reuse_with_ds dsmiss None
  assert_eq "${P}一覧に data_source_id が無い保存済みクエリは使い回さず作り直す" "$(count_calls create_redash_query)" "5"
  assert_has "${P}  作り直す理由を stderr に出す（欠け）" "使い回さず作り直す（理由: data_source_id が一覧に無い）" "${ERR}"
  assert_lacks "${P}  data_source_id 欠けの ID では実行しない" '"query_id": 500' "$(cat "$LOG")"
  reuse_with_ds dsother 1
  assert_eq "${P}data_source_id が別の番号の保存済みクエリは作り直す" "$(count_calls create_redash_query)" "5"
  assert_has "${P}  作り直す理由を stderr に出す（別の番号）" "使い回さず作り直す（理由: data_source_id が一覧と違う）" "${ERR}"
  assert_lacks "${P}  別の data source の ID では実行しない" '"query_id": 500' "$(cat "$LOG")"
  reuse_with_ds dsstr '"7"'
  assert_eq "${P}data_source_id が文字列の 7 でも今の 7 と一致すれば使い回す" "$(count_calls create_redash_query)" "0"
  assert_has "${P}  一致した既存の ID で実行する" '"query_id": 500' "$(cat "$LOG")"
  assert_lacks "${P}  使い回すときは理由を出さない" "使い回さず作り直す" "${ERR}"

  # ---------------------------------------------------------------- 配備の経路が無い・組織に依存しない行・最新の成功 run
  new_case nodep
  sed -i.bak '/^DEPLOY_TARGETS=/d' "$D/conf/acme__api.conf"
  run_pf nodep --checks "$D/checks.ini" --org org-a --org org-b
  assert_has "${P}DEPLOY_TARGETS が無ければ見ていないことを要確認で出す" "| 配備 | — | 要確認（DEPLOY_TARGETS が無い"
  echo "{\"readonly\":{\"su\":false,\"ro\":\"off\",\"w\":3},\"rules\":$OK_RULES}" > "$D/scenario.json"
  run_pf nodep --checks "$D/checks.ini" --org org-a --org org-b
  assert_has "${P}組織に依存しない行の問題は（組織なし）と出す" "- 読み取り専用の接続（組織なし）"
  new_case newest
  echo '[{"databaseId":9,"status":"completed","conclusion":"failure","headSha":"1111111aaaa","headBranch":"main"},{"databaseId":8,"status":"completed","conclusion":"success","headSha":"2222222bbbb","headBranch":"main"},{"databaseId":7,"status":"completed","conclusion":"success","headSha":"3333333cccc","headBranch":"main"}]' > "$D/gh/deploy-a.yaml.json"
  run_pf newest --checks "$D/checks.ini" --org org-a
  assert_has "${P}最新の成功 run の SHA（失敗 run と古い成功 run は選ばない）" "最新の成功 run の SHA 2222222・"

  # ---------------------------------------------------------------- 配備: ブランチ・件数に縛られない進行中の照会
  gh_runs() { # <名前> <ファイル> <python 式（run のリストを返す）>
    "$PY" -c 'import json,sys
print(json.dumps(eval(sys.argv[1])))' "$3" > "$D/gh/$2.json"
  }
  MAIN_OK='{"databaseId":2,"status":"completed","conclusion":"success","headSha":"a1b2c3d4e5f60718","headBranch":"main"}'
  new_case dbr
  echo "[{\"databaseId\":5,\"status\":\"in_progress\",\"conclusion\":null,\"headSha\":\"ffffffffffff\",\"headBranch\":\"feature-x\"},$MAIN_OK]" > "$D/gh/deploy-a.yaml.json"
  run_pf dbr --checks "$D/checks.ini" --org org-a
  assert_has "${P}別ブランチの進行中の run（手動の配備）も NG" "| 配備 acme/api:deploy-a.yaml | — | NG（進行中 1"
  assert_rc "${P}  別ブランチの進行中は rc=1" 1
  INPROG_CALL="$(grep -m1 -- '--status in_progress' "$D/gh/calls.log")"
  assert_has "${P}  進行中の照会の呼び出しが記録されている（下の assert が空振りしない）" "--status in_progress" "${INPROG_CALL}"
  assert_lacks "${P}  進行中の照会はブランチで絞らない" "--branch" "${INPROG_CALL}"
  new_case dlate
  echo "[{\"databaseId\":5,\"status\":\"queued\",\"conclusion\":null,\"headSha\":\"ffffffffffff\",\"headBranch\":\"main\"},$MAIN_OK]" > "$D/gh/deploy-a.yaml.json"
  echo 4 > "$D/gh/deploy-a.yaml.rc_after"
  run_pf dlate --checks "$D/checks.ini" --org org-a
  assert_has "${P}進行中を見つけた後に gh が失敗しても NG を先に出す（ERR で隠さない）" "| 配備 acme/api:deploy-a.yaml | — | NG（進行中 1"
  assert_has "${P}  成功 SHA の照会はブランチと件数 1 で呼ぶ" "--branch main --status success --limit 1" "$(cat "$D/gh/calls.log")"
  new_case d26
  gh_runs d26 deploy-a.yaml '[{"databaseId":100+i,"status":"completed","conclusion":"success","headSha":"aaaaaaaa","headBranch":"main"} for i in range(25)] + [{"databaseId":9,"status":"queued","conclusion":None,"headSha":"bbbbbbbb","headBranch":"main"}]'
  run_pf d26 --checks "$D/checks.ini" --org org-a
  assert_has "${P}26 件目の待機中の run も NG（件数で打ち切らない）" "| 配備 acme/api:deploy-a.yaml | — | NG（進行中 1"
  new_case dtr
  gh_runs dtr deploy-a.yaml '[{"databaseId":9,"status":"waiting","conclusion":None,"headSha":"cccccccc","headBranch":"main"},'"$MAIN_OK"']'
  echo '{"id":9,"from":"waiting","to":"in_progress","after_calls":2}' > "$D/gh/deploy-a.yaml.transition"
  run_pf dtr --checks "$D/checks.ini" --org org-a
  assert_has "${P}照会の間に waiting → in_progress に進んだ run も取りこぼさず NG" "| 配備 acme/api:deploy-a.yaml | — | NG（進行中 1"
  new_case dobr
  echo '[{"databaseId":6,"status":"completed","conclusion":"success","headSha":"dddddddd","headBranch":"feature-x"}]' > "$D/gh/deploy-a.yaml.json"
  run_pf dobr --checks "$D/checks.ini" --org org-a
  assert_has "${P}別ブランチの成功 run だけなら成功 run なし（別ブランチの SHA を使わない）" "| 配備 acme/api:deploy-a.yaml | — | 要確認（成功 run なし"
  new_case dcap
  gh_runs dcap deploy-a.yaml '[{"databaseId":200+i,"status":"queued","conclusion":None,"headSha":"eeeeeeee","headBranch":"main"} for i in range(100)]'
  run_pf dcap --checks "$D/checks.ini" --org org-a
  assert_has "${P}状態で絞った照会が 100 件に達したら数え切れないとして NG" "| 配備 acme/api:deploy-a.yaml | — | NG（進行中の照会が 100 件に達した"
  new_case dlong
  gh_runs dlong deploy-a.yaml '[{"databaseId":300+i,"status":"completed","conclusion":"success","headSha":"ffff%04d" % i,"headBranch":"main"} for i in range(100)]'
  run_pf dlong --checks "$D/checks.ini" --org org-a
  assert_has "${P}履歴が 100 件の workflow でも、完了だけなら NG にせず最新の成功 SHA を出す" "| 配備 acme/api:deploy-a.yaml | — | OK（最新の成功 run の SHA ffff000"
  assert_rc "${P}  履歴が長いだけなら rc=0" 0

  # ---------------------------------------------------------------- 境界値・状態語・SQL を変えたときの保存済みクエリ
  new_case edge
  echo '{"rules":[{"match":"assignments","by_org":{"org-a":1},"default":0},{"match":"synthetic_people","by_org":{"org-a":4},"default":5},{"match":"memberships","by_org":{"org-a":0},"default":1},{"match":"permissions","default":1}]}' > "$D/scenario.json"
  run_pf edge --checks "$D/checks.ini" --org org-a --org org-b
  assert_has "${P}境界: ==0 は 1 で NG・0 で OK" "| 割当の件数 = 0 | P-1 | NG（1） | OK |"
  assert_has "${P}境界: >=5 は 4 で NG・5 で OK" "| 合成の人 >= 5 | P-3 | NG（4） | OK |"
  assert_has "${P}境界: >=1 は 0 で NG・1 で OK" "| 検証ユーザーの所属 | P-4 | NG（0） | OK |"
  new_case busy
  for st in queued in_progress waiting requested pending; do
    echo "[{\"databaseId\":9,\"status\":\"$st\",\"conclusion\":null,\"headSha\":\"abcdef1234\",\"headBranch\":\"main\"}]" > "$D/gh/deploy-a.yaml.json"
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
        existing.append({"id": rid, "name": a["name"], "query": a["query"], "data_source_id": 7})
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
  # 共通の checks（conf の COMMON_CHECKS）があっても、--checks の綴りの誤りを見逃さない。入力元で先頭語が変わる
  sect_case() { # <名前> <--checks の本文> <共通の checks の本文。空なら見本のまま>
    new_case "$1"
    printf '%b' "$2" > "$D/c.ini"
    if [[ -n "${3-}" ]]; then printf '%b' "$3" > "$D/common2.ini"; sed -i.bak "s|^COMMON_CHECKS=.*|COMMON_CHECKS=$D/common2.ini|" "$D/conf/acme__api.conf"; fi
    run_pf "$1" --checks "$D/c.ini" --org org-a
  }
  expect_reject() { # <説明> <期待する先頭語> <stderr に出る語>
    if [[ "${RC}" == 2 && "$(total_calls)" == 0 && "${ERR}" == "$2"* ]] && printf '%s' "${ERR}" | grep -qF -- "$3"; then pass "${P}$1"; else fail "${P}$1（rc=${RC}・要求 $(total_calls)・stderr: ${ERR}）"; fi
  }
  sect_case sec1 '[checks:x]\nsql = SELECT 1 AS n\nexpect = ==0\n'
  expect_reject "共通の checks があっても --checks が綴りの誤りだけなら拒否（引数:）" "引数:" "c.ini"
  sect_case sec2 '[check:ok]\nsql = SELECT 1 AS n\nexpect = ==0\n[chekc:y]\nsql = SELECT 1 AS n\nexpect = ==0\n'
  expect_reject "有効な check と未知のセクションが混ざれば拒否（セクション名を出す）" "引数:" "chekc:y"
  sect_case sec3 '[check:ok]\nsql = SELECT 1 AS n\nexpect = ==0\n' '[chekc:z]\nsql = SELECT 1 AS n\nexpect = ==0\n[check:cm]\nsql = SELECT 1 AS n\nexpect = ==0\n'
  expect_reject "共通の checks の未知のセクションは conf 側の誤り（設定:）" "設定:" "chekc:z"
  sect_case sec4 '[check:ok]\nsql = SELECT 1 AS n\nexpect = ==0\n' '[other]\nx = 1\n'
  expect_reject "共通の checks に未知のセクションだけがあれば拒否（設定:）" "設定:" "common2.ini"
  new_case sec9
  : > "$D/common2.ini"; sed -i.bak "s|^COMMON_CHECKS=.*|COMMON_CHECKS=$D/common2.ini|" "$D/conf/acme__api.conf"
  printf '[check:ok]\nsql = SELECT 1 AS n\nexpect = ==0\n' > "$D/c.ini"
  run_pf sec9 --checks "$D/c.ini" --org org-a
  expect_reject "共通の checks が空のファイルなら check 0 件で拒否（設定:）" "設定:" "1 つも無い"
  new_case sec10
  printf '[DEFAULT]\nlabel = d\n' > "$D/common2.ini"; sed -i.bak "s|^COMMON_CHECKS=.*|COMMON_CHECKS=$D/common2.ini|" "$D/conf/acme__api.conf"
  printf '[check:ok]\nsql = SELECT 1 AS n\nexpect = ==0\n' > "$D/c.ini"
  run_pf sec10 --checks "$D/c.ini" --org org-a
  expect_reject "共通の checks が [DEFAULT] だけでも check 0 件で拒否（設定:）" "設定:" "1 つも無い"
  sect_case sec5 '[check:ok]\nsql = SELECT 1 AS n\nexpect = ==0\n' 'sql = SELECT 1\n'
  expect_reject "共通の checks の構文エラーは conf 側の誤り（設定:）" "設定:" "common2.ini"
  sect_case sec6 'sql = SELECT 1\n'
  expect_reject "--checks の構文エラーは引数:" "引数:" "c.ini"
  sect_case sec7 '[DEFAULT]\nlabel = d\n[check:ok]\nsql = SELECT 1 AS n\nexpect = ==0\n'
  if [[ "${RC}" == 0 || "${RC}" == 1 ]]; then pass "${P}[DEFAULT] は未知のセクションに数えない（検査を最後まで流す）"; else fail "${P}[DEFAULT] を拒否した（rc=${RC}）: ${ERR}"; fi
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
  # conf の不足・不正は設定:（coordinator が直す）、checks.ini・引数・SQL の不正は引数:（worker が直す）。rc=2 の先頭語で分かれる
  assert_lead() { # <説明> <期待する先頭語>
    if [[ "${RC}" == 2 && "${ERR}" == "$2"* && "${ERR}" != *$'\n'* ]]; then pass "${P}$1"; else fail "${P}$1（rc=${RC}・stderr: ${ERR}）"; fi
  }
  conf_lead() { # <説明> <sed の式>
    new_case cl
    sed -i.bak "$2" "$D/conf/acme__api.conf"
    run_pf cl --checks "$D/checks.ini" --org org-a
    assert_lead "$1" "設定:"
  }
  conf_lead "ALLOW_DATA_SOURCES が無いのは設定:" '/^ALLOW_DATA_SOURCES=/d'
  conf_lead "REDASH_DATA_SOURCE が許可の一覧に無いのは設定:" 's/^REDASH_DATA_SOURCE=.*/REDASH_DATA_SOURCE=1/'
  conf_lead "VERIFIER_EMAIL の形の誤りは設定:" 's/^VERIFIER_EMAIL=.*/VERIFIER_EMAIL=a b@x/'
  conf_lead "APPROVED_ORGS の形の誤りは設定:" 's/^APPROVED_ORGS=.*/APPROVED_ORGS=org a/'
  conf_lead "DEPLOY_TARGETS の形の誤りは設定:" 's/^DEPLOY_TARGETS=.*/DEPLOY_TARGETS=acme\/api:deploy-a.yaml/'
  conf_lead "SQL が {email} を使うのに VERIFIER_EMAIL が無いのは設定:" '/^VERIFIER_EMAIL=/d'
  new_case al
  run_pf al --checks "$D/checks.ini" --org "org';--"
  assert_lead "組織 ID の形の誤りは引数:" "引数:"
  run_pf al --checks "$D/checks.ini" --org org-a --timeout 0
  assert_lead "--timeout の誤りは引数:" "引数:"
  printf '[check:x]\nsql = UPDATE t SET a = 1\nexpect = ==0\n' > "$D/c.ini"
  run_pf al --checks "$D/c.ini" --org org-a
  assert_lead "SQL の拒否は引数:" "引数:"
  # argparse の usage が stderr の先頭に出ない（先頭語で枝を分けるため）
  run_pf_raw al --bogus
  assert_lead "未知の引数でも stderr の先頭は引数:（usage を出さない）" "引数:"
  ERR="$("$PY" "$PF" --org org-a --checks "$D/checks.ini" 2>&1 >/dev/null)"; RC=$?
  assert_lead "必須の --product が無くても先頭は引数:" "引数:"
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
  echo '{"rules":[{"match":"assignments","raw_rows":[]},{"match":"synthetic_people","raw_rows":[{"n":"abc"}]},{"match":"memberships","default":1},{"match":"permissions","default":1}]}' > "$D/scenario.json"
  run_pf shape --checks "$D/checks.ini" --org org-a
  assert_rc "${P}形の崩れた応答は rc=1" 1
  assert_has "${P}  行なし → ERR" "| 割当の件数 = 0 | P-1 | ERR（行なし）"
  assert_has "${P}  n が数でない → OK に倒さず ERR" "| 合成の人 >= 5 | P-3 | ERR（n が数でない）"
  assert_has "${P}  他の確かめは続く" "| データ連携の権限 | P-2 | OK |"
  assert_eq "${P}  行なし・n が数でないは確かめた失敗なので後続を止めない（execute は全部流す）" "$(count_calls execute_redash_query)" "5"

  # ジョブの終了を確かめられない失敗（execute の送信後の切断・本文が JSON でない・時間切れの語の isError）の後は、
  # 後続を投げない（共有の Redash に負荷を重ねない）。DB のエラーで返った失敗は続ける
  unfinished_case() { # <名前> <memberships の error> 
    new_case "$1"
    echo "{\"rules\":[{\"match\":\"assignments\",\"default\":0},{\"match\":\"synthetic_people\",\"default\":5},{\"match\":\"memberships\",\"default\":1,\"error\":\"$2\"},{\"match\":\"permissions\",\"default\":1}]}" > "$D/scenario.json"
    run_pf "$1" --checks "$D/checks.ini" --org org-a
  }
  for kind in badtext drop jobtimeout rpctimeout nojob wrongid; do
    unfinished_case "uf-${kind}" "$kind"
    assert_rc "${P}終了が不明な失敗（${kind}）は rc=1" 1
    assert_has "${P}  そのセルは ERR" "| 検証ユーザーの所属 | P-4 | ERR（"
    assert_has "${P}  以降のセルは先行のクエリが残る" "| データ連携の権限 | P-2 | ERR（先行のクエリが残る）"
    assert_eq "${P}  後続の execute を投げない（固定 1 + 所属 1）" "$(count_calls execute_redash_query)" "2"
    assert_eq "${P}  新しい保存済みクエリも作らない" "$(count_calls create_redash_query)" "2"
  done
  unfinished_case uf-dberr dberr
  assert_has "${P}DB のエラーで返った isError はそのセルだけ ERR" "| 検証ユーザーの所属 | P-4 | ERR（"
  assert_has "${P}  他の確かめは続く" "| データ連携の権限 | P-2 | OK |"
  assert_eq "${P}  後続も投げる" "$(count_calls execute_redash_query)" "5"
  for kind in drop jobtimeout; do
    new_case "ro-${kind}"
    echo "{\"readonly_error\":\"$kind\",\"rules\":$OK_RULES}" > "$D/scenario.json"
    run_pf "ro-${kind}" --checks "$D/checks.ini" --org org-a
    assert_rc "${P}読み取り専用の確かめが終了不明（${kind}）なら rc=1" 1
    assert_eq "${P}  残りを投げない" "$(count_calls execute_redash_query)" "1"
  done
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
  assert_has "${P}  一覧の失敗は stderr に 1 行出す（黙って作り直さない）" "list_redash_queries が失敗した（既存の保存済みクエリを使い回さず作り直す）" "${ERR}"
  new_case lto
  echo "{\"list_error\":\"job timed out\",\"rules\":$OK_RULES}" > "$D/scenario.json"
  run_pf lto --checks "$D/checks.ini" --org org-a
  assert_rc "${P}一覧の失敗の本文が時間切れの語でも、先行のクエリは無いので止めずに作り直す" 0
  assert_lacks "${P}  先行のクエリが残る扱いにしない" "先行のクエリ" "${OUT}"
  for kind in jobtimeout badtext; do
    new_case "cr-${kind}"
    echo "{\"create_error\":\"$kind\",\"rules\":$OK_RULES}" > "$D/scenario.json"
    run_pf "cr-${kind}" --checks "$D/checks.ini" --org org-a
    assert_rc "${P}作成の失敗（${kind}）は rc=1" 1
    assert_lacks "${P}  作成の失敗はジョブを残さないので先行のクエリが残る扱いにしない" "先行のクエリ" "${OUT}"
    assert_eq "${P}  作成の失敗では execute を 1 本も投げない" "$(count_calls execute_redash_query)" "0"
  done
  new_case lsh
  echo "{\"list_raw\":{\"foo\":1},\"rules\":$OK_RULES}" > "$D/scenario.json"
  run_pf lsh --checks "$D/checks.ini" --org org-a
  assert_rc "${P}一覧の形が違っても握って作り直す" 0
  assert_has "${P}  一覧の形の違いも stderr に出す" "list_redash_queries の応答の形が違う" "${ERR}"
  echo "{\"list_raw\":[],\"rules\":$OK_RULES}" > "$D/scenario.json"
  run_pf lsh --checks "$D/checks.ini" --org org-a
  assert_lacks "${P}正常な空の一覧では出さない" "list_redash_queries" "${ERR}"

  # ---------------------------------------------------------------- gh の失敗の形・--out・gh の呼び方
  new_case ghx
  echo 'not json' > "$D/gh/deploy-a.yaml.json"
  run_pf ghx --checks "$D/checks.ini" --org org-a
  assert_has "${P}gh の出力が JSON でない → その行だけ ERR" "| 配備 acme/api:deploy-a.yaml | — | ERR（gh の出力の形）"
  assert_has "${P}gh は --repo・--workflow・--json を付けて読む" "run list --repo acme/api --workflow deploy-a.yaml" "$(cat "$D/gh/calls.log")"
  mkdir -p "$WORK/pybin"; ln -sf "$(command -v "$PY")" "$WORK/pybin/$(basename "$PY")"
  PF_PATH="$WORK/pybin" run_pf ghx --checks "$D/checks.ini" --org org-a
  assert_has "${P}gh が無い → その行だけ ERR" "ERR（gh が無い）"
  run_pf ghx --checks "$D/checks.ini" --org org-a --out "$D/no/such/dir/r.md"
  assert_rc "${P}NG・ERR があるとき --out に書けなくても rc=1 を隠さない" 1
  assert_has "${P}  それでも表は stdout に出る" "| 確かめ | 問い |"
  assert_has "${P}  書けなかったことは stderr に出す" "--out に書けない" "${ERR}"
  new_case outok
  run_pf outok --checks "$D/checks.ini" --org org-a --out "$D/no/such/dir/r.md"
  assert_rc "${P}全部 OK で --out に書けなければ rc=4" 4
  assert_has "${P}  それでも表は stdout に出る" "| 確かめ | 問い |"
  assert_has "${P}  stderr は前提で始まる" "前提:" "${ERR}"
done

# ---------------------------------------------------------------- worker-spec の preflight の項目の語
# worker は spec の文だけで動く。コードの契約（rc・先頭語・停止の語・gateway を worker が起動しない）を変えたのに spec が写されないと、
# worker が古い手順（gateway の起動・--type question）で動くので、項目の語を守る。検査の範囲は preflight の項目だけ（`ask` は
# 他の語にも含まれるので、項目の外を見ると空振りする）
WSPEC="$REPO_ROOT/shared/skills/series-run/reference/worker-spec.md"
ITEM="$(grep -m1 '^- 共有の検証環境（STG など）で検証する worker の Change の先頭に' "$WSPEC" || true)"
if [[ -n "$ITEM" ]]; then pass "worker-spec に preflight の項目がある"; else fail "worker-spec に preflight の項目が無い"; fi
for word in 'stg-preflight.py' '--dry-run' '--out' 'tmp/preflight/result.md' 'rc=0' 'rc=1' 'rc=2' 'rc=4' '流し直し' \
  '引数:' '設定:' 'coordinator' 'ブラウザ以外の要確認' '先行のクエリ' 'preamble の `ask`' \
  'playwright-cli -s=' 'Claude in Chrome は使わない' '遷移後の URL' 'ログイン画面' '同じセッションの playwright-cli' 'Flashwright は使わない'; do
  assert_has "worker-spec の preflight の項目に「${word}」がある" "$word" "$ITEM"
done
assert_lacks "worker-spec の preflight の項目は worker に gateway を起動させない" "start.sh" "$ITEM"
assert_lacks "worker-spec の preflight の項目に --type question を書かない" "--type question" "$ITEM"
# ブラウザの接続は worker のセッションの Claude in Chrome（tabs_context）でなく、名前付きの playwright-cli で確かめる（worker-rules の STG の確認の行）
assert_lacks "worker-spec の preflight の項目に tabs_context を書かない" "tabs_context" "$ITEM"

echo
echo "pass=$pass_count fail=$fail_count"
[[ "$fail_count" == 0 ]]
