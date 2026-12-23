---
name: create-pr
description: 現在のブランチから既定のベースブランチへ Pull Request を作成する。実装完了後の PR 化、レビュー依頼の準備、`/create-pr` 呼び出しで使用。`/create-pr --visual <PR>` で、既にある PR に図解だけを載せる。
disable-model-invocation: true
---

指定されたブランチ（または現在のブランチ）から、リポジトリの既定ブランチ（`gh repo view --json defaultBranchRef -q .defaultBranchRef.name`）向けのプルリクエストを作成します。ユーザーがベースブランチを明示した場合はそれを優先します。

## 補助ドキュメントへの参照

**必ず読む**:

| 補助ドキュメント | 読むタイミング |
|------------------|----------------|
| `./reference/pr-description-template.md` | Phase 5 で PR 本文を生成する時（起動したら必ず通る） |

**条件付きで読む**:

| 補助ドキュメント | 読むタイミング |
|------------------|----------------|
| `../series-sync/SKILL.md` の「スクリプトの I/F」と「同期の手順」 | `./tmp/context.md` の frontmatter に `series:` があり、Phase 6.5 に入る時 |
| `./reference/pr-visual.md` | Phase 6.6 に入る時・`--visual` で呼ばれた時 |

「念のため全部読む」は禁止。上記以外の補助ファイルを増やす場合は「条件付きで読む」表に足し、トリガー条件を書く。

## 図解だけを載せる（`--visual`）

引数に `--visual <PR の URL か番号>` があれば、Phase 0〜8 を行わず、`./reference/pr-visual.md` の手順だけを行って報告する。既にある PR に後から載せるとき・push の後に載せ直すとき・図解の失敗をやり直すときの入口。

- 番号なら、`gh pr view <番号> --json url --jq .url` で URL にする。後ろに series.md か `flow.json` のパスが添えられていれば、正典の「topic の PR の計画の集め方」「スタックの PR」で使う
- 下の Execution Conditions（「PR が既にある」で止まる条件を含む）は、この入口には当てない
- `--require-marker` は付けない（既存の PR の本文は、人が書いたものとして変えない）。create-pr・stack-pr-submit が作った PR の案内が抜けたときだけ付ける。rc=7 の後のやり直しは、正典の「rc=7 の理由と次の行動」に従う

## Notion Page ID によるリファレンス付与

ユーザーがコマンド実行時に Notion のページ ID（例: `DC-6050`, `DC-1234 DC-5678`）を一緒に入力した場合、PR 本文の**先頭**に `ref` 行を自動付与します。

**ルール**（本仕様の SSOT。reference 側では再宣言しない）:

- ユーザーの入力から `DC-` で始まる ID（例: `DC-6050`）をすべて抽出する
- 1 件の場合: `ref DC-6050` を本文の 1 行目に挿入
- 複数件の場合: `ref DC-6050 DC-1234` のようにスペース区切りで 1 行にまとめる
- ID が見つからない場合: ref 行は付与しない（従来通りの動作）
- ref 行の後に空行を 1 行入れてから PR 本文を続ける

```
# ID が見つかった場合の本文構造:
ref DC-6050

**要するに**: ...

## 📝 PR 概要 📝
...

# ID が見つからなかった場合の本文構造:
**要するに**: ...

## 📝 PR 概要 📝
...
```

## Execution Conditions

Phase 0 で「通常 PR」を選択し Phase 1 以降に進む場合にのみ、以下の条件を確認する。Phase 0 自体、および「スタック PR」を選択した場合はこれらの条件を確認しない。

- Current branch is not the repository's default branch
- Current branch has commits that are not in the default branch
- There is no existing Pull Request for the current branch

If any condition is not met:

- Stop the process immediately
- Notify the user which condition failed
- Do not proceed with PR creation

## Execution Process

Phase 0 を実行した上で、通常 PR の場合は Execution Conditions を満たしてから Phase 1 以降を実行する。

### Phase 0: PR 種別選択

「通常 PR として作成しますか、スタック PR として作成しますか？」をユーザーに確認する。

- **通常 PR** を選択した場合: 以降の Phase 1-8 をそのまま実行する（本 Phase 以外の変更はない）
- **スタック PR** を選択した場合: 「新規スタック開始」か「既存スタックへの追加」かをさらに確認し、以下に委譲する。**Phase 1-8 は実行しない**
  - 新規開始 → `Skill` ツールで `stack-pr-init` を呼び出す
  - 既存追加 → `Skill` ツールで `stack-pr-add` を呼び出す
  - いずれの場合も、レイヤー追加の完了後に自動連鎖させず「まとめて PR 化する場合は `/stack-pr-submit` を実行してください」と案内する（複数レイヤーを積んでからまとめて submit したいケースがあるため）

