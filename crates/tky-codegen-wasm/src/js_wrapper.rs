//! Generates V8 JSPI + real Effect TS (`effect@4.1.5`) ESM wrapper (`<module>.mjs`)
//! and TypeScript declaration file (`<module>.d.ts`) alongside `<module>.wasm`.

use crate::runtime_stdlib::detect_stdlib_features;
use std::collections::BTreeSet;
use std::fmt::Write as _;
use tky_mir::{sanitize_ident, BuiltinOp, ForeignTy, MirProgram, MirStmt};
use tky_syntax::ast::Visibility;
use tky_types::{CapId, CheckedWorkspace, Ty};

struct WrapperFeatures {
    has_user_caps: bool,
    has_user_errors: bool,
    needs_generic_error: bool,
    has_errors: bool,
    uses_slab: bool,
    uses_stdio: bool,
    uses_fs: bool,
    uses_env: bool,
    uses_proc: bool,
    uses_fiber_race: bool,
    uses_clock_timeout: bool,
    uses_sync: bool,
}

impl WrapperFeatures {
    fn detect(program: &MirProgram, ws: Option<&CheckedWorkspace>) -> Self {
        let stdlib = detect_stdlib_features(program);
        let has_user_caps = ws
            .map(|w| w.packages.iter().any(|p| !p.capabilities.is_empty()))
            .unwrap_or(false);
        let has_user_errors = ws
            .map(|w| w.packages.iter().any(|p| !p.errors.is_empty()))
            .unwrap_or(false);
        let has_refinements = ws
            .map(|w| w.packages.iter().any(|p| !p.refinements.is_empty()))
            .unwrap_or(false);
        let needs_generic_error = ws.is_none();
        let has_errors = has_user_errors
            || has_refinements
            || needs_generic_error
            || stdlib.uses_stdio
            || stdlib.uses_fs
            || stdlib.uses_proc
            || stdlib.uses_clock_timeout;
        let uses_slab = ws.is_none() || workspace_uses_slab(ws) || mir_uses_slab(program);
        Self {
            has_user_caps,
            has_user_errors,
            needs_generic_error,
            has_errors,
            uses_slab,
            uses_stdio: stdlib.uses_stdio,
            uses_fs: stdlib.uses_fs,
            uses_env: stdlib.uses_env,
            uses_proc: stdlib.uses_proc,
            uses_fiber_race: stdlib.uses_fiber_race,
            uses_clock_timeout: stdlib.uses_clock_timeout,
            uses_sync: stdlib.uses_sync,
        }
    }
}

fn ty_contains_slab(ty: &Ty) -> bool {
    match ty {
        Ty::Slab(_) => true,
        Ty::List(inner) | Ty::Fiber(inner, _) | Ty::Refined(_, inner) => {
            ty_contains_slab(inner)
        }
        Ty::Tuple(elems) => elems.iter().any(ty_contains_slab),
        Ty::Fn { params, ret, .. } => params.iter().any(ty_contains_slab) || ty_contains_slab(ret),
        _ => false,
    }
}

fn workspace_uses_slab(ws: Option<&CheckedWorkspace>) -> bool {
    let Some(ws) = ws else {
        return true;
    };
    ws.packages.iter().any(|pkg| {
        pkg.functions.values().any(|f| {
            f.params.iter().any(|(_, t)| ty_contains_slab(t)) || ty_contains_slab(&f.ret)
        }) || pkg
            .records
            .values()
            .any(|r| r.fields.iter().any(|(_, t)| ty_contains_slab(t)))
            || pkg
                .adts
                .values()
                .any(|a| a.variants.iter().any(|v| v.fields.iter().any(ty_contains_slab)))
            || pkg
                .errors
                .values()
                .any(|e| e.fields.iter().any(|(_, t)| ty_contains_slab(t)))
            || pkg
                .capabilities
                .values()
                .any(|c| c.ops.iter().any(|(_, t)| ty_contains_slab(t)))
    })
}

fn stmts_use_slab(stmts: &[MirStmt]) -> bool {
    stmts.iter().any(|s| match s {
        MirStmt::CallBuiltin {
            builtin: BuiltinOp::SlabFromList | BuiltinOp::SlabLen | BuiltinOp::SlabGet,
            ..
        } => true,
        MirStmt::CallForeign { args, ret, .. } => {
            *ret == ForeignTy::SlabInt || args.iter().any(|(_, t)| *t == ForeignTy::SlabInt)
        }
        MirStmt::WithLayerEnv { body, .. } => stmts_use_slab(body),
        MirStmt::If {
            then_body,
            else_body,
            ..
        } => stmts_use_slab(then_body) || stmts_use_slab(else_body),
        MirStmt::Catch { try_body, arms, .. } => {
            stmts_use_slab(try_body) || arms.iter().any(|a| stmts_use_slab(&a.body))
        }
        MirStmt::Match { arms, .. } => arms.iter().any(|a| stmts_use_slab(&a.body)),
        _ => false,
    })
}

fn mir_uses_slab(program: &MirProgram) -> bool {
    program
        .foreign_decls
        .iter()
        .any(|f| f.ret == ForeignTy::SlabInt || f.params.contains(&ForeignTy::SlabInt))
        || program.functions.iter().any(|f| stmts_use_slab(&f.body))
        || program.closures.iter().any(|c| stmts_use_slab(&c.body))
}

pub fn generate_js_and_dts(
    program: &MirProgram,
    ws: Option<&CheckedWorkspace>,
    wasm_filename: &str,
) -> (String, String) {
    let feat = WrapperFeatures::detect(program, ws);
    let error_meta_decl_js = if feat.has_user_errors {
        format!("const ERROR_META = {};\n", build_error_meta_js(ws))
    } else {
        String::new()
    };
    let error_classes_js = if feat.has_user_errors {
        build_error_classes_js(ws)
    } else {
        String::new()
    };
    let cap_meta_decl_js = if feat.has_user_caps {
        format!("const CAP_META = {};\n", build_cap_meta_js(ws))
    } else {
        String::new()
    };
    let cap_exports_js = if feat.has_user_caps {
        build_cap_exports_js(ws)
    } else {
        String::new()
    };
    let cap_map_entries_js = build_cap_map_entries_js(ws);
    let fn_exports_js = build_fn_exports_js(program, ws);

    let has_data = feat.has_user_errors || feat.needs_generic_error;

    let mut mjs_imports = Vec::new();
    if feat.has_user_caps {
        mjs_imports.push("Context");
    }
    if has_data {
        mjs_imports.push("Data");
    }
    mjs_imports.push("Effect");
    let mjs_effect_imports = mjs_imports.join(", ");

    let slab_const_js = if feat.uses_slab {
        "const TKY_OBJ_SLAB = 7;\n"
    } else {
        ""
    };
    let error_const_js = if feat.has_errors {
        "const TKY_OBJ_ERROR = 8;\n"
    } else {
        ""
    };

    let generic_error_decl_js = if feat.needs_generic_error {
        "export class TkyTaggedError extends Data.TaggedError(\"TkyTaggedError\") {}\n\n"
    } else {
        ""
    };

    let slab_class_js = if feat.uses_slab {
        r#"/**
 * Zero-copy IBSL v1 Slab view directly over Wasm linear memory (64-byte aligned header).
 * Layout: [0..24] TkyObjHeader+pad, [24..28] "IBSL", [28..32] version=1,
 *         [32..40] len (u64), [40..48] elem_size=8 (u64), [48..64] pad, [64..] Int64 payload.
 */
export class SlabView {
  constructor(rt, ptr, owned = true) {
    this._rt = rt;
    this.ptr = ptr >>> 0;
    this._owned = owned;
    this._released = false;
  }

  get byteOffset() {
    return this.ptr;
  }

  get dataOffset() {
    return this.ptr + 64;
  }

  get magic() {
    const bytes = new Uint8Array(this._rt.memory.buffer, this.ptr + 24, 4);
    return utf8Dec.decode(bytes);
  }

  get version() {
    return new DataView(this._rt.memory.buffer).getUint32(this.ptr + 28, true);
  }

  get length() {
    return Number(new DataView(this._rt.memory.buffer).getBigUint64(this.ptr + 32, true));
  }

  get elemSize() {
    return Number(new DataView(this._rt.memory.buffer).getBigUint64(this.ptr + 40, true));
  }

  /** Live zero-copy BigInt64Array directly backed by wasm.exports.memory.buffer! */
  get data() {
    return new BigInt64Array(this._rt.memory.buffer, this.ptr + 64, this.length);
  }

  get(index) {
    return this.data[index];
  }

  set(index, value) {
    this.data[index] = BigInt(value);
  }

  toArray() {
    return Array.from(this.data);
  }

  release() {
    if (this._owned && !this._released) {
      this._released = true;
      this._rt.exports.tky_wasm_release(TKY_TAG_OBJ, BigInt(this.ptr));
    }
  }
}

"#
    } else {
        ""
    };

    let decode_slab_js = if feat.uses_slab {
        r#"      if (kind === TKY_OBJ_SLAB) {
        // Retain so SlabView owns its own reference independently of caller release
        rt.exports.tky_wasm_retain(TKY_TAG_OBJ, BigInt(ptr));
        return new SlabView(rt, ptr, true);
      }
"#
    } else {
        ""
    };

    let encode_slab_js = if feat.uses_slab {
        r#"    if (jsVal instanceof SlabView) {
      rt.exports.tky_wasm_retain(TKY_TAG_OBJ, BigInt(jsVal.ptr));
      return { tag: TKY_TAG_OBJ, val: BigInt(jsVal.ptr) };
    }
