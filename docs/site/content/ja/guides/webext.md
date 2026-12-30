---
title: "Chrome 拡張機能（webext）"
description: "tky new --webext、std/webext、--target webext（別名 chrome-ext）で Manifest V3 拡張を構築します。"
section: "実践ガイド"
sectionOrder: 3
group: "WebAssembly・エッジ"
groupOrder: 2
order: 4
slug: "guides/webext"
---

# Chrome 拡張機能（`webext`）

`std/webext` は実装済みであり、型安全な Chrome Manifest V3 拡張機能を WebAssembly（`wasm-jspi`）で構築できます。

## 新規プロジェクト作成

```sh
tky new --webext my_extension
cd my_extension
```

## ビルド手順

`TKY_STD_DIR` にコンパイラの `toolchain/std` 絶対パスを設定してビルドします。

```sh
tky app build --target webext
```

`--target webext` を受け付けるコマンドでは別名 `chrome-ext` も利用できます。

## Chrome への読み込み

1. `chrome://extensions` を開く。
2. **デベロッパーモード** を有効化。
3. **パッケージ化されていない拡張機能を読み込む** から `manifest.json` 出力ディレクトリを選択。

## サンプル

`examples/webext_demo/` に background / content script / assets を備えた MV3 構成があります。

## 次に読むページ

- [Cloudflare Workers](cloudflare-workers.md) — `tky platform cf` でエッジへデプロイする。
- [UI アーキテクチャ（`std/ui`）](ui-architecture.md) — ポップアップや設定画面を Signal で構築する。
