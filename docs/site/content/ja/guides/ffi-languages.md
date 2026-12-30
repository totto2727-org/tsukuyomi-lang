---
title: "各言語ブリッジ（C・Rust・Go・Swift・Kotlin・TS）"
description: "C・Rust・Go・Swift・Kotlin・JS/TS ブリッジの接続手順と対応するエラー型を一覧にまとめています。"
section: "実践ガイド"
sectionOrder: 3
group: "システム・FFI 連携"
groupOrder: 4
order: 2
slug: "guides/ffi-languages"
---

# 各言語ブリッジ（C・Rust・Go・Swift・Kotlin・TS）

Tsukuyomi は Native と WebAssembly の両方にわたり、6 言語向けのファーストパーティブリッジを備えています。

| 言語 | 組み込みエラー型 | リンク / 連携方法 |
| --- | --- | --- |
| C | *(独自エラー・ラッパー)* | 事前ビルドしたアーカイブを `native_libs` でリンク + `--emit-header` |
| Rust | *(独自エラー・ラッパー)* | `staticlib` を `native_libs` でリンク |
| Go | `GoError` | `tky lang go archive` + `std/go_bridge` |
| Swift | `SwiftBridgeError` | macOS / iOS ネイティブブリッジ + `darwin_link_flags` |
| Kotlin | `KotlinBridgeError` | Android ネイティブブリッジ |
| TypeScript / JS | `TsEvalError` | `target wasm-jspi { js_host [...] }` + `--emit-js` |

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

## LLVM IR の確認

ネイティブ ABI 境界を調査したり最適化したりするときは、ツールチェーンから LLVM IR をそのまま出力できます。

```sh
tky lang llvm emit .
tky build --emit-llvm --llvm-ir-format ll .
```

## 次に読むページ

- [単体・スナップショット・PBT テスト](testing.md) — テストの書き方と高速な反復実行
- [Oracle テスト・Mutation Testing・Sanitizer](oracles-and-sanitizers.md) — ASan / TSan で外部境界のメモリ安全性を確認する