"#
    } else {
        ""
    };

    let decode_error_js = if !feat.has_errors {
        ""
    } else if feat.has_user_errors {
        r#"      if (kind === TKY_OBJ_ERROR) {
        const meta = ERROR_META[objTag];
        const len = view.getUint32(ptr + 16, true);
        const fields = {};
        for (let i = 0; i < len; i++) {
          const f = readVal(ptr + 24 + i * 16);
          const fname = meta?.fields?.[i] ?? `field_${i}`;
          fields[fname] = decodeVal(f.tag, f.val);
        }
        const ErrClass = ERROR_CLASSES[objTag];
        if (ErrClass) {
          return new ErrClass(fields);
        }
        return Object.assign(new Error(meta?.tag ?? `Error#${objTag}`), { _tag: meta?.tag ?? `Error#${objTag}`, ...fields });
      }
"#
    } else if feat.needs_generic_error {
        r#"      if (kind === TKY_OBJ_ERROR) {
        const len = view.getUint32(ptr + 16, true);
        const fields = {};
        for (let i = 0; i < len; i++) {
          const f = readVal(ptr + 24 + i * 16);
          fields[`field_${i}`] = decodeVal(f.tag, f.val);
        }
        return new TkyTaggedError({ tag: `Error#${objTag}`, ...fields });
      }
"#
    } else {
        r#"      if (kind === TKY_OBJ_ERROR) {
        const len = view.getUint32(ptr + 16, true);
        const fields = {};
        for (let i = 0; i < len; i++) {
          const f = readVal(ptr + 24 + i * 16);
          fields[`field_${i}`] = decodeVal(f.tag, f.val);
        }
        return Object.assign(new Error(`Error#${objTag}`), { _tag: `Error#${objTag}`, ...fields });
      }
"#
    };

    let build_env_js = if feat.has_user_caps {
        r#"  function buildEnvWithCaps(capBindings) {
    const env = rt.exports.tky_wasm_env_new();
    const cleanupFns = [];
    if (Array.isArray(capBindings)) {
      for (const { capName, impl } of capBindings) {
        const meta = CAP_META[capName];
        if (!meta) throw new Error(`Unknown capability in Effect Context: ${capName}`);
        const cbIds = [];
        const opPtrs = [];
        for (const opName of meta.ops) {
          const fn = impl[opName];
          if (typeof fn !== "function") {
            throw new Error(`Missing op "${opName}" in service for capability "${capName}"`);
          }
          const id = rt.nextJsClosureId++;
          rt.jsClosures.set(id, fn);
          cbIds.push(id);
          opPtrs.push(rt.exports.tky_wasm_make_js_closure(id));
        }
        const vtBuf = opPtrs.length > 0 ? rt.exports.tky_wasm_alloc_raw(opPtrs.length * 16, 8) : 0;
        for (let i = 0; i < opPtrs.length; i++) {
          writeVal(vtBuf + i * 16, TKY_TAG_OBJ, BigInt(opPtrs[i]));
        }
        const vtable = rt.exports.tky_wasm_box_new(TKY_OBJ_RECORD, 0, opPtrs.length, vtBuf);
        if (vtBuf) rt.exports.tky_wasm_free_raw(vtBuf);
        for (const p of opPtrs) rt.exports.tky_wasm_release(TKY_TAG_OBJ, BigInt(p));
        const layerObj = rt.exports.tky_wasm_layer_single(meta.capSlot, TKY_TAG_OBJ, BigInt(vtable));
        rt.exports.tky_wasm_release(TKY_TAG_OBJ, BigInt(vtable));
        rt.exports.tky_wasm_env_apply_layer(env, env, TKY_TAG_OBJ, BigInt(layerObj));
        cleanupFns.push(() => {
          rt.exports.tky_wasm_release(TKY_TAG_OBJ, BigInt(layerObj));
          for (const id of cbIds) rt.jsClosures.delete(id);
        });
      }
    }
    return {
      env,
      cleanup() {
        rt.exports.tky_wasm_free_raw(env);
        for (const fn of cleanupFns) fn();
      },
    };
  }"#
    } else {
        r#"  function buildEnvWithCaps(_capBindings) {
    const env = rt.exports.tky_wasm_env_new();
    return {
      env,
      cleanup() {
        rt.exports.tky_wasm_free_raw(env);
      },
    };
  }"#
    };

    let slab_helpers_js = if feat.uses_slab {
        r#"  const slabHelpers = {
    fromBigInts(values) {
      const arr = Array.from(values, (v) => BigInt(v));
      const ptr = rt.exports.tky_wasm_slab_alloc(BigInt(arr.length));
      const view = new BigInt64Array(rt.memory.buffer, ptr + 64, arr.length);
      for (let i = 0; i < arr.length; i++) view[i] = arr[i];
      return new SlabView(rt, ptr, true);
    },
    scopedFromBigInts(values) {
      return Effect.acquireRelease(
        Effect.sync(() => slabHelpers.fromBigInts(values)),
        (slab) => Effect.sync(() => slab.release())
      );
    },
    scoped(effectReturningSlab) {
      return Effect.acquireRelease(
        effectReturningSlab,
        (slab) => Effect.sync(() => slab.release())
      );
    },
  };

