#!/usr/bin/env bash
# Redash の MCP の常駐（supergateway で Streamable HTTP にくるんだコンテナ 1 台）を立てる。
# 手順と判断の記録は README の「Redash の MCP の常駐（手動）」。テストは shared/scripts/tests/test-redash-gateway.sh。
#
# 稼働中の常駐は壊さない: 同名のコンテナが走っていて応答するなら何もせずに終わる。作り直しは --recreate だけ。
# キー（REDASH_URL・REDASH_API_KEY）は環境変数で受け、docker には `-e 名前` だけで渡す（値を argv に載せない）。

set -uo pipefail

usage() {
    cat <<'EOF'
usage: start.sh [--recreate]

Redash の MCP の常駐コンテナを立てる（既にあって応答するなら何もしない）。
  --recreate   イメージをビルドし直し、既存のコンテナを入れ替える（ビルドが通ってから消す）

必須の環境変数: REDASH_URL, REDASH_API_KEY
任意の環境変数（既定値）:
  REDASH_MCP_CONTAINER       redash-mcp
  REDASH_MCP_PORT            18765
  REDASH_MCP_IMAGE           redash-mcp-gateway:local
  REDASH_MCP_BASE_IMAGE      redash-mcp-server
  REDASH_MCP_NETWORK         redash-mcp
  REDASH_MCP_HEALTH_TIMEOUT  30（秒）

終了コード: 0 = 立てた／応答する常駐が既にある, 1 = 失敗・前提が足りない, 2 = 使い方の誤り
EOF
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAME="${REDASH_MCP_CONTAINER:-redash-mcp}"
PORT="${REDASH_MCP_PORT:-18765}"
IMAGE="${REDASH_MCP_IMAGE:-redash-mcp-gateway:local}"
BASE_IMAGE="${REDASH_MCP_BASE_IMAGE:-redash-mcp-server}"
NETWORK="${REDASH_MCP_NETWORK:-redash-mcp}"
HEALTH_TIMEOUT="${REDASH_MCP_HEALTH_TIMEOUT:-30}"
# 既存の応答確認は、走っているものを見るだけなので短くてよい
EXISTING_TIMEOUT=5

INIT_BODY='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"start.sh","version":"0"}}}'

err() { echo "start.sh: $*" >&2; }

recreate=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --recreate) recreate=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) err "未知の引数: $1"; usage >&2; exit 2 ;;
    esac
done

if ! command -v docker >/dev/null 2>&1; then
    err "docker が見つかりません"
    exit 1
fi

BODY_FILE="$(mktemp)"
trap 'rm -f "$BODY_FILE"' EXIT

# 期限（秒）まで、/healthz の 200 と MCP の initialize の応答の両方を確かめる。
# /healthz はゲートウェイだけを見るので、子（node /app/dist/index.js）が起動できることは initialize で確かめる。
# curl -f は 3xx を成功にするので使わず、ステータスコードを比べる。
ready() {  # $1=ポート $2=期限（秒）
    local port="$1" deadline=$((SECONDS + $2)) left code
    while :; do
        left=$((deadline - SECONDS))
        [[ "$left" -le 0 ]] && return 1
        [[ "$left" -gt 2 ]] && left=2
        code="$(curl -sS -m "$left" -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/healthz" 2>/dev/null)" || code=000
        if [[ "$code" == 200 ]]; then
            left=$((deadline - SECONDS))
            [[ "$left" -lt 1 ]] && left=1
            [[ "$left" -gt 5 ]] && left=5
            : > "$BODY_FILE"
            code="$(curl -sS -m "$left" -o "$BODY_FILE" -w '%{http_code}' -X POST \
                -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
                -d "$INIT_BODY" "http://127.0.0.1:${port}/mcp" 2>/dev/null)" || code=000
            if [[ "$code" == 200 ]] && grep -q '"serverInfo"' "$BODY_FILE"; then
                return 0
            fi
        fi
        [[ $((deadline - SECONDS)) -le 1 ]] && return 1
        sleep 1
    done
}

