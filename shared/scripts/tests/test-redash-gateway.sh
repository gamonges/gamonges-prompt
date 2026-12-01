#!/usr/bin/env bash
# shared/mcp/redash-gateway/start.sh（Redash の MCP の常駐を立てる起動スクリプト）の挙動テスト。
#
# 守りたいのは「稼働中の常駐を作り直さない・消さない」「失敗の後に残骸を成功と取り違えない」
# 「キーの値を argv と出力に出さない」「作り直しはビルドが通ってから、控えた ID だけを消す」。
# どれも壊れると常駐が黙って消えるか、キーが ps に出るだけで、通常の動作確認では気づけない。
#
# 実物の docker・常駐には一切つながない。偽の docker と curl を PATH の先頭に置き、状態を
# ケースごとのディレクトリに持たせる。偽の docker は想定外のサブコマンドで exit 2 を返す
# （寛容な偽物だと、実物が受け付けない呼び方でも通ってしまうため）。
#
# 起動: bash shared/scripts/tests/test-redash-gateway.sh

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red で全件の失敗を確かめられない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
START="$REPO_ROOT/shared/mcp/redash-gateway/start.sh"
DOCKERFILE="$REPO_ROOT/shared/mcp/redash-gateway/Dockerfile"
SECRET="sk-test-secret-xyz"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

pass_count=0
fail_count=0

pass() { echo -e "${GREEN}[PASS]${NC} $1"; pass_count=$((pass_count + 1)); }
fail() { echo -e "${RED}[FAIL]${NC} $1"; fail_count=$((fail_count + 1)); }

WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

# ============================================================ 偽の docker・curl

FAKEBIN="$WORK/bin"
mkdir -p "$FAKEBIN"

# 状態は $FAKE_STATE の下のファイル:
#   calls.log        呼ばれた argv（1 行 1 回。docker と curl の両方）
#   container        在れば同名のコンテナがある。中身は「<ID> <true|false>」
#   base_image       在れば元イメージがある
#   network          在れば専用ネットワークがある
#   build_rc rm_rc run_rc   各サブコマンドの終了コード（無ければ 0）
#   run_leaves       在れば、run の失敗の後も作成済みのコンテナ（停止中）が残る
#   health_code init_code init_body   偽の curl の応答（既定は 200 と serverInfo を含む本文）
cat > "$FAKEBIN/docker" <<'EOF'
#!/usr/bin/env bash
S="$FAKE_STATE"
echo "docker $*" >> "$S/calls.log"
rc_of() { if [[ -f "$S/$1" ]]; then cat "$S/$1"; else echo 0; fi; }
case "$1 ${2:-}" in
  "container inspect")
    # docker container inspect -f <書式> <名前>
    [[ "$3" == "-f" ]] || { echo "fake docker: inspect の形が違う: $*" >&2; exit 2; }
    if [[ ! -f "$S/container" ]]; then echo "Error: No such container: $5" >&2; exit 1; fi
    read -r cid running < "$S/container"
    if [[ "$4" == *State.Running* ]]; then echo "$cid $running"; else echo "$cid"; fi
    exit 0 ;;
  "image inspect")
    [[ -f "$S/base_image" ]] && exit 0
    echo "Error: No such image: $3" >&2; exit 1 ;;
  "network inspect")
    [[ -f "$S/network" ]] && exit 0
    echo "Error: network $3 not found" >&2; exit 1 ;;
  "network create")
    touch "$S/network"; echo "net-id"; exit 0 ;;
esac
case "$1" in
  build)
    exit "$(rc_of build_rc)" ;;
  rm)
    [[ "$2" == "-f" ]] || { echo "fake docker: rm は -f だけ: $*" >&2; exit 2; }
    rc="$(rc_of rm_rc)"
    if [[ "$rc" == 0 && -f "$S/container" ]]; then
      read -r cid _ < "$S/container"
      [[ "$3" == "$cid" ]] && rm -f "$S/container"
    fi
    exit "$rc" ;;
  run)
    rc="$(rc_of run_rc)"
    if [[ "$rc" != 0 ]]; then
      [[ -f "$S/run_leaves" ]] && echo "cid-created false" > "$S/container"
      echo "docker: Error response from daemon: port is already allocated" >&2
      exit "$rc"
    fi
    echo "cid-new true" > "$S/container"
    echo "cid-new"
    exit 0 ;;
  logs)
    echo "fake logs line"; exit 0 ;;
  port)
    if [[ -f "$S/container" ]]; then echo "127.0.0.1:${FAKE_EXISTING_PORT:-18765}"; exit 0; fi
    exit 1 ;;
