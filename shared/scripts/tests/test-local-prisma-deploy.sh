#!/usr/bin/env bash
# hook-require-local-prisma-deploy.sh（prisma migrate deploy の接続先をローカルの枠に限る）の挙動テスト。
#
# 守りたいのは、接続先を確かめられない deploy を止めること。ガードが開いても普段は何も起きず、別の DB に migration が
# 当たって初めて気づくので、止まる例を経路ごとに置く。通る例は、条件を 1 つ外せば止まる場所で確かめる。
#
# 偽の backend（package.json・makefile・枠の設定）を一時ディレクトリに作り、hook に入力の JSON を渡して判定だけを見る。
# prisma・make・DB は起動しない。lsof と、失敗する python3 は偽コマンドで差し替える。
# 起動: bash shared/scripts/tests/test-local-prisma-deploy.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
HOOK="${PRISMA_HOOK_UNDER_TEST:-$REPO_ROOT/shared/scripts/hook-require-local-prisma-deploy.sh}"

pass_count=0
fail_count=0
pass() { printf '\033[0;32mPASS\033[0m %s\n' "$1"; pass_count=$((pass_count + 1)); }
fail() { printf '\033[0;31mFAIL\033[0m %s\n     %s\n' "$1" "${2:-}"; fail_count=$((fail_count + 1)); }

W="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$W"' EXIT
export HEAVY_LOCK_CONFIG_DIR="$W/conf"
mkdir -p "$W/conf" "$W/bin" "$W/brokenpy"

cat >"$W/bin/lsof" <<'EOF'
#!/bin/bash
# LSOF_NAMES: 待ち受けているプロセスの名前（空白区切り）。LSOF_FAIL=1: 失敗
if [ -n "${LSOF_SLEEP:-}" ]; then exec sleep "$LSOF_SLEEP"; fi
if [ -n "${LSOF_FAIL:-}" ]; then echo "lsof: broken" >&2; exit 1; fi
if [ -z "${LSOF_NAMES:-}" ]; then exit 1; fi
i=100
for n in $LSOF_NAMES; do printf 'p%s\nc%s\nf3\n' "$i" "$n"; i=$((i + 1)); done
exit 0
EOF
printf '#!/bin/bash\nexit 1\n' >"$W/brokenpy/python3"
chmod +x "$W/bin/lsof" "$W/brokenpy/python3"

make_backend() {  # $1=名前, $2=枠のポート（空なら枠の .env を置かない）
    local v2="$W/$1/v2"
    local compose="$v2/project/dresscode-local-compose"
    mkdir -p "$compose" "$v2/src"
    printf 'export const DEFAULT_LOCAL_PORTS = {\n  DC_LOCAL_POSTGRES_PORT: 5415,\n  DC_LOCAL_POSTGRES_REPLICA_PORT: 5416,\n};\n' >"$compose/local-slot.mjs"
    if [ -n "$2" ]; then
        printf 'DC_LOCAL_SLOT=4\nDC_LOCAL_POSTGRES_PORT=%s\nDC_LOCAL_POSTGRES_REPLICA_PORT=5999\n' "$2" >"$compose/.env"
    fi
    cat >"$v2/package.json" <<'EOF'
{"scripts": {
  "prisma:generate": "prisma generate",
  "prisma:migrate": "prisma migrate deploy",
  "prisma:migrate:stacktrace": "PRISMA_TARGET=stacktrace prisma migrate deploy",
  "setup-db": "pnpm run prisma:generate && pnpm run prisma:migrate",
  "remote-db": "DB_HOST=db.example.com prisma migrate deploy",
  "env:local": "dotenv -e .env -- ",
  "env:staging:bastion": "node scripts/export-ecs-environment.mjs --run-bastion staging -- ",
  "prehook-a": "prisma migrate deploy",
  "hook-a": "echo a",
  "hook-b": "echo b",
  "posthook-b": "prisma migrate deploy",
  "test": "vitest run"
}}
EOF
    # レシピの行頭はタブ
    sed $'s/^>/\t/' >"$v2/makefile" <<'EOF'
LOCAL_SLOT_ENV := $(wildcard project/dresscode-local-compose/.env)
MIGRATION_RUN_CMD ?= cd v2 && pnpm prisma migrate deploy
SEED = seed
.PHONY: help db-migrate
ifneq ($(LOCAL_SLOT_ENV),)
db-exec db-migrate seed: | slot-check
endif
help: ## 使い方（prisma migrate deploy は db-migrate）
>@echo help
slot-check: ## 確認
>@node scripts/local-env-slot.mjs check
db-migrate: ## マイグレーション
>npx prisma migrate deploy
db-migrate-reset:
>pnpm prisma migrate reset --force && $(if $(LOCAL_SLOT_ENV),pnpm run env:local x,pnpm prisma:seed)
init-db-skip-generate: docker-up $(if $(LOCAL_SLOT_ENV),,ory-reset) db-migrate $(SEED) ## generate 省略
docker-up:
>docker compose up -d
ory-reset:
>echo ory
seed:
>pnpm prisma db seed
nested:
>@$(MAKE) --no-print-directory db-migrate
docker-run-dresscode-migration: ## コンテナ
>docker run -it dresscode-migration:latest /bin/sh -c '$(MIGRATION_RUN_CMD)'
EOF
}
make_backend s4 5815
make_backend s1 5515
make_backend s0 ""
make_backend bad abc
mkdir -p "$W/none"
printf '{"scripts": {"db": "prisma migrate deploy"}}\n' >"$W/none/package.json"
S4="$W/s4/v2"
OK="DB_HOST=localhost DB_PORT=5815"
D="pnpm exec prisma migrate deploy"

