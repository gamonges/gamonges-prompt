---
name: principles
description: 判断の決まりに名前を付けた原則の索引と全文。索引の「いつ当てる」に当たる作業（推す案を出す・聞く・報告を中継する・テストを書く・完了と言う など）の前に、当てる原則を選んで全文を読む時、`/principles` で使用。
disable-model-invocation: true
---

判断の決まりに短い名前と鍵を付けた原則の索引。worker・Kaka・オーナーが、工程をまたいで同じ名前で呼べるようにする。

モデルが自分の判断で読み込むことはない（`disable-model-invocation: true`・Codex は `agents/openai.yaml`）。読む場面は、worker の指示書の原則の行・ask・grill・design の「条件付きで読む」の表・Kaka の手順書（`../brief/reference/worker-launch.md` の 4 節）が決める。オーナーは `/principles` で開ける。

## 使い方

1. 工程の始めに下の索引を読み、索引の「いつ当てる」に当たる作業（推す案を出す・聞く・報告を中継する・前提を確定事項に入れる・テストを書く・完了と言う など）の前に、当てはまる原則を選ぶ
2. 当てる前に `reference/<鍵>.md` の全文を読む。索引の 1 行だけで当てない（「いつ当てない」は全文にしかない）
3. 読んでいない原則は書かない
4. 名乗りは 1 行で書く: `原則 N 件: <鍵> → <変えた選択>`。2 件以上は `; ` で区切って同じ行に続ける（例: `原則 2 件: read-the-primary-source → 中継の前に PR の状態を gh で読んだ; ask-only-owner-decisions → 推測で決めず裏取りしてから聞いた`）。当てなかったときも `原則 0 件` と書く
5. 変えた選択の無い原則は書かない（読んだだけで判断が変わらなかった原則は数えない。1 件も残らなければ `原則 0 件` と書く）
6. worker は名乗りを完了報告に書く。Kaka が記録するが、名乗りは読み手への説明で、効果の証拠ではない（判定に使わない — `../brief/reference/worker-launch.md` の 6 節の `principles` 欄。原則の効果は、名乗りの件数ではなく同じ型の失敗が再発するかで見る）

## 索引

| 鍵 | 名前 | いつ当てる |
|---|---|---|
| `prove-it-works` | 実物で確かめる | 「直った」「動く」「完了」「通った」と書く・伝える前。完了報告・証拠の節・PR 本文を書く前 |
| `read-the-primary-source` | 一次資料を読んでから伝える | 他の人・エージェント・ツールの報告（subagent の要約・worker の完了報告・レビューの指摘・調査の引用）を、オーナーに中継する・前提にする・確定事項や計画に入れる前 |
| `test-behavior` | 振る舞いを試す | テストを書く・直す・消すとき。テストが落ちて追従修正しようとしたとき |
| `encode-lessons-in-structure` | 教訓を構造にする | 同じ種類の失敗や注意を 2 回目に書こうとしたとき（memory・手順書・報告に同じ趣旨を足そうとしたとき） |
| `make-operations-idempotent` | 何度流しても同じ結果に | 途中で止まりうる・やり直されうる処理や手順（スクリプト・install・記録の追記・外部への書き込み）を作る・直すとき |
| `explain-the-number` | 数の理由を言う | 計測・件数・率を報告する・判断の根拠にするとき |
| `attack-the-premise` | 前提を攻める | 同じ前提の上の修正が 2 回うまくいかなかったとき。依頼文の案をそのまま分岐や手順の骨格にしそうなとき。ツールの出力が不審で、環境の不具合と断じそうなとき |
| `ask-only-owner-decisions` | 聞くのはオーナーの判断だけ | オーナー（または coordinator）に聞こうとしたとき。答えを待つとき |

## 由来

pstack（cursor/plugins の poteto-mode）の Principles を参考に、この repo の失敗の記録に効く順に 8 個を選んだ。`read-the-primary-source` は pstack に無い新設。`ask-only-owner-decisions` は pstack の Never Block on the Human を、聞かずに進める範囲を段階で開けるこの repo の前提に合わせて言い換えた（範囲は原則に書かず `../brief/reference/prototype.md` の 6 を指す）。
