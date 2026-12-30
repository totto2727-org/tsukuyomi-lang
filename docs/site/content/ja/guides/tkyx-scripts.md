---
title: ".tkyx スクリプト"
description: "tkyx と #!/usr/bin/env tkyx を使い、型安全で再現性の高い単一ファイルスクリプトを実行する方法を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "アプリ・CLI"
groupOrder: 1
order: 2
slug: "guides/tkyx-scripts"
---

# `.tkyx` スクリプト

`tky.mod` や `tky.pkg` を作るほどでもない自動化処理でも、シェルのクォート漏れや動的型付けによる実行時エラーは避けたい場面があります。そのようなときは単一ファイルの `.tkyx` スクリプトを書き、単一ファイルスクリプトランナーの `tkyx` で実行します。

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

- `dev.tkyx`: ビルド・テスト・lint・`docs-build`・CI をまとめるタスクランナー
- `docs/compatibility/gen_compatibility_docs.tkyx`: `docs/COMPATIBILITY.md` を自動生成するジェネレータ

## パッケージへ昇格する目安

次のいずれかに当てはまったら、`tky.mod` / `tky.pkg` を持つパッケージへ切り替えるタイミングです。

- 複数ファイルに分割したり、`*_test.tky` の単体テストを書きたくなったとき
- `target` ごとに `native_libs` / `js_host` / `wit_plug` を設定する必要が出てきたとき
- 他のリポジトリからライブラリとして再利用したくなったとき

## 次に読むページ

- [WebAssembly 概要とターゲット選択](wasm-overview.md) — ブラウザ・WASI 0.2・エッジ向けのビルド
- [CLI リファレンス](../reference/cli.md) — `tky` の全サブコマンドと `tkyx`
