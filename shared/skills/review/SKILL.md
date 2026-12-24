---
name: review
description: PR / 変更差分を専門サブエージェント並列でレビューする。実装完了後の品質確認、`/implement` の後、PR 作成前、`/review` 呼び出しで使用。
---

Perform comprehensive code review using specialized AI agents working in parallel.

**IMPORTANT**: Never modify source files — only output review files. Phase 5.5 の再現の実行役も、書くのは使い捨ての worktree の中だけ。

## 補助ドキュメントへの参照

**必ず読む**（起動したら必ず通るフェーズで使う）:

| 補助ドキュメント | 読むタイミング |
|------------------|----------------|
| `./reference/project-detection.md` | Phase 1.5 でプロジェクト種別を判定する時 |
| `./reference/codex-reviewer.md` | Phase 3 で Codex を起動する時 / Phase 4 で待ち合わせて指摘を写す時 |
| `./reference/review-core.md` | Phase 2 で判断事項の候補を挙げる時 / Phase 3 で依頼文を作る時 / Phase 4 と根拠の確認の段で判定の重さ・根拠・判断事項を決める時（判定・判断事項・機械の決まりの扱いの正本。pr-explain と共通） |
| `../pr-explain/reference/repo-lenses.md` | Phase 1.8 で観点ファイルを探す時（探し方と書式。pr-explain と共通） |

**条件付きで読む**:

| 補助ドキュメント | 読むタイミング |
|------------------|----------------|
| `./reference/edge-case-reverification.md` | Critical Issue が出た時 / 境界値・並行処理・テナント分離・トランザクション境界を含む変更の時 / 既存テストカバレッジが低い領域を変更した時 |
| `./reference/critical-repro.md` | Phase 5.5 に入る時（Phase 4 で unified.md を書いた時） |

「念のため全部読む」は禁止。条件付きの表はトリガー条件に該当する場合のみ読み込む。

## Execution Conditions

```
/review [<PR>] [--lenses <dir>]
```

- `--lenses <dir>`: 観点ファイルのディレクトリ。省略時は環境変数 `PR_EXPLAIN_LENSES_DIR`（Phase 1.8）
- Pull Request exists for the current branch (draft or opened), OR the user appended a PR link or number after the command. Either way, the PR must be open and its head branch must be the current branch (the diff is taken from the local `HEAD`).
- If not met: stop immediately, notify the user, do not proceed.
- 例外: `--eval`（評価用の入口。過去の head を回し直して効果を数えるため）のときは PR を要しない。条件と飛ばす段は「評価用の入口」の節

## 評価用の入口（`--eval`）

```
/review --eval --base <base の sha> [--pr <owner>/<repo>#<n>] [--lenses <dir>]
```

今の作業ツリーの HEAD を head とし、`<base>...HEAD` の差分をレビューする（過去の PR の指摘の時点の head を detached で checkout した使い捨ての worktree で回す）。

- 止める条件: `--base` が無い・作業ツリーが dirty（`git --no-optional-locks status --porcelain` が空でない）・`git merge-base --is-ancestor <base> HEAD` が失敗する
- 出力先: `out_dir=./tmp/review-eval`（通常は `./tmp/review`）。消去・観点の出力・スナップショット・`_overview.md`・unified.md・Phase 5 の edge の出力のすべてを `$out_dir` に向ける。`./tmp/review/` には触れない（通常のレビューの結果を消さない・/fix と atlas の変換が評価の結果を読まないため）。以下の本文の `tmp/review/` は `$out_dir` と読み替える
- 飛ばす段: PR の確定（Phase 1 の PR の検査）・Phase 1.6（CI の取得）・Phase 5.5（Critical の再現。ヘッダに `**Critical の再現**: 対象外（評価）` と書く。評価の worktree は依存が入っておらず再現が揺れ、採点は再現を使わないため）・Phase 6（証拠の節。評価の worktree の `tmp/report.md` は工程の証拠ではないため）
- PR の情報: `--pr` があれば `gh pr view <n> -R <owner>/<repo> --json title` だけを読む（読み取り）。本文は今の版で指摘の時点の版を取れないので読まず、`pr_body` は「なし（評価）」
- unified.md の `**PR #…**` 行の代わりに `**評価**: base <sha> / head <sha>（PR <ref か なし>）` を書く。atlas の変換（`review-to-atlas-notes.py`）は PR 番号の行が無いと止まる。評価の結果を atlas の Notes に流さないため、止まるのが正しい
- GitHub へは書き込まない（`gh pr comment`・`gh pr review`・`gh api` の GET 以外を使わない）

## Subagent Output Template

各観点の実行役は結果を最終メッセージで返し、**メインが** `./tmp/review/{agent-name}-review.md` に書く（`{agent-name}` は観点名。受け取り方は Phase 3 の「3. Launch all selected subagents in parallel」の末尾）。

PR が確定した後（ブランチから探す経路でも、引数で PR を渡す経路でも）、`./tmp/review/` の既存ファイルを確認せず消してから書く（前回の `_ci-failures.md` や、今回走らないレビュアーの `*-review.md` を、Phase 4 が今回の結果として読むため）。レビューはその時点の差分に対して毎回作り直す契約で、`tmp/` の成果物を黙って上書きしない規約（`AGENTS.md`）の対象外。消す手順は Phase 1 の bash ブロックにある。

**File path rules**: Always use relative paths from project root with `L{number}` line format (e.g. `src/apps/app/src/routes/_staff/file.tsx:L42-50`). Never use bare file names.

<!-- tmp-frontmatter: tmp/review/{agent-name}-review.md -->
```markdown
---
type: Review Report
title: {Agent Name} Review — PR #{number}
description: {このレビュアーの観点と指摘の要約を 1 文}
status: stable
---
# {Agent Name} Review — PR #{number}

## レビュー結果

### ❌ Critical Issues

1. **問題タイトル**
   - **確信度**: High / Medium / Low
   - **カテゴリ**: correctness | security | performance | design | naming | accessibility | testing | consistency
   - **ファイル**: `src/full/path/to/file.tsx:L42-50`
   - **根拠**: `<正本の path>:L<n>` ／ `<lint・arch spec の規則 ID>` ／ `<汎用の規則 ID（G-behavior 等）>` ／ `<観点ファイルの path>:L<n>`（オーナー固有の観点）（`review-core.md` の 4。示せなければ空のまま書く）
   - **期待の出どころ**: `<呼び出し元・仕様・テストの path>:L<n>`（根拠が汎用の規則 ID のときだけ。名指しできるが手元で開けない資料なら、`review-core.md` の 4 の `(要確認)` の形で名前と理由を書き、`**確かめ方**:` の行を足す）
   - **壊れる行**: `<path>:L<n>`（根拠が汎用の規則 ID のときだけ）
   - **当たる行**: `<path>:L<n>`（根拠が観点ファイルの観点のときだけ。重複・統一なら対になる箇所も）
   - **該当箇所**: 具体的なコードや説明
   - **理由**: なぜ問題か
   - **修正案**: 具体的な修正方法（コード例付き）

### ⚠️ Minor Issues

(same format)

### ℹ️ Info & Questions

(same format)

### 👤 判断事項

{0 件なら `判断事項なし（0 件）` の 1 行。定義は `review-core.md` の 5}

1. **【<種類（①〜⑦の名前）>】タイトル**
   - **ファイル**: `src/full/path/to/file.tsx:L42`
   - **消せるか**: …
   - **代替案と却下理由**: …
   - **下書き（了承）**: …
   - **下書き（要相談）**: …

### 読んだ正本

- `<渡されたパスのまま。1 本 1 行>`（全文 / <読んだ範囲と理由> / 読んでいない: <理由>）
- 機械の決まり: 読んだ設定・workflow・スクリプト・spec のパスと、当たった arch spec の状態（`review-core.md` の 8 の表のどれか）。観点ファイルが無ければ「従来の CI exclusion rule」

### ✅ Good Points

1. **良い実装のタイトル** — 具体的な説明

{終端の目印}
```

