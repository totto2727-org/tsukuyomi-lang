// Live E2E verification for Tsukuyomi's 3 Wasm targets (`wasm-core`, `wasm-jspi`, `wasm-cm`),
// `--emit-js` / `--emit-wit` matrix, and opt-in `--target wasm-core --asyncify` on Node v26,
// using real effect@4.1.5, Binaryen 129, wasm-tools 1.249.0, and wasmtime 45.0.2.

import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { pathToFileURL } from 'node:url'

import { Cause, Context, Effect, Exit, Layer } from 'effect'

const demoDir = path.dirname(new URL(import.meta.url).pathname)
const repoRoot = path.resolve(demoDir, '../..')
const tkyBin = path.join(repoRoot, '_build/bin/tky')
const wasmToolsBin = '/nix/store/pwzbbhaswx6sidl6xqfzhpazz9ar597i-wasm-tools-1.249.0/bin/wasm-tools'
const wasmtimeBin = '/nix/store/zi4y4pjdk1v4zm36qpxidvknk9k7gmf3-wasmtime-45.0.2/bin/wasmtime'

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

function assertCleanJsWrapper(content, label) {
  assert.ok(!content.includes('WebAssembly.promising'), `${label} must not reference WebAssembly.promising`)
  assert.ok(!content.includes('WebAssembly.Suspending'), `${label} must not reference WebAssembly.Suspending`)
  assert.ok(!content.includes('read' + 'only'), `${label} must not contain banned immutability modifier`)
  assert.ok(!content.includes('Read' + 'only'), `${label} must not contain banned immutability utility type`)
  assert.ok(!content.includes('Layer.' + 'merge'), `${label} must not contain banned layer combinator`)
}

function readUleb(bytes, pos) {
  let result = 0
  let shift = 0
  for (;;) {
    const b = bytes[pos.i++]
    result |= (b & 0x7f) << shift
    if ((b & 0x80) === 0) return result >>> 0
    shift += 7
  }
}

function skipLeb(bytes, pos) {
  for (;;) {
    const b = bytes[pos.i++]
    if ((b & 0x80) === 0) return
  }
}

function countTailCallOpcodes(wasmBytes) {
  const pos = { i: 8 }
  let returnCalls = 0
  while (pos.i < wasmBytes.length) {
    const secId = wasmBytes[pos.i++]
    const secLen = readUleb(wasmBytes, pos)
    const secEnd = pos.i + secLen
    if (secId !== 10) {
      pos.i = secEnd
      continue
    }
    const fnCount = readUleb(wasmBytes, pos)
    for (let f = 0; f < fnCount; f++) {
      const bLen = readUleb(wasmBytes, pos)
      const bEnd = pos.i + bLen
      const localDecls = readUleb(wasmBytes, pos)
      for (let d = 0; d < localDecls; d++) {
        readUleb(wasmBytes, pos)
        pos.i += 1
      }
      while (pos.i < bEnd) {
        const op = wasmBytes[pos.i++]
        if (op === 0x12) {
          readUleb(wasmBytes, pos)
          returnCalls += 1
        } else if (op === 0x13) {
          readUleb(wasmBytes, pos)
          readUleb(wasmBytes, pos)
          returnCalls += 1
        } else if (op === 0x02 || op === 0x03 || op === 0x04) {
          const bt = wasmBytes[pos.i]
          if (
            bt === 0x40 ||
            bt === 0x7f ||
            bt === 0x7e ||
            bt === 0x7d ||
            bt === 0x7c ||
            bt === 0x7b ||
            bt === 0x70 ||
            bt === 0x6f
          ) {
            pos.i += 1
          } else {
            skipLeb(wasmBytes, pos)
          }
        } else if (
          op === 0x0c ||
          op === 0x0d ||
          op === 0x10 ||
          op === 0x20 ||
          op === 0x21 ||
          op === 0x22 ||
          op === 0x23 ||
          op === 0x24 ||
          op === 0x3f ||
          op === 0x40 ||
          op === 0xd2
        ) {
          readUleb(wasmBytes, pos)
        } else if (op === 0x0e) {
          const cnt = readUleb(wasmBytes, pos)
          for (let t = 0; t <= cnt; t++) readUleb(wasmBytes, pos)
        } else if (op === 0x11) {
          readUleb(wasmBytes, pos)
          readUleb(wasmBytes, pos)
        } else if (op === 0x1c) {
          const n = readUleb(wasmBytes, pos)
          pos.i += n
        } else if (op >= 0x28 && op <= 0x3e) {
          readUleb(wasmBytes, pos)
          readUleb(wasmBytes, pos)
        } else if (op === 0x41 || op === 0x42 || op === 0xd0) {
          skipLeb(wasmBytes, pos)
        } else if (op === 0x43) {
          pos.i += 4
        } else if (op === 0x44) {
          pos.i += 8
        } else if (op === 0xfc) {
          const sub = readUleb(wasmBytes, pos)
          if (sub === 8) {
            readUleb(wasmBytes, pos)
            pos.i += 1
          } else if (sub === 9 || sub === 11 || sub === 13 || sub === 15 || sub === 16 || sub === 17) {
            readUleb(wasmBytes, pos)
          } else if (sub === 10 || sub === 12 || sub === 14) {
            readUleb(wasmBytes, pos)
            readUleb(wasmBytes, pos)
          }
        } else if (op === 0xfd) {
          const sub = readUleb(wasmBytes, pos)
          if ((sub >= 0 && sub <= 11) || sub === 92 || sub === 93) {
            readUleb(wasmBytes, pos)
            readUleb(wasmBytes, pos)
          } else if (sub === 12 || sub === 13) {
            pos.i += 16
          } else if (sub >= 21 && sub <= 34) {
            pos.i += 1
          } else if (sub >= 84 && sub <= 91) {
            readUleb(wasmBytes, pos)
            readUleb(wasmBytes, pos)
            pos.i += 1
          }
        }
      }
    }
  }
  return returnCalls
}