esac
echo "fake docker: 想定外の呼び出し: $*" >&2
exit 2
EOF

cat > "$FAKEBIN/curl" <<'EOF'
#!/usr/bin/env bash
S="$FAKE_STATE"
echo "curl $*" >> "$S/calls.log"
out="" fmt="" url="" post=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -w) fmt="$2"; shift 2 ;;
    -m|-H|-d|--data|--data-raw) shift 2 ;;
    -X) [[ "$2" == POST ]] && post=1; shift 2 ;;
    http*) url="$1"; shift ;;
    *) shift ;;
  esac
done
if [[ "$url" == */healthz ]]; then
  code="$(cat "$S/health_code" 2>/dev/null || echo 200)"; body="ok"
elif [[ "$url" == */mcp && "$post" == 1 ]]; then
  code="$(cat "$S/init_code" 2>/dev/null || echo 200)"
  body="$(cat "$S/init_body" 2>/dev/null || printf 'event: message\ndata: {"result":{"serverInfo":{"name":"redash-mcp-server"}},"jsonrpc":"2.0","id":1}')"
else
  echo "fake curl: 想定外の URL: $url" >&2; exit 2
fi
if [[ -n "$out" ]]; then printf '%s' "$body" > "$out"; else printf '%s' "$body"; fi
[[ "$fmt" == '%{http_code}' ]] && printf '%s' "$code"
exit 0
EOF
chmod +x "$FAKEBIN/docker" "$FAKEBIN/curl"

# ============================================================ 共通の道具

CASE=""
# 新しいケースの状態を作る。既定は「元イメージあり・ネットワークあり・同名コンテナなし」
new_case() {  # $1=ケース名
    CASE="$WORK/$1"
    mkdir -p "$CASE/state"
    : > "$CASE/state/calls.log"
    touch "$CASE/state/base_image" "$CASE/state/network"
}

# start.sh を偽の PATH で走らせる。環境変数は呼び出し側で env に渡す
run_start() {  # $@=start.sh の引数。前に VAR=値 を env で置ける
    local start_s=$SECONDS
    # T_ENV は空白区切りの VAR=値 の並び（値に空白を含めない）。env の引数に分けて渡すため引用しない
    # shellcheck disable=SC2086
    env PATH="$FAKEBIN:$PATH" FAKE_STATE="$CASE/state" \
        REDASH_URL="${T_URL-http://127.0.0.1:9}" REDASH_API_KEY="${T_KEY-$SECRET}" \
        REDASH_MCP_HEALTH_TIMEOUT="${T_TIMEOUT:-5}" \
        ${T_ENV:-} bash "$START" "$@" > "$CASE/stdout" 2> "$CASE/stderr"
    RC=$?
    ELAPSED=$((SECONDS - start_s))
}

calls() { cat "$CASE/state/calls.log"; }

