# 工程の証拠の報告ファイル（`tmp/report.md`）の正典

各工程の skill が終わるたびに、何をして・何を回して・何を確かめたかを 1 節ずつ追記するファイル。**何をもって完了・合格とするかを、自己申告ではなく見直せる証拠の形にする**ために置く（「確かめずに断定・完了する」を、節の有無と中身の検査で見分ける）。

本ファイルが唯一の正典で、次の skill がここを参照する（各所にコピーを持たない）:

| skill | 使う場面 |
|-------|---------|
| `ask`・`design`・`implement`・`review` | 完了時に自分の節を追記する |
| `grill` | 終了時のまとめの後に自分の節を 1 回追記する（任意の工程。`create-pr` の要約の標準の工程には数えない。append が失敗しても止まらない） |
| `review-plan` | 開始時に計画の hash を控え、完了時に実行 ID・開始時の hash・判定を持つ節を追記する |
| `plan-lgtm` | 反復ごとに実行 ID を作って review-plan に渡し、その節で判定する。ループを抜けたら自分の節を追記する |
| `fix-lgtm-implement`・`fix-lgtm` | plan-lgtm の節で LGTM を確かめる |
| `series-init`・`series-run`（段の型） | plan-lgtm の節で LGTM を確かめる |
| `create-pr` | `check`（要約なし）で欠けと別のブランチの報告ファイルを確かめ、implement・fix-lgtm-implement の節から動作確認の「テストで確かめたこと」を書く。報告ファイルの中身は PR 本文に写さない |

## CLI

書式は CLI が組み立てる。**skill は報告ファイルを Edit・Write で直接書かない**（書式が崩れると検査が読めず、frontmatter の lint にも止められる）。書き込みは `append` と `rotate` の 2 つだけで、どちらも同じ専用のロック（報告ファイルと同じディレクトリの `.report.lock`）を取る。**`.report.lock` は消さない**（CLI は取った後に inode を照合して、取る間の置き換えだけは開き直すが、持っている間に消されると別のロックが取れてしまう）。

**呼ぶ前に存在を確かめる**: `test -f ~/.claude/scripts/evidence-report.py`。無ければ「`./setup.sh install` が要る（scripts は実体コピーで、install するまで入らない）」と報告して止める。`python3 <無いスクリプト>` も rc=2 を返すので、確かめないと引数不正と取り違える。

```
python3 ~/.claude/scripts/evidence-report.py append --skill <名前> \
  --artifact <成果物のパス> [--artifact …] \
  (--cmd "<回したコマンド>" --rc <終了コード>)… | --no-cmd \
  [--claim "<照合度ラベル> <主な主張>"]… [--unverified "<未確認のこと>"]… \
  [--title "<題名>"] [--plan <対象の計画> [--plan-hash <控えた hash>]] [--run <実行 ID>] [--verdict <判定>]
python3 ~/.claude/scripts/evidence-report.py append --skill ask|design --value-contract <tmp/research.md か tmp/plan.md> …  # ask・design は必須
python3 ~/.claude/scripts/evidence-report.py append --skill verify --head <SHA> --range <k> --range-hash <h> --verdict PASS|FAIL [--delegated <コマンド>]… [--env-failure <コマンド>]… …  # 段 P
python3 ~/.claude/scripts/evidence-report.py append --skill review --head <レビューした HEAD> …  # review（今の HEAD と違えば rc=4）
python3 ~/.claude/scripts/evidence-report.py run-id                    # 実行 ID（32 桁）
python3 ~/.claude/scripts/evidence-report.py hash --plan <計画>         # 計画の内容の sha256
python3 ~/.claude/scripts/evidence-report.py range                     # 今の節の数 k と節 1〜k の hash（段 P の検証役が最初に取る）
python3 ~/.claude/scripts/evidence-report.py ci-delegated --range <k> --range-hash <h>  # 節 1〜k のうち段 P が回さず CI に委ねるコマンド（1 行 1 件）
python3 ~/.claude/scripts/evidence-report.py verdict --skill review-plan --plan <計画> --run <実行 ID> [--plan-hash <控えた hash>]
python3 ~/.claude/scripts/evidence-report.py verdict --skill plan-lgtm --plan <計画> [--plan-hash <控えた hash>] [--after <ISO 8601（時差つき。末尾の Z も可）>]
python3 ~/.claude/scripts/evidence-report.py check [--require a,b] [--since <k> [--since-hash <h>] [--until <k2>:<h2>]…] [--after <ISO 8601>] [--require-lgtm <工程>=<計画>]… [--verify] [--verify-pr] [--remote]
python3 ~/.claude/scripts/evidence-report.py rotate                     # 退避して新しいパスを 1 行
```

