---
title: ".tkyx スクリプト"
description: "tkyx と #!/usr/bin/env tkyx を使い、型安全で再現性の高い単一ファイルスクリプトを実行する方法を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "アプリ・CLI"
groupOrder: 1
order: 2
slug: "guides/tkyx-scripts"
---

# `.tkyx` スクリプト

`tky.mod` や `tky.pkg` を作るほどでもない自動化処理でも、シェルのクォート漏れや動的型付けによる実行時エラーは避けたい場面があります。そのようなときは単一ファイルの `.tkyx` スクリプトを書き、単一ファイルスクリプトランナーの `tkyx` で実行します。

## 最初の `.tkyx`

```tkyx
#!/usr/bin/env tkyx

pub fn main () =
  let args = @env.args ()
  let name = @array.getOr args 0 "world"
  @io.println ("hello, " ++ name)
```

実行します。

```sh
chmod +x greet.tkyx
./greet.tkyx tsukuyomi
# または:
tkyx greet.tkyx tsukuyomi
```

## フロントマターと Git 依存関係

shebang 行の直後に `--- ... ---` ブロックを置くと、ローカル・Git 依存関係、`import`、`link` オプションを宣言できます。

```tkyx
#!/usr/bin/env tkyx
---
deps {
  "my/helper" = { path = "./helper" }
  "org/tool" = { git = "https://github.com/org/tool.git", branch = "main", subdir = "packages/tool" }
}
import {
  "my/helper"
  "org/tool"
}
---

pub fn main () =
  @io.println (@tool.run (@helper.label ()))
```

書き込み可能な通常ファイルに未固定の Git 依存が含まれる場合、`tkyx` は初回実行時に参照を 40 桁のコミット SHA へ解決し、Nix NAR 形式の `sha256-...` SRI ハッシュを計算して実行権限と行番号を保ったままインラインに追記します。

```tkyx
  "org/tool" = { git = "https://github.com/org/tool.git", rev = "<40-char-sha>", subdir = "packages/tool", hash = "sha256-..." }
```

依存先の `tky.mod` が推移的 `require` を持つ場合は、フロントマター内に決定論的な `lock { repos { ... } modules { ... } }` ブロックを自動生成します（推移的依存がなくなった場合は `--update-lock` 実行時に自動削除されます）。ローカル `path` 依存や `std/*` はスクリプトへ固定されません。固定・検証済みのスクリプトはファイルを一切書き換えないため、読み取り専用ディレクトリや `/nix/store` 上からも実行できます。

取得した Git リポジトリは `tky` と共通のモジュールキャッシュ（`$TKY_CACHE_DIR/modules/<hash>/`）に保存され、取得時およびキャッシュヒット時に NAR ハッシュが検証されます。

### ロック・実行フラグ

フラグはスクリプトパスより前に指定します。

- `--locked`（`TKY_LOCKED=1` / `TKYX_LOCKED=1`）: 未固定・不一致・破損がある場合に失敗し、スクリプトを書き換えない
- `--frozen`: ロック書き込みと未固定取得を禁止（`--locked` + `--no-lock-write`）
- `--offline`（`TKY_OFFLINE=1`）: Git 取得を禁止し、ローカルキャッシュのみで検証
- `--no-lock-write`: スクリプトを書き換えずに依存を解決・キャッシュして実行（シンボリックリンクや読み取り専用環境向け）
- `--lock`: スクリプトを実行せず、不足しているロック情報だけを書き込む
- `--check-lock`: 書き込み・実行を行わずにロックの整合性とハッシュを検証
- `--update-lock`: スクリプトを実行せず、宣言された参照を再解決してハッシュと `lock` ブロックを更新

`tky fmt` は shebang とフロントマターをそのまま保持したうえで `.tkyx` の本文を整形します。

## パッケージへ昇格する目安

次のいずれかに当てはまったら、`tky.mod` / `tky.pkg` を持つパッケージへ切り替えるタイミングです。

- 複数ファイルに分割したり、`*_test.tky` の単体テストを書きたくなったとき
- `target` ごとに `native_libs` / `js_host` / `wit_plug` を設定する必要が出てきたとき
- 他のリポジトリからライブラリとして再利用したくなったとき

## 次に読むページ

- [WebAssembly 概要とターゲット選択](wasm-overview.md) — ブラウザ・WASI 0.2・エッジ向けのビルド
- [CLI リファレンス](../reference/cli.md) — `tky` の全サブコマンドと `tkyx`