run() {  # $1=command, $2=cwd, $3=入力に足す jq → 出力。終了コードは $W/rc
    jq -nc --arg c "$1" --arg w "$2" '{tool_name:"Bash",tool_input:{command:$c},cwd:$w}' | jq -c "${3:-.}" |
        PATH="${PATH_FIRST:+$PATH_FIRST:}$W/bin:$PATH" LSOF_NAMES="${LSOF_NAMES-com.docker.backend}" bash "$HOOK" 2>&1
    echo "${PIPESTATUS[2]}" >"$W/rc"
}
t() {  # $1=ラベル, $2=deny|pass, $3=command, $4=cwd（既定 枠 4 の v2）, $5=追加の jq, $6=理由に含む語
    local out rc got
    out="$(run "$3" "${4:-$S4}" "${5:-}")"
    rc="$(cat "$W/rc")"
    if [ "$rc" != 0 ]; then
        got="rc=$rc"
    elif [ -z "$out" ]; then
        got=pass
    else
        got="$(jq -r '.hookSpecificOutput.permissionDecision // "?"' <<<"$out" 2>/dev/null || echo '?')"
    fi
    if [ "$got" != "$2" ]; then
        fail "$1" "期待 $2・実際 $got: $3 :: $(printf '%s' "$out" | head -c 300)"
        return
    fi
    if [ -n "${6:-}" ]; then
        case "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out")" in
            *"$6"*) ;;
            *) fail "$1" "理由に [$6] が無い: $(printf '%s' "$out" | head -c 500)"; return ;;
        esac
    fi
    pass "$1"
}

echo "== C-1 前置きが枠と一致すれば通す =="
for c in "$D" "npx prisma migrate deploy" "pnpm prisma migrate deploy" "pnpm run prisma:migrate" "pnpm prisma:migrate" \
    "npm run prisma:migrate" "make db-migrate" "make init-db-skip-generate" "make nested" "pnpm run setup-db" "pnpm run prisma:migrate:stacktrace" \
    "timeout 300 $D" "nice -n 5 $D" "mise exec node@26.14.0 -- $D" "mise exec -- make db-migrate" \
    "bash ~/.claude/scripts/heavy-lock.sh $D" "bash /x/heavy-lock.sh mise exec node@26 -- make db-migrate" \
    "$D --schema project/prisma/schema" "./node_modules/.bin/prisma migrate deploy" "$D 2>&1 | tail -5" "$D > /tmp/x.log 2>&1; echo rc=\$?"; do
    t "C-1 $c" pass "$OK $c"
    t "C-1 前置きを外すと止まる: $c" deny "$c"
done
t "C-1 127.0.0.1" pass "DB_HOST=127.0.0.1 DB_PORT=5815 $D"
t "C-1 引用した値と他の代入" pass "DB_HOST=\"localhost\" DB_PORT='5815' DB_SSLMODE=disable DB_NAME=dresscode_x $D"
t "C-1 env の代入" pass "env DB_HOST=localhost DB_PORT=5815 $D"
t "C-1 make の引数" pass "make db-migrate DB_HOST=localhost DB_PORT=5815"
t "C-1 複合コマンドの 2 番目" pass "make slot-check && $OK $D"
t "C-1 複合文の中" pass "if ! $OK $D; then echo ng; fi"
t "C-1 コメントのアポストロフィ" pass "# don't stop
$OK $D"
t "C-1 コメントの中の deploy" pass "make docker-up # 次は; $D"
t "C-1 --help は前置き無しで通す" pass "$D --help"
t "C-1 -h は前置き無しで通す" pass "npx prisma migrate deploy -h"

