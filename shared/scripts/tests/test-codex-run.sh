#!/usr/bin/env bash
# codex-run.sh（/review・/review-plan から Codex の companion を呼ぶラッパー）の挙動テスト。
#
# 守りたいのは「どの経路で終わっても --out を 1 回だけ書く（在る＝終わった）」「companion が
# exit 0 でも parseError や形の不正を成功にしない」「Codex 上では companion を呼ばない」
# 「実行ごとに別の --out に書き、前の遅い実行が今回の結果を上書きしない」。どれも壊れると skill が黙って Codex を省くか、
# 前回の結果を今回のものとして読むだけで、通常の動作確認では気づけない。
#
# 実物の Codex には一切つながない。CODEX_RUN_PLUGIN_ROOT で偽の companion（node で動く .mjs）を
# 差し込む。偽の companion は想定外の引数で exit 2 を返す（寛容な偽物だと、実物が受け付けない
# 呼び方や --model の付け忘れでも全件が通ってしまうため）。HOME は差し替えない（mise の shim が
# 壊れるため）。
#
# 起動: bash shared/scripts/tests/test-codex-run.sh

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red で全件の失敗を確かめられない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
CR="$REPO_ROOT/shared/scripts/codex-run.sh"
MODEL="gpt-6.2-sol"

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

# 実行者の環境で判定が変わらないようにする（Codex 上でテストを回すと全件が「省略」になる）
unset CODEX_THREAD_ID CODEX_SANDBOX
# 既定の運用ログ（~/.local/state/...）を汚さない
export CODEX_RUN_LOG="$WORK/default-runs.jsonl"

NODE_BIN="$(command -v node)"
BASH_BIN="/bin/bash"

# ============================================================ 共通の道具

assert_rc() {  # $1=名前 $2=期待 $3=実際
    if [[ "$3" == "$2" ]]; then pass "$1"; else fail "$1（rc=$3、期待 $2）: $(head -c 400 "$CASE/stderr" 2>/dev/null)"; fi
}

assert_eq() {  # $1=名前 $2=期待 $3=実際
    if [[ "$3" == "$2" ]]; then pass "$1"; else fail "$1（「${3:0:300}」、期待「$2」）"; fi
}

assert_has() {  # $1=名前 $2=出力 $3=含むべき文字列
    if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1（「$3」が無い）: ${2:0:400}"; fi
}

assert_not_has() {  # $1=名前 $2=出力 $3=含まないはずの文字列
    if [[ "$2" != *"$3"* ]]; then pass "$1"; else fail "$1（「$3」がある）: ${2:0:400}"; fi
}

assert_match() {  # $1=名前 $2=出力 $3=正規表現（ERE）
    if [[ "$2" =~ $3 ]]; then pass "$1"; else fail "$1（「${2:0:300}」が /$3/ に一致しない）"; fi
}

assert_true() {  # $1=名前 $2=条件の説明（失敗時） 以降=test の式
    local name="$1" why="$2"
    shift 2
    if "$@"; then pass "$name"; else fail "${name}（${why}）"; fi
}

# JSON ファイルの式の値（文字列はそのまま、それ以外は JSON）。読めなければ __PARSE_ERROR__、無ければ __NO_FILE__
jget() {  # $1=ファイル $2=式（o が JSON）
    [[ -f "$1" ]] || { echo "__NO_FILE__"; return; }
    "$NODE_BIN" -e '
        let o;
        try { o = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); }
        catch (e) { console.log("__PARSE_ERROR__"); process.exit(0); }
        const v = eval(process.argv[2]);
        console.log(typeof v === "string" ? v : JSON.stringify(v));
    ' "$1" "$2"
}

# ケースごとの作業場所。偽の companion の記録先と --out をここに置く
new_case() {  # $1=ケース名
    CASE="$WORK/$1"
    mkdir -p "$CASE"
    OUT="$CASE/out.json"
    export FAKE_LOG="$CASE/calls.log" FAKE_DIR="$CASE"
    unset FAKE_MODE FAKE_SETUP
}

# ラッパーを対象リポジトリの中で走らせる。rc は RC に入る
cr() {
    (cd "$TARGET" && "$BASH_BIN" "$CR" "$@") >"$CASE/stdout" 2>"$CASE/stderr"
    RC=$?
}

calls() { cat "$FAKE_LOG" 2>/dev/null; }

# ------------------------------------------------------------ fixture
# 対象リポジトリ（review の -C と運用ログの repo に使う）
TARGET="$WORK/target-repo"
mkdir -p "$TARGET"
git -C "$TARGET" init -q
export FAKE_CWD="$TARGET"

PLAN_FILE="$TARGET/tmp/plan.md"
mkdir -p "$TARGET/tmp"
echo "# 計画" >"$PLAN_FILE"

# 偽の companion。引数は実物（codex-companion.mjs 1.0.6）が受け付ける形のうち、
# ラッパーが渡すと決めた並びだけを通す
PLUGIN="$WORK/plugin"
mkdir -p "$PLUGIN/scripts"
cat >"$PLUGIN/scripts/codex-companion.mjs" <<'EOF'
import fs from "node:fs";

const argv = process.argv.slice(2);
if (process.env.FAKE_LOG) fs.appendFileSync(process.env.FAKE_LOG, argv.join(" ") + "\n");
const MODEL = "gpt-6.2-sol";
const mode = process.env.FAKE_MODE || "ok";
const dir = process.env.FAKE_DIR;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const print = (o) => process.stdout.write(JSON.stringify(o, null, 2) + "\n");
const bad = () => { process.stderr.write("fake: unexpected args: " + argv.join(" ") + "\n"); process.exit(2); };

