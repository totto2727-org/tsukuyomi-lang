// End-to-end JS/TS consumer verification of Tsukuyomi Zero-LLVM Wasm + V8 JSPI
// Tests all 5 required behaviors on Node v26 WebAssembly.promising / WebAssembly.Suspending.

import assert from "node:assert/strict";
import { loadModule, Layer, TkyTaggedError } from "./_build/wasm/wasm_jspi_demo.mjs";

const mod = await loadModule();
assert.equal(mod.liveAllocations(), 0n, "initial liveAllocations must be 0n");

// (a) 4x60ms concurrent @clock.sleepMs via @fiber.zip completes in < 160ms
const sleepElapsed = await mod.fn.demoConcurrentSleep();
assert.ok(
  sleepElapsed < 160n,
  `Expected 4x60ms concurrent sleep < 160ms, got ${sleepElapsed}ms`
);

// (b) Pure CPU heavyFib automatically yields at compiler-inserted safepoints via JSPI
const interleavedTicks = await mod.fn.demoAutoYield();
assert.ok(
  interleavedTicks > 0n,
  `Expected interleaved_ticks > 0 before heavyFib finishes, got ${interleavedTicks}`
);

// (c) Zero-copy IBSL v1 Slab created in JS (SlabView.fromBigInts) consumed directly in Wasm
//     and verified byte-for-byte on memory.buffer without serialization!
const slab = mod.SlabView.fromBigInts([100n, 200n, 300n, 400n, 500n]);
assert.equal(slab.ptr % 64, 0, "IBSL v1 Slab pointer must be 64-byte aligned");
assert.equal(slab.magic, "IBSL", "IBSL v1 magic must be 'IBSL'");
assert.equal(slab.version, 1, "IBSL v1 version must be 1");
assert.equal(slab.length, 5, "IBSL v1 length must be 5");
assert.equal(slab.elemSize, 8, "IBSL v1 elem_size must be 8");
assert.equal(slab.data.buffer, mod.memory.buffer, "SlabView.data must alias wasm.memory.buffer zero-copy");
assert.equal(slab.data.byteOffset, slab.ptr + 64, "IBSL v1 payload must start at ptr + 64");

// Verify byte-for-byte header on raw memory.buffer
const rawHdr = new DataView(mod.memory.buffer, slab.ptr, 64);
assert.equal(rawHdr.getUint32(8, true), 7, "TkyObjHeader.kind must be TKY_OBJ_SLAB (7)");
assert.equal(rawHdr.getUint32(24, true), 0x4c534249, "raw header magic must be 'IBSL' LE");
assert.equal(rawHdr.getUint32(28, true), 1, "raw header version must be 1");
assert.equal(rawHdr.getBigUint64(32, true), 5n, "raw header len must be 5n");
assert.equal(rawHdr.getBigUint64(40, true), 8n, "raw header elem_size must be 8n");

const sum1 = await mod.fn.compute_sumSlab(slab);
assert.equal(sum1, 1500n, "Wasm must read JS-allocated SlabView zero-copy (100+200+300+400+500 = 1500)");

// Mutate directly in wasm.memory.buffer via BigInt64Array (zero copy) and verify Wasm sees it!
slab.data[0] = 1000n;
const sum2 = await mod.fn.compute_sumSlab(slab);
assert.equal(sum2, 2400n, "Wasm must immediately observe in-place BigInt64Array mutation");
slab.release();

// Also verify Wasm-returned Slab is zero-copy readable in JS
const wasmSlab = await mod.fn.compute_makeDoubleSlab(7n);
assert.equal(wasmSlab.magic, "IBSL");
assert.equal(wasmSlab.version, 1);
assert.deepEqual(wasmSlab.toArray(), [7n, 14n, 21n, 28n]);
wasmSlab.release();

// (d) Typed error in @fiber.zip cancels 500ms sibling early (< 150ms), runs @scope.acquireRelease
//     cleanup deterministically, and surfaces as typed tagged error / Effect TS catchTag recovery!
const cancelElapsedInTky = await mod.fn.demoCancelAndScope();
assert.ok(cancelElapsedInTky < 150n, `Expected .tky cancel < 150ms, got ${cancelElapsedInTky}ms`);

// Test uncaught error surfacing to JS + JS-provided async AuditLog capability + Effect TS catchTag
const auditEvents = [];
const jsAuditLayer = Layer.succeed("AuditLog", {
  record: async (msg) => {
    await new Promise((r) => setImmediate(r));
    auditEvents.push(msg);
  },
});

const t0 = performance.now();
const exit = await mod.effects
  .compute_scopedCancelZip(-9n)
  .provideLayer(jsAuditLayer)
  .runExit();
const jsCancelElapsed = Math.floor(performance.now() - t0);

assert.equal(exit._tag, "Failure", "Expected typed Failure exit");
assert.ok(exit.error instanceof TkyTaggedError, "Error must be TkyTaggedError");
assert.equal(exit.error._tag, "RiskRejected", "Error _tag must be RiskRejected");
assert.equal(exit.error.reason, "negative risk score", "Error field reason must match");
assert.ok(
  jsCancelElapsed < 150,
  `Expected JS-level sibling cancel < 150ms (sibling slept 500ms), got ${jsCancelElapsed}ms`
);
assert.ok(auditEvents.includes("scope:acquired"), "Scope acquire must have run");
assert.ok(auditEvents.includes("scope:released"), "Scope release finalizer must have run deterministically");
assert.ok(auditEvents.includes("score=-9"), "JS async AuditLog capability must have recorded score=-9");

// Effect TS-style catchTag recovery
const recovered = await mod.effects
  .compute_scopedCancelZip(-3n)
  .provideLayer(jsAuditLayer)
  .catchTag("RiskRejected", (e) => `recovered:${e.reason}`)
  .runPromise();
assert.equal(recovered, "recovered:negative risk score");

// (e) Perceus RC zero-leak verification!
const leaks = mod.liveAllocations();
assert.equal(leaks, 0n, `Expected liveAllocations() === 0n, got ${leaks}`);

console.log(
  `[JS-CONSUMER OK] sleep=${sleepElapsed}ms autoYieldTicks=${interleavedTicks} slabSum=${sum1}->${sum2} cancelTky=${cancelElapsedInTky}ms cancelJs=${jsCancelElapsed}ms liveAllocations=${leaks}n`
);
