# 台本（scenes.json と script.md）の型

台本の正本は `tmp/release-video/scenes.json`。`script.md` の表は `scenes.py table` が scenes.json から生成する（手で表を直さない）。補助スクリプトの呼び出しは `S=~/.claude/skills/release-video/scripts`（install 後。Codex は `~/.agents/skills/release-video/scripts`。この repo の worktree では `shared/skills/release-video/scripts`）。

## 作業ディレクトリ（`tmp/release-video/`）

| ファイル | 役割 | 書く人 |
|----------|------|--------|
| `script.md` | 台本（人が読む。`type: Video Script`） | Claude（表だけ `table`） |
| `scenes.json` | シーン定義（正本） | Claude |
| `approved.json` | 台本の承認（scenes.json の sha と日付） | `scenes.py approve`（利用者の了承の後） |
| `profile.json` | 解決した設定の写し | 最初のコマンド（`profile.md`） |
| `voice.json` | 選んだ声と規約の確認の記録 | Claude（利用者の答えを写す。`voice.md`） |
| `overlay.js` | 重ね表示（設定を埋め込んだもの） | `render.py overlay` |
| `rec.sh` | 撮影の実行用 | Claude が実行時に生成（`recording.md`） |
| `data-changes.md` | 撮影用データの書き込みの控え | Claude（書き込んだときだけ） |
| `trial/` | 試し読みの音声（公開しない） | `voice.py trial` |
| `audio/` `clips/` `cards/` `build/` | 素材と `manifest.json` | 各段 |
| `clips/<id>.meta` `cards/<id>.meta` | 素材を作る直前の入力の控え（mark が照合して消す） | `scenes.py begin` |
| `cards/<id>.shoot.js` | カードを撮る run-code の JS（URL・html の sha・出力のパス・コマの時刻を埋めたもの） | `render.py shoot` |
| `cards/<id>.frames/` | 動くカードのコマ（`00000.jpg` からの連番。mp4 にしたら消える） | run-code（shoot の JS） |
| `cards/<id>.png` `cards/<id>.mp4` | カードの素材（静止カード・静止の図は png、動くカードは mp4） | run-code・`render.py encode` |
| `clips/session.json` | 撮影用の session に登録した overlay の印 | `scenes.py session` |
| `release-video.mp4` | 出力 | `compose.py` |

終了コード: 0=成功 / 1=入力やデータの誤り（stderr に 1 行）/ 2=引数の誤り / 3=外部コマンド・エンジンの失敗。どのスクリプトも `--dir`（既定 `./tmp/release-video`）と `--profile` を取る。

## 既定の段

設定（`profile.md`）に `talk.sections` が無いときの段。

| id | 内容 | 必須 |
|----|------|------|
| `intro` | 前置き（誰向けか） | |
| `conclusion` | 結論（今まで→これから） | ○ |
| `value` | 価値（ユースケースと課題） | ○ |
| `demo` | デモ | ○ |
| `omit` | 枝葉の省略 | |
| `caveat` | 注意点 | |
| `future` | 今後 | |

## scenes.json（version 1）

```json
{
  "version": 1,
  "title": "<機能名>",
  "max_seconds": 120,
  "gap_seconds": 0.5,
  "scenes": [
    {"id": "1", "section": "intro", "kind": "card", "seconds": 10,
     "screen": "タイトルカード", "telop": "<1 行の要約>",
     "narr": "<ナレーション>", "narr_reading": "<任意。読み上げ用の文>",
     "card": {"kicker": "<小見出し>", "lines": ["<本文 1>", "**<強調>**"], "sub": "<補足>"}},
    {"id": "4-1", "section": "demo", "kind": "record", "seconds": 12,
     "screen": "<画面と操作の説明>", "telop": "<テロップ>", "narr": "<ナレーション>"},
    {"id": "5", "section": "omit", "kind": "omit", "screen": "―", "telop": "<省略した内容>", "narr": ""}
  ]
}
```

