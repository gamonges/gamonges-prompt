# worker の spec の雛形

coordinator が worker を起動するときに渡す指示（spec）の雛形。既存の開発サイクルの skill は変えず、worker として動くための約束はこの spec で渡す。

**この雛形にはツールのコマンドを書かない。** 質問・報告の手段は、ツールが worker に注入する指示にあり、worker はそれをそのまま使う。spec にコマンドを書くと、注入された引数と食い違ったときに worker が組み立て直してしまう。

## 雛形

`<…>` を埋めて渡す。5 項目の見出しは、今の adapter（Orca）の spec の 5 項目（Target / Change / Constraints / Ownership / Observable acceptance）にそろえてある。adapter が別の形を求めるときは adapter に従う。

```markdown
## Target
- worktree: <worktree の絶対パス>
- 担当の段: <段名>（シリーズ: <series.md の絶対パス>）
- 工程: <段の型の工程名>
- リポジトリ: <段のリポジトリ。`owner/repo`。push の手順 2 の照合に使う>

## Change
<段の型の「起動する skill」。push がある工程では、段の型の「push の手順」を手順ごと写し、手順 1 で比べる前の段のブランチ（引いたもの）も書く。recheck では強さ・PR 番号・範囲（`PR 全体`。差分だけなら基準の HEAD も）と、段の型の「recheck の工程」の 2・3 を写す。例: `/implement tmp/plan.md` を実行し、次の手順で push する: …。implement・fix・fix-light では「この工程の前の試行がコミットを残していれば、それを確かめて、残りの作業（push を含む）だけを行う」を書く（段の型の「工程の基準の HEAD と、試行の起動時の HEAD・時刻」。工程の再試行は spec を差し替えないので、1 回目から書く）。どの工程でも「Change の skill が終わったら、続く別の skill（段の型の工程の表で次の工程が起動する skill。例: design の後の `/plan-lgtm`、plan-lgtm の後の `/implement`）は打たずに完了を報告する」を書く（次の skill は別の工程の worker が行う）。再設計の巡の design では、段の型の「再設計で design に戻す」の、design の spec の Change に書く文も写す>

## Constraints

### worker の契約
- あなたは coordinator に起動された worker である
- 定型の判断（TDD の Red の確認・テストの層・計画の意図を変えない技術判断）の質問は、注入された指示にある質問の手段で coordinator に聞く。確認の画面（`AskUserQuestion` など）は開かない。coordinator が答えられない
- 仕様・範囲・UX の文言・過去の決定に関わる判断も、同じ手段で coordinator に聞く（coordinator がユーザーに回す）
- ユーザー専用の操作（PR の作成・DB の migrate・破壊的な git・強制の push）は行わず、完了報告の「残り」に依頼として書く。依頼が残っていても、自分の工程が終わっていれば成功で報告する（依頼が残ることは失敗ではない）。push の手順が push を止めたときは、「残り」に手順の番号（「手順 1」など）と理由を書く（coordinator が番号で扱いを決める）。push のコマンドそのものが通信の障害などで失敗したときは、番号を書かずに失敗で報告する
- この契約は、この工程の作業の中で起動される skill にも当てる。連鎖して起動される skill（plan-lgtm → review-plan / revise、fix-lgtm-implement → fix / plan-lgtm / implement）と、完了報告の前に人がこの terminal で打った `/skill` を含む
- 完了報告を送った後に、人がこの terminal で打った指示（`/create-pr` など）は、この契約の外にある人自身の作業である。その skill の手順どおりに、質問は目の前の人に直接聞き、確認の画面も使ってよい。終えた工程の質問・報告の手段（と、その ID）は使わない

### 作業の制約
- ステージは対象ファイルを明示する（全体を一括で追加しない）
- `git add`・`git rm` は wrapper（`xargs`・シェルの関数・ループ）で包まず、素のコマンドで対象のファイルを並べる（包むと、権限の確認と hook が中のコマンドを読めずに止まる）
- `tmp/` はコミットしない
- `git checkout`・`git restore` でファイルを戻さない（権限確認で止まる。戻すなら patch で退避する）
- `series.md` を書かない（書き手の口は決まっている）
- PR にコメントしない。review thread（bot・人とも）への返信・resolve もしない（Greptile などの bot は返信でも課金される。返信は人が `/review-comments` で行う）
- push は、Change に push の手順があるときだけ、その手順で行う
- <fix・fix-light のときだけ書く> 差分は最小にする。`tmp/fixes.md` に無い改善・新しい仕組み（キャッシュの新設・共有の部品の変更など）は足さず、気づいたら完了報告の「残り」に書く（足した分が次の recheck の指摘の的になり、巡が増えるため）
- <状態ファイルの `## 運用の約束` から、リポジトリ固有の制約・環境の準備・検査のコマンド（push の前に回す。「要らない」ならその旨）を写す>

