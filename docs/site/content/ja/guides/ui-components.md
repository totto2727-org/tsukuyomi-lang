---
title: "ヘッドレスコンポーネントとリッチ UI"
description: "std/ui_base のアクセシブルな部品と、std/ui_canvas・ui_plot・ui_editor・ui_term の使い方を紹介します。"
section: "実践ガイド"
sectionOrder: 3
group: "UI・マルチターゲットアプリ"
groupOrder: 3
order: 2
slug: "guides/ui-components"
---

# ヘッドレスコンポーネントとリッチ UI

`std/ui` の基本ノードに加えて、DOM やネイティブツールキットに依存しないヘッドレス部品と、用途別の専門 UI パッケージが用意されています。

## コンポーネントパッケージ一覧

| パッケージ | 主な機能 |
| --- | --- |
| `std/ui_base` | アクセシブルなヘッドレス状態機械（ダイアログ、メニュー、タブ、選択） |
| `std/ui_base_core` | `ui_base` が共有する純粋な状態遷移カーネル |
| `std/ui_markup` | `UiNode` 上の宣言的マークアップヘルパー |
| `std/ui_canvas` | 2D 描画コマンドとオフスクリーン描画 |
| `std/ui_plot` | チャート、軸、スケール、科学プロット |
| `std/ui_editor` | エディタ向けのカーソル・選択管理と `std/highlight` 連携 |
| `std/ui_term` | ターミナル向けのセルバッファとレイアウト |

## アクセシビリティと検証

`std/ui` にはキーボード操作・フォーカス管理・オーバーレイ配置・選択状態のためのヘッドレスヘルパーがあります。`std/ui_test` を使えば、ブラウザやウィンドウを起動せずに操作テストを実行できます。

## 次に読むページ

- [パッケージング・ホットリロード・署名](app-packaging.md) — `std/hot_reload` と `tky app` / `tky sign`
- [標準ライブラリ一覧](../reference/stdlib.md) — UI パッケージ一覧
