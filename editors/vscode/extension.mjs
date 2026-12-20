// Thin VS Code extension host delegating all logic to the .tky Wasm Effect core.
// Zero business logic duplication; capabilities are injected via Effect Layers
// composed with .pipe(Layer.provideMerge(...)).

import { spawn } from "node:child_process";
import * as fs from "node:fs";
import { Effect, Layer } from "effect";
import {
  loadModule,
  VsCodeHost,
  ProcessRunner,
  LspClientHost,
} from "./_build/wasm/tsukuyomi_vscode.mjs";

const BUILD_TARGET_OPTIONS = [
  "native",
  "wasm-core",
  "wasm-jspi",
  "wasm-cm",
  "wasm",
  "web",
  "macos",
  "linux",
  "ios",
  "android",
  "tui",
  "headless",
];

let activeState = null;

function ensureOutputChannel(vscodeApi, state) {
  if (!state.outputChannel) {
    state.outputChannel = vscodeApi.window.createOutputChannel("Tsukuyomi");
  }
  return state.outputChannel;
}

export function createVsCodeHostLayer(vscodeApi, state, envSource = process.env) {
  return Layer.succeed(VsCodeHost, {
    getWorkspaceFolders: () =>
      (vscodeApi.workspace.workspaceFolders ?? []).map((f) => f.uri.fsPath),
    getActiveFilePath: () =>
      vscodeApi.window.activeTextEditor?.document?.uri?.fsPath ?? "",
    getConfigString: (key) => {
      const cfg = vscodeApi.workspace.getConfiguration("tsukuyomi");
      const raw = cfg.get(key);
      return raw === undefined || raw === null ? "" : String(raw);
    },
    getEnvVar: (key) => envSource[key] ?? "",
    pathExists: (filePath) => {
      try {
        return fs.existsSync(filePath);
      } catch {
        return false;
      }
    },
    readTextFile: (filePath) => {
      try {
        return fs.readFileSync(filePath, "utf8");
      } catch {
        return "";
      }
    },
    showInfoMessage: (msg) => {
      vscodeApi.window.showInformationMessage(msg);
    },
    showErrorMessage: (msg) => {
      vscodeApi.window.showErrorMessage(msg);
    },
    appendOutput: (msg) => {
      ensureOutputChannel(vscodeApi, state).appendLine(msg);
    },
  });
}

export function createProcessRunnerLayer(envSource = process.env) {
  return Layer.succeed(ProcessRunner, {
    execCommand: (program, args, cwd, envJson) =>
      new Promise((resolve) => {
        let envHints = {};
        try {
          envHints = envJson ? JSON.parse(envJson) : {};
        } catch {
          envHints = {};
        }
        const child = spawn(String(program), Array.isArray(args) ? args.map(String) : [], {
          cwd: cwd || undefined,
          env: { ...envSource, ...envHints },
          stdio: ["ignore", "pipe", "pipe"],
        });
        let stdout = "";
        let stderr = "";
        child.stdout.on("data", (chunk) => {
          stdout += chunk.toString("utf8");
        });
        child.stderr.on("data", (chunk) => {
          stderr += chunk.toString("utf8");
        });
        child.on("error", (err) => {
          resolve(
            JSON.stringify({
              exitCode: 1,
              stdout,
              stderr: err?.message ?? String(err),
            })
          );
        });
        child.on("close", (code) => {
          resolve(
            JSON.stringify({
              exitCode: code ?? 1,
              stdout,
              stderr,
            })
          );
        });
      }),
  });
}

