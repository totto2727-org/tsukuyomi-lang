// End-to-end JS/TS consumer verification of Tsukuyomi Zero-LLVM Wasm + V8 JSPI + real Effect TS (effect@4.1.5)
// Tests all required behaviors on Node v26 WebAssembly.promising / WebAssembly.Suspending.

import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

import { Cause, Context, Duration, Effect, Exit, Fiber, Layer, Option, Result } from 'effect'

import { loadModule, loadModuleSync, LoadError, AuditLog, RiskRejectedError } from './_build/wasm/wasm_jspi_demo.mjs'

const wasmUrl = new URL('./_build/wasm/wasm_jspi_demo.wasm', import.meta.url)
const bytes = readFileSync(wasmUrl)
const buffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)
const load = loadModule()
assert.ok(Effect.isEffect(load))
const mod = await Effect.runPromise(load)
assert.notEqual(await Effect.runPromise(load), mod)
for (const source of [
  wasmUrl,
  await WebAssembly.compile(bytes),
  fileURLToPath(wasmUrl),
  buffer,
  bytes,
  'data:application/wasm;base64,' + bytes.toString('base64'),
]) {
  const instance = await Effect.runPromise(loadModule(source))
  assert.equal(instance.invoke('compute_heavyFib', 7n), 13n)
  assert.equal(instance.liveAllocations(), 0n)
}
for (const source of [bytes, buffer]) {
  const instance = Result.getOrThrow(loadModuleSync(source))
  assert.deepEqual(instance.invoke('nonNegative', 3n), Result.succeed(3n))
  assert.deepEqual(await Effect.runPromise(instance.invoke('delayedScore', 9n)), Option.some(9n))
  assert.equal(instance.liveAllocations(), 0n)
}

function assertLoadFailure(result, stage) {
  assert.ok(Result.isFailure(result))
  assert.ok(result.failure instanceof LoadError)
  assert.equal(result.failure._tag, 'LoadError')
  assert.equal(result.failure.stage, stage)
  assert.ok(result.failure.cause instanceof Error)
}

const empty = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0])
// A valid module with one required function import x.y, absent from the host.
const missingImport = new Uint8Array([...empty, 1, 4, 1, 96, 0, 0, 2, 7, 1, 1, 120, 1, 121, 0, 0])
for (const [source, stage] of [
  [new URL('./missing.wasm', wasmUrl), 'read'],
  [bytes.subarray(0, 3), 'compile'],
  [missingImport, 'link'],
  [empty, 'host'],
]) {
  assertLoadFailure(await Effect.runPromise(Effect.result(loadModule(source))), stage)
  assertLoadFailure(loadModuleSync(source), stage)
}
const promising = WebAssembly.promising
try {
  WebAssembly.promising = undefined
  assertLoadFailure(await Effect.runPromise(Effect.result(load)), 'jspi')
  assertLoadFailure(loadModuleSync(bytes), 'jspi')
} finally {
  WebAssembly.promising = promising
}

assert.equal(mod.invoke('compute_heavyFib', 10n), 55n)
assert.deepEqual(mod.invoke('scoreResult', -1n), Result.fail('negative'))
assert.throws(() => mod.invoke('toString'), TypeError)
assert.throws(() => mod.invoke('tky_entry_main'), TypeError)
assert.equal('invokeEffect' in mod, false)
const main = mod.runMain()
assert.ok(Effect.isEffect(main))
assert.equal(await Effect.runPromise(main), undefined)
assert.equal(mod.exitCode(), 0)
assert.equal(mod.liveAllocations(), 0n, 'initial liveAllocations must be 0n')