"#
    } else {
        ""
    };

    let slab_return_prop_js = if feat.uses_slab {
        "    SlabView: slabHelpers,\n"
    } else {
        ""
    };

    let caps_decl_js = if feat.has_user_caps {
        format!("  const capabilities = {{{cap_map_entries_js}}};\n")
    } else {
        String::new()
    };

    let caps_return_prop_js = if feat.has_user_caps {
        "    capabilities,\n"
    } else {
        ""
    };

    let node_fs_import_js = if feat.uses_fs || feat.uses_stdio {
        "import * as nodeFs from \"node:fs\";\n"
    } else {
        ""
    };
    let node_proc_import_js = if feat.uses_proc {
        "import { spawnSync } from \"node:child_process\";\n"
    } else {
        ""
    };

    let stdlib_host_helpers_js = {
        let mut h = String::new();
        if feat.uses_fs || feat.uses_env || feat.uses_proc || feat.uses_stdio {
            h.push_str(
                r#"  function readWasmStr(ptr, len) {
    return len > 0 ? utf8Dec.decode(new Uint8Array(rt.memory.buffer, ptr >>> 0, len >>> 0)) : "";
  }
"#,
            );
        }
        if feat.uses_fs || feat.uses_proc || feat.uses_stdio {
            h.push_str(
                r#"  function makeIoError(msg, outPtr) {
    const enc = encodeVal(String(msg));
    const fbuf = rt.exports.tky_wasm_alloc_raw(16, 8);
    writeVal(fbuf, enc.tag, enc.val);
    const errPtr = rt.exports.tky_wasm_box_new(TKY_OBJ_ERROR, 900002, 1, fbuf);
    rt.exports.tky_wasm_release(enc.tag, enc.val);
    rt.exports.tky_wasm_free_raw(fbuf);
    writeVal(outPtr, TKY_TAG_OBJ, BigInt(errPtr));
    return TKY_DONE_ERR;
  }
"#,
            );
        }
        if feat.uses_clock_timeout {
            h.push_str(
                r#"  function makeTimeoutError(ms, outPtr) {
    const enc = encodeVal(`operation timed out after ${ms}ms`);
    const fbuf = rt.exports.tky_wasm_alloc_raw(16, 8);
    writeVal(fbuf, enc.tag, enc.val);
    const errPtr = rt.exports.tky_wasm_box_new(TKY_OBJ_ERROR, 900004, 1, fbuf);
    rt.exports.tky_wasm_release(enc.tag, enc.val);
    rt.exports.tky_wasm_free_raw(fbuf);
    writeVal(outPtr, TKY_TAG_OBJ, BigInt(errPtr));
    return TKY_DONE_ERR;
  }
"#,
            );
        }
        if feat.uses_sync {
            h.push_str(
                r#"  const syncDeferreds = new Map();
  const syncQueues = new Map();
  const syncSemaphores = new Map();
  let nextSyncId = 1;
"#,
            );
        }
        h
    };

    let stdlib_host_imports_js = {
        let mut s = String::new();
        if feat.uses_stdio {
            s.push_str(
                r#"      io_print(ptr, len) {
        const s = readWasmStr(ptr, len);
        process.stdout.write(s);
      },
      io_eprintln(ptr, len) {
        const s = readWasmStr(ptr, len);
        process.stderr.write(s + "\n");
      },
      io_read_line(outPtr) {
        try {
          const bytes = [];
          const one = new Uint8Array(1);
          for (;;) {
            const n = nodeFs.readSync(0, one, 0, 1, null);
            if (n <= 0) break;
            bytes.push(one[0]);
            if (one[0] === 10) break;
          }
          const str = bytes.length > 0 ? utf8Dec.decode(new Uint8Array(bytes)) : "";
          const enc = encodeVal(str);
          writeVal(outPtr, enc.tag, enc.val);
          return TKY_DONE_OK;
        } catch (err) {
          return makeIoError(err?.message ?? String(err), outPtr);
        }
      },
      io_read_bytes(nBig, outPtr) {
        try {
          const target = Number(nBig);
          if (target <= 0) {
            const enc = encodeVal("");
            writeVal(outPtr, enc.tag, enc.val);
            return TKY_DONE_OK;
          }
          const buf = new Uint8Array(target);
          let total = 0;
          while (total < target) {
            const got = nodeFs.readSync(0, buf, total, target - total, null);
            if (got <= 0) {
              return makeIoError("unexpected EOF in readBytes", outPtr);
            }
            total += got;
          }
          const enc = encodeVal(utf8Dec.decode(buf));
          writeVal(outPtr, enc.tag, enc.val);
          return TKY_DONE_OK;
        } catch (err) {
          return makeIoError(err?.message ?? String(err), outPtr);
        }
      },
"#,
            );
        }
        if feat.uses_fs {
            s.push_str(
                r#"      fs_read_file(pathPtr, pathLen, outPtr) {
        try {
          const p = readWasmStr(pathPtr, pathLen);
          const data = nodeFs.readFileSync(p, "utf8");
          const enc = encodeVal(data);
          writeVal(outPtr, enc.tag, enc.val);
          return TKY_DONE_OK;
        } catch (err) {
          return makeIoError(err?.message ?? String(err), outPtr);
        }
      },
      fs_write_file(pathPtr, pathLen, dataPtr, dataLen, outPtr) {
        try {
          const p = readWasmStr(pathPtr, pathLen);
          const bytes = dataLen > 0 ? new Uint8Array(rt.memory.buffer, dataPtr >>> 0, dataLen >>> 0) : new Uint8Array(0);
          nodeFs.writeFileSync(p, bytes);
          writeVal(outPtr, TKY_TAG_UNIT, 0n);
          return TKY_DONE_OK;
        } catch (err) {
          return makeIoError(err?.message ?? String(err), outPtr);
        }
      },
      fs_write_buf(pathPtr, pathLen, bufPtr, outPtr) {
        try {
          const p = readWasmStr(pathPtr, pathLen);
          const bp = bufPtr >>> 0;
          const len = bp !== 0 ? dv().getUint32(bp + 16, true) : 0;
          const dataPtr = bp !== 0 ? dv().getUint32(bp + 24, true) : 0;
          const bytes = len > 0 && dataPtr !== 0 ? new Uint8Array(rt.memory.buffer, dataPtr, len) : new Uint8Array(0);
          nodeFs.writeFileSync(p, bytes);
          writeVal(outPtr, TKY_TAG_UNIT, 0n);
          return TKY_DONE_OK;
        } catch (err) {
          return makeIoError(err?.message ?? String(err), outPtr);
        }
      },
      fs_list_dir(pathPtr, pathLen, outPtr) {
        try {
          const p = readWasmStr(pathPtr, pathLen);
          const names = nodeFs.readdirSync(p).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
          const enc = encodeVal(names);
          writeVal(outPtr, enc.tag, enc.val);
          return TKY_DONE_OK;
        } catch (err) {
          return makeIoError(err?.message ?? String(err), outPtr);
        }
      },
      fs_is_dir(pathPtr, pathLen) {
        try {
          const p = readWasmStr(pathPtr, pathLen);
          return nodeFs.statSync(p).isDirectory() ? 1 : 0;
        } catch {
          return 0;
        }
      },
      fs_exists(pathPtr, pathLen) {
        try {
          const p = readWasmStr(pathPtr, pathLen);
          return nodeFs.existsSync(p) ? 1 : 0;
        } catch {
          return 0;
        }
      },
      fs_mkdir_all(pathPtr, pathLen, outPtr) {
        try {
          const p = readWasmStr(pathPtr, pathLen);
          nodeFs.mkdirSync(p, { recursive: true });
          writeVal(outPtr, TKY_TAG_UNIT, 0n);
          return TKY_DONE_OK;
        } catch (err) {
          return makeIoError(err?.message ?? String(err), outPtr);
        }
      },
"#,
            );
        }
        if feat.uses_env {
            s.push_str(
                r#"      env_args() {
        const enc = encodeVal(process.argv.slice(2));
        return Number(enc.val) >>> 0;
      },
      env_get_or(keyPtr, keyLen, defTag, defVal, outPtr) {
        const k = readWasmStr(keyPtr, keyLen);
        const val = process.env[k];
        if (val !== undefined) {
          const enc = encodeVal(val);
          writeVal(outPtr, enc.tag, enc.val);
        } else {
          rt.exports.tky_wasm_retain(defTag, defVal);
          writeVal(outPtr, defTag, defVal);
        }
      },
"#,
            );
        }
        if feat.uses_proc {
            s.push_str(
                r#"      proc_run(progPtr, progLen, argsPtr, outPtr) {
        try {
          const prog = readWasmStr(progPtr, progLen);
          const args = argsPtr !== 0 ? decodeVal(TKY_TAG_OBJ, BigInt(argsPtr >>> 0)) : [];
          const res = spawnSync(prog, Array.isArray(args) ? args.map(String) : [], { stdio: "inherit" });
          if (res.error) {
            return makeIoError(res.error.message ?? String(res.error), outPtr);
          }
          writeVal(outPtr, TKY_TAG_INT, BigInt(res.status ?? 1));
          return TKY_DONE_OK;
        } catch (err) {
          return makeIoError(err?.message ?? String(err), outPtr);
        }
      },
      proc_capture(progPtr, progLen, argsPtr, outPtr) {
        try {
          const prog = readWasmStr(progPtr, progLen);
          const args = argsPtr !== 0 ? decodeVal(TKY_TAG_OBJ, BigInt(argsPtr >>> 0)) : [];
          const res = spawnSync(prog, Array.isArray(args) ? args.map(String) : [], { encoding: "utf8" });
          if (res.error) {
            return makeIoError(res.error.message ?? String(res.error), outPtr);
          }
          const outEnc = encodeVal(res.stdout ?? "");
          const errEnc = encodeVal(res.stderr ?? "");
          const tupBuf = rt.exports.tky_wasm_alloc_raw(48, 8);
          writeVal(tupBuf, TKY_TAG_INT, BigInt(res.status ?? 1));
          writeVal(tupBuf + 16, outEnc.tag, outEnc.val);
          writeVal(tupBuf + 32, errEnc.tag, errEnc.val);
          const tupPtr = rt.exports.tky_wasm_box_new(TKY_OBJ_TUPLE, 0, 3, tupBuf);
          rt.exports.tky_wasm_release(outEnc.tag, outEnc.val);
          rt.exports.tky_wasm_release(errEnc.tag, errEnc.val);
          rt.exports.tky_wasm_free_raw(tupBuf);
          writeVal(outPtr, TKY_TAG_OBJ, BigInt(tupPtr));
          return TKY_DONE_OK;
        } catch (err) {
          return makeIoError(err?.message ?? String(err), outPtr);
        }
      },
"#,
            );
        }
        if feat.uses_fiber_race {
            s.push_str(
                r#"      fiber_race: new WebAssembly.Suspending(async (ctx, env, lTag, lVal, rTag, rVal, outPtr) => {
        const left = spawnChildFiber(env, lTag, lVal);
        const right = spawnChildFiber(env, rTag, rVal);
        let winner = -1;

        const parentState = rt.fiberByCtx.get(ctx);
        const onParentCancel = () => {
          cancelFiberCtx(left.ctx);
          cancelFiberCtx(right.ctx);
        };
        if (parentState?.cancelled || dv().getInt32(ctx + 4, true) !== 0) {
          onParentCancel();
        } else {
          parentState?.cancelFns.add(onParentCancel);
        }

        const leftWrapped = left.promise.then((res) => {
          if (winner < 0) {
            winner = 0;
            cancelFiberCtx(right.ctx);
          }
          return res;
        });
        const rightWrapped = right.promise.then((res) => {
          if (winner < 0) {
            winner = 1;
            cancelFiberCtx(left.ctx);
          }
          return res;
        });

        let lr;
        let rr;
        try {
          [lr, rr] = await Promise.all([leftWrapped, rightWrapped]);
        } finally {
          parentState?.cancelFns.delete(onParentCancel);
        }

        if (winner === 1) {
          rt.exports.tky_wasm_release(lr.val.tag, lr.val.val);
          writeVal(outPtr, rr.val.tag, rr.val.val);
          return rr.status;
        }
        rt.exports.tky_wasm_release(rr.val.tag, rr.val.val);
        writeVal(outPtr, lr.val.tag, lr.val.val);
        return lr.status;
      }),
"#,
            );
        }
        if feat.uses_clock_timeout {
            s.push_str(
                r#"      clock_timeout: new WebAssembly.Suspending(async (ctx, env, msBig, thTag, thVal, outPtr) => {
        const ms = Number(msBig);
        const work = spawnChildFiber(env, thTag, thVal);
        let winner = -1;
        let timer = null;

        const parentState = rt.fiberByCtx.get(ctx);
        const onParentCancel = () => {
          if (timer !== null) {
            clearTimeout(timer);
            timer = null;
          }
          cancelFiberCtx(work.ctx);
        };
        if (parentState?.cancelled || dv().getInt32(ctx + 4, true) !== 0) {
          onParentCancel();
        } else {
          parentState?.cancelFns.add(onParentCancel);
        }

        timer = setTimeout(() => {
          timer = null;
          if (winner < 0) {
            winner = 1;
            cancelFiberCtx(work.ctx);
          }
        }, ms < 0 ? 0 : ms);

        let wr;
        try {
          wr = await work.promise;
          if (winner < 0) {
            winner = 0;
          }
        } finally {
          if (timer !== null) {
            clearTimeout(timer);
            timer = null;
          }
          parentState?.cancelFns.delete(onParentCancel);
        }

        if (winner === 0) {
          writeVal(outPtr, wr.val.tag, wr.val.val);
          return wr.status;
        }
        rt.exports.tky_wasm_release(wr.val.tag, wr.val.val);
        return makeTimeoutError(ms, outPtr);
      }),