function buildAndRunDriver() {
  const stageDir = fs.mkdtempSync(path.join(os.tmpdir(), 'tky-wasm3-driver-'))
  try {
    fs.writeFileSync(path.join(stageDir, 'tky.mod'), 'module "tsukuyomi"\nversion "0.2.0"\n')
    const pkgSrc = [
      'is_main true',
      'import {',
      '  "tsukuyomi/compiler/pkg" as @pkg',
      '  "tsukuyomi/compiler/types" as @typ',
      '  "tsukuyomi/compiler/mir" as @mir',
      '  "tsukuyomi/compiler/codegen_wasm" as @wgen',
      '  "tsukuyomi/compiler/wasm_cm" as @wasm_cm',
      '}',
      '',
    ].join('\n')
    fs.writeFileSync(path.join(stageDir, 'tky.pkg'), pkgSrc)
    fs.copyFileSync(path.join(demoDir, 'driver_main.tky'), path.join(stageDir, 'main.tky'))

    const compDir = path.join(stageDir, 'compiler')
    fs.mkdirSync(compDir)
    for (const sub of ['pkg', 'syntax', 'json', 'types', 'mir', 'codegen_wasm', 'wasm_cm']) {
      fs.symlinkSync(path.join(repoRoot, 'compiler', sub), path.join(compDir, sub))
    }

    const driverOut = path.join(stageDir, 'driver_bin')
    const env = {
      TKY_STD_DIR: path.join(repoRoot, 'std'),
      TKY_RT_INCLUDE_DIR: path.join(repoRoot, 'crates/tky-runtime/csrc'),
      TKY_RT_LIB_PATH: path.join(repoRoot, 'target/release/libtky_rt.a'),
    }
    runCmd(tkyBin, ['build', '--no-cache', '-o', driverOut, stageDir], 'build driver', env)
    const runRes = runCmd(driverOut, [demoDir], 'run driver', env)
    assert.ok(runRes.stdout.includes('[DRIVER OK]'), `Unexpected driver output: ${runRes.stdout}`)
  } finally {
    fs.rmSync(stageDir, { recursive: true, force: true })
  }
}

function parseKvReport(text) {
  const map = new Map()
  for (const line of text.split('\n')) {
    const idx = line.indexOf('=')
    if (idx > 0) {
      map.set(line.slice(0, idx), line.slice(idx + 1))
    }
  }
  return map
}

const buildDir = path.join(demoDir, '_build')
fs.rmSync(buildDir, { recursive: true, force: true })

buildAndRunDriver()

