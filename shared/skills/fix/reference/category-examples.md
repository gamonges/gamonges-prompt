# 修正項目の収集・分類

> SKILL.md フェーズ 1 で「修正項目を読み込み・分類する」と書かれている部分の詳細。
> PR レビューコメント取得の GraphQL、bot フィルタ、種別分類を含む。

## `./tmp/fixes.md` の推奨フォーマット

ユーザーはレビュー中に以下のフォーマットで修正項目を記録する（自由形式も受け付ける）:

<!-- tmp-frontmatter: tmp/fixes.md -->
```markdown
---
type: Fix Request
title: [対象機能名] の修正項目
description: [修正項目の要約を 1 文]
status: stable
---
# 修正項目

## 修正 1: [修正タイトル]
- **ファイル**: `src/path/to/file.ts:L42`
- **問題**: [何が問題か]
- **期待する動作**: [どうあるべきか]

## 修正 2: [修正タイトル]
...
```

区切り文字 `=====` による列挙形式も許容する。

## `$ARGUMENTS` の種別判定

| パターン | 種別 | 例 |
|----------|------|-----|
| `https://github.com/...` を含む | PR URL | `https://github.com/org/repo/pull/123` |
| 数字のみ | PR 番号 | `123` |
| 上記以外 | ファイルパス | `./tmp/fixes.md` |
| 未指定 | デフォルト | `./tmp/fixes.md` を使用 |

## PR レビューコメントの取得

`$ARGUMENTS` が PR URL/番号の場合、PR 上の未解決レビューコメントを取得して修正項目に含める。

### PR 基本情報

```bash
pr_url="$ARGUMENTS"
gh pr view "$pr_url" --json number,title,baseRefName,headRefName,author,state
```

### 未解決レビュースレッドの GraphQL クエリ

```bash
gh api graphql -f query='
query($owner: String!, $repo: String!, $number: Int!) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      reviewThreads(first: 100) {
        nodes {
          isResolved
          isOutdated
          path
          line
          startLine
          comments(first: 50) {
            nodes {
              author { login }
              body
              createdAt
              url
              originalPosition
              diffHunk
            }
          }
        }
      }
    }
  }
}' -f owner="$owner" -f repo="$repo" -F number="$number"
```

### フィルタリングルール

1. **resolved 済みを除外**: `isResolved: true` のスレッドはスキップ
2. **bot コメントを除外**: 以下に該当する作成者はスキップ
   - `[bot]` を含むユーザー名（`github-actions[bot]`, `dependabot[bot]` 等）
   - `copilot`, `gemini`, `coderabbit` など既知の AI レビュー bot
3. **outdated スレッドの扱い**: 取得するが outdated である旨を明記

取得した各コメントを修正項目として統合する。`path` と `line` をファイル参照、`body` を問題説明として扱う。

> **コメントへの蒸留**: レビュー指摘をコードコメントとして残す場合、指摘の経緯（誰が・いつ・何を指摘したか）をそのまま転写せず、指摘が明らかにした制約・理由に蒸留する。詳細は `code-comments` スキル。

## 現在の実装状態の把握

```bash
git diff HEAD --stat
git log --oneline -10
```

`./tmp/plan.md` が存在する場合、元の計画との差分を分析する（計画にあるが実装されていない項目を特定）。

## 修正項目の統合と分類

収集した入力から修正項目を統合する:

- `./tmp/fixes.md` の明示的な修正指示（存在する場合）
- PR 上の未解決レビューコメント（PR URL/番号が指定された場合）
- `./tmp/review/unified.md` の ❌ Critical Issues と ⚠️ Minor Issues（存在する場合）
  - `👤 判断事項`（J-n）と旧形式の `👀 人間レビュー観点`（H-n）は修正項目にしない（判断事項は人が引き受けるかを決めるもので、直す指示ではない）
- `./tmp/plan.md` との比較で特定した未実装・実装漏れ項目（存在する場合）

### 種別分類

| 種別 | 説明 |
|------|------|
| **バグ修正** | 動作が仕様・意図と異なる誤りの修正 |
| **実装漏れ** | plan.md に定義されたが実装されなかった項目 |
| **品質改善** | コード品質・可読性・型安全性の向上 |
| **テスト追加** | カバレッジ不足や漏れたエッジケースへの対応 |

重複項目は統合し、出典を記録する（例: `[fixes.md + review.md]`）。

### (要確認) の指摘（unified.md の Critical・Minor）

