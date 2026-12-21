# `std/markdown` (`@markdown`)

Pure Sans-IO CommonMark / GFM Markdown batch and streaming parser with AST and
rendering helpers. (Note: XSS-safe Markdown-to-`UiNode`/HTML rendering for UI
and docs lives in `std/ui/markdown.tky`.)

## Co-located Proofs & Tests

- `std_markdown_stream.{fsl,testplan.json}`: Formal FSL 5 streaming
  specification covering chunk invariance and heading-level bounds (synced via
  `tky prove`).
- `markdown_mime_conformance_test.tky`: Co-located Markdown and MIME FSL
  testplan replay suite.
