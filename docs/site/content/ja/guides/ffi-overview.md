---
title: "FFI 概要とゼロコピー Slab"
description: "unsafe ゼロのまま Ffi ケーパビリティ境界に外部呼び出しを閉じ込め、64B 整列 Slab でゼロコピー連携を行います。"
section: "実践ガイド"
sectionOrder: 3
group: "システム・FFI 連携"
groupOrder: 4
order: 1
slug: "guides/ffi-overview"
---

# FFI 概要とゼロコピー `Slab`

Tsukuyomi のソースコードには `unsafe` ブロックがありません。既存の C / Rust / Go / Swift / Kotlin / JS・TS ライブラリを呼び出す際は、明示的な `foreign` 宣言と `Ffi` ケーパビリティ境界に閉じ込めます。

## 選択的リンクと安全性

- `with { Ffi }` またはドメイン別 `capability` / `layer` の背後に隔離することで、純粋パッケージから外部呼び出しを完全に排除できます。
- 依存グラフで実際に使われたブリッジランタイムのみがリンクされます。

## ゼロコピーバッファ（`Slab Int`）

`std/slab` の `Slab Int` は 64 バイト整列のバッファ（`IBSL v1`）で、大規模数値データを言語境界間でコピーせず共有できます。

```tky
pub fn slabLength : Slab Int -> Int
pub fn slabLength s = @slab.len s
```

JS/Wasm 境界では使用後に `.release()` を呼び、`liveAllocations() === 0n` を維持してください。

## ヘッダー・バインディング出力

```sh
tky build --emit-header .
tky build --emit-go .
tky build --emit-bindings .
tky build --emit-link-args .
```

> [!WARNING]
> `c_sources` は現行 LLVM バックエンドで拒否されます。外部コードは静的アーカイブ／オブジェクトへコンパイルし、`tky.pkg` の `target native { native_libs [...] }` で指定してください。

## よくある落とし穴

- 同期 FFI 呼び出しには 2〜10 ms 閾値のストール監視があります。長時間処理は `@fiber.blocking` でオフロードしてください。
- 外部側から返されたスタックメモリへのポインタを保持しないでください。

## 次に読むページ

- [各言語ブリッジ（C / Rust / Go / Swift / Kotlin / TS）](ffi-languages.md) — 言語別の接続設定。
- [ターゲット別条件コンパイル](../language/target-compilation.md) — `native_libs` / `js_host` の設定例。