const findings = [
    { severity: "high", title: "t1", body: "b1", file: "a.sh", line_start: 3, line_end: 4, confidence: 0.9, recommendation: "r1" },
    { severity: "low", title: "t2", body: "b2", file: "b.sh", line_start: 1, line_end: 1, confidence: 0.4, recommendation: "r2" },
];
const result = { verdict: "needs-attention", summary: "s", findings, next_steps: ["n"] };

const sub = argv[0];
if (sub === "setup") {
    if (argv.length !== 2 || argv[1] !== "--json") bad();
    const s = process.env.FAKE_SETUP || "ready";
    if (s === "crash") { process.stderr.write("setup exploded: boom\n"); process.exit(1); }
    if (s === "notready") {
        print({ ready: false, auth: { loggedIn: false, detail: "not authenticated" }, nextSteps: ["Run `!codex login`."] });
    } else {
        print({ ready: true, auth: { loggedIn: true, detail: "logged in" }, nextSteps: [] });
    }
    process.exit(0);
}

if (sub === "adversarial-review") {
    const ok = argv.length >= 9 && argv[1] === "--json" && argv[2] === "--model" && argv[3] === MODEL
        && argv[4] === "--base" && argv[5] && argv[6] === "-C" && argv[7] === process.env.FAKE_CWD
        && argv.slice(8).join(" ").trim() !== "";
    if (!ok) bad();
    const base = { review: "Adversarial Review", target: {}, threadId: "th", context: {}, codex: {}, rawOutput: "", reasoningSummary: null };
    const unparsed = { result: null, rawOutput: "発行処理では、JSON でない文章を返した", parseError: "stream disconnected before completion: boom" };
    switch (mode) {
        case "ok": print({ ...base, result, parseError: null }); process.exit(0);
        case "slow": await sleep(3000); print({ ...base, result: { ...result, summary: "slow" }, parseError: null }); process.exit(0);
        case "badfinding": print({ ...base, result: { ...result, findings: [findings[0], {}] }, parseError: null }); process.exit(0);
        case "badshape": print({ ...base, result: { ...result, findings: "none" }, parseError: null }); process.exit(0);
        // rawOutput は実物と同じく、JSON でない応答の本文を持つ
        case "parseerror": print({ ...base, ...unparsed }); process.exit(0);
        case "parseerror_rc": print({ ...base, ...unparsed }); process.exit(1);
        case "parseerror_rc_stderr": process.stderr.write("codex warned: " + "x".repeat(3000) + "\n"); print({ ...base, ...unparsed }); process.exit(1);
        case "noresult": print({ ...base, parseError: null }); process.exit(0);
        case "fail": process.stderr.write("codex exploded: rate limited\n"); process.exit(1);
        case "special": process.stderr.write('a "q" b\\c\nline2\n'); process.exit(1);
        case "longerr": process.stderr.write("x".repeat(3000) + "\n"); process.exit(1);
        case "badjson": process.stdout.write("{broken\n"); process.exit(0);
        default: bad();
    }
}

if (sub === "task") {
    // prompt モードだけが --effort high を挟む。plan モードに混ざったら bad() で落とす
    const isPrompt = mode.startsWith("prompt_");
    const eff = isPrompt ? 2 : 0;
    const ok = argv.length === 8 + eff && argv[1] === "--json" && argv[2] === "--model" && argv[3] === MODEL
        && (!isPrompt || (argv[4] === "--effort" && argv[5] === "high"))
        && argv[4 + eff] === "--prompt-file" && argv[5 + eff] && argv[6 + eff] === "-C" && argv[7 + eff] === process.env.FAKE_CWD;
    if (!ok) bad();
    fs.copyFileSync(argv[5 + eff], dir + "/prompt.txt");
    const base = { threadId: "th", touchedFiles: [], reasoningSummary: null };
    const md = "---\ntype: Retrospective\n---\n# 振り返り\n\n```json\n" + JSON.stringify(result) + "\n```\n";
    switch (mode) {
        case "prompt_ok": print({ ...base, status: 0, rawOutput: md }); process.exit(0);
        case "prompt_empty": print({ ...base, status: 0, rawOutput: " \n\t\n" }); process.exit(0);
        case "prompt_fail": print({ ...base, status: 1, rawOutput: "" }); process.exit(1);
        // 判定の 3 条件（rc・JSON・status）と rawOutput の null を 1 つずつ崩す
        case "prompt_rc": print({ ...base, status: 0, rawOutput: md }); process.exit(1);
        case "prompt_status": print({ ...base, status: 1, rawOutput: md }); process.exit(0);
        case "prompt_nojson": process.stdout.write(md); process.exit(0);
        case "prompt_null": print({ ...base, status: 0, rawOutput: null }); process.exit(0);
        case "plan_ok": print({ ...base, status: 0, rawOutput: "```json\n" + JSON.stringify(result) + "\n```" }); process.exit(0);
        case "plan_prefixed": print({ ...base, status: 0, rawOutput: "```text\nメモ\n```\n\n```json\n" + JSON.stringify(result) + "\n```" }); process.exit(0);
        case "plan_order": {
            const other = { ...result, verdict: "approve" };
            print({ ...base, status: 0, rawOutput: "```\n" + JSON.stringify(other) + "\n```\n\n```json\n" + JSON.stringify(result) + "\n```" }); process.exit(0);
        }
        case "plan_bare": print({ ...base, status: 0, rawOutput: "結果:\n```\n" + JSON.stringify(result) + "\n```" }); process.exit(0);
        case "plan_notjson": print({ ...base, status: 0, rawOutput: "I could not produce JSON" }); process.exit(0);
        case "plan_badfinding": {
            const bad = { ...result, findings: [findings[0], { ...findings[0], line_start: 0 }, { ...findings[0], file: "" }, { ...findings[0], severity: "blocker" }] };
            print({ ...base, status: 0, rawOutput: JSON.stringify(bad) }); process.exit(0);
        }
        case "plan_fail": print({ ...base, status: 1, rawOutput: "" }); process.exit(1);
        default: bad();
    }
}

