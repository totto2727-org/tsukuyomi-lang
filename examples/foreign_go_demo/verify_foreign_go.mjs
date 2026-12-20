// Live Go 1.26.10 E2E verifier for Tsukuyomi `foreign go` (Item 316):
//   1. Runs `tkygo` unit tests under GOEXPERIMENT=cgocheck2 + GODEBUG=cgocheck=1.
//      (Go 1.26.10 removed runtime GODEBUG=cgocheck=2 in favor of build-time GOEXPERIMENT=cgocheck2.)
//   2. Runs `examples/foreign_go_demo` to generate ONE unified Go main + C11 shim + reverse `--emit-go` client.
//   3. Builds EXACTLY ONE `libtky_go_bridge.a` via `go build -buildmode=c-archive -trimpath`.
//   4. Links `tky_go_bridge.c` + `tky_go_unified.c` + `forward_e2e_driver.c` + `libtky_go_bridge.a` and runs it.
//   5. Builds `libmock_tky_server.a` and runs `go test` on the reverse `--emit-go` `tkyclient` package.

import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'

const demoDir = path.dirname(new URL(import.meta.url).pathname)
const repoRoot = path.resolve(demoDir, '../..')
const tkyBin = path.join(repoRoot, '_build/bin/tky')
const goBin = process.env.TKY_GO_BIN ?? '/nix/store/zm3sm3zv21c2jz90bh16jc7rgqfcnivs-go-1.26.10/share/go/bin/go'
const clangBin = '/usr/bin/clang'
const targetOs = process.platform === 'darwin' ? 'darwin' : 'linux'
const bridgeIncDir = path.join(repoRoot, 'bridges/go/include')
const bridgeCFile = path.join(repoRoot, 'bridges/go/csrc/tky_go_bridge.c')
const tkygoDir = path.join(repoRoot, 'bridges/go/tkygo')

function runCmd(cmd, args, label, opts = {}) {
  const res = spawnSync(cmd, args, {
    encoding: 'utf8',
    cwd: opts.cwd ?? repoRoot,
    env: { ...process.env, ...(opts.env ?? {}) },
  })
  if (res.status !== 0) {
    throw new Error(`${label} failed (exit ${res.status}):\nstdout:\n${res.stdout}\nstderr:\n${res.stderr}`)
  }
  return res
}

