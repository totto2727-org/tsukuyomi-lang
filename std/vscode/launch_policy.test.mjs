import assert from 'node:assert/strict'
import test from 'node:test'
import { resolve } from 'node:path'
import { serverLaunch, trustedSetting } from './launch_policy.mjs'

test('only global absolute paths configure the server', () => {
  const local = { inspect: () => ({ workspaceValue: resolve('local') }) }
  assert.equal(trustedSetting(local, 'tkyxPath'), undefined)
  assert.throws(() => serverLaunch({ command: resolve('local') }, local, {}))
  const operator = { TKY_BIN: resolve('operator') }
  assert.equal(serverLaunch({ command: operator.TKY_BIN, args: ['lsp'] }, local, operator).command, operator.TKY_BIN)
  assert.throws(() => serverLaunch({ command: 'tky', args: ['build'] }, local, {}))
  const cfg = { inspect: key => ({ globalValue: resolve(key) }) }
  const spec = { args: ['lsp'], command: resolve('tkyPath'), envHints: { PATH: 'local' } }
  assert.deepEqual(serverLaunch(spec, cfg, { PATH: 'user' }).env, { PATH: 'user', TKY_STD_DIR: resolve('stdDir') })
})
