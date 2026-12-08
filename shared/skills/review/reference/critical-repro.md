# Critical の再現（review skill 補助）

`/review` の Phase 5.5 で、unified.md の Critical を 1 件ずつ実行で確かめ、証明できたか・できなかったかを unified.md に書く手順の正本。pstack の /interrogate（実行で証明できた指摘だけを残す）の軽量版で、証明できない指摘も消さずに「未証明」と表示する点が違う。判定の名前・行の形・件数の数え方はここだけに置き、`SKILL.md`・fix・worker-launch.md はこのファイルを指す。

## いつ

- Phase 4 で unified.md を書いたときだけ回す（Phase 5 を回したら、その結果を unified.md に統合した後）。Phase 4 が unified.md を書かずに終えたら（観点がすべて未実施など）、Phase 5.5 も回さない
- Critical が 0 件なら実行役を起こさず、ヘッダに `**Critical の再現**: 対象なし（Critical 0 件）` だけを書く

## 1. 形をそろえる

実行役に渡す前に、unified.md の `## ❌ Critical Issues` の節の全件が `### C-<n>. <見出し>` の行と `**ファイル**:` の行を持つことを確かめる。Phase 5（edge の再検証）から写した項目で形が違うもの（`### {EC-1}`・`- **ファイル**:` など）は、`./unified-report-template.md` の Critical の形に揃える（番号は既存の最大の続き）。総数は `### C-` で始まる見出しの数で数え、以後の件数はこの数と合わせる。

## 2. 実行役を 1 本起こす

- 実行役は **1 本だけ**。Claude Code は Agent ツール（`subagent_type: general-purpose`、`run_in_background: false`）、Codex は `spawn_agent`。全 Critical（Claude の観点・Codex・edge の区別なし）を 1 本に渡す
- **再起動しない**。毎回の工程に足す呼び出しを 1 本に保つため。起動の失敗・返りに終端の目印が無い（途中で切れた）・書式違いのときは、その review の Critical の全件を `判定できず` にする
- 起こせない環境（subagent を使えない）でも全件 `判定できず` にして、ヘッダと各 Critical の行を書いてから後へ進む
- 終端の目印 `<!-- repro-end: N -->` の `N` は起動のたびに決める 4 桁の 16 進数（Phase 3 の観点の実行役と同じ理由。修正案のコード例の文字列と取り違えないため）

### 依頼文の雛形

`<…>` を値で埋めて渡す。値はシェル変数のまま渡さない（別の呼び出しは変数を持ち越さない）。

```text
あなたは /review の Critical の再現の実行役。下の Critical を 1 件ずつ、レビューした HEAD のコードに対する実行で確かめ、判定を返す。指摘を直さない。

- 対象の repo（元の worktree）: <repo の絶対パス>
- レビューした HEAD: <Phase 1 の $head_sha の 40 桁>
- PR の差分: <repo の絶対パス>/tmp/review/_pr-diff.snapshot
- 手順・判定・禁止・返りの形: <この review skill の base directory>/reference/critical-repro.md の「3. 手順」〜「6. 返りの形」に従う（パスには空白が入りうるので Read で読む）
- 終端の目印: <!-- repro-end: <N> -->

Critical（unified.md から写す。並びは unified.md のまま）:

### <C-n>. <見出し>
- 指摘元: <エージェント欄>
- ファイル: <ファイル欄>
- 詳細: <本文>
- 修正案: <修正案。無ければ「なし」>
（Critical の数だけ繰り返す）
```

## 3. 手順（実行役）

1. `mktemp -d` で作ったディレクトリの下に `git -C <元の worktree> worktree add --detach <dir>/wt <HEAD>` で使い捨ての worktree を作る。HEAD の commit が無ければ、全件 `未証明（回せず）`（理由「HEAD が無い」）
2. 依存は元の worktree の `node_modules`・gitignore された生成物（codegen の出力など）へ symlink を張る。install・codegen・build はしない（それが要る手段は使わず、`未証明（回せず）`）。張る前に、借りる生成物・依存が対象 HEAD の生成入力・依存宣言（codegen の入力・ロックファイル）に対応するかを、その repo のツールで確かめた手段で確かめる。確かめられなければ、その生成物・依存を読む手段の結果は、通っても落ちても `未証明（回せず）`（理由「借りた生成物と HEAD の対応を確かめられない」）
3. 回す前に `git -C <元の worktree> status --porcelain --ignored --untracked-files=all` の出力をファイルに控える（`--untracked-files=all` が無いと、既にある ignore 対象のディレクトリの中の増減がディレクトリ単位の 1 行に隠れる）
4. Critical ごとに、指摘が主張する「誤った挙動」を 1 文で言い直し、**意図を表す期待**と根拠（計画・仕様・base の挙動・CI の定義・リポジトリの規則のどれか）を書く
5. 再現の手段を 1 つ作る。優先順:
   1. 既存のテスト・検査を、その Critical に関わるものへ絞って回す
   2. 小さな再現スクリプト
   3. 失敗するテストを使い捨ての worktree に足す
   4. 文書の食い違い（PR 本文・計画・手順書）は、食い違う 2 か所を同時に出す `grep`・`gh` の読み取りと、何が出れば食い違いかの判定文
