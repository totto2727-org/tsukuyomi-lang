# @ui_term

Pure `.tky` headless terminal emulator and Effect-native `PtyHost` capability kept strictly separate from `std/ui`, `std/ui_base`, and `std/ui_web`.

- `cell.tky`: Terminal cells, SGR attributes, ANSI-16, xterm-256, and truecolor palette resolution.
- `vt_parser.tky`: Streaming VT100/ANSI/CSI/OSC/UTF-8 parser preserving partial state across chunk boundaries.
- `terminal.tky`: Primary/alternate screen buffers, bounded scrollback, `DECSTBM` scroll regions, DSR replies, OSC title/CWD/palette/hyperlink/clipboard handling, and normal/line/block text selection.
- `input_encode.tky`: Key encoding (`DECCKM`, modifiers, F-keys), sanitized bracketed paste, and SGR mouse encoding.
- `pty_host.tky`: `PtyHost` capability, deterministic `MockPtyControlLayer` / `MockPtyHostLayer`, and `TermSession` helpers.
