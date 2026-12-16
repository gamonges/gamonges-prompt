# PR の図解（Pull Request Artifacts）

PR の課題・処理の流れ・モジュールのつながり・状態の移り変わり・処理の順番を 1 枚の HTML にして、PR の Artifacts タブに `pr-visual` の名前で載せる手順の正典。create-pr（Phase 6.6・`--visual`）と stack-pr-submit（ステップ 5.6）が参照する。

入力は PR の URL と、あれば計画のパス。モデルが書くのは `data.json` だけで、検査・描画・投稿はスクリプトが行う。座標・色・HTML は書かない。

## コマンド

`<skill>` は `~/.claude/skills/create-pr`。main に入る前の版や worker から使うときは、その worktree の `shared/skills/create-pr` の絶対パスに置き換える（create-pr は自分では起動できないので、このファイルを直接読んで行う）。

```bash
python3 <skill>/scripts/pr_visual.py facts --pr <PR の URL> --out <dir>/facts.json --plan <計画> --state-file <repo の中のパス>   # --plan と --state-file は任意。何度でも書ける
python3 <skill>/scripts/pr_visual.py build --facts <dir>/facts.json --data <dir>/data.json --out <dir>/visual.html
python3 <skill>/scripts/pr_visual.py publish --facts <dir>/facts.json --data <dir>/data.json --sha256 <build が出した値> --require-marker   # --require-marker は、作ったばかりの PR のときだけ
```

## 手順

1. **作業場所を作る**: `mkdir -p tmp/pr-visual && mktemp -d tmp/pr-visual/<owner>__<repo>-<番号>.XXXXXX`。出たパスを `<dir>` とし、以後の呼び出しに値で書き込む。前の実行のディレクトリは使い回さない（別のセッションが同じ PR を作っていると、見せた HTML と承認が入れ替わる）。md は置かない
2. **材料を集める**: `facts` を流す。`--plan` の要否と流し直しは「計画の選び方」
3. **コードを読む版をそろえる**: 読むのは facts の `head_sha` の中身。作業ツリーのファイルは読まない（コミットしていない変更が混ざる）
   - 手元の checkout が対象の repo で、そのコミットがあれば（`git cat-file -e <SHA>^{commit}`）`git show <SHA>:<パス>`
   - 無ければ（別の repo の PR を含む）`gh api --hostname github.com -H "Accept: application/vnd.github.raw+json" "repos/<owner>/<repo>/contents/<パス>?ref=<SHA>"`
   - head に無いファイル（削除・改名の前）は、facts の `merge_base` の版で読む
4. **`data.json` を書く**: 意図（課題・目的・方法）は計画から、構造（流れ・箱・矢印）は差分とコードから。食い違えば差分を正とし、`changes_from_plan` に 1 行で書く。箱はファイルではなく役割のまとまりにする。層・領域・またぐ結合・状態・順番は、下の各節で決める。状態の図を描くなら、値を定義するファイルを `--state-file` に渡して `facts` を流し直す
5. **`build` を流し、できた HTML を読む**: stderr の「図に入っているファイル」の数と「図に無い値の候補」を見て、抜けが意図どおりかを確かめる。stdout の sha256 を控える
6. **`publish` を流す**: 控えた sha256 を渡す。作ったばかりの PR では `--require-marker` も付ける（本文に目印が無いことを、本文が入っていない印として rc=7 で伝える）。オーナーが先に見ると決めた PR（人が書いた既存の PR など）では、ここで止めて PR の URL・HTML・sha256 を見せる。許可はその sha256 に対するもので、作り直したらもう一度見せる
7. **報告する**: 図解の URL、または失敗の理由とやり直しの 1 行（`/create-pr --visual <PR の URL>`）。`omitted` に書いた理由も 1 行ずつ出す

`build` と `publish` は、Bash の時間の上限を 10 分にして流す（領域の図は 1 枚に 30 秒ほどかかることがあり、既定の 2 分では何枚もあると切れうる）。

## 計画の選び方

`matched`（差分のファイルのうち、計画の文面に出てくる数）は、計画を渡した `facts` だけが出す。順を固定する:

1. `--plan` なしで `facts` を流す
2. 候補を決める（`tmp/plan.md`。topic の PR なら下の節）
3. 候補を `--plan` に並べ、同じ `--out` に `facts` を流し直す。`head_sha` が前と違えば 2 からやり直す
4. 出た `plans[]` を下の表に当てる