全サブコマンドに `--file <path>`（既定 `tmp/report.md`）。別の worktree・別の cwd から引くときは `--file <wt>/tmp/report.md` と絶対パスの `--plan` を渡す。節に書くパスは報告ファイルの repo の root からの相対に正規化されるので、どの cwd から引いても一致する。パス（成果物・計画）にバッククォート・改行・タブがあると rc=2（節の形が壊れるため）。`--cmd`・`--unverified` の空と、照合度ラベルだけの `--claim` も rc=2。

**ask・design は `--value-contract <主成果物>` が必須**（ask は `tmp/research.md`、design は `tmp/plan.md`。同じパスを `--artifact` にも渡す。無い・主成果物でない・`--artifact` に無い・通常ファイルでないと rc=2。主成果物が無いときは `--artifact` の実在の検査が先に rc=2 を返す（value-contract.py を直接呼んだときの「文書が無い」は rc=4）。ask・design 以外の skill が渡しても rc=2）。CLI は節を書く前に、値の意味の契約（`./value-contract.md`）の検査を同じ文書に流す（ask は今回の追記ブロック、design は全体。反例の `実行:` のコマンドは、同じ呼び出しの `--cmd` のどれかと一致しなければならない。`--no-cmd` なら照合する相手が空なので、当たる文書は欠けになる）。欠けがあれば stdout に `欠け:` の行を出して rc=1 で、報告ファイルには何も書かない（検査に落ちた試行で、工程が完了扱いにならないため）。呼び出し元は `欠け:` の行に従って文書を直し、append を流し直す。同じディレクトリに `value-contract.py` が無ければ rc=4。

**主張・未確認には秘密を書かない**（`/create-pr` が主張を言い換えて公開の PR 本文の「テストで確かめたこと」の材料にする。CLI は値を伏せない）。`--remote` の `git ls-remote` は 30 秒で打ち切る（`EVIDENCE_REPORT_REMOTE_TIMEOUT` で変えられる。時間切れは rc=4）。

### 終了コードと呼び出し元の扱い

| rc | 意味 | 理由の先頭の語 | 呼び出し元の扱い |
|---|---|---|---|
| 0 | 成功 | — | 続ける |
| 1 | 検査の欠け（check）・該当なし（verdict）・値の意味の契約の欠け（append の ask・design） | `欠け:`・`該当なし:` | 欠けを見せて止める（`/create-pr` は確かめる）。append（ask・design）の値の意味の契約の欠けは、`欠け:` の行に従って直し、append を流し直す |
| 2 | 引数不正 | `引数:` | 止めて報告する（skill の手順か CLI の版の食い違い。手で引数を変えて通さない） |
| 3 | 別のブランチの報告ファイル（前の作業の残骸） | `別のブランチ:` | 下の「題材の鍵」の手順で退避かキャンセルを確かめる |
| 4 | 前提が成り立たない（`check --since` が今の節の数より大きい・`--since-hash` の節 1〜k の hash が控えと違う＝報告ファイルが退避・差し替えされた・detached HEAD・レビュー中に計画が変わった・検証役の HEAD や作業ツリー・`git ls-remote` の失敗・value-contract.py が同じディレクトリに無い・検査する文書が読めない（文字コード・権限）） | `前提:` | 止めて報告する |
| 5 | 想定外（捕まえていない例外。python の既定の rc=1 と取り違えないため別にする） | `想定外:` | 止めて報告する |
| その他 | python3 が起動できない・スクリプトが無い（rc=2 になる。だから呼ぶ前に `test -f` で確かめる）など | — | 止めて報告する |

