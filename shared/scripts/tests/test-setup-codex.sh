#!/usr/bin/env bash
# setup.sh（install / migrate / status / uninstall）と verify-skills.sh の「配置」の挙動テスト。
# ガードレールの hook は test-guardrails.sh が担い、本ファイルは配置処理（symlink・実体コピー・
# マーカーブロック・生成物）を担う。
#
# 対象はいずれも「壊れても何も起きない」型の不具合で、通常の動作確認では検知できない:
#   - 定数の付け替え漏れで install が 0 件コピーして成功する
#   - verify が 0 件を数えて 0 == 0 で pass する
#   - 参照先が存在しないファイルを読んで、例外を握りつぶして既定値で続行する
# そのため期待値は setup.sh / verify の実装に頼らず、ls / find / jq / awk で独立に数える。
# 件数を使う assert は、先に「0 でないこと」を assert して空振りを防ぐ。
#
# HOME は sandbox に差し替える。setup.sh と verify-skills.sh は node を使わないので、
# HOME を差し替えても mise shim の node が壊れる問題（auto-memory）には当たらない。
# 本ファイルも node を呼ばない。
#
# tests/ に置く理由は test-guardrails.sh と同じ（scripts/ 直下の glob から外すため）。
# `bash shared/scripts/tests/test-setup-codex.sh` で起動する。
#
# 依存: bash / git / jq / perl / awk

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red フェーズで全件の失敗を確認できない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
REPO_SHARED="$REPO_ROOT/shared"
SETUP="$REPO_ROOT/setup.sh"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

pass_count=0
fail_count=0

pass() { echo -e "${GREEN}[PASS]${NC} $1"; pass_count=$((pass_count + 1)); }
fail() { echo -e "${RED}[FAIL]${NC} $1"; fail_count=$((fail_count + 1)); }