### この作業単位に効くユーザーの決定
<状態ファイルの `## ユーザーの決定` のうち、効く作業単位にこの作業単位を含む行を写す。0 件なら「なし」と書く>

### これまでに直さないと決めた指摘
<recheck か fix-light のときだけ、状態ファイルの `## 直さないと決めた指摘` のうち、この作業単位の行を番号・指摘の要旨・直さない理由ごと全件写す。出どころが `推奨で進めた` の行と、PR 本文の列が `取り消し` の行は写さない（ユーザーが確かめていない・覆した。`./state-format.md` の「推奨で進めた行の扱い」）。0 件か、recheck・fix-light 以外なら「なし」と書く>

### 前の段から引き継いだ指摘
<前の段の triage で「後の段で配線される」として、この段の名前を挙げた指摘を写す。0 件なら「なし」と書く>

## Ownership
- 編集してよいもの: この worktree の中だけ。ほかの worktree・横断計画の worktree には触れない
- 状態ファイル（`series-run.md`）は書かない。結果は完了報告で届ける

## Observable acceptance
<段の型のこの工程の「完了の証拠」をそのまま写す>

完了したら、注入された指示にある完了報告の手段で、次の 3 文を 1 回だけ送る。成否は手段の成否の欄で明示し、文面だけで失敗を伝えない。
1. 成否: 成功か失敗か（失敗なら理由）
2. 成果物の場所: 書いたファイルと、作ったコミット（push したならブランチ）
3. 残り: 終えていない作業と、ユーザーへの依頼（どの worktree で何を打つか）。無ければ「なし」

試験を実施した場合、実行ごとにログを分ける。試験コマンドを起動する前に python3 -c 'import uuid; print("uuid4:" + uuid.uuid4().hex)' で実行キーを発行する。再実行や別段でも毎回発行し、例の値は転用しない。実行時に次の書式で発行したキーと試験条件をログ先頭に記録し、その後に試験の元出力を残す。
試験={"run":"uuid4:1234567812344abc8abc123456789abc","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","scope":"src/catalog","kind":"unit"}

