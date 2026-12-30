# `std/math/stats`

Pure statistical summary and non-parametric inference functions for `Array F64`, raising `@math.MathError` on invalid or non-finite inputs.

## Key API

- Summaries: `sortFinite`, `quantile`, `median`, `iqr`, `mad`, `pooledMad`, `hodgesLehmann`
- Distributions & tests: `erfc`, `normalCdf`, `MannWhitneyResult`