| 場合 | 使う計画 | `source` |
|------|---------|----------|
| `matched` が 1 以上で、題名も PR と合う | その計画 | `plan` |
| `matched` が 0、または題名が別の作業 | 使わない（前の作業の残り） | `diff` |
| 段ごとに計画が分かれた topic の PR | 下の節で集めたもの | `plans` |
| 計画が無い | `tmp/scenario.md`・PR の本文・コミット・差分から書く。課題が読み取れなければ `problem` を空にする（作らない） | `diff` |

### topic の PR の計画の集め方

シリーズの series.md には、別の repo・まだ topic に入っていない段・worktree を共有する段・worktree が空の段も並ぶ。全部は使わない。

1. topic に入った子の PR を引く: `gh pr list --repo github.com/<owner>/<repo> --base <PR の head のブランチ> --state merged --limit 100 --json number,title,headRefName,body`。ちょうど 100 件なら、欠けうると `source_note` に書く
2. series.md（`/create-pr --visual <PR> <series.md>` で渡されたもの。無ければ、今の worktree の `tmp/context.md` の `series:`）の `## 段` から、リポジトリが同じで、PR の番号が 1 にある段だけを選ぶ。series.md が無い・読めないなら、1 の子の PR の本文と差分だけで書く（`source` は `diff`）
3. 選んだ段の worktree の `tmp/plan.md` を `--plan` に並べる。同じ worktree の計画は 1 回だけ。計画の題名が子の PR と合わない（worktree を使い回して、後の段の計画に替わっている）・`matched` が 0・worktree が空か無いなら、その段は計画なしとし、子の PR の「要するに」と差分で補う
4. 横断計画（`outline:`）からは、全体の課題と目的だけを取る。選ばなかった段の処理は描かない
5. 計画で書けた段と、差分で補った段の数を `source_note` に書く。計画で書けた段が 0 なら `source` は `diff`

topic 以外のブランチ（別の段）にマージされた段は、1 の一覧に出ない。計画なしとして差分から書き、`source_note` に書く。

## 層の決め方

上から順に当て、最初に決まったものを使う。

1. repo の規約（`CLAUDE.md`・`AGENTS.md`・`docs/` の設計の文書）が層を名付けている → その名前と並び順
2. 規約に無く、変更したファイルのディレクトリに、下の表の「ドメイン層」と、ほかの 1 つ以上が当たる → 表の名前を、当たった層にだけ使う
3. どちらでもない → 差分のディレクトリの役割を、そのまま層の名前にする（画面の repo なら「画面・部品・取得と条件・API の呼び出し」、プロンプト集なら「手順・参照の文書・スクリプト・テスト」）。下の表の名前は使わない

| 層の名前 | ディレクトリの名前 |
|---|---|
| API 層 | `api`・`controllers`・`handlers`・`routes`・`presentation` |
| ユースケース層 | `usecase`・`usecases`・`application` |
| ドメイン層 | `domain` |
| インフラストラクチャ層 | `infrastructure`・`infra`・`persistence`・`adapters` |

- 並びは呼ぶ側が上。`services`・`repositories` のように repo によって層が違う名前は、中身を読んで決める
- 差分が触れない層は、差分の箱から呼ばれる先（`ext` の箱）があるときだけ出す。4 つをそろえるために足さない
- 何から決めたかを `layer_basis` に書く（「docs/architecture.md の層の決まり」「src/ の直下のディレクトリの役割」）

## 領域の決め方

領域は、業務のまとまりごとに分けたモジュール（bounded context）。上から順に当て、最初に決まったものを使う。

1. repo の規約か検査の設定が、領域の一覧かディレクトリの分け方を書いている → その名前と分け方。画面の repo も同じで、機能ごとのディレクトリなど、その repo の分け方に従う
2. 規約に無く、同じ親の下の 2 つ以上のディレクトリが、それぞれ層のディレクトリを 2 つ以上持っている（`src/<名前>/` の下に、どれも `api` と `domain` があるなど）→ その `<名前>`
3. どちらでもない → `domains` を書かない（領域の区切りは出ない）

- 名前は、その repo で呼んでいる名前を使う。領域が外に公開している入口を「Adapter」以外の言葉で呼ぶ repo では、`adapter_name` にその言葉を書く
- 共有の部分は最後に置き、`shared` を付ける
- 差分が 1 つの領域だけでも書く（どの領域の変更かが分かる）。触らない領域は、またぐ結合の相手の `ext` の箱があるときだけ書く
- テーブルの定義・設定のように `src` の外にあるファイルは、どの領域のものかを規約で確かめて `paths` に足す。決まらないものは箱にしない（末尾の「図に入れていないファイル」に出る）

## 結合の種類

領域をまたぐ矢印の `via` は、コードの形から選ぶ（名前で決めない）。語と線はスクリプトが付ける。

