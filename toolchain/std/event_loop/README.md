# Cooperative timer loop

Run `@event_loop.run count resume` with a callback taking a zero-based task
ID and phase. All tasks start ready at phase zero. Return `Wait ms` to
schedule the next phase, `Done` to finish one task, or `Failed reason` to
stop the loop and discard pending work. A zero delay yields to ready peers.
Valid delays range from 0 to 2147483647 milliseconds. Equal deadlines are
FIFO. The sorted queue has linear insertion cost and suits small groups.

Callbacks run to completion on one thread. Keep them short. Blocking I/O
inside a callback stalls every task. The loop overlaps timers only and does
not resume arbitrary fiber stacks or parallelize CPU work.

The loop sleeps until the earliest deadline. JSPI suspends via a Promise
in [the JS wrapper](../../compiler/codegen_wasm/js_wrapper.tky). WASI
Command blocks on one monotonic clock pollable in [the adapter](../../scripts/wasm_cm/command_adapter.c).
The adapter rejects fiber imports, so the callback phase carries the
continuation explicitly on both hosts.

From `toolchain/` with the project dependencies and JS packages available,
run the explicit timing comparison on an idle host.

```sh
tky test --no-sync std/event_loop
tky test --e2e --no-sync std/event_loop
app=../examples/wasm_cm_demo/event_loop_app
mkdir -p _build
tky build --target wasm-cm "$app" -o _build/timers.wasm
wasmtime _build/timers.wasm
tky build --target wasm-jspi --emit-js "$app" -o _build/js-timers.wasm
node _build/js-timers.mjs
```

The example checks completion order (1 then 0), fail-fast cancellation,
and a saving of over 100 ms against sequential 300 ms and 200 ms sleeps.
