---
title: "マニフェストリファレンス（tky.mod & tky.pkg）"
description: "tky.mod と tky.pkg で使える全ディレクティブ（import・prelude・targets・link・snapshots・run_store）のリファレンス。"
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
| `module` | `module "acme/app"` | 必須の一意なモジュール名（`std` は予約済み） |
| `version` | `version "0.1.0"` | セマンティックバージョンの文字列 |
| `default_main` | `default_main "cmd/app"` | `is_main true` のパッケージが複数あるときの既定エントリポイント |
| `check_plugins` | `check_plugins [...]` | `tky check` が実行する Core Wasm lint プラグイン |

## `tky.pkg` ディレクティブ

| ディレクティブ | 説明 |
| --- | --- |
| `is_main true\|false` | 実行可能なエントリポイントとしてパッケージをマーク |
| `import { ... }` | 本番依存（名前衝突を避ける場合のみ `"pkg/path" as @alias` を指定） |
| `test_import { ... }` | テスト専用依存（本番ビルドの DAG からは除外） |
| `prelude { ... }` | カスタム prelude パッケージ（パス末尾が `prelude`、`pub export` のみ可、`as @alias` は禁止） |
| `supported_targets [...]` | パッケージが対応するターゲットの制限（既定 `["native", "wasm-jspi", "wasm-cm"]`） |
| `targets { "<file>" [...] }` | 個別ソースファイルのビルド対象ターゲットを指定 |
| `target native\|wasm-jspi\|wasm-cm { ... }` | ターゲット別の `import`, `test_import`, `native_libs`, `darwin_link_flags`, `linux_link_flags`, `js_host`, `wit_plug` |
| `link { <target> { ... } }` | 成果物の出力オプション: `emit_header`, `emit_js`, `emit_wit` |
| `snapshots { ... }` | スナップショット保存先の設定（`store`, `dir`, `repo`, `branch`, `prefix`） |
| `run_store { ... }` | ベンチマーク RunStore の設定（`backend`, `compare_mode`） |

## 廃止されたディレクティブ

- `c_sources` — LLVM バックエンドではエラーとして拒否されます。事前ビルド済みのアーカイブを `native_libs` でリンクしてください。
- `binaryen` / `wasm-opt` 用のマニフェスト設定 — 廃止されました。最適化は `--release` で行います。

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

- [標準ライブラリ一覧（全 123 パッケージ）](stdlib.md) — `import` できる全 123 パッケージの分類。
- [診断コード・属性リファレンス](diagnostics.md) — マニフェスト関連の診断コード（`TKY-LINT-016`・`TKY-LINT-021`・`TKY-PKG-TARGET-002` など）。