**Notes**:
- 最終行の `{終端の目印}` は、依頼文で渡した `<!-- review-end: N -->` の 1 行に置き換えて必ず書く（呼び出し元が返りの途中切れを見分ける唯一の手がかりのため。`*-review.md` には呼び出し元が除いて書く）
- 該当なしのセクションは省略すること（`### 👤 判断事項` と `### 読んだ正本` は省略せず、0 件・「なし」でも書く）
- Critical・Minor の各項目に `**根拠**:` の行を必ず書く（示せなければ値を空にして残す。Info への移動は集約段が行う）
- **coverage 優先**: finding 段では確信度・重要度に関わらず気づいた問題を全て報告する。各 finding に確信度（High/Medium/Low）とカテゴリ（severity 相当）を必ず付す。フィルタや並べ替えは集約段（Phase 4）で行うため、ここで Low confidence を理由に握りつぶさない

## Review Agents

下の 6 つは**観点**の名前で、agent の定義ではない。実行役は読み取り専用の `pr-lens-reviewer`（`subagent_type`）で、観点ごとに 1 本起動する（書き込みを持たない実行役に点検させ、ファイルへの書き込みと集約はメインが持つため）。この指定は観点表の観点だけに当て、Phase 5 の edge 再検証の subagent には当てない。

| Agent | Role |
|-------|------|
| **pm-reviewer** | 要件整合性、受入基準、UX 一貫性 |
| **code-quality-reviewer** | テスト品質、命名、DRY、設計原則、エッジケース（言語・フレームワーク非依存の汎用品質） |
| **frontend-reviewer** | UI コンポーネント、state 管理、パフォーマンス、React hooks、TanStack Router/Query、Web 標準、アクセシビリティ、デザインシステム準拠 |
| **backend-reviewer** | サーバーサイドアーキテクチャ、API 設計、データ整合性、CQRS 検証、テナント分離、エラーハンドリング設計 |
| **database-reviewer** | PostgreSQL、Prisma ORM、マイグレーション、クエリ最適化 |
| **infrastructure-reviewer** | AWS、Terraform、CI/CD |

## Execution Process

### Phase 1: Collect PR Context

`--eval` のときは、下の PR の確定のブロックの代わりに次を流し、`# Collect metadata & diff` の `base_branch`・`pr_title`・`pr_body` の 3 行も流さない（ここで決める）。以後の段は `$out_dir` に書く。

```bash
# --eval: 評価用の入口（PR の確定と CI を飛ばす）
out_dir=./tmp/review-eval
base_branch="<--base の sha。無ければ空>"
eval_pr="<--pr の <owner>/<repo>#<n>。無ければ空>"
if [ -z "$base_branch" ]; then
    echo "--eval needs --base <sha>"; exit 1
fi
if [ -n "$(git --no-optional-locks status --porcelain)" ]; then
    echo "--eval needs a clean worktree"; exit 1
fi
if ! git merge-base --is-ancestor "$base_branch" HEAD; then
    echo "--base $base_branch is not an ancestor of HEAD"; exit 1
fi
pr_number=eval
pr_title="なし"
if [ -n "$eval_pr" ]; then
    pr_title=$(gh pr view "${eval_pr##*#}" -R "${eval_pr%#*}" --json title --jq '.title') || pr_title="なし（取得失敗）"
fi
pr_body="なし（評価）"
# 前回の評価の結果だけを消す（./tmp/review は触らない）
find "$out_dir" -mindepth 1 -maxdepth 1 -type f -delete 2>/dev/null; mkdir -p "$out_dir"
```

`--eval` でないときは `out_dir=./tmp/review` として次を流す。

```bash
out_dir=./tmp/review
# Verify PR exists（引数の PR 番号または URL があればそれを使い、無ければ今のブランチの open な PR を探す）
current_branch=$(git branch --show-current)
if [ -z "$current_branch" ]; then
    # detached HEAD。gh pr list --head "" は全 PR を返し、無関係な PR を拾う
    echo "No branch (detached HEAD): cannot determine the PR"
    exit 1
fi
pr_number="<引数の PR 番号または URL。無ければ空>"
if [ -z "$pr_number" ]; then
    pr_number=$(gh pr list --head "$current_branch" --state open --json number --jq '.[0].number')
fi
if [ "$pr_number" = "null" ] || [ -z "$pr_number" ]; then
    echo "No PR found for branch: $current_branch"
    exit 1
fi
# PR を確かめ、URL で渡されても番号にそろえる。以後は番号で今のリポジトリの PR を引くので、別のリポジトリの URL なら止める
pr_url=$(gh pr view "$pr_number" --json url --jq '.url') || { echo "PR not found: $pr_number"; exit 1; }
pr_number=$(gh pr view "$pr_url" --json number --jq '.number')
if [ "$(gh pr view "$pr_number" --json url --jq '.url' 2>/dev/null)" != "$pr_url" ]; then
    echo "PR $pr_url is not in this repository"
    exit 1
fi
# open の PR に限る（Execution Conditions）。差分はローカルの HEAD から取るので、今のブランチの PR でなければ止める
# フォーク PR はブランチ名が同じでも別物（--head も headRefName もブランチ名しか見ない）
pr_state=$(gh pr view "$pr_number" --json state --jq '.state')
pr_head=$(gh pr view "$pr_number" --json headRefName --jq '.headRefName')
pr_fork=$(gh pr view "$pr_number" --json isCrossRepository --jq '.isCrossRepository')
if [ "$pr_state" != "OPEN" ] || [ "$pr_head" != "$current_branch" ] || [ "$pr_fork" != "false" ]; then
    echo "PR #$pr_number is $pr_state on branch $pr_head (current: $current_branch). Review needs the open PR of the current branch"
    exit 1
fi

# PR が確定した直後に、前回の結果を消す（どちらの経路でもここを通る）。PR の確認より前で消すと、
# PR の無いブランチで実行したときに /fix が読む前回の unified.md まで消える。
# rm -f ./tmp/review/* は zsh では空のディレクトリで no matches found になるので find で消す
find "$out_dir" -mindepth 1 -maxdepth 1 -type f -delete 2>/dev/null; mkdir -p "$out_dir"

# Collect metadata & diff（--eval では次の 3 行を流さない）
base_branch=$(gh pr view "$pr_number" --json baseRefName --jq '.baseRefName')
pr_title=$(gh pr view "$pr_number" --json title --jq '.title')
pr_body=$(gh pr view "$pr_number" --json body --jq '.body')
# ここから下は --eval でも流す
head_sha=$(git rev-parse HEAD)  # unified.md のヘッダに書く。Notes の変換スクリプトがこの SHA と HEAD の一致で鮮度を判定する
changed_files=$(git diff --name-only "${base_branch}...HEAD")
full_diff=$(git diff "${base_branch}...HEAD")
commit_log=$(git log --oneline "${base_branch}...HEAD")
diff_lines=$(git diff --stat "${base_branch}...HEAD" | tail -1)
```

