// Live JSPI and component checks with Node 26, Effect v4, wasm-tools and upstream Wasmtime.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

import { Cause, Context, Effect, Exit, Layer, Result } from 'effect'

const demoDir = path.dirname(fileURLToPath(import.meta.url))
const repoRoot = path.resolve(demoDir, '../..')
const tkyBin = process.env.TKY_BIN ?? path.join(repoRoot, 'toolchain/_build/bin/tky')
const wasmToolsBin = process.env.TKY_WASM_TOOLS ?? 'wasm-tools'
const wasmtimeBin = process.env.TKY_WASMTIME ?? 'wasmtime'

function runCmd(cmd, args, label, extraEnv = {}, cwd = repoRoot) {
  const res = spawnSync(cmd, args, {
    encoding: 'utf8',
    cwd,
    env: { ...process.env, ...extraEnv },
  })
  if (res.status !== 0) {
    throw new Error(`${label} failed (exit ${res.status}):\nstdout:\n${res.stdout}\nstderr:\n${res.stderr}`)
  }
  return res
}

function buildAndRunDriver() {
  const stageDir = fs.mkdtempSync(path.join(os.tmpdir(), 'tky-wasm2-driver-'))
  try {
    fs.writeFileSync(path.join(stageDir, 'tky.mod'), 'module "tsukuyomi"\nversion "0.2.0"\n')
    const pkgSrc = [
      'is_main true',
      'import {',
      '  "tsukuyomi/compiler/pkg" as @pkg',
      '  "tsukuyomi/compiler/types" as @typ',
      '  "tsukuyomi/compiler/wasm_cm" as @wasm_cm',
      '}',
      '',
    ].join('\n')
    fs.writeFileSync(path.join(stageDir, 'tky.pkg'), pkgSrc)
    fs.copyFileSync(path.join(demoDir, 'driver_main.tky'), path.join(stageDir, 'main.tky'))

    // Package discovery skips symlinked directories. Stage a self-contained workspace.
    fs.cpSync(path.join(repoRoot, 'toolchain/compiler'), path.join(stageDir, 'compiler'), {
      recursive: true,
      filter: (src) => path.basename(src) !== '_build',
    })

    const driverOut = path.join(stageDir, 'driver_bin')
    const bridgeRuntime = path.join(repoRoot, 'toolchain/_build/bridges/lib/libtky_rt.a')
    const env = {
      TKY_STD_DIR: path.join(repoRoot, 'toolchain/std'),
      TKY_RT_INCLUDE_DIR: process.env.TKY_RT_INCLUDE_DIR ?? path.join(repoRoot, 'toolchain/crates/tky-runtime/csrc'),
      TKY_RT_LIB_PATH:
        process.env.TKY_RT_LIB_PATH ??
        (fs.existsSync(bridgeRuntime) ? bridgeRuntime : path.join(repoRoot, 'toolchain/target/release/libtky_rt.a')),
    }
    runCmd(tkyBin, ['build', '--no-cache', '-o', driverOut, stageDir], 'build driver', env)
    const runRes = runCmd(driverOut, [demoDir], 'run driver', env)
    assert.ok(runRes.stdout.includes('[DRIVER OK]'), `Unexpected driver output: ${runRes.stdout}\n${runRes.stderr}`)
  } finally {
    fs.rmSync(stageDir, { recursive: true, force: true })
  }
}

const buildDir = path.join(demoDir, '_build')
function buildJspi(name) {
  const dir = path.join(demoDir, name)
  runCmd(tkyBin, ['build', '--target', 'wasm-jspi', '--emit-js', dir], name)
  const base = path.join(dir, '_build/wasm', name)
  assert.match(fs.readFileSync(base + '.d.ts', 'utf8'), /Effect\.Effect/)
  return { bytes: fs.readFileSync(base + '.wasm'), url: pathToFileURL(base + '.mjs').href }
}

const minimal = buildJspi('minimal_pure_app')
const minModNs = await import(minimal.url)
const minMod = Result.getOrThrow(minModNs.loadModuleSync(minimal.bytes))
assert.equal(await Effect.runPromise(minMod.runMain()), 42n)
assert.equal(minMod.fn.doubleVal(21n), 42n)
assert.equal(Effect.runSync(minMod.effects.doubleVal(21n)), 42n)
assert.equal(await Effect.runPromise(minMod.effects.doubleVal(15n)), 30n)
assert.equal(minMod.liveAllocations(), 0n)

