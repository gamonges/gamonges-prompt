---
name: typescript-types
description: TypeScript の型の基準（不正な状態を作れない書き方・罠・読みやすさの歯止め）の基盤スキル。implement と review が参照する。単独では呼び出さない。
user-invocable: false
---

> **SSOT 宣言**: TypeScript の型の書き方の基準は本スキルが single source of truth。`implement`（`.ts`/`.tsx` を書く直前とセルフレビューの前に読む・委譲先に渡す）、`review`（Phase 3 の起動時に観点の実行役 `pr-lens-reviewer` に渡す）、`skills:` で preload する agent（`typescript-pro`・`backend-developer`・`frontend-developer`）はここを名指しで参照し、基準を再宣言しない。基準を更新する場合は本ファイルのみを変更する。適用の手順（いつ・誰が・何を入力にするか）は呼び出し側が持つ。

## 対象 repo の規約との関係

書く側も見る側も、同じ順で決める（片方だけが repo に従うと、書いた型を review が違反として指摘するずれが出るため）:

1. 対象 repo が明示した規約（lint・tsconfig の設定で明示して許す・禁じたもの、`CLAUDE.md`・`AGENTS.md` の文）と本スキルが食い違う → repo に従い、食い違いを結果に書く
2. 対象 repo の tsconfig・lint が既に強制している（CI で検出される）→ review では指摘しない（「review での当て方」の 1 つ目）
3. 対象 repo にルールが無いだけ → 本スキルの基準を当てる（設定が無いことを、明示した規約とみなさない）

## 目的

- **不正な状態を型で作れなくする**。取りえない値の組み合わせがコンパイルを通らないことが「型厳格」の中身で、記法の多さではない
- 型の記法（Mapped Types・Conditional Types・ジェネリクス）は、**既存の型を手で複製しないため**にだけ使う
- **読みやすさは型の正しさと同じ重さの要件**。人間が読めない型は、正しくても直せず、次の変更で `as` や `any` に崩される

## 書く規則

各規則の「なぜ」は、その規則を外すと何が起きるか。

1. **状態は判別 Union で表し、取りえない組み合わせを型に入れない**
   - 例: `{ status: "loading" } | { status: "done"; data: T }`。`{ status: string; data?: T }` は「done なのに data が無い」を作れる
2. **分岐の漏れは `never` への代入（または `satisfies never`）で検査する**
   - `default` 節で `const _exhaustive: never = s;` か `s satisfies never;`。Union に状態を足したとき、扱っていない分岐がコンパイルエラーになる。検査が無いと新しい状態は黙って `default` に落ちる
3. **リテラルの型を保ちながら形を確かめるときは `satisfies` を使い、注釈で広げない**
   - `const routes = { … } satisfies Record<string, Route>` は存在しないキーの参照を検出する。`const routes: Record<string, Route> = { … }` は型を広げ、`routes.typo` が通る
4. **`as`・`any` を使わない。外から来る値は `unknown` で受け、型ガード（または検証ライブラリ）で絞る**
   - `as` と `any` は、コンパイラに検査をやめさせる。外から来る値（`JSON.parse`・API の応答・`localStorage`・イベントの payload）は実行時の形が保証されないので、`unknown` から検査して型を得る
   - 例外（使うときは、その行に理由のコメントを付ける）:
     - `as const`（リテラルを保つだけで、型を偽らない）
     - テストの fixture で、関係しないプロパティを省いた値を作るとき
     - 型ガード・検証関数の内側で、直前の実行時検査の結果を型に写すとき
     - ライブラリの型定義の欠け（理由と、追える issue か版を添える）
5. **取り違えると壊れる同型の値（ID 等）は branded type で区別する**
   - `type UserId = string & { readonly __brand: "UserId" }`。`OrderId` や生の `string` を `UserId` の引数に渡すとエラーになる。素の `string` 同士は取り違えても通る
6. **戻り値の型注釈で実装の嘘を隠さない**
   - 注釈は実装から推論される型と一致させる。`return { id } as User` は `name` の欠けを隠し、`return { id }`（注釈 `: User`）なら検出される。注釈と実装が合わないときは、注釈ではなく実装を直す

