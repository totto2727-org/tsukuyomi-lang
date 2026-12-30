---
title: "wasm-jspi と Effect TS 連携"
description: "effect@4.1.5 向けの .mjs / .d.ts を生成し、同期関数は素の JS 値、非同期関数は Effect<A, E, R> として JS/TS から呼び出す手順を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "WebAssembly・エッジ"
groupOrder: 2
order: 2
slug: "guides/wasm-jspi"
---

# `wasm-jspi` と Effect TS 連携

`wasm-jspi` ターゲットでは、WebAssembly JSPI と `effect@4.1.5` を通じて Tsukuyomi のモジュールを JS/TS アプリケーションと接続できます。

## JS/TS バインディングの生成

```sh
tky build --target wasm-jspi --emit-js --release .
# ブラウザ向けに Rolldown で Effect を同梱する場合:
tky build --target web --emit-js --release .
```

生成されるファイルは次のとおりです。

- `<name>.wasm` — 最適化済みの WebAssembly モジュール
- `<name>.mjs` — ES モジュールローダー（`loadModule`、`loadModuleSync`、`fn`、`effects`、`liveAllocations`）
- `<name>.d.ts` — `deriving (Schema)` で自動生成した型や、エラー・Capability を反映した TypeScript 型定義

## 同期関数と Effect 関数の分離

- **純粋・同期関数（`fn.*`）**: 余計な変換を挟まず、素の JS 値や `Option`、`Result` をそのまま返します。
- **Effect・非同期関数（`effects.*`）**: `effect@4.1.5` の `Effect<A, E, R>` を返します。

## JS 境界でのメモリリーク検証

```js
import { Effect, loadModule } from "./_build/wasm/app.mjs";

const mod = await Effect.runPromise(loadModule());
const score = mod.fn.searchScore("tky", "tky", "", "", "");
console.log("score:", score, "liveAllocations:", mod.liveAllocations());
```

JS 側へ渡された不透明ハンドル（`Slab` など）は、使い終えたら `.release()` を呼び出してください。テストでは `mod.liveAllocations() === 0n` になることを検証します。

## 関連デモ

- `examples/wasm_jspi_demo`: TypeScript 型検査（`verify_types.mts`）を含むマルチパッケージ例
- `docs/site/search/`: このドキュメントサイトで使われている 100 KiB gzip 未満の検索アイランド

## 次に読むページ

- [`wasm-cm`（WASI 0.2・WIT・`wac`）](wasm-cm.md) — 標準の WASI コンポーネントへビルドする
- [Cloudflare Workers](cloudflare-workers.md) — エッジ環境へデプロイする