grill だけは、append の rc が 0 以外（スクリプトが無い・古い CLI の rc=2・別のブランチの rc=3 を含む）でも止めず、問いも足さない。確定事項・未決事項の要約を出した後に「証拠の節を書けなかった（rc=N: 理由）」と 1 行添えて終える（grill の決定は `tmp/grill.md` にあり、明示中断は即終了の契約のため。証拠の節のために終了を妨げない）。

理由は stderr に 1 行で出す。`check` の欠けだけは、1 件ごとの行（`欠け: …`）を stdout に出し、stderr には件数を出す。

## いつ書くか

各 skill の完了時に 1 節。**追記が契約**なので、開始時に報告ファイルが在っても上書き／追記／キャンセルは確かめない（AGENTS.md の「`tmp/` の成果物を黙って上書きしない」は、本文に扱いが書かれていれば確認を求めない）。前の作業の残骸かどうかは、次の「題材の鍵」で見分ける。

## 題材の鍵（ブランチ）

報告ファイルは 1 ファイル 1 題材。frontmatter の `branch` が題材の鍵で、`append`・`check`・`verdict`・`range` は書く前・読む前に、報告ファイルの置かれた repo の今のブランチと比べる（title は人が読む題名で、比べない。同じ作業でも成果物ごとに title が食い違うため）。

違えば rc=3。そのときは「退避（`rotate`。前のファイルは `tmp/report-<日時>.md` に残る）してから書く／キャンセル」を確かめる。`AskUserQuestion` が使えない実行（Orca の worker など）は、どちらも自分で選ばず、止めて報告する（判断は返事を待つ）。detached HEAD では鍵が作れないので rc=4（止めて報告する）。

同じ worktree でブランチを切り替えると、前のブランチで書いた報告ファイルは rc=3 になる。**ブランチは `/ask` の前に切る**（main のまま `/ask`・`/design` を回してから feature ブランチを切ると、後の skill のたびに確認が出る。Orca の worker は worktree を作るときにブランチを切るので起きない）。

## 節の欄

1 工程 1 節。見出しは `## <skill> — <ISO 8601 の日時> — <セッション名>`（セッション名は `ORCA_AGENT_SESSION_ID`、無ければ `CLAUDE_CODE_SESSION_ID`、無ければ `unknown`）。

| 欄 | 中身 | 持つ節 |
|---|---|---|
| 成果物 | 成果物のパス（実在すること） | verify 以外 |
| 実行 ID | plan-lgtm が反復ごとに作る ID | review-plan（plan-lgtm も最後の ID を書く） |
| 対象の計画 | 計画のパスと内容の sha256 | review-plan・plan-lgtm・fix-lgtm-implement |
| 判定 | review-plan・plan-lgtm・fix-lgtm-implement は `LGTM`／`要修正`／`要再設計`。verify は `PASS`／`FAIL` | 同左と verify |
| HEAD・確かめた範囲 | 検証した SHA と、確かめた節 1〜k の本文の sha256（CLI が自動で書く） | verify |
| 環境の失敗 | 検証用の環境の不足（DB・設定）で落ちたコマンド（`--env-failure`。FAIL の節だけ・同じ呼び出しの `--cmd` のどれかで、実測が期待と違うもの）。製品の欠陥の FAIL と分けて数えるための内訳で、判定と期待には使わない | verify（FAIL で、使ったときだけ） |
| コマンド | 回したコマンドと終了コード。回さなかった工程は「なし」 | すべて |
| 主張 | 主な主張に照合度ラベルを付ける（下の 4 つ） | すべて |
| 未確認 | 確かめていないこと。無ければ「なし」 | すべて |

照合度ラベルは `ask` と同じ 4 つ（`../../ask/SKILL.md` の照合度ラベル）:

| ラベル | 意味 |
|---|---|
| `[Read]` | 該当行を直接読んで確認した |
| `[grep]` | 検索結果の行で確認した（前後の文脈は読んでいない） |
| `[subagent]` | サブエージェントの報告で、親は照合していない |
| `[推測]` | 確認した事実からの推論 |

