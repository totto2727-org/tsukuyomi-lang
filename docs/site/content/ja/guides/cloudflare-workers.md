---
title: "Cloudflare Workers"
description: "tky platform cf、Build Output Specification v1、miniflare/workerd、cf CLI を使って Cloudflare Workers へビルド・デプロイする方法を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "WebAssembly・エッジ"
groupOrder: 2
order: 5
slug: "guides/cloudflare-workers"
---

# Cloudflare Workers

Tsukuyomi では `tky platform cf` から **Build Output Specification v1**（`.cloudflare/output/v1/`）を出力し、ローカルでは `miniflare` / `workerd` で動かし、デプロイには **`cf` CLI** を使います。

## エッジ開発バンドルの導入

```sh
nix profile install github:totto2727-org/tsukuyomi-lang#tky-cf
```

`#tky-cf` には `tky`、`cf`、`miniflare`、`workerd`、`nodejs` が含まれています。

## コマンド一覧

| コマンド | 動作 |
| --- | --- |
| `tky platform cf build` | Worker と静的アセットを `.cloudflare/output/v1/` へ出力する |
| `tky platform cf dev` | `miniflare` / `workerd` 上でローカル実行する |
| `tky platform cf resources` | `std/cloudflare` で宣言した KV / R2 / D1 / DO バインディングを確認する |

## `cf deploy --prebuilt` で検証・デプロイする

まずドライランで出力ツリーを検証します。

```sh
cf deploy --prebuilt --dry-run
```

`cf auth login` を済ませたら、そのままデプロイできます。

```sh
cf deploy --prebuilt
```

## 次に読むページ

- [UI アーキテクチャ（`std/ui`）](ui-architecture.md) — `std/ui_web` による SSR とアイランド配信
- [パッケージング・ホットリロード・署名](app-packaging.md) — Desktop / Mobile / TUI / OTA 配信
