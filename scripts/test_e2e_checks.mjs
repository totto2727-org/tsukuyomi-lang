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

// 5. Schema negative diagnostics checks
const schemaNegativeCases = [
  {
    name: "schema _tag collision on flattened record",
    cmd: "check",
    expect: "_tag",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "tky.pkg": "is_main true\n",
      "main.tky": [
        "pub(all) record BadPayload { _tag : String, msg : String } deriving (Schema)",
        "pub(all) type BadAdt = Bad BadPayload deriving (Schema)",
        "pub fn main () = ()",
        "",
      ].join("\n"),
    },
  },
  {
    name: "schema pub record remains opaque externally",
    cmd: "check",
    expect: "opaque",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "a/tky.pkg": "is_main false\n",
      "a/a.tky": "pub record Secret { x : Int } deriving (Schema)\n",
      "b/tky.pkg": 'is_main true\nimport {\n  "neg/a" as @a\n}\n',
      "b/b.tky": "pub fn main () =\n  let _ = @a.Secret { x = 1 }\n  ()\n",
    },
  },
  {
    name: "schema unknown deriving trait",
    cmd: "check",
    expect: "unknown deriving trait",
    files: {
      "tky.mod": 'module "neg"\nversion "0.1.0"\n',
      "tky.pkg": "is_main true\n",
      "main.tky": [
        "pub(all) record UnknownDerive { x : Int } deriving (Bogus)",
        "pub fn main () = ()",
        "",
      ].join("\n"),
    },
  },
];

