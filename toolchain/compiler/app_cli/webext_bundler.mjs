// Build-time module run with node --input-type=module --eval. No project code
// is evaluated. The CLI supplies a fresh, private output directory.
import fs from 'node:fs'
import { createRequire } from 'node:module'
import path from 'node:path'
import { execFileSync } from 'node:child_process'

const [, project, output] = process.argv
const dest = name => path.join(output, name)
const write = (name, data) => fs.writeFileSync(dest(name), data, { flag: 'wx' })
const sizes = [16, 32, 48, 128]
const icons = Object.fromEntries(sizes.map(n => [n, 'icons/icon-' + n + '.png']))
const matches = ['https://example.com/*']
const manifest = {
  manifest_version: 3,
  name: 'Tsukuyomi Web Extension',
  version: '1.0.0',
  minimum_chrome_version: '137',
  content_security_policy: {
    extension_pages: "script-src 'self' 'wasm-unsafe-eval'; object-src 'self';",
  },
  background: { service_worker: 'background.boot.mjs', type: 'module' },
  action: { default_popup: 'popup.html', default_icon: icons },
  side_panel: { default_path: 'sidepanel.html' },
  options_ui: { page: 'options.html', open_in_tab: true },
  content_scripts: [{ matches, js: ['content.js'] }],
  web_accessible_resources: [{ matches, resources: ['content.wasm'] }],
  icons,
  permissions: ['storage', 'sidePanel'],
  optional_permissions: ['tabs', 'scripting', 'alarms', 'contextMenus'],
  host_permissions: matches,
}

function copyAssets(dir, prefix = '') {
  if (!fs.lstatSync(dir).isDirectory()) throw Error('Invalid assets directory: ' + dir)
  for (const name of fs.readdirSync(dir).sort()) {
    if (/[/\\:\x00-\x1f\x7f]/.test(name) || name === '.' || name === '..') throw Error('Invalid asset path')
    const source = path.join(dir, name)
    const rel = prefix + name
    const info = fs.lstatSync(source)
    if (info.isDirectory()) {
      copyAssets(source, rel + '/')
      continue
    }
    if (!info.isFile()) throw Error('Expected regular asset: ' + rel)
    const locale = /^_locales\/[A-Za-z0-9_]+\/messages\.json$/.test(rel)
    if (locale) JSON.parse(fs.readFileSync(source, 'utf8'))
    else if (!/\.(png|jpg|jpeg|gif|webp|avif|svg|ico|css|woff2?|ttf|otf)$/i.test(rel)) {
      throw Error('Unsupported static asset: ' + rel)
    }
    const target = locale ? rel : 'assets/' + rel
    fs.mkdirSync(path.dirname(dest(target)), { recursive: true })
    write(target, fs.readFileSync(source))
  }
}
const assets = path.join(project, 'assets')
if (fs.lstatSync(assets, { throwIfNoEntry: false })) copyAssets(assets)
if (fs.existsSync(dest('_locales'))) {
  const messages = JSON.parse(fs.readFileSync(dest('_locales/en/messages.json'), 'utf8'))
  manifest.default_locale = 'en'
  if (messages.extensionName?.message) manifest.name = '__MSG_extensionName__'
}
write('manifest.json', JSON.stringify(manifest, null, 2) + '\n')

// Service workers cannot use dynamic import or top-level await. Replace only
// the JSPI generator's Node-aware preamble and direct invocation epilogue.
const bindings = 'Context, Data, Effect, Option, Result'
const root = process.env.TKY_REPO_ROOT || (process.env.TKY_STD_DIR && path.dirname(path.resolve(process.env.TKY_STD_DIR)))
if (!root) throw Error('Set TKY_REPO_ROOT to the compiler toolchain directory')
const config = path.resolve(root, 'scripts/rolldown.config.mjs')
const cli = process.env.TKY_ROLLDOWN || 'rolldown'
const effect = process.env.TKY_EFFECT_ENTRY ||
  createRequire(path.resolve(project, 'package.json')).resolve('effect')
function bundle(source, file, format) {
  // A private entry file replaces stdin. Both paths stay on the destination
  // filesystem so the completed bundle can be published with one rename.
  const tmp = fs.mkdtempSync(path.resolve(output, '.rolldown-'))
  try {
    const input = path.join(tmp, 'entry.mjs')
    const result = path.join(tmp, file)
    fs.writeFileSync(input, source, { flag: 'wx' })
    execFileSync(cli, [
      '--config=' + config, '--input=' + input, '--file=' + result,
      '--platform=browser', '--format=' + format, '--minify', '--no-codeSplitting',
    ], { env: { ...process.env, TKY_EFFECT_ENTRY: effect } })
    if (!fs.lstatSync(result).isFile()) throw Error('Invalid Rolldown output')
    fs.renameSync(result, dest(file))
  } finally {
    fs.rmSync(tmp, { recursive: true })
  }
}
bundle('export { ' + bindings + ' } from "effect"', 'effect.mjs', 'esm')
for (const entry of ['background', 'content', 'popup', 'sidepanel', 'options']) {
  const file = entry + '.mjs'
  const source = fs.readFileSync(dest(file), 'utf8')
  const start = source.indexOf('export { Effect };')
  const end = source.lastIndexOf('\nif (isDirectRun) {')
  if (start < 0 || end <= start || !source.includes('runMain()')) throw Error('Expected JSPI main wrapper: ' + file)
  let body = source.slice(start, end)
  if (entry === "content") {
    body = body.replaceAll("import.meta.url", "chrome.runtime.getURL(\"content.mjs\")")
  }
  if (entry !== 'content' && entry !== 'background') {
    body = body.replace('console.log(s);',
      'document.getElementById("app").textContent = new DOMParser().parseFromString(s, "text/html").body.textContent;')
  }
  const wrapper = 'import { ' + bindings + ' } from "./effect.mjs";\nconst isNode = false;\n' + body
  fs.writeFileSync(dest(file), wrapper)
  const boot = [
    'import { Effect, loadModule } from "./' + file + '";',
    'import { createWebExtHost } from "./host_bridge.mjs";',
    'const host = createWebExtHost(chrome, Effect);',
    'globalThis.addEventListener("pagehide", () => host.close(), { once: true });',
    'async function start() {',
    '  const wasm = await Effect.runPromise(loadModule(chrome.runtime.getURL("' + entry + '.wasm")));',
    '  let main = wasm.runMain();',
    '  for (const [name, tag] of Object.entries(wasm.capabilities ?? {})) {',
    '    if (Object.hasOwn(host.services, name)) main = Effect.provideService(main, tag, host.services[name]);',
    '  }',
    '  await Effect.runPromise(main);',
    '}',
    'start().catch(error => { host.close(); console.error(error); });',
    '',
  ].join('\n')
  write(entry + '.boot.mjs', boot)
  // Classic isolated-world scripts cannot statically import ESM. Inline
  // dependencies so only their wasm bytes need to be web-accessible.
  if (entry === 'content') bundle('import ' + JSON.stringify(path.resolve(dest('content.boot.mjs'))), 'content.js', 'iife')
}

// Stream the private staging directory to avoid cloning a growing byte array
// for every Wasm byte. Never update or follow an existing destination.
const zip = fs.openSync(output + '.zip', 'wx')
try {
  execFileSync('zip', ['-q', '-X', '-D', '-r', '-', '.'], {
    cwd: output, stdio: ['ignore', zip, 'pipe'], env: {...process.env, ZIPOPT: '', ZIP: ''},
  })
} finally {
  fs.closeSync(zip)
}
