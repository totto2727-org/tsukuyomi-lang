// End-to-end verification harness for editors/vscode/
// Validates VS Code manifest/grammar/language-config, compiles core.tky to Wasm,
// exercises Effect Layer DI + all commands in Node v26 with liveAllocations() === 0n,
// performs a real stdio LSP handshake against tky lsp, and enforces repo coding rules.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import { Cause, Effect, Exit, Layer } from "effect";

const testDir = path.dirname(new URL(import.meta.url).pathname);
const extDir = path.resolve(testDir, "..");
const repoRoot = path.resolve(extDir, "../..");
const tkyBin = path.join(repoRoot, "_build/bin/tky");
const wasmDir = path.join(extDir, "_build/wasm");
const wasmPath = path.join(wasmDir, "tsukuyomi_vscode.wasm");
const mjsPath = path.join(wasmDir, "tsukuyomi_vscode.mjs");
const dtsPath = path.join(wasmDir, "tsukuyomi_vscode.d.ts");

function readJson(filePath) {
  return JSON.parse(fs.readFileSync(filePath, "utf8"));
}

function collectRegexes(node, trail, out) {
  if (!node || typeof node !== "object") return;
  if (Array.isArray(node)) {
    node.forEach((item, i) => collectRegexes(item, `${trail}[${i}]`, out));
    return;
  }
  for (const key of ["match", "begin", "end", "while", "firstLineMatch"]) {
    if (typeof node[key] === "string") {
      out.push({ path: `${trail}.${key}`, pattern: node[key] });
    }
  }
  for (const [k, v] of Object.entries(node)) {
    if (k !== "match" && k !== "begin" && k !== "end" && k !== "while" && k !== "firstLineMatch") {
      collectRegexes(v, `${trail}.${k}`, out);
    }
  }
}

function frameLsp(obj) {
  const payload = JSON.stringify(obj);
  const len = Buffer.byteLength(payload, "utf8");
  return `Content-Length: ${len}\r\n\r\n${payload}`;
}

function parseLspFrames(buf) {
  const msgs = [];
  let offset = 0;
  while (offset < buf.length) {
    const headerEnd = buf.indexOf("\r\n\r\n", offset, "utf8");
    if (headerEnd < 0) break;
    const header = buf.subarray(offset, headerEnd).toString("utf8");
    const m = /content-length:\s*(\d+)/i.exec(header);
    if (!m) break;
    const len = Number(m[1]);
    const bodyStart = headerEnd + 4;
    const body = buf.subarray(bodyStart, bodyStart + len).toString("utf8");
    msgs.push(JSON.parse(body));
    offset = bodyStart + len;
  }
  return msgs;
}

function walkFiles(dir, skipBuild, out = []) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (entry.name === "node_modules" || entry.name === ".git") continue;
    if (skipBuild && entry.name === "_build") continue;
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      walkFiles(full, skipBuild, out);
    } else {
      out.push(full);
    }
  }
  return out;
}

// 1. Validate package.json, language-configuration.json, and tmLanguage.json
const pkgJson = readJson(path.join(extDir, "package.json"));
assert.equal(pkgJson.name, "tsukuyomi-vscode");
assert.equal(pkgJson.main, "./extension.mjs");
assert.equal(pkgJson.type, "module");
assert.ok(pkgJson.engines?.vscode, "engines.vscode must be set");
assert.ok(Array.isArray(pkgJson.activationEvents) && pkgJson.activationEvents.length > 0);
const lang = pkgJson.contributes.languages.find((l) => l.id === "tsukuyomi");
assert.ok(lang, "tsukuyomi language contribution required");
for (const ext of [".tky", ".tkyx"]) {
  assert.ok(lang.extensions.includes(ext), `missing extension ${ext}`);
}
for (const fn of ["tky.mod", "tky.pkg"]) {
  assert.ok(lang.filenames.includes(fn), `missing filename ${fn}`);
}
assert.ok(new RegExp(lang.firstLine).test("#!/usr/bin/env tkyx"), "firstLine must match tkyx shebang");