Phase 1 で決めた変数（`$out_dir`・`$pr_number`・`$base_branch`・`$full_diff`・`$commit_log` 等）は Phase 1.6 以降の bash ブロックでも使う。同じシェルで続けて実行するか、別の呼び出しにするなら `# Collect metadata & diff` 以降の取得だけをやり直す（PR の確定と消去は流し直さない。流し直すと Phase 1.6 が書いた今回の `_ci-failures.md` を消す。空のまま `gh pr checks ""` を呼ぶと別の PR の CI を見て、空の差分をレビューに渡す）。

### Phase 1.6: Collect CI Status

`--eval` では行わない（`$pr_number` が PR を指さず、`gh pr checks` が別の PR を見るため）。

PR の CI チェック結果を取得し、失敗があれば `tmp/review/_ci-failures.md` に記録する。後続の Phase 4 で unified.md の先頭セクションとして提示する。

```bash
mkdir -p "$out_dir"
ci_checks=$(gh pr checks "$pr_number" --json name,state,bucket,link 2>/dev/null || echo "[]")
failed_checks=$(echo "$ci_checks" | jq -c '.[] | select(.bucket == "fail")')
```

`failed_checks` が空でない場合のみ以下を実行:

1. 各 job の `link` フィールドから run ID を抽出（URL パターン `/runs/<id>/` の `<id>` 部分）
2. `gh run view <run-id> --log-failed | tail -n 30` で末尾 30 行を取得
3. job 名 / bucket / link / log の末尾 30 行をまとめて `tmp/review/_ci-failures.md` に保存

出力の先頭には次の frontmatter を置く（書式は `python3 ~/.claude/scripts/knowledge.py spec`）:

<!-- tmp-frontmatter: tmp/review/_ci-failures.md -->
```yaml
---
type: Review Report
title: PR #{number} の CI の失敗
description: {失敗した job の数と名前を 1 文}
status: stable
---
```

`gh pr checks` 実行不可（gh 未認証等）または空配列の場合は `_ci-failures.md` を作成しないだけで処理は続行する（CI 失敗未検出として扱う）。

### Phase 1.7: Static Scan

リポジトリが ast-grep の規則（`sgconfig.yml`）を持つときだけ、差分のファイルにかける。規則はリポジトリが持ち、ここは実行と受け渡しだけを行う。どの分岐でも結果を `$static_scan` に 1 行で残し、Phase 2.5 で `_overview.md` に書く（黙って何もしない分岐を作らない）。ブロックの最後に出力する 1 行が `$static_scan` の値なので、それを控えて Phase 2.5 で使う（別の Bash 呼び出しではシェル変数が残らない。`base_branch`・`out_dir` も同じなので、Phase 1 の値をこの呼び出しの中で代入してから実行する。Phase 1.7 を流し直すと、前回の結果を消してから作る）。

```bash
mkdir -p "$out_dir"
# 前回の結果を消す。残すと、ヒットの無い今回の実行でも古いヒットが今回の結果として渡る
rm -f $out_dir/_static-scan.md $out_dir/_static-scan.rows $out_dir/_static-scan.err $out_dir/_static-scan.paths
root=$(git rev-parse --show-toplevel)
# 判定は先に当たったもので止める
if [ ! -f "$root/sgconfig.yml" ]; then
  static_scan="規則なし（sgconfig.yml が無い）"
elif ! command -v ast-grep >/dev/null 2>&1; then
  # xargs に起動させてからでは、stdout が空の「失敗」と区別できない
  static_scan="未導入（ast-grep が無い）"
elif [ -z "${base_branch:-}" ]; then
  # 空のままだと差分は HEAD...HEAD になり、「対象なし」に化ける
  static_scan="失敗（base_branch が空。Phase 1 の取得をやり直す）"
elif ! git diff --name-only --diff-filter=d -z "${base_branch}...HEAD" > $out_dir/_static-scan.paths 2> $out_dir/_static-scan.err; then
  static_scan="失敗（$(head -n 1 $out_dir/_static-scan.err)）"
else
  if [ ! -s $out_dir/_static-scan.paths ]; then
    # GNU xargs は空入力でも 1 回起動し、パスの無い scan は $root 全体を走査する
    static_scan="対象なし（差分に検査対象のファイルが無い）"
  else
    # --config を明示するのは、ast-grep が親ディレクトリへ設定を探し、repo の外の設定を拾うため。
    # `--` は、差分のファイル名をオプションとして読ませないため（`--max-results=1` という名前のファイルで残りのヒットが黙って落ちる）
    (cd "$root" && xargs -0 -r ast-grep scan --config "$root/sgconfig.yml" --json=stream --) \
      < $out_dir/_static-scan.paths \
      > $out_dir/_static-scan.jsonl 2> $out_dir/_static-scan.err
    # error 重大度のヒットは、成功でも定型の 2 行を stderr に出して非 0 で終わる。
    # xargs の終了コード（GNU 123・BSD 1）もヒットと失敗を区別しないので、定型行を除いた stderr で判定する
    # 空行は別の -e にする（macOS の grep は空の選択肢 `(…|)` を構文エラーにする）。
    # grep 自体が失敗したら元の stderr を使う（捨てると失敗が 0 件に化ける）
    grep -v -E -e '^Error: [0-9]+ error\(s\) found in code\.$' \
      -e '^Help: Scan succeeded and found error level diagnostics in the codebase\.$' -e '^$' \
      $out_dir/_static-scan.err > $out_dir/_static-scan.err.real
    [ $? -le 1 ] || cp $out_dir/_static-scan.err $out_dir/_static-scan.err.real
    hits=$(grep -c . $out_dir/_static-scan.jsonl)
    err_head=$(head -n 1 $out_dir/_static-scan.err.real)
    if [ "$hits" -gt 0 ] && [ -n "$err_head" ]; then
      static_scan="一部失敗（${hits} 件、$out_dir/_static-scan.md・${err_head}）"
    elif [ "$hits" -gt 0 ]; then
      static_scan="${hits} 件（$out_dir/_static-scan.md）"
    elif [ -n "$err_head" ]; then
      static_scan="失敗（${err_head}）"
    else
      static_scan="0 件"
    fi
    if [ "$hits" -gt 0 ]; then
      # range の行は 0 始まり。message の改行は表の行を割るので空白にする。
      # 失敗したら rows を消す（リダイレクトで jq の前に作られるので、残すと途中までの rows から md が作られる）
      jq -r '"| `\(.file):L\(.range.start.line + 1)` | \(.ruleId) | \(.message | gsub("[\\r\\n]+"; " ") | gsub("\\|"; "\\|")) |"' \
        $out_dir/_static-scan.jsonl > $out_dir/_static-scan.rows \
        || { rm -f $out_dir/_static-scan.rows; static_scan="一部失敗（${hits} 件、rows の生成に失敗）"; }
    fi
    # err は失敗の証拠なので、定型行以外があるときだけ残す
    if [ -n "$err_head" ]; then mv $out_dir/_static-scan.err.real $out_dir/_static-scan.err; else rm -f $out_dir/_static-scan.err $out_dir/_static-scan.err.real; fi
    rm -f $out_dir/_static-scan.jsonl
  fi
fi
# 後始末は全分岐の後に置く（git diff が失敗した分岐にも paths が残りうる）。空の err は失敗の証拠ではないので消す
rm -f $out_dir/_static-scan.paths
[ -s $out_dir/_static-scan.err ] || rm -f $out_dir/_static-scan.err
echo "$static_scan"
```

