---
title: "wasm-cm（WASI 0.2・WIT・wac）"
description: "WASI 0.2 コンポーネントのビルド、WIT 出力、wac によるプラグイン合成、wasmtime での実行方法を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "WebAssembly・エッジ"
groupOrder: 2
order: 3
slug: "guides/wasm-cm"
---

# `wasm-cm`（WASI 0.2・WIT・`wac`）

標準化された WASI 0.2 ホスト、マルチテナントの隔離環境、多言語コンポーネントの合成をターゲットにする場合は `wasm-cm` を選びます。

## ビルドと WIT 出力

```sh
tky build --target wasm-cm --emit-wit --release .
```

`#tky` パッケージには `wasm-tools`・`wac-cli`・`wasmtime` が同梱されているため、追加ツールをインストールせずにすぐ試せます。

## `wasmtime` での関数実行

```sh
tky run --target wasm-cm --invoke 'greet("tsukuyomi")' .
```

## 外部コンポーネントの合成（`wit_plug`）

```tky.pkg
target wasm-cm {
  wit_plug [
    { wit = "plug.wit", component = "plug.wasm", manifest = "plug.toml" }
  ]
}
```

ビルド時に WIT インターフェースの整合性を検査し、`wac` でコンポーネントを合成します。

## リポジトリ内のデモ

- `examples/wasm_cm_demo/minimal_pure_app`: 純粋な計算コンポーネント
- `examples/wasm_cm_demo/core_sync_app`: 同期 WASI コンポーネント
- `examples/wasm_cm_demo/async_jspi_app`: 非同期コンポーネント連携

## 次に読むページ

- [Chrome 拡張機能（`webext`）](webext.md) — `std/webext` で Manifest V3 拡張機能を作る
- [Cloudflare Workers](cloudflare-workers.md) — `workerd` と Build Output v1 でエッジ配信する
