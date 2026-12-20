import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import * as os from "node:os";

const repoRoot = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");
const wasmMjs = path.join(repoRoot, "_build/wasm/tsukuyomi.mjs");

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "tky-wasm-selfhost-"));
try {
  fs.mkdirSync(path.join(tmpDir, "math"), { recursive: true });
  fs.mkdirSync(path.join(tmpDir, "app"), { recursive: true });
  fs.writeFileSync(path.join(tmpDir, "tky.mod"), 'module "wasm_selfhost_demo"\nversion "0.1.0"\n');
  fs.writeFileSync(path.join(tmpDir, "math/tky.pkg"), "is_main false\n");
  fs.writeFileSync(
    path.join(tmpDir, "math/math.tky"),
    "pub fn addMul : Int -> Int -> Int\npub fn addMul a b = (a + b) * 3\n",
  );
  fs.writeFileSync(
    path.join(tmpDir, "app/tky.pkg"),
    'is_main true\nimport {\n  "wasm_selfhost_demo/math" as @m\n}\n',
  );
  fs.writeFileSync(
    path.join(tmpDir, "app/main.tky"),
    'pub fn main () =\n  let v = @m.addMul 5 9\n  @io.println ("WASM_SELFHOST=" ++ @int.toString v)\n',
  );

  const prevArgv = process.argv;
  const outC = path.join(tmpDir, "out.c");
  const mod = await import(wasmMjs);
  const inst = await mod.loadModule();
  try {
    process.argv = [process.execPath, wasmMjs, "emit-c", tmpDir, outC];
    await inst.runMain();
  } finally {
    process.argv = prevArgv;
  }
  const leaks = inst.liveAllocations();
  if (leaks !== 0n) {
    throw new Error(`tsukuyomi.wasm leaked allocations: ${leaks}`);
  }
  if (!fs.existsSync(outC)) {
    throw new Error("tsukuyomi.wasm did not emit out.c");
  }

  const binPath = path.join(tmpDir, "wasm_selfhost_demo");
  const cc = spawnSync(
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
    { encoding: "utf8" },
  );
  if (cc.status !== 0) {
    throw new Error(`clang failed on tsukuyomi.wasm-emitted C:\n${cc.stderr}`);
  }
  const run = spawnSync(binPath, [], { encoding: "utf8" });
  if (run.status !== 0 || !run.stdout.includes("WASM_SELFHOST=42")) {
    throw new Error(`unexpected run output: code=${run.status} stdout=${run.stdout} stderr=${run.stderr}`);
  }
  if (run.stderr.includes("PERCEUS RC LEAK")) {
    throw new Error(`Perceus RC leak in compiled binary:\n${run.stderr}`);
  }
  console.log("PASS: tsukuyomi.wasm compiled & executed multi-package project with liveAllocations() === 0n");
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
