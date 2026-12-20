// End-to-end verification of Perceus RC-safe Wasm tail calls (0x12 / 0x13),
// Binaryen 129 `wasm-opt -O3` release optimization, V8 JSPI + real effect@4.1.5 parity,
// and self-hosted tsukuyomi.wasm optimization & multi-package compilation on Node v26.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { pathToFileURL } from "node:url";
import { Cause, Context, Duration, Effect, Exit, Fiber, Layer } from "effect";

const demoDir = path.dirname(new URL(import.meta.url).pathname);
const repoRoot = path.resolve(demoDir, "../..");
const tkyBin = path.join(repoRoot, "_build/bin/tky");
const jspiDemoDir = path.join(repoRoot, "examples/wasm_jspi_demo");
const pinnedNixWasmOpt =
  "/nix/store/47xzp5d808pxywpsr90dd7vmwb8lz2x0-binaryen-129/bin/wasm-opt";

const wasmOptFlags = [
  "-O3",
  "--enable-simd",
  "--enable-tail-call",
  "--enable-bulk-memory",
  "--enable-sign-ext",
  "--enable-mutable-globals",
];

function resolveWasmOpt() {
  const envOverride = (process.env.TKY_WASM_OPT ?? "").trim();
  if (envOverride.length > 0) {
    if (!fs.existsSync(envOverride)) {
      throw new Error(`TKY_WASM_OPT points to missing wasm-opt binary: ${envOverride}`);
    }
    return { binary: envOverride, source: "TKY_WASM_OPT" };
  }
  const pathEnv = process.env.PATH ?? "";
  for (const rawDir of pathEnv.split(":")) {
    const dir = rawDir.trim();
    if (dir.length === 0) continue;
    const cand = path.join(dir, "wasm-opt");
    if (fs.existsSync(cand)) {
      return { binary: cand, source: "PATH" };
    }
  }
  if (fs.existsSync(pinnedNixWasmOpt)) {
    return { binary: pinnedNixWasmOpt, source: "nix-fallback" };
  }
  throw new Error(
    "wasm-opt not found (checked TKY_WASM_OPT, PATH, and pinned Binaryen 129 Nix path)"
  );
}

function runCommand(cmd, args, label, extraEnv = {}) {
  const res = spawnSync(cmd, args, {
    encoding: "utf8",
    cwd: repoRoot,
    env: { ...process.env, ...extraEnv },
  });
  if (res.status !== 0) {
    throw new Error(
      `${label} failed (exit ${res.status}):\nstdout:\n${res.stdout}\nstderr:\n${res.stderr}`
    );
  }
  if (res.stderr && res.stderr.includes("PERCEUS RC LEAK")) {
    throw new Error(`Perceus RC leak detected in ${label}:\n${res.stderr}`);
  }
  return res;
}

function formatSavedPct(inputBytes, outputBytes) {
  const saved = inputBytes - outputBytes;
  const pct = inputBytes > 0 ? (saved / inputBytes) * 100 : 0;
  return { saved, pctText: `${pct.toFixed(2)}%` };
}

function readUleb(bytes, posRef) {
  let result = 0;
  let shift = 0;
  for (;;) {
    const b = bytes[posRef.i++];
    result |= (b & 0x7f) << shift;
    if ((b & 0x80) === 0) return result >>> 0;
    shift += 7;
  }
}

function skipSleb(bytes, posRef) {
  for (;;) {
    const b = bytes[posRef.i++];
    if ((b & 0x80) === 0) return;
  }
}

function skipBlockType(bytes, posRef) {
  const b = bytes[posRef.i];
  if (b === 0x40 || b === 0x7f || b === 0x7e || b === 0x7d || b === 0x7c || b === 0x7b || b === 0x70 || b === 0x6f) {
    posRef.i += 1;
    return;
  }
  skipSleb(bytes, posRef);
}