echo "== C-2 理由 =="
t "C-2 通る書き方が出る" deny "$D" "" "" "DB_HOST=localhost DB_PORT=5815 pnpm exec prisma migrate deploy"
t "C-2 make の理由にも枠のポート" deny "make db-migrate" "" "" "DB_HOST=localhost DB_PORT=5815"

echo "== C-3 前置きが不完全・不一致 =="
t "C-3 別ホスト" deny "DB_HOST=db.example.com DB_PORT=5815 $D"
t "C-3 localhost で始まる別ホスト" deny "DB_HOST=localhost.example.com DB_PORT=5815 $D"
t "C-3 踏み台のトンネルのポート" deny "DB_HOST=127.0.0.1 DB_PORT=55432 $D"
t "C-3 レプリカのポート" deny "DB_HOST=localhost DB_PORT=5999 $D"
t "C-3 DB_PORT だけ" deny "DB_PORT=5815 $D"
t "C-3 DB_HOST だけ" deny "DB_HOST=localhost $D"
t "C-3 値が変数" deny "DB_HOST=localhost DB_PORT=\$P $D"
t "C-3 ホストが変数" deny "DB_HOST=\$H DB_PORT=5815 $D"
t "C-3 前の export だけ" deny "export DB_HOST=localhost DB_PORT=5815; $D"
t "C-3 前の別コマンドの前置き" deny "$OK true; $D"
t "C-3 外側の bash -c の前置き" deny "$OK bash -c '$D'"
t "C-3 後の env が上書き" deny "$OK env DB_HOST=db.example.com $D"
t "C-3 同じキーの後勝ち" deny "$OK DB_PORT=55432 $D"
t "C-3 make の引数が上書き" deny "$OK make db-migrate DB_HOST=db.example.com"
t "C-3 スクリプトの本文が上書き" deny "$OK pnpm run remote-db"
t "C-3 2 つの deploy の片方が前置き無し" deny "$OK $D && $D"
t "C-3 DATABASE_URL だけ" deny "DATABASE_URL=postgresql://localhost:5815/x $D"

echo "== C-4 枠のポート =="
t "C-4 枠の .env が無ければ 5415" pass "DB_HOST=localhost DB_PORT=5415 $D" "$W/s0/v2"
t "C-4 枠の .env が無いのに 5815" deny "$OK $D" "$W/s0/v2" "" "DB_PORT=5415"
t "C-4 枠ありで 5415" deny "DB_HOST=localhost DB_PORT=5415 $D"
t "C-4 枠の仕組みが無い repo" deny "$OK $D" "$W/none"
t "C-4 枠の仕組みが無い repo のスクリプト" deny "$OK pnpm run db" "$W/none"
t "C-4 ポートが数字でない" deny "DB_HOST=localhost DB_PORT=abc $D" "$W/bad/v2"

echo "== C-5 枠を探す場所 =="
t "C-5 repo の直下から" pass "$OK pnpm --dir v2 exec prisma migrate deploy" "$W/s4"
t "C-5 v2 の下から" pass "$OK $D" "$S4/src"
t "C-5 先頭の cd で別の枠へ" pass "cd $W/s1/v2 && DB_HOST=localhost DB_PORT=5515 $D"
t "C-5 先頭の cd の後に元の枠のポート" deny "cd $W/s1/v2 && $OK $D" "" "" "DB_PORT=5515"
t "C-5 別の worktree の枠のポート" deny "DB_HOST=localhost DB_PORT=5515 $D"
t "C-5 2 番目の cd で枠が 2 つ" deny "true; cd $W/s1/v2; DB_HOST=localhost DB_PORT=5515 $D" "" "" "cd"
t "C-5 行き先が変数の cd" deny "cd \"\$X\" && $OK $D"
t "C-5 置換の中の cd は数えない" pass "X=\$(cd $W/s1 && pwd); $OK $D"
t "C-5 相対の cd" pass "cd v2 && $OK make db-migrate" "$W/s4"
t "C-5 pnpm -C で別の枠" deny "$OK pnpm -C $W/s1/v2 exec prisma migrate deploy"
t "C-5 pnpm -C の先の枠" pass "DB_HOST=localhost DB_PORT=5515 pnpm -C $W/s1/v2 run prisma:migrate"
t "C-5 make -C で別の枠" deny "$OK make -C $W/s1/v2 db-migrate"
t "C-5 make -C の先の枠" pass "DB_HOST=localhost DB_PORT=5515 make -C $W/s1/v2 db-migrate" "$W/none"
t "C-5 workdir" pass "$OK $D" "$W" '.tool_input.workdir = "s4/v2"'

