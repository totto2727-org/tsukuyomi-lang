---
title: "多言語 FFI とゼロコピー Slab"
description: "foreign c / rust / ts（組み込み TypeScript ランタイム）/ swift / kotlin / go と、64 バイト整列ゼロコピー Slab の使い方。"
section: "ターゲット & 実行環境"
order: 9
slug: "foreign-ffi"
---

# 多言語 FFI とゼロコピー `Slab`

Tsukuyomi は `c`・`rust`・`ts`・`swift`・`kotlin`・`go` の外部関数呼び出しに対応し、64 バイト整列バッファ **`Slab Int`** をコピーせずに共有できます。使わない外部言語のランタイムは最終バイナリに含まれません。

## ゼロコピー `Slab` {#slab}

`Slab Int` はネイティブ各言語と Wasm 消費側（`SlabView`）のあいだで配列データをコピーせず受け渡すためのバッファです。

```tky
let slab = @slab.fromArray [10, 20, 30, 40]
let n = @slab.len slab
let head = @slab.get slab 0
let _ = @test.assertEq n 4
let _ = @test.assertEq head 10
```

## `foreign c` と `foreign rust` {#c-rust}

静的ライブラリや C ソースを `tky.pkg` に指定して直接呼び出せます。`--emit-header` を付けると C ABI ヘッダも出力されます。

```tky
pub foreign c "fast_slab_checksum" fn fastChecksum : Slab Int -> Int
pub foreign rust "rust_slab_weighted_sum" fn rustWeightedSum : Slab Int -> Int

pub fn compute : Array Int -> (Int, Int)
pub fn compute xs =
  let slab = @slab.fromArray xs
  (fastChecksum slab, rustWeightedSum slab)
```

```tky
-- tky.pkg
is_main true
c_sources ["native_helper.c"]
native_libs ["rust_helper/target/release/librust_helper.a"]
```

## 組み込み TypeScript ランタイム（`foreign ts`） {#ts-runtime}

Node.js を別途起動せず、プロセス内に組み込まれた TypeScript ランタイムで `.ts` 関数を呼び出せます。宣言した `with { ... }` 以外のケーパビリティや環境変数アクセスは静的に禁止され、実行エラーは `TsEvalError` になります。

```tky
pub capability PricingPolicy {
  getMultiplier : Int -> Int ! Never,
  getDiscount : Int -> Int ! Never
}

pub capability AuditTrail {
  logQuote : Int -> Unit ! Never
}

pub foreign ts "./pricing.ts" "computeQuote" fn computeQuote :
  Slab Int -> Int ! [TsEvalError] with { Clock, PricingPolicy, AuditTrail }
```

> [!NOTE]
> `foreign ts` を使わないバイナリには TypeScript ランタイムはリンクされません。

## `foreign swift` と `foreign kotlin` {#swift-kotlin}

Apple（Swift）や JVM / Android（Kotlin）のホスト API へ、`async` や `Layer` コールバック付きで `Slab` を渡せます。

```tky
-- Swift
pub foreign swift async "Sources/HostApi.swift" "transformSlabWithAudit"
  fn transformSwift : Slab Int -> Int -> Slab Int ! [SwiftBridgeError] with { Clock, AuditTrail }

-- Kotlin
pub foreign kotlin "src/HostApi.kt" "dev.tsukuyomi.demo.transformSlabWithAudit"
  fn transformKotlin : Slab Int -> Int -> Slab Int ! [KotlinBridgeError] with { Clock, AuditTrail }
```

| 項目 | `foreign swift` | `foreign kotlin` |
| --- | --- | --- |
| エラー型 | `SwiftBridgeError` | `KotlinBridgeError` |
| 未使用宣言 | 自動除去 | 自動除去 |
| Wasm ターゲット | コンパイル時エラー | コンパイル時エラー |

## `foreign go` と Go 向け逆バインディング {#go}

Go パッケージの関数を呼び出せるほか、`--emit-go` で Tsukuyomi ライブラリを Go から呼ぶクライアントパッケージも生成できます。

```tky
pub foreign go "example.com/math" "Add"
  fn goAdd : Int -> Int -> Int ! [GoError]
```

```sh
# 複数 Go パッケージの統合アーカイブ計画 + Go 向けクライアント生成
tky lang go archive --emit-go --go-package tkyclient --go-module example.com/tkyclient .
```

| 項目 | `foreign go` |
| --- | --- |
| エラー型 | `GoError` |
| 未使用宣言 | 自動除去（Go ランタイム非リンク） |
| 逆バインディング出力 | `tky build --emit-go` / `tky lang go archive --emit-go` |

> [!WARNING]
> `foreign swift` / `foreign kotlin` をライブに使用するコードは Wasm ターゲットへビルドできません。