function countOpcodesInBody(bytes, start, end) {
  const pos = { i: start };
  const localDeclCount = readUleb(bytes, pos);
  for (let d = 0; d < localDeclCount; d++) {
    readUleb(bytes, pos); // count
    pos.i += 1; // valtype
  }
  let callCount = 0;
  let callIndirectCount = 0;
  let returnCallCount = 0;
  let returnCallIndirectCount = 0;

  while (pos.i < end) {
    const op = bytes[pos.i++];
    if (op === 0x02 || op === 0x03 || op === 0x04) {
      skipBlockType(bytes, pos);
    } else if (op === 0x0c || op === 0x0d || op === 0x20 || op === 0x21 || op === 0x22 || op === 0x23 || op === 0x24 || op === 0x3f || op === 0x40 || op === 0xd2) {
      readUleb(bytes, pos);
    } else if (op === 0x0e) {
      const targetCount = readUleb(bytes, pos);
      for (let t = 0; t <= targetCount; t++) readUleb(bytes, pos);
    } else if (op === 0x10) {
      readUleb(bytes, pos);
      callCount += 1;
    } else if (op === 0x11) {
      readUleb(bytes, pos);
      readUleb(bytes, pos);
      callIndirectCount += 1;
    } else if (op === 0x12) {
      readUleb(bytes, pos);
      returnCallCount += 1;
    } else if (op === 0x13) {
      readUleb(bytes, pos);
      readUleb(bytes, pos);
      returnCallIndirectCount += 1;
    } else if (op === 0x1c) {
      const n = readUleb(bytes, pos);
      pos.i += n;
    } else if (op >= 0x28 && op <= 0x3e) {
      readUleb(bytes, pos); // align
      readUleb(bytes, pos); // offset
    } else if (op === 0x41 || op === 0x42) {
      skipSleb(bytes, pos);
    } else if (op === 0x43) {
      pos.i += 4;
    } else if (op === 0x44) {
      pos.i += 8;
    } else if (op === 0xd0) {
      skipSleb(bytes, pos);
    } else if (op === 0xfc) {
      const sub = readUleb(bytes, pos);
      if (sub === 8) {
        readUleb(bytes, pos);
        pos.i += 1;
      } else if (sub === 9 || sub === 11 || sub === 13 || sub === 15 || sub === 16 || sub === 17) {
        readUleb(bytes, pos);
      } else if (sub === 10 || sub === 12 || sub === 14) {
        readUleb(bytes, pos);
        readUleb(bytes, pos);
      }
    } else if (op === 0xfd) {
      const sub = readUleb(bytes, pos);
      if ((sub >= 0 && sub <= 11) || sub === 92 || sub === 93) {
        readUleb(bytes, pos);
        readUleb(bytes, pos);
      } else if (sub === 12 || sub === 13) {
        pos.i += 16;
      } else if ((sub >= 21 && sub <= 34)) {
        pos.i += 1;
      } else if ((sub >= 84 && sub <= 91)) {
        readUleb(bytes, pos);
        readUleb(bytes, pos);
        pos.i += 1;
      }
    }
  }
  return { callCount, callIndirectCount, returnCallCount, returnCallIndirectCount };
}

