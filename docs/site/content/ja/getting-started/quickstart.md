---
title: "クイックスタート"
description: "tky new で最初のアプリを作成し、マニフェストの確認から検査・テスト・LLVM リリースビルドまで進めます。"
section: "はじめに"
sectionOrder: 1
group: ""
groupOrder: 0
order: 2
slug: "getting-started/quickstart"
---

# クイックスタート

このチュートリアルでは、新しい Tsukuyomi アプリを作成し、マニフェストを確認したうえで、型検査・テスト・LLVM リリースビルドまでを一通り試します。

## 1. プロジェクトを作成する

`tky new` にテンプレートフラグ（`--app`・`--lib`・`--ui`・`--webext`）を渡してひな形を作ります。

```sh
tky new --app hello_tky
cd hello_tky
```

生成されるファイル構成は次のとおりです。

- `tky.mod` — モジュール識別子とワークスペース全体の設定
- `tky.pkg` — パッケージ設定（`is_main true` など）と依存関係
- `main.tky` — `pub fn main` を置くエントリポイント
- `main_test.tky` — 同じディレクトリに置く単体テスト（本番ビルドには含まれません）

## 2. マニフェストを確認する

最小構成の `tky.mod` では、モジュール名とバージョンを宣言します。

```tky.mod
module "example/hello_tky"
version "0.1.0"
```

`tky.pkg` では、このパッケージが実行可能なエントリポイントであることを指定します。

```tky.pkg
is_main true
```

`std/prelude` が再エクスポートする型（`Option`, `Result`, `Nullable`, `Nullish`）や組み込みエイリアス（`@io`, `@str`, `@int`, `@array`, `@map`, `@set`, `@test`）は、`import` に書かなくてもそのまま使えます。

## 3. `main.tky` を書いて実行する

型付きエラーとパイプライン演算子 `|>` を使った簡単な例に書き換えてみましょう。

```tky
pub error ParsePortError { raw : String }

pub fn parsePort : String -> Int ! [ParsePortError]
pub fn parsePort raw =
  match @str.parseInt raw with
    | Some n ->
      if n > 0 && n <= 65535 then n
      else raise (ParsePortError { raw = raw })
    | None -> raise (ParsePortError { raw = raw })

pub fn main () =
  let port =
    parsePort "8080"
      |> catch
        | ParsePortError { raw = _ } -> 3000
  @io.println ("Listening on :" ++ @int.toString port)
```

次のコマンドで実行します。

```sh
tky run .
```

## 4. 検査・整形・テスト

`tky check` はフォーマット確認・型検査・Effect 検査・契約の静的証明・組み込み lint（`TKY-LINT-*`）・`check_plugins` をまとめて 1 回で走らせます。

```sh
tky check .
tky check --fix .
tky test .
```

## 5. リリースビルド

本番向けのバイナリには `--release` を付けます。LLVM `-O2` ThinLTO が有効になるほか、`where` / `requires` / `ensures` 契約が静的に証明できているかどうかの検査が必須になります。

```sh
tky build --release .
tky build --release --no-lto .
```

ビルド成果物は既定で `_build/` に出力されます（`--target-dir` で変更可能）。

## よくある落とし穴

- `tky.pkg` に `"std/option" as @option` のような冗長なエイリアスを書くと、`TKY-LINT-016` の警告が出ます。`Option` と `Result` は `std/prelude` からそのまま利用できます。
- プログラムへ渡す引数は、`tky run . -- --port 8080` のように `--` の後ろに続けます。
- `todo` 式は開発ビルドでは警告止まりですが、`--release` ビルドでは `TKY-TODO-001` エラーになりビルドが失敗します。

## 次に読むページ

- [エディタ・IDE 設定](editor-setup.md) — `tky lsp` と VS Code 拡張を有効にする。
- [5 分ツアー](tour.md) — 構文・パターンマッチ・型付き Effect の全体像をつかむ。
