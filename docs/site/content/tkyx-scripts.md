---
title: ".tkyx スクリプトと CLI リファレンス"
description: "単一ファイルスクリプト .tkyx の書き方と、tky の全 24 サブコマンド (check --fix, doc, work, db, platform cf, app, lang, sign, tkyx)。"
section: "ターゲット & 実行環境"
order: 11
slug: "tkyx-scripts"
---

# `.tkyx` スクリプトと CLI リファレンス

`.tkyx` を使えば `tky.mod` / `tky.pkg` を作らずに 1 ファイルの型付きスクリプトを直接実行できます。後半に `tky` CLI の全サブコマンドをまとめています。

## `.tkyx` 単一ファイルスクリプト {#tkyx}

先頭にシバンを書き、`---` のフロントマターで `import`・`deps`・`link` を宣言します。本文と設定をハッシュしてキャッシュされるため、2 回目以降の起動は高速です。

```tkyx
#!/usr/bin/env tkyx
---
import:
  "std/json" as @json
  "std/result" as @result
---

fn checkJson : String -> Int ! [IoError] with { Io, Fs }
fn checkJson path =
  let raw = @fs.readFile path
  match @json.parseDoc raw with
    | @result.Ok doc ->
      let _ = @io.println (@json.stringifyDoc doc)
      0
    | @result.Err err ->
      let _ = @io.eprintln ("invalid JSON: " ++ err.message)
      1

pub fn main () =
  let args = @env.args ()
  if @array.len args == 0 then
    @io.eprintln "usage: validate.tkyx <file.json>"
  else
    let _ =
      checkJson (@array.get args 0)
        |> catch
          | IoError { message } ->
            let _ = @io.eprintln message
            2
    ()
```

```sh
chmod +x validate.tkyx
./validate.tkyx -- payload.json
# または
tkyx validate.tkyx -- payload.json
```

| フロントマターキー | 用途 |
| --- | --- |
| `import` | `std/*` やローカルパッケージのエイリアス |
| `deps` | 外部モジュールや固定リビジョンの依存 |
| `link` | ターゲット別のビルド・出力オプション |

スクリプトが育ったら、`tky.mod` と `tky.pkg` を作成して本体を `main.tky` に移すだけで通常プロジェクトへ移行できます。

## コア開発コマンド {#core-cli}

```sh
tky new --app my_app              # ひな形作成 (--app / --lib / --ui)
tky init --lib                    # 既存ディレクトリを初期化
tky check --fix --timings .       # 整形・型・lint を一括検査 & 自動修正
tky fmt --check .                 # フォーマット確認のみ
tky run --timings . -- arg1       # ビルドして即実行（フェーズ時間表示）
tky test --timings .              # 既存 FSL oracle をハッシュキャッシュ同期 + 制約テストをキャッシュ内合成実行
tky test --pbt-runs 32 .          # 合成制約テストの固定シード PRNG 反復回数（0 = 境界値のみ）
tky test --no-sync .              # CI 向け読み取り専用テスト（乖離時は TKY-FSL-003）
tky test --gen .                  # @oracle・境界制約テストひな形を明示出力
tky test --mutate .               # 変異テストで検出力を測定
tky test --enable-coverage .      # カバレッジ計測データを出力（合成テストは分母外）
tky build --release .             # リリースビルド（todo 残存時は TKY-TODO-001 で失敗）
tky fsl init my_pkg               # 明示オプトインで新規 *.fsl スケルトンを作成（--init-fsl 別名）
tky fsl sync .                    # 既存 *.fsl のみ TKY-SYNC を同期（prove と共通、無状態パッケージは無視）
tky fsl test sync .               # *_fsl_oracle_test.tky（上書き）と *_fsl_adapter_test.tky（初回のみ）を同期
tky prove .                       # 既存 *.fsl の TKY-SYNC を自動同期し契約・fslc check/verify を実行
tky prove --no-sync .             # CI 向け読み取り専用チェック（--check-sync 別名・乖離時は TKY-FSL-001）
```

共通フラグとして `-C <dir>`、`--output-json`（`--json`）、`--quiet`、`--verbose`、`--dry-run`、`--jobs <n>`、`--deny-warn`、`--frozen`、`--schema` を全コマンドで使えます。

## 全サブコマンド一覧 {#all-commands}