for (const tc of schemaNegativeCases) {
  const dir = makeTmpProject("schema-neg", tc.files);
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

// 6. Cross-backend schema_demo E2E + generated .d.ts assertions
{
  const schemaDemoDir = path.join(repoRoot, "examples/schema_demo");
  for (const [label, args] of [
    ["C11", ["run", schemaDemoDir]],
    ["Cranelift", ["run", "--backend", "cranelift", schemaDemoDir]],
  ]) {
    const r = runTky(args);
    if (r.status !== 0 || !r.stdout.includes("SCHEMA_DEMO_OK") || r.stderr.includes("PERCEUS RC LEAK")) {
      throw new Error(`${label} schema_demo E2E failed:\n${r.stdout}\n${r.stderr}`);
    }
    console.log(`PASS: schema_demo E2E (${label})`);
  }
  const bw = runTky(["build", "--target", "wasm", schemaDemoDir]);
  if (bw.status !== 0) {
    throw new Error(`Wasm schema_demo build failed:\n${bw.stdout}\n${bw.stderr}`);
  }
  const mjsPath = path.join(schemaDemoDir, "_build/wasm/schema_demo.mjs");
  const dtsPath = path.join(schemaDemoDir, "_build/wasm/schema_demo.d.ts");
  const runWasm = spawnSync(process.execPath, [mjsPath], { encoding: "utf8" });
  if (runWasm.status !== 0 || !runWasm.stdout.includes("SCHEMA_DEMO_OK") || runWasm.stderr.includes("PERCEUS RC LEAK")) {
    throw new Error(`Wasm schema_demo CLI run failed:\n${runWasm.stdout}\n${runWasm.stderr}`);
  }
  const mod = await import(`file://${mjsPath}`);
  const inst = await mod.loadModule();
  await inst.runMain();
  if (inst.liveAllocations() !== 0n) {
    throw new Error(`Wasm schema_demo E2E leaked ${inst.liveAllocations()} allocations`);
  }
  console.log("PASS: schema_demo E2E (Wasm, liveAllocations=0n)");

  const mjs = fs.readFileSync(mjsPath, "utf8");
  const dts = fs.readFileSync(dtsPath, "utf8");
  if (!dts.includes('export type Role = "Admin" | "Member" | "Guest";')) {
    throw new Error(`schema_demo.d.ts missing expected Role union:\n${dts}`);
  }
  if (!dts.includes("export type Review =")) {
    throw new Error(`schema_demo.d.ts missing expected Review union:\n${dts}`);
  }
  for (const snippet of [
    '_tag: "Approved"',
    '_tag: "ChangesRequested"',
    '_tag: "Escalated"',
    "value: number",
    '_tag: "Point"',
    "values: [number, number]",
  ]) {
    if (!dts.includes(snippet)) {
      throw new Error(`schema_demo.d.ts missing Review snippet \`${snippet}\`:\n${dts}`);
    }
  }
  const patchMatch = dts.match(/export interface PatchUser \{([\s\S]*?)\}/);
  if (!patchMatch) {
    throw new Error(`schema_demo.d.ts missing PatchUser interface:\n${dts}`);
  }
  const patchBody = patchMatch[1];
  for (const fieldSnippet of [
    "tag?: string;",
    "deletedAt: string | null;",
    "bio?: string | null;",
    "nickname?: string | null;",
  ]) {
    if (!patchBody.includes(fieldSnippet)) {
      throw new Error(`schema_demo.d.ts PatchUser missing \`${fieldSnippet}\`:\n${patchBody}`);
    }
  }
  for (const badTs of ["readonly ", "Readonly<", "Layer.merge(", "Layer.mergeAll("]) {
    if (mjs.includes(badTs) || dts.includes(badTs)) {
      throw new Error(`schema_demo generated JS/TS wrapper must not contain \`${badTs}\``);
    }
  }
  console.log("PASS: schema_demo generated .d.ts assertions");
}

// 7. Content-hashed incremental build cache verification
{
  const schemaDemoDir = path.join(repoRoot, "examples/schema_demo");
  const cacheTmp = fs.mkdtempSync(path.join(os.tmpdir(), "tky-e2e-cache-"));
  const runBuildStats = (args) => {
    const res = spawnSync(tkyBin, args, {
      encoding: "utf8",
      env: { ...process.env, TKY_BIN: tkyBin },
    });
    if (res.status !== 0) {
      throw new Error(`tky ${args.join(" ")} failed:\n${res.stdout}\n${res.stderr}`);
    }
    const line = res.stdout.trim();
    try {
      return JSON.parse(line);
    } catch (err) {
      throw new Error(`failed to parse --build-stats JSON from \`tky ${args.join(" ")}\`: ${line}\n${err}`);
    }
  };
  const assertBool = (cond, msg, stats) => {
    if (!cond) {
      throw new Error(`build cache assertion failed: ${msg}\nstats=${JSON.stringify(stats)}`);
    }
  };

  try {
    fs.cpSync(schemaDemoDir, cacheTmp, {
      recursive: true,
      filter: (src) => path.basename(src) !== "_build",
    });

    // C11 cold build
    const cCold = runBuildStats(["build", "--build-stats", cacheTmp]);
    assertBool(cCold.packages_total >= 2, "C11 cold packages_total >= 2", cCold);
    assertBool(cCold.packages_cached === 0, "C11 cold packages_cached === 0", cCold);
    assertBool(cCold.packages_rebuilt === cCold.packages_total, "C11 cold packages_rebuilt === total", cCold);
    assertBool(cCold.cache_hit_rate === 0, "C11 cold cache_hit_rate === 0", cCold);
    assertBool(cCold.cache_files > 0, "C11 cold cache_files > 0", cCold);
    assertBool(cCold.cache_bytes > 0, "C11 cold cache_bytes > 0", cCold);
    assertBool(cCold.codegen_skipped === false, "C11 cold codegen_skipped === false", cCold);
    assertBool(cCold.link_skipped === false, "C11 cold link_skipped === false", cCold);
    assertBool(typeof cCold.elapsed_ms === "number", "C11 cold elapsed_ms is number", cCold);

    // 1-leaf-package edit
    fs.appendFileSync(path.join(cacheTmp, "app/main.tky"), "\n-- touch\n");
    const cLeaf = runBuildStats(["build", "--build-stats", cacheTmp]);
    assertBool(cLeaf.packages_cached === cLeaf.packages_total - 1, "C11 leaf packages_cached === total - 1", cLeaf);
    assertBool(cLeaf.packages_rebuilt === 1, "C11 leaf packages_rebuilt === 1", cLeaf);
    assertBool(cLeaf.cache_hit_rate > 0 && cLeaf.cache_hit_rate < 1, "C11 leaf 0 < cache_hit_rate < 1", cLeaf);
    assertBool(cLeaf.codegen_skipped === false, "C11 leaf codegen_skipped === false", cLeaf);
    assertBool(cLeaf.link_skipped === false, "C11 leaf link_skipped === false", cLeaf);

    // 100% cache hit
    const cHit = runBuildStats(["build", "--build-stats", cacheTmp]);
    assertBool(cHit.packages_cached === cHit.packages_total, "C11 hit packages_cached === total", cHit);
    assertBool(cHit.packages_rebuilt === 0, "C11 hit packages_rebuilt === 0", cHit);
    assertBool(cHit.cache_hit_rate === 1, "C11 hit cache_hit_rate === 1", cHit);
    assertBool(cHit.codegen_skipped === true, "C11 hit codegen_skipped === true", cHit);
    assertBool(cHit.link_skipped === true, "C11 hit link_skipped === true", cHit);

    // --no-cache
    const cNoCache = runBuildStats(["build", "--no-cache", "--build-stats", cacheTmp]);
    assertBool(cNoCache.packages_cached === 0, "C11 --no-cache packages_cached === 0", cNoCache);
    assertBool(cNoCache.packages_rebuilt === cNoCache.packages_total, "C11 --no-cache packages_rebuilt === total", cNoCache);
    assertBool(cNoCache.cache_hit_rate === 0, "C11 --no-cache cache_hit_rate === 0", cNoCache);
    assertBool(cNoCache.codegen_skipped === false, "C11 --no-cache codegen_skipped === false", cNoCache);
    assertBool(cNoCache.link_skipped === false, "C11 --no-cache link_skipped === false", cNoCache);

    // Wasm cold -> hit
    const wCold = runBuildStats(["build", "--target", "wasm", "--build-stats", cacheTmp]);
    assertBool(wCold.codegen_skipped === false && wCold.link_skipped === false, "Wasm cold skips are false", wCold);
    const wHit = runBuildStats(["build", "--target", "wasm", "--build-stats", cacheTmp]);
    assertBool(
      wHit.codegen_skipped === true && wHit.link_skipped === true && wHit.cache_hit_rate === 1,
      "Wasm hit skips are true and hit_rate === 1",
      wHit,
    );

    // Cranelift cold -> hit
    const clCold = runBuildStats(["build", "--backend", "cranelift", "--build-stats", cacheTmp]);
    assertBool(clCold.codegen_skipped === false && clCold.link_skipped === false, "Cranelift cold skips are false", clCold);
    const clHit = runBuildStats(["build", "--backend", "cranelift", "--build-stats", cacheTmp]);
    assertBool(
      clHit.codegen_skipped === true && clHit.link_skipped === true && clHit.cache_hit_rate === 1,
      "Cranelift hit skips are true and hit_rate === 1",
      clHit,
    );

    console.log("PASS: content-hashed incremental build cache verification (C11, Wasm, Cranelift)");
  } finally {
    fs.rmSync(cacheTmp, { recursive: true, force: true });
  }
}
