#!/usr/bin/env bash
# release-video の補助スクリプト（shared/skills/release-video/scripts/）の挙動テスト。
#
# 壊れても「それらしく」動き続けるものを守る:
#   - 台本の検証・承認・段の状態（scenes.py）: 古い承認や素材のまま次の段へ進む
#   - カード・重ね表示（render.py）: 他人の文字列が HTML・JS に埋まる（エスケープ漏れ）、ぼかしの式の黙った脱落
#   - 声（voice.py）: 規約の確認なしの合成、loopback 以外・プロキシ・リダイレクトでのナレーションの送信
#   - 合成（compose.py）: 前の段が揃わないままの合成、尺の超過、途中の出力の残り
# 外部のもの（ffmpeg・ffprobe・say・VOICEVOX）はすべて偽にする。実物には触れず、ネットワークの外に出ない。
#
# スクリプトは /usr/bin/python3（3.9）でも動かす前提なので、python3 と /usr/bin/python3 が
# 別物なら両方で全件を回す。テスト側の補助（JSON の読み書き）は python3 に固定する。
#
# 起動: bash shared/scripts/tests/test-release-video.sh

# set -e は使わない。1 件目の失敗で残りが走らなくなると、Red で全件の失敗を確かめられない
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
S="$REPO_ROOT/shared/skills/release-video/scripts"
REF="$REPO_ROOT/shared/skills/release-video/reference"

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
NC='\033[0m'

pass_count=0
fail_count=0
skip_count=0
LABEL=""

pass() { echo -e "${GREEN}[PASS]${NC} ${LABEL}$1"; pass_count=$((pass_count + 1)); }
fail() { echo -e "${RED}[FAIL]${NC} ${LABEL}$1"; fail_count=$((fail_count + 1)); }
skip() { echo -e "${YELLOW}[SKIP]${NC} ${LABEL}$1"; skip_count=$((skip_count + 1)); }

BASE="$(mktemp -d)"
cleanup() { rm -rf "$BASE"; }
trap cleanup EXIT

HPY="$(command -v python3)"

# ---------------------------------------------------------------- 偽のコマンド
# ffmpeg: 引数を 1 行ずつ $FAKE_DIR/ffmpeg.log に書き、最後の引数のファイルを作る。
#   FAKE_FFMPEG_FAIL=concat なら、結合のときだけ（途中の出力を作ってから）失敗する。all なら毎回（途中の出力を作ってから）失敗する
# ffprobe: 最後の引数のファイル名ごとの長さを $FAKE_DIR/durations（「名前 秒」の行）から返す。無ければ 10.0
#   引数に stream=width,height があれば、大きさを $FAKE_DIR/sizes（「名前 幅,高さ」の行）から返す。無ければ 1920,1080
# say: -v・-o・-f を $FAKE_DIR/say.log に書き、-o のファイルを作る
BIN="$BASE/bin"
mkdir -p "$BIN"
cat > "$BIN/ffmpeg" <<'SH'
#!/usr/bin/env bash
[ -n "${FAKE_DIR:-}" ] || exit 9
last="${@: -1}"
printf '%s\n' "ffmpeg $*" >> "$FAKE_DIR/ffmpeg.log"
mkdir -p "$(dirname "$last")"
printf 'FAKE' > "$last"
if [ "${FAKE_FFMPEG_FAIL:-}" = "concat" ]; then
  case " $* " in *" concat "*) exit 1 ;; esac
fi
if [ "${FAKE_FFMPEG_FAIL:-}" = "all" ]; then exit 1; fi
exit 0
SH
cat > "$BIN/ffprobe" <<'SH'
#!/usr/bin/env bash
[ -n "${FAKE_DIR:-}" ] || exit 9
last="${@: -1}"
name="$(basename "$last")"
v=""
case " $* " in
  *" stream=width,height "*)
    if [ -f "$FAKE_DIR/sizes" ]; then v="$(awk -v n="$name" '$1==n{print $2}' "$FAKE_DIR/sizes" | head -n 1)"; fi
    echo "${v:-1920,1080}"
    exit 0 ;;
esac
if [ -f "$FAKE_DIR/durations" ]; then v="$(awk -v n="$name" '$1==n{print $2}' "$FAKE_DIR/durations" | head -n 1)"; fi
echo "${v:-10.0}"
SH
cat > "$BIN/say" <<'SH'
#!/usr/bin/env bash
[ -n "${FAKE_DIR:-}" ] || exit 9
voice=""; out=""; txt=""
while [ $# -gt 0 ]; do
  case "$1" in
    -v) voice="$2"; shift 2 ;;
    -o) out="$2"; shift 2 ;;
    -f) txt="$2"; shift 2 ;;
    *) shift ;;
  esac
done
{ printf 'voice=%s\n' "$voice"; printf 'text=%s\n' "$(cat "$txt" 2>/dev/null)"; } >> "$FAKE_DIR/say.log"
[ -n "$out" ] && printf 'AIFF' > "$out"
exit 0
SH
chmod +x "$BIN/ffmpeg" "$BIN/ffprobe" "$BIN/say"

# ---------------------------------------------------------------- テスト側の補助（python3 に固定）
HELPER="$BASE/helper.py"
cat > "$HELPER" <<'PY'
import json, os, sys

cmd = sys.argv[1]
if cmd == "mut":
    # mut <file> <python の文>: JSON を読み、d に文を当てて書き戻す
    d = json.load(open(sys.argv[2], encoding="utf-8"))
    exec(sys.argv[3], {"d": d})
    json.dump(d, open(sys.argv[2], "w", encoding="utf-8"), ensure_ascii=False)
elif cmd == "get":
    # get <file> <python の式>: JSON を読み、式の値を 1 行で出す
    d = json.load(open(sys.argv[2], encoding="utf-8"))
    print(eval(sys.argv[3], {"d": d}))
elif cmd == "reorder":
    # キーの並びと空白だけを変える（中身は同じ）
    d = json.load(open(sys.argv[2], encoding="utf-8"))
    def rev(o):
        if isinstance(o, dict):
            return {k: rev(o[k]) for k in sorted(o, reverse=True)}
        if isinstance(o, list):
            return [rev(x) for x in o]
        return o
    open(sys.argv[2], "w", encoding="utf-8").write(json.dumps(rev(d), ensure_ascii=False, indent=7))
elif cmd == "cfg":
    # overlay.js の先頭の「window.__ovConfig = <JSON>;」を取り出して JSON で出す
    first = open(sys.argv[2], encoding="utf-8").readline().rstrip("\n")
    pre = "window.__ovConfig = "
    assert first.startswith(pre) and first.endswith(";"), first[:60]
    print(json.dumps(json.loads(first[len(pre):-1]), ensure_ascii=False))
elif cmd in ("tl", "frames", "cardent"):
    # 被検の rv_common を直接呼ぶ（measure は映像を %.1f で出し 6.0 と 6.033 を見分けられない）
    # tl <scripts> <dir>: 時間割の各項目を「id video length」（repr）で出す
    # frames <scripts> <dir> <id>: コマ数・時刻の数・最後の時刻・2 つ目の時刻
    # cardent <scripts> <dir> <id> <file> <duration>: mark が書くのと同じ形の cards の manifest の項目を置く（照合がそろった記録）
    sys.path.insert(0, sys.argv[2])
    import rv_common as rv
    ctx = rv.load_ctx(sys.argv[3])
    if cmd == "tl":
        for it in rv.timeline(ctx)[0]:
            print(it["id"], repr(it["video"]), repr(it["length"]))
    elif cmd == "frames":
        card = next(s for s in ctx.scenes if s["id"] == sys.argv[4])["card"]
        ts = rv.frame_times(card)
        print(rv.motion_frames(card), len(ts), repr(ts[-1]), repr(ts[1]))
    else:
        sc = next(s for s in ctx.scenes if s["id"] == sys.argv[4])
        mp = rv.manifest_path(ctx, "cards")
        m = rv.read_manifest(mp) or {}
        f = os.path.join(ctx.dir, "cards", sys.argv[5])
        m[sys.argv[4]] = {"sha": rv.input_sha(ctx, "cards", sc), "file": sys.argv[5],
                          "content": rv.file_sha(f), "duration": float(sys.argv[6])}
        rv.write_manifest(mp, m)
elif cmd == "png":
    # png <path> <w> <h> <tag>: PNG の署名と IHDR（幅・高さ）だけを持つ偽の png。tag で中身を変える
    import struct, zlib
    w, h = int(sys.argv[3]), int(sys.argv[4])
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    chunk = struct.pack(">I", len(ihdr)) + b"IHDR" + ihdr + struct.pack(">I", zlib.crc32(b"IHDR" + ihdr) & 0xFFFFFFFF)
    open(sys.argv[2], "wb").write(b"\x89PNG\r\n\x1a\n" + chunk + sys.argv[5].encode("utf-8"))
PY

# ---------------------------------------------------------------- 台本の fixture（Claude が実際に書く形）
FIX_SCENES="$BASE/fixture-scenes.json"
cat > "$FIX_SCENES" <<'JSON'
{
  "version": 1,
  "title": "テスト機能",
  "max_seconds": 120,
  "gap_seconds": 0.5,
  "scenes": [
    {"id": "1", "section": "intro", "kind": "card", "seconds": 8, "screen": "タイトルカード",
     "telop": "概要", "narr": "新しい機能を紹介します。",
     "card": {"kicker": "小見出し", "lines": ["本文 1", "**強調**"], "sub": "補足"}},
    {"id": "2-1", "section": "demo", "kind": "record", "seconds": 10, "screen": "画面の操作",
     "telop": "操作 | 説明", "narr": "ここで日本語 ABC を押します。"},
    {"id": "3", "section": "omit", "kind": "omit", "screen": "―", "telop": "省略した内容", "narr": ""},
    {"id": "4", "section": "caveat", "kind": "record", "seconds": 6, "screen": "補足の画面",
     "telop": "注意", "narr": ""},
    {"id": "5", "section": "future", "kind": "card", "seconds": 8, "screen": "締め", "telop": "今後",
     "narr": "ご要望をお寄せください。",
     "card": {"kicker": "今後", "lines": ["次の予定"], "sub": "お待ちください"}}
  ]
}
JSON

# 動くカード（steps・図）を含む台本。計画の公開インターフェースの例のカード（終了 6.2 秒・187 コマ）をそのまま使う
FIX_MOTION="$BASE/fixture-motion.json"
cat > "$FIX_MOTION" <<'JSON'
{
  "version": 1,
  "title": "動くカードの機能",
  "max_seconds": 120,
  "gap_seconds": 0.5,
  "scenes": [
    {"id": "1", "section": "intro", "kind": "card", "seconds": 8, "screen": "タイトルカード",
     "telop": "概要", "narr": "新しい機能を紹介します。",
     "card": {"kicker": "小見出し", "lines": ["本文 1", "**強調**"], "sub": "補足"}},
    {"id": "3", "section": "value", "kind": "card", "seconds": 8, "screen": "仕組みの図", "telop": "申請の流れ", "narr": "申請は自動で振り分けられます",
     "card": {
       "kicker": "仕組み", "lines": ["申請は**自動で**振り分けられる"],
       "grid": {"cols": 4, "rows": 2},
       "nodes": [{"id": "form", "label": "申請フォーム", "at": [0, 1]},
                 {"id": "route", "label": "振り分け", "at": [1.5, 1]},
                 {"id": "team", "label": "担当チーム", "at": [3, 1]}],
       "edges": [{"id": "e1", "from": "form", "to": "route"}, {"id": "e2", "from": "route", "to": "team"}],
       "steps": [
         {"do": "show", "id": "kicker", "at": 0, "dur": 0.4},
         {"do": "show", "id": "lines.1", "at": 0.4, "dur": 0.6},
         {"do": "show", "id": "form", "at": 1.2, "dur": 0.4},
         {"do": "show", "id": "e1", "at": 1.6, "dur": 0.4},
         {"do": "show", "id": "route", "at": 2.0, "dur": 0.4},
         {"do": "show", "id": "e2", "at": 2.4, "dur": 0.4},
         {"do": "show", "id": "team", "at": 2.8, "dur": 0.4},
         {"do": "flow", "id": ["e1", "e2"], "label": "申請", "at": 3.4, "dur": 2.0},
         {"do": "emph", "id": "team", "at": 5.4, "dur": 0.5},
         {"do": "text", "id": "route", "set": "振り分け済み", "at": 5.6, "dur": 0.6}
       ]}},
    {"id": "2-1", "section": "demo", "kind": "record", "seconds": 10, "screen": "画面の操作",
     "telop": "操作", "narr": "ここで押します。"}
  ]
}
JSON

# 声の記録（say。特定の声の名前は使わない）
FIX_VOICE="$BASE/fixture-voice.json"
cat > "$FIX_VOICE" <<'JSON'
{"engine": "say", "voice": "TestVoice", "speed": 1.0, "pause_scale": 1.0, "credit": "",
 "terms": {"source": "OS の使用許諾", "summary": "要点", "use": "テスト", "credit_required": false,
           "confirmed_by_user": true, "confirmed_on": "2026-01-01"}}
JSON

FIX_SCRIPT="$BASE/fixture-script.md"
cat > "$FIX_SCRIPT" <<'MD'
---
type: Video Script
title: テスト機能のデモ動画の台本
description: テスト用
status: draft
---
# 台本

前の文。

<!-- scenes:begin -->
古い表
<!-- scenes:end -->

## 後ろの節

後ろの文。
MD

PROFILE_B="$BASE/profile-b.json"
cat > "$PROFILE_B" <<'JSON'
{"talk": {"sections": [{"id": "intro", "label": "前置き"}, {"id": "demo", "label": "デモ"},
                       {"id": "omit", "label": "省略"}, {"id": "caveat", "label": "注意"},
                       {"id": "future", "label": "今後"}]},
 "brand": {"logo_text": "LOGO-B", "colors": {"accent": "#112233"}},
 "reading": {"replacements": [{"from": "ABC", "to": "エービーシー"}]}}
JSON
PROFILE_A="$BASE/profile-a.json"
printf '{"talk": {"sections": [{"id": "only-a", "label": "A だけ"}]}}' > "$PROFILE_A"
# PROFILE_C は PROFILE_B のロゴだけを変えた設定（カードにだけ効く設定の変更）
PROFILE_C="$BASE/profile-c.json"
cat > "$PROFILE_C" <<'JSON'
{"talk": {"sections": [{"id": "intro", "label": "前置き"}, {"id": "demo", "label": "デモ"},
                       {"id": "omit", "label": "省略"}, {"id": "caveat", "label": "注意"},
                       {"id": "future", "label": "今後"}]},
 "brand": {"logo_text": "LOGO-C", "colors": {"accent": "#112233"}},
 "reading": {"replacements": [{"from": "ABC", "to": "エービーシー"}]}}
JSON

H() { "$HPY" "$HELPER" "$@"; }

# ---------------------------------------------------------------- 検査の補助
assert_rc() { # 名前 期待 実際 [補足]
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: rc=$3（期待 $2）${4:+ — $4}"; fi
}
assert_has() { # 名前 ファイル 文字列
  if grep -qF -- "$3" "$2" 2>/dev/null; then pass "$1"; else fail "$1: 「$3」が無い（$(head -c 200 "$2" 2>/dev/null | tr '\n' ' ')）"; fi
}
assert_not_has() { # 名前 ファイル 文字列
  if grep -qF -- "$3" "$2" 2>/dev/null; then fail "$1: 「$3」がある"; else pass "$1"; fi
}
assert_one_line() { # 名前 ファイル
  local n; n="$(grep -c . "$2" 2>/dev/null || true)"
  if [ "$n" = "1" ]; then pass "$1"; else fail "$1: stderr が ${n} 行（$(head -c 200 "$2" | tr '\n' ' ')）"; fi
}
last_line() { grep . "$1" | tail -n 1; }
listing() { (cd "$1" && find . | LC_ALL=C sort); }

# 被検のスクリプトの実行。出力は $W/out と $W/err、終了コードは rc
PY=""
W=""
FAKE_DIR=""
ENVP=()
sc() { # スクリプト名 引数…
  local name="$1"; shift
  env FAKE_DIR="$FAKE_DIR" PATH="$BIN:$PATH" ${ENVP[@]+"${ENVP[@]}"} "$PY" "$S/$name" "$@" > "$W/out" 2> "$W/err"
  rc=$?
}

new_dir() { # 新しい作業ディレクトリ（空白と ' を含む）を作って D に入れる
  NDIR=$((NDIR + 1))
  D="$W/rv dry's $NDIR"
  mkdir -p "$D"
}
NDIR=0
D=""

# 前の段（承認・表・声・録画・カード）を実際の書き手（table・approve・voice.py synth・mark）で done にする
FAKE_DURS='1.aiff 3.0
2-1.aiff 4.0
5.aiff 2.0
2-1.webm 8.0
4.webm 6.0
release-video.mp4 50.0
'
# 出力の長さ（偽の ffprobe の返す値）だけを差し替える
set_out_dur() { # 秒
  { printf '%s' "$FAKE_DURS" | grep -v '^release-video.mp4 '; printf 'release-video.mp4 %s\n' "$1"; } > "$FAKE_DIR/durations"
}
mk_done_base() { # [profile]
  new_dir
  local prof=()
  [ -n "${1:-}" ] && prof=(--profile "$1")
  printf '%s' "$FAKE_DURS" > "$FAKE_DIR/durations"
  cp "$FIX_SCENES" "$D/scenes.json"
  cp "$FIX_VOICE" "$D/voice.json"
  cp "$FIX_SCRIPT" "$D/script.md"
  sc scenes.py table --dir "$D" ${prof[@]+"${prof[@]}"} || true
  sc scenes.py approve --dir "$D"
  [ "$rc" -eq 0 ] || echo "mk_done: approve 失敗 $(cat "$W/err")" >&2
  sc voice.py synth --dir "$D"
  [ "$rc" -eq 0 ] || echo "mk_done: synth 失敗 $(cat "$W/err")" >&2
  # 録画: overlay → 撮影用の session（印）→ begin → 素材（偽の webm）。カード: html → begin → 素材（偽の png）
  sc render.py overlay --dir "$D"
  sc scenes.py session --dir "$D"
  [ "$rc" -eq 0 ] || echo "mk_done: session 失敗 $(cat "$W/err")" >&2
  sc scenes.py begin --dir "$D" --stage record --id 2-1
  sc scenes.py begin --dir "$D" --stage record --id 4
  mkdir -p "$D/clips" "$D/cards"
  printf 'webm-2-1' > "$D/clips/2-1.webm"; printf 'webm-4' > "$D/clips/4.webm"
  sc render.py card --dir "$D"
  sc scenes.py begin --dir "$D" --stage cards --id 1
  sc scenes.py begin --dir "$D" --stage cards --id 5
  H png "$D/cards/1.png" 1920 1080 png-1; H png "$D/cards/5.png" 1920 1080 png-5
  sc scenes.py mark --dir "$D" --stage record --id 2-1
  sc scenes.py mark --dir "$D" --stage record --id 4
  sc scenes.py mark --dir "$D" --stage cards --id 1
  sc scenes.py mark --dir "$D" --stage cards --id 5
}
mk_done() { # [profile]  全段 done（合成まで）
  mk_done_base "${1:-}"
  : > "$FAKE_DIR/ffmpeg.log"
  sc compose.py --dir "$D"
  [ "$rc" -eq 0 ] || echo "mk_done: compose 失敗 $(cat "$W/err")" >&2
}

stage_line() { grep "^$1:" "$W/out" | head -n 1; }

