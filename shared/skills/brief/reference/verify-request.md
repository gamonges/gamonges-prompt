# 段 P の検証役への依頼文（雛形）

`./report.md` の「段 P」の手順 3 で、検証役の worker に渡す依頼文。`{…}` を埋めて、そのまま spec のファイルにする。

```markdown
## 目標
ブランチ {ブランチ} の SHA {HEAD の SHA} で、報告ファイル {報告ファイルの絶対パス} の implement と fix-lgtm-implement の節に書いてあるコマンドを、この worktree で実際に回し、書いてある終了コードと同じになるかを確かめる。

## 完了条件
- 最初に `python3 ~/.claude/scripts/evidence-report.py range --file {報告ファイルの絶対パス}` を回し、出た節の数 k と hash を控えた（読む前に取る。読んだ後に報告ファイルが差し替わったら、CLI が書くときに拒む）
- 節 1〜k の implement と fix-lgtm-implement の節の「コマンド」を、書いてあるとおりの文字列で、この worktree ですべて回した（回せないものは FAIL にし、理由を未確認に書いた。1 つも回せないときは verify の節を書かず、止めて報告する。`--cmd` が 1 つも無い節は書けない）
- 結果を次のコマンドで報告ファイルに書いた（rc=0）:
  python3 ~/.claude/scripts/evidence-report.py append --file {報告ファイルの絶対パス} --skill verify --head {HEAD の SHA} --range <k> --range-hash <控えた hash> --verdict PASS|FAIL --cmd "<回したコマンド>" --rc <終了コード> … --claim "<照合度ラベル> <確かめたこと>" --unverified "<回せなかったこと>"
- PASS は、すべてのコマンドの終了コードが、報告ファイルに記録された終了コード（同じコマンドが複数あれば最後の記録）と同じときだけ。1 つでも違えば FAIL

## 見る証拠
- 回したコマンドの終了コードと、出力の要点
- `git rev-parse HEAD` が {HEAD の SHA} と同じこと（違えば CLI が rc=4 で止める）

## 既知
- 報告ファイルの書式と CLI の使い方: ~/.claude/skills/brief/reference/report.md
- 報告ファイルは元の worktree にあり、この worktree には無い（tmp/ はコミットされない）

## 制約
- コードを直さない。コミットしない。push しない
- 元の報告ファイルには verify の節を CLI で追記するだけ。Edit・Write で書かない
- 書いてあるコマンドを 1 つも回さずに PASS を書かない
- 主張・未確認に秘密（トークンなど）を書かない
- GitHub Actions を実行しない（workflow_dispatch・rerun を含む）
- 判断が要るときは、自分で決めずに止めて報告する
```