| `via` | 線の上の語 | 表に出す語 | 線 | 使う場面 |
|---|---|---|---|---|
| `adapter` | Adapter | 相手の Adapter を呼ぶ（同期） | 実線 | 相手が外に公開している入口を呼び、終わるのを待つ。名前が「イベント」でも、呼んで待つならこれ |
| `event` | Event | 相手の Event を受け取る（非同期） | 破線 | 待ち行列や配信を通して受け取る。矢印は受け取る側 → 出す側で、データの流れとは逆 |
| `shared` | 共有 | 共有の部分を使う | 点線 | 行き先が共有の領域のとき（共有のテーブルを読む場合も含む） |
| `implements` | 実装 | 相手のインターフェースを実装する | 点線 | 相手が決めた形を、こちらが実装して登録する |
| `internal` | 中を直接 | Adapter を通らず、相手の中のコードを使う | 二重線 | 公開していないコードを使う |
| `read` | テーブルを読む | 相手のテーブルを直接読む | 二重線 | SQL の join も含む |
| `write` | テーブルに書く | 相手のテーブルに直接書く | 二重線 | 同上 |
| `fk` | 外部キー | 相手のテーブルへの外部キーを持つ | 二重線 | テーブルの定義の外部キー |

`shared` の行き先は共有の領域だけ。共有の領域へ向かう矢印に使えるのは `shared`・`implements`・`event` だけ。

## またぐ結合の拾い方

- **矢印の向き**: 依存する側 → される側。迷ったら「相手の形が変わったとき、直すのはどちらか」で決める（直す側が依存する側）。Event は、受け取る側が依存する側
- **拾う範囲**: この PR で増えた・変えた結合は、差分の箱から出るものも入るものも全部書く。前からあるものは、増えた・変えた結合と同じ 2 つの領域の間のものと、この PR の流れが通るものだけ
- **`change` と `at`**: 増えたら `new`、変えたら `mod` と、それが書いてあるファイルを `at` に。依存される側だけを変えたとき（Adapter の引数を足したが、呼ぶ側は変えていないなど）は書かない（前からの結合のまま。変わったことは箱の色で分かる）
- **共有の部分**: 描くのは、増えた・変えたものと、流れが通るもの（承認・Event の配送など）だけ。ID の型や記録の道具のような下回りは描かない
- **`domain_rule`**: 規約の文か検査の設定で禁じていると読めたときだけ書く。一般論で「よくない」と思っても書かない。規約が例外として許す結合は、`allowed` に理由を書く
- 1 枚に 10 本を超えるなら、1 枚目は増えた・変えたものを優先し、残りは領域ごとの 2 枚目以降に描く。描ききれない本数は `source_note` に書く

## 状態と順番の図を出す条件

差分を見て、2 つとも「はい」なら描く。1 つでも「いいえ」なら描かず、どちらが「いいえ」かを `omitted` に書く。

| 図 | 問い 1 | 問い 2 |
|---|---|---|
| 状態の移り変わり（`states`） | 同じ 1 件が、時間とともに決まった値の間を移る欄があるか（受付 → 取込中 → 完了など。作った時に決まって変わらない種別・区分は「いいえ」） | その値の一覧か、値を変える場所・変えてよい条件を、この PR が足す・消す・変えるか |
| 処理の順番（`sequences`） | 2 つ以上の主体（画面・処理・DB・待ち行列・外部のサービスなど）の間に、順番を入れ替えると結果が壊れる手順の組があるか。「A の前に B をすると〇〇が困る」と 1 文で書けなければ「いいえ」 | その組のどちらかの手順か、順番そのものを、この PR が足す・消す・変えるか |

- 状態の図には、その欄の値を全部並べる。8 つを超えるなら、この PR が変える移り変わりの両端と始まりに絞り、題名に「一部」と書く
- 新規・既存・廃止は書かない。`files` の前後の中身から、スクリプトが決める
- 1 つの処理の中の順番は、流れの図で足りるので「いいえ」
- 3 つ以上当てはまるときは、この PR が最も多く変えるものから 2 枚まで。残りは `source_note` に書く

## データの形

見本（題材は架空）:

```json
{
  "source": "plan",
  "source_note": "",
  "why": {"problem": "同じ注文を 2 回取り込むと明細が重なる", "goal": "何度取り込んでも明細が 1 つになる"},
  "method": [{"title": "取り込む前に照合する", "body": "注文番号で既存を探し、無い分だけ書く"}],
  "flow": {
    "nodes": [
      {"id": "s", "type": "start", "label": "ファイルが届く"},
      {"id": "d", "type": "decision", "label": "同じ番号が既にあるか", "kind": "new"},
      {"id": "p", "type": "step", "label": "明細を登録する", "body": "無い明細だけを書く", "kind": "mod"},
      {"id": "x", "type": "fail", "label": "取込を断る", "body": "重なった番号を返す"},
      {"id": "e", "type": "end", "label": "取込の完了"}
    ],
    "edges": [
      {"from": "s", "to": "d"}, {"from": "d", "to": "p", "label": "ない"},
      {"from": "d", "to": "x", "label": "ある"}, {"from": "p", "to": "e"}
    ]
  },
  "layer_basis": "docs/architecture.md の層の決まり",
  "layers": [
    {"id": "api", "name": "API 層", "paths": ["src/*/api/"]},
    {"id": "dom", "name": "ドメイン層", "paths": ["src/*/domain/"]}
  ],
  "domain_basis": "src/ の直下のディレクトリ（docs/modules.md の一覧）",
  "domains": [
    {"id": "sales", "name": "販売", "paths": ["src/sales/"]},
    {"id": "stock", "name": "在庫", "paths": ["src/stock/"]}
  ],
  "domain_rule": {"basis": "docs/modules.md の「ほかの領域は Adapter から使う」", "forbids": ["internal", "read", "write"]},
  "views": [{
    "title": "全体",
    "nodes": [
      {"id": "a", "layer": "api", "label": "取込の入口", "kind": "mod", "paths": ["src/sales/api/import/"]},
      {"id": "b", "layer": "dom", "label": "重複の照合", "kind": "new", "paths": ["src/sales/domain/dedupe.ts"]},
      {"id": "c", "layer": "api", "domain": "stock", "label": "引き当ての Adapter", "kind": "ext"}
    ],
    "edges": [
      {"from": "a", "to": "b", "label": "照合する", "type": "call"},
      {"from": "a", "to": "c", "label": "在庫を引き当てる", "via": "adapter", "change": "new", "at": ["src/sales/api/import/handler.ts"]}
    ]
  }],
  "states": [{
    "title": "取込の記録",
    "files": ["src/sales/domain/import-status.ts"],
    "nodes": [
      {"id": "r", "label": "取込中", "value": "IMPORTING", "initial": true},
      {"id": "f", "label": "失敗", "value": "FAILED", "final": true}
    ],
    "edges": [{"from": "r", "to": "f", "label": "保存に失敗", "new": true}]
  }],
  "sequences": [{
    "title": "確定と引き当ての依頼",
    "actors": [
      {"id": "w", "label": "取込の処理", "kind": "mod"},
      {"id": "q", "label": "在庫の処理", "kind": "ext"}
    ],
    "steps": [
      {"from": "w", "to": "w", "label": "明細を確定する", "type": "call"},
      {"from": "w", "to": "q", "label": "引き当てを頼む", "type": "async", "after": [1], "reason": "確定の前に頼むと古い明細を読む"}
    ]
  }],
  "omitted": {},
  "changes_from_plan": []
}
```

| 欄 | 決まり |
|----|------|
| `kind` | `new`（この PR で新しく作る）・`mod`（この PR で変える）・`other`（同じスタックの別の PR）・`ext`（差分の外）。流れの `start`・`end`・`fail` には書かない |
| `method` | 1〜4 個 |
| `flow` | 箱 4〜14 個。`start` はちょうど 1、`end` は 1 以上。`start`・`step` から出る矢印は 1 本、`decision` からは 2〜3 本で全部に文字が要る。`fail`（失敗の行き先）は行き止まりか、前の箱へ戻る 1 本（やり直し）。並べた順に上から下へ置く。`step` に `"lane": "side"` を付けると、主な道の左に出る |
| `layers`・`domains` の `paths` | ファイルの完全一致か、`/` で終わるディレクトリ。`*` は 1 区切り分。どの図にも使わない層・領域は書けない |
| `views` | 1〜6 枚で、1 枚目が全体。1 枚に箱 2〜12（1 つの層に 8 まで）・層 5 まで・領域 5 まで・矢印 16 まで（うち領域をまたぐもの 10 まで）。領域の中の矢印の `type` は `call`（既定）か `implements`（下の層が上の層のインターフェースを実装する） |
| `views[].nodes` | `new`・`mod` の箱は `paths` が必須で、領域は書かない（パスから決まる）。`ext`・`other` の箱は `paths` を書かず、`domains` があれば `domain` が必須。領域の無い repo では `col`（0〜3）で列をそろえられる |
| `states` | 0〜2 枚。値 2〜8・移り変わり 1〜12。`files` は `--state-file` に渡したもの。`initial` はちょうど 1 |
| `sequences` | 0〜2 枚。主体 2〜5・手順 2〜12。`type` は `call`・`async`（待たない）・`reply`。`after`（先に済んでいるべき手順の番号）と `reason` の組が 1 つ以上要る |
| `omitted` | `states`・`sequences` が空のとき、流れに `fail` が無いときに、その鍵で理由を 1 行 |
| 字数 | 名前・見出し 60 字、説明 160 字、`source_note`・`layer_basis`・`domain_basis` 120 字、またぐ矢印の文字 40 字。図に収まらない長さは、場所を出して止まる |
| 図の合計 | 流れを含めて 8 枚まで |