assert_rc() {  # $1=名前 $2=期待
    if [[ "$RC" == "$2" ]]; then pass "$1"; else fail "$1（rc=${RC}、期待 $2）: $(head -c 400 "$CASE/stderr")"; fi
}
assert_has() {  # $1=名前 $2=対象の文字列 $3=含むべき文字列
    if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1（「$3」が無い）: ${2:0:400}"; fi
}
assert_not_has() {  # $1=名前 $2=対象の文字列 $3=含まないはずの文字列
    if [[ "$2" != *"$3"* ]]; then pass "$1"; else fail "$1（「$3」がある）: ${2:0:400}"; fi
}
# 呼び出しの記録が働いていることを先に確かめる（記録の欠落で「呼ばない」が通らないように）
assert_inspected() {  # $1=名前
    assert_has "$1: 既存コンテナを調べた（記録が働いている）" "$(calls)" "docker container inspect"
}
# 記録の中で、パターン A の最初の行が B の最初の行より前にある
assert_order() {  # $1=名前 $2=A $3=B
    local a b
    a=$(grep -n -m1 -F -- "$2" "$CASE/state/calls.log" | cut -d: -f1)
    b=$(grep -n -m1 -F -- "$3" "$CASE/state/calls.log" | cut -d: -f1)
    if [[ -n "$a" && -n "$b" && "$a" -lt "$b" ]]; then pass "$1"; else fail "$1（「$2」=${a:-無} 「$3」=${b:-無}）"; fi
}

# ============================================================ ケース

echo "== T1 環境変数が空 → 名前だけを示して rc=1、何も立てない"
new_case t1; rm -f "$CASE/state/network"
T_KEY="" run_start
assert_rc "T1 rc=1" 1
assert_inspected "T1"
assert_has "T1 空の変数の名前を出す" "$(cat "$CASE/stderr")" "REDASH_API_KEY"
assert_not_has "T1 network create を呼ばない" "$(calls)" "docker network create"
assert_not_has "T1 build を呼ばない" "$(calls)" "docker build"
assert_not_has "T1 run を呼ばない" "$(calls)" "docker run"

echo "== T1b REDASH_URL だけが空 → その名前を示して rc=1、何も立てない"
new_case t1b
T_URL="" run_start
assert_rc "T1b rc=1" 1
assert_inspected "T1b"
assert_has "T1b 空の変数の名前を出す" "$(cat "$CASE/stderr")" "REDASH_URL"
assert_not_has "T1b キーは空でないので名前を出さない" "$(cat "$CASE/stderr")" "REDASH_API_KEY"
assert_not_has "T1b build を呼ばない" "$(calls)" "docker build"
assert_not_has "T1b run を呼ばない" "$(calls)" "docker run"

echo "== T2 既存が走っていて応答する・--recreate なし → 変えずに rc=0（キーが空でも）"
new_case t2; echo "cid-old true" > "$CASE/state/container"
T_KEY="" T_URL="" run_start
assert_rc "T2 rc=0" 0
assert_inspected "T2"
assert_has "T2 initialize まで確かめた" "$(calls)" "-X POST"
assert_not_has "T2 build を呼ばない" "$(calls)" "docker build"
assert_not_has "T2 rm を呼ばない" "$(calls)" "docker rm"
assert_not_has "T2 run を呼ばない" "$(calls)" "docker run"

echo "== T2b 既存が停止中・--recreate なし → 変えずに rc=1、--recreate を案内"
new_case t2b; echo "cid-old false" > "$CASE/state/container"
run_start
assert_rc "T2b rc=1" 1
assert_inspected "T2b"
assert_has "T2b --recreate を案内する" "$(cat "$CASE/stderr")" "--recreate"
assert_not_has "T2b build を呼ばない" "$(calls)" "docker build"
assert_not_has "T2b rm を呼ばない" "$(calls)" "docker rm"
assert_not_has "T2b run を呼ばない" "$(calls)" "docker run"

echo "== T2c 既存が走っているが応答しない（/healthz が 302）・--recreate なし → 変えずに rc=1"
new_case t2c; echo "cid-old true" > "$CASE/state/container"; echo 302 > "$CASE/state/health_code"
run_start
assert_rc "T2c rc=1" 1
assert_inspected "T2c"
assert_has "T2c 応答を確かめた" "$(calls)" "http://127.0.0.1:18765/healthz"
assert_has "T2c --recreate を案内する" "$(cat "$CASE/stderr")" "--recreate"
assert_not_has "T2c build を呼ばない" "$(calls)" "docker build"
assert_not_has "T2c rm を呼ばない" "$(calls)" "docker rm"
assert_not_has "T2c run を呼ばない" "$(calls)" "docker run"

