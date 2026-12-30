---
title: "FFI 概要とゼロコピー Slab"
description: "unsafe ブロックを使わずに外部呼び出しを Ffi Capability 境界へ閉じ込め、64 バイト整列の Slab でデータをコピーせずに受け渡す方法を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "システム・FFI 連携"
groupOrder: 4
order: 1
slug: "guides/ffi-overview"
---

# FFI 概要とゼロコピー `Slab`

Tsukuyomi のソースコードには `unsafe` ブロックがありません。既存の C / Rust / Go / Swift / Kotlin / JS・TS ライブラリを呼び出すときは、明示的な `foreign` 宣言を使い、`Ffi` Capability の境界内に閉じ込めます。

## 選択的リンクと安全性

- `with { Ffi }` やドメイン別の `capability` / `layer` の内側に隔離すれば、純粋なパッケージから外部呼び出しを完全に排除できます。
- 依存グラフ上で実際に使われているブリッジランタイムだけがリンクされます。

## 64 バイト整列バッファ（`Slab Int`）

`std/slab` の `Slab Int` は 64 バイト整列のバッファ（`IBSL v1`）で、大規模な数値データを言語境界の間でコピーせずに共有できます。

```tky
pub fn slabLength : Slab Int -> Int
pub fn slabLength s = @slab.len s
```

JS/Wasm 境界では使い終えたら `.release()` を呼び出し、`liveAllocations() === 0n` を保ってください。

## ヘッダー・バインディング出力

```sh
tky build --emit-header .
tky build --emit-go .
tky build --emit-bindings .
tky build --emit-link-args .
```

> [!WARNING]
> `c_sources` は現在の LLVM バックエンドでは受け付けません。外部コードはあらかじめ静的アーカイブやオブジェクトファイルへコンパイルし、`tky.pkg` の `target native { native_libs [...] }` に指定してください。

## よくある落とし穴

- 同期 FFI 呼び出しには 2〜10 ms の閾値でストール監視が入ります。時間のかかる処理は `@fiber.blocking` へ逃がしてください。
- 外部ライブラリから返されたスタックメモリ上のポインタは保持しないでください。

## 次に読むページ

- [各言語ブリッジ（C・Rust・Go・Swift・Kotlin・TS）](ffi-languages.md) — 言語ごとの接続設定
- [ターゲット別条件コンパイル](../language/target-compilation.md) — `native_libs` / `js_host` の設定例