`tmp/review/_static-scan.rows` があるときだけ、次の形で `tmp/review/_static-scan.md` を作り、rows を消す（ヒットが 0 件なら作らない）:

<!-- tmp-frontmatter: tmp/review/_static-scan.md -->
```yaml
---
type: Review Report
title: PR #{number} の静的検査のヒット
description: {ヒットの件数と規則 ID を 1 文}
status: stable
---
```

本文は見出し `# 静的検査のヒット` と、`| file:L | 規則 ID | メッセージ |` の表（rows の各行）。

### Phase 1.5: Detect Project Type

Detect the project type to determine which agents and rules to use. 判定手順は `./reference/project-detection.md` を参照する。

Result: `project_type` = `frontend` | `backend` | `unknown`（判定不能時は全エージェントを候補にする）

### Phase 1.8: 観点ファイル

repo 固有の正本の索引・機械で止まる決まり・観点は、skill の外の観点ファイルに置く（公開 repo の skill に社内固有の中身を書かないため）。探し方と書式の正本は `../pr-explain/reference/repo-lenses.md`（pr-explain と同じファイルを読む）。

1. 引数 `--lenses <dir>` か環境変数 `PR_EXPLAIN_LENSES_DIR` のディレクトリから `<repo 名>.md` を探す。repo 名は `git remote get-url origin` の末尾から `.git` を除いたもの（owner を除く）
2. 節の有無で扱いを決める（観点ファイルの形が新旧どちらでも回るように）:

| 観点ファイル | 正本の渡し方（Phase 3） | 機械の決まり | ヘッダに書く `**観点ファイル**:` |
|---|---|---|---|
| `## 正本の索引` の節がある | 索引の入口の正本・下の 3 で選んだ正本・変更パスに当たる補いの行（`review-core.md` の 7） | `## 機械で止まる決まり` の節があれば `review-core.md` の 8、無ければ従来の CI exclusion rule | `<パス>` |
| ファイルはあるが `## 正本の索引` が無い（古い形） | Phase 3 の固定の規則の表（存在を確かめたものだけ） | 従来の CI exclusion rule | `観点ファイルは古い形（<パス>）` |
| ファイルが無い・ディレクトリの指定が無い | 同上 | 同上 | `観点ファイルなし（探した場所: <パス か 指定なし>）` |

3. 新しい形（表の 1 行目）では、追加の正本をここで選ぶ（実行役には選ばせない）。索引の入口の正本の `選び方:` の指示（節を名指しする形・規則の文の形のどちらでも）を head で当て、Phase 1 の `changed_files` と差分の中身に照らして選ぶ。手順・名前の解決・迷ったときの倒し方は `review-core.md` の 7。選んだ正本ごとに `選んだ正本: \`<path>\`（条件: <当たった条件か glob>・例: \`<差分のパス>\`）` の 1 行を控える。解決できない名前は `解決できない: <名前>`、`選び方:` が無い・名指しした節が head に無いときは `選び方なし` か `選び方の節が head に無い: <節名>` を控える（このときだけ実行役が入口から選ぶ。どちらの場合も、Phase 3 の依頼文には `選び方なし` と書いて渡す）
4. 渡すパス（索引の入口の正本・3 で選んだ正本・補いの行・固定の表の規則）は、渡す前に head で存在を確かめる（`git cat-file -e HEAD:<path>`）。無いものは渡さず、`_overview.md` の `## 観点ファイル` に「head に無い: <path>」と書く（実在しない規則を渡すと、実行役が読めずに根拠が空になるため）
5. 新しい形で、`## 機械で止まる決まり` に `review-core.md` の 8 の「CI が lint を流さない repo」の行があれば、同じ項目に従って head で 1 回確かめ、結果の 1 行（`CI の lint: …`）を控える。行が無ければ何もしない
6. 結果（観点ファイルの状態の 1 行・渡す正本の一覧と 3 の選んだ理由・機械の決まりの扱い（5 の `CI の lint: …` の行を含む））を控え、Phase 2.5 で `_overview.md` の `## 観点ファイル` に書く

### Phase 2: PR Overview Analysis

The main agent analyzes the PR holistically before launching subagents. This analysis is included in the unified report and provided to each subagent.

**Analyze** PR title/body, commit history, changed files, and diff to produce:

1. **修正の目的** — この PR が解決する課題・要件（1-3文）
2. **アプローチ** — 技術的アプローチ（箇条書き）
3. **設計・アーキテクチャ判断** — 新規パターン導入、レイヤー構成変更、データフロー変更（該当する場合のみ）

   **Backend project の場合は以下も分析する:**
   - トランザクション境界の設計（startTx の粒度、ネストの有無）
   - CQRS 境界の保持（Command/Query の分離）
   - テナント分離の取り扱い（organizationId のフロー）

4. **影響範囲** — 影響するモジュール・機能、リグレッションリスク
5. **判断事項の候補** — この PR が持ち込むもので、引き受けるかを人が決めるもの。定義（7 種類・4 点・結論を書かない・0 件の書き方）は `./reference/review-core.md` の 5。ここでは差分から候補を挙げ（種類と `path:L` の 1 行ずつ）、観点の実行役の判断事項と Phase 4 で突き合わせる。0 件なら「判断事項の候補なし」と書く。テナント分離・トランザクション境界は判定の観点として項目 3 の backend の行で扱い、ここには置かない

6. **横展開の確認対象** — この PR の中で導入・適用した規約・パターン（コードやテストの書き方。判別子・網羅性チェック・例外の変換の形・並行性の対策など）を列挙する。拾う元は、レビュー指摘を直したコミット（`fix` のコミット・コミットメッセージに指摘への対応とあるもの）と、`./tmp/fix-plan.md` があればその「横展開」欄。それぞれについて、この PR で足した兄弟（同じ形のもの。範囲の決め方は `fix` フェーズ 4 の「横展開確認」の (b) と同じ）に当たっていない箇所が無いかを、サブエージェントが確かめる対象として書く。PR の前からある兄弟は対象にしない（同じ不揃いがあれば 1 行添えるだけ）。ただし並行性の対策は、`fix` の (a) と同じく、PR の前からあるものを含めて同じ共有リソースに書き込む入口すべてを対象にする（書き込みの入口は 1 つでも漏れると対策を迂回されるため）。計画・コミットメッセージ・コメントで引き継ぎと明記したものは、引き継ぎ先を添えて対象から外す。該当が無ければ「該当なし」と書く

### Phase 2.5: Snapshot Shared Context

並列起動するサブエージェントに同じ context を inline で配信すると重複コストが大きい（agent 数 × 数百トークン）。共有コンテキストをスナップショットとして保存し、サブエージェントには **「これらを読め」** とパス参照のみを渡す方式に切り替える。

<!-- tmp-frontmatter: tmp/review/_overview.md -->
```bash
mkdir -p "$out_dir"

# PR 差分とコミット履歴のスナップショット
echo "$full_diff" > $out_dir/_pr-diff.snapshot
echo "$commit_log" > $out_dir/_commits.snapshot

# Phase 2 の分析結果（修正の目的 / アプローチ / 設計判断 / 影響範囲 / 判断事項の候補 / 横展開の確認対象）と Phase 1.8 の観点ファイル
cat > $out_dir/_overview.md <<'EOF'
---
type: Review Report
title: {PR タイトル}
description: {PR の修正の目的の 1 文}
status: stable
---
# PR Overview

## 修正の目的
...

## アプローチ
...

## 設計・アーキテクチャ判断
...

## 影響範囲
...

## 判断事項の候補
...

## 横展開の確認対象
...

## 観点ファイル
{Phase 1.8 の状態の 1 行・渡す正本の一覧・3 の `選んだ正本:` の行（条件・例）と `解決できない:`・`選び方なし`・`選び方の節が head に無い:` の行・機械の決まりの扱い。head に無くて渡さなかったパスも}

## 静的検査
{Phase 1.7 の $static_scan の 1 行。規則なし・未導入・対象なし も省かずに書く}
EOF
```

