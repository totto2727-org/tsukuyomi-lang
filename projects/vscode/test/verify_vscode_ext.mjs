// End-to-end verification harness for projects/vscode/
// Validates VS Code manifest/grammar/language-config, compiles core.tky to Wasm,
// exercises std/vscode Effect v4 Layer DI + Scope<->Disposable LIFO disposal in Node v26
// with liveAllocations() === 0n, performs a real stdio LSP handshake framed & verified
// by Wasm std/lsp + std/jsonrpc against tky lsp, and enforces repo coding rules.

import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import * as fs from 'node:fs'
import * as path from 'node:path'

import { Cause, Effect, Exit, Layer, Result } from 'effect'

import {
  composeVscodeHostLayer,
  createExtensionScope,
  createMockVscodeHostEnv,
} from '../../../toolchain/std/vscode/host_bridge.mjs'

const testDir = path.dirname(new URL(import.meta.url).pathname)
const extDir = path.resolve(testDir, '..')
const repoRoot = path.resolve(extDir, '../../toolchain')
const tkyBin = process.env.TKY_BIN || path.join(repoRoot, '_build/bin/tky')
const wasmDir = path.join(extDir, '_build/wasm')
const wasmPath = path.join(wasmDir, 'tsukuyomi_vscode.wasm')
const mjsPath = path.join(wasmDir, 'tsukuyomi_vscode.mjs')
const dtsPath = path.join(wasmDir, 'tsukuyomi_vscode.d.ts')
const hostBridgePath = path.join(repoRoot, 'std/vscode/host_bridge.mjs')

function readJson(filePath) {
  return JSON.parse(fs.readFileSync(filePath, 'utf8'))
}

function collectRegexes(node, trail, out) {
  if (!node || typeof node !== 'object') return
  if (Array.isArray(node)) {
    node.forEach((item, i) => collectRegexes(item, `${trail}[${i}]`, out))
    return
  }
  for (const key of ['match', 'begin', 'end', 'while', 'firstLineMatch']) {
    if (typeof node[key] === 'string') {
      out.push({ path: `${trail}.${key}`, pattern: node[key] })
    }
  }
  for (const [k, v] of Object.entries(node)) {
    if (k !== 'match' && k !== 'begin' && k !== 'end' && k !== 'while' && k !== 'firstLineMatch') {
      collectRegexes(v, `${trail}.${k}`, out)
    }
  }
}

function walkFiles(dir, skipBuild, out = []) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (entry.name === 'node_modules' || entry.name === '.git') continue
    if (skipBuild && entry.name === '_build') continue
    const full = path.join(dir, entry.name)
    if (entry.isDirectory()) {
      walkFiles(full, skipBuild, out)
    } else {
      out.push(full)
    }
  }
  return out
}

// 1. Validate package.json, language-configuration.json, and tmLanguage.json
const pkgJson = readJson(path.join(extDir, 'package.json'))
assert.equal(pkgJson.name, 'tsukuyomi-vscode')
assert.equal(pkgJson.main, './extension.mjs')
assert.equal(pkgJson.type, 'module')
assert.ok(pkgJson.engines?.vscode, 'engines.vscode must be set')
assert.ok(Array.isArray(pkgJson.activationEvents) && pkgJson.activationEvents.length > 0)
const lang = pkgJson.contributes.languages.find((l) => l.id === 'tsukuyomi')
assert.ok(lang, 'tsukuyomi language contribution required')
for (const ext of ['.tky', '.tkyx']) {
  assert.ok(lang.extensions.includes(ext), `missing extension ${ext}`)
}
for (const fn of ['tky.mod', 'tky.pkg']) {
  assert.ok(lang.filenames.includes(fn), `missing filename ${fn}`)
}
assert.ok(new RegExp(lang.firstLine).test('#!/usr/bin/env tkyx'), 'firstLine must match tkyx shebang')

const expectedCommands = [
  'tsukuyomi.check',
  'tsukuyomi.build',
  'tsukuyomi.test',
  'tsukuyomi.prove',
  'tsukuyomi.runTkyx',
  'tsukuyomi.restartLsp',
]
for (const cmdId of expectedCommands) {
  assert.ok(
    pkgJson.contributes.commands.some((c) => c.command === cmdId),
    `missing command ${cmdId}`,
  )
}
assert.ok(pkgJson.contributes.configuration?.properties, 'contributes.configuration.properties required')
const grammarEntry = pkgJson.contributes.grammars.find((g) => g.language === 'tsukuyomi')
assert.equal(grammarEntry?.scopeName, 'source.tsukuyomi')

