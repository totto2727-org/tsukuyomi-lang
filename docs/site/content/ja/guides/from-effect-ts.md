---
title: "Effect TS からの移行"
description: "Effect<A, E, R>、Context.Tag、Layer、Schema、Scope、Fiber の概念が Tsukuyomi でどう対応するかを解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "他言語からの移行"
groupOrder: 6
order: 1
slug: "guides/from-effect-ts"
---

# Effect TS からの移行

Effect TS（`effect@4.x`）に慣れている開発者にとって、Tsukuyomi は馴染みやすい設計になっています。エラー・依存性・`Layer`・`Schema`・`Fiber` が言語と LLVM / Wasm ランタイムに最初から組み込まれているからです。

## 概念対応表

| Effect TS | Tsukuyomi（`tky`） |
| --- | --- |
| `Effect.Effect<A, E, R>` | `A ! [E] with { R }` |
| `Data.TaggedError` | `pub error MyError { ... }` |
| `Context.Tag` / `ServiceMap.Service` | `pub capability MyService { ... }` |
| `Layer.succeed` / `Layer.scoped` | `layer` / `scoped layer` |
| `Layer.provideMerge` | `Layer.provideMerge` |
| `Effect.provide` | `Effect.provide` |
| `Effect.gen` / `yield*` | 通常のダイレクトスタイル構文（ジェネレータ不要） |
| `Schema.Struct` / `Schema.decodeUnknown` | `record ... deriving (Schema)` / `<Type>.decode` |
| `Scope.addFinalizer` / `Effect.acquireRelease` | `@scope.acquireRelease` / `ensuring` / `onInterrupt` |
| `Fiber.fork` / `Effect.all` / `Effect.race` | `@fiber.fork` / `@fiber.all` / `@fiber.race` / `@fiber.zip` |
| `Option` / `Result`（`Either`） | `Option` / `Result`（`std/prelude`） |

## コード例

```tky
pub error ConfigMissing { key : String }

pub capability EnvRead {
  get : String -> Option String ! Never
}

pub fn readHost : Unit -> String ! [ConfigMissing] with { EnvRead }
pub fn readHost () =
  match EnvRead.get "HOST" with
    | Some host -> host
    | None -> raise (ConfigMissing { key = "HOST" })
```

## TypeScript との連携

`wasm-jspi`（`--emit-js`）でビルドすると、純粋関数は素の JS 値として、Effect 付き関数は `effect@4.1.5` の `Effect<A, E, R>` として出力されます。詳しくは [`wasm-jspi` と Effect TS 連携](wasm-jspi.md) を参照してください。

## 互換性マトリクス

515 項目の詳細な対応状況は、リポジトリ内の `docs/COMPATIBILITY.md` で自動管理しています。

## 次に読むページ

- [MoonBit からの移行](from-moonbit.md) — 構文・メモリモデル・ターゲットの比較
- [CLI リファレンス](../reference/cli.md) — 全 24 コマンドの早見表
