import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import * as os from "node:os";

const repoRoot = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");
const tkyBin = path.join(repoRoot, "_build/bin/tky");
const rtInc = path.join(repoRoot, "crates/tky-runtime/csrc");
const rtLib = path.join(repoRoot, "target/release/libtky_rt.a");

function makeTmpProject(name, files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), `tky-e2e-${name}-`));
  for (const [rel, content] of Object.entries(files)) {
    const p = path.join(dir, rel);
    fs.mkdirSync(path.dirname(p), { recursive: true });
    fs.writeFileSync(p, content);
  }
  return dir;
}

function runTky(args) {
  return spawnSync(tkyBin, args, { encoding: "utf8" });
}

// 1. C host test linking advanced_demo_abi.h + libadvanced_demo.a
{
  const build = runTky(["build", "--emit-header", path.join(repoRoot, "examples/advanced_demo")]);
  if (build.status !== 0) {
    throw new Error(`advanced_demo --emit-header failed:\n${build.stdout}\n${build.stderr}`);
  }
  const cDir = path.join(repoRoot, "examples/advanced_demo/_build/c");
  const hostDir = fs.mkdtempSync(path.join(os.tmpdir(), "tky-c-host-"));
  try {
    const hostC = path.join(hostDir, "host.c");
    const hostBin = path.join(hostDir, "host");
    fs.writeFileSync(
      hostC,
      [
        '#include "advanced_demo_abi.h"',
        "#include <stdio.h>",
        "int main(void) {",
        "  TkyFiberCtx ctx = {0};",
        "  ctx.reductions = 10000;",
        "  TkyEnv env = {0};",
        "  TkyOutcome out = {0};",
        "  TkyStatus st = tky_export_debitBalance(&ctx, &env, tky_int(100), tky_int(40), &out);",
        "  if (st != TKY_DONE_OK || out.value.i64 != 60) { fprintf(stderr, \"bad debit: %lld\\n\", (long long)out.value.i64); return 1; }",
        "  tky_release(out.value);",
        "  if (tky_live_allocations() != 0) { fprintf(stderr, \"PERCEUS RC LEAK: %lld\\n\", (long long)tky_live_allocations()); return 1; }",
        "  printf(\"C_HOST_OK=60\\n\");",
        "  return 0;",
        "}",
        "",
      ].join("\n"),
    );
    const cc = spawnSync(
      "/usr/bin/clang",
      [
        "-std=c11",
        "-O2",
        "-I",
        rtInc,
        "-I",
        cDir,
        hostC,
        path.join(cDir, "libadvanced_demo.a"),
        path.join(repoRoot, "examples/advanced_demo/rust_helper/target/release/librust_helper.a"),
        rtLib,
        "-lpthread",
        "-o",
        hostBin,
      ],
      { encoding: "utf8" },
    );
    if (cc.status !== 0) throw new Error(`C host compile failed:\n${cc.stderr}`);
    const run = spawnSync(hostBin, [], { encoding: "utf8" });
    if (run.status !== 0 || !run.stdout.includes("C_HOST_OK=60")) {
      throw new Error(`C host run failed: ${run.stdout}\n${run.stderr}`);
    }
    if (run.stderr.includes("PERCEUS RC LEAK")) throw new Error(`C host RC leak:\n${run.stderr}`);
    console.log("PASS: advanced_demo --emit-header + C host test");
  } finally {
    fs.rmSync(hostDir, { recursive: true, force: true });
  }
}

