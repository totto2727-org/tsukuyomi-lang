---
title: "Capability と Layer"
description: "capability で依存を型に表現し、layer / scoped layer / Effect.provide で差し替える仕組みと組み込み 12 ケーパビリティを解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "Effect とエラー処理"
groupOrder: 4
order: 2
slug: "language/capabilities-and-layers"
---

# Capability と Layer

Capability（`with { R }`）は関数が必要とする外部リソースやサービスを型に明記する仕組みです。Layer はその具体実装を本番エッジやテストから注入し、暗黙のグローバル依存を排除します。

## Capability と Layer の定義

```tky
pub capability Mailer {
  send : String -> String -> Unit ! Never
}

pub layer LiveMailer : Mailer with { Io } = {
  send = \to subject -> @io.println ("MAIL to=" ++ to ++ " subject=" ++ subject)
}

pub layer NoopMailer : Mailer = {
  send = \_ _ -> ()
}

pub fn notifyWelcome : String -> Unit with { Mailer }
pub fn notifyWelcome email =
  Mailer.send email "Welcome to Tsukuyomi"

pub fn testWelcome : Unit -> Unit
pub fn testWelcome () =
  notifyWelcome "alice@example.com"
    |> Effect.provide NoopMailer
```

## リソース付き `scoped layer`

解放が必須のリソース（ソケットやセッションなど）は `scoped layer` で `acquire` / `release` / `make` を定義します。

```tky
pub capability Ledger {
  record : Int -> Unit ! Never
}

pub scoped layer LiveLedger : Ledger with { Io } = {
  acquire = "ledger-conn",
  release = \_ -> @io.println "closed ledger",
  make = \_ -> { record = \amt -> @io.println (@int.toString amt) }
}
```

正常終了・`raise`・Fiber 中断のいずれでも、スコープ離脱時に厳密な LIFO 順で `release` が実行されます。

## Layer の合成と最適化

複数の Layer を組み合わせる際は `Layer.provideMerge` を使います。`--release` では単一実装の Layer が静的デバーチャライズ・インライン化されます。

## 組み込み 12 ケーパビリティ

| Capability | 用途 |
| --- | --- |
| `Io` | 標準入出力（`@io`） |
| `Clock` | 時刻・単調時計 |
| `Fs` | ファイルシステム（`@fs`） |
| `Env` | 環境変数・コマンドライン引数（`@env`） |
| `Proc` | 子プロセス・終了コード（`@proc`） |
| `Random` | 差替可能な乱数（`SeededLayer` 対応） |
| `PlatformRandom` | OS 暗号論的エントロピー（標準プロバイダ専用） |
| `Async` | スタックレス Fiber・並列配列（`@fiber`, `@array.parallel*`） |
| `Mut` | 観測可能な可変操作（`Mutable*`） |
| `RtStats` | Perceus 確保統計の照会 |
| `Test` | テストアサーション（`@test`） |
| `Ffi` | 外部関数呼び出し（FFI） |

## よくある落とし穴

- `main` では標準ランタイムのケーパビリティが提供されますが、通常のヘルパー関数には `with { ... }` を明記する必要があります。
- 再現性が必要なロジックでは `PlatformRandom` ではなく `Random` を要求してください。

## 次に読むページ

- [リソース安全（`Scope`）と代数的ハンドラ](scopes-and-handlers.md) — 細粒度解放とワンショット `handle`。
- [テストガイド](../guides/testing.md) — テストダブル Layer の活用。
