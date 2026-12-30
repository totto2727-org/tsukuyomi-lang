---
title: "エディタ・IDE 設定"
description: "VS Code 拡張・tky lsp・tky ide を設定し、定義ジャンプ・ホバー・インレイヒント・IR 差分を活用する手順。"
section: "はじめに"
sectionOrder: 1
group: ""
groupOrder: 0
order: 3
slug: "getting-started/editor-setup"
---

# エディタ・IDE 設定

Tsukuyomi には、stdio で通信する LSP サーバー（`tky lsp`）、スクリプトやターミナルから同じ解析インデックスを引ける `tky ide` コマンド、そして公式 VS Code 拡張（`projects/vscode/`）が同梱されています。

## VS Code 拡張

VS Code 拡張は `.tky` / `.tkyx` / `tky.mod` / `tky.pkg` の各ファイルを認識し、TextMate 文法（`syntaxes/tsukuyomi.tmLanguage.json`）によるシンタックスハイライトと、stdio 経由の `tky lsp` 連携に対応しています。

リポジトリからビルドする場合は次の手順を実行します。

```sh
cd projects/vscode
npm install
npm run compile
```

`tky` が `PATH` に含まれていない環境では、拡張機能の設定画面から `tky` バイナリのパスを指定してください。

## 任意のエディタから `tky lsp` を起動する

Neovim・Helix・Zed・Emacs など、LSP に対応したエディタからならそのまま起動できます。

```sh
tky lsp
```

リアルタイム診断やホバー（エラー集合 `! [E]` や必要な Capability `with { R }` を含む型表示）に加え、定義ジャンプ・参照検索・リネーム・アウトライン表示・フォーマット・インレイヒントを利用できます。

## スクリプトから使うコード解析（`tky ide`）

CI スクリプトやエージェント、ターミナル作業から同じ解析インデックスを参照したい場合は `tky ide` を使います。

| サブコマンド | 用途 |
| --- | --- |
| `tky ide peek-def` | シンボルの定義位置を取得して表示 |
| `tky ide find-references` | モジュール内の参照箇所を一覧表示 |
| `tky ide hover` | 推論された型・エラー集合・Capability を表示 |
| `tky ide hints` | 型や Effect 推論のインレイヒントを確認 |
| `tky ide outline` | ファイルやパッケージの宣言一覧を表示 |
| `tky ide doc` | シンボルのインラインドキュメントを参照 |
| `tky ide rename` | モジュール横断の安全なリネームを計画・実行 |
| `tky ide workspace-symbols` | モジュール全体のシンボルを検索 |
| `tky ide analyze` | 対象を指定した解析と診断を実行 |
| `tky ide codelens` | 実行可能なテストと証明レンズを一覧表示 |
| `tky ide ir` / `ir-diff` | Lower 済み IR の確認と最適化前後の差分比較 |

実行例:

```sh
tky ide hover main.tky:12:5
tky ide outline .
tky ide ir --release .
```

## 診断コードの解説（`tky explain`）

`tky check` が `TKY-PROVE-001` や `TKY-LINT-016` といったコードを出したら、`tky explain` で背景と修正方法を確認できます。

```sh
tky explain TKY-PROVE-001
tky explain TKY-LINT-016
```

## 次に読むページ

- [5 分ツアー](tour.md) — 式・パターンマッチ・型付き Effect の書き心地を短時間で確かめる。
- [診断コード・属性リファレンス](../reference/diagnostics.md) — 主な診断ファミリーと属性の一覧。
