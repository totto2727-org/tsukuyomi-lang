---
title: "Cloudflare Workers"
description: "tky platform cf と Build Output Specification v1、miniflare/workerd、cf CLI を使って Cloudflare Workers へビルド・配信します。"
section: "実践ガイド"
sectionOrder: 3
group: "WebAssembly・エッジ"
groupOrder: 2
order: 5
slug: "guides/cloudflare-workers"
---

# Cloudflare Workers

Tsukuyomi は `wrangler` や `vp` を使わず、`tky platform cf` から **Build Output Specification v1**（`.cloudflare/output/v1/`）を出力し、`miniflare` / `workerd` でローカル実行、ピン留めされた **`cf` CLI** でデプロイします。

## エッジ開発バンドルの導入

```sh
nix profile install github:totto2727-org/tsukuyomi-lang#tky-cf
```

`#tky-cf` には `tky`、`cf` 1.4.0、`miniflare`、`workerd`、`nodejs` が同梱されます。

## コマンド一覧

| コマンド | 動作 |
| --- | --- |
| `tky platform cf build` | Worker と静的アセットを `.cloudflare/output/v1/` へ出力 |
| `tky platform cf dev` | `miniflare` / `workerd` 上でローカル実行 |
| `tky platform cf resources` | `std/cloudflare` で宣言された KV/R2/D1/DO バインディングを確認 |

## `cf deploy --prebuilt` で検証・配信する

まずはドライランで出力ツリーを検証します。

```sh
cf deploy --prebuilt --dry-run
```

`cf auth login` 後にデプロイします。

```sh
cf deploy --prebuilt
```

## 実運用の例

このドキュメントサイト（`docs/site/`）自身も、`tsukuyomi-docs` という Assets-only Build Output v1 Worker として `https://tsukuyomi.totto2727.dev`（`notFoundHandling: "404-page"`）で配信されています。

## 次に読むページ

- [UI アーキテクチャ（`std/ui`）](ui-architecture.md) — `std/ui_web` による 1 パス SSR とアイランド配信。
- [パッケージング・ホットリロード・署名](app-packaging.md) — Desktop / Mobile / TUI / OTA 配信。
