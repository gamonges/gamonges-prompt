#!/usr/bin/env bash
# claude/settings.json の permissions.deny の並びのテスト。
#
# 回帰（bug）: `**/*secrets*` は `secrets-manager/` というディレクトリ名にも当たり、下のソースまで拒否していた。
# 今は `!` の行で ts/js だけを開けている。`!` は前にある行だけを打ち消すので、並びが崩れると
# 値のファイルが黙って読めるようになる（エラーは出ない）。
#
# 判定は git の gitignore の実装で代える（資料: https://code.claude.com/docs/en/permissions.md）。
# Claude Code との食い違いは 2 つ分かっている: 下の D-3 と、dir.ts/ の中身（ここでは拒否と出るが、
# Bash で読む形では値が読める）。ほかにもありうるので、並びを変えるときは、ダミーのファイルを
# 本物の Claude Code に読ませて確かめる。
#
# `~/` で始まる行はホームが起点。`~` を外して `/…` の形で、ホームに見立てた別の repo の exclude に写す。
#
# 起動: bash shared/scripts/tests/test-settings-deny.sh [settings.json]

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red で全件の失敗を確かめられない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETTINGS="${1:-$SCRIPT_DIR/../../../claude/settings.json}"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

pass_count=0
fail_count=0

pass() { echo -e "${GREEN}[PASS]${NC} $1"; pass_count=$((pass_count + 1)); }
fail() { echo -e "${RED}[FAIL]${NC} $1"; fail_count=$((fail_count + 1)); }

# cd "" は bash 3.2 では成功する。mktemp の失敗を見ないと BASE が cwd になり、trap が cwd を消す
tmp="$(mktemp -d)" && [[ -n "$tmp" ]] || { echo "一時ディレクトリを作れません"; exit 1; }
BASE="$(cd "$tmp" && pwd -P)" || exit 1
trap 'rm -rf "$BASE"' EXIT
CWD_REPO="$BASE/cwd"
HOME_REPO="$BASE/home"
git init -q "$CWD_REPO" && git init -q "$HOME_REPO" || { echo "git init に失敗しました"; exit 1; }

# secrets-manager/ の下の ts/js はソースとみなして開ける。ファイル名に secrets を含んでいても同じ
OPEN=(
    plain.ts
    secrets-manager/index.ts
    secrets-manager/secrets.ts
    pkg/secrets-manager/src/deep/a.ts
    pkg/secrets-manager/secrets-manager.service.ts
    pkg/secrets-manager/dist/b.js
    pkg/secrets-manager/src/c.tsx
    pkg/secrets-manager/d.mjs
)
DENY=(
    secrets-manager/secrets.json
    secrets-manager/values.json
    secrets-manager/.env
    secrets-manager/prod.env
    secrets-manager/conf/db.yaml
    secrets-manager/secrets/db.txt
    secrets-manager/db-secrets
    secrets-manager/noext
    secrets-manager/server.key
    secrets-manager/production.ts
    secrets-manager/api-token.ts
    secrets-manager/api-token.tsx
    secrets-manager/api-token.mjs
    secrets-manager/production/a.ts
    secrets-manager/tokens/a.ts
    secrets-manager/.aws/a.ts
    secrets-manager/dir.ts/values.json
    secrets.json
    app-secrets
    secrets/db.yaml
    secrets/a.ts
    .secrets/x
    secrets-prod.ts
    my-secrets-manager/a.ts
    secrets/secrets-manager/a.ts
    .env
    .aws/config
    conf/prod.env
    certs/server.key
    id_rsa
    id_ed25519
)
# ホーム直下の認証情報の置き場。フォルダごとの行は、公開鍵や ~/.ssh/config も意図して拒否する
HOME_DENY=(
    .aws/credentials
    .aws/sso/cache/a.json
    .ssh/id_ecdsa
    .ssh/id_ed25519.pub
    .ssh/config
    .ssh/known_hosts
    .ssh/keys/work/key
    .gnupg/trustdb.gpg
    .gnupg/private-keys-v1.d/a.key
    .kube/config
    .kube/cache/a/b.json
    .gcp/key.json
    .gcp/a/b.json
    .config/gcloud/credentials.db
    .config/gcloud/legacy_credentials/a/adc.json
    .config/gcloud-work/credentials.db
    .config/gh/hosts.yml
    .docker/config.json
    .npmrc
    .pgpass
    .netrc
    .git-credentials
    .codex/auth.json
)
# ~/ の行だけに対して開いていることを見る（cwd が起点の行は OPEN・DENY で見る）
HOME_OPEN=(
    .zshrc
    .config/gh/config.yml
    .config/git/config
    .codex/config.toml
    .docker/daemon.json
    ws/proj/.npmrc
    ws/proj/.docker/config.json
    ws/proj/src/a.ts
)

