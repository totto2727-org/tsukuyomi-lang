---
title: "マニフェストリファレンス（tky.mod & tky.pkg）"
description: "tky.mod と tky.pkg の全ディレクティブ（import・prelude・targets・link・snapshots・run_store）の一覧。"
section: "リファレンス"
sectionOrder: 4
group: ""
groupOrder: 0
order: 2
slug: "reference/manifest"
---

# マニフェストリファレンス（`tky.mod` & `tky.pkg`）

## `tky.mod` ディレクティブ

| ディレクティブ | 例 | 説明 |
| --- | --- | --- |
| `module` | `module "acme/app"` | 必須の一意モジュール名（`std` は予約済み） |
| `version` | `version "0.1.0"` | セマンティックバージョン |
| `default_main` | `default_main "cmd/app"` | 複数 `is_main true` パッケージ時の既定エントリ |
| `check_plugins` | `check_plugins [...]` | `tky check` が実行する Core Wasm lint プラグイン |

## `tky.pkg` ディレクティブ

| ディレクティブ | 説明 |
| --- | --- |
| `is_main true\|false` | 実行可能パッケージ宣言 |
| `import { ... }` | 本番依存（衝突回避時のみ `as @alias` を指定） |
| `test_import { ... }` | テスト専用依存（本番ビルド DAG から除外） |
| `prelude { ... }` | カスタム prelude パッケージ（末尾 `prelude`、`pub export` のみ、`as` 禁止） |
| `supported_targets [...]` | 対応ターゲット制限（既定 `["native", "wasm-jspi", "wasm-cm"]`） |
| `targets { "<file>" [...] }` | 個別ソースファイルのコンパイル対象ターゲット指定 |
| `target native\|wasm-jspi\|wasm-cm { ... }` | ターゲット別 `import`, `test_import`, `native_libs`, `darwin_link_flags`, `linux_link_flags`, `js_host`, `wit_plug` |
| `link { <target> { ... } }` | 成果物オプション: `emit_header`, `emit_js`, `emit_wit` |
| `snapshots { ... }` | スナップショット保存設定（`store`, `dir`, `repo`, `branch`, `prefix`） |
| `run_store { ... }` | ベンチマーク RunStore 設定（`backend`, `compare_mode`） |

## 廃止済みディレクティブ

- `c_sources`: 直接 LLVM バックエンドで拒否されます。事前ビルド済みアーカイブを `native_libs` で渡してください。
- `binaryen` / `wasm-opt` 用マニフェスト設定: 撤廃されました。`--release` で直接最適化します。

## 設定例

```tky.pkg
is_main false
supported_targets ["native", "wasm-jspi", "wasm-cm"]
import {
  "std/json"
  "std/schema"
}
test_import {
  "std/oracle"
}
link {
  wasm-jspi {
    emit_js true
  }
  wasm-cm {
    emit_wit true
  }
}
```

## 次に読むページ

- [標準ライブラリ一覧](stdlib.md) — 全 123 パッケージ。
- [診断コード・属性リファレンス](diagnostics.md) — `TKY-LINT-016`、`TKY-LINT-021`、`TKY-PKG-TARGET-002` 等。