t "C-5 途中の cd の行き先が分からない" deny "true; cd \"\$X\"; $OK $D"
t "C-5 pushd" deny "pushd $W/s1/v2 && $OK $D"
make_backend noport ""
printf 'DC_LOCAL_SLOT=4\n' >"$W/noport/v2/project/dresscode-local-compose/.env"
t "C-4 .env にポートの行が無い" deny "DB_HOST=localhost DB_PORT=5415 $D" "$W/noport/v2"
make_backend twoport 5815
printf 'DC_LOCAL_POSTGRES_PORT=5515\n' >>"$W/twoport/v2/project/dresscode-local-compose/.env"
t "C-4 ポートの行が 2 つなら後勝ち" deny "$OK $D" "$W/twoport/v2"
t "C-5 後ろの cd は効かない（make）" pass "$OK make db-migrate && cd /tmp && ls"
t "C-5 後ろの cd -" pass "$OK $D; cd -"
t "C-5 後ろの cd で別の枠" pass "$OK $D; cd $W/s1/v2"
t "C-5 関数は呼ぶ時の場所（波括弧）" deny "f() { $OK $D; }; cd $W/s1/v2; f"
t "C-5 関数は呼ぶ時の場所（括弧）" deny "f() ( $OK $D ); cd $W/s1/v2; f"
t "C-5 ループの後ろの cd は次の回に効く" deny "for i in 1 2; do $OK $D; cd $W/s1/v2; done"
echo "== C-6 待ち受け =="
for n in aws ssh session-manager-plugin "com.docker.backend session-manager-plugin"; do
    LSOF_NAMES="$n" t "C-6 $n が待っている" deny "$OK $D" "" "" "待ち受け"
done
for n in com.docker.backend docker-proxy OrbStack ""; do
    LSOF_NAMES="$n" t "C-6 [$n] は通す" pass "$OK $D"
done
LSOF_FAIL=1 t "C-6 lsof の失敗" deny "$OK $D"

LSOF_NAMES=" " t "C-6 成功したのに名前が無い" deny "$OK $D"
LSOF_NAMES="ssh-docker" t "C-6 名前の途中に docker" deny "$OK $D"
LSOF_SLEEP=20 t "C-6 lsof が返らない" deny "$OK $D"
echo "== C-7 呼び方（前置き無し） =="
for c in "prisma migrate deploy" "npx prisma@7 migrate deploy" "npx --yes prisma migrate deploy" "node_modules/.bin/prisma migrate deploy" \
    "node node_modules/prisma/build/index.js migrate deploy" "pnpm dlx prisma migrate deploy" "npm exec prisma -- migrate deploy" \
    "npm exec -- prisma migrate deploy" "yarn prisma migrate deploy" "bunx prisma migrate deploy" "command $D" "nohup $D" "time $D" "exec $D" "FOO=1 $D" \
    "prisma migrate --schema x deploy" "true && $D" "true | $D" "($D)" "{ $D; }" "while true; do $D; done"; do
    t "C-7 $c" deny "$c"
done

echo "== C-8 package のスクリプト =="
t "C-8 踏み台のスクリプトに渡した deploy" deny "$OK pnpm run env:staging:bastion pnpm exec prisma migrate deploy"
t "C-8 dotenv のスクリプトに渡した make" deny "$OK pnpm run env:local make db-migrate"
t "C-8 引けない prisma:migrate" deny "pnpm run prisma:migrate" "$W/none"

