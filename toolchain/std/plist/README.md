# `std/plist`

Pure Tsukuyomi Apple Property List codec supporting XML 1.0 and binary `bplist00` inputs with deterministic XML encoding.

## Public API

- `PlistValue`, `PlistError`, `PlistErrorKind`, `PlistErrorInfo`, `toErrorInfo`
- `parse`, `parseOrRaise`, `parseBytes`, `parseBytesOrRaise`
- `parseXml`, `parseXmlOrRaise`, `encodeXml`
- `parseBinary`, `parseBinaryOrRaise`, `parseBinaryBytes`, `parseBinaryBytesOrRaise`
- Accessors: `getField`, `hasField`, `asString`, `asInt`, `asReal`, `asBool`, `asData`, `asDate`, `asArray`, `asDict`

## Security guarantees

- Rejects duplicate dictionary keys in both XML `<dict>` and binary `bplist00` dictionaries.
- Rejects internal DTD subsets (`[...]`) inside `<!DOCTYPE plist ...>`.
- Enforces bounds, offset-table, object-count, depth, DAG expansion, and cycle guards in `bplist00`.
- Rejects invalid UTF-8, unpaired UTF-16 surrogates, non-string binary dictionary keys, and non-finite binary dates.
