// Reusable ultra-thin Effect v4 JS host bridge for std/vscode.
// Injects VS Code APIs as Effect Layers composed via .pipe(Layer.provideMerge(...))
// and binds every VS Code Disposable to an Effect Scope for deterministic LIFO disposal.

import { trustedSetting, serverLaunch } from './launch_policy.mjs'
import { Effect, Exit, Layer, Scope } from 'effect'

export function createExtensionScope() {
  const scope = Effect.runSync(Scope.make())
  const handles = new Map()
  const disposalOrder = []
  const pendingDisposals = []
  let nextId = 1
  let closed = false

  function acquireDisposable(kind, label, disposable) {
    if (closed) {
      try {
        disposable?.dispose?.()
      } catch {
        // ignore disposal failure on closed scope
      }
      throw new Error(`Scope closed before acquiring ${kind}:${label}`)
    }
    const id = nextId++
    const entry = {
      id,
      kind,
      label,
      disposable,
      disposed: false,
    }
    handles.set(id, entry)
    Effect.runSync(
      Scope.addFinalizer(
        scope,
        Effect.promise(async () => {
          if (entry.disposed) return
          entry.disposed = true
          handles.delete(id)
          disposalOrder.push({ id, kind, label })
          await entry.disposable?.dispose?.()
        }),
      ),
    )
    return id
  }

  function disposeHandle(rawId) {
    const id = Number(rawId)
    const entry = handles.get(id)
    if (!entry || entry.disposed) {
      return false
    }
    entry.disposed = true
    handles.delete(id)
    disposalOrder.push({ id: entry.id, kind: entry.kind, label: entry.label })
    const maybePromise = entry.disposable?.dispose?.()
    if (maybePromise && typeof maybePromise.then === 'function') {
      pendingDisposals.push(maybePromise)
    }
    return true
  }

  function toVscodeDisposable() {
    return {
      dispose() {
        if (!closed) {
          closed = true
          return Effect.runPromise(Scope.close(scope, Exit.void))
        }
        return undefined
      },
    }
  }

  return {
    scope,
    handles,
    disposalOrder,
    pendingDisposals,
    acquireDisposable,
    disposeHandle,
    toVscodeDisposable,
    isClosed: () => closed,
    markClosed: () => {
      closed = true
    },
  }
}

export async function closeExtensionScope(extScope) {
  if (!extScope) {
    return []
  }
  if (!extScope.isClosed()) {
    extScope.markClosed()
    await Effect.runPromise(Scope.close(extScope.scope, Exit.void))
  }
  if (extScope.pendingDisposals.length > 0) {
    const pending = extScope.pendingDisposals.splice(0)
    await Promise.all(pending)
  }
  return extScope.disposalOrder.slice()
}

function makeFallbackChannel(name) {
  return {
    name,
    appendLine() {},
    dispose() {},
  }
}

function errMsg(err) {
  return err?.message ?? String(err)
}

// Defer VS Code's Thenable APIs until the guest invokes the service.
function hostEffect(operation) {
  return (...args) => Effect.promise(() => operation(...args))
}