function scanWasmOpcodes(bytes) {
  assert.equal(bytes[0], 0x00);
  assert.equal(bytes[1], 0x61);
  assert.equal(bytes[2], 0x73);
  assert.equal(bytes[3], 0x6d);
  const pos = { i: 8 };
  let importedFuncCount = 0;
  const exportToFuncIdx = new Map();
  const funcStats = [];

  while (pos.i < bytes.length) {
    const secId = bytes[pos.i++];
    const secLen = readUleb(bytes, pos);
    const secEnd = pos.i + secLen;
    if (secId === 2) {
      const count = readUleb(bytes, pos);
      for (let i = 0; i < count; i++) {
        const modLen = readUleb(bytes, pos);
        pos.i += modLen;
        const fieldLen = readUleb(bytes, pos);
        pos.i += fieldLen;
        const kind = bytes[pos.i++];
        if (kind === 0) {
          readUleb(bytes, pos);
          importedFuncCount += 1;
        } else if (kind === 1) {
          pos.i += 1;
          const flags = readUleb(bytes, pos);
          readUleb(bytes, pos);
          if (flags & 1) readUleb(bytes, pos);
        } else if (kind === 2) {
          const flags = readUleb(bytes, pos);
          readUleb(bytes, pos);
          if (flags & 1) readUleb(bytes, pos);
        } else if (kind === 3) {
          pos.i += 2;
        }
      }
    } else if (secId === 7) {
      const dec = new TextDecoder("utf-8");
      const count = readUleb(bytes, pos);
      for (let i = 0; i < count; i++) {
        const nameLen = readUleb(bytes, pos);
        const name = dec.decode(bytes.subarray(pos.i, pos.i + nameLen));
        pos.i += nameLen;
        const kind = bytes[pos.i++];
        const idx = readUleb(bytes, pos);
        if (kind === 0) exportToFuncIdx.set(name, idx);
      }
    } else if (secId === 10) {
      const count = readUleb(bytes, pos);
      for (let i = 0; i < count; i++) {
        const bodyLen = readUleb(bytes, pos);
        const bodyStart = pos.i;
        const bodyEnd = bodyStart + bodyLen;
        funcStats.push(countOpcodesInBody(bytes, bodyStart, bodyEnd));
        pos.i = bodyEnd;
      }
    }
    pos.i = secEnd;
  }

  let totalReturnCall = 0;
  let totalReturnCallIndirect = 0;
  for (const s of funcStats) {
    totalReturnCall += s.returnCallCount;
    totalReturnCallIndirect += s.returnCallIndirectCount;
  }

  function statsForExportSuffix(suffix) {
    for (const [name, fidx] of exportToFuncIdx.entries()) {
      if (name.endsWith(suffix)) {
        const bodyIdx = fidx - importedFuncCount;
        return { name, fidx, stats: funcStats[bodyIdx] };
      }
    }
    throw new Error(`Export ending with '${suffix}' not found`);
  }

  return {
    totalReturnCall,
    totalReturnCallIndirect,
    exportCount: exportToFuncIdx.size,
    statsForExportSuffix,
  };
}

function optimizeWithWasmOpt(wasmOpt, inPath, outPath, label) {
  const inBytes = fs.readFileSync(inPath);
  assert.ok(WebAssembly.validate(inBytes), `${label} raw wasm must pass WebAssembly.validate`);
  runCommand(wasmOpt.binary, [...wasmOptFlags, inPath, "-o", outPath], `wasm-opt ${label}`);
  const outBytes = fs.readFileSync(outPath);
  assert.ok(WebAssembly.validate(outBytes), `${label} optimized wasm must pass WebAssembly.validate`);
  assert.ok(
    outBytes.length < inBytes.length,
    `${label} optimized size (${outBytes.length}) must be smaller than raw (${inBytes.length})`
  );
  const { saved, pctText } = formatSavedPct(inBytes.length, outBytes.length);
  return { inBytes, outBytes, saved, pctText };
}

async function runTailDemoChecks(tailModExports, bytes, label) {
  const mod = await tailModExports.loadModule(bytes);
  assert.equal(mod.liveAllocations(), 0n, `${label}: initial liveAllocations must be 0n`);

  const sum = await Effect.runPromise(mod.effects.sumTail(1_000_000n, 0n));
  assert.equal(sum, 500_000_500_000n, `${label}: sumTail(1_000_000, 0) mismatch`);

  const even = await Effect.runPromise(mod.effects.isEvenTail(1_000_000n));
  assert.equal(even, true, `${label}: isEvenTail(1_000_000) must be true`);

  const odd = await Effect.runPromise(mod.effects.isOddTail(999_999n));
  assert.equal(odd, true, `${label}: isOddTail(999_999) must be true`);

  const indirect = await Effect.runPromise(mod.effects.demoIndirectTail());
  assert.equal(indirect, 4242n, `${label}: demoIndirectTail() must be 4242n`);

  const rcVal = await Effect.runPromise(mod.effects.callerWithRcAlloc(42n));
  assert.equal(rcVal, 59n, `${label}: callerWithRcAlloc(42) must be 59n`);

  const AuxTag = Context.Service("AuxTraceTag");
  const traceEvents = [];
  const traceLayer = Layer.succeed(tailModExports.TraceLog, {
    log: (msg) =>
      Effect.sleep(Duration.millis(1)).pipe(
        Effect.andThen(
          Effect.sync(() => {
            traceEvents.push(msg);
          })
        )
      ),
  });
  const auxLayer = Layer.succeed(AuxTag, { tag: "tail-opt" });
  const combinedLayer = traceLayer.pipe(Layer.provideMerge(auxLayer));

  const scopeVal = await Effect.runPromise(
    Effect.gen(function* () {
      const aux = yield* AuxTag;
      assert.equal(aux.tag, "tail-opt");
      return yield* mod.effects.callerWithScope(7n);
    }).pipe(Effect.provide(combinedLayer))
  );
  assert.equal(scopeVal, 22n, `${label}: callerWithScope(7) must be 22n`);
  assert.deepEqual(
    traceEvents,
    ["scope:acquire:7", "scope:use:scoped_handle_7", "scope:release:scoped_handle_7"],
    `${label}: @scope.acquireRelease trace order mismatch`
  );

  const catchErrVal = await Effect.runPromise(mod.effects.callerWithCatch(-7n));
  assert.equal(catchErrVal, 24n, `${label}: callerWithCatch(-7) must be 24n`);
  const catchOkVal = await Effect.runPromise(mod.effects.callerWithCatch(21n));
  assert.equal(catchOkVal, 42n, `${label}: callerWithCatch(21) must be 42n`);

  assert.equal(mod.liveAllocations(), 0n, `${label}: final liveAllocations must be 0n`);
}