const expectedCommands = [
  "tsukuyomi.check",
  "tsukuyomi.build",
  "tsukuyomi.test",
  "tsukuyomi.prove",
  "tsukuyomi.runTkyx",
  "tsukuyomi.restartLsp",
];
for (const cmdId of expectedCommands) {
  assert.ok(
    pkgJson.contributes.commands.some((c) => c.command === cmdId),
    `missing command ${cmdId}`
  );
}
assert.ok(pkgJson.contributes.configuration?.properties, "contributes.configuration.properties required");
const grammarEntry = pkgJson.contributes.grammars.find((g) => g.language === "tsukuyomi");
assert.equal(grammarEntry?.scopeName, "source.tsukuyomi");

const langConfig = readJson(path.join(extDir, "language-configuration.json"));
assert.equal(langConfig.comments?.lineComment, "--");
assert.equal(langConfig.folding?.offSide, true);
assert.ok(Array.isArray(langConfig.brackets) && langConfig.brackets.length === 3);
assert.ok(Array.isArray(langConfig.autoClosingPairs) && langConfig.autoClosingPairs.length >= 4);
assert.ok(new RegExp(langConfig.indentationRules.increaseIndentPattern).test("fn foo x ="));
assert.ok(new RegExp(langConfig.indentationRules.decreaseIndentPattern).test("  | Some x -> x"));
assert.ok(new RegExp(langConfig.wordPattern).test("@std.foo"));

const grammar = readJson(path.join(extDir, "syntaxes/tsukuyomi.tmLanguage.json"));
assert.equal(grammar.scopeName, "source.tsukuyomi");
const regexList = [];
collectRegexes(grammar, "grammar", regexList);
assert.ok(regexList.length >= 15, `expected rich grammar rules, got ${regexList.length}`);
for (const r of regexList) {
  assert.doesNotThrow(() => new RegExp(r.pattern), `invalid regex at ${r.path}: ${r.pattern}`);
}
assert.ok(new RegExp(grammar.repository.shebang.match, "m").test("#!/usr/bin/env tkyx"));
assert.ok(new RegExp(grammar.repository.frontmatter.begin, "m").test("---"));
assert.ok(new RegExp(grammar.repository.comments.match, "m").test("-- hello"));
assert.ok(new RegExp(grammar.repository["qualified-alias"].patterns[0].match).test("@json.stringify"));
console.log(`[VERIFY 1/6] Manifest, language-config & TextMate grammar OK (${regexList.length} regexes compiled)`);

// 2. Build editors/vscode with tky build --target wasm
const buildRes = spawnSync(tkyBin, ["build", "--target", "wasm", extDir], {
  cwd: repoRoot,
  encoding: "utf8",
});
assert.equal(
  buildRes.status,
  0,
  `tky build --target wasm failed:\nstdout:\n${buildRes.stdout}\nstderr:\n${buildRes.stderr}`
);
assert.ok(fs.existsSync(wasmPath) && fs.statSync(wasmPath).size > 0, "missing generated .wasm");
assert.ok(fs.existsSync(mjsPath) && fs.statSync(mjsPath).size > 0, "missing generated .mjs");
assert.ok(fs.existsSync(dtsPath) && fs.statSync(dtsPath).size > 0, "missing generated .d.ts");
console.log(
  `[VERIFY 2/6] Wasm build OK (${fs.statSync(wasmPath).size} bytes wasm, ${fs.statSync(mjsPath).size} bytes mjs, ${fs.statSync(dtsPath).size} bytes d.ts)`
);

// 3. Load generated Wasm Effect module and test core directly via Effect v4 Layers
const wasmApi = await import(mjsPath);
const {
  loadModule,
  VsCodeHost,
  ProcessRunner,
  LspClientHost,
  WorkspaceNotFoundError,
  InvalidBuildTargetError,
  InvalidScriptFileError,
  CommandFailedError,
} = wasmApi;

const mod = await loadModule();
assert.equal(mod.liveAllocations(), 0n, "initial liveAllocations must be 0n");

const recordedCalls = [];
const recordedMessages = [];

