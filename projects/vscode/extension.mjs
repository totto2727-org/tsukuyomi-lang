// Thin VS Code extension host delegating all logic to the .tky Wasm Effect core
// and reusing std/vscode/host_bridge.mjs for Effect v4 Layer DI & Scope<->Disposable LIFO disposal.

import { spawn } from 'node:child_process'
import * as fs from 'node:fs'

import { Effect, Layer } from 'effect'

import { closeExtensionScope, composeVscodeHostLayer, createExtensionScope } from '../../toolchain/std/vscode/host_bridge.mjs'
import {
  loadModule,
  ProcessRunner,
  VscodeCommands,
  VscodeEnv,
  VscodeLanguageClient,
  VscodeWindow,
  VscodeWorkspace,
} from './_build/wasm/tsukuyomi_vscode.mjs'

const BUILD_TARGET_OPTIONS = [
  'native',
  'wasm-jspi',
  'wasm-cm',
  'web',
  'webext',
  'vscode',
  'macos',
  'linux',
  'ios',
  'android',
  'tui',
  'headless',
]

let activeState = null

export function createProcessRunnerLayer(envSource = process.env) {
  return Layer.succeed(ProcessRunner, {
    execCommand: (program, args, cwd, envJson) =>
      Effect.promise(() => new Promise((resolve) => {
        let envHints = {}
        try {
          envHints = envJson ? JSON.parse(envJson) : {}
        } catch {
          envHints = {}
        }
        const child = spawn(String(program), Array.isArray(args) ? args.map(String) : [], {
          cwd: cwd || undefined,
          env: { ...envSource, ...envHints },
          stdio: ['ignore', 'pipe', 'pipe'],
        })
        let stdout = ''
        let stderr = ''
        child.stdout.on('data', (chunk) => {
          stdout += chunk.toString('utf8')
        })
        child.stderr.on('data', (chunk) => {
          stderr += chunk.toString('utf8')
        })
        child.on('error', (err) => {
          resolve(
            JSON.stringify({
              exitCode: 1,
              stdout,
              stderr: err?.message ?? String(err),
            }),
          )
        })
        child.on('close', (code) => {
          resolve(
            JSON.stringify({
              exitCode: code ?? 1,
              stdout,
              stderr,
            }),
          )
        })
      })),
  })
}

function runCoreEffect(eff, layer) {
  return Effect.runPromise(eff.pipe(Effect.provide(layer)))
}

export async function activateWithHost(context, deps) {
  const { vscodeApi, languageClientModule, envSource = process.env, wasmModule = null } = deps
  const mod = wasmModule ?? (await Effect.runPromise(loadModule()))
  const extScope = createExtensionScope()
  const state = {
    mod,
    extScope,
    client: null,
    lastLaunchSpec: null,
    layer: null,
  }

  const commandHandlers = new Map([
    ['tsukuyomi.check', (startPath = '') => runCoreEffect(mod.effects.runCheck(startPath), state.layer)],
    [
      'tsukuyomi.build',
      async (targetArg = '', startPath = '') => {
        let chosen = targetArg
        if (!chosen) {
          const picked = await vscodeApi.window.showQuickPick(BUILD_TARGET_OPTIONS, {
            placeHolder: 'Select Tsukuyomi build target',
          })
          if (picked === undefined) {
            return JSON.stringify({ cancelled: true })
          }
          chosen = picked
        }
        return runCoreEffect(mod.effects.runBuild(startPath, chosen), state.layer)
      },
    ],
    [
      'tsukuyomi.test',
      (targetArg = 'native', startPath = '') => runCoreEffect(mod.effects.runTest(startPath, targetArg), state.layer),
    ],
    ['tsukuyomi.prove', (startPath = '') => runCoreEffect(mod.effects.runProve(startPath), state.layer)],
    ['tsukuyomi.runTkyx', (scriptPath = '') => runCoreEffect(mod.effects.runTkyx(scriptPath), state.layer)],
    ['tsukuyomi.restartLsp', (startPath = '') => runCoreEffect(mod.effects.restartLsp(startPath), state.layer)],
  ])

  const services = {
    VscodeWindow,
    VscodeWorkspace,
    VscodeCommands,
    VscodeLanguageClient,
    VscodeEnv,
  }
  state.layer = composeVscodeHostLayer(services, {
    vscodeApi,
    languageClientModule,
    extScope,
    fsApi: fs,
    envSource,
    commandHandlers,
    onLspState: (spec, client) => {
      state.lastLaunchSpec = spec
      state.client = client
    },
  }).pipe(Layer.provideMerge(createProcessRunnerLayer(envSource)))

  activeState = state
  context.subscriptions.push(extScope.toVscodeDisposable())

  const activationJson = await runCoreEffect(mod.effects.activateExtension(), state.layer)
  return {
    state,
    activation: JSON.parse(activationJson),
  }
}

export async function activate(context) {
  const rawVscode = await import('vscode')
  const vscodeApi = rawVscode?.window ? rawVscode : (rawVscode?.default ?? rawVscode)
  const rawLc = await import('vscode-languageclient/node')
  const languageClientModule = rawLc?.LanguageClient ? rawLc : (rawLc?.default ?? rawLc)
  return activateWithHost(context, { vscodeApi, languageClientModule })
}

export async function deactivate() {
  if (!activeState) {
    return {
      status: 'stopped',
      message: 'Extension was not active',
      workspaceRoot: '',
      lspRunning: false,
      disposalOrder: [],
    }
  }
  const current = activeState
  activeState = null
  const raw = await runCoreEffect(current.mod.effects.deactivateExtension(), current.layer)
  const disposalOrder = await closeExtensionScope(current.extScope)
  return {
    ...JSON.parse(raw),
    disposalOrder,
  }
}