// 2. Minimal pure Wasm zero-unused-code check & MIR DCE check
{
  const dir = makeTmpProject("minwasm", {
    "tky.mod": 'module "minwasm"\nversion "0.1.0"\n',
    "tky.pkg": "is_main true\n",
    "main.tky": 'pub fn add : Int -> Int -> Int\npub fn add a b = a + b\npub fn main () = @io.println (@int.toString (add 20 22))\n',
  });
  try {
    const bw = runTky(["build", "--target", "wasm", dir]);
    if (bw.status !== 0) throw new Error(`minwasm build failed:\n${bw.stderr}`);
    const mjs = fs.readFileSync(path.join(dir, "_build/wasm/minwasm.mjs"), "utf8");
    const dts = fs.readFileSync(path.join(dir, "_build/wasm/minwasm.d.ts"), "utf8");
    for (const forbidden of ["import * as nodeFs", "child_process", "SlabView", "TKY_OBJ_ERROR", "fs_read_file", "proc_run", "io_read_line", "fs_write_buf", "fs_write_buffer"]) {
      if (mjs.includes(forbidden)) {
        throw new Error(`minimal pure Wasm wrapper should not contain unused \`${forbidden}\``);
      }
    }
    for (const badTs of ["readonly ", "Readonly<", "Layer.merge(", "Layer.mergeAll("]) {
      if (mjs.includes(badTs) || dts.includes(badTs)) {
        throw new Error(`generated JS/TS wrapper must not contain \`${badTs}\``);
      }
    }
    const outC = path.join(dir, "min.c");
    const ec = runTky(["emit-c", dir, outC]);
    if (ec.status !== 0) throw new Error(`minwasm emit-c failed:\n${ec.stderr}`);
    const cSrc = fs.readFileSync(outC, "utf8");
    if (cSrc.includes("std__option") || cSrc.includes("std__result")) {
      throw new Error("MIR DCE failed: unused std packages were emitted into C");
    }
    console.log("PASS: minimal pure Wasm zero-unused-code & MIR DCE check");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

// 3. Negative diagnostics checks
const negativeCases = [
  {
    name: "pub opacity",
    cmd: "check",
    expect: "opaque",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "a/tky.pkg": "is_main false\n",
      "a/a.tky": "pub record Secret { x : Int }\n",
      "b/tky.pkg": 'is_main true\nimport {\n  "neg/a" as @a\n}\n',
      "b/b.tky": "pub fn main () =\n  let _ = @a.Secret { x = 1 }\n  ()\n",
    },
  },
  {
    name: "unhandled error",
    cmd: "check",
    expect: "unhandled error",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "tky.pkg": "is_main true\n",
      "main.tky": "pub error Boom { code : Int }\npub fn f : Int -> Int ! [Boom]\npub fn f x = raise (Boom { code = x })\npub fn bad : Int -> Int ! Never\npub fn bad x = f x\npub fn main () =\n  let _ = bad 1\n  ()\n",
    },
  },
  {
    name: "missing capability",
    cmd: "check",
    expect: "capability",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "tky.pkg": "is_main true\n",
      "main.tky": 'pub fn pureFn : Int -> Unit ! Never\npub fn pureFn x = @io.println (@int.toString x)\npub fn main () = pureFn 1\n',
    },
  },
  {
    name: "unused binding",
    cmd: "check",
    expect: "unused",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "tky.pkg": "is_main true\n",
      "main.tky": "pub fn main () =\n  let unusedVar = 123\n  ()\n",
    },
  },
  {
    name: "unused import",
    cmd: "check",
    expect: "unused",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "a/tky.pkg": "is_main false\n",
      "a/a.tky": "pub fn helper : Int -> Int\npub fn helper x = x\n",
      "b/tky.pkg": 'is_main true\nimport {\n  "neg/a" as @a\n}\n',
      "b/b.tky": "pub fn main () = ()\n",
    },
  },
  {
    name: "POPL 2024 multishot linearity",
    cmd: "check",
    expect: "multishot",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "tky.pkg": "is_main true\n",
      "main.tky": [
        "pub multishot capability Choice {",
        "  flip : Unit -> Bool",
        "}",
        "pub fn badLinear : Unit -> Int ! Never with { Choice }",
        "pub fn badLinear () =",
        "  let r = @ref.new 0",
        "  let b = Choice.flip ()",
        "  if b then @ref.inc r else @ref.get r",
        "pub fn main () =",
        "  let _ =",
        "    handle badLinear () with",
        "      | Choice.flip _ k -> k true + k false",
        "  ()",
        "",
      ].join("\n"),
    },
  },
  {
    name: "buggy contract counterexample",
    cmd: "prove",
    expect: "COUNTEREXAMPLE",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "tky.pkg": "is_main true\n",
      "main.tky": [
        "pub fn buggyDebit : Int -> Int -> Int",
        "  requires balance >= amount and amount > 0",
        "  ensures \\next -> next >= 0 and next < balance",
        "pub fn buggyDebit balance amount = balance + amount",
        "pub fn main () =",
        "  let _ = buggyDebit 10 5",
        "  ()",
        "",
      ].join("\n"),
    },
  },
  {
    name: "deprecated Vec type rejected",
    cmd: "check",
    expect: "removed",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "tky.pkg": "is_main true\n",
      "main.tky": "pub fn f : Vec Int -> Int\npub fn f _ = 0\npub fn main () = ()\n",
    },
  },
  {
    name: "deprecated Buf type rejected",
    cmd: "check",
    expect: "unknown type",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "tky.pkg": "is_main true\n",
      "main.tky": "pub fn f : Buf -> Int\npub fn f _ = 0\npub fn main () = ()\n",
    },
  },
  {
    name: "deprecated 1-arg Map type rejected",
    cmd: "check",
    expect: "2 type arguments",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "tky.pkg": "is_main true\n",
      "main.tky": "pub fn f : Map Int -> Int\npub fn f _ = 0\npub fn main () = ()\n",
    },
  },
  {
    name: "immutable Map set return type mismatch rejected",
    cmd: "check",
    expect: "type mismatch",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "tky.pkg": "is_main true\n",
      "main.tky": 'pub fn bad : Map String Int -> Unit\npub fn bad m = @map.set m "k" 1\npub fn main () = ()\n',
    },
  },
  {
    name: "buggy flow rejection",
    cmd: "prove",
    expect: "FAILED",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "tky.pkg": "is_main true\n",
      "main.tky": [
        "pub(all) type OrderStatus = Pending | Paid | Cancelled",
        "pub flow BuggyOrder over OrderStatus =",
        "  init Pending",
        "  step pay : Pending -> Paid",
        "  step cancel : Pending -> Cancelled",
        "  step badCancel : Paid -> Cancelled",
        "  terminal Paid, Cancelled",
        '  invariant "paid_never_cancels" = not (canTransition Paid Cancelled)',
        "pub fn main () = ()",
        "",
      ].join("\n"),
    },
  },
];

