# 画面の PR の図解: 層と領域

画面のコード（コンポーネント・hook・画面から呼ぶ API アクセスのどれか）を変える PR で、`./pr-visual.md` の「層の決め方」「領域の決め方」の代わりに使う決まり。ほかの節（手順・結合の種類・データの形・書かないもの）は `./pr-visual.md` のまま。

図は 2 枚に分ける。**表示**は画面が何でできているか、**操作**は利用者が何をすると、どの hook と API が動くか。1 枚に混ぜると、同じ部品が 2 か所に出て、どちらの話かが読めない。

## 層

| 図（`side`） | 層の名前 | 入るもの | `paths` の例 |
|---|---|---|---|
| 表示 | ルート | URL と画面を結ぶファイル | `web/routes/`・`web/app/**/page.*` |
| 表示 | ページ | 1 つの画面の全体 | `web/pages/`（ディレクトリの全体） |
| 表示 | ドメイン側のコンポーネント | 業務の機能ごとの部品 | `web/features/*/components/` |
| 表示 | 共通コンポーネント | どの機能からも使う部品 | `web/components/` |
| 操作 | 操作 | 利用者がすること。ファイルを持たないので `paths` は空 | `[]` |
| 操作 | hook | 状態と、取得・更新のまとまり | `web/**/use*`・`web/features/`（ディレクトリの全体） |
| 操作 | API アクセス | サーバーを呼ぶ関数 | `web/features/*/api/`・`web/lib/api/` |

- 拡張子でなく、ファイルの役割で決める。名前と並びは変えない。差分が触れず、箱も置かない層は書かない
- repo の規約が層を名付けているときも、並びはこの 2 本にする。規約はディレクトリの割り当てに使う
- 表示の層には `"side": "show"`、操作の層には `"side": "act"` を付ける。1 枚の図は、同じ `side` の層に決まるファイルだけを数える。だから画面のディレクトリを指す箱が、表示の図ではページの部品だけ、操作の図では hook だけの件数になる
- `use*` は `user…` にも当たる。当たった別のファイルは、完全一致で正しい層に足す

## 変換・定数・型のファイル

自分の箱は作らず、持つ側の箱に件数として入れる。機能のディレクトリにあるものは hook の箱、画面のディレクトリにあるものはページの箱。

そうなるよう、hook の層には機能のディレクトリの全体、ページの層には画面のディレクトリの全体を書き、部品・hook・API を、より詳しい指定で抜く（上の表の例の形）。

## 領域

- 業務の機能ごとに分ける（`web/features/<名前>/`）。どの機能からも使う部分は「共通」とし、最後に置いて `shared` を付ける
- 画面のディレクトリ（`web/pages/<名前>/`）は、その画面の部品が最も多く使う機能に寄せる。同じ数なら、画面の名前が指す機能にする。寄せた理由を `domain_basis` に書く
- 領域が 5 つを超える画面は、この PR が変える領域を 2 枚に残し、残りを `side` の無い 3 枚目からの図に、領域ごとに分ける

## またぐ結合

- 別の機能が外へ公開している部品・hook（機能の直下の `index` から出しているもの、repo の規約が画面から使ってよいとしているものなど）を使う: `adapter`
- 別の機能の、公開していない部品・hook・API を直接使う: `internal`
- 共通の部品・hook・API を使う: `shared`
- 操作の箱から出る矢印の `at` には、`place` の箱のファイルを書く（操作の箱はファイルを持たず、結合が書いてあるのは画面の部品のため）。`place` の箱がこの PR で変わっていなければ、前からの結合なので `change` を書かない。`place` の箱が新設（ファイルが全部この PR で足したもの）なら、`change` は `new`

## 操作の箱

`kind` を `act` にし、`paths` は書かない。名前は利用者がすることを書く（「条件で絞り込む」。関数の名前ではない）。`place` には、その操作をする場所の、表示の図の箱の `id` を書く。領域は場所の箱と同じになるので、`domain` は書かない。場所の名前が図に入る字数は、領域の列が多いほど減る（4 列で全角 7 字ほど）。`place` の名前が切れた警告が出たら、表示の図の、その箱の名前を短くする。

操作の図には 1 個以上要る。利用者が何もしなくても動く取得は「画面を開く」とする。

## 図の出し方