// ---- Suite 1: Target, Emit-Flag & --asyncify Matrix ----
const matrix = parseKvReport(fs.readFileSync(path.join(buildDir, 'matrix_report.txt'), 'utf8'))
assert.ok(
  (matrix.get('HELP') ?? '').includes('temporary compatibility option') &&
    (matrix.get('HELP') ?? '').includes('WasmFX'),
  'CLI help notice must document --asyncify as temporary until WasmFX standardization',
)
const bareWasm = matrix.get('BARE_WASM') ?? ''
assert.ok(
  bareWasm.startsWith('ERR:TKY-WASM-001:') &&
    bareWasm.includes('wasm-core') &&
    bareWasm.includes('wasm-jspi') &&
    bareWasm.includes('wasm-cm'),
  `Bare wasm alias must fail naming all 3 targets: ${bareWasm}`,
)
const cmJs = matrix.get('CM_EMIT_JS') ?? ''
assert.ok(
  cmJs.startsWith('ERR:TKY-WASM-003:') && cmJs.includes('--emit-wit') && cmJs.includes('jco'),
  `wasm-cm --emit-js must fail recommending --emit-wit and jco: ${cmJs}`,
)
assert.ok((matrix.get('CORE_EMIT_WIT') ?? '').startsWith('ERR:TKY-WASM-004:'))
assert.ok((matrix.get('JSPI_EMIT_WIT') ?? '').startsWith('ERR:TKY-WASM-004:'))
assert.equal(matrix.get('BUILD_CORE_DEFAULT'), 'OK:wasm-core:wasm=1:js=0:wit=0:autoJs=0:asyncify=0:jspi=0:guard=1:cm=0')
assert.equal(matrix.get('BUILD_JSPI_DEFAULT'), 'OK:wasm-jspi:wasm=1:js=0:wit=0:autoJs=0:asyncify=0:jspi=1:guard=0:cm=0')
assert.equal(matrix.get('BUILD_CM_DEFAULT'), 'OK:wasm-cm:wasm=1:js=0:wit=0:autoJs=0:asyncify=0:jspi=0:guard=0:cm=1')
assert.equal(matrix.get('RUN_CORE'), 'OK:wasm-core:wasm=1:js=1:wit=0:autoJs=1:asyncify=0:jspi=0:guard=1:cm=0')
assert.equal(matrix.get('RUN_JSPI'), 'OK:wasm-jspi:wasm=1:js=1:wit=0:autoJs=1:asyncify=0:jspi=1:guard=0:cm=0')
assert.equal(matrix.get('PKG_WEB'), 'OK:web:wasm=1:js=1:wit=0:autoJs=1:asyncify=0:jspi=1:guard=0:cm=0')
assert.equal(matrix.get('DEV_WEB'), 'OK:web:wasm=1:js=1:wit=0:autoJs=1:asyncify=0:jspi=1:guard=0:cm=0')
assert.equal(matrix.get('ASYNCIFY_CORE'), 'OK:wasm-core:wasm=1:js=1:wit=0:autoJs=0:asyncify=1:jspi=0:guard=0:cm=0')
for (const key of ['ASYNCIFY_JSPI', 'ASYNCIFY_CM', 'ASYNCIFY_NATIVE', 'ASYNCIFY_WEB', 'ASYNCIFY_MACOS']) {
  const val = matrix.get(key) ?? ''
  assert.ok(
    val.startsWith('ERR:TKY-WASM-005:') && val.includes('--target wasm-core'),
    `${key} must reject --asyncify: ${val}`,
  )
}
console.log('[SUITE 1 OK] target, --emit-js/--emit-wit, and --asyncify matrix validated')

// ---- Suite 2: wasm-core Async Guard ----
const guardSync = fs.readFileSync(path.join(buildDir, 'guard_core_sync.txt'), 'utf8')
const guardMin = fs.readFileSync(path.join(buildDir, 'guard_minimal_pure.txt'), 'utf8')
const guardAsyncStrict = fs.readFileSync(path.join(buildDir, 'guard_async_strict.txt'), 'utf8')
const guardAsyncAllow = fs.readFileSync(path.join(buildDir, 'guard_async_asyncify.txt'), 'utf8')
assert.ok(guardSync.includes('OK'), `core_sync_app guard failed: ${guardSync}`)
assert.ok(guardMin.includes('OK'), `minimal_pure_app guard failed: ${guardMin}`)
assert.ok(guardAsyncAllow.includes('OK'), `async_reject_app should pass with --asyncify: ${guardAsyncAllow}`)
for (const op of [
  '@clock.sleepMs',
  '@clock.timeout',
  '@fiber.fork',
  '@fiber.join',
  '@fiber.zip',
  '@queue.offer',
  '@queue.take',
  '@semaphore.withPermits',
]) {
  assert.ok(guardAsyncStrict.includes(op), `async guard missing ${op}:\n${guardAsyncStrict}`)
}
assert.ok(guardAsyncStrict.includes('--target wasm-jspi'), 'guard must recommend --target wasm-jspi')
assert.ok(
  guardAsyncStrict.includes('--target wasm-core --asyncify'),
  'guard must recommend --target wasm-core --asyncify',
)
console.log('[SUITE 2 OK] wasm-core async guard rejects suspension ops unless --asyncify is enabled')

