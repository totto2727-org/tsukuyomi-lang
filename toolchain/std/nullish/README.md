# `std/nullish`

Explicit nullish value type (`Nullish a = Nullish | Present a`) representing values that may be absent or `null` (`T | null | undefined` in `.d.ts` output). Re-exported unqualified by `std/prelude`.

## Key API

- Type: `pub(all) type Nullish a = Nullish | Present a`
- Predicates: `isNullish`, `isPresent`
- Conversions: `toOption`, `fromOption`
- Combinators: `map`, `getOrElse`
