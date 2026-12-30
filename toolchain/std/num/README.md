# `std/num`

Arbitrary-precision and exact numeric types: `BigInt`, `BigDecimal`, `Rational`, and generic `Complex a`.

`BigInt`, `BigDecimal`, and `Complex a` intentionally omit implicit `/` (`Div`) so precision and rounding modes stay explicit at call sites.

## Key API

- `BigInt`: `intToBigInt`, `bigIntDivMod`, `bigIntDiv`, `bigIntMod`, `bigIntPow` (plus `*OrRaise` variants raising `NumericError`)
- `BigDecimal`: exact base-10 arithmetic and explicit-scale `decimalDiv` with `RoundingMode`
- `Rational`: exact fraction arithmetic
- `Complex a`: generic complex numbers (`complexDecimalDiv`, `complexRationalDiv`, `complexF64Div`, `complexF32Div`)
- Re-exports core primitives from `std/internal/num_core`
