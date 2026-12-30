---
title: "Capability と Layer"
description: "capability で依存を型に表現し、layer / scoped layer / Effect.provide で差し替える仕組みと、組み込みの 12 個の Capability を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "Effect とエラー処理"
groupOrder: 4
order: 2
slug: "language/capabilities-and-layers"
---

# Capability と Layer

関数が必要とする外部リソースやサービスを型シグネチャに明記するのが Capability（`with { R }`）です。本番環境やテストからは具体的な実装を Layer として注入するため、暗黙のグローバル状態に頼る必要がありません。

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

ソケットやセッションなど解放が必須のリソースは、`scoped layer` で `acquire` / `release` / `make` を定義します。

```tky
pub capability Ledger {
  record : Int -> Unit ! Never
}

fn openSession : Unit -> String with { Io }
fn openSession () =
  let _ = @io.println "opened ledger session"
  "ledger-1"

pub scoped layer LiveLedger : Ledger with { Io } = {
  acquire = openSession (),
  release = \session -> @io.println ("closed " ++ session),
  make = \session -> {
    record = \amt -> @io.println (session ++ ": " ++ @int.toString amt)
  }
}
```

正常終了・`raise` による失敗・Fiber の中断のいずれでスコープを抜けても、取得とは逆の順（LIFO）で `release` が必ず呼ばれます。

## Layer の合成と最適化

複数の Layer を組み合わせるときは `Layer.provideMerge` を使います。`--release` ビルドでは、実装が 1 つに定まる Layer はコンパイル時に呼び出し先が解決され、インライン化されます。

## 組み込みの 12 個の Capability

| Capability | 用途 |
| --- | --- |
| `Io` | 標準入出力（`@io`） |
| `Clock` | 現在時刻・単調時計 |
| `Fs` | ファイルシステム（`@fs`） |
| `Env` | 環境変数・コマンドライン引数（`@env`） |
| `Proc` | 子プロセス・終了コード（`@proc`） |
| `Random` | 差し替え可能な乱数（`SeededLayer` 対応） |
| `PlatformRandom` | OS が備える暗号論的エントロピー（標準プロバイダ専用） |
| `Async` | スタックレス Fiber・並列配列操作（`@fiber`, `@array.parallel*`） |
| `Mut` | 外部から観測できる可変操作（`Mutable*`） |
| `RtStats` | Perceus のメモリ確保統計の取得 |
| `Test` | テストのアサーション（`@test`） |
| `Ffi` | 外部関数呼び出し（FFI） |

## よくある落とし穴

- `main` では標準ランタイムの Capability が自動で渡されますが、通常のヘルパー関数では `with { ... }` を明記する必要があります。
- 再現性が必要なロジックでは `PlatformRandom` ではなく `Random` を要求してください。

## 次に読むページ

- [リソース管理（Scope）と Effect Handler](scopes-and-handlers.md) — 細粒度の解放とワンショットの `handle`。
- [単体・スナップショット・PBT テスト](../guides/testing.md) — Layer を使ったテストダブルの差し替え。
