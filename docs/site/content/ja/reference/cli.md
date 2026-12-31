---
title: "CLI リファレンス"
description: "tky の全 24 トップレベルコマンド、グローバルフラグ、単一ファイルスクリプトランナー tkyx のリファレンス。"
section: "リファレンス"
sectionOrder: 4
group: ""
groupOrder: 0
order: 1
slug: "reference/cli"
---

# CLI リファレンス

Tsukuyomi v0.3.0 には **24 個のトップレベル `tky` コマンド**（`tky --schema` で機械可読なスキーマを出力できます）と、単一ファイルスクリプトランナーの `tkyx` が含まれています。

## グローバルオプション

| フラグ | 説明 |
| --- | --- |
| `-C`, `--directory <dir>` | 実行前に作業ディレクトリを移動 |
| `--target-dir <dir>` | プロジェクトルートからの出力先ディレクトリ（既定 `_build`） |
| `--output-json`, `--json` | 構造化 JSON 形式で出力 |
| `-q`, `--quiet` | 不要な出力を抑制 |
| `-v`, `--verbose` | 詳細な診断ログを出力 |
| `--dry-run` | ファイルを書き換えたり外部コマンドを実行したりせず、実行計画のみ表示 |
| `-j`, `--jobs <n>` | 並列ジョブ数（`0` は自動） |
| `--deny-warn` | 警告をエラーとして扱う |
| `--frozen` | ロックファイルと依存関係の変更を禁止 |
| `--schema` | 宣言的 CLI JSON スキーマを出力して終了 |

## 日常・コア開発（10 コマンド）

| コマンド | 概要・主なフラグ |
| --- | --- |
| `tky new` | 新規プロジェクトのひな形を作成（`--app`, `--lib`, `--ui`, `--webext`, `--vscode`, `--force`） |
| `tky init` | 既存ディレクトリにマニフェストを初期化（`--app`, `--lib`, `--ui`, `--webext`, `--vscode`, `--force`） |
| `tky build` | Native・Wasm 成果物のビルド（`--target`, `--triple`, `--release`, `--no-lto`, `--no-cache`, `--emit-header`, `--emit-js`, `--emit-wit`, `--emit-go`, `--emit-shared`, `--emit-llvm`, `--llvm-ir-format ll\|bc`, `--emit-bindings`, `--emit-link-args`, `--out-dir`, `--sanitize address\|thread`, `--build-stats`, `--timings`, `-o`） |
| `tky run` | ビルドして実行（`--target`, `--invoke`, `--release`, `--no-lto`, `--sanitize`, `--timings`, `-- <args>`） |
| `tky check` | 整形・型・Effect・契約証明・lint・プラグインをまとめて検査（`--fix`, `--target`, `--no-fmt`, `--no-lint`, `--no-plugins`, `--timings`） |
| `tky fmt` | `.tky` / `.tkyx` ソースの自動整形（`--check`） |
| `tky test` | 単体・スナップショット・PBT・契約合成・ベンチマーク・Mutation テスト・Sanitizer の実行（`--e2e`, `--all`, `--bench`, `-k`/`--filter`, `--timeout-ms`, `--mutate`, `--max-mutants`, `--fail-fast`, `--enable-coverage`, `--gen`, `--no-sync`, `--check-sync`, `--pbt-runs`, `-u`/`--update-snapshots`, `--snapshot-upload`, `--record`, `--save-local`, `--save-remote`, `--prev`, `--compare-mode significant\|strict`, `--strict`, `--sanitize address\|thread`, `--report-md`） |
| `tky compare` | 保存済みベースラインとのベンチマーク統計比較 |
| `tky prove` | `*.fsl` 形式モデルと契約の検証（`--no-sync`, `--check-sync`, `--init-fsl`） |
| `tky clean` | ビルド成果物とキャッシュの削除（`--global-cache`, `--plugin-cache`, `--all`, `--prune`, `--max-size-mb`, `--max-age-days`） |

## コード解析・ドキュメント・補完（7 コマンド）

| コマンド | サブコマンド / 概要 |
| --- | --- |
| `tky lsp` | stdio 通信の LSP サーバーを起動 |
| `tky ide` | `peek-def`, `find-references`, `hints`, `hover`, `rename`, `outline`, `doc`, `workspace-symbols`, `analyze`, `codelens`, `gen-symbols`, `ir`, `ir-diff` |
| `tky info` | `.tkyi` インタフェース情報とターゲット間の差分を表示 |
| `tky explain` | `TKY-*` 診断コードと属性の解説・修正方法を表示 |
| `tky coverage` | `analyze`, `report`, `clean` |
| `tky doc` | `build`, `dev` — API ドキュメント・`.tkyi`・検索インデックス・インライン FSL `<svg>` 図を生成 |
| `tky shell-completion` | `bash`, `zsh`, `fish`, `pwsh`, `elvish` 向けの補完スクリプトを生成 |

## ドメイン別名前空間（7 コマンド）

| コマンド | サブコマンド |
| --- | --- |
| `tky fsl` | `init`, `sync`, `test sync` |
| `tky work` | `init`, `use`, `sync`, `tree`, `metadata` |
| `tky platform` | `cf build`, `cf dev`, `cf resources` |
| `tky db` | `schema inspect\|diff\|apply`, `migrate diff\|lint\|apply\|status` |
| `tky lang` | `llvm emit`, `go archive` |
| `tky app` | `build`, `dev`, `manifest`, `targets`, `icons`, `ota generate\|verify` |
| `tky sign` | `keygen`, `certify`, `artifact`, `verify`, `revoke` |

## 単一ファイルスクリプトランナー

- **`tkyx`**: 単一ファイルの `.tkyx` スクリプトをそのまま実行します（shebang: `#!/usr/bin/env tkyx`）。スクリプトパスの前に `--no-cache`、`--build-stats`、`--release`、`--target <native|wasm-jspi>`、`--locked`、`--frozen`、`--offline`、`--no-lock-write`、`--lock`、`--check-lock`、`--update-lock` を指定できます。

## 次に読むページ

- [マニフェストリファレンス（tky.mod & tky.pkg）](manifest.md) — `tky.mod` / `tky.pkg` の全ディレクティブ一覧。
- [標準ライブラリ一覧](stdlib.md) — カテゴリ別に標準ライブラリを確認する。
