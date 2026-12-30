---
title: "wasm-jspi と Effect-TS 連携"
description: "effect@4.1.5 連携の .mjs / .d.ts を生成し、同期関数は高速な素の値・非同期関数は Effect<A, E, R> として JS/TS から呼び出します。"
section: "実践ガイド"
sectionOrder: 3
group: "WebAssembly・エッジ"
groupOrder: 2
order: 2
slug: "guides/wasm-jspi"
---

# `wasm-jspi` と Effect-TS 連携

`wasm-jspi` ターゲットは、WebAssembly JSPI と `effect@4.1.5` を使って Tsukuyomi を現代的な JS/TS スタックへ接続します。

## JS/TS バインディングの生成

```sh
tky build --target wasm-jspi --emit-js --release .
# ブラウザ向けに Rolldown で Effect を同梱する場合:
tky build --target web --emit-js --release .
```

生成物:

- `<name>.wasm` — 最適化済み WebAssembly モジュール
- `<name>.mjs` — ES モジュールローダー（`loadModule`, `loadModuleSync`, `fn`, `effects`, `liveAllocations`）
- `<name>.d.ts` — `deriving (Schema)` の型やエラー・ケーパビリティを反映した TypeScript 型定義

## 同期関数と Effect 関数の分離

- **純粋／同期関数（`fn.*`）**: 素の JS 値、`Option`、`Result` をオーバーヘッドなしで返します。
- **Effect / 非同期関数（`effects.*`）**: `effect@4.1.5` の `Effect<A, E, R>` を返します。

## JS 境界でのゼロリーク検証

```js
import { Effect, loadModule } from "./_build/wasm/app.mjs";

const mod = await Effect.runPromise(loadModule());
const score = mod.fn.searchScore("tky", "tky", "", "", "");
console.log("score:", score, "liveAllocations:", mod.liveAllocations());
```

JS 側へ渡った不透明ハンドル（`Slab` 等）は使用後に `.release()` を呼び、テストで `mod.liveAllocations() === 0n` を確認します。

## 関連デモ

- `examples/wasm_jspi_demo`: TypeScript 型検査（`verify_types.mts`）付きマルチパッケージ例。
- `docs/site/search/`: 本ドキュメントサイト自身が使う 100 KiB gzip 未満の検索アイランド。

## 次に読むページ

- [`wasm-cm`（WASI 0.2・WIT・`wac`）](wasm-cm.md) — 標準 WASI コンポーネントへビルドする。
- [Cloudflare Workers](cloudflare-workers.md) — エッジ環境へデプロイする。