export function createLspClientHostLayer(languageClientModule, state, envSource = process.env) {
  const { LanguageClient, TransportKind } = languageClientModule;
  return Layer.succeed(LspClientHost, {
    startClient: async (specJson) => {
      try {
        const spec = JSON.parse(specJson);
        const serverOptions = {
          command: spec.command,
          args: spec.args,
          transport: TransportKind?.stdio ?? 0,
          options: {
            cwd: spec.cwd || undefined,
            env: { ...envSource, ...(spec.envHints ?? {}) },
          },
        };
        const clientOptions = {
          documentSelector: (spec.documentSelector ?? ["tsukuyomi"]).map((language) => ({
            scheme: "file",
            language,
          })),
        };
        const client = new LanguageClient(
          "tsukuyomi",
          "Tsukuyomi Language Server",
          serverOptions,
          clientOptions
        );
        state.client = client;
        state.lastLaunchSpec = spec;
        await client.start();
        state.clientRunning = true;
        return "ok";
      } catch (err) {
        state.clientRunning = false;
        return `err:${err?.message ?? String(err)}`;
      }
    },
    stopClient: async () => {
      const current = state.client;
      state.client = null;
      state.clientRunning = false;
      if (!current) {
        return false;
      }
      try {
        await current.stop();
        return true;
      } catch {
        return false;
      }
    },
    isClientRunning: () => Boolean(state.clientRunning),
  });
}

export function composeHostLayer(vscodeApi, languageClientModule, state, envSource = process.env) {
  return createVsCodeHostLayer(vscodeApi, state, envSource)
    .pipe(Layer.provideMerge(createProcessRunnerLayer(envSource)))
    .pipe(Layer.provideMerge(createLspClientHostLayer(languageClientModule, state, envSource)));
}

function runCoreEffect(eff, layer) {
  return Effect.runPromise(eff.pipe(Effect.provide(layer)));
}

export async function activateWithHost(context, deps) {
  const { vscodeApi, languageClientModule, envSource = process.env, wasmModule = null } = deps;
  const mod = wasmModule ?? (await loadModule());
  const state = {
    mod,
    client: null,
    clientRunning: false,
    lastLaunchSpec: null,
    outputChannel: null,
    layer: null,
  };
  state.layer = composeHostLayer(vscodeApi, languageClientModule, state, envSource);
  activeState = state;

  const register = (id, handler) => {
    const disposable = vscodeApi.commands.registerCommand(id, handler);
    context.subscriptions.push(disposable);
  };

  register("tsukuyomi.check", (startPath = "") =>
    runCoreEffect(mod.effects.runCheck(startPath), state.layer)
  );
  register("tsukuyomi.build", async (targetArg = "", startPath = "") => {
    let chosen = targetArg;
    if (!chosen) {
      const picked = await vscodeApi.window.showQuickPick(BUILD_TARGET_OPTIONS, {
        placeHolder: "Select Tsukuyomi build target",
      });
      if (picked === undefined) {
        return JSON.stringify({ cancelled: true });
      }
      chosen = picked;
    }
    return runCoreEffect(mod.effects.runBuild(startPath, chosen), state.layer);
  });
  register("tsukuyomi.test", (targetArg = "native", startPath = "") =>
    runCoreEffect(mod.effects.runTest(startPath, targetArg), state.layer)
  );
  register("tsukuyomi.prove", (startPath = "") =>
    runCoreEffect(mod.effects.runProve(startPath), state.layer)
  );
  register("tsukuyomi.runTkyx", (scriptPath = "") =>
    runCoreEffect(mod.effects.runTkyx(scriptPath), state.layer)
  );
  register("tsukuyomi.restartLsp", (startPath = "") =>
    runCoreEffect(mod.effects.restartLsp(startPath), state.layer)
  );

  const activationJson = await runCoreEffect(mod.effects.activateExtension(), state.layer);
  return {
    state,
    activation: JSON.parse(activationJson),
  };
}

export async function activate(context) {
  const vscodeApi = await import("vscode");
  const languageClientModule = await import("vscode-languageclient/node");
  return activateWithHost(context, { vscodeApi, languageClientModule });
}

export async function deactivate() {
  if (!activeState) {
    return { status: "stopped", message: "Extension was not active", workspaceRoot: "", lspRunning: false };
  }
  const current = activeState;
  activeState = null;
  const raw = await runCoreEffect(current.mod.effects.deactivateExtension(), current.layer);
  return JSON.parse(raw);
}
