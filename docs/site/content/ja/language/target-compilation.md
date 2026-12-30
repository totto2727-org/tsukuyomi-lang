---
title: "ターゲット別の条件コンパイル"
description: "supported_targets・targets・target <name> ブロックを使って、Native・wasm-jspi・wasm-cm の実装を切り分けます。"
section: "言語ガイド"
sectionOrder: 2
group: "モジュールとパッケージ"
groupOrder: 3
order: 3
slug: "language/target-compilation"
---

# ターゲット別の条件コンパイル

Tsukuyomi は、同じソースコードから `native`・`wasm-jspi`・`wasm-cm` の各ターゲットへコンパイルできます。コードの中に `#ifdef` を散りばめるのではなく、`tky.pkg` でターゲットごとの差分を宣言的に管理します。

## 対応ターゲットの制限（`supported_targets`）

既定値は `["native", "wasm-jspi", "wasm-cm"]` です。ネイティブ環境でのみ動作するパッケージは、対応ターゲットを明示的に絞ります。

```tky.pkg
supported_targets ["native"]
```

対応していないターゲットでビルドまたは import しようとすると、`TKY-PKG-TARGET-002` エラーになります。

## ファイル単位の切替（`targets`）

公開シグネチャは共通のファイルに置き、実装ファイルだけをターゲットごとに切り替えます。

```tky.pkg
targets {
  "backend_native.tky" ["native"]
  "backend_wasm_jspi.tky" ["wasm-jspi"]
  "backend_wasm_cm.tky" ["wasm-cm"]
}
```

`targets` に記載されていないファイルは、`supported_targets` に含まれるすべてのターゲットでコンパイルされます。

## ターゲット別の依存・リンク・ホスト設定（`target <name>`）

```tky.pkg
target native {
  native_libs ["libsqlite3.a"]
  darwin_link_flags ["-framework", "Security"]
  linux_link_flags ["-lpthread"]
}
target wasm-jspi {
  js_host [
    { module = "env/host", js = "host_bridge.mjs" }
  ]
}
target wasm-cm {
  wit_plug [
    { wit = "plug.wit", component = "plug.wasm", manifest = "plug.toml" }
  ]
}
```

## ターゲット差分の確認

```sh
tky info --target native .
tky info --target wasm-jspi .
tky info --target wasm-cm .
```

> [!WARNING]
> `c_sources` は現在の LLVM バックエンドでは受け付けられません。外部の C・Rust・Go コードは、あらかじめ静的アーカイブなどへビルドしたうえで `native_libs` で指定してください。

## 次に読むページ

- [WebAssembly 概要とターゲット選択](../guides/wasm-overview.md) — `wasm-jspi` と `wasm-cm` の使い分け。
- [FFI 概要とゼロコピー Slab](../guides/ffi-overview.md) — ネイティブや JS ホストとの境界を安全に設計する。
