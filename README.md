# Claude Skills & SubAgents Collection

Claude Code と Codex で使用するための Skills と SubAgents のコレクションです。

## 概要

このリポジトリには、すべてのプロジェクトで共通して使用できる Claude の拡張機能が含まれています。個人の Neovim の設定（`nvim/`）も管理しています。

### 📁 構成

```
shared/                  # 共通資産（正本）。Claude Code と Codex の両方がここを参照する
├── agents/              # subagent 定義（~/.claude/agents/ へ配置。Claude Code はサブフォルダも再帰的に読む）
│   ├── 01-core-development/     # コア開発
│   ├── 02-language-specialists/ # 言語スペシャリスト
│   ├── 03-infrastructure/       # インフラ
│   ├── 04-quality-security/     # 品質・セキュリティ
│   ├── 05-business-analysis/    # 業務分析
│   └── 06-architecture/         # アーキテクチャ
├── skills/              # エージェント スキル（SKILL.md 必須、frontmatter に name と description 必須）
│   ├── ask/
│   ├── design/
│   ├── implement/
│   ├── review/
│   └── ...
├── scripts/             # ユーティリティスクリプト・hook
│   ├── knowledge.py     # tmp/ の md の frontmatter の検査・目録（tmp/index.md）・版の保存（snapshot）
│   ├── review-to-atlas-notes.py  # /review の tmp/review/unified.md の指摘を atlas.nvim の Notes にする（手動で呼ぶ）
│   ├── statusline.py
│   ├── sync-cursor-skills.sh
│   └── verify-skills.sh
├── mcp/
│   └── redash-gateway/  # Redash の MCP の常駐（Dockerfile と start.sh。手動で立てる。setup.sh の管理外。手順は「Redash の MCP の常駐（手動）」）
└── global-rules.md      # 全プロジェクト共通の規約（~/.claude/CLAUDE.md と ~/.codex/AGENTS.md にマーカーブロックで配置）

claude/                  # Claude Code 固有
├── settings.json        # hook 定義・deny リスト等（~/.claude/settings.json へ symlink）
└── plugins/             # Claude Code のプラグイン（ローカルの marketplace。setup.sh の管理外で、claude plugin marketplace add で導入する）
    └── tsgo-lsp/        # TypeScript 7 の内蔵 LSP を使う code intelligence（手順は claude/plugins/tsgo-lsp/README.md）

nvim/                    # Neovim の設定（~/.config/nvim へ symlink。Claude と Codex の共通の段で扱う）

codex/                   # Codex 固有
├── codex-rules.md       # Codex 専用の読み替え表（~/.codex/AGENTS.md にマーカーブロックで配置）
├── gen-agents.py        # agents の .md から Codex の TOML を生成する（setup.sh と verify-skills.sh の check 10 が使う）
└── verified-codex-version  # 信頼ハッシュ・apply_patch の文法を確かめた Codex の版（verify-skills.sh の check 13 が今の版と比べる）
```

> **注**: Anthropic 公式により Custom Commands は Skills に統合されました（出典: https://code.claude.com/docs/en/custom-skills.md ）。本リポジトリでも旧 `claude/commands/` を廃止し、すべて `shared/skills/<name>/SKILL.md` 形式に統一しています。

## 🚀 セットアップ

### インストール

リポジトリをクローンして、セットアップスクリプトを実行します：

```bash
git clone <repository-url>
cd gamonges-prompt
./setup.sh install
```

これにより、以下の場所に配置されます。`~/.codex` が在れば Codex にも展開されます（無ければ省略し、`~/.codex` は作りません）：

| 資産 | Claude Code | Codex |
|------|-------------|-------|
| Skills | `~/.claude/skills/<name>`（symlink。repo の更新が即座に反映される） | `~/.agents/skills/<name>`（symlink）。同名の他者の実体・リンクには触れず warn する |
| Agents | `~/.claude/agents/`（symlink。`shared/agents/<カテゴリ>/` の定義を basename で平置きにする。ユーザーレベルの subagent を読み込む場所） | `~/.codex/agents/<name>.toml`（**install 時に `.md` から生成**。**`shared/agents/` を編集したら `./setup.sh install` を再実行する**。手書きの TOML には触れない） |
| 共通規約 | `~/.claude/CLAUDE.md` のマーカーブロック | `~/.codex/AGENTS.md` のマーカーブロック 2 つ（共通規約と、Codex 専用の読み替え表 `codex/codex-rules.md`） |
| Hook | `~/.claude/settings.json`（symlink）の定義が `~/.claude/scripts/` を実行する | `~/.codex/hooks.json` の**自前エントリだけ**（各イベントの先頭のグループ。Muxy・Orca の位置は動かさない）。変わったら Codex の `/hooks` で信頼し直す（効かない経路は「Codex で使うときの注意」） |
| settings.json | `~/.claude/settings.json`（symlink） | — |
| Neovim の設定 | `~/.config/nvim`（`nvim/` への symlink。既存の実ディレクトリ・実ファイル・他所へのリンクは `nvim.pre-install.*` に退避） | （共通。Codex の段では張らない。Codex の外部エディタも nvim） |
| Scripts | `~/.claude/scripts/`（**実体コピー**。編集・pull したら `./setup.sh install` を再実行する） | （共通。Codex の hook も同じスクリプトを実行する） |
| Worker rules | `~/.claude/worker-rules/`（`shared/worker-rules/*.md` の**実体コピー**。Kaka の worker の指示書に写す禁止事項で、`worker-spec.py` が `--rules-dir` を省くと読む。編集したら `./setup.sh install` を再実行する。手で直したファイルは `.backup.*` に、repo から消えた md は `.orphan-backup.*/` に退避する） | （共通） |
| 毎晩のディスク掃除 | `~/Library/LaunchAgents/local.gamonges-prompt.disk-cleanup.plist`（macOS だけ。HOME が本物のホームのときだけ launchd に登録する。中身と止め方は「毎晩のディスク掃除（macOS）」） | （共通） |
| 重い処理の見張り | `~/Library/LaunchAgents/local.gamonges-prompt.heavy-watch.plist`（macOS だけ。登録の条件は上と同じ。中身と休ませ方は「重い処理の見張り（macOS）」） | （共通） |

install が失敗したとき・並行して実行したとき:

- `~/.claude/worker-rules/` の配置・`~/.claude/CLAUDE.md` の共通規約と、Codex 側の各段（hooks.json → skills → agents → `~/.codex/AGENTS.md` の順）は、1 つが失敗しても残りの段を最後まで実行し、最後に失敗した段の一覧を出して exit 1 で終わる（完了メッセージは出ない。理由は各段の ✗ の行にある）。hooks.json を最初に置くのは、他の段の失敗で Codex のガードが入らないままにしないため。それより前の scripts・skills・agents・settings.json の配置で失敗したときは、その場で止まる
- 次のときは、そのファイルに何も書き込まずに段を失敗させる（uninstall は同じ場合に撤去せず warn する）: 読めない、またはマーカーの並びが「BEGIN 行 1 つ・その後ろに END 行 1 つ」でない `~/.claude/CLAUDE.md`・`~/.codex/AGENTS.md`（BEGIN 以降を消さないため。手で直す）、空・JSON のオブジェクトでない `~/.codex/hooks.json`、読んだ後に他のツール（Codex・Orca・Muxy）が書き換えた hooks.json（もう一度 install する）、hooks.json に自前 hook が残っているのに自前 hook を 1 本も含まない `claude/settings.json`（撤去は uninstall の役目）
- install・uninstall・migrate は `~/.claude/.setup.lock` で直列化する（status は取らない）。実行中に別の setup.sh を起動すると、後の方が PID を出して止まる。強制終了（SIGKILL 等）の後にロックが残ったら、他に setup.sh が動いていないことを確かめてから `rm -rf ~/.claude/.setup.lock` で消す（自動では奪わない）

### 状態確認

```bash
./setup.sh status
```

### 検証

```bash
./shared/scripts/verify-skills.sh   # SKILL.md 数 / frontmatter (name とディレクトリ名の一致) /
                                    # symlink / scripts と worker-rules の同期・orphan・install 元 / listing budget /
                                    # disable-model-invocation と agents/openai.yaml の一致 /
                                    # Codex 側（~/.codex があるとき）の skills・agents・AGENTS.md・hooks.json の同期と位置 /
                                    # Claude・Codex の設定に serena の MCP 登録が残っていないか（warn）
                                    # fail があれば exit 1、warn のみなら exit 0
```

テスト（CI が無いので手で回す）:

```bash
bash shared/scripts/tests/test-guardrails.sh     # hook の挙動（Claude Code・Codex の両入力）。shared/scripts/ を編集したら
bash shared/scripts/tests/test-setup-codex.sh    # setup.sh・verify・agents の TOML 生成の挙動（sandbox HOME）。setup.sh や codex/ を編集したら
bash shared/scripts/tests/test-series-sync.sh    # series-sync の同期スクリプトの挙動（偽の gh。python3 と /usr/bin/python3）。series_sync.py を編集したら
bash shared/scripts/tests/test-codex-run.sh      # codex-run.sh の挙動（偽の companion）。codex-run.sh を編集したら
bash shared/scripts/tests/test-evidence-report.sh  # 工程の証拠の報告ファイルの CLI（偽の repo・worktree・bare の origin。python3 と /usr/bin/python3）と skill の配線。evidence-report.py か、呼ぶ skill の手順（review・fix の `(要確認)` の書式を含む）を編集したら
bash shared/scripts/tests/test-value-contract.sh  # 値の意味の契約の検査（value-contract.py。ask・design が書く形の fixture。python3 と /usr/bin/python3）。value-contract.py か正典（brief/reference/value-contract.md）を編集したら。append への組み込みは test-evidence-report.sh
bash shared/scripts/tests/test-worker-spec.sh    # Kaka の worker 指示書の CLI（worker-spec.py。偽の repo・linked worktree・bare の origin・偽の orca と gh。python3 と /usr/bin/python3）と手順書の配線。worker-spec.py か、worker-launch.md・worker-request.md を編集したら
bash shared/scripts/tests/test-knowledge.sh      # knowledge.py の規則・目録・snapshot と、skill の雛形の frontmatter（python3 と /usr/bin/python3）。knowledge.py か tmp/ に md を書く skill の雛形を編集したら
bash shared/scripts/tests/test-series-inbox.sh   # series-run の横断の受信箱の挙動（SERIES_RUN_STATE_DIR。python3 と /usr/bin/python3）。series_inbox.py を編集したら
bash shared/scripts/tests/test-series-record.sh  # series-run の記録の CLI（series_record.py。偽の状態ファイル・偽の gh・偽の worktree。python3 と /usr/bin/python3）と手順書の配線。series_record.py か、series-run の SKILL.md・stage-type.md・state-format.md を編集したら
bash shared/scripts/tests/test-predeploy-check.sh  # 配備の前の前提の照合の CLI（predeploy_check.py。偽の gh・aws。python3 と /usr/bin/python3）と手順書の配線。predeploy_check.py か、series-run の reference/predeploy.md・SKILL.md の配線を編集したら
bash shared/scripts/tests/test-review-to-atlas-notes.sh  # review-to-atlas-notes.py の挙動（偽の gh・偽の atlas-notes。python3 と /usr/bin/python3）。スクリプトを編集したら
bash shared/scripts/tests/test-review-canon-gap.sh  # /review の正本の読み残しの照合（canon_gap.py。python3 と /usr/bin/python3）と手順書の配線（観点ファイルの目印の書き出しを含む）。canon_gap.py か、review の SKILL.md・review-core.md の 8・unified.md の雛形・pr-explain の repo-lenses.md・series-run の stage-type.md の行の参照を編集したら
bash shared/scripts/tests/test-disk-cleanup.sh   # disk-cleanup.sh の挙動（偽のコマンド。/bin/bash 3.2 でも）。disk-cleanup.sh を編集したら
bash shared/scripts/tests/test-kaizen-registry.sh  # 有効性の確認の登録簿の CLI（kaizen-registry.py。偽の git repo。python3 と /usr/bin/python3）とセッション開始の表示の hook。CLI・hook・正典（series-retro/reference/registry.md）を編集したら
bash shared/scripts/tests/test-compact-hooks.sh  # 圧縮の前後の hook（hook-precompact-keep.sh・hook-compact-state.sh。偽の git repo・ls-files だけ失敗・差し替える偽の git）。hook か正典（brief/reference/state-file.md）を編集したら
bash shared/scripts/tests/test-stg-preflight.sh  # STG 検証の前の preflight CLI（stg-preflight.py。偽の Redash gateway・偽の gh。python3 と /usr/bin/python3）。stg-preflight.py か、series-run の worker-spec.md の preflight の手順を編集したら（テストが worker-spec の preflight の項目の語の存在を確かめる）
bash shared/scripts/tests/test-pr-local-checks.sh  # PR 作成後のローカル検査の hook（偽の gh・実物と同じ構成の偽のロック。/bin/bash 3.2）。hook-pr-local-checks.sh を編集したら
bash shared/scripts/tests/test-local-prisma-deploy.sh  # prisma migrate deploy の接続先の hook（偽の backend・偽の lsof。判定だけで DB に触れない）。hook-require-local-prisma-deploy.sh を編集したら
bash shared/scripts/tests/test-heavy-lock.sh     # マシン全体の重い処理のロック（偽の処理 sleep・repo 側のロックと同じ取り方の偽の持ち主）。heavy-lock.sh を編集したら
bash shared/scripts/tests/test-heavy-watch.sh    # 重い処理の見張り（模擬の処理・偽の通知。/usr/bin/python3。約 80 秒）。heavy-watch.py を編集したら。launchd の下での確認は heavy-watch-launchd.sh（一時の名前で登録し、終わったら外す。手で流す）
bash shared/scripts/tests/test-pr-explain-overview.sh  # pr-explain の図解の流し込み（埋め込みのエスケープ・データの検証。python3 と /usr/bin/python3）。render_overview.py か図解の雛形を編集したら
bash shared/scripts/tests/test-pr-visual.sh      # create-pr の図解（pr_visual.py。偽の gh。検査・描画の重なり・投稿と本文の案内。python3 と /usr/bin/python3）と skill の配線。create-pr/scripts/、create-pr・stack-pr-submit の手順・雛形・pr-visual.md・pr-visual-frontend.md、design/reference/state-transitions.md と、それを指す design・review-plan・state-machine の文を編集したら
bash shared/scripts/tests/test-release-video.sh  # release-video の補助スクリプト（偽の ffmpeg・ffprobe・say・VOICEVOX。python3 と /usr/bin/python3）。scripts か雛形を編集したら
bash shared/scripts/tests/test-review-adr-scripts.sh  # review-adr のスクリプト（観点の選択・Notion の本文の取り出し・入力のガード。python3 と /usr/bin/python3）。shared/skills/review-adr/scripts/ を編集したら
bash shared/scripts/tests/test-sync-claude-to-worktree.sh  # worktree 同期の hook の挙動（偽の repo と linked worktree・偽の HOME）。sync-claude-to-worktree.sh を編集したら
bash shared/scripts/tests/test-settings-deny.sh  # settings.json の permissions.deny の並び（git の ignore の判定で代える。Claude Code は起動しない）。deny の Read・Edit の行を編集したら
```