## 罠

いずれも `tsc --noEmit --strict`（tsc 7.0.2）で挙動を確かめたもの。

1. **判別 Union の分割代入で絞り込みが効かない形**
   - 効く: `const { kind, payload } = action` の後の `if (kind === "x")`、引数の分割代入 `({ kind, payload }: Action)`、`const { kind } = res` の後に元の `res.value` を読む
   - 効かない（payload は Union のまま。`res.value` は、`value` が片方のメンバーにだけあれば「存在しない」エラー。両方にあれば各メンバーの型の Union になり、狭い型を求める箇所でだけエラーになる。同じ型なら何も起きず、絞り込めていないことに気づけない）:
     - `let` で分割代入した
     - 分割代入に既定値を付けた（`const { kind, payload = 0 } = action`）
     - 判別子を関数に通した値で分岐した（`const kind = normalize(res.kind)`）
     - 判別子が入れ子のプロパティにある（`{ meta: { kind: "a" } } | …` の `meta.kind`。分割代入でも別名でも効かない）
   - `let`・既定値・関数に通した値の形を書いたら、`const` の分割代入か、元のオブジェクトの判別子で直接分岐する形に直す
   - 判別子が入れ子の形は、入れ子のまま直接分岐しても効かない（`if (res.meta.kind === "a") return res.value` も同じエラー）。判別子をトップレベルに移す（`{ kind: "a"; meta: … }`）か、外側の Union を絞る型ガードを書く: `(r: R): r is Extract<R, { meta: { kind: "a" } }> => r.meta.kind === "a"`（各メンバーの `meta.kind` が単一のリテラルのときに限る。`"a" | "b"` を持つメンバーは `Extract` の結果から外れる）
2. **`keyof (A | B)` は共通のキーだけになる**
   - Union のどれかにあるキーではない。全メンバーのキーが要るなら `A | B` を分配する条件型で取る（`T extends unknown ? keyof T : never`）
3. **`Omit<A | B, K>` は Union を潰す**
   - `Omit` は分配しないので、結果は共通のキーだけの 1 つの型になる。判別子で絞り込めなくなり、片方にしか無い必須のプロパティが消える（`{ kind: "a" }` だけで通る）
   - 分配させる: `type DistributiveOmit<T, K extends PropertyKey> = T extends unknown ? Omit<T, K> : never`
4. **条件型は裸の型パラメータで分配する**
   - `type F<T> = T extends string ? "y" : "n"` に `string | number` を渡すと `"y" | "n"`、`never` を渡すと `never` になる。Union を 1 つの型として判定したいときは `[T] extends [string]` で包んで分配を止める

## 読みやすさの歯止め

**対象**: 自作の型エイリアスのうち、型パラメータを持つもの、または Mapped Type・Conditional Type を本体に含むもの（型パラメータの無い `{ [K in keyof Foo]: … }` も対象。記法の重さは型パラメータの有無によらないため）。

対象の型ごとに、次の 3 条件を**それぞれ独立に**当てる。

| 条件 | 内容 | 数え方 |
|------|------|--------|
| (a) | 条件型の入れ子が 2 段以上、または条件型が自分自身を参照し、かつ意図のコメント（何を禁じ・何を導くか）が無い。条件型を含まない再帰の型エイリアス（`type Json = string \| Json[]` 等）は (a) に当たらない | 条件型の `extends ? :` の入れ子の深さ |
| (b) | 型パラメータを持ち、export されておらず、使う箇所が 1 つだけ（複製を避ける目的が無い）。型パラメータの無い型・export した型（外から使う。repo 内の参照数では数えられない）・罠で勧めているユーティリティ型（`DistributiveOmit` 等）は (b) を判定しない | repo 内の参照数（`rg -w <型名>` の定義以外の行） |
| (c) | Mapped / Conditional Types を使っているが、`Pick`・`Omit`・インデックスアクセスで同じ型が書ける、または展開した具体的な型の方が短い | 書き換え後の型を実際に書いて比べる（書き換え案を指摘に添える） |