function platformLinkFlags() {
  if (targetOs === 'darwin') {
    return ['-lpthread', '-framework', 'CoreFoundation', '-framework', 'Security']
  }
  return ['-lpthread', '-ldl', '-lm']
}

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'tky-foreign-go-e2e-'))
try {
  // 1. Go helper package tests under Go 1.26.10 cgocheck2
  console.log('==> [1/5] bridges/go/tkygo go test (GOEXPERIMENT=cgocheck2, GODEBUG=cgocheck=1)')
  const tkygoEnv = { CGO_ENABLED: '1', GOEXPERIMENT: 'cgocheck2', GODEBUG: 'cgocheck=1' }
  const tkygoTest = runCmd(goBin, ['test', '-v', './...'], 'tkygo unit tests', { cwd: tkygoDir, env: tkygoEnv })
  process.stdout.write(tkygoTest.stdout)

  // 2. Emit forward unified bridge + reverse `--emit-go` client via real `tky run examples/foreign_go_demo`
  console.log('==> [2/5] Emit unified Go c-archive sources & reverse --emit-go client via tky')
  const emitRes = runCmd(
    tkyBin,
    ['run', 'examples/foreign_go_demo', '--', tmpDir, bridgeIncDir, targetOs],
    'tky run examples/foreign_go_demo',
    { env: { TKY_STD_DIR: path.join(repoRoot, 'std') } },
  )
  process.stdout.write(emitRes.stdout)
  assert.ok(emitRes.stdout.includes('empty_plan=NoGoLinkRequired'))
  assert.ok(emitRes.stdout.includes('unified_archives=1 imports=2 exports=9'))
  assert.ok(!emitRes.stderr.includes('PERCEUS RC LEAK'), `Perceus RC leak detected:\n${emitRes.stderr}`)

  // 3. Stage Go fixtures and compile ONE unified libtky_go_bridge.a
  console.log('==> [3/5] Build single unified libtky_go_bridge.a with go1.26.10 -buildmode=c-archive -trimpath')
  const fixturesDir = path.join(tmpDir, 'fixtures')
  fs.mkdirSync(path.join(fixturesDir, 'pkg_math'), { recursive: true })
  fs.mkdirSync(path.join(fixturesDir, 'pkg_text'), { recursive: true })
  fs.writeFileSync(path.join(fixturesDir, 'go.mod'), 'module example.com/foreign_go_demo\n\ngo 1.26.0\n')
  fs.copyFileSync(
    path.join(demoDir, 'go_fixtures/pkg_math/math.go'),
    path.join(fixturesDir, 'pkg_math/math.go'),
  )
  fs.copyFileSync(
    path.join(demoDir, 'go_fixtures/pkg_text/text.go'),
    path.join(fixturesDir, 'pkg_text/text.go'),
  )

  const goUnifiedDir = path.join(tmpDir, 'go_unified')
  const outArchiveDir = path.join(tmpDir, 'out')
  fs.mkdirSync(outArchiveDir, { recursive: true })
  const unifiedGoMod = [
    'module example.com/foreign_go_unified',
    '',
    'go 1.26.0',
    '',
    'require (',
    '\texample.com/foreign_go_demo v0.0.0',
    '\ttsukuyomi.dev/bridges/go/tkygo v0.0.0',
    ')',
    '',
    `replace example.com/foreign_go_demo => ${fixturesDir}`,
    `replace tsukuyomi.dev/bridges/go/tkygo => ${tkygoDir}`,
    '',
  ].join('\n')
  fs.writeFileSync(path.join(goUnifiedDir, 'go.mod'), unifiedGoMod)

  const archivePath = path.join(outArchiveDir, 'libtky_go_bridge.a')
  runCmd(
    goBin,
    ['build', '-buildmode=c-archive', '-trimpath', '-o', archivePath, '.'],
    'go build -buildmode=c-archive',
    { cwd: goUnifiedDir, env: { CGO_ENABLED: '1', GOEXPERIMENT: 'cgocheck2' } },
  )
  const builtArchives = fs.readdirSync(outArchiveDir).filter((f) => f.endsWith('.a'))
  assert.deepEqual(builtArchives, ['libtky_go_bridge.a'], `expected exactly 1 archive, got ${builtArchives}`)

  // 4. Compile & link C11 forward E2E driver against the single unified archive
  console.log('==> [4/5] Link & execute forward C11 E2E driver (GODEBUG=cgocheck=1)')
  const forwardBin = path.join(tmpDir, 'forward_e2e.out')
  runCmd(
    clangBin,
    [
      '-std=c11',
      '-O2',
      '-Wall',
      '-Wextra',
      '-Werror',
      `-I${bridgeIncDir}`,
      `-I${path.join(tmpDir, 'c_shim')}`,
      `-I${outArchiveDir}`,
      bridgeCFile,
      path.join(tmpDir, 'c_shim/tky_go_unified.c'),
      path.join(demoDir, 'c_drivers/forward_e2e_driver.c'),
      archivePath,
      ...platformLinkFlags(),
      '-o',
      forwardBin,
    ],
    'clang link forward E2E',
  )
  const fwdRun = runCmd(forwardBin, [], 'forward E2E execution', { env: { GODEBUG: 'cgocheck=1' } })
  process.stdout.write(fwdRun.stdout)
  assert.ok(fwdRun.stdout.includes('FORWARD_E2E_OK'))
  assert.ok(fwdRun.stdout.includes('live=0'))

  // 5. Reverse `--emit-go` client test against mock C-ABI Tsukuyomi server archive
  console.log('==> [5/5] Build mock C-ABI library & run reverse --emit-go client tests (GOEXPERIMENT=cgocheck2)')
  const mockLibDir = path.join(tmpDir, 'mock_lib')
  const goRevDir = path.join(tmpDir, 'go_reverse')
  const goRevIncDir = path.join(tmpDir, 'include')
  fs.mkdirSync(mockLibDir, { recursive: true })
  fs.mkdirSync(goRevIncDir, { recursive: true })
  fs.copyFileSync(path.join(bridgeIncDir, 'tky_go_bridge.h'), path.join(goRevIncDir, 'tky_go_bridge.h'))
  fs.copyFileSync(path.join(demoDir, 'c_drivers/mock_tky_server.h'), path.join(goRevDir, 'mock_tky_server.h'))
  fs.copyFileSync(path.join(demoDir, 'c_drivers/mock_counters.go'), path.join(goRevDir, 'mock_counters.go'))
  fs.copyFileSync(path.join(demoDir, 'c_drivers/reverse_e2e_test.go'), path.join(goRevDir, 'reverse_e2e_test.go'))

  const bridgeObj = path.join(mockLibDir, 'tky_go_bridge.o')
  const mockObj = path.join(mockLibDir, 'mock_tky_server.o')
  const mockArchive = path.join(mockLibDir, 'libmock_tky_server.a')
  runCmd(clangBin, ['-std=c11', '-O2', '-Wall', '-Wextra', '-Werror', `-I${bridgeIncDir}`, '-c', bridgeCFile, '-o', bridgeObj], 'compile tky_go_bridge.o')
  runCmd(
    clangBin,
    ['-std=c11', '-O2', '-Wall', '-Wextra', '-Werror', `-I${bridgeIncDir}`, `-I${path.join(demoDir, 'c_drivers')}`, '-c', path.join(demoDir, 'c_drivers/mock_tky_server.c'), '-o', mockObj],
    'compile mock_tky_server.o',
  )
  runCmd('/usr/bin/ar', ['rcs', mockArchive, mockObj, bridgeObj], 'archive libmock_tky_server.a')

  const revTest = runCmd(goBin, ['test', '-v', './...'], 'reverse --emit-go client tests', {
    cwd: goRevDir,
    env: { CGO_ENABLED: '1', GOEXPERIMENT: 'cgocheck2', GODEBUG: 'cgocheck=1' },
  })
  process.stdout.write(revTest.stdout)
  assert.ok(revTest.stdout.includes('REVERSE_E2E_OK'))
  assert.ok(revTest.stdout.includes('live=0'))

  console.log('==> ALL FOREIGN GO E2E GATES PASSED!')
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true })
}