Phase 3 で各サブエージェントには以下のみを渡す:
- PR メタデータ（番号、ベースブランチ、変更ファイル数）
- スナップショットファイルのパス（`tmp/review/_pr-diff.snapshot`, `tmp/review/_overview.md`。`tmp/review/_static-scan.md` があればそれも）
- 観点別チェックリスト（agent 固有）
- 出力テンプレート

### Phase 3: Select & Execute Agents

#### 1. Determine diff scale

| Scale | Condition | Max agents |
|-------|-----------|-----------|
| Small | < 100 lines changed | 2 |
| Medium | 100-500 lines changed | Standard selection |
| Large | > 500 lines changed | All applicable |

#### 2. Select agents by project type and changed files

下の表の `Rules to provide` は、観点ファイルが無い・古い形のとき（Phase 1.8 の表の 2・3 行目）の固定の一覧。渡すのは Phase 1.8 の 4 で head に存在を確かめたものだけ。観点ファイルに `## 正本の索引` があるときは、`Rules to provide` の代わりに、索引の入口の正本・Phase 1.8 の 3 で選んだ正本・変更パスに当たる補いの行（存在を確かめたもの）をすべての観点に渡す（追加の正本はメインが選び、実行役は選ばない。Phase 1.8 の 3 が `選び方なし` のときだけ実行役が入口から選ぶ。`./reference/review-core.md` の 7）。`—` の観点にも渡す。

**Frontend project** (`project_type = frontend`):

| Agent | Condition | Rules to provide |
|-------|-----------|-----------------|
| pm-reviewer | UI/API/ビジネスロジックの変更を含む場合 | — |
| code-quality-reviewer | ソースコード（.ts/.tsx）の変更を含む場合 | `coding-rule.mdc`, `project-structure.mdc` |
| frontend-reviewer | フロントエンドファイルの変更を含む場合 | `coding-rule.mdc`, `project-structure.mdc`, `typography.mdc`, `icon.mdc`, `deprecated-shadcn.mdc`, `data-table-impl.mdc`, `crud-patterns-impl.mdc` |
| infrastructure-reviewer | インフラファイルの変更を含む場合 | — |

**Backend project** (`project_type = backend`):

| Agent | Condition | Rules to provide |
|-------|-----------|-----------------|
| pm-reviewer | API/ビジネスロジックの変更を含む場合 | — |
| backend-reviewer | ソースコード（.ts）の変更を含む場合 | `architecture.mdc` 要約, `coding-rule.mdc` 要約, backend checklist（後述） |
| code-quality-reviewer | ソースコード（.ts）の変更を含む場合（重複・共通化・命名・テスト品質を backend でも見るため） | `coding-rule.mdc` |
| database-reviewer | Prisma スキーマ・マイグレーション・QueryService・Repository・.prisma ファイルの変更、またはソースコードファイル（.ts/.tsx 等。Markdown・ドキュメント類は対象外）内で `SELECT ... FROM ...` / `INSERT INTO ...` / `UPDATE ... SET ...` のように SQL キーワードが文単位で共起する文字列リテラルがある場合、`athena`/`sql`/`query-builder` 等のパス・識別子命名を含む場合 | `coding-rule.mdc`（DB 関連セクション）, database checklist（後述） |
| infrastructure-reviewer | Dockerfile, docker-compose, CI, AWS 設定の変更を含む場合 | — |

**Unknown project** (`project_type = unknown`): 従来通り、変更ファイルの種類に基づいて全エージェントから選択する。

差分が `tsconfig*.json`・eslint の設定ファイル（`eslint.config.*`・`.eslintrc*`）を変え、上の表で選んだ観点が 0 本のときは、`project_type = backend` なら backend-reviewer、それ以外なら code-quality-reviewer を 1 本起動する（設定ファイルだけの PR で、型の推奨との差を見る観点が 1 本も起動しないのを防ぐため）。

Small scale の場合、最も関連性の高い2エージェントのみ起動する。この本数と上の Max agents は Claude のレビュアーだけを数える。Codex は規模によらず別に 1 本起動する（3 の末尾）。

#### Backend / Database checklist (backend project only)

backend-reviewer / database-reviewer 起動時に渡すチェックリスト（必須 + 推奨 + Prisma 固有）は **`./reference/backend-checklist.md`** を参照。inline 指示として渡せる形式で記載されている。

#### 3. Launch all selected subagents in parallel

起動は `subagent_type: pr-lens-reviewer`。依頼文に観点名と、観点表（Review Agents）の Role の 1 行を入れる。依頼文に入れる項目が無いときは「なし」と書く（実行役は書かれていない項目を欠けとして返すため）。依頼文には終端の目印 `<!-- review-end: N -->` も入れる。`N` は起動のたびに（観点ごと・再起動でも）メインが決める 4 桁の 16 進数で、観点ごとに控えて受け取り方の正規化で使う（値を毎回変えるのは、修正案のコード例に入った同じ形の文字列を目印と取り違えないため。この変更自体をレビューするときに起きうる）。

各サブエージェントには **スナップショット参照のみ** を渡す（Phase 2.5 で生成済み）:

- PR メタデータ（number, title, base branch、変更ファイル数のみ）
- **スナップショットパス**:
  - `tmp/review/_pr-diff.snapshot` を読んで full diff を把握する旨
  - `tmp/review/_commits.snapshot` を読んでコミット履歴を把握する旨
  - `tmp/review/_overview.md` を読んで Phase 2 の分析結果（目的・アプローチ・設計判断・影響範囲・判断事項の候補・観点ファイル）を把握する旨。`## 横展開の確認対象` に項目があれば、自分の観点に関わる項目について、この PR で足した兄弟に当たっていない箇所を指摘する旨（観点で受け持ちを分けるので、特定のサブエージェントには絞らない）
  - `tmp/review/_static-scan.md` があれば読む旨。ヒットは「has-many を上限なしで読む箇所」などの候補で、1 件ごとの入口から呼ぶかは呼び出し元をたどって判断する旨（機械の検出は形の観点の材料で、代わりではない）