# ================================================================ scenes.py
suite_scenes() {
  # --- validate: 正常
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  sc scenes.py validate --dir "$D"
  assert_rc "validate: 正常な台本は exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  # 相対パス（cwd が repo の外）でも同じ
  (cd "$W" && env FAKE_DIR="$FAKE_DIR" PATH="$BIN:$PATH" "$PY" "$S/scenes.py" validate --dir "rv dry's $NDIR" > "$W/out" 2> "$W/err"); rc=$?
  assert_rc "validate: --dir に相対パスを渡しても exit 0（cwd に依存しない）" 0 "$rc" "$(head -n 1 "$W/err")"

  # --- validate: 誤り。exit 1・キー名を含む 1 行・新しいファイルができない
  bad_scene() { # 名前 python の文 期待するキー名
    new_dir; cp "$FIX_SCENES" "$D/scenes.json"
    sc scenes.py validate --dir "$D"   # 設定の写しを先に作っておく（以後の差分は検証の失敗によるものだけ）
    H mut "$D/scenes.json" "$2"
    listing "$D" > "$W/before"
    sc scenes.py validate --dir "$D"
    listing "$D" > "$W/after"
    if [ "$rc" -eq 1 ] && grep -qF -- "$3" "$W/err" && [ "$(grep -c . "$W/err")" -eq 1 ] && cmp -s "$W/before" "$W/after"; then
      pass "validate: $1 → exit 1・「$3」を含む 1 行・ファイルが増えない"
    else
      fail "validate: $1 → rc=${rc}、stderr=$(head -c 200 "$W/err" | tr '\n' ' ')（期待: 「$3」）"
    fi
  }
  bad_scene "id の重複" 'd["scenes"][1]["id"] = "1"' 'id'
  bad_scene "パスになる id" 'd["scenes"][1]["id"] = "../x"' 'id'
  bad_scene "空の id" 'd["scenes"][1]["id"] = ""' 'id'
  bad_scene "未知の kind" 'd["scenes"][1]["kind"] = "movie"' 'kind'
  bad_scene "シーンの未知のキー" 'd["scenes"][1]["colour"] = 1' 'colour'
  bad_scene "最上位の未知のキー" 'd["extra"] = 1' 'extra'
  bad_scene "kind: card で card 無し" 'del d["scenes"][0]["card"]' 'card'
  bad_scene "card の未知のキー" 'd["scenes"][0]["card"]["body"] = "x"' 'body'
  bad_scene "card.lines が文字列" 'd["scenes"][0]["card"]["lines"] = "x"' 'lines'
  bad_scene "設定の段に無い section" 'd["scenes"][1]["section"] = "zzz"' 'section'
  bad_scene "seconds が 0" 'd["scenes"][1]["seconds"] = 0' 'seconds'
  bad_scene "seconds が負" 'd["scenes"][1]["seconds"] = -3' 'seconds'
  bad_scene "seconds が文字列" 'd["scenes"][1]["seconds"] = "10"' 'seconds'
  bad_scene "seconds が真偽値" 'd["scenes"][1]["seconds"] = True' 'seconds'
  bad_scene "gap_seconds が負" 'd["gap_seconds"] = -1' 'gap_seconds'
  bad_scene "max_seconds が 0" 'd["max_seconds"] = 0' 'max_seconds'
  bad_scene "narr のキーが無い" 'del d["scenes"][1]["narr"]' 'narr'
  bad_scene "narr が文字列でない" 'd["scenes"][1]["narr"] = 5' 'narr'
  bad_scene "version が違う" 'd["version"] = 2' 'version'
  bad_scene "scenes が空" 'd["scenes"] = []' 'scenes'

  # --- validate: 動くカード・図（steps・grid・nodes・edges）。1 つの条件だけを崩し、場所と理由の語の両方で確かめる
  new_dir; cp "$FIX_MOTION" "$D/scenes.json"
  sc scenes.py validate --dir "$D"
  assert_rc "validate(図): 公開インターフェースの例のカードは exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  bad_card() { # 名前 python の文（c が例のカードの card） 場所 理由の語
    new_dir; cp "$FIX_MOTION" "$D/scenes.json"
    sc scenes.py validate --dir "$D"
    H mut "$D/scenes.json" "c = d['scenes'][1]['card']; $2"
    listing "$D" > "$W/before"
    sc scenes.py validate --dir "$D"
    listing "$D" > "$W/after"
    if [ "$rc" -eq 1 ] && grep -qF -- "$3" "$W/err" && grep -qF -- "$4" "$W/err" && [ "$(grep -c . "$W/err")" -eq 1 ] && cmp -s "$W/before" "$W/after"; then
      pass "validate(図): $1 → exit 1・「$3」と「$4」を含む 1 行"
    else
      fail "validate(図): $1 → rc=${rc}、stderr=$(head -c 200 "$W/err" | tr '\n' ' ')（期待: 「$3」「$4」）"
    fi
  }
  bad_card "未知の語" 'c["steps"][0]["do"] = "zoom"' 'steps[0].do' '未知の語'
  bad_card "未知の対象の id" 'c["steps"][2]["id"] = "nosuch"' 'steps[2].id' '対象が無い'
  bad_card "at が無い" 'del c["steps"][0]["at"]' 'steps[0].at' '0 以上'
  bad_card "at が負" 'c["steps"][0]["at"] = -1' 'steps[0].at' '0 以上'
  bad_card "dur が 0" 'c["steps"][0]["dur"] = 0' 'steps[0].dur' '正の'
  bad_card "dur が文字列" 'c["steps"][0]["dur"] = "1"' 'steps[0].dur' '正の'
  bad_card "at が無限大" 'c["steps"][0]["at"] = float("inf")' 'steps[0].at' '有限'
  bad_card "dur が NaN" 'c["steps"][0]["dur"] = float("nan")' 'steps[0].dur' '有限'
  bad_card "終わりの 30 倍が有限でない（1e308）" 'c["steps"][0]["dur"] = 1e308' 'steps[0].dur' '有限'
  bad_card "move に to が無い" 'c["steps"].append({"do": "move", "id": "form", "at": 0, "dur": 1})' 'steps[10].to' '番地'
  bad_card "move の to が有限でない" 'c["steps"].append({"do": "move", "id": "form", "at": 0, "dur": 1, "to": [1, float("inf")]})' 'steps[10].to' '番地'
  bad_card "text に set が無い" 'c["steps"].append({"do": "text", "id": "form", "at": 0, "dur": 1})' 'steps[10].set' '文字列'
  bad_card "move の対象が矢印" 'c["steps"].append({"do": "move", "id": "e1", "at": 0, "dur": 1, "to": [0, 0]})' 'steps[10].id' '箱だけ'
  bad_card "text の対象が本文" 'c["steps"].append({"do": "text", "id": "kicker", "at": 0, "dur": 1, "set": "x"})' 'steps[10].id' '箱だけ'
  bad_card "flow の対象が箱" 'c["steps"][7]["id"] = "form"' 'steps[7].id' '矢印だけ'
  bad_card "flow の対象が空の配列" 'c["steps"][7]["id"] = []' 'steps[7].id' '矢印だけ'
  bad_card "flow の label が文字列でない" 'c["steps"][7]["label"] = 1' 'steps[7].label' '文字列'
  bad_card "語に無いキー（show に to）" 'c["steps"][0]["to"] = [0, 0]' 'steps[0]' "未知のキー 'to'"
  bad_card "steps が空の配列" 'c["steps"] = []' 'card.steps' '空でない配列'
  bad_card "steps の要素がオブジェクトでない" 'c["steps"][0] = "show"' 'steps[0]' 'オブジェクトでない'
  bad_card "lines.<n> が行数を超える" 'c["steps"][1]["id"] = "lines.2"' 'steps[1].id' '対象が無い'
  bad_card "lines.0 は無い（1 始まり）" 'c["steps"][1]["id"] = "lines.0"' 'steps[1].id' '対象が無い'
  bad_card "sub の無いカードで sub を対象にする" 'c["steps"][0]["id"] = "sub"' 'steps[0].id' '対象が無い'
  bad_card "空文字の kicker を対象にする" 'c["kicker"] = ""' 'steps[0].id' '対象が無い'
  bad_card "nodes があるのに grid が無い" 'del c["grid"]' 'card.grid' 'nodes があるとき必須'
  bad_card "grid の cols が 0" 'c["grid"]["cols"] = 0' 'grid.cols' '正の整数'
  bad_card "grid の rows が小数" 'c["grid"]["rows"] = 1.5' 'grid.rows' '正の整数'
  bad_card "grid の未知のキー" 'c["grid"]["gap"] = 1' 'card.grid' "未知のキー 'gap'"
  bad_card "grid がオブジェクトでない" 'c["grid"] = [4, 3]' 'card.grid' 'オブジェクトでない'
  bad_card "nodes の要素がオブジェクトでない" 'c["nodes"][0] = "form"' 'nodes[0]' 'オブジェクトでない'
  bad_card "edges が配列でない" 'c["edges"] = {}' 'card.edges' '配列でない'
  bad_card "edges の要素がオブジェクトでない" 'c["edges"][0] = "e1"' 'edges[0]' 'オブジェクトでない'
  bad_card "nodes が空の配列" 'c["nodes"] = []; c["edges"] = []' 'card.nodes' '空でない配列'
  bad_card "箱の id が不正" 'c["nodes"][0]["id"] = "a.b"' 'nodes[0].id' '不正な id'
  bad_card "箱の id が予約の名前" 'c["nodes"][0]["id"] = "kicker"' 'nodes[0].id' '予約'
  bad_card "箱と矢印の id が重複" 'c["edges"][0]["id"] = "form"' 'edges[0].id' '重複'
  bad_card "箱の label が文字列でない" 'c["nodes"][0]["label"] = 3' 'nodes[0].label' '文字列'
  bad_card "箱の at が数 2 つでない" 'c["nodes"][0]["at"] = [0]' 'nodes[0].at' '番地'
  bad_card "箱の未知のキー" 'c["nodes"][0]["w"] = 3' 'nodes[0]' "未知のキー 'w'"
  bad_card "矢印の端点の箱が無い" 'c["edges"][0]["from"] = "nosuch"' 'edges[0].from' '箱が無い'
  bad_card "矢印の両端が同じ箱" 'c["edges"][0]["to"] = "form"' 'edges[0].to' '同じ箱'
  bad_card "nodes が無いのに edges がある" 'del c["nodes"]; del c["grid"]; c["steps"] = [s for s in c["steps"] if s["id"] in ("kicker", "lines.1")]' 'card.edges' 'nodes があるときだけ'
  bad_card "カードの未知のキーは今のまま誤り" 'c["arrows"] = []' 'card' "未知のキー 'arrows'"
  # regression: hashable でない値・float にできない巨大な int で traceback にせず、場所つきの 1 行で止める
  bad_card "矢印の端点が配列" 'c["edges"][0]["from"] = ["form"]' 'edges[0].from' '箱が無い'
  bad_card "text の対象が配列" 'c["steps"][9]["id"] = ["route"]' 'steps[9].id' '箱だけ'
  bad_card "move の対象がオブジェクト" 'c["steps"].append({"do": "move", "id": {"a": 1}, "at": 0, "dur": 1, "to": [0, 0]})' 'steps[10].id' '箱だけ'
  bad_card "do が配列" 'c["steps"][0]["do"] = ["show"]' 'steps[0].do' '未知の語'
  bad_card "at が float にできない巨大な整数" 'c["steps"][0]["at"] = 10**309' 'steps[0].at' '有限'
  bad_card "dur が float にできない巨大な整数" 'c["steps"][0]["dur"] = 10**309' 'steps[0].dur' '有限'
  bad_card "終わりのコマ数だけが float にできない巨大な整数" 'c["steps"][0]["at"] = 10**308; c["steps"][0]["dur"] = 1' 'steps[0].dur' '有限'
  bad_card "箱の at が float にできない巨大な整数" 'c["nodes"][0]["at"] = [10**309, 0]' 'nodes[0].at' '番地'
  # 動きの終わり（at + dur）の上限 600 秒（桁違いの値で数千万コマを撮らない）
  bad_card "動きの終わりが上限（600 秒）を超える" 'c["steps"][-1]["dur"] = 600' 'steps[9].dur' '600 秒'
  # 止めない側: 格子の外の箱・長いラベル・seconds より長い動き・図だけで steps 無し・nodes の無い grid
  ok_card() { # 名前 python の文
    new_dir; cp "$FIX_MOTION" "$D/scenes.json"
    H mut "$D/scenes.json" "c = d['scenes'][1]['card']; $2"
    sc scenes.py validate --dir "$D"
    assert_rc "validate(図): $1 は止めない（exit 0）" 0 "$rc" "$(head -n 1 "$W/err")"
  }
  ok_card "格子の外の箱の番地と move の行き先" 'c["nodes"][0]["at"] = [9, -2]; c["steps"].append({"do": "move", "id": "team", "at": 1, "dur": 1, "to": [7, 5]})'
  ok_card "全角 30 字のラベル" 'c["nodes"][0]["label"] = "あ" * 30'
  ok_card "seconds（8 秒）より長い動き（終了 20 秒）" 'c["steps"][-1]["dur"] = 14.4'
  ok_card "steps の無い図（静止の図）" 'del c["steps"]'
  ok_card "nodes の無い grid（害が無い）" 'del c["nodes"]; del c["edges"]; c["steps"] = [s for s in c["steps"] if s["id"] in ("kicker", "lines.1")]'
  ok_card "flow の対象が矢印の id 1 つ（配列でない）・label なし" 'c["steps"][7]["id"] = "e1"; del c["steps"][7]["label"]'
  ok_card "lines（本文の全体）を対象にする" 'c["steps"][1]["id"] = "lines"'
  ok_card "動きの終わりがちょうど上限の 600 秒" 'c["steps"][-1]["at"] = 0; c["steps"][-1]["dur"] = 600'
  ok_card "箱と矢印の id が Object.prototype のキーの名前" 'c["nodes"][0]["id"] = "constructor"; c["edges"][0]["from"] = "constructor"; c["edges"][0]["id"] = "valueOf"; c["steps"][2]["id"] = "constructor"; c["steps"][3]["id"] = "valueOf"; c["steps"][7]["id"] = ["valueOf", "e2"]'
  # JSON の構文エラーと、ファイルが無い
  new_dir; printf '{"version": 1,}' > "$D/scenes.json"
  sc scenes.py validate --dir "$D"
  if [ "$rc" -eq 1 ] && [ "$(grep -c . "$W/err")" -eq 1 ] && grep -q 'scenes.json' "$W/err"; then pass "validate: JSON の構文エラーは scenes.json を含む 1 行で exit 1"; else fail "validate: JSON の構文エラー rc=${rc} $(head -c 200 "$W/err")"; fi
  new_dir
  sc scenes.py validate --dir "$D"
  if [ "$rc" -eq 1 ] && grep -q 'scenes.json' "$W/err"; then pass "validate: scenes.json が無いと exit 1"; else fail "validate: scenes.json 無し rc=${rc}"; fi
  # 引数の誤りは exit 2
  sc scenes.py validate --nonsense
  assert_rc "validate: 引数の誤りは exit 2" 2 "$rc"

  # --- 設定ファイルの検証
  bad_profile() { # 名前 設定の内容 期待するキー名
    new_dir; cp "$FIX_SCENES" "$D/scenes.json"
    printf '%s' "$2" > "$W/p.json"
    sc scenes.py validate --dir "$D" --profile "$W/p.json"
    if [ "$rc" -eq 1 ] && grep -qF -- "$3" "$W/err" && [ "$(grep -c . "$W/err")" -eq 1 ] && [ ! -e "$D/profile.json" ]; then
      pass "profile: $1 → exit 1・「$3」を含む 1 行・写しを作らない"
    else
      fail "profile: $1 → rc=${rc}、stderr=$(head -c 200 "$W/err" | tr '\n' ' ')、写し=$([ -e "$D/profile.json" ] && echo 有 || echo 無)"
    fi
  }
  bad_profile "未知のキー" '{"foo": 1}' 'foo'
  bad_profile "利用者の設定に予約のキー _source" '{"_source": "x"}' '_source'
  bad_profile "色が CSS を壊す値" '{"brand": {"colors": {"accent": "red;}"}}}' 'accent'
  bad_profile "未知の色の名前" '{"brand": {"colors": {"neon": "#fff"}}}' 'neon'
  bad_profile "font_family に ; を含む" '{"brand": {"font_family": "a;b"}}' 'font_family'
  bad_profile "blur_patterns が配列でない" '{"privacy": {"blur_patterns": "x"}}' 'blur_patterns'
  bad_profile "段の id が重複" '{"talk": {"sections": [{"id": "a", "label": "x"}, {"id": "a", "label": "y"}]}}' 'sections'
  bad_profile "置き換え表の形が違う" '{"reading": {"replacements": [{"from": "a"}]}}' 'replacements'
  bad_profile "JSON でない" '{x' 'profile'

  # --- 設定の写し（AC-16）
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  ENVP=(RELEASE_VIDEO_PROFILE="$PROFILE_A")
  sc scenes.py validate --dir "$D" --profile "$PROFILE_B"
  assert_rc "写し: 環境変数が A でも --profile B を使って検証が通る" 0 "$rc" "$(head -n 1 "$W/err")"
  if [ "$(H get "$D/profile.json" 'd["_source"]')" = "$PROFILE_B" ]; then pass "写し: 最初に解決した設定（B）が profile.json に写る"; else fail "写し: _source=$(H get "$D/profile.json" 'd.get("_source")')"; fi
  sc scenes.py validate --dir "$D"
  assert_rc "写し: 以後は --profile 無しでも B の値（段の一覧）で検証が通る（環境変数は A のまま）" 0 "$rc" "$(head -n 1 "$W/err")"
  sc scenes.py status --dir "$D"
  assert_rc "写し: status も写しを使う" 0 "$rc" "$(head -n 1 "$W/err")"
  if ! grep -q 'section' "$W/out"; then pass "写し: status が B の段の一覧で台本を読む（A の一覧なら section の不一致になる）"; else fail "写し: status が A で読んだ $(head -n 2 "$W/out")"; fi
  ENVP=()
  # 設定なしで始めた後に環境変数を設定しても、写しが優先される
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  sc scenes.py validate --dir "$D"
  assert_rc "写し: 設定なしでも検証が通る（既定の段）" 0 "$rc" "$(head -n 1 "$W/err")"
  if [ "$(H get "$D/profile.json" 'd["_source"]')" = "none" ]; then pass "写し: 設定なしは _source が none"; else fail "写し: 設定なしの _source"; fi
  if [ "$(H get "$D/profile.json" 'len(d["_searched"]) >= 1')" = "True" ]; then pass "写し: 探した場所を記録する"; else fail "写し: _searched が空"; fi
  ENVP=(RELEASE_VIDEO_PROFILE="$PROFILE_A")
  sc scenes.py validate --dir "$D"
  assert_rc "写し: 後から環境変数 A を設定しても写し（設定なし）が優先される" 0 "$rc" "$(head -n 1 "$W/err")"
  ENVP=()
  # 写しが無く環境変数だけ → 環境変数を写す
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  ENVP=(RELEASE_VIDEO_PROFILE="$PROFILE_B")
  sc scenes.py validate --dir "$D"
  if [ "$rc" -eq 0 ] && [ "$(H get "$D/profile.json" 'd["_source"]')" = "$PROFILE_B" ]; then pass "写し: 写しが無ければ環境変数の設定を写す"; else fail "写し: 環境変数 rc=${rc}"; fi
  ENVP=()
  # --profile C で写しを置き換える → stderr に通知、設定に依存する段（cards）が stale
  mk_done "$PROFILE_B"
  sc scenes.py status --dir "$D"
  if [ "$(stage_line cards)" != "" ] && stage_line cards | grep -q done; then pass "写し: 置き換える前は cards が done"; else fail "写し: 置き換え前の cards: $(stage_line cards)"; fi
  sc scenes.py status --dir "$D" --profile "$PROFILE_C"
  assert_has "写し: --profile C で「設定を置き換えた」を stderr に出す" "$W/err" "設定を置き換えた"
  stage_line cards | grep -q stale && pass "写し: 置き換えると cards が stale" || fail "写し: cards=$(stage_line cards)"
  stage_line record | grep -q done && pass "写し: record は done のまま（ロゴは重ね表示に入らない）" || fail "写し: record=$(stage_line record)"
  stage_line voice | grep -q done && pass "写し: voice は done のまま（読みの置き換えは同じ）" || fail "写し: voice=$(stage_line voice)"
  # 同じ設定を --profile で渡し直しても置き換えの通知は出ない
  sc scenes.py status --dir "$D" --profile "$PROFILE_C"
  assert_not_has "写し: 同じ中身なら置き換えの通知を出さない" "$W/err" "設定を置き換えた"

  # --- table
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"; cp "$FIX_SCRIPT" "$D/script.md"
  sc scenes.py table --dir "$D"
  assert_rc "table: exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  "$HPY" - "$FIX_SCRIPT" "$D/script.md" "$W" <<'PY'
import sys
a = open(sys.argv[1], encoding="utf-8").read()
b = open(sys.argv[2], encoding="utf-8").read()
B, E = "<!-- scenes:begin -->", "<!-- scenes:end -->"
def split(s):
    i = s.index(B) + len(B); j = s.index(E)
    return s[:i], s[i:j], s[j:]
def nostatus(s):
    return "\n".join(l for l in s.split("\n") if not l.startswith("status:"))
a0, _, a2 = split(a)
b0, mid, b2 = split(b)
open(sys.argv[3] + "/table.mid", "w", encoding="utf-8").write(mid)
ok = nostatus(a0) == nostatus(b0) and a2 == b2
sys.exit(0 if ok else 1)
PY
  rc=$?
  assert_rc "table: 印の外は変わらない（frontmatter の status の行を除く）" 0 "$rc"
  assert_has "table: 表に id 2-1 の行がある" "$W/table.mid" "2-1"
  assert_has "table: セルの | はエスケープされる" "$W/table.mid" '操作 \| 説明'
  assert_not_has "table: 古い表は消える" "$W/table.mid" "古い表"
  cp "$D/script.md" "$W/script.once"
  sc scenes.py table --dir "$D"
  cmp -s "$W/script.once" "$D/script.md" && pass "table: 2 回流しても同じ" || fail "table: 2 回目で変わった"
  assert_has "table: 承認が無ければ status: draft" "$D/script.md" "status: draft"
  # 改行を含むセルは <br> にする（表が崩れない）
  H mut "$D/scenes.json" 'd["scenes"][0]["telop"] = "一行目\n二行目"'
  sc scenes.py table --dir "$D"
  assert_has "table: セルの改行は <br> にする" "$D/script.md" "一行目<br>二行目"
  # 印が無い・片方だけ → exit 1 でファイルに触れない
  for variant in none begin end; do
    new_dir; cp "$FIX_SCENES" "$D/scenes.json"
    case "$variant" in
      none) grep -v 'scenes:' "$FIX_SCRIPT" > "$D/script.md" ;;
      begin) grep -v 'scenes:end' "$FIX_SCRIPT" > "$D/script.md" ;;
      end) grep -v 'scenes:begin' "$FIX_SCRIPT" > "$D/script.md" ;;
    esac
    cp "$D/script.md" "$W/script.keep"
    sc scenes.py table --dir "$D"
    if [ "$rc" -eq 1 ] && cmp -s "$W/script.keep" "$D/script.md"; then pass "table: 印が${variant}のとき exit 1 でファイルに触れない"; else fail "table: 印が${variant} rc=${rc}"; fi
  done
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  sc scenes.py table --dir "$D"
  assert_rc "table: script.md が無いと exit 1" 1 "$rc"

  # --- approve
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"; cp "$FIX_SCRIPT" "$D/script.md"
  sc scenes.py approve --dir "$D"
  if [ "$rc" -eq 1 ] && [ ! -e "$D/approved.json" ]; then pass "approve: 表が古いと exit 1 で何も書かない"; else fail "approve: 表が古い rc=${rc}"; fi
  sc scenes.py table --dir "$D"
  sc scenes.py approve --dir "$D"
  assert_rc "approve: 表が一致していれば exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  if [ "$(H get "$D/approved.json" 'len(d["sha"])')" = "64" ] && [ -n "$(H get "$D/approved.json" 'd["date"]')" ]; then pass "approve: approved.json に sha（64 桁）と日付を書く"; else fail "approve: approved.json $(cat "$D/approved.json" 2>/dev/null)"; fi
  assert_has "approve: script.md を status: stable にする" "$D/script.md" "status: stable"
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"; cp "$FIX_SCRIPT" "$D/script.md"
  sc scenes.py table --dir "$D"
  H mut "$D/scenes.json" 'd["scenes"][1]["kind"] = "movie"'
  sc scenes.py approve --dir "$D"
  if [ "$rc" -eq 1 ] && [ ! -e "$D/approved.json" ] && grep -q 'status: draft' "$D/script.md"; then pass "approve: validate が通らないと exit 1 で何も書かない"; else fail "approve: 不正な台本 rc=${rc}"; fi

  # --- status
  new_dir
  sc scenes.py status --dir "$D"
  assert_rc "status: 空のディレクトリでも exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  stage_line script | grep -q todo && pass "status: 空のディレクトリは script が todo" || fail "status: 空 script=$(stage_line script)"
  [ "$(last_line "$W/out")" = "next: script" ] && pass "status: 空のディレクトリの最後の行は next: script" || fail "status: 空 last=$(last_line "$W/out")"
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"; cp "$FIX_SCRIPT" "$D/script.md"
  sc scenes.py table --dir "$D"
  sc scenes.py status --dir "$D"
  if stage_line script | grep -q todo && grep -q '確認待ち' "$W/out"; then pass "status: approved.json が無ければ script は todo（利用者の確認待ち）"; else fail "status: 承認なし $(stage_line script)"; fi

  mk_done
  sc scenes.py status --dir "$D"
  for st in script voice record cards compose; do
    stage_line "$st" | grep -q done && pass "status: 全段 done の fixture で $st が done" || fail "status: $st=$(stage_line "$st")（$(cat "$W/err" | head -n 2)）"
  done
  [ "$(last_line "$W/out")" = "next: none" ] && pass "status: 全部 done なら next: none" || fail "status: last=$(last_line "$W/out")"
  # AC-4: 承認の後に narr を変えて table → script が stale・next: script・status: draft
  H mut "$D/scenes.json" 'd["scenes"][0]["narr"] = "新しい機能を、紹介します。"'
  sc scenes.py table --dir "$D"
  sc scenes.py status --dir "$D"
  if stage_line script | grep -q stale && grep -q '再承認待ち' "$W/out" && [ "$(last_line "$W/out")" = "next: script" ] && grep -q 'status: draft' "$D/script.md"; then
    pass "status(AC-4): 承認の後に台本を変えると script が stale（再承認待ち）・next: script・script.md が draft"
  else
    fail "status(AC-4): script=$(stage_line script) last=$(last_line "$W/out")"
  fi
  sc scenes.py approve --dir "$D"
  sc scenes.py status --dir "$D"
  if stage_line script | grep -q done && stage_line voice | grep -q stale && stage_line record | grep -q done && stage_line cards | grep -q done && [ "$(last_line "$W/out")" = "next: voice" ]; then
    pass "status(AC-4): 再承認の後は voice だけが stale（record・cards は done）・next: voice"
  else
    fail "status(AC-4): voice=$(stage_line voice) record=$(stage_line record) cards=$(stage_line cards) last=$(last_line "$W/out")"
  fi
  # 承認の後に scenes.json を変えて table を流さない → 表が古い/承認が古い → stale
  mk_done
  H mut "$D/scenes.json" 'd["scenes"][1]["telop"] = "別のテロップ"'
  sc scenes.py status --dir "$D"
  stage_line script | grep -q stale && pass "status: 承認の後の変更（table 未実行）でも script は stale" || fail "status: script=$(stage_line script)"
  sc scenes.py table --dir "$D"
  sc scenes.py status --dir "$D"
  stage_line script | grep -q stale && grep -q '再承認' "$W/out" && pass "status: table の後も再承認まで stale" || fail "status: table 後 script=$(stage_line script)"
  # 表だけ古い（scenes.json は承認のとおり）→ stale（table を流す）
  mk_done
  "$HPY" - "$D/script.md" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
open(p, "w", encoding="utf-8").write(s.replace("省略した内容", "手で書き換えた"))
PY
  sc scenes.py status --dir "$D"
  if stage_line script | grep -q stale && grep -q 'table' "$W/out"; then pass "status: 表だけ古いと script は stale（table を流す）"; else fail "status: 表だけ古い script=$(stage_line script)"; fi
  # 各段の todo（manifest が無い）
  mk_done
  rm -f "$D/audio/manifest.json" "$D/clips/manifest.json" "$D/cards/manifest.json" "$D/build/manifest.json"
  sc scenes.py status --dir "$D"
  for st in voice record cards compose; do
    stage_line "$st" | grep -q todo && pass "status: manifest が無ければ $st は todo" || fail "status: $st=$(stage_line "$st")"
  done
  # sha の不一致（record の telop を変える。承認の前後で台本の変更は stale になるので承認し直す）
  mk_done
  H mut "$D/scenes.json" 'd["scenes"][1]["screen"] = "別の画面"'
  sc scenes.py table --dir "$D"; sc scenes.py approve --dir "$D"
  sc scenes.py status --dir "$D"
  stage_line record | grep -q stale && grep -q '2-1' <<<"$(stage_line record)" && pass "status: record の入力（screen）を変えると stale（どの id か）" || fail "status: record=$(stage_line record)"
  # AC-17: 同じ入力のまま素材だけ書き換える → record が stale、mark し直す → record は done・compose が stale
  mk_done
  printf 'webm-2-1-retake' > "$D/clips/2-1.webm"
  sc scenes.py status --dir "$D"
  stage_line record | grep -q stale && pass "status(AC-17): 同じ入力で素材だけ書き換えると record が stale（content の不一致）" || fail "status(AC-17): record=$(stage_line record)"
  sc scenes.py begin --dir "$D" --stage record --id 2-1
  printf 'webm-2-1-retake' > "$D/clips/2-1.webm"
  sc scenes.py mark --dir "$D" --stage record --id 2-1
  sc scenes.py status --dir "$D"
  if stage_line record | grep -q done && stage_line compose | grep -q stale; then pass "status(AC-17): mark し直すと record は done・compose が stale"; else fail "status(AC-17): record=$(stage_line record) compose=$(stage_line compose)"; fi
  # gap_seconds を変える → compose だけ stale（承認のやり直しは要るが、voice・record・cards は影響を受けない）
  mk_done
  H mut "$D/scenes.json" 'd["gap_seconds"] = 1.5'
  sc scenes.py table --dir "$D"; sc scenes.py approve --dir "$D"
  sc scenes.py status --dir "$D"
  if stage_line compose | grep -q stale && stage_line voice | grep -q done && stage_line record | grep -q done && stage_line cards | grep -q done; then pass "status(AC-17): gap_seconds を変えると compose だけが stale"; else fail "status(AC-17): gap compose=$(stage_line compose) voice=$(stage_line voice)"; fi
  # 出力の中身が変わった → compose が stale
  mk_done
  printf 'tampered' > "$D/release-video.mp4"
  sc scenes.py status --dir "$D"
  stage_line compose | grep -q stale && pass "status: 出力の中身が記録と違えば compose は stale" || fail "status: tampered compose=$(stage_line compose)"
  # 出力が無い
  mk_done
  rm -f "$D/release-video.mp4"
  sc scenes.py status --dir "$D"
  stage_line compose | grep -qE 'todo|stale' && pass "status: 出力が無ければ compose は done でない" || fail "status: 出力なし compose=$(stage_line compose)"
  # restore: data-changes.md に「戻した日時」が空の行 → record が restore
  mk_done
  cat > "$D/data-changes.md" <<'MD'
---
type: Video Data Log
title: 撮影用データの控え
description: テスト
status: draft
---
| # | 画面 | 項目 | 元の値 | 撮影用の値 | 確認を取った日時 | 戻した日時 | 戻したことの確認 |
|---|------|------|--------|-----------|------------------|-----------|------------------|
| 1 | 設定画面 | 表示名 | 旧 | 新 | 2026-01-01 10:00 | | |
MD
  sc scenes.py status --dir "$D"
  if stage_line record | grep -q restore && grep -q '設定画面' "$W/out" && [ "$(last_line "$W/out")" = "next: record" ]; then pass "status(AC-15): 戻していない書き込みがあると record は restore・next: record"; else fail "status(AC-15): record=$(stage_line record) last=$(last_line "$W/out")"; fi
  "$HPY" - "$D/data-changes.md" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