`tky` CLI は次の 24 トップレベルコマンドに整理されています（コア開発コマンド `new`・`init`・`build`・`run`・`check`・`fmt`・`test`・`prove`・`fsl` を含む）。

| コマンド | 主な用途・よく使うフラグ |
| --- | --- |
| `new` / `init` | 新規プロジェクト作成・既存ディレクトリ初期化（`--app`, `--lib`, `--ui`, `--webext`） |
| `build` / `run` / `fmt` | ビルド（C11 / `wasm-jspi` / `wasm-cm`）・実行・整形（`--check`） |
| `check` | 型・Effect・整形・lint・プラグイン一括検査（`--fix`, `--no-fmt`, `--no-lint`, `--no-plugins`, `--timings`） |
| `test` / `prove` / `fsl` | 単体 / E2E / 制約テスト、契約・`*.fsl` 検証、`fsl init|sync|test sync` |
| `doc` | 静的 HTML / `.tkyi` / JSON API ドキュメント生成と配信（`build`, `dev`; `--html`, `-o <dir>`, `-p <pkg>`, `--port`） |
| `bench` | ベンチマーク実行と比較（`--release`, `--save-baseline`, `--baseline`, `--build-only`） |
| `coverage` | カバレッジ集計と出力（`analyze`, `report --format text|html|lcov|json`, `clean`） |
| `ide` | 定義参照・リネーム・検索（`peek-def`, `find-references`, `hover`, `rename --apply`, `outline`, `doc`, `workspace-symbols`, `analyze`, `codelens`, `gen-symbols`） |
| `info` | `.tkyi` パッケージインタフェース出力とターゲット差分（`--target`, `--diff-target`, `--include-std`, `--write`） |
| `explain` | 診断コードや属性の解説（`explain list`, `explain TKY-TYPE-007`, `explain --attribute @fiber_local`） |
| `lsp` | Language Server Protocol stdio サーバー起動 |
| `work` | マルチメンバーワークスペース `tky.work`・依存管理（`init`, `use`, `sync`, `tree`, `metadata`） |
| `clean` | ビルド＆グローバルキャッシュ整理（`--prune`） |
| `db` | 宣言的 SQL スキーマ・チェックサム付きマイグレーション（`schema inspect|diff|apply`, `migrate diff|lint|apply|status`） |
| `platform` | Cloudflare Workers Build Output v1・ローカル `workerd`・リソースグラフ（`cf build`, `cf dev`, `cf resources`）。配備・検証は外部 `cf deploy --prebuilt` / `cf previews deploy --prebuilt` / `cf workers check --prebuilt` を使用 |
| `app` | マルチターゲットアプリ開発・配布・アイコン・OTA（`build`, `dev`, `manifest`, `targets`, `icons`, `ota`） |
| `lang` | 言語別出力・Go 統合アーカイブ（`c emit`, `go archive`） |
| `sign` | 署名鍵・証明書・アーティファクト署名・検証・失効（`keygen`, `certify`, `artifact`, `verify`, `revoke`） |
| `shell-completion` | シェル補完生成（`bash`/`zsh`/`fish`/`pwsh`/`elvish`） |

## よく使う応用コマンド例 {#cli-examples}

```sh
# 診断コードや属性の意味を確認
tky explain TKY-TYPE-007
tky explain --attribute @fiber_local

# ワークスペース内のシンボル一括リネーム（--apply なしでプレビュー）
tky ide rename --symbol oldName --new-name newName --apply .

# API ドキュメント HTML 生成とローカルプレビュー
tky doc build --html -o _build/doc .
tky doc dev -o _build/doc .

# SQL スキーマ差分とマイグレーション整合性検査
tky db schema diff --baseline v1.sql --to v2.sql
tky db migrate lint --migrations-dir migrations

# ベースラインとのベンチマーク比較
tky test --bench --save-baseline base.json .
tky test --bench --baseline base.json .

# マルチパッケージのワークスペース初期化
tky work init ./packages/core ./packages/app

# 出力先を問わず JSON 形式で CLI 情報を取得
tky info --target wasm-jspi --output-json .
tky shell-completion zsh
```

> [!TIP]
> `tky --schema` を実行すると、全サブコマンドとオプション定義を JSON スキーマとして出力できます。
