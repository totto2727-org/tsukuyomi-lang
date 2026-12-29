# std/bench

Pure standard-library benchmark policy capabilities (`BenchPolicy`, `ComparePolicy`),
preset `Layer` definitions, pure `BenchSpec` pipeline combinators (`benchSpecFromLayers`,
`defaultBenchSpec`, `withComparePolicy`, `withThreshold`, `withStrictCompare`,
`withBenchPolicy`, `withWarmup`, `withIterations`, `withRunParams`), and lightweight
measurement helpers (`measurePure`, `measureWithMut`, `measurePureWith`, `measureWithMutWith`)
consumed by `tky test --bench`.

Precedence is unified across the toolchain:

`CLI flags > per-benchmark Layer > tky.pkg > defaults`