open(p, "w", encoding="utf-8").write(s.replace("2026-01-01 10:00 | | |", "2026-01-01 10:00 | 2026-01-01 11:00 | 読み直して戻った |"))
PY
  sc scenes.py status --dir "$D"
  stage_line record | grep -q done && pass "status: 戻した日時を記録すれば record は done に戻る" || fail "status: 戻した後 record=$(stage_line record)"
  # 控えの解析は fail-closed（regression: 列ずれ・見出し違い・欠けた行を「戻した」と読んで合成へ進んだ）。
  # 条件ごとに、その条件だけが崩れた控えを 1 つずつ当てる。status は読むだけなので、全段 done の D を使い回す
  mk_done
  DC_FM='---\ntype: Video Data Log\ntitle: t\ndescription: t\nstatus: draft\n---\n'
  DC_HEAD='| # | 画面 | 項目 | 元の値 | 撮影用の値 | 確認を取った日時 | 戻した日時 | 戻したことの確認 |'
  DC_SEP='|---|------|------|--------|-----------|------------------|-----------|------------------|'
  dc_case() { # 名前 期待（restore / done） 表の本文（見出しと区切りの後ろ。空なら行なし）[見出し]
    { printf "$DC_FM"; printf '%s\n%s\n' "${4:-$DC_HEAD}" "$DC_SEP"; [ -n "$3" ] && printf '%s\n' "$3"; } > "$D/data-changes.md"
    sc scenes.py status --dir "$D"
    if [ "$2" = restore ]; then
      if [ "$rc" -eq 0 ] && [ ! -s "$W/err" ] && stage_line record | grep -q restore && [ "$(last_line "$W/out")" = "next: record" ]; then pass "控え(fail-closed): $1 → record は restore・next: record"; else fail "控え(fail-closed): $1 → rc=${rc} record=$(stage_line record) last=$(last_line "$W/out") err=$(head -c 200 "$W/err")"; fi
    else
      if [ "$rc" -eq 0 ] && stage_line record | grep -q done && [ "$(last_line "$W/out")" = "next: none" ]; then pass "控え(止めすぎない): $1 → record は done"; else fail "控え(止めすぎない): $1 → rc=${rc} record=$(stage_line record) err=$(head -c 200 "$W/err")"; fi
    fi
  }
  dc_case "(a) 元の値に \\| を含み戻した日時が空" restore '| 1 | 設定画面 | 表示名 | A\|B | 新 | 2026-01-01 10:00 | | |'
  stage_line record | grep -q '設定画面・表示名' && pass "控え(fail-closed): (a) どの画面・項目かを出す" || fail "控え(fail-closed): (a) msg=$(stage_line record)"
  # (a') は 2 つずれると「戻した日時」「戻したことの確認」の位置に別の値が来て、両方とも埋まって見える
  dc_case "(a') エスケープしない | で列が見出しより多い" restore '| 1 | 設定画面 | 表示名 | A|B|C | 新 | 2026-01-01 10:00 | | 読み直して戻った |'
  dc_case "(b) 見出しが「戻した日」" restore '| 1 | 設定画面 | 表示名 | 旧 | 新 | 2026-01-01 10:00 | | |' '| # | 画面 | 項目 | 元の値 | 撮影用の値 | 確認を取った日時 | 戻した日 | 戻したことの確認 |'
  dc_case "(b') 見出しに「戻したことの確認」が無い" restore '| 1 | 設定画面 | 表示名 | 旧 | 新 | 2026-01-01 10:00 | 2026-01-01 11:00 |' '| # | 画面 | 項目 | 元の値 | 撮影用の値 | 確認を取った日時 | 戻した日時 |'
  dc_case "(c) 列が見出しより少ない途中の行" restore '| 1 | 設定画面 | 表示名 | 旧 |'
  dc_case "(d) 値が - だけの実データの行" restore '| - | - | - | - | - | - | | |'
  dc_case "(e) 戻した日時はあるが戻したことの確認が空" restore '| 1 | 設定画面 | 表示名 | 旧 | 新 | 2026-01-01 10:00 | 2026-01-01 11:00 | |'
  dc_case "(e') 戻した日時が - だけ" restore '| 1 | 設定画面 | 表示名 | 旧 | 新 | 2026-01-01 10:00 | - | 読み直して戻った |'
  dc_case "(f) UTF-8 として読めない控え" restore "$(printf '| 1 | \377\376 | x | 旧 | 新 | d | d | d |')"
  dc_case "(g) 行頭の | が欠けた未復元の行" restore '1 | 設定画面 | 表示名 | 旧 | 新 | 2026-01-01 10:00 | | |'
  dc_case "全行を戻した控え" done '| 1 | 設定画面 | 表示名 | 旧 | 新 | 2026-01-01 10:00 | 2026-01-01 11:00 | 読み直して戻った |'
  dc_case "\\| を含み戻した控え" done '| 1 | 設定画面 | 表示名 | A\|B | 新 | 2026-01-01 10:00 | 2026-01-01 11:00 | 読み直して戻った |'
  dc_case "見出しと区切りだけ（雛形のまま）" done ''
  dc_case "全セルが空の行だけ" done '|  |  |  |  |  |  |  |  |'
  dc_case "取り消せない操作を了承して実行し、了承の記録で閉じた行" done '| 1 | 通知 | 送信 | - | 送信済み | 2026-01-01 10:00 | 2026-01-01 10:05 | 取り消せない操作（利用者が了承） |'
  rm -f "$D/data-changes.md"
  # 台本が読めない作業ディレクトリ（作り直しで控えだけを引き継いだ直後の形）でも控えを読む
  new_dir
  { printf "$DC_FM"; printf '%s\n%s\n' "$DC_HEAD" "$DC_SEP"; printf '| 1 | 設定画面 | 表示名 | 旧 | 新 | 2026-01-01 10:00 | | |\n'; } > "$D/data-changes.md"
  sc scenes.py status --dir "$D"
  if [ "$rc" -eq 0 ] && stage_line record | grep -q todo && stage_line record | grep -q '撮影用データも戻していない' && stage_line record | grep -q '設定画面'; then pass "控え(fail-closed): 台本が無くても控えを読み、record の行に戻していない画面を出す（todo のまま）"; else fail "控え(fail-closed): 台本なし rc=${rc} record=$(stage_line record)"; fi

  # --- rebuild（作り直し。regression: 戻していない控えごと退避先へ移し、戻し忘れが見えなくなった）
  DC_PENDING='| 1 | 設定画面 | 表示名 | 旧 | 新 | 2026-01-01 10:00 | | |'
  DC_DONE='| 1 | 設定画面 | 表示名 | 旧 | 新 | 2026-01-01 10:00 | 2026-01-01 11:00 | 読み直して戻った |'
  dc_write() { { printf "$DC_FM"; printf '%s\n%s\n' "$DC_HEAD" "$DC_SEP"; printf '%s\n' "$2"; } > "$1/data-changes.md"; }
  bak_of() { sed -n 's/^rebuild: .* を \(.*\) へ退避した.*$/\1/p' "$W/out" | head -n 1; }
  leftovers() { ls -d "$D".bak-* "$D".new-* 2>/dev/null | grep -c . || true; }
  refuse_rebuild() { # 名前 [rebuild の追加の引数]
    listing "$D" > "$W/before"
    sc scenes.py rebuild --dir "$D" "${@:2}"
    listing "$D" > "$W/after"
    if [ "$rc" -eq 1 ] && cmp -s "$W/before" "$W/after" && [ "$(leftovers)" = "0" ] && [ "$(grep -c . "$W/err")" = "1" ]; then pass "rebuild: $1 → exit 1・何も動かさない・退避先も作業用も残らない"; else fail "rebuild: $1 → rc=${rc} 残り=$(leftovers) err=$(head -c 300 "$W/err")"; fi
  }
  mk_done; dc_write "$D" "$DC_PENDING"
  refuse_rebuild "戻していない控えがあり --carry が無い"
  if grep -q '先に戻' "$W/err" && grep -q -- '--carry' "$W/err" && grep -q '設定画面' "$W/err"; then pass "rebuild: 止めた 1 行に「先に戻す」「--carry」と画面の名前を出す"; else fail "rebuild: 止めた理由 $(cat "$W/err")"; fi
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  BAD_HEAD='| # | 画面 | 項目 | 元の値 | 撮影用の値 | 確認を取った日時 | 戻した日 | 戻したことの確認 |'
  { printf "$DC_FM"; printf '%s\n%s\n%s\n' "$BAD_HEAD" "$DC_SEP" "$DC_PENDING"; } > "$D/data-changes.md"
  refuse_rebuild "読めない控え（見出しが違う）があり --carry が無い"
  # --carry: 控えを写してから入れ替える。引き継いだ控えは、前の段を置き直しても合成を止め続ける
  mk_done; dc_write "$D" "$DC_PENDING"
  listing "$D" > "$W/before"; cp "$D/data-changes.md" "$W/dc.keep"
  sc scenes.py rebuild --dir "$D" --carry
  BAK="$(bak_of)"
  if [ "$rc" -eq 0 ] && [ -n "$BAK" ] && [ -d "$BAK" ] && listing "$BAK" | cmp -s "$W/before" -; then pass "rebuild --carry: exit 0・退避先に元の全ファイルが残る"; else fail "rebuild --carry: rc=${rc} 退避先=${BAK} err=$(head -c 200 "$W/err")"; fi
  if [ "$(listing "$D" | tr '\n' ' ')" = ". ./data-changes.md " ] && cmp -s "$W/dc.keep" "$D/data-changes.md" && [ -z "$(ls -d "$D".new-* 2>/dev/null)" ]; then pass "rebuild --carry: 新しい作業ディレクトリには同じ中身の控えだけ・作業用が残らない"; else fail "rebuild --carry: D=$(listing "$D" | tr '\n' ' ')"; fi
  # 退避先から控え以外を置き直す（引き継いだ控えを上書きしない）
  [ -n "$BAK" ] && (cd "$BAK" && find . -mindepth 1 -maxdepth 1 ! -name data-changes.md -exec cp -R {} "$D/" \;)
  sc scenes.py status --dir "$D"
  if [ -n "$BAK" ] && stage_line record | grep -q restore && [ "$(last_line "$W/out")" = "next: record" ]; then pass "rebuild --carry: 台本と素材を置き直すと、引き継いだ控えで record が restore・next: record"; else fail "rebuild --carry: 置き直した後 record=$(stage_line record) last=$(last_line "$W/out")"; fi
  # 戻していない行が無ければ、控えごと退避して空の作業ディレクトリにする
  for variant in restored none; do
    mk_done
    [ "$variant" = restored ] && dc_write "$D" "$DC_DONE"
    listing "$D" > "$W/before"
    sc scenes.py rebuild --dir "$D"
    BAK="$(bak_of)"
    if [ "$rc" -eq 0 ] && [ -n "$BAK" ] && listing "$BAK" | cmp -s "$W/before" - && [ "$(listing "$D")" = "." ] && [ "$(leftovers)" = "1" ]; then pass "rebuild: 控えが${variant}なら exit 0・全ファイルを退避して空の作業ディレクトリにする"; else fail "rebuild: ${variant} rc=${rc} 退避先=${BAK} D=$(listing "$D" 2>&1 | tr '\n' ' ') err=$(head -c 200 "$W/err")"; fi
  done
  # 控えの写しが失敗したら、何も動かさない（写し終えてから入れ替える順序）
  if [ "$(id -u)" = "0" ]; then
    skip "rebuild --carry: root では権限 000 でも読めるので、写しの失敗を作れない"
  else
    mk_done; dc_write "$D" "$DC_PENDING"; chmod 000 "$D/data-changes.md"
    refuse_rebuild "控えの写しが失敗する（--carry・控えの権限 000）" --carry
    chmod 644 "$D/data-changes.md"
  fi
  sc scenes.py rebuild --dir "$W/no such dir"
  assert_rc "rebuild: 作業ディレクトリが無ければ exit 1" 1 "$rc"
  # over: 出力の長さが max_seconds を超えた合成（偽の ffprobe が長い値を返す）
  mk_done
  set_out_dur 500.0
  sc compose.py --dir "$D"
  sc scenes.py status --dir "$D"
  if stage_line compose | grep -q over && ! stage_line compose | grep -q done; then pass "status(AC-18): over: true の compose は over（done にならない）"; else fail "status(AC-18): compose=$(stage_line compose)"; fi
  printf '%s' "$FAKE_DURS" > "$FAKE_DIR/durations"
  # sha の正規形: キーの並びと空白だけを変えても done のまま
  mk_done
  H reorder "$D/scenes.json"
  sc scenes.py status --dir "$D"
  [ "$(last_line "$W/out")" = "next: none" ] && pass "status: scenes.json のキーの並び・空白だけを変えても全段 done のまま（正規形の sha）" || fail "status: 正規形 last=$(last_line "$W/out") script=$(stage_line script)"

  # --- mark（mk_done の mark が meta を消費しているので、素材は begin を通してから置く）
  mk_done
  rm -f "$D/clips/manifest.json" "$D/cards/manifest.json"
  sc scenes.py mark --dir "$D" --stage record --id nosuch
  assert_rc "mark: 存在しない id は exit 1" 1 "$rc"
  sc scenes.py mark --dir "$D" --stage record --id 1
  assert_rc "mark: kind が段と合わない（card を record に）は exit 1" 1 "$rc"
  sc scenes.py mark --dir "$D" --stage cards --id 2-1
  assert_rc "mark: kind が段と合わない（record を cards に）は exit 1" 1 "$rc"
  sc scenes.py mark --dir "$D" --stage record --id 3
  assert_rc "mark: omit は exit 1" 1 "$rc"
  printf 'x' > "$D/clips/2-1.events"
  sc scenes.py begin --dir "$D" --stage record --id 2-1
  if [ "$rc" -eq 0 ] && [ ! -e "$D/clips/2-1.webm" ] && [ ! -e "$D/clips/2-1.events" ] && [ -f "$D/clips/2-1.meta" ]; then pass "begin: 古い clip と .events を消し、meta を書く"; else fail "begin: rc=${rc} $(ls "$D/clips" | tr '\n' ' ') err=$(head -c 200 "$W/err")"; fi
  sc scenes.py mark --dir "$D" --stage record --id 2-1
  assert_rc "mark: ファイルが無ければ exit 1" 1 "$rc"
  [ ! -e "$D/clips/manifest.json" ] && pass "mark: 失敗したとき manifest を作らない" || fail "mark: 失敗後に manifest がある"
  sc scenes.py mark --dir "$D" --stage nothing --id 2-1
  assert_rc "mark: 未知の段は exit 2" 2 "$rc"
  printf 'webm' > "$D/clips/2-1.webm"
  printf '2-1.webm 12.5\n' > "$FAKE_DIR/durations"
  sc scenes.py mark --dir "$D" --stage record --id 2-1
  assert_rc "mark: 録画は exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  if [ "$(H get "$D/clips/manifest.json" 'd["2-1"]["duration"]')" = "12.5" ] && [ "$(H get "$D/clips/manifest.json" 'len(d["2-1"]["content"])')" = "64" ]; then pass "mark: duration（ffprobe）と content（中身の sha256）を書く"; else fail "mark: manifest $(cat "$D/clips/manifest.json" 2>/dev/null)"; fi
  # 長さが読めない（N/A）→ exit 3 で記録しない
  sc scenes.py begin --dir "$D" --stage record --id 4; printf 'webm-4' > "$D/clips/4.webm"
  printf '4.webm N/A\n' > "$FAKE_DIR/durations"
  rm -f "$D/clips/manifest.json"
  sc scenes.py mark --dir "$D" --stage record --id 4
  if [ "$rc" -eq 3 ] && [ ! -e "$D/clips/manifest.json" ]; then pass "mark: ffprobe が N/A を返したら exit 3 で記録しない（seconds へ落とさない）"; else fail "mark: N/A rc=${rc} $(cat "$D/clips/manifest.json" 2>/dev/null)"; fi
  : > "$FAKE_DIR/durations"
  [ -f "$D/cards/1.png" ] || fail "begin(cards): 前提の古い png が無い（mk_done_base が置く）"
  sc scenes.py begin --dir "$D" --stage cards --id 1
  if [ "$rc" -eq 0 ] && [ ! -e "$D/cards/1.png" ] && [ -f "$D/cards/1.meta" ]; then pass "begin(cards): 古い png を消し、meta を書く"; else fail "begin(cards): rc=${rc} $(ls "$D/cards" | tr '\n' ' ') err=$(head -c 200 "$W/err")"; fi
  H png "$D/cards/1.png" 1920 1080 png-1
  sc scenes.py mark --dir "$D" --stage cards --id 1
  assert_rc "mark: カードは exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  [ "$(H get "$D/cards/manifest.json" '"duration" in d["1"]')" = "False" ] && pass "mark: カードは duration を持たない" || fail "mark: カードの manifest $(cat "$D/cards/manifest.json")"
  printf '%s' "$FAKE_DURS" > "$FAKE_DIR/durations"

  # --- 素材の出どころ（regression: 古い設定・古い html で作った素材が、新しい設定の sha で done になった）
  man_of() { [ "$1" = record ] && echo "$D/clips/manifest.json" || echo "$D/cards/manifest.json"; }
  mark_refuse() { # 名前 段 id 理由の語  → exit 1・理由の語・manifest が変わらない
    local m; m="$(man_of "$2")"; cp "$m" "$W/man.before" 2>/dev/null || : > "$W/man.before"
    sc scenes.py mark --dir "$D" --stage "$2" --id "$3"
    { cat "$m" 2>/dev/null || true; } > "$W/man.after"
    if [ "$rc" -eq 1 ] && grep -qF -- "$4" "$W/err" && cmp -s "$W/man.before" "$W/man.after"; then pass "mark(出どころ): $1 → exit 1「$4」・manifest は変わらない"; else fail "mark(出どころ): $1 → rc=${rc} err=$(head -c 200 "$W/err")（期待「$4」）"; fi
  }
  begin_refuse() { # 名前 段 id 理由の語 残るはずの素材
    sc scenes.py begin --dir "$D" --stage "$2" --id "$3"
    if [ "$rc" -eq 1 ] && grep -qF -- "$4" "$W/err" && [ -f "$5" ]; then pass "begin: $1 → exit 1「$4」・古い素材を消さない"; else fail "begin: $1 → rc=${rc} err=$(head -c 200 "$W/err") 素材=$([ -f "$5" ] && echo 有 || echo 無)"; fi
  }
  printf '{"privacy": {"blur_patterns": ["SECRET-[0-9]+"]}}' > "$W/p-blur.json"
  printf '{"privacy": {"blur_patterns": ["OTHER-[0-9]+"]}}' > "$W/p-blur2.json"
  printf '{"brand": {"colors": {"accent": "#abcdef"}}}' > "$W/p-accent.json"
  # 設定を変えると、overlay.js を作り直していなくても record は stale（期待される overlay で判定する）
  mk_done
  sc scenes.py status --dir "$D" --profile "$W/p-blur.json"
  stage_line record | grep -q stale && pass "status: ぼかしの式を足すと、overlay.js を作り直す前でも record が stale" || fail "status: blur record=$(stage_line record)"
  printf 'x' > "$D/clips/2-1.events"
  begin_refuse "overlay.js が今の設定と違う" record 2-1 "overlay.js が今の設定と違う" "$D/clips/2-1.webm"
  [ -f "$D/clips/2-1.events" ] && pass "begin: 拒否したら .events も消さない" || fail "begin: 拒否で .events が消えた"
  rm -f "$D/clips/session.json"
  sc scenes.py session --dir "$D"
  if [ "$rc" -eq 1 ] && grep -qF "overlay.js が今の設定と違う" "$W/err" && [ ! -e "$D/clips/session.json" ]; then pass "session: overlay.js が今の設定と違えば exit 1・印を書かない"; else fail "session: rc=${rc} err=$(head -c 200 "$W/err")"; fi
  sc render.py overlay --dir "$D"
  begin_refuse "撮影用の session の印が無い" record 2-1 "開き直す" "$D/clips/2-1.webm"
  sc scenes.py session --dir "$D"
  if [ "$rc" -eq 0 ] && [ -f "$D/clips/session.json" ] && [ "$(grep -c . "$W/out")" = "1" ] && [ "$(H get "$W/out" 'd')" = "$D/overlay.js" ]; then pass "session: 一致すれば印を書き、overlay.js の絶対パスの JSON 文字列を 1 行で出す"; else fail "session: rc=${rc} out=$(head -c 200 "$W/out") err=$(head -c 200 "$W/err")"; fi
  sc scenes.py begin --dir "$D" --stage record --id 2-1
  assert_rc "begin: 印が今の overlay と同じなら通る" 0 "$rc" "$(head -n 1 "$W/err")"
  printf 'webm-new' > "$D/clips/2-1.webm"
  # begin の後に設定を変えて overlay と session を流し直した → 素材を作った後に入力が変わった
  sc scenes.py status --dir "$D" --profile "$W/p-blur2.json"; sc render.py overlay --dir "$D"; sc scenes.py session --dir "$D"
  mark_refuse "begin の後に設定（ぼかしの式）を変えた" record 2-1 "入力が変わった"
  # session の後に設定を変えて overlay を作り直した（ブラウザは古い overlay のまま）
  sc scenes.py status --dir "$D" --profile "$W/p-blur.json"; sc render.py overlay --dir "$D"
  begin_refuse "session の後に設定を変えて overlay を作り直した" record 2-1 "開き直す" "$D/clips/2-1.webm"
  mk_done
  sc scenes.py status --dir "$D" --profile "$W/p-accent.json"
  stage_line record | grep -q stale && pass "status: 強調の色（accent）を変えると record も stale" || fail "status: accent record=$(stage_line record)"
  # begin の後に overlay.js だけを書き換えた（設定は同じ）
  mk_done
  sc scenes.py begin --dir "$D" --stage record --id 2-1; printf 'webm-new' > "$D/clips/2-1.webm"
  printf '\n// x\n' >> "$D/overlay.js"
  mark_refuse "begin の後に overlay.js を書き換えた" record 2-1 "overlay.js が今の設定と違う"
  sc render.py overlay --dir "$D"
  # meta は 1 回の mark で消費される（begin を通さない差し替えを通さない）
  sc scenes.py mark --dir "$D" --stage record --id 2-1
  if [ "$rc" -eq 0 ] && [ ! -e "$D/clips/2-1.meta" ]; then pass "mark: 成功すると meta を消費する"; else fail "mark: 消費 rc=${rc} err=$(head -c 200 "$W/err")"; fi
  printf 'webm-swapped' > "$D/clips/2-1.webm"
  mark_refuse "begin を通さずに素材だけを差し替えた" record 2-1 "begin を通していない"
  sc scenes.py begin --dir "$D" --stage record --id 1
  assert_rc "begin: kind が段と合わない（card を record に）は exit 1" 1 "$rc"
  # カード: 台本を変えて render.py card を流していない → begin が止まる。begin の後に台本を変えた → mark が止まる
  mk_done
  H mut "$D/scenes.json" 'd["scenes"][0]["card"]["lines"] = ["変えた本文"]'
  sc scenes.py table --dir "$D"; sc scenes.py approve --dir "$D"
  begin_refuse "台本を変えて cards の html を作り直していない" cards 1 "cards/1.html" "$D/cards/1.png"
  sc render.py card --dir "$D"
  sc scenes.py begin --dir "$D" --stage cards --id 1; H png "$D/cards/1.png" 1920 1080 png-1b
  H mut "$D/scenes.json" 'd["scenes"][0]["card"]["lines"] = ["もう一度変えた本文"]'
  sc scenes.py table --dir "$D"; sc scenes.py approve --dir "$D"; sc render.py card --dir "$D"
  mark_refuse "begin の後に台本を変えた（カード）" cards 1 "入力が変わった"
  mk_done
  sc scenes.py begin --dir "$D" --stage cards --id 1; H png "$D/cards/1.png" 1920 1080 png-1c
  printf '<!-- x -->' >> "$D/cards/1.html"
  mark_refuse "begin の後に cards の html を書き換えた" cards 1 "html"
  sc render.py card --dir "$D"
  # 素材の中身の検査（begin の後に置く。失敗しても meta は残り、素材を直せば begin をやり直さずに通る）
  : > "$D/cards/1.png"
  mark_refuse "0 バイトの png" cards 1 "0 バイト"
  # 署名だけが違う（IHDR は正しい 1920x1080）。短いファイルだと長さの不足で別に止まるので、長さはそろえる
  H png "$D/cards/1.png" 1920 1080 badsig
  "$HPY" -c 'import sys; p = sys.argv[1]; b = bytearray(open(p, "rb").read()); b[1:4] = b"JPG"; open(p, "wb").write(bytes(b))' "$D/cards/1.png"
  mark_refuse "署名が PNG でない" cards 1 "PNG"
  H png "$D/cards/1.png" 800 600 small
  mark_refuse "大きさが 1920x1080 でない png" cards 1 "800x600"
  [ -f "$D/cards/1.meta" ] && pass "mark: 失敗しても meta は残る" || fail "mark: 失敗で meta が消えた"
  H png "$D/cards/1.png" 1920 1080 png-1d
  sc scenes.py mark --dir "$D" --stage cards --id 1
  assert_rc "mark: 素材を直せば begin をやり直さずに通る" 0 "$rc" "$(head -n 1 "$W/err")"
  sc scenes.py begin --dir "$D" --stage record --id 4; : > "$D/clips/4.webm"
  mark_refuse "0 バイトの webm" record 4 "0 バイト"
}

# ================================================================ render.py
suite_render() {
  # 悪意のある文字列を入れた台本・声の記録（クレジットはエスケープされ、最後のカードにだけ載る）
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"; cp "$FIX_VOICE" "$D/voice.json"
  H mut "$D/scenes.json" 'd["scenes"][0]["card"] = {"kicker": "<b>k</b>", "lines": ["<script>alert(1)</script>", "a & b \"q\"", "**強調**"], "sub": "<i>s</i>"}'
  H mut "$D/voice.json" 'd["credit"] = "VC <b>x</b> & q"; d["terms"]["credit_required"] = True'
  sc render.py card --dir "$D" --profile "$PROFILE_B"
  assert_rc "card: exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  H1="$D/cards/1.html"; H5="$D/cards/5.html"
  [ -f "$H1" ] && [ -f "$H5" ] && pass "card: kind が card のシーンだけ html を作る（1・5）" || fail "card: html が無い $(ls "$D/cards" 2>&1 | tr '\n' ' ')"
  [ ! -e "$D/cards/2-1.html" ] && [ ! -e "$D/cards/3.html" ] && pass "card: record・omit の html は作らない" || fail "card: 余計な html"
  assert_has "card: lines の <script> はタグにならない（&lt;script）" "$H1" "&lt;script&gt;alert(1)&lt;/script&gt;"
  assert_not_has "card: 出力に <script 要素が無い" "$H1" "<script"
  assert_has "card: & と \" もエスケープされる" "$H1" "a &amp; b &quot;q&quot;"
  assert_has "card: **強調** だけが <b> になる" "$H1" "<b>強調</b>"
  assert_has "card: kicker の <b> はタグにならない" "$H1" "&lt;b&gt;k&lt;/b&gt;"
  assert_has "card: sub の <i> はタグにならない" "$H1" "&lt;i&gt;s&lt;/i&gt;"
  assert_has "card: クレジットは最後のカードにだけ載る（エスケープつき）" "$H5" "VC &lt;b&gt;x&lt;/b&gt; &amp; q"
  assert_not_has "card: 最初のカードにクレジットは載らない" "$H1" "VC "
  assert_has "card: 設定の色が CSS 変数に入る" "$H1" "--accent:#112233"
  assert_has "card: 設定のロゴの文字が入る" "$H1" "LOGO-B"
  [ ! -e "$D/cards/manifest.json" ] && pass "card: cards/manifest.json は書かない（確認の後に mark で記録する）" || fail "card: manifest を書いた"
  # 設定なしは既定の色・ロゴとクレジットの要素なし
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  sc render.py card --dir "$D"
  assert_has "card: 設定なしは既定の色" "$D/cards/1.html" "--accent:#5fd3e6"
  assert_not_has "card: logo_text が空ならロゴの要素を出さない" "$D/cards/1.html" 'class="logo"'
  # 今の静止カード（steps も nodes も無い）の html は、描画エンジンも印も持たない（html の sha が変わらず cards が stale にならない）
  assert_not_has "card(静止): data-rv を持たない" "$D/cards/1.html" "data-rv"
  assert_not_has "card(静止): 雛形の印 <!--ENGINE--> が残らない" "$D/cards/1.html" "<!--ENGINE-->"

  # --- 動くカード・静止の図の html: 他人の文字列が script を抜けない・本文に data-rv が付く
  new_dir; cp "$FIX_MOTION" "$D/scenes.json"
  "$HPY" - "$D/scenes.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
c = d["scenes"][1]["card"]
evil = "</script><b>&" + chr(0x2028) + "x" + chr(0x2029)
c["nodes"][0]["label"] = evil
c["steps"][-1]["set"] = evil + "set"
c["steps"][7]["label"] = evil + "flow"
c["sub"] = "補足"
d["scenes"].append(dict(d["scenes"][1], id="4", card={k: v for k, v in c.items() if k != "steps"}))
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False)
PY
  sc render.py card --dir "$D"
  assert_rc "card(動く): exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  for id in 3 4; do
    kind="動く"; [ "$id" = 4 ] && kind="静止の図"
    "$HPY" - "$D/cards/$id.html" "$D/scenes.json" "$id" > "$W/emb.out" 2>&1 <<'PY'
import json, re, sys
html = open(sys.argv[1], encoding="utf-8").read()
card = next(s for s in json.load(open(sys.argv[2], encoding="utf-8"))["scenes"] if s["id"] == sys.argv[3])["card"]
bad = []
if html.count("</script") != 2:
    bad.append("</script の数が %d（期待 2: 設定とエンジン）" % html.count("</script"))
m = re.search(r"<script>window\.__rvCard = (.*?);</script>", html, re.S)
if not m:
    bad.append("設定の script が無い")
else:
    raw = m.group(1)
    for ch in "<>&" + chr(0x2028) + chr(0x2029):
        if ch in raw:
            bad.append("設定の JSON に生の %r がある" % ch)
    if "\\u003c" not in raw or "\\u0026" not in raw or "\\u003e" not in raw:
        bad.append("設定の JSON に < > & のエスケープ列が無い")
    cfg = json.loads(raw)
    for k in ("grid", "nodes", "edges"):
        if cfg.get(k) != card.get(k):
            bad.append("設定の %s が台本と違う" % k)
    if cfg.get("steps", []) != card.get("steps", []):
        bad.append("設定の steps が台本と違う")
    if cfg.get("id") != sys.argv[3]:
        bad.append("設定の id")
for rv in ('data-rv="kicker"', 'data-rv="lines"', 'data-rv="lines.1"', 'data-rv="sub"'):
    if rv not in html:
        bad.append("%s が無い" % rv)
