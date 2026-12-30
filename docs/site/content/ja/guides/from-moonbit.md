---
title: "MoonBit からの移行"
description: "マニフェスト形式・メモリ管理・Effect・テスト・LLVM/Wasm ターゲットの違いを整理します。"
section: "実践ガイド"
sectionOrder: 3
group: "他言語からの移行"
groupOrder: 6
order: 2
slug: "guides/from-moonbit"
---

# MoonBit からの移行

MoonBit と Tsukuyomi はどちらも関数型 ML 系の明快な書き味と WebAssembly 対応を強みとしています。主な相違点は以下のとおりです。

## 比較表

| 項目 | MoonBit | Tsukuyomi（`tky`） |
| --- | --- | --- |
| ブロック構文 | 波括弧 `{ ... }` | オフサイドルール（2 スペースインデント） |
| マニフェスト | `moon.mod.json` / `moon.pkg.json` | `tky.mod` / `tky.pkg` |
| エラーと DI | 型付きエラー（`raise`） | 型付きエラー（`! [E]`）+ Capability（`with { R }`）+ `layer` / `Scope` |
| 既定配列 | `Array`（可変） | `Array`（不変 + `rc == 1` COW）+ `Mutable*` ビルダー |
| メモリ管理 | ターゲット別の RC / GC | 統一 Perceus RC + `@fiber_local` 静的隔離 |
| ネイティブ生成 | C / LLVM バックエンド | 単一直接 `hermetic-llvm 23.1.8`（C コンパイラ不要） |
| Wasm ターゲット | `wasm`, `wasm-gc`, `js` | 明示的 `wasm-jspi`（`effect@4.1.5`）と `wasm-cm`（WASI 0.2/WIT） |
| 検証機能 | 単体 / スナップショット / PBT | 契約証明（`requires`/`ensures`）、FSL 5（`tky prove`）、`std/oracle`、`--mutate`、ASan/TSan |
| `std/webext` | *(外部・自作)* | 標準実装済み（`std/webext`、`--target webext`） |

## 切り替え時のポイント

- 既定は不変です。`@array.set` は `Option (Array a)` を返し、局所ループは `@mut.withLocalMut` を使います。
- 衝突しない `"std/json" as @json` は `TKY-LINT-016` 警告になるため、`"std/json"` のみ記述します。
- Wasm ビルドでは `wasm-jspi` または `wasm-cm` を明示します（`--target wasm` は `TKY-WASM-001`）。

## 互換性マトリクス

515 項目の詳細対応表は `docs/COMPATIBILITY.md` を参照してください。

## 次に読むページ

- [CLI リファレンス](../reference/cli.md) — 全 24 コマンド一覧。
- [マニフェストリファレンス](../reference/manifest.md) — `tky.mod` / `tky.pkg` 全ディレクティブ。