### アンインストール

```bash
./setup.sh uninstall
```

毎晩のディスク掃除の LaunchAgent も、launchd の登録を外して plist を消す（plist を手で消していても、登録が残っていれば外す）。状態（`~/.local/state/disk-cleanup/`）とログは残す。

重い処理の見張りの LaunchAgent は、スクリプトを消す前に外す。外せなければ plist と `~/.claude/scripts/heavy-watch.py` を残し、外すコマンドを出してほかの段を続ける（外してからもう一度 uninstall する）。外れても plist を消せなければ、スクリプトを残してその旨を出す（消せる状態にしてからもう一度 uninstall する）。状態とログは残す。

### 旧形式からの移行（他端末で旧バージョンを install していた場合）

```bash
git pull
./setup.sh migrate    # 旧形式 (commands→skill 化されたディレクトリ・旧配置先 ~/.claude/sub-agents/ のリンク) を撤去し、
                      # 旧 claude/ を指す skills・agents のリンクを shared/ へ張り替える（Claude 側のみ。Codex 側には触れない）
./setup.sh install    # 新形式で再インストール
```

### Codex で使うときの注意

- **skill は `$name` で呼ぶ**（Claude Code の `/name` に当たる）。skill・agent の本文は Claude Code の語彙（`/name`・`AskUserQuestion`・`Skill` ツール等）で書かれており、`~/.codex/AGENTS.md` に入る読み替え表（`codex/codex-rules.md`）が Codex 向けに読み替える
- `disable-model-invocation: true` の skill は、Claude Code では `/` 呼び出しのみ。Codex では frontmatter のこのフィールドが効かないので、skill ごとの `agents/openai.yaml`（`policy: allow_implicit_invocation: false`）で自然文からの起動を止めている。`verify-skills.sh` の check 9 が一致を検査する
- **hook の信頼**: Codex は hook の信頼を「配列上の位置と定義」に紐づけ、変わった hook は `/hooks` で信頼し直すまでスキップする（= ガードが黙って開く）。install は自前の hook だけを各イベントの先頭に置いて、Orca・Muxy の位置を動かさない。`./setup.sh install` が hooks.json を書き換えたら（install が最後に案内する。信頼は定義に紐づき、スクリプトの中身には紐づかないので、スクリプトの更新だけでは外れない）、Codex で `/hooks` を開いて「要レビュー」が出ていないか確認する（check 12 が位置と信頼キーを検査する）。install の hooks.json の段が「先頭の自前グループの後ろに自前の hook があります」で失敗したら（hooks.json には書き込まない）、自前の hook を先頭のグループにまとめてから install をやり直し、`/hooks` でそのイベントの全件を信頼し直す
- Codex は `ask`（確認プロンプト）に未対応なので、確認が要る操作の hook は Codex では `deny` で止め、理由に `[要確認]` と付ける。モデルはユーザーに確認して、ユーザー自身に実行してもらう（SKILL.md の lint と tmp/ の md の検査の frontmatter の deny は、直した内容で再実行する。違反の deny には `[要確認]` が付かない。`[要確認]` が付くのは CLI の失敗などの ask で、これはユーザーに確認して実行してもらう）
- **Codex の Claude からの取り込み**（`/import` と、起動時の案内）は、ユーザーが進めたときだけ動く。移すのは `~/.claude/CLAUDE.md`・repo の `CLAUDE.md`・hook・skills・subagent・設定・MCP・最近の会話で、**既にある `AGENTS.md`・`hooks.json`・skills・subagent は上書きしない**（移し先が無いか空のときだけ書く。0.160.0・0.162.0 のソースと、2026-10-09 の実機で確認）。書くときは「Claude → Codex」の語の機械的な置き換えがかかるので、パス（`~/.claude/scripts/` 等）が壊れる。次の 2 つに注意する
  - `~/.codex/AGENTS.md` や `hooks.json` を消した・空にした後に取り込むと、置き換えの入った版が書き戻される。取り込みの前に `./setup.sh install` を済ませておく（install がブロックと自前 hook を入れるので、移し先が空でなくなる）
  - `shared/agents/` に足した agent を install する前に取り込むと、生成ヘッダの無い TOML ができ、install が手書きと見なして上書きしない（古いまま残る）。足したら先に `./setup.sh install` する
- `~/.agents/skills` は他のツール（skills CLI 等）も書き込む共有の場所。同名の実体（例: Bugbot 用の `review`）があると install は触らず warn する。その名前を Codex で呼ぶと、repo の skill ではなく既存の実体が起動する（例: `$review` は Bugbot のレビューを走らせ、`tmp/review/unified.md` を作らないので `/fix` へ続かない）。repo 側を使うなら、既存の実体を別名に退避してから install し直す
- Codex が読む指示は `~/.codex/AGENTS.md` と repo 直下の `AGENTS.md` の合計で 32 KiB まで。超えると後から読まれる repo 直下の `AGENTS.md` が欠ける（check 11 が検査する）
- **ガードが効かない経路**（hook では塞げないので、書き方で避ける。避け方は読み替え表にある）
  - `write_stdin` で対話シェルに打ち込んだコマンドは、どの hook も通らない
  - シェルで `apply_patch <<'EOF'` を実行すると、hook には `Bash` として届き、SKILL.md の lint と tmp/ の md の検査に当たらない
  - `exec_command` の `workdir` は hook に渡らず、contract-link は turn の作業ディレクトリのリポジトリを検査する。tmp-commit と破壊的 git はコマンド文字列だけで判定するので影響しない。第一ガードの `skip-worktree` は経路を問わず効くので、これは 2 枚目の穴（`workdir` が渡らないことはバイナリの解析による推定で、実機の入力では採取していない）

### tmp/ の md の frontmatter 検査

`tmp/` の md には OKF v0.2 の frontmatter（`type`・`title`・`description`・`status`）が要る。書式は `python3 ~/.claude/scripts/knowledge.py spec`、種類の一覧は `knowledge.py types`。今ある文書の一覧は `knowledge.py lint`（違反があれば exit 1）、目録 `tmp/index.md` は `knowledge.py index` で作り直す。上書きが契約の成果物の旧版は `knowledge.py snapshot <path>… --reason <理由>` で `<名前>.archived-<YYYYMMDD-HHmm>-<理由><拡張子>` に残す（元の中身と mtime は変えない。名前の理由は語の文字・`.`・`-` 以外を `-` にしたもので、元の文は写しの `archived_reason` に残る）。

判断記録（AGENTS.md に置かないのは、Codex の指示のサイズの上限のため）:

- **既存の hook（`hook-lint-skill-frontmatter.sh`）に対象を足した。** apply_patch の解釈はこの hook にしか無く、新しい hook を足すと settings.json が変わって Codex の信頼し直しが要る。判定の本体（必須キー・対象の判定・違反の比較・雛形）は `knowledge.py check` だけが持ち、hook は書いた後と書く前の中身を作って渡すだけ
- **対象**: `.git` のあるディレクトリ直下の `tmp/` の `.md`。`tmp/_runs/`（生ログ）・`tmp/_assets/`（画像）の下と、`index.md`・`log.md`・`SKILL.md` は外す。scratchpad（`/private/tmp/…`）は `tmp` の親に `.git` が無いので外れる。名前の大文字小文字は区別しない（`TMP/`・`.MD`。APFS に合わせる）。パスの字面で当たらなければ symlink を解決した実体でも見る（字面が先なので、repo の外へ向けた `tmp/` の symlink も対象。実体はまだ無い末尾を残して解決する）
- **今ある文書は必須にしない（grandfather）。** 書く前の中身に frontmatter が無い Edit・Update File は必須の 4 キーの不足を問わない。frontmatter を持つ文書の編集は、違反の種類（`missing:<key>`・`invalid:<key>`・`no-frontmatter`・`unsupported-syntax`）の集合が増えないものだけを通す。install 前の不完全な frontmatter（brief の context.md・`status` の無い grill.md）への Edit・Update File での追記はこれで通る（Write で全体を書き直すと、書く前の中身を問わず 4 キーが要る）。比べるのは違反の種類で、値の変化（`status: foo` → `bar`）は見ない。frontmatter の無い文書に frontmatter を付ける Edit・Update File は、必須の 4 キーの不足だけを免除し、付けた値の誤り（`invalid:status`、`deprecated` での `superseded_by` の欠落等）は止める（誤った値が以後の Edit の基準にならないように）。Write と Add File、無いファイルを作る Edit・MultiEdit（空の `old_string`）は書く前の中身を問わず必須。対象外の場所から `*** Move to:` で tmp/ に入る文書も免除しない
- **fail-closed の範囲**: CLI が無い・exit 2・python が無いときは、tmp/ の md の書き込みだけを ask（Codex は `[要確認]` の deny）にする。「tmp/ の md か」は bash 側でも判定する（`.git` の確認だけ。除外は CLI に任せ、CLI が無ければ除外に当たるものも止める＝安全側）ので、scratchpad の md は CLI が無くても止まらない。apply_patch を解釈できないときは、見出し（Add File・Update File・Move to）のパスを cwd で解決して tmp/ の md に触れる疑いを見る（文字列の部分一致にすると、cwd が tmp/ の下の相対パスを見落とし、scratchpad を誤って止める）
- **Bash で書かれた md は通る**（`cat >`・`tee`・python）。既存の deny と同じく Read/Edit/Write/apply_patch の経路だけを守る。漏れは `knowledge.py lint` で拾う
- **YAML との互換**: check は YAML の部分集合として寛容に読み、YAML パーサとの互換は保証しない（`title: 調査: 既存の hook` も通す）。knowledge.py が書く値（snapshot の写し）は、要るときだけ単一引用にして YAML としても読める形にする。保存庫・ナレッジ化で YAML パーサを使うときに check を厳しくする
- **プロジェクト単位では外せない**: hook はグローバルに効き、外部の書き手（`/goal` の `tmp/goal.md`・グローバル CLAUDE.md の `tmp/plan.md`）も初回は deny を挟む。理由に雛形が出て 1 回で回復できる。外す手段を足すと、外したまま忘れても気づけない（ガードが黙って開くのと同じ型）ので足さない
- **AGENTS.md の挙動テストの一覧に `test-knowledge.sh`・`test-series-inbox.sh`・`test-review-to-atlas-notes.sh` は足していない**: Codex の指示（`~/.codex/AGENTS.md` ＋ repo の AGENTS.md）は既に上限 32 KiB を超えている（F-5）。一覧は上の「挙動テスト」と `verify-skills.sh --with-behavior-tests` が持つ。F-5 の解消時に AGENTS.md へ移すかを決める
- **止まったら**: deny の理由に付けるべき frontmatter の雛形が出るので、それを先頭に足して書き直す。ask（CLI の失敗）は `./setup.sh install` 済みか（`~/.claude/scripts/knowledge.py` があるか）を確かめる

### git push の確認と .env 系の制限

判断記録（AGENTS.md に置かないのは、上と同じく Codex の指示のサイズの上限のため。settings.json はコメントを書けない）:

- **`permissions.ask` の `Bash(git push:*)` を外し、既定のブランチへの push だけを `hook-confirm-destructive-git.sh` で ask にした。** worker の feature ブランチへの push は毎回 Yes で、毎回の確認は中身を読まずに承認する習慣を育てる（ガードを別の方向から無効にする）。既定のブランチは `main`・`master`・`develop` と `refs/remotes/<リモート>/HEAD` の値（取れなければ名前の 3 つだけ）。Codex では `[要確認]` の deny。`release/*`・`trunk`・`production` などは集合に入れず、GitHub の branch protection に任せる（`refs/remotes/<リモート>/HEAD` が指すときだけ既定のブランチとして扱う）
- **押す先は引数と git の参照から求め、求められなければ ask に倒す。** `<src>:<dst>` は dst、`<name>` は同名、`HEAD`・`@` は `symbolic-ref HEAD`、refspec が無ければ `@{push}`。`--all`・`--branches`・`--mirror`・`--prune`・`--repo`、知らないオプション、git のグローバルオプション（`-C` と押す先に関わらないもの以外。`-c`・`--git-dir` など）、`$`・バッククォート・glob を含む引数、`sudo`・`xargs`・`ssh` などのラッパーの中、許可に無い `GIT_*` の代入・`export`（`GIT_CONFIG_*`・`GIT_DIR` は hook から見えない所で押す先を替える。`GIT_TRACE*`・`GIT_SSH_COMMAND` などは通す）、`push.default=matching` の refspec の無い push（`git push`・`git push origin`。同名の全ブランチを押す）、明示したリモートと `@{push}` のリモートの食い違い、`remote.<r>.push` の設定（`@{push}` は今のブランチの対応しか返さないが、`git push <r>` は設定の全部を押す。`:<dst>` を省いた明示の refspec も、この設定が押す先を替える）は ask。refspec の `+`（強制）も宛先によらず ask（force の判定は `-f`・`--force`・`--force-with-lease` しか拾わず、permissions.ask を外すと `+` を止める経路が無くなるため）
- **押す先を確定できない push は、保護リストの repo なら通す（2026-11-30）。** 理由を Hard（`-f`・`--force*`・refspec の `+`・`--mirror`・`--prune`・`--repo`・知らないオプション・`-c` などのグローバルオプション・`GIT_*`・`$` を含む引数・ラッパーの中・`remote.<r>.push` が設定されている）、Default（既定のブランチへの push と確定したもの）、Unsure（同じ repo の中のどのブランチかを確定できないもの: `--all`・`--branches`・`@{push}` や `HEAD` を求められない・`push.default` を読めない・`matching`・リモートの食い違い・押す先を決められない refspec）に分ける。Hard・Default は全 repo で ask。Unsure だけのとき、その push の実行先の repo の全 push URL が保護リストにあれば通す。理由は最後まで集める（Unsure で止めると、同じ push の後ろの `--prune`・`main`、後ろの push の `+refspec` を見落とす）。理由文は Default → Unsure の順で最初のもの（Hard はその場で返す）
  - **保護リスト**: `~/.claude/protected-push-repos.txt`（1 行 1 つの `owner/repo`、`#` 以降は無視、大文字小文字は区別しない）。PUBLIC の本 repo に非公開の repo 名を書かないため、repo の外に置き、setup.sh も扱わない。書くのは、既定のブランチ（develop・main）への直接 push と force push を GitHub のブランチ保護がオーナーを含めて拒否する repo だけ（保護が外れたらリストから消す）。ファイルが無い・空・読めないときは今と同じ（ask）。hook の中で gh api は呼ばない（PreToolUse ごとにネットワークと認証に依存し、失敗時に揺れるため）。テストは `CLAUDE_GUARDRAIL_PROTECTED_REPOS_FILE` で場所を差し替える（HOME を替えると mise の shim の python3 が壊れる）
  - **実行先の解決**: セグメントを実行順に読み、`cd`・`pushd`・`git -C`（相対は前の位置に重ねる）で位置を進める。コマンド中でちょうど 1 回、単独の代入（`W=/path;`・`export W=/path`）で値が `$` を含まない変数だけを展開する（2 回以上の代入・`for`・`read` で回す名前は展開しない）。cd を確定とみなすのは列の先頭か `;`・改行の後の cd で、コマンドに制御の語（`if`・`while`・`for`・`case`・`{` など）が無いときだけ。`&&`・`||` の後や制御の中の cd（実行されないことがある）と、サブシェル・パイプ・`&` があるときは、範囲は読まず移動の前後の両方を候補にする（安全側）。`cd` の後の相対の `-C` は、判定のディレクトリ（`HEAD`・`@{push}` を引く場所）を決めない（cwd から `-C` を重ねると前の cd を見落とす。変更前からの穴）。保護リストで通す前に、候補の repo ごとに push を当て直し（強制・既定のブランチと分かれば通さない）、`remote.*.push` の設定がある repo は通さない。引用の中の `$` を含む literal のパス（`cd '$W'`）は、引用を落とした後に展開して取り違えうる（残差。そういうパスの cd は普通は失敗し、`&&` で続く push は走らない）。`cd -`・`popd`・展開できない値は不明で、不明なら通さない。Codex は Bash の `workdir` が見えないので、`-C`・`cd` の絶対パスで決まったときだけ確定とみなす。同じ規則を `hook-block-tmp-commit.sh` の commit の実行先にも複製し、`test-guardrails.sh` の `EXD_ROWS` の同じ表を両方に当てる
