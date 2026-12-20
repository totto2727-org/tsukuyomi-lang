---
title: "クイックスタート & CLI"
description: "コールドブートストラップ、tky.mod / tky.pkg の書き方、tky CLI サブコマンドとキャッシュ設定。"
section: "はじめに"
order: 2
slug: "getting-started"
---

# クイックスタート & CLI

Tsukuyomi のビルド、パッケージ構成、主要 CLI サブコマンド、ビルドキャッシュ、およびバックエンド切り替えの手順をまとめます。

## コールドブートストラップ {#bootstrap}

Git 履歴上のアーカイブ済み Stage 0 コンパイラ（タグ `stage0-rust-bootstrap`、`7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3`）からネイティブバイナリ `_build/bin/tky` とセルフホスト Wasm コンパイラ `_build/wasm/tky.wasm` を生成できます。

```sh
# 1. Stage 0 -> Stage 1 -> Stage 2 == Stage 3 をビルド
./scripts/bootstrap.sh

# 2. 検証・E2E テストスイート全体を実行
./scripts/test.sh
```

セルフホスト Wasm コンパイラの成果物ファイル名は全経路で **`tky.wasm`** に統一されています。

| 配置経路 | パス |
| --- | --- |
| ローカルビルド出力 | `_build/wasm/tky.wasm` |
| Nix パッケージ出力 | `$out/share/tsukuyomi/wasm/tky.wasm` |
| バージョン付き配布 URL | `/v/<version>/tky.wasm` |

## ワークスペース構成（`tky.mod` と `tky.pkg`） {#manifests}

モジュールルートに `tky.mod` を置き、各パッケージディレクトリに `tky.pkg` を置きます。

### `tky.mod`

```tky
module "my_app"
version "0.1.0"
```

### `tky.pkg`

```tky
is_main true
import {
  "std/core" as @core
  "std/option" as @option
  "std/result" as @result
  "std/json" as @json
  "my_app/domain" as @domain
}
```

`tky.pkg` には、C/Rust ネイティブ依存やターゲット別リンク設定（`link { ... }`）も記述できます。詳しくは [WebAssembly ターゲット](wasm-targets.md#pkg-link) と [多言語 FFI と IBSL v1](foreign-ffi.md) を参照してください。

### ファイル命名規約

| パターン | 用途 |
| --- | --- |
| `*.tky` | パッケージ本体ソース（同一ディレクトリ内は同一パッケージとして結合） |
| `*_wbtest.tky` | ホワイトボックステスト（非公開シンボルを参照可能、`ModeTest` 時のみ読み込み） |
| `*_test.tky` | ブラックボックステスト（パッケージ自身を `@<末尾名>` として公開 API 経由で検証） |

> [!NOTE]
> `std/*` パッケージはコンパイラの `compiler/pkg` が自動検出し、未使用の関数・パッケージは MIR DCE で最終バイナリから自動除去されます。

## CLI リファレンス {#cli}

```text
tky <check|prove|build|package|run|dev|test|lsp|emit-c> [options] [dir] [-o <out>]
```

| サブコマンド | 説明 | 主なフラグ |
| --- | --- | --- |
| `check` | パッケージ探索・型/Effect 検査・Wasm 制約検査を実行（コード生成なし） | `--target` |
| `prove` | `where`/`requires`/`ensures` の LIA 証明と `flow` の FSL 5 検証を実行 | `<dir>` |
| `build` | ネイティブまたは Wasm 成果物をビルド | `--target`, `--backend`, `--emit-header`, `--no-cache`, `--build-stats`, `-o` |
| `run` | ビルド後に即座に実行（`--` 以降はアプリ引数として転送） | `--target`, `--backend`, `--no-cache`, `--build-stats` |
| `package` | アプリ配布バンドル（macOS/Linux/iOS/Android/Web/TUI/headless）を生成 | `--target`, `--backend`, `--no-cache` |
| `dev` | ファイル変更を監視して再パッケージングを実行 | `--target`, `--backend`, `--once`, `--interval-ms` |
| `test` | `*_test.tky` と `*_wbtest.tky` を実行し Perceus RC リークを検査 | `--target` |
| `lsp` | 純粋 `.tky` 製 JSON-RPC 2.0 stdio Language Server を起動 | なし |
| `emit-c` | 厳格 C11（`-Wall -Wextra -Werror=unused-*`）コードを出力 | `<dir> <out.c>` |

## よく使うコマンド例 {#examples}

```sh
# コンパイラと標準ライブラリの全テスト
./_build/bin/tky test .

# マルチコア M:N ファイバ実行（C11 バックエンド / Cranelift バックエンド）
TKY_WORKERS=4 ./_build/bin/tky run examples/parallel_demo
TKY_WORKERS=4 ./_build/bin/tky run --backend cranelift examples/parallel_demo

# 形式検証（契約 + FSL 5 flow）
./_build/bin/tky prove examples/advanced_demo

# ビルド統計 JSON の出力とキャッシュ無効化
./_build/bin/tky build --build-stats examples/schema_demo
./_build/bin/tky build --no-cache examples/schema_demo

# WebAssembly ビルドと JSPI 実行
./_build/bin/tky run --target wasm-jspi examples/wasm_jspi_demo

# 埋め込み expo/ibex による Node 不要の foreign ts 実行
./_build/bin/tky run examples/ibex_sideload_demo

# Language Server の起動
./_build/bin/tky lsp
```

> [!TIP]
> 編集ループ中は C コンパイルを伴わない `./_build/bin/tky check <dir>` を回すと高速に型・Effect・未使用コードエラーを検出できます。

## バックエンド選択 {#backends}

| `--backend` / `--target` | 生成経路 | 用途 |
| --- | --- | --- |
| `--backend c`（既定） | C11 → `clang -O2` + `libtky_rt.a` | 最大の最適化・`foreign c/rust/ts/swift/kotlin` 全対応 |
| `--backend cranelift` | MIR JSON → `tky-cranelift-emit` → ネイティブ `.o` | 高速コンパイル・C コンパイラ依存低減 |
| `--target wasm-core` | 直接 Wasm バイナリエンコード（ゼロ LLVM） | 同期 Wasm モジュール（必要時のみ一時 `--asyncify`） |
| `--target wasm-jspi` | 直接 Wasm + V8 JSPI + `effect@4.1.5` ラッパー | ブラウザ / Node / Workers での非同期ファイバ実行 |
| `--target wasm-cm` | Canonical ABI + Component Model バイナリ | WIT 連携・Wasmtime 等のコンポーネントホスト実行 |

ビルド後の環境変数 `TKY_RT_INCLUDE_DIR`、`TKY_RT_LIB_PATH`、`TKY_STD_DIR`、`TKY_CRANELIFT_EMIT_BIN`、`TKY_NODE` でツールチェーンやランタイムの参照先を上書きできます。