WORK="$(mktemp -d)"
cleanup() {
    chmod -R u+rwx "$WORK" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

assert_eq() {  # $1=ラベル, $2=期待値, $3=実際の値
    if [[ "$2" == "$3" ]]; then
        pass "$1"
    else
        fail "$1"
        echo "       期待: ${2:-（空）}" >&2
        echo "       実際: ${3:-（空）}" >&2
    fi
}

assert_contains() {  # $1=ラベル, $2=実出力, $3=期待する部分文字列
    if [[ "$2" == *"$3"* ]]; then
        pass "$1"
    else
        fail "$1"
        echo "       期待する部分文字列: $3" >&2
        echo "       実際の出力（末尾 15 行）:" >&2
        printf '%s\n' "$2" | tail -n 15 | sed 's/^/         /' >&2
    fi
}

assert_not_contains() {  # $1=ラベル, $2=実出力, $3=含まれてはいけない部分文字列
    if [[ "$2" != *"$3"* ]]; then
        pass "$1"
    else
        fail "$1"
        echo "       含まれてはいけない部分文字列: $3" >&2
    fi
}

# 期待件数が 0 のとき 0 == 0 で通る比較を失敗にする。件数を突き合わせる assert はこれを使う
assert_count_eq() {  # $1=ラベル, $2=期待件数（0 は不可）, $3=実際の件数
    if [[ ! "$2" =~ ^[0-9]+$ || "$2" -eq 0 ]]; then
        fail "$1（期待件数が 0 または数値でない: ${2:-空}。0 == 0 で通る空振りを避けるため失敗扱い）"
        return
    fi
    assert_eq "$1" "$2" "$3"
}

# 0 件を数えた状態で件数比較が通る空振りを防ぐ。件数を使う assert の前に必ず通す
assert_positive() {  # $1=ラベル, $2=件数
    if [[ "$2" =~ ^[0-9]+$ && "$2" -gt 0 ]]; then
        pass "$1"
    else
        fail "$1（件数が 0 または数値でない: ${2:-空}）"
    fi
}

git_init() {
    mkdir -p "$1"
    git -C "$1" init -q
    git -C "$1" config user.email test@example.com
    git -C "$1" config user.name test-setup-codex
    git -C "$1" config commit.gpgsign false
}

# symlink 自身の inode。「触っていない」ことを、リンクの作り直し（rm → ln -s）の有無で見る。
# readlink の文字列比較では、同じ先へ張り直されても区別できない
inode() { perl -e 'print((lstat $ARGV[0])[1])' "$1"; }

new_home() {  # $1=名前 → sandbox HOME のパスを返す
    local h="$WORK/home-$1"
    rm -rf "$h"
    mkdir -p "$h"
    echo "$h"
}

# setup.sh を sandbox HOME で実行する。出力は $WORK/out.log、終了コードは $WORK/rc に残す
# （$(...) のサブシェルから親へ値を渡す経路が無いため。test-guardrails.sh の RC_FILE と同じ理由）
run_setup() {  # $1=HOME, $2...=setup.sh の引数
    local h="$1"
    shift
    HOME="$h" bash "$SETUP" "$@" >"$WORK/out.log" 2>&1
    echo $? >"$WORK/rc"
}
last_rc() { cat "$WORK/rc"; }
last_out() { cat "$WORK/out.log"; }

# --- 独立した件数 ---------------------------------------------------------
# repo の skill 数（_ プレフィックスは雛形扱いで除く）。setup.sh / verify の数え方とは別に、
# 配置元の実ディレクトリを直接数える
count_repo_skills() {
    local n=0 d b
    for d in "$REPO_SHARED"/skills/*/; do
        [[ -d "$d" ]] || continue
        b="$(basename "$d")"
        [[ "$b" == _* ]] && continue
        n=$((n + 1))
    done
    echo "$n"
}

# repo の agent 数（README.md を除く .md）。find の起点は実ディレクトリでなければならない
# （symlink を起点にすると find は降りない）。shared/agents は実体
count_repo_agents() {
    [[ -d "$REPO_SHARED/agents" ]] || { echo 0; return; }
    find "$REPO_SHARED/agents" -name '*.md' -type f ! -name README.md | wc -l | tr -d ' '
}

count_repo_scripts() {
    local n=0 f
    for f in "$REPO_SHARED"/scripts/*.sh "$REPO_SHARED"/scripts/*.py; do
        [[ -f "$f" ]] && n=$((n + 1))
    done
    echo "$n"
}

# frontmatter（先頭の --- から次の ---）の中に disable-model-invocation: true があるか。
# 本文のコードブロックに同じ行があっても数えない（verify の check 5 も frontmatter だけを見る）
frontmatter_has_disable() {  # $1=SKILL.md
    awk '
        NR == 1 { if ($0 != "---") exit 1; next }
        /^---$/ { exit }
        /^disable-model-invocation:[[:space:]]*true/ { found = 1 }
        END { exit found ? 0 : 1 }
    ' "$1"
}

# verify の check 5 が「skillOverrides 由来で listing から外れた skill」として数える件数を、
# settings.json と SKILL.md から独立に数える。verify は frontmatter の disable を先に数えるので、
# 両方に当たる skill は skillOverrides 側には数えない
count_expected_overrides() {
    local settings="$REPO_ROOT/claude/settings.json" key f n=0
    [[ -f "$settings" ]] || { echo 0; return; }
    while IFS= read -r key; do
        [[ -n "$key" ]] || continue
        [[ "$key" == _* ]] && continue
        f="$REPO_SHARED/skills/$key/SKILL.md"
        [[ -f "$f" ]] || continue
        frontmatter_has_disable "$f" && continue
        n=$((n + 1))
    done < <(jq -r '(.skillOverrides // {}) | to_entries[]
        | select(.value == "name-only" or .value == "user-invocable-only" or .value == "off")
        | .key' "$settings")
    echo "$n"
}

EXPECTED_SKILLS="$(count_repo_skills)"
EXPECTED_AGENTS="$(count_repo_agents)"
EXPECTED_SCRIPTS="$(count_repo_scripts)"

echo "== 前提: repo の件数（独立に数えた値）=="
assert_positive "shared/skills に skill がある" "$EXPECTED_SKILLS"
assert_positive "shared/agents に agent がある" "$EXPECTED_AGENTS"
assert_positive "shared/scripts に script がある" "$EXPECTED_SCRIPTS"

# ===========================================================================
# C-1: install / migrate が ~/.claude/{skills,agents} を shared/ へ張る
# ===========================================================================
echo "== C-1: Claude 側の install / migrate のリンク先 =="

H1="$(new_home t1)"
run_setup "$H1" install
assert_eq "install は成功する" "0" "$(last_rc)"

linked=0
for d in "$REPO_SHARED"/skills/*/; do
    [[ -d "$d" ]] || continue
    b="$(basename "$d")"
    [[ "$b" == _* ]] && continue
    [[ "$(readlink "$H1/.claude/skills/$b" 2>/dev/null)" == "$REPO_SHARED/skills/$b/" ]] && linked=$((linked + 1))
done
assert_count_eq "~/.claude/skills の全 skill が shared/skills/<name>/ を指す" "$EXPECTED_SKILLS" "$linked"
assert_eq "_template は install されない" "no" "$([[ -e "$H1/.claude/skills/_template" || -L "$H1/.claude/skills/_template" ]] && echo yes || echo no)"

agent_linked=0
while IFS= read -r -d '' md; do
    [[ "$(readlink "$H1/.claude/agents/$(basename "$md")" 2>/dev/null)" == "$md" ]] && agent_linked=$((agent_linked + 1))
done < <(find "$REPO_SHARED/agents" -name '*.md' -type f ! -name README.md -print0 2>/dev/null)
assert_count_eq "~/.claude/agents の全 agent が shared/agents 配下を指す" "$EXPECTED_AGENTS" "$agent_linked"

# 2 回目の install は正しいリンクを作り直さない（symlink が無い窓を開けない。併走セッションの skill ロードが失敗しうる）
ino_before="$(inode "$H1/.claude/skills/ask")"
agent_before="$(inode "$H1/.claude/agents/test-auditor.md")"
run_setup "$H1" install
assert_eq "2 回目の install も成功する" "0" "$(last_rc)"
assert_positive "inode を取れている（skills/ask）" "${ino_before:-0}"
assert_eq "2 回目の install は skills/ask のリンクを作り直さない" "$ino_before" "$(inode "$H1/.claude/skills/ask")"
assert_eq "2 回目の install は agents/test-auditor.md のリンクを作り直さない" "$agent_before" "$(inode "$H1/.claude/agents/test-auditor.md")"

# migrate: 旧 claude/ を指すリンクを shared/ に張り替える（skills だけでなく agents も）
H2="$(new_home t2)"
mkdir -p "$H2/.claude/skills" "$H2/.claude/agents"
AGENT_SRC="$(find "$REPO_SHARED/agents" -name test-auditor.md -type f 2>/dev/null | head -1)"
if [[ -z "$AGENT_SRC" ]]; then
    fail "shared/agents に test-auditor.md がある（migrate のケースを組み立てられない）"
else
    AGENT_REL="${AGENT_SRC#"$REPO_SHARED/agents/"}"
    ln -s "$REPO_ROOT/claude/skills/ask/" "$H2/.claude/skills/ask"
    ln -s "$REPO_ROOT/claude/agents/$AGENT_REL" "$H2/.claude/agents/test-auditor.md"
    run_setup "$H2" migrate
    assert_eq "migrate は成功する" "0" "$(last_rc)"
    assert_eq "migrate は旧 claude/skills/ask/ を shared/skills/ask/ に張り替える" \
        "$REPO_SHARED/skills/ask/" "$(readlink "$H2/.claude/skills/ask" 2>/dev/null)"
    assert_eq "migrate は旧 claude/agents/ のリンクを shared/agents/ に張り替える" \
        "$AGENT_SRC" "$(readlink "$H2/.claude/agents/test-auditor.md" 2>/dev/null)"
fi

# 衝突: Claude 側は従来どおり実ディレクトリを退避し、リンク先を問わず symlink を張り替える。
# Codex 側の skip と取り違えると、Claude 側の既存ユーザーの skill が黙って残る/消える
H3="$(new_home t3)"
mkdir -p "$H3/.claude/skills/ask"
echo "user-owned" >"$H3/.claude/skills/ask/SKILL.md"
ln -s "$WORK/unrelated-target" "$H3/.claude/skills/grill"
run_setup "$H3" install
assert_eq "衝突があっても install は成功する" "0" "$(last_rc)"
backup_n="$(find "$H3/.claude/skills" -maxdepth 1 -name 'ask.backup.*' | wc -l | tr -d ' ')"
assert_eq "実ディレクトリ ask は ask.backup.* へ退避される" "1" "$backup_n"
assert_eq "退避した ask の中身は変わらない" "user-owned" \
    "$(cat "$H3"/.claude/skills/ask.backup.*/SKILL.md 2>/dev/null)"
assert_eq "退避後の ask は shared/skills/ask/ を指すリンクになる" \
    "$REPO_SHARED/skills/ask/" "$(readlink "$H3/.claude/skills/ask" 2>/dev/null)"
assert_eq "無関係な先を指す symlink（grill）は Claude 側では張り替える" \
    "$REPO_SHARED/skills/grill/" "$(readlink "$H3/.claude/skills/grill" 2>/dev/null)"

# ===========================================================================
# C-3: scripts の実体コピーと、前回 sha の判定（前回 sha の内容と比べてローカル改変を判定する）
# ===========================================================================
echo "== C-3: scripts の実体コピー =="

copied=0
exec_ok=0
for f in "$REPO_SHARED"/scripts/*.sh "$REPO_SHARED"/scripts/*.py; do
    [[ -f "$f" ]] || continue
    t="$H1/.claude/scripts/$(basename "$f")"
    cmp -s "$f" "$t" && copied=$((copied + 1))
    [[ -x "$t" ]] && exec_ok=$((exec_ok + 1))
done
assert_count_eq "shared/scripts の全件が ~/.claude/scripts に内容一致でコピーされる" "$EXPECTED_SCRIPTS" "$copied"
assert_count_eq "コピーされた scripts は実行可能" "$EXPECTED_SCRIPTS" "$exec_ok"
assert_eq ".installed-from の 1 列目は install 元のチェックアウト" "$REPO_ROOT" \
    "$(cut -f1 "$H1/.claude/scripts/.installed-from" 2>/dev/null)"

# 前回 sha の判定用の最小 repo を作る。本物の setup.sh を複製し、shared/scripts だけを持つ
# $1=dir, $2=hook の中身
f13_commit() {
    local dir="$1" body="$2"
    mkdir -p "$dir/shared/scripts"
    printf '%s\n' "$body" >"$dir/shared/scripts/hook-a.sh"
    git -C "$dir" add -A >/dev/null 2>&1
    git -C "$dir" commit -q -m "f13 $body" >/dev/null 2>&1
    git -C "$dir" rev-parse --short HEAD
}

# 結果はグローバルの F13_REPO / F13_SHA_NEW / F13_SHA_NEW2 に入れる。
# $(f13_setup …) で呼ぶとサブシェルになり、代入が親に戻らず sha が空のまま空振りする
f13_setup() {  # $1=名前
    local dir="$WORK/f13-$1"
    F13_REPO="$dir"
    git_init "$dir"
    cp "$SETUP" "$dir/setup.sh"
    mkdir -p "$dir/shared/skills/demo" "$dir/shared/agents" "$dir/claude"
    printf '%s\n' '---' 'name: demo' 'description: demo' '---' >"$dir/shared/skills/demo/SKILL.md"
    printf '%s\n' '{}' >"$dir/claude/settings.json"
    : >"$dir/shared/global-rules.md"
    mkdir -p "$dir/shared/scripts"
    cp "$REPO_ROOT/shared/scripts/heavy-watch.py" "$dir/shared/scripts/"  # install が plist の中身を聞く
    F13_SHA_NEW="$(f13_commit "$dir" 'echo v2')"
    F13_SHA_NEW2="$(f13_commit "$dir" 'echo v3')"
}

f13_home() {  # $1=名前, $2=repo, $3=.installed-from の sha, $4=インストール済みの hook の中身
    local h
    h="$(new_home "f13-$1")"
    mkdir -p "$h/.claude/scripts"
    printf '%s\n' "$4" >"$h/.claude/scripts/hook-a.sh"
    chmod +x "$h/.claude/scripts/hook-a.sh"
    printf '%s\t%s\t%s\n' "$2" main "$3" >"$h/.claude/scripts/.installed-from"
    echo "$h"
}

f13_backups() { find "$1/.claude/scripts" -maxdepth 1 -name 'hook-a.sh.backup.*' | wc -l | tr -d ' '; }

f13_setup base
assert_positive "前回 sha の判定用の fixture repo に 2 つの commit がある（sha が空でない）" "$([[ -n "$F13_SHA_NEW" && -n "$F13_SHA_NEW2" ]] && echo 1 || echo 0)"
SETUP_BACKUP="$SETUP"
SETUP="$F13_REPO/setup.sh"

# (ii) インストール済みが前回 sha の内容から改変されている → 退避する。
#      前回 sha の中のパスを誤ると「ファイルが無い = 初回」と誤判定し、改変を黙って上書きする
H="$(f13_home new "$F13_REPO" "$F13_SHA_NEW" 'echo local-edit')"
run_setup "$H" install
assert_eq "前回 sha の判定(ii) 改変あり: install は成功する" "0" "$(last_rc)"
assert_eq "前回 sha の判定(ii) 改変あり: ローカル改変を退避する" "1" "$(f13_backups "$H")"

# (iii) 前回 sha の内容とインストール済みが一致（repo が更新されただけ）→ 退避しない。
#       常時点灯する警告は無視されるようになるので、標準運用（編集 → install）で退避を積まない
H="$(f13_home clean "$F13_REPO" "$F13_SHA_NEW" 'echo v2')"
run_setup "$H" install
assert_eq "前回 sha の判定(iii) 改変なし: install は成功する" "0" "$(last_rc)"
assert_eq "前回 sha の判定(iii) 改変なし: 退避を作らない" "0" "$(f13_backups "$H")"
assert_eq "前回 sha の判定(iii) 改変なし: 新しい内容に置き換わる" "echo v3" "$(cat "$H/.claude/scripts/hook-a.sh" 2>/dev/null)"

# 前回 sha の判定の fixture repo には shared/worker-rules が無い。無い repo からの install は
# worker-rules の段を飛ばして成功し、空のディレクトリも作らない
assert_eq "WR-0 shared/worker-rules の無い repo からの install は ~/.claude/worker-rules を作らない" "no" \
    "$([[ -e "$H/.claude/worker-rules" ]] && echo yes || echo no)"

SETUP="$SETUP_BACKUP"

# ===========================================================================
# C-WR: worker の禁止事項（shared/worker-rules/*.md）の実体コピー
# worker-spec.py は --rules-dir を省くと自分の位置の ../worker-rules を読む。
# ~/.claude/scripts/ の隣に置かれないと、既定の spec が rc=4 で止まる
# ===========================================================================
echo "== C-WR: worker-rules の実体コピー =="

EXPECTED_RULES="$(find "$REPO_SHARED/worker-rules" -maxdepth 1 -name '*.md' -type f 2>/dev/null | wc -l | tr -d ' ')"
assert_positive "WR-1 shared/worker-rules に md がある" "$EXPECTED_RULES"

wr_copied=0
wr_exec=0
for f in "$REPO_SHARED"/worker-rules/*.md; do
    [[ -f "$f" ]] || continue
    t="$H1/.claude/worker-rules/$(basename "$f")"
    [[ -f "$t" && ! -L "$t" ]] && cmp -s "$f" "$t" && wr_copied=$((wr_copied + 1))
    [[ -x "$t" ]] && wr_exec=$((wr_exec + 1))
done
assert_count_eq "WR-1 shared/worker-rules の全件が ~/.claude/worker-rules に実体で内容一致" "$EXPECTED_RULES" "$wr_copied"
assert_eq "WR-1 禁止事項の md に実行ビットを付けない" "0" "$wr_exec"
assert_eq "WR-1 worker-rules の .installed-from の 1 列目は install 元" "$REPO_ROOT" \
    "$(cut -f1 "$H1/.claude/worker-rules/.installed-from" 2>/dev/null)"
assert_eq "WR-1 worker-rules の .installed-from の 3 列目は install 元の HEAD" \
    "$(git -C "$REPO_ROOT" rev-parse --short HEAD)" \
    "$(cut -f3 "$H1/.claude/worker-rules/.installed-from" 2>/dev/null)"

# 前回 sha の判定用の最小 repo。f13 と同じく本物の setup.sh を複製し、worker-rules を 2 版持つ
wr_commit() {  # $1=dir, $2=common.md の項目
    local dir="$1"
    printf -- '- %s\n' "$2" >"$dir/shared/worker-rules/common.md"
    printf -- '- zzz %s\n' "$2" >"$dir/shared/worker-rules/zzz.md"
    git -C "$dir" add -A >/dev/null 2>&1
    git -C "$dir" commit -q -m "wr $2" >/dev/null 2>&1
    git -C "$dir" rev-parse --short HEAD
}

# 結果はグローバルの WR_REPO / WR_SHA_V1 / WR_SHA_V2 に入れる（$(…) で呼ぶと代入が親に戻らない）
wr_setup() {
    local dir="$WORK/wr-repo"
    WR_REPO="$dir"
    git_init "$dir"
    cp "$SETUP_BACKUP" "$dir/setup.sh"
    mkdir -p "$dir/shared/skills/demo" "$dir/shared/agents" "$dir/shared/scripts" "$dir/shared/worker-rules" "$dir/claude"
    printf '%s\n' '---' 'name: demo' 'description: demo' '---' >"$dir/shared/skills/demo/SKILL.md"
    printf '%s\n' '{}' >"$dir/claude/settings.json"
    printf '%s\n' 'echo a' >"$dir/shared/scripts/hook-a.sh"
    : >"$dir/shared/global-rules.md"
    : >"$dir/shared/worker-rules/demo.md"
    cp "$REPO_ROOT/shared/scripts/heavy-watch.py" "$dir/shared/scripts/"  # install が plist の中身を聞く
    WR_SHA_V1="$(wr_commit "$dir" v1)"
    WR_SHA_V2="$(wr_commit "$dir" v2)"
}

wr_home() {  # $1=名前, $2=.installed-from の sha（空なら記録なし）, $3=インストール済みの common.md の中身（空なら置かない）
    local h
    h="$(new_home "wr-$1")"
    mkdir -p "$h/.claude/worker-rules"
    [[ -n "$3" ]] && printf -- '%s\n' "$3" >"$h/.claude/worker-rules/common.md"
    [[ -n "$2" ]] && printf '%s\t%s\t%s\n' "$WR_REPO" main "$2" >"$h/.claude/worker-rules/.installed-from"
    echo "$h"
}

wr_backups() { find "$1/.claude/worker-rules" -maxdepth 1 -name '*.backup.*' | wc -l | tr -d ' '; }
wr_common() { cat "$1/.claude/worker-rules/common.md" 2>/dev/null; }

wr_setup
assert_positive "WR-2 fixture repo に 2 つの commit がある（sha が空でない）" "$([[ -n "$WR_SHA_V1" && -n "$WR_SHA_V2" && "$WR_SHA_V1" != "$WR_SHA_V2" ]] && echo 1 || echo 0)"
SETUP="$WR_REPO/setup.sh"

# (a) 前回 sha の内容から手で変えたもの → 退避してから置き換える
H="$(wr_home edited "$WR_SHA_V1" '- local-edit')"
run_setup "$H" install
assert_eq "WR-2(a) 改変あり: install は成功する" "0" "$(last_rc)"
assert_eq "WR-2(a) 改変あり: ローカル改変を退避する" "1" "$(wr_backups "$H")"
assert_eq "WR-2(a) 改変あり: 退避した中身は改変のまま" "- local-edit" "$(cat "$H"/.claude/worker-rules/common.md.backup.* 2>/dev/null)"
assert_eq "WR-2(a) 改変あり: 新しい版に置き換わる" "- v2" "$(wr_common "$H")"
assert_eq "WR-2(a) .installed-from が今の HEAD に更新される" "$WR_SHA_V2" "$(cut -f3 "$H/.claude/worker-rules/.installed-from" 2>/dev/null)"

# (b) 前回 sha の内容のまま（repo が更新されただけ）→ 退避しない
H="$(wr_home clean "$WR_SHA_V1" '- v1')"
run_setup "$H" install
assert_eq "WR-2(b) 改変なし: install は成功する" "0" "$(last_rc)"
assert_eq "WR-2(b) 改変なし: 退避を作らない" "0" "$(wr_backups "$H")"
assert_eq "WR-2(b) 改変なし: 新しい版に置き換わる" "- v2" "$(wr_common "$H")"

# (c) 途中で止まった install: 記録は前回の sha のまま残し、やり直しで退避を積まない。
#     記録を先に書くと、止まった回の後に「新しい sha の中身と違う」と、まだコピーしていない
#     ファイルを改変と誤って退避する。demo.md の置き換えを失敗させ、common.md だけが済み、
#     zzz.md は前回の版のまま（無改変・未コピー）の状態を作る
H="$(wr_home resumed "$WR_SHA_V1" '- v1')"
: >"$H/.claude/worker-rules/demo.md"
printf -- '- zzz v1\n' >"$H/.claude/worker-rules/zzz.md"
mkdir -p "$H/.claude/worker-rules/demo.md.new/blocker"
run_setup "$H" install
assert_eq "WR-2(c) 途中で失敗: install は失敗で終わる" "1" "$(last_rc)"
assert_contains "WR-2(c) 途中で失敗: 失敗した段に Worker rules を挙げる" "$(last_out)" "  - Worker rules"
assert_eq "WR-2(c) 途中で失敗: 記録は前回の sha のまま" "$WR_SHA_V1" "$(cut -f3 "$H/.claude/worker-rules/.installed-from" 2>/dev/null)"
assert_eq "WR-2(c) 途中で失敗: 先のファイルは置き換わっている" "- v2" "$(wr_common "$H")"
assert_eq "WR-2(c) 途中で失敗: 後のファイルは前回の版のまま" "- zzz v1" "$(cat "$H/.claude/worker-rules/zzz.md")"
rm -rf "$H/.claude/worker-rules/demo.md.new"
run_setup "$H" install
assert_eq "WR-2(c) やり直し: install は成功する" "0" "$(last_rc)"
assert_eq "WR-2(c) やり直し: 無改変で未コピーだったファイルを退避しない" "0" "$(wr_backups "$H")"
assert_eq "WR-2(c) やり直し: 後のファイルも新しい版になる" "- zzz v2" "$(cat "$H/.claude/worker-rules/zzz.md")"
assert_eq "WR-2(c) やり直し: 記録が今の HEAD になる" "$WR_SHA_V2" "$(cut -f3 "$H/.claude/worker-rules/.installed-from" 2>/dev/null)"

# (d) 記録なし（初回）→ 中身が違っても退避しない（守るべき改変は定義上無い）
H="$(wr_home first "" '- someone')"
run_setup "$H" install
assert_eq "WR-2(d) 初回: 退避を作らない" "0" "$(wr_backups "$H")"
assert_eq "WR-2(d) 初回: repo の版になる" "- v2" "$(wr_common "$H")"

# (e) scripts の記録とは別に持つ。scripts の記録の sha を worker-rules の判定に使わない
H="$(wr_home separate "" '- local-edit')"
mkdir -p "$H/.claude/scripts"
printf '%s\t%s\t%s\n' "$WR_REPO" main "$WR_SHA_V1" >"$H/.claude/scripts/.installed-from"
run_setup "$H" install
assert_eq "WR-2(e) scripts の記録だけがある: worker-rules は初回として退避しない" "0" "$(wr_backups "$H")"

# (f) 置き場所がディレクトリ・symlink
H="$(wr_home dir "" "")"
mkdir -p "$H/.claude/worker-rules/common.md"
echo keep >"$H/.claude/worker-rules/common.md/inner"
run_setup "$H" install
assert_eq "WR-2(f) ディレクトリ: install は成功する" "0" "$(last_rc)"
assert_eq "WR-2(f) ディレクトリ: 中身ごと退避する" "keep" "$(cat "$H"/.claude/worker-rules/common.md.backup.*/inner 2>/dev/null)"
assert_eq "WR-2(f) ディレクトリ: 実体のファイルを置く" "- v2" "$([[ -f "$H/.claude/worker-rules/common.md" ]] && wr_common "$H")"

H="$(wr_home link "" "")"
echo "elsewhere" >"$WORK/wr-link-target.md"
ln -s "$WORK/wr-link-target.md" "$H/.claude/worker-rules/common.md"
run_setup "$H" install
assert_eq "WR-2(f) symlink: 実体のファイルに置き換える" "yes" "$([[ -f "$H/.claude/worker-rules/common.md" && ! -L "$H/.claude/worker-rules/common.md" ]] && echo yes || echo no)"
assert_eq "WR-2(f) symlink: リンク先には書き込まない" "elsewhere" "$(cat "$WORK/wr-link-target.md")"

# (g) repo に無い md（orphan）は退避する。残すと、消した repo の禁止事項を worker-spec が読めないまま
#     「置いてある」ように見える。md 以外は触らない
H="$(wr_home orphan "" "")"
echo "- old" >"$H/.claude/worker-rules/removed-repo.md"
echo "memo" >"$H/.claude/worker-rules/notes.txt"
run_setup "$H" install
assert_eq "WR-2(g) orphan: install は成功する" "0" "$(last_rc)"
assert_eq "WR-2(g) orphan: 置き場所から外す" "no" "$([[ -e "$H/.claude/worker-rules/removed-repo.md" ]] && echo yes || echo no)"
assert_eq "WR-2(g) orphan: 中身を退避先に残す" "- old" "$(cat "$H"/.claude/worker-rules/.orphan-backup.*/removed-repo.md 2>/dev/null)"
assert_contains "WR-2(g) orphan: 警告を出す" "$(last_out)" "removed-repo.md"
assert_eq "WR-2(g) md 以外は触らない" "memo" "$(cat "$H/.claude/worker-rules/notes.txt" 2>/dev/null)"

# (h) uninstall: repo と同じ md だけを消し、手で変えたものは残して警告する
H="$(wr_home uninst "" "")"
run_setup "$H" install
echo "- hand" >>"$H/.claude/worker-rules/demo.md"
run_setup "$H" uninstall
assert_eq "WR-3 uninstall は成功する" "0" "$(last_rc)"
assert_eq "WR-3 uninstall は repo と同じ md を消す" "no" "$([[ -e "$H/.claude/worker-rules/common.md" ]] && echo yes || echo no)"
assert_eq "WR-3 uninstall は手で変えた md を残す" "- hand" "$(tail -n 1 "$H/.claude/worker-rules/demo.md" 2>/dev/null)"
assert_contains "WR-3 uninstall は残した md を警告する" "$(last_out)" "demo.md"
assert_eq "WR-3 uninstall は worker-rules の .installed-from を消す" "no" "$([[ -e "$H/.claude/worker-rules/.installed-from" ]] && echo yes || echo no)"

SETUP="$SETUP_BACKUP"

# ===========================================================================
# C-4: verify-skills.sh は repo ルートを正しく導出する
# ===========================================================================
echo "== C-4: verify-skills.sh のパス導出 =="

EXPECTED_OVERRIDES="$(count_expected_overrides)"
assert_positive "settings.json の skillOverrides に repo skill の隠し指定がある（check 5 の観測点）" "$EXPECTED_OVERRIDES"

for entry in shared/scripts/verify-skills.sh; do
    out="$(HOME="$H1" bash "$REPO_ROOT/$entry" 2>&1)"
    rc=$?
    assert_eq "verify（${entry}）は fail なしで終わる" "0" "$rc"
    # skill の glob が空だと check 1 が expected=0=installed で pass する。数が実数と一致することを見る
    assert_contains "verify（${entry}）が数えた skill 数が実数と一致する" "$out" "(${EXPECTED_SKILLS} skills verified)"
    # check 5 は settings.json の読み込み失敗を握りつぶして overrides を空にする。
    # パスを誤ると件数が 0 に落ちるだけで気づけないので、件数そのものを見る
    assert_contains "verify（${entry}）の check 5 が settings.json の skillOverrides を読めている" \
        "$out" "skillOverrides ${EXPECTED_OVERRIDES} 件"
    # check 6 は成功時に何も出さず、スキップ時だけ warn を出す。verify が起動できていない
    # （出力が空）場合にも「スキップされていない」が通ってしまうので、最後まで走ったことを条件にする
    if [[ "$out" == *"skills verified)"* ]]; then
        assert_not_contains "verify（${entry}）の check 6 が settings.json 不在でスキップされていない" \
            "$out" "check 6 (hook の実体) をスキップしました"
    else
        fail "verify（${entry}）が最後まで走っていない（check 6 の判定を飛ばした）"
    fi
done

# install 元の worktree が削除された状態。verify はここで警告を出して続行する契約。
# bash 3.2 は `$from_dir（` のように変数名の直後に全角文字が続くと変数名の一部と読み、
# set -u 下で unbound variable になって verify 全体が異常終了していた（警告も後続の check も出ない）
H_GONE="$(new_home verify-gone)"
run_setup "$H_GONE" install
printf '%s\t%s\t%s\n' "$WORK/removed-checkout" main abc1234 >"$H_GONE/.claude/scripts/.installed-from"
out="$(HOME="$H_GONE" /bin/bash "$REPO_SHARED/scripts/verify-skills.sh" 2>&1)"
assert_contains "install 元が削除されていれば警告する" "$out" "指すチェックアウトがありません"
assert_contains "install 元の警告の後も verify が最後まで走る（後続の check が飛ばない）" "$out" "skills verified)"

# verify の check 4 の worker-rules。ずれは warn 止まりで fail にしない（install 待ちの状態のため）
out="$(HOME="$H1" bash "$REPO_SHARED/scripts/verify-skills.sh" 2>&1)"
assert_contains "WR-5 install 直後の verify は worker-rules を同期済みとする" "$out" "All worker rules are in sync with repo"
WR_ONE="$(basename "$(ls "$REPO_SHARED"/worker-rules/*.md | head -1)")"
printf '%s\n' '- edited' >>"$H1/.claude/worker-rules/$WR_ONE"
echo "- old" >"$H1/.claude/worker-rules/wr-gone.md"
WR_TWO="$(basename "$(ls "$REPO_SHARED"/worker-rules/*.md | tail -1)")"
mv "$H1/.claude/worker-rules/$WR_TWO" "$WORK/wr-two.keep"
out="$(HOME="$H1" bash "$REPO_SHARED/scripts/verify-skills.sh" 2>&1)"
rc=$?
assert_contains "WR-5 手で変えた md を差分ありと示す" "$out" "stale: worker-rules/$WR_ONE (repo と差分あり)"
assert_contains "WR-5 インストール先にだけある md を orphan と示す" "$out" "stale: worker-rules/wr-gone.md (repo に存在しない orphan)"
assert_contains "WR-5 無い md を未インストールと示す" "$out" "stale: worker-rules/$WR_TWO (未インストール)"
assert_contains "WR-5 件数を数えて warn にする" "$out" "3 worker rules out of sync"
assert_eq "WR-5 worker-rules のずれでは verify は fail にならない" "0" "$rc"
cp "$REPO_SHARED/worker-rules/$WR_ONE" "$H1/.claude/worker-rules/$WR_ONE"
rm "$H1/.claude/worker-rules/wr-gone.md"
mv "$WORK/wr-two.keep" "$H1/.claude/worker-rules/$WR_TWO"

# ===========================================================================
# status / uninstall: 定数の付け替え漏れは「0 件を処理して成功」になる
# ===========================================================================
echo "== status / uninstall =="

run_setup "$H1" status
assert_eq "status は成功する" "0" "$(last_rc)"
linked_lines="$(last_out | grep -c 'リンク済み' || true)"
# settings.json 1 行 + nvim 1 行 + skills + agents
assert_count_eq "status が全リンクを「リンク済み」と表示する" "$((EXPECTED_SKILLS + EXPECTED_AGENTS + 2))" "$linked_lines"
# 件数だけだと、別の行が増えても通る
# 見出しと括弧の間に色のエスケープが入るので、2 つに分けて見る
assert_contains "T-N6 status に [Neovim] 節がある" "$(last_out)" "[Neovim]"
assert_contains "T-N6 [Neovim] 節は \$HOME/.config/nvim を示す" "$(last_out | grep -F '[Neovim]')" "($H1/.config/nvim)"
assert_contains "T-N6 status が nvim をリンク済みと示す" "$(last_out)" "nvim (リンク済み)"
assert_not_contains "T-N9 ~/.codex が無い HOME の status に Codex の nvim の行は出ない" "$(last_out)" "nvim: [Neovim] 節の共通のリンクを使う"
# [Worker rules] 節: repo の md ごとに 1 行で、install 直後は全件「コピー済み」
wr_status="$(last_out | awk '/\[Worker rules\]/{f=1;next} f&&/^$/{exit} f')"
assert_contains "WR-4 status に [Worker rules] 節がある" "$(last_out)" "[Worker rules]"
assert_count_eq "WR-4 [Worker rules] 節が全件をコピー済みと示す" "$EXPECTED_RULES" "$(printf '%s\n' "$wr_status" | grep -c 'コピー済み' || true)"

# install が何も置いていないと「0 件残る」が空振りで通る。撤去前に置かれていた件数を先に見る
pre_skills="$(find "$H1/.claude/skills" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
pre_agents="$(find "$H1/.claude/agents" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
assert_count_eq "uninstall の前に install 済みの skills がある" "$EXPECTED_SKILLS" "$pre_skills"
assert_count_eq "uninstall の前に install 済みの agents がある" "$EXPECTED_AGENTS" "$pre_agents"

run_setup "$H1" uninstall
assert_eq "uninstall は成功する" "0" "$(last_rc)"
left_skills="$(find "$H1/.claude/skills" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
left_agents="$(find "$H1/.claude/agents" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
left_scripts="$(find "$H1/.claude/scripts" -mindepth 1 -maxdepth 1 -name '*.sh' 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "uninstall は install した skills を全件撤去する" "0" "$left_skills"
assert_eq "uninstall は install した agents を全件撤去する" "0" "$left_agents"
assert_eq "uninstall は install した scripts を全件撤去する" "0" "$left_scripts"
left_rules="$(find "$H1/.claude/worker-rules" -mindepth 1 -maxdepth 1 -name '*.md' 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "WR-3 uninstall は install した worker-rules を全件撤去する" "0" "$left_rules"
assert_eq "uninstall は settings.json のリンクを撤去する" "no" \
    "$([[ -e "$H1/.claude/settings.json" || -L "$H1/.claude/settings.json" ]] && echo yes || echo no)"

# ===========================================================================
# C-7: gen-agents.py（agents の .md → Codex の custom agent の TOML）
# ===========================================================================
echo "== C-7: gen-agents.py =="

GEN="$REPO_ROOT/codex/gen-agents.py"
# 生成器は setup.sh と同じ python3（macOS の 3.9）で走らせる。3.9 には tomllib が無いので、
# 生成物の TOML としての正しさは別の経路で見る（下の 2 つのオラクル）
PY313="$(command -v python3.13 || true)"

# オラクル 1: TOML の basic string の文法そのものを正規表現で見る。生成器の json.dumps には頼らない。
# 制御文字（U+0000-0008, 000A-001F, 007F）の生の混入と、不正なエスケープを弾く
toml_grammar_bad_lines() {  # $1=TOML を置いたディレクトリ → 不正な行の数
    python3 - "$1" <<'PY'
import glob, os, re, sys
ok = re.compile(
    r'^(name|description|sandbox_mode|developer_instructions) = "('
    r'[^"\\\x00-\x08\x0a-\x1f\x7f]|\\(?:["\\bfnrt]|u[0-9A-Fa-f]{4}|U[0-9A-Fa-f]{8}))*"$'
)
bad = 0
for f in sorted(glob.glob(os.path.join(sys.argv[1], "*.toml"))):
    with open(f, encoding="utf-8") as fp:
        for line in fp.read().split("\n"):
            if line and not line.startswith("#") and not ok.match(line):
                bad += 1
print(bad)
PY
}

# オラクル 2: tomllib（3.11 以降）で実際に読み、本文が 1 文字も欠けずに往復することを見る。
# 本文は md から独立に取り出す。DEL・引用符・バックスラッシュのエスケープを取り違えると、
# 文法は通っても読み戻した本文が元と違う
toml_roundtrip() {  # $1=TOML のディレクトリ, $2=md のディレクトリ → "ok <件数>" か "NG ..."
    "$PY313" - "$1" "$2" <<'PY'
import os, sys, tomllib
out_dir, src_dir = sys.argv[1], sys.argv[2]
n = 0
for dirpath, _d, files in os.walk(src_dir):
    for fname in sorted(files):
        if not fname.endswith(".md") or fname == "README.md":
            continue
        stem = fname[:-3]
        with open(os.path.join(dirpath, fname), encoding="utf-8") as fp:
            lines = fp.read().split("\n")
        end = lines.index("---", 1)
        body = "\n".join(lines[end + 1:]).strip("\n")
        with open(os.path.join(out_dir, stem + ".toml"), "rb") as fp:
            d = tomllib.load(fp)
        if d["name"] != stem or not d["developer_instructions"].endswith(body):
            print("NG %s: 本文が往復しない" % stem)
            sys.exit(0)
        n += 1
print("ok %d" % n)
PY
}

mkdir -p "$WORK/gen-main/src/01-x" "$WORK/gen-main/src/02-y"
G="$WORK/gen-main"

cat >"$G/src/01-x/fx-reader.md" <<'EOF'
---
name: fx-reader
description: Reads things: carefully
tools: Read, Glob, Grep, Bash
skills:
  - fx-skill
  - fx-second
---

# Reader

Line one.

Line two.
EOF

cat >"$G/src/01-x/fx-writer.md" <<'EOF'
---
name: fx-writer
description: Writes things
tools: Read, Write, Edit, Bash
model: opus
---
Body.
EOF

cat >"$G/src/02-y/fx-escape.md" <<'EOF'
---
name: fx-escape
description: >
  Folded one
  and two.

  Second paragraph.
tools: Read
---
He said "hi" \ and ''' and @DEL@: x@TAB@tab 日本語
EOF
perl -i -pe 's/\@DEL\@/\x7f/g; s/\@TAB\@/\t/g' "$G/src/02-y/fx-escape.md"

# tools が無い agent は Claude Code では全ツールを継承する。read-only にしない（書けなくなる）
cat >"$G/src/02-y/fx-notools.md" <<'EOF'
---
name: fx-notools
description: No tools key
---
Inherit.
EOF

# tools をリスト形式で書いた場合。書き込み系があれば read-only にしない
cat >"$G/src/02-y/fx-listwrite.md" <<'EOF'
---
name: fx-listwrite
description: List form
tools:
  - Read
  - MultiEdit
---
List.
EOF

# 書き込み系ツールは Write・MultiEdit だけではない。Edit 単独・NotebookEdit 単独でも read-only にしない
# （WRITE_TOOLS から 1 つ外す回帰を、Write との併記や実データの 1 件では捕まえられない）
printf '%s\n' '---' 'name: fx-editonly' 'description: Edit only' 'tools: Read, Edit' '---' 'E.' >"$G/src/02-y/fx-editonly.md"
printf '%s\n' '---' 'name: fx-nbonly' 'description: Notebook only' 'tools: Read, NotebookEdit' '---' 'N.' >"$G/src/02-y/fx-nbonly.md"

printf '%s\n' 'not a frontmatter file' >"$G/src/README.md"

python3 "$GEN" --repo-root "$G" --src "$G/src" --out "$G/out" >"$WORK/gen.out" 2>&1
assert_eq "生成は成功する" "0" "$?"
assert_eq "README.md は出力されず、agent 7 件が出力される" "7" "$(find "$G/out" -name '*.toml' | wc -l | tr -d ' ')"

cat >"$G/expected-reader.toml" <<'EOF'
# generated-by: gamonges-prompt setup.sh — source: src/01-x/fx-reader.md — 手で編集しない
name = "fx-reader"
description = "Reads things: carefully"
sandbox_mode = "read-only"
developer_instructions = "作業を始める前に ~/.agents/skills/fx-skill/SKILL.md を読む。読めなければ作業を始めずに停止して報告する。\n作業を始める前に ~/.agents/skills/fx-second/SKILL.md を読む。読めなければ作業を始めずに停止して報告する。\n\n# Reader\n\nLine one.\n\nLine two."
EOF
cat >"$G/expected-writer.toml" <<'EOF'
# generated-by: gamonges-prompt setup.sh — source: src/01-x/fx-writer.md — 手で編集しない
name = "fx-writer"
description = "Writes things"
developer_instructions = "Body."
EOF
cat >"$G/expected-escape.toml" <<'EOF'
# generated-by: gamonges-prompt setup.sh — source: src/02-y/fx-escape.md — 手で編集しない
name = "fx-escape"
description = "Folded one and two.\nSecond paragraph."
sandbox_mode = "read-only"
developer_instructions = "He said \"hi\" \\ and ''' and \u007f: x\ttab 日本語"
EOF
cat >"$G/expected-notools.toml" <<'EOF'
# generated-by: gamonges-prompt setup.sh — source: src/02-y/fx-notools.md — 手で編集しない
name = "fx-notools"
description = "No tools key"
developer_instructions = "Inherit."
EOF
cat >"$G/expected-editonly.toml" <<'EOF'
# generated-by: gamonges-prompt setup.sh — source: src/02-y/fx-editonly.md — 手で編集しない
name = "fx-editonly"
description = "Edit only"
developer_instructions = "E."
EOF
cat >"$G/expected-nbonly.toml" <<'EOF'
# generated-by: gamonges-prompt setup.sh — source: src/02-y/fx-nbonly.md — 手で編集しない
name = "fx-nbonly"
description = "Notebook only"
developer_instructions = "N."
EOF
cat >"$G/expected-listwrite.toml" <<'EOF'
# generated-by: gamonges-prompt setup.sh — source: src/02-y/fx-listwrite.md — 手で編集しない
name = "fx-listwrite"
description = "List form"
developer_instructions = "List."
EOF

for pair in reader:fx-reader writer:fx-writer escape:fx-escape notools:fx-notools listwrite:fx-listwrite editonly:fx-editonly nbonly:fx-nbonly; do
    exp="${pair%%:*}"
    nm="${pair##*:}"
    if diff -u "$G/expected-$exp.toml" "$G/out/$nm.toml" >"$WORK/gen.diff" 2>&1; then
        pass "C-7 $nm の出力が期待する TOML と一致する"
    else
        fail "C-7 $nm の出力が期待する TOML と一致する"
        sed 's/^/       /' "$WORK/gen.diff" >&2
    fi
done

assert_eq "オラクル 1: 生成した TOML の文字列が TOML の basic string の文法に合う（生の制御文字・不正なエスケープ無し）" \
    "0" "$(toml_grammar_bad_lines "$G/out")"
if [[ -n "$PY313" ]]; then
    assert_eq "オラクル 2: tomllib で読め、本文が 1 文字も欠けずに往復する（DEL・引用符・バックスラッシュ）" \
        "ok 7" "$(toml_roundtrip "$G/out" "$G/src")"
else
    echo "[INFO] python3.13 が無いので tomllib のオラクルは省略（文法のオラクルは実行済み）"
fi

# 失敗系: 検証エラーは exit 非 0 で、出力を 1 件も書かない（半端な出力を残すと install が古い物と新しい物を混ぜる）
expect_gen_fail() {  # $1=ラベル, $2=想定するエラー文の一部, $3=fixture の名前（$WORK/gen-$3/src を使う）
    local root="$WORK/gen-$3"
    python3 "$GEN" --repo-root "$root" --src "$root/src" --out "$root/out" >"$WORK/gen.out" 2>&1
    local rc=$?
    if [[ "$rc" -ne 0 ]]; then pass "$1: exit 非 0"; else fail "$1: exit 非 0（実際は ${rc}）"; fi
    assert_contains "$1: 理由を出す" "$(cat "$WORK/gen.out")" "$2"
    # 想定外の入力でも GenError の 1 行で止める（トレースバックは、検査していない経路に落ちた印）
    assert_not_contains "$1: トレースバックを出さない" "$(cat "$WORK/gen.out")" "Traceback"
    assert_eq "$1: 何も書かない" "0" "$(find "$root/out" -name '*.toml' 2>/dev/null | wc -l | tr -d ' ')"
}

mkdir -p "$WORK/gen-unknown/src"
printf '%s\n' '---' 'name: ok-one' 'description: valid' 'tools: Read' '---' 'Body.' >"$WORK/gen-unknown/src/ok-one.md"
printf '%s\n' '---' 'name: bad-key' 'description: has color' 'color: red' '---' 'Body.' >"$WORK/gen-unknown/src/bad-key.md"
# 有効な agent と無効な agent が同じ木にある。有効な側だけが書かれる半端な状態を残さない
expect_gen_fail "G-1 未知の frontmatter キー" "未知の frontmatter キー" unknown

mkdir -p "$WORK/gen-mismatch/src"
printf '%s\n' '---' 'name: other-name' 'description: mismatch' '---' 'Body.' >"$WORK/gen-mismatch/src/file-name.md"
expect_gen_fail "G-2 name とファイル名の不一致" "一致しません" mismatch

mkdir -p "$WORK/gen-dup/src/a" "$WORK/gen-dup/src/b"
printf '%s\n' '---' 'name: same' 'description: first' '---' 'A.' >"$WORK/gen-dup/src/a/same.md"
printf '%s\n' '---' 'name: same' 'description: second' '---' 'B.' >"$WORK/gen-dup/src/b/same.md"
expect_gen_fail "G-3 name の重複" "重複" dup

mkdir -p "$WORK/gen-builtin/src"
printf '%s\n' '---' 'name: explorer' 'description: shadows a built-in' '---' 'X.' >"$WORK/gen-builtin/src/explorer.md"
expect_gen_fail "G-4 Codex の組み込み agent と同じ name" "組み込み agent" builtin

mkdir -p "$WORK/gen-nodesc/src"
printf '%s\n' '---' 'name: nodesc' '---' 'X.' >"$WORK/gen-nodesc/src/nodesc.md"
expect_gen_fail "G-5 description が無い" "description がありません" nodesc

mkdir -p "$WORK/gen-quoted/src"
printf '%s\n' '---' 'name: quoted' 'description: "quoted value"' '---' 'X.' >"$WORK/gen-quoted/src/quoted.md"
expect_gen_fail "G-6 引用符つきの値（YAML と生成器の解釈が割れうる）" "未対応" quoted

mkdir -p "$WORK/gen-blockstyle/src"
printf '%s\n' '---' 'name: blockstyle' 'description: >+' '  keep trailing newlines' '---' 'X.' >"$WORK/gen-blockstyle/src/blockstyle.md"
expect_gen_fail "G-8 未対応のブロック指示子（>+）を文字列 '>+' として通さない" "未対応" blockstyle

mkdir -p "$WORK/gen-comment/src"
printf '%s\n' '---' 'name: comment' 'description: has a # comment-like part' '---' 'X.' >"$WORK/gen-comment/src/comment.md"
expect_gen_fail "G-7 値に ' #' がある（YAML ではコメントになる）" "コメント" comment

# リスト項目も、スカラーの値と同じくプレーンな文字列だけを受け付ける（- "Write" を '"Write"' として読むと
# 書き込みツールと見なされず、read-only に誤って分類される）
gen_case() {  # $1=fixture の名前, $2...=frontmatter と本文の行
    local name="$1"
    shift
    mkdir -p "$WORK/gen-$name/src"
    printf '%s\n' "$@" >"$WORK/gen-$name/src/$name.md"
}
gen_case item-quoted '---' 'name: item-quoted' 'description: d' 'tools:' '  - "Write"' '---' 'X.'
expect_gen_fail "G-9 tools のリスト項目が引用符つき" "未対応" item-quoted
gen_case item-flow '---' 'name: item-flow' 'description: d' 'tools:' '  - [Write]' '---' 'X.'
expect_gen_fail "G-9 tools のリスト項目がフロー形式" "未対応" item-flow
gen_case item-empty '---' 'name: item-empty' 'description: d' 'tools:' '  -  ' '---' 'X.'
expect_gen_fail "G-9 tools のリスト項目が空" "空" item-empty
gen_case empty-body '---' 'name: empty-body' 'description: d' '---' '' '  '
expect_gen_fail "G-10 本文が空（Codex は空の developer_instructions を拒否する）" "本文が空" empty-body
# tools: null は Claude Code では tools 無し（全ツールの継承）。read-only として通すと権限の向きが逆になる
# fixture 名は通し番号にする（APFS は大文字小文字を区別しないので、tools-null と tools-Null が同じ場所になる）
gi=0
for v in null '~' Null NULL false True; do
    gi=$((gi + 1))
    gen_case "tools-v$gi" '---' "name: tools-v$gi" 'description: d' "tools: $v" '---' 'X.'
    expect_gen_fail "G-11 tools: ${v}（YAML では null・真偽値）" "tools を省くか" "tools-v$gi"
done

# 実データ: 現行の agents 全件を生成し、最小パーサが実際の frontmatter を通ることと、
# read-only の分類が独立に数えた件数と一致することを見る
REAL_OUT="$WORK/gen-real-out"
python3 "$GEN" --out "$REAL_OUT" >"$WORK/gen.out" 2>&1
assert_eq "実データの生成は成功する" "0" "$?"
assert_count_eq "実データの全 agent が出力される" "$EXPECTED_AGENTS" "$(find "$REAL_OUT" -name '*.toml' | wc -l | tr -d ' ')"
headers=0
for f in "$REAL_OUT"/*.toml; do
    case "$(head -1 "$f")" in "# generated-by: gamonges-prompt setup.sh — source: shared/agents/"*) headers=$((headers + 1)) ;; esac
done
assert_count_eq "実データの全件の 1 行目が生成ヘッダ（uninstall・orphan 判定の目印）" "$EXPECTED_AGENTS" "$headers"
assert_eq "実データ: TOML の文法に合わない行が無い" "0" "$(toml_grammar_bad_lines "$REAL_OUT")"
if [[ -n "$PY313" ]]; then
    assert_eq "実データ: tomllib で全件読め、全件の本文が往復する" "ok $EXPECTED_AGENTS" \
        "$(toml_roundtrip "$REAL_OUT" "$REPO_SHARED/agents")"
fi

# read-only の件数を md から独立に数える（tools: の行に書き込み系ツールが無い agent）
expected_ro=0
while IFS= read -r -d '' md; do
    tools_line="$(awk 'NR==1{next} /^---$/{exit} /^tools:/{print; exit}' "$md")"
    case "$tools_line" in
        *Write*|*Edit*) ;;  # MultiEdit・NotebookEdit も "Edit" を含むので、この 2 つで 4 種すべてに当たる
        "") ;;
        *) expected_ro=$((expected_ro + 1)) ;;
    esac
done < <(find "$REPO_SHARED/agents" -name '*.md' -type f ! -name README.md -print0 2>/dev/null)
actual_ro="$(grep -l '^sandbox_mode = "read-only"' "$REAL_OUT"/*.toml 2>/dev/null | wc -l | tr -d ' ')"
assert_count_eq "実データ: read-only の件数が md から独立に数えた件数と一致する" "$expected_ro" "$actual_ro"

# ===========================================================================
# C-8〜C-16: setup.sh の Codex 側の配置（~/.agents/skills・~/.codex/agents・AGENTS.md・hooks.json）
# ===========================================================================
echo "== C-8〜C-16: Codex 側の配置 =="

# 「自前」の定義（setup.sh と同じ）: command が /.claude/scripts/ を含む。settings.json の command は
# リテラルの絶対パス（/Users/<user>/.claude/scripts/…）なので、$HOME での前方一致にすると sandbox HOME で 0 件になる
# Claude にだけ置く hook（setup.sh・verify-skills.sh の claudeonly と同じ文字列。Codex の hooks.json には写さない）
CLAUDEONLY_DEF='def claudeonly: ((.command // "") | test("/(hook-precompact-keep|hook-compact-state)\\.sh$"));'
SELF_COUNT="$(jq "$CLAUDEONLY_DEF"' [.hooks[][] | .hooks[] | select(((.command // "") | contains("/.claude/scripts/")) and (claudeonly | not))] | length' "$REPO_ROOT/claude/settings.json")"
assert_positive "前提: settings.json から自前 hook を抽出できている（0 件だと以降の全ケースが空振りする）" "$SELF_COUNT"

# 実機と同じ並びの hooks.json: 各イベントの先頭に settings.json と同一の自前グループ、その後ろに Orca・Muxy
make_real_hooks_json() {  # $1=出力ファイル
    jq "$CLAUDEONLY_DEF"'
      def selfhook: ((.command // "") | contains("/.claude/scripts/"));
      { hooks: (
          .hooks
          | with_entries(.value |= [ .[] | select(.hooks | length > 0 and all(.[]; selfhook))
                                         | .hooks |= map(select(claudeonly | not)) | select(.hooks | length > 0) ])
          | with_entries(select(.value | length > 0))
        ) }
      | .hooks |= (
          . as $h
          | reduce ["UserPromptSubmit","PreToolUse","PostToolUse","SessionStart","Stop"][] as $e ($h;
              .[$e] = ((.[$e] // []) + [
                {hooks: [{type: "command", command: ("/opt/orca/orca-hook.sh " + $e)}]},
                {matcher: "*", hooks: [{type: "command", command: ("/opt/muxy/muxy-codex-hook.sh " + $e)}]}
              ])))
    ' "$REPO_ROOT/claude/settings.json" >"$1"
}

# 自前以外の hook の (event, グループ index, hook index, command)。位置が変わると Codex の信頼が外れる
non_self_positions() {  # $1=hooks.json
    jq -c '[.hooks | to_entries[] | .key as $e | .value | to_entries[] | .key as $g
            | .value.hooks | to_entries[]
            | select((.value.command // "") | contains("/.claude/scripts/") | not)
            | [$e, $g, .key, .value.command]]' "$1"
}
self_hook_count() {  # $1=hooks.json
    jq '[.hooks[][] | .hooks[] | (.command // "") | select(contains("/.claude/scripts/"))] | length' "$1"
}

# sandbox HOME に実機相当の ~/.codex と ~/.agents/skills を作る
make_codex_home() {  # $1=名前 → HOME のパスを返す
    local h
    h="$(new_home "cx-$1")"
    mkdir -p "$h/.codex/agents" "$h/.agents/skills/review" "$h/.agents/skills/other-tool"
    make_real_hooks_json "$h/.codex/hooks.json"
    printf '%s\n' '# my personal rules' 'be nice' >"$h/.codex/AGENTS.md"
    printf '%s\n' 'name = "custom-hand"' 'description = "hand written"' 'developer_instructions = "x"' >"$h/.codex/agents/custom-hand.toml"
    # repo の agent と同名の手書き TOML（生成ヘッダが無い）。上書きしてはいけない
    printf '%s\n' 'name = "test-auditor"' 'description = "mine"' 'developer_instructions = "mine"' >"$h/.codex/agents/test-auditor.toml"
    printf '%s\n' 'someone else' >"$h/.agents/skills/review/SKILL.md"
    printf '%s\n' 'someone else' >"$h/.agents/skills/other-tool/SKILL.md"
    # 同じ repo の別 worktree を指していたリンク（自分のリンク）と、無関係なパスを指すリンク（他者のリンク）
    ln -s "$WORK/other-wt/shared/skills/ask/" "$h/.agents/skills/ask"
    ln -s "$WORK/unrelated/grill/" "$h/.agents/skills/grill"
    # 移行前（claude/skills 配下）の worktree が張った自分のリンク。パターンの片側（*/claude/skills/<name>/）だけが
    # 落ちる回帰を、文字列の一致ではなく挙動で捕まえる
    ln -s "$WORK/other-wt/claude/skills/design/" "$h/.agents/skills/design"
    echo "$h"
}

make_mini_repo() {  # $1=名前 → mini repo のパス（verify はスクリプトの所在から repo ルートを導く）
    local d="$WORK/mini-$1"
    mkdir -p "$d/shared/scripts" "$d/claude" "$d/codex"
    cp "$SETUP" "$d/setup.sh"
    cp "$REPO_SHARED"/scripts/*.sh "$REPO_SHARED"/scripts/*.py "$d/shared/scripts/"
    ln -s "$REPO_SHARED/skills" "$d/shared/skills"
    ln -s "$REPO_SHARED/agents" "$d/shared/agents"
    cp "$REPO_SHARED/global-rules.md" "$d/shared/"
    cp "$REPO_ROOT/claude/settings.json" "$d/claude/"
    cp "$REPO_ROOT"/codex/* "$d/codex/"
    echo "$d"
}

# 別の setup.sh（mini repo のコピー）で run_setup する。run_setup は SETUP を参照するので、local で差し替える
run_setup_with() {  # $1=setup.sh, $2=HOME, $3...=setup.sh の引数
    local SETUP="$1"
    shift
    run_setup "$@"
}

# マーカー行（setup.sh と同じ文字列。setup.sh の変数を読まずに書き、食い違いを検知できるようにする）
GB='<!-- BEGIN gamonges-prompt: skills 共通規約 -->'
GE='<!-- END gamonges-prompt: skills 共通規約 -->'
CB='<!-- BEGIN gamonges-prompt: codex 読み替え表 -->'
CE='<!-- END gamonges-prompt: codex 読み替え表 -->'
# 共通規約のマーカーの並びが不正なファイルを、個人部分つきで標準出力に書く。読み替え表のブロックで作ると、
# 共通規約が先に追記されて「書き換えない」が成り立たなくなる
bad_marker_fixture() {  # $1=noend（END 無し）| endfirst（END が BEGIN より前）| endspace（END 行の末尾に空白）
    case "$1" in
        noend) printf '%s\n' 'keep me' "$GB" 'half written' 'user line after' ;;
        endfirst) printf '%s\n' 'keep me' "$GE" "$GB" 'old' 'user line after' ;;
        endspace) printf '%s\n' 'keep me' "$GB" 'old' "$GE " 'user line after' ;;
    esac
}

HC="$(make_codex_home main)"
positions_before="$(non_self_positions "$HC/.codex/hooks.json")"
assert_eq "前提: fixture の hooks.json に自前 hook が settings.json と同数ある（抽出が 0 件で全ケースが空振りするのを防ぐ）" "$SELF_COUNT" "$(self_hook_count "$HC/.codex/hooks.json")"
assert_positive "前提: fixture の自前以外の hook がある（Orca・Muxy 相当）" "$(echo "$positions_before" | jq 'length')"
cp -p "$HC/.codex/hooks.json" "$WORK/hooks.json.snapshot"
mtime_before="$(perl -e 'print((stat $ARGV[0])[9])' "$HC/.codex/hooks.json")"
sleep 1

run_setup "$HC" install
assert_eq "C-8 Codex を含む install は成功する" "0" "$(last_rc)"
install_out="$(last_out)"
# 照合は案内文に固有の部分で行う（"/hooks" は退避ファイルのパス hooks.json.pre-* にも偶然一致する）
assert_not_contains "C-12 hooks.json に書き込まない install は信頼し直しを案内しない" "$install_out" "変わった定義を信頼し直してください"

# --- skills（~/.agents/skills）---
cx_linked=0
for d in "$REPO_SHARED"/skills/*/; do
    [[ -d "$d" ]] || continue
    b="$(basename "$d")"
    [[ "$b" == _* ]] && continue
    [[ "$(readlink "$HC/.agents/skills/$b" 2>/dev/null)" == "$REPO_SHARED/skills/$b/" ]] && cx_linked=$((cx_linked + 1))
done
# review（実ディレクトリ）と grill（無関係なパスを指すリンク）は衝突なので張られない
assert_count_eq "C-9 ~/.agents/skills に shared/skills/<name>/ を指すリンクが張られる（衝突の 2 件を除く）" "$((EXPECTED_SKILLS - 2))" "$cx_linked"
assert_eq "C-9 _template は配置されない" "no" "$([[ -e "$HC/.agents/skills/_template" || -L "$HC/.agents/skills/_template" ]] && echo yes || echo no)"
assert_eq "C-9 別 worktree を指していた自分のリンク（ask）は今のチェックアウトへ張り替わる" \
    "$REPO_SHARED/skills/ask/" "$(readlink "$HC/.agents/skills/ask" 2>/dev/null)"
assert_eq "C-9 旧 claude/skills を指していた自分のリンク（design）も今のチェックアウトへ張り替わる" \
    "$REPO_SHARED/skills/design/" "$(readlink "$HC/.agents/skills/design" 2>/dev/null)"
assert_eq "C-9 同名の実ディレクトリ review は変わらない（中身も）" "someone else" "$(cat "$HC/.agents/skills/review/SKILL.md" 2>/dev/null)"
assert_eq "C-9 review は symlink にならない" "no" "$([[ -L "$HC/.agents/skills/review" ]] && echo yes || echo no)"
assert_eq "C-9 repo に無い名前の実ディレクトリ other-tool は変わらない" "someone else" "$(cat "$HC/.agents/skills/other-tool/SKILL.md" 2>/dev/null)"
assert_eq "C-9 無関係なパスを指すリンク（grill）は変わらない" "$WORK/unrelated/grill/" "$(readlink "$HC/.agents/skills/grill" 2>/dev/null)"
assert_eq "C-9 退避（.backup.*）を ~/.agents/skills に作らない（走査対象の中に作ると同名 skill が 2 つになる）" "0" \
    "$(find "$HC/.agents/skills" -maxdepth 1 -name '*.backup.*' | wc -l | tr -d ' ')"
assert_contains "C-9 衝突した review を warn で知らせる（Claude 側の「✓ review」に偶然当たらないよう、配置先のパスで見る）" "$install_out" ".agents/skills/review"
assert_contains "C-9 他者のリンクに当たった grill を warn で知らせる" "$install_out" ".agents/skills/grill"

# --- 「自分のリンク」の判定: ~/.agents/skills は共有の場所なので、パターンだけで自分と判定しない ---
# 実在するリンク先は git の共通ディレクトリで本 repo か確かめる（切れたリンクだけパターンで判定する）。
# git にした mini repo（自分）、その worktree（同じ repo の別のチェックアウト）、clone（別の repo）を作る。
# shared/skills は実ディレクトリにする（実 repo への symlink のままだと、どのチェックアウトから辿っても
# 実パスが同じになり、git の比較を通らずに「自分」と判定される）
MOWN="$(make_mini_repo own-git)"
rm "$MOWN/shared/skills"
[[ -L "$MOWN/shared/skills" ]] && { echo "fixture が実 repo への symlink のまま" >&2; exit 1; }
for n in adr ask design grill; do
    mkdir -p "$MOWN/shared/skills/$n"
    printf '%s\n' '---' "name: $n" 'description: x' '---' >"$MOWN/shared/skills/$n/SKILL.md"
done
git_init "$MOWN"
git -C "$MOWN" add -A >/dev/null 2>&1 && git -C "$MOWN" commit -qm init >/dev/null 2>&1
git -C "$MOWN" worktree add -q "$WORK/own-wt" >/dev/null 2>&1
git clone -q "$MOWN" "$WORK/own-clone" >/dev/null 2>&1
assert_eq "前提: worktree と clone ができた" "yes" \
    "$([[ -f "$WORK/own-wt/shared/skills/adr/SKILL.md" && -f "$WORK/own-clone/shared/skills/grill/SKILL.md" ]] && echo yes || echo no)"
relpath() { python3 -c 'import os, sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$1" "$2"; }

HOWN="$(make_codex_home own-links)"
rm -f "$HOWN/.agents/skills/ask" "$HOWN/.agents/skills/grill" "$HOWN/.agents/skills/design"
ln -s "$WORK/own-wt/shared/skills/adr/" "$HOWN/.agents/skills/adr"
ln -s "$WORK/own-clone/shared/skills/ask/" "$HOWN/.agents/skills/ask"
rel_design="$(relpath "$MOWN/shared/skills/design" "$HOWN/.agents/skills")/"
rel_grill="$(relpath "$WORK/own-clone/shared/skills/grill" "$HOWN/.agents/skills")/"
ln -s "$rel_design" "$HOWN/.agents/skills/design"
ln -s "$rel_grill" "$HOWN/.agents/skills/grill"
# cwd を / にし、CDPATH を export する（相対リンクを cwd 基準で解く・cd の行き先が CDPATH で変わる回帰を捕まえる）
(cd / && export CDPATH=".:/tmp" && run_setup_with "$MOWN/setup.sh" "$HOWN" install)
assert_eq "C-9 実在する別 worktree を指す自分のリンクは、今のチェックアウトへ張り替わる" \
    "$MOWN/shared/skills/adr/" "$(readlink "$HOWN/.agents/skills/adr")"
assert_eq "C-9 実在する別の repo（clone）を指すリンクは触らない" \
    "$WORK/own-clone/shared/skills/ask/" "$(readlink "$HOWN/.agents/skills/ask")"
assert_eq "C-9 自分の repo を指す相対リンクは、cwd に依らず自分と判定して張り替わる" \
    "$MOWN/shared/skills/design/" "$(readlink "$HOWN/.agents/skills/design")"
assert_eq "C-9 別の repo を指す相対リンクは、cwd に依らず他者と判定して触らない" \
    "$rel_grill" "$(readlink "$HOWN/.agents/skills/grill")"

# status: 別のチェックアウトを指す自分のリンクは「他者」と数えない。生成ヘッダの無い同名の TOML は衝突として示す
rm "$HOWN/.agents/skills/adr" && ln -s "$WORK/own-wt/shared/skills/adr/" "$HOWN/.agents/skills/adr"
run_setup_with "$MOWN/setup.sh" "$HOWN" status
assert_contains "C-17 別のチェックアウトを指す自分のリンクを「張り替え待ち」と示す" "$(last_out)" "張り替え待ち 1 件"
assert_contains "C-17 他者のリンク（clone の 2 件）だけを衝突と数える" "$(last_out)" "衝突・他者のリンク 2 件"
assert_contains "C-17 生成ヘッダの無い同名の TOML（test-auditor）を手書きとの衝突と示す" "$(last_out)" "手書きと衝突 1 件"

(cd / && run_setup_with "$MOWN/setup.sh" "$HOWN" uninstall)
assert_eq "C-15 別の repo（clone）を指すリンクを uninstall は撤去しない" \
    "$WORK/own-clone/shared/skills/ask/" "$(readlink "$HOWN/.agents/skills/ask" 2>/dev/null)"
assert_eq "C-15 別のチェックアウトを指す自分のリンクは uninstall で撤去する" "no" \
    "$([[ -L "$HOWN/.agents/skills/adr" ]] && echo yes || echo no)"

# review の衝突: 他者の実体に SKILL.md があるので、その名前で呼ぶと別の skill が起動する（$$ を PID に展開しない）
assert_contains "C-9 review の衝突の warn は、\$review で別の skill が起動することを知らせる" "$install_out" '$review を呼ぶと'
assert_eq "C-9 SKILL.md の無い他者のリンク（grill）の行では「起動します」と言わない" "0" \
    "$(printf '%s\n' "$install_out" | grep -F '.agents/skills/grill' | grep -cF 起動します)"

# --- agents（~/.codex/agents の TOML）---
header_ok=0
for f in "$HC/.codex/agents/"*.toml; do
    [[ -f "$f" ]] || continue
    case "$(head -1 "$f")" in "# generated-by: gamonges-prompt setup.sh — source: "*) header_ok=$((header_ok + 1)) ;; esac
done
assert_count_eq "C-8 生成ヘッダつきの TOML が agent の数だけある（同名の手書き 1 件を除く）" "$((EXPECTED_AGENTS - 1))" "$header_ok"
assert_eq "C-8 手書き TOML（custom-hand）は変わらない" 'name = "custom-hand"' "$(head -1 "$HC/.codex/agents/custom-hand.toml")"
assert_eq "C-8 repo の agent と同名の手書き TOML（test-auditor）は上書きしない" 'description = "mine"' "$(sed -n 2p "$HC/.codex/agents/test-auditor.toml")"
assert_contains "C-8 同名の手書き TOML は warn で知らせる（配置先のパスで見る）" "$install_out" ".codex/agents/test-auditor.toml"
mkdir -p "$WORK/cx-gen-ref"
python3 "$REPO_ROOT/codex/gen-agents.py" --out "$WORK/cx-gen-ref" >/dev/null 2>&1
assert_eq "C-8 生成した TOML は生成器の出力と一致する（agent: architect-reviewer）" "0" \
    "$(cmp -s "$WORK/cx-gen-ref/architect-reviewer.toml" "$HC/.codex/agents/architect-reviewer.toml"; echo $?)"

# --- AGENTS.md ---
agents_md="$HC/.codex/AGENTS.md"
assert_eq "C-10 ブロック外の個人部分はそのまま残る" "# my personal rules
be nice" "$(sed -n '1,2p' "$agents_md")"
assert_eq "C-10 共通規約のブロックが 1 つ入る" "1" "$(grep -c -F '<!-- BEGIN gamonges-prompt: skills 共通規約 -->' "$agents_md")"
assert_eq "C-10 Codex 読み替え表のブロックが 1 つ入る" "1" "$(grep -c -F '<!-- BEGIN gamonges-prompt: codex 読み替え表 -->' "$agents_md")"
block_of() {  # $1=ファイル, $2=BEGIN 行, $3=END 行 → ブロックの中身（マーカーを除く）
    awk -v b="$2" -v e="$3" '$0 == e { on = 0 } on { print } $0 == b { on = 1 }' "$1"
}
assert_eq "C-10 共通規約ブロックの中身が shared/global-rules.md と一致する" "0" \
    "$(diff <(block_of "$agents_md" '<!-- BEGIN gamonges-prompt: skills 共通規約 -->' '<!-- END gamonges-prompt: skills 共通規約 -->') "$REPO_SHARED/global-rules.md" >/dev/null 2>&1; echo $?)"
assert_eq "C-10 読み替え表ブロックの中身が codex/codex-rules.md と一致する" "0" \
    "$(diff <(block_of "$agents_md" '<!-- BEGIN gamonges-prompt: codex 読み替え表 -->' '<!-- END gamonges-prompt: codex 読み替え表 -->') "$REPO_ROOT/codex/codex-rules.md" >/dev/null 2>&1; echo $?)"

# --- hooks.json: 実機と同じ並びなら初回の install から書き込まない ---
assert_eq "C-12 実機と同じ並びの hooks.json は内容が不変" "0" "$(cmp -s "$WORK/hooks.json.snapshot" "$HC/.codex/hooks.json"; echo $?)"
assert_eq "C-12 実機と同じ並びの hooks.json は書き込まれない（mtime 不変）" "$mtime_before" \
    "$(perl -e 'print((stat $ARGV[0])[9])' "$HC/.codex/hooks.json")"
assert_eq "C-12 退避（hooks.json.pre-install.*）を作らない" "0" \
    "$(find "$HC/.codex" -maxdepth 1 -name 'hooks.json.pre-install.*' | wc -l | tr -d ' ')"
assert_eq "C-12 自前以外の hook の (event, グループ index, hook index, command) が install 前後で同じ" \
    "$positions_before" "$(non_self_positions "$HC/.codex/hooks.json")"

# 2 回目の install は何も変えない（ブロックが重複しない・TOML を書き直さない・hooks.json に触れない）
snap_agents_md="$(cat "$agents_md")"
snap_toml_mtime="$(perl -e 'print((stat $ARGV[0])[9])' "$HC/.codex/agents/architect-reviewer.toml")"
assert_positive "前提: 1 回目の install で生成された TOML の mtime を取れている（無いと不変の比較が空 == 空で通る）" "${snap_toml_mtime:-0}"
sleep 1
run_setup "$HC" install
assert_eq "C-8 2 回目の install も成功する" "0" "$(last_rc)"
assert_eq "C-10 2 回目の install で AGENTS.md は変わらない（ブロックが重複しない）" "$snap_agents_md" "$(cat "$agents_md")"
assert_eq "C-8 2 回目の install は差分の無い TOML を書き直さない（mtime 不変）" "$snap_toml_mtime" \
    "$(perl -e 'print((stat $ARGV[0])[9])' "$HC/.codex/agents/architect-reviewer.toml")"
assert_eq "C-12 2 回目の install でも hooks.json は不変" "0" "$(cmp -s "$WORK/hooks.json.snapshot" "$HC/.codex/hooks.json"; echo $?)"

# --- hooks.json: 自前グループを 1 つ古くした fixture（hook を 1 本外す）→ 同じ位置で差し替える ---
HS="$(make_codex_home stale)"
jq '.hooks.UserPromptSubmit[0].hooks |= map(select(.command | contains("hook-detect-correction.sh") | not))' \
    "$HS/.codex/hooks.json" >"$WORK/hs.json" && cp "$WORK/hs.json" "$HS/.codex/hooks.json"
assert_eq "前提: 古い fixture は自前 hook が 1 本少ない" "$((SELF_COUNT - 1))" "$(self_hook_count "$HS/.codex/hooks.json")"
pos_stale_before="$(non_self_positions "$HS/.codex/hooks.json")"
run_setup "$HS" install
assert_eq "C-13 自前グループが古い hooks.json でも install は成功する" "0" "$(last_rc)"
assert_eq "C-13 自前 hook が全件（settings.json と同数）に戻る" "$SELF_COUNT" "$(self_hook_count "$HS/.codex/hooks.json")"
assert_eq "C-13 差し替えは同じ位置で行われ、自前以外の位置は変わらない" "$pos_stale_before" "$(non_self_positions "$HS/.codex/hooks.json")"
assert_eq "C-13 差し替えの前に hooks.json.pre-install.* へ退避する" "1" \
    "$(find "$HS/.codex" -maxdepth 1 -name 'hooks.json.pre-install.*' | wc -l | tr -d ' ')"
assert_contains "C-13 /hooks で信頼し直す案内を出す" "$(last_out)" "変わった定義を信頼し直してください"

# --- hooks.json: 自前グループが 1 つも無い fixture → 各イベントの先頭に挿入し、全件の信頼し直しを案内 ---
HN="$(make_codex_home noself)"
jq '.hooks |= with_entries(.value |= map(select(.hooks | all(.[]; (.command // "") | contains("/.claude/scripts/") | not))))' \
    "$HN/.codex/hooks.json" >"$WORK/hn.json" && cp "$WORK/hn.json" "$HN/.codex/hooks.json"
assert_eq "前提: 自前グループの無い fixture は自前 hook が 0 本" "0" "$(self_hook_count "$HN/.codex/hooks.json")"
order_before="$(non_self_positions "$HN/.codex/hooks.json" | jq -c '[.[] | .[3]]')"
run_setup "$HN" install
assert_eq "C-13 自前グループが無い hooks.json でも install は成功する" "0" "$(last_rc)"
assert_eq "C-13 自前 hook が全件（settings.json と同数）入る" "$SELF_COUNT" "$(self_hook_count "$HN/.codex/hooks.json")"
assert_eq "C-13 自前グループは各イベントの先頭に入る（PreToolUse の 0 番目の matcher は Bash）" "Bash" \
    "$(jq -r '.hooks.PreToolUse[0].matcher' "$HN/.codex/hooks.json")"
assert_eq "C-13 自前以外の hook の相対的な並びは保たれる" "$order_before" \
    "$(non_self_positions "$HN/.codex/hooks.json" | jq -c '[.[] | .[3]]')"
assert_contains "C-13 グループの数が変わるイベントを名指しして、Orca・Muxy を含む全件の信頼し直しを案内する" "$(last_out)" "PreToolUse"
assert_contains "C-13 全件の信頼し直しが要ることを案内する" "$(last_out)" "全件"

# --- hooks.json: 触ってはいけない形と壊れた入力は、書き込まずエラー ---
HM="$(make_codex_home mixed)"
jq '.hooks.PreToolUse += [{hooks: [{type: "command", command: "/Users/x/.claude/scripts/hook-late.sh"}]}]' \
    "$HM/.codex/hooks.json" >"$WORK/hm.json" && cp "$WORK/hm.json" "$HM/.codex/hooks.json"
cp -p "$HM/.codex/hooks.json" "$WORK/hm.snapshot"
run_setup "$HM" install
assert_eq "C-14 先頭以外に自前 hook がある hooks.json は exit 非 0（推測で並べ替えない）" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
assert_eq "C-14 先頭以外に自前 hook がある hooks.json は書き換えない" "0" "$(cmp -s "$WORK/hm.snapshot" "$HM/.codex/hooks.json"; echo $?)"
# 理由と案内は同じ 1 行で照合する（手で整理すると位置が変わるので、/hooks での信頼し直しをここで案内する）
assert_eq "C-14 HM の失敗の理由と信頼し直しの案内（同じ行に 1 件）" "1" \
    "$(last_out | grep -F '先頭の自前グループの後ろに自前の hook があります' | grep -cF 'install を再実行した後に Codex の /hooks で')"
run_setup "$HM" uninstall
assert_eq "C-15 先頭以外に自前 hook がある hooks.json でも uninstall は成功する" "0" "$(last_rc)"
assert_eq "C-15 先頭以外に自前 hook がある hooks.json を uninstall は書き換えない" "0" "$(cmp -s "$WORK/hm.snapshot" "$HM/.codex/hooks.json"; echo $?)"
assert_contains "C-15 撤去しなかったことと、整理の手順を warn で知らせる" "$(last_out)" "自前の hook を先頭のグループにまとめてから ./setup.sh uninstall を再実行し"

HB="$(make_codex_home badjson)"
printf '%s' '{"hooks": {broken' >"$HB/.codex/hooks.json"
cp -p "$HB/.codex/hooks.json" "$WORK/hb.snapshot"
run_setup "$HB" install
assert_eq "C-14 壊れた JSON の hooks.json は exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
assert_eq "C-14 壊れた JSON の hooks.json は書き換えない（空や半端なファイルにしない）" "0" "$(cmp -s "$WORK/hb.snapshot" "$HB/.codex/hooks.json"; echo $?)"
assert_eq "C-14 HB の失敗の理由（パスと同じ行に 1 件）" "1" "$(last_out | grep -F "$HB/.codex/hooks.json" | grep -cF 'が JSON のオブジェクトではありません')"

# --- 他者の空配列・null のイベントは残す。消すのは、自前を抜いた結果として空になったイベントだけ ---
# 他者のイベントを消すと、書き込み・退避・信頼し直しの案内が毎回出る（Stop・Notification に自前 hook は無い）
HI10="$(make_codex_home empty-events)"
jq '.hooks.Stop = [] | .hooks.Notification = null' "$HI10/.codex/hooks.json" >"$WORK/hi10.json" && cp "$WORK/hi10.json" "$HI10/.codex/hooks.json"
cp -p "$HI10/.codex/hooks.json" "$WORK/hi10.snapshot"
run_setup "$HI10" install
assert_eq "C-12 他者の空配列・null のイベントがあっても、install は hooks.json を書き換えない" "0" "$(cmp -s "$WORK/hi10.snapshot" "$HI10/.codex/hooks.json"; echo $?)"
assert_not_contains "C-12 他者の空配列・null のイベントだけでは信頼し直しを案内しない" "$(last_out)" "変わった定義を信頼し直してください"
run_setup "$HI10" uninstall
assert_eq "C-15 uninstall の後も他者の空配列・null のイベントが残る" '{"Notification":null,"Stop":[]}' \
    "$(jq -cS '.hooks | with_entries(select(.key == "Notification" or .key == "Stop"))' "$HI10/.codex/hooks.json")"

# --- 0 バイトの hooks.json: 他者の非原子的な書き込みの途中状態でもあるので、新規作成扱いにせずエラー ---
H0="$(make_codex_home zero)"
: >"$H0/.codex/hooks.json"
run_setup "$H0" install
assert_eq "C-14 0 バイトの hooks.json は exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
assert_eq "C-14 0 バイトの hooks.json は 0 バイトのまま（新規作成扱いで上書きしない）" "0" "$(wc -c <"$H0/.codex/hooks.json" | tr -d ' ')"
assert_eq "C-14 0 バイトの hooks.json の理由（パスと同じ行）" "1" \
    "$(last_out | grep -F "$H0/.codex/hooks.json" | grep -cF 'が JSON のオブジェクトではありません')"
assert_not_contains "C-14 0 バイトの hooks.json を「最新です」と言わない" "$(last_out)" "hooks.json は最新です"
run_setup "$H0" status
assert_contains "C-17 0 バイトの hooks.json を status が示す" "$(last_out)" "hooks.json: JSON のオブジェクトではありません"
assert_not_contains "C-17 0 バイトの hooks.json の件数を空のまま出さない" "$(last_out)" "自前の hook  本"

# --- 読んだ後に他のツールが hooks.json を書き換えた: 古い読み取りで上書きしない ---
# jq の shim で、変換（--argjson を伴う呼び出し）の最中に 1 回だけ他者の書き込みを挟む。印は $WORK に置く
# （~/.codex に置くと、それ自体が hooks.json.* の残骸に数えられる）
RACE_SHIM="$WORK/race-shim"
mkdir -p "$RACE_SHIM"
REAL_JQ="$(command -v jq)"
cat >"$RACE_SHIM/jq" <<EOF
#!/bin/bash
for a in "\$@"; do
    if [[ "\$a" == --argjson && -n "\${RACE_FILE:-}" && ! -e "\$RACE_MARK" ]]; then
        : >"\$RACE_MARK"
        "$REAL_JQ" '.hooks.Stop += [{hooks: [{type: "command", command: "/opt/other/added-during-install.sh"}]}]' "\$RACE_FILE" >"\$RACE_MARK.w" \\
            && cat "\$RACE_MARK.w" >"\$RACE_FILE"
    fi
done
exec "$REAL_JQ" "\$@"
EOF
chmod +x "$RACE_SHIM/jq"
run_race() {  # $1=HOME, $2=setup.sh の引数
    rm -f "$WORK/race.done" "$WORK/race.done.w"
    PATH="$RACE_SHIM:$PATH" RACE_FILE="$1/.codex/hooks.json" RACE_MARK="$WORK/race.done" run_setup "$1" "$2"
}
race_added() { jq '[.hooks.Stop[]?.hooks[]? | select(.command == "/opt/other/added-during-install.sh")] | length' "$1"; }
stale_self_group() {  # $1=hooks.json。自前グループから 1 本外す
    jq '.hooks.UserPromptSubmit[0].hooks |= map(select(.command | contains("hook-detect-correction.sh") | not))' \
        "$1" >"$WORK/stale.json" && cp "$WORK/stale.json" "$1"
}

HR1="$(make_codex_home race-same)"
run_race "$HR1" install
assert_eq "前提: [競合・定義は同じ] shim が他者の書き込みを挟んだ" "yes" "$([[ -e "$WORK/race.done" ]] && echo yes || echo no)"
assert_eq "C-13 [競合・定義は同じ] install は成功する" "0" "$(last_rc)"
assert_contains "C-13 [競合・定義は同じ] 読んだ写しと比べて「最新です」とし、書き込まない" "$(last_out)" "hooks.json は最新です"
assert_eq "C-13 [競合・定義は同じ] 他者の追加が残る" "1" "$(race_added "$HR1/.codex/hooks.json")"

HR2="$(make_codex_home race-stale)"
stale_self_group "$HR2/.codex/hooks.json"
run_race "$HR2" install
assert_eq "前提: [競合・定義が古い] shim が他者の書き込みを挟んだ" "yes" "$([[ -e "$WORK/race.done" ]] && echo yes || echo no)"
assert_eq "C-14 [競合・定義が古い] install は exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
assert_eq "C-14 [競合・定義が古い] 他者の追加が残る（古い読み取りで上書きしない）" "1" "$(race_added "$HR2/.codex/hooks.json")"
assert_contains "C-14 [競合・定義が古い] 中断の理由を出す" "$(last_out)" "読んだ後に他のツールが書き換えました"

# 異常系で ~/.codex に hooks.json.* の残骸（読み込みの写し・退避・エラーの一時ファイル）を残さない
for hh in "$HM" "$HB" "$H0" "$HR2"; do
    assert_eq "C-14 [$(basename "$hh")] 異常系で ~/.codex に hooks.json.* の残骸を残さない" "0" \
        "$(find "$hh/.codex" -maxdepth 1 -name 'hooks.json.*' | wc -l | tr -d ' ')"
done

# --- uninstall: 0 バイト・読んだ後に書き換えられた hooks.json は書き換えず、残りの撤去は最後まで続ける ---
HU0="$(make_codex_home uninstall-zero)"
: >"$HU0/.codex/hooks.json"
run_setup "$HU0" uninstall
assert_eq "C-15 [0 バイト] uninstall は成功する" "0" "$(last_rc)"
assert_eq "C-15 [0 バイト] hooks.json は 0 バイトのまま" "0" "$(wc -c <"$HU0/.codex/hooks.json" | tr -d ' ')"
assert_contains "C-15 [0 バイト] 撤去をスキップしたことを warn で知らせる" "$(last_out)" "撤去をスキップします"
assert_contains "C-15 [0 バイト] 残りの撤去を最後まで続ける" "$(last_out)" "削除完了 - Scripts"

HU2="$(make_codex_home uninstall-race)"
run_race "$HU2" uninstall
assert_eq "前提: [uninstall の競合] shim が他者の書き込みを挟んだ" "yes" "$([[ -e "$WORK/race.done" ]] && echo yes || echo no)"
assert_eq "C-15 [競合] uninstall は成功する" "0" "$(last_rc)"
assert_eq "C-15 [競合] 他者の追加が残る" "1" "$(race_added "$HU2/.codex/hooks.json")"
assert_eq "C-15 [競合] 自前 hook も残る（古い読み取りで書き込まない）" "$SELF_COUNT" "$(self_hook_count "$HU2/.codex/hooks.json")"
assert_eq "C-15 [競合] 退避（hooks.json.pre-uninstall.*）を作らない" "0" \
    "$(find "$HU2/.codex" -maxdepth 1 -name 'hooks.json.pre-uninstall.*' | wc -l | tr -d ' ')"
assert_contains "C-15 [競合] 撤去をスキップしたことを warn で知らせる" "$(last_out)" "撤去をスキップします"
assert_contains "C-15 [競合] 残りの撤去を最後まで続ける" "$(last_out)" "削除完了 - Scripts"

# --- settings.json を読めない・自前 hook が 0 本: 既存の自前 hook を撤去せず、書き込まずエラー ---
# settings.json の読み損ないで自前 hook を全部外すと、Codex のガードが黙ってすべて開く。撤去は uninstall の役目
for kind in broken empty nohooks claudeonly; do
    MS="$(make_mini_repo "settings-$kind")"
    case "$kind" in
        broken) printf '%s' '{"hooks": {broken' >"$MS/claude/settings.json" ;;
        empty) : >"$MS/claude/settings.json" ;;
        nohooks) printf '%s\n' '{"env":{}}' >"$MS/claude/settings.json" ;;
        # 自前 hook が Codex に写さない 2 本だけ。写す数は 0 なので、撤去せずに止まる（全部外すとガードが開く）
        claudeonly) printf '%s\n' '{"hooks":{"PreCompact":[{"hooks":[{"type":"command","command":"/Users/x/.claude/scripts/hook-precompact-keep.sh"}]}],"SessionStart":[{"hooks":[{"type":"command","command":"/Users/x/.claude/scripts/hook-compact-state.sh"}]}]}}' >"$MS/claude/settings.json" ;;
    esac
    HSJ="$(make_codex_home "settings-$kind")"
    cp -p "$HSJ/.codex/hooks.json" "$WORK/hsj.snapshot"
    run_setup_with "$MS/setup.sh" "$HSJ" install
    assert_eq "C-14 [settings.json: $kind] install は exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
    assert_eq "C-14 [settings.json: $kind] 既存の hooks.json を書き換えない（自前 hook を撤去しない）" "0" \
        "$(cmp -s "$WORK/hsj.snapshot" "$HSJ/.codex/hooks.json"; echo $?)"
    case "$kind" in
        nohooks|claudeonly) assert_contains "C-14 [settings.json: $kind] 撤去は uninstall の役目だと知らせる" "$(last_out)" "撤去は ./setup.sh uninstall の役目" ;;
        *) assert_contains "C-14 [settings.json: $kind] settings.json を読めないと知らせる" "$(last_out)" "を JSON のオブジェクトとして読めません" ;;
    esac
    assert_eq "C-14 [settings.json: $kind] ~/.codex に hooks.json.* の残骸を残さない" "0" \
        "$(find "$HSJ/.codex" -maxdepth 1 -name 'hooks.json.*' | wc -l | tr -d ' ')"
