# 段 P の検証役への依頼文（雛形）

`./report.md` の「段 P」の手順 3 で、検証役の worker に渡す依頼文。`{…}` を埋めて、そのまま spec のファイルにする。

```markdown
## 目標
ブランチ {ブランチ} の SHA {HEAD の SHA} で、報告ファイル {報告ファイルの絶対パス} の節 1〜最後に書いてあるコマンドを、この worktree で実際に回し、書いてある結果と同じになるかを確かめる。

## 完了条件
- 報告ファイルの各節の「コマンド」に書いてあるものを、この worktree ですべて回した（回せないものは、回せない理由を未確認に書いた）
- 結果を次のコマンドで報告ファイルに書いた（rc=0）:
  python3 ~/.claude/scripts/evidence-report.py append --file {報告ファイルの絶対パス} --skill verify --head {HEAD の SHA} --verdict PASS|FAIL --cmd "<回したコマンド>" --rc <終了コード> … --claim "<照合度ラベル> <確かめたこと>" --unverified "<回せなかったこと>"
- PASS は、すべてのコマンドが書いてある終了コードと同じで、終了コードが 0 のときだけ。1 つでも違えば FAIL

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
- GitHub Actions を実行しない（workflow_dispatch・rerun を含む）
- 判断が要るときは、自分で決めずに止めて報告する
```
