# `std/ui` (`@ui`)

`std/ui` is Tsukuyomi's pure, zero-VDOM core UI package. It depends only on
`std/core`, `std/option`, `std/result`, and `std/quote`, keeping minimal UI
applications free of extra transitive packages.

## Core Modules

- **`reactive.tky`**: Fine-grained `ReactiveScope`, `Signal`, `ReadSignal`,
  `Computed`, `createEffect`, `batch`, `untrack`, and LIFO `onCleanup` with
  integer node/owner IDs to avoid Perceus reference cycles.
- **`tokens.tky`**: Design tokens (`Tokens`, `ColorRgba`, `SpacingScale`,
  `RadiusScale`, `TypographyScale`), `LayoutStyle` (with the 30-int slab
  encoding), `A11yProps`, and `AriaRole`.
- **`vocabulary.tky`**: Central-registry-free `UiNode`, zero-VDOM
  `TemplatePlan`, `SlotBinding`, `VirtualListState`, `mountTemplate`, and a
  pure `.tky` fallback layout solver (`computePureTreeLayout`).
- **`host.tky`**: Abstract capabilities (`RendererHost`, `Vocabulary`,
  `WindowHost`, `ClipboardHost`, `StorageHost`, `FileDialogHost`) with
  headless/in-memory test layers.
- **`program.tky`**: MVU `Program`, `Command`, `Query`, `Subscription`, and
  `MountedApp` lifecycle helpers.
- **`view.tky`**: Mandatory `comptime` `@ui.view`, `@ui.compileView`, and
  `@ui.viewSkeletonPlan` backed by `@quote.Expr`. Non-static view expressions
  fail at compile time with zero silent runtime fallback.
- **`markdown.tky`**: Zero-dependency, XSS-safe Markdown parser and renderer
  providing `MarkdownInline`, `MarkdownBlock`, `MarkdownTocEntry`,
  `parseMarkdown`, `parseMarkdownWithToc`, `escapeMarkdownHtml`,
  `sanitizeMarkdownUrl`, `markdownBlocksToUiNode`, `@ui.markdown`, and
  `@ui.markdownHtml`.
- **`std_ui_markdown.fsl`**: Co-located FSL 5 specification modeling URL
  allowlist sanitization and HTML entity escaping (synced via
  `tky prove`).
- **`std_ui_signal_scope.fsl` / `.testplan.json`**: Co-located FSL 5
  specification for Signal `ReactiveScope` lifecycle and cleanup invariants.

## XSS-Safe Markdown

`@ui.markdown` and `@ui.markdownHtml` are safe by default:

- Raw HTML tags and attribute delimiters (`&`, `<`, `>`, `"`, `'`) are escaped
  via `escapeMarkdownHtml`.
- Link URLs pass through `sanitizeMarkdownUrl`, which strips leading/trailing
  ASCII whitespace and control chars, rejects embedded control chars,
  backslashes, and protocol-relative `//` URLs, and allowlists `http://`,
  `https://`, `mailto:`, `#`, `/`, `./`, `../` (case-insensitive scheme
  matching), as well as safe schemeless relative paths (e.g. `guides/intro`,
  `ja/`) without `:`, `\`, or `&` in the first segment.
- External `http://` and `https://` links automatically receive
  `rel="noopener noreferrer"`.