| 変えたもの | 出す図 |
|---|---|
| 部品と、hook か API | 表示・操作の順に 2 枚 |
| 表示だけ（見た目・部品の組み替え） | 表示の 1 枚。理由を `omitted.act` に書く |
| 操作だけ（hook や API アクセス） | 操作の 1 枚。理由を `omitted.show` に書く。`place` は書けないので、領域のある repo では操作の箱に `domain` を書く。操作の箱から出る矢印は、画面の部品を変えていない以上、前からの結合なので `change` を書かない。ページの層も書けないので、箱の `paths` は hook のファイルだけを指す |
| 画面とサーバーの両方 | 画面の 2 枚を先に置き、サーバーの図を 3 枚目から（`side` は付けない）。サーバーの層は `./pr-visual.md` の「層の決め方」の 1〜3 で決め、`layers` の後ろに足す |

`side` のある図があるときの「図に入れていないファイル」は、どの図にも入らないファイルを数える。

## 見本

題材は架空。

```json
{
  "source": "diff",
  "why": {"problem": "", "goal": "注文の画面で、在庫の残りが分かる"},
  "method": [{"title": "注文の画面に在庫の札を足す", "body": "在庫の機能が出す hook から残りを読む"}],
  "flow": {
    "nodes": [
      {"id": "s", "type": "start", "label": "注文の画面を開く"},
      {"id": "q", "type": "step", "label": "在庫の残りを読む", "kind": "new"},
      {"id": "d", "type": "decision", "label": "残りがあるか", "kind": "new"},
      {"id": "a", "type": "step", "label": "残りの数を出す", "kind": "new"},
      {"id": "b", "type": "step", "label": "品切れと出す", "kind": "new", "lane": "side"},
      {"id": "e", "type": "end", "label": "表示の完了"}
    ],
    "edges": [
      {"from": "s", "to": "q"}, {"from": "q", "to": "d"}, {"from": "d", "to": "a", "label": "ある"},
      {"from": "d", "to": "b", "label": "ない"}, {"from": "a", "to": "e"}, {"from": "b", "to": "e"}
    ]
  },
  "layer_basis": "画面のファイルの役割",
  "layers": [
    {"id": "page", "name": "ページ", "side": "show", "paths": ["web/pages/"]},
    {"id": "part", "name": "ドメイン側のコンポーネント", "side": "show", "paths": ["web/features/*/components/"]},
    {"id": "ui", "name": "共通コンポーネント", "side": "show", "paths": ["web/components/"]},
    {"id": "op", "name": "操作", "side": "act", "paths": []},
    {"id": "hook", "name": "hook", "side": "act", "paths": ["web/**/use*", "web/features/"]},
    {"id": "api", "name": "API アクセス", "side": "act", "paths": ["web/features/*/api/"]}
  ],
  "domain_basis": "web/features/ の直下。注文の画面は、名前が指す販売に寄せた",
  "domains": [
    {"id": "sales", "name": "販売", "paths": ["web/pages/orders/", "web/features/sales/"]},
    {"id": "stock", "name": "在庫", "paths": ["web/features/stock/"]},
    {"id": "common", "name": "共通", "paths": ["web/components/"], "shared": true}
  ],
  "views": [{
    "title": "注文の画面に在庫の札を足す",
    "side": "show",
    "nodes": [
      {"id": "pg", "layer": "page", "label": "注文の画面", "kind": "mod", "paths": ["web/pages/orders/"]},
      {"id": "bd", "layer": "part", "label": "在庫の札", "kind": "new", "paths": ["web/features/stock/components/"]},
      {"id": "ui", "layer": "ui", "label": "札", "kind": "mod", "paths": ["web/components/Badge.tsx"]}
    ],
    "edges": [
      {"from": "pg", "to": "bd", "label": "残りの数を出す", "via": "adapter", "change": "new", "at": ["web/pages/orders/OrderPage.tsx"]},
      {"from": "bd", "to": "ui", "label": "札の見た目を使う", "via": "shared", "change": "new", "at": ["web/features/stock/components/StockBadge.tsx"]}
    ]
  }, {
    "title": "在庫の残りの取得",
    "side": "act",
    "nodes": [
      {"id": "op", "layer": "op", "label": "注文の画面を開く", "kind": "act", "place": "pg"},
      {"id": "hk", "layer": "hook", "label": "在庫の残りの取得", "kind": "new", "paths": ["web/features/stock/"]},
      {"id": "ap", "layer": "api", "label": "在庫の API", "kind": "new", "paths": ["web/features/stock/api/"]}
    ],
    "edges": [
      {"from": "op", "to": "hk", "label": "残りを読む", "via": "adapter", "change": "new", "at": ["web/pages/orders/OrderPage.tsx"]},
      {"from": "hk", "to": "ap", "label": "呼ぶ"}
    ]
  }],
  "states": [],
  "sequences": [],
  "omitted": {"states": "移り変わる値が無い", "sequences": "入れ替えて困る順番が無い", "fail": "失敗の行き先が変わらない"},
  "changes_from_plan": []
}
```