"#,
            );
        }
        if feat.uses_sync {
            s.push_str(
                r#"      sync_handle_drop(kind, id) {
        if (kind === 15) {
          const d = syncDeferreds.get(id);
          if (d) {
            syncDeferreds.delete(id);
            if (d.completed) {
              rt.exports.tky_wasm_release(d.val.tag, d.val.val);
            }
          }
        } else if (kind === 16) {
          const q = syncQueues.get(id);
          if (q) {
            syncQueues.delete(id);
            for (const item of q.items) {
              rt.exports.tky_wasm_release(item.tag, item.val);
            }
          }
        } else if (kind === 17) {
          syncSemaphores.delete(id);
        }
      },
      deferred_make() {
        const id = nextSyncId++;
        syncDeferreds.set(id, { completed: false, val: null, waiters: [] });
        return id;
      },
      deferred_succeed(id, valTag, valVal) {
        const d = syncDeferreds.get(id);
        if (!d || d.completed) return 0;
        d.completed = true;
        rt.exports.tky_wasm_retain(valTag, valVal);
        d.val = { tag: valTag, val: valVal };
        const ws = d.waiters;
        d.waiters = [];
        for (const w of ws) w();
        return 1;
      },
      deferred_await: new WebAssembly.Suspending(async (ctx, id, outPtr) => {
        const d = syncDeferreds.get(id);
        if (!d) {
          writeVal(outPtr, TKY_TAG_UNIT, 0n);
          return TKY_DONE_CANCELLED;
        }
        const state = rt.fiberByCtx.get(ctx);
        while (!d.completed) {
          if (state?.cancelled || dv().getInt32(ctx + 4, true) !== 0) {
            writeVal(outPtr, TKY_TAG_UNIT, 0n);
            return TKY_DONE_CANCELLED;
          }
          await new Promise((resolve) => {
            let settled = false;
            const done = () => {
              if (settled) return;
              settled = true;
              state?.cancelFns.delete(onCancel);
              const idx = d.waiters.indexOf(done);
              if (idx >= 0) d.waiters.splice(idx, 1);
              resolve();
            };
            const onCancel = () => done();
            d.waiters.push(done);
            state?.cancelFns.add(onCancel);
          });
        }
        rt.exports.tky_wasm_retain(d.val.tag, d.val.val);
        writeVal(outPtr, d.val.tag, d.val.val);
        return TKY_DONE_OK;
      }),
      queue_bounded(capBig) {
        const id = nextSyncId++;
        const cap = Math.max(1, Number(capBig));
        syncQueues.set(id, { bounded: true, cap, items: [], takeWaiters: [], offerWaiters: [] });
        return id;
      },
      queue_unbounded() {
        const id = nextSyncId++;
        syncQueues.set(id, { bounded: false, cap: 0, items: [], takeWaiters: [], offerWaiters: [] });
        return id;
      },
      queue_offer: new WebAssembly.Suspending(async (ctx, id, valTag, valVal) => {
        const q = syncQueues.get(id);
        if (!q) return TKY_DONE_CANCELLED;
        const state = rt.fiberByCtx.get(ctx);
        while (q.bounded && q.items.length >= q.cap) {
          if (state?.cancelled || dv().getInt32(ctx + 4, true) !== 0) {
            return TKY_DONE_CANCELLED;
          }
          await new Promise((resolve) => {
            let settled = false;
            const done = () => {
              if (settled) return;
              settled = true;
              state?.cancelFns.delete(onCancel);
              const idx = q.offerWaiters.indexOf(done);
              if (idx >= 0) q.offerWaiters.splice(idx, 1);
              resolve();
            };
            const onCancel = () => done();
            q.offerWaiters.push(done);
            state?.cancelFns.add(onCancel);
          });
        }
        rt.exports.tky_wasm_retain(valTag, valVal);
        q.items.push({ tag: valTag, val: valVal });
        const taker = q.takeWaiters.shift();
        if (taker) taker();
        return TKY_DONE_OK;
      }),
      queue_take: new WebAssembly.Suspending(async (ctx, id, outPtr) => {
        const q = syncQueues.get(id);
        if (!q) {
          writeVal(outPtr, TKY_TAG_UNIT, 0n);
          return TKY_DONE_CANCELLED;
        }
        const state = rt.fiberByCtx.get(ctx);
        while (q.items.length === 0) {
          if (state?.cancelled || dv().getInt32(ctx + 4, true) !== 0) {
            writeVal(outPtr, TKY_TAG_UNIT, 0n);
            return TKY_DONE_CANCELLED;
          }
          await new Promise((resolve) => {
            let settled = false;
            const done = () => {
              if (settled) return;
              settled = true;
              state?.cancelFns.delete(onCancel);
              const idx = q.takeWaiters.indexOf(done);
              if (idx >= 0) q.takeWaiters.splice(idx, 1);
              resolve();
            };
            const onCancel = () => done();
            q.takeWaiters.push(done);
            state?.cancelFns.add(onCancel);
          });
        }
        const item = q.items.shift();
        const offerer = q.offerWaiters.shift();
        if (offerer) offerer();
        writeVal(outPtr, item.tag, item.val);
        return TKY_DONE_OK;
      }),
      queue_size(id) {
        const q = syncQueues.get(id);
        return BigInt(q ? q.items.length : 0);
      },
      semaphore_make(permitsBig) {
        const id = nextSyncId++;
        syncSemaphores.set(id, { available: Math.max(0, Number(permitsBig)), waiters: [] });
        return id;
      },
      semaphore_acquire: new WebAssembly.Suspending(async (ctx, id, permitsBig) => {
        const s = syncSemaphores.get(id);
        const need = Number(permitsBig);
        if (!s) return TKY_DONE_CANCELLED;
        const state = rt.fiberByCtx.get(ctx);
        while (s.available < need) {
          if (state?.cancelled || dv().getInt32(ctx + 4, true) !== 0) {
            return TKY_DONE_CANCELLED;
          }
          await new Promise((resolve) => {
            let settled = false;
            const done = () => {
              if (settled) return;
              settled = true;
              state?.cancelFns.delete(onCancel);
              const idx = s.waiters.indexOf(done);
              if (idx >= 0) s.waiters.splice(idx, 1);
              resolve();
            };
            const onCancel = () => done();
            s.waiters.push(done);
            state?.cancelFns.add(onCancel);
          });
        }
        s.available -= need;
        return TKY_DONE_OK;
      }),
      semaphore_release(id, permitsBig) {
        const s = syncSemaphores.get(id);
        if (!s) return;
        s.available += Number(permitsBig);
        const ws = s.waiters;
        s.waiters = [];
        for (const w of ws) w();
      },
"#,
            );
        }
        s
    };

    let mjs = format!(
        r#"// Auto-generated by Tsukuyomi (tky-codegen-wasm) — Zero-LLVM Direct Wasm + V8 JSPI + Effect v4 Runtime
// Requires Node.js v22+ / v26+ with WebAssembly.promising & WebAssembly.Suspending.

import {{ readFile }} from "node:fs/promises";
{node_fs_import_js}{node_proc_import_js}import {{ pathToFileURL }} from "node:url";
import {{ {mjs_effect_imports} }} from "effect";

const TKY_DONE_OK = 0;
const TKY_DONE_ERR = 1;
const TKY_DONE_CANCELLED = 2;

const TKY_TAG_UNIT = 0;
const TKY_TAG_INT = 1;
const TKY_TAG_BOOL = 2;
const TKY_TAG_OBJ = 3;

const TKY_OBJ_STRING = 1;
const TKY_OBJ_RECORD = 2;
const TKY_OBJ_ADT = 3;
const TKY_OBJ_TUPLE = 4;
const TKY_OBJ_LIST = 5;
{slab_const_js}{error_const_js}
{error_meta_decl_js}{cap_meta_decl_js}const ENTRY_FN = {entry_fn:?};

const utf8Dec = new TextDecoder("utf-8");
const utf8Enc = new TextEncoder();

{generic_error_decl_js}{error_classes_js}{cap_exports_js}{slab_class_js}export async function loadModule(wasmBytesOrPath = null) {{
  if (typeof WebAssembly.promising !== "function" || typeof WebAssembly.Suspending !== "function") {{
    throw new Error("V8 JSPI (WebAssembly.promising / WebAssembly.Suspending) is required (Node v22+ / v26+).");
  }}

  const wasmBytes =
    wasmBytesOrPath instanceof Uint8Array || wasmBytesOrPath instanceof ArrayBuffer
      ? wasmBytesOrPath
      : await readFile(wasmBytesOrPath ?? new URL({wasm_filename:?}, import.meta.url));

  const rt = {{
    exports: null,
    memory: null,
    runThunkPromising: null,
    fiberByCtx: new Map(),
    forkedFibers: new Map(),
    nextForkId: 1,
    jsClosures: new Map(),
    nextJsClosureId: 1,
  }};

  const dv = () => new DataView(rt.memory.buffer);
  const u8 = () => new Uint8Array(rt.memory.buffer);

  function readVal(ptr) {{
    const view = dv();
    const tag = view.getUint32(ptr, true);
    const val = view.getBigInt64(ptr + 8, true);
    return {{ tag, val }};
  }}

  function writeVal(ptr, tag, val) {{
    const view = dv();
    view.setUint32(ptr, tag >>> 0, true);
    view.setUint32(ptr + 4, 0, true);
    view.setBigInt64(ptr + 8, BigInt(val), true);
  }}

  function readStringObj(objPtr) {{
    const view = dv();
    const len = view.getUint32(objPtr + 16, true);
    return utf8Dec.decode(new Uint8Array(rt.memory.buffer, objPtr + 20, len));
  }}

  function allocStringObj(str) {{
    const bytes = utf8Enc.encode(String(str));
    const tmp = rt.exports.tky_wasm_alloc_raw(bytes.length || 1, 8);
    if (bytes.length > 0) {{
      u8().set(bytes, tmp);
    }}
    const objPtr = rt.exports.tky_wasm_str_new(tmp, bytes.length);
    rt.exports.tky_wasm_free_raw(tmp);
    return objPtr;
  }}

  function decodeVal(tag, val) {{
    if (tag === TKY_TAG_UNIT) return undefined;
    if (tag === TKY_TAG_INT) return val;
    if (tag === TKY_TAG_BOOL) return val !== 0n;
    if (tag === TKY_TAG_OBJ) {{
      const ptr = Number(val) >>> 0;
      if (ptr === 0) return null;
      const view = dv();
      const kind = view.getUint32(ptr + 8, true);
      const objTag = view.getUint32(ptr + 12, true);
      if (kind === TKY_OBJ_STRING) return readStringObj(ptr);
{decode_slab_js}      if (kind === TKY_OBJ_LIST || kind === TKY_OBJ_TUPLE) {{
        const len = view.getUint32(ptr + 16, true);
        const arr = [];
        for (let i = 0; i < len; i++) {{
          const f = readVal(ptr + 24 + i * 16);
          arr.push(decodeVal(f.tag, f.val));
        }}
        return arr;
      }}
{decode_error_js}      if (kind === TKY_OBJ_RECORD || kind === TKY_OBJ_ADT) {{
        const len = view.getUint32(ptr + 16, true);
        const fields = [];
        for (let i = 0; i < len; i++) {{
          const f = readVal(ptr + 24 + i * 16);
          fields.push(decodeVal(f.tag, f.val));
        }}
        return {{ _kind: kind === TKY_OBJ_ADT ? "Adt" : "Record", _tag: objTag, fields }};
      }}
      return {{ _ptr: ptr, _kind: kind }};
    }}
    return undefined;
  }}

  /** Encode a JS value to an owned Wasm TkyVal (caller must release). */
  function encodeVal(jsVal) {{
    if (jsVal === undefined || jsVal === null) {{
      return {{ tag: TKY_TAG_UNIT, val: 0n }};
    }}
    if (typeof jsVal === "bigint") {{
      return {{ tag: TKY_TAG_INT, val: jsVal }};
    }}
    if (typeof jsVal === "number") {{
      return {{ tag: TKY_TAG_INT, val: BigInt(Math.trunc(jsVal)) }};
    }}
    if (typeof jsVal === "boolean") {{
      return {{ tag: TKY_TAG_BOOL, val: jsVal ? 1n : 0n }};
    }}
    if (typeof jsVal === "string") {{
      const ptr = allocStringObj(jsVal);
      return {{ tag: TKY_TAG_OBJ, val: BigInt(ptr) }};
    }}
{encode_slab_js}    if (Array.isArray(jsVal)) {{
      const encoded = jsVal.map((x) => encodeVal(x));
      const buf = encoded.length > 0 ? rt.exports.tky_wasm_alloc_raw(encoded.length * 16, 8) : 0;
      for (let i = 0; i < encoded.length; i++) {{
        writeVal(buf + i * 16, encoded[i].tag, encoded[i].val);
      }}
      const listPtr = rt.exports.tky_wasm_box_new(TKY_OBJ_LIST, 0, encoded.length, buf);
      for (const e of encoded) rt.exports.tky_wasm_release(e.tag, e.val);
      if (buf) rt.exports.tky_wasm_free_raw(buf);
      return {{ tag: TKY_TAG_OBJ, val: BigInt(listPtr) }};
    }}
    if (typeof jsVal === "object" && typeof jsVal._tag === "number" && Array.isArray(jsVal.fields)) {{
      const kind = jsVal._kind === "Record" ? TKY_OBJ_RECORD : TKY_OBJ_ADT;
      const encoded = jsVal.fields.map((x) => encodeVal(x));
      const buf = encoded.length > 0 ? rt.exports.tky_wasm_alloc_raw(encoded.length * 16, 8) : 0;
      for (let i = 0; i < encoded.length; i++) {{
        writeVal(buf + i * 16, encoded[i].tag, encoded[i].val);
      }}
      const boxPtr = rt.exports.tky_wasm_box_new(kind, jsVal._tag, encoded.length, buf);
      for (const e of encoded) rt.exports.tky_wasm_release(e.tag, e.val);
      if (buf) rt.exports.tky_wasm_free_raw(buf);
      return {{ tag: TKY_TAG_OBJ, val: BigInt(boxPtr) }};
    }}
    throw new Error(`Unsupported JS value for Tsukuyomi Wasm ABI: ${{typeof jsVal}}`);
  }}

  function registerFiberCtx(ctx) {{
    const state = {{ ctx, cancelled: false, cancelFns: new Set() }};
    rt.fiberByCtx.set(ctx, state);
    return state;
  }}

  function unregisterFiberCtx(ctx) {{
    rt.fiberByCtx.delete(ctx);
  }}

  function cancelFiberCtx(ctx) {{
    const state = rt.fiberByCtx.get(ctx);
    if (!state || state.cancelled) return;
    state.cancelled = true;
    dv().setInt32(ctx + 4, 1, true); // ctx->cancelled = 1
    for (const fn of state.cancelFns) {{
      try {{ fn(); }} catch {{ /* ignore */ }}
    }}
    state.cancelFns.clear();
  }}

  function spawnChildFiber(parentEnv, thunkTag, thunkVal) {{
    rt.exports.tky_wasm_retain(thunkTag, thunkVal);
    const childCtx = rt.exports.tky_wasm_fiber_ctx_new();
    const childEnv = rt.exports.tky_wasm_env_clone(parentEnv);
    const childOut = rt.exports.tky_wasm_alloc_raw(16, 8);
    writeVal(childOut, TKY_TAG_UNIT, 0n);
    registerFiberCtx(childCtx);

    const promise = (async () => {{
      try {{
        const status = await rt.runThunkPromising(childCtx, childEnv, thunkTag, thunkVal, childOut);
        const val = readVal(childOut);
        return {{ status, val }};
      }} finally {{
        unregisterFiberCtx(childCtx);
        rt.exports.tky_wasm_free_raw(childOut);
        rt.exports.tky_wasm_env_free(childEnv);
        rt.exports.tky_wasm_fiber_ctx_free(childCtx);
        rt.exports.tky_wasm_release(thunkTag, thunkVal);
      }}
    }})();

    return {{ ctx: childCtx, promise }};
  }}

{stdlib_host_helpers_js}  const imports = {{
    tky_host: {{
      io_println(ptr, len) {{
        const s = len > 0 ? utf8Dec.decode(new Uint8Array(rt.memory.buffer, ptr, len)) : "";
        console.log(s);
      }},
      clock_now_ms() {{
        return BigInt(Math.floor(performance.now()));
      }},
      clock_sleep_ms: new WebAssembly.Suspending((ctx, msBig) => {{
        const state = rt.fiberByCtx.get(ctx);
        if (state?.cancelled || dv().getInt32(ctx + 4, true) !== 0) {{
          return Promise.resolve();
        }}
        const ms = Number(msBig);
        if (ms <= 0) {{
          return new Promise((r) => (typeof setImmediate === "function" ? setImmediate(r) : setTimeout(r, 0)));
        }}
        return new Promise((resolve) => {{
          let settled = false;
          const finish = () => {{
            if (settled) return;
            settled = true;
            state?.cancelFns.delete(onCancel);
            resolve();
          }};
          const timer = setTimeout(finish, ms);
          const onCancel = () => {{
            clearTimeout(timer);
            finish();
          }};
          state?.cancelFns.add(onCancel);
        }});
      }}),
      safepoint_yield: new WebAssembly.Suspending((_ctx) => {{
        return new Promise((r) => (typeof setImmediate === "function" ? setImmediate(r) : setTimeout(r, 0)));
      }}),
      fiber_fork(_ctx, env, thunkTag, thunkVal, outPtr) {{
        const task = spawnChildFiber(env, thunkTag, thunkVal);
        const id = rt.nextForkId++;
        const entry = {{ task, joined: false, result: null }};
        task.promise.then((res) => {{ entry.result = res; }});
        rt.forkedFibers.set(id, entry);
        const handlePtr = rt.exports.tky_wasm_make_fiber_handle(id);
        writeVal(outPtr, TKY_TAG_OBJ, BigInt(handlePtr));
        return TKY_DONE_OK;
      }},
      fiber_join: new WebAssembly.Suspending(async (ctx, _hTag, hVal, outPtr) => {{
        const hPtr = Number(hVal) >>> 0;
        const id = dv().getUint32(hPtr + 16, true);
        const entry = rt.forkedFibers.get(id);
        if (!entry) {{
          writeVal(outPtr, TKY_TAG_UNIT, 0n);
          return TKY_DONE_CANCELLED;
        }}
        const parentState = rt.fiberByCtx.get(ctx);
        const onParentCancel = () => cancelFiberCtx(entry.task.ctx);
        if (parentState?.cancelled || dv().getInt32(ctx + 4, true) !== 0) {{
          onParentCancel();
        }} else {{
          parentState?.cancelFns.add(onParentCancel);
        }}
        try {{
          const res = await entry.task.promise;
          entry.joined = true;
          writeVal(outPtr, res.val.tag, res.val.val);
          return res.status;
        }} finally {{
          parentState?.cancelFns.delete(onParentCancel);
        }}
      }}),
      fiber_handle_drop(id) {{
        const entry = rt.forkedFibers.get(id);
        if (entry) {{
          rt.forkedFibers.delete(id);
          if (!entry.joined) {{
            cancelFiberCtx(entry.task.ctx);
            entry.task.promise.then((res) => {{
              if (!entry.joined) {{
                rt.exports.tky_wasm_release(res.val.tag, res.val.val);
              }}
            }});
          }}
        }}
      }},
      fiber_zip: new WebAssembly.Suspending(async (ctx, env, lTag, lVal, rTag, rVal, outPtr) => {{
        const left = spawnChildFiber(env, lTag, lVal);
        const right = spawnChildFiber(env, rTag, rVal);

        const parentState = rt.fiberByCtx.get(ctx);
        const onParentCancel = () => {{
          cancelFiberCtx(left.ctx);
          cancelFiberCtx(right.ctx);
        }};
        if (parentState?.cancelled || dv().getInt32(ctx + 4, true) !== 0) {{
          onParentCancel();
        }} else {{
          parentState?.cancelFns.add(onParentCancel);
        }}

        // Structured concurrency: error/cancel on either side immediately cancels sibling!
        const leftWrapped = left.promise.then((res) => {{
          if (res.status !== TKY_DONE_OK) cancelFiberCtx(right.ctx);
          return res;
        }});
        const rightWrapped = right.promise.then((res) => {{
          if (res.status !== TKY_DONE_OK) cancelFiberCtx(left.ctx);
          return res;
        }});

        let lr;
        let rr;
        try {{
          [lr, rr] = await Promise.all([leftWrapped, rightWrapped]);
        }} finally {{
          parentState?.cancelFns.delete(onParentCancel);
        }}

        if (lr.status === TKY_DONE_OK && rr.status === TKY_DONE_OK) {{
          const pairBuf = rt.exports.tky_wasm_alloc_raw(32, 8);
          writeVal(pairBuf, lr.val.tag, lr.val.val);
          writeVal(pairBuf + 16, rr.val.tag, rr.val.val);
          const tupPtr = rt.exports.tky_wasm_box_new(TKY_OBJ_TUPLE, 0, 2, pairBuf);
          rt.exports.tky_wasm_free_raw(pairBuf);
          rt.exports.tky_wasm_release(lr.val.tag, lr.val.val);
          rt.exports.tky_wasm_release(rr.val.tag, rr.val.val);
          writeVal(outPtr, TKY_TAG_OBJ, BigInt(tupPtr));
          return TKY_DONE_OK;
        }}

        if (lr.status === TKY_DONE_ERR) {{
          rt.exports.tky_wasm_release(rr.val.tag, rr.val.val);
          writeVal(outPtr, lr.val.tag, lr.val.val);
          return TKY_DONE_ERR;
        }}
        if (rr.status === TKY_DONE_ERR) {{
          rt.exports.tky_wasm_release(lr.val.tag, lr.val.val);
          writeVal(outPtr, rr.val.tag, rr.val.val);
          return TKY_DONE_ERR;
        }}

        rt.exports.tky_wasm_release(lr.val.tag, lr.val.val);
        rt.exports.tky_wasm_release(rr.val.tag, rr.val.val);
        writeVal(outPtr, TKY_TAG_UNIT, 0n);
        return TKY_DONE_CANCELLED;
      }}),
      fiber_all: new WebAssembly.Suspending(async (ctx, env, listTag, listVal, outPtr) => {{
        const listPtr = Number(listVal) >>> 0;
        const n = listTag === TKY_TAG_OBJ && listPtr !== 0 ? dv().getUint32(listPtr + 16, true) : 0;
        if (n === 0) {{
          const emptyPtr = rt.exports.tky_wasm_box_new(TKY_OBJ_LIST, 0, 0, 0);
          writeVal(outPtr, TKY_TAG_OBJ, BigInt(emptyPtr));
          return TKY_DONE_OK;
        }}
        const tmpThunk = rt.exports.tky_wasm_alloc_raw(16, 8);
        const children = [];
        for (let i = 0; i < n; i++) {{
          rt.exports.tky_wasm_box_get(listTag, listVal, i, tmpThunk);
          const tv = readVal(tmpThunk);
          children.push(spawnChildFiber(env, tv.tag, tv.val));
          rt.exports.tky_wasm_release(tv.tag, tv.val);
        }}
        rt.exports.tky_wasm_free_raw(tmpThunk);

        const parentState = rt.fiberByCtx.get(ctx);
        const onParentCancel = () => {{
          for (const c of children) cancelFiberCtx(c.ctx);
        }};
        if (parentState?.cancelled || dv().getInt32(ctx + 4, true) !== 0) {{
          onParentCancel();
        }} else {{
          parentState?.cancelFns.add(onParentCancel);
        }}

        const wrapped = children.map((c, idx) =>
          c.promise.then((res) => {{
            if (res.status !== TKY_DONE_OK) {{
              for (let j = 0; j < children.length; j++) {{
                if (j !== idx) cancelFiberCtx(children[j].ctx);
              }}
            }}
            return res;
          }})
        );
        let results;
        try {{
          results = await Promise.all(wrapped);
        }} finally {{
          parentState?.cancelFns.delete(onParentCancel);
        }}

        let firstErr = null;
        for (const r of results) {{
          if (r.status !== TKY_DONE_OK) {{
            if (!firstErr) firstErr = r;
          }}
        }}

        if (!firstErr) {{
          const arrBuf = rt.exports.tky_wasm_alloc_raw(n * 16, 8);
          for (let i = 0; i < n; i++) {{
            writeVal(arrBuf + i * 16, results[i].val.tag, results[i].val.val);
          }}
          const outList = rt.exports.tky_wasm_box_new(TKY_OBJ_LIST, 0, n, arrBuf);
          rt.exports.tky_wasm_free_raw(arrBuf);
          for (const r of results) rt.exports.tky_wasm_release(r.val.tag, r.val.val);
          writeVal(outPtr, TKY_TAG_OBJ, BigInt(outList));
          return TKY_DONE_OK;
        }}

        for (const r of results) {{
          if (r !== firstErr) rt.exports.tky_wasm_release(r.val.tag, r.val.val);
        }}
        writeVal(outPtr, firstErr.val.tag, firstErr.val.val);
        return firstErr.status;
      }}),
      call_js_closure: new WebAssembly.Suspending(async (_ctx, _env, jsCbId, argc, argvPtr, outPtr) => {{
        const fn = rt.jsClosures.get(jsCbId);
        if (!fn) {{
          writeVal(outPtr, TKY_TAG_UNIT, 0n);
          return TKY_DONE_OK;
        }}
        const jsArgs = [];
        for (let i = 0; i < argc; i++) {{
          const v = readVal(argvPtr + i * 16);
          jsArgs.push(decodeVal(v.tag, v.val));
        }}
        const rawRes = fn(...jsArgs);
        const res = Effect.isEffect(rawRes)
          ? await Effect.runPromise(rawRes)
          : await rawRes;
        const enc = encodeVal(res);
        writeVal(outPtr, enc.tag, enc.val);
        return TKY_DONE_OK;
      }}),
      assert_fail(kind, aTag, aVal, bTag, bVal) {{
        if (kind === 0) {{
          throw new Error(`TEST ASSERTION FAILED: values not equal (tags ${{aTag}} vs ${{bTag}}, vals ${{aVal}} vs ${{bVal}})`);
        }}
        throw new Error("TEST ASSERTION FAILED: expected true, got false");
      }},
{stdlib_host_imports_js}    }},
  }};

  const {{ instance }} = await WebAssembly.instantiate(wasmBytes, imports);
  rt.exports = instance.exports;
  rt.memory = instance.exports.memory;
  rt.runThunkPromising = WebAssembly.promising(instance.exports.tky_wasm_run_thunk);

{build_env_js}

  const promisingCache = new Map();
  function getPromisingExport(symbol) {{
    if (!promisingCache.has(symbol)) {{
      const raw = rt.exports[symbol];
      if (typeof raw !== "function") {{
        throw new Error(`Wasm export not found: ${{symbol}}`);
      }}
      promisingCache.set(symbol, WebAssembly.promising(raw));
    }}
    return promisingCache.get(symbol);
  }}

  function invokeEffect(symbol, jsArgs = [], capBindings = [], expectedParams = null) {{
    return Effect.callback((resume, signal) => {{
      const promisingFn = getPromisingExport(symbol);
      const ctx = rt.exports.tky_wasm_fiber_ctx_new();
      const {{ env, cleanup: cleanupEnv }} = buildEnvWithCaps(capBindings);
      const outPtr = rt.exports.tky_wasm_alloc_raw(16, 8);
      writeVal(outPtr, TKY_TAG_UNIT, 0n);
      registerFiberCtx(ctx);

      const paddedArgs =
        expectedParams !== null && jsArgs.length < expectedParams
          ? [...jsArgs, ...Array(expectedParams - jsArgs.length).fill(undefined)]
          : jsArgs;
      const encodedArgs = paddedArgs.map((a) => encodeVal(a));
      const flatArgs = [];
      for (const e of encodedArgs) {{
        flatArgs.push(e.tag, e.val);
      }}

      const onAbort = () => {{
        cancelFiberCtx(ctx);
      }};
      if (signal) {{
        if (signal.aborted) {{
          cancelFiberCtx(ctx);
        }} else {{
          signal.addEventListener("abort", onAbort, {{ once: true }});
        }}
      }}

      const runPromise = (async () => {{
        try {{
          const status = await promisingFn(ctx, env, ...flatArgs, outPtr);
          const outVal = readVal(outPtr);
          const decoded = decodeVal(outVal.tag, outVal.val);
          rt.exports.tky_wasm_release(outVal.tag, outVal.val);
          return {{ ok: true, status, decoded }};
        }} catch (err) {{
          return {{ ok: false, err }};
        }} finally {{
          if (signal) {{
            signal.removeEventListener("abort", onAbort);
          }}
          for (const e of encodedArgs) rt.exports.tky_wasm_release(e.tag, e.val);
          unregisterFiberCtx(ctx);
          rt.exports.tky_wasm_free_raw(outPtr);
          cleanupEnv();
          rt.exports.tky_wasm_fiber_ctx_free(ctx);
        }}
      }})();

      runPromise.then((res) => {{
        if (!res.ok) {{
          resume(Effect.die(res.err));
          return;
        }}
        if (res.status === TKY_DONE_OK) {{
          resume(Effect.succeed(res.decoded));
        }} else if (res.status === TKY_DONE_ERR) {{
          resume(Effect.fail(res.decoded));
        }} else {{
          resume(Effect.interrupt);
        }}
      }});

      return Effect.promise(() => {{
        cancelFiberCtx(ctx);
        return runPromise.then(() => undefined);
      }});
    }});
  }}

{slab_helpers_js}{caps_decl_js}  const fn = {{}};
  const effects = {{}};
{fn_exports_js}

  return {{
    exports: rt.exports,
    memory: rt.memory,
{slab_return_prop_js}{caps_return_prop_js}    fn,
    effects,
    invokeEffect,
    invoke(symbol, jsArgs = [], capBindings = [], expectedParams = null) {{
      return Effect.runPromise(invokeEffect(symbol, jsArgs, capBindings, expectedParams));
    }},
    liveAllocations() {{
      return rt.exports.tky_live_allocations();
    }},
    async runMain(layer = null) {{
      const entryEff = effects.main ? effects.main() : invokeEffect(ENTRY_FN, [], []);
      return Effect.runPromise(layer ? entryEff.pipe(Effect.provide(layer)) : entryEff);
    }},
  }};
}}

// Auto-run entry point when executed directly via `node <module>.mjs`
const isDirectRun =
  typeof process !== "undefined" &&
  process.argv[1] &&
  import.meta.url === pathToFileURL(process.argv[1]).href;

if (isDirectRun) {{
  const mod = await loadModule();
  await mod.runMain();
  const leaks = mod.liveAllocations();
  if (leaks !== 0n) {{
    console.error(`PERCEUS RC LEAK DETECTED (Wasm): ${{leaks}} live allocations remaining`);
    process.exit(2);
  }}
}}
"#,
        mjs_effect_imports = mjs_effect_imports,
        slab_const_js = slab_const_js,
        error_const_js = error_const_js,
        error_meta_decl_js = error_meta_decl_js,
        cap_meta_decl_js = cap_meta_decl_js,
        generic_error_decl_js = generic_error_decl_js,
        error_classes_js = error_classes_js,
        cap_exports_js = cap_exports_js,
        slab_class_js = slab_class_js,
        decode_slab_js = decode_slab_js,
        decode_error_js = decode_error_js,
        encode_slab_js = encode_slab_js,
        build_env_js = build_env_js,
        slab_helpers_js = slab_helpers_js,
        caps_decl_js = caps_decl_js,
        slab_return_prop_js = slab_return_prop_js,
        caps_return_prop_js = caps_return_prop_js,
        entry_fn = program.entry_fn,
        wasm_filename = wasm_filename,
        fn_exports_js = fn_exports_js,
    );

    let dts = generate_dts(program, ws, &feat);
    (mjs, dts)
}

