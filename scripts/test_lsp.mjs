import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import * as os from "node:os";

const repoRoot = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");
const tkyBin = path.join(repoRoot, "_build/bin/tky");

function frame(obj) {
  const payload = JSON.stringify(obj);
  const len = Buffer.byteLength(payload, "utf8");
  return `Content-Length: ${len}\r\n\r\n${payload}`;
}

function parseFrames(buf) {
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

const demoDir = path.join(repoRoot, "examples/parallel_demo");
const mainFile = path.join(demoDir, "cmd/main/main.tky");
const amountFile = path.join(demoDir, "domain/amount.tky");
const mainSrc = fs.readFileSync(mainFile, "utf8");

let makeAmtLine = -1;
let makeAmtCol = -1;
mainSrc.split("\n").forEach((l, i) => {
  const idx = l.indexOf("@dom.makeAmount");
  if (idx >= 0 && makeAmtLine < 0) {
    makeAmtLine = i;
    makeAmtCol = idx + 6;
  }
});
if (makeAmtLine < 0) throw new Error("could not find @dom.makeAmount in parallel_demo/cmd/main/main.tky");

// Test 1: initialize, didOpen, hover, definition, shutdown, exit on parallel_demo
const input1 = [
  frame({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} }),
  frame({ jsonrpc: "2.0", method: "initialized", params: {} }),
  frame({
    jsonrpc: "2.0",
    method: "textDocument/didOpen",
    params: { textDocument: { uri: `file://${mainFile}`, languageId: "tsukuyomi", version: 1, text: mainSrc } },
  }),
  frame({
    jsonrpc: "2.0",
    id: 2,
    method: "textDocument/hover",
    params: { textDocument: { uri: `file://${mainFile}` }, position: { line: makeAmtLine, character: makeAmtCol } },
  }),
  frame({
    jsonrpc: "2.0",
    id: 3,
    method: "textDocument/definition",
    params: { textDocument: { uri: `file://${mainFile}` }, position: { line: makeAmtLine, character: makeAmtCol } },
  }),
  frame({ jsonrpc: "2.0", id: 4, method: "shutdown", params: null }),
  frame({ jsonrpc: "2.0", method: "exit", params: null }),
].join("");

const res1 = spawnSync(tkyBin, ["lsp"], { input: input1 });
if (res1.status !== 0) {
  throw new Error(`tky lsp exited with ${res1.status}: ${res1.stderr.toString("utf8")}`);
}
const stderr1 = res1.stderr.toString("utf8");
if (stderr1.includes("PERCEUS RC LEAK")) throw new Error(`Perceus RC leak in tky lsp:\n${stderr1}`);

const msgs1 = parseFrames(res1.stdout);
const initResp = msgs1.find((m) => m.id === 1);
if (!initResp?.result?.capabilities?.hoverProvider || !initResp?.result?.capabilities?.definitionProvider) {
  throw new Error(`unexpected initialize response: ${JSON.stringify(initResp)}`);
}
const hoverResp = msgs1.find((m) => m.id === 2);
const hoverMd = hoverResp?.result?.contents?.value ?? "";
if (!hoverMd.includes("pub fn makeAmount : Int -> Amount ! [InvalidAmount]")) {
  throw new Error(`unexpected hover markdown: ${hoverMd}`);
}
const defResp = msgs1.find((m) => m.id === 3);
const defUri = defResp?.result?.uri ?? "";
if (!defUri.endsWith("/domain/amount.tky") || fs.realpathSync(defUri.replace(/^file:\/\//, "")) !== fs.realpathSync(amountFile)) {
  throw new Error(`unexpected definition uri: ${defUri}`);
}

// Test 2: didChange overlay diagnostics (type error + contract counterexample)
const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "tky-lsp-e2e-"));
try {
  fs.writeFileSync(path.join(tmpDir, "tky.mod"), 'module "lsp_diag"\nversion "0.1.0"\n');
  fs.writeFileSync(path.join(tmpDir, "tky.pkg"), "is_main true\n");
  const testFile = path.join(tmpDir, "main.tky");
  const goodSrc = "pub fn main () = ()\n";
  const badContractSrc = [
    "pub fn buggySub : Int -> Int -> Int",
    "  requires a >= b",
    "  ensures \\r -> r >= 0 and r < a",
    "pub fn buggySub a b = a + b",
    "pub fn main () = ()",
    "",
  ].join("\n");
  fs.writeFileSync(testFile, goodSrc);

  const input2 = [
    frame({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} }),
    frame({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: { textDocument: { uri: `file://${testFile}`, languageId: "tsukuyomi", version: 1, text: goodSrc } },
    }),
    frame({
      jsonrpc: "2.0",
      method: "textDocument/didChange",
      params: { textDocument: { uri: `file://${testFile}`, version: 2 }, contentChanges: [{ text: badContractSrc }] },
    }),
    frame({ jsonrpc: "2.0", id: 2, method: "shutdown", params: null }),
    frame({ jsonrpc: "2.0", method: "exit", params: null }),
  ].join("");

  const res2 = spawnSync(tkyBin, ["lsp"], { input: input2 });
  if (res2.status !== 0) throw new Error(`tky lsp overlay test failed: ${res2.stderr.toString("utf8")}`);
  const msgs2 = parseFrames(res2.stdout);
  const allDiags = msgs2
    .filter((m) => m.method === "textDocument/publishDiagnostics")
    .flatMap((m) => m.params?.diagnostics ?? [])
    .map((d) => d.message);
  if (!allDiags.some((m) => m.includes("COUNTEREXAMPLE"))) {
    throw new Error(`expected contract COUNTEREXAMPLE diagnostic, got: ${JSON.stringify(allDiags)}`);
  }
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}

