---
title: "クイックスタート & CLI"
description: "Nix による最短インストール、tky new からのプロジェクト作成、run / check / test / build の基本フロー。"
section: "はじめに"
order: 2
slug: "getting-started"
---

# クイックスタート & CLI

Nix を使って `tky` と `tkyx` を導入し、最初のプロジェクトを作成・検査・テスト・ビルドする最短手順です。

## Nix でインストール {#install-nix}

用途に合わせて `nix profile install`・`nix run`・`flake.nix` の `devShell` から選べます。

### プロファイルへ恒久インストール

```sh
nix profile install github:totto2727-org/tsukuyomi#tky
tky --version
tkyx --version
```

### インストールせずに 1 回実行

```sh
nix run github:totto2727-org/tsukuyomi#tky -- --help
nix run github:totto2727-org/tsukuyomi#tkyx -- ./hello.tkyx
```

### プロジェクトの `flake.nix`（`devShell`）で固定

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    tsukuyomi.url = "github:totto2727-org/tsukuyomi";
  };

  outputs = { nixpkgs, tsukuyomi, ... }:
    let
      system = "aarch64-darwin"; # または x86_64-linux / aarch64-linux
      pkgs = import nixpkgs {
        inherit system;
        overlays = [ tsukuyomi.overlays.tky ];
      };
    in {
      devShells.${system}.default = pkgs.mkShell {
        packages = [ pkgs.tky ]; # Cloudflare は pkgs.tky-cf、Web バンドルは pkgs.tky-web
      };
    };
}
```

```sh
nix develop
```

## 最初のプロジェクト作成（`tky new`） {#first-project}

アプリ（`--app`）、ライブラリ（`--lib`）、UI アプリ（`--ui`）のテンプレートからひな形を生成できます。

```sh
tky new --app hello_tky
cd hello_tky
```

生成される最小構成は次の 3 ファイルです。

```text
hello_tky/
├── tky.mod      # モジュール名・バージョン
├── tky.pkg      # パッケージ単位のインポート・リンク設定
└── main.tky     # エントリポイント
```

### `tky.mod`

```tky
module "hello_tky"
version "0.1.0"
```

1 つのモジュールに複数の `is_main true` パッケージを置けます。たとえば、`cmd/server` と `cmd/client` がある場合、`tky run cmd/client` はクライアントとその依存先だけをビルドして実行します。

`tky build .`、`tky run .`、`tky lang c emit . out.c` で使うパッケージは、`tky.mod` にモジュールルートからの相対パスで指定します。

```tky
default_main "cmd/server"
```

候補が複数あり、`default_main` が未指定の場合、コマンドは候補を列挙して終了します。`tky check .` と `tky test .` は既定の指定にかかわらず、モジュール全体を対象にします。

### `tky.pkg`

```tky
is_main true
import {
  "std/core" as @core
  "std/option" as @option
  "std/result" as @result
  "std/json" as @json
}
```

### `main.tky`

```tky
pub fn greet : String -> String
pub fn greet name = "こんにちは、" ++ name ++ "!"

pub fn main () =
  @io.println (greet "Tsukuyomi")
```

## 基本ワークフロー（5 ステップ） {#workflow}

仕様から実装まで次の 5 ステップで進めます（状態機械を持たない純粋関数は **`1 -> 4 -> 5`**）。

```sh
# 1. .tky に型・契約・todo / todo "reason" を書いて型検査
tky check .

# 2. 状態機械が必要なら tky fsl init で新規作成し、既存 *.fsl の TKY-SYNC を自動同期（tky fsl sync と共通、CI は --no-sync）
tky fsl init my_stateful_pkg
tky prove .

# 3. action / invariant / reachable を記述して fslc で検証
fslc check ./order_lifecycle.fsl
fslc verify --engine explicit --deadlock error --vacuity error ./order_lifecycle.fsl

# 4. 2 ファイル分離の @oracle スイートを同期（*_fsl_oracle_test.tky は上書き、*_fsl_adapter_test.tky は初回のみ）
tky fsl test sync .

# 5. todo を実装に置き換え、整形・検証・テスト・ビルドを実行（where/requires/ensures はビルドキャッシュへ自動合成・--pbt-runs 32）
tky check --fix .
tky prove --no-sync .
tky test --no-sync .
tky run .
tky build --release .
tky build --target wasm-jspi --emit-js .
```

```text
こんにちは、Tsukuyomi!
```

> [!WARNING]
> `todo` / `todo "reason"` が残ったコードは開発ビルドでは警告（`TKY-TODO-001`）と実行時トラップになりますが、`tky build --release` ではネイティブ・Wasm ともビルドエラー（`TKY-TODO-001`）で失敗します。

## ファイル命名規約 {#conventions}

同一ディレクトリ内の `.tky` ファイルは 1 つのパッケージとして結合され、テストファイルは接尾辞で自動的に区別されます。

| パターン | 役割 |
| --- | --- |
| `*.tky` | パッケージ本体ソース |
| `*_test.tky` | ブラックボックステスト（公開 API 経由で `@<パッケージ末尾名>` として参照） |
| `*_wbtest.tky` | ホワイトボックステスト（非公開シンボルを参照可能） |
| `*.fsl` | 隣接する FSL 5 形式仕様（`tky prove` で `TKY-SYNC` 自動同期、`--no-sync` で CI 検査） |

## バックエンドとターゲットの選び方 {#backends}

ネイティブビルドでは開発時もリリース時も C11 を使います。ブラウザやエッジ環境向けには 3 種類の Wasm ターゲットを選べます。

```sh
# 高速開発ビルド（既定）
tky build --backend c .

# リリース最適化（C11 -O3、ThinLTO）
tky build --backend c --release .

# WebAssembly（同期・非同期 JSPI / Component Model）
tky build --target wasm-jspi --emit-js .
tky build --target wasm-cm --emit-wit .
```

| 指定 | 出力 | 主な用途 |
| --- | --- | --- |
| `--backend c` | ネイティブ実行ファイル | 日常の開発・テスト |
| `--backend c --release` | 最適化済みネイティブバイナリ | 本番配布・`--emit-header` |
| `--target wasm-jspi` | 同期・非同期対応 Wasm + `.mjs` / `.d.ts` | ブラウザ / Node / Workers |
| `--target wasm-cm` | Component Model + `.wit` | Wasmtime / 多言語ホスト連携 |

開発ビルドとテストは `-O0 -DTKY_RT_STATS=1` で実行し、依存パッケージのオブジェクトを再利用します。テスト固有のコードは通常のビルドから分離します。リリース時はパッケージごとにコンパイルし、ThinLTO でリンクします。`tky build --release --single-c .` は `--no-cache` と同じく、単一の C ファイルを LTO なしでコンパイルします。

Linux でホスト向けにビルド・テストするときは、最終リンクに mold を使います。Nix 以外では `ld.mold` を PATH に追加するか、`CC="clang -fuse-ld=lld"` などでリンカーを指定してください。macOS では Apple の既定リンカーを使います。

> [!TIP]
> 全 CLI サブコマンド（`ide`、`bench`、`info`、`explain`、`coverage`、`doc`、`work`、`db`、`platform cf`、`app`、`lang`、`sign`、`tkyx`）は [`.tkyx` スクリプトと CLI リファレンス](tkyx-scripts.md) にまとめています。
