# `std/option`

Total optional value type (`Option a = None | Some a`) and pure combinators. Re-exported unqualified by `std/prelude`.

## Key API

- Type: `pub(all) type Option a = None | Some a`
- Predicates: `isSome`, `isNone`
- Extraction: `getOrElse`, `expectSome` (requires `Test`)
- Combinators: `map`, `flatMap`

## Usage

```tky
pub fn doubleFirst : Array Int -> Int
pub fn doubleFirst xs =
  @array.get xs 0
    |> @option.map (\x -> x * 2)
    |> @option.getOrElse 0
```
