---
title: "クイックスタート"
description: "tky new で最初のアプリを作成し、tky.mod / tky.pkg の確認から check・test・リリースビルドまでを実行します。"
section: "導入ガイド"
sectionOrder: 1
group: ""
groupOrder: 0
order: 2
slug: "getting-started/quickstart"
---

# クイックスタート

このチュートリアルでは、新しい Tsukuyomi アプリを作成し、マニフェスト確認・型検査・テスト・LLVM リリースビルドまでを一通り体験します。

## 1. プロジェクトを作成する

`tky new` にテンプレートフラグ（`--app`、`--lib`、`--ui`、`--webext`）を指定します。

```sh
tky new --app hello_tky
cd hello_tky
```

生成される最小構成は以下のとおりです。

- `tky.mod` — モジュール識別子とワークスペース設定
- `tky.pkg` — パッケージ設定（`is_main true`）と明示的依存関係
- `main.tky` — `pub fn main` を含むエントリポイント
- `main_test.tky` — 同一ディレクトリに置く単体テスト（本番ビルドからは除外）

## 2. マニフェストを確認する

`tky.mod` にモジュール名とバージョンを記述します。

```tky.mod
module "example/hello_tky"
version "0.1.0"
```

`tky.pkg` で実行可能パッケージであることを宣言します。

```tky.pkg
is_main true
```

`std/prelude` の型（`Option`, `Result`, `Nullable`, `Nullish`）と組み込みエイリアス（`@io`, `@str`, `@int`, `@array`, `@map`, `@set`, `@test`）は明示的な `import` なしでそのまま利用できます。

## 3. `main.tky` を書いて実行する

型付きエラーとパイプライン `|>` を使った小さな例を書いてみましょう。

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

実行します。

```sh
tky run .
```

## 4. 検査・整形・テスト

`tky check` はフォーマット・型検査・Effect 検査・契約証明・組み込み lint（`TKY-LINT-*`）・`check_plugins` を 1 パスで実行します。

```sh
tky check .
tky check --fix .
tky test .
```

## 5. リリースビルド

`--release` を付けると LLVM `-O2` ThinLTO が有効になり、`where` / `requires` / `ensures` 契約の静的証明が必須になります。

```sh
tky build --release .
tky build --release --no-lto .
```

成果物は既定で `_build/` に出力されます（`--target-dir` で変更可）。

## よくある落とし穴

- `tky.pkg` に `"std/option" as @option` のような冗長なエイリアスを書くと `TKY-LINT-016` 警告が出ます。
- プログラムへの引数は `tky run . -- --port 8080` のように `--` の後に渡します。
- `todo` は dev では警告ですが、`--release` では `TKY-TODO-001` エラーになります。

## 次に読むページ

- [エディタ・IDE 設定](editor-setup.md) — `tky lsp` と VS Code 拡張を有効化する。
- [5 分ツアー](tour.md) — 構文・パターンマッチ・型付き Effect の全体像をつかむ。