done
# hooks.json が無い ~/.codex でも、settings.json を読めなければ「作らない（rc=0）」で黙って終わらない
MS="$(make_mini_repo settings-broken-nojson)"
printf '%s' '{"hooks": {broken' >"$MS/claude/settings.json"
HSJ="$(new_home settings-broken-nojson)"
mkdir -p "$HSJ/.codex"
run_setup_with "$MS/setup.sh" "$HSJ" install
assert_eq "C-14 [settings.json: broken・hooks.json 無し] install は exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
assert_contains "C-14 [settings.json: broken・hooks.json 無し] settings.json を読めないと知らせる" "$(last_out)" "を JSON のオブジェクトとして読めません"

# --- AGENTS.md・CLAUDE.md: マーカーの並びが不正 → 書き込まずエラー ---
# 部分一致で判定すると、行の完全一致で読み飛ばす差し替えの awk と食い違い、BEGIN 以降を消すか誤った位置に追記する
for shape in noend endfirst endspace; do
    HE="$(make_codex_home "bad-$shape")"
    bad_marker_fixture "$shape" >"$HE/.codex/AGENTS.md"
    cp -p "$HE/.codex/AGENTS.md" "$WORK/he.snapshot"
    run_setup "$HE" install
    assert_eq "C-10 [$shape] 並びが不正な AGENTS.md は exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
    assert_eq "C-10 [$shape] 並びが不正な AGENTS.md は書き換えない" "0" "$(cmp -s "$WORK/he.snapshot" "$HE/.codex/AGENTS.md"; echo $?)"
    # 理由はパスと同じ 1 行で照合する（パスは成功時のログにも、「書き込まずに中断します」は他の失敗にも出る）
    assert_eq "C-10 [$shape] 失敗の理由（パスと「並びが不正」が同じ行に 1 件）" "1" "$(last_out | grep -F "$HE/.codex/AGENTS.md" | grep -cF 並びが不正)"

    HCB="$(new_home "claudemd-bad-$shape")"
    mkdir -p "$HCB/.claude"
    bad_marker_fixture "$shape" >"$HCB/.claude/CLAUDE.md"
    cp -p "$HCB/.claude/CLAUDE.md" "$WORK/hcb.snapshot"
    run_setup "$HCB" install
    assert_eq "C-11 [$shape] 並びが不正な CLAUDE.md は exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
    assert_eq "C-11 [$shape] 並びが不正な CLAUDE.md は書き換えない" "0" "$(cmp -s "$WORK/hcb.snapshot" "$HCB/.claude/CLAUDE.md"; echo $?)"
    assert_eq "C-11 [$shape] 失敗の理由（パスと「並びが不正」が同じ行に 1 件）" "1" "$(last_out | grep -F "$HCB/.claude/CLAUDE.md" | grep -cF 並びが不正)"