assert.equal(pkgJson.capabilities.untrustedWorkspaces.supported, false)
for (const key of ['tkyPath', 'tkyxPath', 'stdDir']) {
  assert.equal(pkgJson.contributes.configuration.properties['tsukuyomi.' + key].scope, 'machine')
}
const langConfig = readJson(path.join(extDir, 'language-configuration.json'))
assert.equal(langConfig.comments?.lineComment, '--')
assert.equal(langConfig.folding?.offSide, true)
assert.ok(Array.isArray(langConfig.brackets) && langConfig.brackets.length === 3)
assert.ok(Array.isArray(langConfig.autoClosingPairs) && langConfig.autoClosingPairs.length >= 4)
assert.ok(new RegExp(langConfig.indentationRules.increaseIndentPattern).test('fn foo x ='))
assert.ok(new RegExp(langConfig.indentationRules.decreaseIndentPattern).test('  | Some x -> x'))
assert.ok(new RegExp(langConfig.wordPattern).test('@std.foo'))

const grammar = readJson(path.join(extDir, 'syntaxes/tsukuyomi.tmLanguage.json'))
assert.equal(grammar.scopeName, 'source.tsukuyomi')
const regexList = []
collectRegexes(grammar, 'grammar', regexList)
assert.ok(regexList.length >= 15, `expected rich grammar rules, got ${regexList.length}`)
for (const r of regexList) {
  assert.doesNotThrow(() => new RegExp(r.pattern), `invalid regex at ${r.path}: ${r.pattern}`)
}
assert.ok(new RegExp(grammar.repository.shebang.match, 'm').test('#!/usr/bin/env tkyx'))
assert.ok(new RegExp(grammar.repository.frontmatter.begin, 'm').test('---'))
assert.ok(new RegExp(grammar.repository.comments.match, 'm').test('-- hello'))
assert.ok(new RegExp(grammar.repository['qualified-alias'].patterns[0].match).test('@json.stringify'))
console.log(`[VERIFY 1/6] Manifest, language-config & TextMate grammar OK (${regexList.length} regexes compiled)`)

// 2. Build projects/vscode with tky build --target wasm-jspi --emit-js
const buildRes = spawnSync(tkyBin, ['build', '--target', 'wasm-jspi', '--emit-js', extDir], {
  cwd: repoRoot,
  encoding: 'utf8',
})
assert.equal(
  buildRes.status,
  0,
  `tky build --target wasm-jspi --emit-js failed:\nstdout:\n${buildRes.stdout}\nstderr:\n${buildRes.stderr}`,
)
assert.ok(fs.existsSync(wasmPath) && fs.statSync(wasmPath).size > 0, 'missing generated .wasm')
assert.ok(fs.existsSync(mjsPath) && fs.statSync(mjsPath).size > 0, 'missing generated .mjs')
assert.ok(fs.existsSync(dtsPath) && fs.statSync(dtsPath).size > 0, 'missing generated .d.ts')
console.log(
  `[VERIFY 2/6] Wasm build OK (${fs.statSync(wasmPath).size} bytes wasm, ${fs.statSync(mjsPath).size} bytes mjs, ${fs.statSync(dtsPath).size} bytes d.ts)`,
)

// 3. Load generated Wasm Effect module and test core directly via std/vscode Effect v4 Layers
const wasmApi = await import(mjsPath)
const {
  loadModule,
  VscodeWindow,
  VscodeWorkspace,
  VscodeCommands,
  VscodeLanguageClient,
  VscodeEnv,
  ProcessRunner,
  WorkspaceNotFoundError,
  InvalidBuildTargetError,
  InvalidScriptFileError,
  CommandFailedError,
} = wasmApi

const mod = await Effect.runPromise(loadModule())
assert.equal(mod.liveAllocations(), 0n, 'initial liveAllocations must be 0n')

const services = {
  VscodeWindow,
  VscodeWorkspace,
  VscodeCommands,
  VscodeLanguageClient,
  VscodeEnv,
}

const recordedCalls = []

