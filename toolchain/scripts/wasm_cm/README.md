# WASI command adapter

The compiler embeds a freestanding wasm32 module in
`compiler/wasm_cm/command_adapter_bytes.tky`. Normal builds use this source
directly. To regenerate it after editing `command_adapter.zig`, install `tkyx`
and Zig 0.17.1 (which bundles `wasm-ld` with `--no-stack-first` support).
Run from `toolchain/` (or pass `toolchain/scripts/wasm_cm/generate_command_adapter.tkyx`
from the repository root) with `zig` on `PATH`:

```sh
tkyx scripts/wasm_cm/generate_command_adapter.tkyx
```

Internally, the generator compiles the freestanding wasm32 object and links it
against the shared prelude memory layout:

```sh
zig build-obj -j1 -target wasm32-freestanding -mcpu=generic+bulk_memory -OReleaseSmall \
  scripts/wasm_cm/command_adapter.zig -femit-bin=adapter.o
zig wasm-ld --no-stack-first --no-entry --import-memory --global-base=2048 \
  --export-dynamic --strip-all adapter.o -o adapter.wasm
```

The linker places static data above the runtime singletons and the stack after
static data. Both must fit below the command body data base at 262144. The
adapter borrows the prelude memory and allocator. Resource handles are
independent of guest object reference counts. The command entry calls `finish`
to drop retained input and preopen handles and report any outstanding guest
allocations.
