# WASI command adapter

The compiler embeds a freestanding wasm32 module in
`compiler/wasm_cm/command_adapter_bytes.tky`. Normal builds use this source
directly. To regenerate it after editing `command_adapter.c`, install `tkyx`,
Clang with the WebAssembly target, and wasm-ld with `--no-stack-first` support.
The checked-in module was built with Clang 21.1.8 and the linker distributed
with Rust 1.97.1. Other toolchain versions may produce different bytes.

Run from `toolchain/` (or pass `toolchain/scripts/wasm_cm/generate_command_adapter.tkyx` from the repository root) with both tools on PATH.

```sh
tkyx scripts/wasm_cm/generate_command_adapter.tkyx
```

Set `CLANG` and `WASM_LD` to select specific executables. The linker places
static data above the runtime singletons and the stack after static data.
Both must fit below the command body data base at 262144. The adapter borrows
the prelude memory and allocator. Resource handles are independent of guest
object reference counts. The command entry calls `finish` to drop retained
input and preopen handles and report any outstanding guest allocations.