- `id`: `^[0-9A-Za-z][0-9A-Za-z_-]{0,31}$`、重複不可（ファイル名に使う）
- `kind`: `card`（カード＋音声）／`record`（録画＋音声）／`omit`（台本の表にだけ出し、動画に入れない）
- `section`: 設定の `talk.sections[].id` のどれか（設定が無ければ上の既定の段）
- `seconds`: 目安の尺（正の数。`omit` 以外は必須）。`narr` が空のシーンは無音でこの尺だけ流す（`record` で `narr` が空なら録画もこの尺だけ撮る）
- `gap_seconds`: 任意。シーンの後ろに足す余白（既定 0.5、0 以上）
- `narr`: 必須（無いときは空文字）。`narr_reading` は任意で、あれば読み上げにそれを使う（整形を当てない）
- `card`: `kind: card` のとき必須（`kicker`・`lines`・`sub`）。`lines` の `**…**` だけが `<b>` になり、ほかの文字はすべてエスケープされる
- 未知のキーは誤り（打ち間違いが黙って無視されるのを防ぐ）。誤りは `scenes.py validate` が場所つきの 1 行で止める（型違い・float にできない巨大な整数も同じ）

### 動くカード・図（`card` の `steps`・`grid`・`nodes`・`edges`）

カードには任意で、時刻で動かす動作（`steps`）と仕組みの図（`grid`・`nodes`・`edges`）を書ける。`steps` があれば動くカード（コマ撮りの mp4）、`steps` が無く `nodes` があれば静止の図（png 1 枚）、どちらも無ければ今の静止カード（html も撮り方も変わらない）。

```json
{"id": "3", "section": "value", "kind": "card", "seconds": 8, "screen": "仕組みの図", "telop": "<テロップ>", "narr": "<ナレーション>",
 "card": {
   "kicker": "仕組み", "lines": ["<本文>"],
   "grid": {"cols": 4, "rows": 2},
   "nodes": [{"id": "form", "label": "<箱の文字>", "at": [0, 1]}, {"id": "route", "label": "<箱の文字>", "at": [1.5, 1]}],
   "edges": [{"id": "e1", "from": "form", "to": "route"}],
   "steps": [
     {"do": "show", "id": "kicker", "at": 0, "dur": 0.4},
     {"do": "show", "id": "lines.1", "at": 0.4, "dur": 0.6},
     {"do": "show", "id": "form", "at": 1.2, "dur": 0.4},
     {"do": "show", "id": "e1", "at": 1.6, "dur": 0.4},
     {"do": "flow", "id": "e1", "label": "<点の文字>", "at": 2.0, "dur": 1.5},
     {"do": "text", "id": "route", "set": "<差し替える文字>", "at": 3.5, "dur": 0.6}
   ]}}
```

| キー | 形 | 意味 |
|------|----|------|
| `grid` | `{"cols": 正の整数, "rows": 正の整数}` | 図を置く格子（画面の下側、x 160〜1760・y 440〜980）。`nodes` があるとき必須 |
| `nodes[]` | `{"id", "label": 文字列, "at": [列, 行]}`（小数可） | 箱（240×120px）。番地のマスの中心に置く。ラベルは文字のまま（`**…**` の強調は無い） |
| `edges[]` | `{"id", "from": 箱の id, "to": 箱の id}` | 矢印。`nodes` があるときだけ。`from` と `to` が同じ箱なのは誤り。端点は毎コマ箱の位置から求める（`move` に追従） |
| `steps[]` | `{"do", "id", "at": 0 以上の秒, "dur": 正の秒, …}` | 動作。空の配列は誤り |

- 動作の語（6 つ）: `show`（出す）・`hide`（消す）・`move`（箱を `to: [列, 行]` へ動かす）・`emph`（強調。対象（本文・箱・矢印）を `dur` の間だけ少し拡大して戻し、以後は強調色のまま。矢印の端は拡大した箱の縁に合わせる）・`text`（箱のラベルを `set` に差し替える）・`flow`（点を矢印に沿って流す。`id` は矢印の id かその配列で、配列なら続けて流す（前の矢印の終点の箱から次の矢印が出るようにつなぐ。間の箱の中も通る。つながっていなければ間を直線で結ぶ）。任意で `label`。点はその flow の終わり（`at + dur`）の時刻ちょうど以降は出ない）。語ごとに許すキー以外は誤り
- 動作の対象の id: `kicker`・`sub`（カードに空でない文字列としてあるとき）・`lines`（本文の全体）・`lines.<n>`（本文の n 行目、1 始まり）・箱の id・矢印の id。`move`・`text` は箱だけ、`flow` は矢印だけ
- 箱と矢印の id は合わせて重複不可。`kicker`・`sub`・`lines` は使えない
- `show` が 1 つでも書かれた対象は最初は見えず、書かれていない対象は最初から見える
- 動きの長さは全 step の `at + dur` の最大で、600 秒まで（超えたら validate が止める）。コマは 1/30 秒ごとで、最後のコマは動きの長さちょうどの時刻（すべての動作が終わった絵）
- 止めないもの（撮影時の警告だけ）: 格子の外の番地・長いラベル（2 行まで折り返し、36px から 24px まで縮め、それでも入らなければ「…」で切る）・点のラベル（24px でも 1 行 480px に入らない）・箱の重なり・本文の下端が図の上端（y 440）より下にある
- 警告にならないもの: `seconds` や声より長い動き（時間割が長さ = max(声, 動き) + gap で伸ばす）
- `steps`・図は scenes.json の一部なので、直すと台本の承認が外れる。台本の直しと同じく `table` → 差分を見せて再承認 → `approve` を打ち直し（`SKILL.md` の script の 6）、`next: cards` から撮り直す。撮り直して mark するまで、時間割は直した `steps` の長さを使う

