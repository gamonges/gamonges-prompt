---
name: fix-lgtm-implement
description: fix で修正計画を作成し、review-plan と revise を LGTM になるまで自動で繰り返し、最後に implement で実装まで一気通貫実行する。PR レビュー指摘の取り込みから修正実装完了までの自動化、`/fix-lgtm-implement` 呼び出しで使用。
---

`fix → LGTM ループ → implement` を 1 コマンドで一気通貫実行する。`fix` で修正計画を作成し、`plan-lgtm` でその計画を `LGTM` になるまで自動修正し、`LGTM` に到達した場合のみ `implement` で実装を完了する。

**重要**: 本スキル自体はソースコードを変更しない。内部で呼び出す `fix`/`plan-lgtm`/`implement` がそれぞれの副作用（`./tmp/fix-plan.md` の生成・更新、ソースコードの変更）を行う。

## パラメーター

`$ARGUMENTS` は `fix` にそのまま引き継ぐ。PR の URL/番号、または `fixes.md` 等のローカルファイルパス。省略時は `fix` の既定（`./tmp/fixes.md`）に従う。

## ワークフロー上の位置付け

| 前工程 | 本コマンド | 後工程 |
|--------|-----------|--------|
| `/implement` 実装完了 + `/review` or PR レビュー | `/fix-lgtm-implement` 修正計画作成〜実装完了の一気通貫実行 | `/spec-archive` or `/spec-propose` or `/create-pr` |

## 実行条件

`fix` の実行条件（`./tmp/fixes.md`、PR URL/番号、または `./tmp/review/unified.md` のいずれか）を継承する。個別に再定義しない。条件を満たさない場合、`fix` 自体が停止するため本スキルもそこで停止する。

## 実行プロセス

本ワークフローは3フェーズの単線パイプラインであり、独立した確認項目の列挙ではないため `- [ ]` 形式を用いない。

### フェーズ 1: 修正計画の作成

`Skill` ツールで `fix`（`$ARGUMENTS` をそのまま渡す）を呼び出し、`./tmp/fix-plan.md` を生成させる。Cursor 環境の場合は `fix` が実際に書き出したファイルパス（`.cursor/plan.md` 等）を確認し、以降のフェーズではそのパスを使用する。

### フェーズ 2: LGTM ループ

`fix` がユーザー確認待ちで停止した場合は、その回答を待ってから続行する。`fix` が完了せずに終了した場合は `plan-lgtm` を呼び出さず、その旨を報告して終了する。

`fix` の完了は完了報告の先頭行で決める（ファイルの有無や hash では決めない。fix は 0 件のとき fix-plan.md を書かないので、前の周の fix-plan.md が残っていても先頭行で止まる）:

- `直すステップ 0 件` → `plan-lgtm`・`implement` に進まず、fix の完了報告（再現しなかった Critical・要確認の指摘を含む）を最終報告に写して終える
- `修正計画を生成しました: <パス>` で、そのパスのファイルが在る → そのパスを以後の `plan-lgtm`・hash・`implement`・証拠の節に渡す（以下の `./tmp/fix-plan.md` はこのパスに読み替える）
- どちらでもない → fix が完了しなかった扱いで、`plan-lgtm` を呼ばずにその旨を報告して終える

`fix` の完了を確認できた場合、`Skill` ツールで `plan-lgtm`（引数 `./tmp/fix-plan.md`）を呼び出す。

### フェーズ 3: 実装

- `plan-lgtm` の完了報告に加え、`python3 ~/.claude/scripts/evidence-report.py hash --plan ./tmp/fix-plan.md` で計画の hash を控えてから `python3 ~/.claude/scripts/evidence-report.py verdict --skill plan-lgtm --plan ./tmp/fix-plan.md --plan-hash <控えた hash>` の出力が `LGTM` であることを直接確認する（hash を控えてから節を探す間に計画が変わっても、古い LGTM を返さない）（`plan-lgtm` が抜けるときに書く節で、対象の計画の hash が今の fix-plan.md と一致するもの。書式は `../brief/reference/report.md`。完了報告の自然文にも、ファイルの更新時刻にも頼らない）。`./tmp/plan-review.md` の「総合判定」も読み、食い違えば `implement` へ進まず両方を報告する。呼ぶ前に存在を確かめ（`test -f ~/.claude/scripts/evidence-report.py`）、無ければ「`./setup.sh install` が要る」と報告して止める。rc の扱いは正典（`../brief/reference/report.md`）の終了コードの表に従う（rc=1 は LGTM の記録なしで implement へ進まない、rc=3 は題材の鍵の手順、rc=2・4・5 は止めて報告）
- 上記が確認できた場合のみ、`Skill` ツールで `implement`（引数 `./tmp/fix-plan.md`）を呼び出す
- `plan-lgtm` が反復上限到達・要再設計・ユーザー中断等で `LGTM` に至らず終了した場合は、**`implement` へは進まず**その時点の状態をそのままユーザーに報告して終了する

### フェーズ 4: 完了報告

報告の前に、`python3 ~/.claude/scripts/evidence-report.py append --skill fix-lgtm-implement --artifact ./tmp/fix-plan.md --plan ./tmp/fix-plan.md --plan-hash <フェーズ 3 で控えた hash> --verdict <plan-lgtm の最終判定> …` で `tmp/report.md` に束ねの節を足す（内側の `implement`・`plan-lgtm` もそれぞれ自分の節を書く。ここは 3 つをまとめた結果）。コマンドは implement が最後に回したテストの要約、回していなければ `--no-cmd`。rc=4（控えた hash の計画が plan-lgtm で承認されていない）なら、束ねの節は書かれず、「承認されていない計画で実装した」と報告する（implement が計画のチェックボックスを書き換えるのは正常で、照合は控えた hash で行う）。ほかの rc の扱いは正典（`../brief/reference/report.md`）の終了コードの表に従う

`fix`/`plan-lgtm`/`implement` それぞれの実施結果をまとめて報告する:

- `fix`: 生成した修正項目の総数と優先度別件数、再現しなかった Critical と要確認の指摘の一覧（fix の完了報告から写す。無ければ「なし」）
- `plan-lgtm`: 反復回数と最終判定（`LGTM` / 上限到達で中断 / 要再設計で中断 / ユーザー中断）。`./tmp/plan-review.md` に見出しが「許容の確認」の指摘があれば、省略せずに列挙する（implement の前では止めない。plan-lgtm の報告で出した問いは implement の出力の前に流れて埋もれるので、最後の報告で再掲する）
- `implement`: 実施した場合はステップ数・レビューサイクル回数・品質確認結果・要確認のステップの結果（「Red を確かめて直した」「Red が出ないまま明示の指示で直した」「Red を確かめられず直した」「Red が出ず直さなかった」の件数と出典 ID。implement の完了報告から写す）、実施したが完了しなかった場合（ユーザー中断・テスト失敗が解消できない等）は `git status` / `git diff --stat` 等で実際に変更されたファイルを確認した上で未完了である旨と次のアクション（`implement` の再開 or 変更の revert）、未実施の場合はその旨と理由

## 注意事項

`plan-lgtm` を独立スキルとして `Skill` ツール経由で呼び出すことで、LGTM ループのロジックを本スキルに重複実装しない。