タイトルに `(要確認)` がある指摘は、期待の出どころを名指しできるが、レビューの時点で開けなかったもの（`../../review/reference/review-core.md` の 4）。確かめないまま直さない（正しいかがまだ分からず、implement は実行で確かめられない指摘をそのまま直すため）。下の「再現の状態で分ける」より先に、上から当てる。fixes.md・PR コメントで直すと明示されたものも、先に `**確かめ方**:` を 1 回試す（series-run の triage は、人に聞かずに直すと書くことがあるため）。その項目に確かめ方が無ければ、unified.md の同じ指摘のものを使い、それも無ければ「まだ開けない」とみなす:

| 順 | 状態 | 行き先 |
|---|---|---|
| 1 | `**確かめ方**:` を試し、指摘どおりだった | `(要確認)` が無いものとして扱う。Critical は「再現の状態で分ける」へ、Minor は通常の分類へ |
| 2 | 試して、違った（直すと明示されたものを含む） | 直すステップを作らない。完了報告の「要確認の指摘」に、違っていた根拠と一緒に出す |
| 3 | まだ開けないが、fixes.md・PR コメントで直すと明示された（series-run の triage が書いたものを含む） | 直すステップを作る。ステップの詳細に `**確かめ方**:` と、確かめられていないことを写す |
| 4 | まだ開けず、明示も無い | 直すステップを作らない。完了報告の「要確認の指摘」に、確かめ方と一緒に出す（人が fixes.md に直すと書けば 3 になる） |

2・4 は `## 直さないと決めた指摘` に書かない（人が決めたものではないため）。

### 再現の状態で分ける（unified.md の Critical）

`/review` の Phase 5.5 は、unified.md の各 Critical に `**再現**:` 行を足す（判定の名前は `../../review/reference/critical-repro.md` の「判定」）。次の順で当て、最初に当たった行で行き先を決める:

1. **明示の指示がある**: fixes.md・PR コメントで直すと明示された項目（同じ指摘が unified.md にもあるものを含む）は、再現の状態によらず直すステップを作る。`再現` 欄には unified.md の `**再現**:` 行を写す（証明なら `証明 — …`、それ以外は `要確認`）。`明示の指示` 欄は `明示の指示: あり`（規則 2・3 で決まった項目は `なし`）。series-run の triage が fixes.md に書いた項目もこれに当たる
2. **HEAD が違う**: unified.md の `**HEAD**:` が今の `git rev-parse HEAD` と違えば、再現の状態によらず P1 で `要確認`（古い結果で修正を見送らないため）
3. **unified.md だけから来た Critical**（HEAD が一致）:

| unified.md の `**再現**:` | 扱い | fix-plan の `再現` 欄 |
|---|---|---|
| `証明` | P1 | `証明 — _repro.md の <C-n>（足したファイル・コマンド）`。Red の確認に使う |
| `未証明（回せず）`・`未証明（手段なし）`・`判定できず`・行が無い（Phase 5.5 より前の unified.md） | P1 | `要確認`。implement が最初に Red を確かめる |
| `未証明（再現せず）` | 直すステップを作らない | —。完了報告の「再現しなかった Critical」に ID・要旨・`**再現**:` 行を並べる（`## 直さないと決めた指摘` には書かない。PR 本文に出さないため） |

`再現` 欄の値は `証明 — …` か `要確認` のどちらかに限る（implement がこの 2 つで分岐するため）。オーナーへの問いは足さない。implement は、`明示の指示: あり` のステップと、実行で確かめる手段が無い指摘（`未証明（手段なし）` の多く）を、Red 不成立で捨てない（`../../implement/reference/tdd-policy.md` の「`再現: 要確認` のステップ」の分岐）。

## 優先度の決定

- **P1 (Critical)**: 動作バグ・データ不整合・セキュリティ問題
- **P2 (High)**: 実装漏れ・型安全性の違反
- **P3 (Medium)**: 品質改善・リファクタリング
- **P4 (Low)**: コメント整理・スタイル調整

## ユーザー確認が必要な状況

以下を検出した場合は**プロセスを即座に停止**してユーザーに報告:

- **修正意図が不明**: 「何をどう直すか」が複数解釈可能
- **修正間の矛盾**: 複数の修正項目が互いに矛盾
- **影響範囲が不明確**: 他コンポーネントへ大きく波及する可能性

```
## 問題 1: [問題の要約]
[該当する修正項目の引用と、何が問題なのかの説明]

## 問題 2: [問題の要約]
...
```