// ---- Suite 3: wasm-core --emit-js (Sync, JSPI-free, Effect.runSync + Effect.runPromise) ----
const syncMjsPath = path.join(buildDir, 'wasm/core_sync_app.mjs')
const syncDtsPath = path.join(buildDir, 'wasm/core_sync_app.d.ts')
const minMjsPath = path.join(buildDir, 'wasm/minimal_pure_app.mjs')
const minDtsPath = path.join(buildDir, 'wasm/minimal_pure_app.d.ts')

const syncMjsText = fs.readFileSync(syncMjsPath, 'utf8')
const syncDtsText = fs.readFileSync(syncDtsPath, 'utf8')
const minMjsText = fs.readFileSync(minMjsPath, 'utf8')
const minDtsText = fs.readFileSync(minDtsPath, 'utf8')

assertCleanJsWrapper(syncMjsText, 'core_sync_app.mjs')
assertCleanJsWrapper(syncDtsText, 'core_sync_app.d.ts')
assertCleanJsWrapper(minMjsText, 'minimal_pure_app.mjs')
assertCleanJsWrapper(minDtsText, 'minimal_pure_app.d.ts')
assert.ok(!minMjsText.includes('SlabView'), 'minimal pure wrapper must omit SlabView')
assert.ok(!minMjsText.includes('Context'), 'minimal pure wrapper must omit Context')
assert.ok(!minMjsText.includes('ERROR_META'), 'minimal pure wrapper must omit ERROR_META')
assert.ok(!minMjsText.includes('CAP_META'), 'minimal pure wrapper must omit CAP_META')
assert.ok(!minMjsText.includes('spawnSync'), 'minimal pure wrapper must omit spawnSync')

