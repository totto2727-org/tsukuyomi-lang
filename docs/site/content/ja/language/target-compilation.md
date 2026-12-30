---
title: "ターゲット別条件コンパイル"
description: "supported_targets・targets・target <name> ブロックを使って Native / wasm-jspi / wasm-cm の実装を分離します。"
section: "言語ガイド"
sectionOrder: 2
group: "モジュールとパッケージ"
groupOrder: 3
order: 3
slug: "language/target-compilation"
---

# ターゲット別条件コンパイル

Tsukuyomi は `native`・`wasm-jspi`・`wasm-cm` の各ターゲットへ同一言語からコンパイルします。ソースコード内に `#ifdef` を散らすのではなく、`tky.pkg` で宣言的に分岐します。

## 対応ターゲットの制限（`supported_targets`）

既定は `["native", "wasm-jspi", "wasm-cm"]` です。ネイティブ限定パッケージは明示的に制限します。

```tky.pkg
supported_targets ["native"]
```

非対応ターゲットでビルド・import しようとすると `TKY-PKG-TARGET-002` で即座に失敗します。

## ファイル単位の切替（`targets`）

公開シグネチャを共通ファイルに置き、実装ファイルだけを切り替えます。

```tky.pkg
targets {
  "backend_native.tky" ["native"]
  "backend_wasm_jspi.tky" ["wasm-jspi"]
  "backend_wasm_cm.tky" ["wasm-cm"]
}
```

`targets` に書かれていないファイルは `supported_targets` 全体でコンパイルされます。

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
> `c_sources` は現行 LLVM バックエンドで明示的に拒否されます。外部 C/Rust/Go コードは静的アーカイブ等にビルドして `native_libs` で渡してください。

## 次に読むページ

- [WebAssembly 概要とターゲット選択](../guides/wasm-overview.md) — `wasm-jspi` と `wasm-cm` の使い分け。
- [FFI 概要と `Slab`](../guides/ffi-overview.md) — ネイティブ／JS ホスト境界の安全な設計。