function buildTestLayer(opts, exitCode = 0, stdout = 'OK', stderr = '', useRealFs = false) {
  const mockEnv = createMockVscodeHostEnv(opts)
  const extScope = createExtensionScope()
  const fsApi = useRealFs
    ? fs
    : {
        existsSync: (p) => Boolean(opts.exists ? opts.exists(p) : opts.files?.has(p)),
        readFileSync: (p) => opts.files?.get(p) ?? '',
      }
  const runnerLayer = Layer.succeed(ProcessRunner, {
    execCommand: (program, args, cwd, envJson) => {
      recordedCalls.push({ program, args, cwd, env: JSON.parse(envJson) })
      return JSON.stringify({ exitCode, stdout, stderr })
    },
  })
  return composeVscodeHostLayer(services, {
    vscodeApi: mockEnv.vscodeApi,
    languageClientModule: mockEnv.languageClientModule,
    extScope,
    fsApi,
    envSource: opts.env ?? {},
  }).pipe(Layer.provideMerge(runnerLayer))
}

// (3a) Workspace discovery (real repo root)
const realRepoLayer = buildTestLayer(
  {
    folders: [repoRoot],
    activeFile: path.join(extDir, 'core.tky'),
    config: {},
    env: { TKY_BIN: tkyBin, TKYX_BIN: '/env/tkyx' },
  },
  0,
  'OK',
  '',
  true,
)

const disc = JSON.parse(
  await Effect.runPromise(mod.effects.discoverWorkspaceJson('').pipe(Effect.provide(realRepoLayer))),
)
assert.equal(disc.workspaceRoot, extDir)
assert.equal(disc.moduleName, 'tsukuyomi_vscode')
assert.equal(disc.hasTkyMod, true)
assert.equal(disc.hasTkyPkg, true)
assert.equal(disc.activeFileKind, 'tky')

// (3b) Standalone .tkyx discovery
const tkyxLayer = buildTestLayer({
  folders: [],
  activeFile: '/tmp/scripts/hello.tkyx',
  config: {},
  env: {},
  files: new Map(),
})
const tkyxDisc = JSON.parse(
  await Effect.runPromise(mod.effects.discoverWorkspaceJson('').pipe(Effect.provide(tkyxLayer))),
)
assert.equal(tkyxDisc.isStandaloneTkyx, true)
assert.equal(tkyxDisc.workspaceRoot, '/tmp/scripts')

// (3c) Empty workspace raises WorkspaceNotFoundError
const emptyLayer = buildTestLayer({ folders: [], activeFile: '', files: new Map() })
const wsExit = await Effect.runPromiseExit(mod.effects.discoverWorkspaceJson('').pipe(Effect.provide(emptyLayer)))
assert.ok(Exit.isFailure(wsExit))
assert.ok(Cause.squash(wsExit.cause) instanceof WorkspaceNotFoundError)

// (3d) Schema-decoded config precedence: explicit setting > env > local > default
const settingLayer = buildTestLayer({
  folders: [repoRoot],
  activeFile: path.join(extDir, 'core.tky'),
  config: { tkyPath: '/set/tky', tkyxPath: '/set/tkyx', buildTarget: 'wasm-jspi', stdDir: '/set/std' },
  env: { TKY_BIN: '/env/tky', TKYX_BIN: '/env/tkyx', TKY_STD_DIR: '/env/std' },
  exists: () => true,
  files: new Map([[path.join(extDir, 'tky.mod'), 'module "tsukuyomi_vscode"\n']]),
})
const cfgSetting = JSON.parse(
  await Effect.runPromise(mod.effects.resolveConfigJson(repoRoot).pipe(Effect.provide(settingLayer))),
)
assert.equal(cfgSetting.tkyBin, '/set/tky')
assert.equal(cfgSetting.tkyxBin, '/set/tkyx')
assert.equal(cfgSetting.defaultBuildTarget, 'wasm-jspi')
assert.equal(cfgSetting.stdDir, '/set/std')

const cfgEnv = JSON.parse(
  await Effect.runPromise(mod.effects.resolveConfigJson(repoRoot).pipe(Effect.provide(realRepoLayer))),
)
assert.equal(cfgEnv.tkyBin, tkyBin)
assert.equal(cfgEnv.tkyxBin, '/env/tkyx')
assert.equal(cfgEnv.stdDir, '')