- **git config は `--global`・`--system` の書き込みだけ ask（2026-11-30）。** `permissions.ask` の `Bash(git config:*)` を外し、repo の設定と読み取りは通す。読み書きは語の位置で決める: 書き込みの印（`--unset*`・`--add`・`--replace-all`・`--edit`/`-e`・`--rename-section`・`--remove-section`、サブコマンドの `set`・`unset` 等）があれば書き込み、読み取りの印（`--get*`・`--list`/`-l`、サブコマンドの `get`・`list`）があれば読み取り、どちらも無い旧形式は位置引数が 1 つ（キーだけ）なら読み取り・2 つ以上なら書き込み。サブコマンドは `config` の直後の最初の位置引数だけ（値の `get`・`list` を読み取りと取り違えない）。heredoc の本文と commit メッセージの中の語は読まない
- **`permissions.ask` の checkout・rebase・reset・rm を外した（2026-11-30）。** 作業ツリーの中で戻せる。`checkout -f`・`reset --hard`・`clean -f`・`branch -D`・`worktree remove --force` は本 hook が引き続き ask。`git checkout -- <file>` で commit していない変更が消えるのは受け入れた（`tmp/research.md` の棚卸し）
- **tmp/ は commit の時点で止める（`hook-block-tmp-commit.sh`、2026-11-30）。** wrapper（`bash -c`・`eval`・`xargs`）の `git add` の ask をやめた。`git commit` のとき、実行先の repo の staged（`-z` で読む。`git commit … -- <paths>` はそのパス）に `tmp/`（repo のルートか、commit したディレクトリの直下）があれば deny。PreToolUse は呼び出しの実行前に 1 回だけ走るので、中身を読めない add（wrapper・引数の `$`・glob）と commit が同じ呼び出しにあれば deny にして分けてもらう。実行先が不明な commit は見ない（残差）。Codex は Bash の `workdir` が hook に見えないので、入力の cwd を実行先とみなす（`-C` の絶対パスがあればそちら）。workdir が cwd と違うと、cwd の repo の staged の tmp/ で誤って止めることと、workdir の repo の tmp/ を見ないことがある。`git commit --include`（`-i`）は staged の全体も見る。パス指定は実行先から repo のルート相対に直して照合する（絶対パス・`..`）。直接の `git add tmp/`・`.`・`-A`・`--all` の deny は add の時点のまま
- **`git push --dry-run` は使わない。** pre-push のフック（テスト・ネットワーク）を走らせる
- **コマンドの書き方によらず push を見つける。** 前段は引用符・バックスラッシュ・改行を除いて `push` を含むかだけを見て、判定を python に任せる（前段を正規表現で絞ると、`"git" push`・`g\it push`・行の継続・`-C.` が python に届かず素通しになった）。python は、予約語とグループの記号（`if`・`then`・`do`・`{`・`!`・`time` など）を前置きとして読み飛ばし、コマンド置換（`$(…)`・バッククォート。二重引用の中も）の中を同じ判定で読み、`bash -c`・`sh -c`・`eval` の中身も同じ判定で読む（既定でないブランチへの push は通す）。ヒアドキュメントの本文は実行されないので、引用・算術式の外の `<<` から本文を除いてから読む（除かないと、commit メッセージの本文の行を push と読む）。引用無しのヒアドキュメント（`<<EOF`）の本文の中のコマンド置換は実行されるので、同じ判定で読む。行の継続はシェルの意味どおり語をつなぐ
- **安全側の誤検出**: 別々の語の `git` と `push` を含む未知のコマンド（`echo git push origin main`）は ask になる。単一引用の中のコマンド置換（`echo '… $(git push origin main) …'`）はシェルが実行しないので読まずに通す（`bash -c '…'`・`eval '…'` の中身は上のとおり読み、`ssh host '…'` などのラッパーは中に `git push` があれば ask）
- **残差**（判定できないので通る）: git の alias（`git p origin main`）、セッションで前に export した `GIT_*` や変数（`git $P` の P を前のコマンドで決めたもの）、Monitor 経由の push（Bash の matcher に当たらない。変更前から同じ）、`cd` の後と Codex での `remote.<r>.push`・`refs/remotes/<r>/HEAD`（入力の cwd でしか確かめない。cwd で見つかったときだけ ask を足す）
- **マージから install までの時差**: settings.json は symlink なので pull の時点で効き、scripts は `./setup.sh install` まで古い。その間は既定のブランチへの push に確認が出ず、`hook-guard-env-files.sh` も無いので exit 127（non-blocking）になり `.env.local` 等も守られない。2026-11-30 の変更では、`permissions.ask` の `Bash(git config:*)` が pull の時点で消え、`--global` の書き込みの確認は install まで出ない。pull と install を 1 つの手順で行い（間に Claude を動かさない）、install の後に `printf '{"tool_input":{"command":"git config --global x y"}}' | ~/.claude/scripts/hook-confirm-destructive-git.sh` で ask が出ることを確かめる。Orca のプロファイルの settings.json（通常のファイル）を追従させるのは install の後
- **判定のディレクトリが取れない入力は ask に倒れる（保護リストの repo で実行先を確定できたときを除く）。** `cd x && git push` の移動先と、Codex の `exec_command` の `workdir` は hook に渡らない。`-C` が無く、押す先を求めるのに git の参照が要る（refspec が無い・`HEAD`・`@`）ときは ask（Codex では deny）。ブランチ名を明示した refspec と、`git -C <dir> push …` は判定できるので通る（series-run の push は `-C` 付き）
- **.env 系の判定を `hook-guard-env-files.sh`（Read・Edit・Write・MultiEdit・Grep・NotebookEdit・apply_patch）に移した。** permissions は deny が allow より先に評価されるので（deny の中の `!` で一部を外せるが、下の判定は書ききれない）、`**/*.env*` の deny のままでは `.env.example`・`.env.sample` の allow が効かない（効いていない allow は外した）。判定は basename を小文字にして、`.env` と一致・`.env.`・`.env-`・`.env_` で始まる・`.env` で終わる・`<名前>.env.<拡張子>`（`prod.env.bak`・`secrets.env.json`）を deny。通すのは、区切りが `.`・`-`・`_` の example・sample と `<名前>.env.example`・`<名前>.env.sample`（見本）、`<名前>.env.<コードの拡張子>`（`x.env.ts` など。basename が `.env` で始まる `.env.ts` は止める）。`env/stg.ts`・`app-env.ts`・`.envrc` は通る。symlink は解決した先の名前でも判定する（相対パスは入力の cwd が基点）
- **`.envrc` は通す**: direnv の設定でシェルのコードを含み、読めないと direnv の設定を扱えない。秘密を置く運用なら、permissions の deny に `Read(**/.envrc)` を足す
- **Grep で覆う範囲**: `path` がファイルのときと、`glob` が `.env` 系を指すとき（`*.env*`・`**/.env.local`。`**/*.env.ts` は通す）だけ。ディレクトリを対象にした glob 無しの Grep は覆わない
- **Codex での範囲**: Codex はシェルで読むので、守られるのは apply_patch の書き込みだけ。hooks.json の信頼をし直すまでは、Codex では本 hook 自体もスキップされる
- **例外の無い名前は permissions にも残す**（`Read/Edit(**/.env)`・`Read/Edit(**/*.env)`）。hook が install 漏れなどで動かないときにも、最も多い `.env` は止まる
- **apply_patch は見出しで判定する**: Add File・Update File・Delete File と、Move to の移動先（移動元は Update File の見出し）。見出しが読めない patch は、本文に `.env` を含むときだけ止める（全部止めると、文法が将来変わったときに Codex の編集が全部止まる）
- **出すのは deny だけ**（ask を出さない）。秘密を読む操作に「承認すれば通る」経路を作らない。理由には「必要ならユーザーに依頼する」と書く。check 7(1) の ask を返す hook の一覧には入らない
- **Bash 経路は本 hook では見ない**（permissions の deny でも塞ぎきれない。AGENTS.md の deny の判断記録）
- **この変更のきっかけの「`env/stg.ts` の編集が止められた」は、`.claude/worktrees/<名前>/env/…`（worktree の下）での出来事だった。** 当時の deny（`**/*.env*`）はこの名前に一致しないので、Claude Code の `.claude/` の下の保護で止まった可能性が高い（未確定。確かめていない）。本 hook はこの名前を通すが、`.claude/` の保護は別の仕組みで、本 hook では変わらない
- **入れたら**: Codex では PreToolUse の自前グループが 1 つ増えるので、`./setup.sh install` の後に `/hooks` で PreToolUse の全件を信頼し直す

### 説明の書き方と聞き返しの検知

AI が付けた記号（案 B・P-2・X-7 など）の意味を忘れ、長い報告の後に「で、何すればいい？」となるのを減らす 3 段の仕組み:

1. **常に効くルール**: `shared/global-rules.md` の「説明の書き方」。install で `~/.claude/CLAUDE.md` と `~/.codex/AGENTS.md` の共通規約ブロックに入る
2. **迷ったときの skill**: `/where`。そのセッションの会話から、要するに・現在地・記号の凡例・決めることを出す（コンソールのみ。ファイルは書かない）
3. **自動の保険**: `hook-detect-clarification.sh`（UserPromptSubmit）。聞き返しの語があれば、意味と現在地を添えて答え直す指示を additionalContext で足す

判断記録:

- **ブロックしない。** UserPromptSubmit の exit 2 は発言の取り消しになるので、不正な入力も exit 1（non-blocking）にする。訂正検知の hook（不正な入力で exit 2）とはここが違う
- **短い語だけでは判定しない。** 「何」「つまり」単体ではなく、「って何？」「なんだっけ」「どういう意味」「噛み砕」「つまり？」「よくわからない」「わかりにくい」「何すればいい」のような連語か疑問符つきで拾う。「ってなんで」（理由の質問）は拾わない
- **オーナーの聞き返しでない部分を外してから照合する**: 閉じたコードブロック・インラインコード・行頭が `>` の引用行・1 行の中の「」（語そのものを話題にしている）・通知（task-notification）・他セッションのメッセージ（agent-message）・貼り付け（pasted_content）。閉じていないブロックは外さない（後ろを全部消して見落とすより、誤発火の方が軽い）
- **誤発火は指示の中で吸収する。** 直前の説明と関係の無い質問（「このエラーはどうすればいい？」）にも出るが、指示は「関係が無ければ無視する」と言うので、余計な 1 段落が出るだけで止まらない
- **Codex**: 規約（1）は `~/.codex/AGENTS.md` へ install が配る。hook（3）も hooks.json の UserPromptSubmit の先頭の自前グループに 1 本増えるので、`./setup.sh install` の後に Codex の `/hooks` で新しい hook を信頼する（グループの数は変わらないので、他の hook の位置は動かない）。Codex の指示は `~/.codex/AGENTS.md` と repo 直下の AGENTS.md の合計が 32 KiB を既に超えていて（2026-11-21 時点で約 2 KB 超。本変更で約 1.2 KB 増える）、超えた分（本 repo で Codex を使うときの repo 直下の AGENTS.md の末尾）は読まれない

### 毎晩のディスク掃除（macOS）

`./setup.sh install` は LaunchAgent（`~/Library/LaunchAgents/local.gamonges-prompt.disk-cleanup.plist`）を置いて launchd に登録する。中身は `shared/scripts/disk-cleanup.sh`（`~/.claude/scripts/` のコピー）で、**1:00〜7:59 の間に 1 日 1 回**動く。

| 区分 | 対象 |
|---|---|
| 自動で消す | `uv cache prune`・`pnpm store prune`・`brew cleanup -s`（ダウンロードのキャッシュと旧バージョンの keg。旧版には戻せない）・Docker のレジストリ由来の未使用イメージとビルドキャッシュ（作成から 7 日以上）・アプリ自動更新の残骸（`~/Library/Caches/*/org.sparkle-project.Sparkle`・`~/Library/Caches/*-updater`。名前の一致だけで決まる） |
| 通知だけ | 空き 50GB 未満・失敗やタイムアウトした段・マージ済み PR の worktree の本数と repo ごとの内訳（消すのは `/worktree-cleanup`）・gh で確かめられなかった repo の数・何日も走っていないこと |
| 触らない | Docker のボリューム・レジストリに無いイメージ（ローカルでビルドしたもの・commit したもの）・`uv cache clean`・worktree |

