# `std/schema` (`@schema`)

Derived and handwritten codecs preserve the distinct missing and null
semantics of `Option T`, `Nullable T`, `Nullish T` and `Option (Nullable T)`.

Use `schema.decodeJson` and `@schema.decodeString` for fail-fast decoding.
Use `@schema.decodeStringAll Order.schema input 32` or
`@schema.decodeAll Order.schema json 32` for a Result containing the value
or a nonempty list of DecodeError values. Read an error with
`@schema.decodeErrorParts`. The global error limit is clamped to 1–100.
Collection stops as soon as the limit is reached. Parsing still needs
a separate input size limit.

Unknown keys precede declared fields. Fields follow declaration order.
Lists and arrays use ascending indexes. Maps use map key order. A failed
base decoder skips all dependent predicates. A failed tag skips all payloads.
A record `where` predicate runs after every field succeeds. Its failure
uses the path of the record itself.

## Handwritten schemas

Define the implementation in the package that owns the concrete type.

```tky
impl @schema.Schema for Uuid {
  schema = \_ -> @schema.withFormat "uuid" (@schema.transform decodeUuidString toString (@schema.string ()))
}
```

Use one implementation or one deriving clause per type. Both provide
`T.schema`. A single custom record payload uses the tagged object's
`value` key. Other record payloads retain their flattened representation.

Replace three-field literals with `@schema.make dec enc js`. This constructor
adapts a single failure to a list. For composite values, use combinators or
provide the fourth field, `collect`. Rebuild dependent packages together.

## Wire migration

Uuid, DateTime, Url, Ipv4, Ipv6, IpAddr and semver.Version encode as strings.
DateTime normalizes to UTC milliseconds in the four-digit year range.
Use validated values when encoding publicly constructible records.

The new decoders reject old IP and Version objects. These examples show the change.

- `IpAddr` changes from `{"_tag":"V4","a":192,"b":0,"c":2,"d":1}` to `"192.0.2.1"`.
- `Version` changes from `{"build":["build","7"],"major":1,"minor":2,"patch":3,"prerelease":[{"_tag":"PreAlphaNum","value":"rc"},{"_tag":"PreNumeric","value":1}]}` to `"1.2.3-rc.1+build.7"`.

Pause writes and back up the data. Decode with the old schema and write a
separate copy using the IP and SemVer formatters. Convert nested fields such
as `addr` in a CIDR record and `Comparator.version` too. Decode the copy
with the new schema and compare counts and values, including build metadata
with `@semver.eqWithBuild`, before switching readers and writers.

## Co-located proofs and tests

- `std_schema_nullability.{fsl,testplan.json}` covers the distinction between absent, null and present values.
- `schema_conformance_wbtest.tky` covers JSON combinators and immutable collections.
- `collect_wbtest.tky` covers bounded collection in records, containers and ADTs.