- Subagent Output Template
- 終端の目印 `<!-- review-end: N -->`（上の段落。観点ごと・起動ごとに値を決める）
- **正本のパスの一覧**（Phase 1.8 と上の 2 で決めたもの。中身は inline せず、パスだけを渡して実行役に読ませる。無ければ「なし」）: すべて全文を読み、観点に関わらないことを理由に読み飛ばさない旨。Phase 1.8 の 3 で選んだ正本には、選んだ理由の 1 行を添える。3 が `選び方なし` のときは、その旨と「入口の正本から差分に当たるものを選んで読む」を添える。**起動の前に、渡す一覧を `$out_dir/_canon.tsv` に `<観点名><TAB><パス>` の 1 行 1 本で書く**（全観点ぶん。観点名は、結果のファイル名 `<観点名>-review.md` と同じ綴りにする。「なし」の観点は書かない。全観点が「なし」でも空のファイルを作る）。Phase 4 が、読まれなかった正本をこの一覧と照らして数える
- **共通の reference の絶対パス**: 実行中の review skill の base directory を基点に `./reference/review-core.md` を解決したもの（`typescript-types` と同じ解決。判定の重さ・根拠・判断事項・正本と機械の決まりの扱いはこれに従う旨）
- **観点ファイルのパス**（Phase 1.8 で見つけたもの。無ければ「なし」）: `## 機械で止まる決まり` を `review-core.md` の 8 で扱い、`## 観点` のオーナー固有の観点のうち自分の観点に関わるものだけを当て、当てて見つけた指摘は根拠にその観点の行と `**当たる行**:` を書く旨（`review-core.md` の 4 の (iv)）
- **CI exclusion rule**: 「`review-core.md` の 8 に従う」（観点ファイルに `## 機械で止まる決まり` が無いときは、同節の末尾の従来の規則: CI で検出される問題（型エラー、lint 違反、テスト失敗）は指摘しない）。Phase 1.8 の 5 で控えた `CI の lint: …` の行があれば、そのまま添える
- (backend project) Backend/Database checklist from above
- (差分に .ts/.tsx の変更、または `tsconfig*.json`・eslint の設定ファイル（`eslint.config.*`・`.eslintrc*`）の変更があるとき。project_type と観点に関わらない。型の基準は観点をまたぐ横断の基準で、観点をまたいで同じ型の指摘が出ても Phase 4 の重複統合が 1 件にまとめる) 型の基盤スキル `typescript-types` の SKILL.md の絶対パスと、その「review での当て方」に従って型を見る旨。当たらなければ「なし」
  - 絶対パスは、実行中の review skill のディレクトリ（skill の起動時に示される base directory）を基点に `../typescript-types/SKILL.md` を解決したもの（`~/.claude/skills/` を書き込まない。経路や配置先に依存させないため）
  - パスには空白が入りうる（`…/Library/Application Support/…` 等）ので、「パスは Read で読む。Bash に渡すときは引用する」を添える
- (frontend-reviewer を起動したとき。project_type に関わらない) 「条件付きで表示する文・要素を足した差分では、同じ分岐に常に出る既存の文・要素と並べて、同時に出て矛盾しないか、同じ分岐で出ないはずの文・要素が出ていないかを見る」（足した 1 文だけを見ると、既存の文との矛盾を見落とす）

> **NOTE**: full diff、commit log、PR overview を prompt に inline すると agent 数 × 数百トークンの重複コストになるため、必ずスナップショット参照に統一する。

Codex のレビュアーも同じターンで起動する: `~/.claude/scripts/codex-run.sh review --base <base_branch の値> --out <out>`（`<out>` は `./reference/codex-reviewer.md` の「起動」の手順 1 で `new` が出したパス。Phase 1 で取った `$base_branch` の値を書き込む。バックグラウンドの Bash は Phase 1 のシェル変数を持ち越さない。Claude のレビュアーと同じ `base...HEAD` を見る）。起動前のパスの作成（`new`）とバックグラウンドでの起動は `./reference/codex-reviewer.md` の「起動」に従う。

Codex は再起動の対象にしない（失敗は `--out` の `status` で返るので、Phase 4 で未実施として記録する）。

**観点の結果の受け取り方**（観点ごとに。結果が「完了」か「未実施（理由）」のどちらかに必ず決まるようにする。失敗した観点を完了と取り違えないため）:

- **再起動の上限**: 再起動は、下のどの理由でも**観点ごとに合計 1 回まで**。再起動の依頼文では終端の目印の値を決め直す（前回の返りの断片と取り違えないため）。再起動の後の返りにも同じ正規化と判定を上から当て、そこで再び再起動に当たれば、再起動せずその理由で未実施にする（理由の組み合わせで再起動が連鎖しないため）
- **起動の失敗**: 1 回だけ再起動し、2 回目も失敗したら `未実施（起動の失敗）`。ただしエラーが「agent の種類が見つからない」（`pr-lens-reviewer` が未登録）なら再起動せず `未実施（実行役が未登録）` にする（install の前か、install の後にセッションを開き直していない。再起動しても同じく失敗する）
- **正規化**（判定の前に 1 回。上から順に）:
  1. 起点: `---` だけの行のうち、後ろ 3 行以内に `type: Review Report` の行がある最初のもの。それより前の行（前置き・水平線・開きのフェンス）を捨て、捨てた行に行頭が ```` ``` ```` の行があったかを控える。該当する行が無ければ正規化せず、そのまま下の判定に進む（`欠けた入力:` 等の 1 行の返りはこちら）
  2. 終点: 起点より後ろで、その観点の依頼文で渡した終端の目印と完全に一致する最後の行。その行と、それより後ろの行（閉じのフェンス・後書き）を捨てる。一致する行が無ければ 2.・3. をせず判定に進む（判定 1 に当たらず判定 4 になる）
  3. 外側の閉じ: 1. で開きのフェンスを捨てたときだけ、残った本文の行頭が ```` ``` ```` の行を数え、奇数なら最後のその行を 1 行捨てる（外側の閉じが目印より前にあった返り用。偶数なら外側の閉じは 2. で捨てている。開きと閉じを見分けずに数えるのは、言語指定の無い ```` ``` ```` で判定が割れないため。包まれていない返りが修正案のコード例で終わるとき、その閉じは 1. の条件で捨てない）
- **判定**（正規化した後の本文で、上から順に当てる）:
  1. 正規化の 2. で終端の目印を見つけ、先頭が `---` で始まり、frontmatter に `type: Review Report`、本文に `## レビュー結果` の見出しがある → **完了**。正規化した後の本文（目印の行は除いてある）を `./tmp/review/{観点名}-review.md` に**そのまま**書く（要約・並べ替えをしない）。書いた後、書いたファイルの `^[0-9]+\. \*\*` の行数が受け取った本文の同じ行数と一致することを確かめ、違えば書き直す（長い本文の写しの途中で省略が起きうるため）
  2. `欠けた入力:` で始まる 1 行 → 依頼文の欠けを補って 1 回だけ再起動。再起動の後も `欠けた入力:` なら `未実施（入力の欠け: <再起動の後の項目>）`
  3. `資料を読めない:` で始まる 1 行 → 再起動せず `未実施（資料を読めない: <パス>）`（install 漏れの合図。再起動しても読めない）
  4. 1〜3 のどれでもない（空・終端の目印が無い（途中で切れた）・書式違い）→ 1 回だけ再起動。再起動の後も 1〜3 のどれでもなければ `未実施（書式の不正）`

### Phase 4: Aggregate & Report

#### 1. Collect & deduplicate