6. 同じ手段を **2 回**回す。重い処理（vitest・jest・型検査・build・テストの全件）は `bash ~/.claude/scripts/heavy-lock.sh <command>` で包む。時間は 1 件につき 2 回の合計で 10 分まで、全体で 30 分まで（heavy-lock の枠待ちも経過時間に数える）。超えたら打ち切って `未証明（回せず）`（理由「時間切れ」）にし、手順 8 の撤去は行う
7. 回した後に `git -C <元の worktree> status --porcelain --ignored --untracked-files=all` を取り、手順 3 で控えた出力と diff で比べる。変わっていれば判定の理由に「元の worktree を変えた: <差分>」と書く。既にあるファイルの中身の書き換え（ignore 対象のキャッシュの更新など）はこの比較に出ない
8. 撤去: 足したファイル（`git -C <wt> status --porcelain --untracked-files=all` で未追跡も拾う）の中身と差分を返りに写してから、足したファイルと symlink を消し、`git -C <元の worktree> worktree remove <dir>/wt`（`--force` を使わない）。消えなければパスを返す

### symlink 越しの書き込みを防ぐ

**脅威の前提**: 対象は自分たち（オーナー・worker）が書いた PR で、実行は implement のテスト実行と同じ権限で走る。使い捨ての worktree はチェックアウト先を分けるだけで、子プロセスを隔離しない（通信・worktree の外への書き込みは止まらない）。OS レベルの隔離は足さない。信頼できない第三者の PR には Phase 5.5 を回さない。

symlink の先は元の worktree の実体なので、ツールが依存の中へキャッシュ・生成物を書くと元の worktree が変わる。

- ツールのキャッシュの置き場が依存（symlink の先）の中なら、キャッシュを切るか、置き場を使い捨ての worktree の中へ向けてから回す。具体の指定はツールと版で違うので、その repo のツールの文書で確かめた指定だけを使う
- 確かめられないツールは、手順 7 の比較で変化が出たら、その Critical の判定の理由に書き、以降の Critical ではそのツールを使わない

## 4. 判定（1 件に 1 つ）

| 判定 | 条件 |
|------|------|
| `証明` | 意図を表す期待で**落ちる**実行（rc≠0。文書の食い違いなら、2 か所が同時に出て判定文に当たる）が、2 回とも同じ結果になった。誤った挙動を「通る」テストで示しただけのもの（特性テスト）は証明にしない |
| `未証明（再現せず）` | 意図を表す実行を 2 回回し、2 回とも期待どおりだった（誤検知の疑い）。手段が借りた生成物・依存（symlink の先）を読むときは、それが対象 HEAD に対応すると手順 2 で確かめられたときだけ |
| `未証明（回せず）` | 環境・依存・時間・HEAD が無い・2 回で結果が割れた（理由「不安定」）・Git の外の資料（PR 本文・tmp の計画）のレビュー時点の版を確定できない・証拠の欠け、などで決められなかった |
| `未証明（手段なし）` | 実行で確かめる手段を作れない（設計判断・将来の変更でしか効かない指摘）。脆弱性の悪用を伴う指摘は実行せず、静的な確認に留めてここに入れる |
| `判定できず` | 実行役が起動しない・返りが途中で切れた・書式違い（全件に付く）。件数の分母から外す |

## 5. 禁止（実行役）

書き込みを禁じるものを列挙する。列挙は例で、許可の一覧ではない。