fn build_error_meta_js(ws: Option<&CheckedWorkspace>) -> String {
    let Some(ws) = ws else {
        return "{}".to_string();
    };
    let mut out = String::from("{\n");
    for pkg in &ws.packages {
        for (ename, einfo) in &pkg.errors {
            let fields: Vec<String> = einfo
                .fields
                .iter()
                .map(|(f, _)| format!("{:?}", f))
                .collect();
            let _ = writeln!(
                out,
                "  {}: {{ tag: {:?}, fields: [{}] }},",
                einfo.tag,
                ename,
                fields.join(", ")
            );
        }
    }
    out.push('}');
    out
}

fn build_error_classes_js(ws: Option<&CheckedWorkspace>) -> String {
    let Some(ws) = ws else {
        return "const ERROR_CLASSES = {};\n".to_string();
    };
    let mut out = String::new();
    let mut emitted = BTreeSet::new();
    let mut map_entries = Vec::new();
    for pkg in &ws.packages {
        for (ename, einfo) in &pkg.errors {
            let class_name = format!("{}Error", ename);
            if emitted.insert(class_name.clone()) {
                let _ = writeln!(
                    out,
                    "export class {} extends Data.TaggedError({:?}) {{}}",
                    class_name, ename
                );
            }
            map_entries.push(format!("  {}: {},", einfo.tag, class_name));
        }
    }
    if map_entries.is_empty() {
        out.push_str("const ERROR_CLASSES = {};\n");
    } else {
        out.push_str("const ERROR_CLASSES = {\n");
        for entry in map_entries {
            out.push_str(&entry);
            out.push('\n');
        }
        out.push_str("};\n");
    }
    out
}