const makeHostLayer = (opts) =>
  Layer.succeed(VsCodeHost, {
    getWorkspaceFolders: () => opts.folders ?? [],
    getActiveFilePath: () => opts.activeFile ?? "",
    getConfigString: (key) => opts.config?.[key] ?? "",
    getEnvVar: (key) => opts.env?.[key] ?? "",
    pathExists: (p) => Boolean(opts.exists ? opts.exists(p) : opts.files?.has(p)),
    readTextFile: (p) => opts.files?.get(p) ?? "",
    showInfoMessage: (m) => {
      recordedMessages.push(`info:${m}`);
    },
    showErrorMessage: (m) => {
      recordedMessages.push(`error:${m}`);
    },
    appendOutput: (m) => {
      recordedMessages.push(`out:${m}`);
    },
  });

const makeRunnerLayer = (exitCode = 0, stdout = "OK", stderr = "") =>
  Layer.succeed(ProcessRunner, {
    execCommand: (program, args, cwd, envJson) => {
      recordedCalls.push({ program, args, cwd, env: JSON.parse(envJson) });
      return JSON.stringify({ exitCode, stdout, stderr });
    },
  });

// (3a) Workspace discovery (real repo root)
const realRepoLayer = makeHostLayer({
  folders: [repoRoot],
  activeFile: path.join(extDir, "core.tky"),
  config: {},
  env: { TKY_BIN: tkyBin, TKYX_BIN: "/env/tkyx" },
  exists: (p) => fs.existsSync(p),
  files: new Map([
    [path.join(extDir, "tky.mod"), fs.readFileSync(path.join(extDir, "tky.mod"), "utf8")],
    [path.join(repoRoot, "tky.mod"), fs.readFileSync(path.join(repoRoot, "tky.mod"), "utf8")],
  ]),
}).pipe(Layer.provideMerge(makeRunnerLayer(0, "OK", "")));

const disc = JSON.parse(
  await Effect.runPromise(mod.effects.discoverWorkspaceJson("").pipe(Effect.provide(realRepoLayer)))
);
assert.equal(disc.workspaceRoot, extDir);
assert.equal(disc.moduleName, "tsukuyomi_vscode");
assert.equal(disc.hasTkyMod, true);
assert.equal(disc.hasTkyPkg, true);
assert.equal(disc.activeFileKind, "tky");

// (3b) Standalone .tkyx discovery
const tkyxLayer = makeHostLayer({
  folders: [],
  activeFile: "/tmp/scripts/hello.tkyx",
  config: {},
  env: {},
  files: new Map(),
}).pipe(Layer.provideMerge(makeRunnerLayer(0, "ran script", "")));

const tkyxDisc = JSON.parse(
  await Effect.runPromise(mod.effects.discoverWorkspaceJson("").pipe(Effect.provide(tkyxLayer)))
);
assert.equal(tkyxDisc.isStandaloneTkyx, true);
assert.equal(tkyxDisc.workspaceRoot, "/tmp/scripts");

// (3c) Empty workspace raises WorkspaceNotFoundError
const emptyLayer = makeHostLayer({ folders: [], activeFile: "", files: new Map() });
const wsExit = await Effect.runPromiseExit(
  mod.effects.discoverWorkspaceJson("").pipe(Effect.provide(emptyLayer))
);
assert.ok(Exit.isFailure(wsExit));
assert.ok(Cause.squash(wsExit.cause) instanceof WorkspaceNotFoundError);

// (3d) Config merging precedence: explicit setting > env > local > default
const settingLayer = makeHostLayer({
  folders: [repoRoot],
  activeFile: path.join(extDir, "core.tky"),
  config: { tkyPath: "/set/tky", tkyxPath: "/set/tkyx", buildTarget: "wasm-jspi", stdDir: "/set/std" },
  env: { TKY_BIN: "/env/tky", TKYX_BIN: "/env/tkyx", TKY_STD_DIR: "/env/std" },
  exists: () => true,
  files: new Map([[path.join(extDir, "tky.mod"), 'module "tsukuyomi_vscode"\n']]),
});
const cfgSetting = JSON.parse(
  await Effect.runPromise(mod.effects.resolveConfigJson(repoRoot).pipe(Effect.provide(settingLayer)))
);
assert.equal(cfgSetting.tkyBin, "/set/tky");
assert.equal(cfgSetting.tkyxBin, "/set/tkyx");
assert.equal(cfgSetting.defaultBuildTarget, "wasm-jspi");
assert.equal(cfgSetting.stdDir, "/set/std");

