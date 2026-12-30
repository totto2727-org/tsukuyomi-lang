# `std/result`

Total sum type for explicit value-level errors (`Result a e = Ok a | Err e`) and combinators. Re-exported unqualified by `std/prelude`.

## Key API

- Type: `pub(all) type Result a e = Ok a | Err e`
- Predicates: `isOk`, `isErr`
- Extraction: `getOrElse`
- Combinators: `map`, `mapErr`, `flatMap`

## Usage

```tky
pub fn safeDivide : Int -> Int -> Result Int String
pub fn safeDivide a b =
  if b == 0 then Err "division by zero"
  else Ok (a / b)
```