fn build_cap_meta_js(ws: Option<&CheckedWorkspace>) -> String {
    let Some(ws) = ws else {
        return "{}".to_string();
    };
    let mut out = String::from("{\n");
    for pkg in &ws.packages {
        for (cname, cinfo) in &pkg.capabilities {
            let ops: Vec<String> = cinfo.ops.iter().map(|(o, _)| format!("{:?}", o)).collect();
            let _ = writeln!(
                out,
                "  {:?}: {{ capSlot: {}, ops: [{}] }},",
                cname,
                cinfo.cap_slot,
                ops.join(", ")
            );
        }
    }
    out.push('}');
    out
}

fn build_cap_exports_js(ws: Option<&CheckedWorkspace>) -> String {
    let Some(ws) = ws else {
        return String::new();
    };
    let mut out = String::new();
    let mut emitted = BTreeSet::new();
    for pkg in &ws.packages {
        for cname in pkg.capabilities.keys() {
            if emitted.insert(cname.clone()) {
                let _ = writeln!(
                    out,
                    "export const {} = Context.Service({:?});",
                    cname, cname
                );
            }
        }
    }
    out
}

fn build_cap_map_entries_js(ws: Option<&CheckedWorkspace>) -> String {
    let Some(ws) = ws else {
        return String::new();
    };
    let mut names = BTreeSet::new();
    for pkg in &ws.packages {
        for cname in pkg.capabilities.keys() {
            names.insert(cname.clone());
        }
    }
    if names.is_empty() {
        return String::new();
    }
    format!(
        " {} ",
        names.into_iter().collect::<Vec<_>>().join(", ")
    )
}