bad();
EOF
export CODEX_RUN_PLUGIN_ROOT="$PLUGIN"

# ============================================================ review の判定

echo "--- review の判定"

new_case T1
cr review --base main --out "$OUT"
assert_rc "T1 review 成功: rc=0" 0 "$RC"
assert_eq "T1 status:ok" ok "$(jget "$OUT" o.status)"
assert_eq "T1 findings の件数" 2 "$(jget "$OUT" o.result.findings.length)"
assert_eq "T1 model" "$MODEL" "$(jget "$OUT" o.model)"
assert_eq "T1 reason は null" null "$(jget "$OUT" o.reason)"
assert_has "T1 argv" "$(calls)" "adversarial-review --json --model $MODEL --base main -C $TARGET"
assert_has "T1 setup を先に呼ぶ" "$(calls | head -1)" "setup --json"
assert_eq "T1 除いた指摘が無ければ dropped は 0" 0 "$(jget "$OUT" o.dropped)"
assert_true "T1 除いた指摘が無ければ .raw.txt を作らない" "作られている" test ! -e "$OUT.raw.txt"

new_case T2
FAKE_MODE=parseerror cr review --base main --out "$OUT"
assert_rc "T2 exit 0 でも parseError なら rc=3" 3 "$RC"
assert_eq "T2 status:unavailable" unavailable "$(jget "$OUT" o.status)"
assert_has "T2 reason に parseError の文言" "$(jget "$OUT" o.reason)" "stream disconnected before completion"
assert_match "T2 reason の先頭に生の出力の置き場所" "$(jget "$OUT" o.reason)" '^parseError（生の出力は --out と同じ場所の \.raw\.txt）'
assert_has "T2 応答の本文を <out>.raw.txt に残す" "$(cat "$OUT.raw.txt" 2>/dev/null)" "発行処理では、JSON でない文章を返した"

# companion が rc≠0 で終わったときの parseError。理由は 2000 字で切られるので、長い stderr でも置き場所が残ること
new_case T2b
FAKE_MODE=parseerror_rc cr review --base main --out "$OUT"
assert_rc "T2b exit 1 の parseError も rc=3" 3 "$RC"
assert_match "T2b reason の先頭に生の出力の置き場所" "$(jget "$OUT" o.reason)" '^parseError（生の出力は --out と同じ場所の \.raw\.txt）'
assert_has "T2b reason に parseError の文言" "$(jget "$OUT" o.reason)" "stream disconnected before completion"
assert_has "T2b 応答の本文を <out>.raw.txt に残す" "$(cat "$OUT.raw.txt" 2>/dev/null)" "発行処理では、JSON でない文章を返した"

new_case T2c
FAKE_MODE=parseerror_rc_stderr cr review --base main --out "$OUT"
assert_rc "T2c 長い stderr でも rc=3" 3 "$RC"
assert_match "T2c 長い stderr があっても先頭に生の出力の置き場所" "$(jget "$OUT" o.reason)" '^parseError（生の出力は --out と同じ場所の \.raw\.txt）'
assert_has "T2c reason に stderr" "$(jget "$OUT" o.reason)" "codex warned: xxx"
assert_has "T2c 応答の本文を <out>.raw.txt に残す" "$(cat "$OUT.raw.txt" 2>/dev/null)" "発行処理では、JSON でない文章を返した"

new_case T3
FAKE_MODE=noresult cr review --base main --out "$OUT"
assert_rc "T3 exit 0 で result 無しは rc=3" 3 "$RC"
assert_eq "T3 status:unavailable" unavailable "$(jget "$OUT" o.status)"

new_case T4
FAKE_MODE=fail cr review --base main --out "$OUT"
assert_rc "T4 companion exit 1 は rc=3" 3 "$RC"
assert_has "T4 reason に stderr の文言" "$(jget "$OUT" o.reason)" "codex exploded: rate limited"
assert_true "T4 parseError でない失敗では .raw.txt を作らない" "作られている" test ! -e "$OUT.raw.txt"

new_case T5
FAKE_SETUP=notready cr review --base main --out "$OUT"
assert_rc "T5 未ログインは rc=3" 3 "$RC"
assert_has "T5 reason に auth.detail" "$(jget "$OUT" o.reason)" "not authenticated"
assert_not_has "T5 adversarial-review を呼ばない" "$(calls)" "adversarial-review"

new_case T5b
FAKE_SETUP=crash cr review --base main --out "$OUT"
assert_rc "T5b setup が落ちたら rc=3" 3 "$RC"
assert_has "T5b reason に setup の stderr" "$(jget "$OUT" o.reason)" "setup exploded: boom"

