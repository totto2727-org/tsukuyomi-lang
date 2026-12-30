---
title: ".tkyx スクリプト"
description: "tkyx と #!/usr/bin/env tkyx を使って、型安全で再現性の高い単一ファイル自動化スクリプトを書きます。"
section: "実践ガイド"
sectionOrder: 3
group: "アプリ・CLI"
groupOrder: 1
order: 2
slug: "guides/tkyx-scripts"
---

# `.tkyx` スクリプト

`tky.mod` や `tky.pkg` を作るほどではない自動化タスクでも、シェルのクォート地獄や動的型付けの事故を避けたいときは `.tkyx` スクリプトを `tkyx` で直接実行します。

## 最初の `.tkyx`

```tkyx
#!/usr/bin/env tkyx

pub fn main () =
  let args = @env.args ()
  let name = @array.getOr args 0 "world"
  @io.println ("hello, " ++ name)
```

実行します。

```sh
chmod +x greet.tkyx
./greet.tkyx tsukuyomi
# または:
tkyx greet.tkyx tsukuyomi
```

## リポジトリでの活用例

- `dev.tkyx`: ビルド・テスト・lint・`docs-build`・CI を統括するタスクランナー。
- `docs/compatibility/gen_compatibility_docs.tkyx`: `docs/COMPATIBILITY.md` を自動生成するジェネレータ。

## パッケージへ昇格する目安

- 複数ファイルや `*_test.tky` の単体テスト群を持ちたくなったとき。
- `target` ごとの `native_libs` / `js_host` / `wit_plug` 設定が必要になったとき。
- 他リポジトリからライブラリとして再利用したくなったとき。

## 次に読むページ

- [WebAssembly 概要とターゲット選択](wasm-overview.md) — ブラウザ・WASI 0.2・エッジ向けビルド。
- [CLI リファレンス](../reference/cli.md) — 全 `tky` サブコマンドと `tkyx`。