console.log("PASS: tky lsp stdio E2E (initialize, didOpen, hover, definition, didChange diagnostics, shutdown, exit)");

// Test 3: foreign swift hover/definition + SwiftBridgeError hover + view TemplatePlan hover
{
  const swiftMainFile = path.join(repoRoot, "examples/foreign_swift_kotlin_demo/swift_demo/main.tky");
  const swiftSrc = fs.readFileSync(swiftMainFile, "utf8");
  const findPos = (src, needle, offset = 0) => {
    const lines = src.split("\n");
    for (let i = 0; i < lines.length; i += 1) {
      const idx = lines[i].indexOf(needle);
      if (idx >= 0) return { line: i, character: idx + offset };
    }
    throw new Error(`could not find ${needle}`);
  };
  const fnCallPos = findPos(swiftSrc, "transformSlabWithAudit input", 2);
  const errPos = findPos(swiftSrc, "SwiftBridgeError {", 2);
  const input3 = [
    frame({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} }),
    frame({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: { textDocument: { uri: `file://${swiftMainFile}`, languageId: "tsukuyomi", version: 1, text: swiftSrc } },
    }),
    frame({
      jsonrpc: "2.0",
      id: 2,
      method: "textDocument/hover",
      params: { textDocument: { uri: `file://${swiftMainFile}` }, position: fnCallPos },
    }),
    frame({
      jsonrpc: "2.0",
      id: 3,
      method: "textDocument/definition",
      params: { textDocument: { uri: `file://${swiftMainFile}` }, position: fnCallPos },
    }),
    frame({
      jsonrpc: "2.0",
      id: 4,
      method: "textDocument/hover",
      params: { textDocument: { uri: `file://${swiftMainFile}` }, position: errPos },
    }),
    frame({ jsonrpc: "2.0", id: 5, method: "shutdown", params: null }),
    frame({ jsonrpc: "2.0", method: "exit", params: null }),
  ].join("");
  const res3 = spawnSync(tkyBin, ["lsp"], { input: input3 });
  if (res3.status !== 0) throw new Error(`tky lsp swift hover test failed: ${res3.stderr.toString("utf8")}`);
  const stderr3 = res3.stderr.toString("utf8");
  if (stderr3.includes("PERCEUS RC LEAK")) throw new Error(`Perceus RC leak in tky lsp swift test:\n${stderr3}`);
  const msgs3 = parseFrames(res3.stdout);
  const swiftHover = msgs3.find((m) => m.id === 2)?.result?.contents?.value ?? "";
  if (!swiftHover.includes("foreign swift") || !swiftHover.includes("transformSlabWithAudit")) {
    throw new Error(`unexpected foreign swift hover: ${swiftHover}`);
  }
  const swiftDefUri = msgs3.find((m) => m.id === 3)?.result?.uri ?? "";
  if (!swiftDefUri.endsWith("/swift_demo/main.tky")) {
    throw new Error(`unexpected foreign swift definition uri: ${swiftDefUri}`);
  }
  const errHover = msgs3.find((m) => m.id === 4)?.result?.contents?.value ?? "";
  if (!errHover.includes("900005") || !errHover.includes("SwiftBridgeError")) {
    throw new Error(`unexpected SwiftBridgeError hover: ${errHover}`);
  }

  const uiMainFile = path.join(repoRoot, "examples/foreign_swift_kotlin_demo/ui_app_demo/main.tky");
  const uiSrc = fs.readFileSync(uiMainFile, "utf8");
  const viewDefPos = findPos(uiSrc, "pub fn view model", 8);
  const input4 = [
    frame({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} }),
    frame({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: { textDocument: { uri: `file://${uiMainFile}`, languageId: "tsukuyomi", version: 1, text: uiSrc } },
    }),
    frame({
      jsonrpc: "2.0",
      id: 2,
      method: "textDocument/hover",
      params: { textDocument: { uri: `file://${uiMainFile}` }, position: viewDefPos },
    }),
    frame({ jsonrpc: "2.0", id: 3, method: "shutdown", params: null }),
    frame({ jsonrpc: "2.0", method: "exit", params: null }),
  ].join("");
  const res4 = spawnSync(tkyBin, ["lsp"], { input: input4 });
  if (res4.status !== 0) throw new Error(`tky lsp ui hover test failed: ${res4.stderr.toString("utf8")}`);
  const stderr4 = res4.stderr.toString("utf8");
  if (stderr4.includes("PERCEUS RC LEAK")) throw new Error(`Perceus RC leak in tky lsp ui test:\n${stderr4}`);
  const msgs4 = parseFrames(res4.stdout);
  const viewHover = msgs4.find((m) => m.id === 2)?.result?.contents?.value ?? "";
  if (
    !viewHover.includes("ui_plan view(model):") ||
    !viewHover.includes("slots=5") ||
    !viewHover.includes("keyed=1") ||
    !viewHover.includes("model.title")
  ) {
    throw new Error(`unexpected view hover (missing ui_plan summary): ${viewHover}`);
  }
  console.log("PASS: tky lsp foreign swift / SwiftBridgeError / view TemplatePlan hover & definition");
}