done

# --- 読めない AGENTS.md・CLAUDE.md: 並びの問題と取り違えず「読めません」で止め、中身を変えない ---
for target in codex claude; do
    HUR="$(make_codex_home "unreadable-$target")"
    mkdir -p "$HUR/.claude"
    printf '%s\n' '# my personal rules' 'be nice' >"$HUR/.claude/CLAUDE.md"
    case "$target" in codex) f="$HUR/.codex/AGENTS.md" cid=C-10 ;; claude) f="$HUR/.claude/CLAUDE.md" cid=C-11 ;; esac
    cp -p "$f" "$WORK/hur.snapshot"
    chmod 000 "$f"
    run_setup "$HUR" install
    chmod 600 "$f"
    assert_eq "$cid [読めない $(basename "$f")] install は exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
    assert_contains "$cid [読めない $(basename "$f")] 読めないことを知らせる" "$(last_out)" "を読めません"
    assert_not_contains "$cid [読めない $(basename "$f")] 並びの問題と取り違えない" "$(last_out)" "並びが不正"
    assert_eq "$cid [読めない $(basename "$f")] 中身を変えない" "0" "$(cmp -s "$WORK/hur.snapshot" "$f"; echo $?)"
done

# --- 追記のバイト形: 従来の追記と同じ（既存の中身・空行 1 行・BEGIN・中身・END）。dest の 5 状態で比べる ---
# 既存の追記のテストは先頭行・ブロック数・中身しか見ておらず、一時ファイル化で空行の数がずれても通す
expected_append() {  # $1=元のファイル（無ければ不在）, $2=BEGIN 行, $3=中身のファイル, $4=END 行 → 期待値
    { if [[ -f "$1" ]]; then cat "$1"; fi; echo ""; echo "$2"; cat "$3"; echo "$4"; }
}
write_dest_state() {  # $1=状態, $2=ファイル
    case "$1" in
        none) rm -f "$2" ;;
        empty) : >"$2" ;;
        nl) printf '%s\n' 'personal' >"$2" ;;
        nonl) printf '%s' 'personal' >"$2" ;;
        blank) printf '%s\n' 'personal' '' >"$2" ;;
    esac
}
for state in none empty nl nonl blank; do
    HAP="$(new_home "append-claude-$state")"
    mkdir -p "$HAP/.claude"
    write_dest_state "$state" "$HAP/.claude/CLAUDE.md"
    rm -f "$WORK/app.orig"; [[ -f "$HAP/.claude/CLAUDE.md" ]] && cp "$HAP/.claude/CLAUDE.md" "$WORK/app.orig"
    expected_append "$WORK/app.orig" "$GB" "$REPO_SHARED/global-rules.md" "$GE" >"$WORK/app.expected"
    (umask 022; run_setup "$HAP" install)
    assert_eq "C-11 [追記: $state] CLAUDE.md が HEAD と同じ形になる" "0" "$(cmp -s "$WORK/app.expected" "$HAP/.claude/CLAUDE.md"; echo $?)"
    if [[ "$state" == none ]]; then
        assert_eq "C-11 [追記: $state] 新規の CLAUDE.md の mode は umask に従う（022 なら 644）" "644" "$(stat -f %Lp "$HAP/.claude/CLAUDE.md" 2>/dev/null)"
    fi

    HAP="$(make_codex_home "append-codex-$state")"
    write_dest_state "$state" "$HAP/.codex/AGENTS.md"
    rm -f "$WORK/app.orig"; [[ -f "$HAP/.codex/AGENTS.md" ]] && cp "$HAP/.codex/AGENTS.md" "$WORK/app.orig"
    # 2 ブロック: 1 つ目の結果を元にして同じ式をもう 1 回当てる
    expected_append "$WORK/app.orig" "$GB" "$REPO_SHARED/global-rules.md" "$GE" >"$WORK/app.mid"
    expected_append "$WORK/app.mid" "$CB" "$REPO_ROOT/codex/codex-rules.md" "$CE" >"$WORK/app.expected"
    (umask 022; run_setup "$HAP" install)
    assert_eq "C-10 [追記: $state] AGENTS.md が HEAD と同じ形になる" "0" "$(cmp -s "$WORK/app.expected" "$HAP/.codex/AGENTS.md"; echo $?)"
    if [[ "$state" == none ]]; then
        assert_eq "C-10 [追記: $state] 新規の AGENTS.md の mode は umask に従う（022 なら 644）" "644" "$(stat -f %Lp "$HAP/.codex/AGENTS.md" 2>/dev/null)"
    fi
done

# --- 中身が改行で終わらない src: END を独立した行にし、2 回目の install も成功してバイト不変 ---
# END が src の最終行にくっつくと、2 回目の install で END が見つからず「並びが不正」になる
MNL="$(make_mini_repo src-nonl)"
printf '%s' "$(cat "$MNL/shared/global-rules.md")" >"$WORK/rules-nonl.md" && cp "$WORK/rules-nonl.md" "$MNL/shared/global-rules.md"
assert_eq "前提: mini repo の global-rules.md は改行で終わらない" "no" "$([[ -z "$(tail -c1 "$MNL/shared/global-rules.md")" ]] && echo yes || echo no)"
HNL="$(new_home src-nonl)"
run_setup_with "$MNL/setup.sh" "$HNL" install
cp "$HNL/.claude/CLAUDE.md" "$WORK/hnl.after1"
run_setup_with "$MNL/setup.sh" "$HNL" install
assert_eq "C-11 中身が改行で終わらない src でも、2 回目の install は成功する" "0" "$(last_rc)"
assert_eq "C-11 中身が改行で終わらない src でも、2 回目の install で CLAUDE.md は変わらない" "0" "$(cmp -s "$WORK/hnl.after1" "$HNL/.claude/CLAUDE.md"; echo $?)"

# --- AGENTS.md が dotfiles への symlink でも、リンクを通常ファイルに置き換えて壊さない ---
HSL="$(make_codex_home symlink)"
mkdir -p "$WORK/dotfiles"
mv "$HSL/.codex/AGENTS.md" "$WORK/dotfiles/AGENTS.md"
ln -s "$WORK/dotfiles/AGENTS.md" "$HSL/.codex/AGENTS.md"
run_setup "$HSL" install
run_setup "$HSL" install
assert_eq "C-10 AGENTS.md が symlink のとき、install 後も symlink のまま" "yes" "$([[ -L "$HSL/.codex/AGENTS.md" ]] && echo yes || echo no)"
assert_eq "C-10 symlink のリンク先に、ブロックが 1 つずつ入る（2 回 install しても重複しない）" "2" \
    "$(grep -c -F -e '<!-- BEGIN gamonges-prompt:' "$WORK/dotfiles/AGENTS.md")"

# --- 書き換えたファイルの mode を保つ（一時ファイルは mktemp の 0600 で作るので、写さないと変わる）---
HMO="$(make_codex_home mode)"
stale_self_group "$HMO/.codex/hooks.json"
chmod 600 "$HMO/.codex/hooks.json"
(umask 022; run_setup "$HMO" install)
assert_eq "前提: [mode] hooks.json を書き換えた（退避が 1 件ある）" "1" \
    "$(find "$HMO/.codex" -maxdepth 1 -name 'hooks.json.pre-install.*' | wc -l | tr -d ' ')"
assert_eq "C-13 hooks.json を書き換えても mode（600）を保つ" "600" "$(stat -f %Lp "$HMO/.codex/hooks.json")"
# 共通規約ブロックの中身を古くしてから 444 にする（2 回目の install が書いたことを、中身で確かめる）
perl -i -0pe 's/(<!-- BEGIN gamonges-prompt: skills 共通規約 -->\n)/$1(stale line)\n/' "$HMO/.codex/AGENTS.md"
assert_eq "前提: [mode] 共通規約ブロックを古くした" "1" "$(grep -c -F '(stale line)' "$HMO/.codex/AGENTS.md")"
chmod 444 "$HMO/.codex/AGENTS.md"
(umask 022; run_setup "$HMO" install)
assert_eq "C-10 mode が 444 の AGENTS.md への install は成功する" "0" "$(last_rc)"
assert_eq "C-10 mode が 444 の AGENTS.md の共通規約ブロックも最新に書き換わる" "0" \
    "$(diff <(block_of "$HMO/.codex/AGENTS.md" "$GB" "$GE") "$REPO_SHARED/global-rules.md" >/dev/null 2>&1; echo $?)"
assert_eq "C-10 AGENTS.md を書き換えても mode（444）を保つ" "444" "$(stat -f %Lp "$HMO/.codex/AGENTS.md")"
(umask 022; run_setup "$HMO" uninstall)
assert_eq "前提: [mode] uninstall が hooks.json を書き換えた（退避が 1 件ある）" "1" \
    "$(find "$HMO/.codex" -maxdepth 1 -name 'hooks.json.pre-uninstall.*' | wc -l | tr -d ' ')"
assert_eq "C-15 uninstall で hooks.json を書き換えても mode（600）を保つ" "600" "$(stat -f %Lp "$HMO/.codex/hooks.json")"

# --- symlink のリンク先が読み取り専用: 書けなかったことを返す（✓ を出して rc=0 で終わらない）---
HRO="$(new_home claudemd-readonly-link)"
mkdir -p "$HRO/.claude" "$WORK/ro-dotfiles"
{ printf '%s\n' 'my rules'; expected_append /nonexistent "$GB" "$REPO_SHARED/global-rules.md" "$GE"; } >"$WORK/ro-dotfiles/CLAUDE.md"
perl -i -0pe 's/(<!-- END gamonges-prompt: skills 共通規約 -->)/old body\n$1/' "$WORK/ro-dotfiles/CLAUDE.md"
chmod 444 "$WORK/ro-dotfiles/CLAUDE.md"
cp -p "$WORK/ro-dotfiles/CLAUDE.md" "$WORK/hro.snapshot"
ln -s "$WORK/ro-dotfiles/CLAUDE.md" "$HRO/.claude/CLAUDE.md"
run_setup "$HRO" install
chmod 644 "$WORK/ro-dotfiles/CLAUDE.md"
assert_eq "C-11 リンク先が読み取り専用の CLAUDE.md への install は exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
# 「✓ 共通規約…」で照合すると、~/.codex に既存ブロックのある HOME では AGENTS.md の行に当たる
assert_not_contains "C-11 書けなかった CLAUDE.md を「更新しました」と言わない" "$(last_out)" "CLAUDE.md の共通規約ブロックを更新しました"
assert_eq "C-11 読み取り専用のリンク先の中身は変わらない" "0" "$(cmp -s "$WORK/hro.snapshot" "$WORK/ro-dotfiles/CLAUDE.md"; echo $?)"
assert_eq "C-11 CLAUDE.md は symlink のまま" "yes" "$([[ -L "$HRO/.claude/CLAUDE.md" ]] && echo yes || echo no)"

# --- 生成元の無くなった生成物（agent の削除・改名）は install で消す。手書きは消さない ---
HO="$(make_codex_home orphan)"
printf '%s\n' "# generated-by: gamonges-prompt setup.sh — source: shared/agents/old/removed-agent.md — 手で編集しない" \
    'name = "removed-agent"' >"$HO/.codex/agents/removed-agent.toml"
run_setup "$HO" install
assert_eq "C-8 生成元の無くなった生成物（ヘッダつき）は install で削除される" "no" \
    "$([[ -e "$HO/.codex/agents/removed-agent.toml" ]] && echo yes || echo no)"
assert_eq "C-8 手書きの TOML は orphan 扱いで消さない" 'name = "custom-hand"' "$(head -1 "$HO/.codex/agents/custom-hand.toml")"

# --- hooks.json が無い ~/.codex: 自前の hook だけで新規に作る（退避は作らない）---
HNJ="$(new_home nohooksjson)"
mkdir -p "$HNJ/.codex"
run_setup "$HNJ" install
assert_eq "C-12 hooks.json が無くても install は成功する" "0" "$(last_rc)"
assert_eq "C-12 hooks.json が無ければ自前の hook 全件で新規に作る" "$SELF_COUNT" "$(self_hook_count "$HNJ/.codex/hooks.json" 2>/dev/null || echo 0)"
assert_eq "C-12 新規作成では退避を作らない" "0" "$(find "$HNJ/.codex" -maxdepth 1 -name 'hooks.json.pre-install.*' | wc -l | tr -d ' ')"

# --- /hooks の確認の案内: hooks.json を書き換えたときだけ出す ---
# Codex の信頼ハッシュはイベント名・matcher・hook 定義から作られ、スクリプトの中身を含まない（G-1。0.160.0 の
# hooks/src/engine/discovery.rs の hook_hash）。スクリプトの更新で案内すると、信頼が外れていないのに毎回鳴り、読まれなくなる
# 否定の照合は "/hooks" で行う（固有の文言で否定すると、別の文言で案内する実装でも 0 件になり、案内しないことを固定できない）。
# ~/.codex/hooks.json のパスの表示（/hooks.json）には当てない
assert_eq "C-12 hooks.json に書き込まない初回 install は、hook のスクリプトが全件新規でも /hooks を案内しない" "0" \
    "$(printf '%s\n' "$install_out" | grep -cE '/hooks([^.]|$)')"
MG="$(make_mini_repo guide)"
HGD="$(make_codex_home guide)"
run_setup_with "$MG/setup.sh" "$HGD" install
assert_eq "前提: 案内のテストの 1 回目の install は成功する" "0" "$(last_rc)"
printf '%s\n' '# changed' >>"$MG/shared/scripts/statusline.py"
run_setup_with "$MG/setup.sh" "$HGD" install
assert_eq "C-12 hook でないスクリプト（statusline.py）だけを更新した install は /hooks を案内しない" "0" \
    "$(last_out | grep -cE '/hooks([^.]|$)')"
printf '%s\n' '# changed' >>"$MG/shared/scripts/hook-block-tmp-commit.sh"
run_setup_with "$MG/setup.sh" "$HGD" install
assert_eq "前提: 自前 hook のスクリプトを更新した install は成功する" "0" "$(last_rc)"
assert_contains "前提: 自前 hook のスクリプトの更新が配置される（更新が届かないまま案内の有無を見ても空振りする）" \
    "$(tail -1 "$HGD/.claude/scripts/hook-block-tmp-commit.sh")" "# changed"
assert_eq "C-12 自前 hook が指すスクリプトだけを更新した install は /hooks を案内しない（信頼はスクリプトの中身に紐づかない）" "0" \
    "$(last_out | grep -cE '/hooks([^.]|$)')"
# install 済みの HOME で hooks.json だけを古くする（scripts は変わらないので、案内の理由は hooks.json の書き換えだけ）
jq '.hooks.UserPromptSubmit[0].hooks |= map(select(.command | contains("hook-detect-correction.sh") | not))' \
    "$HGD/.codex/hooks.json" >"$WORK/hgd.json" && cp "$WORK/hgd.json" "$HGD/.codex/hooks.json"
run_setup_with "$MG/setup.sh" "$HGD" install
assert_contains "C-13 hooks.json を書き換えた install は、末尾（最後の 10 行）で /hooks の確認を案内する" \
    "$(last_out | tail -10)" "/hooks を確認し"

# --- 段の失敗を集めて最後まで続行する。hooks.json の段を最初に置き、他の段の失敗でガードが入らないことを防ぐ ---
# hooks.json の無い ~/.codex で始め、hooks.json ができていることで hooks.json の段が走ったことを確かめる
stage_case() {  # $1=ケース名, $2=setup.sh, $3=HOME, $4=失敗一覧に出る段名
    run_setup_with "$2" "$3" install
    assert_eq "C-8 [$1] install は exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
    assert_eq "C-12 [$1] 他の段が失敗しても、hooks.json に自前 hook が全件入る" "$SELF_COUNT" \
        "$(self_hook_count "$3/.codex/hooks.json" 2>/dev/null || echo 0)"
    assert_eq "C-8 [$1] 失敗した段を一覧の行（- $4）で示す" "1" "$(last_out | grep -cxF "  - $4")"
    assert_not_contains "C-8 [$1] 完了メッセージを出さない" "$(last_out)" "セットアップが完了しました"
}
# agent の frontmatter に未知のキー（color:）がある。agents は実ディレクトリで持つ（make_mini_repo の shared/agents は
# 実 repo への symlink なので、そこに fixture を置かない）
MSA="$(make_mini_repo stage-agents)"
rm "$MSA/shared/agents" && mkdir -p "$MSA/shared/agents/x"
[[ -L "$MSA/shared/agents" ]] && { echo "fixture が実 repo への symlink のまま" >&2; exit 1; }
printf '%s\n' '---' 'name: bad' 'description: has an unknown key' 'color: red' '---' 'Body.' >"$MSA/shared/agents/x/bad.md"
HST="$(new_home stage-agents)"; mkdir -p "$HST/.codex"
stage_case "agent に未知のキー" "$MSA/setup.sh" "$HST" "Codex の agents"

HST="$(new_home stage-claudemd)"; mkdir -p "$HST/.codex" "$HST/.claude"
printf '%s\n' 'keep me' "$GB" 'half written' >"$HST/.claude/CLAUDE.md"
stage_case "CLAUDE.md に BEGIN しかない" "$SETUP" "$HST" "Claude の共通規約"

HST="$(new_home stage-skills)"; mkdir -p "$HST/.codex" "$HST/.agents"
ln -s "$WORK/no-such-dir" "$HST/.agents/skills"
stage_case "~/.agents/skills が壊れた symlink" "$SETUP" "$HST" "Codex の skills"

# 段の内部の失敗（関数の途中の set -e による中断）も集める。f || … の形で呼ぶと f の中の set -e が無効になり、黙って消える
HST="$(new_home stage-inner)"; mkdir -p "$HST/.codex"
: >"$HST/.codex/agents"
stage_case "~/.codex/agents が通常ファイル" "$SETUP" "$HST" "Codex の agents"

# --- AGENTS.md の 2 ブロックは写しに順に適用し、適用したブロックがすべて残るときだけ 1 回で置き換える ---
for order in nested crossed; do
    HNS="$(make_codex_home "two-blocks-$order")"
    case "$order" in
        nested) printf '%s\n' 'keep me' "$CB" 'c' "$GB" 'g' "$GE" "$CE" 'tail' ;;
        crossed) printf '%s\n' 'keep me' "$GB" 'g' "$CB" 'c' "$GE" "$CE" 'tail' ;;
    esac >"$HNS/.codex/AGENTS.md"
    cp -p "$HNS/.codex/AGENTS.md" "$WORK/hns.snapshot"
    run_setup "$HNS" install
    assert_eq "C-10 [$order] 2 ブロックが入れ子・交差の AGENTS.md は exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
    assert_eq "C-10 [$order] 2 ブロックが入れ子・交差の AGENTS.md は書き換えない" "0" "$(cmp -s "$WORK/hns.snapshot" "$HNS/.codex/AGENTS.md"; echo $?)"