2 文目に、ログ先頭の実行キー、試験対象の完全なコミット SHA、範囲（設定・対象・絞り込み）、種別、申告件数、終了コード、tmp/ 配下の元ログの worktree 相対パス、採取後に求めた SHA-256 を実行ごとに添える。起動時の HEAD で試験対象を代用しない。未コミット差分を含むなど特定できない値は「不明」とし、件数も補わない。ログなしは「未測定」、試験なしは「未実施」と伝える。同じログを別の試行の報告に流用しない。
```

## 埋め方

- **Change** と **Observable acceptance** は、段の型（`./stage-type.md`）の工程の行から写す。言い換えない（coordinator が完了の証拠を確かめるときに、worker と同じ基準を使うため）。push がある工程（implement・fix・fix-light）では、段の型の「push の手順」を、番号の無い項目（`<branch>` の書き方・push の前の検査）も含めて Change に写す。fix-light では、段の型の「軽い fix」の 4 の Change に書く文も写す。worker は段の型を読まない
- 改善の段（`./stage-type.md` の「改善の段の型」）の worker の Change: verify は「横断計画（`outline:`）の `## 改善の段の確認` のこの段の『実施の確認』の手順を、同じ条件で流す。`tmp/verify.md` の先頭に `判定: 合格`・`判定: 不合格`・`判定: 測れない` のどれかを書き、続けて直す前の値・後の値・期待する値を書く（測れないときは欠けた値と理由）。コミットしない」。流す場所が段の worktree の外なら、Ownership にその場所と許す操作（読み取り・作って消す）を足す。draft は「LGTM の `tmp/plan.md` の `## 下書きの構成` の見出しをすべて使って `tmp/drafts/<段>.md` を書く。コミットしない。出すのはユーザー」
- 共有の検証環境（STG など）で検証する worker の Change の先頭に、`stg-preflight.py` の手順を書く。何を確かめるか（checks.ini）は検証の条件で決まるので、coordinator が spec と一緒に `<worktree>/tmp/preflight/checks.ini` を作る（count の SQL は重い結合を避け、列 `n` で返す）。手順: (1) `python3 ~/.claude/scripts/stg-preflight.py --product <owner/repo> --checks <worktree>/tmp/preflight/checks.ini --org <組織 ID> … --dry-run` で SQL と接続先の検査を通し、続けて `--dry-run` なしで流して表を `tmp/preflight/result.md`（`--out`）に残す (2) 終了コードで分ける。rc=0 は NG・ERR が無い。表に `要確認` の行（ブラウザの接続のほか、承認外の組織・成功 run なしの配備）が残るので、ブラウザ以外の要確認は 1 問にして preamble の `ask` で聞いてから進む（要確認は rc に数えない）。rc=1 は NG・ERR の行（配備の ERR を含む。ブラウザ以外の要確認の行もあればまとめて）を 1 問にまとめて preamble の `ask` で coordinator に聞き、設定・データはその答えの後に変え、変えた後に preflight を流し直して rc=0（か、答えで許された NG だけ）を確かめてから進む。表に `ERR（期限）`・`ERR（先行のクエリが残る）`（ジョブの終了を確かめられない ERR）があるときは、coordinator が先行のクエリの終了（Redash のジョブの状態）を確かめるまで流し直さない。stderr に `--out` に書けなかった旨が出たときは、stdout の表と書き込みエラーを coordinator に渡し、最新の表を保存できるまで検証を始めない。rc=2 は stderr の先頭の語で分ける: `引数:` は checks.ini・引数の誤りなので自分で直して流し直し、`設定:` は conf（許可の data source・承認済みの組織・配備の経路・検証メール）と、conf が指す共通の checks の不足なので止めて stderr の 1 行を coordinator に渡す。rc=4・5（gateway の未起動・conf が無い・checks.ini を読めない・想定外。`--out` に書けず NG・ERR も無いときの rc=4 も）は、worker は gateway を起動せず（gamonges-prompt のパスも鍵も worker は持たない）、止めて stderr の 1 行をそのまま coordinator に渡し、coordinator が起動した後の指示で流し直す (3) ブラウザの接続の行は、スクリプトがシェルから読めないので `要確認` と出る。最後の流し直しの後に、`playwright-cli -s=<worktree のディレクトリ名> open <検証する STG の URL>`（`--headed` を付けない。Claude in Chrome は使わない — worker の禁止事項）で開き、遷移後の URL とスナップショットで検証する画面に着いたかを確かめ、着いた・着かないを `tmp/preflight/result.md` のその行に書き足す（流し直すと表全体が書き直されてブラウザの行は `要確認` に戻る。末尾の「NG・ERR・要確認」の一覧も同じ行を直して表と一致させる）。ログイン画面・エラー画面に着いたときも着かないとし、検証を始めず、preamble の `ask` で coordinator に聞く。その後の検証の画面の操作も同じセッションの playwright-cli で行い（Flashwright は使わない）、終わったら同じ `-s` で `close` する。表が無いまま検証を始めない
- **作業の制約** の最後の行は、状態ファイルの `## 運用の約束` から写す。リポジトリに依存しない制約は雛形の行で足りる
- **作業の制約** の「差分は最小」の行は、fix と fix-light の spec にだけ書く（他の工程では行ごと消す）
- **これまでに直さないと決めた指摘** は、recheck の worker が `code-review` の指摘に `[既決 K-<n>]` を付ける照合の相手（段の型の「recheck の工程」の 3）。fix-light の worker には、その挙動を変えないための制約（変える必要があれば質問で聞く）。番号を変えずに写す
- **この作業単位に効くユーザーの決定**・**これまでに直さないと決めた指摘**・**前の段から引き継いだ指摘** は、欄を消さない。0 件でも「なし」と書く（写し忘れと区別するため）。写したら、状態ファイルの `## ユーザーの決定` の配布済み・triage の記録の届け済みに、この作業単位と口（`spec`）を足す
- 完了報告の 3 文は、今の adapter（Orca）の完了報告に添える要約の文の数（3 文）にそろえてある