// A declared error is an outer Result. An explicit Result stays a value in both APIs.
const dts = readFileSync(new URL('./_build/wasm/wasm_jspi_demo.d.ts', import.meta.url), 'utf8')
const direct = dts.slice(dts.indexOf('  fn: {'), dts.indexOf('  effects: {'))
assert.doesNotMatch(dts, /Promise<|invokeEffect\(|\[key: string\]/)
assert.equal(dts, readFileSync(new URL('./_build/wasm/wasm_jspi_demo.d.mts', import.meta.url), 'utf8'))
assert.ok(direct.includes('compute_heavyFib(n: bigint): bigint;'))
assert.ok(direct.includes('nonNegative(n: bigint): Result.Result<bigint, RiskRejectedError>;'))
assert.ok(direct.includes('checkedScore(n: bigint): Result.Result<Result.Result<bigint, string>, RiskRejectedError>;'))
assert.ok(direct.includes('delayedScore(n: bigint): Effect.Effect<Option.Option<bigint>, never, never>;'))
assert.ok(
  direct.includes('compute_auditedRiskCheck(score: bigint): Effect.Effect<bigint, RiskRejectedError, AuditLog>;'),
)
assert.equal(mod.fn.compute_heavyFib(10n), 55n)
assert.deepEqual(mod.fn.findScore(-1n), Option.none())
assert.deepEqual(mod.fn.findScore(0n), Option.some(0n))
assert.deepEqual(mod.fn.scoreResult(-1n), Result.fail('negative'))
assert.deepEqual(mod.fn.scoreResult(2n), Result.succeed(2n))
assert.deepEqual(mod.fn.nonNegative(2n), Result.succeed(2n))
const negative = mod.fn.nonNegative(-1n)
assert.ok(Result.isFailure(negative))
assert.ok(negative.failure instanceof RiskRejectedError)
assert.equal(negative.failure.reason, 'negative')
assert.ok(Result.isFailure(mod.fn.checkedScore(-1n)))
assert.deepEqual(mod.fn.checkedScore(0n), Result.succeed(Result.fail('negative')))
assert.deepEqual(Effect.runSync(mod.effects.checkedScore(0n)), Result.fail('negative'))
assert.ok(Result.isFailure(Effect.runSync(Effect.result(mod.effects.checkedScore(-1n)))))
for (const value of [Result.succeed(Option.some(42n)), Result.succeed(Option.none()), Result.fail('invalid')]) {
  assert.deepEqual(mod.fn.echoNested(value), value)
}
const delayed = mod.fn.delayedScore(9n)
assert.ok(Effect.isEffect(delayed))
assert.deepEqual(await Effect.runPromise(delayed), Option.some(9n))
const recorded = []
const audited = mod.invoke('compute_auditedRiskCheck', 5n)
assert.ok(Effect.isEffect(audited))
assert.deepEqual(recorded, [])
const logger = Layer.succeed(AuditLog, {
  record: (message) =>
    Effect.sync(() => {
      // A synchronous export must stay synchronous inside an active JSPI call.
      assert.equal(mod.fn.compute_heavyFib(18n), 2584n)
      recorded.push(message)
    }),
})
assert.equal(await Effect.runPromise(audited.pipe(Effect.provide(logger))), 5n)
assert.deepEqual(recorded, ['score=5'])
const missingOp = await Effect.runPromiseExit(audited.pipe(Effect.provide(Layer.succeed(AuditLog, {}))))
assert.ok(Exit.isFailure(missingOp))
assert.match(String(Cause.squash(missingOp.cause)), /Missing op "record"/)
assert.throws(() => mod.invoke('compute_heavyFib', ['owned before failure', Symbol()]), /Unsupported JS value/)
assert.equal(mod.liveAllocations(), 0n)

// (a) 4x60ms concurrent @clock.sleepMs via @fiber.zip completes in < 160ms (through Effect.gen + Effect.runPromise)
const sleepElapsed = await Effect.runPromise(
  Effect.gen(function* () {
    return yield* mod.fn.demoConcurrentSleep()
  }),
)
assert.ok(sleepElapsed < 160n, `Expected 4x60ms concurrent sleep < 160ms, got ${sleepElapsed}ms`)

// (b) Pure CPU heavyFib automatically yields at compiler-inserted safepoints via JSPI
const interleavedTicks = await Effect.runPromise(mod.effects.demoAutoYield())
assert.ok(interleavedTicks > 0n, `Expected interleaved_ticks > 0 before heavyFib finishes, got ${interleavedTicks}`)

// (c) Effect.scoped + SlabView.scopedFromBigInts zero-copy IBSL v1 mutation on wasm.memory.buffer
//     plus SlabView.scoped for Wasm-returned Slabs, with deterministic Perceus RC release on Scope exit!
const { sum1, sum2, doubleArr } = await Effect.runPromise(
  Effect.scoped(
    Effect.gen(function* () {
      const slab = yield* mod.SlabView.scopedFromBigInts([100n, 200n, 300n, 400n, 500n])
      assert.equal(slab.ptr % 64, 0, 'IBSL v1 Slab pointer must be 64-byte aligned')
      assert.equal(slab.magic, 'IBSL', "IBSL v1 magic must be 'IBSL'")
      assert.equal(slab.version, 1, 'IBSL v1 version must be 1')
      assert.equal(slab.length, 5, 'IBSL v1 length must be 5')
      assert.equal(slab.elemSize, 8, 'IBSL v1 elem_size must be 8')
      assert.equal(slab.data.buffer, mod.memory.buffer, 'SlabView.data must alias wasm.memory.buffer zero-copy')
      assert.equal(slab.data.byteOffset, slab.ptr + 64, 'IBSL v1 payload must start at ptr + 64')

      // Verify byte-for-byte header on raw memory.buffer
      const rawHdr = new DataView(mod.memory.buffer, slab.ptr, 64)
      assert.equal(rawHdr.getUint32(8, true), 7, 'TkyObjHeader.kind must be TKY_OBJ_SLAB (7)')
      assert.equal(rawHdr.getUint32(24, true), 0x4c534249, "raw header magic must be 'IBSL' LE")
      assert.equal(rawHdr.getUint32(28, true), 1, 'raw header version must be 1')
      assert.equal(rawHdr.getBigUint64(32, true), 5n, 'raw header len must be 5n')
      assert.equal(rawHdr.getBigUint64(40, true), 8n, 'raw header elem_size must be 8n')

      const s1 = mod.fn.compute_sumSlab(slab)
      assert.equal(s1, 1500n, 'Wasm must read JS-allocated SlabView zero-copy (100+200+300+400+500 = 1500)')

      // Mutate directly in wasm.memory.buffer via BigInt64Array (zero copy) and verify Wasm sees it!
      slab.data[0] = 1000n
      const s2 = mod.fn.compute_sumSlab(slab)
      assert.equal(s2, 2400n, 'Wasm must immediately observe in-place BigInt64Array mutation')

      // Also verify Wasm-returned Slab managed by Effect.Scope
      const wasmSlab = yield* mod.SlabView.scoped(mod.effects.compute_makeDoubleSlab(7n))
      assert.equal(wasmSlab.magic, 'IBSL')
      assert.equal(wasmSlab.version, 1)

      return { sum1: s1, sum2: s2, doubleArr: wasmSlab.toArray() }
    }),
  ),
)
assert.deepEqual(doubleArr, [7n, 14n, 21n, 28n])
assert.equal(
  mod.liveAllocations(),
  0n,
  'Effect.scoped must deterministically release all SlabView Perceus RC allocations',
)

// (d) Real Effect v4 Context.Service + Layer.succeed composed via .pipe(Layer.provideMerge(...))
//     with Effect.sleep inside TS capability suspending/resuming Wasm via JSPI,
//     plus Effect.catchTag("RiskRejected", ...) and Effect.runPromiseExit typed Failure check!
const cancelElapsedInTky = await Effect.runPromise(mod.effects.demoCancelAndScope())
assert.ok(cancelElapsedInTky < 150n, `Expected .tky cancel < 150ms, got ${cancelElapsedInTky}ms`)

const ConsumerTag = Context.Service('ConsumerTag')
const auditEvents = []

const auditLogLayer = Layer.succeed(AuditLog, {
  record: (msg) =>
    Effect.sleep(Duration.millis(1)).pipe(
      Effect.andThen(
        Effect.sync(() => {
          auditEvents.push(msg)
        }),
      ),
    ),
})
const consumerTagLayer = Layer.succeed(ConsumerTag, { name: 'effect-v4-jspi' })
const fullLayer = auditLogLayer.pipe(Layer.provideMerge(consumerTagLayer))

const t0 = performance.now()
const exit = await Effect.runPromiseExit(
  Effect.gen(function* () {
    const tag = yield* ConsumerTag
    assert.equal(tag.name, 'effect-v4-jspi')
    return yield* mod.effects.compute_scopedCancelZip(-9n)
  }).pipe(Effect.provide(fullLayer)),
)
const jsCancelElapsed = Math.floor(performance.now() - t0)

assert.ok(Exit.isFailure(exit), 'Expected typed Failure exit')
const failure = Cause.squash(exit.cause)
assert.ok(failure instanceof RiskRejectedError, 'Failure must be an instance of Data.TaggedError RiskRejectedError')
assert.equal(failure._tag, 'RiskRejected', 'Error _tag must be RiskRejected')
assert.equal(failure.reason, 'negative risk score', 'Error field reason must match')
assert.ok(
  jsCancelElapsed < 150,
  `Expected JS-level sibling cancel < 150ms (sibling slept 500ms), got ${jsCancelElapsed}ms`,
)
assert.ok(auditEvents.includes('scope:acquired'), 'Scope acquire must have run')
assert.ok(auditEvents.includes('scope:released'), 'Scope release finalizer must have run deterministically')
assert.ok(auditEvents.includes('score=-9'), 'Effect TS AuditLog capability must have recorded score=-9')

// Real Effect.catchTag("RiskRejected", ...) recovery
const recovered = await Effect.runPromise(
  mod.effects.compute_scopedCancelZip(-3n).pipe(
    Effect.provide(fullLayer),
    Effect.catchTag('RiskRejected', (e) => Effect.succeed(`recovered:${e.reason}`)),
  ),
)
assert.equal(recovered, 'recovered:negative risk score')

// (e) Effect TS Effect.timeoutOption / Fiber.interrupt -> Wasm @scope.acquireRelease finalizer test!
// (e1) Direct Wasm @scope.acquireRelease + 500ms sleep interrupted by Effect.timeoutOption(25ms)
const interruptEvents = []
const interruptAuditLayer = Layer.succeed(AuditLog, {
  record: (msg) =>
    Effect.sleep(Duration.millis(1)).pipe(
      Effect.andThen(
        Effect.sync(() => {
          interruptEvents.push(msg)
        }),
      ),
    ),
})

const t1 = performance.now()
const timeoutRes = await Effect.runPromise(
  mod.effects
    .compute_scopedLongSleep(500n)
    .pipe(Effect.timeoutOption(Duration.millis(25)), Effect.provide(interruptAuditLayer)),
)
const timeoutElapsed = Math.floor(performance.now() - t1)

assert.equal(timeoutRes._tag, 'None', 'Effect.timeoutOption must time out after 25ms')
assert.ok(
  timeoutElapsed < 150,
  `Expected Effect.timeoutOption interrupt < 150ms (Wasm slept 500ms), got ${timeoutElapsed}ms`,
)
assert.ok(
  interruptEvents.includes('interrupt-scope:acquired'),
  'Wasm @scope.acquireRelease acquire must have run before timeout',
)
assert.ok(
  interruptEvents.includes('interrupt-scope:released'),
  'Wasm @scope.acquireRelease release finalizer must run deterministically on Effect.timeout interrupt',
)

// (e2) Fiber.interrupt propagating into Wasm @fiber.zip child fiber + @scope.acquireRelease
const zipInterruptEvents = []
const zipInterruptLayer = Layer.succeed(AuditLog, {
  record: (msg) =>
    Effect.sync(() => {
      zipInterruptEvents.push(msg)
    }),
})

const t2 = performance.now()
const fiber = Effect.runFork(mod.effects.compute_scopedCancelZip(10n).pipe(Effect.provide(zipInterruptLayer)))
await Effect.runPromise(Effect.sleep(Duration.millis(25)))
await Effect.runPromise(Fiber.interrupt(fiber))
const fiberInterruptElapsed = Math.floor(performance.now() - t2)

assert.ok(
  fiberInterruptElapsed < 150,
  `Expected Fiber.interrupt on @fiber.zip < 150ms (child slept 500ms), got ${fiberInterruptElapsed}ms`,
)
assert.ok(zipInterruptEvents.includes('scope:acquired'), 'Child @scope.acquireRelease acquire must have run')
assert.ok(
  zipInterruptEvents.includes('scope:released'),
  'Child @scope.acquireRelease release finalizer must run deterministically on Fiber.interrupt',
)

// (f) Perceus RC zero-leak verification!
const leaks = mod.liveAllocations()
assert.equal(leaks, 0n, `Expected liveAllocations() === 0n, got ${leaks}`)

console.log(
  `[JS-CONSUMER OK] sleep=${sleepElapsed}ms autoYieldTicks=${interleavedTicks} slabSum=${sum1}->${sum2} cancelTky=${cancelElapsedInTky}ms cancelJs=${jsCancelElapsed}ms timeoutInterrupt=${timeoutElapsed}ms fiberInterrupt=${fiberInterruptElapsed}ms liveAllocations=${leaks}n`,
)