done
# 中身のファイルが無いブロックは warn で飛ばし、後検査の対象にしない（「並びが不正」で失敗させない）
MNR="$(make_mini_repo no-codex-rules)"
rm "$MNR/codex/codex-rules.md"
HNR="$(make_codex_home no-codex-rules)"
run_setup_with "$MNR/setup.sh" "$HNR" install
assert_eq "C-10 読み替え表の中身のファイルが無くても install は成功する" "0" "$(last_rc)"
assert_contains "C-10 中身のファイルが無いことを warn で知らせる" "$(last_out)" "codex-rules.md がありません"
assert_eq "C-10 中身のファイルが無くても共通規約のブロックは入る" "1" "$(grep -c -F "$GB" "$HNR/.codex/AGENTS.md")"
# 適用するブロックが 1 つも無ければ dest に触れない（無かった CLAUDE.md を空で作らない）
MNG="$(make_mini_repo no-global-rules)"
rm "$MNG/shared/global-rules.md"
HNG="$(new_home no-global-rules)"
run_setup_with "$MNG/setup.sh" "$HNG" install
assert_eq "C-11 共通規約の中身のファイルが無ければ install は成功する" "0" "$(last_rc)"
assert_eq "C-11 共通規約の中身のファイルが無ければ CLAUDE.md を作らない" "no" "$([[ -e "$HNG/.claude/CLAUDE.md" ]] && echo yes || echo no)"

# --- Claude 側の CLAUDE.md のブロック: 関数化（install_marker_block）の後も従来どおり ---
HCL="$(new_home claudemd)"
mkdir -p "$HCL/.claude"
printf '%s\n' 'my claude personal rules' >"$HCL/.claude/CLAUDE.md"
run_setup "$HCL" install
assert_eq "C-11 CLAUDE.md の個人部分は残る" "my claude personal rules" "$(head -1 "$HCL/.claude/CLAUDE.md")"
assert_eq "C-11 CLAUDE.md に共通規約ブロックが 1 つ入る" "1" "$(grep -c -F '<!-- BEGIN gamonges-prompt: skills 共通規約 -->' "$HCL/.claude/CLAUDE.md")"
assert_eq "C-11 CLAUDE.md のブロックの中身が shared/global-rules.md と一致する" "0" \
    "$(diff <(block_of "$HCL/.claude/CLAUDE.md" '<!-- BEGIN gamonges-prompt: skills 共通規約 -->' '<!-- END gamonges-prompt: skills 共通規約 -->') "$REPO_SHARED/global-rules.md" >/dev/null 2>&1; echo $?)"
snap_claude_md="$(cat "$HCL/.claude/CLAUDE.md")"
run_setup "$HCL" install
assert_eq "C-11 2 回目の install で CLAUDE.md は変わらない（ブロックが重複しない）" "$snap_claude_md" "$(cat "$HCL/.claude/CLAUDE.md")"

# --- ~/.codex が無い HOME では Codex の処理を飛ばし、Claude 側の install は従来どおり成功する ---
HNC="$(new_home nocodex)"
run_setup "$HNC" install
assert_eq "C-16 ~/.codex が無くても install は成功する" "0" "$(last_rc)"
assert_contains "C-16 Codex への展開を省略したことを INFO で出す" "$(last_out)" "~/.codex が無いので Codex への展開を省略"
assert_eq "C-16 ~/.codex を作らない" "no" "$([[ -e "$HNC/.codex" ]] && echo yes || echo no)"
assert_eq "C-16 ~/.agents を作らない" "no" "$([[ -e "$HNC/.agents" ]] && echo yes || echo no)"
assert_count_eq "C-16 Claude 側の skills は配置される" "$EXPECTED_SKILLS" "$(find "$HNC/.claude/skills" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"

# --- status: [Codex] 節 ---
run_setup "$HC" status
assert_eq "C-17 status は成功する" "0" "$(last_rc)"
status_out="$(last_out)"
assert_contains "C-17 status に [Codex] 節がある" "$status_out" "[Codex]"
# 件数は install の結果と一致する（衝突の 2 件と手書きの 1 件が差になる）
assert_contains "C-17 status の Skills の件数が install 結果と一致する" "$status_out" "Skills: $((EXPECTED_SKILLS - 2))/${EXPECTED_SKILLS} 件リンク済み"
assert_contains "C-17 status の Agents の件数が install 結果と一致する" "$status_out" "Agents: $((EXPECTED_AGENTS - 1))/${EXPECTED_AGENTS} 件"
assert_contains "C-17 status の hooks.json の自前 hook の本数が実数と一致する" "$status_out" "自前の hook ${SELF_COUNT} 本"
# ~/.codex が無い HOME でも status は最後まで走る（bash 3.2 の空配列 + set -u で途中で落ちない）
run_setup "$HNC" status
assert_eq "C-17 ~/.codex が無い HOME でも status は成功する" "0" "$(last_rc)"
assert_contains "C-17 ~/.codex が無いことを status が示す" "$(last_out)" "~/.codex が存在しません"
# 並びが不正なブロックを「入っている」と出さない。両方のブロックの BEGIN を入れ、片方だけ END を欠く
# （BEGIN が 1 つだけだと、部分一致で数える実装でも「1/2 個」と出て否定の照合が通ってしまう）
HSB="$(make_codex_home status-bad)"
printf '%s\n' 'keep me' "$GB" 'a' "$GE" "$CB" 'b' >"$HSB/.codex/AGENTS.md"
run_setup "$HSB" status
assert_not_contains "C-17 並びが不正なブロックがあるとき、status は「ブロックが入っている」と出さない" "$(last_out)" "ブロックが入っている"
assert_contains "C-17 並びの不正を status が示す" "$(last_out)" "並びが不正"

# --- uninstall: 自分が置いたものだけを撤去し、他者のものを残す ---
# 別 worktree を指すリンク（自分のリンク）を 1 つ作っておく。完全一致だけで判定すると撤去できず、切れたリンクが残る
rm "$HC/.agents/skills/ask" && ln -s "$WORK/other-wt2/shared/skills/ask/" "$HC/.agents/skills/ask"
rm "$HC/.agents/skills/design" && ln -s "$WORK/other-wt2/claude/skills/design/" "$HC/.agents/skills/design"
run_setup "$HC" uninstall
assert_eq "C-15 Codex を含む uninstall は成功する" "0" "$(last_rc)"
assert_eq "C-15 自分の symlink（別 worktree を指すものを含む）は撤去される" "0" \
    "$(find "$HC/.agents/skills" -maxdepth 1 -type l ! -name grill | wc -l | tr -d ' ')"
assert_eq "C-15 同名の実ディレクトリ review は残る" "someone else" "$(cat "$HC/.agents/skills/review/SKILL.md" 2>/dev/null)"
assert_eq "C-15 other-tool は残る" "someone else" "$(cat "$HC/.agents/skills/other-tool/SKILL.md" 2>/dev/null)"
assert_eq "C-15 無関係なパスを指すリンク grill は残る" "$WORK/unrelated/grill/" "$(readlink "$HC/.agents/skills/grill" 2>/dev/null)"
assert_eq "C-15 生成ヘッダつきの TOML は撤去される" "0" \
    "$(grep -l '^# generated-by: gamonges-prompt setup.sh' "$HC/.codex/agents/"*.toml 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "C-15 手書きの TOML は残る" 'name = "custom-hand"' "$(head -1 "$HC/.codex/agents/custom-hand.toml")"
assert_eq "C-15 repo の agent と同名の手書き TOML も残る" 'description = "mine"' "$(sed -n 2p "$HC/.codex/agents/test-auditor.toml")"
assert_eq "C-15 AGENTS.md のブロックは撤去され、個人部分は残る" "# my personal rules
be nice" "$(grep -v '^$' "$HC/.codex/AGENTS.md")"
assert_eq "C-15 自前 hook は撤去される" "0" "$(self_hook_count "$HC/.codex/hooks.json")"
assert_eq "C-15 自前以外の hook（Orca・Muxy 相当）の相対的な並びは残る" \
    "$(echo "$positions_before" | jq -c '[.[] | .[3]]')" "$(non_self_positions "$HC/.codex/hooks.json" | jq -c '[.[] | .[3]]')"
assert_contains "C-15 uninstall は先頭の自前グループの除去で位置がずれるため、信頼し直しを案内する" "$(last_out)" "先頭の自前グループを取り除いたため"

# --- uninstall: マーカーの並びが不正なブロックは撤去しない（撤去の awk が BEGIN 以降を消すため）---
for shape in noend endfirst endspace; do
    HUE="$(make_codex_home "uninstall-$shape")"
    bad_marker_fixture "$shape" >"$HUE/.codex/AGENTS.md"
    mkdir -p "$HUE/.claude" && cp "$HUE/.codex/AGENTS.md" "$HUE/.claude/CLAUDE.md"
    cp -p "$HUE/.codex/AGENTS.md" "$WORK/hue.snapshot"
    run_setup "$HUE" uninstall
    assert_eq "C-15 [$shape] 並びが不正なブロックがあっても uninstall は成功する" "0" "$(last_rc)"
    assert_eq "C-15 [$shape] ~/.codex/AGENTS.md を uninstall は書き換えない" "0" "$(cmp -s "$WORK/hue.snapshot" "$HUE/.codex/AGENTS.md"; echo $?)"
    assert_eq "C-11 [$shape] ~/.claude/CLAUDE.md を uninstall は書き換えない" "0" "$(cmp -s "$WORK/hue.snapshot" "$HUE/.claude/CLAUDE.md"; echo $?)"
    assert_contains "C-15 [$shape] 撤去しなかったことを warn で知らせる" "$(last_out)" "撤去せずに残します"
done

# --- install → uninstall で AGENTS.md・CLAUDE.md がバイト単位で元に戻る（追記で足した空行も撤去する）---
# 空行を落として比べると、往復のたびに BEGIN の直前の空行が積み上がる回帰を通してしまう
HRT="$(make_codex_home roundtrip)"
mkdir -p "$HRT/.claude"
printf '%s\n' '# my personal rules' 'be nice' '' >"$HRT/.codex/AGENTS.md"
cp "$HRT/.codex/AGENTS.md" "$HRT/.claude/CLAUDE.md"
cp -p "$HRT/.codex/AGENTS.md" "$WORK/hrt.snapshot"
run_setup "$HRT" install
assert_eq "前提: 往復の fixture に install で 2 ブロックが入った" "2" "$(grep -c -F -e '<!-- BEGIN gamonges-prompt:' "$HRT/.codex/AGENTS.md")"
run_setup "$HRT" uninstall
assert_eq "C-15 install → uninstall で AGENTS.md がバイト単位で元に戻る" "0" "$(cmp -s "$WORK/hrt.snapshot" "$HRT/.codex/AGENTS.md"; echo $?)"
assert_eq "C-11 install → uninstall で CLAUDE.md がバイト単位で元に戻る" "0" "$(cmp -s "$WORK/hrt.snapshot" "$HRT/.claude/CLAUDE.md"; echo $?)"

# ===========================================================================
# C-24〜C-28: verify-skills.sh の Codex 検査（check 8・10・11・12）と対称性 check（7(1)）
# ===========================================================================
echo "== C-24〜C-28: verify-skills.sh の Codex 検査 =="

# verify の出力から、見出し「== check <番号>:」から次の見出しまでを切り出す（色コードは落とす）。
# 「該当の check だけが fail / warn になる」ことを見るため、check ごとに分けて判定する
verify_run() {  # $1=HOME, $2=verify のパス（既定は repo のもの）→ 出力。終了コードは $WORK/verify.rc
    # $(...) の代入の後の PIPESTATUS は内側のパイプラインを指さないので、終了コードは内側で書く
    local out
    out="$({ HOME="$1" bash "${2:-$REPO_SHARED/scripts/verify-skills.sh}" 2>&1; echo "$?" >"$WORK/verify.rc"; } | LC_ALL=C sed 's/\x1b\[[0-9;]*m//g')"
    printf '%s' "$out"
}
verify_section() {  # $1=出力, $2=check の番号（7(1) 等を含む）
    printf '%s\n' "$1" | awk -v n="$2" '
        /^== check / { on = (index($0, "== check " n ":") == 1) }
        on { print }'
}
count_tag() {  # $1=テキスト, $2=[WARN] / [FAIL] / [PASS]
    printf '%s\n' "$1" | grep -c -F -e "$2" || true
}

# config.toml の信頼キー（実機と同じ形式）を、hooks.json の自前 hook の位置から独立に組み立てる。
# 形式: [hooks.state."<hooks.json の絶対パス>:<event の snake_case>:<グループ index>:<hook index>"]
make_trust_toml() {  # $1=hooks.json, $2=出力する config.toml
    jq -r --arg path "$1" '
        def snake: gsub("(?<a>[a-z])(?<b>[A-Z])"; "\(.a)_\(.b)") | ascii_downcase;
        .hooks | to_entries[] | .key as $e | .value | to_entries[] | .key as $g
        | .value.hooks | to_entries[]
        | select((.value.command // "") | contains("/.claude/scripts/"))
        | "[hooks.state.\"\($path):\($e | snake):\($g):\(.key)\"]\ntrusted_hash = \"sha256:test\"\n"' "$1" >"$2"
}

# 健全な状態（install 直後 + 信頼済み）を作る。衝突の review・grill は実機と同じく残る
make_verify_home() {  # $1=名前 → HOME のパス
    local h
    h="$(make_codex_home "v-$1")"
    # repo の agent と同名の手書き TOML は、install が skip する意図的な衝突（setup 側のテストで検査済み）。
    # 健全な状態では外す。残すと check 10 が（正しく）warn して、「健全」の検査にならない
    rm "$h/.codex/agents/test-auditor.toml"
    HOME="$h" bash "$SETUP" install >/dev/null 2>&1
    make_trust_toml "$h/.codex/hooks.json" "$h/.codex/config.toml"
    echo "$h"
}

HV="$(make_verify_home ok)"
assert_eq "前提: verify 用の fixture の hooks.json に自前 hook が settings.json と同数ある（抽出が 0 件だと「1 本消した」を検出できないまま pass する）" "$SELF_COUNT" "$(self_hook_count "$HV/.codex/hooks.json")"
assert_eq "前提: 組み立てた信頼キーが自前 hook の数と一致する" "$SELF_COUNT" "$(grep -c '^\[hooks\.state\.' "$HV/.codex/config.toml")"

out="$(verify_run "$HV")"
rc_ok="$(cat "$WORK/verify.rc")"
sec8="$(verify_section "$out" 8)"; sec10="$(verify_section "$out" 10)"; sec11="$(verify_section "$out" 11)"; sec12="$(verify_section "$out" 12)"
assert_eq "健全な状態: verify は fail なしで終わる（衝突の review・grill は warn で fail にしない）" "0" "$rc_ok"
assert_eq "C-24 健全: check 8 に fail が無い" "0" "$(count_tag "$sec8" '[FAIL]')"
assert_contains "C-24 健全: 衝突した review を check 8 が warn で知らせる" "$sec8" "review"
assert_contains "C-24 健全: 他者のリンクに当たった grill を check 8 が warn で知らせる" "$sec8" "grill"
assert_eq "C-25 健全: check 10（TOML の同期）に warn・fail が無い" "0" "$(( $(count_tag "$sec10" '[WARN]') + $(count_tag "$sec10" '[FAIL]') ))"
assert_positive "C-25 健全: check 10 が実際に走った（見出しを切り出せている。空振りで通っていない）" "$(count_tag "$sec10" '[PASS]')"
assert_eq "C-26 健全: check 11（AGENTS.md）に warn・fail が無い" "0" "$(( $(count_tag "$sec11" '[WARN]') + $(count_tag "$sec11" '[FAIL]') ))"
assert_positive "C-26 健全: check 11 が実際に走った" "$(count_tag "$sec11" '[PASS]')"
assert_eq "C-27 健全: check 12（hooks.json の位置と信頼）に warn・fail が無い" "0" "$(( $(count_tag "$sec12" '[WARN]') + $(count_tag "$sec12" '[FAIL]') ))"
assert_positive "C-27 健全: check 12 が実際に走った" "$(count_tag "$sec12" '[PASS]')"
# check 2(b): 既定の入力が tmp/context.md の skill が入口の正典を参照しているか。grill・revise の
# 「./tmp/plan.md → ./tmp/context.md」の書き方を誤検出しないことも、この健全なケースで見る
sec2b="$(verify_section "$out" '2(b)')"
assert_eq "C-30 健全: check 2(b)（入口の正典の参照）に fail が無い" "0" "$(count_tag "$sec2b" '[FAIL]')"
assert_positive "C-30 健全: check 2(b) が実際に走った" "$(count_tag "$sec2b" '[PASS]')"
# 入口を持つ skill の代表（ask）が対象に入っていること。対象が 0 件でも pass する実装や、文言の言い換えで
# 入口を持つ skill が対象から黙って外れる回帰を捕まえる（全件の名前の書き写しはしない）
assert_contains "C-30 健全: check 2(b) の対象に入口を持つ skill（ask）が入っている" \
    "$(printf '%s\n' "$sec2b" | grep -F '[PASS]')" "ask"

# --- C-8: 実物の判定役 test-auditor の TOML は read-only で、preload の指示を持つ ---
# 35 件の集計に埋もれると、判定役が書き込める agent で動く（read-only の取り違え）・基準なしで判定する回帰を見逃す
ta_toml="$HV/.codex/agents/test-auditor.toml"
assert_eq "C-8 実物の test-auditor.toml は sandbox_mode = read-only" "1" "$(grep -c -F 'sandbox_mode = "read-only"' "$ta_toml")"
assert_contains "C-8 実物の test-auditor.toml の本文の先頭で test-audit の SKILL.md を読ませる" \
    "$(grep '^developer_instructions = ' "$ta_toml")" "~/.agents/skills/test-audit/SKILL.md を読む"

# --- C-25: TOML を 1 件古くする → check 10 だけが warn ---
HT="$(make_verify_home toml)"
printf '%s\n' '# edited by hand' >>"$HT/.codex/agents/architect-reviewer.toml"
out="$(verify_run "$HT")"
assert_eq "C-25 TOML を 1 件古くすると check 10 が warn を 1 件にまとめて出す" "1" "$(count_tag "$(verify_section "$out" 10)" '[WARN]')"
assert_contains "C-25 warn は ./setup.sh install を案内する（install 待ちの扱い）" "$(verify_section "$out" 10)" "./setup.sh install"
assert_eq "C-25 他の Codex check（11・12）は増えない" "0" "$(( $(count_tag "$(verify_section "$out" 11)" '[WARN]') + $(count_tag "$(verify_section "$out" 12)" '[WARN]') ))"
assert_eq "C-25 TOML のずれは fail にしない" "0" "$(cat "$WORK/verify.rc")"

HT2="$(make_verify_home toml2)"
printf '%s\n' '# edited by hand' >>"$HT2/.codex/agents/architect-reviewer.toml"
rm "$HT2/.codex/agents/api-designer.toml"
out="$(verify_run "$HT2")"
assert_eq "C-25 古い TOML が複数（差分 1 件・未配置 1 件）でも、check 10 は warn を 1 件にまとめる（件数分は出さない）" "1" "$(count_tag "$(verify_section "$out" 10)" '[WARN]')"
assert_contains "C-25 まとめた warn が件数（2 件）を示す" "$(verify_section "$out" 10)" "2 件"

# --- C-26: ブロックを消す・ブロックの中身が古い → check 11 が warn（サイズの上限は下の境界のテスト）---
HB2="$(make_verify_home block)"
awk -v b='<!-- BEGIN gamonges-prompt: codex 読み替え表 -->' -v e='<!-- END gamonges-prompt: codex 読み替え表 -->' '$0 == b { skip = 1 } !skip { print } $0 == e { skip = 0 }' \
    "$HB2/.codex/AGENTS.md" >"$WORK/agents-noblock.md" && cp "$WORK/agents-noblock.md" "$HB2/.codex/AGENTS.md"
out="$(verify_run "$HB2")"
assert_eq "C-26 読み替え表のブロックを消すと check 11 が warn" "1" "$(count_tag "$(verify_section "$out" 11)" '[WARN]')"

# ブロックの中身が古い（取り込み機能が上書きした・install 待ち）。ブロックは在るので、見出しの有無だけでは検知できない
HBS="$(make_verify_home stale-block)"
perl -i -0pe 's/(<!-- BEGIN gamonges-prompt: skills 共通規約 -->\n)/$1(stale line injected by something else)\n/' "$HBS/.codex/AGENTS.md"
assert_eq "前提: 共通規約ブロックに 1 行足した（見出しは残っている）" "1" "$(grep -c -F 'stale line injected' "$HBS/.codex/AGENTS.md")"
out="$(verify_run "$HBS")"
assert_eq "C-26 ブロックの中身が古いと check 11 が warn（見出しが在るだけでは通さない）" "1" "$(count_tag "$(verify_section "$out" 11)" '[WARN]')"
assert_contains "C-26 warn は中身が一致しないブロックを名指しする" "$(verify_section "$out" 11)" "共通規約"

# 並びが不正（END が BEGIN より前）なブロックは install では直らない（install は書き込まずに失敗する）ので、
# その行で install を案内しない。もう片方のブロックの行の案内に当たらないよう、「共通規約」の行に絞る
HBO="$(make_verify_home bad-order)"
awk -v b="$GB" -v e="$GE" '$0 == e { next } $0 == b { print e } { print }' "$HBO/.codex/AGENTS.md" >"$WORK/agents-badorder.md" \
    && cp "$WORK/agents-badorder.md" "$HBO/.codex/AGENTS.md"
out="$(verify_run "$HBO")"
line11="$(verify_section "$out" 11 | grep -F 共通規約)"
assert_contains "C-26 並びが不正なブロックは check 11 が「並びが不正」と warn する" "$line11" "並びが不正"
assert_not_contains "C-26 並びが不正なブロックの warn は ./setup.sh install を案内しない" "$line11" "./setup.sh install"


# --- C-27 (a): hooks.json から 1 本消す / 自前グループを末尾へ移す → check 12 が warn ---
HH1="$(make_verify_home hook1)"
jq '.hooks.UserPromptSubmit[0].hooks |= map(select(.command | contains("hook-detect-correction.sh") | not))' \
    "$HH1/.codex/hooks.json" >"$WORK/hh1.json" && cp "$WORK/hh1.json" "$HH1/.codex/hooks.json"
assert_eq "前提: 1 本消した fixture の自前 hook は 1 本少ない" "$((SELF_COUNT - 1))" "$(self_hook_count "$HH1/.codex/hooks.json")"
out="$(verify_run "$HH1")"
assert_positive "C-27(a) 自前 hook を 1 本消すと check 12 が warn を出す" "$(count_tag "$(verify_section "$out" 12)" '[WARN]')"
assert_contains "C-27(a) warn は消えたイベントを名指しする" "$(verify_section "$out" 12)" "UserPromptSubmit"

HH2="$(make_verify_home hook2)"
jq '.hooks.PreToolUse |= (.[2:] + .[0:2])' "$HH2/.codex/hooks.json" >"$WORK/hh2.json" && cp "$WORK/hh2.json" "$HH2/.codex/hooks.json"
assert_eq "前提: 自前グループを末尾へ移した fixture も自前 hook は全件（消していないので件数では分からない）" "$SELF_COUNT" "$(self_hook_count "$HH2/.codex/hooks.json")"
out="$(verify_run "$HH2")"
assert_positive "C-27(a) 自前グループを末尾へ移すと（位置がずれて信頼が外れる）check 12 が warn を出す" "$(count_tag "$(verify_section "$out" 12)" '[WARN]')"
assert_contains "C-27(a) warn は PreToolUse を名指しする" "$(verify_section "$out" 12)" "PreToolUse"

# --- C-27 (b): 信頼キーの欠落。1 件だけ消すと、その 1 件だけが warn になる（全件を「存在」と判定する方向の誤りも捕まえる）---
HK="$(make_verify_home key)"
# [hooks.state."…"] の直後の trusted_hash 行も消す（見出しだけを消すと孤立した行が残る）
awk '/:user_prompt_submit:0:1"\]/ { getline; next } { print }' "$HK/.codex/config.toml" >"$WORK/cfg-missing.toml"
cp "$WORK/cfg-missing.toml" "$HK/.codex/config.toml"
assert_eq "前提: 1 件消した config.toml の信頼キーは 1 件少ない" "$((SELF_COUNT - 1))" "$(grep -c '^\[hooks\.state\.' "$HK/.codex/config.toml")"
out="$(verify_run "$HK")"
sec12="$(verify_section "$out" 12)"
assert_eq "C-27(b) 信頼キーを 1 件消すと、その 1 件だけが warn になる" "1" "$(count_tag "$sec12" '[WARN]')"
assert_contains "C-27(b) warn の文面に UserPromptSubmit が出る" "$sec12" "UserPromptSubmit"
assert_contains "C-27(b) warn の文面にグループと hook の位置 0:1 が出る" "$sec12" "0:1"
assert_contains "C-27(b) warn は /hooks で信頼し直すことを案内する" "$sec12" "/hooks"

# --- C-27: 形の崩れた hooks.json でも check 12 は途中で止まらずに warn する ---
# 自前 hook の列挙を jq のプロセス置換で読むと、jq が途中で失敗しても見えず、そこまでの行だけを検査して PASS に見える
drop_session_start_key() {  # $1=HOME。SessionStart の自前 hook（0:0）の信頼キーを消す
    awk '/:session_start:0:0"\]/ { getline; next } { print }' "$1/.codex/config.toml" >"$WORK/cfg-ss.toml" \
        && cp "$WORK/cfg-ss.toml" "$1/.codex/config.toml"
}
# hooks を持たないグループが先頭のイベントにある: 後ろの SessionStart の信頼キーまで検査が届く
HH1="$(make_verify_home hookless-group)"
jq '.hooks.UserPromptSubmit += [{matcher: "x"}]' "$HH1/.codex/hooks.json" >"$WORK/hh1.json" && cp "$WORK/hh1.json" "$HH1/.codex/hooks.json"
drop_session_start_key "$HH1"
assert_contains "C-27 hooks の無いグループがあっても、後ろのイベントの信頼キーまで検査する" "$(verify_section "$(verify_run "$HH1")" 12)" "SessionStart 0:0"
# グループが文字列: 列挙が失敗したことを warn で知らせる（黙って一部だけを検査しない）
HH2="$(make_verify_home string-group)"
jq '.hooks.PreToolUse += ["oops"]' "$HH2/.codex/hooks.json" >"$WORK/hh2.json" && cp "$WORK/hh2.json" "$HH2/.codex/hooks.json"
assert_contains "C-27 グループが文字列の hooks.json は、自前 hook を列挙できないと warn する" "$(verify_section "$(verify_run "$HH2")" 12)" "列挙できません"
# 0 バイト・値が 2 つ: install は書き込まずに失敗するので、install だけを案内しない
for bad in zero two-values; do
    HH3="$(make_verify_home "hooks-$bad")"
    case "$bad" in zero) : >"$HH3/.codex/hooks.json" ;; two-values) printf '%s\n' '[] {}' >"$HH3/.codex/hooks.json" ;; esac
    sec12="$(verify_section "$(verify_run "$HH3")" 12)"
    assert_contains "C-27 [$bad] 空・オブジェクトでない hooks.json を warn する" "$sec12" "空か、JSON のオブジェクトではありません"
    assert_contains "C-27 [$bad] install だけでは直らないので、退避して消す手順も案内する" "$sec12" "退避して消してから"
done
# 他者の null・空配列のイベント（先頭に null）: 列挙を止めず、自前 hook の信頼キーの検査が走る
HH4="$(make_verify_home null-event)"
jq '{hooks: ({Notification: null} + .hooks | .Stop = [])}' "$HH4/.codex/hooks.json" >"$WORK/hh4.json" && cp "$WORK/hh4.json" "$HH4/.codex/hooks.json"
drop_session_start_key "$HH4"
sec12="$(verify_section "$(verify_run "$HH4")" 12)"
assert_not_contains "C-27 他者の null・空配列のイベントで列挙を止めない" "$sec12" "列挙できません"
assert_contains "C-27 他者の null のイベントがあっても、自前 hook の信頼キーを検査する" "$sec12" "SessionStart 0:0"
# 自前 hook が 0 件（settings.json の hooks を消した repo・hooks の空な hooks.json）: 何も検査せずに PASS しない
MNH="$(make_mini_repo settings-nohooks-v)"
printf '%s\n' '{"env":{}}' >"$MNH/claude/settings.json"
HNH="$(make_verify_home settings-nohooks)"
sec12="$(verify_section "$(verify_run "$HNH" "$MNH/shared/scripts/verify-skills.sh")" 12)"
assert_positive "C-27 settings.json に自前 hook が無ければ check 12 が warn する" "$(count_tag "$sec12" '[WARN]')"
assert_eq "C-27 settings.json に自前 hook が無ければ check 12 は PASS しない" "0" "$(count_tag "$sec12" '[PASS]')"
HH5="$(make_verify_home empty-hooks)"
printf '%s\n' '{"hooks":{}}' >"$HH5/.codex/hooks.json"
sec12="$(verify_section "$(verify_run "$HH5")" 12)"
assert_contains "C-27 hooks.json に自前 hook が 1 件も無ければ warn する" "$sec12" "自前 hook が 1 件もありません"
assert_eq "C-27 hooks.json に自前 hook が 1 件も無ければ check 12 は PASS しない" "0" "$(count_tag "$sec12" '[PASS]')"