if "<!--ENGINE-->" in html:
    bad.append("雛形の印が残っている")
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
    if [ "$?" -eq 0 ]; then pass "card($kind): </script は設定とエンジンの 2 つだけ・設定の JSON は < > & と行区切りをエスケープして台本の値に戻る・本文に data-rv"; else fail "card($kind): $(tr '\n' ' ' < "$W/emb.out" | cut -c1-300)"; fi
  done
  if command -v node >/dev/null 2>&1 && node --version >/dev/null 2>&1; then
    "$HPY" -c 'import re,sys; h=open(sys.argv[1],encoding="utf-8").read(); open(sys.argv[2],"w",encoding="utf-8").write("\n".join(re.findall(r"<script>(.*?)</script>", h, re.S)))' "$D/cards/3.html" "$W/emb.js"
    if node --check "$W/emb.js" 2>"$W/node.err"; then pass "card(動く): 埋めた script（設定とエンジン）が node --check を通る"; else fail "card(動く): node --check $(head -n 3 "$W/node.err" | tr '\n' ' ')"; fi
  else
    skip "card(動く): node が無いので埋めた script の構文を確かめていない"
  fi
  assert_not_has "card: クレジットが空ならクレジットの要素を出さない" "$D/cards/5.html" 'class="credit"'
  # 設定の logo_text もエスケープされる
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  printf '{"brand": {"logo_text": "<i>L</i>"}}' > "$W/p.json"
  sc render.py card --dir "$D" --profile "$W/p.json"
  assert_has "card: logo_text もエスケープされる" "$D/cards/1.html" "&lt;i&gt;L&lt;/i&gt;"
  # 既定の font_family と同じ値は設定として通る
  cat > "$W/p.json" <<'JSON'
{"brand": {"font_family": "\"Hiragino Sans\",\"Noto Sans JP\",sans-serif"}}
JSON
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  sc scenes.py validate --dir "$D" --profile "$W/p.json"
  assert_rc "profile: 既定と同じ font_family は通る（日本語・引用符・カンマ）" 0 "$rc" "$(head -n 1 "$W/err")"
  # credit_required: true でカードが 1 枚も無い → exit 1
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"; cp "$FIX_VOICE" "$D/voice.json"
  H mut "$D/scenes.json" 'd["scenes"] = [s for s in d["scenes"] if s["kind"] != "card"]'
  H mut "$D/voice.json" 'd["credit"] = "VC"; d["terms"]["credit_required"] = True'
  sc render.py card --dir "$D"
  if [ "$rc" -eq 1 ] && [ "$(grep -c . "$W/err")" -eq 1 ] && grep -q 'クレジット' "$W/err"; then pass "card: クレジットが要るのにカードが無ければ exit 1"; else fail "card: カード無し rc=${rc} $(head -c 200 "$W/err")"; fi
  # 設定の写し（AC-16）: 環境変数 A・最初に --profile B → 以後の card は B の値
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  ENVP=(RELEASE_VIDEO_PROFILE="$PROFILE_A")
  sc scenes.py validate --dir "$D" --profile "$PROFILE_B"
  sc render.py card --dir "$D"
  ENVP=()
  assert_rc "写し(card): --profile 無しでも写し（B）で card が通る" 0 "$rc" "$(head -n 1 "$W/err")"
  assert_has "写し(card): B の brand（ロゴ・色）が使われる" "$D/cards/1.html" "LOGO-B"

  # --- shoot: run-code に渡す JS を書く。JS の中の値は「const 名前 = <JSON>;」の行から json.loads で読み戻して確かめる
  new_dir; cp "$FIX_MOTION" "$D/scenes.json"
  H mut "$D/scenes.json" 'd["scenes"].append(dict(d["scenes"][1], id="4", card={k: v for k, v in d["scenes"][1]["card"].items() if k != "steps"}))'
  sc render.py card --dir "$D"
  cat > "$W/js.py" <<'PY'
import hashlib, json, re, sys
# js.py <js> <html> <port> <id> <期待する出力のパス（frames は末尾 /）> <種類 motion|diagram|static>
js, html, port, sid, want_out, kind = sys.argv[1:7]
src = open(js, encoding="utf-8").read()
vals = dict((m.group(1), json.loads(m.group(2))) for m in re.finditer(r"^  const (url|sha|out|times) = (.*);$", src, re.M))
bad = []
if vals.get("url") != "http://127.0.0.1:%s/%s.html" % (port, sid):
    bad.append("url=%r" % vals.get("url"))
if vals.get("sha") != hashlib.sha256(open(html, "rb").read()).hexdigest():
    bad.append("sha が cards/%s.html の sha-256 と違う" % sid)
if vals.get("out") != want_out:
    bad.append("out=%r（期待 %r）" % (vals.get("out"), want_out))
if kind == "motion":
    t = vals.get("times") or []
    if len(t) != 187 or t[0] != 0 or t[-1] != 5.6 + 0.6 or t[1] != 1 / 30:
        bad.append("times の数 %d・先頭 %r・最後 %r" % (len(t), t[:1], t[-1:]))
    for w in ('type: "jpeg"', "quality: 90", 'padStart(5, "0")', '".jpg"'):
        if w not in src:
            bad.append("%s が無い" % w)
else:
    if "times" in vals or 'type: "png"' not in src:
        bad.append("png 1 枚の形でない")
want_render = {"motion": "RV.render(t)", "diagram": "RV.render(0)", "static": None}[kind]
if (want_render and want_render not in src) or (not want_render and "RV.render" in src):
    bad.append("描画エンジンの呼び方が種類（%s）と合わない" % kind)
if "crypto.subtle.digest" not in src or "throw new Error" not in src:
    bad.append("開いたページの sha の照合が無い")
print("; ".join(bad))
sys.exit(1 if bad else 0)
PY
  PORTN=18765
  for c in "3 motion" "4 diagram" "1 static"; do
    set -- $c
    sc render.py shoot --dir "$D" --id "$1" --port "$PORTN"
    js="$(cat "$W/out")"
    if [ "$1" = 3 ]; then want="$D/cards/3.frames/"; else want="$D/cards/$1.png"; fi
    if [ "$rc" -eq 0 ] && [ "$(grep -c . "$W/out")" = 1 ] && [ "$js" = "$D/cards/$1.shoot.js" ] && [ -f "$js" ] \
       && "$HPY" "$W/js.py" "$js" "$D/cards/$1.html" "$PORTN" "$1" "$want" "$2" > "$W/js.out" 2>&1; then
      pass "shoot($2): stdout は JS の絶対パス 1 行・URL・html の sha・出力のパス（' と空白を含む）が JSON で戻る・撮り方が種類どおり"
    else
      fail "shoot($2): rc=${rc} out=$(head -c 200 "$W/out") $(head -c 300 "$W/js.out" 2>/dev/null) err=$(head -c 200 "$W/err")"
    fi
  done
  [ -d "$D/cards/3.frames" ] && [ -z "$(ls -A "$D/cards/3.frames")" ] && pass "shoot(motion): コマのディレクトリを空で用意する" || fail "shoot(motion): frames $(ls -A "$D/cards/3.frames" 2>&1 | head -3)"
  # 前の失敗で残ったコマは shoot がやり直しの前に消す（encode の枚数の照合が古いコマで狂わない）
  printf 'old' > "$D/cards/3.frames/00999.jpg"
  sc render.py shoot --dir "$D" --id 3 --port "$PORTN"
  [ "$rc" -eq 0 ] && [ ! -e "$D/cards/3.frames/00999.jpg" ] && pass "shoot(motion): 残っていた古いコマを消す" || fail "shoot(motion): 古いコマ rc=${rc}"
  for p in abc 0 65536 -1; do
    sc render.py shoot --dir "$D" --id 3 --port "$p"
    assert_rc "shoot: --port ${p}（1〜65535 の整数でない）は exit 2" 2 "$rc"
  done
  sc render.py shoot --dir "$D" --id nosuch --port "$PORTN"
  if [ "$rc" -eq 1 ] && grep -q nosuch "$W/err"; then pass "shoot: 無い id は exit 1"; else fail "shoot: 無い id rc=${rc}"; fi
  sc render.py shoot --dir "$D" --id 2-1 --port "$PORTN"
  if [ "$rc" -eq 1 ] && grep -qF "'2-1' の kind が record で、カードでない" "$W/err"; then pass "shoot: kind が card でない id は exit 1（カードでない）"; else fail "shoot: record の id rc=${rc}"; fi
  printf ' ' >> "$D/cards/3.html"
  rm -f "$D/cards/3.shoot.js"
  sc render.py shoot --dir "$D" --id 3 --port "$PORTN"
  if [ "$rc" -eq 1 ] && grep -q 'render.py card' "$W/err" && [ ! -e "$D/cards/3.shoot.js" ]; then pass "shoot: cards/<id>.html が今の台本と違えば exit 1・JS を書かない"; else fail "shoot: html 違い rc=${rc} $(head -c 200 "$W/err")"; fi

  # --- overlay
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  sc render.py overlay --dir "$D" --profile "$PROFILE_B"
  assert_rc "overlay: exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  OV="$D/overlay.js"
  head -n 1 "$OV" | grep -q '^window.__ovConfig = ' && pass "overlay: 先頭に window.__ovConfig = がある" || fail "overlay: 先頭 $(head -c 80 "$OV")"
  H cfg "$OV" > "$W/cfg.json" 2>"$W/cfg.err" || fail "overlay: 設定の JSON が読めない $(cat "$W/cfg.err")"
  [ "$(H get "$W/cfg.json" 'd["accent"]')" = "#112233" ] && pass "overlay: 設定の accent が入る" || fail "overlay: accent"
  [ "$(H get "$W/cfg.json" 'len(d["blur_patterns"])')" = "1" ] && pass "overlay: 既定のぼかし（1 件）が入る" || fail "overlay: 既定 $(cat "$W/cfg.json")"
  if grep -q '@' "$W/cfg.json"; then pass "overlay: 既定の式にメールアドレスの形（@）がある"; else fail "overlay: 既定の式に @ が無い"; fi
  # 利用者の式は既定に足される。U+2028・U+2029 を含む式でも出力は ASCII だけ
  "$HPY" - "$W/p2.json" <<'PY'
import json, sys
pats = ["tel-[0-9]+", "x" + chr(0x2028) + "y" + chr(0x2029) + "z"]
json.dump({"privacy": {"blur_patterns": pats}}, open(sys.argv[1], "w"))
PY
  sc render.py overlay --dir "$D" --profile "$W/p2.json"
  assert_rc "overlay: U+2028・U+2029 を含む式でも exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  H cfg "$OV" > "$W/cfg.json"
  [ "$(H get "$W/cfg.json" 'len(d["blur_patterns"])')" = "3" ] && pass "overlay: blur_patterns は既定に足される（置き換わらない）" || fail "overlay: 足し合わせ $(cat "$W/cfg.json")"
  [ "$(H get "$W/cfg.json" 'd["blur_patterns"][1]')" = "tel-[0-9]+" ] && pass "overlay: 足した式が入る" || fail "overlay: 足した式"
  if head -n 1 "$OV" | LC_ALL=C grep -q '[^ -~]'; then fail "overlay: ASCII 以外の文字が出力にある（ensure_ascii でない）"; else pass "overlay: 出力は ASCII だけ（行区切り文字が生で入らない）"; fi
  if command -v node >/dev/null 2>&1 && node --version >/dev/null 2>&1; then
    cp "$OV" "$W/ov-check.js"
    if node --check "$W/ov-check.js" 2>"$W/node.err"; then pass "overlay: node --check が通る"; else fail "overlay: node --check $(head -n 3 "$W/node.err" | tr '\n' ' ')"; fi
  else
    skip "overlay: node が無いので構文を確かめていない"
  fi
  # blur_defaults: false → 既定が消えて設定の式だけ
  "$HPY" - "$W/p3.json" <<'PY'
import json, sys
json.dump({"privacy": {"blur_defaults": False, "blur_patterns": ["only-this"]}}, open(sys.argv[1], "w"))
PY
  sc render.py overlay --dir "$D" --profile "$W/p3.json"
  H cfg "$OV" > "$W/cfg.json"
  [ "$(H get "$W/cfg.json" 'd["blur_patterns"]')" = "['only-this']" ] && pass "overlay: blur_defaults: false で既定が消え、設定の式だけになる" || fail "overlay: defaults false $(cat "$W/cfg.json")"
  # 不正な式 → exit 1 で overlay.js を書かない（既存の overlay.js も変えない）
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"; OV="$D/overlay.js"
  printf 'keep' > "$OV"
  printf '{"privacy": {"blur_patterns": ["("]}}' > "$W/p4.json"
  sc render.py overlay --dir "$D" --profile "$W/p4.json"
  if [ "$rc" -eq 1 ] && [ "$(cat "$OV")" = "keep" ] && grep -qF '(' "$W/err" && [ "$(grep -c . "$W/err")" -eq 1 ]; then pass "overlay: python で通らない式は exit 1・overlay.js を書かない"; else fail "overlay: 不正な式 rc=${rc} $(head -c 200 "$W/err")"; fi
  # python では通るが JS では通らない式（node がある場合）
  if command -v node >/dev/null 2>&1 && node --version >/dev/null 2>&1; then
    printf '{"privacy": {"blur_patterns": ["(?i)abc"]}}' > "$W/p5.json"
    printf 'keep' > "$OV"
    sc render.py overlay --dir "$D" --profile "$W/p5.json"
    if [ "$rc" -eq 1 ] && [ "$(cat "$OV")" = "keep" ]; then pass "overlay: JS で通らない式も exit 1・overlay.js を書かない"; else fail "overlay: JS の不正な式 rc=${rc}"; fi
  else
    skip "overlay: node が無いので JS だけで通らない式の拒否を確かめていない"
  fi
  # テンプレートの JS が不正な式を飛ばさず log に積む
  grep -q "badpattern" "$REF/overlay-template.js" && pass "overlay-template: 通らない式を badpattern として log に積む" || fail "overlay-template: badpattern が無い"
  grep -q "notfound" "$REF/overlay-template.js" && pass "overlay-template: recording.md が読む log のキー notfound を保つ" || fail "overlay-template: notfound"

  # --- jstr（regression: rec.sh がテロップ・セレクタを単一引用符の JS 文字列に直接埋め、' や改行で壊れ、任意の JS が走りえた）
  # 1 つの表を json.loads の往復と node の評価の両方に使う
  "$HPY" - "$W/jstr-cases.bin" <<'PY'
import sys
vals = ["it's", "back\\slash", 'dq"q', "line1\nline2", "$(echo x)", "`echo y`",
        "a" + chr(0x2028) + "b" + chr(0x2029) + "c", "</script><b>x</b>"]
open(sys.argv[1], "wb").write(b"\0".join(v.encode("utf-8") for v in vals) + b"\0")
PY
  JVALS=()
  while IFS= read -r -d '' v; do JVALS+=("$v"); done < "$W/jstr-cases.bin"
  HAVE_NODE=0; command -v node >/dev/null 2>&1 && node -e '' >/dev/null 2>&1 && HAVE_NODE=1
  for v in "${JVALS[@]}"; do
    printf '%s' "$v" > "$W/jstr-in"
    sc render.py jstr "$v"
    if [ "$rc" -eq 0 ] && [ "$(wc -l < "$W/out" | tr -d ' ')" = "1" ] && "$HPY" - "$W/jstr-in" "$W/out" <<'PY'
import json, sys
want = open(sys.argv[1], encoding="utf-8").read()
raw = open(sys.argv[2], encoding="utf-8").read()
line = raw.rstrip("\n")
ok = json.loads(line) == want and "\n" not in line and chr(0x2028) not in raw and chr(0x2029) not in raw
sys.exit(0 if ok else 1)
PY
    then pass "jstr: $(printf '%s' "$v" | tr '\n' ' ' | cut -c1-20) → 1 行の JSON 文字列で、json.loads で元の値に戻る"; else fail "jstr: 値 $(printf '%q' "$v") → rc=${rc} out=$(head -c 200 "$W/out")"; fi
    if [ "$HAVE_NODE" = 1 ]; then
      node -e 'const window = {__ov: {telop: (v) => { process.stdout.write(JSON.stringify(v)); }}}; eval("window.__ov.telop(" + process.argv[1] + ")");' "$(cat "$W/out")" > "$W/node-out" 2>&1
      if "$HPY" -c 'import json, sys; sys.exit(0 if json.loads(open(sys.argv[2], encoding="utf-8").read()) == open(sys.argv[1], encoding="utf-8").read() else 1)' "$W/jstr-in" "$W/node-out" 2>/dev/null; then pass "jstr(node): window.__ov.telop(<出力>) に元の値が渡る"; else fail "jstr(node): 値 $(printf '%q' "$v") → $(head -c 200 "$W/node-out")"; fi
    fi
  done
  [ "$HAVE_NODE" = 1 ] || skip "jstr(node): node が無いので JS での評価を確かめていない"
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  sc render.py jstr --dir "$D" --telop 2-1
  if [ "$rc" -eq 0 ] && [ "$(H get "$W/out" 'd')" = "操作 | 説明" ]; then pass "jstr --telop: scenes.json の telop を JSON 文字列で出す"; else fail "jstr --telop: rc=${rc} out=$(head -c 200 "$W/out") err=$(head -c 200 "$W/err")"; fi
  sc render.py jstr --dir "$D" --telop nosuch
  # traceback でも exit 1 になるので、1 行の誤りで id を名指しすることまで見る
  if [ "$rc" -eq 1 ] && [ "$(grep -c . "$W/err")" = "1" ] && grep -q "nosuch" "$W/err" && [ ! -s "$W/out" ]; then pass "jstr --telop: 無い id は exit 1（1 行の誤りで id を名指しし、何も出さない）"; else fail "jstr --telop: 無い id rc=${rc} err=$(head -c 200 "$W/err")"; fi
  # 骨格は jstr -- <値> の形で呼ぶ（- で始まるセレクタをオプションと読まない）
  sc render.py jstr -- "-x .a"
  if [ "$rc" -eq 0 ] && [ "$(H get "$W/out" 'd')" = "-x .a" ]; then pass "jstr: -- の後の - で始まる値も値として読む"; else fail "jstr --: rc=${rc} out=$(head -c 200 "$W/out") err=$(head -c 200 "$W/err")"; fi
  sc render.py jstr --dir "$D" --telop 2-1 "値"
  assert_rc "jstr: 値と --telop の両方は exit 2" 2 "$rc"
  sc render.py jstr
  assert_rc "jstr: 値も --telop も無ければ exit 2" 2 "$rc"

  # --- recording.md の骨格の関数（ck・ev・jstr）を、文書から取り出して zsh と偽の playwright-cli で回す
  if ! command -v zsh >/dev/null 2>&1; then
    skip "骨格の関数: zsh が無いので確かめていない"
  else
    "$HPY" - "$REF/recording.md" "$W/defs.zsh" <<'PY'
import re, sys
want = ("ck() {", "ev() {", "jstr() {")
lines = [l.strip() for l in open(sys.argv[1], encoding="utf-8")]
got = [l for l in lines if l.startswith(want)]
open(sys.argv[2], "w", encoding="utf-8").write("\n".join(got) + "\n")
sys.exit(0 if len(got) == 3 else 1)
PY
    if [ "$?" -ne 0 ]; then
      fail "骨格の関数: recording.md に ck()・ev()・jstr() の 1 行の定義が揃っていない（$(tr '\n' ' ' < "$W/defs.zsh")）"
    else
      PCB="$W/pc-bin"; mkdir -p "$PCB"
      cat > "$PCB/playwright-cli" <<'SH'
#!/usr/bin/env bash
# 実物（0.1.17）の形: JS の例外は rc 0 で「### Error」の見出し、session の誤りなどは rc 1
[ -n "${FAKE_PC_ARGS:-}" ] && printf '%s\n' "$@" > "$FAKE_PC_ARGS"
case "${FAKE_PC:-ok}" in
  errline) echo "### Error"; echo "TypeError: window.x is not a function" ;;
  rc1) echo "The browser 's' is not open, please run open first"; exit 1 ;;
  *) echo "### Page"; echo "- Console: 1 errors, 0 warnings"; echo "### Result"; echo "Error page text" ;;
esac
SH
      chmod +x "$PCB/playwright-cli"
      zrun() { # FAKE_PC の値 → $W/z.out・rc
        env FAKE_PC="$1" PATH="$PCB:$PATH" zsh -f -c "S=$(printf '%q' "$S"); SESSION=s; source $(printf '%q' "$W/defs.zsh"); ck goto x; print -r -- AFTER" > "$W/z.out" 2>&1
        rc=$?
      }
      zrun errline
      if [ "$rc" -eq 1 ] && ! grep -q AFTER "$W/z.out"; then pass "骨格の関数: playwright-cli の出力に「### Error」の見出しがあれば止まる（JS の例外は rc 0）"; else fail "骨格の関数: ### Error rc=${rc} $(tr '\n' ' ' < "$W/z.out")"; fi
      zrun rc1
      if [ "$rc" -eq 1 ] && ! grep -q AFTER "$W/z.out"; then pass "骨格の関数: playwright-cli が exit 1 なら止まる"; else fail "骨格の関数: exit 1 rc=${rc} $(tr '\n' ' ' < "$W/z.out")"; fi
      zrun ok
      if [ "$rc" -eq 0 ] && grep -q AFTER "$W/z.out"; then pass "骨格の関数: 見出しでない Error（結果やページの文字）では止まらない"; else fail "骨格の関数: 正常 rc=${rc} $(tr '\n' ' ' < "$W/z.out")"; fi
      # ev は ck を通る（eval の失敗でも止まる）
      env FAKE_PC=errline FAKE_PC_ARGS="$W/pc-args" PATH="$PCB:$PATH" zsh -f -c "S=$(printf '%q' "$S"); SESSION=s; source $(printf '%q' "$W/defs.zsh"); ev 'window.x()'; print -r -- AFTER" > "$W/z.out" 2>&1; rc=$?
      if [ "$rc" -eq 1 ] && ! grep -q AFTER "$W/z.out" && [ "$(tr '\n' '|' < "$W/pc-args")" = "-s=s|eval|window.x()|" ]; then pass "骨格の関数: ev は ck を通って eval と式を渡し、eval の例外で止まる"; else fail "骨格の関数: ev rc=${rc} args=$(tr '\n' '|' < "$W/pc-args" 2>/dev/null) $(tr '\n' ' ' < "$W/z.out")"; fi
    fi
  fi
}

# ================================================================ 手順の文書（python に依存しないので 1 回だけ回す）
suite_docs() {
  LABEL="[docs] "
  local RECMD="$REF/recording.md"
  # 値を JS の文字列に直接埋めない（regression: テロップ・セレクタを '<…>' に、パスを \"…\" に埋めていた）
  "$HPY" - "$RECMD" > "$W/docs.out" 2>&1 <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
lines = text.split("\n")
bad = []
calls = ('$(jstr', '$(python3 "$S/scenes.py" session')
for no, l in enumerate(lines, 1):
    if "('<" in l:
        bad.append("%d: 単一引用符の JS 文字列への埋め込み" % no)
    if '\\"$DIR/overlay.js\\"' in l:
        bad.append("%d: 二重引用符のパスの直接の埋め込み" % no)
    n = sum(l.count(c) for c in calls)
    if n:
        assigned = sum(l.count('="' + c) for c in calls)
        if assigned != n or l.count(')" || exit 1') < n:
            bad.append("%d: JSON の生成が変数への代入と || exit 1 になっていない" % no)
# コードブロック（```bash / ```zsh）の中で、ブラウザを操作する呼び出しは ck か ev を通す
blocks = re.findall(r"```(?:bash|zsh)\n(.*?)```", text, re.S)
for b in blocks:
    for l in b.split("\n"):
        s = l.strip()
        if s.startswith(("ck() {", "ev() {", "jstr() {")):
            continue
        for op in ("run-code", "video-start", "video-stop", "eval"):
            if re.search(r"(^|[;&|]\s*|\s)(pc|playwright-cli\s+\S+)\s+" + op + r"\b", s):
                bad.append("コードブロックの %s を ck を通さずに呼んでいる: %s" % (op, s[:60]))
# rec.sh の骨格（#!/bin/zsh で始まるブロック）は場面だけ。open と overlay の登録をしない
rec = [b for b in blocks if b.startswith("#!/bin/zsh")]
if len(rec) != 1:
    bad.append("rec.sh の骨格のブロックが 1 つでない（%d）" % len(rec))
else:
    if re.search(r"\bopen\b", rec[0]) or "addInitScript" in rec[0]:
        bad.append("rec.sh の骨格に open か addInitScript がある")
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
  if [ "$?" -eq 0 ]; then pass "recording.md: 値を JS の文字列に直接埋めず、JSON は代入と || exit 1・ブラウザの操作は ck・rec.sh は場面だけ"; else fail "recording.md: $(tr '\n' ' ' < "$W/docs.out" | cut -c1-400)"; fi

  # 節に絞った検査（ファイル全体の語の grep にしない。別の節に同じ語があると空回りするため）
  cat > "$W/sect.py" <<'PY'
import re, sys
# sect.py <file> <見出しに含む語> <語…>: その見出しの節（次の同じか上の見出しまで）にすべての語があれば 0
path, key, words = sys.argv[1], sys.argv[2], sys.argv[3:]
lines = open(path, encoding="utf-8").read().split("\n")
start = level = None
for i, l in enumerate(lines):
    m = re.match(r"^(#+) ", l)
    if m and start is None and key in l:
        start, level = i, len(m.group(1))
    elif m and start is not None and len(m.group(1)) <= level:
        lines = lines[start:i]
        break
else:
    lines = lines[start:] if start is not None else []
body = "\n".join(lines)
missing = [w for w in words if w not in body]
print("節が無い" if start is None else ("足りない語: " + "・".join(missing) if missing else ""))
sys.exit(0 if start is not None and not missing else 1)
PY
  sect_has() { # 名前 ファイル 見出しに含む語 語…
    if "$HPY" "$W/sect.py" "${@:2}" > "$W/sect.out" 2>&1; then pass "$1"; else fail "$1: $(head -c 200 "$W/sect.out")"; fi
  }
  # 接続先の確認は、撮影用の session を開く節とログインの節より前（本番にログインしてから本番かを聞かない）
  "$HPY" - "$RECMD" > "$W/order.out" 2>&1 <<'PY'
import re, sys
heads = [l for l in open(sys.argv[1], encoding="utf-8").read().split("\n") if re.match(r"^## ", l)]
def pos(key):
    return next((i for i, h in enumerate(heads) if key in h), None)
a, b, c = pos("接続先の確認"), pos("撮影用の session を開く"), pos("ログイン")
print(a, b, c)
sys.exit(0 if None not in (a, b, c) and a < b < c else 1)
PY
  if [ "$?" -eq 0 ]; then pass "recording.md: 接続先の確認が、撮影用の session を開く節とログインの節より前にある"; else fail "recording.md: 見出しの順序 $(cat "$W/order.out")"; fi
  sect_has "recording.md: 接続先の確認の節に、本番・STG・ローカル・読むだけ・明示の了承・接続先ごと・確かめ直す" "$RECMD" "接続先の確認" 本番 STG ローカル 読むだけ 明示の了承 接続先ごと 確かめ直す
  sect_has "SKILL.md: 止まる条件に接続先が確かめられないこと" "$REF/../SKILL.md" "止まる条件" 接続先
  # 書き込みの定義（迷うものは書き込み）と、取り消せない操作の扱い（実行の了承の記録で閉じる）
  sect_has "recording.md: 書き込みの規律の節に、画面の外に変化を残す操作の定義・迷うものは書き込み・取り消せない操作の閉じ方" "$RECMD" "書き込みの規律" 画面の外に変化を残す操作 迷うものは書き込み 実行せずに見せる "取り消せない操作（利用者が了承）"
  sect_has "SKILL.md: してはいけないことに、画面の外に変化を残す操作は書き込み" "$REF/../SKILL.md" "してはいけないこと" 画面の外に変化を残す
  # 声の規約の確認は利用者の申告の記録で許す（Claude が代わりに true にしない）。規約の文面はそのまま見せる
  sect_has "SKILL.md: してはいけないことに、利用者の答え無しに confirmed_by_user を true にしない" "$REF/../SKILL.md" "してはいけないこと" confirmed_by_user
  "$HPY" - "$REF/voice.md" > "$W/voice.out" 2>&1 <<'PY'
import sys
# 読みの整形の行にも「そのまま」があるので、voice.py policy の行に絞る
lines = open(sys.argv[1], encoding="utf-8").read().split("\n")
policy = [l for l in lines if "voice.py policy" in l]
ok = bool(policy) and all("そのまま" in l for l in policy) and any("既定の声を持たず" in l for l in lines[:5])
print(policy)
sys.exit(0 if ok else 1)
PY
  if [ "$?" -eq 0 ]; then pass "voice.md: 規約の文面（voice.py policy の出力）をそのまま見せ、既定の声を持たない"; else fail "voice.md: $(head -c 300 "$W/voice.out")"; fi
  # cards の手順: shoot の出力（JS のパス）を変数に代入して || 止める で受け、run-code に --filename で渡す。URL・パスを JS に直に埋めない
  "$HPY" - "$REF/../SKILL.md" > "$W/cards.out" 2>&1 <<'PY'
import re, sys
lines = open(sys.argv[1], encoding="utf-8").read().split("\n")
start = next((i for i, l in enumerate(lines) if l.strip() == "### cards"), None)
if start is None:
    print("### cards の節が無い"); sys.exit(1)
end = next((i for i in range(start + 1, len(lines)) if re.match(r"^#{1,3} ", lines[i])), len(lines))
body = lines[start:end]
bad = []
shoot = [l for l in body if "render.py shoot" in l]
if not shoot:
    bad.append("render.py shoot の行が無い")
for l in shoot:
    if not re.search(r'js="\$\(python3 \$S/render\.py shoot [^)]*\)" \|\| 止める', l):
        bad.append("shoot の出力を代入と || 止める で受けていない: " + l.strip()[:80])
if not any('run-code --filename "$js"' in l for l in body):
    bad.append('run-code --filename "$js" が無い')
for w in ("goto(", "screenshot(", "setViewportSize"):
    if any(w in l for l in body):
        bad.append("JS を手で書く形（%s）が残っている" % w)
for w in ("render.py encode", "warnings", "### Error"):
    if not any(w in l for l in body):
        bad.append("%s が無い" % w)
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
  if [ "$?" -eq 0 ]; then pass "SKILL.md: cards の手順は shoot の出力を代入と || 止める で受けて run-code --filename に渡し、JS を手で書かない・encode・警告・### Error"; else fail "SKILL.md: cards の手順 $(tr '\n' ' ' < "$W/cards.out" | cut -c1-300)"; fi
  sect_has "script-format.md: steps を直した後の再承認と撮り直し" "$REF/script-format.md" "動くカード・図" 再承認 撮り直
}