### Phase 1: Verify Branch Status

```bash
# Get current branch
current_branch=$(git branch --show-current)

# ベースブランチを 1 箇所で解決し、以降のフェーズはこの変数だけを使う。
# リポジトリごとに main / develop が異なるため、ブランチ名をハードコードすると
# 存在しないブランチを参照して `fatal: ambiguous argument` になる
base_branch=$(gh repo view --json defaultBranchRef --jq '.defaultBranchRef.name')
# ユーザーがベースブランチを明示した場合はその値で上書きする

# ローカルの $base_branch 参照は worktree ベースの作業では fetch/pull されずに
# 古いまま固定されがちで、その状態で bare な "${base_branch}..HEAD" を使うと
# 本来 base に取り込み済みのコミットまで大量に「差分」として出てくる（誤検知）。
# 以降の差分計算はすべて origin/$base_branch を使う。
# コロン無し fetch（refspec 無し）なら、$base_branch が別 worktree で
# checkout 中でも "refused to fetch into branch checked out" エラーにならない
git fetch origin "$base_branch"

# Verify branch is not the default branch
if [ "$current_branch" = "$base_branch" ]; then
    echo "Error: Cannot create PR from the default branch ($base_branch)"
    exit 1
fi

# Check if there are commits ahead of the base branch（originの最新を基準にする。
# ローカルの $base_branch 参照では判定しない）
commits_ahead=$(git rev-list --count "origin/${base_branch}..HEAD")
if [ "$commits_ahead" -eq 0 ]; then
    echo "Error: No commits to create PR"
    exit 1
fi

# Check if PR already exists for current branch
existing_pr=$(gh pr list --head "$current_branch" --state all --json number --jq '.[0].number')
if [ -n "$existing_pr" ] && [ "$existing_pr" != "null" ]; then
    echo "Error: PR already exists (#$existing_pr)"
    exit 1
fi

# Working tree の透明性確認（PR には含まれないが、gh pr create が警告を出すため事前に説明）
staged_count=$(git status --porcelain | grep -c -E '^[AMD]' || true)
untracked_count=$(git status --porcelain | grep -c -E '^\?\?' || true)
modified_count=$(git status --porcelain | grep -c -E '^ [AMD]' || true)
```

ユーザー向けに以下を表示する（数値が 0 でない場合のみ）:

```
ℹ️ working tree status (PR 本体には含まれません):
- ステージ済み変更: ${staged_count} 件
- 未追跡ファイル: ${untracked_count} 件
- 未ステージ変更: ${modified_count} 件
```

`gh pr create` 実行時の "Warning: N uncommitted changes" がこれらの合計と一致することを事前に説明し、ユーザーの不安を解消する。

### Phase 2: Generate PR Title

ブランチ名から PR のタイトルを生成します。

ブランチ命名規則の例:

- `feature/add-user-authentication` → "Add user authentication"
- `fix/login-bug` → "Fix login bug"
- `refactor/user-service` → "Refactor user service"

タイトル生成ルール:

- プレフィックス（feature/, fix/, refactor/など）を除去
- ハイフンやアンダースコアをスペースに変換
- 先頭を大文字化
- 簡潔で分かりやすいタイトルにする

### Phase 3: Analyze Changes

変更内容を分析して PR 本文を生成するための情報を収集します。

```bash
# Get changed files（$base_branch は Phase 1 で解決・fetch 済み。origin/ を必ず付ける）
changed_files=$(git diff --name-only "origin/${base_branch}...HEAD")

# Get commit messages
commit_messages=$(git log "origin/${base_branch}..HEAD" --pretty=format:"%s")

# Get diff stats
diff_stats=$(git diff "origin/${base_branch}...HEAD" --stat)
```

### Phase 4: Determine PR Purpose

repo のテンプレートに目的の種別の欄があるときだけ行う（無ければ本文に種別を書かない）。変更内容とコミットメッセージから、PR の目的を判断します：

- **機能追加**: 新しい機能やエンドポイントの追加
- **仕様変更**: 既存機能の動作変更
- **バグ修正**: バグや不具合の修正
- **リファクタリング**: コードの構造改善（機能変更なし）