export function createVscodeWindowLayer(VscodeWindow, vscodeApi, extScope) {
  return Layer.succeed(VscodeWindow, {
    showInformationMessage: (msg) => {
      vscodeApi.window?.showInformationMessage?.(msg)
    },
    showWarningMessage: (msg) => {
      vscodeApi.window?.showWarningMessage?.(msg)
    },
    showErrorMessage: (msg) => {
      vscodeApi.window?.showErrorMessage?.(msg)
    },
    showQuickPick: hostEffect(async (items, placeHolder) => {
      if (typeof vscodeApi.window?.showQuickPick !== 'function') {
        return 'cancelled'
      }
      const picked = await vscodeApi.window.showQuickPick(items, { placeHolder })
      return picked === undefined || picked === null ? 'cancelled' : `ok:${String(picked)}`
    }),
    showInputBox: hostEffect(async (prompt, placeHolder) => {
      if (typeof vscodeApi.window?.showInputBox !== 'function') {
        return 'cancelled'
      }
      const value = await vscodeApi.window.showInputBox({ prompt, placeHolder })
      return value === undefined || value === null ? 'cancelled' : `ok:${String(value)}`
    }),
    createOutputChannel: (name) => {
      try {
        const ch =
          typeof vscodeApi.window?.createOutputChannel === 'function'
            ? vscodeApi.window.createOutputChannel(name)
            : makeFallbackChannel(name)
        const id = extScope.acquireDisposable('outputChannel', name, {
          channel: ch,
          dispose: () => ch?.dispose?.(),
        })
        return `ok:${id}`
      } catch (err) {
        return `err:${errMsg(err)}`
      }
    },
    appendOutputLine: (rawId, line) => {
      const entry = extScope.handles.get(Number(rawId))
      entry?.disposable?.channel?.appendLine?.(line)
    },
    disposeOutputChannel: (rawId) => extScope.disposeHandle(rawId),
    createStatusBarItem: (text, alignment, priority) => {
      try {
        const alignVal = alignment === 'right' ? 2 : 1
        const item =
          typeof vscodeApi.window?.createStatusBarItem === 'function'
            ? vscodeApi.window.createStatusBarItem(alignVal, Number(priority))
            : { text, show() {}, dispose() {} }
        item.text = text
        item.show?.()
        const id = extScope.acquireDisposable('statusBar', text, {
          item,
          dispose: () => item?.dispose?.(),
        })
        return `ok:${id}`
      } catch (err) {
        return `err:${errMsg(err)}`
      }
    },
    updateStatusBarItem: (rawId, text) => {
      const entry = extScope.handles.get(Number(rawId))
      if (!entry?.disposable?.item) {
        return false
      }
      entry.disposable.item.text = text
      return true
    },
    disposeStatusBarItem: (rawId) => extScope.disposeHandle(rawId),
    createWebviewPanel: (viewType, title) => {
      try {
        const panel =
          typeof vscodeApi.window?.createWebviewPanel === 'function'
            ? vscodeApi.window.createWebviewPanel(viewType, title, 1, {})
            : { webview: { postMessage: async () => true }, dispose() {} }
        const id = extScope.acquireDisposable('webviewPanel', viewType, {
          panel,
          dispose: () => panel?.dispose?.(),
        })
        return `ok:${id}`
      } catch (err) {
        return `err:${errMsg(err)}`
      }
    },
    postWebviewMessage: hostEffect(async (rawId, msgJson) => {
      const entry = extScope.handles.get(Number(rawId))
      if (!entry?.disposable?.panel) {
        return 'err:webview panel not found'
      }
      try {
        await entry.disposable.panel.webview?.postMessage?.(JSON.parse(msgJson))
        return 'ok'
      } catch (err) {
        return `err:${errMsg(err)}`
      }
    }),
    disposeWebviewPanel: (rawId) => extScope.disposeHandle(rawId),
    getActiveFilePath: () => vscodeApi.window?.activeTextEditor?.document?.uri?.fsPath ?? '',
  })
}

export function createVscodeWorkspaceLayer(VscodeWorkspace, vscodeApi, extScope, fsApi = null) {
  return Layer.succeed(VscodeWorkspace, {
    getWorkspaceFolders: () => (vscodeApi.workspace?.workspaceFolders ?? []).map((f) => f.uri.fsPath),
    getConfigJson: (section) => {
      const cfg = vscodeApi.workspace?.getConfiguration?.(section)
      if (!cfg) {
        return '{}'
      }
      if (section === 'tsukuyomi') {
        const out = {}
        const tkyPath = trustedSetting(cfg, 'tkyPath')
        const tkyxPath = trustedSetting(cfg, 'tkyxPath')
        const buildTarget = cfg.get('buildTarget')
        const stdDir = trustedSetting(cfg, 'stdDir')
        const autoStartRaw = cfg.get('lsp.autoStart') ?? cfg.get('autoStartLsp')
        const traceRaw = cfg.get('trace.server') ?? cfg.get('traceServer')
        if (typeof tkyPath === 'string') out.tkyPath = tkyPath
        if (typeof tkyxPath === 'string') out.tkyxPath = tkyxPath
        if (typeof buildTarget === 'string') out.buildTarget = buildTarget
        if (typeof stdDir === 'string') out.stdDir = stdDir
        if (typeof autoStartRaw === 'boolean') out.autoStartLsp = autoStartRaw
        else if (typeof autoStartRaw === 'string') out.autoStartLsp = autoStartRaw !== 'false' && autoStartRaw !== '0'
        if (typeof traceRaw === 'string') out.traceServer = traceRaw
        return JSON.stringify(out)
      }
      if (typeof cfg.getAll === 'function') {
        return JSON.stringify(cfg.getAll())
      }
      return '{}'
    },
    getConfigValue: (section, key) => {
      const cfg = vscodeApi.workspace?.getConfiguration?.(section)
      const raw = section === 'tsukuyomi' && ['tkyPath', 'tkyxPath', 'stdDir'].includes(key)
        ? trustedSetting(cfg, key)
        : cfg?.get?.(key)
      return raw === undefined || raw === null ? '' : String(raw)
    },
    findFiles: hostEffect(async (include, exclude) => {
      if (typeof vscodeApi.workspace?.findFiles !== 'function') {
        return []
      }
      const uris = await vscodeApi.workspace.findFiles(include, exclude || undefined)
      return uris.map((u) => u.fsPath ?? String(u))
    }),
    pathExists: (filePath) => {
      if (!fsApi) {
        return false
      }
      try {
        return fsApi.existsSync(filePath)
      } catch {
        return false
      }
    },
    readTextFile: (filePath) => {
      if (!fsApi) {
        return ''
      }
      try {
        return fsApi.readFileSync(filePath, 'utf8')
      } catch {
        return ''
      }
    },
    applyWorkspaceEditJson: hostEffect(async (editJson) => {
      if (typeof vscodeApi.workspace?.applyEdit !== 'function') {
        return 'err:workspace.applyEdit unavailable'
      }
      try {
        const parsed = JSON.parse(editJson)
        const ok = await vscodeApi.workspace.applyEdit(parsed)
        return ok ? 'ok' : 'err:workspace edit rejected'
      } catch (err) {
        return `err:${errMsg(err)}`
      }
    }),
    createFileWatcher: (globPattern) => {
      try {
        const watcher =
          typeof vscodeApi.workspace?.createFileSystemWatcher === 'function'
            ? vscodeApi.workspace.createFileSystemWatcher(globPattern)
            : { dispose() {} }
        const id = extScope.acquireDisposable('fileWatcher', globPattern, watcher)
        return `ok:${id}`
      } catch (err) {
        return `err:${errMsg(err)}`
      }
    },
    disposeFileWatcher: (rawId) => extScope.disposeHandle(rawId),
  })
}

