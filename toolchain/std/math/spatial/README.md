# `std/math/spatial`

Generic fixed-dimension spatial vectors (`Vec2 a`, `Vec3 a`, `Vec4 a`) parameterized by fine-grained operator traits (`Add`, `Sub`, `Mul`, `Neg`, `Div`).

## Key API

- `Vec2 a`: `vec2New`, `vec2Splat`, `vec2X`, `vec2Y`, `vec2Add`, `vec2Sub`, `vec2Mul`, `vec2Scale`, `vec2Neg`
- Parallel constructors and ops for `Vec3 a` and `Vec4 a`
- Normalization helpers require explicit `where a : Div`