- 最初に Codex を待ち合わせる: 前景の Bash で `~/.claude/scripts/codex-run.sh wait --out <out> --timeout-sec 570`（起動に使った `<out>`） を呼び（Bash ツールの `timeout` は `600000`）、`./reference/codex-reviewer.md` の「待ちが切れたとき」「結果の扱い」「写し方」に従って Codex の指摘を他のレビュアーの指摘と並べてから、以下の重複統合に進む
- 完了と判定した観点の `./tmp/review/{agent}-review.md` を 1 本ずつ Read する（未実施の観点はファイルを作らないので読まず、`**観点の状態**:` に載せる）
- Merge identical issues into one finding, listing all agreeing agents: `[frontend・code-quality]`。根拠の欄（`**根拠**:`・`**期待の出どころ**:`・`**壊れる行**:`・`**確かめ方**:`・`**当たる行**:`）は 1 組として、次の順で取る側を決める（本文を採らない側だけが、正本の根拠や出どころを持つことがあるため）。(1) `review-core.md` の 4 の条件（`(要確認)` の例外を除く）を満たす側。両方満たすなら、根拠が正本の行・機械の規則 ID・観点の行の側、それも同じなら本文を採る側（例外: 一方の根拠が「CI が止めない error の違反」（`review-core.md` の 8）の規則 ID で、他方が Critical（根拠が汎用の規則 ID か空）なら、1 件にまとめず両方残す。他方の出どころを確かめるのは後の段で、先に lint の側に絞ると重い指摘が Minor になるため） (2) どちらも満たさなければ、出どころが `path:L` の側、出どころの名前を書いた側、本文を採る側の順
- Use **カテゴリタグ** for mechanical matching during deduplication
- **集約段でのフィルタリング**: finding は捨てずに全件保持する。重さは `./reference/review-core.md` の 3 の適用の順（根拠の確認 → 重さ → 確信度）で決め、確信度は重さを下げない（並べ順と `(Low confidence)` の札だけ）。各区分の中では確信度の低いものを下に置く。根拠の確認は全件が集まった後の「根拠の確認と重さの確定」の段で 1 件ずつ当てる
- **判断事項**: 観点の実行役の `### 👤 判断事項` と Phase 2 の判断事項の候補を突き合わせ、同じものを 1 件にまとめて、メインが `J-1` から番号を振る（種類と 4 点は `review-core.md` の 5）。判定と判断事項は別の節に置き、1 件にまとめない
- **読んだ正本**: 観点ごとの `### 読んだ正本` を `*-review.md` に残す（unified.md には写さない。根拠の行が読んだ正本を指しているかの確認に使う）
- **正本の読み残し**: 全観点の結果が決まった後に 1 回、`python3 "<この skill の base directory>/scripts/canon_gap.py" --dir tmp/review`（`--eval` では `--dir tmp/review-eval`）を流す（base directory のパスには空白が入りうるので引用する。別の Bash 呼び出しでは `$out_dir` が残らないので、値で書く）。選んだ観点が 0 本の回は流さず、何も足さない（`選択なし` だけにする）。1 行目を、ヘッダの `**観点の状態**:` の行の末尾に ` ／ ` でつないでそのまま足す（「なし」「対象なし」でも足す。照合しなかった回と区別するため）。2 行目以降の内訳があれば、サマリーの末尾に `### 正本の読み残し` として写す。rc が 0 以外なら `正本の読み残し: 確かめられず（canon_gap.py が rc=N）` と書いて続ける。読み残しを理由に観点を再起動しない（時間が倍になるため）

#### 2. Generate unified report

**点検の結果が 1 つも無いときは、`unified.md` を書かない。** 次の 2 つがこれに当たる（`/series-run` の review 工程は unified.md の更新時刻と成功報告で完了を判定するため。Phase 1 で `tmp/review/` を消すので、書かなければ unified.md は存在しない）:

- (i) 観点を 1 本以上選び、そのすべてが未実施（Codex の指摘だけの unified.md を作らない）
- (ii) 選んだ観点が 0 本で、Codex が `status: ok` でない（未実施・省略）

書かないときは、下の「3. Console output」の代わりに次を返して終える:

1. 先頭行を `レビュー未完了（全観点が未実施）`（(i)）または `レビュー未完了（観点 0 本・Codex 未実施）`（(ii)）に固定する（呼び出し元が読む文言を 1 つにするため）
2. 観点ごとの未実施の理由の一覧
3. 未実施の理由がすべて `実行役が未登録` なら、次にやること: 「メインのチェックアウトで `./setup.sh install` を実行し、新しいセッションで /review をやり直す」
4. `**Codex レビュー**:` の状態行と指摘の件数（指摘は写さない）

選んだ観点が 0 本で Codex が `status: ok`（指摘 0 件を含む）なら、Codex の結果だけで unified.md を書き、`**観点の状態**:` は `選択なし` とする（0 本は失敗ではなく、点検する観点が無かっただけのため）。一部だけ未実施なら unified.md を書き、ヘッダの `**観点の状態**:` の行で未実施の観点と理由を示す（部分の結果にも価値があり、区別はその行で付くため）。

`mkdir -p "$out_dir"` してから、**`./reference/unified-report-template.md`** に記載されたテンプレートに従って `$out_dir/unified.md`（通常は `./tmp/review/unified.md`）を生成する。`--eval` ではヘッダの `**PR #…**` 行を `**評価**: base <sha> / head <sha>（PR <ref か なし>）` に置き換える。

テンプレートには以下のセクションが含まれる（順序固定）:
- ヘッダ（PR 番号 / ブランチ / レビュー対象の HEAD の SHA（Phase 1 の `$head_sha`。40 桁のまま） / レビュー日 / 差分規模 / プロジェクトタイプ / Codex レビュー / 観点の状態 / 観点ファイル（Phase 1.8 の状態の 1 行）。`--eval` では PR 番号の代わりに評価の行）
- ❌ CI Failures（Phase 1.6 で `_ci-failures.md` が生成された場合のみ）
- CI 前提確認（機械の決まりの扱い） / 変更サマリ / 👤 判断事項
- ❌ Critical Issues / ⚠️ Minor Issues / ℹ️ Info / ✅ Good Points
- 📊 サマリー + 優先対応（Critical がある場合のみ）

各 Issue は **エージェント名 / 確信度 / カテゴリ / ファイルパス + 行番号 / 根拠（Critical・Minor） / 詳細 / 修正案コード** を含むこと。判断事項は `### J-n. 【<種類>】<タイトル>` の見出しと `**ファイル**:` の行で書く（箇条書きにしない。atlas の変換が見出しの形だけを読むため）。

#### 3. Console output

Phase 5.5 の後に出す（再現の件数の行と、並べ替えた後の Critical の順を出すため）。unified.md を書かずに終えたときは上の 1〜4 を返す。

Provide the following to the user:

1. **変更サマリ** — 修正の目的（1-2文）、アプローチ要点（2-3項目）、設計判断（該当時のみ）
2. **👤 判断事項** — 全件。種類と根拠（`path:L`）の 1 行ずつ。0 件なら「判断事項なし（0 件）」
3. **指摘サマリ** — Critical / Minor / Info 件数（根拠なしで Info に移した件数・`(要確認)` で残した件数も）、優先対応項目
   - `**Codex レビュー**:` の状態行（`./reference/codex-reviewer.md` の「記録の文言」。unified.md のヘッダと同じ文言）
   - `**観点の状態**:` の行（unified.md のヘッダと同じ文言）
   - `**Critical の再現**:` の行（unified.md のヘッダと同じ文言。元の worktree を変えた・撤去できなかった worktree があれば、その旨も）
4. **出力ファイル** — `./tmp/review/unified.md`・`./tmp/review/_repro.md`（Critical があったとき）and `./tmp/review/*-review.md`

> 成果物の HTML 化の提案とそのタイミングは AGENTS.md の Skills 共通規約に従う（本 skill では `unified.md` の生成完了が「完了報告」にあたる）。

### Phase 5 (任意): Edge Case 再検証（subagent 並列）

Phase 4 の集約結果が以下のいずれかに該当する場合、追加の subagent 並列レビューで edge case を再検証する:

- **Critical Issue が 1 件以上検出された**
- 変更が **境界値処理 / エラーハンドリング / 非同期処理 / 並行処理** を含む
- 変更が **テナント分離 / 認可 / トランザクション境界** を含む
- 既存テストカバレッジが低い領域（テストなしファイルの変更）