t "C-8 run の後のオプション" deny "npm run -s prisma:migrate"
t "C-8 run-script" deny "npm run-script prisma:migrate"
t "C-8 上の階層の package.json" deny "pnpm run setup-db" "$S4/src"
t "C-8 --prefix で別の枠" deny "$OK npm --prefix $W/s1/v2 exec prisma migrate deploy"
for c in "pnpm --reporter silent prisma:migrate" "pnpm --reporter silent setup-db" "npm --loglevel silent run setup-db" \
    "pnpm -r --workspace-concurrency 1 run prisma:migrate" "pnpm recursive run prisma:migrate" "yarn workspace api prisma:migrate" \
    "npm run hook-a" "pnpm run hook-b"; do
    t "C-8 $c" deny "$c"
    t "C-8 前置きがあれば通る $c" pass "$OK $c"
done
t "C-8 値を取るオプションの後の deploy でないスクリプト" pass "pnpm --reporter silent test"
echo "== C-9 make =="
t "C-9 -I の値の n は dry-run ではない" deny "make -Iinclude db-migrate"
t "C-9 -O の値の n は dry-run ではない" deny "make -Oline db-migrate"
t "C-9 束の中の -n" pass "make -sn db-migrate"
t "C-9 束の中の -C" pass "$OK make -sC $S4 db-migrate" "$W/none"
t "C-9 束の中の -C で別の枠" deny "$OK make -sC $W/s1/v2 db-migrate"
t "C-9 コンテナの中は前置きがあっても" deny "$OK make docker-run-dresscode-migration"
t "C-9 変数を引数で差し替えた deploy でない実行" pass "make docker-run-dresscode-migration MIGRATION_RUN_CMD=ls"
for x in db-migrate init-db-skip-generate docker-run-dresscode-migration docker-run-dresscode-migration-only; do
    t "C-9 makefile を読めないときの $x" deny "make $x" "$W/none"
done
mkdir -p "$W/s4/v2/mkhost" "$W/s4/v2/mkquote"
printf 'export DB_HOST = db.example.com\nmigrate:\n\tnpx prisma migrate deploy\n' >"$W/s4/v2/mkhost/makefile"
t "C-9 makefile が DB_HOST を決めている（環境変数より優先される）" deny "$OK make migrate" "$W/s4/v2/mkhost"
t "C-9 makefile の DB_HOST を make の引数で上書き" pass "make migrate $OK" "$W/s4/v2/mkhost"
printf 'migrate:\n\tnpx prisma migrate deploy && echo $$'"'a\\\\'b'"'\n' >"$W/s4/v2/mkquote/makefile"
t "C-9 レシピの引用を解析できない" deny "$OK make migrate" "$W/s4/v2/mkquote" "" "包みの中"
mk() {  # $1=名前, $2=makefile の中身（printf の書式）→ 枠 4 の v2 の下に置く
    mkdir -p "$W/s4/v2/$1"
    # shellcheck disable=SC2059
    printf "$2" >"$W/s4/v2/$1/makefile"
}
mk port 'export DB_PORT := 55432\ngo:\n\tprisma migrate deploy\n'
t "C-9 makefile が DB_PORT を決めている" deny "$OK make go" "$W/s4/v2/port"
mk tvar 'go: export DB_HOST=db.example.com\ngo:\n\tprisma migrate deploy\n'
t "C-9 ターゲット固有の変数で DB_HOST を決めている" deny "$OK make go" "$W/s4/v2/tvar"
mk inline 'go: ; prisma migrate deploy\n'
t "C-9 同じ行のレシピ" deny "make go" "$W/s4/v2/inline"
mk cont 'go: a \\\n  b\na:\n\techo a\nb:\n\tprisma migrate deploy\n'
t "C-9 前提の行継続" deny "make go" "$W/s4/v2/cont"
cp "$W/s4/v2/inline/makefile" "$W/s4/v2/deploy.mk"
t "C-9 -f で別の makefile" deny "make -f deploy.mk go"
t "C-9 続けて書く -C" deny "$OK make -C$W/s1/v2 db-migrate"
t "C-9 make -n" pass "make -n db-migrate"
t "C-9 make --dry-run" pass "make --dry-run docker-up db-migrate"
t "C-9 オプションの後のターゲット" deny "make -s -j 4 db-migrate"
t "C-9 -j の数はターゲットでない" deny "make -f deploy.mk -j 4"
t "C-9 ターゲット無しは最初のターゲット" deny "make" "$W/s4/v2/inline"
t "C-9 ターゲット無しで最初が help" pass "make"
mk goal '.DEFAULT_GOAL := go\nhelp:\n\techo help\ngo:\n\tprisma migrate deploy\n'
t "C-9 ターゲット無しは .DEFAULT_GOAL" deny "make" "$W/s4/v2/goal"
t "C-9 --directory の値" deny "$OK make --directory $W/s1/v2 db-migrate"
t "C-9 --directory= で別の枠" deny "$OK make --directory=$W/s1/v2 db-migrate"
t "C-9 --directory の先の枠" pass "DB_HOST=localhost DB_PORT=5515 make --directory $W/s1/v2 db-migrate" "$W/none"
t "C-9 --file の値" deny "make --file deploy.mk go"
t "C-9 --makefile= の値" deny "make --makefile=deploy.mk go"
t "C-8 値を取らないオプションの後" deny "pnpm --silent prisma:migrate"