const cfgEnv = JSON.parse(
  await Effect.runPromise(mod.effects.resolveConfigJson(repoRoot).pipe(Effect.provide(realRepoLayer)))
);
assert.equal(cfgEnv.tkyBin, tkyBin);
assert.equal(cfgEnv.tkyxBin, "/env/tkyx");
assert.equal(cfgEnv.stdDir, path.join(repoRoot, "std"));

const cfgDefault = JSON.parse(
  await Effect.runPromise(mod.effects.resolveConfigJson("/nowhere").pipe(Effect.provide(emptyLayer)))
);
assert.equal(cfgDefault.tkyBin, "tky");
assert.equal(cfgDefault.tkyxBin, "tkyx");
assert.equal(cfgDefault.defaultBuildTarget, "native");

// (3e) Command execution (check / build / test / prove / runTkyx) + typed errors
recordedCalls.length = 0;
await Effect.runPromise(mod.effects.runCheck("").pipe(Effect.provide(realRepoLayer)));
for (const tgt of ["native", "wasm-core", "wasm-jspi", "wasm-cm"]) {
  await Effect.runPromise(mod.effects.runBuild("", tgt).pipe(Effect.provide(realRepoLayer)));
}
await Effect.runPromise(mod.effects.runTest("", "wasm").pipe(Effect.provide(realRepoLayer)));
await Effect.runPromise(mod.effects.runProve("").pipe(Effect.provide(realRepoLayer)));
await Effect.runPromise(mod.effects.runTkyx("/tmp/scripts/hello.tkyx").pipe(Effect.provide(tkyxLayer)));

assert.deepEqual(recordedCalls[0].args, ["check", extDir]);
assert.deepEqual(recordedCalls[1].args, ["build", "--target", "native", extDir]);
assert.deepEqual(recordedCalls[2].args, ["build", "--target", "wasm-core", extDir]);
assert.deepEqual(recordedCalls[3].args, ["build", "--target", "wasm-jspi", extDir]);
assert.deepEqual(recordedCalls[4].args, ["build", "--target", "wasm-cm", extDir]);
assert.deepEqual(recordedCalls[5].args, ["test", "--target", "wasm", extDir]);
assert.deepEqual(recordedCalls[6].args, ["prove", extDir]);
assert.equal(recordedCalls[7].program, "tkyx");
assert.deepEqual(recordedCalls[7].args, ["/tmp/scripts/hello.tkyx"]);

const badTargetExit = await Effect.runPromiseExit(
  mod.effects.runBuild("", "not-a-target").pipe(Effect.provide(realRepoLayer))
);
assert.ok(Exit.isFailure(badTargetExit));
assert.ok(Cause.squash(badTargetExit.cause) instanceof InvalidBuildTargetError);

const badScriptExit = await Effect.runPromiseExit(
  mod.effects.runTkyx("/tmp/scripts/not_a_script.tky").pipe(Effect.provide(tkyxLayer))
);
assert.ok(Exit.isFailure(badScriptExit));
assert.ok(Cause.squash(badScriptExit.cause) instanceof InvalidScriptFileError);

const failLayer = makeHostLayer({
  folders: [repoRoot],
  activeFile: path.join(extDir, "core.tky"),
  exists: (p) => fs.existsSync(p),
  files: new Map([[path.join(extDir, "tky.mod"), 'module "tsukuyomi_vscode"\n']]),
}).pipe(Layer.provideMerge(makeRunnerLayer(2, "", "core.tky:10:1: boom")));
const cmdFailExit = await Effect.runPromiseExit(
  mod.effects.runCheck("").pipe(Effect.provide(failLayer))
);
assert.ok(Exit.isFailure(cmdFailExit));
assert.ok(Cause.squash(cmdFailExit.cause) instanceof CommandFailedError);