new_case T6a
CODEX_RUN_PLUGIN_ROOT="$WORK/no-such-plugin" cr review --base main --out "$OUT"
assert_rc "T6a plugin のパスが無ければ rc=3" 3 "$RC"
assert_eq "T6a status:unavailable" unavailable "$(jget "$OUT" o.status)"

# installed_plugins.json からの解決（テスト用の上書きを外し、CLAUDE_CONFIG_DIR で差し込む）
new_case T6b
mkdir -p "$CASE/cfg/plugins"
echo '{"version":2,"plugins":{"other@x":[{"scope":"user","installPath":"/nowhere"}]}}' >"$CASE/cfg/plugins/installed_plugins.json"
(unset CODEX_RUN_PLUGIN_ROOT; CLAUDE_CONFIG_DIR="$CASE/cfg" cr review --base main --out "$OUT"; exit "$RC")
RC=$?
assert_rc "T6b installed_plugins.json に該当が無ければ rc=3" 3 "$RC"
assert_eq "T6b companion を呼ばない" "" "$(calls)"

new_case T6c
mkdir -p "$CASE/cfg/plugins"
cat >"$CASE/cfg/plugins/installed_plugins.json" <<EOF
{"version":2,"plugins":{"codex@openai-codex":[
  {"scope":"project","projectPath":"/x","installPath":"/nowhere"},
  {"scope":"user","installPath":"$PLUGIN"}
]}}
EOF
(unset CODEX_RUN_PLUGIN_ROOT; CLAUDE_CONFIG_DIR="$CASE/cfg" cr review --base main --out "$OUT"; exit "$RC")
RC=$?
assert_rc "T6c installed_plugins.json の user の installPath で解決して rc=0" 0 "$RC"

# ============================================================ Codex 上の検知

echo "--- Codex 上の検知"

new_case T7
CODEX_THREAD_ID=x cr review --base main --out "$OUT"
assert_rc "T7 CODEX_THREAD_ID は rc=4" 4 "$RC"
assert_eq "T7 status:skipped" skipped "$(jget "$OUT" o.status)"
assert_eq "T7 companion を呼ばない（setup も）" "" "$(calls)"

new_case T8
CODEX_SANDBOX=seatbelt cr review --base main --out "$OUT"
assert_rc "T8 CODEX_SANDBOX は rc=4" 4 "$RC"
assert_eq "T8 companion を呼ばない" "" "$(calls)"

new_case T9
CODEX_COMPANION_SESSION_ID=x CODEX_COMPANION_TRANSCRIPT_PATH=/x cr review --base main --out "$OUT"
assert_rc "T9 CODEX_COMPANION_* だけなら実行する（前方一致で誤判定しない）" 0 "$RC"

# ============================================================ plan モード

echo "--- plan モード"

new_case T10
FAKE_MODE=plan_ok cr plan --plan tmp/plan.md --out "$OUT"
assert_rc "T10 plan 成功: rc=0" 0 "$RC"
assert_eq "T10 status:ok" ok "$(jget "$OUT" o.status)"
assert_eq "T10 mode" plan "$(jget "$OUT" o.mode)"
assert_eq "T10 囲みの中の JSON を取り出す" needs-attention "$(jget "$OUT" o.result.verdict)"
assert_has "T10 argv" "$(calls)" "task --json --model $MODEL --prompt-file"
assert_not_has "T10 --write を付けない" "$(calls)" "--write"
assert_has "T10 プロンプトに計画ファイルの絶対パス" "$(cat "$CASE/prompt.txt" 2>/dev/null)" "$PLAN_FILE"
assert_eq "T10 除いた指摘が無ければ dropped は 0" 0 "$(jget "$OUT" o.dropped)"
assert_true "T10 除いた指摘が無ければ .raw.txt を作らない" "作られている" test ! -e "$OUT.raw.txt"

new_case T10b
# regression: json の囲みより前に別の囲みがあっても、json の囲みを取り出す
FAKE_MODE=plan_prefixed cr plan --plan tmp/plan.md --out "$OUT"
assert_rc "T10b regression: 前に text の囲みがあっても rc=0" 0 "$RC"
assert_eq "T10b json の囲みの verdict" needs-attention "$(jget "$OUT" o.result.verdict)"

new_case T10c
FAKE_MODE=plan_bare cr plan --plan tmp/plan.md --out "$OUT"
assert_rc "T10c 言語の付かない囲みだけでも rc=0" 0 "$RC"
assert_eq "T10c 囲みの中の verdict" needs-attention "$(jget "$OUT" o.result.verdict)"

new_case T10d
# 形の合う候補が 2 つあるとき、前にある言語なしの囲みより json の囲みを使う
FAKE_MODE=plan_order cr plan --plan tmp/plan.md --out "$OUT"
assert_eq "T10d json の囲みを優先する" needs-attention "$(jget "$OUT" o.result.verdict)"

new_case T11
FAKE_MODE=plan_notjson cr plan --plan tmp/plan.md --out "$OUT"
assert_rc "T11 rawOutput が JSON でなければ rc=3" 3 "$RC"
assert_eq "T11 status:unavailable" unavailable "$(jget "$OUT" o.status)"
assert_has "T11 生の出力を <out>.raw.txt に残す" "$(cat "$OUT.raw.txt" 2>/dev/null)" "I could not produce JSON"

new_case T12
FAKE_MODE=plan_fail cr plan --plan tmp/plan.md --out "$OUT"
assert_rc "T12 turn の失敗（stderr 空）は rc=3" 3 "$RC"
reason="$(jget "$OUT" o.reason)"
assert_true "T12 reason が空でない" "reason=$reason" test -n "$reason" -a "$reason" != null -a "$reason" != __NO_FILE__

