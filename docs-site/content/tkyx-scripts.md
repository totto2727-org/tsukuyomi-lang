---
title: "単一ファイルスクリプト (.tkyx)"
description: "shebang 起動、--- フロントマターによる import / deps / link 宣言、コンテンツハッシュキャッシュを備えた .tkyx 設計。"
section: "ターゲット & 実行環境"
order: 11
slug: "tkyx-scripts"
---

# 単一ファイルスクリプト (`.tkyx`)

**`.tkyx`** は、`tky.mod` や `tky.pkg` を個別に作成せずに Tsukuyomi の型安全性・Effect・形式検証をスクリプトとして直接実行するための単一ファイル形式です。

## 概要とシバン（Shebang） {#overview}

先頭行に `#!/usr/bin/env tkyx` を置き、実行権限を付けてそのまま呼び出せます。

```tkyx
#!/usr/bin/env tkyx
---
import:
  "std/json" as @json
  "std/option" as @option
link:
  native:
    wasm_opt: false
---

pub fn main () =
  let payload = @json.stringify (@json.JObject (@map.set (@map.empty ()) "ok" (@json.JBool true)))
  @io.println payload
```

```sh
chmod +x hello.tkyx
./hello.tkyx -- arg1 arg2
```

## フロントマター仕様（`---`） {#frontmatter}

シバンの直後に `---` で囲んだフロントマターを配置して、`tky.pkg` 相当の依存関係とリンクオプションを宣言します。

| キー | 役割 | 例 |
| --- | --- | --- |
| `import` | 標準ライブラリやローカルパッケージのエイリアス指定 | `"std/json" as @json` |
| `deps` | 外部モジュールや固定リビジョンの依存宣言 | バージョンまたはコミット SHA 指定 |
| `link` | `tky.pkg` の `link { ... }` に対応するターゲット別設定 | `wasm-jspi: { emit_js: true }` |

> [!NOTE]
> `import` で指定された `std/*` パッケージは通常の `.tky` プロジェクトと同様に MIR DCE され、実際に呼ばれたコードのみがコンパイル対象になります。

## コンテンツハッシュキャッシュ {#cache}

`.tkyx` の再実行を高速化するため、`compiler/cache` の仕組みと同じコンテンツハッシュベースのキャッシュキーでビルド済み成果物を管理します。

- スクリプト本文・フロントマター（`import`/`deps`/`link`）
- ターゲット（`native` / `wasm-core` / `wasm-jspi` / `wasm-cm`）およびバックエンド（`c` / `cranelift`）
- コンパイラバージョンとランタイム構成ソルト

内容が変わっていなければ再コンパイルをスキップしてキャッシュ済みバイナリを即座に起動し、1 バイトでも変更された場合は安全に再ビルドします。

## 実践例：JSON 整形＆検証スクリプト {#examples}

```tkyx
#!/usr/bin/env tkyx
---
import:
  "std/json" as @json
  "std/result" as @result
---

fn checkJson : String -> Int ! [IoError] with { Io }
fn checkJson path =
  let raw = @fs.readFile path
  match @json.parse raw with
    | @result.Ok val ->
      let _ = @io.println (@json.stringify val)
      0
    | @result.Err msg ->
      let _ = @io.eprintln ("invalid JSON: " ++ msg)
      1

pub fn main () =
  let args = @env.args ()
  if @list.len args == 0 then
    @io.eprintln "usage: validate.tkyx <file.json>"
  else
    let _ =
      checkJson (@list.get args 0)
        |> catch
          | IoError { message } ->
            let _ = @io.eprintln message
            2
    ()
```

## プロジェクトへの昇格 {#graduating}

スクリプトが大きくなったら、次の 3 ステップで通常のモジュールプロジェクトへそのまま移行できます。

1. `tky.mod` を作成し、`module` 名と `version` を記述
2. フロントマターの `import` / `link` を `tky.pkg` に移動
3. 本体を `main.tky` にリネームし、`*_test.tky` を追加して `./_build/bin/tky test .` で検証

> [!TIP]
> 運用手順書やワンオフの自動化を `.tkyx` に切り出す際も、`--` 以降の引数や `Io` / `Fs` / `Proc` ケーパビリティ境界をそのまま維持できます。