const cfgNoLocalExec = JSON.parse(
  await Effect.runPromise(
    mod.effects.resolveConfigJson(repoRoot).pipe(
      Effect.provide(
        buildTestLayer(
          {
            folders: [repoRoot],
            activeFile: path.join(extDir, 'core.tky'),
            config: {},
            env: {},
          },
          0,
          'OK',
          '',
          true,
        ),
      ),
    ),
  ),
)
assert.equal(cfgNoLocalExec.tkyBin, 'tky')
assert.equal(cfgNoLocalExec.tkyxBin, 'tkyx')
assert.equal(cfgNoLocalExec.stdDir, '')

const cfgDefault = JSON.parse(
  await Effect.runPromise(mod.effects.resolveConfigJson('/nowhere').pipe(Effect.provide(emptyLayer))),
)
assert.equal(cfgDefault.tkyBin, 'tky')
assert.equal(cfgDefault.tkyxBin, 'tkyx')
assert.equal(cfgDefault.defaultBuildTarget, 'native')

// (3e) Command execution + typed errors
recordedCalls.length = 0
await Effect.runPromise(mod.effects.runCheck('').pipe(Effect.provide(realRepoLayer)))
for (const tgt of ['native', 'wasm-jspi', 'wasm-cm']) {
  await Effect.runPromise(mod.effects.runBuild('', tgt).pipe(Effect.provide(realRepoLayer)))
}
await Effect.runPromise(mod.effects.runTest('', 'wasm-jspi').pipe(Effect.provide(realRepoLayer)))
await Effect.runPromise(mod.effects.runProve('').pipe(Effect.provide(realRepoLayer)))
await Effect.runPromise(mod.effects.runTkyx('/tmp/scripts/hello.tkyx').pipe(Effect.provide(tkyxLayer)))

assert.deepEqual(recordedCalls[0].args, ['check', extDir])
assert.deepEqual(recordedCalls[1].args, ['build', '--target', 'native', extDir])
assert.deepEqual(recordedCalls[2].args, ['build', '--target', 'wasm-jspi', extDir])
assert.deepEqual(recordedCalls[3].args, ['build', '--target', 'wasm-cm', extDir])
assert.deepEqual(recordedCalls[4].args, ['test', '--target', 'wasm-jspi', extDir])
assert.deepEqual(recordedCalls[5].args, ['prove', extDir])
assert.equal(recordedCalls[6].program, 'tkyx')
assert.deepEqual(recordedCalls[6].args, ['/tmp/scripts/hello.tkyx'])

const badTargetExit = await Effect.runPromiseExit(
  mod.effects.runBuild('', 'wasm-core').pipe(Effect.provide(realRepoLayer)),
)
assert.ok(Exit.isFailure(badTargetExit))
assert.ok(Cause.squash(badTargetExit.cause) instanceof InvalidBuildTargetError)

const badScriptExit = await Effect.runPromiseExit(
  mod.effects.runTkyx('/tmp/scripts/not_a_script.tky').pipe(Effect.provide(tkyxLayer)),
)
assert.ok(Exit.isFailure(badScriptExit))
assert.ok(Cause.squash(badScriptExit.cause) instanceof InvalidScriptFileError)

const failLayer = buildTestLayer(
  {
    folders: [repoRoot],
    activeFile: path.join(extDir, 'core.tky'),
    exists: (p) => fs.existsSync(p),
    files: new Map([[path.join(extDir, 'tky.mod'), 'module "tsukuyomi_vscode"\n']]),
  },
  2,
  '',
  'core.tky:10:1: boom',
)
const cmdFailExit = await Effect.runPromiseExit(mod.effects.runCheck('').pipe(Effect.provide(failLayer)))
assert.ok(Exit.isFailure(cmdFailExit))
assert.ok(Cause.squash(cmdFailExit.cause) instanceof CommandFailedError)

// (3f) Diagnostics JSON helper includes LSP 3.17 fields
const parsedDiags = JSON.parse(
  mod.fn.parseDiagnosticsJson('core.tky:3:5: type error\nproof.tky:9:1: COUNTEREXAMPLE x=1'),
)
assert.equal(parsedDiags.length, 2)
assert.equal(parsedDiags[0].file, 'core.tky')
assert.equal(parsedDiags[0].line, 3)
assert.equal(parsedDiags[0].lspUri, 'file://core.tky')
assert.equal(parsedDiags[0].lspDiagnostic.range.start.line, 2)
assert.equal(parsedDiags[1].severity, 'error')