# 利用者の ignore の設定を混ぜない。0 = 拒否・1 = 拒否されない・それ以外 = 判定できない
expect() {
    local tool="$1" want="$2" repo="$3" path="$4" label="" rc=0
    [[ "$repo" == "$HOME_REPO" ]] && label="~/"
    git -C "$repo" -c core.excludesFile=/dev/null check-ignore --no-index -q -- "$path" || rc=$?
    if [[ "$rc" -eq "$want" ]]; then
        pass "$tool ${label}${path}"
    else
        fail "$tool ${label}${path}（期待 rc=${want}・実際 rc=${rc}。0 = 拒否、1 = 拒否されない）"
    fi
}

# 壊れた JSON でも、jq は読めた分を出力する。行を取り出す前に全体の形を確かめる
if ! jq -es 'length == 1 and (.[0].permissions.deny | type == "array" and all(type == "string"))' "$SETTINGS" >/dev/null; then
    fail "D-1 permissions.deny を文字列の配列として読めない: $SETTINGS"
    exit 1
fi

for tool in Read Edit; do
    echo "== $tool =="
    # Claude Code は `)` の無い行などを黙って無視し、下の取り出しは末尾の 1 文字を確かめずに落とす
    if ! malformed="$(jq -r --arg t "$tool" '.permissions.deny[]
        | select(test("^\\s*\($t)(?![A-Za-z0-9_])") and (test("\\A\($t)\\([^()\\r\\n]+\\)\\z") | not)) | @json' "$SETTINGS")"; then
        fail "D-4 $tool の行の書式を判定できない: $SETTINGS"
    elif [[ -n "$malformed" ]]; then
        fail "D-4 $tool に ${tool}(パス) の書式でない行がある: ${malformed}"
    else
        pass "D-4 $tool の行はすべて ${tool}(パス) の書式"
    fi
    patterns="$(jq -r --arg t "$tool(" '.permissions.deny[] | select(startswith($t)) | .[($t | length):-1]' "$SETTINGS")"
    if [[ -z "$patterns" ]]; then
        fail "D-1 $tool の deny が 1 行も無い: $SETTINGS"
        continue
    fi
    grep -v '^~/' <<<"$patterns" >"$CWD_REPO/.git/info/exclude"
    sed -n 's|^~/|/|p' <<<"$patterns" >"$HOME_REPO/.git/info/exclude"
    # `/` は設定フォルダが起点になり、`//` の行には `!` の例外が効かない。`!~/`・`!/` は何も外さない
    if grep -qE '^(/|!/|!~|~[^/]|~$)' <<<"$patterns"; then
        fail "D-2 $tool に、起点が cwd でも ~/ でもない行か、! の後に / か ~ が続く行がある"
    else
        pass "D-2 $tool の行はすべて cwd か ~/ が起点"
    fi
    # Claude Code 2.1.358 で実測: 中の拒否を /** で書くと、git では効くが Claude Code では値が読めた
    if grep -qxF '**/secrets-manager/**' <<<"$patterns"; then
        fail "D-3 $tool の中の拒否は **/secrets-manager/**/* と書く（/** で終えると Claude Code では効かない）"
    else
        pass "D-3 $tool の中の拒否は /** で終わらない"
    fi
    for f in "${OPEN[@]}"; do expect "$tool" 1 "$CWD_REPO" "$f"; done
    for f in "${DENY[@]}"; do expect "$tool" 0 "$CWD_REPO" "$f"; done
    for f in "${HOME_OPEN[@]}"; do expect "$tool" 1 "$HOME_REPO" "$f"; done
    for f in "${HOME_DENY[@]}"; do expect "$tool" 0 "$HOME_REPO" "$f"; done
done

echo
echo "${pass_count} passed / ${fail_count} failed"
[[ "$fail_count" -eq 0 ]] || exit 1
