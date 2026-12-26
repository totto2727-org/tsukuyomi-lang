---
title: "UI フレームワーク (std/ui) & アプリ"
description: "必須 comptime @ui.view、@ui.markdown、細粒度 Signal、Tailwind トークン、マルチプラットフォーム std/ui_*、tky app / tky sign。"
section: "ターゲット & 実行環境"
order: 10
slug: "ui-and-apps"
---

# UI フレームワーク (`std/ui`) & アプリ

`std/ui` と `std/ui_*` は、仮想 DOM を使わずに静的骨格＋細粒度 Signal 更新で Web・Desktop・Mobile・TUI を単一コードから構築する UI 基盤です。

## 必須 `comptime` の `@ui.view` {#comptime-view}

`@ui.view` は `comptime @quote.Expr` を受け取り、ビューの静的骨格をコンパイル時に確定します。静的に解析できない式は実行時まで先送りせず、コンパイルエラーになります。

```tky
pub fn demoView : @ui.ReactiveScope -> @ui.ReadSignal { count : Int, title : String } -> @ui.TemplatePlan
pub fn demoView scope modelSig =
  @ui.view (\m ->
    @ui.uiColumn (@array.fromList [
      @ui.uiText m.title,
      @ui.uiText (@int.toString m.count)
    ])) scope modelSig
```

## Signal・Computed・Scope {#reactive}

値の変化時だけ依存するリーフを更新するリアクティブプリミティブと、LIFO クリーンアップ付きの `ReactiveScope` を備えています。

```tky
let scope = @ui.createScope ()
let count = @ui.createSignal scope 0
let doubled = @ui.createComputed scope (\() -> @ui.get count * 2)
let _ = @ui.batch scope (\() ->
  let _ = @ui.set count 2
  @ui.update count (\n -> n + 1)
)
let _ = @test.assertEq (@ui.computedGet doubled) 6
```

アプリ全体のライフサイクルは `init` / `update` / `view` / `subscriptions` を渡す `@ui.makeProgram` で組み立てます。

## XSS 安全な `@ui.markdown` と `@ui.markdownHtml` {#markdown}

標準で生 HTML のエスケープと URL スキームの許可リスト検査を行い、外部リンクには `rel="noopener noreferrer"` を付与します。

```tky
let md = "# お知らせ\n\n[公式サイト](https://example.com) と [ブロック](javascript:alert(1))"
let tree = @ui.markdown md
let html = @ui.markdownHtml md
let _ = (tree, html)
```

## Tailwind トークンと `std/ui_base` {#tailwind}

1 つの Tailwind ユーティリティ文字列から、CSP 準拠の外部 Web CSS とネイティブ Flex/Grid レイアウト値（`LayoutStyle`）の双方を同時生成します。ボタンやフォーム、オーバーレイ、フォーカス制御などの基本部品は `std/ui_base` に揃っています。

```tky
let classes = @array.fromList [
  "flex", "items-center", "justify-between", "gap-3", "text-sm", "font-medium"
]
let _ = classes
```

## マルチプラットフォーム `std/ui_*` {#targets-ui}

| パッケージ | 対象 | 特徴 |
| --- | --- | --- |
| `std/ui_web` | Web / SSR / SSG | `renderTemplateToHtml`（1 パス SSR）、バッチ DOM 更新 |
| `std/ui_desktop` | macOS / Linux | ネイティブデスクトップ描画 |
| `std/ui_mobile` | iOS / Android | ネイティブモバイル描画 |
| `std/ui_tui` | ターミナル | ANSI 差分描画・キーボード / マウス入力 |
| `std/ui_media` | SVG / PNG / Video | SVG 出力・PNG エンコード・動画シーン |
| `std/ui_test` | ヘッドレス検証 | `byTestId`・`click`・`typeText`・`toHaveText` |

```sh
tky run examples/ui_showcase_demo
```

## `tky app` と `tky sign` {#app-cli}

ターゲット一覧の確認、開発時ウォッチビルド、配布バンドル・アイコン・OTA マニフェストの作成（`tky app build|dev|manifest|targets|icons|ota`）と署名・検証・失効（`tky sign keygen|certify|artifact|verify|revoke`）まで同じ CLI から実行できます。

```sh
# 対応ターゲットと解決済みマニフェストを確認
tky app targets
tky app manifest examples/pokedex_app

# 変更監視ループ（1 回だけ実行する場合は --once）
tky app dev --target web --once examples/pokedex_app

# 配布バンドルの生成
tky app build --target web examples/pokedex_app
tky app build --target macos examples/pokedex_app

# 署名・検証・OTA マニフェスト
tky sign keygen release
tky sign artifact --app-id dev.example.app --pkg-version 0.1.0 --release-secret release.sec
tky app ota generate --app-id dev.example.app --manifest ota.json --out-sig ota.sig
```

> [!TIP]
> 本ドキュメントサイト自身も `std/ui` の `MarkdownBlock`・`TemplatePlan` と `std/ui_web` の `renderTemplateToHtml` で生成されています。
