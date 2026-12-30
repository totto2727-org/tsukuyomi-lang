---
title: "プロジェクト構成（tky.mod & tky.pkg）"
description: "モジュールとパッケージの階層、tky.mod と tky.pkg、同一ディレクトリでのテスト規約を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "モジュールとパッケージ"
groupOrder: 3
order: 1
slug: "language/packages"
---

# プロジェクト構成（tky.mod & tky.pkg）

Tsukuyomi は、モジュールルートに置く `tky.mod` と、各パッケージディレクトリに置く `tky.pkg` の 2 つの宣言的マニフェストで依存関係を管理します。

## モジュールルート（`tky.mod`）

`std` 名前空間は標準ライブラリ用に予約されています。

```tky.mod
module "acme/billing"
version "0.1.0"
default_main "cmd/server"
```

実行可能パッケージ（`is_main true`）が複数ある場合、`default_main` で指定したパッケージが `tky run .` や `tky build .` の既定のエントリポイントになります。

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

- `import`: 本番ビルドや実行に含まれる依存パッケージ。
- `test_import`: テスト専用の依存パッケージ。本番の依存グラフ（DAG）や循環参照チェックの対象から完全に除外されます。

## パッケージ内のファイル規約

同じディレクトリ内にある `.tky` ファイルは、ひとつの名前空間を共有します。

- `*.tky` — ライブラリおよび実行コード
- `*_wbtest.tky` — 非公開ヘルパーにもアクセスできるホワイトボックステスト
- `*_test.tky` — 公開 API だけを対象に検証するブラックボックステスト
- `*_fsl_oracle_test.tky` / `*_fsl_adapter_test.tky` — FSL 適合テスト
- `*.fsl` — パッケージと同じディレクトリに置く FSL 5 形式仕様モデル
- `README.md` — `tky doc` が `/api/` ページへそのまま掲載する概要ドキュメント

## マルチモジュールワークスペース

複数のモジュールをまたいで開発する場合は、`tky work`（`init`、`use`、`sync`、`tree`、`metadata`）を使います。

## 次に読むページ

- [Import・prelude・pub export](imports-and-prelude.md) — エイリアスの規則と再公開の仕組み。
- [マニフェストリファレンス（tky.mod & tky.pkg）](../reference/manifest.md) — `tky.mod` と `tky.pkg` の全ディレクティブ一覧。
