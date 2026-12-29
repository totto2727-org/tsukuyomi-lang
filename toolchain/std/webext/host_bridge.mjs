// One registry per Wasm instance. Chrome API calls retain their original receiver.
export function createWebExtHost(api = globalThis.chrome, Effect) {
  const handles = new Map()
  let next = 1
  let closed = false
  const json = value => JSON.stringify(value ?? null)
  function subscribe(event, port, filter = null) {
    if (closed) throw new Error('WebExt host closed')
    const id = next++
    const queue = []
    const receive = (value, ...rest) => {
      if (filter && !filter(value, ...rest)) return
      if (queue.length === 256) queue.shift()
      queue.push(json(value))
    }
    const disconnected = () => dispose(id, false)
    handles.set(id, {event, receive, port, disconnected, queue})
    try {
      event.addListener(receive)
      port?.onDisconnect.addListener(disconnected)
      return id
    } catch (error) {
      dispose(id)
      throw error
    }
  }
  function dispose(id, disconnect = true) {
    const entry = handles.get(id)
    if (!entry) return false
    handles.delete(id)
    entry.event.removeListener(entry.receive)
    entry.port?.onDisconnect.removeListener(entry.disconnected)
    if (disconnect) entry.port?.disconnect()
    return true
  }
  const services = {
    WebExtStorage: {
      async getJson(key) {
        const data = await api.storage.local.get(key)
        return json(Object.hasOwn(data, key) ? data[key] : null)
      },
      setJson: (key, value) => api.storage.local.set({[key]: JSON.parse(value)}),
      remove: key => api.storage.local.remove(key),
    },
    WebExtRuntime: {
      sendJson: async value => json(await api.runtime.sendMessage(JSON.parse(value))),
      connect(name) {
        const port = api.runtime.connect({name})
        return subscribe(port.onMessage, port)
      },
      postJson(id, value) {
        const port = handles.get(id)?.port
        if (!port) return false
        port.postMessage(JSON.parse(value))
        return true
      },
      listen(name) {
        switch (name) {
          case 'runtime.onMessage':
            return subscribe(
              api.runtime.onMessage,
              undefined,
              (_value, sender) => Boolean(api.runtime?.id && sender?.id === api.runtime.id),
            )
          case 'alarms.onAlarm': return subscribe(api.alarms.onAlarm)
          case 'contextMenus.onClicked': return subscribe(api.contextMenus.onClicked)
          case 'action.onClicked': return subscribe(api.action.onClicked)
          case 'storage.onChanged': return subscribe(api.storage.onChanged)
          default: throw new Error('Unsupported WebExt event')
        }
      },
      pollJson: id => handles.get(id)?.queue.shift() ?? '',
      dispose: id => dispose(id),
    },
    WebExtTabs: {queryJson: async query => json(await api.tabs.query(JSON.parse(query)))},
    WebExtScripting: {injectFile: async (tabId, file) => {
      await api.scripting.executeScript({target: {tabId}, files: [file]})
    }},
    WebExtAction: {badge: text => api.action.setBadgeText({text})},
    WebExtSidePanel: {openPanel: tabId => api.sidePanel.open({tabId})},
    WebExtAlarms: {schedule: (name, delayInMinutes) => api.alarms.create(name, {delayInMinutes})},
    WebExtContextMenus: {createMenu: (id, title) => new Promise((resolve, reject) => {
      api.contextMenus.create({id, title}, () => {
        const error = api.runtime.lastError
        if (error) reject(new Error(error.message))
        else resolve()
      })
    })},
    WebExtPermissions: {requestJson: spec => api.permissions.request(JSON.parse(spec))},
    WebExtI18n: {message: key => api.i18n.getMessage(key)},
  }
  for (const service of Object.values(services)) {
    for (const [name, operation] of Object.entries(service)) {
      service[name] = (...args) => Effect.promise(async () => {
        if (closed) throw new Error('WebExt host closed')
        return operation(...args)
      })
    }
  }
  return {services, close() {
    closed = true
    for (const id of [...handles.keys()].reverse()) dispose(id)
  }}
}