export function createVscodeCommandsLayer(VscodeCommands, vscodeApi, extScope, commandHandlers = new Map()) {
  return Layer.succeed(VscodeCommands, {
    registerCommand: (cmdId) => {
      try {
        const handler = commandHandlers.get(cmdId) ?? (() => undefined)
        const disp =
          typeof vscodeApi.commands?.registerCommand === 'function'
            ? vscodeApi.commands.registerCommand(cmdId, handler)
            : { dispose() {} }
        const id = extScope.acquireDisposable('command', cmdId, disp)
        return `ok:${id}`
      } catch (err) {
        return `err:${errMsg(err)}`
      }
    },
    disposeCommand: (rawId) => extScope.disposeHandle(rawId),
    executeCommand: hostEffect(async (cmdId, argsJson) => {
      if (typeof vscodeApi.commands?.executeCommand !== 'function') {
        return `err:command execution unavailable for ${cmdId}`
      }
      try {
        const parsedArgs = argsJson ? JSON.parse(argsJson) : []
        const argList = Array.isArray(parsedArgs) ? parsedArgs : [parsedArgs]
        const res = await vscodeApi.commands.executeCommand(cmdId, ...argList)
        return res === undefined || res === null ? 'ok' : `ok:${String(res)}`
      } catch (err) {
        return `err:${errMsg(err)}`
      }
    }),
  })
}