## 大きな PR

- 1 枚目は PR 全体を 12 箱までで描く。ファイルが多いほど箱を増やすのではなく、箱の `paths` を広げる（facts の `groups` から始める）
- topic の PR は、2 枚目以降を段（または領域）ごとに 1 枚ずつ、5 枚まで。段が 6 つ以上なら、近い段をまとめる。状態と順番の図があれば、その分だけ減らす
- 生成物・lockfile・スナップショットは箱にしない（末尾の「図に入れていないファイル」に出る）
- 上限を超えるとスクリプトが rc=3 で止める。図を分けて直し、上限は変えない

## スタックの PR

- 流れ（`flow`）は全レイヤーで共通にする。`gh stack view --json` の親子の順に、全レイヤーの差分と計画から 1 回だけ決め、`mktemp -d` で作ったディレクトリの `flow.json` に置く。各レイヤーの `data.json` の `flow` はこれを写し、`kind` だけを変える（そのレイヤーの段は `new`・`mod`、別のレイヤーの段は `other`）
- `views` の箱は、そのレイヤーの差分だけを `new`・`mod` にする。計画はスタック全体のものなので、そのレイヤーに当たる部分だけを使う
- `--visual` でスタックの 1 本をやり直すときも、同じ流れを使う。「流れは `<flow.json のパス>` を使う」と添えられたら、それを写す
- ファイルが無い・スタックの構成が変わったときは、`gh stack view --json`（使えなければ、base のブランチを head に持つ open の PR を順にたどる）で全レイヤーを調べ、同じやり方で決め直す

## 作らない場合

処理の流れが無い変更（文言・依存の版・設定値だけ）では作らず、理由を 1 行報告する。`--visual` で呼ばれたときも同じ（流れと箱を根拠なしに埋めない）。

## 載せ直す場合

push の後、流れの段・箱・矢印・層・領域をまたぐ結合・状態・守る順番のどれかが増えた・消えた・つなぎ先が変わったときだけ、同じ手順で載せ直す（同じ名前で更新され、URL は変わらない）。文言・バグの直し・テストの追加では載せ直さない（対象コミットが図解に書いてあるので、読み手が古さを判断できる）。

## 書かないもの

雛形（`./pr-description-template.md`）の「書かないもの」に加えて、次を `data.json` に書かない:

- URL・メールアドレス・認証情報（スクリプトが見つけて止める。値は出さない）
- 社内の固有名。公開の repo では、ほかの非公開 repo の名前・領域の名前も（**スクリプトは見つけない**。`build` の HTML を自分で読んで確かめる）

混ざったまま投稿したら、上書きしても前の版が残る。オーナーの許可を取って削除する。

このファイル・見本・テストに書く例は、題材も領域の名前も架空にする（販売・在庫・請求・配送・共有）。

## 終了コード

| rc | 意味 | 次の行動 |
|----|------|---------|
| 0 | 成功。`publish` は stdout に図解の URL | 続ける |
| 2 | 引数の誤り | 直して流し直す |
| 3 | データの欠け・秘密・差分との食い違い・重ならずに描けない。stderr に場所（`views[0].nodes[2].paths` など） | `data.json` を直して `build` から。2 回直しても通らなければ報告する |
| 4 | 前提が成り立たない（PR が変わった・閉じた、sha256 が違う、別の投稿者の図解がある、GitHub から読めない） | PR が変わったなら `facts` から 1 回だけ、sha256 の違いは `build` から（見直してから）。ほかは報告する |
| 5 | 想定外の例外 | 報告する |
| 6 | 投稿の失敗 | 報告する。同じ `publish` を再実行できる |
| 7 | 投稿はできたが、本文の案内を書けなかった | URL と理由を報告する。本文を直してから同じ `publish` を再実行すると、案内だけがそろう |

本文の案内は、目印 `<!-- pr-visual:begin -->`・`<!-- pr-visual:end -->` の間にスクリプトが書く。目印の無い既存の PR の本文には触れない。