# ================================================================ voice.py
# 偽の VOICEVOX・偽のプロキシを 127.0.0.1 の空き port で起動する（port 0 で bind して port をファイルに書く）。
# どちらも受けた要求をログに書く（「届いた」「届かなかった」をそのファイルで判定する）
FAKE_SERVER="$BASE/fake_server.py"
cat > "$FAKE_SERVER" <<'PY'
import io, json, sys, wave
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse, parse_qs

mode, portfile, logfile = sys.argv[1], sys.argv[2], sys.argv[3]
redirect_to = sys.argv[4] if len(sys.argv) > 4 else ""

def log(line):
    with open(logfile, "a", encoding="utf-8") as f:
        f.write(line + "\n")

def wav_bytes(seconds):
    b = io.BytesIO()
    w = wave.open(b, "wb")
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(8000)
    w.writeframes(b"\x00\x00" * int(8000 * seconds))
    w.close()
    return b.getvalue()

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def _send(self, code, body, ctype="application/json", headers=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)
    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""
    def do_ANY(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        body = self._body()
        log("%s %s" % (self.command, u.path))
        if mode == "proxy":
            return self._send(502, b"proxy")
        if mode == "redirect":
            return self._send(302, b"", headers={"Location": redirect_to})
        if u.path == "/audio_query":
            log("audio_query speaker=%s text=%s" % (q.get("speaker", [""])[0], q.get("text", [""])[0]))
            return self._send(200, json.dumps({"speedScale": 1.0, "pauseLengthScale": 1.0, "accent_phrases": []}).encode())
        if u.path == "/synthesis":
            d = json.loads(body.decode("utf-8"))
            log("synthesis speaker=%s speed=%s pause=%s" % (q.get("speaker", [""])[0], d.get("speedScale"), d.get("pauseLengthScale")))
            return self._send(200, wav_bytes(2.0 / float(d.get("speedScale") or 1.0)), "audio/wav")
        if u.path == "/speakers":
            return self._send(200, json.dumps([{"name": "テスト話者", "speaker_uuid": "uuid-1",
                                                  "styles": [{"name": "ノーマル", "id": 7}, {"name": "ささやき", "id": 8}]}], ensure_ascii=False).encode())
        if u.path == "/speaker_info":
            return self._send(200, json.dumps({"policy": "規約の本文（テスト）\n二行目"}, ensure_ascii=False).encode())
        return self._send(404, b"{}")
    do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = do_ANY

srv = HTTPServer(("127.0.0.1", 0), H)
open(portfile, "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
# 起こしたサーバーの PID はファイルに書く。start_server は PORT="$(start_server …)" のサブシェルで動くので、
# 変数に足しても親に戻らない（stop_servers と EXIT の trap が 1 つも止められなかった）
SERVER_PIDFILE="$BASE/server.pids"
: > "$SERVER_PIDFILE"
start_server() { # 名前 モード [リダイレクト先]  → $W/<名前>.port と $W/<名前>.log
  local name="$1" mode="$2" redirect="${3:-}"
  rm -f "$W/$name.port" "$W/$name.log"
  : > "$W/$name.log"
  "$HPY" "$FAKE_SERVER" "$mode" "$W/$name.port" "$W/$name.log" "$redirect" > /dev/null 2>&1 &
  echo "$!" >> "$SERVER_PIDFILE"
  local i=0
  while [ ! -s "$W/$name.port" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  cat "$W/$name.port" 2>/dev/null
}
# 止めるのは、コマンド行に $BASE を持つ PID だけ（PID が別のプロセスに再利用されていたら止めない）。
# サブシェルで起こした PID は子でなく wait で待てないので、kill -0 で消えるまで最大 5 秒待ち、
# 残ったものは記録に残して次の呼び出し（EXIT の trap を含む）で止め直す
stop_servers() {
  [ -f "$SERVER_PIDFILE" ] || return 0
  local p i live="" left=""
  for p in $(cat "$SERVER_PIDFILE"); do
    case "$(ps -p "$p" -o command= 2>/dev/null)" in
      *"$BASE"*) kill "$p" 2>/dev/null; live="$live $p" ;;
    esac
  done
  # 子（http.server）は回収しないとゾンビで kill -0 が通り続ける。子でなければ wait はすぐ失敗する
  for p in $live; do wait "$p" 2>/dev/null; done
  for p in $live; do
    i=0
    while kill -0 "$p" 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    kill -0 "$p" 2>/dev/null && left="$left $p"
  done
  printf '%s\n' $left | grep . > "$SERVER_PIDFILE" || :
}
# 途中で落ちても、このテストが開いたブラウザの session だけは閉じる（real_browser_suite が名前を入れる）
BR_SES=""
close_browser() { [ -n "$BR_SES" ] && (cd "$BASE" && playwright-cli "-s=$BR_SES" close) > /dev/null 2>&1; BR_SES=""; }
trap 'close_browser; stop_servers; cleanup' EXIT

# 2 回撮った動くカードの、コマごとの PSNR の下限（決定論のテスト）。実測（2026-12-11・例のカード 187 コマ）: 揺れが出た 2 回撮りの最小は
# 62.81 dB（揺れない回は全コマ inf）、箱の位置に Math.random で ±1px の揺れを混ぜた版は 30.76 dB・±20px は 24.3 dB、先頭と最後のコマは 21 dB。その間に置いた
DETERMINISM_MIN_PSNR=50

closed_port() { "$HPY" -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'; }

VOICE_VV="$BASE/fixture-voice-vv.json"
cat > "$VOICE_VV" <<'JSON'
{"engine": "voicevox", "voice": "テスト話者（ノーマル）", "speaker": 7, "speaker_uuid": "uuid-1",
 "speed": 1.25, "pause_scale": 0.5, "credit": "",
 "terms": {"source": "エンジンの policy", "summary": "要点", "use": "テスト", "credit_required": false,
           "confirmed_by_user": true, "confirmed_on": "2026-01-01"}}
JSON

mk_voice_dir() { # [voice.json] → D に scenes.json・voice.json を置く
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"; cp "${1:-$VOICE_VV}" "$D/voice.json"
}

suite_voice() {
  local PORT PPORT RPORT CPORT
  PORT="$(start_server vv normal)"
  PPORT="$(start_server proxy proxy)"
  RPORT="$(start_server redir redirect "http://127.0.0.1:$PPORT/x")"
  if [ -z "$PORT" ] || [ -z "$PPORT" ] || [ -z "$RPORT" ]; then fail "voice: 偽のエンジン・プロキシを起動できない"; stop_servers; return; fi
  local URL="http://127.0.0.1:$PORT"

  # --- reading（整形。期待値は文字列リテラル）
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  "$HPY" - "$D/scenes.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
def sc(i, narr, **kw):
    s = {"id": i, "section": "intro", "kind": "record", "seconds": 5, "screen": "s", "telop": "t", "narr": narr}
    s.update(kw)
    return s
d["scenes"] = [
    sc("a", "「サブ機能」と『別名』を使う"),
    sc("b", "日本語 ABC 日本語"),
    sc("c", "使う ABC DEF"),
    sc("d", "ABC と AB"),
    sc("e", "「X」 Y", narr_reading="「そのまま」 Z"),
    sc("f", ""),
    sc("g", "省略", kind="omit"),
]
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False)
PY
  cat > "$W/rp.json" <<'JSON'
{"reading": {"replacements": [{"from": "AB", "to": "エー"}, {"from": "ABC", "to": "エービーシー"}]}}
JSON
  sc voice.py reading --dir "$D" --profile "$W/rp.json"
  assert_rc "reading: exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  printf 'a\tサブ機能と別名を使う\n' > "$W/want"
  grep -qxF "$(cat "$W/want")" "$W/out" && pass "reading: 「」『』を外す" || fail "reading: a $(cat "$W/out")"
  grep -qxF "$(printf 'b\t日本語エービーシー日本語')" "$W/out" && pass "reading: 置き換え表は長い from から当てる（ABC が AB より先）。空白を詰めた後に置き換える" || fail "reading: b $(cat "$W/out")"
  grep -qxF "$(printf 'd\tエービーシーとエー')" "$W/out" && pass "reading: 短い from が長い語を壊さない（ABC と AB が同じ文にある）" || fail "reading: d $(cat "$W/out")"
  grep -qxF "$(printf 'e\t「そのまま」 Z')" "$W/out" && pass "reading: narr_reading は整形を当てずそのまま使う" || fail "reading: e $(cat "$W/out")"
  grep -q '^f' "$W/out" && fail "reading: narr が空のシーンは出さない" || pass "reading: narr が空のシーンは出さない"
  grep -q '^g' "$W/out" && fail "reading: omit は出さない" || pass "reading: omit は出さない"
  # 置き換え表なし（写しが無い別ディレクトリ）で、空白の規則だけを見る
  mk_voice_dir
  "$HPY" - "$D/scenes.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
def sc(i, narr):
    return {"id": i, "section": "intro", "kind": "record", "seconds": 5, "screen": "s", "telop": "t", "narr": narr}
d["scenes"] = [sc("b", "日本語 ABC 日本語"), sc("c", "使う ABC DEF"), sc("h", "ABC DEF")]
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False)
PY
  sc voice.py reading --dir "$D"
  grep -qxF "$(printf 'b\t日本語ABC日本語')" "$W/out" && pass "reading: 日本語と英数字の間の半角空白を詰める" || fail "reading: b $(cat "$W/out")"
  grep -qxF "$(printf 'c\t使うABC DEF')" "$W/out" && pass "reading: 英字どうしの空白は残す（日本語との間だけ詰める）" || fail "reading: c $(cat "$W/out")"
  grep -qxF "$(printf 'h\tABC DEF')" "$W/out" && pass "reading: 英字だけの文の空白は残す" || fail "reading: h $(cat "$W/out")"

  # --- synth の拒否（audio/ を作らない）
  refuse() { # 名前 期待rc [synth の追加引数…]  ※ D・voice.json は呼び出し側で用意
    local name="$1" want="$2"; shift 2
    sc voice.py synth --dir "$D" "$@"
    if [ "$rc" -eq "$want" ] && [ ! -e "$D/audio" ] && [ "$(grep -c . "$W/err")" -ge 1 ]; then
      pass "synth: $name → exit ${want}・audio/ を作らない"
    else
      fail "synth: $name → rc=${rc}（期待 ${want}）audio=$([ -e "$D/audio" ] && echo 有 || echo 無) $(head -c 160 "$W/err" | tr '\n' ' ')"
    fi
  }
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  refuse "voice.json が無い" 1 --engine-url "$URL"
  mk_voice_dir; H mut "$D/voice.json" 'd["terms"]["confirmed_by_user"] = False'
  refuse "confirmed_by_user が false" 1 --engine-url "$URL"
  mk_voice_dir; H mut "$D/voice.json" 'del d["terms"]["confirmed_by_user"]'
  refuse "confirmed_by_user が無い" 1 --engine-url "$URL"
  mk_voice_dir; H mut "$D/voice.json" 'd["terms"]["credit_required"] = True; d["credit"] = ""'
  refuse "credit_required なのに credit が空" 1 --engine-url "$URL"
  mk_voice_dir; H mut "$D/voice.json" 'del d["terms"]'
  refuse "terms が無い" 1 --engine-url "$URL"
  mk_voice_dir; H mut "$D/voice.json" 'd["terms"]["summary"] = ""'
  refuse "terms.summary が空（確認の記録の中身が無い）" 1 --engine-url "$URL"
  mk_voice_dir; H mut "$D/voice.json" 'd["speed"] = 0'
  refuse "speed が 0" 1 --engine-url "$URL"
  mk_voice_dir; H mut "$D/voice.json" 'd["colour"] = 1'
  refuse "voice.json の未知のキー" 1 --engine-url "$URL"
  mk_voice_dir; H mut "$D/voice.json" 'del d["engine"]'
  refuse "engine が無い（既定の声を持たない）" 1 --engine-url "$URL"
  mk_voice_dir; H mut "$D/voice.json" 'del d["voice"]'
  refuse "voice が無い（既定の声を持たない）" 1 --engine-url "$URL"
  mk_voice_dir
  refuse "engine-url が外部のホスト" 2 --engine-url "http://example.com:50021"
  refuse "engine-url が私的アドレス" 2 --engine-url "http://10.0.0.1:50021"
  refuse "engine-url が loopback に見せた名前" 2 --engine-url "http://127.0.0.1.example.com:50021"
  refuse "engine-url が https" 2 --engine-url "https://127.0.0.1:50021"
  mk_voice_dir; H mut "$D/voice.json" 'd["engine"] = "say"; d["voice"] = "TestVoice"; d["terms"]["confirmed_by_user"] = False'
  refuse "say でも確認が無ければ拒否" 1
  [ ! -s "$W/vv.log" ] && pass "synth: 拒否のとき偽のエンジンに要求が届かない" || fail "synth: 拒否なのにエンジンへ届いた $(head -c 200 "$W/vv.log")"

  # --- synth（voicevox）
  mk_voice_dir; : > "$W/vv.log"
  sc voice.py synth --dir "$D" --engine-url "$URL"
  assert_rc "synth(voicevox): exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  [ -f "$D/audio/1.wav" ] && [ -f "$D/audio/2-1.wav" ] && [ -f "$D/audio/5.wav" ] && pass "synth(voicevox): narr があるシーンの wav ができる" || fail "synth(voicevox): $(ls "$D/audio" 2>&1 | tr '\n' ' ')"
  [ ! -e "$D/audio/4.wav" ] && [ ! -e "$D/audio/3.wav" ] && pass "synth(voicevox): narr が空のシーン・omit は合成しない" || fail "synth(voicevox): 余計な wav"
  [ "$(grep -c '^audio_query ' "$W/vv.log")" = "3" ] && pass "synth(voicevox): /audio_query は narr のあるシーンだけ（3 件）" || fail "synth(voicevox): audio_query $(grep -c '^audio_query ' "$W/vv.log") 件"
  grep -qx 'audio_query speaker=7 text=ここで日本語ABCを押します。' "$W/vv.log" && pass "synth(voicevox): /audio_query に speaker と整形後の文が届く" || fail "synth(voicevox): $(grep '^audio_query' "$W/vv.log" | head -n 3 | tr '\n' '|')"
  [ "$(grep -c '^synthesis speaker=7 speed=1.25 pause=0.5$' "$W/vv.log")" = "3" ] && pass "synth(voicevox): /synthesis の body の speedScale・pauseLengthScale が voice.json の値" || fail "synth(voicevox): $(grep '^synthesis' "$W/vv.log" | head -n 3 | tr '\n' '|')"
  [ "$(H get "$D/audio/manifest.json" 'd["1"]["duration"]')" = "1.6" ] && pass "synth(voicevox): duration は wav の実際の長さ（2.0 秒 ÷ speed 1.25）" || fail "synth(voicevox): duration $(cat "$D/audio/manifest.json")"
  [ "$(H get "$D/audio/manifest.json" 'len(d["1"]["content"]) == 64 and d["1"]["file"] == "1.wav"')" = "True" ] && pass "synth(voicevox): manifest に content（sha256）と file" || fail "synth(voicevox): manifest"
  [ "$(H get "$D/audio/manifest.json" 'd["4"].get("silent") is True and "file" not in d["4"]')" = "True" ] && pass "synth(voicevox): narr が空のシーンは silent を記録する" || fail "synth(voicevox): silent $(H get "$D/audio/manifest.json" 'd["4"]')"
  [ "$(H get "$D/audio/manifest.json" '"3" in d')" = "False" ] && pass "synth(voicevox): omit は manifest に入れない" || fail "synth(voicevox): omit が manifest にある"
  # 書き手と読み手の整合: 台本を承認した状態で status の voice が done
  sc scenes.py validate --dir "$D"; cp "$FIX_SCRIPT" "$D/script.md"; sc scenes.py table --dir "$D"; sc scenes.py approve --dir "$D"
  sc scenes.py status --dir "$D"
  stage_line voice | grep -q done && pass "synth: 書いた manifest を status が done と読む" || fail "synth: status voice=$(stage_line voice)"
  H mut "$D/voice.json" 'd["speed"] = 1.1'
  sc scenes.py status --dir "$D"
  stage_line voice | grep -q stale && pass "synth: voice.json の speed を変えると voice が stale" || fail "synth: speed 変更 voice=$(stage_line voice)"
  # 無音だけの台本は voice.json が無くても通る（無音の合成で ffmpeg の経路だけ確かめる用）
  new_dir; cp "$FIX_SCENES" "$D/scenes.json"
  H mut "$D/scenes.json" 'for s in d["scenes"]: s["narr"] = ""'
  sc voice.py synth --dir "$D" --engine-url "$URL"
  if [ "$rc" -eq 0 ] && [ "$(H get "$D/audio/manifest.json" 'all(v.get("silent") for v in d.values())')" = "True" ]; then pass "synth: 全シーンが無音なら voice.json が無くても通り、すべて silent"; else fail "synth: 全無音 rc=${rc} $(head -c 200 "$W/err")"; fi
  # エンジンが落ちている → exit 3・1 行・audio/ が無い
  CPORT="$(closed_port)"
  mk_voice_dir
  sc voice.py synth --dir "$D" --engine-url "http://127.0.0.1:$CPORT"
  if [ "$rc" -eq 3 ] && [ "$(grep -c . "$W/err")" -eq 1 ] && grep -qF "エンジンに接続できない（http://127.0.0.1:${CPORT}）" "$W/err" && [ ! -e "$D/audio" ]; then pass "synth: エンジンが落ちていれば exit 3・「エンジンに接続できない（URL）」の 1 行・audio/ なし"; else fail "synth: エンジン停止 rc=${rc} $(head -c 200 "$W/err")"; fi
  if ls -A "$D" | grep -q '^\.audio-tmp-'; then fail "synth: エンジン停止の後に一時ディレクトリが残った"; else pass "synth: エンジン停止の後に一時ディレクトリを残さない"; fi
  # 設定の写し（AC-16）: 環境変数 A・最初に --profile B → synth は B の置き換え表で読む
  mk_voice_dir; : > "$W/vv.log"
  ENVP=(RELEASE_VIDEO_PROFILE="$PROFILE_A")
  sc scenes.py validate --dir "$D" --profile "$PROFILE_B"
  sc voice.py synth --dir "$D" --engine-url "$URL"
  ENVP=()
  grep -q 'audio_query speaker=7 text=ここで日本語エービーシー' "$W/vv.log" && pass "写し(synth): --profile 無しでも写し（B）の置き換え表で合成する" || fail "写し(synth): $(grep '^audio_query' "$W/vv.log" | head -n 3 | tr '\n' '|')"

  # --- AC-6: プロキシの環境変数・リダイレクトでもナレーションは loopback のエンジンにだけ届く
  mk_voice_dir; : > "$W/vv.log"; : > "$W/proxy.log"
  ENVP=(http_proxy="http://127.0.0.1:$PPORT" HTTP_PROXY="http://127.0.0.1:$PPORT" no_proxy= NO_PROXY=)
  sc voice.py synth --dir "$D" --engine-url "$URL"
  ENVP=()
  if [ "$rc" -eq 0 ] && [ -s "$W/vv.log" ] && [ ! -s "$W/proxy.log" ]; then pass "synth(AC-6): http_proxy を偽プロキシに向けても、要求は偽エンジンに届き、プロキシに 1 件も届かない"; else fail "synth(AC-6): rc=${rc} engine=$(wc -l < "$W/vv.log") proxy=$(wc -l < "$W/proxy.log")"; fi
  mk_voice_dir; : > "$W/proxy.log"
  sc voice.py synth --dir "$D" --engine-url "http://127.0.0.1:$RPORT"
  if [ "$rc" -eq 3 ] && [ ! -s "$W/proxy.log" ] && [ ! -e "$D/audio" ] && grep -q 'リダイレクト' "$W/err"; then pass "synth(AC-6): 302 は exit 3・リダイレクト先に要求が届かない・audio/ に何も書かない"; else fail "synth(AC-6): redirect rc=${rc} proxy=$(wc -l < "$W/proxy.log") $(head -c 200 "$W/err")"; fi

  # --- speakers・policy（利用者が規約を判断する文面をそのまま見せる）
  sc voice.py speakers --engine voicevox --engine-url "$URL"
  assert_rc "speakers: exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  grep -qxF "$(printf 'テスト話者\tuuid-1\tノーマル\t7')" "$W/out" && grep -qxF "$(printf 'テスト話者\tuuid-1\tささやき\t8')" "$W/out" && pass "speakers: 名前・uuid・スタイル名・style id を出す" || fail "speakers: $(cat "$W/out")"
  sc voice.py policy --engine voicevox --engine-url "$URL" --speaker-uuid uuid-1
  assert_rc "policy: exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  [ "$(cat "$W/out")" = "$(printf '規約の本文（テスト）\n二行目')" ] && pass "policy: エンジンの policy の文面をそのまま出す" || fail "policy: $(cat "$W/out")"
  sc voice.py speakers --engine voicevox --engine-url "http://example.com:50021"
  assert_rc "speakers: loopback 以外は exit 2" 2 "$rc"
  sc voice.py policy --engine voicevox --engine-url "http://10.0.0.1:50021" --speaker-uuid uuid-1
  assert_rc "policy: loopback 以外は exit 2" 2 "$rc"

  # --- synth（say）
  mk_voice_dir; H mut "$D/voice.json" 'd["engine"] = "say"; d["voice"] = "TestVoice"; del d["speaker"]; del d["speaker_uuid"]; d["speed"] = 1.0; d["pause_scale"] = 1.0'
  : > "$FAKE_DIR/say.log"; printf '1.aiff 3.5\n2-1.aiff 4.25\n5.aiff 2.0\n' > "$FAKE_DIR/durations"
  sc voice.py synth --dir "$D"
  assert_rc "synth(say): exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  [ "$(grep -c '^voice=TestVoice$' "$FAKE_DIR/say.log")" = "3" ] && pass "synth(say): say -v <voice> で 3 回呼ばれる" || fail "synth(say): $(cat "$FAKE_DIR/say.log" | tr '\n' '|')"
  grep -qxF 'text=ここで日本語ABCを押します。' "$FAKE_DIR/say.log" && pass "synth(say): -f の txt の中身は整形後の文" || fail "synth(say): $(cat "$FAKE_DIR/say.log" | tr '\n' '|')"
  [ -f "$D/audio/1.aiff" ] && [ -f "$D/audio/2-1.aiff" ] && pass "synth(say): audio/<id>.aiff ができる" || fail "synth(say): $(ls "$D/audio" 2>&1 | tr '\n' ' ')"
  [ "$(H get "$D/audio/manifest.json" 'd["2-1"]["duration"]')" = "4.25" ] && [ "$(H get "$D/audio/manifest.json" 'len(d["2-1"]["content"])')" = "64" ] && pass "synth(say): manifest に duration（ffprobe）と content" || fail "synth(say): manifest $(cat "$D/audio/manifest.json")"
  : > "$FAKE_DIR/durations"
  mk_voice_dir; H mut "$D/voice.json" 'd["engine"] = "say"; d["voice"] = "TestVoice"; d["terms"]["credit_required"] = True'
  refuse "say で credit_required なのに credit が空" 1

  # --- trial
  mk_voice_dir; : > "$FAKE_DIR/say.log"; printf '1.aiff 3.0\n2-1.aiff 4.0\n5.aiff 2.5\n' > "$FAKE_DIR/durations"
  sc voice.py trial --dir "$D"
  assert_rc "trial: exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  [ "$(grep -c '^voice=$' "$FAKE_DIR/say.log")" = "3" ] && pass "trial: --say-voice 無しでは -v を付けない（OS の既定の声。特定の声に固定しない）" || fail "trial: $(cat "$FAKE_DIR/say.log" | tr '\n' '|')"
  [ -f "$D/trial/1.aiff" ] && [ ! -e "$D/audio" ] && pass "trial: trial/ に書き、audio/ に触れない" || fail "trial: trial=$(ls "$D/trial" 2>&1 | tr '\n' ' ') audio=$([ -e "$D/audio" ] && echo 有 || echo 無)"
  grep -q '音声の合計: 9.5' "$W/out" && pass "trial: 合計秒（3.0 + 4.0 + 2.5）を出す" || fail "trial: 合計 $(cat "$W/out")"
  : > "$FAKE_DIR/say.log"
  sc voice.py trial --dir "$D" --say-voice SomeVoice
  [ "$(grep -c '^voice=SomeVoice$' "$FAKE_DIR/say.log")" = "3" ] && pass "trial: --say-voice を渡せば -v に使う" || fail "trial: --say-voice $(cat "$FAKE_DIR/say.log" | tr '\n' '|')"
  # say が無い環境 → 文字数からの推定と「推定」の表示
  mk_voice_dir
  mkdir -p "$BASE/emptybin"
  env FAKE_DIR="$FAKE_DIR" PATH="$BASE/emptybin" "$PY" "$S/voice.py" trial --dir "$D" > "$W/out" 2> "$W/err"; rc=$?
  assert_rc "trial: say が無くても exit 0（推定で進む）" 0 "$rc" "$(head -n 1 "$W/err")"
  grep -q '推定' "$W/out" && pass "trial: say が無いときは「推定」と表示する" || fail "trial: 推定の表示 $(cat "$W/out")"

  # --- measure（時間割。期待値は手計算: 音声 2.0 秒のシーン 3 つ）
  mk_voice_dir; H mut "$D/voice.json" 'd["speed"] = 1.0; d["pause_scale"] = 1.0'
  sc voice.py synth --dir "$D" --engine-url "$URL"
  # 1: 2.0+0.5=2.5 / 2-1: max(2.0, seconds 10)+0.5=10.5 / 4(無音 6 秒): 6.5 / 5: 2.5 → 合計 22.0
  sc voice.py measure --dir "$D"
  assert_rc "measure: exit 0" 0 "$rc" "$(head -n 1 "$W/err")"
  grep -q 'total: 22.0 / max: 120.0' "$W/out" && pass "measure: 時間割の合計（22.0）と max_seconds を出す" || fail "measure: $(cat "$W/out")"
  grep -q '^over:' "$W/out" && fail "measure: 上限内なのに over: が出た" || pass "measure: 上限内なら over: を出さない"
  # AC-18: 音声の合計（6.0）は max_seconds 以内でも、gap と録画で超えれば over:
  H mut "$D/scenes.json" 'd["max_seconds"] = 21'
  sc voice.py measure --dir "$D"
  if [ "$rc" -eq 0 ] && grep -q '^over: 1.0$' "$W/out"; then pass "measure(AC-18): 音声は上限内でも gap・映像を足して超えれば exit 0 のまま over: 1.0"; else fail "measure(AC-18): rc=${rc} $(cat "$W/out")"; fi
  H mut "$D/scenes.json" 'd["max_seconds"] = 21; d["gap_seconds"] = 0'
  sc voice.py measure --dir "$D"
  grep -q 'total: 20.0 / max: 21.0' "$W/out" && pass "measure: gap_seconds を 0 にすると合計が gap の分だけ減る（20.0）" || fail "measure: gap 0 $(cat "$W/out")"
  # --trial: trial の長さを使う（audio の manifest より優先）
  H mut "$D/scenes.json" 'd["max_seconds"] = 120; d["gap_seconds"] = 0.5'
  mkdir -p "$D/trial"; printf '{"1": {"duration": 1.0, "estimated": false}, "2-1": {"duration": 1.0, "estimated": false}, "5": {"duration": 1.0, "estimated": false}}' > "$D/trial/durations.json"
  sc voice.py measure --dir "$D" --trial
  grep -q 'total: 20.0 / max: 120.0' "$W/out" && pass "measure --trial: 試し読みの長さで見積もる（1.5 / 10.5 / 6.5 / 1.5）" || fail "measure --trial: $(cat "$W/out")"
  # 実測が無く、trial も無い → 文字数からの推定（1 秒 6 字）と「推定」の表示
  mk_voice_dir
  sc voice.py measure --dir "$D"
  grep -q '推定' "$W/out" && pass "measure: 音声が無ければ文字数からの推定と表示する" || fail "measure: 推定 $(cat "$W/out")"
  stop_servers
}

# ================================================================ compose.py
# 前の段を実際の書き手（voice.py synth・scenes.py mark）で done にした作業ディレクトリを作る
# 時間割: 1(card) 3.0+0.5 / 2-1(record) max(4.0, 録画 8.0)+0.5 / 4(無音 record) max(6, 6.0)+0.5 / 5(card) 2.0+0.5 → 21.0

mk_prereq() { # [profile]  compose の手前（compose はまだ流さない）
  mk_done_base "${1:-}"
}

# ================================================================ 動くカードの長さと時間割（rv_common を直接呼ぶ）
tl_line() { "$PY" "$HELPER" tl "$S" "$D" 2>"$W/tl.err" | awk -v id="$1" '$1==id{print $2" "$3}'; }
pyval() { "$HPY" -c "print(repr($1))"; }
suite_timeline() {
  local M187 L
  M187="$(pyval '187/30')"
  # --- コマ数と時刻（例のカード: 終了 6.2 秒 → 187 コマ、最後は 6.2・2 つ目は 1/30）
  new_dir; cp "$FIX_MOTION" "$D/scenes.json"
  L="$("$PY" "$HELPER" frames "$S" "$D" 3 2>&1)"
  # 最後の時刻は仕様の式（全 step の at + dur の最大 = 5.6 + 0.6）の浮動小数の値そのもの
  [ "$L" = "187 187 $(pyval '5.6 + 0.6') $(pyval '1/30')" ] && pass "長さ: 例のカード（終了 5.6 + 0.6 秒）は 187 コマ・最後のコマの時刻は at + dur・2 つ目は 1/30" || fail "長さ: 例のカード → $L"
  # 終了 1.01 秒（30fps の境目に乗らない）→ ceil(30.3)+1 = 32 コマ、最後のコマは 1.01 ちょうど
  H mut "$D/scenes.json" 'd["scenes"][1]["card"]["steps"] = [{"do": "hide", "id": "form", "at": 0.01, "dur": 1.0}]'
  L="$("$PY" "$HELPER" frames "$S" "$D" 3 2>&1)"
  [ "$L" = "32 32 1.01 $(pyval '1/30')" ] && pass "長さ: 終了 1.01 秒は 32 コマで、最後のコマの時刻は 1.01（完了した絵）" || fail "長さ: 1.01 秒 → $L"
  # 終了 1.0 秒（境目に乗る）→ 31 コマ。浮動小数の端数で 1 コマ増えない（6.2 × 30 = 186.00000000000003 も上で確かめた）
  H mut "$D/scenes.json" 'd["scenes"][1]["card"]["steps"] = [{"do": "hide", "id": "form", "at": 0.1, "dur": 0.9}]'
  L="$("$PY" "$HELPER" frames "$S" "$D" 3 2>&1)"
  [ "$L" = "31 31 1.0 $(pyval '1/30')" ] && pass "長さ: 終了 1.0 秒（0.1 + 0.9）は 31 コマ（端数で増えない）" || fail "長さ: 1.0 秒 → $L"

  # --- 時間割の映像（mark の前 = manifest 無し）: steps から 187/30。声の推定（14 字 / 6）より長いので長さは映像 + gap
  new_dir; cp "$FIX_MOTION" "$D/scenes.json"
  L="$(tl_line 3)"
  [ "$L" = "$M187 $(pyval '187/30 + 0.5')" ] && pass "時間割(1): mark の前は映像が steps の長さ（187/30）・長さは映像 + gap" || fail "時間割(1): $L $(cat "$W/tl.err")"
  L="$(tl_line 1)"
  [ "$L" = "0.0 $(pyval '12/6 + 0.5')" ] && pass "時間割(7): 今の静止カードは映像 0・長さは声（推定 2.0）+ gap" || fail "時間割(7): 静止カード $L"
  # 記録（sha・素材・中身・duration がそろう）→ 記録の 6.0
  sc render.py card --dir "$D"
  mkdir -p "$D/cards"; printf 'mp4-3' > "$D/cards/3.mp4"
  "$PY" "$HELPER" cardent "$S" "$D" 3 3.mp4 6.0
  L="$(tl_line 3)"
  [ "$L" = "6.0 6.5" ] && pass "時間割(2): 記録が今の入力と素材に一致すれば記録の duration（6.0）" || fail "時間割(2): $L $(cat "$W/tl.err")"
  cp "$D/cards/manifest.json" "$W/man-ok.json"
  # (3) 記録の sha が今の入力と違う → steps から
  H mut "$D/cards/manifest.json" 'd["3"]["sha"] = "0" * 64'
  L="$(tl_line 3)"
  [ "$L" = "$M187 $(pyval '187/30 + 0.5')" ] && pass "時間割(3): 記録の sha が今の入力と違えば steps から（187/30）" || fail "時間割(3): $L"
  # (4) 素材のファイルが無い・中身が違う・duration が無い → steps から
  cp "$W/man-ok.json" "$D/cards/manifest.json"; mv "$D/cards/3.mp4" "$W/3.mp4.keep"
  L="$(tl_line 3)"
  [ "$L" = "$M187 $(pyval '187/30 + 0.5')" ] && pass "時間割(4): 素材のファイルが無ければ steps から" || fail "時間割(4) 素材なし: $L"
  printf 'mp4-other' > "$D/cards/3.mp4"
  L="$(tl_line 3)"
  [ "$L" = "$M187 $(pyval '187/30 + 0.5')" ] && pass "時間割(4): 素材の中身の sha が記録と違えば steps から" || fail "時間割(4) 中身違い: $L"
  mv "$W/3.mp4.keep" "$D/cards/3.mp4"
  H mut "$D/cards/manifest.json" 'del d["3"]["duration"]'
  L="$(tl_line 3)"
  [ "$L" = "$M187 $(pyval '187/30 + 0.5')" ] && pass "時間割(4): 記録に duration が無ければ steps から" || fail "時間割(4) duration なし: $L"
  # (5) 声が映像より長い → 声 + gap
  cp "$W/man-ok.json" "$D/cards/manifest.json"
  mkdir -p "$D/audio"; printf '{"3": {"duration": 9.0}}' > "$D/audio/manifest.json"
  L="$(tl_line 3)"
  [ "$L" = "6.0 9.5" ] && pass "時間割(5): 声（9.0）が映像（6.0）より長ければ声 + gap" || fail "時間割(5): $L"
  rm -f "$D/audio/manifest.json"
  # (6) 無音で seconds（8）が映像より長い → seconds + gap。値の意味の契約の反例（seconds 3・映像 6.0）は映像 + gap
  H mut "$D/scenes.json" 'd["scenes"][1]["narr"] = ""'
  sc render.py card --dir "$D"; "$PY" "$HELPER" cardent "$S" "$D" 3 3.mp4 6.0
  L="$(tl_line 3)"
  [ "$L" = "6.0 8.5" ] && pass "時間割(6): 無音で seconds（8）が映像（6.0）より長ければ seconds + gap（8.5）" || fail "時間割(6): $L"
  H mut "$D/scenes.json" 'd["scenes"][1]["seconds"] = 3'
  sc render.py card --dir "$D"; "$PY" "$HELPER" cardent "$S" "$D" 3 3.mp4 6.0
  L="$(tl_line 3)"
  [ "$L" = "6.0 6.5" ] && pass "時間割: 値の意味の契約の反例（無音・seconds 3・記録 6.0）は映像 6.0・長さ 6.5" || fail "時間割: 反例 $L"
  # (7) 静止の図（steps 無し・nodes あり）は映像 0（記録があっても今の静止カードと同じ）
  new_dir; cp "$FIX_MOTION" "$D/scenes.json"
  H mut "$D/scenes.json" 'del d["scenes"][1]["card"]["steps"]'
  L="$(tl_line 3)"
  [ "$L" = "0.0 $(pyval '14/6 + 0.5')" ] && pass "時間割(7): 静止の図は映像 0" || fail "時間割(7): 静止の図 $L"
  # 素材の名前: 動くカードは <id>.mp4、静止カード・静止の図は <id>.png（mark の「素材が無い」の文言で見る）
  new_dir; cp "$FIX_MOTION" "$D/scenes.json"
  sc render.py card --dir "$D"
  sc scenes.py begin --dir "$D" --stage cards --id 3
  sc scenes.py mark --dir "$D" --stage cards --id 3
  grep -qF 'cards/3.mp4' "$W/err" && pass "名前: 動くカードの素材は cards/<id>.mp4" || fail "名前: 動くカード $(head -c 200 "$W/err")"
  sc scenes.py begin --dir "$D" --stage cards --id 1
  sc scenes.py mark --dir "$D" --stage cards --id 1
  grep -qF 'cards/1.png' "$W/err" && pass "名前: 今の静止カードの素材は cards/<id>.png のまま" || fail "名前: 静止カード $(head -c 200 "$W/err")"
}

# ================================================================ 動くカードの素材（encode・begin・mark）
mk_frames() { # 枚数 → cards/3.frames/00000.jpg … を偽のコマで作る
  mkdir -p "$D/cards/3.frames"
  "$HPY" -c 'import sys; [open("%s/%05d.jpg" % (sys.argv[1], i), "w").write("f") for i in range(int(sys.argv[2]))]' "$D/cards/3.frames" "$1"
}
suite_motion_stage() {
  local LOG L
  # --- encode: 187 枚 → ffmpeg に 30fps・連番 0 始まり・yuv420p で渡し、.part.mp4 から cards/3.mp4 へ。成功したらコマを消す
  new_dir; cp "$FIX_MOTION" "$D/scenes.json"
  sc render.py card --dir "$D"
  mk_frames 187
  : > "$FAKE_DIR/ffmpeg.log"
  sc render.py encode --dir "$D" --id 3
  LOG="$(grep . "$FAKE_DIR/ffmpeg.log" | tail -n 1)"
  has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }
  if [ "$rc" -eq 0 ] && has "$LOG" "-framerate 30" && has "$LOG" "-start_number 0" && has "$LOG" "-pix_fmt yuv420p" \
     && has "$LOG" "-i $D/cards/3.frames/%05d.jpg" && case "$LOG" in *" $D/cards/3.part.mp4") true ;; *) false ;; esac; then
    pass "encode: コマを 30fps・連番 0 始まり・yuv420p で ffmpeg に渡し、出力は cards/3.part.mp4"
  else
    fail "encode: rc=${rc} $(head -c 200 "$W/err") log=$LOG"
  fi
  [ -f "$D/cards/3.mp4" ] && [ ! -e "$D/cards/3.part.mp4" ] && [ ! -e "$D/cards/3.frames" ] && pass "encode: cards/3.mp4 ができ、.part.mp4 とコマが残らない" || fail "encode: $(ls "$D/cards" | tr '\n' ' ')"
  # 数が合わない（186 枚）・番号の抜け（00050 が無く 00187 がある）→ exit 1・mp4 を作らずコマを残す
  for c in "186 枚" "番号の抜け"; do
    rm -rf "$D/cards/3.frames" "$D/cards/3.mp4"
    mk_frames 187
    if [ "$c" = "186 枚" ]; then rm "$D/cards/3.frames/00186.jpg"; else mv "$D/cards/3.frames/00050.jpg" "$D/cards/3.frames/00187.jpg"; fi
    : > "$FAKE_DIR/ffmpeg.log"
    sc render.py encode --dir "$D" --id 3
    if [ "$rc" -eq 1 ] && grep -q '187' "$W/err" && [ ! -e "$D/cards/3.mp4" ] && [ "$(ls "$D/cards/3.frames" | wc -l | tr -d ' ')" -ge 186 ] && [ ! -s "$FAKE_DIR/ffmpeg.log" ]; then
      pass "encode: コマの${c}は exit 1（期待の 187 枚を示す）・ffmpeg を呼ばず mp4 を作らない・コマを残す"
    else
      fail "encode: ${c} rc=${rc} $(head -c 200 "$W/err") $(ls "$D/cards" | tr '\n' ' ')"
    fi
  done
  # regression: 連番の検査は名前の集合で比べる（%05d は 100000 から 6 桁になり、文字列の並べ替えは数値の順と食い違う）。
  # CLI からは動きの上限（600 秒・18001 コマ）で届かないので、検査の関数を直に呼ぶ
  "$PY" - "$S" > "$W/frames_ok.out" 2>&1 <<'PY2'