- **消すのは、取り直せるものと、戻す必要がまず無いもの（brew の旧バージョン）だけ**。取り返せないものを自動で消すと、毎晩同じ事故を起こしうる
- **Docker のイメージ**: 消すのは、レジストリ由来（RepoDigests あり）で、どのコンテナ（停止中を含む）からも参照されず、作成から 7 日以上のイメージ（タグの有無は問わない）。ローカルでビルドしたもの・commit したもの（digest 無し）は、タグが無くても消さないので、ローカルビルドの旧版は残り続ける（ビルドの層の多くは、ビルドキャッシュの `builder prune` の側で片付く）。作成時刻は upstream のビルド時刻なので、pull したばかりでも消えうる（pull し直せば戻る）。Docker が起動していなければ飛ばす（失敗には数えない）
- **アプリ更新の残骸**: 配下も含めて 24 時間以内に更新されたものは残す（インストールの途中で消すと更新が壊れうる）
- **時間帯はスクリプトが判定する**: launchd はスリープで逃した起動を起床時に 1 回だけ発火するので、起動時刻ではなく「今が 1〜7 時台か」で決める。時間帯外の起動では prune しない。ただし最後に走った日（一度も走っていなければ最初に起動した日）から 3 日以上たっていれば、「N 日走っていません」を 1 日 1 回通知する（毎晩 Mac を閉じて寝かせる使い方だと、時間帯内の起動が来ないため）
- **タイムアウト**: 各段は 30 分（`DISK_CLEANUP_STEP_TIMEOUT`）、`docker info` は 30 秒、gh は 1 回 60 秒で打ち切る。gh が失敗した repo は、残りの worktree を問い合わせない
- **マージ済み worktree の数え方**: `DISK_CLEANUP_WORKTREE_ROOT`（既定は `~/orca/workspaces`）の `<repo>/<worktree>` だけを、worktree の中で `gh pr list --head <ブランチ> --state merged` で確かめる。ブランチ名で突き合わせる点・author で絞らない点は `/worktree-cleanup` と同じ。ただし `/worktree-cleanup` は最新 50 件のマージ済み PR しか見ないので、それより古い PR の worktree は、通知に出ても skill の候補に出ないことがある。skill は repo ごとに流す
- **ログ**: `~/Library/Logs/disk-cleanup.log` に、前後の空き容量・各段の結果（`done <段> (exit N)`・`timeout <段>`・`skip <段>`）・消したもの（`removed …`・Docker の件数）・通知の結果（`notify sent` / `notify failed`）を書く。1MB を超えたら `disk-cleanup.log.1` へ 1 世代だけずらす。`~/Library/Logs/disk-cleanup.launchd.log` には、スクリプトが自分で書けなかった出力（起動の失敗など）と、タイムアウトで止めたジョブについて bash が出す `Terminated` の行だけが残る
- **手動で流す**: `DISK_CLEANUP_FORCE=1 ~/.claude/scripts/disk-cleanup.sh`（時間帯と「今日は実行済み」を無視する。止めるファイルは無視しない）。入れた直後に 1 回流し、通知が出ることを確かめる（通知は「スクリプトエディタ」の名義で出るので、その通知がオフだと出ない。結果はログの `notify` の行で分かる）
- **止める・再開する**: `mkdir -p ~/.local/state/disk-cleanup && touch ~/.local/state/disk-cleanup/disabled` で止まる（install し直しても止まったまま）。ファイルを消せば再開する。登録ごと外すなら `./setup.sh uninstall`
- **launchctl への登録は HOME が本物のホーム（`dscl` で引く）のときだけ**。setup のテストは HOME を差し替えて install を流すので、登録まですると偽の HOME を指すジョブが残る。plist が変わらず登録済みなら登録し直さない（走っているジョブを打ち切らないため）

### 重い処理の見張り（macOS）

`shared/scripts/heavy-watch.py` を launchd で常駐させ、2 秒ごとに自分のプロセスを**見て、記録して、知らせる**。プロセスを止めたり、信号を送ったりはしない。Mac が固まりかけたときに原因を後から言うためと、「重い処理の重なりを自動で止める仕組みが要るか」を数で決めるために置く。

| 残すもの | いつ |
|---|---|
| 重い処理（型検査・型情報を使う lint・vitest・build）の重なり | 2 本以上が同時に動いている間。種類・メモリ・起動元・ロックの印・外側の時間の上限（PR のローカル検査・`timeout`） |
| 1 つで 4GB を超えたプロセス | 超えた瞬間と終わり |
| Mac のメモリが危なくなった瞬間 | 使える割合が 20% 以下か、OS の段階が 4 の状態が 2 巡続いたとき。上位のプロセスと、その瞬間の重い処理の本数。**通知も出す**（10 分に 1 回まで） |

```bash
~/.claude/scripts/heavy-watch.py status             # 動いているか・最後の巡から何秒か
~/.claude/scripts/heavy-watch.py summary --days 7   # 集計
~/.claude/scripts/heavy-watch.py off                # 休ませる（install し直しても休んだまま）。戻すのは on
```

- **`summary` の読み方**: 見るのは「メモリが危なくなった」回数のうち、重い処理が 2 本以上だった回数。1 回でもあれば、重なりを止める仕組みに意味がありうる。0 なら、重なりが原因だった例は見つかっていない。止めて待たせると時間切れになりえたかは「実際の秒＋重なった秒が上限に届く」件数で見る
- **記録**: `~/Library/Logs/heavy-watch.log`（1 行 1 件の JSON・自分だけが読める・5MB で `.1` へ 1 世代）。引数と環境変数の値は書かない。書くのは道具・実行ファイル・スクリプトの名前、作業場所、セッションの ID だけ
- **既知の制限**: 2 秒より短い重なりは見えないことがある。30 秒の間 CPU をほとんど使わない処理（監視に残った vitest・ロックの順番待ち）は「休み」として重なりに数えず、そのメモリは重なりの合計に入らない。「ロックの印」は、ロックの中から起動されたという印で、枠を持っている証明ではない。ローカル検査の設定が複数あって上限が違うと、外側の上限は不明になる。常駐は launchd の下でシェルの環境を継がないので、設定は既定の `~/.config/gamonges-prompt/pr-local-checks` から読む（hook が `PR_LOCAL_CHECKS_CONFIG_DIR` や `XDG_CONFIG_HOME` で別の置き場所を使うと、記録する上限は既定の置き場所の設定の値になる）。20%・4GB は仮の線で、記録を見て直す
- **通知を目で確かめる**: 通知は「スクリプトエディタ」の名義で出る。`osascript -e 'display notification "test"'` で画面に出なければ、システム設定の通知を許可する
- **更新**: `./setup.sh install` でスクリプトの中身が変わると、見張りが自分で気づいて新しい版で起き直す。launchd が出す起動の失敗は `~/Library/Logs/heavy-watch.launchd.log`

### PR 作成後のローカル検査（型検査・起動スモーク）

draft の PR では CI が skip されるので、段に固有の型エラー・DI のエラーが Ready の後に初めて見つかる。`hook-pr-local-checks.sh`（PostToolUse・matcher `Bash`・`asyncRewake: true`・`timeout: 1800`）が、PR を作った直後にその worktree で型検査と起動スモークを 1 組流し、結果を PR を作ったセッションに返す。設定に `READY_ON_PASS=1` を書いた repo では、PR を draft で作り、その HEAD で両方が passed になった後に hook が `gh pr ready` を打つ（Ready を「その HEAD で hook が passed」の後だけにする。条件は下の「Ready」）。`gh pr ready` を打つ前には、同じ hook の `--gate`（PreToolUse・matcher `Bash`・`timeout: 60`）が PR の今の head で両方が通った記録を照合し、無ければ止める（下の「Ready の前の検査」）。

- **動くとき**: heredoc の本文を除いたコマンドのどれかのセグメント（`$(...)` の中を含む）が `gh pr create` / `gh stack submit`（先頭の `VAR=value` は外す）で、stdout の `https://github.com/<owner>/<repo>/pull/<n>` が gh を打った場所の worktree の origin と一致し、設定ファイルがあるときだけ。場所は cwd から前の `cd` を順に追って求め、cd 先の worktree で判定・検査する。候補が複数あれば順に照合し、origin の合う最初のものを採る。python3 が無ければ最初の行の最初のセグメントだけを見る。PR の番号と head は checkout 中のブランチの `gh pr view` から引き直す（スタックは checkout 中のレイヤーの PR だけを検査する）
- **設定ファイル**: `~/.config/gamonges-prompt/pr-local-checks/<owner>__<repo>.conf`（owner・repo は小文字。repo の外に置き、コミットしない）。`KEY=VALUE` で、source しない。無ければ何もしない

  ```
  WORKDIR=<worktree のルートからの相対パス>          # 既定 .。.. と絶対パスは拒否
  LOCK=bash scripts/<ロックのスクリプト>             # 必須。<LOCK…> /bin/bash <hook> --inner <run_dir> で起動する
                                                   # 自前のロックの無い repo は LOCK=bash /Users/<you>/.claude/scripts/heavy-lock.sh
                                                   # （絶対パス。LOCK は語に分けて直接起動するので ~・$HOME は展開されない）
                                                   # TIMEOUT はロックの待ちを含む。heavy-lock の TIMEOUT より短いと、待ちの途中でこちらが止める
  TYPECHECK=<ロックを外す環境変数>=0 pnpm run typecheck   # ロックの中で走るので、内側で同じロックを取らない形にする
  TYPECHECK_PRECHECK=test -d node_modules            # 任意。ロックを取った後、型検査の直前
  SMOKE=pnpm exec vitest run --config <SQL テストの設定> <起動スモークの spec>
  SMOKE_PRECHECK=<その worktree の SQL テストの接続先に繋がり、未適用の migration が無いことを確かめるコマンド>
  TIMEOUT=1200                                       # ロックを取りに行く直前から内側が終わるまで（上限 1500）
  FRESHNESS=<スキーマのディレクトリ> -> <生成物のディレクトリ>   # 任意・複数行。worktree のルートからの相対パス
  FRESHNESS=pnpm-lock.yaml -> node_modules/.pnpm/lock.yaml
  READY_ON_PASS=1   # 任意。作った PR・両方の検査が passed・draft・検査の前後で head と範囲が変わらないなら gh pr ready（0 か未記入で無効。他の値は config-error）
  ```

  `FRESHNESS` の組ごとに、生成物の一番古いファイルが元の一番新しいファイルより古い（または生成物が無い）と、検査を流さず `skipped-prereq` にして `skip_reason` に古い組を残す。worktree は書き換えない（生成し直さない）。ブランチを行き来して時刻だけ新しくなった元も「古い」とみなす（流して誤検出するより飛ばす側に倒す）。生成物は**生成されるファイルだけ**を指す（手で書いた git 管理のファイルが混ざるディレクトリは checkout の時刻のままなので、毎回「古い」と誤判定する）。古い生成物のまま流すと、PR と関係の無い型エラー・起動の失敗が大量に出る（実機で、差分の外の 127 件と列挙型の undefined として出た）

  ロックは「渡したコマンドを子として走らせ、子と孫が終わるまで枠を持ち、TERM を子へ転送する」ものを前提にする。時間切れのときは、内側のプロセスグループ（検査を含む）を TERM → KILL で止めてからロックを止める（逆にすると枠が先に外れて次の回と重なる）。前提の確認はテストと同じ接続先と migrate の状態を見る（固定のポートの応答だけでは、別の DB を見て通る）
- **結果の届き方**: 成功は記録だけ（セッションを起こさない。記録を書けなかった回だけは成功でも知らせる）。成功以外（`failed`・`timeout`・`skipped-prereq`・`skipped-moved`・`lock-error`・`inner-error`（内側が途中で終わった。強制終了・メモリ不足など）・`no-pr`・`pr-mismatch`（`--pre-ready --pr` の番号が checkout 中のブランチの PR と違う）・`gh-error`・`config-error`）は stderr に結果を書いて exit 2 で起こす。`READY_ON_PASS=1` の repo では、passed でも Ready にできなかった回（`ready` が off・off-stack・done・already 以外）も起こす。Orca の supervised worker（`ORCA_TERMINAL_HANDLE` が `structworker_` で始まる）には「coordinator に知らせる」行を足す（passed で Ready にできなかった回も）。オーナーのセッションには足さない
- **Ready**（`READY_ON_PASS=1` のときだけ）: 次をすべて満たすと、hook が `gh pr ready <PR>` を打つ。満たさない回は Ready にせず、理由を書いて起こす
  - この回に作った PR（stdout の URL の番号）が、検査した PR（checkout 中のブランチの PR）と同じ（`--head` に別のブランチを渡すと違いうる）。`--run` は URL が無いので checkout 中のブランチの PR を対象にする
  - 型検査と起動スモークの両方が設定にあり、両方 passed
  - 検査の前後で HEAD と検査範囲（`WORKDIR` と `FRESHNESS` の元）の `git status` が変わらず、範囲に未コミットの変更が無い（観測できなければ止める）
  - PR が OPEN で draft、引き直した PR の head が検査した HEAD と同じ
  - 直して push した後は `--run` で流し直す。passed なら同じ判定で Ready になる（`--run` の終了コードは、passed かつ `ready` が off・done・already で 0、それ以外は 1）。Codex と hook を止めているときは hook が動かないので、PR を作った後に `--run` を 1 回流す