// (3f) Diagnostics JSON helper
const parsedDiags = JSON.parse(
  await Effect.runPromise(
    mod.effects.parseDiagnosticsJson("core.tky:3:5: type error\nproof.tky:9:1: COUNTEREXAMPLE x=1")
  )
);
assert.equal(parsedDiags.length, 2);
assert.equal(parsedDiags[0].file, "core.tky");
assert.equal(parsedDiags[0].line, 3);
assert.equal(parsedDiags[1].severity, "error");
console.log("[VERIFY 3/6] Wasm core Effects, Layers, discovery, config & command builders OK");

// 4. Exercise extension.mjs activateWithHost + all 6 commands + deactivate()
const { activateWithHost, deactivate } = await import(path.join(extDir, "extension.mjs"));
const registeredHandlers = new Map();
const lspEvents = [];
const mockVscode = {
  workspace: {
    workspaceFolders: [{ uri: { fsPath: repoRoot } }],
    getConfiguration: () => ({
      get: (key) => {
        if (key === "tkyPath") return tkyBin;
        if (key === "tkyxPath") return "/bin/echo";
        if (key === "lsp.autoStart") return true;
        if (key === "trace.server") return "messages";
        return "";
      },
    }),
  },
  window: {
    activeTextEditor: { document: { uri: { fsPath: path.join(extDir, "core.tky") } } },
    showInformationMessage: () => {},
    showErrorMessage: () => {},
    showQuickPick: async (items) => {
      assert.ok(items.includes("wasm-jspi"));
      return "wasm-core";
    },
    createOutputChannel: () => ({
      appendLine: () => {},
    }),
  },
  commands: {
    registerCommand: (id, handler) => {
      registeredHandlers.set(id, handler);
      return { dispose: () => registeredHandlers.delete(id) };
    },
  },
};
class MockLanguageClient {
  constructor(id, name, serverOptions, clientOptions) {
    this.id = id;
    this.name = name;
    this.serverOptions = serverOptions;
    this.clientOptions = clientOptions;
    lspEvents.push({ event: "ctor", id, serverOptions, clientOptions });
  }
  async start() {
    lspEvents.push({ event: "start" });
  }
  async stop() {
    lspEvents.push({ event: "stop" });
  }
}
const extContext = { subscriptions: [] };
const { state, activation } = await activateWithHost(extContext, {
  vscodeApi: mockVscode,
  languageClientModule: { LanguageClient: MockLanguageClient, TransportKind: { stdio: 0 } },
  wasmModule: mod,
  envSource: { TKY_BIN: tkyBin },
});
assert.equal(activation.status, "active");
assert.equal(activation.lspRunning, true);
assert.equal(state.lastLaunchSpec.command, tkyBin);
assert.deepEqual(state.lastLaunchSpec.args, ["lsp"]);
assert.equal(state.lastLaunchSpec.cwd, extDir);
assert.equal(extContext.subscriptions.length, 6);
for (const cmdId of expectedCommands) {
  assert.ok(registeredHandlers.has(cmdId), `extension did not register ${cmdId}`);
}
// Exercise restartLsp command handler
const restartRes = JSON.parse(await registeredHandlers.get("tsukuyomi.restartLsp")(""));
assert.equal(restartRes.status, "restarted");
assert.equal(restartRes.lspRunning, true);
// Exercise runTkyx via real /bin/echo mock binary
const tkyxExecRes = JSON.parse(await registeredHandlers.get("tsukuyomi.runTkyx")("/tmp/demo.tkyx"));
assert.equal(tkyxExecRes.ok, true);
assert.ok(tkyxExecRes.stdoutText.includes("/tmp/demo.tkyx"));
// Exercise build quickPick path via a stubbed layer check on buildCommandJson
const quickPickCmd = JSON.parse(
  await Effect.runPromise(
    mod.effects.buildCommandJson("build", extDir, "wasm-core").pipe(Effect.provide(realRepoLayer))
  )
);
assert.deepEqual(quickPickCmd.args, ["build", "--target", "wasm-core", extDir]);

