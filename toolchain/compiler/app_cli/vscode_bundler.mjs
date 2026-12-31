// Build-time module run with node --input-type=module --eval. No project code
// is evaluated. The CLI supplies a fresh, private staging output directory.
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'

const [, project, output] = process.argv
if (!project || !output) throw Error('Usage: vscode_bundler <project> <output>')

const projectRoot = path.resolve(project)
const outputRoot = path.resolve(output)
const stageDir = path.join(outputRoot, '.tky-stage')
const extDir = path.join(outputRoot, 'extension')
const forbiddenDirs = new Set(['_build', 'target', 'node_modules', 'test', 'tests', '.git', '.orca', '.tky-stage'])
const forbiddenExts = new Set(['.tky', '.tkyx', '.fsl', '.vsix'])
const defaultMimeTypes = new Map([
  ['.json', 'application/json'],
  ['.cjs', 'application/javascript'],
  ['.js', 'application/javascript'],
  ['.mjs', 'application/javascript'],
  ['.wasm', 'application/wasm'],
  ['.png', 'image/png'],
  ['.svg', 'image/svg+xml'],
  ['.jpg', 'image/jpeg'],
  ['.jpeg', 'image/jpeg'],
  ['.gif', 'image/gif'],
  ['.webp', 'image/webp'],
  ['.ico', 'image/x-icon'],
  ['.css', 'text/css'],
  ['.html', 'text/html'],
  ['.md', 'text/markdown'],
  ['.txt', 'text/plain'],
  ['.xml', 'application/xml'],
  ['.vsixmanifest', 'text/xml'],
])

function xmlEscape(value) {
  return String(value)
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;')
}

function hasControlChar(text) {
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i)
    if (code <= 0x1f || code === 0x7f) return true
  }
  return false
}

