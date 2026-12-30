---
title: "診断コード・属性リファレンス"
description: "主な TKY-* 診断コード、@fiber_local などの属性、tky explain の使い方、パッケージサイズの上限をまとめたリファレンス。"
section: "リファレンス"
sectionOrder: 4
group: ""
groupOrder: 0
order: 4
slug: "reference/diagnostics"
---

# 診断コード・属性リファレンス

`tky check`・`tky build`・`tky test`・`tky prove` が出す診断メッセージには、すべて安定した診断コードが付いています。`tky explain <code>` を実行すると、各ルールの詳細と修正方法をローカルで確認できます。

## 主な診断コード

| コード | 内容 |
| --- | --- |
| `TKY-TYPE-001` | 型不一致、または型注釈のない引数でのレコードフィールド参照 |
| `TKY-TYPE-007` | `@fiber_local` 値が Fiber 境界を越えようとした |
| `TKY-EFF-002` | 関数シグネチャでの必要な Capability（`with { R }`）の宣言漏れ |
| `TKY-EFF-004` | `handle` 内で継続を複数回再開（マルチショット再開）しようとした |
| `TKY-PROVE-001` | `where`・`requires`・`ensures`・`@array.at` 境界契約の未証明 |
| `TKY-TODO-001` | `--release` ビルドに残っている `todo` 式 |
| `TKY-WASM-001` | `--target wasm` の指定が曖昧（`wasm-jspi` か `wasm-cm` を指定する必要があります） |
| `TKY-PKG-TARGET-002` | `supported_targets` で除外されているターゲットからパッケージを参照した |
| `TKY-CHECK-006` | インライン抑制できない安全ルールを抑止しようとした |
| `TKY-LINT-007` | `no-nan-comparison`: IEEE-754 の `NaN` を比較演算子で比較している |
| `TKY-LINT-008` | `no-inexact-float-eq`: 浮動小数点数の厳密等価比較 |
| `TKY-LINT-016` | `no-redundant-alias`: 既定のパッケージ名と一致する冗長な `as @alias` |
| `TKY-LINT-021` | `prelude { ... }` 内に `"std/prelude"` が重複して書かれている |

## 主な属性・マーカー

- **`@fiber_local`**: Fiber をまたいで共有できない可変コンテナ（`MutableArray`, `MutableBuffer`, `MutableMap`, `MutableSet`）に付ける属性です。インラインでの抑制はできません。
- **`@fiber.blocking`**: 同期ブロッキング処理を専用の OS スレッドプールへ逃がすためのヘルパーです。
- **`comptime`**: `comptime @quote.Expr t` のように、コンパイル時に段階評価される式・パラメータを示します。

## `tky explain` の実行

```sh
tky explain TKY-PROVE-001
tky explain TKY-EFF-002
tky explain TKY-LINT-016
```

## サイズ制約（`tky check` 既定）

パッケージを保守しやすく、かつコンパイルを高速に保つため、既定の lint ルールでは次の行数を上限としています。

- `max-file-lines`: `.tky` ファイル 1 つあたり 2,000 行
- `max-package-lines`: パッケージディレクトリあたり 10,000 行

## 次に読むページ

- [インストール](../getting-started/installation.md) — Nix Flake パッケージの導入手順を確認する。
- [API リファレンス](/api/) — 自動生成された標準ライブラリ API 一覧を開く。