- **Ready の前の検査**（`--gate`。設定のある repo だけ）: 打たれようとする `gh pr ready` の PR の今の head に、`verified_head` の記録（下の「記録」。outcome が passed・両方 passed・検査中に変化なし・範囲に未コミットの変更なし）があるかを照合する。検査はここでは流さない
  - **通す**: 今の head の記録がある（作成時から head が変わっていなければ、作成時の回の記録で通るので何も流さない）・PR が draft でない、または OPEN でない（closed・merged）・`--undo`・`--help`・設定の無い repo・repo が決まらない（gh も決められない）・gh が設定の無い repo の PR に解決した（記録に allow-other-repo）・`-R` だけでセレクタが無い（gh 自身が拒否する）・止めているとき（`disabled`）
  - **止める**（deny）: 記録が無い・古い head の記録だけ・条件を満たさない回だけ。理由の文に、次にすること（`'<スクリプトのパス>' --pre-ready --pr <番号> '<worktree>'` を 1 回。パスは引用して書く）を書く。worktree は origin が照合した repo と一致するものだけを名指しし、一致するものが見つからないときは「origin が <repo> で、PR のブランチを checkout した worktree で流す」と条件文で案内する。PR を確かめられない（`gh pr view` の失敗・期限切れ）ときと、全体の期限（45 秒）内に照合を終えられないときも止める（fail-closed。hook の時間切れは操作を止めないので、本体を子で走らせ親が期限で打ち切る）。Codex で `workdir` が hook の入力に届かず、PR を暗黙に決める形（PR の URL も、`-R`・同じセグメントの先頭の `GH_REPO=` と番号も無い）は、照合せずに止める（記録は deny-implicit。理由の文で URL か `-R` を付けて打ち直すよう案内する。`PR_LOCAL_CHECKS_READY_GATE=skip` でも通らない）
  - **repo の決め方**: 照合する repo は `gh pr view` の `url` の repo（gh が set-default・fork の親で決めた repo）。gh を呼ぶか（設定があるか）は、URL のセレクタ → `-R`/`--repo` → 同じセグメントの先頭の `GH_REPO=` → hook の環境の `GH_REPO` → 場所（cwd から `cd` を追う。Codex の入力に `tool_input.workdir` があればそれを起点）の origin の順で推定して決める。gh には入力にあったセレクタ・`-R`・`GH_REPO` だけを渡す（推定した repo は足さない）。読めない `cd`・`pushd` の後や、`cd` のあるコマンドの置換の中でも、`-R`・URL・`GH_REPO` で repo が決まれば照合する（場所が読めないだけでは通さない）
  - **止められた後**: push 済みであることを確かめ、`--pre-ready --pr <番号> <worktree>` を 1 回流す（Claude Code は Bash の `run_in_background` で、Codex はそのまま。同じロックで順番待ちする）。`READY_ON_PASS=1` の repo では passed なら hook が Ready にする（打ち直さない）。0 の repo では、終了コード 0 なら `gh pr ready` を打ち直す。`--pre-ready` の終了コードは、outcome が passed・`verified_head` が付いた・Ready の判定が off・done・already・記録を書けた、のすべてで 0、それ以外は 1
  - **`--pre-ready`** は `--run` と同じ検査だが、`TIMEOUT` を 420 秒に切り詰める（時間切れの後の止め方の上限 165 秒と足して 585 秒。Bash の 10 分に収める）。`--pr <番号>` が checkout 中のブランチの PR と違えば流さずに `pr-mismatch`。記録の `trigger` は pre-ready
  - **抜け道**: オーナーに確かめたうえで `PR_LOCAL_CHECKS_READY_GATE=skip gh pr ready …`（同じセグメントの先頭の代入。記録に allow-skip が残る）
  - **依存の欠落**: jq が無いときは `gh pr ready` を含むコマンドだけを exit 2 で止める。python3 が無いときは最初の行の最初のセグメントだけを読み、そこに無い `gh pr ready` を含むコマンドは止める（単独の呼び出しで打ち直せば読める）
  - **照合の記録**: `~/.claude/logs/pr-ready-gate.jsonl` に、設定のある repo の候補ごとに 1 行 `{"schema":1,"at":…,"repo":"<owner>/<repo>","pr":12,"head":"<sha>","decision":"allow-verified","run_id":"<合った回>","detail":null}`。`decision` は allow-verified / allow-not-draft / allow-skip / allow-other-repo / deny-unverified / deny-error / deny-implicit（deny-implicit は repo が分からないので `repo` が null で、設定の有無によらず 1 行）
  - **残る穴**: 照合した head で保証するだけで、照合と Ready の間に別のセッションが push した head は防げない。GitHub の画面の Ready・`gh api` での Ready・拾わない形（`gh` が先頭の語でない形: `env`・`timeout`・`nohup` などのラッパーの後・`bash -c` の中・フルパスの `gh`）は見ない。設定に誤りがある repo では `--pre-ready` が config-error で通らないので、理由の文に誤りを添える（直すか抜け道）。`verified_head` の無い旧形式の記録しかない PR は 1 回止まる（`--pre-ready` で流し直す）。Codex で URL・`-R` を付けた形は、URL・`-R` の repo で照合する（workdir の worktree の状態は見ない）。推定した repo に設定が無いのに gh が設定のある別の repo に解決する形（origin が fork で `gh repo set-default` が upstream など）は gh を呼ばずに通す（この hook 全体が PR の repo = origin を前提にしており、作成時の検査・`--pre-ready` の記録も origin で行う）
- **typecheck をローカルで流さない決まり**（implement の L-2「typecheck は自動実行しない」。`shared/skills/implement/SKILL.md`）**の例外**は、この hook と `--run`・`--pre-ready` だけ（同時に 1 組・プロジェクトのロックの中）。確かめ直すときは `~/.claude/scripts/hook-pr-local-checks.sh --run [<dir>]` を `run_in_background` で 1 回だけ流す（結果は stdout。push する前に流すと `skipped-moved`）
- **記録**（外の automation が読む。キーを変えるときはここと hook の冒頭のコメントを直す）: `~/.claude/logs/pr-local-checks.jsonl` に 1 回 2 行（`event: start` / `end`）。end が無い start は途中で殺された回。end の 1 行の例:

  ```json
  {"schema":1,"event":"end","run_id":"20261201-101500-4242","trigger":"create","repo":"<owner>/<repo>","branch":"feat-x","head":"<sha>","pr":12,"session_kind":"orca-worker","started_at":"2026-12-01T01:15:00Z","lock_acquired_at":"2026-12-01T01:15:12Z","ended_at":"2026-12-01T01:18:11Z","lock_wait_s":12,"total_s":191,"timeout_s":1200,"dirty":false,"lock_rc":0,"typecheck":{"status":"failed","duration_s":48,"errors":3,"errors_in_diff":2},"smoke":{"status":"passed","duration_s":131},"outcome":"failed","phase":null,"skip_reason":null,"checked_head":"<sha>","verified_head":null,"ready":"off"}
  ```

  `trigger` は create / stack / manual / pre-ready、`status` は passed / failed / skipped-prereq / not-configured / not-run、`errors_in_diff` は型エラーが 0 件のとき・差分を取れなかったとき null、`duration_s` は検査が走らなかったとき null、`pr` は PR を引けなかったとき null、`lock_acquired_at` はロックを取れなかったとき null、`lock_wait_s` はロックを取りに行ってから取れるまでの秒数（取れなかった回は諦めるまで。時間切れは止め始めるまで。ロックまで行かなかった回は null）、`skip_reason` は飛ばした回の理由（生成物・依存が古い組、または前提の確認の失敗。流した回は null）、`phase` は timeout のときだけ lock-wait / typecheck-precheck / typecheck / smoke-precheck / smoke / unknown（段を特定できなかったとき）で、それ以外は null。`checked_head` は内側がロックの中で見た HEAD（検査が走らなかった回は null。`head` は終わった時点のローカルの HEAD）。`verified_head` は Ready の条件（outcome が passed・両方 passed・検査中に変化なし・範囲に未コミットの変更なし）を満たした回だけ `checked_head` と同じ値で、それ以外は null（`--gate` が照合する）。`ready` は次の表の値。

  | `ready` | 意味 | 起こすか |
  |---|---|---|
  | `off` | 設定で無効、または outcome が passed でない | outcome に従う |
  | `off-stack` | trigger が stack（本文の上書きが submit の後に来るので、hook は Ready にしない） | outcome に従う |
  | `done` | `gh pr ready` が成功し、直後の引き直しでも head が検査した HEAD のまま（引き直しが失敗したときも done で、結果の文に 1 行） | 起こさない |
  | `already` | PR が既に Ready | 起こさない |
  | `done-head-changed` | Ready にしたが、直後の引き直しで head が動いていた（未検査の head が Ready。CI の結果を見る） | 起こす |
  | `skipped-unbound` | 検査した PR が、作った PR（stdout の URL）の中に無い | 起こす |
  | `skipped-incomplete` | 型検査か起動スモークの片方が設定に無い | 起こす |
  | `skipped-dirty` | 検査範囲に未コミットの変更がある、または範囲を観測できなかった | 起こす |
  | `skipped-changed` | 検査の前後で HEAD か検査範囲の状態が変わった | 起こす |
  | `skipped-head` | 検査の後に引き直した PR の head が、検査した HEAD と違う | 起こす |
  | `skipped-closed` | PR が OPEN でない | 起こす |
  | `failed` | 引き直しの `gh pr view` か `gh pr ready` が失敗・時間切れ | 起こす |

  **人の番の PR**（Kaka・coordinator が拾う条件）: `READY_ON_PASS=1` の repo で、draft のまま、かつ最新の end の行の `ready` が done・already でない（記録が無いものを含む）PR。`done-head-changed` は Ready 済みだが未検査の head なので、Ready の後の CI の結果を見る。各回の出力は `~/.claude/logs/pr-local-checks/<run_id>/`（完了した回を新しい方から 30 回分）
- **動いたかの確かめ方**: 成功は無音なので、`tail -n 2 ~/.claude/logs/pr-local-checks.jsonl` で直近の回を見る（設定のファイル名の大文字小文字・origin の不一致で発火していないときは、行が増えない）
- **止める**: `mkdir -p ~/.local/state/pr-local-checks && touch ~/.local/state/pr-local-checks/disabled`
- **ベースでは流さない**。型エラーには、PR の差分のファイルかどうかの印だけを付ける（差分の外のエラーはベースから来ていることがある）
- **拾わない形**: `bash -c`・`eval` の中、読めない `cd`（変数・置換・`-`・`~user`・サブシェル・パイプ・バックグラウンドの中の cd、`pushd`・`popd` など）の後、heredoc の本文とコメントの中、`cd` のあるコマンドの `$(...)` の中、`env`・`nohup` などのラッパーの後（`{`・`if`・`then`・`do`・`!`・`time`・`command` などの先頭語は外して読む）。create-pr・stack-pr-submit は `gh pr create` / `gh stack submit` を単独の Bash 呼び出しで流す
- **既知の誤発火**: 実行されたかは判定しないので、実行されなかった `gh pr create` の後に同じ repo の PR の URL が出ると発火する（`false && gh pr create; gh pr view` など）。URL・origin・設定の 3 判定に任せている
- **ロックの前提**: ロックは検査対象のブランチの版で走る。ロックが環境変数（CI など）でロックをやめる作りなら、その変数を持ったセッションでは同時に 1 組の保証が外れる
- **設定の値の注意**: 値の中の ` #` 以降はコメントとして落ちる（コマンドに ` #` を含めない）
- **既知の制限**: `-p`（print）のセッションでは hook が終わるまでツールの結果が返らない（実測。対話のセッションと `--input-format stream-json` の Orca の worker はすぐ返る）。Codex は async の hook を同期で走らせるので、入力に `turn_id` があれば何もしない。Orca のプロファイルの settings.json（通常のファイル）への反映は install の後
- **Ready の判断の記録**:
  - 外に出る操作は、この回に作って検査した PR 1 本への `gh pr ready` だけ（`--undo`・push・コメント・他の PR はしない）。hook の中の gh は Claude の permission を通らない
  - stack は外す（本文の上書きが submit の後に来る・検査するのは checkout 中のレイヤーだけ）。Codex は hook が動かないので、create-pr の手順で `--run` を流す
  - dirty は検査範囲だけで見る。worktree 全体で見ると、repo のルートの `.claude/` の他セッションの変更でほぼ毎回止まる（記録 18 回のうち 17 回が dirty、2026-12-02）。範囲の外の変更が型検査に効く repo（ルートの設定・`tsconfig` の継承元など）では、passed でも PR の中身と違いうる。その元は `FRESHNESS` に足して範囲に入れる
  - 残る窓: `gh pr ready` は期待する head を受け取れないので、引き直しと Ready の間の push は防げない。Ready の後の引き直しで検出して `done-head-changed` で起こすだけ（Ready は戻さない。Ready の後の push は CI が検査する）
  - `--draft` の無い `gh pr create` を hook で止めることはしない（HotFix で CI を急ぐ例外も塞ぐため）。create-pr・series-run・worker-launch.md の手順で「`READY_ON_PASS=1` の repo では `--draft` を外さない」とそろえ、再発したら足す
- **入れたら**: Codex の hooks.json の PostToolUse の自前グループに 1 本、PreToolUse の自前グループ（matcher `Bash`）の末尾に `--gate` が 1 本増える（グループの数は変わらない）。PreToolUse の `--gate` は Codex でも動かすので、install の後に `/hooks` で信頼し直す（末尾に足したので既存の hook の位置は動かない）。Codex では `/hooks` で PreToolUse の `--gate` を信頼するまで、Ready の前の照合は効かない（hook がスキップされ、何も失敗しない）。PostToolUse の方は Codex では何もしない hook なので、`/hooks` で信頼しなくてもよい（未信頼の hook はスキップされるだけで、動いても入力に `turn_id` があれば即 exit 0 する）

### 有効性の確認の登録簿（期間を置いた計測）

振り返り（`/series-retro`）で採った処置のうち、期間を置かないと効いたか分からないもの（「次の 5 本の worktree で 0 件」など）を、登録簿 1 つに載せて手放す。書式・状態・読み手の契約の正典は `shared/skills/series-retro/reference/registry.md`、書き手は `shared/scripts/kaizen-registry.py`（install 先は `~/.claude/scripts/`）だけ。

- **改善サイクルの流れ**: `/series-retro`（retro.md の `## 振り分け` に処置の案ごとの扱いを埋め、オーナーが 1 回 OK を出す）→ `/design tmp/series-retro/retro.md` → `/plan-lgtm` → `/series-run`（改善の段の型 `kaizen-pr`・`kaizen-draft`。最後の register の工程が登録簿に載せる）→ 登録簿。次の `/series-retro` は Phase 1 で見直していない行を読み、Phase 5 の `## 問題の見直し` で、効かなかった処置を新しい案として振り分けに戻す

- **置き場**: 行に製品の固有名が入るので、この repo にはコミットしない。非公開の作業 repo のメインのチェックアウトに置き、その repo にコミットする。パスは `~/.zshrc` で `export KAIZEN_REGISTRY=<絶対パス>`（コミットするブランチは `KAIZEN_REGISTRY_BRANCH`、既定 `main`）。未設定の環境では表示も登録もしない。hook には Claude Code・Codex を起動したプロセスの環境が渡るので、`~/.zshrc` を読まない起動経路（GUI のランチャー・別のプロファイル）では届かず、未設定と同じく黙る。届いているかはセッションの中で `echo $KAIZEN_REGISTRY` で確かめる
- **セッション開始の表示**: `hook-kaizen-due.sh`（SessionStart）が、確認日に届いた行・期日を過ぎた行の件数と先頭 3 件を知らせる。登録簿は書き換えない。壊れた登録簿は「読めない」の 1 行を出す
- **入れたら**: Codex の hooks.json の SessionStart の自前グループに 1 本増える（グループの数は変わらないので、Orca・Muxy の位置は動かない）。Codex の `/hooks` で新しい 1 本を信頼する

### 圧縮の前後の hook（Claude Code だけ）

自動圧縮で、オーナーの決定・禁止・未決・今どこか・次の一手が要約から抜けないようにする。書式の正典は `shared/skills/brief/reference/state-file.md`。

