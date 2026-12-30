---
title: "Chrome 拡張機能（webext）"
description: "tky new --webext、std/webext、--target webext（別名 chrome-ext）を使って Manifest V3 拡張機能を作る手順を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "WebAssembly・エッジ"
groupOrder: 2
order: 4
slug: "guides/webext"
---

# Chrome 拡張機能（`webext`）

`std/webext` を使えば、WebAssembly（`wasm-jspi`）で型安全な Chrome Manifest V3 拡張機能を開発できます。

## 新規プロジェクト作成

```sh
tky new --webext my_extension
cd my_extension
```

## ビルド手順

`TKY_STD_DIR` にコンパイラの `toolchain/std` の絶対パスを設定してからビルドします。

```sh
tky app build --target webext
```

`--target webext` を受け付けるコマンドでは、別名の `chrome-ext` も指定できます。

## Chrome への読み込み

1. `chrome://extensions` を開きます。
2. **デベロッパーモード** を有効にします。
3. **パッケージ化されていない拡張機能を読み込む** をクリックし、`manifest.json` が出力されたディレクトリを選択します。

## サンプル

`examples/webext_demo/` に、background / content script / assets を備えた MV3 構成のサンプルがあります。

## 次に読むページ

- [Cloudflare Workers](cloudflare-workers.md) — `tky platform cf` でエッジへデプロイする
- [UI アーキテクチャ（`std/ui`）](ui-architecture.md) — ポップアップや設定画面を Signal で組み立てる
