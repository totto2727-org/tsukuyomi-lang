# `std/prelude`

Default prelude package automatically loaded into Tsukuyomi packages (except `std/prelude` itself and its four base packages). Re-exports core optional and error-value ADTs via `pub export` with zero direct `pub` definitions.

## Re-exported Symbols

- `@option`: `Option`, `None`, `Some`
- `@result`: `Result`, `Ok`, `Err`
- `@nullable`: `Nullable`, `Null`, `Value`
- `@nullish`: `Nullish`, `Present`

## Usage

All re-exported types and constructors are available unqualified without adding `"std/prelude"` to `tky.pkg`:

```tky
pub fn parsePositive : Int -> Result (Option Int) String
pub fn parsePositive n =
  if n < 0 then Err "negative"
  else if n == 0 then Ok None
  else Ok (Some n)
```