**型 1 つにつき指摘は 1 件**にまとめ、該当した条件をすべて列挙する。

| (a) | (b) | (c) | 出力 |
|-----|-----|-----|------|
| 該当しない | 該当しない | 該当しない | 指摘しない |
| 該当 | 該当しない | 該当しない | 1 件: 意図のコメントを足す |
| 該当しない | 該当 | 該当しない | 1 件: 具体的な型で書く |
| 該当しない | 該当しない | 該当 | 1 件: 書き換え案（`Pick` 等）に置き換える |
| 2 つ以上が該当 | | | 1 件: 該当した条件をすべて列挙し、修正案は (c) → (b) → (a) の順で最初に当たったもの（型を消せるなら消すのが先。コメントは最後の手段） |

「該当」は条件の文を満たすことで、指摘したかどうかではない（(a) を満たさない＝意図のコメントのある 2 段の条件型も、(b)・(c) は通常どおり判定する）。

## tsconfig・lint の推奨

上の規則を機械で強制する設定。対象 repo への適用は各 repo の作業で、本スキルは推奨を示すだけ。

| 設定 | 機械化する規則 | 補足 |
|------|---------------|------|
| `strict: true` | 規則 4（暗黙の `any` の禁止・`null` の検査） | tsc 7.0.2 では既定で有効。古い版や継承した tsconfig で外れないよう明示する |
| `noUncheckedIndexedAccess: true` | 規則 3（インデックスアクセスの結果に `undefined` を含める） | `strict` に含まれない。注釈で広げた `Record` の存在しないキーの参照自体は通るが、結果が `undefined` を含むので、検査なしに使うとエラーになる |
| `noFallthroughCasesInSwitch: true` | 規則 2 の補助（`case` の落下を検出） | 網羅検査の代わりにはならない |
| `@typescript-eslint/switch-exhaustiveness-check` | 規則 2 | 型情報を使うルール（type-aware の lint 設定が要る） |
| `@typescript-eslint/no-explicit-any` | 規則 4 | |
| `@typescript-eslint/consistent-type-assertions`（`assertionStyle: "never"`） | 規則 4・6 | 例外の行は `eslint-disable-next-line` に理由を添える |
| `@typescript-eslint/no-unsafe-assignment`・`-argument`・`-call`・`-member-access`・`-return` | 規則 4（`any` の伝播） | 型情報を使うルール |
| `@typescript-eslint/no-unsafe-type-assertion` | 規則 4・6（型を狭める `as`） | 型情報を使うルール |

規則外の推奨（上の規則を機械化するものではない。review で、設定が無いことを規則の違反の根拠にしない）:

| 設定 | 効果 |
|------|------|
| `exactOptionalPropertyTypes: true` | 省略できるプロパティで、「無い」と「`undefined` が入っている」を区別する |
| `noImplicitOverride: true` | 基底のメソッドの上書きに `override` を求め、基底の変更で上書きが黙って外れるのを防ぐ |

## review での当て方

- 対象 repo の tsconfig・lint が既に強制しているもの（CI で検出されるもの）は指摘しない（`/review` の CI exclusion rule と同じ。CI が lint を流さない repo の扱いも、同じく `review-core.md` の 8 に従う）
- tsconfig・lint の推奨から外れることを指摘するのは、差分が `tsconfig*.json`・eslint の設定ファイル（`eslint.config.*`・`.eslintrc*`）を変えたときだけ。毎 PR で同じ指摘を繰り返さないため
- 読みやすさの歯止めに当たる型は、型の正しさと同じ重さで指摘する
- 規則・罠に当たる箇所は、どの規則・罠かの番号と、効く形への書き換え案を添える

## 書く側での当て方

- `.ts`/`.tsx` を書く直前（計画のステップか、レビューの後の修正かを問わない）に「書く規則」「罠」「読みやすさの歯止め」を読む
- 書いた後に、自分の差分の型エイリアスへ「読みやすさの歯止め」の 3 条件を当て、出力の表に従って直す
