# Pure validation

Import `"std/validation" as @validation` and `"std/schema" as @schema`.
Use `@validation.Port.decode 443` for a plain value. A record with a field
of type `@validation.Port` can derive Schema and validate incoming JSON.

| Type | Accepted values |
| --- | --- |
| NonEmptyString | At least one Unicode scalar value |
| TrimmedNonEmpty | Nonempty, with no surrounding Unicode whitespace |
| AsciiString | Zero or more ASCII bytes |
| Email | ASCII local part of 1–64 letters, digits or `_+.-`, with no leading, trailing or repeated dot, one @ and two or more DNS labels, 254 bytes maximum |
| PositiveInt | Greater than zero |
| NonNegInt | Zero or greater |
| Port | 0 through 65535 inclusive |

The predicates preserve the input. `utf8Length` returns -1 for invalid UTF-8.
Use `isValidUtf8` with upper bounds. `isAsciiAlpha`, `isAsciiDigit` and
`isAsciiAlnum` require at least one character. `matchesPattern pattern text`
performs a search and returns false for invalid patterns.

Derived JSON Schema includes supported numeric comparisons, scalar length
limits, email format and portable literal patterns. Runtime decoding still
checks the full predicate. No predicate performs I/O or checks deliverability.