import sys
sys.path.insert(0, sys.argv[1])
import render
n = 100001
names = ["%05d.jpg" % i for i in range(n)]
print(render._frames_ok(list(reversed(names)), n), render._frames_ok(names[:-1], n),
      render._frames_ok(names + ["%05d.jpg" % n], n), render._frames_ok(names[:-1] + ["x.jpg"], n))
PY2
  [ "$(cat "$W/frames_ok.out")" = "True False False False" ] && pass "encode: 連番の検査は 100001 コマ（6 桁の番号）でも揃っていれば通し、欠け・余り・別の名前は通さない" || fail "encode: 6 桁の連番 $(head -c 300 "$W/frames_ok.out")"
  # コマのディレクトリが無い → exit 1
  rm -rf "$D/cards/3.frames"
  sc render.py encode --dir "$D" --id 3
  assert_rc "encode: コマが無ければ exit 1" 1 "$rc" "$(head -c 200 "$W/err")"
  # ffmpeg の失敗 → exit 3・.part.mp4 を消し、mp4 を作らずコマを残す
  mk_frames 187
  ENVP=(FAKE_FFMPEG_FAIL=all)
  sc render.py encode --dir "$D" --id 3
  ENVP=()
  if [ "$rc" -eq 3 ] && [ ! -e "$D/cards/3.part.mp4" ] && [ ! -e "$D/cards/3.mp4" ] && [ "$(ls "$D/cards/3.frames" | wc -l | tr -d ' ')" = 187 ]; then pass "encode: ffmpeg の失敗は exit 3・.part.mp4 を消し、コマを残す"; else fail "encode: ffmpeg 失敗 rc=${rc} $(ls "$D/cards" | tr '\n' ' ')"; fi
  sc render.py encode --dir "$D" --id 1
  if [ "$rc" -eq 1 ] && grep -q '動くカード' "$W/err"; then pass "encode: 動くカードでない id は exit 1"; else fail "encode: 静止カード rc=${rc} $(head -c 200 "$W/err")"; fi
  sc render.py encode --dir "$D" --id nosuch
  if [ "$rc" -eq 1 ] && grep -qF "'nosuch' が scenes.json に無い" "$W/err"; then pass "encode: 無い id は exit 1"; else fail "encode: 無い id rc=${rc} $(head -c 200 "$W/err")"; fi
  mkdir -p "$BASE/emptybin"
  env FAKE_DIR="$FAKE_DIR" PATH="$BASE/emptybin" "$PY" "$S/render.py" encode --dir "$D" --id 3 > "$W/out" 2> "$W/err"; rc=$?
  if [ "$rc" -eq 3 ] && grep -qF 'ffmpeg が PATH に無い' "$W/err" && [ ! -e "$D/cards/3.mp4" ] && [ "$(ls "$D/cards/3.frames" | wc -l | tr -d ' ')" = 187 ]; then pass "encode: ffmpeg が PATH に無ければ exit 3・コマを残す"; else fail "encode: ffmpeg 無し rc=${rc} $(head -c 200 "$W/err")"; fi

  # --- begin: 古い mp4・png・コマ・撮影の JS を消し、manifest の項目は残す
  new_dir; cp "$FIX_MOTION" "$D/scenes.json"
  sc render.py card --dir "$D"
  mk_frames 3
  printf 'old' > "$D/cards/3.mp4"; printf 'old' > "$D/cards/3.png"; printf 'old' > "$D/cards/3.shoot.js"
  printf '{"3": {"sha": "x", "file": "3.mp4", "content": "y", "duration": 6.0}}' > "$D/cards/manifest.json"
  sc scenes.py begin --dir "$D" --stage cards --id 3
  if [ "$rc" -eq 0 ] && [ ! -e "$D/cards/3.mp4" ] && [ ! -e "$D/cards/3.png" ] && [ ! -e "$D/cards/3.frames" ] && [ ! -e "$D/cards/3.shoot.js" ] && [ -f "$D/cards/3.meta" ]; then
    pass "begin(動く): 古い mp4・png・コマ・撮影の JS を消して控えを書く"
  else
    fail "begin(動く): rc=${rc} $(ls -A "$D/cards" | tr '\n' ' ')"
  fi
  [ "$(H get "$D/cards/manifest.json" 'd["3"]["file"]')" = "3.mp4" ] && pass "begin(動く): manifest の項目は消さない" || fail "begin(動く): manifest $(cat "$D/cards/manifest.json")"
  # regression: 古いコマを消せなければ、成功を表示せず exit 1 で止め、控えを書かない（書き込めない下位のディレクトリで削除を失敗させる）
  rm -f "$D/cards/3.meta"
  if [ "$(id -u)" = "0" ]; then
    skip "begin(動く): root では書き込めないディレクトリの中も消せるので、削除の失敗を作れない"
  else
    mkdir -p "$D/cards/3.frames/sub"; printf 'f' > "$D/cards/3.frames/sub/00000.jpg"; chmod 555 "$D/cards/3.frames/sub"
    sc scenes.py begin --dir "$D" --stage cards --id 3
    chmod 755 "$D/cards/3.frames/sub"
    if [ "$rc" -eq 1 ] && grep -qF '消せない' "$W/err" && [ "$(grep -c . "$W/err")" -eq 1 ] && [ ! -e "$D/cards/3.meta" ]; then
      pass "begin(動く): 古いコマを消せなければ exit 1・「消せない」の 1 行で止め、控えを書かない"
    else
      fail "begin(動く): コマを消せない rc=${rc} $(head -c 200 "$W/err") meta=$(ls "$D/cards" | tr '\n' ' ')"
    fi
  fi
  rm -rf "$D/cards/3.frames"

  # --- mark: 動くカードの mp4 → file: 3.mp4・duration（ffprobe）。1920x1080 でなければ exit 1。png だけなら素材が無い
  new_dir; cp "$FIX_MOTION" "$D/scenes.json"
  sc render.py card --dir "$D"
  printf '3.mp4 6.25\n' > "$FAKE_DIR/durations"; rm -f "$FAKE_DIR/sizes"
  sc scenes.py begin --dir "$D" --stage cards --id 3
  printf 'png' > "$D/cards/3.png"
  sc scenes.py mark --dir "$D" --stage cards --id 3
  if [ "$rc" -eq 1 ] && grep -qF '素材が無い' "$W/err" && grep -qF 'cards/3.mp4' "$W/err"; then pass "mark(動く): png だけがあれば「素材が無い」（cards/3.mp4）で exit 1"; else fail "mark(動く): png だけ rc=${rc} $(head -c 200 "$W/err")"; fi
  printf 'mp4-3' > "$D/cards/3.mp4"
  printf '3.mp4 x\n' > "$FAKE_DIR/sizes"
  sc scenes.py mark --dir "$D" --stage cards --id 3
  if [ "$rc" -eq 3 ] && grep -qF '大きさが読めない' "$W/err" && [ ! -e "$D/cards/manifest.json" ]; then pass "mark(動く): ffprobe で大きさが読めなければ exit 3・記録しない"; else fail "mark(動く): 大きさが読めない rc=${rc} $(head -c 200 "$W/err")"; fi
  env FAKE_DIR="$FAKE_DIR" PATH="$BASE/emptybin" "$PY" "$S/scenes.py" mark --dir "$D" --stage cards --id 3 > "$W/out" 2> "$W/err"; rc=$?
  if [ "$rc" -eq 3 ] && grep -qF 'ffprobe を起動できない' "$W/err" && [ ! -e "$D/cards/manifest.json" ]; then pass "mark(動く): ffprobe が PATH に無ければ exit 3・記録しない"; else fail "mark(動く): ffprobe 無し rc=${rc} $(head -c 200 "$W/err")"; fi
  printf '3.mp4 1280,720\n' > "$FAKE_DIR/sizes"
  sc scenes.py mark --dir "$D" --stage cards --id 3
  if [ "$rc" -eq 1 ] && grep -qF '1280x720' "$W/err" && [ ! -e "$D/cards/manifest.json" ]; then pass "mark(動く): mp4 が 1280x720 なら exit 1・記録しない"; else fail "mark(動く): 大きさ rc=${rc} $(head -c 200 "$W/err")"; fi
  rm -f "$FAKE_DIR/sizes"
  sc scenes.py mark --dir "$D" --stage cards --id 3
  if [ "$rc" -eq 0 ] && [ "$(H get "$D/cards/manifest.json" 'd["3"]["file"], d["3"]["duration"], len(d["3"]["content"])')" = "('3.mp4', 6.25, 64)" ] && [ ! -e "$D/cards/3.meta" ]; then
    pass "mark(動く): manifest に file: 3.mp4・duration（ffprobe の 6.25）・content を書き、控えを消す"
  else
    fail "mark(動く): rc=${rc} $(head -c 200 "$W/err") $(cat "$D/cards/manifest.json" 2>/dev/null)"
  fi
  sc scenes.py begin --dir "$D" --stage cards --id 1
  H png "$D/cards/1.png" 1920 1080 png-1
  sc scenes.py mark --dir "$D" --stage cards --id 1
  sc scenes.py status --dir "$D"
  stage_line cards | grep -q done && pass "mark(動く): 動くカードと静止カードを mark すると status の cards が done" || fail "mark(動く): status $(stage_line cards)"

  # --- 撮り直しの流れ（値の意味の契約の反例の値: 終了 6.0 秒・無音・seconds 3・gap 0.5）
  new_dir; cp "$FIX_MOTION" "$D/scenes.json"
  H mut "$D/scenes.json" 's = d["scenes"][1]; s["narr"] = ""; s["seconds"] = 3; s["card"]["steps"][-1]["dur"] = 0.4'
  sc render.py card --dir "$D"
  printf '3.mp4 6.0\n' > "$FAKE_DIR/durations"
  sc scenes.py begin --dir "$D" --stage cards --id 3
  printf 'mp4-a' > "$D/cards/3.mp4"
  sc scenes.py mark --dir "$D" --stage cards --id 3
  L="$(tl_line 3)"
  [ "$L" = "6.0 6.5" ] && pass "撮り直し(AC-4): mark した動くカード（ffprobe 6.0）は映像 6.0・長さ 6.5" || fail "撮り直し(AC-4): $L $(head -c 200 "$W/err")"
  sc scenes.py begin --dir "$D" --stage cards --id 3
  L="$(tl_line 3)"
  [ "$L" = "$(pyval '181/30') $(pyval '181/30 + 0.5')" ] && pass "撮り直し(AC-10): begin の後（mark の前）は映像が steps の長さ（181/30）に戻る" || fail "撮り直し(AC-10): begin の後 $L"
  printf 'mp4-b' > "$D/cards/3.mp4"
  sc scenes.py mark --dir "$D" --stage cards --id 3
  L="$(tl_line 3)"
  [ "$L" = "6.0 6.5" ] && pass "撮り直し(AC-10): mark し直すと記録の長さ（6.0）になる" || fail "撮り直し(AC-10): 再 mark $L"
  printf '%s' "$FAKE_DURS" > "$FAKE_DIR/durations"
}

