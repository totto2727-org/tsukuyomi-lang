# `std/nullable`

Explicit nullable value type (`Nullable a = Null | Value a`) distinguishing JSON `null` from missing keys (`Option`) in `std/schema` and TypeScript `.d.ts` output (`T | null`). Re-exported unqualified by `std/prelude`.

## Key API

- Type: `pub(all) type Nullable a = Null | Value a`
- Predicates: `isNull`, `isValue`
- Conversions: `toOption`, `fromOption`
- Combinators: `map`, `getOrElse`
