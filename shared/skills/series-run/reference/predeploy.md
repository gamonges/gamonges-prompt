# 配備の前提の照合（series-run 補助）

配備（STG・本番）の直前に、配備順の前提（対象タグ・購読条件の反映・migration・旧 worker の数・試験の実投影・公開契約の版など）を、既存の証跡から読みだけで集めて表にする。前提をブランチの状態から推定して配備を頼むと、対象の取り違えや未反映を配備の後まで見つけられないため。表は証跡の提示で、配備してよいかを決めるのはオーナー（series-run は本番の状態を判定しない。`../SKILL.md` の 2 の 4）。

CLI は `python3 ~/.claude/skills/series-run/scripts/predeploy_check.py --checks <定義> [--out <表>] [--timeout <秒>]`（`scripts/predeploy_check.py`。`--out` を省くと表は stdout だけ、`--timeout` は 1 回の呼び出しの上限で既定 30。書式・判定・終了コードの細部は docstring）。外の系には書き込まない（gh は読みの API と `run list`・`run view`・`pr view`、aws は `sns get-subscription-attributes`・`ecs describe-services` だけ）。

## いつ・誰が流すか

流すのは coordinator。

| 時点 | 何をするか |
|------|-----------|
| (A) シリーズの進行中に、配備を頼む④を書く直前（`../SKILL.md` の 4 の「配備の依頼」） | 先行段のマージの後に STG・本番への配備を頼み、それを後続段のマージ・起動の条件にするとき。照合を流し、表を④の内容に添える |
| (B) 監督の開始で、context.md に「前提」（本番に出ていることなど）がある段を聞くとき（`../SKILL.md` の 2 の 4） | 照合を流して表を問いに添える。着手してよいかの判定には使わない |
| (C) 監督の終了後の配備（`../SKILL.md` の 7 の 4） | 次の手順に、配備の前に流すコマンドと定義のパスを書く。流すのは配備を頼まれた人か、次のシリーズの coordinator |

## 検査の定義の作り方

coordinator が自分の作業ツリーの `tmp/predeploy/checks.ini` に書く（製品の repo 名・パス・ARN を含むので、gamonges-prompt には書かない。tmp/ はコミットしない）。

- 前提の出どころ（横断計画の `## PR の段` の「前提（先に本番に出ていること）」の列・ADR の配備順の規則）から、1 前提 1 節にする
- 対象のタグが決まっていなければ `ref` を空にする（推定のタグを書かない。表に「未確認（対象が未確定）」と出る）。STG のようにタグが無い配備は、配備する 40 桁の SHA を `sha` に書く
- コメントは独立した行に書く（行末のコメントは値に入り、値の形の検査で rc=2 になる）

kind と読むキー（`label` は全 kind で任意。表の 1 列目）:

| kind | キー | 確認済みになる条件 |
|------|------|-------------------|
| `tag-contains` | `repo`・`ref` か `sha`・`prs` か `commits`（カンマ区切り） | 全 PR がマージ済みで、merge の SHA を対象の SHA が含む（compare の `behind_by == 0` かつ status が `ahead` か `identical`。未マージは未確認（未マージ）） |
| `file-contains` | `repo`・`ref` か `sha`・`path`・`patterns`（1 行 1 つ） | 対象の SHA のファイルに全 pattern がある（文字列の証跡。引用符まで含めて書くとコメントの語に当たりにくい） |
| `deploy-run` | `repo`・`workflow`（ファイル名）・`ref` か `sha`・`title`（displayTitle の正規表現）・任意で `job`（Jobs API の表示名。YAML のキーではない）・`min_age_minutes` | 対象の SHA の run（`--commit` で絞る）のうち title に当たる最新（作成の時刻で選ぶ）が success・job も success・完了から min_age 分以上（当たる run のどれかが未完了なら未確認（進行中）。2 件以上で作成の時刻が欠けていれば未確認） |
| `aws-sns-filter` | `profile`・`region`・`subscription_arn`・`key`・`prefixes`（1 行 1 つ）・任意で `scope`（`MessageAttributes`（既定）か `MessageBody`） | FilterPolicy の `key` の配列に全 prefix が `{"prefix": …}` である・scope が一致 |
| `aws-ecs-old` | `profile`・`region`・`cluster`・`service`・任意で `task_definition`（`family:revision` か ARN。空なら未確認（対象が未確定）） | PRIMARY がそのタスク定義・PRIMARY 以外の runningCount が 0・rolloutState が COMPLETED |
| `record` | `file`（絶対パス）・`env`・`ref` か `sha`・任意で `expect_count`（既定 1） | 下の書式の行のうち、env と ref が一致する最新の行の count が期待と同じ |
| `contract-version` | `repo`・`workflow`・`commit`（40 桁）・`package`・`consumer_repo`・`consumer_ref` か `consumer_sha`・`consumer_lockfile` | commit の発行の run が success で、log の `Publishing <版>` 以上を、消費側の lockfile の importers がすべて使う（log の本文（ジョブ名・ステップ名を除く）に `@scope/name` があれば、`package` と同じ行だけを数える。版が 1 つに決まらなければ未確認） |

