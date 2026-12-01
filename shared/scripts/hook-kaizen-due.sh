#!/bin/bash
#
# hook-kaizen-due.sh
# ------------------
# SessionStart hook。有効性の確認の登録簿（正典: shared/skills/series-retro/reference/registry.md）で、
# 確認日に届いた行・期日を過ぎた行があれば、件数と先頭 3 件をメインエージェントに知らせる。
# オーナーが自分のセッションで改善を回すとき、登録して手放した期間の計測を拾い直す入口。
#
# 設計上の制約:
# - 案内であってガードではないので、内部で何が失敗しても常に exit 0 で終わる
# - 届いた行が無ければ何も出さない（毎セッション鳴る通知は無視されるようになるため）
# - 登録簿を書き換えない（due は読むだけ。表示のたびに非公開の repo の追跡ファイルを変えない）
# - KAIZEN_REGISTRY が無い環境（この repo を単独で使う人）では何も出さない
# - 登録簿が壊れているときは「読めない」の 1 行を出す（黙って 0 件に化けると、拾い漏れに気づけない）
#
# 使い方: settings.json の SessionStart hook から起動される

set -uo pipefail

# stdin の入力（Claude Code と Codex で形が違う）は使わないが、読み捨てて書き手を待たせない
cat >/dev/null 2>&1 || true

[ -n "${KAIZEN_REGISTRY:-}" ] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

# CLI は hook と同じディレクトリにある（repo の shared/scripts/ と、install 先の ~/.claude/scripts/ の両方）
# CDPATH を空にする（CDPATH があると cd がパスを出力し、改行を含むパスになって黙る）
HERE="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || exit 0
CLI="$HERE/kaizen-registry.py"
[ -f "$CLI" ] || exit 0

check_out="$(python3 "$CLI" check 2>/dev/null)"
check_rc=$?
# 「読めない」は check の欠け（rc=1: 表の崩れ・暦に無い日付・読み取りの失敗）のときだけ出す。
# 置き場が無い（rc=4）・CLI の想定外の失敗（rc=5 など）は、登録簿のせいと言えないので黙る
if [ "$check_rc" -ne 0 ] && [ "$check_rc" -ne 1 ]; then
    exit 0
fi
if [ "$check_rc" -eq 1 ]; then
    python3 - "$check_out" <<'PY' 2>/dev/null || true
import json, os, sys
first = (sys.argv[1].splitlines() or ["(理由なし)"])[0]
if first.startswith("欠け: "):
    first = first[len("欠け: "):]
print(json.dumps({"hookSpecificOutput": {
    "hookEventName": "SessionStart",
    "additionalContext": "⚠️ [有効性の確認] 登録簿が読めない（%s）: %s。期間の計測を拾えないので、"
                         "`python3 ~/.claude/scripts/kaizen-registry.py check` で欠けを確かめて直す。"
                         % (first, os.environ.get("KAIZEN_REGISTRY", ""))}}, ensure_ascii=False, indent=1))
PY
    exit 0
fi

due_json="$(python3 "$CLI" due --json 2>/dev/null)" || exit 0
python3 - "$due_json" <<'PY' 2>/dev/null || true
import json, sys
rows = json.loads(sys.argv[1])
if not rows:
    sys.exit(0)
lines = ["- %s（%s）%s — 数えるもの: %s" % (r["id"], r["state"], r["action"], r["count"]) for r in rows[:3]]
more = "（ほか %d 件）" % (len(rows) - 3) if len(rows) > 3 else ""
text = ("📏 [有効性の確認] %d 件が確認日に届いた・期日を過ぎた%s。\n%s\n"
        "測ったら `python3 ~/.claude/scripts/kaizen-registry.py record --id <ID> --by <測った人> "
        "--value <値> --verdict 合格|不合格`（採否の行は --adopted yes|no）。"
        "測れないまま期日を過ぎた行は、次の series-retro が取り上げる。" % (len(rows), more, "\n".join(lines)))
print(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": text}},
                 ensure_ascii=False, indent=1))
PY
exit 0
