---
name: coupling-plan-diff
description: 実装計画の意図とGitのコード差分を照合し、結合構造がどう変わったかを分析する。実装後の振り返りに使用。
---

実装計画(plan.md)と実際のコード差分(git diff)を対象に、実装前後で結合構造がどう変化したかを Before(plan=意図) / After(diff=事実) で分析する。`coupling-anatomy` の3軸（統合強度×距離×変動性）を判定基準として用いる。

**重要**: ソースコードは一切変更しない。デフォルト出力は `./tmp/coupling-plan-diff.md` のみ。

判定基準・訳語・出力フォーマットは `coupling-anatomy` スキルを参照する（本スキルでは再宣言しない）。

## パラメーター

- `--plan <path>`: 対象の実装計画ファイル（デフォルト `./tmp/plan.md`）
- diff 範囲: `git diff HEAD` で HEAD と作業ツリーの差分（staged + unstaged）を読み、空なら `git diff HEAD~1 HEAD` で直近コミットの差分を読む。
- `--artifact`: PdM/SRE と共有する可視化ページ（Artifact）を作る（デフォルト off）。共通規約の「共有を求めたとき」の経路で、手元で読むだけなら完了報告の HTML 化で足りる。日常利用（実装後の軽量な事実ベース確認）の頻度が PdM/SRE 共有目的の可視化より高いと想定されるため、opt-in とする

## ワークフロー上の位置付け

| 前工程 | 本コマンド | 後工程 |
|--------|-----------|--------|
| `/design` 計画作成 + `/implement` 実コード変更 | `/coupling-plan-diff` Before/After分析 | （任意）PdM/SRE共有のためのartifact化 |

## 実行条件

`--plan`（省略時 `./tmp/plan.md`）が存在しない場合は、レポート冒頭にBefore省略の旨を明記し、差分からAfterの結合関係テーブルと総合判定ブロックを出力する。パラメーター節の2つの差分がどちらも空なら、比較対象がない旨を報告して止まる。

## 実行プロセス

### フェーズ1: 入力の読み込み

- [ ] `--plan` で指定された plan.md（省略時 `./tmp/plan.md`）を読み込む。存在しない場合は実行条件に従い Before 側を省略する
- [ ] パラメーター節で選んだ差分（`--stat` で概要を確認できる）と `git status` でコード変更を確認する

### フェーズ2: plan記載とdiffの乖離チェック（plan.md が存在する場合のみ）

- [ ] `coupling-anatomy` の事実/推測方針に従い、plan.md 記載の意図と実際の diff を突き合わせる。plan=意図・diff=事実であり、両者が食い違う場合は事実（diff）を優先する

### フェーズ3: モジュール見取り図の作成

- [ ] 変更対象をアーキテクチャ層でグルーピングし、NEW / MOD / 既存流用のバッジを付けて見取り図を作る

### フェーズ4: 結合関係のBefore/After判定

- [ ] 主要な結合関係を **10件程度に厳選**する。Beforeは計画の行に基づく**推測ベース変種**、Afterは実コードの行に基づく**事実ベース変種**として、`coupling-anatomy` の同じ判定基準を当てる。
- [ ] Afterのクラス名・メソッド名はgrep/readで実在を確認する。Beforeの想定とAfterの根拠はそれぞれの資料で確認し、片側の情報で他方の不足を補完して確定しない。

### フェーズ5: レポート出力

`./tmp/coupling-plan-diff.md` に見取り図 + Before/After結合関係テーブル + 総合判定ブロックを出力する。4象限と未分類の件数はBeforeとAfterで別に数える。計画が存在しない場合は実行条件に従い Afterだけを集計する。

出力の先頭には次の frontmatter を置く（書式は `python3 ~/.claude/scripts/knowledge.py spec`）:

<!-- tmp-frontmatter: tmp/coupling-plan-diff.md -->
```yaml
---
type: Coupling Plan Diff
title: {計画の題材} の結合の Before/After
description: {総合判定の要約を 1 文}
status: stable
---
```

### フェーズ6: artifact生成（`--artifact` 指定時のみ）

- [ ] `../coupling-anatomy/reference/artifact-procedure.md` の手順に従う
- [ ] `artifact-design`、`dataviz` スキルを **Skillツールで明示ロードしてから作業する**（暗黙知で代用しない）

### フェーズ7: 完了報告

- Before/Afterで確認した結合関係の件数と、改善/悪化した件数の概要
- `--artifact` 未指定の場合: Skills 共通規約どおり HTML 化を提案し、了承されたら `html-view tmp/coupling-plan-diff.md --style generic` で開く（`--style` を省くと、ファイル名の `plan` で plan style に誤判定される）。PdM/SRE と共有する散布図つきのページを求められたときだけ、`/coupling-plan-diff --artifact` の再実行を案内する（自動連鎖はしない）