// (3g) Wasm-side Scope <-> Disposable LIFO disposal proof (normal & error modes)
const lifoNormal = JSON.parse(
  await Effect.runPromise(mod.effects.runScopedLifecycleProof('normal').pipe(Effect.provide(realRepoLayer))),
)
assert.deepEqual(
  lifoNormal.disposalEvents.map((e) => e.kind),
  ['languageClient', 'command', 'fileWatcher', 'statusBar', 'outputChannel'],
)
const lifoErr = JSON.parse(
  await Effect.runPromise(mod.effects.runScopedLifecycleProof('error').pipe(Effect.provide(realRepoLayer))),
)
assert.equal(lifoErr.errorCaught, true)
assert.deepEqual(lifoErr.disposalOrder, ['languageClient', 'command', 'fileWatcher', 'statusBar', 'outputChannel'])
console.log('[VERIFY 3/6] Wasm core Effects, std/vscode Layers, @schema config, commands & LIFO proof OK')

// 4. Exercise extension.mjs activateWithHost + all 6 commands + deactivate() LIFO Scope disposal
const { activateWithHost, deactivate } = await import(path.join(extDir, 'extension.mjs'))
const mockHost = createMockVscodeHostEnv({
  folders: [repoRoot],
  activeFile: path.join(extDir, 'core.tky'),
  config: {
    tkyPath: tkyBin,
    tkyxPath: '/bin/echo',
    'lsp.autoStart': true,
    'trace.server': 'messages',
  },
  onQuickPick: async (items) => {
    assert.ok(items.includes('wasm-jspi'))
    assert.ok(!items.includes('wasm-core'))
    return 'wasm-jspi'
  },
})

const { state, activation } = await activateWithHost(mockHost.extContext, {
  vscodeApi: mockHost.vscodeApi,
  languageClientModule: mockHost.languageClientModule,
  wasmModule: mod,
  envSource: { TKY_BIN: tkyBin },
})
assert.equal(activation.status, 'active')
assert.equal(activation.lspRunning, true)
assert.equal(state.lastLaunchSpec.command, tkyBin)
assert.deepEqual(state.lastLaunchSpec.args, ['lsp'])
assert.equal(state.lastLaunchSpec.cwd, extDir)
assert.equal(mockHost.extContext.subscriptions.length, 1)
for (const cmdId of expectedCommands) {
  assert.ok(mockHost.registeredCommands.has(cmdId), `extension did not register ${cmdId}`)
}
// Exercise restartLsp command handler
const restartRes = JSON.parse(await mockHost.registeredCommands.get('tsukuyomi.restartLsp')(''))
assert.equal(restartRes.status, 'restarted')
assert.equal(restartRes.lspRunning, true)
// Exercise runTkyx via real /bin/echo mock binary
const tkyxExecRes = JSON.parse(await mockHost.registeredCommands.get('tsukuyomi.runTkyx')('/tmp/demo.tkyx'))
assert.equal(tkyxExecRes.ok, true)
assert.ok(tkyxExecRes.stdoutText.includes('/tmp/demo.tkyx'))
// Exercise build quickPick path via buildCommandJson
const quickPickCmd = JSON.parse(
  await Effect.runPromise(
    mod.effects.buildCommandJson('build', extDir, 'wasm-jspi').pipe(Effect.provide(realRepoLayer)),
  ),
)
assert.deepEqual(quickPickCmd.args, ['build', '--target', 'wasm-jspi', extDir])

const deactRes = await deactivate()
assert.equal(deactRes.status, 'stopped')
assert.ok(
  mockHost.events.some((e) => e.kind === 'lspStop'),
  'deactivate must stop LanguageClient',
)
assert.ok(Array.isArray(deactRes.disposalOrder) && deactRes.disposalOrder.length >= 9)
// Verify exact LIFO teardown: LanguageClient stopped first, then commands, statusBar, outputChannel
const kinds = deactRes.disposalOrder.map((e) => e.kind)
const lastLspStopIdx = kinds.indexOf('languageClient')
const firstCmdIdx = kinds.indexOf('command')
const statusBarIdx = kinds.indexOf('statusBar')
const outputIdx = kinds.indexOf('outputChannel')
assert.ok(lastLspStopIdx >= 0 && lastLspStopIdx < firstCmdIdx, `expected LSP disposed before commands: ${kinds}`)
assert.ok(firstCmdIdx < statusBarIdx, `expected commands disposed before statusBar: ${kinds}`)
assert.ok(statusBarIdx < outputIdx, `expected statusBar disposed before outputChannel: ${kinds}`)
console.log(
  `[VERIFY 4/6] extension.mjs lifecycle, 6 commands & Scope<->Disposable LIFO disposal OK (${kinds.join(' -> ')})`,
)