echo "== C-10 確かめられない包み =="
for c in "tmux new -d '$D'" "npx concurrently '$D'" "flock /tmp/l -c '$D'" "git rebase -x '$D' HEAD~1" "git bisect run $D"; do
    t "C-10 引数で起動する $c" deny "$OK $c"
done
t "C-10 変数で呼ぶ orca の連絡文" pass "O=orca; \$O orchestration send --body '次の手順:
$D'"
for c in "git ls-files | xargs grep -n 'prisma migrate deploy'" "find . -name '*.md' -exec grep -l 'prisma migrate deploy' {} +" \
    "docker compose exec app grep -rn 'prisma migrate deploy' ." "git ls-files | xargs rg -n 'make db-migrate'"; do
    t "C-10 検索するだけ $c" pass "$c"
done
for c in "find . -exec grep x {} \\; -exec $D \\;" "find . -name grep -exec $D {} +" "find . -name grep -exec bash -c '$D' {} +" "xargs -I{} bash -c '$D'"; do
    t "C-10 検索ではない $c" deny "$OK $c"
done
t "C-10 /usr/bin/env" pass "$OK /usr/bin/env $D"
t "C-10 /usr/bin/env 前置きなし" deny "/usr/bin/env $D"
t "C-10 ./env は信じない" deny "$OK ./env $D"
t "C-10 理由の 1 行目（包み）" deny "$OK docker exec x $D" "" "" "次の操作: 包み"
t "C-10 理由の 1 行目（余分な引数）" deny "$OK $D --config x" "" "" "次の操作: --schema 以外"
t "C-10 理由の 1 行目（枠なし）" deny "$OK $D" "$W/none" "" "次の操作: backend の worktree の v2 で"
t "C-10 env -S" deny "$OK env -S 'prisma migrate deploy'"
t "C-10 exec -c は環境を消す" deny "$OK exec -c prisma migrate deploy"
t "C-10 migrate の後のオプション" deny "prisma migrate --config x deploy"
t "C-10 mise のオプション（場所や環境が変わる）" deny "$OK mise exec -C /tmp -- $D"
for c in "docker exec app $D" "docker run x sh -c 'cd v2 && $D'" "ssh host '$D'" "sudo $D" "xargs $D" "find . -exec $D ;" "dotenv -e .env.staging -- $D" \
    "env -u DB_HOST $D" "env -i $D" "$D --config other.config.ts" "npx prisma --config x migrate deploy" "mytool run $D" "mytool -- make db-migrate"; do
    t "C-10 $c" deny "$OK $c"
done

echo "== C-11 heavy-lock の CHILD_ENV =="
printf 'SLOTS=1\nCHILD_ENV=OTHER=0\n' >"$W/conf/lock.conf"
t "C-11 関係の無い CHILD_ENV" pass "$OK bash /x/heavy-lock.sh $D"
for k in DB_HOST=db.example.com DB_PORT=55432; do
    printf 'SLOTS=1\n CHILD_ENV = %s\n' "$k" >"$W/conf/lock.conf"
    t "C-11 CHILD_ENV=$k" deny "$OK bash /x/heavy-lock.sh $D"
    t "C-11 CHILD_ENV=$k でも挟まなければ通す" pass "$OK $D"
done
rm -f "$W/conf/lock.conf"