- **圧縮の前**: `hook-precompact-keep.sh`（PreCompact。手動の `/compact` と自動の圧縮の両方で発火する。自動の圧縮での効き方は実機で未確認）が、要約の先頭に `## 圧縮で残す項目` の節を置いて 5 項目を書くよう指示する。stdout が要約の指示になる
- **圧縮の後**: `hook-compact-state.sh`（SessionStart の自前グループ 0 の末尾。source が compact のときだけ動く）が、worktree の `tmp/state.md`（`git rev-parse --show-toplevel` の下）のパス・更新時刻・照合の案内・本文（先頭 6,000 字）を入れ直す。24 時間より古いときと、frontmatter の `branch:` が今のブランチと違う・無いとき（detached HEAD を含む）は注意の行を足す
- **書く人**: 作業者。Kaka が立てる worker には `shared/worker-rules/common.md` の 1 行で届く（install で `~/.claude/worker-rules/` へ）。hook は読むだけ。規則の届かないセッションでも hook は動き、状態ファイルが無ければ「無い」の 1 行だけが入る
- **止めない**: どちらも内部で何が失敗しても exit 0。exit 2・`decision:block` を出さない（自動の圧縮を止めると窓が溢れたまま作業が止まる）。失敗は `~/.claude/logs/hook-trace.log` に 1 行
- **読み取りの境界**: hook の読み取りは Claude のファイルの検査を通らないので、symlink・repo の `tmp/` の外・git に追跡されたファイルは読まない。`tmp` を dir fd で開いて `state.md` を 1 つの fd で読み、検査した実体と読む実体をそろえる（間の差し替えで外のファイルを読まない）。追跡の確認は大小を区別しない照合（`:(icase,literal)`）で、一致したパスが同じ実体なら読まない。git の失敗（rc≠0）では読まない。読むのは先頭 64KiB まで
- **Codex には写さない**: Codex の PreCompact は plain stdout を捨てる。`setup.sh` と `verify-skills.sh` の check 12 が同じ `claudeonly` の判定で 2 本を除き、hooks.json に入っていれば check 12 が warn する（`./setup.sh install` し直すと消える）。Codex の worker は再開・圧縮の後に状態ファイルを自分で Read する
- **反映の確かめ方**: マージと `./setup.sh install` の後、Orca のプロファイル（`~/Library/Application Support/orca/claude-profiles/<id>/home/settings.json`）の `hooks.PreCompact` と SessionStart のグループ 0 が repo の版と同じかを JSON で比べる。Orca が `~/.claude/settings.json` から同期する時機は確かめていない。違えば worker を開き直してから比べ直す

### worker の起動の検査（手書きの指示書・段 P を飛ばした PR の後）

Kaka の worker の手順（`worker-spec.py` の context・spec・gate・verify-spec・verify-cleanup。手順書は `shared/skills/brief/reference/worker-launch.md`）を、注意書きでなく仕組みで守らせる。`hook-require-worker-spec.sh`（PreToolUse・matcher `Bash`）が `orchestration worker-start` の `--spec-file` を `worker-spec.py launch-check` に通し、通らなければ deny して、回すべき手順を理由に出す。