export function createVscodeLanguageClientLayer(
  VscodeLanguageClient,
  languageClientModule,
  extScope,
  envSource = process.env,
  onState = null,
  vscodeApi = null,
) {
  const lc = languageClientModule?.LanguageClient
    ? languageClientModule
    : (languageClientModule?.default ?? languageClientModule)
  const { LanguageClient } = lc
  const clients = new Map()

  return Layer.succeed(VscodeLanguageClient, {
    startClient: hostEffect(async (specJson) => {
      try {
        const spec = JSON.parse(specJson)
        const launch = serverLaunch(spec, vscodeApi?.workspace?.getConfiguration?.('tsukuyomi'), envSource)
        // Omit `transport`: vscode-languageclient appends `--stdio` when TransportKind.stdio
        // is set explicitly, whereas undefined uses stdio streams directly without extra flags.
        const serverOptions = {
          command: launch.command,
          args: spec.args ?? [],
          options: {
            cwd: spec.cwd || undefined,
            env: launch.env,
          },
        }
        const clientOptions = {
          documentSelector: (spec.documentSelector ?? ['tsukuyomi']).map((language) => ({
            scheme: 'file',
            language,
          })),
        }
        const client = new LanguageClient(
          spec.clientId ?? 'tsukuyomi',
          spec.name ?? 'Tsukuyomi Language Server',
          serverOptions,
          clientOptions,
        )
        const entry = { client, running: false, stopped: false, spec }
        await client.start()
        entry.running = true
        const id = extScope.acquireDisposable('languageClient', spec.clientId ?? 'tsukuyomi', {
          async dispose() {
            if (!entry.stopped) {
              entry.stopped = true
              entry.running = false
              clients.delete(id)
              await client.stop()
            }
          },
        })
        clients.set(id, entry)
        onState?.(spec, client, id)
        return `ok:${id}`
      } catch (err) {
        return `err:${errMsg(err)}`
      }
    }),
    stopClient: (rawId) => {
      const id = Number(rawId)
      if (id <= 0) {
        const ids = Array.from(clients.keys()).reverse()
        if (ids.length === 0) {
          return false
        }
        for (const cid of ids) {
          clients.delete(cid)
          extScope.disposeHandle(cid)
        }
        return true
      }
      const entry = clients.get(id)
      if (!entry) {
        return false
      }
      clients.delete(id)
      extScope.disposeHandle(id)
      return true
    },
    isClientRunning: (rawId) => {
      const id = Number(rawId)
      if (id <= 0) {
        for (const entry of clients.values()) {
          if (entry.running) return true
        }
        return false
      }
      return Boolean(clients.get(id)?.running)
    },
    sendRequest: hostEffect(async (rawId, method, paramsJson) => {
      const entry = clients.get(Number(rawId))
      if (!entry?.running) {
        return 'err:language client not running'
      }
      try {
        const params = paramsJson ? JSON.parse(paramsJson) : null
        const res =
          typeof entry.client.sendRequest === 'function' ? await entry.client.sendRequest(method, params) : null
        return `ok:${JSON.stringify(res)}`
      } catch (err) {
        return `err:${errMsg(err)}`
      }
    }),
    sendNotification: hostEffect(async (rawId, method, paramsJson) => {
      const entry = clients.get(Number(rawId))
      if (!entry?.running) {
        return 'err:language client not running'
      }
      try {
        const params = paramsJson ? JSON.parse(paramsJson) : null
        if (typeof entry.client.sendNotification === 'function') {
          await entry.client.sendNotification(method, params)
        }
        return 'ok'
      } catch (err) {
        return `err:${errMsg(err)}`
      }
    }),
  })
}

export function createVscodeEnvLayer(VscodeEnv, vscodeApi, envSource = process.env, fsApi = null) {
  return Layer.succeed(VscodeEnv, {
    getEnvVar: (key) => envSource[key] ?? '',
    resolveCliPath: (toolName) => {
      const fromEnv = envSource[`${toolName.toUpperCase()}_BIN`]
      if (fromEnv && (!fsApi || fsApi.existsSync(fromEnv))) {
        return fromEnv
      }
      return toolName
    },
    clipboardReadText: hostEffect(async () => {
      if (typeof vscodeApi.env?.clipboard?.readText !== 'function') {
        return ''
      }
      return String(await vscodeApi.env.clipboard.readText())
    }),
    clipboardWriteText: hostEffect(async (txt) => {
      if (typeof vscodeApi.env?.clipboard?.writeText === 'function') {
        await vscodeApi.env.clipboard.writeText(txt)
      }
    }),
    openExternalUri: hostEffect(async (uri) => {
      if (typeof vscodeApi.env?.openExternal !== 'function') {
        return 'ok'
      }
      try {
        const ok = await vscodeApi.env.openExternal(uri)
        return ok ? 'ok' : 'err:openExternal returned false'
      } catch (err) {
        return `err:${errMsg(err)}`
      }
    }),
  })
}

export function composeVscodeHostLayer(services, deps) {
  const { VscodeWindow, VscodeWorkspace, VscodeCommands, VscodeLanguageClient, VscodeEnv } = services
  const {
    vscodeApi,
    languageClientModule,
    extScope,
    fsApi = null,
    envSource = process.env,
    commandHandlers = new Map(),
    onLspState = null,
  } = deps
  return createVscodeWindowLayer(VscodeWindow, vscodeApi, extScope)
    .pipe(Layer.provideMerge(createVscodeWorkspaceLayer(VscodeWorkspace, vscodeApi, extScope, fsApi)))
    .pipe(Layer.provideMerge(createVscodeCommandsLayer(VscodeCommands, vscodeApi, extScope, commandHandlers)))
    .pipe(
      Layer.provideMerge(
        createVscodeLanguageClientLayer(VscodeLanguageClient, languageClientModule, extScope, envSource, onLspState, vscodeApi),
      ),
    )
    .pipe(Layer.provideMerge(createVscodeEnvLayer(VscodeEnv, vscodeApi, envSource, fsApi)))
}

