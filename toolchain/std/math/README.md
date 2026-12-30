# `std/math`

Scalar floating-point constants and elementary math functions with finite-domain guards (`MathError` on invalid or non-finite inputs and results).

Vector geometry lives in `std/math/spatial`, and statistical inference/summaries live in `std/math/stats`.

## Key API

- Constants: `pi`, `tau`, `halfPi`, `f64Zero`, `f64One`, `f64NegOne`, `f64PosInf`, `f64NegInf`, `f64NaN`
- Error: `MathError`
- Sub-packages: `std/math/spatial` (`Vec2`, `Vec3`, `Vec4`), `std/math/stats` (`median`, `iqr`, `mad`, `pooledMad`, `hodgesLehmann`, `MannWhitneyResult`)
