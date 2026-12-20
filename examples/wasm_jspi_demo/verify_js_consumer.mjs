// End-to-end JS/TS consumer verification of Tsukuyomi Zero-LLVM Wasm + V8 JSPI + real Effect TS (effect@4.1.5)
// Tests all required behaviors on Node v26 WebAssembly.promising / WebAssembly.Suspending.

import assert from "node:assert/strict";
import { Cause, Context, Duration, Effect, Exit, Fiber, Layer } from "effect";
import {
  loadModule,
  AuditLog,
  RiskRejectedError,
} from "./_build/wasm/wasm_jspi_demo.mjs";

const mod = await loadModule();
assert.equal(mod.liveAllocations(), 0n, "initial liveAllocations must be 0n");

// (a) 4x60ms concurrent @clock.sleepMs via @fiber.zip completes in < 160ms (through Effect.gen + Effect.runPromise)
const sleepElapsed = await Effect.runPromise(
  Effect.gen(function* () {
    return yield* mod.effects.demoConcurrentSleep();
  })
);
assert.ok(
  sleepElapsed < 160n,
  `Expected 4x60ms concurrent sleep < 160ms, got ${sleepElapsed}ms`
);

// (b) Pure CPU heavyFib automatically yields at compiler-inserted safepoints via JSPI
const interleavedTicks = await Effect.runPromise(mod.effects.demoAutoYield());
assert.ok(
  interleavedTicks > 0n,
  `Expected interleaved_ticks > 0 before heavyFib finishes, got ${interleavedTicks}`
);

// (c) Effect.scoped + SlabView.scopedFromBigInts zero-copy IBSL v1 mutation on wasm.memory.buffer
//     plus SlabView.scoped for Wasm-returned Slabs, with deterministic Perceus RC release on Scope exit!
const { sum1, sum2, doubleArr } = await Effect.runPromise(
  Effect.scoped(
    Effect.gen(function* () {
      const slab = yield* mod.SlabView.scopedFromBigInts([
        100n,
        200n,
        300n,
        400n,
        500n,
      ]);
      assert.equal(slab.ptr % 64, 0, "IBSL v1 Slab pointer must be 64-byte aligned");
      assert.equal(slab.magic, "IBSL", "IBSL v1 magic must be 'IBSL'");
      assert.equal(slab.version, 1, "IBSL v1 version must be 1");
      assert.equal(slab.length, 5, "IBSL v1 length must be 5");
      assert.equal(slab.elemSize, 8, "IBSL v1 elem_size must be 8");
      assert.equal(
        slab.data.buffer,
        mod.memory.buffer,
        "SlabView.data must alias wasm.memory.buffer zero-copy"
      );
      assert.equal(
        slab.data.byteOffset,
        slab.ptr + 64,
        "IBSL v1 payload must start at ptr + 64"
      );

      // Verify byte-for-byte header on raw memory.buffer
      const rawHdr = new DataView(mod.memory.buffer, slab.ptr, 64);
      assert.equal(
        rawHdr.getUint32(8, true),
        7,
        "TkyObjHeader.kind must be TKY_OBJ_SLAB (7)"
      );
      assert.equal(
        rawHdr.getUint32(24, true),
        0x4c534249,
        "raw header magic must be 'IBSL' LE"
      );
      assert.equal(rawHdr.getUint32(28, true), 1, "raw header version must be 1");
      assert.equal(rawHdr.getBigUint64(32, true), 5n, "raw header len must be 5n");
      assert.equal(
        rawHdr.getBigUint64(40, true),
        8n,
        "raw header elem_size must be 8n"
      );

      const s1 = yield* mod.effects.compute_sumSlab(slab);
      assert.equal(
        s1,
        1500n,
        "Wasm must read JS-allocated SlabView zero-copy (100+200+300+400+500 = 1500)"
      );

      // Mutate directly in wasm.memory.buffer via BigInt64Array (zero copy) and verify Wasm sees it!
      slab.data[0] = 1000n;
      const s2 = yield* mod.effects.compute_sumSlab(slab);
      assert.equal(
        s2,
        2400n,
        "Wasm must immediately observe in-place BigInt64Array mutation"
      );

      // Also verify Wasm-returned Slab managed by Effect.Scope
      const wasmSlab = yield* mod.SlabView.scoped(
        mod.effects.compute_makeDoubleSlab(7n)
      );
      assert.equal(wasmSlab.magic, "IBSL");
      assert.equal(wasmSlab.version, 1);

      return { sum1: s1, sum2: s2, doubleArr: wasmSlab.toArray() };
    })
  )
);
assert.deepEqual(doubleArr, [7n, 14n, 21n, 28n]);
assert.equal(
  mod.liveAllocations(),
  0n,
  "Effect.scoped must deterministically release all SlabView Perceus RC allocations"
);

// (d) Real Effect v4 Context.Service + Layer.succeed composed via .pipe(Layer.provideMerge(...))
//     with Effect.sleep inside TS capability suspending/resuming Wasm via JSPI,
//     plus Effect.catchTag("RiskRejected", ...) and Effect.runPromiseExit typed Failure check!
const cancelElapsedInTky = await Effect.runPromise(
  mod.effects.demoCancelAndScope()
);
assert.ok(
  cancelElapsedInTky < 150n,
  `Expected .tky cancel < 150ms, got ${cancelElapsedInTky}ms`
);

const ConsumerTag = Context.Service("ConsumerTag");
const auditEvents = [];

