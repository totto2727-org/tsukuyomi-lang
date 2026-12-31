---
title: "VS Code 拡張機能（vscode）"
description: "tky new --vscode、std/vscode、--target vscode（別名 vscode-ext / vsix）を使って VS Code 拡張機能（.vsix）を開発・パッケージ化する手順を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "WebAssembly・エッジ"
groupOrder: 2
order: 5
slug: "guides/vscode"
---

# VS Code 拡張機能（`vscode`）

`std/vscode` を使うと、WebAssembly（`wasm-jspi`）上で動作する型安全な VS Code 拡張機能を開発できます。Effect の Layer でホスト API を注入し、`Scope` による LIFO 順のクリーンアップを VS Code の `Disposable` に対応付けます。

## 新規プロジェクトの作成

```sh
tky new --vscode my_extension
cd my_extension
```

生成されるプロジェクトには `tky.mod`、`tky.pkg`、`main.tky`、`extension.mjs`、`package.json`、および 128x128 の `icon.png` が含まれます。`npm install` を実行しなくても、そのまま `.vsix` までビルドできます。

## `.vsix` パッケージのビルド

```sh
tky app build --target vscode
```

出力先を指定したい場合は `-o dist/my_extension.vsix` のように渡します。展開済みディレクトリ（`dist/my_extension/`）とインストール用のアーカイブ（`dist/my_extension.vsix`）の両方が出力されます。`--target vscode` を受け付けるコマンド（`tky check` を含む）では、別名の `vscode-ext` と `vsix` も利用できます。

バンドラは生成された Wasm ローダを CommonJS 向けに変換し、`vscode` を外部モジュールのまま残しつつ `extension.mjs` と実行時依存関係を Rolldown でまとめます。あわせて `extension/package.json` から開発用フィールドを除き、`[Content_Types].xml` と `extension.vsixmanifest` を生成します。

## ローカルへのインストール

```sh
code --install-extension _build/packages/vscode.vsix
```

## セキュリティ設計

`std/vscode` のホストブリッジは、実行ファイルと `TKY_STD_DIR` にマシン単位のユーザー設定または環境変数で指定された絶対パスのみを受け付けます。ワークスペース内のバイナリを自動的に実行することはありません。

## 次に読むページ

- [Chrome 拡張機能（`webext`）](webext.md) — Manifest V3 ブラウザ拡張機能をパッケージ化する
- [パッケージング・ホットリロード・署名](app-packaging.md) — `tky app` のマルチターゲット構成を見る