for (const tc of negativeCases) {
  const dir = makeTmpProject("neg", tc.files);
  try {
    const res = runTky([tc.cmd, dir]);
    const combined = `${res.stdout}\n${res.stderr}`;
    if (res.status === 0) {
      throw new Error(`negative test '${tc.name}' unexpectedly succeeded!\n${combined}`);
    }
    if (!combined.toLowerCase().includes(tc.expect.toLowerCase())) {
      throw new Error(`negative test '${tc.name}' missing expected '${tc.expect}':\n${combined}`);
    }
    console.log(`PASS: negative diagnostic (${tc.name})`);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

// 4. Cross-backend (C11, Cranelift, Wasm) COW reuse + persistence + 0-leak E2E check
{
  const dir = makeTmpProject("colcow", {
    "tky.mod": 'module "colcow"\nversion "0.1.0"\n',
    "tky.pkg": "is_main true\n",
    "main.tky": [
      "pub fn main () =",
      "  let c0 = @rt.cowReuses ()",
      "  let a0 : Array Int = @array.empty ()",
      "  let a1 = @array.push a0 10",
      "  let a2 = @array.push a1 20",
      "  let a3 = @array.set a2 0 99",
      "  let c1 = @rt.cowReuses ()",
      "  let _ = @test.assertTrue (c1 >= c0 + 3)",
      "  let aShared1 = @array.push a3 30",
      "  let aShared2 = @array.push a3 40",
      "  let _ = @test.assertEq (@array.len a3) 2",
      "  let _ = @test.assertEq (@array.len aShared1) 3",
      "  let _ = @test.assertEq (@array.len aShared2) 3",
      "  let m0 : Map Int String = @map.empty ()",
      "  let m1 = @map.set m0 1 \"one\"",
      "  let m2 = @map.set m1 2 \"two\"",
      "  let m3 = @map.remove m2 1",
      "  let c2 = @rt.cowReuses ()",
      "  let _ = @test.assertTrue (c2 >= c1 + 3)",
      "  let _ = @test.assertEq (@map.len m3) 1",
      "  let _ = @test.assertEq (@map.getOr m3 2 \"\") \"two\"",
      "  let s0 : Set Bool = @set.empty ()",
      "  let s1 = @set.add s0 true",
      "  let s2 = @set.add s1 false",
      "  let c3 = @rt.cowReuses ()",
      "  let _ = @test.assertTrue (c3 >= c2 + 2)",
      "  let _ = @test.assertEq (@set.len s2) 2",
      "  @io.println (\"COL_COW_OK reuses=\" ++ @int.toString (c3 - c0))",
      "",
    ].join("\n"),
  });
  fs.symlinkSync(path.join(repoRoot, "node_modules"), path.join(dir, "node_modules"));
  try {
    for (const [label, args] of [
      ["C11", ["run", dir]],
      ["Cranelift", ["run", "--backend", "cranelift", dir]],
    ]) {
      const r = runTky(args);
      if (r.status !== 0 || !r.stdout.includes("COL_COW_OK reuses=") || r.stderr.includes("PERCEUS RC LEAK")) {
        throw new Error(`${label} collection COW E2E failed:\n${r.stdout}\n${r.stderr}`);
      }
      console.log(`PASS: collection COW reuse E2E (${label}: ${r.stdout.trim()})`);
    }
    const bw = runTky(["build", "--target", "wasm", dir]);
    if (bw.status !== 0) throw new Error(`Wasm collection COW build failed:\n${bw.stderr}`);
    const mjsPath = path.join(dir, "_build/wasm/colcow.mjs");
    const mod = await import(`file://${mjsPath}`);
    const inst = await mod.loadModule();
    await inst.runMain();
    if (inst.liveAllocations() !== 0n) {
      throw new Error(`Wasm collection COW E2E leaked ${inst.liveAllocations()} allocations`);
    }
    console.log("PASS: collection COW reuse E2E (Wasm, liveAllocations=0n)");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}