複数該当する場合は、主要な目的を選択します。

### Phase 4.5: PR 本文の素材収集

以下 5 つは PR 種別の判定ではなく **Phase 5（PR 本文生成）の前処理**であるため、Phase 4 から分けている。

#### 4.5.1 `tmp/` の確定事項との照合

`./tmp/grill.md` / `./tmp/scenario.md` の照合対象と、diff が食い違っていないかを照合します（`./tmp/scenario.md` の状態の定義は `../grill/reference/business-scenario.md` が正典）。照合対象は状態ごとに次のとおり:

| `./tmp/scenario.md` の状態 | 照合対象 |
|---|---|
| **S-n あり** | 各 `S-n` の**入口・出口・期待値**（`scenario.md` に「確定事項」ブロックは無い） |
| **シナリオ不要** | 無し（照合をスキップ） |
| **不在** | 無し（照合をスキップ。不在の検知は `/implement` Phase 1 が担う） |

`./tmp/grill.md` 側の照合対象は「確定事項」ブロックです。食い違いがあれば:

1. `tmp/` 側を更新する（ローカルのみ。コミットしない）
2. **PR 本文の `## grill 決定からの変更` に記載する**（見出しの定義は `./reference/pr-description-template.md`）

`tmp/` は共有されないため、決定を変えたことを他者が知る経路は PR 本文だけになります。

#### 4.5.2 マージ後 TODO の転記

`./tmp/plan.md` の `## フォローアップタスク` に **`[マージ後]` と付いた項目**がある場合、PR 本文の `## マージ後 TODO` へ転記します（フラグの定義は `../design/reference/plan-template.md`）。フラグが無い古い計画では「マージ後の実施が必要」または「他者への依頼を含む」ものを転記対象とします。`./tmp/plan.md` はコミットされないため、**転記されて初めてマージ後に残ります**。`[マージ前]` と付いた項目（マージの前に人が確かめること）は、PR 本文の「👮‍♂️ 動作確認」に `- [ ]` で写します。並びは雛形の「動作確認の並び」（テストで確かめたこと → カードのケース（`<details>` に畳んだ分を含む）→ `[マージ前]` → 固定の項目）に従います（カードの有無・採否によらず写す）。

#### 4.5.3 全体像の材料

`./tmp/context.md` の**先頭の** frontmatter の `series:` を見て、3 つに分ける（判定はこの値の有無だけで行う）:

| `series:` | series.md | 扱い |
|-----------|-----------|------|
| 無い（context.md が無い場合を含む） | — | **単独の PR**。本文に図を入れない。図解は Phase 6.6 で載せる。series.md・横断計画は読まず、Phase 6.5 も行わない |
| ある | ファイルがある | **シリーズの PR**。本文に全体像を入れない（PR 番号が作成前に分からず、兄弟の PR も同時に更新するため。Phase 6.5 の同期が入れる） |
| ある | ファイルが無い | 止めて「全体像なしで PR を作る（後で `/series-sync`）／キャンセル」を尋ねる（黙って単独として扱うと、兄弟の PR が更新されないまま進むため）。作るを選んだら、本文に全体像を入れず、Phase 6.5 も行わない |

#### 4.5.4 意味のカード

`./tmp/meaning-card.md`（series-run の coordinator が書く。書式は `../series-run/reference/meaning-card.md`）が**あるときだけ**読む。無ければ何もしない（series-run の外の `/create-pr` の本文は今までどおり）。

- 本文に入れるのは (b) 戻せない変更（レビューで見てほしい点の最優先。4.5.5 の 5）、(d) 外部システムへの前提、(e) ケースの表だけ。入れ方は `./reference/pr-description-template.md` の「意味のカードがあるとき」。(a)・(c)・推奨で進めた判断・(f) は本文に入れない（`/create-pr` を打つ前に人が見る材料で、レビュアー向けではない）
- frontmatter の `head` が HEAD の祖先でなければ（`git merge-base --is-ancestor <head> HEAD` が失敗する。同じ worktree に別の PR のカードが残っている）、カードを使わず、Phase 8 に「カードが別の履歴のもの（<head>）なので使わなかった」と 1 行出す
- `head` が祖先で `git rev-parse HEAD` と違うときは使い、Phase 8 に「カードが古い（<head> の時点）」と 1 行出す。確認は出さない（人がカードを見てから `/create-pr` を打つこと自体が門で、確認を重ねると中身を読まずに承認する習慣を育てる）

