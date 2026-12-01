---
name: coupling-audit
description: 既存コードベースの結合関係を統合強度×距離×変動性の3軸で棚卸しし、Tight Coupling/Low Cohesionの危険域を可視化する。リファクタ前の健全性診断、アーキテクチャレビューの準備、`/coupling-audit` 呼び出しで使用。
---

既存コードベースを対象に、モジュール間の結合関係を `coupling-anatomy` の3軸（統合強度×距離×変動性）で棚卸しし、現状の結合バランスの健全性を可視化する。手を入れる前の「現在地」の把握が目的。

**重要**: ソースコードは一切変更しない。`./tmp/coupling-audit.md` のみ出力する。

判定基準・訳語・出力フォーマットは `coupling-anatomy` スキルを参照する（本スキルでは再宣言しない）。

## パラメーター

`$ARGUMENTS` で対象パス/モジュールを指定できる。省略時はディレクトリ構成（`ls`・rg）と LSP `documentSymbol` 等でアーキテクチャ層構成を把握し、主要な境界候補をユーザーに確認する。

## ワークフロー上の位置付け

| 前工程 | 本コマンド | 後工程 |
|--------|-----------|--------|
| 手を入れる前の現状把握 | `/coupling-audit` 結合棚卸し | （任意）`/design` で是正着手（読み物としての利用のみでも可） |

## 実行条件

`$ARGUMENTS` は任意（省略時はスコープ確認に進むため、必須ファイルはない）。

- `$ARGUMENTS` が指定され、かつそのパスが存在しない場合: プロセスを即座に停止し、ユーザーに報告する
- `$ARGUMENTS` が省略された場合: フェーズ1のスコープ確認（ディレクトリ構成と LSP `documentSymbol` 等）にそのまま進む

## 実行プロセス

### フェーズ1: 対象スコープの特定

- [ ] `$ARGUMENTS` が指定されていればそれを対象スコープとする
- [ ] 省略時はディレクトリ構成（`ls`・rg）と LSP `documentSymbol` 等でアーキテクチャ層構成を把握し、主要な境界候補をユーザーに確認する

### フェーズ2: 主要な結合関係の特定

- [ ] クロスモジュール呼び出し・共有DB・共有型を実コードから調査する
- [ ] 主要な結合関係を **10件程度に厳選**する（実コードの grep/read 根拠必須）

### フェーズ3: 3軸判定

- [ ] 各結合関係を `coupling-anatomy` の判定基準（統合強度4段階・距離3側面・変動性の本質的/偶発的区別）に照らして判定する

### フェーズ4: 総合判定

- [ ] `coupling-anatomy` のバランス判定式（MODULARITY / COMPLEXITY / BALANCE）で、4象限のどこに結合関係が集中しているかを判定する
- [ ] Tight Coupling / Low Cohesion の危険域（強度高×距離遠、または強度低×距離近だが変動性が高い等）に該当する関係がないか確認する

### フェーズ5: レポート出力

`./tmp/coupling-audit.md` に `coupling-anatomy` の標準出力フォーマット（結合関係テーブル + 総合判定ブロック、**事実ベース変種**: フルクラス名必須、根拠は `file:L{number}`）で出力する。

出力の先頭には次の frontmatter を置く（書式は `python3 ~/.claude/scripts/knowledge.py spec`）:

<!-- tmp-frontmatter: tmp/coupling-audit.md -->
```yaml
---
type: Coupling Audit
title: {対象} の結合監査
description: {総合判定の要約を 1 文}
status: stable
---
```

### フェーズ6: 完了報告

- 棚卸しした結合関係の件数
- 危険域（Tight Coupling / Low Cohesion）に該当する件数と概要
- 次のステップの案内（危険域がある場合は `/design` での是正検討を案内）
