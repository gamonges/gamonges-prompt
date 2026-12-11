# Kaka の worker への指示書（雛形）

Kaka が worker を起こすときに渡す指示書。`worker-spec.py spec` がこの雛形の `{…}` を埋めて書く（手で埋めない。工程の並びの検査・push の出し分け・起動先の前提の確認を通すため）。手順は `./worker-launch.md`。

- 持つのは目標・完了条件・工程・禁止事項の 4 節だけ。既知は worker の worktree の `tmp/context.md` に、証拠は `tmp/report.md` に置く（指示書に書かない）
- 起動時に固定する。書き出し先が既にあれば書かず、worker の worktree の中にも書かない（worker が書き換えない）
- 最後の行の印は `worker-spec.py gate` が読む（工程の一覧・PR の前か後か・起動時の報告ファイルの節の数とその範囲の hash・起動の時刻・起動時のブランチ・worktree。Codex の指示書なら CLI が末尾に agent を足す）。消さない

```markdown
## 目標
{目標}

## 完了条件
{完了条件}

## 工程
{工程}

## 禁止事項
{禁止事項}

<!-- worker-spec: steps={工程の一覧} phase={phase} since={since} since_hash={since_hash} started={started} branch={branch} worktree={worktree} -->
```