- 元の worktree・本体の作業ツリーへの書き込み（使い捨ての worktree の中だけに書く）
- install・codegen・build・依存の更新
- commit・push・stash・branch や tag の作成と削除・`worktree remove --force`
- 外の系（GitHub・DB・クラウド・Datadog・Notion など）への書き込み。`gh` は読み取り（`gh pr view`・`gh api` の GET）だけ
- 本番・stg の環境への接続

## 6. 返りの形（実行役）

前置きを付けず、Critical ごとに次の節を unified.md の並びで書き、最終行に終端の目印をそのまま 1 行で書く。

```markdown
### <C-n>
- **判定**: 証明 / 未証明（再現せず） / 未証明（回せず） / 未証明（手段なし）
- **手段**: <1 行。例: 既存の arch spec を 1 ファイルに絞って vitest>
- **期待と根拠**: <意図を表す期待> — <根拠>
- **コマンド**: `<cwd からのコマンド>`
- **rc**: <1 回目> / <2 回目>
- **出力の要点**:（末尾 20 行まで）
- **足したファイル**: <パスと中身。無ければ「なし」>
- **元の worktree の変化**: なし / <差分>
- **理由**: <未証明のときの理由。証明なら「—」>
```

## 7. 受け取り（メイン）

1. 返りの最後の行が依頼文の終端の目印と一致しなければ、全件 `判定できず`
2. 返りに無い ID は `判定できず`
3. `証明` の項目に、コマンド・rc 2 回・期待と根拠・出力の要点が揃っているかを見る。欠けていれば `未証明（回せず）` に下げ、理由に「証拠の欠け」と書く。メインはコマンドを再実行しない（使い捨ての worktree は撤去済みで、重いテストでメインの文脈が膨らむため）
4. `元の worktree の変化` に差分があれば、Phase 4 のコンソール出力の末尾と Phase 6 の未確認に書く
5. 撤去できなかった worktree のパスも同じく書く

## 8. 書く

### `tmp/review/_repro.md`

返りの本文（目印の行は除く）を下の frontmatter の後にそのまま書く。判定を 3 で下げたものは、その節の `**判定**` と `**理由**` を書き換える。

<!-- tmp-frontmatter: tmp/review/_repro.md -->
```markdown
---
type: Review Report
title: PR #{number} の Critical の再現
description: {証明 N / 未証明 M / 判定できず K を 1 文}
status: stable
---
# Critical の再現 — PR #{number}

**HEAD**: `{head_sha}`

{実行役の返りの本文}
```

### unified.md

- ヘッダの `**観点の状態**:` の次の行に `**Critical の再現**: 証明 N / 未証明 M / 判定できず K` を足す（その行が無い古い形なら `**Codex レビュー**:` の次、それも無ければ `**HEAD**:` の次）
- 各 Critical の `**ファイル**:` の行の次に `**再現**: <判定> — <手段の 1 行または理由>（詳細: _repro.md の <C-n>）` を足す
- Critical の節の中の並びを、`証明` → `未証明（回せず・手段なし）` → `未証明（再現せず）` → `判定できず` の順に変える（同じ判定の中は元の順）。📊 の優先対応も同じ順に並べ替える
- **番号は変えない**。unified.md の他の節（優先対応・Info の本文・人間レビュー観点）が `C-n` で参照し、atlas の Notes の変換が `[C-n] 見出し` を重複判定に使うため

### 件数

- `N`＝`証明` の件数、`M`＝`未証明`（理由によらず）の件数、`K`＝`判定できず` の件数
- N+M+K が `### C-` の見出しの数と一致することを、書いた後に確かめる。合わなければ書き直す

## 読む側

| 読む側 | 読むもの |
|--------|---------|
| `/fix` | 各 Critical の `**再現**:` 行と unified.md の `**HEAD**:`（`../../fix/reference/category-examples.md` の「再現の状態で分ける」） |
| Kaka（worker-effect.jsonl） | ヘッダの `**Critical の再現**:` の N・M（`../../brief/reference/worker-launch.md` の 6 節） |
| `review-to-atlas-notes.py` | `**再現**:` 行をメタデータとして Note の本文に入れない |
| series-run の triage | 対象外。triage での再現の状態による仕分けはしない（triage は変えない。別の改善で扱う）。coordinator は unified.md の `**再現**:` 行を見て仕分けてよい。series-run の fix 工程では、fixes.md に選ばれた項目は fix の規則 1（明示の指示）で再現の状態によらず直し、unified.md だけにある Critical は表で分ける。fix-light は unified.md を対象にしない（`../../series-run/reference/stage-type.md` の「軽い fix」） |
