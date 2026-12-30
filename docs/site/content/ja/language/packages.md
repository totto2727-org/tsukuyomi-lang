---
title: "プロジェクト構成（tky.mod & tky.pkg）"
description: "モジュールとパッケージの階層、tky.mod / tky.pkg、同一ディレクトリテスト規約を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "モジュールとパッケージ"
groupOrder: 3
order: 1
slug: "language/packages"
---

# プロジェクト構成（`tky.mod` & `tky.pkg`）

Tsukuyomi は、モジュールルートの `tky.mod` と各パッケージディレクトリの `tky.pkg` の 2 種類の宣言的マニフェストで依存関係を管理します。

## モジュールルート（`tky.mod`）

`std` 名前空間は標準ライブラリ用に予約されています。

```tky.mod
module "acme/billing"
version "0.1.0"
default_main "cmd/server"
```

複数の実行可能パッケージ（`is_main true`）がある場合、`default_main` が `tky run .` / `tky build .` の既定エントリになります。

## パッケージマニフェスト（`tky.pkg`）

```tky.pkg
is_main true
import {
  "std/http"
  "std/json"
  "acme/billing/core"
}
test_import {
  "std/oracle"
  "std/pbt"
}
```

- `import`: 本番ビルド・実行に含まれる依存パッケージ。
- `test_import`: テスト専用依存。本番の DAG および循環参照検査から完全に除外されます。

## パッケージ内ファイル規約

同一ディレクトリ内の `.tky` ファイルは同じ名前空間を共有します。

- `*.tky` — ライブラリ／実行コード
- `*_wbtest.tky` — 非公開ヘルパーにもアクセスできるホワイトボックステスト
- `*_test.tky` — 公開 API のみを検証するブラックボックステスト
- `*_fsl_oracle_test.tky` / `*_fsl_adapter_test.tky` — FSL 適合テスト
- `*.fsl` — パッケージに隣接する FSL 5 形式仕様モデル
- `README.md` — `tky doc` が `/api/` ページへそのまま表示する概要ドキュメント

## マルチモジュールワークスペース

複数モジュールを横断開発する際は `tky work`（`init`, `use`, `sync`, `tree`, `metadata`）を利用します。

## 次に読むページ

- [Import・`prelude`・`pub export`](imports-and-prelude.md) — エイリアス規則と再公開の仕組み。
- [マニフェストリファレンス](../reference/manifest.md) — `tky.mod` / `tky.pkg` の全ディレクティブ一覧。
