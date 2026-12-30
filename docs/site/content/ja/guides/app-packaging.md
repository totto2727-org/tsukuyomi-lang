---
title: "パッケージング・ホットリロード・署名"
description: "tky app によるマルチターゲット配布、std/hot_reload と --emit-shared による高速開発ループ、tky sign による署名検証を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "UI・マルチターゲットアプリ"
groupOrder: 3
order: 3
slug: "guides/app-packaging"
---

# パッケージング・ホットリロード・署名

`tky app`・`std/hot_reload`・`tky sign` を組み合わせると、開発中のホットリロードから各プラットフォーム向けパッケージ化、署名・検証、OTA 更新まで一貫して扱えます。

## `tky app` サブコマンド

| コマンド | 用途 |
| --- | --- |
| `tky app targets` | 設定済みターゲットの確認 |
| `tky app manifest` | プラットフォーム別マニフェスト生成・検査 |
| `tky app icons` | アイコン群の自動生成 |
| `tky app dev` | ホットリロード付き開発サーバ起動 |
| `tky app build` | リリースバンドル生成 |
| `tky app ota generate` / `verify` | OTA 更新パッケージ生成と検証 |

## ホスト境界ホットリロード（`std/hot_reload`）

- **Web（`wasm-jspi`）**: `/__tky_hmr` エンドポイント経由でモジュールを差し替えます。
- **Native**: `tky build --emit-shared` で `.dylib` / `.so` を生成し、`dlopen` 境界で安全に更新します。

## 署名と検証（`tky sign`）

| コマンド | 用途 |
| --- | --- |
| `tky sign keygen` | 署名鍵ペアの生成 |
| `tky sign certify` | 鍵証明書の発行 |
| `tky sign artifact` | バイナリ / Wasm / OTA の署名 |
| `tky sign verify` | 署名と証明書チェーンの検証 |
| `tky sign revoke` | 失効情報の記録 |

## 次に読むページ

- [FFI 概要と `Slab`](ffi-overview.md) — C・Rust・Go・Swift・Kotlin・JS との安全な連携。
- [CLI リファレンス](../reference/cli.md) — `tky app` / `tky sign` の全オプション。
