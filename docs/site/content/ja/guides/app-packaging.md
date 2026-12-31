---
title: "パッケージング・ホットリロード・署名"
description: "tky app によるマルチターゲット配布、std/hot_reload と --emit-shared を使った高速な開発ループ、tky sign による署名検証を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "UI・マルチターゲットアプリ"
groupOrder: 3
order: 3
slug: "guides/app-packaging"
---

# パッケージング・ホットリロード・署名

`tky app`・`std/hot_reload`・`tky sign` を組み合わせると、開発時のホットリロードから各プラットフォーム向けのパッケージ化、署名と検証、OTA 更新までをひとつのツールチェーンで扱えます。

## `tky app` サブコマンド

| コマンド | 用途 |
| --- | --- |
| `tky app targets` | 設定済みのターゲットを確認する |
| `tky app manifest` | プラットフォーム別のマニフェストを生成・検査する |
| `tky app icons` | アイコン一式を自動生成する |
| `tky app dev` | ホットリロード付きの開発サーバを起動する |
| `tky app build` | ターゲット別のリリースバンドルを生成する（`web`・`webext`・`vscode`・デスクトップ・モバイル・`tui`・`headless`） |
| `tky app ota generate` / `verify` | OTA 更新パッケージの生成と検証を行う |

## ホスト境界ホットリロード（`std/hot_reload`）

- **Web（`wasm-jspi`）**: `/__tky_hmr` エンドポイント経由でモジュールを差し替えます。
- **Native**: `tky build --emit-shared` で `.dylib` / `.so` を出力し、`dlopen` 境界で安全に更新します。

## 署名と検証（`tky sign`）

| コマンド | 用途 |
| --- | --- |
| `tky sign keygen` | 署名用の鍵ペアを生成する |
| `tky sign certify` | 鍵証明書を発行する |
| `tky sign artifact` | バイナリ・Wasm・OTA パッケージに署名する |
| `tky sign verify` | 署名と証明書チェーンを検証する |
| `tky sign revoke` | 鍵の失効情報を記録する |

## 次に読むページ

- [FFI 概要とゼロコピー `Slab`](ffi-overview.md) — C・Rust・Go・Swift・Kotlin・JS との安全な連携
- [CLI リファレンス](../reference/cli.md) — `tky app` / `tky sign` の全オプション