async function runJspiParityChecks(jspiExports, optBytes) {
  const mod = await jspiExports.loadModule(optBytes);
  assert.equal(mod.liveAllocations(), 0n, "jspi-opt: initial liveAllocations must be 0n");

  const sleepElapsed = await Effect.runPromise(mod.effects.demoConcurrentSleep());
  assert.ok(sleepElapsed < 160n, `jspi-opt: 4x60ms sleep expected < 160ms, got ${sleepElapsed}ms`);

  const interleavedTicks = await Effect.runPromise(mod.effects.demoAutoYield());
  assert.ok(interleavedTicks > 0n, `jspi-opt: auto-yield ticks expected > 0, got ${interleavedTicks}`);

  const { sum1, sum2, doubleArr } = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const slab = yield* mod.SlabView.scopedFromBigInts([100n, 200n, 300n, 400n, 500n]);
        assert.equal(slab.ptr % 64, 0);
        assert.equal(slab.magic, "IBSL");
        assert.equal(slab.version, 1);
        assert.equal(slab.data.buffer, mod.memory.buffer);
        const s1 = yield* mod.effects.compute_sumSlab(slab);
        slab.data[0] = 1000n;
        const s2 = yield* mod.effects.compute_sumSlab(slab);
        const wasmSlab = yield* mod.SlabView.scoped(mod.effects.compute_makeDoubleSlab(7n));
        return { sum1: s1, sum2: s2, doubleArr: wasmSlab.toArray() };
      })
    )
  );
  assert.equal(sum1, 1500n);
  assert.equal(sum2, 2400n);
  assert.deepEqual(doubleArr, [7n, 14n, 21n, 28n]);
  assert.equal(mod.liveAllocations(), 0n, "jspi-opt: liveAllocations after SlabView must be 0n");

  const cancelTky = await Effect.runPromise(mod.effects.demoCancelAndScope());
  assert.ok(cancelTky < 150n, `jspi-opt: demoCancelAndScope expected < 150ms, got ${cancelTky}ms`);

  const ConsumerTag = Context.Service("OptConsumerTag");
  const auditEvents = [];
  const auditLayer = Layer.succeed(jspiExports.AuditLog, {
    record: (msg) =>
      Effect.sleep(Duration.millis(1)).pipe(
        Effect.andThen(
          Effect.sync(() => {
            auditEvents.push(msg);
          })
        )
      ),
  });
  const consumerLayer = Layer.succeed(ConsumerTag, { name: "effect-v4-jspi-opt" });
  const fullLayer = auditLayer.pipe(Layer.provideMerge(consumerLayer));

  const t0 = performance.now();
  const exit = await Effect.runPromiseExit(
    Effect.gen(function* () {
      const tag = yield* ConsumerTag;
      assert.equal(tag.name, "effect-v4-jspi-opt");
      return yield* mod.effects.compute_scopedCancelZip(-9n);
    }).pipe(Effect.provide(fullLayer))
  );
  const cancelJs = Math.floor(performance.now() - t0);
  assert.ok(Exit.isFailure(exit));
  const failure = Cause.squash(exit.cause);
  assert.ok(failure instanceof jspiExports.RiskRejectedError);
  assert.equal(failure._tag, "RiskRejected");
  assert.equal(failure.reason, "negative risk score");
  assert.ok(cancelJs < 150, `jspi-opt: sibling cancel expected < 150ms, got ${cancelJs}ms`);
  assert.ok(auditEvents.includes("scope:acquired"));
  assert.ok(auditEvents.includes("scope:released"));
  assert.ok(auditEvents.includes("score=-9"));

  const recovered = await Effect.runPromise(
    mod.effects.compute_scopedCancelZip(-3n).pipe(
      Effect.provide(fullLayer),
      Effect.catchTag("RiskRejected", (e) => Effect.succeed(`recovered:${e.reason}`))
    )
  );
  assert.equal(recovered, "recovered:negative risk score");

  const interruptEvents = [];
  const interruptLayer = Layer.succeed(jspiExports.AuditLog, {
    record: (msg) =>
      Effect.sleep(Duration.millis(1)).pipe(
        Effect.andThen(
          Effect.sync(() => {
            interruptEvents.push(msg);
          })
        )
      ),
  });
  const t1 = performance.now();
  const timeoutRes = await Effect.runPromise(
    mod.effects.compute_scopedLongSleep(500n).pipe(
      Effect.timeoutOption(Duration.millis(25)),
      Effect.provide(interruptLayer)
    )
  );
  const timeoutElapsed = Math.floor(performance.now() - t1);
  assert.equal(timeoutRes._tag, "None");
  assert.ok(timeoutElapsed < 150);
  assert.ok(interruptEvents.includes("interrupt-scope:acquired"));
  assert.ok(interruptEvents.includes("interrupt-scope:released"));

  const zipInterruptEvents = [];
  const zipInterruptLayer = Layer.succeed(jspiExports.AuditLog, {
    record: (msg) =>
      Effect.sync(() => {
        zipInterruptEvents.push(msg);
      }),
  });
  const t2 = performance.now();
  const fiber = Effect.runFork(
    mod.effects.compute_scopedCancelZip(10n).pipe(Effect.provide(zipInterruptLayer))
  );
  await Effect.runPromise(Effect.sleep(Duration.millis(25)));
  await Effect.runPromise(Fiber.interrupt(fiber));
  const fiberInterruptElapsed = Math.floor(performance.now() - t2);
  assert.ok(fiberInterruptElapsed < 150);
  assert.ok(zipInterruptEvents.includes("scope:acquired"));
  assert.ok(zipInterruptEvents.includes("scope:released"));

  const leaks = mod.liveAllocations();
  assert.equal(leaks, 0n, `jspi-opt: final liveAllocations must be 0n, got ${leaks}`);
  return { sleepElapsed, interleavedTicks, sum1, sum2, cancelTky, cancelJs, timeoutElapsed, fiberInterruptElapsed };
}