echo "== T3 既存あり + --recreate → build → rm -f <既存の ID> → run"
new_case t3; echo "cid-old true" > "$CASE/state/container"
run_start --recreate
assert_rc "T3 rc=0" 0
assert_has "T3 rm の対象は名前でなく既存の ID" "$(calls)" "docker rm -f cid-old"
assert_order "T3 build が rm より先" "docker build" "docker rm -f"
assert_order "T3 rm が run より先" "docker rm -f" "docker run"

echo "== T3b 既存なし + --recreate → rm を呼ばずに run"
new_case t3b
run_start --recreate
assert_rc "T3b rc=0" 0
assert_not_has "T3b rm を呼ばない" "$(calls)" "docker rm"
assert_has "T3b run を呼ぶ" "$(calls)" "docker run"

echo "== T3c rm が失敗 → rc=1、run しない"
new_case t3c; echo "cid-old true" > "$CASE/state/container"; echo 1 > "$CASE/state/rm_rc"
run_start --recreate
assert_rc "T3c rc=1" 1
assert_has "T3c rm を試みた" "$(calls)" "docker rm -f cid-old"
assert_not_has "T3c run を呼ばない" "$(calls)" "docker run"

echo "== T4 --recreate でビルドが失敗 → rc=1、rm しない"
new_case t4; echo "cid-old true" > "$CASE/state/container"; echo 1 > "$CASE/state/build_rc"
run_start --recreate
assert_rc "T4 rc=1" 1
assert_has "T4 build を試みた" "$(calls)" "docker build"
assert_not_has "T4 rm を呼ばない" "$(calls)" "docker rm"
assert_not_has "T4 run を呼ばない" "$(calls)" "docker run"

echo "== T5 正常 → run の argv と、キーの値が出ないこと"
new_case t5
run_start
assert_rc "T5 rc=0" 0
run_line="$(grep '^docker run' "$CASE/state/calls.log")"
assert_has "T5 run に --network redash-mcp" "$run_line" "--network redash-mcp"
assert_has "T5 run に --restart=always" "$run_line" "--restart=always"
assert_has "T5 run に -p 127.0.0.1:18765:8000" "$run_line" "-p 127.0.0.1:18765:8000"
assert_has "T5 run に -e REDASH_URL（名前だけ）" "$run_line" "-e REDASH_URL "
assert_has "T5 run に -e REDASH_API_KEY（名前だけ）" "$run_line" "-e REDASH_API_KEY "
assert_has "T5 initialize まで確かめた" "$(calls)" "-X POST"
all_out="$(calls; cat "$CASE/stdout" "$CASE/stderr")"
assert_not_has "T5 キーの値が argv・出力のどこにも無い" "$all_out" "$SECRET"
assert_has "T5 Claude への登録の手順を出す" "$(cat "$CASE/stdout")" "claude mcp add --transport http redash http://127.0.0.1:18765/mcp"
assert_has "T5 Codex への登録の手順を出す" "$(cat "$CASE/stdout")" "codex mcp add redash --url http://127.0.0.1:18765/mcp"

echo "== T6 元イメージ無し → 案内して rc=1、build しない"
new_case t6; rm -f "$CASE/state/base_image"
run_start
assert_rc "T6 rc=1" 1
assert_has "T6 元イメージのビルド手順を案内する" "$(cat "$CASE/stderr")" "docker build -t redash-mcp-server"
assert_not_has "T6 build を呼ばない" "$(calls)" "docker build"

echo "== T7 /healthz が 302 を返し続ける → logs を出し、今回の ID だけ片付けて rc=1"
new_case t7; echo 302 > "$CASE/state/health_code"
T_TIMEOUT=2 run_start
assert_rc "T7 rc=1" 1
assert_has "T7 docker logs を出す" "$(calls)" "docker logs --tail 20 cid-new"
assert_has "T7 今回作った ID を片付ける" "$(calls)" "docker rm -f cid-new"
assert_order "T7 logs が rm より先" "docker logs" "docker rm -f"

