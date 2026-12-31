---
title: "WebAssembly 概要とターゲット選択"
description: "Tsukuyomi がサポートする 2 つの用途別 Wasm ターゲット（wasm-jspi と wasm-cm）の使い分けと link 設定を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "WebAssembly・エッジ"
groupOrder: 2
order: 1
slug: "guides/wasm-overview"
---

# WebAssembly 概要とターゲット選択

Tsukuyomi は **2 つの用途別の WebAssembly ターゲット** をサポートしています。ホスト ABI と非同期規約を必ず明示する設計のため、あいまいな `--target wasm` の指定は `TKY-WASM-001` でエラーになります。

## ターゲット比較

| ターゲット | ABI / ホスト | 出力成果物 | 主な用途 |
| --- | --- | --- | --- |
| `wasm-jspi` | JS Promise Integration + Effect TS | `.wasm`、`.mjs`、`.d.ts`（`--emit-js`） | ブラウザ、Node.js、`--target web`、`--target webext`、`--target vscode`、Cloudflare Workers |
| `wasm-cm` | WASI 0.2 Component Model | Component `.wasm`、`.wit`（`--emit-wit`）、`wac` 合成 | `wasmtime`、多言語プラグイン、隔離されたサーバ環境 |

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

> [!TIP]
> 最適化済みの Wasm を出力したい場合は `--release` を付けてビルドしてください。

## Web / Chrome 拡張向けターゲット

- `--target web`: `wasm-jspi` の出力に Effect TS を Rolldown で同梱します。
- `--target webext`（別名 `chrome-ext`）: Chrome Manifest V3 拡張機能としてパッケージ化します。
- `--target vscode`（別名 `vscode-ext`、`vsix`）: VS Code 拡張機能を `.vsix` としてパッケージ化します。

## 次に読むページ

- [`wasm-jspi` と Effect TS 連携](wasm-jspi.md) — 型付きの `.mjs` / `.d.ts` バインディングを生成する
- [`wasm-cm`（WASI 0.2・WIT・`wac`）](wasm-cm.md) — WASI コンポーネントを合成して実行する
- [Chrome 拡張機能（`webext`）](webext.md) — Manifest V3 拡張機能をビルドする
- [VS Code 拡張機能（`vscode`）](vscode.md) — `.vsix` パッケージをオフラインでビルドする
