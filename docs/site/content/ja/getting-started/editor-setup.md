---
title: "エディタ・IDE 設定"
description: "VS Code 拡張・tky lsp・tky ide サブコマンドを設定し、補完・ホバー・インレイヒント・IR 差分を活用します。"
section: "導入ガイド"
sectionOrder: 1
group: ""
groupOrder: 0
order: 3
slug: "getting-started/editor-setup"
---

# エディタ・IDE 設定

Tsukuyomi には、stdio で動作する LSP サーバ（`tky lsp`）、スクリプトやターミナルから直接呼び出せるコード知能コマンド（`tky ide`）、および公式 VS Code 拡張（`projects/vscode/`）が同梱されています。

## VS Code 拡張

VS Code 拡張は `.tky` / `.tkyx` / `tky.mod` / `tky.pkg` を認識し、TextMate 文法（`syntaxes/tsukuyomi.tmLanguage.json`）によるハイライトと `tky lsp` 連携を提供します。

リポジトリからビルドする場合:

```sh
cd projects/vscode
npm install
npm run compile
```

`tky` が `PATH` にない環境では、拡張設定で実行ファイルパスを指定してください。

## 任意のエディタから `tky lsp` を起動する

Neovim / Helix / Zed / Emacs などの LSP クライアントから直接起動できます。

```sh
tky lsp
```

リアルタイム診断、ホバー（エラー集合 `! [E]` やケーパビリティ `with { R }` を含む型表示）、定義ジャンプ、参照検索、リネーム、アウトライン、フォーマット、インレイヒントを提供します。

## スクリプト向けコード知能（`tky ide`）

CLI や自動レビューから同じインデックスを引く場合は `tky ide` を使います。

| サブコマンド | 用途 |
| --- | --- |
| `tky ide peek-def` | シンボル定義の表示・ジャンプ先取得 |
| `tky ide find-references` | モジュール全体の参照箇所一覧 |
| `tky ide hover` | 推論型・エラー集合・ケーパビリティの表示 |
| `tky ide hints` | 推論結果のインレイヒント確認 |
| `tky ide outline` | ファイル／パッケージの宣言構造 |
| `tky ide doc` | シンボル単位のドキュメント照会 |
| `tky ide rename` | モジュール横断の安全なリネーム |
| `tky ide workspace-symbols` | ワークスペース全体のシンボル検索 |
| `tky ide analyze` | 局所解析・診断 |
| `tky ide codelens` | テスト・証明レンズ一覧 |
| `tky ide ir` / `ir-diff` | 低下後 IR の検査および差分比較 |

```sh
tky ide hover main.tky:12:5
tky ide outline .
tky ide ir --release .
```

## 診断コードの解説（`tky explain`）

`TKY-PROVE-001` や `TKY-LINT-016` のようなコードが出たら、`tky explain` で意図と修正方法を確認できます。

```sh
tky explain TKY-PROVE-001
tky explain TKY-LINT-016
```

## 次に読むページ

- [5 分ツアー](tour.md) — 式・パターンマッチ・Effect の感触を短時間で確認する。
- [診断コード・属性リファレンス](../reference/diagnostics.md) — 主要な診断ファミリーと属性一覧。