## 時間割（`measure` と `compose` の共通の計算）

`kind: omit` を除いたシーンごとに `長さ = max(音声, 映像) + gap_seconds`。音声は audio の manifest の `duration`（無ければ試し読みの長さ、それも無ければ文字数から 1 秒 6 字で推定）、`narr` が空なら 0。映像は録画なら clips の manifest の `duration`（無ければ `seconds`）、動くカードなら cards の manifest の `duration`（記録の入力の sha が今の台本と一致し、素材があって中身の sha も記録と一致するときだけ。mark の前・撮り直しの途中・steps を直した後は steps から求めた `コマ数 / 30`）、静止カード・静止の図なら 0。`narr` が空のシーンは `max(seconds, 映像) + gap_seconds`。合計を `max_seconds` と比べ、超えたら `over:` を出す。

## 段の状態

`scenes.py status` が段（script → voice → record → cards → compose）ごとに `done`・`todo`・`stale`・`restore`・`over` を出し、最後の行に `next: <段>` を書く。判定は入力の sha と素材の中身の sha で行う（更新時刻は使わない）。

- script: 承認した sha が今の scenes.json と一致し、表も一致 → done。承認の後に台本が変わったら stale（再承認待ち）
- voice・record・cards: 全 id がそろい、入力の sha と素材の中身が記録と一致 → done（cards の素材は、動くカードは `cards/<id>.mp4`、ほかは `cards/<id>.png`）。record・cards の入力の sha は、実ファイルではなく今の設定・台本から期待される overlay.js・cards の html の中身から作る（設定を変えて作り直していない素材は stale）
- record: `data-changes.md` に、「戻した日時」か「戻したことの確認」が空の行（`-`・`―`・`—` だけも空とみなす）・読めない行・読めない見出しがあると、record が done のときは `restore` にする（done にならない。読めない控えは戻していないとみなす）。record が done でないとき（todo・stale）は、その状態のまま行に「撮影用データも戻していない: <画面>・<項目>」を足す。台本が読めないときも同じ形で出す
- compose: 入力の sha・出力の中身が一致し、尺が上限以内 → done。上限超過は `over`

## script.md の雛形

`type: Video Script` の frontmatter を持つ。表は印の間だけを `scenes.py table` が書き換える。

<!-- tmp-frontmatter: tmp/release-video/script.md -->
```markdown
---
type: Video Script
title: <機能名>のデモ動画の台本
description: <誰向けの何分の動画か（1 文）>
status: draft
---
# <機能名>のデモ動画の台本

## 条件（長さの上限・解像度・声・型の出典）

- 長さ: <上限の秒数>。解像度 1920×1080
- 声: <エンジンと声の名前。未決なら「未決」>
- 型の出典: <共有会の型・設定ファイルの有無（無ければ「設定なし（探した場所: …）」）>

## シーン一覧

<!-- scenes:begin -->
<!-- scenes:end -->

## 尺が超えたら先に削る行

- <id と理由>

## 要確認事項（本番の数値・人名・声・読み）

- [ ] <利用者に確かめること。確かめるまで仮の表現にする>

## 撮影の前に確かめること

- [ ] <各場面で見せたい画面に中身があるか>

## 決めていないこと

- <未決の事項>
```

## 台本を書くときの規律

- 開発の言葉ではなく、見る人（営業・CS・顧客など、設定の `talk.audience`）の言葉で書く
- 本番の数値・人名は「要確認事項」に上げ、利用者が確かめるまで仮の表現にする。推測で埋めない
- 価値タスクを読めない（URL に届かない）ときは、本文の貼り付けを頼む
- 台本を直したら `scenes.json` を直して `table` を流し、承認の後なら差分を見せて再承認を取る