suite_compose() {
  # --- 前提の拒否: 前の段が done でなければ ffmpeg を 1 回も呼ばない（AC-9）
  refuse_compose() { # 名前 期待する段
    if [ "$rc" -eq 1 ] && grep -q "$2" "$W/err" && [ ! -s "$FAKE_DIR/ffmpeg.log" ] && [ ! -e "$D/release-video.mp4" ]; then
      pass "compose: $1 → exit 1・「$2」を含む・ffmpeg を呼ばない"
    else
      fail "compose: $1 → rc=${rc} stderr=$(head -c 200 "$W/err" | tr '\n' ' ') ffmpeg=$(wc -l < "$FAKE_DIR/ffmpeg.log" 2>/dev/null)"
    fi
  }
  mk_prereq; rm -f "$FAKE_DIR/ffmpeg.log"
  H mut "$D/voice.json" 'd["voice"] = "OtherVoice"'
  sc compose.py --dir "$D"; refuse_compose "voice が stale" "voice"
  mk_prereq; rm -f "$FAKE_DIR/ffmpeg.log"
  rm -f "$D/cards/manifest.json"
  sc compose.py --dir "$D"; refuse_compose "cards が todo" "cards"
  mk_prereq; rm -f "$FAKE_DIR/ffmpeg.log"
  printf 'retake' > "$D/clips/2-1.webm"
  sc compose.py --dir "$D"; refuse_compose "record が stale（素材の撮り直し）" "record"
  grep -q '2-1' "$W/err" && pass "compose: 拒否の 1 行にどの id かが入る" || fail "compose: id が無い $(cat "$W/err")"
  mk_prereq; rm -f "$FAKE_DIR/ffmpeg.log"
  printf '| 1 | 画面 | 項目 | 元 | 新 | 2026-01-01 | | |\n' > "$W/row"
  { printf '| # | 画面 | 項目 | 元の値 | 撮影用の値 | 確認を取った日時 | 戻した日時 | 戻したことの確認 |\n|---|---|---|---|---|---|---|---|\n'; cat "$W/row"; } > "$D/data-changes.md"
  sc compose.py --dir "$D"; refuse_compose "record が restore（戻していない書き込み）" "record"
  mk_prereq; rm -f "$FAKE_DIR/ffmpeg.log"
  H mut "$D/scenes.json" 'd["scenes"][0]["narr"] = "変えた。"'
  sc compose.py --dir "$D"; refuse_compose "script が stale（承認の後に台本を変えた）" "script"
  new_dir; rm -f "$FAKE_DIR/ffmpeg.log"
  sc compose.py --dir "$D"
  if [ "$rc" -eq 1 ] && [ ! -s "$FAKE_DIR/ffmpeg.log" ]; then pass "compose: 空のディレクトリは exit 1・ffmpeg を呼ばない"; else fail "compose: 空 rc=${rc}"; fi

  # --- ffmpeg が PATH に無い → exit 3（前の段は揃っている）
  mk_prereq
  env FAKE_DIR="$FAKE_DIR" PATH="$BASE/emptybin" "$PY" "$S/compose.py" --dir "$D" > "$W/out" 2> "$W/err"; rc=$?
  if [ "$rc" -eq 3 ] && grep -q 'ffmpeg' "$W/err" && [ ! -e "$D/release-video.mp4" ]; then pass "compose: ffmpeg が PATH に無ければ exit 3・出力を作らない"; else fail "compose: ffmpeg 無し rc=${rc} $(head -c 200 "$W/err")"; fi

  # --- 合成の形（偽の ffmpeg の argv）
  mk_prereq "$PROFILE_B"; rm -f "$FAKE_DIR/ffmpeg.log"
  ENVP=(RELEASE_VIDEO_PROFILE="$PROFILE_A")
  sc compose.py --dir "$D"
  ENVP=()
  assert_rc "compose: 前の段が揃っていれば exit 0（環境変数が A でも写しの B を使う。AC-16）" 0 "$rc" "$(head -n 1 "$W/err")"
  LOG="$FAKE_DIR/ffmpeg.log"
  [ "$(grep -c . "$LOG")" = "5" ] && pass "compose: ffmpeg はシーン 4 つ（omit を除く）と結合 1 回の計 5 回" || fail "compose: ffmpeg の回数 $(grep -c . "$LOG")"
  L1="$(grep 'build/1.mp4' "$LOG" | head -n 1)"; L2="$(grep 'build/2-1.mp4' "$LOG" | head -n 1)"
  L4="$(grep 'build/4.mp4' "$LOG" | head -n 1)"; L5="$(grep 'build/5.mp4' "$LOG" | head -n 1)"
  has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }
  has "$L1" "-loop 1" && has "$L1" "cards/1.png" && has "$L1" "audio/1.aiff" && has "$L1" "-t 3.500" && pass "compose(card): -loop 1・cards/1.png・audio/1.aiff・-t 3.500（音声 3.0 + gap 0.5）" || fail "compose(card): $L1"
  has "$L2" "clips/2-1.webm" && has "$L2" "audio/2-1.aiff" && has "$L2" "-t 8.500" && has "$L2" "tpad=stop_mode=clone:stop_duration=0.500" && has "$L2" "apad" && pass "compose(record): tpad・apad・-t 8.500（max(音声 4.0, 録画 8.0) + gap）" || fail "compose(record): $L2"
  has "$L4" "anullsrc" && has "$L4" "clips/4.webm" && has "$L4" "-t 6.500" && pass "compose(無音): anullsrc・-t 6.500（max(seconds 6, 録画 6.0) + gap）" || fail "compose(無音): $L4"
  has "$L5" "-t 2.500" && pass "compose: 最後のカードの -t 2.500" || fail "compose(5): $L5"
  allok=1
  for l in "$L1" "$L2" "$L4" "$L5"; do
    for k in "scale=1920:1080" "fps=30" "yuv420p" "libx264" "aac" "-ar 48000" "-ac 2"; do has "$l" "$k" || { allok=0; echo "  足りない: $k in $l" >&2; }; done
  done
  [ "$allok" = 1 ] && pass "compose: すべてのシーンで出力の形がそろう（1920×1080・30fps・yuv420p・libx264・aac・48kHz・2ch）" || fail "compose: 出力の形がそろっていない"
  sum="$(grep 'build/' "$LOG" | grep -v concat | sed -E 's/.* -t ([0-9.]+) .*/\1/' | awk '{s+=$1} END {printf "%.1f", s}')"
  sc voice.py measure --dir "$D"
  if grep -q "total: ${sum} " "$W/out"; then pass "compose: 各シーンの -t の合計（${sum}）は measure の時間割の合計と同じ（1 か所の計算）"; else fail "compose: -t の合計 ${sum} と measure $(grep total "$W/out")"; fi
  [ ! -e "$D/build/3.mp4" ] && ! grep -q 'cards/3\|clips/3\.' "$LOG" && pass "compose: kind: omit は build に現れない" || fail "compose: omit が入った"
  n1="$(grep -n 'build/1.mp4' "$LOG" | head -n 1 | cut -d: -f1)"; n2="$(grep -n 'build/2-1.mp4' "$LOG" | head -n 1 | cut -d: -f1)"
  n4="$(grep -n 'build/4.mp4' "$LOG" | head -n 1 | cut -d: -f1)"; n5="$(grep -n 'build/5.mp4' "$LOG" | head -n 1 | cut -d: -f1)"
  [ "$n1" -lt "$n2" ] && [ "$n2" -lt "$n4" ] && [ "$n4" -lt "$n5" ] && pass "compose: シーンの順は scenes.json の順（1 → 2-1 → 4 → 5）" || fail "compose: 順序 $n1 $n2 $n4 $n5"
  cat="$(grep ' concat ' "$LOG" | head -n 1)"
  has "$cat" "-safe 0" && has "$cat" "-c copy" && pass "compose: 結合は -f concat -safe 0 ... -c copy" || fail "compose: 結合 $cat"
  [ "$(grep -c "^file '" "$D/build/concat.txt")" = "4" ] && pass "compose: concat.txt に 4 件" || fail "compose: concat.txt $(cat "$D/build/concat.txt")"
  grep -qF "dry'\\''s" "$D/build/concat.txt" && pass "compose: concat.txt の ' は '\\'' にエスケープされる" || fail "compose: concat.txt のエスケープ $(head -n 1 "$D/build/concat.txt")"
  [ -f "$D/release-video.mp4" ] && [ ! -e "$D/build/concat-part.mp4" ] && pass "compose: 出力ができ、一時ファイルは残らない" || fail "compose: 出力"
  [ "$(H get "$D/build/manifest.json" 'd["over"]')" = "False" ] && [ "$(H get "$D/build/manifest.json" 'len(d["sha"]) == 64 and len(d["content"]) == 64')" = "True" ] && pass "compose: build/manifest.json に sha・content・over: false" || fail "compose: manifest $(cat "$D/build/manifest.json")"
  sc scenes.py status --dir "$D"
  stage_line compose | grep -q done && [ "$(last_line "$W/out")" = "next: none" ] && pass "compose: 書いた manifest を status が done と読む（全段 done・next: none）" || fail "compose: status compose=$(stage_line compose) last=$(last_line "$W/out")"
  # AC-17: 合成の後で clips を撮り直して mark → compose が stale
  sc scenes.py begin --dir "$D" --stage record --id 2-1
  printf 'retake-2-1' > "$D/clips/2-1.webm"
  sc scenes.py mark --dir "$D" --stage record --id 2-1
  sc scenes.py status --dir "$D"
  stage_line compose | grep -q stale && pass "compose(AC-17): 合成の後に撮り直して mark すると compose が stale" || fail "compose(AC-17): $(stage_line compose)"

  # --- 動くカード: 録画と同じ「-i <mp4> + tpad」の枝。静止カードは -loop 1 のまま（AC-5）
  mk_motion_prereq() { # [scenes.json に当てる python の文]
    new_dir; cp "$FIX_MOTION" "$D/scenes.json"; cp "$FIX_VOICE" "$D/voice.json"; cp "$FIX_SCRIPT" "$D/script.md"
    [ -n "${1:-}" ] && H mut "$D/scenes.json" "$1"
    printf '1.aiff 3.0\n3.aiff 2.0\n2-1.aiff 4.0\n2-1.webm 8.0\n3.mp4 6.0\n' > "$FAKE_DIR/durations"
    sc scenes.py table --dir "$D"; sc scenes.py approve --dir "$D"
    sc voice.py synth --dir "$D"
    sc render.py overlay --dir "$D"; sc scenes.py session --dir "$D"
    sc scenes.py begin --dir "$D" --stage record --id 2-1
    mkdir -p "$D/clips"; printf 'webm' > "$D/clips/2-1.webm"
    sc scenes.py mark --dir "$D" --stage record --id 2-1
    sc render.py card --dir "$D"
    sc scenes.py begin --dir "$D" --stage cards --id 1; H png "$D/cards/1.png" 1920 1080 png-1
    sc scenes.py mark --dir "$D" --stage cards --id 1
    sc scenes.py begin --dir "$D" --stage cards --id 3; printf 'mp4-3' > "$D/cards/3.mp4"
    sc scenes.py mark --dir "$D" --stage cards --id 3
    [ "$rc" -eq 0 ] || echo "mk_motion_prereq: mark 失敗 $(cat "$W/err")" >&2
  }
  scene_line() { awk -v h="# シーン $1" 'p{print; exit} $0==h{p=1}' "$W/out"; }
  first_input() { "$HPY" -c 'import shlex, sys; w = shlex.split(sys.argv[1]); print(w[w.index("-i") + 1])' "$1"; }
  mk_motion_prereq
  sc compose.py --dir "$D" --dry-run
  L3="$(scene_line 3)"; L1="$(scene_line 1)"
  if [ "$rc" -eq 0 ] && [ "$(first_input "$L3")" = "$D/cards/3.mp4" ] && has "$L3" "tpad=stop_mode=clone:stop_duration=0.500" && has "$L3" "-t 6.500" && ! has "$L3" "-loop"; then
    pass "compose(動く): 動くカードは -i cards/3.mp4 と tpad（max(声 2.0, 映像 6.0) + gap − 映像 = 0.500）・-t 6.500・-loop なし"
  else
    fail "compose(動く): rc=${rc} $(head -c 200 "$W/err") L3=$L3"
  fi
  has "$L1" "-loop 1" && [ "$(first_input "$L1")" = "$D/cards/1.png" ] && ! has "$L1" "tpad" && pass "compose(動く): 同じ台本の静止カードは -loop 1 の png のまま" || fail "compose(動く): 静止カード L1=$L1"
  mk_motion_prereq 'd["scenes"][1]["narr"] = ""'
  sc compose.py --dir "$D" --dry-run
  L3="$(scene_line 3)"
  if [ "$rc" -eq 0 ] && has "$L3" "tpad=stop_mode=clone:stop_duration=2.500" && has "$L3" "-t 8.500" && has "$L3" "anullsrc"; then
    pass "compose(動く): 無音で seconds（8）が映像（6.0）より長ければ stop_duration は seconds + gap − 映像（2.500）"
  else
    fail "compose(動く): 無音 rc=${rc} $(head -c 200 "$W/err") L3=$L3"
  fi
  printf '%s' "$FAKE_DURS" > "$FAKE_DIR/durations"

  # --- steps を直した後の再開（AC-10）: next が script → 再承認で cards → 撮り直して mark で compose。時間割はずっと新しい steps
  mk_motion_prereq
  sc scenes.py status --dir "$D"
  [ "$(last_line "$W/out")" = "next: compose" ] && pass "再開(動く): 前の段が揃うと next: compose" || fail "再開(動く): 初め $(tr '\n' ' ' < "$W/out")"
  H mut "$D/scenes.json" 'd["scenes"][1]["card"]["steps"][-1]["dur"] = 1.0'
  sc scenes.py status --dir "$D"
  [ "$(last_line "$W/out")" = "next: script" ] && stage_line script | grep -q stale && pass "再開(動く): mark の後に steps を直すと script が stale・next: script" || fail "再開(動く): 直した後 $(tr '\n' ' ' < "$W/out")"
  L="$(tl_line 3)"; [ "${L%% *}" = "$(pyval '199/30')" ] && pass "再開(動く): 再承認の前から時間割は新しい steps の長さ（終了 6.6 秒 → 199/30）" || fail "再開(動く): 時間割 $L"
  sc scenes.py table --dir "$D"; sc scenes.py approve --dir "$D"
  sc scenes.py status --dir "$D"
  if [ "$(last_line "$W/out")" = "next: cards" ] && stage_line cards | grep -q 'stale.*3' && stage_line voice | grep -q done; then pass "再開(動く): table → approve の後は next: cards（3 が stale・voice は done）"; else fail "再開(動く): 再承認の後 $(tr '\n' ' ' < "$W/out")"; fi
  L="$(tl_line 3)"; [ "${L%% *}" = "$(pyval '199/30')" ] && pass "再開(動く): 撮り直すまで時間割は新しい steps の長さ（古い記録の 6.0 を使わない）" || fail "再開(動く): 撮り直す前 $L"
  printf '1.aiff 3.0\n3.aiff 2.0\n2-1.aiff 4.0\n2-1.webm 8.0\n3.mp4 6.6\n' > "$FAKE_DIR/durations"
  sc render.py card --dir "$D"
  sc scenes.py begin --dir "$D" --stage cards --id 3; printf 'mp4-3b' > "$D/cards/3.mp4"
  sc scenes.py mark --dir "$D" --stage cards --id 3
  sc scenes.py status --dir "$D"
  L="$(tl_line 3)"
  [ "$(last_line "$W/out")" = "next: compose" ] && [ "${L%% *}" = "6.6" ] && pass "再開(動く): 撮り直して mark すると next: compose・時間割は記録の長さ（6.6）" || fail "再開(動く): 撮り直した後 $(last_line "$W/out") $L"
  printf '%s' "$FAKE_DURS" > "$FAKE_DIR/durations"

  # --- --out と --dry-run
  mk_prereq; rm -f "$FAKE_DIR/ffmpeg.log"
  sc compose.py --dir "$D" --dry-run
  if [ "$rc" -eq 0 ] && [ ! -s "$FAKE_DIR/ffmpeg.log" ] && [ ! -e "$D/build" ] && grep -q 'ffmpeg' "$W/out"; then pass "compose --dry-run: ffmpeg を呼ばず、引数を表示するだけで何も作らない"; else fail "compose --dry-run: rc=${rc} build=$([ -e "$D/build" ] && echo 有 || echo 無)"; fi
  sc compose.py --dir "$D" --out final.mp4
  if [ "$rc" -eq 0 ] && [ -f "$D/final.mp4" ] && [ "$(H get "$D/build/manifest.json" 'd["file"]')" = "final.mp4" ]; then pass "compose --out: 出力名を変えられ、manifest に記録される"; else fail "compose --out rc=${rc}"; fi
  sc scenes.py status --dir "$D"
  stage_line compose | grep -q done && pass "compose --out: status が出力名を manifest から読んで done" || fail "compose --out: status $(stage_line compose)"

  # --- ffmpeg の失敗: exit 3・途中の出力を残さない
  mk_prereq; rm -f "$FAKE_DIR/ffmpeg.log"
  ENVP=(FAKE_FFMPEG_FAIL=concat)
  sc compose.py --dir "$D"
  ENVP=()
  if [ "$rc" -eq 3 ] && [ ! -e "$D/release-video.mp4" ] && [ ! -e "$D/build/concat-part.mp4" ] && [ ! -e "$D/build/manifest.json" ]; then pass "compose: ffmpeg が失敗したら exit 3・途中の出力も manifest も残さない"; else fail "compose: ffmpeg 失敗 rc=${rc} $(ls "$D" "$D/build" 2>&1 | tr '\n' ' ')"; fi
  sc scenes.py status --dir "$D"
  stage_line compose | grep -q done && fail "compose: 失敗なのに done" || pass "compose: 失敗の後 status の compose は done でない"

  # --- 長さの超過（AC-18）
  mk_prereq
  set_out_dur 130.0
  sc compose.py --dir "$D"
  if [ "$rc" -eq 0 ] && grep -q '^over: 10.0$' "$W/out" && [ "$(H get "$D/build/manifest.json" 'd["over"]')" = "True" ]; then pass "compose(AC-18): 出力が max_seconds を超えたら exit 0 で over: 10.0・manifest に over: true"; else fail "compose(AC-18): rc=${rc} $(cat "$W/out") $(cat "$D/build/manifest.json" 2>/dev/null)"; fi
  sc scenes.py status --dir "$D"
  stage_line compose | grep -q over && ! stage_line compose | grep -q done && [ "$(last_line "$W/out")" = "next: compose" ] && pass "compose(AC-18): status の compose は over（done にならない）・next: compose" || fail "compose(AC-18): status $(stage_line compose) last=$(last_line "$W/out")"
  printf '%s' "$FAKE_DURS" > "$FAKE_DIR/durations"

  # --- 実物の ffmpeg・ffprobe で、同じ形にしたシーンを -c copy で結合できる（偽では捕まらない綴りの誤りを見る）
  real_ffmpeg_suite
}

real_ffmpeg_suite() {
  local RF RP
  RF="$(command -v ffmpeg 2>/dev/null)"; RP="$(command -v ffprobe 2>/dev/null)"
  if [ -z "$RF" ] || [ -z "$RP" ] || ! "$RF" -hide_banner -encoders 2>/dev/null | grep -q libx264; then
    skip "compose(実物): ffmpeg・ffprobe・libx264 が無いので実物での結合を確かめていない"
    return
  fi
  local PORT
  PORT="$(start_server vv2 normal)"
  [ -n "$PORT" ] || { fail "compose(実物): 偽のエンジンを起動できない"; return; }
  new_dir
  "$HPY" - "$D/scenes.json" <<'PY'
import json, sys
sc = lambda i, kind, narr, **kw: dict({"id": i, "section": "demo", "kind": kind, "seconds": 1, "screen": "s", "telop": "t", "narr": narr}, **kw)
d = {"version": 1, "title": "t", "max_seconds": 60, "gap_seconds": 0.5, "scenes": [
    sc("1", "card", "あ", card={"lines": ["x"]}),
    sc("2", "record", "い"),
    sc("3", "record", ""),
]}
json.dump(d, open(sys.argv[1], "w", encoding="utf-8"), ensure_ascii=False)
PY
  cp "$VOICE_VV" "$D/voice.json"; H mut "$D/voice.json" 'd["speed"] = 1.0; d["pause_scale"] = 1.0'
  cp "$FIX_SCRIPT" "$D/script.md"
  mkdir -p "$D/clips" "$D/cards"
  # 実物の素材: カードの png、録画に見立てた H.264 の動画（拡張子は webm のまま。ffmpeg は中身で読む）
  "$RF" -v error -y -f lavfi -i color=c=blue:s=1920x1080 -frames:v 1 "$D/cards/1.png"
  "$RF" -v error -y -f lavfi -i color=c=red:s=640x360:d=1 -c:v libx264 -pix_fmt yuv420p -f mp4 "$D/clips/2.webm"
  "$RF" -v error -y -f lavfi -i color=c=green:s=1280x720:d=1 -c:v libx264 -pix_fmt yuv420p -f mp4 "$D/clips/3.webm"
  local R=0
  real() { env PATH="$PATH" "$PY" "$S/$1" "${@:2}" > "$W/out" 2> "$W/err"; rc=$?; }
  real scenes.py table --dir "$D"; real scenes.py approve --dir "$D"
  real voice.py synth --dir "$D" --engine-url "http://127.0.0.1:$PORT"
  [ "$rc" -eq 0 ] || R=1
  # 素材は実際の手順（overlay → session → begin、card → begin）を通してから置き直す（begin が古い素材を消すので退避しておく）
  mkdir -p "$W/real-keep"; cp "$D/cards/1.png" "$D/clips/2.webm" "$D/clips/3.webm" "$W/real-keep/"
  real render.py overlay --dir "$D"; [ "$rc" -eq 0 ] || R=1
  real scenes.py session --dir "$D"; [ "$rc" -eq 0 ] || R=1
  real render.py card --dir "$D"; [ "$rc" -eq 0 ] || R=1
  for x in "record 2" "record 3" "cards 1"; do set -- $x; real scenes.py begin --dir "$D" --stage "$1" --id "$2"; [ "$rc" -eq 0 ] || R=1; done
  cp "$W/real-keep/1.png" "$D/cards/1.png"; cp "$W/real-keep/2.webm" "$W/real-keep/3.webm" "$D/clips/"
  real scenes.py mark --dir "$D" --stage record --id 2; [ "$rc" -eq 0 ] || R=1
  real scenes.py mark --dir "$D" --stage record --id 3; [ "$rc" -eq 0 ] || R=1
  real scenes.py mark --dir "$D" --stage cards --id 1; [ "$rc" -eq 0 ] || R=1
  if [ "$R" -ne 0 ]; then fail "compose(実物): 前の段の準備に失敗 $(head -c 200 "$W/err")"; stop_servers; return; fi
  real compose.py --dir "$D"
  if [ "$rc" -ne 0 ]; then fail "compose(実物): ffmpeg での合成に失敗 rc=${rc} $(head -c 300 "$W/err")"; stop_servers; return; fi
  pass "compose(実物): 実際の ffmpeg で card・record・無音の 3 種を同じ形にして結合できた"
  local info
  info="$("$RP" -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 "$D/release-video.mp4" 2>&1)"
  [ "$info" = "1920,1080" ] && pass "compose(実物): 出力は 1920×1080" || fail "compose(実物): 解像度 $info"
  "$RP" -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$D/release-video.mp4" 2>&1 | grep -q aac && pass "compose(実物): 音声のストリーム（aac）がある" || fail "compose(実物): 音声が無い"
  local dur
  dur="$("$RP" -v error -show_entries format=duration -of default=nw=1:nk=1 "$D/release-video.mp4")"
  if awk -v d="$dur" 'BEGIN {exit !(d > 6.0 && d < 7.0)}'; then pass "compose(実物): 長さ（${dur} 秒）が時間割の合計（2.5 + 2.5 + 1.5 = 6.5）に近い"; else fail "compose(実物): 長さ ${dur}（期待 6.5 前後）"; fi

  # --- 動くカード: 実物の ffmpeg で encode → mark → compose（コマは ffmpeg の testsrc で作る。毎コマ絵が違う）
  # 無音・seconds 2・動き 1.0 秒（31 コマ）→ 長さ max(2, 31/30) + 0.5 = 2.5。最後のコマが tpad で 2.5 秒の終わりまで延びる
  new_dir
  "$HPY" - "$D/scenes.json" <<'PY'
import json, sys
d = {"version": 1, "title": "t", "max_seconds": 60, "gap_seconds": 0.5, "scenes": [
    {"id": "4", "section": "demo", "kind": "card", "seconds": 2, "screen": "s", "telop": "t", "narr": "",
     "card": {"lines": ["y"], "steps": [{"do": "show", "id": "lines.1", "at": 0, "dur": 1.0}]}},
]}
json.dump(d, open(sys.argv[1], "w", encoding="utf-8"), ensure_ascii=False)
PY
  cp "$VOICE_VV" "$D/voice.json"; cp "$FIX_SCRIPT" "$D/script.md"
  R=0
  real scenes.py table --dir "$D"; real scenes.py approve --dir "$D"
  real voice.py synth --dir "$D" --engine-url "http://127.0.0.1:$PORT"; [ "$rc" -eq 0 ] || R=1
  real render.py card --dir "$D"; [ "$rc" -eq 0 ] || R=1
  real scenes.py begin --dir "$D" --stage cards --id 4; [ "$rc" -eq 0 ] || R=1
  mkdir -p "$D/cards/4.frames"
  "$RF" -v error -y -f lavfi -i testsrc=size=1920x1080:rate=30 -frames:v 31 -start_number 0 "$D/cards/4.frames/%05d.jpg"
  real render.py encode --dir "$D" --id 4; [ "$rc" -eq 0 ] || R=1
  real scenes.py mark --dir "$D" --stage cards --id 4; [ "$rc" -eq 0 ] || R=1
  if [ "$R" -ne 0 ]; then fail "compose(実物・動く): 準備に失敗 $(head -c 200 "$W/err")"; stop_servers; return; fi
  local nb
  nb="$("$RP" -v error -count_frames -select_streams v:0 -show_entries stream=nb_read_frames -of csv=p=0 "$D/cards/4.mp4")"
  [ "$nb" = 31 ] && pass "compose(実物・動く): encode した mp4 は 31 コマ（動き 1.0 秒）" || fail "compose(実物・動く): コマ数 $nb"
  real compose.py --dir "$D"
  if [ "$rc" -ne 0 ]; then fail "compose(実物・動く): 合成に失敗 rc=${rc} $(head -c 300 "$W/err")"; stop_servers; return; fi
  dur="$("$RP" -v error -show_entries format=duration -of default=nw=1:nk=1 "$D/release-video.mp4")"
  if awk -v d="$dur" 'BEGIN {exit !(d > 2.4 && d < 2.6)}'; then pass "compose(実物・動く): 長さ（${dur} 秒）が時間割（max(seconds 2, 映像 31/30) + 0.5 = 2.5）と ±0.1 で合う"; else fail "compose(実物・動く): 長さ ${dur}（期待 2.5）"; fi
  # tpad で延びた区間（t=2.3）のコマは最後のコマ（t=1.0）と同じ絵、最初のコマ（t=0）とは違う絵
  psnr() { "$RF" -hide_banner -ss "$1" -i "$D/release-video.mp4" -ss "$2" -i "$D/release-video.mp4" -frames:v 1 -lavfi psnr -f null - 2>&1 | sed -nE 's/.*average:([0-9.inf]+).*/\1/p' | head -n 1; }
  local same diff
  same="$(psnr 2.3 1.0)"; diff="$(psnr 2.3 0.0)"
  if awk -v a="$same" -v b="$diff" 'BEGIN {exit !((a == "inf" || a + 0 >= 40) && b != "inf" && b + 0 < 40)}'; then
    pass "compose(実物・動く): 延びた区間（t=2.3）は最後のコマと同じ絵（PSNR ${same}）で、最初のコマとは違う（PSNR ${diff}）"
  else
    fail "compose(実物・動く): tpad の延び same=${same} diff=${diff}"
  fi
  stop_servers
}

# ================================================================ 実物のブラウザ（playwright-cli・headless）で撮る
# 描画エンジンの振る舞い（6 語・最後のコマ・決定論・ラベル・取り違えの検査）はブラウザの無い層では見られないので、ここだけが持つ。
# 状態は描画そのもの（style・transform・textContent・SVG の属性）を page.evaluate で読む（テスト専用の口は足さない）
BR_PROBE="$BASE/br_probe.py"
cat > "$BR_PROBE" <<'PY'
import json, sys
# br_probe.py <url> <out.js> <[[t, 式], …] の JSON>: ページを開き、各 t で RV.render(t) の後に式（ページの中で評価）の値を文字列で返す JS を書く
url, out, qs = sys.argv[1], sys.argv[2], sys.argv[3]
js = """async page => {
  await page.setViewportSize({width: 1920, height: 1080});
  await page.goto(%s);
  await page.waitForFunction(() => window.RV && window.RV.ready, null, {timeout: 30000});
  const out = [];
  for (const q of %s) out.push(await page.evaluate(([t, ex]) => { window.RV.render(t); return String(eval(ex)); }, q));
  return JSON.stringify(out);
}
""" % (json.dumps(url, ensure_ascii=True), json.dumps(json.loads(qs), ensure_ascii=True))
open(out, "w", encoding="utf-8").write(js)
PY
BR_RESULT="$BASE/br_result.py"
cat > "$BR_RESULT" <<'PY'
import json, sys
# br_result.py <run-code の出力>: 「### Result」の次の行（JSON 文字列）を読み、中の JSON を 1 行で出す。無ければ exit 1
lines = open(sys.argv[1], encoding="utf-8").read().split("\n")
for i, l in enumerate(lines):
    if l.strip() == "### Result" and i + 1 < len(lines):
        print(json.dumps(json.loads(json.loads(lines[i + 1])), ensure_ascii=False))
        sys.exit(0)
sys.exit(1)
PY

ONESHOT="$BASE/oneshot_server.py"
cat > "$ONESHOT" <<'PY'
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
# oneshot_server.py <port> <1 回目の html> <2 回目以降の html> <log>: /3.html の 1 回目だけ別の html を返す。no-store でキャッシュさせない
port, first, rest, log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
hits = [0]


