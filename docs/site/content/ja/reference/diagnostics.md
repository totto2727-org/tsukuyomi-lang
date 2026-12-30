---
title: "診断コード・属性リファレンス"
description: "主要な TKY-* 診断コード、属性（@fiber_local など）、tky explain の使い方、サイズ制約を一覧化します。"
section: "リファレンス"
sectionOrder: 4
group: ""
groupOrder: 0
order: 4
slug: "reference/diagnostics"
---

# 診断コード・属性リファレンス

`tky check` / `tky build` / `tky test` / `tky prove` が出力するすべての診断には安定したコードが付いており、`tky explain <code>` で詳細と修正手順を確認できます。

## 主要な診断コード

| コード | 内容 |
| --- | --- |
| `TKY-TYPE-001` | 型不一致、または型注釈不足ラムダでのレコードフィールド参照 |
| `TKY-TYPE-007` | `@fiber_local` 値の Fiber 境界越え |
| `TKY-EFF-002` | 必要なケーパビリティ（`with { R }`）の宣言漏れ |
| `TKY-EFF-004` | `handle` でのマルチショット継続再開 |
| `TKY-PROVE-001` | `where` / `requires` / `ensures` / `@array.at` 境界契約の未証明 |
| `TKY-TODO-001` | `--release` ビルドに残存する `todo` 式 |
| `TKY-WASM-001` | 曖昧な `--target wasm` 指定（`wasm-jspi` か `wasm-cm` が必須） |
| `TKY-PKG-TARGET-002` | `supported_targets` 外ターゲットでのパッケージ使用 |
| `TKY-CHECK-006` | インライン抑制禁止ルールの抑制試行 |
| `TKY-LINT-007` | `no-nan-comparison`（`NaN` 直接比較） |
| `TKY-LINT-008` | `no-inexact-float-eq`（浮動小数点の厳密等価比較） |
| `TKY-LINT-016` | `no-redundant-alias`（既定名と同一の冗長な `as @alias`） |
| `TKY-LINT-021` | `prelude { ... }` 内での `"std/prelude"` 重複指定 |

## 主要な属性・マーカー

- **`@fiber_local`**: Fiber 越境禁止の可変型（`MutableArray`, `MutableBuffer`, `MutableMap`, `MutableSet`）。インライン抑制不可。
- **`@fiber.blocking`**: ブロッキング処理を専用 OS プールへ逃がすヘルパー。
- **`comptime`**: `comptime @quote.Expr t` のような段階評価パラメータ。

## `tky explain` の実行

```sh
tky explain TKY-PROVE-001
tky explain TKY-EFF-002
tky explain TKY-LINT-016
```

## サイズ制約（`tky check` 既定）

- `max-file-lines`: 1 ファイルあたり 2,000 行
- `max-package-lines`: 1 パッケージあたり 10,000 行

## 次に読むページ

- [インストール](../getting-started/installation.md) — Nix Flake パッケージの導入に戻る。
- [API リファレンス](/api/) — 自動生成された標準ライブラリ API 一覧。