echo "== C-12 入れ子 =="
t "C-12 bash -c" deny "bash -c '$D'"
t "C-12 bash -lc の中の cd の後" deny "bash -lc 'cd v2 && $D'"
t "C-12 bash -c の中に前置き" pass "bash -c '$OK $D'"
t "C-12 heavy-lock の中の bash -c" deny "bash /x/heavy-lock.sh bash -c '$D'"
t "C-12 bash -c の中のコメントの次の行" deny "bash -c '# 準備
$D'"
t "C-12 echo からシェルへのパイプ" deny "echo '$D' | bash"
t "C-12 シェルに渡さない echo" pass "echo '$D' | tee x.txt"
t "C-12 算術の << の後の行" deny "(( x = 1 << 2 ))
$D"
t "C-12 算術の中の置換" deny "(( x = \$($D) ))"
t "C-12 算術展開の中の置換" deny "echo \$(( \$($D) ))"
t "C-12 入れ子のサブシェル" deny "((cd /x); $D)"
t "C-12 npx -c" deny "npx -c 'prisma migrate deploy'"
t "C-12 bash -o の後の -c" deny "bash -o pipefail -c 'prisma migrate deploy'"
t "C-12 bash -s に引数" deny "bash -s x <<'EOF'
$D
EOF"
t "C-12 eval" deny "eval '$D'"
t "C-12 コマンド置換" deny "x=\$($D)"
t "C-12 二重引用の中の置換" deny "echo \"\$($D)\""
t "C-12 バッククォート" deny "echo \`$D\`"
t "C-12 複数行の 2 行目" deny "echo a
$D"
t "C-12 行継続" deny "pnpm exec prisma \\
  migrate deploy"
t "C-12 行継続の前置き" pass "DB_HOST=localhost DB_PORT=5815 \\
  $D"
t "C-12 シェルが読むヒアドキュメント" deny "bash <<'EOF'
$D
EOF"
t "C-12 シェルが読むヒア文字列" deny "bash <<<'$D'"
t "C-12 引用しない終端の本文の置換" deny "cat <<EOF
\$($D)
EOF"

echo "== C-13 deploy でないもの =="
for c in "pnpm exec prisma generate" "npx prisma generate 2>&1 | tail -3" "pnpm run prisma:generate" "pnpm exec prisma migrate status" \
    "pnpm exec prisma migrate dev --name x" "npx prisma migrate reset --force" "pnpm prisma db push --force-reset" "make slot-check" "make db-migrate-reset" "make help" "make" \
    "pnpm test" "pnpm install" "rg -n 'prisma migrate deploy' ." "rg prisma migrate deploy" "echo prisma migrate deploy" "grep -n db-migrate: makefile" \
    "git commit -m 'prisma migrate deploy を止める'" "git log --grep prisma migrate deploy" "command -v prisma migrate deploy" "prisma migrate dev --name deploy" "which make pnpm" \
    "python3 x.py --cmd 'pnpm exec prisma migrate deploy' --rc 0" "gh pr create --body \"make db-migrate を流す\"" "ls"; do
    t "C-13 $c" pass "$c"
done
t "C-13 引用した終端の本文" pass "cat > x.md <<'EOF'
$D
\$($D)
don't
EOF"
t "C-13 引用しない終端の本文そのもの" pass "cat > x.md <<EOF
$D
EOF"
t "C-13 コメントの中" pass "ls # $D"

echo "== C-14 引用を解析できない =="
t "C-14 直接" deny "echo \$'a\\'b'; $D"
t "C-14 make の間接" deny "echo \$'a\\'b'; make init-db-skip-generate"
t "C-14 deploy でない" pass "echo \$'a\\'b'; pnpm test"

echo "== C-15 python3 の失敗 =="
for c in "make init-db-skip-generate" "$OK $D" "pnpm test" "npx x" "yarn x"; do
    PATH_FIRST="$W/brokenpy" t "C-15 $c" deny "$c"
done
PATH_FIRST="$W/brokenpy" t "C-15 語が無い" pass "ls -la"
PATH_FIRST="$W/brokenpy" t "C-15 語の一部" pass "cat makefile"

echo "== C-16 壊れた入力 =="
for i in '[]' '{' '{"tool_input":false}'; do
    printf '%s' "$i" | bash "$HOOK" >/dev/null 2>&1; rc=$?
    if [ "$rc" = 2 ]; then pass "C-16 $i → exit 2"; else fail "C-16 $i → exit 2" "rc=$rc"; fi
done

echo "== C-17 Codex =="
t "C-17 deny" deny "$D" "" '. + {turn_id:"t"}'
t "C-17 通す" pass "$OK $D" "" '. + {turn_id:"t"}'

echo
echo "${pass_count} passed / ${fail_count} failed"
[ "$fail_count" -eq 0 ]