# 読めない ~/.codex/AGENTS.md・config.toml でも、verify は set -euo pipefail で途中で落ちずに次の check・集計まで走る
# （「読めません」を warn した直後のサイズの計算・信頼キーの読み取りで落ちると、後ろの check と集計が出ない）
HUV="$(make_verify_home unreadable-files)"
chmod 000 "$HUV/.codex/AGENTS.md"
out="$(verify_run "$HUV")"
chmod 600 "$HUV/.codex/AGENTS.md"
assert_contains "C-26 読めない AGENTS.md を check 11 が warn する" "$(verify_section "$out" 11)" "を読めません"
assert_contains "C-26 読めない AGENTS.md でも verify は check 12 まで走る" "$out" "== check 12"
chmod 000 "$HUV/.codex/config.toml"
out="$(verify_run "$HUV")"
chmod 600 "$HUV/.codex/config.toml"
assert_contains "C-27 読めない config.toml を check 12 が warn する" "$(verify_section "$out" 12)" "config.toml を読めません"
# 権限の問題を、信頼が外れた問題として案内しない（信頼キーの検査を飛ばさないと、自前 hook の全件に出る）
assert_not_contains "C-27 読めない config.toml を「信頼が見つかりません」と取り違えない" "$(verify_section "$out" 12)" "信頼が config.toml に見つかりません"
assert_eq "C-27 読めない config.toml でも verify は末尾の集計まで走る" "1" \
    "$(printf '%s\n' "$out" | grep -cE 'check\(s\) failed|All checks passed|Passed with [0-9]+ warning')"

# --- C-24: ~/.agents/skills/<name> が別 worktree 相当を指す（自分のリンク）→ fail / 無関係なパス → warn ---
HW="$(make_verify_home worktree)"
rm "$HW/.agents/skills/ask" && ln -s "$WORK/other-wt3/shared/skills/ask/" "$HW/.agents/skills/ask"
out="$(verify_run "$HW")"
sec8="$(verify_section "$out" 8)"
assert_eq "C-24 自分のリンクだが今のチェックアウトを指していない skill があると check 8 が fail" "1" "$(count_tag "$sec8" '[FAIL]')"
assert_contains "C-24 fail は該当の skill（ask）を名指しする" "$sec8" "ask"
assert_eq "C-24 fail があれば verify は exit 1" "1" "$(cat "$WORK/verify.rc")"

HW2="$(make_verify_home worktree-old)"
rm "$HW2/.agents/skills/design" && ln -s "$WORK/other-wt3/claude/skills/design/" "$HW2/.agents/skills/design"
out="$(verify_run "$HW2")"
assert_eq "C-24 旧 claude/skills を指す自分のリンクも、今のチェックアウトを指していなければ check 8 が fail" "1" "$(count_tag "$(verify_section "$out" 8)" '[FAIL]')"
assert_contains "C-24 fail は該当の skill（design）を名指しする" "$(verify_section "$out" 8)" "design"

# 実在する別の repo を指すリンクは他者として warn する（自分のリンクと誤判定して fail にしない）。verify は set -u なので、
# is_own_skill_link の呼び出しが repo のルートを渡し忘れると、verify ごと異常終了する
HVO="$(make_verify_home other-repo-link)"
git_init "$WORK/other-repo"
mkdir -p "$WORK/other-repo/shared/skills/ask"
rm "$HVO/.agents/skills/ask" && ln -s "$WORK/other-repo/shared/skills/ask/" "$HVO/.agents/skills/ask"
out="$(verify_run "$HVO")"
assert_contains "C-24 実在する別の repo を指すリンクは check 8 が他者のリンクとして示す" "$(verify_section "$out" 8)" "foreign: ask"
assert_contains "C-24 実在する別の repo を指すリンクがあっても verify は最後の check まで走る" "$out" "== check 12"
# 実在する別のチェックアウト（worktree）を指す自分のリンクは、他者ではなく「今のチェックアウトを指していない」として示す。
# repo のルートを渡し忘れると git の比較ができず、他者（foreign）に化ける（$3 の参照は $(...) の中なので、
# set -u でも verify は止まらない）。git にした mini repo（MOWN）とその worktree を使う
HVW="$(new_home v-own-wt)"
mkdir -p "$HVW/.codex" "$HVW/.agents/skills"
ln -s "$WORK/own-wt/shared/skills/adr/" "$HVW/.agents/skills/adr"
out="$(verify_run "$HVW" "$MOWN/shared/scripts/verify-skills.sh")"
assert_contains "C-24 実在する別 worktree を指す自分のリンクは、check 8 が今のチェックアウトを指していないと示す" "$(verify_section "$out" 8)" "wrong: adr"

# --- ~/.codex が無い HOME では Codex の check を飛ばす（INFO）---
HX="$(new_home v-nocodex)"
HOME="$HX" bash "$SETUP" install >/dev/null 2>&1
out="$(verify_run "$HX")"
for n in 8 10 11 12; do
    assert_contains "~/.codex が無いと check ${n} は省略される" "$(verify_section "$out" "$n")" "省略"
done
assert_eq "~/.codex が無くても verify は Codex のために fail しない" "0" "$(cat "$WORK/verify.rc")"

# --- C-29: check 13（Codex の版が、前提を確かめた版と同じか）---
# 信頼ハッシュの作り方・apply_patch の文法は、特定の版のソースとバイナリで確かめた前提。版が上がっても何も失敗しない
# ので、verify が知らせる。実機の codex の版に左右されないよう、版を返す偽の codex を PATH の先頭に置く
VERIFIED_CODEX="$(tr -d '[:space:]' <"$REPO_ROOT/codex/verified-codex-version" 2>/dev/null)"
assert_eq "前提: codex/verified-codex-version に x.y.z の版がある" "1" \
    "$([[ "$VERIFIED_CODEX" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && echo 1 || echo 0)"
fake_codex() {  # $1=ディレクトリ, $2=--version の出力（空なら何も出さずに失敗する codex）
    mkdir -p "$1"
    if [[ -n "$2" ]]; then
        printf '#!/bin/sh\necho "%s"\n' "$2" >"$1/codex"
    else
        printf '#!/bin/sh\nexit 1\n' >"$1/codex"
    fi
    chmod +x "$1/codex"
}
HVC="$(make_verify_home codexver)"
fake_codex "$WORK/fc-same" "codex-cli $VERIFIED_CODEX"
sec13="$(verify_section "$(PATH="$WORK/fc-same:$PATH" verify_run "$HVC")" 13)"
assert_positive "C-29 確かめた版と同じなら check 13 は pass" "$(count_tag "$sec13" '[PASS]')"
assert_eq "C-29 確かめた版と同じなら check 13 は warn を出さない" "0" "$(count_tag "$sec13" '[WARN]')"

fake_codex "$WORK/fc-new" "codex-cli 9.9.9"
out="$(PATH="$WORK/fc-new:$PATH" verify_run "$HVC")"
sec13="$(verify_section "$out" 13)"
assert_eq "C-29 版が上がっても verify は fail にしない（前提の確認待ちは warn）" "0" "$(cat "$WORK/verify.rc")"
assert_positive "C-29 版が違えば check 13 は warn を出す" "$(count_tag "$sec13" '[WARN]')"
assert_contains "C-29 warn は今の版を示す" "$sec13" "9.9.9"
assert_contains "C-29 warn は前提を確かめた版を示す" "$sec13" "$VERIFIED_CODEX"
assert_contains "C-29 warn は確かめる中身（信頼ハッシュの作り方）を示す" "$sec13" "hook_hash"
assert_contains "C-29 warn は確かめた後に更新するファイルを示す" "$sec13" "codex/verified-codex-version"

fake_codex "$WORK/fc-broken" ""
sec13="$(verify_section "$(PATH="$WORK/fc-broken:$PATH" verify_run "$HVC")" 13)"
assert_positive "C-29 codex の版を読めなければ check 13 は warn を出す（黙って pass しない）" "$(count_tag "$sec13" '[WARN]')"

# codex が PATH に無い（~/.codex だけがある）: 版を比べようがないので省略を知らせ、warn にしない。
# 今の PATH の実行ファイルを codex だけ除いてリンクする（使うコマンドを列挙すると、verify が別のコマンドを
# 使い始めたときに途中で止まり、check 13 まで届かないまま「省略を知らせない」で落ちる）
NOCODEX_BIN="$WORK/nocodex-bin"
mkdir -p "$NOCODEX_BIN"
IFS=: read -r -a path_dirs <<<"$PATH"
for d in "${path_dirs[@]}"; do
    [[ -d "$d" ]] || continue
    for f in "$d"/*; do
        n="${f##*/}"
        [[ "$n" == codex || -e "$NOCODEX_BIN/$n" || ! -x "$f" || -d "$f" ]] && continue
        ln -s "$f" "$NOCODEX_BIN/$n"
    done
done
assert_eq "前提: codex を除いた PATH では codex が見つからない" "no" "$(PATH="$NOCODEX_BIN" command -v codex >/dev/null 2>&1 && echo yes || echo no)"
sec13="$(verify_section "$(PATH="$NOCODEX_BIN" verify_run "$HVC")" 13)"
assert_contains "C-29 codex が無ければ check 13 は省略を知らせる" "$sec13" "codex コマンドが見つからない"
assert_eq "C-29 codex が無ければ check 13 は warn を出さない" "0" "$(count_tag "$sec13" '[WARN]')"

# --- C-28 / 7(1): decide_ask_or_deny の対称性。repo の複製（mini repo）の hook を壊して見る ---
HM1="$(new_home v-sym-ok)"
MINI="$(make_mini_repo ok)"
out="$(verify_run "$HM1" "$MINI/shared/scripts/verify-skills.sh")"
sec7="$(verify_section "$out" '7(1)')"
assert_positive "C-28 健全: check 7(1) が実際に走った（見出しを切り出せている）" "$(count_tag "$sec7" '[PASS]')"
assert_eq "C-28 健全: check 7(1) に warn が無い（ask を返す 3 本すべてに decide_ask_or_deny があり、直書きの ask が無い）" "0" "$(count_tag "$sec7" '[WARN]')"

# 「自分のリンク」の判定パターンが setup.sh と verify で食い違う（片方だけ直した）
MINI4="$(make_mini_repo pattern)"
perl -i -pe 's#\*/claude/skills/"\$2"\|\*/claude/skills/"\$2"/\)#*/claude/skills/"\$2"|*/other/skills/"\$2"/)#' "$MINI4/setup.sh"
assert_eq "前提: mini repo の setup.sh のパターンを書き換えられた" "1" "$(grep -c -F '*/other/skills/' "$MINI4/setup.sh")"
out="$(verify_run "$HM1" "$MINI4/shared/scripts/verify-skills.sh")"
assert_contains "C-28 「自分のリンク」の判定パターンの食い違いを check 7(1) が warn" "$(verify_section "$out" '7(1)')" "判定パターン"

MINI2="$(make_mini_repo nofunc)"
perl -i -0pe 's/decide_ask_or_deny\(\)/decide_removed()/' "$MINI2/shared/scripts/hook-confirm-destructive-git.sh"
out="$(verify_run "$HM1" "$MINI2/shared/scripts/verify-skills.sh")"
assert_contains "C-28 ask を返す hook から decide_ask_or_deny が消えると check 7(1) が warn（hook 名を名指し）" "$(verify_section "$out" '7(1)')" "hook-confirm-destructive-git.sh"

MINI3="$(make_mini_repo literal)"
printf '%s\n' '' '# 一覧に無い hook が ask を直書きした（Codex では確認が出ず、ガードが黙って開く）' \
    'echo '"'"'{"hookSpecificOutput":{"permissionDecision": "ask"}}'"'" >>"$MINI3/shared/scripts/hook-block-full-lint.sh"
out="$(verify_run "$HM1" "$MINI3/shared/scripts/verify-skills.sh")"
assert_contains "C-28 decide_ask_or_deny を通らない ask の直書きは check 7(1) が warn（hook 名を名指し）" "$(verify_section "$out" '7(1)')" "hook-block-full-lint.sh"

