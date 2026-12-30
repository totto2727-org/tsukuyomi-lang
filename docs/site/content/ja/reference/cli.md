---
title: "CLI リファレンス"
description: "tky 全 24 トップレベルコマンド、グローバルフラグ、および tkyx スクリプトランナーの網羅リファレンス。"
section: "リファレンス"
sectionOrder: 4
group: ""
groupOrder: 0
order: 1
slug: "reference/cli"
---

# CLI リファレンス

Tsukuyomi v0.3.0 は **全 24 個のトップレベル `tky` コマンド**（`tky --schema` で機械可読出力可能）と単一ファイル実行器 `tkyx` を提供します。

## グローバルオプション

| フラグ | 説明 |
| --- | --- |
| `-C`, `--directory <dir>` | 実行前に作業ディレクトリを移動 |
| `--target-dir <dir>` | 出力ディレクトリ（既定 `_build`） |
| `--output-json`, `--json` | 構造化 JSON 出力 |
| `-q`, `--quiet` | 不要な出力を抑制 |
| `-v`, `--verbose` | 詳細ログを出力 |
| `--dry-run` | ファイル変更や外部実行を行わずに計画表示 |
| `-j`, `--jobs <n>` | 並列ジョブ数（`0` = 自動） |
| `--deny-warn` | 警告をエラー扱い |
| `--frozen` | ロックファイル／依存関係変更を禁止 |
| `--schema` | 宣言的 CLI JSON スキーマを出力して終了 |

## 日常・コア開発（10 コマンド）

| コマンド | 概要・主なフラグ |
| --- | --- |
| `tky new` | 新規プロジェクト作成（`--app`, `--lib`, `--ui`, `--webext`, `--force`） |
| `tky init` | 既存ディレクトリ初期化（`--app`, `--lib`, `--ui`, `--webext`, `--force`） |
| `tky build` | Native/Wasm ビルド（`--target`, `--triple`, `--release`, `--no-lto`, `--no-cache`, `--emit-header`, `--emit-js`, `--emit-wit`, `--emit-go`, `--emit-shared`, `--emit-llvm`, `--llvm-ir-format ll\|bc`, `--emit-bindings`, `--emit-link-args`, `--out-dir`, `--sanitize address\|thread`, `--build-stats`, `--timings`, `-o`） |
| `tky run` | ビルドと実行（`--target`, `--invoke`, `--release`, `--no-lto`, `--sanitize`, `--timings`, `-- <args>`） |
| `tky check` | 整形・型・Effect・証明・lint・プラグイン一括検査（`--fix`, `--target`, `--no-fmt`, `--no-lint`, `--no-plugins`, `--timings`） |
| `tky fmt` | `.tky` 自動整形（`--check`） |
| `tky test` | 単体・スナップショット・PBT・契約合成・ベンチ・変異・サニタイザ（`--e2e`, `--all`, `--bench`, `-k`/`--filter`, `--timeout-ms`, `--mutate`, `--max-mutants`, `--fail-fast`, `--enable-coverage`, `--gen`, `--no-sync`, `--check-sync`, `--pbt-runs`, `-u`/`--update-snapshots`, `--snapshot-upload`, `--record`, `--save-local`, `--save-remote`, `--prev`, `--compare-mode significant\|strict`, `--strict`, `--sanitize address\|thread`, `--report-md`） |
| `tky compare` | RunStore 統計比較（3 層 Mann-Whitney U 判定） |
| `tky prove` | `*.fsl` モデルと契約の検証（`--no-sync`, `--check-sync`, `--init-fsl`） |
| `tky clean` | キャッシュ削除（`--global-cache`, `--plugin-cache`, `--all`, `--prune`, `--max-size-mb`, `--max-age-days`） |

## コード知能・ドキュメント・補完（7 コマンド）

| コマンド | サブコマンド / 概要 |
| --- | --- |
| `tky lsp` | stdio LSP サーバ起動 |
| `tky ide` | `peek-def`, `find-references`, `hints`, `hover`, `rename`, `outline`, `doc`, `workspace-symbols`, `analyze`, `codelens`, `gen-symbols`, `ir`, `ir-diff` |
| `tky info` | `.tkyi` インタフェース情報・ターゲット差分出力 |
| `tky explain` | `TKY-*` 診断コードと属性の解説 |
| `tky coverage` | `analyze`, `report`, `clean` |
| `tky doc` | `build`, `dev` — API HTML / `.tkyi` / 検索インデックス / FSL SVG 生成 |
| `tky shell-completion` | `bash`, `zsh`, `fish`, `pwsh`, `elvish` 補完生成 |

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

## 単一ファイルスクリプト実行器

- **`tkyx`**: `.tkyx` スクリプトを直接実行します（`#!/usr/bin/env tkyx`）。

## 次に読むページ

- [マニフェストリファレンス](manifest.md) — `tky.mod` / `tky.pkg` の全ディレクティブ。
- [標準ライブラリ一覧](stdlib.md) — 全 123 パッケージ機能別マップ。