implement と fix-lgtm-implement の `--cmd` には、**固定の SHA で再現できるコマンド**（テスト・lint など）だけを書く。tmp/ に依存する確認や、実行する環境で結果が変わる検査（install の状態を見る検査など）は主張に書く（段 P の検証役が新しい worktree で回すため）。`<変更 54 ファイル>`・`<…>` のような未展開のプレースホルダのまま書かない（段 P が回せない。append は引用の外の `<…>`・`<...>`・ASCII 以外を含む `<…>` を rc=2 で拒む。`sort < 資料.txt > out.txt` のように空白で区切られて `>` の後に出力先があるものと、`|`・`;`・`&`・改行をまたぐものはリダイレクトとみなして通す。出力先の無い `< パス >` は拒む）。

**証拠に数えないもの**: ファイルの更新時刻（mtime）・自己申告・キャッシュされた出力・「compile が通った」とだけ書いた文。パスだけを書いて「ファイルがある＝通った」にしない（だからコマンドと終了コードを書く）。

### frontmatter の雛形

CLI が最初の `append` で書く。手で作らない。

<!-- tmp-frontmatter: tmp/report.md -->
```markdown
---
type: Evidence Report
title: <題名（既定はブランチ名）>
description: 工程ごとの証拠の節（追記だけ）
status: stable
branch: <ブランチ>
---
# 証拠の報告: <題名>
```

## 計画の判定（plan-lgtm）

ファイルの更新時刻ではなく、**実行 ID と、レビュー開始時の計画の hash** で「今回のレビューが今の計画に付けた判定」を特定する。

1. plan-lgtm は反復ごとに `run-id` で ID を作り、review-plan の引数の先頭に `--run <ID>` を足して呼ぶ
2. review-plan は計画を読むときに `hash --plan` で hash を控え、plan-review.md を書いた直後に `append --skill review-plan --plan <計画> --plan-hash <控えた hash> --run <ID> --verdict <総合判定>` を書く。レビュー中に計画が変わっていれば rc=4 で何も書かない
3. plan-lgtm は `hash` で今の hash を取ってから `verdict --skill review-plan --plan <計画> --run <ID> --plan-hash <取った hash>` で判定を引く。並行セッションの節・同じ内容の過去の節は ID が違うので数えない。`--plan-hash` は、hash を取ってから節を探す間に計画が変わったときに古い判定を返さないためのもの（節の hash・渡した hash・今の hash の 3 つの一致を求める）
4. plan-lgtm は抜けるときに `append --skill plan-lgtm --plan <計画> --run <最後の ID> --verdict <最後の判定>` を書く。CLI は、その ID の review-plan の節の計画・判定が今の計画・渡した判定と一致するときだけ書く（違えば rc=4。判定の後に差し替わった計画に LGTM を付けない）。最後の review-plan が節を書かずに終わったときは append しない
5. 後から LGTM を確かめる側（fix-lgtm・fix-lgtm-implement・series-init・series-run）は `verdict --skill plan-lgtm --plan <計画>` で引く。計画を実装に使う fix-lgtm-implement と、その判定を確かめる fix-lgtm は、`verdict` の直前に `hash` で控えて `--plan-hash` を付ける。fix-lgtm-implement は束ねの節の `append` にも同じ控えを渡す。CLI は控えた hash を対象にした plan-lgtm の節と照合し、節にはその hash を書く（implement は計画のチェックボックスを書き換えるので、実装の後の今の hash とは比べない。承認されていない計画で実装したときだけ rc=4）。series-run は試行の起動時刻を `--after` に渡し、前の試行の節を数えない

## 検査（段 B）

`check` は節の形（見出し・欄・成果物の実在・終了コードの有無・照合度ラベル）を見る。中身が正しいかは見ない。