# ============================================================ prompt モード

echo "--- prompt モード"

PROMPT_FILE="$TARGET/tmp/prompt.md"
printf '# 依頼\n\n振り返ってください。\n' >"$PROMPT_FILE"
PROMPT_MD="$(printf -- '---\ntype: Retrospective\n---\n# 振り返り\n\n```json\n')"

new_case T40
FAKE_MODE=prompt_ok CODEX_RUN_LOG="$CASE/runs.jsonl" cr prompt --prompt tmp/prompt.md --out "$OUT"
assert_rc "T40 prompt 成功: rc=0" 0 "$RC"
assert_eq "T40 status:ok" ok "$(jget "$OUT" o.status)"
assert_eq "T40 mode" prompt "$(jget "$OUT" o.mode)"
assert_eq "T40 model" "$MODEL" "$(jget "$OUT" o.model)"
assert_has "T40 argv（--effort high を挟む）" "$(calls)" "task --json --model $MODEL --effort high --prompt-file $PROMPT_FILE -C $TARGET"
assert_not_has "T40 --write を付けない" "$(calls)" "--write"
assert_eq "T40 依頼文をそのまま渡す" "$(cat "$PROMPT_FILE")" "$(cat "$CASE/prompt.txt" 2>/dev/null)"
# json の囲みを含んでも JSON として解釈せず、本文の全文を入れる（plan の抽出が混ざっていない）
assert_has "T40 result.text は rawOutput の全文" "$(jget "$OUT" o.result.text)" "$PROMPT_MD"
assert_eq "T40 result.text の末尾まで入る" "verdict" "$(jget "$OUT" 'o.result.text.includes("\"next_steps\"") ? "verdict" : "missing"')"
assert_eq "T40 result に verdict を持たない" undefined "$(jget "$OUT" 'typeof o.result.verdict')"
assert_eq "T40 dropped は 0" 0 "$(jget "$OUT" o.dropped)"
assert_true "T40 ok でも .raw.txt を残さない" "残っている" test ! -e "$OUT.raw.txt"
cat "$CASE/runs.jsonl" >"$CASE/line.json" 2>/dev/null
assert_eq "T40 運用ログの findings は null（件数を数えない実行）" null "$(jget "$CASE/line.json" o.findings)"
assert_eq "T40 運用ログの dropped は 0" 0 "$(jget "$CASE/line.json" o.dropped)"
assert_eq "T40 運用ログの mode" prompt "$(jget "$CASE/line.json" o.mode)"

new_case T41
FAKE_MODE=prompt_empty cr prompt --prompt tmp/prompt.md --out "$OUT"
assert_rc "T41 本文が空白だけなら rc=3" 3 "$RC"
assert_eq "T41 status:unavailable" unavailable "$(jget "$OUT" o.status)"
assert_has "T41 reason に空の旨" "$(jget "$OUT" o.reason)" "空"

new_case T42
FAKE_MODE=prompt_fail cr prompt --prompt tmp/prompt.md --out "$OUT"
assert_rc "T42 turn の失敗は rc=3" 3 "$RC"
assert_eq "T42 status:unavailable" unavailable "$(jget "$OUT" o.status)"
reason="$(jget "$OUT" o.reason)"
assert_true "T42 reason が空でない" "reason=$reason" test -n "$reason" -a "$reason" != null -a "$reason" != __NO_FILE__

# 判定の条件を 1 つずつ崩す。どれか 1 つの条件を実装から消すと、そのケースだけが ok に化けるか、
# 判定の外の例外（「想定外の失敗」）に落ちる。後者も status は同じなので、reason の中身で区別する
for c in "T44 rc≠0（status は 0）:prompt_rc:turn が失敗" "T45 status≠0（rc は 0）:prompt_status:turn が失敗" \
    "T46 stdout が JSON でない:prompt_nojson:turn が失敗" "T47 rawOutput が null:prompt_null:本文が空"; do
    name="${c%%:*}" rest="${c#*:}"
    mode="${rest%%:*}" want="${rest#*:}"
    new_case "${name%% *}"
    FAKE_MODE="$mode" cr prompt --prompt tmp/prompt.md --out "$OUT"
    assert_rc "$name は rc=3" 3 "$RC"
    assert_eq "$name は status:unavailable" unavailable "$(jget "$OUT" o.status)"
    reason="$(jget "$OUT" o.reason)"
    assert_has "$name の reason は判定の文言（${want}）" "$reason" "$want"
    assert_true "$name は .raw.txt を残さない" "残っている" test ! -e "$OUT.raw.txt"
done

new_case T43a
FAKE_MODE=prompt_ok cr prompt --out "$OUT"
assert_rc "T43a --prompt 無しは rc=2" 2 "$RC"
assert_has "T43a status:usage・reason に --prompt" "$(jget "$OUT" o.status) $(jget "$OUT" o.reason)" "usage prompt には --prompt が要る"
assert_eq "T43a companion を呼ばない" "" "$(calls)"
assert_has "T43a usage 行に prompt モードが出る" "$(cat "$CASE/stderr")" "prompt --prompt <file> --out <file>"

new_case T43b
FAKE_MODE=prompt_ok cr prompt --prompt tmp/none.md --out "$OUT"
assert_rc "T43b 依頼文のファイルが無ければ rc=2" 2 "$RC"
assert_has "T43b reason に無いファイル" "$(jget "$OUT" o.reason)" "依頼文のファイルが無い"

