---
title: "CLI ツールの開発"
description: "std/cli・std/term・std/fs_walk・std/glob を使い、LLVM 23 へ直接コンパイルして高速なネイティブ CLI ツールを開発する方法を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "アプリ・CLI"
groupOrder: 1
order: 1
slug: "guides/cli-apps"
---

# CLI ツールの開発

Tsukuyomi は `hermetic-llvm 23.1.8` へ直接コンパイルするため、起動が速く単一バイナリで配布できる CLI ツールを作れます。

## 主要パッケージ

| パッケージ | 役割 |
| --- | --- |
| `std/cli` | 宣言的なフラグ・オプション・サブコマンド定義、ヘルプ、`--schema` 生成 |
| `std/term` | TTY 判定、ANSI カラー出力、端末幅の取得 |
| `std/fs_walk` | ignore ルールに対応したディレクトリ走査 |
| `std/glob` | 安全なパス結合（`@glob.join`）とグロブ照合 |
| `std/config` | 環境変数と設定ファイルの階層的な読み込み |
| `std/json` / `std/toml` / `std/yaml` | 構造化データの出力と設定パース |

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

## リポジトリ内の実装例

`projects/cli/` には、実用規模の CLI ツールが 5 本収録されています。

- `projects/cli/tawk` — テキスト処理
- `projects/cli/tdu` — ディスク使用量の集計
- `projects/cli/tfd` — ファイル検索
- `projects/cli/tgrep` — 文字列検索
- `projects/cli/tjq` — JSON のクエリ・変換

## リリースビルド

```sh
tky build --release .
tky build --release --triple x86_64-unknown-linux-gnu .
```

開発中の再リンクを速めたい場合は、`--no-lto` を付けてビルドできます。

## 次に読むページ

- [`.tkyx` スクリプト](tkyx-scripts.md) — プロジェクトを作らずに単一ファイルの自動化スクリプトを書く
- [CLI リファレンス](../reference/cli.md) — `tky` の全サブコマンドとグローバルオプション