#### 4.5.5 報告ファイルの検査と、冒頭の 3 つ・テストで確かめたことの材料

本文の冒頭の 3 つ（要するに・レビューで見てほしい点・読む順番）と、動作確認の「テストで確かめたこと」の材料を集める。工程の証拠の報告ファイル（`./tmp/report.md`。書式と CLI は `../brief/reference/report.md`）は検査と材料に使うだけで、中身を本文に写さない（書き方と書かないものは `./reference/pr-description-template.md`）。

1. **push の確認**: 見てほしい点・読む順番の行番号は PR に載る head の座標で書く。`git rev-parse @{u}` と `git rev-parse HEAD` が違う、または upstream が無いときは、「push してからやり直す／行番号を書かずに作る／キャンセル」を確かめる（PR の中身はリモートのブランチの head で決まり、未 push のコミットの行番号は PR に無い行を指す）
2. `./tmp/report.md` が無ければ、検査をせずに進み、テストで確かめたことは省く。Phase 8 で 1 行知らせる（工程の skill を通さない作業もあるので止めない。CLI の有無も問わない）
3. 在れば、CLI の存在を確かめる（`test -f ~/.claude/scripts/evidence-report.py`）。無ければ「`./setup.sh install` が要る」と報告して止める。在れば `python3 ~/.claude/scripts/evidence-report.py check` を回す（報告ファイルに段 P の節（verify）があれば `--verify` も付ける。必須の工程は指定しない（`--require` を付けない。オーナーが直接動かす作業では工程がそろうとは限らない。Kaka の worker の工程は Kaka が別に `--require` で確かめる））
   - rc=1（欠け）なら、欠けを見せて止め、「欠けのまま作る／キャンセル」を確かめる
   - rc=3（別のブランチの報告ファイル。前の作業の残骸）なら、正典の「題材の鍵」の手順で「退避（`rotate`）して作り直す／キャンセル」を確かめる（別のブランチの記録からテストで確かめたことを書かない）
   - rc=2・4・5 は止めて報告する。rc の扱いは正典（`../brief/reference/report.md`）の終了コードの表に従う
4. **テストで確かめたこと**: 雛形の「テストで確かめたこと」の条件を満たす材料（implement・fix-lgtm-implement の節の、終了コード 0 のテストと `[Read]`・`[grep]` の主張）から 2〜3 行を書く。満たす材料が無ければ行ごと省く
5. **レビューで見てほしい点**: 次の順に材料を取り、3 つまで選ぶ。差分の中に当たる行が無い項目は採らずに次へ進む。どれも無ければ枠ごと省き、Phase 8 で 1 行知らせる
   1. 意味のカードの (b) 戻せない変更（4.5.4 でカードを使うときだけ。「無い」なら飛ばす）
   2. `./tmp/plan.md` の `## 確信度サマリ` の medium・low の行
   3. `./tmp/plan.md` の `## 検討した代替案` で退けた案がある決定（なぜこの形かが diff から読めないため）
   4. `./tmp/plan.md` の `## オープン質問` の未解決の項目
6. **読む順番**: 差分のファイルから、入口 → 中心のロジック → テスト の順に 3〜5 項目を決める。`./tmp/plan.md` の `## ファイル変更マップ` があれば役割の判定に使う
7. **要するに**: `./tmp/plan.md` の `## TL;DR`・`## 概要` と差分から、何が変わり利用者・画面に何が起きるかを 1〜2 行で書く

### Phase 5: Generate PR Description

`.github/PULL_REQUEST_TEMPLATE.md`のフォーマットに従って PR 本文を生成します。

PR 本文の構成と Notion Page ID の挿入位置は `./reference/pr-description-template.md` を参照する。

変更内容に基づいて、以下を自動的に埋めます：