const sync = buildJspi('core_sync_app')
const syncModNs = await import(sync.url)
const syncMod = Result.getOrThrow(syncModNs.loadModuleSync(sync.bytes))
const syncModAsync = await Effect.runPromise(syncModNs.loadModule())
assert.equal(syncMod.fn.addInts(21n, 21n), 42n)
assert.equal(syncMod.liveAllocations(), 0n)
assert.equal(syncModAsync.liveAllocations(), 0n)

// Pure sync via Effect.runSync and Effect.runPromise
const addSyncRes = Effect.runSync(syncMod.effects.addInts(19n, 23n))
const fibSyncRes = Effect.runSync(syncMod.effects.fibSync(10n))
const addPromiseRes = await Effect.runPromise(syncModAsync.effects.addInts(100n, 23n))
assert.equal(addSyncRes, 42n)
assert.equal(fibSyncRes, 55n)
assert.equal(addPromiseRes, 123n)

// Zero-copy SlabView mutation under Effect.runSync + Effect.scoped
const { s1, s2, dbl } = Effect.runSync(
  Effect.scoped(
    Effect.gen(function* () {
      const slab = yield* syncMod.SlabView.scopedFromBigInts([10n, 20n, 30n, 40n])
      assert.equal(slab.data.buffer, syncMod.memory.buffer)
      assert.equal(slab.magic, 'IBSL')
      assert.equal(slab.version, 1)
      const first = yield* syncMod.effects.sumSlab(slab)
      slab.data[0] = 100n
      const second = yield* syncMod.effects.sumSlab(slab)
      const made = yield* syncMod.SlabView.scoped(syncMod.effects.makeDoubleSlab(5n))
      return { s1: first, s2: second, dbl: made.toArray() }
    }),
  ),
)
assert.equal(s1, 100n)
assert.equal(s2, 190n)
assert.deepEqual(dbl, [5n, 10n, 15n, 20n])
assert.equal(syncMod.liveAllocations(), 0n)

// JSPI Context.Service + Layer.succeed composed via .pipe(Layer.provideMerge(...)) + Data.TaggedError
const SyncTag = Context.Service('SyncTag')
const syncAuditEvents = []
const syncLayer = Layer.succeed(syncModNs.AuditLog, {
  record: (msg) =>
    Effect.sync(() => {
      syncAuditEvents.push(msg)
    }),
}).pipe(Layer.provideMerge(Layer.succeed(SyncTag, { label: 'sync-core' })))

const syncExit = await Effect.runPromiseExit(
  Effect.gen(function* () {
    const tag = yield* SyncTag
    assert.equal(tag.label, 'sync-core')
    return yield* syncMod.effects.auditedRiskCheck(-7n)
  }).pipe(Effect.provide(syncLayer)),
)
assert.ok(Exit.isFailure(syncExit))
const syncErr = Cause.squash(syncExit.cause)
assert.ok(syncErr instanceof syncModNs.RiskRejectedError)
assert.equal(syncErr._tag, 'RiskRejected')
assert.equal(syncErr.reason, 'negative risk score')
assert.deepEqual(syncAuditEvents, ['sync-score=-7'])

const syncRecovered = await Effect.runPromise(
  syncMod.effects.auditedRiskCheck(-2n).pipe(
    Effect.provide(syncLayer),
    Effect.catchTag('RiskRejected', (e) => Effect.succeed(`caught:${e.reason}`)),
  ),
)
assert.equal(syncRecovered, 'caught:negative risk score')
assert.equal(syncMod.liveAllocations(), 0n)

const primitives = await import(buildJspi('async_primitives_app').url)
const primitiveMod = await Effect.runPromise(primitives.loadModule())
assert.equal(await Effect.runPromise(primitiveMod.effects.runFork()), 7n)
assert.equal(await Effect.runPromise(primitiveMod.effects.runQueue()), 42n)
assert.equal(await Effect.runPromise(primitiveMod.effects.runSemaphore()), 9n)
assert.equal(primitiveMod.liveAllocations(), 0n)

const asyModNs = await import(buildJspi('async_jspi_app').url)
const asyMod = await Effect.runPromise(asyModNs.loadModule())
const sleepAddVal = await Effect.runPromise(asyMod.effects.sleepAndAdd(19n, 23n))
assert.equal(sleepAddVal, 42n)

const concurrentElapsed = await Effect.runPromise(asyMod.effects.demoConcurrentSleep())
assert.ok(concurrentElapsed < 150n, `Expected 4x40ms concurrent JSPI sleep < 150ms, got ${concurrentElapsed}ms`)

