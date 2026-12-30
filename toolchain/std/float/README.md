# `std/float`

IEEE 754 bit-level utilities, constants, conversions, and total-ordering helpers for `F32` and `F64`.

Raw `F32` and `F64` implement only `PartialEq` and `PartialOrd` (not `Eq`, `Ord`, or `Hash`). Use `totalOrderCmp`, `sortTotalOrder`, `TotalOrderFloat`, or `FiniteFloat` when deterministic sorting or map keys are required.

## Key API

- Constants: `nan`, `infinity`, `negInfinity`, `negZero`, `f32Nan`, `f32Infinity`, `f32NegInfinity`
- Bit conversions: `toBits`, `fromBits`, `f32ToBits`, `f32FromBits`
- Numeric conversions: `fromInt`, `toInt`, `toF32`, `fromF32`, `fromI8`
- Total ordering: `totalOrderCmp`, `sortTotalOrder`
