---
title: "インストール"
description: "Nix Flake で Tsukuyomi (tky) を導入し、用途に合わせて tky / tky-cf / tky-web と overlays.tky を使い分ける手順。"
section: "はじめに"
sectionOrder: 1
group: ""
groupOrder: 0
order: 1
slug: "getting-started/installation"
---

# インストール

このページでは、Nix Flake を使って Tsukuyomi ツールチェーン（`tky` と `tkyx`）を導入する手順を説明します。ネイティブ開発・Cloudflare Workers・Web 開発のそれぞれに適したパッケージの選び方もまとめています。

## 前提条件とパッケージ構成

Tsukuyomi は [Nix Flakes](https://nixos.org/manual/nix/stable/command-ref/new-cli/nix3-flake.html) を通じて、環境を再現しやすい自己完結型のツールチェーンを配布しています。用途に合わない依存が混入するのを防ぐため、`default` パッケージはあえて用意していません。次の 3 つから目的に合った出力を指定してください。

| Flake 出力 | 同梱ツール | 主な用途 |
| --- | --- | --- |
| `#tky` | `tky`, `tkyx`, `hermetic-llvm-noclang 23.1.8`, `wasmtime`, `wasm-tools`, `wac-cli`, `fslc`/`fslc-lsp` 5.5.0, `fsl-testgen` 0.2.1, `fsl-testgen-target-tky`, `ael` | CLI アプリ、LLVM ネイティブバイナリ、`wasm-cm`、形式検証 |
| `#tky-cf` | `#tky` 一式 + `cf` 1.4.0, `miniflare`, `workerd`, `nodejs` | Cloudflare Workers（Build Output v1）のビルドとローカルエッジ開発 |
| `#tky-web` | `#tky` 一式 + `rolldown`, `effect` 4.1.5, `nodejs` | ブラウザアプリ、`wasm-jspi` による JS/TS バンドル、Chrome 拡張機能 |

> [!NOTE]
> ネイティブコンパイルは同梱の `hermetic-llvm 23.1.8` で完結するため、ホスト側の C コンパイラは不要です。

## `nix profile` で導入する

まずはコアツールチェーンをユーザープロファイルにインストールします。

```sh
nix profile install github:totto2727-org/tsukuyomi-lang#tky
tky --version
tkyx --help
```

インストールせずに試したい場合は `nix run` が便利です。

```sh
nix run github:totto2727-org/tsukuyomi-lang#tky -- --help
```

Cloudflare Workers やブラウザ向けの開発では、`#tky` の代わりに `#tky-cf` や `#tky-web` を指定してください。

```sh
nix profile install github:totto2727-org/tsukuyomi-lang#tky-cf
# または
nix profile install github:totto2727-org/tsukuyomi-lang#tky-web
```

## プロジェクトの `flake.nix` に組み込む

プロジェクトの `flake.nix` で `overlays.tky` を読み込んでおくと、チームメンバーや CI とまったく同じコンパイラ・LLVM バージョンに揃えられます。

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    tsukuyomi.url = "github:totto2727-org/tsukuyomi-lang";
  };

  outputs = { nixpkgs, tsukuyomi, ... }:
    let
      system = "aarch64-darwin"; # または "x86_64-linux", "x86_64-darwin", "aarch64-linux"
      pkgs = import nixpkgs {
        inherit system;
        overlays = [ tsukuyomi.overlays.tky ];
      };
    in {
      devShells.${system}.default = pkgs.mkShell {
        packages = [ pkgs.tky pkgs.tky-web ];
      };
    };
}
```

## 動作確認とシェル補完

シェル補完を設定し、宣言的 CLI スキーマが出力されることを確認します。

```sh
tky shell-completion zsh > "${fpath[1]}/_tky"
tky --schema | head -n 20
```

> [!TIP]
> Nix を使わない環境向けのスタンドアロンバイナリはまだ配布していません。WebAssembly 版のブートストラップシードは、関連配布の `tsukuyomi-wasm`（`https://tsukuyomi-wasm.totto2727.dev`）から取得できます。

## よくある落とし穴

- 指定するリポジトリは `github:totto2727-org/tsukuyomi-lang` です。末尾の `-lang` を落とさないよう注意してください。
- `#default` は定義されていないため、`#tky`・`#tky-cf`・`#tky-web` のいずれかを指定してください。
- `tsukuyomi-lang` 本体を開発するときは `nix develop` に入り、`dev.tkyx` や検証ツールに `PATH` を通した状態で作業します。

## 次に読むページ

- [クイックスタート](quickstart.md) — プロジェクトの作成から実行・検査・テストまでを一通り試す。
- [エディタ・IDE 設定](editor-setup.md) — `tky lsp` と VS Code 拡張を導入する。
