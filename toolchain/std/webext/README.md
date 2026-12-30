# `std/webext`

Typed Chrome Manifest V3 WebExtension capabilities with `std/schema`-validated storage and messaging. Used with `--target webext` (alias `chrome-ext`) and `tky new --webext`.

## Capabilities

- `WebExtStorage`, `WebExtRuntime`, `WebExtTabs`, `WebExtScripting`
- `WebExtAction`, `WebExtSidePanel`, `WebExtAlarms`, `WebExtContextMenus`
- `WebExtPermissions`, `WebExtI18n`

## Key Helpers

- `readStorage`, `writeStorage`, `sendMessage` (decode/encode payloads via `@schema.Schema`)