# --- C-40: Claude にだけ置く hook（claudeonly）は Codex の hooks.json に写さず、混入は check 12 が warn ---
claudeonly_count() {  # $1=hooks.json → claudeonly の hook の数
    jq "$CLAUDEONLY_DEF"' [.hooks[]?[]? | .hooks[]? | select(claudeonly)] | length' "$1"
}
self_rows() {  # $1=hooks.json → 自前 hook の (event, グループ index, hook index, command)
    jq -c '[.hooks | to_entries[] | .key as $e | .value | to_entries[] | .key as $g
            | .value.hooks | to_entries[] | select((.value.command // "") | contains("/.claude/scripts/"))
            | [$e, $g, .key, .value.command]]' "$1"
}
assert_eq "前提: settings.json に claudeonly の hook が 2 本ある（0 だと以降が空振りする）" "2" \
    "$(jq "$CLAUDEONLY_DEF"' [.hooks[][] | .hooks[] | select(claudeonly)] | length' "$REPO_ROOT/claude/settings.json")"
HO="$(make_codex_home claudeonly)"
self_before="$(self_rows "$HO/.codex/hooks.json")"; other_before="$(non_self_positions "$HO/.codex/hooks.json")"
run_setup "$HO" install
assert_eq "C-40 install は成功する" "0" "$(last_rc)"
assert_eq "C-40 (1) install 後の hooks.json に claudeonly の hook が無い" "0" "$(claudeonly_count "$HO/.codex/hooks.json")"
assert_eq "C-40 (2) 自前 hook の (イベント・グループ・hook・command) が install の前と同じ" "$self_before" "$(self_rows "$HO/.codex/hooks.json")"
assert_eq "C-40 (2) Orca・Muxy の位置が install の前と同じ" "$other_before" "$(non_self_positions "$HO/.codex/hooks.json")"

# (4) PreCompact に混入（信頼キーも足す）。PreCompact は settings から作る自前グループが 0 なので、位置の照合では捕まらない
HX1="$(make_verify_home mixpre)"
jq '.hooks.PreCompact = [{hooks: [{type: "command", command: "/Users/x/.claude/scripts/hook-precompact-keep.sh"}]}]' \
    "$HX1/.codex/hooks.json" >"$WORK/hx1.json" && cp "$WORK/hx1.json" "$HX1/.codex/hooks.json"
make_trust_toml "$HX1/.codex/hooks.json" "$HX1/.codex/config.toml"
assert_eq "前提: PreCompact に混入させた" "1" "$(claudeonly_count "$HX1/.codex/hooks.json")"
out="$(verify_run "$HX1")"; sec12="$(verify_section "$out" 12)"
assert_contains "C-40 (4) PreCompact への混入を check 12 が warn" "$sec12" "Codex に写さない hook"
assert_contains "C-40 (4) warn は hook を名指しする" "$sec12" "hook-precompact-keep.sh"

# (5) SessionStart の先頭の自前グループに混入（信頼キーも足す）
HX2="$(make_verify_home mixss)"
jq '.hooks.SessionStart[0].hooks += [{type: "command", command: "/Users/x/.claude/scripts/hook-compact-state.sh"}]' \
    "$HX2/.codex/hooks.json" >"$WORK/hx2.json" && cp "$WORK/hx2.json" "$HX2/.codex/hooks.json"
make_trust_toml "$HX2/.codex/hooks.json" "$HX2/.codex/config.toml"
out="$(verify_run "$HX2")"; sec12="$(verify_section "$out" 12)"
assert_contains "C-40 (5) SessionStart の先頭グループへの混入を check 12 が warn" "$sec12" "hook-compact-state.sh"
# (6) install し直すと、先頭の自前グループの差し替えで混入が消える
run_setup "$HX2" install
assert_eq "C-40 (6) 混入した hooks.json への install は成功する" "0" "$(last_rc)"
assert_eq "C-40 (6) install し直すと混入が消える" "0" "$(claudeonly_count "$HX2/.codex/hooks.json")"
run_setup "$HX1" install
assert_eq "C-40 (6) PreCompact の混入も install し直すと消える" "0" "$(claudeonly_count "$HX1/.codex/hooks.json")"

# (7) claudeonly の文字列が setup.sh と verify で食い違う（片方だけ直した）
MINI5="$(make_mini_repo claudeonly)"
perl -i -pe 's/hook-precompact-keep\|hook-compact-state/hook-precompact-keep|hook-other/' "$MINI5/setup.sh"
assert_eq "前提: mini repo の setup.sh の claudeonly を全部書き換えられた（元の文字列が残らない）" "0" "$(grep -c -F 'hook-precompact-keep|hook-compact-state' "$MINI5/setup.sh")"
out="$(verify_run "$HV" "$MINI5/shared/scripts/verify-skills.sh")"
assert_contains "C-40 (7) claudeonly の食い違いを check 7(1) が warn" "$(verify_section "$out" '7(1)')" "claudeonly"

# (8) jq の定義の複製の 1 つだけを書き換える。どこか 1 か所に元の文字列が残っていても warn する（setup.sh は 2 か所、verify は 3 か所）
# 書き換えない mini repo では warn しない（warn の語が別の理由で出ていないことの確かめ）
MINI6="$(make_mini_repo claudeonly-base)"
out="$(verify_run "$HV" "$MINI6/shared/scripts/verify-skills.sh")"
assert_not_contains "C-40 (8) 書き換えない mini repo では check 7(1) は claudeonly を warn しない" "$(verify_section "$out" '7(1)')" "claudeonly"
for target in setup.sh shared/scripts/verify-skills.sh; do
    MINI7="$(make_mini_repo "claudeonly-one-$(basename "$target" .sh)")"
    before="$(grep -c -F 'hook-precompact-keep|hook-compact-state' "$MINI7/$target")"
    perl -i -pe 'if (!$done && /def claudeonly/ && s/hook-precompact-keep\|hook-compact-state/hook-precompact-keep|hook-other/) { $done = 1 }' "$MINI7/$target"
    after="$(grep -c -F 'hook-precompact-keep|hook-compact-state' "$MINI7/$target")"
    assert_eq "前提: $target の複製のうち 1 つだけを書き換えた" "$((before - 1))" "$after"
    out="$(verify_run "$HV" "$MINI7/shared/scripts/verify-skills.sh")"
    assert_contains "C-40 (8) $target の複製の 1 つだけの食い違いを check 7(1) が warn" "$(verify_section "$out" '7(1)')" "claudeonly"
done

# --- C-6: check 9（Codex の暗黙起動の抑止）の検出力。disable-model-invocation と agents/openai.yaml の集合のずれ ---
# skills を改変するので、実ディレクトリのコピーにした mini repo で行う（make_mini_repo の skills は実 repo への symlink）
c6_case() {  # $1=ケース名, $2=改変（mini repo のパスを $MC で参照する）, $3=名指しされる skill
    local MC
    MC="$(make_mini_repo "c6-$1")"
    rm "$MC/shared/skills" && cp -R "$REPO_SHARED/skills" "$MC/shared/skills"
    [[ -L "$MC/shared/skills" ]] && { echo "fixture が実 repo への symlink のまま" >&2; exit 1; }
    eval "$2"
    local sec9
    sec9="$(verify_section "$(verify_run "$HM1" "$MC/shared/scripts/verify-skills.sh")" 9)"
    assert_eq "C-6 [$1] check 9 が fail する" "1" "$(count_tag "$sec9" '[FAIL]')"
    assert_eq "C-6 [$1] fail は ${3} を名指しする" "1" "$(printf '%s\n' "$sec9" | grep -F '[FAIL]' | grep -cF "$3")"
}
c6_case no-yaml 'rm "$MC/shared/skills/blog/agents/openai.yaml"' blog
c6_case value-true 'printf "%s\n" "policy:" "  allow_implicit_invocation: true" >"$MC/shared/skills/context-index/agents/openai.yaml"' context-index
c6_case extra-yaml 'mkdir -p "$MC/shared/skills/adr/agents" && printf "%s\n" "policy:" "  allow_implicit_invocation: false" >"$MC/shared/skills/adr/agents/openai.yaml"' adr
c6_case outside-policy 'printf "%s\n" "interface:" "  allow_implicit_invocation: false" >"$MC/shared/skills/blog/agents/openai.yaml"' blog

# --- C-30: check 2(b)（入口の正典の参照）の検出力。対象は文言（省略時は ./tmp/context.md）で決まり、skill 名で固定しない ---
c30_case() {  # $1=ケース名, $2=改変（mini repo のパスを $MC で参照する）, $3=fail が名指しする語, $4=名指ししない語（任意）
    local MC
    MC="$(make_mini_repo "c30-$1")"
    rm "$MC/shared/skills" && cp -R "$REPO_SHARED/skills" "$MC/shared/skills"
    [[ -L "$MC/shared/skills" ]] && { echo "fixture が実 repo への symlink のまま" >&2; exit 1; }
    eval "$2"
    local sec2b
    sec2b="$(verify_section "$(verify_run "$HM1" "$MC/shared/scripts/verify-skills.sh")" '2(b)')"
    assert_eq "C-30 [$1] check 2(b) が fail する" "1" "$(count_tag "$sec2b" '[FAIL]')"
    assert_positive "C-30 [$1] fail は ${3} を名指しする" "$(printf '%s\n' "$sec2b" | grep -F '[FAIL]' | grep -cF "$3")"
    if [[ -n "${4-}" ]]; then
        assert_not_contains "C-30 [$1] fail は参照の残る ${4} を名指ししない" "$(printf '%s\n' "$sec2b" | grep -F '[FAIL]')" "$4"
    fi
}
c30_case drop-ref 'perl -i -pe "s#\.\./brief/reference/entry\.md#../brief/reference/modes.md#g" "$MC/shared/skills/coupling-precheck/SKILL.md"' coupling-precheck design
c30_case new-skill 'printf "%s\n" "" "## パラメーター" "" "\`\$ARGUMENTS\` でパスを指定できる。省略時は \`./tmp/context.md\` を使用する。" >>"$MC/shared/skills/adr/SKILL.md"' adr
c30_case no-entry 'rm "$MC/shared/skills/brief/reference/entry.md"' 'entry.md がありません'

# --- C-28: 複製した関数の本体の一致（関数名の存在だけでは、片側だけ壊れた複製を通す）---
sym7() {  # $1=mini repo → check 7(1) の節
    verify_section "$(verify_run "$HM1" "$1/shared/scripts/verify-skills.sh")" '7(1)'
}
break_turn_id() { perl -i -pe 's/has\("turn_id"\)/has("turnid")/' "$1"; }

# 1 本だけ違う: 多数決で、その 1 本を名指しする（先頭の 1 本を基準にすると、先頭が壊れたとき健全な残りを名指しする）
for target in hook-lint-skill-frontmatter.sh hook-confirm-destructive-git.sh; do
    MD="$(make_mini_repo "da-one-$target")"
    break_turn_id "$MD/shared/scripts/$target"
    sec7="$(sym7 "$MD")"
    assert_contains "C-28 decide_ask_or_deny の本体が 1 本だけ違うと、その hook（${target}）を名指しする" "$sec7" "$target"
    assert_eq "C-28 1 本だけ違うとき、名指しは 1 件だけ（健全な hook を名指ししない）" "1" "$(printf '%s\n' "$sec7" | grep -c '多数派と違う')"
done
# ask を返すのは 3 本（destructive-git・lint-skill-frontmatter・external-curl）。tmp-commit と contract-link は
# 2026-11-30 の決定で ask をやめた（deny だけ）ので一覧に無い。3 本とも別々の改変（過半数が無い）: 「一致しない」を 1 件だけ出す
MD="$(make_mini_repo da-two)"
break_turn_id "$MD/shared/scripts/hook-confirm-destructive-git.sh"
perl -i -pe 's/decision="deny"/decision="deny" # x/' "$MD/shared/scripts/hook-lint-skill-frontmatter.sh"
perl -i -pe 's/local decision="ask"/local decision="ask" # y/' "$MD/shared/scripts/hook-confirm-external-curl.sh"
assert_eq "C-28 過半数の無い食い違いは「一致しない」を 1 件だけ出す" "1" "$(sym7 "$MD" | grep -c '複製が一致しません')"
# 1 本から関数を消し、残りの 2 本の一方を改変する: 「無い」×1 と、残り 2 本を直接比べた「一致しない」×1
MD="$(make_mini_repo da-two-left)"
perl -i -0pe 's/decide_ask_or_deny\(\) \{/decide_removed() {/' "$MD/shared/scripts/hook-confirm-destructive-git.sh"
break_turn_id "$MD/shared/scripts/hook-lint-skill-frontmatter.sh"
sec7="$(sym7 "$MD")"
assert_eq "C-28 関数が無い hook を名指しする" "1" "$(printf '%s\n' "$sec7" | grep -c 'decide_ask_or_deny() がありません')"
assert_eq "C-28 票が 2 本なら直接比べ、食い違いを 1 件出す" "1" "$(printf '%s\n' "$sec7" | grep -c '複製が一致しません')"
# 2 本から関数を消す: 関数の無い hook は票から外す（空の本体どうしが多数派になると、正しい残りの 1 本を名指しする）
MD="$(make_mini_repo da-three-gone)"
perl -i -0pe 's/decide_ask_or_deny\(\) \{/decide_removed() {/' "$MD/shared/scripts/hook-confirm-destructive-git.sh" \
    "$MD/shared/scripts/hook-confirm-external-curl.sh"
sec7="$(sym7 "$MD")"
assert_eq "C-28 関数が無い 2 本を名指しする" "2" "$(printf '%s\n' "$sec7" | grep -c 'decide_ask_or_deny() がありません')"
assert_eq "C-28 関数が残る 1 本を「他と違う」と名指ししない" "0" "$(printf '%s\n' "$sec7" | grep -c '多数派と違う')"
# ask をやめた hook（tmp-commit・contract-link）に ask の直書きを戻すと、一覧に無くても直書きの検査が名指しする
MD="$(make_mini_repo da-revived)"
printf '%s\n' '' 'echo '"'"'{"hookSpecificOutput":{"permissionDecision":"ask"}}'"'" >>"$MD/shared/scripts/hook-block-local-contract-link.sh"
assert_contains "C-28 ask をやめた contract-link に ask の直書きを戻すと warn（hook 名を名指し）" "$(sym7 "$MD")" "hook-block-local-contract-link.sh"
# 定義が 2 つある: 実行時は後勝ちなのに、先頭の定義だけを比べると PASS する
MD="$(make_mini_repo da-twice)"
printf '%s\n' '' 'decide_ask_or_deny() {  # 2 つ目' '  echo shadow' '}' >>"$MD/shared/scripts/hook-lint-skill-frontmatter.sh"
assert_contains "C-28 decide_ask_or_deny の定義が 2 つあると warn" "$(sym7 "$MD")" "定義が 2 つ"
# ask の直書きは、引用符のエスケープを含む形も拾う
for lit in 'echo '"'"'{"hookSpecificOutput":{"permissionDecision":"ask"}}'"'" \
           'jq -n '"'"'{hookSpecificOutput: {permissionDecision: "ask"}}'"'" \
           'echo "{\"permissionDecision\":\"ask\"}"'; do
    MD="$(make_mini_repo "lit-$(printf '%s' "$lit" | cksum | cut -d' ' -f1)")"
    printf '%s\n' '' "$lit" >>"$MD/shared/scripts/hook-block-full-lint.sh"
    assert_contains "C-28 ask の直書き（${lit:0:24}…）を warn" "$(sym7 "$MD")" "hook-block-full-lint.sh"
done
# setup.sh と verify に複製した判定関数（自分のリンク・git の共通ディレクトリ・マーカーの並び）は本体を比べる
for fn in is_own_skill_link own_git_common marker_shape; do
    MD="$(make_mini_repo "pair-$fn")"
    perl -i -0pe "s/(^${fn}\\(\\) \\{[^\\n]*\\n)/\$1    : changed\\n/m" "$MD/setup.sh"
    assert_eq "前提: mini repo の setup.sh の ${fn} を書き換えられた" "1" "$(grep -c '^    : changed$' "$MD/setup.sh")"
    assert_contains "C-28 ${fn} の本体が setup.sh と verify で食い違うと warn" "$(sym7 "$MD")" "$fn"
    # 両方を同じ名前に改名する（本体が両方とも空になる）: 空どうしの一致を PASS にしない
    MD="$(make_mini_repo "pair-gone-$fn")"
    perl -i -pe "s/^${fn}\\(\\) \\{/${fn}_gone() {/" "$MD/setup.sh" "$MD/shared/scripts/verify-skills.sh"
    assert_contains "C-28 ${fn} の定義が両方から消えると「無い」と warn" "$(sym7 "$MD")" "${fn} の定義が"
done

# --- C-26: 上限 32 KiB は「~/.codex/AGENTS.md と repo 直下の AGENTS.md の合計」---
# 片方だけを見る実装や、境界値（32767 / 32768）の取り違えを捕まえるため、repo 直下の AGENTS.md の大きさを
# mini repo で固定する。~/.codex/AGENTS.md 単体は上限未満のまま、合計だけが境界をまたぐ
HSZ="$(make_verify_home size)"
codex_md_bytes="$(wc -c <"$HSZ/.codex/AGENTS.md" | tr -d ' ')"
assert_positive "前提: ~/.codex/AGENTS.md の大きさを取れている" "$codex_md_bytes"
assert_eq "前提: ~/.codex/AGENTS.md 単体は 32768 バイト未満（合計を見ない実装では warn が出ない大きさ）" "1" "$([[ "$codex_md_bytes" -lt 32768 ]] && echo 1 || echo 0)"
for total in 32767 32768; do
    MINI_SZ="$(make_mini_repo "size-$total")"
    head -c $((total - codex_md_bytes)) /dev/zero | tr '\0' 'x' >"$MINI_SZ/AGENTS.md"
    out="$(verify_run "$HSZ" "$MINI_SZ/shared/scripts/verify-skills.sh")"
    if [[ "$total" -eq 32767 ]]; then
        assert_eq "C-26 合計が 32767 バイト（上限未満）なら check 11 は warn を出さない" "0" "$(count_tag "$(verify_section "$out" 11)" '[WARN]')"
    else
        assert_eq "C-26 合計が 32768 バイト（上限に達する）なら check 11 が warn を 1 件出す" "1" "$(count_tag "$(verify_section "$out" 11)" '[WARN]')"
        assert_contains "C-26 その warn は Codex の指示の上限（project_doc_max_bytes）を名指しする" "$(verify_section "$out" 11)" "project_doc_max_bytes"
    fi
done

# --- C-8: agents の TOML 生成に失敗したら、何も書かず、既存の生成物も消さない ---
# 生成が失敗すると出力ディレクトリは空になる。失敗を無視して後続の orphan 削除に進むと、
# 「全件が生成元に無い」と読んで、置いてある生成物を全件消す
GF="$WORK/genfail"
mkdir -p "$GF/shared/skills/demo" "$GF/shared/agents/x" "$GF/claude" "$GF/codex"
cp "$SETUP" "$GF/setup.sh"
mkdir -p "$GF/shared/scripts"
cp "$REPO_ROOT/shared/scripts/heavy-watch.py" "$GF/shared/scripts/"  # 失敗の理由を agents の生成だけにする
cp "$REPO_ROOT/codex/gen-agents.py" "$REPO_ROOT/codex/codex-rules.md" "$GF/codex/"
printf '%s\n' '---' 'name: demo' 'description: demo' '---' >"$GF/shared/skills/demo/SKILL.md"
printf '%s\n' '{}' >"$GF/claude/settings.json"
: >"$GF/shared/global-rules.md"
printf '%s\n' '---' 'name: bad' 'description: has an unknown key' 'color: red' '---' 'Body.' >"$GF/shared/agents/x/bad.md"
HG="$(new_home genfail)"
mkdir -p "$HG/.codex/agents"
printf '%s\n' '# generated-by: gamonges-prompt setup.sh — source: shared/agents/x/old.md — 手で編集しない' 'name = "old"' >"$HG/.codex/agents/old.toml"
SETUP_REAL="$SETUP"
SETUP="$GF/setup.sh"
run_setup "$HG" install
SETUP="$SETUP_REAL"
assert_eq "C-8 生成に失敗する agent があると install は exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
assert_contains "C-8 失敗の理由（未知の frontmatter キー）を出す" "$(last_out)" "未知の frontmatter キー"
assert_contains "C-8 何も書き込んでいないことを出す" "$(last_out)" "何も書き込んでいません"
assert_eq "C-8 生成に失敗しても、既存の生成物（old.toml）を消さない" "yes" "$([[ -f "$HG/.codex/agents/old.toml" ]] && echo yes || echo no)"
# bad.toml の不在だけでは、別名の新規ファイルや .new.<PID> の残骸を捕まえられない。配置先の中身そのものを固定する
assert_eq "C-8 生成に失敗したら、配置先に新しいファイル（別名・一時ファイルの残骸を含む）を作らない" "old.toml" \
    "$(find "$HG/.codex/agents" -mindepth 1 -maxdepth 1 -exec basename {} \; | sort | tr '\n' ' ' | sed 's/ $//')"

# ===========================================================================
# C-31: verify-skills.sh の check 14（serena の MCP 登録を warn で知らせる）
# ===========================================================================
echo "== C-31: verify-skills.sh の check 14（serena の登録）=="

# 実機の worker は CLAUDE_CONFIG_DIR にプロファイルの home を持つ。check 14 は HOME から導くパスだけを読むので、
# sandbox の外の serena つきの .claude.json を CLAUDE_CONFIG_DIR に向けたまま回し、外を読まないことを固定する
C31_OUTSIDE="$WORK/c31-outside-config"
mkdir -p "$C31_OUTSIDE"
printf '%s\n' '{"mcpServers":{"serena":{"command":"/x/.local/bin/serena"}}}' >"$C31_OUTSIDE/.claude.json"
c31_run() {  # $1=HOME → verify の出力全体。終了コードは $WORK/verify.rc
    CLAUDE_CONFIG_DIR="$C31_OUTSIDE" verify_run "$1"
}
c31_failed() {  # $1=出力 → 末尾の「N check(s) failed」の N（無ければ 0）
    local n
    n="$(printf '%s\n' "$1" | grep -oE '[0-9]+ check\(s\) failed' | grep -oE '^[0-9]+')"
    echo "${n:-0}"
}
c31_warns() {  # $1=check 14 の節 → WARN の行だけ
    printf '%s\n' "$1" | grep -F '[WARN]' || true
}

# C-31a: 登録が無い HOME（基準。.codex 無し）
H31A="$(new_home c31a)"
out31a="$(c31_run "$H31A")"; rc31a="$(cat "$WORK/verify.rc")"; failed31a="$(c31_failed "$out31a")"
sec="$(verify_section "$out31a" 14)"
assert_contains "C-31a check 14 の見出しがある" "$sec" "== check 14:"
assert_eq "C-31a 登録が無ければ check 14 は PASS 1 件" "1" "$(count_tag "$sec" '[PASS]')"
assert_eq "C-31a 登録が無ければ WARN 0 件（CLAUDE_CONFIG_DIR の外の .claude.json を読まない）" "0" "$(count_tag "$sec" '[WARN]')"
assert_eq "C-31a check 14 に FAIL が無い" "0" "$(count_tag "$sec" '[FAIL]')"

# C-31b: トップの mcpServers
H31B="$(new_home c31b)"
printf '%s\n' '{"mcpServers":{"redash":{"command":"npx"},"serena":{"type":"stdio","command":"/x/.local/bin/serena","args":["start-mcp-server"]}}}' >"$H31B/.claude.json"
out31b="$(c31_run "$H31B")"; rc31b="$(cat "$WORK/verify.rc")"
sec31b="$(verify_section "$out31b" 14)"
assert_eq "C-31b トップの serena を 1 件の WARN にする（redash は数えない）" "1" "$(count_tag "$sec31b" '[WARN]')"
assert_contains "C-31b WARN にファイルと key の経路を書く" "$(c31_warns "$sec31b")" "$H31B/.claude.json: mcpServers.serena"
assert_eq "C-31b check 14 に FAIL が無い" "0" "$(count_tag "$sec31b" '[FAIL]')"

# C-31c: project スコープ
H31C="$(new_home c31c)"
printf '%s\n' '{"projects":{"/w/backend":{"mcpServers":{"serena":{"command":"/x/.local/bin/serena"}}},"/w/front":{"mcpServers":{"notion":{"command":"npx"}}}}}' >"$H31C/.claude.json"
sec="$(verify_section "$(c31_run "$H31C")" 14)"
assert_eq "C-31c project スコープの serena を 1 件の WARN にする" "1" "$(count_tag "$sec" '[WARN]')"
assert_contains "C-31c WARN に project の経路を書く" "$(c31_warns "$sec")" 'projects["/w/backend"].mcpServers.serena'

# C-31d: 名前を変えた登録（command・args で見る）
H31D="$(new_home c31d)"
printf '%s\n' '{"mcpServers":{"code-nav":{"command":"/opt/homebrew/bin/uvx","args":["--from","git+https://github.com/oraios/serena","serena","start-mcp-server"]}}}' >"$H31D/.claude.json"
sec="$(verify_section "$(c31_run "$H31D")" 14)"
assert_contains "C-31d 改名した登録を args で見つける" "$(c31_warns "$sec")" "mcpServers.code-nav"

# C-31d2: env の値だけに serena がある登録は数えない
H31D2="$(new_home c31d2)"
printf '%s\n' '{"mcpServers":{"redash":{"command":"npx","env":{"NOTE":"serena から移行"}}}}' >"$H31D2/.claude.json"
sec="$(verify_section "$(c31_run "$H31D2")" 14)"
assert_eq "C-31d2 env の値だけの serena では WARN を出さない" "0" "$(count_tag "$sec" '[WARN]')"
assert_eq "C-31d2 そのときは PASS 1 件" "1" "$(count_tag "$sec" '[PASS]')"

# C-31e: Orca のプロファイル（空白を含むパス）
H31E="$(new_home c31e)"
P31E="$H31E/Library/Application Support/orca/claude-profiles/p1/home"
mkdir -p "$P31E"
printf '%s\n' '{"mcpServers":{"serena":{"command":"/x/.local/bin/serena"}}}' >"$P31E/.claude.json"
sec="$(verify_section "$(c31_run "$H31E")" 14)"
assert_eq "C-31e プロファイルの serena を 1 件の WARN にする" "1" "$(count_tag "$sec" '[WARN]')"
assert_contains "C-31e WARN にプロファイルのパスを書く" "$(c31_warns "$sec")" "$P31E/.claude.json: mcpServers.serena"

# C-31f: Codex の [mcp_servers.serena] と下位表（基準は C-31g。どちらも .codex を持つ）
H31F="$(new_home c31f)"
mkdir -p "$H31F/.codex"
printf '%s\n' 'model = "x"' '' '[mcp_servers.serena]' 'command = "/x/.local/bin/serena"' 'args = [ "start-mcp-server" ]' '' '[mcp_servers.serena.env]' 'PATH = "/usr/bin"' >"$H31F/.codex/config.toml"
out31f="$(c31_run "$H31F")"; rc31f="$(cat "$WORK/verify.rc")"
sec31f="$(verify_section "$out31f" 14)"
assert_eq "C-31f server 1 つにつき WARN 1 件（下位表を重ねて数えない）" "1" "$(count_tag "$sec31f" '[WARN]')"
assert_contains "C-31f WARN に見出しの行番号を書く" "$(c31_warns "$sec31f")" "$H31F/.codex/config.toml:L3: mcp_servers.serena"

# C-31f2〜f5: TOML の書き方の違い
c31_toml_case() {  # $1=名前, $2=期待する場所, $3...=config.toml の行
    local name="$1" want="$2" h sec
    shift 2
    h="$(new_home "c31$name")"
    mkdir -p "$h/.codex"
    printf '%s\n' "$@" >"$h/.codex/config.toml"
    sec="$(verify_section "$(c31_run "$h")" 14)"
    assert_eq "C-31${name} WARN 1 件" "1" "$(count_tag "$sec" '[WARN]')"
    assert_contains "C-31${name} WARN に場所を書く" "$(c31_warns "$sec")" "$h/.codex/config.toml:$want"
}
c31_toml_case f2 "L1: mcp_servers.nav" '[mcp_servers.nav]' 'command = "/x/.local/bin/serena"'
c31_toml_case f3 "L3: mcp_servers.serena" '[mcp_servers]' 'redash.command = "npx"' 'serena.command = "uvx"'
c31_toml_case f4 "L2: mcp_servers.nav" '[mcp_servers]' 'nav = { command = "uvx", args = ["serena"] }'
c31_toml_case f5 "L1: mcp_servers.nav" '[mcp_servers.nav]' 'command = "uvx"' 'args = [' '  "--from",' '  "serena",' ']'

# C-31g: TOML の陰性（無効のプラグインの表・コメント・env の値）
H31G="$(new_home c31g)"
mkdir -p "$H31G/.codex"
printf '%s\n' '[plugins."serena@claude-plugins-official"]' 'enabled = false' '' '# serena から移行した' '[mcp_servers.redash]' 'command = "npx" # serena の代わり' '' '[mcp_servers.redash.env]' 'NOTE = "serena"' >"$H31G/.codex/config.toml"
out31g="$(c31_run "$H31G")"; rc31g="$(cat "$WORK/verify.rc")"
sec="$(verify_section "$out31g" 14)"
assert_eq "C-31g プラグインの表・コメント・env の値では WARN を出さない" "0" "$(count_tag "$sec" '[WARN]')"
assert_eq "C-31g そのときは PASS 1 件" "1" "$(count_tag "$sec" '[PASS]')"

# C-31h: 壊れた JSON
H31H="$(new_home c31h)"
printf '%s\n' '{"mcpServers": {' >"$H31H/.claude.json"
sec="$(verify_section "$(c31_run "$H31H")" 14)"
assert_eq "C-31h 壊れた JSON は WARN 1 件" "1" "$(count_tag "$sec" '[WARN]')"
assert_contains "C-31h 解釈できないことをファイル名つきで出す" "$(c31_warns "$sec")" "$H31H/.claude.json を読めないか解釈できません"
assert_eq "C-31h check 14 に FAIL が無い" "0" "$(count_tag "$sec" '[FAIL]')"

# C-31h2: 読めない config.toml。同じ HOME の .claude.json の判定は続く
H31H2="$(new_home c31h2)"
mkdir -p "$H31H2/.codex"
printf '%s\n' '[mcp_servers.redash]' 'command = "npx"' >"$H31H2/.codex/config.toml"
chmod 000 "$H31H2/.codex/config.toml"
printf '%s\n' '{"mcpServers":{"serena":{"command":"/x/.local/bin/serena"}}}' >"$H31H2/.claude.json"
sec="$(verify_section "$(c31_run "$H31H2")" 14)"
chmod 600 "$H31H2/.codex/config.toml"
assert_contains "C-31h2 読めない config.toml をファイル名つきで出す" "$(c31_warns "$sec")" "$H31H2/.codex/config.toml を読めないか解釈できません"
assert_contains "C-31h2 読めないファイルがあっても、他のファイルの登録は出す" "$(c31_warns "$sec")" "$H31H2/.claude.json: mcpServers.serena"
assert_eq "C-31h2 check 14 に FAIL が無い" "0" "$(count_tag "$sec" '[FAIL]')"

# C-31i: warn にとどまる。同じ形の HOME どうしで終了コードと fail 件数が同じ（~/.codex の有無で他の check が変わる）
assert_eq "C-31i .codex 無しの HOME: serena があっても終了コードが変わらない（C-31b と C-31a）" "$rc31a" "$rc31b"
assert_eq "C-31i .codex 無しの HOME: serena があっても fail 件数が変わらない" "$failed31a" "$(c31_failed "$out31b")"
assert_eq "C-31i .codex ありの HOME: serena があっても終了コードが変わらない（C-31f と C-31g）" "$rc31g" "$rc31f"
assert_eq "C-31i .codex ありの HOME: serena があっても fail 件数が変わらない" "$(c31_failed "$out31g")" "$(c31_failed "$out31f")"

# C-31j: 外し方を書く
assert_contains "C-31j JSON の WARN に外し方（key を消す）を書く" "$(c31_warns "$sec31b")" "その key を消す"
assert_contains "C-31j TOML の WARN に外し方（server の表を消す）を書く" "$(c31_warns "$sec31f")" "その server の表"

# C-31k: python3 が異常終了したら、check 14 は warn でスキップを知らせて verify を止めない（fail-open の黙った消滅を防ぐ）。
# 偽の python3 は PATH の先頭に置くので、python3 を使う他の check もスキップするが、ここでは check 14 の節だけを見る
C31_FAKEBIN="$WORK/c31-fakebin"
mkdir -p "$C31_FAKEBIN"
printf '%s\n' '#!/bin/sh' 'exit 1' >"$C31_FAKEBIN/python3"
chmod +x "$C31_FAKEBIN/python3"
sec="$(verify_section "$(PATH="$C31_FAKEBIN:$PATH" c31_run "$H31B")" 14)"
assert_contains "C-31k python3 が異常終了したら check 14 はスキップを warn で知らせる" "$(c31_warns "$sec")" "check 14 (serena の登録) をスキップしました"
assert_eq "C-31k そのとき check 14 に FAIL・PASS が無い" "0" "$(( $(count_tag "$sec" '[FAIL]') + $(count_tag "$sec" '[PASS]') ))"

# ===========================================================================
# L-1〜L-6: install・uninstall・migrate のロック（~/.claude/.setup.lock）と、リンクの置き換え
# ===========================================================================
echo "== L: ロックとリンクの置き換え =="
make_lock() {  # $1=HOME, $2=ロックに書く PID
    mkdir -p "$1/.claude/.setup.lock" && printf '%s\n' "$2" >"$1/.claude/.setup.lock/pid"
}
skill_link_count() { find "$1/.claude/skills" -mindepth 1 -maxdepth 1 -type l | wc -l | tr -d ' '; }

# L-1: 生きているプロセス（このテストのシェル）の PID のロックがあれば、どのコマンドも何も書かずに止まる。
# 「何も書かない」は、ロックが無ければ変わる状態で見る（リンクを 1 本消しておく。uninstall なら全部外れる）
HL="$(new_home lock-live)"
run_setup "$HL" install
rm "$HL/.claude/skills/adr"
links_before="$(skill_link_count "$HL")"
mkdir -p "$HL/.claude/sub-agents"
ln -s "$WORK/old-checkout/claude/subagents/x.md" "$HL/.claude/sub-agents/x.md"
make_lock "$HL" "$$"
for cmd in install uninstall migrate; do
    run_setup "$HL" "$cmd"
    assert_eq "L-1 [$cmd] 実行中の setup.sh のロックがあれば exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
    assert_contains "L-1 [$cmd] ロックを持つ PID を示す" "$(last_out)" "PID $$"
    assert_eq "L-1 [$cmd] ロックがあれば Claude 側のリンクを張らない・外さない" "$links_before" "$(skill_link_count "$HL")"
done
assert_eq "L-1 [migrate] ロックがあれば旧配置先のリンクを撤去しない" "yes" "$([[ -L "$HL/.claude/sub-agents/x.md" ]] && echo yes || echo no)"
assert_eq "L-1 他者のロックを消さない" "yes" "$([[ -d "$HL/.claude/.setup.lock" ]] && echo yes || echo no)"

# L-2: 動いていない PID のロック（強制終了の残骸）は自動で奪わず、消し方を案内する（2 本が同時に奪う窓を作らない）
true & dead_pid=$!
wait "$dead_pid"
HL2="$(new_home lock-stale)"
make_lock "$HL2" "$dead_pid"
run_setup "$HL2" install
assert_eq "L-2 動いていない PID のロックでも exit 非 0（奪わない）" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
assert_contains "L-2 ロックの消し方を案内する" "$(last_out)" "rm -rf ~/.claude/.setup.lock"
assert_eq "L-2 残骸のロックを自動で消さない" "yes" "$([[ -d "$HL2/.claude/.setup.lock" ]] && echo yes || echo no)"

# L-3: 成功しても・失敗しても・パイプの相手が先に終わっても（SIGPIPE）、終わればロックを残さない
HL3="$(new_home lock-release)"
run_setup "$HL3" install
assert_eq "L-3 [成功] install の後にロックが残らない" "no" "$([[ -e "$HL3/.claude/.setup.lock" ]] && echo yes || echo no)"
printf '%s\n' 'keep me' "$GB" 'half written' >"$HL3/.claude/CLAUDE.md"
run_setup "$HL3" install
assert_eq "前提: [失敗] install が失敗した" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
assert_eq "L-3 [失敗] 失敗した install の後にロックが残らない" "no" "$([[ -e "$HL3/.claude/.setup.lock" ]] && echo yes || echo no)"
HOME="$HL3" bash "$SETUP" install 2>/dev/null | head -1 >/dev/null
l3_rc="${PIPESTATUS[0]}"
assert_eq "前提: [途中終了] install が SIGPIPE で途中終了した（終了コード 141）" "141" "$l3_rc"
assert_eq "L-3 [途中終了] head -1 で出力を打ち切った install の後にロックが残らない" "no" "$([[ -e "$HL3/.claude/.setup.lock" ]] && echo yes || echo no)"

# L-5: ~/.claude に書き込めないときは「残っています」ではなく「作れません」と出す
HL5="$(new_home lock-readonly)"
mkdir -p "$HL5/.claude"
chmod 555 "$HL5/.claude"
run_setup "$HL5" install
chmod 755 "$HL5/.claude"
assert_eq "L-5 ~/.claude に書き込めなければ exit 非 0" "1" "$([[ "$(last_rc)" != "0" ]] && echo 1 || echo 0)"
assert_contains "L-5 ロックを作れないことを示す" "$(last_out)" "ロックを作れません"
assert_not_contains "L-5 実行中・残骸のロックと取り違えない" "$(last_out)" "rm -rf ~/.claude/.setup.lock"

# L-6: 強制終了の後（settings.json が無く、旧固定名の settings.json.new が残る）でも install は止まらない
HL6="$(new_home settings-new-left)"
mkdir -p "$HL6/.claude"
printf '%s\n' '{}' >"$WORK/some-settings.json"
ln -s "$WORK/some-settings.json" "$HL6/.claude/settings.json.new"
run_setup "$HL6" install
assert_eq "L-6 旧固定名の settings.json.new が残っていても install は成功する" "0" "$(last_rc)"
assert_eq "L-6 settings.json は repo の settings.json へのリンクになる" "$REPO_ROOT/claude/settings.json" "$(readlink "$HL6/.claude/settings.json")"

# L-4: rm → ln -s の間に別の install がリンクを作ると、BSD の ln はそのリンク先（チェックアウトの中）に
# 自己参照リンクを作る。ln の shim で割り込みを再現する。チェックアウトの中に書きうるので、skills を実ディレクトリに
# した mini repo で行う（make_mini_repo の shared/skills は実 repo への symlink）
ML4="$(make_mini_repo lock-ln)"
rm "$ML4/shared/skills" && cp -R "$REPO_SHARED/skills" "$ML4/shared/skills"
[[ -L "$ML4/shared/skills" ]] && { echo "fixture が実 repo への symlink のまま" >&2; exit 1; }
HL4="$(new_home lock-ln)"
mkdir -p "$WORK/ln-shim"
cat >"$WORK/ln-shim/ln" <<'EOF'
#!/bin/bash
# skills/adr（またはその一時名）を作る直前に 1 回だけ、別の install が先に skills/adr を張った状態にする
last="${@: -1}"
case "$last" in
    "$SHIM_DIR/adr"|"$SHIM_DIR/adr.tmp."*|"$SHIM_DIR/.adr.tmp."*)
        if [[ ! -e "$SHIM_MARK" ]]; then
            : >"$SHIM_MARK"
            /bin/ln -s "$SHIM_SRC" "$SHIM_DIR/adr" 2>/dev/null || true
        fi
        ;;
esac
exec /bin/ln "$@"
EOF
chmod +x "$WORK/ln-shim/ln"
ls -A "$ML4/shared/skills/adr" >"$WORK/l4.before"
PATH="$WORK/ln-shim:$PATH" SHIM_DIR="$HL4/.claude/skills" SHIM_SRC="$ML4/shared/skills/adr/" SHIM_MARK="$WORK/ln-shim.fired" \
    run_setup_with "$ML4/setup.sh" "$HL4" install
assert_eq "前提: [L-4] ln の shim が割り込んだ" "yes" "$([[ -e "$WORK/ln-shim.fired" ]] && echo yes || echo no)"
ls -A "$ML4/shared/skills/adr" >"$WORK/l4.after"
assert_eq "L-4 割り込みがあっても、チェックアウトの中（skills/adr）に何も作らない" "0" "$(cmp -s "$WORK/l4.before" "$WORK/l4.after"; echo $?)"
assert_eq "L-4 skills/adr は今のチェックアウトを指す" "$ML4/shared/skills/adr/" "$(readlink "$HL4/.claude/skills/adr")"

# backup モード（Claude 側）は、symlink でない既存物を退避してからリンクを張る。リンクを mv -fh で置き換えるので、
# 実ファイルを黙って上書きしない・実ディレクトリの中へ一時リンクを入れない
HBK="$(new_home backup-real)"
mkdir -p "$HBK/.claude/skills" "$HBK/.claude/agents"
printf '%s\n' 'my own file' >"$HBK/.claude/skills/adr"
agent_md="$(basename "$(find "$REPO_SHARED/agents" -name '*.md' -type f ! -name README.md | head -1)")"
mkdir -p "$HBK/.claude/agents/$agent_md"
run_setup "$HBK" install
assert_eq "C-1 skills の実ファイルがあっても install は成功する" "0" "$(last_rc)"
assert_eq "C-1 skills の実ファイルは退避してからリンクを張る" "yes" "$([[ -L "$HBK/.claude/skills/adr" ]] && echo yes || echo no)"
assert_eq "C-1 skills の実ファイルの退避がある" "my own file" "$(cat "$HBK/.claude/skills/"adr.backup.* 2>/dev/null)"
assert_eq "C-1 agents の実ディレクトリは退避してからリンクを張る" "yes" "$([[ -L "$HBK/.claude/agents/$agent_md" ]] && echo yes || echo no)"
assert_eq "C-1 agents の実ディレクトリの退避がある（中にリンクを入れない）" "1" \
    "$(find "$HBK/.claude/agents" -maxdepth 1 -name "${agent_md}.backup.*" -type d | wc -l | tr -d ' ')"

# ===========================================================================
# N: Neovim の設定（~/.config/nvim → <repo>/nvim）。Claude と Codex の共通の段で 1 回だけ扱う
# ===========================================================================
echo "== N: Neovim の設定のリンク =="
NVIM_SRC="$REPO_ROOT/nvim"
assert_eq "前提: repo に nvim/init.lua がある" "yes" "$([[ -f "$NVIM_SRC/init.lua" ]] && echo yes || echo no)"

# T-N1: ~/.config が無い HOME
HN1="$(new_home nvim-fresh)"
run_setup "$HN1" install
assert_eq "T-N1 install は成功する" "0" "$(last_rc)"
assert_eq "T-N1 ~/.config/nvim は repo の nvim/ を指す" "$NVIM_SRC" "$(readlink "$HN1/.config/nvim" 2>/dev/null)"

# T-N4: 2 回目の install はリンクを作り直さない。mini repo で回す: 実 repo で回すと、回帰で張られたリンクが
# 作業ツリーに残り、以後の実行も落ち続ける
MN4="$(make_mini_repo nvim-twice)"; mkdir -p "$MN4/nvim"; echo "-- init" >"$MN4/nvim/init.lua"
HN4="$(new_home nvim-twice)"
run_setup_with "$MN4/setup.sh" "$HN4" install
assert_eq "前提: T-N4 のリンクは mini repo の nvim/ を指す" "$MN4/nvim" "$(readlink "$HN4/.config/nvim" 2>/dev/null)"
ino_before="$(inode "$HN4/.config/nvim" 2>/dev/null)"
run_setup_with "$MN4/setup.sh" "$HN4" install
assert_eq "T-N4 2 回目の install も成功する" "0" "$(last_rc)"
assert_eq "T-N4 2 回目の install でリンクの inode が変わらない" "${ino_before:-none}" "$(inode "$HN4/.config/nvim" 2>/dev/null)"
# 既存のリンクへ ln -s（-n なし）で張り直すと、リンク先（nvim/）の中にリンクができる。inode では見えない
assert_eq "T-N4 2 回目の install でリンク先の nvim/ の中にリンクを作らない" "0" \
    "$(find "$MN4/nvim" -maxdepth 1 -type l | wc -l | tr -d ' ')"