async function runSelfhostOptCheck(compilerMjsPath, optCompilerBytes, tmpDir) {
  const projDir = path.join(tmpDir, "selfhost_opt_proj");
  fs.mkdirSync(path.join(projDir, "math"), { recursive: true });
  fs.mkdirSync(path.join(projDir, "app"), { recursive: true });
  fs.writeFileSync(
    path.join(projDir, "tky.mod"),
    'module "wasm_selfhost_opt_demo"\nversion "0.1.0"\n'
  );
  fs.writeFileSync(path.join(projDir, "math/tky.pkg"), "is_main false\n");
  fs.writeFileSync(
    path.join(projDir, "math/math.tky"),
    "pub fn addMul : Int -> Int -> Int\npub fn addMul a b = (a + b) * 3\n"
  );
  fs.writeFileSync(
    path.join(projDir, "app/tky.pkg"),
    'is_main true\nimport {\n  "wasm_selfhost_opt_demo/math" as @m\n}\n'
  );
  fs.writeFileSync(
    path.join(projDir, "app/main.tky"),
    'pub fn main () =\n  let v = @m.addMul 5 9\n  @io.println ("WASM_SELFHOST_OPT=" ++ @int.toString v)\n'
  );

  const outC = path.join(tmpDir, "selfhost_opt.c");
  const prevArgv = process.argv;
  const compilerMod = await import(pathToFileURL(compilerMjsPath).href);
  const inst = await compilerMod.loadModule(optCompilerBytes);
  try {
    process.argv = [process.execPath, compilerMjsPath, "emit-c", projDir, outC];
    await inst.runMain();
  } finally {
    process.argv = prevArgv;
  }
  assert.equal(
    inst.liveAllocations(),
    0n,
    `tsukuyomi.wasm (opt) leaked allocations: ${inst.liveAllocations()}`
  );
  assert.ok(fs.existsSync(outC), "tsukuyomi.wasm (opt) did not emit C file");

  const binPath = path.join(tmpDir, "wasm_selfhost_opt_demo");
  runCommand(
    "/usr/bin/clang",
    [
      "-std=c11",
      "-O2",
      "-I",
      path.join(repoRoot, "crates/tky-runtime/csrc"),
      outC,
      path.join(repoRoot, "target/release/libtky_rt.a"),
      "-lpthread",
      "-o",
      binPath,
    ],
    "clang selfhost opt output"
  );
  const runRes = runCommand(binPath, [], "run selfhost opt compiled binary");
  assert.ok(
    runRes.stdout.includes("WASM_SELFHOST_OPT=42"),
    `unexpected selfhost opt output: ${runRes.stdout}`
  );
}

