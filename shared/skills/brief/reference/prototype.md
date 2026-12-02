# 試作して推すの正典

ask・grill・design と、Kaka の worker の指示書（工程の節の試作の行）が、試作の規則としてこのファイルをパスで読む。`/sharpen`・`/reframe` は自身では試作せず（出力は会話だけ）、書き直した依頼文・説明から試作の候補としてこのファイルを指す。規則の本文はここだけに置き、読む側は再宣言しない（Codex の常時の指示を増やさないため。AGENTS.md・global-rules には書かない）。

## 1. 既定

実験で決められる選択（どちらが速いか・動くか・壊れないか、のように試せば答えが出るもの）は、聞く前に試作・計測して、推す案を 1 つ添える。

実験で決まらない選択（製品の方向・好み・優先度）は、推す案を先頭に置いてもよいが、選ぶのは人。今までどおり聞いて待つ。

## 2. 置き場

- コードを動かす試作は、使い捨ての worktree で回す。本体の作業ツリーには書かない
- 結果と小さな計測スクリプトは `tmp/proto/` に残す。`tmp/` は commit しない
- ファイル名は試作ごとに別にする: `<題材>-<案>-<n>.<拡張子>`（並行の試作が上書きし合わないため）
- `tmp/proto/` の md には frontmatter を付ける（書式は `python3 ~/.claude/scripts/knowledge.py spec`。tmp/ の md の lint の対象）
- ask の「コードを変更しない」は本体の作業ツリーのことで、使い捨ての worktree と `tmp/proto/` の試作は含まない

## 3. 並行

- 同時に 3〜4 本まで。ロックを取る処理（テストの中でロックを使うもの）は 1〜2 本まで
- 重い処理（型検査・テストの全件・build）は `bash ~/.claude/scripts/heavy-lock.sh <command>` の中で流す（マシン全体の枠を取る。枠の外で流すと hook が止める）

## 4. 取り方

- **Claude Code**: Agent ツールの `isolation: "worktree"` で subagent を起こす
- **Codex**: `spawn_agent` の subagent が、自分で `git worktree add --detach <scratch のパス> HEAD` を打ち、その中で作業する（Codex に worktree を分ける引数は見当たらない）
- subagent を起こせない環境では、逐次に回してよい

## 5. 回収と撤去

- 撤去の前に、結果（計測の出力・`git -C <worktree> diff` の差分）を `tmp/proto/` に写す
- 変更の無い worktree は `git worktree remove <worktree>` で消す
- 変更が残って消えない worktree は `--force` を使わない（破壊的な git の hook の確認の対象で、Codex では止まる）。消さずに、パスを完了報告に書いてオーナーに消してもらう。Claude の `isolation: "worktree"` が変更ありで残した worktree も同じ

## 6. 聞かずに進めてよい範囲（1 段目）

- 使い捨ての worktree と `tmp/proto/` の中で閉じる選択（何をどう試すか・何本回すか・計測の方法）は判断に当たらない。聞かずに進めてよい
- tmp/ の成果物（research.md・grill.md・plan.md）に書く選択と、repo を変える選択は、今までどおり聞いて待つ（2 段目・3 段目は、効果の数が取れるまで開けない。2 段目を開ける仮の線と見直しの時点は `./worker-launch.md` の 6）
- 聞くときは、推す案を選択肢の先頭に置き、他の案も並べる。推す理由に試作の結果を添える

## 7. 証拠

- 試作の結果は、工程の報告ファイル（`tmp/report.md`）の節の「主張」に書く。例: `[Read] 試作 2 本を回し、案 X 1.2s・案 Y 3.4s（tmp/proto/bench-x-1.sh、rc=0）`
- 報告ファイルの「コマンド」の欄には書かない。段 P の検証役は新しい worktree で回すので、tmp/ の試作は再現できない（`./report.md` の「tmp/ に依存する確認は主張に書く」）
- 詳しい比較は research.md・plan.md の「検討した代替案」に書く

## 8. 数える

- worker は完了報告に「試作 N 件・推した案」を書く。試作しなかったときも「試作 0 件」と書く（書き漏れと 0 件を区別するため）
- ask の 4 問の答え（「プロならここまで」）を plan に入れたら、plan の該当箇所に「（ask の 4 問から）」と出典を書く
- この数は Kaka が `./worker-launch.md` の「効果の測定で数えるもの」で集める
