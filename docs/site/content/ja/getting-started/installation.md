---
title: "インストール"
description: "Nix Flake を使って Tsukuyomi (tky) を導入し、用途別に tky / tky-cf / tky-web と overlays.tky を使い分けます。"
section: "導入ガイド"
sectionOrder: 1
group: ""
groupOrder: 0
order: 1
slug: "getting-started/installation"
---

# インストール

このページでは、Nix Flake を使って Tsukuyomi ツールチェーン（`tky` と `tkyx`）を導入し、ネイティブ・Cloudflare Workers・Web 開発それぞれのパッケージを選択する手順を説明します。

## 前提条件とパッケージ構成

Tsukuyomi は [Nix Flakes](https://nixos.org/manual/nix/stable/command-ref/new-cli/nix3-flake.html) で再現可能なツールチェーンを配布しています。曖昧さを避けるため `packages.<system>.default` は意図的に用意しておらず、用途別の 3 パッケージから明示的に選びます。

| Flake 出力 | 同梱ツール | 主な用途 |
| --- | --- | --- |
| `#tky` | `tky`, `tkyx`, `hermetic-llvm-noclang 23.1.8`, `wasmtime`, `wasm-tools`, `wac-cli`, `fslc`/`fslc-lsp` 5.5.0, `fsl-testgen` 0.2.1, `fsl-testgen-target-tky`, `ael` | CLI、直接 LLVM ネイティブバイナリ、`wasm-cm`、形式検証 |
| `#tky-cf` | `#tky` 一式 + `cf` 1.4.0, `miniflare`, `workerd`, `nodejs` | Cloudflare Workers Build Output v1 ビルド・ローカル開発 |
| `#tky-web` | `#tky` 一式 + `rolldown`, `effect` 4.1.5, `nodejs` | ブラウザアプリ、`wasm-jspi` JS/TS バンドル、Chrome 拡張 |

> [!NOTE]
> ネイティブコンパイルは同梱の `hermetic-llvm 23.1.8` で完結し、ホストの C コンパイラは不要です。

## `nix profile` で導入する

コアツールチェーンをインストールします。

```sh
nix profile install github:totto2727-org/tsukuyomi-lang#tky
tky --version
tkyx --help
```

インストールせずに試す場合は `nix run` を使います。

```sh
nix run github:totto2727-org/tsukuyomi-lang#tky -- --help
```

Cloudflare Workers や Web 向けには `#tky-cf` または `#tky-web` を指定します。

```sh
nix profile install github:totto2727-org/tsukuyomi-lang#tky-cf
# または
nix profile install github:totto2727-org/tsukuyomi-lang#tky-web
```

## プロジェクトの `flake.nix` に組み込む

`overlays.tky` を使うと、チームメンバーと CI が同じコンパイラと LLVM バージョンを共有できます。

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

```sh
tky shell-completion zsh > "${fpath[1]}/_tky"
tky --schema | head -n 20
```

> [!TIP]
> 非 Nix のスタンドアロンバイナリ配布はまだ整備されていません。Wasm シード（`tky.wasm`）は `https://tsukuyomi-wasm.totto2727.dev` から取得できます。

## よくある落とし穴

- リポジトリ URL は `github:totto2727-org/tsukuyomi-lang` です（`-lang` を省略しないでください）。
- `#default` は存在しないため、`#tky` / `#tky-cf` / `#tky-web` を明示してください。
- `tsukuyomi-lang` 本体の開発では `nix develop` に入って作業します。

## 次に読むページ

- [クイックスタート](quickstart.md) — プロジェクト作成から実行・検査・テストまで。
- [エディタ・IDE 設定](editor-setup.md) — `tky lsp` と VS Code 拡張の導入。
