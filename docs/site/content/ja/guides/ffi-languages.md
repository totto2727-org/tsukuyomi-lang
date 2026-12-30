---
title: "各言語ブリッジ（C・Rust・Go・Swift・Kotlin・TS）"
description: "C・Rust・Go・Swift・Kotlin・JS/TS ブリッジの接続手順と対応エラー型、サンプル配置を一覧化します。"
section: "実践ガイド"
sectionOrder: 3
group: "システム・FFI 連携"
groupOrder: 4
order: 2
slug: "guides/ffi-languages"
---

# 各言語ブリッジ（C・Rust・Go・Swift・Kotlin・TS）

Tsukuyomi は Native と WebAssembly を横断して 6 言語のファーストパーティブリッジを提供します。

| 言語 | 組み込みエラー型 | リンク / 連携方法 | サンプル |
| --- | --- | --- | --- |
| C | *(独自エラー/ラッパ)* | 事前ビルド済みアーカイブを `native_libs` でリンク + `--emit-header` | `examples/advanced_demo` |
| Rust | *(独自エラー/ラッパ)* | `staticlib` を `native_libs` でリンク | `examples/advanced_demo/rust_helper` |
| Go | `GoError` | `tky lang go archive` + `std/go_bridge` | `toolchain/tests/foreign_go_demo` |
| Swift | `SwiftBridgeError` | macOS/iOS ネイティブブリッジ + `darwin_link_flags` | `examples/pokedex_app` |
| Kotlin | `KotlinBridgeError` | Android ネイティブブリッジ | `std/ui_mobile` ホスト |
| TypeScript / JS | `TsEvalError` | `target wasm-jspi { js_host [...] }` + `--emit-js` | `examples/wasm_jspi_demo` |

## Go アーカイブ生成

```sh
tky lang go archive ./go_helper
```

## JS/TS ホストモジュール（`wasm-jspi`）

```tky.pkg
target wasm-jspi {
  js_host [
    { module = "env/clock", js = "clock_host.mjs" }
  ]
}
```

## LLVM IR の直接確認

ネイティブ ABI 境界を調査・最適化する際は、ツールチェーンから直接 IR を出力できます。

```sh
tky lang llvm emit .
tky build --emit-llvm --llvm-ir-format ll .
```

## 次に読むページ

- [単体・スナップショット・PBT テスト](testing.md) — テストの書き方と高速反復。
- [決定的オラクルとサニタイザ](oracles-and-sanitizers.md) — ASan / TSan で外部境界のメモリ安全性を確認する。