- 変更点の概要（コミットメッセージと変更ファイルから 1 行）と、図解への案内の空の目印
- 目的の種別（repo のテンプレートに欄があるときだけ。複数該当する場合はすべてチェック）
- Phase 4.5 で収集した `## grill 決定からの変更` と `## マージ後 TODO`、動作確認に写す `[マージ前]` の項目（該当時のみ）
- Phase 4.5.5 の冒頭の 3 つ（要するに・レビューで見てほしい点・読む順番）と、動作確認の先頭の「テストで確かめたこと」（材料が無いものは省く）。動作確認の並びは雛形の「動作確認の並び」
- `## 既知の軽い点` は書かない（PR を作る時点でそのブランチのレビューが無い。書き手は雛形の「既知の軽い点」）
- 意味のカードがあれば（Phase 4.5.4）、「前提」の項目（`- **前提**:`）と、ケースから作る動作確認の項目
- 全体像の図は入れない（シリーズの PR は Phase 6.5 の同期が、ほかの PR は Phase 6.6 の図解が受け持つ）。冒頭の 3 つは本文の先頭（ref 行があればその下）に置く
- Notion Page IDが指定されていた場合、関連リンクにも記載する

載せる関連リンクがあれば、PR 概要に行を手動で足す必要があることをユーザーに通知します。

### Phase 6: Create Pull Request

`./tmp/report.md` があるときは、PR を作る前に `python3 ~/.claude/scripts/evidence-report.py check --remote` を回す。PR の中身はリモートのブランチの head で決まる（下の `--head <今のブランチ>`）ので、本文の材料を集めたローカルの HEAD とずれていれば（push していない・別のコミットが載っている）、止めて「push してからやり直す／キャンセル」を確かめる。`check --remote` は節の検査も一緒に回すので、rc=1 のときは stdout の欠けの行を見て、「リモート」を含む行があればこの push のずれ、それ以外は 4.5.5 の手順 3 の rc=1 と同じ扱いにする。rc=3 は 4.5.5 の手順 3 の rc=3 と同じ扱い、rc=2・4・5（`git ls-remote` の失敗・時間切れを含む）は止めて報告する

`gh pr create` は単独の Bash 呼び出しで流す。本文は前の呼び出しで `mktemp`（例: `mktemp -t pr-body`）で作ったファイルに、Phase 5 で組んだ内容を heredoc で書き、出たパスをリテラルで次の呼び出しに書き込んで `--body-file` で渡す（シェル変数は呼び出しをまたがないので、タイトル・ブランチも値を書き込む。対象の repo の作業ツリーには書かない。PR を作った後は消してよい）。push とも分ける（PR を作った後の検査の hook がコマンドを拾い、結果の URL も読みやすいため）。

```bash
# Create PR with generated title and description
gh pr create \
  --title "<PR のタイトル>" \
  --body-file <前の呼び出しで書いたファイルのパス> \
  --base <ベースブランチ> \
  --head <今のブランチ> \
  --draft
```

ドラフト PR として作成し、ユーザーが内容を確認してから公開できるようにします。

ローカル検査の設定（`~/.config/gamonges-prompt/pr-local-checks/<owner>__<repo>.conf`）が `READY_ON_PASS=1` の repo では、依頼に「draft にしない」とあっても `--draft` を外さない。Ready は hook が、その HEAD で型検査と起動スモークが passed になった後に出す。Codex で動いているとき・hook を止めているとき（`~/.local/state/pr-local-checks/disabled`）は hook が動かないので、PR を作った後に `~/.claude/scripts/hook-pr-local-checks.sh --run` を 1 回流す（passed なら同じ判定で Ready になる）。hook が Ready にできなかった回の後に手で `gh pr ready` を打つと、今の head の検査記録が無ければ hook（`--gate`）が止める。理由の文どおり `--pre-ready` を流す。終了コード 0 なら Ready まで済んでいる。1 なら出力の理由を読む（検査が passed でも Ready の操作が失敗した回を含む）。

### Phase 6.5: シリーズへの登録と同期

Phase 4.5.3 で**シリーズの PR**（`series:` があり series.md もある）と判定したときだけ行う。`$S` は `series:` の値、`$SYNC` は `python3 ~/.claude/skills/series-sync/scripts/series_sync.py`（`$SYNC` は本文の略記。実行するときは毎回展開して書く。シェル変数に入れて `$SYNC check …` とすると、zsh では引数に分かれずに失敗する）（`disable-model-invocation: true` の skill は `Skill` ツールで呼べないので、`../series-sync/SKILL.md` を読んでスクリプトを直接実行する）。

```bash
repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
$SYNC register "$S" --repo "$repo" --branch "$current_branch" --pr <作った PR の番号> --worktree "$(git rev-parse --show-toplevel)"
```