echo "== T7b T7 の状態のまま再実行（/healthz は直った）→ 立て直して rc=0"
echo 200 > "$CASE/state/health_code"
: > "$CASE/state/calls.log"
T_TIMEOUT=2 run_start
assert_rc "T7b rc=0" 0
assert_has "T7b run まで進む" "$(calls)" "docker run"

echo "== T7c /healthz は 200 だが initialize が 500 → rc=1"
new_case t7c; echo 500 > "$CASE/state/init_code"
T_TIMEOUT=2 run_start
assert_rc "T7c rc=1" 1
assert_has "T7c 片付ける" "$(calls)" "docker rm -f cid-new"

echo "== T7c2 initialize が 200 でも serverInfo が無い → rc=1"
new_case t7c2; printf 'event: message\ndata: {"error":{}}' > "$CASE/state/init_body"
T_TIMEOUT=2 run_start
assert_rc "T7c2 rc=1" 1

echo "== T7d 期限 2 秒で全体の待ちが 3 秒以内"
new_case t7d; echo 302 > "$CASE/state/health_code"
T_TIMEOUT=2 run_start
if [[ "$ELAPSED" -le 3 ]]; then pass "T7d 経過 ${ELAPSED} 秒 ≤ 3"; else fail "T7d 経過 ${ELAPSED} 秒（期待 ≤ 3）"; fi

echo "== T8 未知の引数 → rc=2"
new_case t8
run_start --bogus
assert_rc "T8 rc=2" 2
assert_not_has "T8 docker を呼ばない" "$(calls)" "docker"
run_start --help
assert_rc "T8 --help は rc=0" 0
assert_has "T8 --help は使い方を出す" "$(cat "$CASE/stdout")" "usage"

echo "== T9 名前・ポート・ネットワークの上書きが run に反映される"
new_case t9
T_ENV="REDASH_MCP_CONTAINER=redash-mcp-smoke REDASH_MCP_PORT=18770 REDASH_MCP_NETWORK=net-smoke" run_start
assert_rc "T9 rc=0" 0
run_line="$(grep '^docker run' "$CASE/state/calls.log")"
assert_has "T9 --name" "$run_line" "--name redash-mcp-smoke"
assert_has "T9 -p" "$run_line" "-p 127.0.0.1:18770:8000"
assert_has "T9 --network" "$run_line" "--network net-smoke"
assert_has "T9 健康確認も上書きしたポート" "$(calls)" "http://127.0.0.1:18770/healthz"

echo "== T9b 既存の応答確認は既存の公開ポートを叩く"
new_case t9b; echo "cid-old true" > "$CASE/state/container"
T_ENV="FAKE_EXISTING_PORT=18799" run_start
assert_rc "T9b rc=0" 0
assert_has "T9b 既存の公開ポートで確かめる" "$(calls)" "http://127.0.0.1:18799/healthz"

echo "== T10 Dockerfile は supergateway@4.2.2 に固定"
if grep -qE 'supergateway@4\.2\.2([^0-9.]|$)' "$DOCKERFILE"; then pass "T10 4.2.2 を含む"; else fail "T10 supergateway@4.2.2 が無い"; fi
if grep -qE 'supergateway@3' "$DOCKERFILE"; then fail "T10 @3 がある"; else pass "T10 @3 が無い"; fi

echo "== T11 run が失敗し同名が残る → その ID を片付けて rc=1"
new_case t11; echo 125 > "$CASE/state/run_rc"; touch "$CASE/state/run_leaves"
run_start
assert_rc "T11 rc=1" 1
assert_has "T11 残った ID を片付ける" "$(calls)" "docker rm -f cid-created"

echo "== T12 ネットワークが無ければ作り、在れば作らない"
new_case t12; rm -f "$CASE/state/network"
run_start
assert_rc "T12 rc=0（無い）" 0
assert_has "T12 network create を呼ぶ" "$(calls)" "docker network create redash-mcp"
new_case t12b
run_start
assert_rc "T12 rc=0（在る）" 0
assert_not_has "T12 在れば network create を呼ばない" "$(calls)" "docker network create"

echo
echo "PASS: $pass_count / FAIL: $fail_count"
[[ "$fail_count" -eq 0 ]]