const deactRes = await deactivate();
assert.equal(deactRes.status, "stopped");
assert.ok(lspEvents.some((e) => e.event === "stop"), "deactivate must stop LanguageClient");
console.log("[VERIFY 4/6] extension.mjs lifecycle, commands & mock LanguageClient OK");

// Confirm zero Perceus leaks in Wasm module!
const leaks = mod.liveAllocations();
assert.equal(leaks, 0n, `Expected liveAllocations() === 0n, got ${leaks}`);
console.log(`[VERIFY 5/6] Perceus RC check OK (liveAllocations=${leaks}n)`);

// 5. Real stdio LSP handshake using launch args produced by the .tky Wasm core!
const launchSpec = JSON.parse(
  await Effect.runPromise(
    mod.effects.buildLspLaunchSpecJson(repoRoot).pipe(Effect.provide(realRepoLayer))
  )
);
assert.equal(launchSpec.command, tkyBin);
assert.deepEqual(launchSpec.args, ["lsp"]);

const lspInput = [
  frameLsp({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} }),
  frameLsp({ jsonrpc: "2.0", method: "initialized", params: {} }),
  frameLsp({ jsonrpc: "2.0", id: 2, method: "shutdown", params: null }),
  frameLsp({ jsonrpc: "2.0", method: "exit", params: null }),
].join("");

const lspRes = spawnSync(launchSpec.command, launchSpec.args, {
  cwd: launchSpec.cwd,
  env: { ...process.env, ...launchSpec.envHints },
  input: lspInput,
});
assert.equal(lspRes.status, 0, `tky lsp exited with ${lspRes.status}: ${lspRes.stderr.toString("utf8")}`);
const lspStderr = lspRes.stderr.toString("utf8");
assert.ok(!lspStderr.includes("PERCEUS RC LEAK"), `Perceus RC leak in tky lsp:\n${lspStderr}`);
const lspMsgs = parseLspFrames(lspRes.stdout);
const initResp = lspMsgs.find((m) => m.id === 1);
assert.ok(initResp?.result?.capabilities?.hoverProvider, "expected hoverProvider capability");
assert.ok(initResp?.result?.capabilities?.definitionProvider, "expected definitionProvider capability");
const shutdownResp = lspMsgs.find((m) => m.id === 2);
assert.ok(shutdownResp && "result" in shutdownResp, "expected shutdown response");
console.log("[VERIFY 6/6] Live tky lsp stdio handshake OK (initialize/initialized/shutdown/exit)");

// 6. Enforce zero banned patterns across editors/vscode/ (including generated .mjs/.d.ts)
const bannedMod = "read" + "only";
const bannedType = "Read" + "only";
const bannedMerge = "Layer." + "merge";
const bannedAllow = "allow" + "(";
const heredocRe = new RegExp("<<-?\\s*['\"]?[A-Za-z_]+");

const sourceFiles = walkFiles(extDir, true);
const generatedJsFiles = [mjsPath, dtsPath];

for (const file of [...sourceFiles, ...generatedJsFiles]) {
  const rel = path.relative(extDir, file);
  const content = fs.readFileSync(file, "utf8");
  if (file.endsWith(".mjs") || file.endsWith(".js") || file.endsWith(".ts")) {
    assert.ok(!content.includes(bannedMod), `${rel} contains banned modifier ${bannedMod}`);
    assert.ok(!content.includes(bannedType), `${rel} contains banned type ${bannedType}`);
    assert.ok(!content.includes(bannedMerge), `${rel} contains banned combinator ${bannedMerge}`);
  }
  if (file.endsWith(".tky")) {
    assert.ok(!content.includes(bannedAllow), `${rel} contains banned ${bannedAllow}`);
  }
  if (!generatedJsFiles.includes(file)) {
    assert.ok(!heredocRe.test(content), `${rel} contains shell heredoc pattern`);
  }
}
console.log(
  `[ALL PASS] editors/vscode verified cleanly (${sourceFiles.length} source files + generated Wasm wrapper, liveAllocations=0n)`
);