new_case T43c
# plan モードに --effort が混ざっていない（偽の companion が 8 個の形だけを通す）
FAKE_MODE=plan_ok cr plan --plan tmp/plan.md --out "$OUT"
assert_not_has "T43c plan は --effort を付けない" "$(calls)" "--effort"

# ============================================================ 引数不正

echo "--- 引数不正"

new_case T14a
cr bogus
assert_rc "T14a 未知のモード（--out 無し）は rc=2" 2 "$RC"

new_case T14b
cr review --base main
assert_rc "T14b --out 無しは rc=2" 2 "$RC"

new_case T14c
cr bogus --out "$OUT"
assert_rc "T14c --out はあるが未知のモードは rc=2" 2 "$RC"
assert_eq "T14c status:usage が書かれる" usage "$(jget "$OUT" o.status)"

new_case T14d
cr review --out "$OUT"
assert_rc "T14d review に --base が無ければ rc=2" 2 "$RC"
assert_eq "T14d status:usage" usage "$(jget "$OUT" o.status)"
assert_eq "T14d companion を呼ばない" "" "$(calls)"

new_case T14e
cr plan --out "$OUT"
assert_rc "T14e plan に --plan が無ければ rc=2" 2 "$RC"
assert_eq "T14e status:usage" usage "$(jget "$OUT" o.status)"

new_case T14f
cr review --base main --out "$OUT" --plan
assert_rc "T14f オプションに値が無ければ rc=2" 2 "$RC"
assert_has "T14f status:usage・reason に欠けたオプション" "$(jget "$OUT" o.status) $(jget "$OUT" o.reason)" "usage --plan に値が無い"

new_case T14g
cr review --base main --bogus --out "$OUT"
assert_rc "T14g 未知の引数は rc=2" 2 "$RC"
assert_has "T14g reason に未知の引数（その後ろの --out も読む）" "$(jget "$OUT" o.reason)" "未知の引数: --bogus"
assert_eq "T14g companion を呼ばない" "" "$(calls)"

new_case T14h
cr plan --plan tmp/no-such-plan.md --out "$OUT"
assert_rc "T14h 計画ファイルが無ければ rc=2" 2 "$RC"
assert_has "T14h reason に計画ファイル" "$(jget "$OUT" o.reason)" "計画ファイルが無い"

new_case T14j
# regression: zsh で空の未クォート変数が消え、--base の値の位置に次のオプション名が来た形
cr review --base --out "$OUT"
assert_rc "T14j regression: --base の値が -- で始まれば rc=2" 2 "$RC"
assert_eq "T14j 後ろの --out を読んで status:usage を書く" usage "$(jget "$OUT" o.status)"
assert_has "T14j reason に欠けたオプション" "$(jget "$OUT" o.reason)" "--base に値が無い"

new_case T14k
cr review --base --bogus --out "$OUT"
assert_eq "T14k 最初の不正を後の未知の引数で上書きしない" "--base に値が無い" "$(jget "$OUT" o.reason)"

new_case T14l
cr review --bogus --base --out "$OUT"
assert_eq "T14l 値の無いオプションで、前の不正を上書きしない" "未知の引数: --bogus" "$(jget "$OUT" o.reason)"

new_case T14i
cr wait --out "$OUT" --timeout-sec abc
assert_rc "T14i wait の --timeout-sec が整数でなければ rc=2" 2 "$RC"
assert_true "T14i wait の引数不正では --out を書かない（実行の結果と取り違えない）" "書かれている" test ! -e "$OUT"

# ============================================================ 運用ログ・--out の書き方

echo "--- 運用ログ・--out の書き方"

new_case T15
CODEX_RUN_LOG="$CASE/runs.jsonl" cr review --base main --out "$OUT"
assert_eq "T15 運用ログが 1 行" 1 "$(wc -l <"$CASE/runs.jsonl" 2>/dev/null | tr -d ' ')"
line="$(cat "$CASE/runs.jsonl" 2>/dev/null)"
echo "$line" >"$CASE/line.json"
assert_eq "T15 mode" review "$(jget "$CASE/line.json" o.mode)"
assert_eq "T15 status" ok "$(jget "$CASE/line.json" o.status)"
assert_eq "T15 findings" 2 "$(jget "$CASE/line.json" o.findings)"
assert_eq "T15 repo" target-repo "$(jget "$CASE/line.json" o.repo)"
assert_eq "T15 elapsed_sec は数値" number "$(jget "$CASE/line.json" 'typeof o.elapsed_sec')"
assert_eq "T15 dropped" 0 "$(jget "$CASE/line.json" o.dropped)"

new_case T15b
# worktree から実行しても、運用ログの repo はリポジトリの名前（worktree のディレクトリ名ではない）
git -C "$TARGET" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m init
git -C "$TARGET" worktree add -q "$CASE/wt-dir" 2>/dev/null
(cd "$CASE/wt-dir" && CODEX_RUN_LOG="$CASE/runs.jsonl" FAKE_CWD="$CASE/wt-dir" "$BASH_BIN" "$CR" review --base main --out "$OUT") >/dev/null 2>&1
cat "$CASE/runs.jsonl" >"$CASE/line.json" 2>/dev/null
assert_eq "T15b worktree でも repo はリポジトリの名前" target-repo "$(jget "$CASE/line.json" o.repo)"

