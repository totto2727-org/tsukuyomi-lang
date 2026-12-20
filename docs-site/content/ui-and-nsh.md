---
title: "UI フレームワーク (std/ui) & NSH"
description: "細粒度 Signal、静的 TemplatePlan、compiler/tailwind、std/ui_base、Web/Desktop/Mobile/TUI、署名・OTA・アイコン生成。"
section: "ターゲット & 実行環境"
order: 10
slug: "ui-and-nsh"
---

# UI フレームワーク (`std/ui`) & NSH

Tsukuyomi の UI スタック（`std/ui*`、`compiler/ui_plan`、`compiler/tailwind`、`compiler/app_cli`）は、`longbridge/nsh`（`v0.6.0`）と `effect-ui-plugins` の設計に着想を得た **ゼロ VDOM・細粒度リアクティブ・ゼロ WebView** のマルチターゲット UI 基盤です。

## 細粒度リアクティブコア（`std/ui`） {#reactive}

`std/ui`（`@ui`）は Signal / Computed / Effect / Scope による等価性カットオフとネストした `batch` 重複排除を提供します。

- `createScope` / `withScope` / `disposeScope`（`onCleanup` を厳密 LIFO 実行）
- `createSignal` / `get` / `set` / `update` / `peek` / `readOnly`
- `createComputed` / `computedGet`（値が変化したときのみ依存先へ伝播）
- `createEffect` / `batch` / `untrack`
- `makeProgram`（`init` / `update` / `view` / `subscriptions` の Elm/TEA 型ライフサイクル）
- 中央レジストリ不要の拡張機構 `defineNative` / `native`

## 静的 `TemplatePlan` と `view` コンパイラローワリング {#template-plan}

VDOM 差分計算の代わりに、UI ツリーの骨格を静的 `TemplatePlan` として一度だけ構築し、動的な箇所だけをスロットバインディングとして更新します。

| スロット種別 | 用途 |
| --- | --- |
| `BindText` | テキストノードのリーフ更新 |
| `BindProp` / `BindAttrSignal` / `BindIntSignal` | 属性・プロパティのリーフ更新 |
| `BindStyle` | 単一スタイルプロパティのリーフ更新 |
| `BindShow` | 条件タグ変化時のみサブツリーを差し替え |
| `BindMatch` | ADT バリアント変化時のみサブツリーを差し替え |
| `BindKeyedEach` | キーに基づく行の再利用・アンマウント |
| `BindVirtualList` | `onLayout` 実測高さで自動補正する仮想リスト |
| `BindLazy` | バージョン Signal 変化時のみ再構築 |

`compiler/ui_plan` は通常の `view : Model -> @ui.UiNode` 関数から `TemplatePlan` を自動抽出し、`_build/ui_plan/<view>.plan.json` サイドカーを出力できます。

```tky
pub fn view : AppModel -> @ui.UiNode
pub fn view model =
  @ui.uiColumn (@array.fromList [
    @ui.nodeWithProp "role" "heading" (@ui.uiText model.title),
    if model.showBanner then @ui.uiText "banner-on" else @ui.uiText "banner-off",
    @ui.keyedEach model.items (\item -> item) (\item -> @ui.uiText item)
  ])
```

## `compiler/tailwind` と `std/ui_base` {#tailwind}

`compiler/tailwind` は 1 つの Tailwind クラス文字列から次の 2 系統を同時生成するビルド時デュアルコンパイラです。

1. **Strict-CSP 外部 Web CSS**: レスポンシブ（`sm:` / `md:` / `lg:`）、状態（`hover:` / `focus:` / `active:` / `disabled:`）、`dark:` バリアントをエスケープ・重複排除して出力（`style=` 属性不使用）
2. **ネイティブ 30-int Taffy Slab `LayoutStyle`**: `crates/tky-ui-layout-bridge`（`DioxusLabs/taffy v0.15.1`）へゼロコピーで渡す Flexbox/Grid レイアウト値

`std/ui_base` は再利用可能な基本コンポーネント群（`layout.tky`、`controls.tky`、`collections.tky`、`overlays.tky`、`focus.tky`）を提供します。

## マルチターゲットバックエンド一覧 {#targets-ui}

| パッケージ | 対象 | 特徴 |
| --- | --- | --- |
| `std/ui_web` | Web / SSR / SSG | `renderTemplateToHtml`（1 パス・ゼロ Signal SSR）、`WebDomStateLayer`（`Slab` Int バッチ更新）、`WebSsrStateLayer` |
| `std/ui_desktop` | macOS / Linux | ネイティブデスクトップコマンド出力（**ゼロ WebView**） |
| `std/ui_mobile` | iOS / Android | ネイティブモバイルコマンド出力（**ゼロ WebView**） |
| `std/ui_tui` | ターミナル | Taffy Flex/Grid + ANSI 差分描画 + キーボード / SGR マウス入力 |
| `std/ui_media` | SVG / PNG / Video | SVG 出力、Rust PNG エンコード（IHDR/IDAT/IEND）、インクリメンタル `VideoScene` |
| `std/ui_test` | ヘッドレス検証 | `TestDriverLayer`、`byTestId`、`click`、`typeText`、`toHaveText`、スナップショット |

> [!TIP]
> 本ドキュメントサイト自身も `std/ui` + `std/ui_web` の `renderTemplateToHtml` で全ページを 1 パス SSR 生成しています。

## パッケージング・署名・OTA・アイコン（`compiler/app_cli`） {#app-cli}

`tky package` と `tky dev` は `compiler/app_cli` を通じて配布バンドルを構築します。

- `targets.tky`・`manifest.tky`・`packager.tky` — macOS / Linux / iOS / Android / Web / TUI / headless バンドル計画と出力
- `sign.tky`・`crypto_util.tky`・`apple.tky`・`android.tky`・`linux_pkg.tky` — コード署名・プロビジョニング・各 OS パッケージ形式・OTA 更新マニフェスト対応
- `web_bundler.tky` — Strict-CSP 静的 Web バンドリング
- `icons.tky` — Lanczos3 アプリアイコンリサイザー（`tky-ui-layout-bridge`）
- `dev_watcher.tky` — ファイル変更検知（アセットのみリロード／フルリビルド判定）
