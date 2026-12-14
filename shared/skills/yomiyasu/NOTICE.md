# NOTICE

このフォルダは、次の上流の `skills/yomiyasu/` をそのまま写したものである（vendoring）。下の「移植後に足したもの」を除き、上流から変えていない。

- 移植元: https://github.com/nanaism/yomiyasu/tree/v3.5.1/skills/yomiyasu
- タグ: `v3.5.1`
- commit: `f0b626f`（`f0b626fd7f7a4d466e0f6c6abb31dcd282c1164b`、2026-12-10）
- ライセンス: MIT License（同梱の `LICENSE`。以下に全文を転記する）
- 同梱の `UNICODE-LICENSE.txt`（Unicode License V3）は、`scripts/` が使う Unicode 由来のデータの著作権・許諾の通知で、上流のまま同梱している

移植後に足したもの（上流に無い、本リポジトリの追加）:

- `SKILL.md` の `# yomiyasu` の見出しの後の空行の次に足した 1 行（このフォルダの `LOCAL.md` を読む指示。文面は次の引用）

  > このフォルダに `LOCAL.md` があれば、依頼を受けたら、推敲か新規作成かを決める前に読み、書いてある優先に従います（gamonges-prompt で足した行）。

- `LOCAL.md`（このリポジトリでの使う場面と、今の書き方の決まりと食い違うときの優先）
- `NOTICE.md`（このファイル）

## 上流を更新するとき

1. 取り込む上流のタグを決め、そのタグの commit を控える
2. `NOTICE.md` と `LOCAL.md` を残して、このフォルダの中身を消す（上流は、古いファイルが残ると名前が変わったファイルと混ざると注意している）
3. 新しいタグの `skills/yomiyasu/` を写す
4. `SKILL.md` の `# yomiyasu` の見出しの後に空行を 1 つ置き、上の引用の 1 行（`> ` を除いた文面）を足す。その後にも空行を 1 つ置く

   description は上流のまま保ち、トリガー語を足さない（Claude は `claude/settings.json` の `name-only` で、一覧の予算を使わない）。更新先の description にトリガー語が無く、`disable-model-invocation: true` でもなければ、SKILL.md を Edit・Write・apply_patch で書くと、frontmatter の lint の hook（`shared/scripts/hook-lint-skill-frontmatter.sh`）が確認（Claude）か拒否（Codex）を出しうる。出ないこともある。確認が出たら、ユーザーの判断を待つ。Codex で止まったら、ユーザーの了承を得て、ユーザー本人に保存してもらう
5. 上流の前の版との差分を読み、`LOCAL.md` の優先が新しい規則と合うかを見直す
6. この NOTICE の移植元 URL・タグ・commit を、取り込んだ同じ版に更新する（移植元 URL にもタグが入っている）

```
MIT License

Copyright (c) 2026 nanaism

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