class H(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/3.html":
            hits[0] += 1
            open(log, "a").write("GET /3.html\n")
            body = open(first if hits[0] == 1 else rest, "rb").read()
        elif self.path == "/ping":
            body = b"ok"
        else:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


HTTPServer(("127.0.0.1", port), H).serve_forever()
PY

real_browser_suite() {
  if ! command -v playwright-cli >/dev/null 2>&1; then
    skip "ブラウザ(実物): playwright-cli が無いので描画エンジンを確かめていない"
    return
  fi
  local SES PORT PORT2 PORT3 r
  SES="rvtest-$(basename "$REPO_ROOT")-$$"
  new_dir; cp "$FIX_MOTION" "$D/scenes.json"
  "$HPY" - "$D/scenes.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
base = {"section": "value", "kind": "card", "seconds": 3, "screen": "s", "telop": "t", "narr": ""}
def card(sid, **c):
    d["scenes"].append(dict(base, id=sid, card=dict({"lines": ["本文"]}, **c)))
g = {"cols": 4, "rows": 2}
# 6: hide と move（矢印の端点が追従する）
card("6", grid=g, nodes=[{"id": "a", "label": "A", "at": [0, 0]}, {"id": "b", "label": "B", "at": [2, 0]}],
     edges=[{"id": "ab", "from": "a", "to": "b"}],
     steps=[{"do": "move", "id": "b", "to": [3, 1], "at": 0, "dur": 1}, {"do": "hide", "id": "a", "at": 1, "dur": 0.5}])
# 7: 終了が 30fps の境目に乗らない（0.01 + 1.0）
card("7", grid=g, nodes=[{"id": "a", "label": "A", "at": [0, 0]}],
     steps=[{"do": "hide", "id": "a", "at": 0.01, "dur": 1.0}])
long = "あ" * 30
# 8・9: 下限 24px・2 行でも入らないラベル（動くカードと静止の図）
card("8", grid=g, nodes=[{"id": "x", "label": long, "at": [1, 1]}], steps=[{"do": "show", "id": "x", "at": 0, "dur": 0.2}])
card("9", grid=g, nodes=[{"id": "x", "label": long, "at": [1, 1]}])
# 10: script を抜けようとするラベル（静止の図）
card("10", grid=g, nodes=[{"id": "x", "label": "</script><b>&", "at": [1, 1]}])
# 11: id が Object.prototype のキーの名前の箱・矢印（show を持たないので最初から見える）
card("11", grid=g, nodes=[{"id": "constructor", "label": "C", "at": [0, 0]}, {"id": "toString", "label": "T", "at": [2, 0]},
                          {"id": "x", "label": "X", "at": [1, 1]}],
     edges=[{"id": "valueOf", "from": "constructor", "to": "toString"}],
     steps=[{"do": "show", "id": "x", "at": 0, "dur": 0.5}])
# 12: flow が最後の step（最後のコマは flow の終わりちょうど）
card("12", grid=g, nodes=[{"id": "a", "label": "A", "at": [0, 0]}, {"id": "b", "label": "B", "at": [2, 0]}],
     edges=[{"id": "ab", "from": "a", "to": "b"}],
     steps=[{"do": "flow", "id": "ab", "at": 0, "dur": 1}])
# 13: emph を本文（kicker・lines.1）・矢印・箱に当てる
card("13", kicker="見出し", grid=g, nodes=[{"id": "a", "label": "A", "at": [0, 0]}, {"id": "b", "label": "B", "at": [2, 0]}],
     edges=[{"id": "ab", "from": "a", "to": "b"}],
     steps=[{"do": "emph", "id": i, "at": 0, "dur": 1} for i in ("kicker", "lines.1", "ab", "b")])
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False)
PY
  sc scenes.py validate --dir "$D"
  [ "$rc" -eq 0 ] || { fail "ブラウザ(実物): fixture が validate を通らない $(head -c 200 "$W/err")"; return; }
  sc render.py card --dir "$D"
  PORT="$(closed_port)"
  "$HPY" -m http.server --bind 127.0.0.1 --directory "$D/cards" "$PORT" > /dev/null 2>&1 &
  echo "$!" >> "$SERVER_PIDFILE"
  # 取り違えの検査用: 別の作業ディレクトリ（同じ id 3 で中身が違う html）を配るサーバー
  local D2="$W/other-cards"
  mkdir -p "$D2"; cp "$FIX_MOTION" "$D2/scenes.json"
  H mut "$D2/scenes.json" 'd["scenes"][1]["card"]["kicker"] = "別の作業ディレクトリ"'
  sc render.py card --dir "$D2"
  PORT2="$(closed_port)"
  PORT3="$(closed_port)"
  "$HPY" -m http.server --bind 127.0.0.1 --directory "$D2/cards" "$PORT2" > /dev/null 2>&1 &
  echo "$!" >> "$SERVER_PIDFILE"
  "$HPY" - "$PORT" "$PORT2" <<'PY'
import sys, time, urllib.request
for port in sys.argv[1:]:
    for _ in range(100):
        try:
            urllib.request.urlopen("http://127.0.0.1:%s/1.html" % port, timeout=1).read()
            break
        except Exception:
            time.sleep(0.1)
PY
  # playwright-cli は cwd に .playwright-cli/ を作るので、作業用のディレクトリで回す。headless（--headed を付けない）
  pc() { (cd "$W" && playwright-cli "-s=$SES" "$@") > "$W/pc.out" 2>&1; r=$?; }
  BR_SES="$SES"
  pc open
  if [ "$r" -ne 0 ]; then fail "ブラウザ(実物): playwright-cli open に失敗 $(head -c 200 "$W/pc.out")"; close_browser; stop_servers; return; fi
  shoot_run() { # id [port] → $W/pc.out・r・$W/res（Result の JSON）
    sc scenes.py begin --dir "$D" --stage cards --id "$1"
    sc render.py shoot --dir "$D" --id "$1" --port "${2:-$PORT}"
    [ "$rc" -eq 0 ] || { r=99; echo "shoot rc=$rc $(cat "$W/err")" > "$W/pc.out"; return; }
    pc run-code --filename "$(cat "$W/out")"
    "$HPY" "$BR_RESULT" "$W/pc.out" > "$W/res" 2>/dev/null || : > "$W/res"
  }
  ok_shot() { [ "$r" -eq 0 ] && ! grep -q '^### Error' "$W/pc.out" && [ -s "$W/res" ]; }
  # psnr_min A B: ffmpeg の psnr でコマごとに比べ「<コマ数> <最小 PSNR> <そのコマの番号>」を出す（同一のコマは inf）。
  # ffmpeg の失敗・読めない値は出力なしで exit 1（読めないのを通さない）
  psnr_min() {
    rm -f "$W/psnr.log"
    ffmpeg -v error -nostdin -i "$1" -i "$2" -lavfi "[0:v][1:v]psnr=stats_file=$W/psnr.log" -f null - > /dev/null 2> "$W/psnr.err" || return 1
    "$HPY" - "$W/psnr.log" <<'PY'
import sys
rows = []
for line in open(sys.argv[1], encoding="utf-8"):
    if not line.strip():
        continue
    kv = dict(x.split(":", 1) for x in line.split())
    v = kv["psnr_avg"]
    rows.append((float("inf") if v == "inf" else float(v), int(kv["n"]) - 1))
if not rows:
    sys.exit(1)
m = min(rows)
print(len(rows), m[0], m[1])
PY
  }

  # (1)(2) 例のカード: 187 枚・警告 0 件。begin から 2 回撮ると全コマの sha が一致し、先頭と最後は違う
  shoot_run 3
  if ok_shot && [ "$(H get "$W/res" 'd["frames"], d["warnings"]')" = "(187, [])" ] && [ "$(ls "$D/cards/3.frames" | wc -l | tr -d ' ')" = 187 ]; then
    pass "ブラウザ(実物): 例のカードを shoot → run-code で撮ると 187 枚・警告 0 件"
  else
    fail "ブラウザ(実物): 例のカード r=${r} res=$(cat "$W/res") $(grep -A2 '### Error' "$W/pc.out" | head -c 300)"
  fi
  # 決定論は「絵が同じ」で見る。同じ html・同じ t でも jpeg のバイトは揺れる（揺れたコマ同士の PSNR は 63〜67 dB）ので、
  # sha の一致は求めない。同じ理由で、先頭と最後の違いも sha ではなく PSNR が閾値を下回ることで見る
  local ok1=0 n1 n2
  ok_shot && ok1=1
  rm -rf "$W/frames1"; cp -R "$D/cards/3.frames" "$W/frames1"
  shoot_run 3
  n1="$(ls "$W/frames1" | grep -c '\.jpg$')"; n2="$(ls "$D/cards/3.frames" | grep -c '\.jpg$')"
  if ! command -v ffmpeg >/dev/null 2>&1; then
    skip "ブラウザ(実物): ffmpeg が無いので 2 回撮りの決定論を比べていない"
  elif [ "$ok1" = 1 ] && ok_shot && [ "$n1" = 187 ] && [ "$n2" = 187 ]; then
    local same ends
    same="$(psnr_min "$W/frames1/%05d.jpg" "$D/cards/3.frames/%05d.jpg")" || same=""
    ends="$(psnr_min "$W/frames1/00000.jpg" "$W/frames1/00186.jpg")" || ends=""
    if [ -n "$same" ] && [ -n "$ends" ] \
       && "$HPY" -c 'import sys; n, m, _ = sys.argv[1].split(); e = float(sys.argv[2].split()[1]); t = float(sys.argv[3]); sys.exit(0 if n == "187" and float(m) >= t and e < t else 1)' "$same" "$ends" "$DETERMINISM_MIN_PSNR"; then
      pass "ブラウザ(実物): begin から 2 回撮ると全 187 コマの PSNR の最小が ${DETERMINISM_MIN_PSNR} dB 以上（決定論。最小 $(echo "$same" | cut -d' ' -f2) dB）、先頭と最後のコマは ${DETERMINISM_MIN_PSNR} dB 未満（$(echo "$ends" | cut -d' ' -f2) dB）"
    else
      fail "ブラウザ(実物): 決定論 2 回撮りの比較（コマ数 最小 PSNR 番号）=[$same] 先頭と最後=[$ends] 閾値 ${DETERMINISM_MIN_PSNR} $(head -c 200 "$W/psnr.err")"
    fi
  else
    fail "ブラウザ(実物): 決定論 2 回撮りに失敗 ok1=${ok1} r=${r} 枚数 ${n1}/${n2} $(grep -A2 '### Error' "$W/pc.out" | head -c 200)"
  fi
  # (8 の前半) 実物の ffmpeg で encode → mark（187 コマ・1920x1080 の mp4・manifest に duration）
  if command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1; then
    env PATH="$PATH" "$PY" "$S/render.py" encode --dir "$D" --id 3 > "$W/out" 2> "$W/err"; rc=$?
    local nb wh
    nb="$(ffprobe -v error -count_frames -select_streams v:0 -show_entries stream=nb_read_frames -of csv=p=0 "$D/cards/3.mp4" 2>&1)"
    wh="$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 "$D/cards/3.mp4" 2>&1)"
    env PATH="$PATH" "$PY" "$S/scenes.py" mark --dir "$D" --stage cards --id 3 > "$W/out" 2> "$W/err"
    if [ "$rc" -eq 0 ] && [ "$nb" = 187 ] && [ "$wh" = "1920,1080" ] && [ "$(H get "$D/cards/manifest.json" 'd["3"]["file"]')" = "3.mp4" ] \
       && "$HPY" -c 'import json,sys; d=json.load(open(sys.argv[1]))["3"]["duration"]; sys.exit(0 if abs(d - 187/30) < 0.05 else 1)' "$D/cards/manifest.json"; then
      pass "ブラウザ(実物): 実物の ffmpeg で encode → mark すると cards/3.mp4 は 1920x1080・187 コマで、manifest に file: 3.mp4 と duration（約 187/30 秒）"
    else
      fail "ブラウザ(実物): encode → mark rc=${rc} nb=$nb wh=$wh $(head -c 200 "$W/err")"
    fi
  else
    skip "ブラウザ(実物): ffmpeg が無いので撮ったコマの encode を確かめていない"
  fi

  # (3)(4) 6 語の状態と最後のコマ（期待値は台本と配置の仕様から: 格子 4×2・領域 x 160〜1760・y 440〜980・箱 240×120）
  probe() { # id '[[t, 式], …]' → $W/res に値の配列
    "$HPY" "$BR_PROBE" "http://127.0.0.1:$PORT/$1.html" "$W/probe.js" "$2"
    pc run-code --filename "$W/probe.js"
    "$HPY" "$BR_RESULT" "$W/pc.out" > "$W/res" 2>/dev/null || : > "$W/res"
  }
  q_op="document.querySelector('[data-rv=form]').style.opacity"
  probe 3 "[[1.1, \"$q_op\"], [1.6, \"$q_op\"],
    [5.3, \"document.querySelector('[data-rv=team]').style.borderColor\"], [5.9, \"document.querySelector('[data-rv=team]').style.borderColor\"],
    [5.0, \"document.querySelector('[data-rv=route] .rv-l').textContent\"], [6.2, \"document.querySelector('[data-rv=route] .rv-l').textContent\"],
    [3.4, \"(() => { const c = document.querySelectorAll('circle')[0], l = document.querySelector('[data-rv=e1] line'); return [c.getAttribute('cx') - l.getAttribute('x1'), c.getAttribute('cy') - l.getAttribute('y1')].map(v => Math.round(v)).join(',') + ':' + c.parentNode.style.opacity; })()\"],
    [5.39, \"(() => { const c = document.querySelectorAll('circle')[0], tip = document.querySelector('[data-rv=e2] polygon').getAttribute('points').split(' ')[0].split(','); return [c.getAttribute('cx') - tip[0], c.getAttribute('cy') - tip[1]].map(v => Math.round(v)).join(',') + ':' + c.parentNode.style.opacity; })()\"],
    [5.4, \"document.querySelectorAll('circle')[0].parentNode.style.opacity\"],
    [5.5, \"document.querySelectorAll('circle')[0].parentNode.style.opacity\"]]"
  if [ "$(cat "$W/res")" = '["0", "1", "rgb(95, 211, 230)", "rgb(255, 209, 102)", "振り分け", "振り分け済み", "0,0:1", "0,0:1", "0", "0"]' ]; then
    pass "ブラウザ(実物): show（form が t=1.1 で 0・1.6 で 1）・emph（team の枠が 5.9 で強調色）・text（route が 6.2 で「振り分け済み」）・flow（点が 3.4 で e1 の始点・5.39 で e2 の終点、終わりの 5.4 ちょうどとその後は消える）"
  else
    fail "ブラウザ(実物): 6 語(例のカード) $(cat "$W/res") $(grep -A2 '### Error' "$W/pc.out" | head -c 300)"
  fi
  # move: b は [2,0] の中心 (1160, 575) から [3,1] の中心 (1560, 845) へ。矢印の先は b の縁 (1040, 575) → (1440, 818)
  q_b="document.querySelector('[data-rv=b]').style.transform"
  q_tip="document.querySelector('[data-rv=ab] polygon').getAttribute('points').split(' ')[0].split(',').map(v => Math.round(v)).join(',')"
  q_a="document.querySelector('[data-rv=a]').style.opacity"
  probe 6 "[[0, \"$q_b\"], [1, \"$q_b\"], [0, \"$q_tip\"], [1, \"$q_tip\"], [0.9, \"$q_a\"], [1.5, \"$q_a\"]]"
  if [ "$(cat "$W/res")" = '["translate(1040px, 515px) scale(1)", "translate(1440px, 785px) scale(1)", "1040,575", "1440,818", "1", "0"]' ]; then
    pass "ブラウザ(実物): move（b が [2,0] から [3,1] へ移り、矢印の先が b の縁に追従）・hide（a が 1.5 で 0）"
  else
    fail "ブラウザ(実物): move・hide $(cat "$W/res") $(grep -A2 '### Error' "$W/pc.out" | head -c 300)"
  fi
  # regression: 配列の flow は継ぎ目で飛ばない。例のカードの経路（e1 480〜840・箱 route の中・e2 1080〜1440、全長 960px）を 2 秒で進むので、
  # easeInOutCubic の最大の傾き 3 で 1440px/秒・0.05 秒で 72px。継ぎ目で箱の幅（240px）を一度に飛ぶと 100px を超える
  probe 3 "$("$HPY" -c 'import json; print(json.dumps([[round(3.4 + 0.05 * i, 2), "Number(document.querySelectorAll(\"circle\")[0].getAttribute(\"cx\"))"] for i in range(40)]))')"
  if "$HPY" -c 'import json,sys; v=[float(x) for x in json.load(open(sys.argv[1]))]; d=max(abs(b-a) for a,b in zip(v,v[1:])); print(round(d, 1)); sys.exit(0 if len(v)==40 and d < 100 and v[-1] > 1400 else 1)' "$W/res" > "$W/flowd" 2>&1; then
    pass "ブラウザ(実物): 配列の flow は継ぎ目で飛ばない（0.05 秒ごとの点の移動の最大 $(cat "$W/flowd")px < 100px）"
  else
    fail "ブラウザ(実物): flow の継ぎ目 最大の移動=$(head -c 200 "$W/flowd") $(head -c 300 "$W/res")"
  fi
  # regression: flow が最後の step のとき、最後のコマ（終わりちょうど）に点を残さない
  probe 12 "[[0.5, \"document.querySelectorAll('circle')[0].parentNode.style.opacity\"], [1.0, \"document.querySelectorAll('circle')[0].parentNode.style.opacity\"]]"
  [ "$(cat "$W/res")" = '["1", "0"]' ] && pass "ブラウザ(実物): flow が最後の step でも、最後のコマ（終わりちょうど）では点が消える" || fail "ブラウザ(実物): flow の最後のコマ $(cat "$W/res")"
  # regression: id が Object.prototype のキーの名前でも、show の無い箱・矢印は最初から見える
  probe 11 "[[0, \"document.querySelector('[data-rv=constructor]').style.opacity\"], [0, \"document.querySelector('[data-rv=toString]').style.opacity\"], [0, \"document.querySelector('g[data-rv=valueOf]').style.opacity\"], [0, \"document.querySelector('[data-rv=x]').style.opacity\"]]"
  [ "$(cat "$W/res")" = '["1", "1", "1", "0"]' ] && pass "ブラウザ(実物): id が constructor・toString・valueOf の箱・矢印も、show が無ければ最初から見える（show のある x は 0）" || fail "ブラウザ(実物): 継承のキーの id $(cat "$W/res") $(grep -A2 '### Error' "$W/pc.out" | head -c 300)"
  # regression: emph はすべての対象を拡大する（拡大率 1 + 0.12 × パルス。t=0.5 が頂点）。矢印の先は拡大した箱の縁（b の中心 x 1160 − 120 × 1.12 = 1025.6）
  q13="[document.querySelector('[data-rv=kicker]').style.transform, document.querySelectorAll('.m span')[0].style.transform, Math.round(Number(document.querySelector('[data-rv=ab] line').getAttribute('stroke-width')) * 100) / 100, Math.round(Number(document.querySelector('[data-rv=ab] polygon').getAttribute('points').split(' ')[0].split(',')[0])), document.querySelector('[data-rv=b]').style.transform, document.querySelector('[data-rv=kicker]').style.color].join('|')"
  probe 13 "[[0.5, \"$q13\"], [1, \"$q13\"]]"
  [ "$(cat "$W/res")" = '["scale(1.12)|scale(1.12)|6.72|1026|translate(1040px, 515px) scale(1.12)|rgb(255, 209, 102)", "scale(1)|scale(1)|6|1040|translate(1040px, 515px) scale(1)|rgb(255, 209, 102)"]' ] && pass "ブラウザ(実物): emph は本文・矢印・箱を t=0.5 で 1.12 倍にし（矢印の先は拡大した箱の縁）、終わった後は 1 倍に戻って強調色のまま" || fail "ブラウザ(実物): emph の拡大 $(cat "$W/res") $(grep -A2 '### Error' "$W/pc.out" | head -c 300)"
  # 終了 0.01 + 1.0 秒の hide: 最後のコマの時刻（at + dur そのもの）で不透明度 0（完了した絵）
  probe 7 "[[$("$HPY" -c 'print(repr(0.01 + 1.0))'), \"document.querySelector('[data-rv=a]').style.opacity\"]]"
  [ "$(cat "$W/res")" = '["0"]' ] && pass "ブラウザ(実物): 終了が 30fps の境目に乗らない（1.01 秒）hide も、最後のコマの時刻で完了した絵（不透明度 0）" || fail "ブラウザ(実物): 最後のコマ $(cat "$W/res")"

  # (5) 長いラベル: 動くカード・静止の図のどちらも、D-7 の文言の警告が 1 件ずつ出て撮影は成功する
  for id in 8 9; do
    shoot_run "$id"
    if ok_shot && "$HPY" - "$W/res" "$id" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
w = d["warnings"]
pat = r"^%s/x: ラベル「あ{30}」を (\d+) 字で切った（下限 24px・2 行）$" % sys.argv[2]
sys.exit(0 if len(w) == 1 and re.match(pat, w[0]) and 0 < int(re.match(pat, w[0]).group(1)) < 30 else 1)
PY
    then pass "ブラウザ(実物): 全角 30 字のラベル（id ${id}）は撮影が成功し、警告に「<id>/x: ラベル「…」を N 字で切った（下限 24px・2 行）」が 1 件"; else fail "ブラウザ(実物): 長いラベル（id ${id}）r=${r} res=$(cat "$W/res" | head -c 300)"; fi
  done
  probe 9 "[[0, \"document.querySelector('[data-rv=x] .rv-l').textContent\"]]"
  "$HPY" -c 'import json,re,sys; v=json.load(open(sys.argv[1]))[0]; sys.exit(0 if re.match("^あ+…$", v) and len(v) < 31 else 1)' "$W/res" 2>/dev/null && pass "ブラウザ(実物): 切ったラベルは元の文字の先頭と「…」で描かれる" || fail "ブラウザ(実物): 切ったラベル $(cat "$W/res")"
  probe 10 "[[0, \"document.querySelector('[data-rv=x] .rv-l').textContent\"]]"
  [ "$(cat "$W/res")" = '["</script><b>&"]' ] && pass "ブラウザ(実物): </script><b>& のラベルは元の文字のまま描かれる（script を抜けない）" || fail "ブラウザ(実物): 他人の文字列 $(cat "$W/res") $(grep -A2 '### Error' "$W/pc.out" | head -c 300)"

  # (6) 別の作業ディレクトリを配るサーバーの port を渡すと、run-code が ### Error で失敗し、コマを 1 枚も撮らない
  shoot_run 3 "$PORT2"
  if grep -q '^### Error' "$W/pc.out" && grep -qF '対象の html でない' "$W/pc.out" && [ -z "$(ls -A "$D/cards/3.frames" 2>/dev/null)" ]; then
    pass "ブラウザ(実物): 開いたページが対象の html でなければ（別の作業ディレクトリのサーバー）### Error（対象の html でない）で止まり、コマを撮らない"
  else
    fail "ブラウザ(実物): 取り違え r=${r} $(head -c 300 "$W/pc.out") frames=$(ls "$D/cards/3.frames" 2>/dev/null | wc -l)"
  fi
  # regression: 1 回目の要求だけ別の html を返すサーバー（no-store。取り直しはキャッシュでなくサーバーに届き、正しい html を受ける）。
  # 撮るページそのもの（goto の応答）を照合しないと、取り直しが正しいので取り違えたページを撮ってしまう
  : > "$W/oneshot.log"
  "$HPY" "$ONESHOT" "$PORT3" "$D2/cards/3.html" "$D/cards/3.html" "$W/oneshot.log" > /dev/null 2>&1 &
  echo "$!" >> "$SERVER_PIDFILE"
  "$HPY" -c 'import sys, time, urllib.request
for _ in range(100):
    try:
        urllib.request.urlopen("http://127.0.0.1:%s/ping" % sys.argv[1], timeout=1).read()
        break
    except Exception:
        time.sleep(0.1)' "$PORT3"
  shoot_run 3 "$PORT3"
  if grep -q '^### Error' "$W/pc.out" && grep -qF '対象の html でない' "$W/pc.out" && [ -z "$(ls -A "$D/cards/3.frames" 2>/dev/null)" ]; then
    pass "ブラウザ(実物): 1 回目だけ別の html を配るサーバーでも、撮るページそのものを照合して ### Error（対象の html でない）で止まり、コマを撮らない"
  else
    fail "ブラウザ(実物): 1 回だけの取り違え r=${r} 要求 $(grep -c . "$W/oneshot.log") 回 $(head -c 300 "$W/pc.out") frames=$(ls "$D/cards/3.frames" 2>/dev/null | wc -l)"
  fi
  # goto の応答が 404（撮影の JS を作った後に html が無くなった）なら、### Error（応答が取れない）で止まり、コマを撮らない
  sc scenes.py begin --dir "$D" --stage cards --id 3
  sc render.py shoot --dir "$D" --id 3 --port "$PORT"
  local sr=$rc
  if [ "$sr" -eq 0 ]; then
    mv "$D/cards/3.html" "$W/3.html.away"
    pc run-code --filename "$(cat "$W/out")"
    mv "$W/3.html.away" "$D/cards/3.html"
  fi
  if [ "$sr" -eq 0 ] && grep -q '^### Error' "$W/pc.out" && grep -qF '応答が取れない' "$W/pc.out" && [ -z "$(ls -A "$D/cards/3.frames" 2>/dev/null)" ]; then
    pass "ブラウザ(実物): goto の応答が 404 なら ### Error（応答が取れない）で止まり、コマを撮らない"
  else
    fail "ブラウザ(実物): goto の応答が取れない shoot=${sr} r=${r} $(head -c 300 "$W/pc.out") frames=$(ls "$D/cards/3.frames" 2>/dev/null | wc -l)"
  fi
  # (7) 静止の図の png は 1920x1080 で、mark が通る
  shoot_run 9
  if ok_shot && [ "$(H get "$W/res" 'd["frames"]')" = 1 ] && "$HPY" -c 'import struct,sys; h=open(sys.argv[1],"rb").read(24); sys.exit(0 if h[:8]==b"\x89PNG\r\n\x1a\n" and struct.unpack(">II", h[16:24])==(1920,1080) else 1)' "$D/cards/9.png"; then
    sc scenes.py mark --dir "$D" --stage cards --id 9
    assert_rc "ブラウザ(実物): 静止の図の png は 1920x1080 で、mark が通る" 0 "$rc" "$(head -c 200 "$W/err")"
  else
    fail "ブラウザ(実物): 静止の図の png r=${r} res=$(cat "$W/res")"
  fi
  # 今の静止カードも同じ手順（shoot → run-code）で png 1 枚
  shoot_run 1
  if ok_shot && [ "$(H get "$W/res" 'd["frames"], d["warnings"]')" = "(1, [])" ] && [ -s "$D/cards/1.png" ]; then
    sc scenes.py mark --dir "$D" --stage cards --id 1
    assert_rc "ブラウザ(実物): 今の静止カードも shoot → run-code で png 1 枚に撮れ、mark が通る" 0 "$rc" "$(head -c 200 "$W/err")"
  else
    fail "ブラウザ(実物): 静止カード r=${r} res=$(cat "$W/res")"
  fi
  close_browser
  stop_servers
}

run_suite() {
  PY="$1"
  W="$BASE/$(basename "$PY")-$RANDOM"
  mkdir -p "$W"
  FAKE_DIR="$W/fake"
  mkdir -p "$FAKE_DIR"
  LABEL="[$PY] "
  suite_scenes
  suite_render
  suite_timeline
  suite_motion_stage
  suite_voice
  suite_compose
  real_browser_suite
}

# ================================================================ 実行
if [ ! -f "$S/scenes.py" ]; then
  echo "test-release-video.sh: 検査対象が見つからない: $S/scenes.py" >&2
  fail "scenes.py が無い"
fi

PY1="$(command -v python3)"
run_suite "$PY1"
if [ -x /usr/bin/python3 ] && [ "$(readlink -f "$PY1" 2>/dev/null || echo "$PY1")" != "$(readlink -f /usr/bin/python3 2>/dev/null || echo /usr/bin/python3)" ]; then
  run_suite /usr/bin/python3
fi
suite_docs

# テストが起こしたダミーサーバー（fake_server.py・http.server。コマンド行に $BASE を持つ）が残っていない
LABEL=""
stop_servers
LEFT="$(ps -axo pid=,command= | grep -F -- "$BASE" | grep -E 'fake_server\.py|http\.server' || true)"
if [ -z "$LEFT" ]; then
  pass "後片付け: テストが起こしたダミーサーバー（fake_server.py・http.server）が残っていない"
else
  fail "後片付け: ダミーサーバーが残っている $(printf '%s' "$LEFT" | head -n 3 | tr '\n' ' ')"
fi

echo
echo "pass: $pass_count / fail: $fail_count / skip: $skip_count"
[ "$fail_count" -eq 0 ]