# --- 既存のコンテナ（キーの検査より前: キーが無くても状態は見られるように）
OLD_ID=""
if existing="$(docker container inspect -f '{{.Id}} {{.State.Running}}' "$NAME" 2>/dev/null)"; then
    read -r old_id old_running <<< "$existing"
    if [[ "$recreate" == true ]]; then
        # 消す対象は名前でなくこの ID（途中で同名が入れ替わっても他のコンテナを消さない）
        OLD_ID="$old_id"
    else
        # 既存の公開先を引く（REDASH_MCP_PORT と違うポートで立てた既存も正しく確かめる）
        existing_port="$(docker port "$NAME" 8000 2>/dev/null | head -n1)"
        existing_port="${existing_port##*:}"
        [[ "$existing_port" =~ ^[0-9]+$ ]] || existing_port="$PORT"
        if [[ "$old_running" == true ]] && ready "$existing_port" "$EXISTING_TIMEOUT"; then
            echo "コンテナ ${NAME}（${old_id:0:12}）は既に走っていて応答します（http://127.0.0.1:${existing_port}/mcp）。何も変えません。"
            echo "作り直すときは --recreate を付けてください。"
            exit 0
        fi
        # 前回の失敗で残ったものを成功と取り違えない
        err "コンテナ ${NAME}（${old_id:0:12}）がありますが、走っていないか応答しません（running=${old_running}）。"
        err "調べる: docker logs --tail 20 ${NAME}  /  作り直す: $0 --recreate"
        exit 1
    fi
fi

# --- 前提
missing=()
[[ -z "${REDASH_URL:-}" ]] && missing+=(REDASH_URL)
[[ -z "${REDASH_API_KEY:-}" ]] && missing+=(REDASH_API_KEY)
if [[ ${#missing[@]} -gt 0 ]]; then
    # 値は出さない。名前だけ
    err "環境変数が空です: ${missing[*]}"
    exit 1
fi

if ! docker image inspect "$BASE_IMAGE" >/dev/null 2>&1; then
    err "元イメージ ${BASE_IMAGE} がありません。"
    err "元イメージの repo で docker build -t redash-mcp-server . を実行してください（前提: Node.js 20 以上・アプリが /app/dist/index.js）。"
    exit 1
fi

# 既定の bridge に居る他のコンテナから、認証の無い常駐の 8000 に届かないよう専用のネットワークに置く
if ! docker network inspect "$NETWORK" >/dev/null 2>&1; then
    if ! docker network create "$NETWORK" >/dev/null; then
        err "ネットワーク ${NETWORK} を作れませんでした"
        exit 1
    fi
fi

# --- ビルド（--recreate でも消す前に: ビルドが失敗したら今の常駐を残す）
if ! docker build --build-arg "BASE_IMAGE=${BASE_IMAGE}" -t "$IMAGE" "$SCRIPT_DIR"; then
    err "イメージ ${IMAGE} のビルドに失敗しました${OLD_ID:+（既存のコンテナはそのまま残しています）}"
    exit 1
fi

if [[ -n "$OLD_ID" ]]; then
    if ! docker rm -f "$OLD_ID" >/dev/null; then
        err "既存のコンテナ（${OLD_ID:0:12}）を消せませんでした。起動しません。"
        exit 1
    fi
fi

# --- 起動
if ! NEW_ID="$(docker run -d --name "$NAME" --network "$NETWORK" --restart=always \
        -p "127.0.0.1:${PORT}:8000" -e REDASH_URL -e REDASH_API_KEY "$IMAGE")"; then
    # docker run は作成してから起動するので、起動に失敗しても作成済みのコンテナが残る。
    # 同名が無いこと（または消したこと）を上で確かめているので、ここで在る同名は今回作ったもの
    err "コンテナ ${NAME} を起動できませんでした（ポート ${PORT} の重複などは上の docker のエラーを見てください）"
    if left_id="$(docker container inspect -f '{{.Id}}' "$NAME" 2>/dev/null)"; then
        docker rm -f "$left_id" >/dev/null 2>&1 || err "作成済みのコンテナ（${left_id:0:12}）を片付けられませんでした"
    fi
    exit 1
fi

if ! ready "$PORT" "$HEALTH_TIMEOUT"; then
    err "${HEALTH_TIMEOUT} 秒以内に起動を確かめられませんでした（/healthz の 200 と MCP の initialize）。最後のログ:"
    docker logs --tail 20 "$NEW_ID" >&2 2>&1
    # 残すと次の実行が「応答しない既存」で止まるので、今回作ったものだけを片付ける
    docker rm -f "$NEW_ID" >/dev/null 2>&1 || err "コンテナ（${NEW_ID:0:12}）を片付けられませんでした"
    exit 1
fi

URL="http://127.0.0.1:${PORT}/mcp"
cat <<EOF
コンテナ ${NAME}（${NEW_ID:0:12}）を立てました: ${URL}

つなぐ（手順の詳細は README の「Redash の MCP の常駐（手動）」）:
  Claude（プロファイルごと）: claude mcp get redash で今の設定を確かめ、http の ${URL} でなければ
    claude mcp add --transport http redash ${URL} -s user
  Codex: codex mcp add redash --url ${URL}
EOF