詳細手順とカテゴリ別 subagent 指示テンプレートは `./reference/edge-case-reverification.md` を参照。

実行時の注意:

- **同じ turn で複数 Agent 呼出を発行する**（並列実行）。直列で 1 つずつ呼んではいけない
- カテゴリは 2-4 個に絞る（全部やると冗長）。変更内容に応じて選択
- 結果は `tmp/review/_edge-{category}-review.md` に出力し、Phase 4 の unified.md に統合する

該当しない場合（純粋な UI スタイル変更 / ドキュメントのみ / リネームのみ）は本 Phase をスキップしてよい。

### 根拠の確認と重さの確定

Phase 5 の edge の統合の後、Phase 5.5 の前に 1 回だけ行う（Phase 5 を行わない回は Phase 4 で unified.md を書いた直後）。全件（観点の実行役・Codex・Phase 5 の edge）が集まった後で、unified.md の Critical・Minor を 1 件ずつ `./reference/review-core.md` の 3 の適用の順で確かめ、結果で同じ unified.md を書き直す（Info への移動・重さの付け直し・番号の振り直し）。

0. 期待の出どころに「手元で開けない」と書いてある項目と、根拠が汎用の規則 ID か空で、`**期待の出どころ**:` に `path:L` が無く、開くものの名前（`<パッケージ>@<版>`・他の repo のファイル・URL など）が欄か本文にある項目（Codex・edge に多い）は、**ほかの欄が埋まっているかによらず**、先にメインが名指しされた版・ファイルを開く（head の git・版が一致する依存・`gh` の読み取り。実行役に開けなくてもメインには開けることがあるため）:
   - 開けて、指摘どおり: 出どころを `path:L`（他の repo は `<owner>/<repo>` と `path:L`）に書き換え、`（手元で開けない: …）` と `**確かめ方**:` の行を消して 1 へ進む
   - 開けて、違う: 反証を 1 行足して Info に移す（1〜3 は当てない）
   - 開けない: `review-core.md` の 4 の「手元で開けない出どころ」の 4 つの条件を見る。欠けた欄と、空の `**根拠**:`（一覧にある汎用の規則 ID だけ）はメインが補ってよい（`**出所**: 根拠はメインが補った` を足す）。根拠が汎用の規則 ID で、4 つをすべて満たせば元の重さで残して `(要確認)` の札を付け、1 のうち書き方・設計の好みの条件だけを当てる（2・3 は当てない）。満たさなければ 1 へ進む
1. 次のどれかに当たる項目を Info に移し、タイトルの後に `(根拠なし)` の札を付ける:
   - `**根拠**:` の行が無い・空・「なし」
   - 根拠が汎用の規則 ID で、`**期待の出どころ**:`・`**壊れる行**:` のどちらかが無い・空・`path:L` を含まない（0 で `(要確認)` を付けた項目を除く。「公式の文書では」だけの欄を、埋まっているとみなさない）
   - 根拠の規則 ID が `review-core.md` の 4 の一覧に無い汎用の ID
   - 根拠が観点ファイルの観点の行で、`**当たる行**:` が無い・空
   - 書き方・設計の好み・「〜した方がよい」の指摘（観点ファイルの観点に当たるものと、「CI が止めない error の違反」（根拠を正本の行にしたものを含む。`review-core.md` の 8）を除く）
2. 移す前に、メインが根拠を補えるものは補ってから判定に残す: 正本の行・lint の規則 ID（`review-core.md` の 4 の (ii) の対象に限る）を示せる、一覧にある汎用の規則 ID と期待の出どころ・壊れる行の両方の `path:L` を示せる、または観点ファイルの観点の行と当たる行を示せるもの（Codex・edge の指摘は正本と観点ファイルを読まないので根拠が空になりやすい）。補った項目には `**出所**: 根拠はメインが補った` の行を足す。補うのは一覧にある ID だけ
3. 残った項目の重さを 3 系統（`review-core.md` の 3）で付け直す。「CI が止めない error の違反」で、lint の規則 ID だけを根拠にした項目は Minor にする。観点ファイルの観点を根拠にした項目は Minor を上限にし、観点の文面が別 PR でよい・候補の提示に留めると書く項目に当たるものは Info に移す。確信度は重さを下げない。正本の文面に明記された違反は Minor 以上に残し、確信度 Low なら `(Low confidence)` の札を付ける
4. 区分ごとに番号を振り直し（並べ替えの後に上から）、サマリーの表の件数を合わせる
5. ヘッダの `**観点の状態**:` の行の後に `**根拠なしで Info に移した**: Critical N 件・Minor M 件` を書く（0 件でも書く。元 Critical は Phase 5.5 の再現の対象から外れるので、読み手が気づけるように）

Phase 5.5 の再現は、この段の後の Critical だけを対象にする。

### Phase 5.5: Critical の再現

Phase 4 で unified.md を書いたときだけ行う（Phase 5 を行ったら、その統合の後。どちらでも「根拠の確認と重さの確定」の段の後）。`--eval` では行わず、ヘッダに `**Critical の再現**: 対象外（評価）` と書いて Phase 4 の「3. Console output」に進む。Critical を 1 件ずつ実行で確かめ、証明できたか・できなかったかを unified.md に書く。手順・判定・行の形・件数の数え方は `./reference/critical-repro.md` に従う。

- Critical が 0 件なら実行役を起こさず、ヘッダに `**Critical の再現**: 対象なし（Critical 0 件）` を書く
- Critical があれば、再現の実行役を **1 本だけ** 起こして全件（Claude の観点・Codex・edge の区別なし）を渡す。失敗しても再起動せず、全件を `判定できず` にする（毎回の工程に足す呼び出しを 1 本に保つため）
- 結果は `tmp/review/_repro.md` に書き、unified.md の各 Critical に `**再現**:` 行、ヘッダに `**Critical の再現**: 証明 N / 未証明 M / 判定できず K` を足して、証明を上に並べる。番号は変えない
- ここで Phase 4 の「3. Console output」を出し、その後に Phase 6 へ進む（Critical 0 件・実行役の失敗の分岐でも同じ）

### Phase 6: 証拠の節

`--eval` では行わない（評価の worktree の `tmp/report.md` は工程の証拠ではないため）。

unified.md を書いた回は Phase 5.5 の結果を unified.md に書いた後（Critical 0 件・実行役の失敗の分岐を含む。Phase 5 を行ったら、その統合も済んだ後）、unified.md を書かなかった回は Phase 4 の後に、1 回だけ書く。`../brief/reference/report.md` に従い、存在を確かめてから（`test -f ~/.claude/scripts/evidence-report.py`。無ければ「`./setup.sh install` が要る」と報告して止める）、`python3 ~/.claude/scripts/evidence-report.py append --skill review --artifact tmp/review/unified.md --head <Phase 1 の $head_sha の値> --cmd <静的検査などで回したコマンド> --rc <終了コード> … --claim … --unverified …` で `tmp/report.md` に節を足す（回したコマンドが無ければ `--no-cmd`）。`--head` はレビューした版で、PR の後の工程の前提（`check --verify-pr`）が段 P の HEAD と照合する（今の HEAD と違えば rc=4。レビューの間にコミットしたら、レビューをやり直す）。主張は Critical の要旨と件数と再現の件数（`証明 N / 未証明 M / 判定できず K`。証明できた Critical はその旨）、未確認は Codex のレビューが未実施だったこと・未証明の Critical・`(要確認)` の指摘（確かめ方も）・正本の読み残しなど。終了コードの扱いは正典の表に従う