assert.doesNotMatch(minMjsText, /from ["']node:/)
assert.doesNotMatch(minMjsText, /from ["']effect["']/)
const minModNs = await import(pathToFileURL(minMjsPath).href)
const minWasmPath = path.join(buildDir, 'wasm/minimal_pure_app.wasm')
const minBytes = fs.readFileSync(minWasmPath)
const minBase64 = minBytes.toString('base64')
for (const source of [
  minBytes,
  minWasmPath,
  pathToFileURL(minWasmPath),
  pathToFileURL(minWasmPath).href,
  new URL('data:application/wasm;base64,' + minBase64),
  'data:application/octet-stream;base64,' + minBase64,
]) {
  const loaded = await minModNs.loadModule(source)
  assert.equal(loaded.fn.doubleVal(21n), 42n)
  assert.equal(loaded.liveAllocations(), 0n)
}
assert.equal(minModNs.loadModuleSync(minBytes).fn.doubleVal(21n), 42n)
// Exercise a host without Node globals or a package resolver. The docs-site
// browser test covers the same path against a real HTTP application/wasm response.
runCmd(
  process.execPath,
  [
    '--input-type=module',
    '--eval',
    `
  import assert from 'node:assert/strict'
  import { readFileSync } from 'node:fs'
  const source = readFileSync(process.argv[1], 'base64')
  const bytes = readFileSync(process.argv[2])
  globalThis.process = undefined
  const api = await import('data:text/javascript;base64,' + source)
  const mod = await api.loadModule('data:application/wasm;base64,' + bytes.toString('base64'))
  assert.equal(mod.fn.doubleVal(18n), 36n)
  assert.equal(mod.runMainSync(), 42n)
  assert.equal(await mod.runMain(), 42n)
  assert.throws(() => api.loadModuleSync(), /Pass Wasm bytes/)
  assert.throws(() => mod.effects.doubleVal(3n), /loadEffects/)
  assert.equal(api.loadModuleSync(bytes).fn.doubleVal(21n), 42n)
  assert.equal(mod.liveAllocations(), 0n)
`,
    minMjsPath,
    minWasmPath,
  ],
  'standalone wasm-core ESM',
)
const minMod = minModNs.loadModuleSync()
assert.equal(minMod.runMainSync(), 42n)
assert.equal(await minMod.runMain(), 42n)
assert.equal(minMod.fn.main(), 42n)
assert.equal(Effect.runSync(minMod.effects.doubleVal(21n)), 42n)
assert.equal(await Effect.runPromise(minMod.effects.doubleVal(15n)), 30n)
assert.equal(minMod.liveAllocations(), 0n)

const syncModNs = await import(pathToFileURL(syncMjsPath).href)
const syncMod = syncModNs.loadModuleSync()
const syncModAsync = await syncModNs.loadModule()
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

// Sync Context.Service + Layer.succeed composed via .pipe(Layer.provideMerge(...)) + Data.TaggedError
const SyncTag = Context.Service('SyncTag')
const syncAuditEvents = []
const syncLayer = Layer.succeed(syncModNs.AuditLog, {
  record: (msg) =>
    Effect.sync(() => {
      syncAuditEvents.push(msg)
    }),
}).pipe(Layer.provideMerge(Layer.succeed(SyncTag, { label: 'sync-core' })))

const syncExit = Effect.runSyncExit(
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
console.log(
  `[SUITE 3 OK] wasm-core --emit-js runSync add=${addSyncRes} fib10=${fibSyncRes} slab=${s1}->${s2} liveAllocations=${syncMod.liveAllocations()}n`,
)

// ---- Suite 4: wasm-core --asyncify --emit-js (JSPI-free Asyncify on Node v26) ----
const asyWasmPath = path.join(buildDir, 'asyncify/asyncify_demo_app.wasm')
const asyMjsPath = path.join(buildDir, 'asyncify/asyncify_demo_app.mjs')
const asyDtsPath = path.join(buildDir, 'asyncify/asyncify_demo_app.d.ts')
const asyMjsText = fs.readFileSync(asyMjsPath, 'utf8')
const asyDtsText = fs.readFileSync(asyDtsPath, 'utf8')
assertCleanJsWrapper(asyMjsText, 'asyncify_demo_app.mjs')
assertCleanJsWrapper(asyDtsText, 'asyncify_demo_app.d.ts')

const asyWasmBytes = fs.readFileSync(asyWasmPath)
assert.equal(countTailCallOpcodes(asyWasmBytes), 0, 'asyncify .wasm must contain zero return_call opcodes')
const asyStats = parseKvReport(fs.readFileSync(path.join(buildDir, 'asyncify_stats.txt'), 'utf8'))

const asyModNs = await import(pathToFileURL(asyMjsPath).href)
const asyMod = await asyModNs.loadModule()
assert.equal(typeof asyMod.exports.asyncify_start_unwind, 'function')
assert.equal(typeof asyMod.exports.asyncify_stop_unwind, 'function')
assert.equal(typeof asyMod.exports.asyncify_start_rewind, 'function')
assert.equal(typeof asyMod.exports.asyncify_stop_rewind, 'function')
assert.equal(asyMod.liveAllocations(), 0n)

const sleepAddVal = await Effect.runPromise(asyMod.effects.sleepAndAdd(19n, 23n))
assert.equal(sleepAddVal, 42n)

const concurrentElapsed = await Effect.runPromise(asyMod.effects.demoConcurrentSleep())
assert.ok(concurrentElapsed < 150n, `Expected 4x40ms concurrent Asyncify sleep < 150ms, got ${concurrentElapsed}ms`)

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
    Effect.catchTag('RiskRejected', (e) => Effect.succeed(`asyncify-caught:${e.reason}`)),
  ),
)
assert.equal(asyRecovered, 'asyncify-caught:negative risk score')
assert.ok(asyEvents.includes('scope:acquired'), 'scope acquire must run')
assert.ok(asyEvents.includes('scope:released'), 'scope release must run')
assert.ok(asyEvents.includes('asyncify-score=-5'), 'async capability must run')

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
console.log(
  `[SUITE 4 OK] wasm-core --asyncify sleepAndAdd=${sleepAddVal} concurrent4x40ms=${concurrentElapsed}ms rewrittenTailCalls=${asyStats.get('rewrittenTailCalls')} slabSum=${asySlabSum} liveAllocations=${asyMod.liveAllocations()}n`,
)

// ---- Suite 5: wasm-cm --emit-wit + Pure-.tky Component Model (wasm-tools + wasmtime) ----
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
  `[SUITE 5 OK] wasm-cm wit=exit0 validate=exit0 add=${rAdd} pos=${rPos} greet=${rGreet} pt=${rPt} div=${rDivOk}|${rDivZero}|${rDivNeg} now=${rNow} liveAllocations=${rLive}`,
)
console.log('[ALL 5 WASM 3-TARGET SUITES PASSED]')
