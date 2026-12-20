---
title: "多言語 FFI と IBSL v1"
description: "ゼロコピー IBSL v1 Slab を共有する foreign c / rust / ts (expo/ibex CapSec) / swift / kotlin の連携仕様。"
section: "ターゲット & 実行環境"
order: 9
slug: "foreign-ffi"
---

# 多言語 FFI と IBSL v1

Tsukuyomi は `foreign c`、`foreign rust`、`foreign ts`、`foreign swift`、`foreign kotlin` の 5 つの外部言語バインディングをサポートし、**`IBSL v1`** の 64 バイト整列ゼロコピーバッファ（`Slab Int`）と選択的リンクにより、不要なブリッジの混入を防ぎます。

## ゼロコピー `IBSL v1` `Slab` {#ibsl-slab}

`Slab Int` は C11 ランタイム・Rust・Ibex TS・Swift・Kotlin・Wasm 線形メモリ（`SlabView`）間でコピーせずに共有できる 64 バイト整列バッファです。

| 関数 | シグネチャ | 説明 |
| --- | --- | --- |
| `@slab.fromList` | `List Int -> Slab Int` | リストから 64 バイト整列 `Slab` を生成 |
| `@slab.len` | `Slab a -> Int` | 要素数を返す |
| `@slab.get` | `Slab a -> Int -> a` | 指定インデックスの要素を参照 |

## `foreign c` と `foreign rust`（`TKY-ABI`） {#c-rust}

`TKY-ABI` を介して C11 および Rust の静的ライブラリを直接呼び出せます。`tky.pkg` に `c_sources` や `native_libs` を列挙し、`--emit-header` を指定すると `<module>_abi.h` が生成されます。

```tky
pub foreign c "fast_slab_checksum" fn fastChecksum : Slab Int -> Int
pub foreign rust "rust_slab_weighted_sum" fn rustWeightedSum : Slab Int -> Int

pub fn compute : List Int -> (Int, Int)
pub fn compute xs =
  let slab = @slab.fromList xs
  (fastChecksum slab, rustWeightedSum slab)
```

```tky
-- tky.pkg の例
is_main true
c_sources ["native_helper.c"]
native_libs ["rust_helper/target/release/librust_helper.a"]
```

## `foreign ts`（埋め込み `expo/ibex` と CapSec） {#ts-ibex}

`crates/tky-ibex-bridge`（`libtky_ibex.a`）は `expo/ibex`（`df84f720a958faaaaff78c425be40b92bf6266e7`）をネイティブ実行ファイル内に埋め込み、**Node.js 不要のインプロセス実行** で TypeScript を呼び出します。

- ゼロコピー `IBSL v1` `Slab` の受け渡し
- `.tky` 側 `Layer` への型付きケーパビリティコールバック
- 静的＋実行時の **Ibex CapSec** 隔離（`process.env` 等の環境参照や、`with { ... }` に含まれないケーパビリティ呼び出しを `TsEvalError`（`900003`）で拒否）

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

> [!IMPORTANT]
> `foreign ts` を使用しないバイナリ（`parallel_demo` や `schema_demo` など）には `libtky_ibex.a` のシンボル（`tky_ibex_*`）はリンクされません。

## `foreign swift` と `foreign kotlin` {#swift-kotlin}

Apple（Swift 6.3.3）および JVM/Android（Kotlin 2.5.0 / JNI）向けにも、`async` 対応かつ `Layer` コールバック付きのゼロコピー `Slab` ブリッジを備えています。

### Swift の例

```tky
pub foreign swift async "Sources/HostApi.swift" "transformSlabWithAudit"
  fn transformSlabWithAudit : Slab Int -> Int -> Slab Int ! [SwiftBridgeError] with { Clock, AuditTrail }
```

### Kotlin の例

```tky
pub foreign kotlin "src/HostApi.kt" "dev.tsukuyomi.demo.transformSlabWithAudit"
  fn transformSlabWithAudit : Slab Int -> Int -> Slab Int ! [KotlinBridgeError] with { Clock, AuditTrail }
```

| 特性 | `foreign swift` | `foreign kotlin` |
| --- | --- | --- |
| 組み込みエラー型 | `SwiftBridgeError`（`900005`） | `KotlinBridgeError`（`900006`） |
| 死んだ宣言の除去 | 未使用の `foreign swift` 宣言は DCE で自動除去 | 未使用の `foreign kotlin` 宣言は DCE で自動除去 |
| 非対応ターゲット検査 | Wasm ターゲット上でライブ宣言がある場合はコンパイル時エラー | Wasm ターゲット上でライブ宣言がある場合はコンパイル時エラー |

> [!WARNING]
> Wasm ターゲット（`wasm-core`/`wasm-jspi`/`wasm-cm`）ではライブな `foreign swift` / `foreign kotlin` 宣言は利用できません。`compiler/foreign_emit` と `cmd/tky` がコンパイル時に明示的に拒否します。