- **止めるもの**: 印の行（`<!-- worker-spec: … -->`）も段 P の依頼文の形（雛形の 1 文目）も無い指示書（手書き）／印の worktree と違う起動先（`--worktree` が `path:<印の worktree>` でない）／段 P の PASS が今の HEAD に届いていない PR の後の指示書（`evidence-report.py check --verify-pr`）／作った後に報告ファイルが差し替わった PR の後の指示書（印の `since`・`since_hash` を、段 P と同じ 1 回の `check` で照合する）／印の agent（`agent=codex`。無ければ claude）と違う `--agent` での起動（Codex の指示書にだけ `.claude/rules` の一覧が載るので、取り違えると規約が届かないか余計に載る。照らすのは起動コマンドの `--agent` だけで、`--terminal` の端末の agent は見ない）。PR の後の指示書は `worker-spec.py spec` も同じ前提で作らない
- **通すもの**: CLI が書いた指示書・段 P の依頼文（印が無くても形で見分ける。起動先は照合しない）・インラインの `--spec`（series-run・短い依頼）・`--task`・`--retry-of`
- **段 P の前提（`--verify-pr`）**: 最後の verify が PASS（`--verify` も同じ。PASS の節の各コマンドの終了コードを、範囲の implement・fix-lgtm-implement の最後の記録（無ければ 0）と照らし直し、違えば段 P のやり直しで止める）、確かめた範囲が崩れていない、範囲と verify の間に節が無い、verify の後の最初の節が無ければ HEAD が同じ・review ならその節の HEAD（review skill が `append --head` で記録したレビューの版）が verify の HEAD と同じで、verify の HEAD が今の HEAD の祖先・それ以外なら止める。review の HEAD を見るのは、段 P の後・初回 review の前に積んだコミットを、祖先の判定だけでは PR の後の直しと区別できないため。HEAD の無い（記録する前の）review の節も止め、段 P を今の HEAD でやり直させる（review を回し直しても段 P の直後の節は変わらない）。PR の後の巡は必ず review から始まるので、段 P の直後の節で「PR の後の巡」と「段 P の後の PR の前の直し」を分ける。`--verify` をそのまま使うと 2 巡目の PR の後を止める（段 P の後の節を欠けにするため）
- **語の分割は shlex**。引用の中の語は 1 語になるので、インラインの依頼の本文や検索の引数の中の `--spec-file` は当たらない。コマンド置換の中は引用の中でも読み直す。シェルに渡す本文（`bash -c`・`sh -lc`・`eval`・`ssh` の引用）は、コマンドの位置や `-c` の形を追わず、`orchestration` と `worker-start` を両方含む語を読み直す（形を追うと経路ごとに穴が増えるので、到達しうる場所の和集合で判定する）。コマンド名（`orca`・変数・絶対パス）と場所（cd の後か）は見ない
- **行継続とリダイレクト**: 行継続（`\` + 改行）は shlex の前に取り除く（語の内部の `worker-\⏎start` も 1 語に戻す。足切りも行継続を含むコマンドを python へ渡す）。リダイレクト（`>`・`2>&1` など）は引数の走査を止めず、その記号の語だけを読み捨てる（shlex は引用を外すので、引用した `'>'` も記号に見える。続く語を飛ばすと `--spec-file` を落とす）
- **`--spec-file` は絶対パスだけ**（`~`・`$HOME` は展開する）。相対パスは cd の後に別の場所で解決されうるので止める。`-`（標準入力）は中身を読めないので止める。`$` を含む値は、その名前のファイルが在れば検査し、無ければ止める（CLI の出力名は `$` を含みえて単引用される）
- **fail-closed**: `worker-spec.py` が無い・python3 が落ちた・閉じない引用・検査が hook 全体の期限（既定 20 秒。`WORKER_SPEC_HOOK_TIMEOUT`）を超えたときは deny。python3 の stderr（警告）は判定に混ぜず、落ちたときの理由にだけ添える。足切りで `worker-start` と `--spec-file` を含むコマンドだけが来るので、開くと検査が黙って消える方が高くつく
- **create-pr は変えない**: オーナーが直接動かす `/create-pr` は段 P を通さない。Kaka の流れを見分ける印が repo の中に無いので、段 P の強制は PR の後の指示書の作成と起動で行う
- **既知の抜け道**: インラインの `--spec "$(cat 指示書)"`・Bash 以外からの起動・他の言語（python の subprocess 等）からの起動・コマンドの語を変数や置換で組む形（`orchestration` と `worker-start` が 1 語にそろわない）・`--retry-of`（元の指示書を引き継ぎ、検査しない）・印の行の写し（PR の前の指示書は印の形だけを見る。消えた worktree の指示書もあるため中身を実物と突き合わせない）・段 P の依頼文の先頭 1 文の写し（依頼文は印を持たず、形で見分ける）・初回 review の後の無関係なコミット（2 巡目以降の review の節は照合しない。PR の後の変更は段 P の対象外で、gate の `--remote` と PR のレビューが見る）
- **既知の誤検出**: ヒアドキュメントの本文に例として書いた `orca orchestration worker-start --spec-file <相対パス>` も止まる（本文がシェルに渡るかを区別しない）。文書はファイルの編集ツールで書く。インラインの依頼の本文（`--spec '…'`）に、手書きの `--spec-file` を持つ `orca orchestration worker-start` のコマンドを丸ごと書いたときも、読み直して止まる
- **入れたら**: Codex の hooks.json の PreToolUse の自前グループに 1 本増える。Codex の `/hooks` で新しい 1 本を信頼する。Orca のプロファイルの settings.json（`~/Library/Application Support/orca/claude-profiles/*/home/settings.json`）は `hooks` のキーを `~/.claude/settings.json` から同期するので、Kaka のセッションを開き直して入ったことを確かめる

### prisma migrate deploy の接続先（ローカルの枠だけ）

AI が流す `prisma migrate deploy` を、その worktree のローカルの枠の PostgreSQL に限る（オーナーの決定、2026-12-28）。backend の `prisma.config.ts` は、環境変数 `DB_HOST` が無ければ `v2/.env` の値で接続するので、`.env` が別のホストや踏み台のトンネルを指していると外の DB に届く。`hook-require-local-prisma-deploy.sh`（PreToolUse・matcher `Bash`）が、接続先を確かめられない実行を deny し、通る書き方を理由に出す。

通る書き方（枠のポートは `make slot-show`。例は枠 4）:

```bash
DB_HOST=localhost DB_PORT=5815 pnpm exec prisma migrate deploy
DB_HOST=localhost DB_PORT=5815 make db-migrate
```

- **通す条件（全部）**: 同じコマンドの先頭（か、オプションの無い `env`・`make` の引数）に `DB_HOST`（`localhost` か `127.0.0.1`）と `DB_PORT`（枠のポート）の代入が文字どおりある／枠が 1 つに決まる／そのポートで待ち受けているのが Docker だけ（待ち受けなしは通す。接続できずに失敗するだけ）／間に接続先を変えうる包み（`docker`・`ssh`・`sudo`・`dotenv`・オプション付きの `env`・知らないコマンド）や `--config` が無い
- **枠の見分け方**: 実行する場所から上へ `project/dresscode-local-compose/` を探し、`.env` の `DC_LOCAL_POSTGRES_PORT`（`make slot-assign` が書く）を読む。`.env` が無ければ `local-slot.mjs` の既定（枠 0）。見るのは、そのコマンドより前の `cd` だけ。先頭の `cd` は場所を置き換え、続く `cd` は候補に足すので、違う枠が 2 つ見つかれば止める。ループや関数があるコマンドでは、後ろの `cd` も候補に足す。ほかの worktree の枠のポートは通さない
- **待ち受けを見る理由**: 踏み台のトンネルは任意のローカルポートで開けるので、ポート番号の一致だけでは外の DB でないと言えない（`lsof`。実測 0.05 秒）
- **`.env` の中身で通さない理由**: シェルの環境変数や config の差し替えで、実際の接続先とずれる。書き方を 1 つに揃える方が確かめやすい
- **対象**: `prisma` の直接の起動（`npx`・`pnpm exec` など）・`package.json` のスクリプト（本文に実引数をつないで読む）・`make` のターゲット（前提と変数も辿り、ターゲット無しなら既定のターゲットを読む。今は `db-migrate`・`init-db-skip-generate`・`docker-run-dresscode-migration`・`docker-run-dresscode-migration-only`。後の 2 つはコンテナに前置きが渡らないので常に止まる）。`bash -c`・`eval`・コマンド置換・シェルに渡すヒアドキュメントの中も読む
- **見ないもの**: `prisma generate`・`migrate status`・`migrate dev`・`migrate reset`・`db push`。消す操作の確認は prisma 側の仕組み（`PRISMA_USER_CONSENT_FOR_DANGEROUS_AI_ACTION`）のままで、この hook は変えない。`npx` を止めるかも、backend の `.claude/settings.json` の deny が決める
- **fail-closed**: 引用を解析できないときは語に割り直して探す。`python3` が落ちたら、`prisma`・`migrate`・`make`・パッケージマネージャーの語があるコマンドを止める。`lsof` が動かないときも止める
- **抜け道の環境変数は置かない**: 枠の外へ流す必要があれば、オーナーが自分の端末で流す
- **既知の限界（止まらない）**: スクリプトファイルの中身・変数で組んだコマンド名・引用で語を割った形・python などからの起動・名指ししていないコマンドへ引用で渡した形（`tmux`・`concurrently`・`flock`・`git rebase -x` などは読む。全コマンドに広げると、`orca` の連絡文や `evidence-report.py --cmd` の記録まで止まる）・`awk` の `system()`・場所の分からない `cd "$X" && pnpm run <名前>`（`prisma:migrate` で始まる名前と `make` の 4 つのターゲットは止める）・ブレース展開や `$'…'` で作った語・workspace の選択先（`--filter`・`workspace <名前>`）の `package.json` の中身（今いる場所のものを読む）・`make -n` でも動く `+` 付きのレシピ・枠のポートを別の Compose の PostgreSQL が使っている場合（届く先はこの端末の Docker に留まる）・makefile の `include` で読むファイルの中の `DB_HOST`・`mise` の `[env]` による `DB_HOST` の上書き・Bash 以外からの起動。先頭の `(cd B); …` は、括弧の外も B にいるとみなす
- **既知の誤検出**: 前に `export DB_HOST=…` を置いた形・値が変数の形（`DB_PORT=$P`）・外側の `bash -c` に付けた前置きは、枠を指していても止まる。`python3 x.py prisma migrate deploy` のような引数も止まる
- **Codex**: 判定は同じ。Bash ツールの `workdir` が hook に届くかは確かめていない。届かなければ、セッションの cwd で枠と `package.json`・makefile の両方を決める。その場合、別の worktree を `workdir` にして流すと、違う枠を通したり、スクリプトの中の deploy を見落としたりしうる
- **入れたら**: 動いている worker にも効くので、`./setup.sh install` の前に Kaka に知らせる。Codex の hooks.json の PreToolUse の自前グループに 1 本増えるので、`/hooks` で信頼する。Orca のプロファイルの settings.json に入ったことは、Kaka のセッションを開き直して確かめる

### AWS 操作の制限の hook（Claude Code）

チームの AWS 操作の制限（AI による AWS CLI・AWS の認証ディレクトリの操作・本番昇格を、実行の前に止める）を、PreToolUse の末尾の 1 件で Claude Code に効かせる。判定の本体 `~/.local/share/dresscode/aws-guard/guard.py` はチームの導入スクリプトが置く物で、この repo は持たない。導入スクリプトはリンクの設定には書かないので、`claude/settings.json` に手で登録した。

判断記録:

- **登録の形を変えない**: 導入スクリプトの点検は、登録を辞書の完全一致で数える。`matcher`・`timeout` を足したり python のパスを変えたりすると「登録内容が異なる」になる。全ツールで動くが、判定は 1 回 30 ミリ秒ほど（実測）
- **python は mise の 3.13.1 の絶対パス**: 導入スクリプトは、自分を動かした python を command に書く。その版を消すと command が起動できず、hook は止まらずに**開く**。版を変えるときは登録も同じ python に変え、その python で点検を流す
- **本体（`guard.py`）が無いと、全ツールが止まる**: python が exit 2 で終わり、PreToolUse の exit 2 はブロックになる。`matcher` が無いので Read・Edit も止まり、Claude Code の中からは直せない。本体を消す・移すときは、先にこの登録を外す。止まったら、AI から独立した端末で、登録と同じ python の絶対パスで導入スクリプトを `--tool codex` で流し、変更予定が本体だけなのを見てから `--apply` を足して戻す（`--tool claude` は、リンクの設定を見て本体を置く前に中断する）。戻せなければ、メインチェックアウトの `claude/settings.json` からこの 1 件を外し、セッションと worker を開き直す
- **Codex には写さない**: Codex・Cursor には導入スクリプトが直接入れる。`setup.sh` が Codex へ写すのは command が `/.claude/scripts/` を含む hook だけなので、二重にならない
- **Orca の bot・worker にも効く**（オーナーの決定、2026-12-23）: Orca が `~/.claude/settings.json` の `hooks` を各プロファイルの settings.json へ写す。同期の時機は確かめていない。登録が写ったかは worker を開き直してプロファイルの settings.json で、読み込まれたかは worker の `/hooks` で確かめる
- **既知の誤検出と避け方**: 判定は文字列なので、AWS を操作しないコマンドも止まることがある。ヒアドキュメントで書く文書や報告の本文に AWS のコマンド・認証ディレクトリ・CI の再実行の例を含めるときは、ファイルの編集ツールで書く。CI の再実行は `gh run rerun <ID> -R owner/repo` を単独のコマンドで打つ（複合コマンドや変数の repo は、別の repo でも止まる）

### 重い処理のロック（マシン全体で 1 本）

型検査・vitest・build・cdk の synth などメモリを大量に使う処理が、worktree・セッションをまたいで同時に走ると PC が落ちる。`heavy-lock.sh` がマシン全体で枠（既定 1 本）を取って子として流し、`hook-require-heavy-lock.sh`（PreToolUse・matcher `Bash`）が、設定に書いた重いコマンドをロックの外で流そうとした Bash を deny して、ロックで包んだコマンドを案内する。

- **案内の形**: `bash ~/.claude/scripts/heavy-lock.sh pnpm typecheck`。コマンドの前に環境変数の代入・`timeout` などがあるときは、それを元の書き方のまま残し、コマンド本体の直前に前置きを入れる（`NODE_OPTIONS=… timeout 590 bash ~/.claude/scripts/heavy-lock.sh pnpm typecheck`）。複合コマンドでは重いセグメントごとに前置きを付け、他のセグメントはそのまま書く。シェルの `-c`・`eval`・`git`・`curl` を包む形は deny する（シェルの中では 1 つの枠で 2 本並走でき、`git`・`curl` は他の hook が中身を読めなくなる）。自動では包まない（Codex は `updatedInput` に未対応）
- **ロックの設定**: `~/.config/gamonges-prompt/heavy-lock/lock.conf`（repo の外。`KEY=VALUE` で、source しない）

  ```
  # ロックの置き場所（既定 ~/.cache/gamonges-prompt/heavy-locks）
  LOCK_DIR=/Users/<you>/.cache/<repo 側のロックの置き場所>
  # 同時に走らせる本数
  SLOTS=1
  # 待つ秒数の上限（0 は無制限）。超えたら exit 75
  TIMEOUT=1500
  # 子に渡す環境変数（複数行可）
  CHILD_ENV=<repo 側のロックを外す環境変数>=0
  ```

  空白の後の `#` 以降はコメントとして落とし、`=` の無い行は無視する。値の引用符は外さない（`LOCK_DIR="/x"` は引用符ごと値になる）。置き場所を作れない・slot ファイルを開けないときは、待たずに exit 78 で止まる

  枠は `<LOCK_DIR>/slot-<i>.lock` を flock（macOS は `lockf`）で取る。同じ取り方の repo 側のロックと置き場所を揃えると、同じ枠を取り合う。そのときは子の中で repo 側のロックを取り直すと枠 1 では自分で詰まるので、`CHILD_ENV` で外す（置き場所を揃えないときは書かない。外すと repo 側の絞りが外れる）
- **何が重いか**: `~/.config/gamonges-prompt/heavy-lock/<owner>__<repo>.conf`（origin の owner・repo を小文字に）に `HEAVY=<語の並び>`（各語は glob）。例:

  ```
  # acme__web.conf（フロントエンド）
  HEAVY=pnpm typecheck*
  HEAVY=pnpm build*
  HEAVY=pnpm test*
  HEAVY=vitest

  # acme__infra.conf（cdk。synth を伴う diff・deploy も入れる）
  HEAVY=pnpm build
  HEAVY=tsc
  HEAVY=vitest
  HEAVY=cdk synth
  HEAVY=cdk diff
  HEAVY=cdk deploy
  HEAVY=pnpm synth:*
  HEAVY=pnpm diff:*
  HEAVY=pnpm deploy:*

  # acme__api.conf（API。対象を絞っても重いものも書く）
  HEAVY=pnpm build*
  HEAVY=pnpm sql-test*                                # 対象を絞っても DB の準備と接続を伴う
  HEAVY=vitest run --config *vitest.config.sql*
  HEAVY=vitest run --config=*vitest.config.sql*
  HEAVY=vitest --config *vitest.config.sql*
  HEAVY=vitest --config=*vitest.config.sql*
  HEAVY=vitest run -c *vitest.config.sql*
  HEAVY=vitest -c *vitest.config.sql*
  HEAVY=oxlint                                        # 直接の oxlint。型付きかは代入で決まり、hook は代入を外して照らす
  HEAVY=pnpm lint                                     # repo の lint は CI=true だと repo 側のロックを外して型付きで走る
  HEAVY=pnpm lint:check*
  HEAVY=pnpm lint:fix*
  ```

  `pnpm run X` は `pnpm X`、`pnpm exec X`・`npx X`・`node_modules/.bin/X`・`node <オプション> <パス>/X` は `X` として照らす。`pnpm X` は `X` としても照らす（`pnpm oxlint` は `oxlint` の規則に当たる）。規則は、こうして読み替えた後のコマンドの先頭から、語を決まった順で 1 語ずつ照らし、規則より後ろの語（対象のファイルなど）は見ない。オプションの書き方・位置が違えば別の行が要る（`--config x`・`--config=x`・`-c x`、`run` の有無）。この例の規則は、オプションを対象の後ろに置く形（`vitest run <対象> --config x`）と `vitest --run` の形を拾わない（対象の数・オプションの位置が変わる形は 1 行では網羅できない）。先頭の環境変数の代入は外して照らすので、代入の有無では分けられない。複合文（`for`・`if`・`{ }`・`!`）の中、コマンド置換の中、引用しないヒアドキュメントの本文のコマンド置換も読む。repo 側のロックを必ず通るコマンド（repo 側のスクリプトがロックを取る型検査など）と、対象を絞った軽いテストは書かない。ただし、対象を絞っても重いもの（DB の準備と接続を伴うテスト・型情報を読む lint）は書く。repo 側のロックを通るコマンドでも、ロックが外れる条件（`CI=true` などの環境変数）があるなら書く（包んだ子が repo 側のロックを二重には取らないのは、repo 側のロックを外す変数が子に届くとき。`lock.conf` の `CHILD_ENV` にその変数を書けば、包んだ子へ渡る。置き場所を repo 側と揃えて `CHILD_ENV` に書かないと、取れる枠が埋まっている間は、包んだ子が同じ枠を待つ）
- **どの repo の規則で判定するか**: コマンドの中で到達しうる場所の和集合（入力の cwd・Codex の `workdir` と、`cd`・`pushd`・`pnpm -C <dir>` の決まる行き先）で判定し、どれかの場所の repo の規則に一致すれば止める。経路ごとに場所を追わないので、別の repo へ `cd` した先では重くないコマンドも、元の repo の規則で止まりうる（取りこぼしより誤検出を選ぶ。止まっても案内どおりに包めば流せる）
- **待ちの見方**: `bash ~/.claude/scripts/heavy-lock.sh --status`（枠ごとの持ち主と待っている者。repo 側のロックが持っている枠は「heavy-lock 以外」と出る）。待っている間は 30 秒ごとに stderr に持ち主を出す。deny の理由にも今の枠を載せる。Claude Code の前景の Bash は時間切れで殺されずバックグラウンドへ移る
- **時間切れ（exit 75）のとき**: 持ち主の処理が終わるのを待って再実行するか、ユーザーに状況を報告する。ロックを通さずに流さない
- **入れ子**: ロックは子に `HEAVY_LOCK_HELD=1` を渡し、子の中の `heavy-lock.sh` は枠を取らずに走る
- **孫の待ち**: 子が終わっても、同じプロセスグループの孫が残っていれば枠を持ったまま待つ。上限（`HEAVY_LOCK_GRANDCHILD_WAIT`、既定 300 秒）を過ぎたら、残ったプロセスを stderr に出して枠を返す（デーモン・監視のように残り続ける孫が、枠を持ち続けて全セッションを時間切れにしないため）
- **止める**: そのセグメントだけ通すなら先頭（`env` の中でもよい）に `HEAVY_LOCK_SKIP=1`（ユーザーに確認して許可を得たときだけ）。全体を止めるなら設定の `<owner>__<repo>.conf` を消す
- **既知の制限**: 変数で組んだコマンド名・`xargs`・スクリプトファイルの中身・`case` の中・引用で語を割った形（`v''itest`）は見ない（抜けようとする書き方までは防がない）。shlex が解析できない引用（`$'a\'b'` など）を含むコマンドは、文字列を語に割って規則の並びを探す控えめな判定に切り替える。標準入力から読むシェル（`bash <<EOF`・`bash -s <<<`）があると、コマンドの全行をスクリプトとして読む（誤検出を許す）。行き先が決まらない `cd`（変数・glob）は場所に足さない。hook を通らない経路（ターミナルで直接流す）は絞れない。python3 が落ちたときは素通しにする（全 Bash を止めるより開く側に倒す）。`heavy-lock.sh` だけが KILL されると枠が外れ、別グループの子が残る。子は別のプロセスグループで走るので、標準入力が端末のときは子に渡さない（端末を読んで止まり、枠を持ったまま動かなくなるのを防ぐ。対話のコマンドは包まない）。owner の PID の再利用は見分けない。block-full-lint は外側の `timeout` などの前置きを読めない（`timeout 590 pnpm run lint` も PR #63 の前から抜ける）
- **入れたら**: Codex の hooks.json の PreToolUse の自前グループの末尾に 1 本増える（既存の hook の位置は変わらない）。Codex の `/hooks` で新しい 1 本を信頼する
- **判断の記録**（2026-11-30。重い処理が同時に走って PC がメモリ不足で落ちた）:
  - 自動で包まない（`updatedInput`）。Codex は `permissionDecision: allow` と `updatedInput` に未対応（0.171.0 のバイナリの文字列）で、Claude Code とで挙動が分かれる
  - 包めるものを絞る。前置き `bash <path>/heavy-lock.sh` を external-curl・tmp-commit は読めない（偽の入力で確かめた）ので、各 hook に読ませるより 1 か所で塞ぐ。block-full-test と block-full-lint は、包んだ全件のテスト・lint が禁止を抜けないように、前置き（と、その直後の代入）をラッパーとして外す
  - PreToolUse / Bash のグループの末尾に足した。Codex の信頼は位置で決まるので、末尾なら既存の hook の信頼キーは変わらない（生成した hooks.json で確かめた）
  - 子は別のプロセスグループに置く。Claude Code の TaskStop は別グループの子にも TERM を送り、前景の Bash は時間切れで殺さずバックグラウンドへ移す（実測）。hook-pr-local-checks.sh の時間切れも内側のグループを先に止める

### Redash の MCP の常駐（手動）

Redash の MCP（redash-mcp-server）を、全セッションで共有する常駐コンテナ 1 台にする。supergateway が stdio のサーバーを Streamable HTTP（stateless）にくるみ、Claude と Codex は `http://127.0.0.1:18765/mcp` につなぐ。セッションごとに `docker run -i --rm` のコンテナが立って溜まることがなくなる。`./setup.sh install` には含めず、ここの手順で立てる。

1. **前提**: 元イメージ `redash-mcp-server` を、元イメージの repo で `docker build -t redash-mcp-server .` しておく（前提: Node.js 20 以上・アプリが `/app/dist/index.js`）
2. **キーの置き場所を先に決める**: パスワード管理ツールか、repo の外のファイル（権限 600）。repo には書かない。Codex の設定（`codex mcp list` の redash の Env）にしかキーが無いなら、付け替える前に控える（付け替えると、手元に残るのはコンテナの環境変数だけになる）
3. **立てる**: キーを環境変数で渡して `start.sh` を打つ。値をシェルの履歴に残さない形の例:

   ```bash
   read -rs REDASH_API_KEY; export REDASH_API_KEY
   export REDASH_URL=<your-redash-url>
   shared/mcp/redash-gateway/start.sh
   # または repo の外のファイルから: set -a; . <path-to-env-file>; set +a; shared/mcp/redash-gateway/start.sh
   ```

   イメージ `redash-mcp-gateway:local` をビルドし、専用ネットワーク `redash-mcp` でコンテナ `redash-mcp` を `--restart=always`・`127.0.0.1:18765` で立て、`/healthz` の 200 と MCP の `initialize` の応答を確かめる。キーは `-e 名前` で渡すので `ps` には出ないが、`docker inspect redash-mcp` には出る。名前・ポートなどは環境変数で変えられる（`start.sh --help`）
4. **作り直す**: `start.sh --recreate`（supergateway の版を上げたとき・専用ネットワークへ移すとき・既存が停止中や無応答で止まったとき）。ビルドが通ってから既存を消して入れ替えるので、ビルドの失敗では今の常駐が残る。`--recreate` なしでは、同名のコンテナが走っていて応答する限り何も変えない。同時に 2 本走らせない（後から走った方が勝つ）
5. **Claude につなぐ**: Orca のプロファイルごとに `.claude.json` が別なので、プロファイルの数だけ行う（`CLAUDE_CONFIG_DIR=<プロファイルの home> claude mcp …`）
   - `claude mcp get redash` でスコープと URL を確かめる。既に http の `http://127.0.0.1:18765/mcp` なら何もしない
   - stdio の redash が user スコープにあれば `claude mcp remove redash -s user` の後に `claude mcp add --transport http redash http://127.0.0.1:18765/mcp -s user`
   - local・project スコープに同名があれば、そちらが user より優先されるので消す
6. **Codex につなぐ**: `codex mcp add redash --url http://127.0.0.1:18765/mcp`（同名の設定を置き換える。先に `remove` すると、`add` が失敗したときに旧設定を失う）。`codex mcp get redash` で URL を確かめる
7. **確かめる**: `curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:18765/healthz` が 200、Claude の `/mcp` で redash が connected
8. **テスト**: `bash shared/scripts/tests/test-redash-gateway.sh`（偽の docker・curl で `start.sh` の分岐を見る。`start.sh` を編集したら実行する）

**判断の記録**（2026-12-01）:

- **stateless**: POST ごとに子プロセスを立てて捨てるので、セッションが増えても常駐 1 台で済む
- **supergateway は 4.2.2 に固定**: 3.x の stateless は POST ごとの子（`node /app/dist/index.js`）を後始末せず、稼働 11 分で 81 個残った（実測）。4.2.2 と 4.3.1 は POST 10 回の後に 0 個。公開から日の浅い 4.3.1 は避けた
- **専用ネットワーク**: ゲートウェイに認証は無い。`-p 127.0.0.1:…` はホストの外を絞るだけで、既定の bridge に居る他のコンテナからはコンテナの 8000 に届く。専用ネットワークでそれを断つ。さらに絞るなら supergateway の API キーを足す（クライアントごとにトークンを渡す手順が増える）
- **install に組み込まない**: 元イメージが別 repo のビルド前提で、キーも要り、install のテストは偽の HOME で流れる。`--restart=always` なので一度立てれば Docker の再起動に追従する
- **GitHub の MCP は使わない**: GitHub は gh CLI で扱う

## 📚 Skills 一覧

開発ワークフロー系（旧 commands から移行）と、ユーティリティ系（既存）に分類:

> **起動方法（重要）**: `disable-model-invocation: true` を付けた skill は **`/` 呼び出しのみ**で、自然言語からは起動しない。無反応で終わるのではなく有効な別実装（plugin など）に流れることがあるため、明示的に `/名前` で呼ぶ。
> `settings.json` の `skillOverrides: "name-only"` を付けた skill は listing に name だけ載る（description が落ちるだけで、自然言語からの起動は可能）。
> 現在の状態: `grep -l '^disable-model-invocation: true' shared/skills/*/SKILL.md | xargs -n1 dirname | xargs -n1 basename` と `jq .skillOverrides claude/settings.json`

### 開発ワークフロー系
| スキル名 | 説明 |
|---------|------|
| `/brief` | 用途別テンプレート（concept / implement / refactor / bug）で質問ファイル tmp/context.md を作成（任意の前工程） |
| `/ask` | コードベースや技術的質問への調査回答。毎回 `/sharpen` の 4 問と `/reframe`（subagent の軽量版）を当て、答えを research.md の「プロならここまで」「専門用語と隣の分野」に残す |
| `/sharpen` | 依頼を大きくせず深くする。その分野のプロならどうするかの 4 問に答えてから依頼文を書き直す（会話に返すだけ。モデルからも呼べる） |
| `/reframe` | 作ろうとしているものの専門用語と、同じ形の問題を解いた隣の分野を引き、説明を書き直す。リンクは開いて確かめたものだけを残す（会話に返すだけ。モデルからも呼べる） |
| `/principles` | 判断の決まりに名前を付けた原則 8 個の索引と全文。worker の指示書・ask/grill/design から読ませ、worker は完了報告に名乗る（モデルからは自動で呼ばれない） |
| `/grill` | 計画・設計の壁打ち。業務シナリオ（主語・入口・出口）の確立から始め、依頼文の案より先に目的の 1 文と対立する方向の比較（`brief/reference/goal-first.md`）を根の分岐にし、決定を `tmp/grill.md`・`tmp/scenario.md` に蓄積する。終了時に証拠の節を `tmp/report.md` に足す |
| `/html-view` | Markdown の成果物（plan・review・research 等）をローカル完結の HTML にしてブラウザで開く。完了報告での HTML 化の標準の手段（共有ページの Artifact は、共有を求められたときだけ使う） |
| `/design` | 要件・コンテキストから実装計画 (plan.md) を生成 |
| `/review-plan` | plan.md のスタッフエンジニアレビュー |
| `/revise` | フィードバックに基づき計画ファイルを修正 |
| `/implement` | 計画に基づき TDD で実装（テストの価値は基盤 skill `test-audit` と判定役 `test-auditor` で監査する） |
| `/review` | PR レビュー（並列サブエージェント。観点ごとに読み取り専用の実行役 `pr-lens-reviewer` を起動し、TS の変更では基盤 skill `typescript-types` を渡す） |
| `/fix` | 修正項目から fix-plan.md を生成 |
| `/create-pr` | 既定ブランチ向けドラフト PR を作成し（ベースは `gh repo view` から取得）、課題・処理の流れ・モジュールのつながりの図解を Pull Request Artifacts に載せる。`/create-pr --visual <PR>` は既にある PR に図解だけを載せる |
| `/series-init` / `/series-sync` | 複数の PR に分けた対応の全体像。横断計画からシリーズの契約と引き継ぎを作り、各 PR の本文の全体像を同期する |
| `/series-run` | シリーズの監督。series-init の手順の後、各 worktree に工程別の worker（design → plan-lgtm → implement → review → fix → recheck、CI・bot の指摘だけが残れば fix-light）を起動し、質問と完了報告を 1 つのセッションに集める（Orca の orchestration を使う。`/` 呼び出しのみ） |
| `/spec-check` / `/spec-propose` / `/spec-archive` / `/document-spec` | OpenSpec 仕様管理 |
| `/review-comments` | PR レビューコメントの妥当性評価 + 返信 + resolve |
| `/retrospective` | 日次 PR 振り返り |
| `/series-retro` | シリーズの完了後のハーネスの振り返り。独立レビュー（Codex か subagent）と自分の整理を突き合わせ、改善候補を取り込み先ごとの下書きにする（`/` 呼び出しのみ） |
| `/adr` / `/state-machine` / `/status` | ADR 生成 / 状態の移り変わりの表の後付け / ワークフロー進捗表示 |
| `/review-adr` | ADR を観点ごとのサブエージェント（読み取り専用の実行役 `adr-lens-reviewer`）と Codex で並列にレビューし、総合判定（出してよい / 直してから出す / 判断をやり直す）を出す。観点は `adr-decision-quality`・`fact-check`・`adr-premortem`・`rollout-check`・`adr-lineage` と既存の観点。他人の ADR では Notion に貼るコメント案も書く（投稿はしない） |
| `/fact-check` / `/rollout-check` | 単独でも使える観点。文書（ADR・計画・PR 本文）の主張の裏取り（`tmp/fact-check.md`）/ 移行と撤退の段取りの点検（`tmp/rollout-check.md`） |
| `/where` | セッションの要約・現在地・記号の凡例・決めることを 1 画面にまとめ直す（コンソールのみ。「説明の書き方と聞き返しの検知」） |
| `/memory` / `/recall` | 記憶の保存・読み込み（実装は `agent-memory` skill に委譲） |
| `/coupling-audit` / `/coupling-plan-diff` / `/coupling-precheck` / `/coupling-gate` | 結合(Coupling)モデルによる分析4種（既存コード棚卸し / Before-After差分分析 / 設計前整理 / plan.mdゲート） |

`/review` と `/review-plan` は、Codex plugin（`codex@openai-codex`。`claude/settings.json` で有効化）で Codex のレビュアーを 1 本足す（`/plan-lgtm` の中では初回だけ）。plugin が無い・未ログインなどで使えなければ、レポートに「未実施（理由）」と書いて続行する。

### ユーティリティ系
| スキル名 | 説明 |
|---------|------|
| `agent-memory` | 記憶の保存・読み込みの実装本体（`user-invocable: false`） |
| `coupling-anatomy` | 結合モデル判定基準の実装本体（`user-invocable: false`） |
| `domain-name-brainstormer` | ドメイン名のブレインストーミング |
| `figma` | Figma 関連の操作 |
| `marp` | Marp スライド生成 |
| `release-video` | 価値タスクからリリース共有用のデモ動画（台本→声→撮影→カード→合成）を作る。段ごとに再開できる。会社固有の値は設定ファイルから（`/` 呼び出しのみ） |
| `blog` / `outline` | ブログドラフト / アウトライン生成 |
| `notion-adr` / `notion-qa-progress` | Notion 連携 |
| `playwright-cli` | ブラウザ自動操作 |
| `yomiyasu` | AI が書いた日本語を、意味を変えずに推敲する（上流 v3.5.1 を写したもの。書いた後の推敲に名前を出して呼ぶ。今の書き方の決まりと食い違うときの優先は `shared/skills/yomiyasu/LOCAL.md`、上流と更新の手順は同じフォルダの `NOTICE.md`） |
| `context-index` | claude-context にコードベースを index（個人定義の ignore で不要ディレクトリ除外、`disable-model-invocation`） |
| `worktree-cleanup` | マージ済み PR の worktree 一括削除（削除時に claude-context index を回収、孤児 collection の点検も行う） |
| `strategic-ddd` / `review-strategic-ddd` | 戦略的 DDD 設計と そのレビュー |
| `skill-authoring` | skill / subagent を書くときの規約（Claude 5 向け変換ルール T1–T8、起動制御フィールドの判断表、追加手順）。**起動制御の正本** |

## 🤖 SubAgents 一覧

すべて `shared/agents/<カテゴリ>/` にあり、`~/.claude/agents/` に配置される。code-reviewer と qa-expert は、pr-review-toolkit の `code-reviewer` / `pr-test-analyzer` と比べて plugin 版を採用し、削除した（2026-09-30）。その plugin（pr-review-toolkit）と feature-dev も、最初から載る agent の説明を減らすため 2026-12-21 に無効にした。汎用のレビューは `/review` を使う。

### Core Development
- `api-designer.md` - API 設計
- `backend-developer.md` - バックエンド開発
- `ddd-expert.md` - 戦術的 DDD（Entity / Value Object の分類・集約の設計）
- `documenter.md` - 仕様・計画とコードの同期（`/implement` Phase 5.5）
- `frontend-developer.md` - フロントエンド開発
- `ui-designer.md` - UI デザイン

### Language Specialists
- `typescript-pro.md` - TypeScript の型設計と実装（`typescript-types` を preload）

### Infrastructure
- `cloud-architect.md` - クラウドアーキテクト
- `database-administrator.md` - データベース管理
- `sql-pro.md` - SQL エキスパート

### Quality & Security
- `architect-reviewer.md` - アーキテクチャレビュー
- `pr-lens-reviewer.md` - `/review` の観点の読み取り専用の実行役（観点ごとに 1 本起動。結果は最終メッセージで返し、書き込みは `/review` が行う）
- `security-auditor.md` - セキュリティ監査
- `test-auditor.md` - テストの価値の読み取り専用判定役（`/implement` の主担当表・変更監査。`test-audit` を preload）

### Architecture
- `design-system-architect.md` - デザインシステム・UI 基盤
- `react-architect.md` - React エコシステムのアーキテクチャ
- `senior-architect.md` - 設計フェーズの非機能要件の評価・技術選定
- `strategic-ddd-designer.md` - 戦略的 DDD（`strategic-ddd` を preload）

## 🔗 参考リンク

- [Claude Code Skills 公式ドキュメント](https://code.claude.com/docs/ja/skills)
- [Claude Code Sub-agents 公式ドキュメント](https://code.claude.com/docs/ja/sub-agents)

## 📝 新しい Skills/SubAgents の追加

### Skills の追加

1. `shared/skills/` 配下に新しいディレクトリを作成
2. `SKILL.md` ファイルを作成（必須）
3. `disable-model-invocation: true` を付けたら、同じ skill に `agents/openai.yaml` も置く（`policy:` の下に `allow_implicit_invocation: false`。Codex の自然文起動を止める。`verify-skills.sh` の check 9 が過不足を検査する）
4. `./setup.sh install` を再実行

```yaml
---
name: your-skill-name
description: Brief description of what this Skill does
---

