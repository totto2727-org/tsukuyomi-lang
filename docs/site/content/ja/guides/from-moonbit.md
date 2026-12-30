---
title: "MoonBit からの移行"
description: "MoonBit と Tsukuyomi のマニフェスト形式・メモリ管理・Effect・テスト・LLVM/Wasm ターゲットの違いを整理します。"
section: "実践ガイド"
sectionOrder: 3
group: "他言語からの移行"
groupOrder: 6
order: 2
slug: "guides/from-moonbit"
---

# MoonBit からの移行

MoonBit と Tsukuyomi はどちらも ML 系の明快な構文と WebAssembly 対応を特徴としています。両者の主な違いは次のとおりです。

## 比較表

| 項目 | MoonBit | Tsukuyomi（`tky`） |
| --- | --- | --- |
| ブロック構文 | 波括弧 `{ ... }` | インデントベースのブロック構文（Off-side rule、2 スペース） |
| マニフェスト | `moon.mod.json` / `moon.pkg.json` | `tky.mod` / `tky.pkg` |
| エラーと DI | 型付きエラー（`raise`） | 型付きエラー（`! [E]`）+ Capability（`with { R }`）+ `layer` / `Scope` |
| 既定の配列 | `Array`（可変） | `Array`（不変 + `rc == 1` の COW）+ `Mutable*` ビルダー |
| メモリ管理 | ターゲット別の RC / GC | 統一 Perceus RC + `@fiber_local` による静的隔離 |
| ネイティブ生成 | C / LLVM バックエンド | `hermetic-llvm 23.1.8` へ直接コンパイル（C コンパイラ不要） |
| Wasm ターゲット | `wasm`, `wasm-gc`, `js` | 用途別の `wasm-jspi`（`effect@4.1.5`）と `wasm-cm`（WASI 0.2 / WIT） |
| 検証機能 | 単体 / スナップショット / PBT | 契約証明（`requires` / `ensures`）、FSL 5（`tky prove`）、`std/oracle`、`--mutate`、ASan / TSan |
| `std/webext` | *(外部・自作)* | 標準実装済み（`std/webext`、`--target webext`） |

## 切り替え時のポイント

- 配列などは既定で不変です。`@array.set` は `Option (Array a)` を返します。局所的に書き換えるループには `@mut.withLocalMut` を使います。
- 名前が衝突しないのに `"std/json" as @json` のように別名を付けると `TKY-LINT-016` 警告が出ます。`"std/json"` とだけ記述してください。
- Wasm ビルドでは `wasm-jspi` または `wasm-cm` を必ず指定します（`--target wasm` は `TKY-WASM-001` でエラーになります）。

## 互換性マトリクス

515 項目の詳細な対応表は `docs/COMPATIBILITY.md` を参照してください。

## 次に読むページ

- [CLI リファレンス](../reference/cli.md) — 全 24 コマンド一覧
- [マニフェストリファレンス（tky.mod & tky.pkg）](../reference/manifest.md) — `tky.mod` / `tky.pkg` の全ディレクティブ
