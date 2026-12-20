# IDE / Info / Explain Demo Fixture

This workspace provides a compact, multi-package fixture exercised by:

- `compiler/ide/ide_test.tky` (all 10 semantic IDE commands, `--loc`, `--json`, rename preview vs `--apply` on a temp copy)
- `compiler/tkyi/tkyi_test.tky` (deterministic `.tkyi` emission, target filtering, and v1 vs `v2_fixture` breaking-change diff)
- `compiler/explain/explain_test.tky` (diagnostic and attribute lookup in text and JSON)

## Run Fixture Tests

```sh
./_build/bin/tky test examples/ide_info_explain_demo
```

`v2_fixture/` contains its own `tky.mod` so workspace discovery skips it when testing the v1 fixture.
