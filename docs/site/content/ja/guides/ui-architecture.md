---
title: "UI アーキテクチャ（std/ui）"
description: "Signal・ReactiveScope・comptime @ui.view により、Web・Desktop・Mobile・TUI・Canvas・SVG 向け UI を VDOM なしで構成する仕組みを解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "UI・マルチターゲットアプリ"
groupOrder: 3
order: 1
slug: "guides/ui-architecture"
---

# UI アーキテクチャ（`std/ui`）

Tsukuyomi の UI フレームワークは、細粒度リアクティブ（`Signal` / `Computed` / `ReactiveScope`）とコンパイル時の静的ビュー抽出（`comptime @ui.view`）を組み合わせた、VDOM を使わない設計です。

## リークを防ぐリアクティブスコープ

すべての購読関係は整数 ID で `ReactiveScope` に紐付けます。`@ui.disposeScope` を呼ぶと循環参照が断ち切られ、Perceus RC が確実に解放できるためメモリリークを防げます。

```tky,ignore
pub fn counterView : @ui.ReactiveScope -> @ui.ReadSignal Int -> @ui.TemplatePlan
pub fn counterView scope countSig =
  @ui.view (\count ->
    @ui.column [
      @ui.text "Tsukuyomi Counter",
      @ui.text (@int.toString count)
    ]) scope countSig
```

`@ui.view` 内で静的な構造を抽出できない動的な記述は、ランタイムへフォールバックさせずにコンパイルエラーとして検出されます。

## ターゲット別レンダラー

| パッケージ | 対象環境 |
| --- | --- |
| `std/ui_web` | 1 パス SSR HTML（`renderDocument`）、Strict-CSP 対応テーマ、Wasm アイランド（`boot.mjs`） |
| `std/ui_desktop` | ネイティブデスクトップ（`examples/pokedex_app` の AppKit Swift 連携など） |
| `std/ui_mobile` | iOS / Android のネイティブホスト |
| `std/ui_tui` / `std/ui_term` | ターミナル UI |
| `std/ui_canvas` / `std/ui/svg` | 2D Canvas 描画命令（`CanvasOp`）、`LayerOffscreen`、サニタイズ済み SVG |
| `std/ui_media` | メディアの再生と入出力 |
| `std/ui_test` | ヘッドレスで再現可能な UI テスト |

## 組み込みトークンとコンテンツ処理

デザイントークン（`@ui.defaultTokens` / `@ui.darkTokens`）、Markdown パーサ（`@ui.parseMarkdownWithToc`）、サニタイズ済み HTML レンダリング（`@ui.htmlDoc`）を標準ライブラリに含んでいます。このドキュメントサイトも `std/ui` と `std/ui_web` で生成しています。

## 次に読むページ

- [ヘッドレスコンポーネントとリッチ UI](ui-components.md) — 再利用可能なウィジェット群
- [パッケージング・ホットリロード・署名](app-packaging.md) — 開発ループと配布フロー