// Confirm zero Perceus leaks in Wasm module!
const leaks = mod.liveAllocations()
assert.equal(leaks, 0n, `Expected liveAllocations() === 0n, got ${leaks}`)
console.log(`[VERIFY 5/6] Perceus RC check OK (liveAllocations=${leaks}n)`)

// 5. Real stdio LSP handshake framed & verified directly by Wasm std/lsp + std/jsonrpc!
const launchSpec = JSON.parse(
  await Effect.runPromise(mod.effects.buildLspLaunchSpecJson(repoRoot).pipe(Effect.provide(realRepoLayer))),
)
assert.equal(launchSpec.command, tkyBin)
assert.deepEqual(launchSpec.args, ['lsp'])

const lspInput = Result.getOrThrow(mod.fn.buildLspHandshakeInput())
assert.ok(lspInput.includes('Content-Length:'), 'expected Content-Length framed handshake from std/lsp')

const lspRes = spawnSync(launchSpec.command, launchSpec.args, {
  cwd: launchSpec.cwd,
  env: { ...process.env, ...launchSpec.envHints },
  input: lspInput,
})
assert.equal(lspRes.status, 0, `tky lsp exited with ${lspRes.status}: ${lspRes.stderr.toString('utf8')}`)
const lspStderr = lspRes.stderr.toString('utf8')
assert.ok(!lspStderr.includes('PERCEUS RC LEAK'), `Perceus RC leak in tky lsp:\n${lspStderr}`)

const handshakeCheck = JSON.parse(
  Result.getOrThrow(mod.fn.verifyLspHandshakeStdout(lspRes.stdout.toString('utf8'))),
)
assert.equal(handshakeCheck.ok, true, `handshake verify failed: ${JSON.stringify(handshakeCheck)}`)
assert.equal(handshakeCheck.hoverProvider, true, 'expected hoverProvider capability')
assert.equal(handshakeCheck.definitionProvider, true, 'expected definitionProvider capability')
assert.equal(handshakeCheck.shutdownOk, true, 'expected shutdown response')
assert.equal(handshakeCheck.exitCode, 0, 'expected clean LSP exitCode 0')
assert.equal(mod.liveAllocations(), 0n, 'liveAllocations must remain 0n after LSP handshake verification')
console.log(
  `[VERIFY 6/6] Live tky lsp stdio handshake OK via Wasm std/lsp + std/jsonrpc (msgs=${handshakeCheck.messageCount}, server=${handshakeCheck.serverName}@${handshakeCheck.serverVersion})`,
)

// 6. Enforce zero banned patterns across projects/vscode/ + std/vscode/host_bridge.mjs
const bannedMod = 'read' + 'only'
const bannedType = 'Read' + 'only'
const bannedMerge = 'Layer.' + 'merge'
const bannedReflect = 'Ref' + 'lect.'
const bannedAllow = 'allow' + '('
const heredocRe = new RegExp('<<-?\\s*[\'"]?[A-Za-z_]+')

const sourceFiles = walkFiles(extDir, true)
const generatedJsFiles = [mjsPath, dtsPath]

for (const file of [...sourceFiles, ...generatedJsFiles, hostBridgePath]) {
  const rel = path.relative(repoRoot, file)
  const content = fs.readFileSync(file, 'utf8')
  if (file.endsWith('.mjs') || file.endsWith('.js') || file.endsWith('.ts')) {
    assert.ok(!content.includes(bannedMod), `${rel} contains banned modifier ${bannedMod}`)
    assert.ok(!content.includes(bannedType), `${rel} contains banned type ${bannedType}`)
    assert.ok(!content.includes(bannedMerge), `${rel} contains banned combinator ${bannedMerge}`)
    assert.ok(!content.includes(bannedReflect), `${rel} contains banned ${bannedReflect}`)
  }
  if (file.endsWith('.tky')) {
    assert.ok(!content.includes(bannedAllow), `${rel} contains banned ${bannedAllow}`)
  }
  if (!generatedJsFiles.includes(file)) {
    assert.ok(!heredocRe.test(content), `${rel} contains shell heredoc pattern`)
  }
}
console.log(
  `[ALL PASS] projects/vscode verified cleanly (${sourceFiles.length} source files + host_bridge.mjs + generated Wasm wrapper, liveAllocations=0n)`,
)
