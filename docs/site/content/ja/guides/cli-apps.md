---
title: "CLI アプリ開発"
description: "std/cli・std/term・std/fs_walk・std/glob と直接 LLVM コンパイルで高速なネイティブ CLI を構築します。"
section: "実践ガイド"
sectionOrder: 3
group: "アプリ・CLI"
groupOrder: 1
order: 1
slug: "guides/cli-apps"
---

# CLI アプリ開発

Tsukuyomi は `hermetic-llvm 23.1.8` による直接ネイティブコンパイルで、起動遅延ゼロ・単一バイナリの高速な CLI ツールを構築できます。

## 主要パッケージ

| パッケージ | 役割 |
| --- | --- |
| `std/cli` | 宣言的フラグ・オプション・サブコマンド・ヘルプ・`--schema` 生成 |
| `std/term` | TTY 判定、ANSI カラー、端末幅取得 |
| `std/fs_walk` | ignore ルール付きディレクトリ走査 |
| `std/glob` | 安全なパス結合（`@glob.join`）とグロブ照合 |
| `std/config` | 環境変数・設定ファイルの階層読み込み |
| `std/json` / `std/toml` / `std/yaml` | 構造化出力と設定パース |

## 最小エントリポイント

```tky
pub fn formatStatus : String -> Int -> String
pub fn formatStatus name count =
  name ++ ": " ++ @int.toString count ++ " files"

pub fn main () =
  let args = @env.args ()
  let target = @array.getOr args 0 "."
  @io.println (formatStatus target 0)
```

## リポジトリ内の実戦例

`projects/cli/` に 5 本の本格的な CLI が含まれています。

- `projects/cli/tawk` — テキスト処理
- `projects/cli/tdu` — ディスク使用量集計
- `projects/cli/tfd` — ファイル検索
- `projects/cli/tgrep` — 文字列検索
- `projects/cli/tjq` — JSON クエリ・変換

## リリースビルド

```sh
tky build --release .
tky build --release --triple x86_64-unknown-linux-gnu .
```

開発中の反復リンクを早めたい場合は `--no-lto` を併用できます。

## 次に読むページ

- [`.tkyx` スクリプト](tkyx-scripts.md) — プロジェクト作成なしで単一ファイル自動化を書く。
- [CLI リファレンス](../reference/cli.md) — 全 `tky` サブコマンドとグローバルオプション。