- Kaka の worker の報告を受けたとき: `worker-spec.py gate --spec <指示書>`（指示書に書いた工程の節が、起動の後の節にすべてあるか。中で `check --require <工程> --since <起動時の節の数> --since-hash <その範囲の hash> --after <起動の時刻>` を回し、工程に plan-lgtm・fix-lgtm-implement があれば `--require-lgtm` を、PR の後の並びなら `--remote` も付ける。`--since <k>` は工程を節 k+1 以降だけで数え、形の検査は全節に当てる。`--since-hash <h>` は節 1〜k の hash が控えと違えば rc=4（差し替え）。`--after <時刻>` は見出しの時刻がそれより前の節を工程に数えない（同じ秒は数える）。`--until <k2>:<h2>` は範囲の終わりの候補（gate が、同じディレクトリで後に起こした指示書の印から渡す）で、節 1〜k2 の hash が合い k2 が since より大きい候補の最小で範囲を閉じる（合わない候補は捨てる。形が壊れていれば rc=2）。`--require-lgtm <工程>=<計画>` は、範囲の最後のその工程（plan-lgtm・fix-lgtm-implement）の節の判定が LGTM で、対象の計画が渡したパスであることを求める（範囲を閉じたときは、範囲の後ろの同じ工程・同じ計画の節も数える）。手順は `./worker-launch.md`）
- `/create-pr`: `check`（要約なし。必須の工程は指定しない）と、PR を作る前の `check --remote`（ローカルの HEAD とリモートのブランチの head の一致）

## 段 P（別の検証役が中身を確かめる）

書いた worker とは別の Claude の worker が、書いてあるコマンドを実際に回して PASS／FAIL を付ける。PR の前に 1 回だけ行う。

1. 書いた側の作業が終わり、`check --require …` が rc=0（Kaka の worker なら `worker-spec.py gate --spec <指示書>` が rc=0）
2. 検証する版を固定する: 未コミットの変更も未追跡のファイルも無く（`git status --porcelain` が空。tmp/ は ignore。未追跡を見ないと、新しいファイルだけの実装を変更の前の HEAD で検証してしまう）、検証する変更がコミット済み。SHA を `git rev-parse HEAD` で取る
3. 検証役を、書いた worker と別の Claude の worker として、その SHA の新しい worktree で起こす。依頼文は `./verify-request.md` を埋める。Orca なら `worker-spec.py verify-spec --worktree <書いた側の worktree> --out <依頼文のパス>` が、2・3 の検査と依頼文の埋め込みを行い、次の 2 段の起動（2 つのコマンドと、その間の head の確認）を出す（手順は `./worker-launch.md`）
   - `orca worktree create --repo path:<メインチェックアウト> --name verify-<SHA の先頭 8 桁> --base-branch <SHA> --no-parent --json` で作り、応答の `head` が SHA と一致することを確かめる（2026-11-30 に実測: `--base-branch` は SHA を受ける。`--repo` は linked worktree のパスだと `repo_not_found` になるので、メインチェックアウトのパスを渡す）
   - `orca orchestration worker-start --spec-file <依頼文> --worktree path:<作った worktree> --agent claude` で起こす
