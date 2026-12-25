# @ui_editor

Pure `.tky` headless editor package kept strictly separate from `std/ui`, `std/ui_base`, and `std/ui_web`.

- `buffer.tky`: Line-normalized `TextBuffer`, `Position`, `TextRange`, slicing, and range replacement.
- `editor.tky`: Multi-cursor/multi-selection code `EditorState`, undo/redo, soft wrap, folding, gutter markers, search/replace, diagnostics, completion hook, syntax spans, and line virtualization.
- `diff_view.tky`: LCS line diff, inline char diff, collapsible hunks, unified and side-by-side row models, and review comments.
- `rich_editor.tky`: Structured block/inline `RichDoc`, marks, normalization, atomic `RichTransaction`, and undo/redo.
