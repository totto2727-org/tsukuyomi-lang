---
title: "WebAssembly 概要とターゲット選択"
description: "Tsukuyomi の 2 つの明示的 Wasm ターゲット（wasm-jspi と wasm-cm）の使い分けと link 設定を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "WebAssembly・エッジ"
groupOrder: 2
order: 1
slug: "guides/wasm-overview"
---

# WebAssembly 概要とターゲット選択

Tsukuyomi は **2 つの明示的な WebAssembly ターゲット** をサポートしています。曖昧な `--target wasm` は `TKY-WASM-001` で拒否され、ホスト ABI と非同期規約を必ず明示する設計です。

## ターゲット比較

| ターゲット | ABI / ホスト | 出力成果物 | 主な用途 |
| --- | --- | --- | --- |
| `wasm-jspi` | JS Promise Integration + `effect@4.1.5` | `.wasm`, `.mjs`, `.d.ts`（`--emit-js`） | ブラウザ、Node.js、`--target web`、`--target webext`、Cloudflare Workers |
| `wasm-cm` | WASI 0.2 Component Model | Component `.wasm`, `.wit`（`--emit-wit`）、`wac` 合成 | `wasmtime`、多言語プラグイン、隔離サーバ実行 |

## `tky.pkg` の `link` 設定

```tky.pkg
link {
  wasm-jspi {
    emit_js true
  }
  wasm-cm {
    emit_wit true
  }
}
```

> [!WARNING]
> `binaryen`（`wasm-opt`）による外部後処理オプションは撤廃済みです。最適化済み Wasm は `--release` で直接出力してください。

## Web / Chrome 拡張向けターゲット

- `--target web`: `wasm-jspi` に `effect@4.1.5` を Rolldown 同梱（本サイトの検索アイランドもこの構成です）。
- `--target webext`（別名 `chrome-ext`）: Chrome Manifest V3 拡張機能をパッケージ化します。

## 次に読むページ

- [`wasm-jspi` と Effect-TS 連携](wasm-jspi.md) — 型付き `.mjs` / `.d.ts` バインディングを生成する。
- [`wasm-cm`（WASI 0.2・WIT・`wac`）](wasm-cm.md) — WASI コンポーネントを合成・実行する。
- [Chrome 拡張機能（`webext`）](webext.md) — Manifest V3 拡張をビルドする。
