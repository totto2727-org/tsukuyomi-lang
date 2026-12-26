// Requires Node 26, a JSPI-enabled workerd, wasm-tools and the web bundler.
import assert from 'node:assert/strict'
import { spawn, execFileSync } from 'node:child_process'
import { once } from 'node:events'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { createInterface } from 'node:readline'
import { fileURLToPath } from 'node:url'

const dir = mkdtempSync(join(tmpdir(), 'tky-workerd-'))
const tky = process.env.TKY_BIN || resolve(import.meta.dirname, '../../toolchain/_build/bin/tky')
const workerd = process.env.WORKERD || 'workerd'
const write = (name, content) => writeFileSync(join(dir, name), content)
const run = (bin, ...args) =>
  execFileSync(bin, args, {
    cwd: dir,
    stdio: 'inherit',
    env: {
      ...process.env,
      TKY_EFFECT_ENTRY: process.env.TKY_EFFECT_ENTRY || fileURLToPath(import.meta.resolve('effect')),
    },
  })

async function checkWorker(config, socket) {
  const child = spawn(workerd, ['serve', config, '-s', socket + '=127.0.0.1:0', '--control-fd=3'], {
    cwd: dir,
    stdio: ['ignore', 'inherit', 'inherit', 'pipe'],
  })
  const exited = once(child, 'exit')
  const lines = createInterface({ input: child.stdio[3] })
  const timer = setTimeout(() => child.kill(), 20000)
  try {
    const [line] = await Promise.race([
      once(lines, 'line'),
      exited.then(([code]) => {
        throw Error('workerd exited during startup: ' + code)
      }),
    ])
    const { port } = JSON.parse(line)
    const url = 'http://127.0.0.1:' + port + '/'
    const response = await fetch(url, { signal: AbortSignal.timeout(10000) })
    const body = await response.text()
    assert.equal(response.status, 200, body)
    assert.equal(body, '42')
    console.log('PASS', config, body)
  } finally {
    clearTimeout(timer)
    lines.close()
    child.kill()
    await exited
  }
}

try {
  // The low-level Worker ABI receives an externref. Exercise a real JSPI suspension.
  write('main.tky', 'pub fn fetch : Unit -> Int\npub fn fetch () = 42\n')
  write(
    'worker.wat',
    `(module
    (import "tky" "suspend" (func $suspend (param externref externref) (result externref)))
    (func (export "tky_handle_request") (param externref) (result i32)
      local.get 0 ref.null extern call $suspend drop i32.const 42))`,
  )
  run(process.env.TKY_WASM_TOOLS || 'wasm-tools', 'parse', 'worker.wat', '-o', 'demo.wasm')
  run(tky, 'platform', 'cf', 'build', '--worker', 'demo', '--wasm', 'demo.wasm', '--file', 'main.tky')
  write(
    'worker.capnp',
    `using Workerd = import "/workerd/workerd.capnp";
const config :Workerd.Config = (
  services = [(name = "demo", worker = (compatibilityDate = "2026-12-01", modules = [
    (name = "index.mjs", esModule = embed ".cloudflare/output/v1/workers/default/bundle/index.mjs"),
    (name = "demo.wasm", wasm = embed ".cloudflare/output/v1/workers/default/bundle/demo.wasm")
  ]))],
  sockets = [(name = "sock-demo", address = "127.0.0.1:0", http = (), service = "demo")]
);`,
  )
  await checkWorker('worker.capnp', 'sock-demo')

  // workerd supplies a compiled Wasm module and does not allow runtime compilation.
  write('tky.mod', 'module "guest"\nversion "0.1.0"\n')
  write('tky.pkg', 'is_main true\nimport {}\n')
  write(
    'main.tky',
    `pub fn delayedAdd : Int -> Int -> Int ! Never with { Clock }
pub fn delayedAdd a b =
  let _ = @clock.sleepMs 5
  a + b

pub fn main : Unit -> Int
pub fn main () = 0
`,
  )
  run(tky, 'build', '--target', 'web', '--emit-js', '.')
  write(
    'entry.mjs',
    `import module from './guest.wasm'
import { Effect, loadModule } from './guest.mjs'
export default { async fetch() {
  const guest = await Effect.runPromise(loadModule(module))
  const result = await Effect.runPromise(guest.effects.delayedAdd(20n, 22n))
  if (guest.liveAllocations() !== 0n) throw Error("live Wasm allocations")
  return new Response(String(result))
} }`,
  )
  write(
    'guest.capnp',
    `using Workerd = import "/workerd/workerd.capnp";
const config :Workerd.Config = (
  services = [(name = "app", worker = (compatibilityDate = "2026-12-01", modules = [
    (name = "entry.mjs", esModule = embed "entry.mjs"),
    (name = "guest.mjs", esModule = embed "_build/wasm/guest.mjs"),
    (name = "guest.wasm", wasm = embed "_build/wasm/guest.wasm")
  ]))],
  sockets = [(name = "http", address = "127.0.0.1:0", http = (), service = "app")]
);`,
  )
  await checkWorker('guest.capnp', 'http')
} finally {
  rmSync(dir, { recursive: true, force: true })
}