export function createMockVscodeHostEnv(options = {}) {
  const events = []
  const registeredCommands = new Map()
  const appliedEdits = []
  let clipboardText = options.clipboardText ?? ''

  const vscodeApi = {
    workspace: {
      workspaceFolders: (options.folders ?? []).map((fsPath) => ({ uri: { fsPath } })),
      getConfiguration: () => ({
        get: (key) => options.config?.[key],
        inspect: (key) => ({ globalValue: options.config?.[key], workspaceValue: options.workspaceConfig?.[key] }),
        getAll: () => options.configObject ?? options.config ?? {},
      }),
      findFiles: async () => (options.files ?? []).map((fsPath) => ({ fsPath })),
      applyEdit: async (edit) => {
        appliedEdits.push(edit)
        events.push({ kind: 'applyEdit', edit })
        return true
      },
      createFileSystemWatcher: (glob) => {
        events.push({ kind: 'createWatcher', glob })
        return {
          dispose() {
            events.push({ kind: 'disposeWatcher', glob })
          },
        }
      },
    },
    window: {
      activeTextEditor: options.activeFile ? { document: { uri: { fsPath: options.activeFile } } } : undefined,
      showInformationMessage: (msg) => {
        events.push({ kind: 'info', msg })
      },
      showWarningMessage: (msg) => {
        events.push({ kind: 'warn', msg })
      },
      showErrorMessage: (msg) => {
        events.push({ kind: 'error', msg })
      },
      showQuickPick: async (items) => {
        if (typeof options.onQuickPick === 'function') {
          return options.onQuickPick(items)
        }
        return items[0]
      },
      showInputBox: async (opts) => {
        if (typeof options.onInputBox === 'function') {
          return options.onInputBox(opts)
        }
        return options.inputBoxValue ?? ''
      },
      createOutputChannel: (name) => {
        events.push({ kind: 'createOutput', name })
        return {
          name,
          appendLine(line) {
            events.push({ kind: 'outputLine', name, line })
          },
          dispose() {
            events.push({ kind: 'disposeOutput', name })
          },
        }
      },
      createStatusBarItem: (alignment, priority) => {
        events.push({ kind: 'createStatusBar', alignment, priority })
        const item = {
          text: '',
          show() {},
          dispose() {
            events.push({ kind: 'disposeStatusBar', text: item.text })
          },
        }
        return item
      },
      createWebviewPanel: (viewType, title) => {
        events.push({ kind: 'createWebview', viewType, title })
        return {
          webview: {
            async postMessage(msg) {
              events.push({ kind: 'webviewMessage', viewType, msg })
              return true
            },
          },
          dispose() {
            events.push({ kind: 'disposeWebview', viewType })
          },
        }
      },
    },
    commands: {
      registerCommand: (id, handler) => {
        registeredCommands.set(id, handler)
        events.push({ kind: 'registerCommand', id })
        return {
          dispose() {
            registeredCommands.delete(id)
            events.push({ kind: 'disposeCommand', id })
          },
        }
      },
      executeCommand: async (id, ...args) => {
        const handler = registeredCommands.get(id)
        if (!handler) {
          throw new Error(`Command not found: ${id}`)
        }
        return handler(...args)
      },
    },
    env: {
      clipboard: {
        readText: async () => clipboardText,
        writeText: async (txt) => {
          clipboardText = String(txt)
        },
      },
      openExternal: async (uri) => {
        events.push({ kind: 'openExternal', uri })
        return true
      },
    },
  }

  class MockLanguageClient {
    constructor(id, name, serverOptions, clientOptions) {
      this.id = id
      this.name = name
      this.serverOptions = serverOptions
      this.clientOptions = clientOptions
      events.push({ kind: 'lspCtor', id, serverOptions, clientOptions })
    }
    async start() {
      events.push({ kind: 'lspStart', id: this.id })
    }
    async stop() {
      events.push({ kind: 'lspStop', id: this.id })
    }
    async sendRequest(method, params) {
      events.push({ kind: 'lspRequest', id: this.id, method, params })
      return { ok: true, method }
    }
    async sendNotification(method, params) {
      events.push({ kind: 'lspNotification', id: this.id, method, params })
    }
  }

  return {
    vscodeApi,
    languageClientModule: { LanguageClient: MockLanguageClient, TransportKind: { stdio: 0 } },
    events,
    registeredCommands,
    appliedEdits,
    extContext: { subscriptions: [] },
  }
}