例（値は偽の値。テストがこの例をそのまま読ませる）:

<!-- predeploy-example -->
```ini
[premise:subscription-in-next-tag]
label = 購読条件の PR が次の本番タグに入っている
kind = tag-contains
repo = o/infra
; 次のタグが決まるまで空（未確認（対象が未確定）と出る）
ref =
prs = 10, 11

[premise:prefix-in-tag]
label = 本番タグの購読条件のファイルに前置詞がある
kind = file-contains
repo = o/infra
ref = v1
path = lib/subscription.ts
patterns =
    'urn:example:a:'
    'urn:example:b:'

[premise:subscription-deployed-15m]
label = 購読条件の配備から 15 分たった
kind = deploy-run
repo = o/infra
workflow = manual-deploy.yaml
ref = v1
title = prd
min_age_minutes = 15

[premise:worker-replaced]
label = 投影する側の worker が入れ替わった
kind = deploy-run
repo = o/be
workflow = deploy.yaml
ref = v1
title = production
job = Deploy Worker Service

[premise:filter-policy]
label = 購読の FilterPolicy に前置詞がある
kind = aws-sns-filter
profile = example-prd
region = ap-northeast-1
subscription_arn = arn:aws:sns:ap-northeast-1:123456789012:topic:abcd-1234
key = eventType
prefixes =
    urn:example:a:
    urn:example:b:

[premise:old-worker]
label = 旧版の worker が 0 台
kind = aws-ecs-old
profile = example-prd
region = ap-northeast-1
cluster = example-cluster
service = example-worker
task_definition = example-worker:12

[premise:test-projection]
label = STG で試験の記録が Read Model に 1 行入った
kind = record
file = /abs/path/to/tmp/series-run.md
env = stg
ref = v1

[premise:contract]
label = 公開契約の版を frontend が使う
kind = contract-version
repo = o/be
workflow = publish-contract.yml
commit = aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
package = @example/api-contract
consumer_repo = o/fe
consumer_ref =
consumer_lockfile = pnpm-lock.yaml
```

## 試験の記録の書式

STG で試験（SNS から送った試験の記録が Read Model に入るかなど）をした worker の完了報告か coordinator が、状態ファイルの `## 工程の記録` の該当の行の要約に次の 1 行を足す（表のセルの中でよい。行頭に固定しない）。`record` はこの並びだけを読み、ADR の条件の文や別の ref の記録を確認済みにしない。

```
試験の投影: env=stg ref=<タグか SHA> count=<入った行数> at=<ISO 8601> evidence=<URL かコマンド>
```

`ref` は定義の `ref`（か `sha`）と文字列で比べる（SHA には解決しない）。同じタグ名を付け直して配備し直すときは、前の試行の記録を拾わないよう、記録と定義の両方に 40 桁の SHA を書く。

## 結果の扱い

`--out` は照合ごとに固有のパスにする: `tmp/predeploy/result-<YYYYMMDD-HHMMSS>.md`（前の照合の表を今回の証跡として案内しないため）。

| 終了コード | 意味 | 次 |
|-----------|------|----|
| rc=0 | 全部確認済み | 表を④（か (B) の問い）に添える。配備を判断するのはオーナー |
| rc=1 | 食い違いがある | 食い違い・未確認の行を④の本文の先頭に並べ、配備してよいかを同じ表の③で聞く |
| rc=3 | 食い違いは無く、未確認がある | rc=1 と同じ。未確認を確認済みに読み替えない（理由の語で、見たが無い・見られないを分けて伝える） |
| rc=2 | 引数・定義の誤り（外を 1 本も呼んでいない） | stderr の `定義:`・`引数:` の 1 行に従って定義を直し、流し直す |
| rc=4 | 前提（gh が無い・`--checks` のファイルを読めない。INI の構文の誤りは rc=2） | stderr の 1 行をそのまま報告する |
| rc=5 | 想定外 | stderr の 1 行をそのまま報告する |

stderr に `前提: --out に書けない` が出たときは、そのパスを案内せず、stdout の表を④の本文に貼る（rc は表の結論のまま）。

## しないこと

- 配備・再実行・ジョブの停止・設定の変更をしない。AWS の SSO のログインを代わりに行わない（資格が無ければ表に「未確認（資格なし）」と出る。ログインはオーナーに頼む）
- 表で配備を止めない（ゲートではない）。止めるかを決めるのはオーナー