# T-N2: 実ディレクトリ・実ファイルは中身を保って退避してからリンクにする
for kind in dir file; do
    HN2="$(new_home "nvim-real-$kind")"
    mkdir -p "$HN2/.config"
    if [[ "$kind" == dir ]]; then
        mkdir -p "$HN2/.config/nvim" && echo "user-owned" >"$HN2/.config/nvim/init.lua"
    else
        echo "user-owned" >"$HN2/.config/nvim"
    fi
    run_setup "$HN2" install
    assert_eq "T-N2 [$kind] install は成功する" "0" "$(last_rc)"
    assert_eq "T-N2 [$kind] 退避が 1 件できる" "1" \
        "$(find "$HN2/.config" -maxdepth 1 -name 'nvim.pre-install.*' | wc -l | tr -d ' ')"
    if [[ "$kind" == dir ]]; then
        got="$(cat "$HN2"/.config/nvim.pre-install.*/init.lua 2>/dev/null)"
    else
        got="$(cat "$HN2"/.config/nvim.pre-install.* 2>/dev/null)"
    fi
    assert_eq "T-N2 [$kind] 退避した中身は変わらない" "user-owned" "$got"
    assert_eq "T-N2 [$kind] ~/.config/nvim は repo の nvim/ を指すリンクになる" "$NVIM_SRC" "$(readlink "$HN2/.config/nvim" 2>/dev/null)"
done

# T-N3: 無関係な先を指すリンクは退避してから張り替える（退避物は元のリンク先を保つ）
HN3="$(new_home nvim-foreign)"
mkdir -p "$HN3/.config"
ln -s "$WORK/unrelated-nvim" "$HN3/.config/nvim"
run_setup "$HN3" install
assert_eq "T-N3 install は成功する" "0" "$(last_rc)"
assert_eq "T-N3 ~/.config/nvim は repo の nvim/ に張り替わる" "$NVIM_SRC" "$(readlink "$HN3/.config/nvim" 2>/dev/null)"
assert_eq "T-N3 退避したリンクは元の先を指す" "$WORK/unrelated-nvim" \
    "$(readlink "$(find "$HN3/.config" -maxdepth 1 -name 'nvim.pre-install.*' | head -1)" 2>/dev/null)"

# T-N1 [XDG]: XDG_CONFIG_HOME は見ない（HOME だけを差し替えるテストが本物の設定に触れないため）
HN7="$(new_home nvim-xdg)"
mkdir -p "$HN7/xdg"
XDG_CONFIG_HOME="$HN7/xdg" run_setup "$HN7" install
assert_eq "T-N1 [XDG] XDG_CONFIG_HOME があっても install は成功する" "0" "$(last_rc)"
assert_eq "T-N1 [XDG] XDG_CONFIG_HOME の下に nvim を作らない" "no" "$([[ -e "$HN7/xdg/nvim" || -L "$HN7/xdg/nvim" ]] && echo yes || echo no)"
assert_eq "T-N1 [XDG] リンクは \$HOME/.config/nvim に置く" "$NVIM_SRC" "$(readlink "$HN7/.config/nvim" 2>/dev/null)"

# T-N5: nvim/ が無い repo（mini repo は nvim/ を写さない）では警告して続行し、リンクを作らない
MN5="$(make_mini_repo nvim-absent)"
HN5="$(new_home nvim-absent)"
run_setup_with "$MN5/setup.sh" "$HN5" install
assert_eq "T-N5 nvim/ が無くても install は成功する" "0" "$(last_rc)"
assert_contains "T-N5 nvim/ が無いことを警告する" "$(last_out)" "$MN5/nvim"
assert_eq "T-N5 ~/.config/nvim を作らない" "no" "$([[ -e "$HN5/.config/nvim" || -L "$HN5/.config/nvim" ]] && echo yes || echo no)"

# T-N1 [段]: nvim の段が失敗しても install は止まらず、段の失敗として一覧に出る（~/.config が通常ファイル）
HST="$(new_home stage-nvim)"; mkdir -p "$HST/.codex"
: >"$HST/.config"
stage_case "~/.config が通常ファイル" "$SETUP" "$HST" "Neovim"

# T-N6: status の [Neovim] 節の 5 状態（install・uninstall と同じ判定の式）
HN6="$(new_home nvim-status-none)"
run_setup "$HN6" status
assert_contains "T-N6 未インストールの nvim を示す" "$(last_out)" "nvim (未インストール)"
HN6="$(new_home nvim-status-foreign)"; mkdir -p "$HN6/.config"
ln -s "$WORK/unrelated-nvim" "$HN6/.config/nvim"
run_setup "$HN6" status
assert_contains "T-N6 他所を指すリンクは「別のリンク先」と示す" "$(last_out)" "nvim (別のリンク先: $WORK/unrelated-nvim)"
assert_not_contains "T-N6 他所を指すリンクを「リンク済み」と示さない" "$(last_out)" "nvim (リンク済み)"
HN6="$(new_home nvim-status-real)"; mkdir -p "$HN6/.config/nvim"
run_setup "$HN6" status
assert_contains "T-N6 実ディレクトリは「実ディレクトリが存在」と示す" "$(last_out)" "nvim (実ディレクトリが存在)"
HN6="$(new_home nvim-status-file)"; mkdir -p "$HN6/.config"
echo "user-owned" >"$HN6/.config/nvim"
run_setup "$HN6" status
assert_contains "T-N6 実ファイルは「実ファイルが存在」と示す（未インストールと出さない）" "$(last_out)" "nvim (実ファイルが存在)"

# T-N12: status はリンクが合っていても、リンク先に設定（init.lua）が無ければ ✓ にしない
# （メインチェックアウトが nvim/ の無い branch にいる間、nvim は設定なしで黙って起動する）
MN12="$(make_mini_repo nvim-noinit)"; mkdir -p "$MN12/nvim"
HN12="$(new_home nvim-noinit)"
run_setup_with "$MN12/setup.sh" "$HN12" install
assert_eq "前提: T-N12 のリンクは mini repo の nvim/ を指す" "$MN12/nvim" "$(readlink "$HN12/.config/nvim" 2>/dev/null)"
run_setup_with "$MN12/setup.sh" "$HN12" status
assert_contains "T-N12 init.lua が無ければ ! を出す" "$(last_out)" "nvim (リンク済みだが先に init.lua が無い)"
assert_not_contains "T-N12 init.lua が無ければ「リンク済み」の ✓ を出さない" "$(last_out)" "nvim (リンク済み)"
echo "-- init" >"$MN12/nvim/init.lua"
run_setup_with "$MN12/setup.sh" "$HN12" status
assert_contains "T-N12 init.lua があれば ✓ を出す" "$(last_out)" "nvim (リンク済み)"
mv "$MN12/nvim" "$MN12/nvim.away"
run_setup_with "$MN12/setup.sh" "$HN12" status
assert_contains "T-N12 リンク先が無ければ ! を出す" "$(last_out)" "nvim (リンク済みだが先に init.lua が無い)"
mv "$MN12/nvim.away" "$MN12/nvim"

# T-N13: 末尾スラッシュなど表記の違うリンクも、install・status・uninstall の 3 か所で自分のリンクとみなす
# （文字列で比べると「他所へのリンク」として退避が溜まり、status は「別のリンク先」、uninstall は消さない）
MN13="$(make_mini_repo nvim-slash)"; mkdir -p "$MN13/nvim"; echo "-- init" >"$MN13/nvim/init.lua"
# 入口ごとに別の HOME で始める（install が先に張り直すと、status と uninstall は正しい表記しか見ない）
for entry in install status uninstall; do
    HN13="$(new_home "nvim-slash-$entry")"; mkdir -p "$HN13/.config"
    ln -s "$MN13/nvim/" "$HN13/.config/nvim"
    run_setup_with "$MN13/setup.sh" "$HN13" "$entry"
    case "$entry" in
        install)
            assert_eq "T-N13 表記の違う自分のリンクは退避しない" "0" "$(find "$HN13/.config" -maxdepth 1 -name 'nvim.pre-install.*' | wc -l | tr -d ' ')"
            assert_contains "T-N13 表記の違う自分のリンクは「既にリンク済み」" "$(last_out)" "nvim (既にリンク済み)" ;;
        status)
            assert_contains "T-N13 status は表記の違う自分のリンクを ✓ にする" "$(last_out)" "nvim (リンク済み)" ;;
        uninstall)
            assert_eq "T-N13 uninstall は表記の違う自分のリンクを消す" "no" "$([[ -L "$HN13/.config/nvim" ]] && echo yes || echo no)" ;;
    esac
done

# T-N7: uninstall は自分のリンクだけを消し、退避は残す（HN2 は最後の [file] のケース。退避とリンクがある）
assert_eq "前提: T-N7 の HOME に nvim のリンクがある" "$NVIM_SRC" "$(readlink "$HN2/.config/nvim" 2>/dev/null)"
run_setup "$HN2" uninstall
assert_eq "T-N7 uninstall は成功する" "0" "$(last_rc)"
assert_eq "T-N7 自分の nvim/ を指すリンクは消える" "no" "$([[ -L "$HN2/.config/nvim" || -e "$HN2/.config/nvim" ]] && echo yes || echo no)"
assert_eq "T-N7 nvim.pre-install.* は残る" "1" "$(find "$HN2/.config" -maxdepth 1 -name 'nvim.pre-install.*' | wc -l | tr -d ' ')"
assert_contains "T-N7 削除の件数の行に Neovim の件数が出る" "$(last_out)" "Neovim: 1 件"
assert_contains "T-N7 退避があれば戻し方を添える" "$(last_out)" "戻すなら: mv $HN2/.config/nvim.pre-install."

# T-N8: 他所へのリンクと実ディレクトリは uninstall で消さない
HN8="$(new_home nvim-un-foreign)"; mkdir -p "$HN8/.config"
ln -s "$WORK/unrelated-nvim" "$HN8/.config/nvim"
run_setup "$HN8" uninstall
assert_eq "T-N8 他所を指すリンクは残る" "$WORK/unrelated-nvim" "$(readlink "$HN8/.config/nvim" 2>/dev/null)"
assert_contains "T-N8 他所を指すリンクを残したことを出す" "$(last_out)" "スキップ: nvim (別のリンク先: $WORK/unrelated-nvim)"
HN8="$(new_home nvim-un-real)"; mkdir -p "$HN8/.config/nvim"
echo "user-owned" >"$HN8/.config/nvim/init.lua"
run_setup "$HN8" uninstall
assert_eq "T-N8 実ディレクトリは中身ごと残る" "user-owned" "$(cat "$HN8/.config/nvim/init.lua" 2>/dev/null)"

# T-N9 / T-N10: ~/.codex のある HOME。nvim は共通の段で扱い、Codex の段は触れない
HN9="$(make_codex_home nvim)"
run_setup "$HN9" install
assert_eq "前提: T-N9 の install は成功する" "0" "$(last_rc)"
run_setup "$HN9" status
assert_contains "T-N9 [Codex] 節に共通のリンクを使う旨の 1 行が出る" \
    "$(last_out | sed -n '/\[Codex\]/,$p')" "nvim: [Neovim] 節の共通のリンクを使う（Codex の外部エディタも nvim）"
run_setup "$HN9" uninstall
assert_eq "T-N10 uninstall は成功する" "0" "$(last_rc)"
assert_eq "T-N10 nvim のリンクは消える" "no" "$([[ -L "$HN9/.config/nvim" ]] && echo yes || echo no)"
assert_eq "T-N10 nvim の削除は共通の段で 1 回だけ（Neovim: 1 件）" "1" "$(last_out | grep -c 'Neovim: 1 件')"
assert_not_contains "T-N10 Codex の段の件数の行に nvim を出さない" "$(last_out | grep 'Codex 側の削除完了')" "nvim"
assert_not_contains "T-N10 退避が無ければ戻し方を出さない" "$(last_out)" "戻すなら"

# T-N11（regression）: nvim のリンクを消せなくても uninstall を最後まで続ける
# （rm が set -e で uninstall を終わらせ、共通規約ブロックと Codex 側の撤去が飛んだ）
HN11="$(new_home nvim-un-readonly)"
run_setup "$HN11" install
assert_eq "前提: T-N11 の install は成功する" "0" "$(last_rc)"
assert_eq "前提: T-N11 の CLAUDE.md に共通規約ブロックがある" "1" "$(grep -cF "$GB" "$HN11/.claude/CLAUDE.md" 2>/dev/null)"
chmod 555 "$HN11/.config"
run_setup "$HN11" uninstall
chmod 755 "$HN11/.config"
assert_contains "T-N11 nvim のリンクを消せないことを出す" "$(last_out)" "✗ nvim のリンクを削除できません: $HN11/.config/nvim"
assert_eq "T-N11 共通規約ブロックの撤去まで進む" "0" "$(grep -cF "$GB" "$HN11/.claude/CLAUDE.md" 2>/dev/null)"
assert_contains "T-N11 削除の件数の行まで進む" "$(last_out)" "削除完了"
assert_contains "T-N11 消せなかった nvim は件数に入れない" "$(last_out)" "Neovim: 0 件"

# --- T-L: 毎晩のディスク掃除の LaunchAgent --------------------------------------
# 偽の dscl（sandbox HOME を本物のホームとして返す）と偽の launchctl を PATH の先頭に置き、launchd の段に届かせる。
# 偽の launchctl は、bootout の後もしばらく print が「登録済み」を返し、その間の bootstrap を I/O error（5）で
# 落とす（bootout の直後の bootstrap が失敗する事例の再現）。uname は差し替えない（ほかの段の分岐まで変わるため）
L_FAIL_BEFORE=$fail_count
LBIN="$WORK/launchd-bin"
mkdir -p "$LBIN"
cat >"$LBIN/dscl" <<'EOF'
#!/bin/bash
[ -n "${FAKE_DSCL_HOME:-}" ] && echo "NFSHomeDirectory: $FAKE_DSCL_HOME"
exit 0
EOF
cat >"$LBIN/launchctl" <<'EOF'
#!/bin/bash
echo "$*" >>"$FAKE_LAUNCHCTL_LOG"
# 登録の状態は名前ごとに持つ（print・bootout は gui/<uid>/<名前>、bootstrap は plist のパスで渡る）
name="$(basename "${@: -1}" .plist)"
st="$FAKE_LAUNCHCTL_STATE.$name"
case "$1" in
    print)
        [ -e "$st" ] || exit 113
        n="$(cat "$st")"
        [ "$n" = loaded ] && exit 0
        if [ "$n" -gt 0 ]; then echo $((n - 1)) >"$st"; exit 0; fi
        rm -f "$st"
        # 外れた瞬間に、見張りのスクリプトがまだ在ったか（解除がスクリプトの削除より先かを見る）
        [ -e "$HOME/.claude/scripts/heavy-watch.py" ] && echo "$name" >>"$FAKE_LAUNCHCTL_LOG.unloaded-with-script"
        exit 113 ;;
    bootout)
        [ -e "$st" ] || exit 3
        # 外せない状態（FAKE_LAUNCHCTL_BOOTOUT_FAIL=1 なら全部、名前ならそれだけ）: 登録は残ったまま、bootout は失敗で返る
        case "${FAKE_LAUNCHCTL_BOOTOUT_FAIL:-0}" in 1 | "$name") exit 5 ;; esac
        echo 2 >"$st"; exit 0 ;;
    bootstrap) [ -e "$st" ] && exit 5; echo loaded >"$st"; exit 0 ;;
esac
exit 0
EOF
chmod +x "$LBIN/dscl" "$LBIN/launchctl"

# 偽物に解決されなければ、本物の launchctl に偽の HOME の plist を登録してしまう。節ごと止める
if [[ "$(PATH="$LBIN:$PATH" command -v launchctl)" != "$LBIN/launchctl" || "$(PATH="$LBIN:$PATH" command -v dscl)" != "$LBIN/dscl" ]]; then
    fail "T-L 前提: launchctl・dscl が偽物に解決される（本物を呼ばないよう、この節を飛ばす）"
elif [[ "$(uname)" != Darwin ]]; then
    pass "T-L macOS ではないので launchd の節は飛ばす"
else
    run_launchd_setup() {  # $1=HOME, $2=dscl が返すホーム（空なら引けない）, $3...=setup.sh の引数
        local h="$1" dh="$2"
        shift 2
        (
            export PATH="$LBIN:$PATH" FAKE_DSCL_HOME="$dh" \
                FAKE_LAUNCHCTL_LOG="$WORK/launchctl-$(basename "$h").log" \
                FAKE_LAUNCHCTL_STATE="$WORK/launchctl-$(basename "$h").state"
            run_setup "$h" "$@"
        )
    }
    lc_log() { grep -F -- "${2:-local.gamonges-prompt.disk-cleanup}" "$WORK/launchctl-$(basename "$1").log" 2>/dev/null; }  # $1=HOME, $2=名前（既定はディスク掃除）
    HL="$(new_home launchd)"
    PL="$HL/Library/LaunchAgents/local.gamonges-prompt.disk-cleanup.plist"

    run_launchd_setup "$HL" "$HL" install
    assert_eq "前提: T-L1 の install は成功する" "0" "$(last_rc)"
    assert_eq "T-L1 初回は bootstrap を 1 回呼ぶ" "1" "$(lc_log "$HL" | grep -c '^bootstrap ')"
    if command -v plutil >/dev/null 2>&1; then
        assert_eq "T-L1 plist は plutil -lint を通る" "0" "$(plutil -lint "$PL" >/dev/null 2>&1; echo $?)"
    fi
    assert_contains "T-L1 launchd の出力は disk-cleanup.launchd.log に出す" "$(cat "$PL" 2>/dev/null)" "disk-cleanup.launchd.log"

    before_lines="$(lc_log "$HL" | wc -l | tr -d ' ')"
    run_launchd_setup "$HL" "$HL" install
    assert_eq "T-L2 plist が変わらず登録済みなら、登録し直さない" "" \
        "$(lc_log "$HL" | tail -n +"$((before_lines + 1))" | grep -E '^(bootout|bootstrap) ')"

    echo "<!-- changed -->" >>"$PL"
    : >"$WORK/launchctl-$(basename "$HL").log"
    run_launchd_setup "$HL" "$HL" install
    assert_eq "T-L3 plist が変わったら登録し直して成功する（bootout の後、外れるのを待つ）" "0" "$(last_rc)"
    # 偽の launchctl は、bootout の後 2 回まで print が「登録済み」を返す
    assert_eq "T-L3 呼ぶ順は bootout → print（外れるまで）→ bootstrap" "bootout print print print bootstrap" \
        "$(lc_log "$HL" | awk '{ print $1 }' | paste -sd ' ' -)"

    rm -f "$PL"
    : >"$WORK/launchctl-$(basename "$HL").log"
    run_launchd_setup "$HL" "$HL" uninstall
    assert_eq "T-L4 plist を手で消していても、登録が残っていれば uninstall で外す" "1" "$(lc_log "$HL" | grep -c '^bootout ')"

    # plist は変わらないが登録が外れている（再起動・手で bootout した後）なら、登録し直す。
    # T-L4 で plist を消したので、先に install して plist をそろえてから、登録だけを外す
    run_launchd_setup "$HL" "$HL" install
    assert_eq "前提: T-L6 の plist がある" "yes" "$([[ -e "$PL" ]] && echo yes || echo no)"
    rm -f "$WORK/launchctl-$(basename "$HL").state.local.gamonges-prompt.disk-cleanup"
    : >"$WORK/launchctl-$(basename "$HL").log"
    run_launchd_setup "$HL" "$HL" install
    assert_eq "前提: T-L6 の install は成功する" "0" "$(last_rc)"
    assert_eq "T-L6 plist が変わらなくても、未登録なら登録し直す" "1" "$(lc_log "$HL" | grep -c '^bootstrap ')"

    # 前の登録が外れない（bootout が失敗し続ける）なら、bootstrap せずに段を失敗させる
    echo "<!-- changed again -->" >>"$PL"
    : >"$WORK/launchctl-$(basename "$HL").log"
    (export FAKE_LAUNCHCTL_BOOTOUT_FAIL=1; run_launchd_setup "$HL" "$HL" install)
    assert_eq "T-L7 前の登録が外れなければ bootstrap しない" "0" "$(lc_log "$HL" | grep -c '^bootstrap ')"
    assert_contains "T-L7 外れないことを出す" "$(last_out)" "前の登録が外れません"
    assert_eq "T-L7 install は失敗で終わる" "1" "$(last_rc)"
    assert_contains "T-L7 失敗した段として最後に一覧する" "$(last_out)" "  - 毎晩のディスク掃除"

    # uninstall で bootout が失敗しても、握りつぶさずに知らせ、plist は消す
    (export FAKE_LAUNCHCTL_BOOTOUT_FAIL=1; run_launchd_setup "$HL" "$HL" uninstall)
    assert_contains "T-L8 uninstall で外せなければ warn を出す" "$(last_out)" "launchd から外せません"
    assert_eq "T-L8 外せなくても plist は消す" "no" "$([[ -e "$PL" ]] && echo yes || echo no)"

    HL5="$(new_home launchd-nodscl)"
    # cwd を HOME にして流す。ホームが空のまま `cd ""` すると今のディレクトリのまま進むので、cwd が HOME だと
    # 「HOME と同じ」と判定してしまう（空を弾く検査が要る経路）
    (cd "$HL5" && run_launchd_setup "$HL5" "" install)
    assert_eq "前提: T-L5 の install は成功する" "0" "$(last_rc)"
    assert_eq "T-L5 本物のホームを引けなければ launchctl を 1 回も呼ばない" "" "$(cat "$WORK/launchctl-$(basename "$HL5").log" 2>/dev/null)"
    assert_contains "T-L5 登録を省いたことを出す" "$(last_out)" "launchctl への登録は省略します"

    # --- T-W: 重い処理の見張りの LaunchAgent（登録・解除の関数はディスク掃除と同じもの） ---
    WL="local.gamonges-prompt.heavy-watch"
    HW="$(new_home launchd-watch)"
    PW="$HW/Library/LaunchAgents/$WL.plist"
    SW="$HW/.claude/scripts/heavy-watch.py"
    wlog="$WORK/launchctl-$(basename "$HW").log"

    run_launchd_setup "$HW" "$HW" install
    assert_eq "前提: T-W1 の install は成功する" "0" "$(last_rc)"
    assert_eq "T-W1 見張りを 1 回だけ登録する" "1" "$(lc_log "$HW" "$WL" | grep -c '^bootstrap ')"
    assert_eq "T-W1 plist は plutil -lint を通る" "0" "$(plutil -lint "$PW" >/dev/null 2>&1; echo $?)"
    assert_eq "T-W1 置いたスクリプトを /usr/bin/python3 で run する" "/usr/bin/python3 $SW run" \
        "$(for k in 0 1 2; do plutil -extract "ProgramArguments.$k" raw -o - "$PW" 2>/dev/null; done | paste -sd ' ' -)"
    assert_eq "T-W1 落ちても起き直し、ログインで起き、CPU を絞られない" "true true Interactive" \
        "$(for k in KeepAlive RunAtLoad ProcessType; do plutil -extract "$k" raw -o - "$PW" 2>/dev/null; done | paste -sd ' ' -)"

    : >"$wlog"
    run_launchd_setup "$HW" "$HW" install
    assert_eq "前提: T-W2 の install は成功する" "0" "$(last_rc)"
    assert_eq "T-W2 変わっていなければ登録し直さない" "" "$(lc_log "$HW" "$WL" | grep -E '^(bootout|bootstrap) ')"

    # 外せなかった回に plist だけ新しくすると、次の install が「変更なし・登録済み」になり、古い中身で動き続ける
    echo "<!-- changed -->" >>"$PW"
    : >"$wlog"
    (export FAKE_LAUNCHCTL_BOOTOUT_FAIL="$WL"; run_launchd_setup "$HW" "$HW" install)
    assert_eq "T-W3 前の登録が外れなければ install は失敗で終わる" "1" "$(last_rc)"
    assert_contains "T-W3 失敗した段として一覧する" "$(last_out)" "  - 重い処理の見張り"
    assert_eq "T-W3 登録しない" "0" "$(lc_log "$HW" "$WL" | grep -c '^bootstrap ')"
    run_launchd_setup "$HW" "$HW" install
    assert_eq "T-W3 次の install で登録し直す" "0 1" "$(last_rc) $(lc_log "$HW" "$WL" | grep -c '^bootstrap ')"

    # KeepAlive の常駐は、スクリプトが先に消えると起き直しを繰り返す。外せないときはスクリプトも残す
    (export FAKE_LAUNCHCTL_BOOTOUT_FAIL="$WL"; run_launchd_setup "$HW" "$HW" uninstall)
    assert_contains "T-W4 外せなければ、外すコマンドを出す" "$(last_out)" "launchctl bootout gui/$(id -u)/$WL"
    assert_eq "T-W4 見張りの plist とスクリプトを残す" "yes yes" "$([[ -e "$PW" ]] && echo yes) $([[ -e "$SW" ]] && echo yes)"
    assert_contains "T-W4 ほかの段は最後まで進む" "$(last_out)" "削除完了"
    assert_eq "T-W4 ほかのスクリプトとディスク掃除の plist は消す" "" \
        "$(ls "$HW/.claude/scripts/heavy-lock.sh" "$HW/Library/LaunchAgents/local.gamonges-prompt.disk-cleanup.plist" 2>/dev/null)"

    rm -f "$wlog.unloaded-with-script"
    run_launchd_setup "$HW" "$HW" uninstall
    assert_eq "T-W5 もう一度 uninstall すると、見張りの plist とスクリプトも消える" "0" "$(ls "$PW" "$SW" 2>/dev/null | wc -l | tr -d ' ')"
    assert_eq "T-W5 スクリプトを消すのは、登録が外れた後" "$WL" "$(cat "$wlog.unloaded-with-script" 2>/dev/null)"

    # regression: 登録は外れたが plist を消せない回にスクリプトまで消すと、RunAtLoad の plist が
    # 次のログインで無いスクリプトを起こし続ける。plist を消せないときもスクリプトを残す
    run_launchd_setup "$HW" "$HW" install
    assert_eq "前提: T-W6 の install は成功する" "0" "$(last_rc)"
    RMBIN="$WORK/rm-bin"
    mkdir -p "$RMBIN"
    cat >"$RMBIN/rm" <<'EOF'
#!/bin/bash
# FAKE_RM_FAIL に渡したパスを消すときだけ失敗する。ほかは本物に委ねる
for a in "$@"; do
    if [ -n "${FAKE_RM_FAIL:-}" ] && [ "$a" = "$FAKE_RM_FAIL" ]; then exit 1; fi
done
exec /bin/rm "$@"
EOF
    chmod +x "$RMBIN/rm"
    (export PATH="$RMBIN:$PATH" FAKE_RM_FAIL="$PW"; run_launchd_setup "$HW" "$HW" uninstall)
    assert_eq "T-W6 見張りの登録は外れる" "" "$([[ -e "$WORK/launchctl-$(basename "$HW").state.$WL" ]] && echo loaded)"
    assert_eq "T-W6 plist を消せなければ、plist とスクリプトを残す" "yes yes" "$([[ -e "$PW" ]] && echo yes) $([[ -e "$SW" ]] && echo yes)"
    assert_contains "T-W6 plist を消せないことを出す" "$(last_out)" "見張りの plist を消せない"
    assert_not_contains "T-W6 登録が外れていないとは言わない" "$(last_out)" "見張りの登録が外れていないため"
    assert_contains "T-W6 ほかの段は最後まで進む" "$(last_out)" "削除完了"
    assert_eq "T-W6 ディスク掃除の plist は消す" "" "$(ls "$HW/Library/LaunchAgents/local.gamonges-prompt.disk-cleanup.plist" 2>/dev/null)"
    run_launchd_setup "$HW" "$HW" uninstall
    assert_eq "T-W6 消せる状態でもう一度 uninstall すると、plist とスクリプトも消える" "0" "$(ls "$PW" "$SW" 2>/dev/null | wc -l | tr -d ' ')"
fi
echo "T-L・T-W（LaunchAgent）の失敗: $((fail_count - L_FAIL_BEFORE)) 件"

echo ""
echo "$pass_count passed / $fail_count failed"
[[ "$fail_count" -eq 0 ]]