const asyEvents = []
const asyLayer = Layer.succeed(asyModNs.AuditLog, {
  record: (msg) =>
    Effect.sleep(1).pipe(
      Effect.andThen(
        Effect.sync(() => {
          asyEvents.push(msg)
        }),
      ),
    ),
})
const asyRecovered = await Effect.runPromise(
  asyMod.effects.scopedCancelZip(-5n).pipe(
    Effect.provide(asyLayer),
    Effect.catchTag('RiskRejected', (e) => Effect.succeed(`jspi-caught:${e.reason}`)),
  ),
)
assert.equal(asyRecovered, 'jspi-caught:negative risk score')
assert.ok(asyEvents.includes('scope:acquired'), 'scope acquire must run')
assert.ok(asyEvents.includes('scope:released'), 'scope release must run')
assert.ok(asyEvents.includes('jspi-score=-5'), 'async capability must run')

const asySlabSum = await Effect.runPromise(
  Effect.scoped(
    Effect.gen(function* () {
      const s = yield* asyMod.SlabView.scopedFromBigInts([1n, 2n, 3n, 4n])
      return yield* asyMod.effects.sumSlab(s)
    }),
  ),
)
assert.equal(asySlabSum, 10n)
assert.equal(asyMod.liveAllocations(), 0n)

console.log('[OK] wasm-jspi synchronous bindings, capabilities, async primitives, cancellation and RC')
const commandDir = fs.mkdtempSync(path.join(os.tmpdir(), 'tky-command-'))
try {
  for (const file of ['tky.mod', 'tky.pkg', 'main.tky']) {
    fs.copyFileSync(path.join(demoDir, 'minimal_pure_app', file), path.join(commandDir, file))
  }
  runCmd(tkyBin, ['build', '--target', 'wasm-cm', '--emit-wit', commandDir], 'build WASI command')
  const base = path.join(commandDir, '_build/wasm/minimal_pure_app')
  assert.match(fs.readFileSync(base + '.wit', 'utf8'), /wasi:cli\/command/)
  runCmd(wasmToolsBin, ['validate', base + '.wasm'], 'validate WASI command')
  runCmd(wasmtimeBin, ['run', base + '.wasm'], 'run WASI command')
} finally {
  fs.rmSync(commandDir, { recursive: true, force: true })
}

buildAndRunDriver()
const coreWitPath = path.join(buildDir, 'cm/core_sync_app.wit')
const showcaseWitPath = path.join(buildDir, 'cm/showcase.wit')
const showcaseCompPath = path.join(buildDir, 'cm/showcase.component.wasm')

const witCoreRes = runCmd(wasmToolsBin, ['component', 'wit', coreWitPath], 'wasm-tools component wit core_sync_app.wit')
const witShowRes = runCmd(wasmToolsBin, ['component', 'wit', showcaseWitPath], 'wasm-tools component wit showcase.wit')
assert.ok(witCoreRes.stdout.includes('world core-sync-app'))
assert.ok(witShowRes.stdout.includes('world showcase-world'))

const valRes = runCmd(wasmToolsBin, ['validate', showcaseCompPath], 'wasm-tools validate showcase.component.wasm')
assert.equal(valRes.status, 0)

const invoke = (expr) =>
  runCmd(wasmtimeBin, ['run', '--invoke', expr, showcaseCompPath], `wasmtime ${expr}`).stdout.trim()

const rAdd = invoke('add-ints(17, 25)')
const rPos = invoke('is-positive(-5)')
const rGreet = invoke('greet("Tsukuyomi")')
const rGreetEmpty = invoke('greet("")')
const rPt = invoke('translate-point({x: 10, y: 20}, 5, -3)')
const rDivOk = invoke('safe-divide(42, 6)')
const rDivZero = invoke('safe-divide(42, 0)')
const rDivNeg = invoke('safe-divide(-10, 2)')
const rNow = invoke('monotonic-now()')
const rLive = invoke('live-allocations()')

assert.equal(rAdd, '42')
assert.equal(rPos, 'false')
assert.equal(rGreet, '"Hello, Tsukuyomi!"')
assert.equal(rGreetEmpty, '"Hello, !"')
assert.equal(rPt, '{x: 15, y: 17}')
assert.equal(rDivOk, 'ok(7)')
assert.equal(rDivZero, 'err(div-by-zero)')
assert.equal(rDivNeg, 'err(negative-input("negative dividend"))')
assert.ok(BigInt(rNow) >= 0n, `monotonic-now must be non-negative u64, got ${rNow}`)
assert.equal(rLive, '0')

console.log(
  `[OK] wasm-cm wit=exit0 validate=exit0 add=${rAdd} pos=${rPos} greet=${rGreet} pt=${rPt} div=${rDivOk}|${rDivZero}|${rDivNeg} now=${rNow} liveAllocations=${rLive}`,
)
console.log('[BOTH WASM TARGETS PASSED]')