new_case T16
echo "file" >"$CASE/blocker"
CODEX_RUN_LOG="$CASE/blocker/runs.jsonl" cr review --base main --out "$OUT"
assert_rc "T16 ログが書けなくても rc は変わらない" 0 "$RC"
assert_eq "T16 --out も変わらない" ok "$(jget "$OUT" o.status)"

new_case T17
cr review --base main --out "$CASE/new/dir/out.json"
assert_rc "T17 --out の親ディレクトリが無くても rc=0" 0 "$RC"
assert_eq "T17 作って書く" ok "$(jget "$CASE/new/dir/out.json" o.status)"

new_case T18
echo '{"status":"ok","result":{"findings":[]}}' >"$OUT"
echo "old raw" >"$OUT.raw.txt"
FAKE_SETUP=notready cr review --base main --out "$OUT"
assert_eq "T18 前回の --out は今回の結果に置き換わる" unavailable "$(jget "$OUT" o.status)"
assert_true "T18 前回の <out>.raw.txt は消える" "残っている" test ! -e "$OUT.raw.txt"

new_case T19
(cd "$TARGET" && FAKE_MODE=slow "$BASH_BIN" "$CR" review --base main --out "$OUT") >/dev/null 2>&1 &
bg=$!
sleep 1
if [[ -e "$OUT" ]]; then during=exists; else during=absent; fi
wait "$bg"
assert_eq "T19 実行中は --out が無い" absent "$during"
assert_eq "T19 終了後は --out が在る" ok "$(jget "$OUT" o.status)"

new_case T20
FAKE_MODE=badjson cr review --base main --out "$OUT"
assert_rc "T20 壊れた JSON（想定外の失敗）は rc=3" 3 "$RC"
assert_eq "T20 --out に status:unavailable" unavailable "$(jget "$OUT" o.status)"
assert_has "T20 regression: reason に JSON でない旨（想定外の rc=1 にしない）" "$(jget "$OUT" o.reason)" "JSON でない"
assert_has "T20 生の出力を <out>.raw.txt に残す" "$(cat "$OUT.raw.txt" 2>/dev/null)" "{broken"

new_case T27
# 前回の遅い実行（A）が終わる前に今回の実行（B）が始まり、B が先に終わる。--out は実行ごとに別
A_OUT="$CASE/a.json"
B_OUT="$CASE/b.json"
(cd "$TARGET" && FAKE_MODE=slow "$BASH_BIN" "$CR" review --base main --out "$A_OUT") >/dev/null 2>&1 &
bg=$!
sleep 1
start=$(date +%s)
cr review --base main --out "$B_OUT"
cr wait --out "$B_OUT" --timeout-sec 10
elapsed=$(($(date +%s) - start))
assert_rc "T27 今回の実行の wait は rc=0" 0 "$RC"
assert_true "T27 今回の実行と wait が、前の遅い実行の終了を待たない（2 秒未満）" "elapsed=${elapsed}" test "$elapsed" -lt 2
wait "$bg"
assert_eq "T27 前の遅い実行が後から終わっても、今回の --out は今回の結果のまま" s "$(jget "$B_OUT" o.result.summary)"
assert_eq "T27 前の遅い実行は自分の --out に書く" slow "$(jget "$A_OUT" o.result.summary)"

new_case T29
# regression: 前回の実行の .owner が残っていても、引数不正（usage）の --out を wait が読む
echo "old-run" >"$OUT.owner"
cr review --out "$OUT"
cr wait --out "$OUT" --timeout-sec 2
assert_rc "T29 regression: usage の --out を wait が rc=0 で読む" 0 "$RC"
assert_eq "T29 stdout に usage" usage "$(cat "$CASE/stdout")"

new_case T30
# regression: 実行中に --out のディレクトリが掃除されても（/review の Phase 1）、終了時に結果を書く
OUT="$CASE/review/out.json"
(cd "$TARGET" && FAKE_MODE=slow "$BASH_BIN" "$CR" review --base main --out "$OUT") >/dev/null 2>&1 &
bg=$!
sleep 1
find "$CASE/review" -type f -delete
wait "$bg"
assert_eq "T30 regression: 掃除の後も --out に status:ok" ok "$(jget "$OUT" o.status)"

new_case T31
cr new --out tmp/x.json
assert_rc "T31 new は rc=0" 0 "$RC"
p1="$(cat "$CASE/stdout")"
assert_match "T31 new は <stem>.<id>.<ext> を 1 行出す" "$p1" '^tmp/x\.[0-9]{8}-[0-9]{6}-[0-9]+\.json$'
cr new --out tmp/x.json
assert_true "T31 呼ぶたびに違う値" "1 回目=${p1} 2 回目=$(cat "$CASE/stdout")" test "$p1" != "$(cat "$CASE/stdout")"
assert_eq "T31 ファイルを作らない" "" "$(ls "$TARGET"/tmp/x.* 2>/dev/null)"
cr new --out tmp/review.d/x
assert_match "T31 stem は basename で分ける（ディレクトリの . で分けない）" "$(cat "$CASE/stdout")" '^tmp/review\.d/x\.[0-9]{8}-[0-9]{6}-[0-9]+$'
assert_true "T31 ディレクトリを作らない" "作られている" test ! -e "$TARGET/tmp/review.d"
CODEX_RUN_LOG="$CASE/runs.jsonl" cr new --out tmp/x.json
assert_true "T31 運用ログを書かない" "書かれている" test ! -e "$CASE/runs.jsonl"
cr new
assert_rc "T31 new に --out が無ければ rc=2" 2 "$RC"
cr new --out "$OUT" --bogus
assert_rc "T31 new の未知の引数は rc=2" 2 "$RC"
assert_true "T31 new の引数不正では基底のパスに usage を書かない" "書かれている" test ! -e "$OUT"

