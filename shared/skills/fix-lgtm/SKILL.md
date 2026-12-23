---
name: fix-lgtm
description: fix で修正計画を作成し、review-plan と revise を LGTM になるまで自動で繰り返す（implement は呼び出さない）。PR レビュー指摘の取り込みから修正計画の合意形成までの自動化、`/fix-lgtm` 呼び出しで使用。
---

`fix → LGTM ループ` を 1 コマンドで実行する。`fix` で修正計画を作成し、`plan-lgtm` でその計画を `LGTM` になるまで自動修正する。`implement` は呼び出さない。実装まで一気通貫で行いたい場合は `fix-lgtm-implement` を使用する。

**重要**: 本スキル自体はソースコードを変更しない。内部で呼び出す `fix`/`plan-lgtm` がそれぞれの副作用（`./tmp/fix-plan.md` の生成・更新）を行う。

## パラメーター

`$ARGUMENTS` は `fix` にそのまま引き継ぐ。PR の URL/番号、または `fixes.md` 等のローカルファイルパス。省略時は `fix` の既定（`./tmp/fixes.md`）に従う。

## ワークフロー上の位置付け

| 前工程 | 本コマンド | 後工程 |
|--------|-----------|--------|
| `/implement` 実装完了 + `/review` or PR レビュー | `/fix-lgtm` 修正計画作成〜LGTM 到達 | `/implement ./tmp/fix-plan.md` 実装実行 |

## 実行条件

`fix` の実行条件（`./tmp/fixes.md`、PR URL/番号、または `./tmp/review/unified.md` のいずれか）を継承する。個別に再定義しない。条件を満たさない場合、`fix` 自体が停止するため本スキルもそこで停止する。

## 実行プロセス

本ワークフローは2フェーズの単線パイプラインであり、独立した確認項目の列挙ではないため `- [ ]` 形式を用いない。

### フェーズ 1: 修正計画の作成

`Skill` ツールで `fix`（`$ARGUMENTS` をそのまま渡す）を呼び出し、`./tmp/fix-plan.md` を生成させる。Cursor 環境の場合は `fix` が実際に書き出したファイルパス（`.cursor/plan.md` 等）を確認し、以降のフェーズではそのパスを使用する。

### フェーズ 2: LGTM ループ

`fix` がユーザー確認待ちで停止した場合は、その回答を待ってから続行する。`fix` が完了せずに終了した場合は `plan-lgtm` を呼び出さず、その旨を報告して終了する。

`fix` の完了は完了報告の先頭行で決める（ファイルの有無では決めない。fix は 0 件のとき fix-plan.md を書かないので、前の周の fix-plan.md が残っていても先頭行で止まる）:

- `直すステップ 0 件` → `plan-lgtm` に進まず、fix の完了報告（再現しなかった Critical・要確認の指摘を含む）を報告して終える
- `修正計画を生成しました: <パス>` で、そのパスのファイルが在る → そのパスを以後の `plan-lgtm`・hash・`verdict` に渡す（以下の `./tmp/fix-plan.md` はこのパスに読み替える）
- どちらでもない → fix が完了しなかった扱いで、`plan-lgtm` を呼ばずにその旨を報告して終える

`fix` の完了を確認できた場合、`Skill` ツールで `plan-lgtm`（引数 `./tmp/fix-plan.md`）を呼び出す。

### フェーズ 3: 完了報告

`plan-lgtm` の完了後、`verdict` の直前に `python3 ~/.claude/scripts/evidence-report.py hash --plan ./tmp/fix-plan.md` で計画の hash を控え（`plan-lgtm` の中の `revise` が計画を書き換えるので、呼ぶ前の hash は使えない）、完了報告に加え、`python3 ~/.claude/scripts/evidence-report.py verdict --skill plan-lgtm --plan ./tmp/fix-plan.md --plan-hash <控えた hash>` の出力で判定を直接確認する（`plan-lgtm` が抜けるときに `tmp/report.md` に書く節で、対象の計画の hash が今の fix-plan.md と一致するもの。書式は `../brief/reference/report.md`。完了報告の自然文にも、ファイルの更新時刻にも頼らない）。`./tmp/plan-review.md` の「総合判定」も読み、食い違えば両方を報告する。呼ぶ前に存在を確かめ（`test -f ~/.claude/scripts/evidence-report.py`）、無ければ「`./setup.sh install` が要る」と報告して止める。rc の扱いは正典（`../brief/reference/report.md`）の終了コードの表に従う（rc=1 は LGTM の記録なし、rc=3 は題材の鍵の手順、rc=2・4・5 は止めて報告）。

その上で以下をまとめて報告する:

- `fix`: 生成した修正項目の総数と優先度別件数、再現しなかった Critical と要確認の指摘の一覧（fix の完了報告から写す。無ければ「なし」）
- `plan-lgtm`: 反復回数と最終判定（`LGTM` / 上限到達で中断 / 要再設計で中断 / 継続選択によりループ再開 → 最終的に上記いずれか / ユーザー中断）。`./tmp/plan-review.md` に見出しが「許容の確認」の指摘があれば、省略せずに列挙する（Warning は LGTM を止めないので、最後の報告で再掲しないと問いが届かない）
- 次のステップ案内: `LGTM` の場合は `/implement ./tmp/fix-plan.md`、中断の場合はユーザーの選択に従う（`fix` での計画再作成、手動修正など）

## 注意事項

`plan-lgtm` を独立スキルとして `Skill` ツール経由で呼び出すことで、LGTM ループのロジックを本スキルに重複実装しない。

本スキルは `implement` を呼び出さない。`LGTM` 到達後の実装は、ユーザーが `/implement ./tmp/fix-plan.md` を明示的に実行する。修正計画作成から実装完了まで確認なしで一気通貫実行したい場合は `fix-lgtm-implement` を使用する。