# Your Skill Name

## Instructions
...
```

### SubAgents の追加

1. `shared/agents/<カテゴリ>/` に `.md` ファイルを作成する。frontmatter の `name` はファイル名と一致させ、`shared/agents/` 全体で一意にする（書き方の規約は `shared/skills/skill-authoring/SKILL.md` の「SubAgents の追加」）
2. `./setup.sh install` を再実行（`~/.claude/agents/` を初めて作った場合は、Claude Code のセッションを開き直す）。Codex には install 時に TOML が生成される（**`.md` を編集したら再実行しないと、Codex には古い TOML が残る**。`verify-skills.sh` の check 10 が検知する）

Codex では frontmatter のうち `name`・`description`・`tools`・`skills` だけが意味を持つ。`tools` に `Write`・`Edit`・`MultiEdit`・`NotebookEdit` が無い agent は `sandbox_mode = "read-only"` になり、`tools` が無い agent は親を継承する。それ以外の `tools` の制限（例: WebSearch の有無）と `model:` は Codex に渡らない。`skills:` は本文の先頭で SKILL.md を読ませる指示に変換される。未知の frontmatter キー・name とファイル名の不一致・Codex の組み込み agent（`default`・`worker`・`explorer`）と同じ name・空の本文・`tools: null` のような null・真偽値の `tools`・引用符付きや空のリスト項目は、生成がエラーになる（Codex に渡さないキーを増やすなら、`codex/gen-agents.py` の `ALLOWED_KEYS` に足す。TOML には出ない）

## ⚠️ 注意事項

- Skills / Agents / settings.json / nvim はシンボリックリンクのため、リポジトリ内のファイルを更新すると自動的に反映されます
- **Scripts は実体コピーのため即時反映されません。** `shared/scripts/` を編集・pull したら `./setup.sh install` を再実行してください。忘れても hook は失敗せず古いスクリプトで静かに動き続けます（同期状態は `./setup.sh status` か `verify-skills.sh` で確認）
- **Codex 側の agents（TOML）も生成物のため即時反映されません。** `shared/agents/` を編集したら `./setup.sh install` を再実行してください
- リポジトリを削除すると、リンクが壊れます（アンインストールを先に実行してください）
- メインチェックアウトが `nvim/` の無い branch にいる間、`~/.config/nvim` のリンク先に設定が無く、nvim は設定なしで起動します（`./setup.sh status` が `!` を出します）
- `~/.claude/` 側の既存の実ファイル・実ディレクトリ（skills・agents、前回 install 後に手で改変された scripts）は `.backup.YYYYMMDDHHMMSS.<PID>` として退避してから置き換わります（`settings.json` と `~/.config/nvim` は `.pre-install.*`）。Codex 側（`~/.agents/skills` の同名の他者の実体・リンク、`~/.codex/agents` の手書きの TOML）は、退避も上書きもせず warn して配置をスキップします
- **install はメインチェックアウトから実行してください。** worktree から実行すると symlink がその worktree を指し、削除時に設定が失われます（`./setup.sh install` が警告します）
