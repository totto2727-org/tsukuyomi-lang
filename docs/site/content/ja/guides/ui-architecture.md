---
title: "UI アーキテクチャ（std/ui）"
description: "Signal・ReactiveScope・comptime @ui.view により Web / Desktop / Mobile / TUI / Canvas / SVG をゼロ VDOM で統一構築します。"
section: "実践ガイド"
sectionOrder: 3
group: "UI・マルチターゲットアプリ"
groupOrder: 3
order: 1
slug: "guides/ui-architecture"
---

# UI アーキテクチャ（`std/ui`）

Tsukuyomi の UI フレームワークは、細粒度リアクティブ（`Signal` / `Computed` / `ReactiveScope`）とコンパイル時静的ビュー抽出（`comptime @ui.view`）による **ゼロ VDOM** 設計です。

## リークゼロのリアクティブスコープ

すべての購読関係は整数 ID で `ReactiveScope` に紐付けられ、`@ui.disposeScope` で循環参照を断ち切って Perceus RC が確実に解放します。

```tky,ignore
pub fn counterView : @ui.ReactiveScope -> @ui.ReadSignal Int -> @ui.TemplatePlan
pub fn counterView scope countSig =
  @ui.view (\count ->
    @ui.column [
      @ui.text "Tsukuyomi Counter",
      @ui.text (@int.toString count)
    ]) scope countSig
```

`@ui.view` 内で静的骨格を抽出できない動的结构は、ランタイムフォールバックせずコンパイルエラーとして検出されます。

## ターゲット別レンダラー

| パッケージ | 対象環境 |
| --- | --- |
| `std/ui_web` | 1 パス SSR HTML（`renderDocument`）、Strict-CSP テーマ、Wasm アイランド（`boot.mjs`） |
| `std/ui_desktop` | ネイティブデスクトップ（`examples/pokedex_app` の AppKit Swift 連携など） |
| `std/ui_mobile` | iOS / Android ネイティブホスト |
| `std/ui_tui` / `std/ui_term` | ターミナル UI |
| `std/ui_canvas` / `std/ui/svg` | 2D Canvas ワイヤー命令（`CanvasOp`）、`LayerOffscreen`、サニタイズ済み SVG |
| `std/ui_media` | メディア再生・入出力 |
| `std/ui_test` | ヘッドレス決定的 UI テスト |

## 組み込みトークンとコンテンツ処理

`@ui.defaultTokens` / `@ui.darkTokens` のデザイントークン、Markdown パーサ（`@ui.parseMarkdownWithToc`）、サニタイズ済み HTML レンダリング（`@ui.htmlDoc`）を標準装備しています（本ドキュメントサイト自身も `std/ui` + `std/ui_web` で生成されています）。

## 次に読むページ

- [ヘッドレスコンポーネント（`std/ui_base` / `ui_plot` / `ui_editor` / `ui_term`）](ui-components.md) — 再利用可能なウィジェット群。
- [パッケージング・ホットリロード・署名](app-packaging.md) — 開発ループと配布フロー。