const auditLogLayer = Layer.succeed(AuditLog, {
  record: (msg) =>
    Effect.sleep(Duration.millis(1)).pipe(
      Effect.andThen(
        Effect.sync(() => {
          auditEvents.push(msg);
        })
      )
    ),
});
const consumerTagLayer = Layer.succeed(ConsumerTag, { name: "effect-v4-jspi" });
const fullLayer = auditLogLayer.pipe(Layer.provideMerge(consumerTagLayer));

const t0 = performance.now();
const exit = await Effect.runPromiseExit(
  Effect.gen(function* () {
    const tag = yield* ConsumerTag;
    assert.equal(tag.name, "effect-v4-jspi");
    return yield* mod.effects.compute_scopedCancelZip(-9n);
  }).pipe(Effect.provide(fullLayer))
);
const jsCancelElapsed = Math.floor(performance.now() - t0);

assert.ok(Exit.isFailure(exit), "Expected typed Failure exit");
const failure = Cause.squash(exit.cause);
assert.ok(
  failure instanceof RiskRejectedError,
  "Failure must be an instance of Data.TaggedError RiskRejectedError"
);
assert.equal(failure._tag, "RiskRejected", "Error _tag must be RiskRejected");
assert.equal(
  failure.reason,
  "negative risk score",
  "Error field reason must match"
);
assert.ok(
  jsCancelElapsed < 150,
  `Expected JS-level sibling cancel < 150ms (sibling slept 500ms), got ${jsCancelElapsed}ms`
);
assert.ok(auditEvents.includes("scope:acquired"), "Scope acquire must have run");
assert.ok(
  auditEvents.includes("scope:released"),
  "Scope release finalizer must have run deterministically"
);
assert.ok(
  auditEvents.includes("score=-9"),
  "Effect TS AuditLog capability must have recorded score=-9"
);

// Real Effect.catchTag("RiskRejected", ...) recovery
const recovered = await Effect.runPromise(
  mod.effects.compute_scopedCancelZip(-3n).pipe(
    Effect.provide(fullLayer),
    Effect.catchTag("RiskRejected", (e) =>
      Effect.succeed(`recovered:${e.reason}`)
    )
  )
);
assert.equal(recovered, "recovered:negative risk score");

// (e) Effect TS Effect.timeoutOption / Fiber.interrupt -> Wasm @scope.acquireRelease finalizer test!
// (e1) Direct Wasm @scope.acquireRelease + 500ms sleep interrupted by Effect.timeoutOption(25ms)
const interruptEvents = [];
const interruptAuditLayer = Layer.succeed(AuditLog, {
  record: (msg) =>
    Effect.sleep(Duration.millis(1)).pipe(
      Effect.andThen(
        Effect.sync(() => {
          interruptEvents.push(msg);
        })
      )
    ),
});

const t1 = performance.now();
const timeoutRes = await Effect.runPromise(
  mod.effects.compute_scopedLongSleep(500n).pipe(
    Effect.timeoutOption(Duration.millis(25)),
    Effect.provide(interruptAuditLayer)
  )
);
const timeoutElapsed = Math.floor(performance.now() - t1);

assert.equal(timeoutRes._tag, "None", "Effect.timeoutOption must time out after 25ms");
assert.ok(
  timeoutElapsed < 150,
  `Expected Effect.timeoutOption interrupt < 150ms (Wasm slept 500ms), got ${timeoutElapsed}ms`
);
assert.ok(
  interruptEvents.includes("interrupt-scope:acquired"),
  "Wasm @scope.acquireRelease acquire must have run before timeout"
);
assert.ok(
  interruptEvents.includes("interrupt-scope:released"),
  "Wasm @scope.acquireRelease release finalizer must run deterministically on Effect.timeout interrupt"
);

// (e2) Fiber.interrupt propagating into Wasm @fiber.zip child fiber + @scope.acquireRelease
const zipInterruptEvents = [];
const zipInterruptLayer = Layer.succeed(AuditLog, {
  record: (msg) =>
    Effect.sync(() => {
      zipInterruptEvents.push(msg);
    }),
});

const t2 = performance.now();
const fiber = Effect.runFork(
  mod.effects.compute_scopedCancelZip(10n).pipe(Effect.provide(zipInterruptLayer))
);
await Effect.runPromise(Effect.sleep(Duration.millis(25)));
await Effect.runPromise(Fiber.interrupt(fiber));
const fiberInterruptElapsed = Math.floor(performance.now() - t2);

assert.ok(
  fiberInterruptElapsed < 150,
  `Expected Fiber.interrupt on @fiber.zip < 150ms (child slept 500ms), got ${fiberInterruptElapsed}ms`
);
assert.ok(
  zipInterruptEvents.includes("scope:acquired"),
  "Child @scope.acquireRelease acquire must have run"
);
assert.ok(
  zipInterruptEvents.includes("scope:released"),
  "Child @scope.acquireRelease release finalizer must run deterministically on Fiber.interrupt"
);

// (f) Perceus RC zero-leak verification!
const leaks = mod.liveAllocations();
assert.equal(leaks, 0n, `Expected liveAllocations() === 0n, got ${leaks}`);

console.log(
  `[JS-CONSUMER OK] sleep=${sleepElapsed}ms autoYieldTicks=${interleavedTicks} slabSum=${sum1}->${sum2} cancelTky=${cancelElapsedInTky}ms cancelJs=${jsCancelElapsed}ms timeoutInterrupt=${timeoutElapsed}ms fiberInterrupt=${fiberInterruptElapsed}ms liveAllocations=${leaks}n`
);
