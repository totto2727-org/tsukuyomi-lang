import test from 'node:test'
import assert from 'node:assert/strict'
import {createWebExtHost} from './host_bridge.mjs'

function event() {
  const listeners = new Set()
  return {
    addListener: fn => listeners.add(fn),
    removeListener: fn => listeners.delete(fn),
    emit: (value, sender) => listeners.forEach(fn => fn(value, sender)),
    listeners,
  }
}
const immediate = {promise: thunk => thunk()}

test('Port and listener close in reverse acquisition order', async () => {
  const onMessage = event()
  const disconnected = []
  const runtime = {id: 'ext-self', onMessage, connect: ({name}) => ({
    onMessage: event(), onDisconnect: event(),
    disconnect: () => disconnected.push(name),
  })}
  const host = createWebExtHost({runtime}, immediate)
  const service = host.services.WebExtRuntime
  const listener = await service.listen('runtime.onMessage')
  onMessage.emit({ok: false}, {id: 'ext-other'})
  onMessage.emit({ok: false}, undefined)
  assert.equal(await service.pollJson(listener), '')
  onMessage.emit({ok: true}, {id: 'ext-self'})
  assert.equal(await service.pollJson(listener), '{"ok":true}')
  assert.equal(await service.pollJson(listener), '')
  await service.connect('first')
  await service.connect('second')
  host.close()
  host.close()
  assert.deepEqual(disconnected, ['second', 'first'])
  assert.equal(onMessage.listeners.size, 0)
  await assert.rejects(service.connect('late'), /closed/)
})

test('remote disconnect removes subscriptions without disconnecting twice', async () => {
  const port = {onMessage: event(), onDisconnect: event(), disconnect: assert.fail}
  const host = createWebExtHost({runtime: {connect: () => port}}, immediate)
  const service = host.services.WebExtRuntime
  const id = await service.connect('test')
  port.onDisconnect.emit()
  assert.equal(await service.dispose(id), false)
  assert.equal(port.onMessage.listeners.size, 0)
  assert.equal(port.onDisconnect.listeners.size, 0)
  host.close()
})