4. 検証役は、最初に `range --file <元の報告ファイルの絶対パス>` で今の節の数 k と hash を取って控え、元の報告ファイルを読むだけで、節 1〜k の **implement と fix-lgtm-implement の節**に書いてあるコマンドを、書いてあるとおりの文字列で自分の worktree で回す（review・ask・design のコマンドは tmp/ や調査の文脈に依存し、新しい worktree で再現できないので求めない。回したければ回してよい）。結果は `append --file <元の報告ファイルの絶対パス> --skill verify --head <SHA> --range <k> --range-hash <控えた hash> --verdict PASS|FAIL --cmd … --rc …` で書く
   - **CI に委ねるコマンドは回さない**: `range` の直後に `ci-delegated --file <元の報告ファイルの絶対パス> --range <k> --range-hash <控えた hash>` を回し、出たコマンド（今は standandforce/dresscode-backend の v2 の `pnpm run typecheck` の形だけ。backend はローカルで型検査を流さない決まりで、Claude Code では create-pr 後の hook と、hook を経る `gh pr ready` の gate が回し、Ready の後は CI が回す。Codex で作った PR・GitHub の画面から Ready にした PR では、Ready の後の CI まで型検査が走らないことがある）は回さず、append の `--delegated "<コマンド>"` に書く（節の「CI に委ねた」欄になる。未確認には書かない。書けば rc=2）。回すものの集合はそれを除いたもの。回すものが 0 件なら `--no-cmd --delegated …` で書ける。`--delegated` は、範囲の implement・fix-lgtm-implement に記録があり、委ねる repo の委ねる形で、`--cmd` に無いものだけ（外れれば rc=2）。`ci-delegated` は範囲の hash が控えと違えば rc=4
   - CLI は、cwd の HEAD が `--head` と同じか・追跡しているファイルに変更が無いか・節 1〜k の hash が控えと同じか（検証役が読んだ後の差し替え）を確かめる。どれかが違えば rc=4
   - PASS は、回した各コマンドの終了コードが、範囲の implement・fix-lgtm-implement の節で同じコマンドに記録された終了コード（同じコマンドが複数あれば最後の記録。記録の無いコマンドは 0。verify・ask・design・review の節の記録は期待にしない。前の段 P の FAIL が次の段 P の期待にならないため）と一致するときだけ書ける（たとえば「該当なし」の rc=1 を記録した検索は、rc=1 で回せば合格）。委ねたコマンドは PASS・FAIL の対象外。コマンドを 1 つも回さない PASS（`--no-cmd`）は、CI に委ねたもの（`--delegated`）しか無いときだけ書ける
   - k より後に足された節は範囲に入らず、`check --verify` が「段 P の後に証拠が足された」で止める
   - 検証役が報告したら、Orca なら `worker-spec.py verify-cleanup` で検証役の worktree をプロセスごと片付ける（`./worker-launch.md` の 5）
5. 書いた側で `check --verify` が rc=0 なら PR に進む。`check --verify` は最後の verify の節で判定し、範囲の implement・fix-lgtm-implement のコマンドがすべて verify で回されているかも見る（`--verify-pr` も同じ）。PASS の節の各コマンドの終了コードも、手順 4 の PASS の期待（範囲の implement・fix-lgtm-implement の記録、無ければ 0）と照らし直す（append の照合を通っていない旧版の CLI や手で書いた節の PASS も止める。旧版の規則でだけ通る報告は段 P をやり直す）。回していないもののうち、CI に委ねる形で最後の verify が「CI に委ねた」に記録したものだけは欠けに数えず、stderr に `注記: CI に委ねて段 P で回していない: <コマンド>` を出す（stdout は `欠け:` の行だけのまま）。委ねるかは報告ファイルの repo の origin の `owner/repo` とコマンドの形で毎回決める。ほかの repo・ほかの形・委ねた記録の無いものは今までどおり欠け。FAIL・欠けなら書いた側に戻す。段 P の後にコミットしたり節を足したりしたら、段 P をやり直す（`check --verify` が HEAD の違いと範囲の後の節で止める）。PR の後の工程の前提は `check --verify-pr`（`worker-spec.py` の PR の後の `spec` と `launch-check` が呼ぶ）で、最後の verify が PASS・範囲が崩れていない・範囲と verify の間に節が無いことに加え、verify の後の最初の節が無ければ HEAD が同じ、review ならその節の HEAD（review が `--head` で記録した版）が verify の HEAD と同じで verify の HEAD が今の HEAD の祖先、それ以外なら欠け（2 巡目以降は fix で HEAD が進むので `--verify` は使えない。review の HEAD を見るのは、段 P の後・PR の後の review の前のコミットを、祖先の判定だけでは PR の後の直しと区別できないため。HEAD の無い・違う review の節なら段 P を今の HEAD でやり直す）

## この欄が保証する範囲

保証するのは「工程ごとに、決まった形の証拠が書かれ、検証役が同じ版でコマンドを回した記録がある」ところまで（CI に委ねたと記録されたコマンド（今は backend の v2 の型検査）を除き、それは CI と hook に任せる）。主張そのものが正しいか・コマンドが十分かは保証しない（人と検証役が読む）。`tmp/` はコミットされないので、レビュアーは工程の記録を見ない（PR 本文には動作確認の「テストで確かめたこと」の 2〜3 行だけを書く）。