fn build_fn_exports_js(program: &MirProgram, ws: Option<&CheckedWorkspace>) -> String {
    let mut out = String::new();
    if let Some(ws) = ws {
        for pkg in &ws.packages {
            if pkg.is_std {
                continue;
            }
            for (fname, finfo) in &pkg.functions {
                if finfo.vis == Visibility::Private && !pkg.is_main {
                    continue;
                }
                let sym = format!("tky_fn_p{}_{}", pkg.pkg_id, sanitize_ident(fname));
                let js_name = if pkg.is_main {
                    fname.clone()
                } else {
                    let pkg_short = pkg.path.rsplit('/').next().unwrap_or(&pkg.path);
                    format!("{}_{}", pkg_short, fname)
                };
                let pcount = finfo.params.len();
                let user_caps: Vec<String> = finfo
                    .effects
                    .caps
                    .iter()
                    .filter_map(|c| match c {
                        CapId::User(def) => Some(def.name.clone()),
                        CapId::Builtin(_) => None,
                    })
                    .collect();

                if user_caps.is_empty() {
                    let _ = writeln!(
                        out,
                        "  effects[{js_name:?}] = (...args) => invokeEffect({sym:?}, args, [], {pcount});"
                    );
                } else {
                    let _ = writeln!(
                        out,
                        "  effects[{js_name:?}] = (...args) => Effect.gen(function* () {{"
                    );
                    let _ = writeln!(out, "    const __caps = [];");
                    for cap_name in &user_caps {
                        let _ = writeln!(
                            out,
                            "    __caps.push({{ capName: {cap_name:?}, impl: yield* {cap_name} }});"
                        );
                    }
                    let _ = writeln!(
                        out,
                        "    return yield* invokeEffect({sym:?}, args, __caps, {pcount});"
                    );
                    let _ = writeln!(out, "  }});");
                }
                let _ = writeln!(
                    out,
                    "  fn[{js_name:?}] = (...args) => Effect.runPromise(effects[{js_name:?}](...args));"
                );
            }
        }
    } else {
        for f in &program.functions {
            let sym = &f.symbol;
            let _ = writeln!(
                out,
                "  effects[{sym:?}] = (...args) => invokeEffect({sym:?}, args, []);"
            );
            let _ = writeln!(
                out,
                "  fn[{sym:?}] = (...args) => Effect.runPromise(effects[{sym:?}](...args));"
            );
        }
    }
    out
}

fn ty_to_ts(ty: &Ty) -> String {
    match ty {
        Ty::Unit => "void".to_string(),
        Ty::Int => "bigint".to_string(),
        Ty::Bool => "boolean".to_string(),
        Ty::String => "string".to_string(),
        Ty::Slab(_) => "SlabView".to_string(),
        Ty::List(inner) => format!("Array<{}>", ty_to_ts(inner)),
        Ty::Tuple(elems) => {
            let parts: Vec<String> = elems.iter().map(ty_to_ts).collect();
            format!("[{}]", parts.join(", "))
        }
        Ty::Named(def) | Ty::Applied(def, _) => def.name.clone(),
        _ => "unknown".to_string(),
    }
}

fn cap_op_to_ts(op_ty: &Ty) -> String {
    match op_ty {
        Ty::Fn { params, ret, .. } => {
            let ps: Vec<String> = params
                .iter()
                .enumerate()
                .map(|(i, pt)| {
                    if matches!(pt, Ty::Unit) {
                        format!("arg{}?: void", i)
                    } else {
                        format!("arg{}: {}", i, ty_to_ts(pt))
                    }
                })
                .collect();
            let ret_ts = ty_to_ts(ret);
            format!(
                "({}) => Effect.Effect<{}, never, never> | Promise<{}> | {}",
                ps.join(", "),
                ret_ts,
                ret_ts,
                ret_ts
            )
        }
        other => format!(
            "(...args: unknown[]) => Effect.Effect<{}, never, never> | Promise<{}> | {}",
            ty_to_ts(other),
            ty_to_ts(other),
            ty_to_ts(other)
        ),
    }
}