new_case T28
# regression: 1 件の不正な finding で、残りの正しい指摘まで捨てない
FAKE_MODE=badfinding cr review --base main --out "$OUT"
assert_rc "T28 regression: findings の一部が不正でも rc=0" 0 "$RC"
assert_eq "T28 status:ok" ok "$(jget "$OUT" o.status)"
assert_eq "T28 正しい指摘だけが残る" 1 "$(jget "$OUT" o.result.findings.length)"
assert_eq "T28 dropped に除いた件数" 1 "$(jget "$OUT" o.dropped)"
assert_has "T28 生の出力を <out>.raw.txt に残す" "$(cat "$OUT.raw.txt" 2>/dev/null)" '"findings"'

new_case T28b
FAKE_MODE=plan_badfinding cr plan --plan tmp/plan.md --out "$OUT"
assert_rc "T28b regression: plan で line_start が 0・file が空・severity が想定外の指摘があっても rc=0" 0 "$RC"
assert_eq "T28b 正しい指摘だけが残る" 1 "$(jget "$OUT" o.result.findings.length)"
assert_eq "T28b dropped に除いた件数" 3 "$(jget "$OUT" o.dropped)"
assert_has "T28b 生の出力を <out>.raw.txt に残す" "$(cat "$OUT.raw.txt" 2>/dev/null)" '"line_start":0'

new_case T28c
FAKE_MODE=badshape cr review --base main --out "$OUT"
assert_rc "T28c findings が配列でなければ rc=3" 3 "$RC"
assert_eq "T28c status:unavailable" unavailable "$(jget "$OUT" o.status)"
assert_eq "T28c ok 以外の dropped は null" null "$(jget "$OUT" o.dropped)"
assert_has "T28c 生の出力を <out>.raw.txt に残す" "$(cat "$OUT.raw.txt" 2>/dev/null)" '"none"'

# ============================================================ wait

echo "--- wait"

new_case T21
echo '{"status":"ok","mode":"review","model":"m","elapsed_sec":1,"reason":null,"result":null}' >"$OUT"
start=$(date +%s)
cr wait --out "$OUT"
elapsed=$(($(date +%s) - start))
assert_rc "T21 --out が在れば rc=0" 0 "$RC"
assert_eq "T21 stdout に status" ok "$(cat "$CASE/stdout")"
assert_true "T21 所要が 2 秒未満" "elapsed=${elapsed}" test "$elapsed" -lt 2
assert_eq "T21 wait は companion を呼ばない" "" "$(calls)"

new_case T22
start=$(date +%s)
cr wait --out "$OUT" --timeout-sec 2
elapsed=$(($(date +%s) - start))
assert_rc "T22 現れなければ rc=3" 3 "$RC"
assert_true "T22 所要が 2〜6 秒" "elapsed=${elapsed}" test "$elapsed" -ge 2 -a "$elapsed" -le 6

new_case T23
(cd "$TARGET" && FAKE_MODE=slow "$BASH_BIN" "$CR" review --base main --out "$OUT") >/dev/null 2>&1 &
bg=$!
start=$(date +%s)
cr wait --out "$OUT" --timeout-sec 20
elapsed=$(($(date +%s) - start))
wait "$bg"
assert_rc "T23 実行の完了を待って rc=0" 0 "$RC"
assert_eq "T23 stdout に status" ok "$(cat "$CASE/stdout")"
assert_true "T23 現れた時点で戻る（10 秒未満）" "elapsed=${elapsed}" test "$elapsed" -lt 10

new_case T23b
cr wait --timeout-sec 2
assert_rc "T23b wait に --out が無ければ rc=2" 2 "$RC"

# ============================================================ node 不在・エスケープ

echo "--- node 不在・エスケープ"

if PATH=/usr/bin:/bin command -v node >/dev/null 2>&1; then
    fail "T24/T25 の前提: PATH=/usr/bin:/bin でも node が見える（$(PATH=/usr/bin:/bin command -v node)）"
else
    new_case T24
    PATH=/usr/bin:/bin cr review --base main --out "$OUT"
    assert_rc "T24 node 不在は rc=3" 3 "$RC"
    assert_eq "T24 status:unavailable" unavailable "$(jget "$OUT" o.status)"
    assert_has "T24 reason に node" "$(jget "$OUT" o.reason)" "node"

    new_case T25
    CODEX_THREAD_ID=x PATH=/usr/bin:/bin cr review --base main --out "$OUT"
    assert_rc "T25 Codex 上かつ node 不在は rc=4" 4 "$RC"
    assert_eq "T25 status:skipped" skipped "$(jget "$OUT" o.status)"
fi

new_case T26
FAKE_MODE=special cr review --base main --out "$OUT"
assert_rc "T26 rc=3" 3 "$RC"
expected="$(printf 'a "q" b\\c\nline2')"
assert_eq "T26 \"・\\・改行を含む reason が JSON として読めて元の文字列と一致" "$expected" "$(jget "$OUT" o.reason)"

new_case T26b
FAKE_MODE=longerr cr review --base main --out "$OUT"
assert_eq "T26b reason は 2000 文字で切る" 2000 "$(jget "$OUT" o.reason.length)"

# ============================================================ 結果

echo ""
echo "PASS: $pass_count / FAIL: $fail_count"
[[ "$fail_count" -eq 0 ]]