const wasmOpt = resolveWasmOpt();
const versionRes = runCommand(wasmOpt.binary, ["--version"], "wasm-opt --version");
const wasmOptVersion = (versionRes.stdout || versionRes.stderr).trim();
const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "tky-wasm-tail-opt-"));

try {
  const buildEnv = {
    TKY_RT_INCLUDE_DIR: path.join(repoRoot, "crates/tky-runtime/csrc"),
    TKY_RT_LIB_PATH: path.join(repoRoot, "target/release/libtky_rt.a"),
    TKY_STD_DIR: path.join(repoRoot, "std"),
    TKY_CRANELIFT_EMIT_BIN: path.join(repoRoot, "target/release/tky-cranelift-emit"),
  };

  runCommand(tkyBin, ["build", "--target", "wasm", demoDir], "build wasm_tail_opt_demo", buildEnv);
  runCommand(tkyBin, ["build", "--target", "wasm", jspiDemoDir], "build wasm_jspi_demo", buildEnv);

  // 1. Optimize & verify wasm_tail_opt_demo.wasm
  const tailWasmPath = path.join(demoDir, "_build/wasm/wasm_tail_opt_demo.wasm");
  const tailMjsPath = path.join(demoDir, "_build/wasm/wasm_tail_opt_demo.mjs");
  const tailOptPath = path.join(tmpDir, "wasm_tail_opt_demo.opt.wasm");
  const tailOpt = optimizeWithWasmOpt(wasmOpt, tailWasmPath, tailOptPath, "wasm_tail_opt_demo");

  const tailRawScan = scanWasmOpcodes(tailOpt.inBytes);
  const tailOptScan = scanWasmOpcodes(tailOpt.outBytes);

  for (const fnSuffix of ["_sumTail", "_isEvenTail", "_isOddTail"]) {
    const info = tailRawScan.statsForExportSuffix(fnSuffix);
    assert.ok(
      info.stats.returnCallCount > 0,
      `Expected ${info.name} to emit 0x12 (return_call), got ${JSON.stringify(info.stats)}`
    );
  }
  const indirectInfo = tailRawScan.statsForExportSuffix("_callThunkTail");
  assert.ok(
    indirectInfo.stats.returnCallIndirectCount > 0,
    `Expected ${indirectInfo.name} to emit 0x13 (return_call_indirect), got ${JSON.stringify(indirectInfo.stats)}`
  );
  for (const fnSuffix of ["_callerWithRcAlloc", "_callerWithScope", "_callerWithCatch"]) {
    const info = tailRawScan.statsForExportSuffix(fnSuffix);
    assert.ok(
      info.stats.callCount > 0,
      `Expected ${info.name} to emit normal call (0x10), got ${JSON.stringify(info.stats)}`
    );
    assert.equal(
      info.stats.returnCallCount,
      0,
      `Expected ${info.name} NOT to emit return_call (0x12), got ${JSON.stringify(info.stats)}`
    );
    assert.equal(
      info.stats.returnCallIndirectCount,
      0,
      `Expected ${info.name} NOT to emit return_call_indirect (0x13), got ${JSON.stringify(info.stats)}`
    );
  }

  const tailModExports = await import(pathToFileURL(tailMjsPath).href);
  await runTailDemoChecks(tailModExports, tailOpt.inBytes, "tail-demo-raw");
  await runTailDemoChecks(tailModExports, tailOpt.outBytes, "tail-demo-opt");

  // 2. Optimize & verify wasm_jspi_demo.wasm with full effect@4.1.5 V8 JSPI parity
  const jspiWasmPath = path.join(jspiDemoDir, "_build/wasm/wasm_jspi_demo.wasm");
  const jspiMjsPath = path.join(jspiDemoDir, "_build/wasm/wasm_jspi_demo.mjs");
  const jspiOptPath = path.join(tmpDir, "wasm_jspi_demo.opt.wasm");
  const jspiOpt = optimizeWithWasmOpt(wasmOpt, jspiWasmPath, jspiOptPath, "wasm_jspi_demo");
  const jspiRawScan = scanWasmOpcodes(jspiOpt.inBytes);
  const jspiExports = await import(pathToFileURL(jspiMjsPath).href);
  const jspiMetrics = await runJspiParityChecks(jspiExports, jspiOpt.outBytes);

  // 3. Optimize & verify rebuilt self-hosted tsukuyomi.wasm
  const compilerWasmPath = path.join(repoRoot, "_build/wasm/tsukuyomi.wasm");
  const compilerMjsPath = path.join(repoRoot, "_build/wasm/tsukuyomi.mjs");
  const compilerOptPath = path.join(tmpDir, "tsukuyomi.opt.wasm");
  const compilerOpt = optimizeWithWasmOpt(wasmOpt, compilerWasmPath, compilerOptPath, "tsukuyomi.wasm");
  const compilerRawScan = scanWasmOpcodes(compilerOpt.inBytes);
  const compilerOptScan = scanWasmOpcodes(compilerOpt.outBytes);
  await runSelfhostOptCheck(compilerMjsPath, compilerOpt.outBytes, tmpDir);

  console.log(`[WASM-OPT] ${wasmOptVersion} (${wasmOpt.source}): ${wasmOpt.binary} ${wasmOptFlags.join(" ")}`);
  console.log(
    `[TAIL-DEMO OK] raw=${tailOpt.inBytes.length}B opt=${tailOpt.outBytes.length}B saved=${tailOpt.saved}B (${tailOpt.pctText}) raw_rc=${tailRawScan.totalReturnCall} raw_rci=${tailRawScan.totalReturnCallIndirect} opt_rc=${tailOptScan.totalReturnCall} opt_rci=${tailOptScan.totalReturnCallIndirect} depth=1000000 liveAllocations=0n`
  );
  console.log(
    `[JSPI-DEMO OK] raw=${jspiOpt.inBytes.length}B opt=${jspiOpt.outBytes.length}B saved=${jspiOpt.saved}B (${jspiOpt.pctText}) raw_rc=${jspiRawScan.totalReturnCall} raw_rci=${jspiRawScan.totalReturnCallIndirect} sleep=${jspiMetrics.sleepElapsed}ms autoYieldTicks=${jspiMetrics.interleavedTicks} slabSum=${jspiMetrics.sum1}->${jspiMetrics.sum2} cancelTky=${jspiMetrics.cancelTky}ms cancelJs=${jspiMetrics.cancelJs}ms timeoutInterrupt=${jspiMetrics.timeoutElapsed}ms fiberInterrupt=${jspiMetrics.fiberInterruptElapsed}ms liveAllocations=0n`
  );
  console.log(
    `[SELFHOST-WASM OK] raw=${compilerOpt.inBytes.length}B opt=${compilerOpt.outBytes.length}B saved=${compilerOpt.saved}B (${compilerOpt.pctText}) raw_rc=${compilerRawScan.totalReturnCall} raw_rci=${compilerRawScan.totalReturnCallIndirect} opt_rc=${compilerOptScan.totalReturnCall} opt_rci=${compilerOptScan.totalReturnCallIndirect} liveAllocations=0n`
  );
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
