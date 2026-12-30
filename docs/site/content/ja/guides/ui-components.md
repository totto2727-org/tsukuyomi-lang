---
title: "ヘッドレスコンポーネントとリッチコントロール"
description: "std/ui_base のアクセシブルな部品と、std/ui_canvas・ui_plot・ui_editor・ui_term の活用法を紹介します。"
section: "実践ガイド"
sectionOrder: 3
group: "UI・マルチターゲットアプリ"
groupOrder: 3
order: 2
slug: "guides/ui-components"
---

# ヘッドレスコンポーネントとリッチコントロール

`std/ui` の基本ノードの上に、DOM やネイティブツールキットに依存しないヘッドレス部品と専門コントロール群が用意されています。

## コンポーネントパッケージ一覧

| パッケージ | 主な機能 |
| --- | --- |
| `std/ui_base` | アクセシブルなヘッドレス状態機械（ダイアログ、メニュー、タブ、選択） |
| `std/ui_base_core` | `ui_base` 共通の純粋遷移カーネル |
| `std/ui_markup` | `UiNode` 上の宣言的マークアップヘルパー |
| `std/ui_canvas` | 2D 描画コマンドとオフスクリーン描画 |
| `std/ui_plot` | チャート、軸、スケール、科学プロット |
| `std/ui_editor` | エディタ用カーソル・選択・`std/highlight` 連携 |
| `std/ui_term` | ターミナル向けセルバッファとレイアウト |

## アクセシビリティと検証

`std/ui` はキーボード操作・フォーカス管理・オーバーレイ配置・選択状態のヘッドレスヘルパーを備え、`focus_overlay.fsl` などの FSL モデルと合わせて検証されています。`std/ui_test` を使えばブラウザやウィンドウを起動せずに操作テストを実行できます。

## 関連デモ

`examples/ui_showcase_demo/`（`wasm_demo/` サブパッケージを含む）でレイアウト・トークン・ダイアログ・Canvas の実例を確認できます。

## 次に読むページ

- [パッケージング・ホットリロード・署名](app-packaging.md) — `std/hot_reload` と `tky app` / `tky sign`。
- [標準ライブラリ一覧](../reference/stdlib.md) — 全 14 UI パッケージのマップ。