fn format_fn_params_ts(params: &[(String, Ty)]) -> String {
    params
        .iter()
        .enumerate()
        .map(|(i, (pn, pt))| {
            let nm = if pn == "_" {
                format!("arg{}", i)
            } else {
                pn.clone()
            };
            if matches!(pt, Ty::Unit) {
                format!("{}?: void", nm)
            } else {
                format!("{}: {}", nm, ty_to_ts(pt))
            }
        })
        .collect::<Vec<_>>()
        .join(", ")
}

fn generate_dts(
    _program: &MirProgram,
    ws: Option<&CheckedWorkspace>,
    feat: &WrapperFeatures,
) -> String {
    let has_data = feat.has_user_errors || feat.needs_generic_error;

    let mut dts_imports = Vec::new();
    if feat.has_user_caps {
        dts_imports.push("Context");
    }
    if has_data {
        dts_imports.push("Data");
    }
    dts_imports.push("Effect");
    if feat.has_user_caps {
        dts_imports.push("Layer");
    }
    if feat.uses_slab {
        dts_imports.push("Scope");
    }
    let dts_effect_imports = dts_imports.join(", ");

    let mut dts = String::new();
    let _ = writeln!(
        dts,
        "// Auto-generated TypeScript declarations by Tsukuyomi (tky-codegen-wasm)"
    );
    let _ = writeln!(dts, "import {{ {dts_effect_imports} }} from \"effect\";");
    let _ = writeln!(dts);
    if feat.needs_generic_error {
        let _ = writeln!(
            dts,
            "export class TkyTaggedError extends Data.TaggedError(\"TkyTaggedError\")<Record<string, unknown>> {{}}"
        );
        let _ = writeln!(dts);
    }
    if feat.uses_slab {
        let _ = writeln!(dts, "export class SlabView {{");
        let _ = writeln!(dts, "  ptr: number;");
        let _ = writeln!(dts, "  byteOffset: number;");
        let _ = writeln!(dts, "  dataOffset: number;");
        let _ = writeln!(dts, "  magic: string;");
        let _ = writeln!(dts, "  version: number;");
        let _ = writeln!(dts, "  length: number;");
        let _ = writeln!(dts, "  elemSize: number;");
        let _ = writeln!(dts, "  data: BigInt64Array;");
        let _ = writeln!(dts, "  get(index: number): bigint;");
        let _ = writeln!(dts, "  set(index: number, value: bigint | number): void;");
        let _ = writeln!(dts, "  toArray(): bigint[];");
        let _ = writeln!(dts, "  release(): void;");
        let _ = writeln!(dts, "}}");
        let _ = writeln!(dts);
    }

    let mut emitted_errors = BTreeSet::new();
    let mut emitted_caps = BTreeSet::new();

    if let Some(ws) = ws {
        for pkg in &ws.packages {
            if pkg.is_std {
                continue;
            }
            for (ename, einfo) in &pkg.errors {
                if !emitted_errors.insert(ename.clone()) {
                    continue;
                }
                if einfo.fields.is_empty() {
                    let _ = writeln!(
                        dts,
                        "export class {}Error extends Data.TaggedError({:?})<{{}}> {{}}",
                        ename, ename
                    );
                } else {
                    let _ = writeln!(
                        dts,
                        "export class {}Error extends Data.TaggedError({:?})<{{",
                        ename, ename
                    );
                    for (fname, fty) in &einfo.fields {
                        let _ = writeln!(dts, "  {}: {};", fname, ty_to_ts(fty));
                    }
                    let _ = writeln!(dts, "}}> {{}}");
                }
                let _ = writeln!(dts);
            }

            for (cname, cinfo) in &pkg.capabilities {
                if !emitted_caps.insert(cname.clone()) {
                    continue;
                }
                let _ = writeln!(dts, "export interface {}Service {{", cname);
                for (op_name, op_ty) in &cinfo.ops {
                    let _ = writeln!(dts, "  {}: {};", op_name, cap_op_to_ts(op_ty));
                }
                let _ = writeln!(dts, "}}");
                let _ = writeln!(dts, "export interface {} {{", cname);
                let _ = writeln!(dts, "  _tag: {:?};", cname);
                let _ = writeln!(dts, "}}");
                let _ = writeln!(
                    dts,
                    "export declare const {}: Context.Service<{}, {}Service>;",
                    cname, cname, cname
                );
                let _ = writeln!(dts);
            }

            for rname in pkg.records.keys() {
                let _ = writeln!(
                    dts,
                    "export interface {} {{ _kind: \"Record\"; _tag: number; fields: unknown[]; }}",
                    rname
                );
            }
            for aname in pkg.adts.keys() {
                let _ = writeln!(
                    dts,
                    "export interface {} {{ _kind: \"Adt\"; _tag: number; fields: unknown[]; }}",
                    aname
                );
            }
        }
        let _ = writeln!(dts);
    }

    let _ = writeln!(dts, "export interface TkyModule {{");
    let _ = writeln!(dts, "  exports: WebAssembly.Exports;");
    let _ = writeln!(dts, "  memory: WebAssembly.Memory;");
    if feat.uses_slab {
        let _ = writeln!(dts, "  SlabView: {{");
        let _ = writeln!(dts, "    fromBigInts(values: Iterable<bigint | number>): SlabView;");
        let _ = writeln!(
            dts,
            "    scopedFromBigInts(values: Iterable<bigint | number>): Effect.Effect<SlabView, never, Scope.Scope>;"
        );
        let _ = writeln!(
            dts,
            "    scoped<E, R>(effectReturningSlab: Effect.Effect<SlabView, E, R>): Effect.Effect<SlabView, E, R | Scope.Scope>;"
        );
        let _ = writeln!(dts, "  }};");
    }
    if feat.has_user_caps {
        let _ = writeln!(dts, "  capabilities: {{");
        for cname in &emitted_caps {
            let _ = writeln!(dts, "    {}: typeof {};", cname, cname);
        }
        let _ = writeln!(dts, "  }};");
    }
    let _ = writeln!(dts, "  fn: {{");
    if let Some(ws) = ws {
        for pkg in &ws.packages {
            if pkg.is_std {
                continue;
            }
            for (fname, finfo) in &pkg.functions {
                if finfo.vis == Visibility::Private && !pkg.is_main {
                    continue;
                }
                let js_name = if pkg.is_main {
                    fname.clone()
                } else {
                    let pkg_short = pkg.path.rsplit('/').next().unwrap_or(&pkg.path);
                    format!("{}_{}", pkg_short, fname)
                };
                let params = format_fn_params_ts(&finfo.params);
                let ret_ts = ty_to_ts(&finfo.ret);
                let _ = writeln!(dts, "    {}({}): Promise<{}>;", js_name, params, ret_ts);
            }
        }
    }
    let _ = writeln!(
        dts,
        "    [key: string]: (...args: unknown[]) => Promise<unknown>;"
    );
    let _ = writeln!(dts, "  }};");
    let _ = writeln!(dts, "  effects: {{");
    if let Some(ws) = ws {
        for pkg in &ws.packages {
            if pkg.is_std {
                continue;
            }
            for (fname, finfo) in &pkg.functions {
                if finfo.vis == Visibility::Private && !pkg.is_main {
                    continue;
                }
                let js_name = if pkg.is_main {
                    fname.clone()
                } else {
                    let pkg_short = pkg.path.rsplit('/').next().unwrap_or(&pkg.path);
                    format!("{}_{}", pkg_short, fname)
                };
                let params = format_fn_params_ts(&finfo.params);
                let ret_ts = ty_to_ts(&finfo.ret);
                let err_ts = if finfo.effects.errors.is_empty() {
                    "never".to_string()
                } else {
                    finfo
                        .effects
                        .errors
                        .iter()
                        .map(|e| format!("{}Error", e.name))
                        .collect::<Vec<_>>()
                        .join(" | ")
                };
                let cap_ts = {
                    let caps: Vec<String> = finfo
                        .effects
                        .caps
                        .iter()
                        .filter_map(|c| match c {
                            CapId::User(d) => Some(d.name.clone()),
                            CapId::Builtin(_) => None,
                        })
                        .collect();
                    if caps.is_empty() {
                        "never".to_string()
                    } else {
                        caps.join(" | ")
                    }
                };
                let _ = writeln!(
                    dts,
                    "    {}({}): Effect.Effect<{}, {}, {}>;",
                    js_name, params, ret_ts, err_ts, cap_ts
                );
            }
        }
    }
    let _ = writeln!(
        dts,
        "    [key: string]: (...args: unknown[]) => Effect.Effect<unknown, unknown, unknown>;"
    );
    let _ = writeln!(dts, "  }};");
    let _ = writeln!(
        dts,
        "  invokeEffect(symbol: string, args?: unknown[], capBindings?: Array<{{ capName: string; impl: Record<string, (...args: unknown[]) => unknown> }}>, expectedParams?: number | null): Effect.Effect<unknown, unknown, never>;"
    );
    let _ = writeln!(
        dts,
        "  invoke(symbol: string, args?: unknown[], capBindings?: Array<{{ capName: string; impl: Record<string, (...args: unknown[]) => unknown> }}>, expectedParams?: number | null): Promise<unknown>;"
    );
    let _ = writeln!(dts, "  liveAllocations(): bigint;");
    if feat.has_user_caps {
        let _ = writeln!(
            dts,
            "  runMain<E = never>(layer?: Layer.Layer<never, E, never> | null): Promise<void>;"
        );
    } else {
        let _ = writeln!(dts, "  runMain(): Promise<void>;");
    }
    let _ = writeln!(dts, "}}");
    let _ = writeln!(dts);
    let _ = writeln!(
        dts,
        "export declare function loadModule(wasmBytesOrPath?: Uint8Array | ArrayBuffer | URL | string | null): Promise<TkyModule>;"
    );
    dts
}