| register の結果 | 次の行動 |
|----------------|---------|
| exit 0（`registered:`／`unchanged:`） | `../series-sync/SKILL.md` の「同期の手順」に従う。手順が止まった・キャンセルされたときも、その結果を持って Phase 6.6 へ進む |
| exit 3（曖昧・衝突・候補なし） | 候補（0 件なら「候補なし」）を見せ、「段を選ぶ（`--stage <段>` を付けて再実行）／シリーズに登録しない」を尋ねる。登録しないを選んだら同期せずに Phase 6.6 へ進む（PR は作成済みで、本文は全体像なしのまま。本文に図を後から足すことはしない。図解は Phase 6.6 で付ける）。`--stage` の再実行も exit 3 なら、登録しないと同じ扱いにする（再度は尋ねない） |
| exit 1（series.md の解析・ロックの失敗など） | エラーと「PR は作成済み・未登録。series.md を直した後に `/series-sync` で登録（`warning:` から `register --stage`）と同期ができる」を報告して Phase 6.6 へ進む（再試行しない） |

### Phase 6.6: 図解を載せる

作った PR に、`./reference/pr-visual.md` の手順で図解を載せる。6.5 を行わない PR も、ここは通る。6.5 の後に行うのは、同期も同じ PR の本文を書くため。

- `publish` に `--require-marker` を付ける（作ったばかりの本文に目印が無ければ、本文が入っていない印）
- rc=3 は `data.json` を直して 2 回まで、PR が変わった rc=4 は `facts` から 1 回だけやり直す
- **どの終了コードでも Phase 7 へ進む**。載せられなかったときも PR の作成は成功として扱い、理由を Phase 8 に回す

### Phase 7: Open PR in Browser

```bash
# Open the created PR in browser
gh pr view --web
```

### Phase 8: Completion Report

ユーザーに以下の情報を報告します：

- 作成された PR の番号と URL
- PR のタイトル
- 生成された PR 本文の主要な内容
- ローカル検査: プロジェクトの設定（`~/.config/gamonges-prompt/pr-local-checks/`）があれば、PostToolUse の hook が裏で型検査と起動スモークを流し、成功以外の結果は後でこのセッションに届く（成功は記録だけ）。待たずに次に進んでよい（`-p` のセッションだけは、検査が終わるまでツールの結果が返らない。詳細は README の「PR 作成後のローカル検査」）。`READY_ON_PASS=1` の repo では、passed なら hook が Ready にする。成功以外と Ready にできなかった回は後で届く
- 全体像（シリーズの PR だけ）:
  - シリーズの PR: 登録した段と同期の結果（`../series-sync/SKILL.md` の「同期の手順」の手順 7 の項目: 書いた PR・unchanged・skipped・mismatch・failed・error・plan の DIR）。キャンセルしたなら「後で `/series-sync` を実行すれば全体像が入る」
  - 登録しなかった・できなかった・series.md が無かった: その旨と、後から `/series-sync` で登録・同期する手順
- 図解（Phase 6.6）: 図解の URL。作らなかったなら理由を 1 行。失敗したなら理由と、やり直しの 1 行（`/create-pr --visual <PR の URL>`。rc=7 なら、正典の「rc=7 の理由と次の行動」の表から）。stderr の「警告:」と「計画の表と違う」の行と、`omitted` に書いた理由も 1 行ずつ
- 意味のカード（Phase 4.5.4）: 読んだか。`head` が今の HEAD と違えば「カードが古い（<head> の時点）」
- 報告ファイルの検査（Phase 4.5.5）: 報告ファイルが無かったなら「報告ファイルなし（テストで確かめたことを省いた）」の 1 行。欠けのまま作ったなら、その件数。冒頭の 3 つ・テストで確かめたことのどれかを省いた・行番号を書かずに作ったなら、その理由を 1 行
- 次のステップ:
  - 載せる関連リンクがあれば、PR 概要に行を足す
  - 動作確認チェックリストを確認する
  - ドラフトを解除して公開する（`READY_ON_PASS=1` でない repo だけ。ローカル検査の設定がある repo では、作成後に head が変わっていると `gh pr ready` が止められる。理由の文の `--pre-ready` を 1 回流してから打ち直す）
  - レビュアーをアサインする

例:

```
✅ プルリクエストを作成しました

PR #123: Add user authentication
URL: https://github.com/organization/repo/pull/123

📝 次のステップ:
1. 関連する Issue やドキュメントがあれば、PR 概要に「関連リンク」の行を足してください
2. 動作確認チェックリストを確認してください
3. 準備ができたら、ドラフトを解除して公開してください
4. レビュアーをアサインしてください
```