function assertSafeRelPath(raw) {
  if (typeof raw !== 'string' || raw.length === 0) throw Error('Invalid empty asset path')
  const normalized = raw.replace(/^\.\//, '')
  if (
    normalized.length === 0 ||
    normalized.startsWith('/') ||
    normalized.includes('\\') ||
    hasControlChar(normalized)
  ) {
    throw Error('Unsafe extension asset path: ' + raw)
  }
  const parts = normalized.split('/')
  for (const part of parts) {
    if (part === '' || part === '.' || part === '..') throw Error('Invalid path segment in: ' + raw)
    if (forbiddenDirs.has(part)) throw Error('Forbidden directory in extension asset path: ' + raw)
  }
  const ext = path.extname(normalized).toLowerCase()
  if (forbiddenExts.has(ext)) throw Error('Forbidden extension asset file type: ' + raw)
  return normalized
}

function assertLinkFreeFile(baseDir, relPath) {
  const parts = relPath.split('/')
  let cur = baseDir
  for (let i = 0; i < parts.length; i++) {
    cur = path.join(cur, parts[i])
    const info = fs.lstatSync(cur, { throwIfNoEntry: false })
    if (!info) return null
    if (info.isSymbolicLink()) throw Error('Refusing symlink in extension path: ' + cur)
    if (i < parts.length - 1 && !info.isDirectory()) throw Error('Expected directory in path: ' + cur)
    if (i === parts.length - 1 && !info.isFile()) throw Error('Expected regular file: ' + cur)
  }
  return cur
}

function copyStaticFile(relPath, allowOverwrite = false) {
  const clean = assertSafeRelPath(relPath)
  const src = assertLinkFreeFile(projectRoot, clean)
  if (!src) throw Error('Missing extension asset referenced by package.json: ' + clean)
  const dst = path.join(extDir, clean)
  if (!allowOverwrite && fs.lstatSync(dst, { throwIfNoEntry: false })) return clean
  fs.mkdirSync(path.dirname(dst), { recursive: true })
  fs.writeFileSync(dst, fs.readFileSync(src), { flag: allowOverwrite ? 'w' : 'wx' })
  return clean
}

function copyOptionalDirAssets(dirRel) {
  const full = path.join(projectRoot, dirRel)
  const rootInfo = fs.lstatSync(full, { throwIfNoEntry: false })
  if (!rootInfo) return
  if (rootInfo.isSymbolicLink() || !rootInfo.isDirectory()) throw Error('Invalid assets directory: ' + full)
  function walk(absDir, prefix) {
    for (const name of fs.readdirSync(absDir).sort()) {
      if (/[/\\:]/.test(name) || hasControlChar(name) || name === '.' || name === '..') {
        throw Error('Invalid asset name: ' + name)
      }
      if (forbiddenDirs.has(name)) continue
      const src = path.join(absDir, name)
      const rel = prefix + name
      const info = fs.lstatSync(src)
      if (info.isSymbolicLink()) throw Error('Refusing symlink asset: ' + rel)
      if (info.isDirectory()) {
        walk(src, rel + '/')
        continue
      }
      if (!info.isFile()) throw Error('Expected regular asset file: ' + rel)
      const ext = path.extname(name).toLowerCase()
      if (forbiddenExts.has(ext)) continue
      const dst = path.join(extDir, rel)
      if (fs.lstatSync(dst, { throwIfNoEntry: false })) continue
      fs.mkdirSync(path.dirname(dst), { recursive: true })
      fs.writeFileSync(dst, fs.readFileSync(src), { flag: 'wx' })
    }
  }
  walk(full, dirRel + '/')
}

function isNonEmptyString(value) {
  return typeof value === 'string' && value.trim().length > 0
}

function readPackageManifest() {
  const pkgPath = assertLinkFreeFile(projectRoot, 'package.json')
  if (!pkgPath) throw Error('Missing package.json in VS Code extension project')
  const pkg = JSON.parse(fs.readFileSync(pkgPath, 'utf8'))
  if (!pkg || typeof pkg !== 'object' || Array.isArray(pkg)) throw Error('package.json must be a JSON object')
  for (const field of ['name', 'version', 'publisher']) {
    if (!isNonEmptyString(pkg[field])) throw Error('package.json must define non-empty string field: ' + field)
  }
  if (!isNonEmptyString(pkg.engines?.vscode)) {
    throw Error('package.json must define non-empty string field: engines.vscode')
  }
  return pkg
}

function patchJspiModule(source, mjsName) {
  const exportMarker = 'export { Effect };'
  const exportIdx = source.indexOf(exportMarker)
  if (exportIdx < 0) throw Error('Expected JSPI wrapper marker "export { Effect };" in ' + mjsName)
  const preamble = source.slice(0, exportIdx)
  const preserved = []
  for (const line of preamble.split(/\r?\n/)) {
    if (/^const (?:ENTRY_FN|ENTRY_CAPS) = .+;/.test(line)) {
      preserved.push(line)
    }
  }
  const directRunIdx = source.lastIndexOf('\nif (isDirectRun) {')
  let body = directRunIdx > exportIdx ? source.slice(exportIdx, directRunIdx) : source.slice(exportIdx)
  body = body.replaceAll('new URL(WASM_FILE, import.meta.url)', '__tkyPath.join(__dirname, WASM_FILE)')
  body = body.replaceAll('import.meta.url', '__tkyUrl.pathToFileURL(__filename).href')
  body = body.replaceAll(
    'process.getBuiltinModule("fs/promises").readFile(source, { signal })',
    '__tkyFsPromises.readFile(source, { signal })',
  )
  if (body.includes('import.meta')) {
    throw Error('Unsupported import.meta reference remained after patching ' + mjsName)
  }
  const header = [
    'import * as __tkyFsPromises from "node:fs/promises";',
    'import * as __tkyPath from "node:path";',
    'import * as __tkyUrl from "node:url";',
    'import { Context, Data, Effect, Option, Result } from "effect";',
    'const isNode = true;',
    'const isDirectRun = false;',
    ...preserved,
    '',
  ].join('\n')
  return header + body + '\n'
}

function listFilesRecursive(baseDir, prefix = '', out = []) {
  for (const name of fs.readdirSync(baseDir).sort()) {
    const full = path.join(baseDir, name)
    const rel = prefix + name
    const info = fs.lstatSync(full)
    if (info.isDirectory()) {
      listFilesRecursive(full, rel + '/', out)
    } else if (info.isFile()) {
      out.push(rel)
    }
  }
  return out
}

function encodePartName(relPath) {
  return '/' + relPath.split('/').map(encodeURIComponent).join('/')
}

function buildContentTypesXml(extensionFiles) {
  const extensions = new Set(['vsixmanifest'])
  const overrides = []
  for (const rel of extensionFiles) {
    const ext = path.extname(rel).toLowerCase()
    if (ext.length > 1) {
      extensions.add(ext.slice(1))
    } else {
      overrides.push('extension/' + rel)
    }
  }
  const lines = [
    '<?xml version="1.0" encoding="utf-8"?>',
    '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">',
  ]
  for (const ext of Array.from(extensions).sort()) {
    const mime = defaultMimeTypes.get('.' + ext) ?? 'application/octet-stream'
    lines.push(`  <Default Extension="${xmlEscape(ext)}" ContentType="${xmlEscape(mime)}"/>`)
  }
  for (const rel of overrides.sort()) {
    const mime = rel.toUpperCase().includes('LICENSE') ? 'text/plain' : 'application/octet-stream'
    lines.push(`  <Override PartName="${xmlEscape(encodePartName(rel))}" ContentType="${xmlEscape(mime)}"/>`)
  }
  lines.push('</Types>')
  return lines.join('\n') + '\n'
}

function buildVsixManifestXml(pkg, hasIcon, readmePath, changelogPath, licensePath) {
  const displayName = isNonEmptyString(pkg.displayName) ? pkg.displayName : pkg.name
  const description = typeof pkg.description === 'string' ? pkg.description : ''
  const categories = Array.isArray(pkg.categories) ? pkg.categories.filter(isNonEmptyString).join(',') : 'Other'
  const engine = pkg.engines.vscode
  const props = [
    ['Microsoft.VisualStudio.Code.Engine', engine],
    [
      'Microsoft.VisualStudio.Code.ExtensionDependencies',
      Array.isArray(pkg.extensionDependencies) ? pkg.extensionDependencies.join(',') : '',
    ],
    ['Microsoft.VisualStudio.Code.ExtensionPack', Array.isArray(pkg.extensionPack) ? pkg.extensionPack.join(',') : ''],
    [
      'Microsoft.VisualStudio.Code.ExtensionKind',
      Array.isArray(pkg.extensionKind) ? pkg.extensionKind.join(',') : 'workspace',
    ],
  ]
  if (typeof pkg.repository === 'string') {
    props.push(['Microsoft.VisualStudio.Services.Links.Source', pkg.repository])
  } else if (isNonEmptyString(pkg.repository?.url)) {
    props.push(['Microsoft.VisualStudio.Services.Links.Source', pkg.repository.url])
  }
  const assets = [
    '    <Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/>',
  ]
  if (readmePath) {
    assets.push(
      `    <Asset Type="Microsoft.VisualStudio.Services.Content.Details" Path="extension/${xmlEscape(readmePath)}" Addressable="true"/>`,
    )
  }
  if (changelogPath) {
    assets.push(
      `    <Asset Type="Microsoft.VisualStudio.Services.Content.Changelog" Path="extension/${xmlEscape(changelogPath)}" Addressable="true"/>`,
    )
  }
  if (licensePath) {
    assets.push(
      `    <Asset Type="Microsoft.VisualStudio.Services.Content.License" Path="extension/${xmlEscape(licensePath)}" Addressable="true"/>`,
    )
  }
  if (hasIcon) {
    const iconRel = assertSafeRelPath(pkg.icon)
    assets.push(
      `    <Asset Type="Microsoft.VisualStudio.Services.Icons.Default" Path="extension/${xmlEscape(iconRel)}" Addressable="true"/>`,
    )
  }
  const propLines = props.map(([id, val]) => `      <Property Id="${xmlEscape(id)}" Value="${xmlEscape(val)}"/>`)
  return [
    '<?xml version="1.0" encoding="utf-8"?>',
    '<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011" xmlns:d="http://schemas.microsoft.com/developer/vsx-schema-design/2011">',
    '  <Metadata>',
    `    <Identity Language="en-US" Id="${xmlEscape(pkg.name)}" Version="${xmlEscape(pkg.version)}" Publisher="${xmlEscape(pkg.publisher)}"/>`,
    `    <DisplayName>${xmlEscape(displayName)}</DisplayName>`,
    `    <Description xml:space="preserve">${xmlEscape(description)}</Description>`,
    `    <Categories>${xmlEscape(categories || 'Other')}</Categories>`,
    '    <GalleryFlags>Public</GalleryFlags>',
    '    <Properties>',
    ...propLines,
    '    </Properties>',
    '  </Metadata>',
    '  <Installation>',
    '    <InstallationTarget Id="Microsoft.VisualStudio.Code"/>',
    '  </Installation>',
    '  <Dependencies/>',
    '  <Assets>',
    ...assets,
    '  </Assets>',
    '</PackageManifest>',
    '',
  ].join('\n')
}

function collectContributionPaths(pkg) {
  const refs = new Set()
  const contributes = pkg.contributes
  if (!contributes || typeof contributes !== 'object') return refs
  for (const [section, key] of [
    ['languages', 'configuration'],
    ['grammars', 'path'],
    ['snippets', 'path'],
    ['themes', 'path'],
    ['iconThemes', 'path'],
  ]) {
    const entries = contributes[section]
    if (!Array.isArray(entries)) continue
    for (const item of entries) {
      if (isNonEmptyString(item?.[key])) refs.add(item[key])
    }
  }
  if (Array.isArray(contributes.jsonValidation)) {
    for (const item of contributes.jsonValidation) {
      const url = item?.url
      if (isNonEmptyString(url) && !/^(?:https?:|data:)/i.test(url)) refs.add(url)
    }
  }
  return refs
}

function buildAutoEntrySource(mjsFile) {
  return [
    "import { Effect, Layer } from 'effect'",
    "import { closeExtensionScope, composeVscodeHostLayer, createExtensionScope } from '@tsukuyomi/vscode/host_bridge'",
    `import * as guest from './${mjsFile}'`,
    '',
    'let activeScope = null',
    '',
    'export async function activate(context) {',
    "  const rawVscode = await import('vscode')",
    '  const vscodeApi = rawVscode?.window ? rawVscode : (rawVscode?.default ?? rawVscode)',
    '  const mod = await Effect.runPromise(guest.loadModule())',
    '  const extScope = createExtensionScope()',
    '  const services = {}',
    "  for (const key of ['VscodeWindow', 'VscodeWorkspace', 'VscodeCommands', 'VscodeLanguageClient', 'VscodeEnv']) {",
    '    if (guest[key]) services[key] = guest[key]',
    '  }',
    '  const layer = Object.keys(services).length > 0',
    '    ? composeVscodeHostLayer(services, { vscodeApi, extScope })',
    '    : Layer.empty',
    '  activeScope = extScope',
    '  context?.subscriptions?.push?.(extScope.toVscodeDisposable())',
    '  if (typeof mod.effects?.activateExtension === "function") {',
    '    return Effect.runPromise(mod.effects.activateExtension().pipe(Effect.provide(layer)))',
    '  }',
    '  if (typeof mod.runMain === "function") {',
    '    return Effect.runPromise(mod.runMain().pipe(Effect.provide(layer)))',
    '  }',
    '  return { status: "active" }',
    '}',
    '',
    'export async function deactivate() {',
    '  if (!activeScope) return { status: "stopped" }',
    '  const scope = activeScope',
    '  activeScope = null',
    '  const disposalOrder = await closeExtensionScope(scope)',
    '  return { status: "stopped", disposalOrder }',
    '}',
    '',
  ].join('\n')
}

function escapeRegExp(text) {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}

function writeRolldownConfig(cfgPath, opts) {
  const { stagedMjs, stagedBridge, stagedPolicy, mjsFile, effectEntry, moduleDirs } = opts
  const effectDir = path.dirname(effectEntry)
  const mjsPattern = escapeRegExp(mjsFile)
  const configSrc = [
    "import path from 'node:path'",
    "import fs from 'node:fs'",
    `const stagedMjs = ${JSON.stringify(stagedMjs)}`,
    `const stagedBridge = ${JSON.stringify(stagedBridge)}`,
    `const stagedPolicy = ${JSON.stringify(stagedPolicy)}`,
    `const mjsFile = ${JSON.stringify(mjsFile)}`,
    `const mjsSuffixRe = new RegExp('(?:^|\\\\/)' + ${JSON.stringify(mjsPattern)} + '$')`,
    `const effectEntry = ${JSON.stringify(effectEntry)}`,
    `const effectDir = ${JSON.stringify(effectDir)}`,
    `const moduleDirs = ${JSON.stringify(moduleDirs)}`,
    'function resolveEffectSubpath(sub) {',
    '  const base = path.join(effectDir, sub)',
    '  for (const cand of [base, base + ".js", path.join(base, "index.js")]) {',
    '    if (fs.existsSync(cand) && fs.statSync(cand).isFile()) return cand',
    '  }',
    '  return base',
    '}',
    'const tkyVscodePlugin = {',
    "  name: 'tky-vscode-resolve',",
    '  resolveId(id) {',
    "    if (id === 'vscode') return { id: 'vscode', external: true }",
    "    if (id === '@tsukuyomi/vscode/host_bridge' || /(?:^|\\/)host_bridge\\.mjs$/.test(id)) return stagedBridge",
    "    if (id === '@tsukuyomi/vscode/launch_policy' || /(?:^|\\/)launch_policy\\.mjs$/.test(id)) return stagedPolicy",
    "    if (id === '@tsukuyomi/vscode/module' || id === './' + mjsFile || mjsSuffixRe.test(id)) return stagedMjs",
    "    if (id === 'effect') return effectEntry",
    "    if (id.startsWith('effect/')) return resolveEffectSubpath(id.slice('effect/'.length))",
    '    return null',
    '  },',
    '}',
    'export default {',
    "  external: ['vscode'],",
    '  plugins: [tkyVscodePlugin],',
    '  resolve: { modules: moduleDirs },',
    '  output: { dynamicImportInCjs: false },',
    '  checks: { commonJsVariableInEsm: false },',
    '  onLog(level, log, handler) {',
    "    handler(log.code === 'UNRESOLVED_IMPORT' ? 'error' : level, log)",
    '  },',
    '}',
    '',
  ].join('\n')
  fs.writeFileSync(cfgPath, configSrc, { flag: 'wx' })
}

const pkg = readPackageManifest()
const stagedEntries = fs.readdirSync(stageDir).sort()
const wasmFiles = stagedEntries.filter((f) => f.endsWith('.wasm'))
if (wasmFiles.length !== 1) throw Error('Expected exactly one staged .wasm file, found: ' + wasmFiles.join(', '))
const wasmFile = wasmFiles[0]
const mjsFile = wasmFile.slice(0, -5) + '.mjs'
if (!stagedEntries.includes(mjsFile)) throw Error('Missing staged wrapper matching ' + wasmFile + ': ' + mjsFile)
for (const req of ['host_bridge.mjs', 'launch_policy.mjs']) {
  if (!stagedEntries.includes(req)) throw Error('Missing staged file: ' + req)
}

const effectEnv = process.env.TKY_EFFECT_ENTRY
if (!isNonEmptyString(effectEnv)) throw Error('Set TKY_EFFECT_ENTRY to the Effect module entry path')
const effectEntry = path.resolve(effectEnv)
const cli = process.env.TKY_ROLLDOWN || 'rolldown'

fs.mkdirSync(extDir, { recursive: true })
fs.writeFileSync(path.join(extDir, wasmFile), fs.readFileSync(path.join(stageDir, wasmFile)), { flag: 'wx' })

const workDir = fs.mkdtempSync(path.join(outputRoot, '.tky-bundle-'))
try {
  const stagedWorkDir = path.join(workDir, 'staged')
  fs.mkdirSync(stagedWorkDir, { recursive: true })
  const stagedMjs = path.join(stagedWorkDir, mjsFile)
  const stagedBridge = path.join(stagedWorkDir, 'host_bridge.mjs')
  const stagedPolicy = path.join(stagedWorkDir, 'launch_policy.mjs')
  const rawMjs = fs.readFileSync(path.join(stageDir, mjsFile), 'utf8')
  fs.writeFileSync(stagedMjs, patchJspiModule(rawMjs, mjsFile), { flag: 'wx' })
  fs.writeFileSync(stagedBridge, fs.readFileSync(path.join(stageDir, 'host_bridge.mjs')), { flag: 'wx' })
  fs.writeFileSync(stagedPolicy, fs.readFileSync(path.join(stageDir, 'launch_policy.mjs')), { flag: 'wx' })
  fs.rmSync(stageDir, { recursive: true, force: true })

  let entryPath
  const defaultEntry = assertLinkFreeFile(projectRoot, 'extension.mjs')
  if (defaultEntry) {
    entryPath = defaultEntry
  } else if (isNonEmptyString(pkg.main)) {
    const relMain = assertSafeRelPath(pkg.main)
    const mainFile = assertLinkFreeFile(projectRoot, relMain)
    if (!mainFile) throw Error('Configured package.json main entry not found: ' + pkg.main)
    entryPath = mainFile
  } else {
    entryPath = path.join(workDir, 'entry.mjs')
    fs.writeFileSync(entryPath, buildAutoEntrySource(mjsFile), { flag: 'wx' })
  }

  const effectNodeModules = path.dirname(path.dirname(path.dirname(effectEntry)))
  const moduleDirs = [path.join(projectRoot, 'node_modules')]
  if (isNonEmptyString(process.env.TKY_VSCODE_NODE_MODULES)) {
    moduleDirs.push(path.resolve(process.env.TKY_VSCODE_NODE_MODULES))
  }
  moduleDirs.push(effectNodeModules, 'node_modules')

  const cfgPath = path.join(workDir, 'rolldown.config.mjs')
  writeRolldownConfig(cfgPath, {
    stagedMjs,
    stagedBridge,
    stagedPolicy,
    mjsFile,
    effectEntry,
    moduleDirs,
  })

  const tmpBundle = path.join(workDir, 'extension.cjs')
  execFileSync(
    cli,
    [
      '--config=' + cfgPath,
      '--input=' + entryPath,
      '--file=' + tmpBundle,
      '--platform=node',
      '--format=cjs',
      '--external=vscode',
      '--minify',
      '--no-codeSplitting',
    ],
    {
      env: { ...process.env, TKY_EFFECT_ENTRY: effectEntry },
      stdio: ['ignore', 'pipe', 'pipe'],
    },
  )
  if (!fs.lstatSync(tmpBundle).isFile()) throw Error('Invalid Rolldown output')
  fs.renameSync(tmpBundle, path.join(extDir, 'extension.cjs'))
} finally {
  fs.rmSync(workDir, { recursive: true, force: true })
  fs.rmSync(stageDir, { recursive: true, force: true })
}

for (const ref of collectContributionPaths(pkg)) {
  copyStaticFile(ref)
}

const outPkg = { ...pkg, main: './extension.cjs' }
delete outPkg.type
delete outPkg.scripts
delete outPkg.dependencies
delete outPkg.devDependencies
delete outPkg.optionalDependencies
delete outPkg.peerDependencies

const resizedIcon = fs.lstatSync(path.join(extDir, 'icon.png'), { throwIfNoEntry: false })
if (isNonEmptyString(outPkg.icon)) {
  const iconRel = assertSafeRelPath(outPkg.icon)
  if (iconRel !== 'icon.png' || !resizedIcon?.isFile()) {
    outPkg.icon = copyStaticFile(outPkg.icon)
  } else {
    outPkg.icon = 'icon.png'
  }
} else if (resizedIcon?.isFile()) {
  outPkg.icon = 'icon.png'
}

const hasIcon = Boolean(
  isNonEmptyString(outPkg.icon) &&
  fs.lstatSync(path.join(extDir, assertSafeRelPath(outPkg.icon)), { throwIfNoEntry: false })?.isFile(),
)

let readmePath = null
let changelogPath = null
let licensePath = null
for (const name of fs.readdirSync(projectRoot).sort()) {
  const lower = name.toLowerCase()
  if (lower === 'readme.md' && assertLinkFreeFile(projectRoot, name)) {
    readmePath = copyStaticFile(name)
  } else if (lower === 'changelog.md' && assertLinkFreeFile(projectRoot, name)) {
    changelogPath = copyStaticFile(name)
  } else if (
    (lower === 'license' || lower === 'license.md' || lower === 'license.txt') &&
    assertLinkFreeFile(projectRoot, name)
  ) {
    licensePath = copyStaticFile(name)
  } else if (/^package\.nls(?:\.[A-Za-z0-9-]+)?\.json$/.test(name) && assertLinkFreeFile(projectRoot, name)) {
    copyStaticFile(name)
  }
}

copyOptionalDirAssets('assets')

fs.writeFileSync(path.join(extDir, 'package.json'), JSON.stringify(outPkg, null, 2) + '\n', { flag: 'wx' })

const extFiles = listFilesRecursive(extDir)
fs.writeFileSync(path.join(outputRoot, '[Content_Types].xml'), buildContentTypesXml(extFiles), { flag: 'wx' })
fs.writeFileSync(
  path.join(outputRoot, 'extension.vsixmanifest'),
  buildVsixManifestXml(outPkg, hasIcon, readmePath, changelogPath, licensePath),
  { flag: 'wx' },
)

const vsixFd = fs.openSync(outputRoot + '.vsix', 'wx')
try {
  execFileSync('zip', ['-q', '-X', '-D', '-r', '-', '.'], {
    cwd: outputRoot,
    stdio: ['ignore', vsixFd, 'pipe'],
    env: { ...process.env, ZIPOPT: '', ZIP: '' },
  })
} finally {
  fs.closeSync(vsixFd)
}
