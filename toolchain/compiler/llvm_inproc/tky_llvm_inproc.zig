//! In-process libLLVM-23 bridge for Tsukuyomi native compiler backends.
//! Loads libLLVM dynamically via dlopen (zero link-time libLLVM dependency in `tky`)
//! and optionally loads `libtky_llvm_thinlto` for genuine ThinLTO module summaries.
//! Every call owns an isolated LLVMContextRef and LLVMTargetMachineRef for thread safety.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const mem = std.mem;

fn tkyBridgeAbortPanic(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    const prefix = "tky llvm_inproc bridge panic: ";
    _ = std.c.write(2, prefix.ptr, prefix.len);
    _ = std.c.write(2, msg.ptr, msg.len);
    _ = std.c.write(2, "\n", 1);
    std.c.abort();
}
pub const panic = std.debug.FullPanic(tkyBridgeAbortPanic);

const is_darwin = builtin.os.tag.isDarwin();
const rtld_now: c_int = 0x2;
const rtld_local: c_int = if (is_darwin) 0x4 else 0x0;
const shlib_ext: []const u8 = if (is_darwin) ".dylib" else ".so";

const LLVM_ATTR_FN_INDEX: u32 = 0xFFFF_FFFF;
const LLVM_CODEGEN_OBJECT_FILE: c_int = 1;
const LLVM_RELOC_DEFAULT: c_int = 0;
const LLVM_RELOC_PIC: c_int = 2;
const LLVM_CODE_MODEL_DEFAULT: c_int = 0;

const LLVMBool = c_int;
const LLVMContextRef = ?*anyopaque;
const LLVMModuleRef = ?*anyopaque;
const LLVMMemoryBufferRef = ?*anyopaque;
const LLVMTargetRef = ?*anyopaque;
const LLVMTargetMachineRef = ?*anyopaque;
const LLVMTargetMachineOptionsRef = ?*anyopaque;
const LLVMTargetDataRef = ?*anyopaque;
const LLVMPassBuilderOptionsRef = ?*anyopaque;
const LLVMErrorRef = ?*anyopaque;
const LLVMValueRef = ?*anyopaque;
const LLVMAttributeRef = ?*anyopaque;

extern "c" fn dlopen(path: ?[*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
extern "c" fn dlerror() ?[*:0]const u8;

const LlvmApi = struct {
    context_create: *const fn () callconv(.c) LLVMContextRef,
    context_dispose: *const fn (LLVMContextRef) callconv(.c) void,
    create_mem_buf_range: *const fn ([*]const u8, usize, [*:0]const u8, LLVMBool) callconv(.c) LLVMMemoryBufferRef,
    create_mem_buf_range_copy: *const fn ([*]const u8, usize, [*:0]const u8) callconv(.c) LLVMMemoryBufferRef,
    create_mem_buf_file: *const fn ([*:0]const u8, *LLVMMemoryBufferRef, *?[*:0]u8) callconv(.c) LLVMBool,
    dispose_mem_buf: *const fn (LLVMMemoryBufferRef) callconv(.c) void,
    parse_ir_in_ctx2: *const fn (LLVMContextRef, LLVMMemoryBufferRef, *LLVMModuleRef, *?[*:0]u8) callconv(.c) LLVMBool,
    parse_bc_in_ctx2: *const fn (LLVMContextRef, LLVMMemoryBufferRef, *LLVMModuleRef) callconv(.c) LLVMBool,
    dispose_module: *const fn (LLVMModuleRef) callconv(.c) void,
    set_target: *const fn (LLVMModuleRef, [*:0]const u8) callconv(.c) void,
    create_target_data_layout: *const fn (LLVMTargetMachineRef) callconv(.c) LLVMTargetDataRef,
    set_module_data_layout: *const fn (LLVMModuleRef, LLVMTargetDataRef) callconv(.c) void,
    dispose_target_data: *const fn (LLVMTargetDataRef) callconv(.c) void,
    get_target_from_triple: *const fn ([*:0]const u8, *LLVMTargetRef, *?[*:0]u8) callconv(.c) LLVMBool,
    create_tm_opts: *const fn () callconv(.c) LLVMTargetMachineOptionsRef,
    dispose_tm_opts: *const fn (LLVMTargetMachineOptionsRef) callconv(.c) void,
    tm_opts_set_cpu: *const fn (LLVMTargetMachineOptionsRef, [*:0]const u8) callconv(.c) void,
    tm_opts_set_features: *const fn (LLVMTargetMachineOptionsRef, [*:0]const u8) callconv(.c) void,
    tm_opts_set_opt_level: *const fn (LLVMTargetMachineOptionsRef, c_int) callconv(.c) void,
    tm_opts_set_reloc_mode: *const fn (LLVMTargetMachineOptionsRef, c_int) callconv(.c) void,
    tm_opts_set_code_model: *const fn (LLVMTargetMachineOptionsRef, c_int) callconv(.c) void,
    create_tm_with_opts: *const fn (LLVMTargetRef, [*:0]const u8, LLVMTargetMachineOptionsRef) callconv(.c) LLVMTargetMachineRef,
    dispose_tm: *const fn (LLVMTargetMachineRef) callconv(.c) void,
    set_tm_machine_outliner: *const fn (LLVMTargetMachineRef, LLVMBool) callconv(.c) void,
    create_pb_opts: *const fn () callconv(.c) LLVMPassBuilderOptionsRef,
    dispose_pb_opts: *const fn (LLVMPassBuilderOptionsRef) callconv(.c) void,
    pb_opts_set_inliner_threshold: *const fn (LLVMPassBuilderOptionsRef, c_int) callconv(.c) void,
    run_passes: *const fn (LLVMModuleRef, [*:0]const u8, LLVMTargetMachineRef, LLVMPassBuilderOptionsRef) callconv(.c) LLVMErrorRef,
    get_error_msg: *const fn (LLVMErrorRef) callconv(.c) ?[*:0]u8,
    dispose_error_msg: *const fn (?[*:0]u8) callconv(.c) void,
    emit_to_file: *const fn (LLVMTargetMachineRef, LLVMModuleRef, [*:0]const u8, c_int, *?[*:0]u8) callconv(.c) LLVMBool,
    write_bc_to_file: *const fn (LLVMModuleRef, [*:0]const u8) callconv(.c) c_int,
    dispose_msg: *const fn (?[*:0]u8) callconv(.c) void,
    get_first_fn: *const fn (LLVMModuleRef) callconv(.c) LLVMValueRef,
    get_next_fn: *const fn (LLVMValueRef) callconv(.c) LLVMValueRef,
    is_decl: *const fn (LLVMValueRef) callconv(.c) LLVMBool,
    get_enum_attr_kind: *const fn ([*]const u8, usize) callconv(.c) c_uint,
    create_enum_attr: *const fn (LLVMContextRef, c_uint, u64) callconv(.c) LLVMAttributeRef,
    create_str_attr: *const fn (LLVMContextRef, [*]const u8, c_uint, [*]const u8, c_uint) callconv(.c) LLVMAttributeRef,
    add_attr_at_idx: *const fn (LLVMValueRef, u32, LLVMAttributeRef) callconv(.c) void,
    parse_cli_opts: *const fn (c_int, [*]const [*:0]const u8, ?[*:0]const u8) callconv(.c) void,
    write_thinlto_bc: ?*const fn (LLVMModuleRef, [*:0]const u8, *?[*:0]u8) callconv(.c) c_int,
    free_thinlto_err: ?*const fn (?[*:0]u8) callconv(.c) void,
};

const InitFn = *const fn () callconv(.c) void;

var g_init_mu: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER;
var g_init_state: u8 = 0; // 0 = uninit, 1 = unavailable, 2 = ready
var g_api: LlvmApi = undefined;

threadlocal var tls_result: [8192:0]u8 = @splat(0);

fn formatResult(comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    const written = std.fmt.bufPrint(tls_result[0 .. tls_result.len - 1], fmt, args) catch {
        const fallback = "ERR:diagnostic truncated";
        @memcpy(tls_result[0..fallback.len], fallback);
        tls_result[fallback.len] = 0;
        return @ptrCast(&tls_result);
    };
    tls_result[written.len] = 0;
    return @ptrCast(&tls_result);
}

fn formatPrefixed(prefix: []const u8, msg: []const u8) [*:0]const u8 {
    const max_len = tls_result.len - 1;
    const p_len = @min(prefix.len, max_len);
    @memcpy(tls_result[0..p_len], prefix[0..p_len]);
    const rem = max_len - p_len;
    const m_len = @min(msg.len, rem);
    if (m_len > 0) @memcpy(tls_result[p_len .. p_len + m_len], msg[0..m_len]);
    tls_result[p_len + m_len] = 0;
    return @ptrCast(&tls_result);
}

fn loadSym(comptime T: type, handle: *anyopaque, name: [*:0]const u8) ?T {
    const raw = dlsym(handle, name) orelse return null;
    return @ptrCast(@alignCast(raw));
}

fn callOptInit(handle: *anyopaque, name: [*:0]const u8) void {
    if (loadSym(InitFn, handle, name)) |f| f();
}

fn parentDir(path: []const u8) []const u8 {
    var trimmed = path;
    while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    if (mem.lastIndexOfScalar(u8, trimmed, '/')) |idx| {
        return if (idx == 0) "/" else trimmed[0..idx];
    }
    return "";
}

fn tryOpenCandidate(buf: *[4096:0]u8, base: []const u8, suffix: []const u8) ?struct { h: *anyopaque, len: usize } {
    if (base.len == 0) return null;
    const written = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}{s}", .{ base, suffix }) catch return null;
    buf[written.len] = 0;
    _ = dlerror();
    const h = dlopen(@ptrCast(buf), rtld_now | rtld_local) orelse return null;
    return .{ .h = h, .len = written.len };
}

fn loadThinLtoHelper(libllvm_path: []const u8, api: *LlvmApi) void {
    var path_buf: [4096:0]u8 = @splat(0);
    var handle: ?*anyopaque = null;
    if (c.getenv("TKY_LLVM_THINLTO_PATH")) |env_p| {
        const s = mem.span(env_p);
        if (s.len > 0) {
            handle = dlopen(env_p, rtld_now | rtld_local);
            if (handle == null) return;
        }
    }
    if (handle == null) {
        const lib_dir = parentDir(libllvm_path);
        const rel = if (is_darwin) "/libtky_llvm_thinlto.dylib" else "/libtky_llvm_thinlto.so";
        if (tryOpenCandidate(&path_buf, lib_dir, rel)) |res| {
            handle = res.h;
        }
    }
    if (handle == null) {
        if (c.getenv("TKY_NATIVE_LIB_DIR")) |nat_p| {
            const rel = if (is_darwin) "/libtky_llvm_thinlto.dylib" else "/libtky_llvm_thinlto.so";
            if (tryOpenCandidate(&path_buf, mem.span(nat_p), rel)) |res| {
                handle = res.h;
            }
        }
    }
    const h = handle orelse return;
    const w_fn = loadSym(
        *const fn (LLVMModuleRef, [*:0]const u8, *?[*:0]u8) callconv(.c) c_int,
        h,
        "tky_llvm_write_thinlto_bc",
    ) orelse return;
    const f_fn = loadSym(
        *const fn (?[*:0]u8) callconv(.c) void,
        h,
        "tky_llvm_free_error",
    ) orelse return;
    api.write_thinlto_bc = w_fn;
    api.free_thinlto_err = f_fn;
}

fn ensureInit() bool {
    const fast = @atomicLoad(u8, &g_init_state, .acquire);
    if (fast != 0) return fast == 2;

    _ = c.pthread_mutex_lock(&g_init_mu);
    defer _ = c.pthread_mutex_unlock(&g_init_mu);

    if (g_init_state != 0) return g_init_state == 2;

    var chosen_buf: [4096:0]u8 = @splat(0);
    var chosen_len: usize = 0;
    var lib_handle: ?*anyopaque = null;

    if (c.getenv("TKY_LIBLLVM_PATH")) |env_p| {
        const s = mem.span(env_p);
        if (s.len > 0) {
            _ = dlerror();
            lib_handle = dlopen(env_p, rtld_now | rtld_local);
            if (lib_handle == null or s.len >= chosen_buf.len) {
                @atomicStore(u8, &g_init_state, 1, .release);
                return false;
            }
            @memcpy(chosen_buf[0..s.len], s);
            chosen_buf[s.len] = 0;
            chosen_len = s.len;
        }
    }

    if (lib_handle == null) {
        if (c.getenv("TKY_LLVM_BIN_DIR")) |bin_p| {
            const parent = parentDir(mem.span(bin_p));
            const c1 = if (is_darwin) "/lib/libLLVM.dylib" else "/lib/libLLVM.so";
            const c2 = if (is_darwin) "/lib/libLLVM-23.dylib" else "/lib/libLLVM-23.so";
            if (tryOpenCandidate(&chosen_buf, parent, c1)) |res| {
                lib_handle = res.h;
                chosen_len = res.len;
            } else if (tryOpenCandidate(&chosen_buf, parent, c2)) |res| {
                lib_handle = res.h;
                chosen_len = res.len;
            }
        }
    }

    const h = lib_handle orelse {
        @atomicStore(u8, &g_init_state, 1, .release);
        return false;
    };

    var api: LlvmApi = undefined;
    api.context_create = loadSym(@TypeOf(api.context_create), h, "LLVMContextCreate") orelse return markUnavailable();
    api.context_dispose = loadSym(@TypeOf(api.context_dispose), h, "LLVMContextDispose") orelse return markUnavailable();
    api.create_mem_buf_range = loadSym(@TypeOf(api.create_mem_buf_range), h, "LLVMCreateMemoryBufferWithMemoryRange") orelse return markUnavailable();
    api.create_mem_buf_range_copy = loadSym(@TypeOf(api.create_mem_buf_range_copy), h, "LLVMCreateMemoryBufferWithMemoryRangeCopy") orelse return markUnavailable();
    api.create_mem_buf_file = loadSym(@TypeOf(api.create_mem_buf_file), h, "LLVMCreateMemoryBufferWithContentsOfFile") orelse return markUnavailable();
    api.dispose_mem_buf = loadSym(@TypeOf(api.dispose_mem_buf), h, "LLVMDisposeMemoryBuffer") orelse return markUnavailable();
    api.parse_ir_in_ctx2 = loadSym(@TypeOf(api.parse_ir_in_ctx2), h, "LLVMParseIRInContext2") orelse return markUnavailable();
    api.parse_bc_in_ctx2 = loadSym(@TypeOf(api.parse_bc_in_ctx2), h, "LLVMParseBitcodeInContext2") orelse return markUnavailable();
    api.dispose_module = loadSym(@TypeOf(api.dispose_module), h, "LLVMDisposeModule") orelse return markUnavailable();
    api.set_target = loadSym(@TypeOf(api.set_target), h, "LLVMSetTarget") orelse return markUnavailable();
    api.create_target_data_layout = loadSym(@TypeOf(api.create_target_data_layout), h, "LLVMCreateTargetDataLayout") orelse return markUnavailable();
    api.set_module_data_layout = loadSym(@TypeOf(api.set_module_data_layout), h, "LLVMSetModuleDataLayout") orelse return markUnavailable();
    api.dispose_target_data = loadSym(@TypeOf(api.dispose_target_data), h, "LLVMDisposeTargetData") orelse return markUnavailable();
    api.get_target_from_triple = loadSym(@TypeOf(api.get_target_from_triple), h, "LLVMGetTargetFromTriple") orelse return markUnavailable();
    api.create_tm_opts = loadSym(@TypeOf(api.create_tm_opts), h, "LLVMCreateTargetMachineOptions") orelse return markUnavailable();
    api.dispose_tm_opts = loadSym(@TypeOf(api.dispose_tm_opts), h, "LLVMDisposeTargetMachineOptions") orelse return markUnavailable();
    api.tm_opts_set_cpu = loadSym(@TypeOf(api.tm_opts_set_cpu), h, "LLVMTargetMachineOptionsSetCPU") orelse return markUnavailable();
    api.tm_opts_set_features = loadSym(@TypeOf(api.tm_opts_set_features), h, "LLVMTargetMachineOptionsSetFeatures") orelse return markUnavailable();
    api.tm_opts_set_opt_level = loadSym(@TypeOf(api.tm_opts_set_opt_level), h, "LLVMTargetMachineOptionsSetCodeGenOptLevel") orelse return markUnavailable();
    api.tm_opts_set_reloc_mode = loadSym(@TypeOf(api.tm_opts_set_reloc_mode), h, "LLVMTargetMachineOptionsSetRelocMode") orelse return markUnavailable();
    api.tm_opts_set_code_model = loadSym(@TypeOf(api.tm_opts_set_code_model), h, "LLVMTargetMachineOptionsSetCodeModel") orelse return markUnavailable();
    api.create_tm_with_opts = loadSym(@TypeOf(api.create_tm_with_opts), h, "LLVMCreateTargetMachineWithOptions") orelse return markUnavailable();
    api.dispose_tm = loadSym(@TypeOf(api.dispose_tm), h, "LLVMDisposeTargetMachine") orelse return markUnavailable();
    api.set_tm_machine_outliner = loadSym(@TypeOf(api.set_tm_machine_outliner), h, "LLVMSetTargetMachineMachineOutliner") orelse return markUnavailable();
    api.create_pb_opts = loadSym(@TypeOf(api.create_pb_opts), h, "LLVMCreatePassBuilderOptions") orelse return markUnavailable();
    api.dispose_pb_opts = loadSym(@TypeOf(api.dispose_pb_opts), h, "LLVMDisposePassBuilderOptions") orelse return markUnavailable();
    api.pb_opts_set_inliner_threshold = loadSym(@TypeOf(api.pb_opts_set_inliner_threshold), h, "LLVMPassBuilderOptionsSetInlinerThreshold") orelse return markUnavailable();
    api.run_passes = loadSym(@TypeOf(api.run_passes), h, "LLVMRunPasses") orelse return markUnavailable();
    api.get_error_msg = loadSym(@TypeOf(api.get_error_msg), h, "LLVMGetErrorMessage") orelse return markUnavailable();
    api.dispose_error_msg = loadSym(@TypeOf(api.dispose_error_msg), h, "LLVMDisposeErrorMessage") orelse return markUnavailable();
    api.emit_to_file = loadSym(@TypeOf(api.emit_to_file), h, "LLVMTargetMachineEmitToFile") orelse return markUnavailable();
    api.write_bc_to_file = loadSym(@TypeOf(api.write_bc_to_file), h, "LLVMWriteBitcodeToFile") orelse return markUnavailable();
    api.dispose_msg = loadSym(@TypeOf(api.dispose_msg), h, "LLVMDisposeMessage") orelse return markUnavailable();
    api.get_first_fn = loadSym(@TypeOf(api.get_first_fn), h, "LLVMGetFirstFunction") orelse return markUnavailable();
    api.get_next_fn = loadSym(@TypeOf(api.get_next_fn), h, "LLVMGetNextFunction") orelse return markUnavailable();
    api.is_decl = loadSym(@TypeOf(api.is_decl), h, "LLVMIsDeclaration") orelse return markUnavailable();
    api.get_enum_attr_kind = loadSym(@TypeOf(api.get_enum_attr_kind), h, "LLVMGetEnumAttributeKindForName") orelse return markUnavailable();
    api.create_enum_attr = loadSym(@TypeOf(api.create_enum_attr), h, "LLVMCreateEnumAttribute") orelse return markUnavailable();
    api.create_str_attr = loadSym(@TypeOf(api.create_str_attr), h, "LLVMCreateStringAttribute") orelse return markUnavailable();
    api.add_attr_at_idx = loadSym(@TypeOf(api.add_attr_at_idx), h, "LLVMAddAttributeAtIndex") orelse return markUnavailable();
    api.parse_cli_opts = loadSym(@TypeOf(api.parse_cli_opts), h, "LLVMParseCommandLineOptions") orelse return markUnavailable();
    api.write_thinlto_bc = null;
    api.free_thinlto_err = null;

    inline for (.{
        "LLVMInitializeAArch64TargetInfo",
        "LLVMInitializeAArch64Target",
        "LLVMInitializeAArch64TargetMC",
        "LLVMInitializeAArch64AsmPrinter",
        "LLVMInitializeAArch64AsmParser",
        "LLVMInitializeX86TargetInfo",
        "LLVMInitializeX86Target",
        "LLVMInitializeX86TargetMC",
        "LLVMInitializeX86AsmPrinter",
        "LLVMInitializeX86AsmParser",
        "LLVMInitializeWebAssemblyTargetInfo",
        "LLVMInitializeWebAssemblyTarget",
        "LLVMInitializeWebAssemblyTargetMC",
        "LLVMInitializeWebAssemblyAsmPrinter",
        "LLVMInitializeWebAssemblyAsmParser",
    }) |sym| {
        callOptInit(h, sym);
    }

    const cli_args = [_][*:0]const u8{ "tky", "-function-sections", "-data-sections" };
    api.parse_cli_opts(@intCast(cli_args.len), &cli_args, null);

    loadThinLtoHelper(chosen_buf[0..chosen_len], &api);

    g_api = api;
    @atomicStore(u8, &g_init_state, 2, .release);
    return true;
}

fn markUnavailable() bool {
    @atomicStore(u8, &g_init_state, 1, .release);
    return false;
}

fn monotonicNowUs() i64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    const sec_us = std.math.mul(i64, @intCast(ts.sec), 1_000_000) catch return 0;
    const nsec_us: i64 = @intCast(@divTrunc(ts.nsec, 1_000));
    return std.math.add(i64, sec_us, nsec_us) catch 0;
}

fn applySanitizerAttrs(api: *const LlvmApi, ctx: LLVMContextRef, mod: LLVMModuleRef, sanitize_mode: i64) void {
    const attr_name: []const u8 = if (sanitize_mode == 1)
        "sanitize_address"
    else if (sanitize_mode == 2)
        "sanitize_thread"
    else
        return;
    const kind_id = api.get_enum_attr_kind(attr_name.ptr, attr_name.len);
    if (kind_id == 0) return;
    const fp_k = "frame-pointer";
    const fp_v = "all";
    var cur = api.get_first_fn(mod);
    while (cur != null) : (cur = api.get_next_fn(cur)) {
        if (api.is_decl(cur) == 0) {
            const san_attr = api.create_enum_attr(ctx, kind_id, 0);
            if (san_attr != null) api.add_attr_at_idx(cur, LLVM_ATTR_FN_INDEX, san_attr);
            const fp_attr = api.create_str_attr(ctx, fp_k.ptr, fp_k.len, fp_v.ptr, fp_v.len);
            if (fp_attr != null) api.add_attr_at_idx(cur, LLVM_ATTR_FN_INDEX, fp_attr);
        }
    }
}

fn runOnModule(
    ctx: LLVMContextRef,
    mod: LLVMModuleRef,
    parse_us: i64,
    out_path: [*:0]const u8,
    triple: [*:0]const u8,
    mcpu: [*:0]const u8,
    mattr: [*:0]const u8,
    passes: [*:0]const u8,
    cg_opt_level: i64,
    reloc_pic: i64,
    emit_mode: i64,
    sanitize_mode: i64,
    inline_threshold: i64,
    disable_outliner: i64,
) [*:0]const u8 {
    const api = &g_api;
    if (emit_mode == 2 and api.write_thinlto_bc == null) {
        return "UNAVAILABLE:missing libtky_llvm_thinlto";
    }

    var target: LLVMTargetRef = null;
    var err_msg: ?[*:0]u8 = null;
    if (api.get_target_from_triple(triple, &target, &err_msg) != 0) {
        defer if (err_msg) |m| api.dispose_msg(m);
        return formatPrefixed("ERR:target lookup: ", if (err_msg) |m| mem.span(m) else "unknown target");
    }

    const tm_opts = api.create_tm_opts();
    defer api.dispose_tm_opts(tm_opts);
    api.tm_opts_set_cpu(tm_opts, mcpu);
    api.tm_opts_set_features(tm_opts, mattr);
    const opt_lvl: c_int = switch (cg_opt_level) {
        0 => 0,
        1 => 1,
        2 => 2,
        else => 3,
    };
    api.tm_opts_set_opt_level(tm_opts, opt_lvl);
    api.tm_opts_set_reloc_mode(tm_opts, if (reloc_pic != 0) LLVM_RELOC_PIC else LLVM_RELOC_DEFAULT);
    api.tm_opts_set_code_model(tm_opts, LLVM_CODE_MODEL_DEFAULT);

    const tm = api.create_tm_with_opts(target, triple, tm_opts) orelse {
        return "ERR:LLVMCreateTargetMachineWithOptions failed";
    };
    defer api.dispose_tm(tm);

    if (disable_outliner != 0) {
        api.set_tm_machine_outliner(tm, 0);
    }

    if (triple[0] != 0) {
        api.set_target(mod, triple);
        const dl = api.create_target_data_layout(tm);
        if (dl != null) {
            api.set_module_data_layout(mod, dl);
            api.dispose_target_data(dl);
        }
    }

    if (sanitize_mode != 0) {
        applySanitizerAttrs(api, ctx, mod, sanitize_mode);
    }

    var passes_us: i64 = 0;
    if (passes[0] != 0) {
        const pb_opts = api.create_pb_opts();
        defer api.dispose_pb_opts(pb_opts);
        if (inline_threshold >= 0) {
            api.pb_opts_set_inliner_threshold(pb_opts, @intCast(@min(inline_threshold, std.math.maxInt(c_int))));
        }
        const t2 = monotonicNowUs();
        const pass_err = api.run_passes(mod, passes, tm, pb_opts);
        passes_us = @max(@as(i64, 0), monotonicNowUs() - t2);
        if (pass_err != null) {
            const pmsg = api.get_error_msg(pass_err);
            defer api.dispose_error_msg(pmsg);
            return formatPrefixed("ERR:LLVMRunPasses: ", if (pmsg) |m| mem.span(m) else "pass failure");
        }
    }

    const t4 = monotonicNowUs();
    if (emit_mode == 0) {
        var path_buf: [4096:0]u8 = @splat(0);
        const out_slice = mem.span(out_path);
        if (out_slice.len == 0 or out_slice.len >= path_buf.len) {
            return "ERR:invalid object output path";
        }
        @memcpy(path_buf[0..out_slice.len], out_slice);
        path_buf[out_slice.len] = 0;
        var emit_err: ?[*:0]u8 = null;
        if (api.emit_to_file(tm, mod, @ptrCast(&path_buf), LLVM_CODEGEN_OBJECT_FILE, &emit_err) != 0) {
            defer if (emit_err) |m| api.dispose_msg(m);
            return formatPrefixed("ERR:LLVMTargetMachineEmitToFile: ", if (emit_err) |m| mem.span(m) else "emit failure");
        }
    } else if (emit_mode == 1) {
        if (api.write_bc_to_file(mod, out_path) != 0) {
            return "ERR:LLVMWriteBitcodeToFile failed";
        }
    } else if (emit_mode == 2) {
        const write_thin = api.write_thinlto_bc orelse return "UNAVAILABLE:missing libtky_llvm_thinlto";
        var thin_err: ?[*:0]u8 = null;
        if (write_thin(mod, out_path, &thin_err) != 0) {
            defer if (thin_err) |m| {
                if (api.free_thinlto_err) |free_fn| free_fn(m);
            };
            return formatPrefixed("ERR:ThinLTO bitcode: ", if (thin_err) |m| mem.span(m) else "write failure");
        }
    } else {
        return "ERR:unsupported emit mode";
    }
    const emit_us = @max(@as(i64, 0), monotonicNowUs() - t4);
    return formatResult("OK:{d}:{d}:{d}", .{ parse_us, passes_us, emit_us });
}

pub export fn tky_llvm_inproc_available() callconv(.c) i64 {
    return if (ensureInit()) 1 else 0;
}

pub export fn tky_llvm_inproc_has_thinlto() callconv(.c) i64 {
    if (!ensureInit()) return 0;
    return if (g_api.write_thinlto_bc != null) 1 else 0;
}

pub export fn tky_llvm_inproc_compile_ir(
    ir_text: ?[*:0]const u8,
    ir_len: i64,
    unit_name: ?[*:0]const u8,
    out_path: ?[*:0]const u8,
    triple: ?[*:0]const u8,
    mcpu: ?[*:0]const u8,
    mattr: ?[*:0]const u8,
    passes: ?[*:0]const u8,
    cg_opt_level: i64,
    reloc_pic: i64,
    emit_mode: i64,
    sanitize_mode: i64,
    inline_threshold: i64,
    disable_outliner: i64,
) callconv(.c) [*:0]const u8 {
    if (!ensureInit()) return "UNAVAILABLE:libLLVM not loaded";
    if (emit_mode == 2 and g_api.write_thinlto_bc == null) return "UNAVAILABLE:missing libtky_llvm_thinlto";
    const ir_ptr = ir_text orelse return "ERR:null ir_text";
    if (ir_len < 0) return "ERR:negative ir_len";
    const out_p = out_path orelse return "ERR:null out_path";
    const name_p = unit_name orelse "unit.ll";
    const triple_p = triple orelse "";
    const mcpu_p = mcpu orelse "";
    const mattr_p = mattr orelse "";
    const passes_p = passes orelse "";
    const len_usize: usize = @intCast(ir_len);

    const api = &g_api;
    const t0 = monotonicNowUs();
    const ctx = api.context_create() orelse return "ERR:LLVMContextCreate failed";
    defer api.context_dispose(ctx);

    const mem_buf = if (ir_ptr[len_usize] == 0)
        api.create_mem_buf_range(@ptrCast(ir_ptr), len_usize, name_p, 1)
    else
        api.create_mem_buf_range_copy(@ptrCast(ir_ptr), len_usize, name_p);
    if (mem_buf == null) return "ERR:LLVMCreateMemoryBuffer failed";
    defer api.dispose_mem_buf(mem_buf);

    var mod: LLVMModuleRef = null;
    var parse_err: ?[*:0]u8 = null;
    if (api.parse_ir_in_ctx2(ctx, mem_buf, &mod, &parse_err) != 0) {
        defer if (parse_err) |m| api.dispose_msg(m);
        return formatPrefixed("ERR:LLVMParseIRInContext2: ", if (parse_err) |m| mem.span(m) else "parse failure");
    }
    defer api.dispose_module(mod);
    const parse_us = @max(@as(i64, 0), monotonicNowUs() - t0);

    return runOnModule(
        ctx,
        mod,
        parse_us,
        out_p,
        triple_p,
        mcpu_p,
        mattr_p,
        passes_p,
        cg_opt_level,
        reloc_pic,
        emit_mode,
        sanitize_mode,
        inline_threshold,
        disable_outliner,
    );
}

pub export fn tky_llvm_inproc_compile_bc_file(
    in_bc_path: ?[*:0]const u8,
    out_path: ?[*:0]const u8,
    triple: ?[*:0]const u8,
    mcpu: ?[*:0]const u8,
    mattr: ?[*:0]const u8,
    passes: ?[*:0]const u8,
    cg_opt_level: i64,
    reloc_pic: i64,
    emit_mode: i64,
    sanitize_mode: i64,
    disable_outliner: i64,
) callconv(.c) [*:0]const u8 {
    if (!ensureInit()) return "UNAVAILABLE:libLLVM not loaded";
    if (emit_mode == 2 and g_api.write_thinlto_bc == null) return "UNAVAILABLE:missing libtky_llvm_thinlto";
    const in_p = in_bc_path orelse return "ERR:null in_bc_path";
    const out_p = out_path orelse return "ERR:null out_path";
    const triple_p = triple orelse "";
    const mcpu_p = mcpu orelse "";
    const mattr_p = mattr orelse "";
    const passes_p = passes orelse "";

    const api = &g_api;
    const t0 = monotonicNowUs();
    const ctx = api.context_create() orelse return "ERR:LLVMContextCreate failed";
    defer api.context_dispose(ctx);

    var mem_buf: LLVMMemoryBufferRef = null;
    var io_err: ?[*:0]u8 = null;
    if (api.create_mem_buf_file(in_p, &mem_buf, &io_err) != 0) {
        defer if (io_err) |m| api.dispose_msg(m);
        return formatPrefixed("ERR:read bitcode: ", if (io_err) |m| mem.span(m) else "open failure");
    }
    defer api.dispose_mem_buf(mem_buf);

    var mod: LLVMModuleRef = null;
    if (api.parse_bc_in_ctx2(ctx, mem_buf, &mod) != 0) {
        return "ERR:LLVMParseBitcodeInContext2 failed";
    }
    defer api.dispose_module(mod);
    const parse_us = @max(@as(i64, 0), monotonicNowUs() - t0);

    return runOnModule(
        ctx,
        mod,
        parse_us,
        out_p,
        triple_p,
        mcpu_p,
        mattr_p,
        passes_p,
        cg_opt_level,
        reloc_pic,
        emit_mode,
        sanitize_mode,
        -1,
        disable_outliner,
    );
}

// ---- Compile-time ABI guard against translated headers ----

fn assertAbiType(comptime expected: type, comptime actual: type) void {
    if (expected == actual) return;
    switch (@typeInfo(expected)) {
        .pointer => |ep| switch (@typeInfo(actual)) {
            .pointer => |ap| {
                if (ap.size == .c and ep.attrs.@"const" == ap.attrs.@"const" and ep.child == ap.child) return;
            },
            else => {},
        },
        .optional => |eo| switch (@typeInfo(actual)) {
            .pointer => |ap| {
                if (ap.size == .c) return assertAbiType(eo.child, actual);
            },
            else => {},
        },
        else => {},
    }
    @compileError("C ABI type mismatch: expected " ++ @typeName(expected) ++ ", got " ++ @typeName(actual));
}

fn assertFnAbi(comptime expected: type, comptime actual: type) void {
    const ei = @typeInfo(expected).@"fn";
    const ai = @typeInfo(actual).@"fn";
    if (!ei.attrs.@"callconv".eql(.c) or !ai.attrs.@"callconv".eql(.c)) {
        @compileError("expected C calling convention");
    }
    if (ei.param_types.len != ai.param_types.len) @compileError("parameter count mismatch");
    inline for (ei.param_types, ai.param_types) |ep, ap| {
        assertAbiType(ep.?, ap.?);
    }
    assertAbiType(ei.return_type.?, ai.return_type.?);
}

pub fn assertCAbi(comptime hdr: type) void {
    assertFnAbi(@TypeOf(tky_llvm_inproc_available), @TypeOf(hdr.tky_llvm_inproc_available));
    assertFnAbi(@TypeOf(tky_llvm_inproc_has_thinlto), @TypeOf(hdr.tky_llvm_inproc_has_thinlto));
    assertFnAbi(@TypeOf(tky_llvm_inproc_compile_ir), @TypeOf(hdr.tky_llvm_inproc_compile_ir));
    assertFnAbi(@TypeOf(tky_llvm_inproc_compile_bc_file), @TypeOf(hdr.tky_llvm_inproc_compile_bc_file));
}

comptime {
    if (@sizeOf(i64) != 8) @compileError("i64 must be 8 bytes");
    _ = &tky_llvm_inproc_available;
    _ = &tky_llvm_inproc_has_thinlto;
    _ = &tky_llvm_inproc_compile_ir;
    _ = &tky_llvm_inproc_compile_bc_file;
}

// ---- Unit tests (run inside nix develop where TKY_LIBLLVM_PATH is set) ----

fn readFileBytesAlloc(allocator: mem.Allocator, path: [*:0]const u8) ![]u8 {
    const fp = c.fopen(path, "rb") orelse return error.OpenFailed;
    defer _ = c.fclose(fp);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = c.fread(&buf, 1, buf.len, fp);
        if (n == 0) break;
        try list.appendSlice(allocator, buf[0..n]);
    }
    return list.toOwnedSlice(allocator);
}

fn isBitcodeMagic(bytes: []const u8) bool {
    if (bytes.len < 4) return false;
    return (bytes[0] == 0x42 and bytes[1] == 0x43 and bytes[2] == 0xc0 and bytes[3] == 0xde) or
        (bytes[0] == 0xde and bytes[1] == 0xc0 and bytes[2] == 0x17 and bytes[3] == 0x0b);
}

test "in-process libLLVM compiles native obj, bc, thinlto bc, wasm32, and rejects invalid IR" {
    if (tky_llvm_inproc_available() != 1) return error.SkipZigTest;

    const sample_ir: [*:0]const u8 =
        "define i32 @tky_add(i32 %a, i32 %b) {\n  %c = add i32 %a, %b\n  ret i32 %c\n}\n";
    const ir_len: i64 = @intCast(mem.span(sample_ir).len);
    const native_triple: [*:0]const u8 = if (is_darwin) "arm64-apple-macosx14.0.0" else "x86_64-unknown-linux-gnu";
    const out_obj: [*:0]const u8 = "/tmp/tky-llvm-inproc-zig-test.o";
    const out_bc: [*:0]const u8 = "/tmp/tky-llvm-inproc-zig-test.bc";
    const out_thin: [*:0]const u8 = "/tmp/tky-llvm-inproc-zig-thin.bc";
    const out_wasm: [*:0]const u8 = "/tmp/tky-llvm-inproc-zig-wasm.o";
    defer {
        _ = c.unlink(out_obj);
        _ = c.unlink(out_bc);
        _ = c.unlink(out_thin);
        _ = c.unlink(out_wasm);
    }

    const r_obj = mem.span(tky_llvm_inproc_compile_ir(sample_ir, ir_len, "t.ll", out_obj, native_triple, "", "", "default<O2>", 2, 1, 0, 0, -1, 0));
    try std.testing.expect(mem.startsWith(u8, r_obj, "OK:"));

    const r_bc = mem.span(tky_llvm_inproc_compile_ir(sample_ir, ir_len, "t.ll", out_bc, native_triple, "", "", "default<O2>", 2, 1, 1, 0, -1, 0));
    try std.testing.expect(mem.startsWith(u8, r_bc, "OK:"));
    const bc_bytes = try readFileBytesAlloc(std.testing.allocator, out_bc);
    defer std.testing.allocator.free(bc_bytes);
    try std.testing.expect(isBitcodeMagic(bc_bytes));

    try std.testing.expectEqual(@as(i64, 1), tky_llvm_inproc_has_thinlto());
    const r_thin = mem.span(tky_llvm_inproc_compile_ir(sample_ir, ir_len, "t.ll", out_thin, native_triple, "", "", "default<O2>", 2, 1, 2, 0, -1, 0));
    try std.testing.expect(mem.startsWith(u8, r_thin, "OK:"));
    const thin_bytes = try readFileBytesAlloc(std.testing.allocator, out_thin);
    defer std.testing.allocator.free(thin_bytes);
    try std.testing.expect(isBitcodeMagic(thin_bytes));

    const r_wasm = mem.span(tky_llvm_inproc_compile_ir(sample_ir, ir_len, "w.ll", out_wasm, "wasm32-unknown-unknown", "", "+tail-call,+simd128,+bulk-memory,+nontrapping-fptoint,+sign-ext", "default<O2>", 2, 0, 0, 0, -1, 0));
    try std.testing.expect(mem.startsWith(u8, r_wasm, "OK:"));

    const bad_ir: [*:0]const u8 = "define i32 @broken( { ret }";
    const r_bad = mem.span(tky_llvm_inproc_compile_ir(bad_ir, @intCast(mem.span(bad_ir).len), "bad.ll", out_obj, native_triple, "", "", "", 0, 1, 0, 0, -1, 0));
    try std.testing.expect(mem.startsWith(u8, r_bad, "ERR:"));
}

test "in-process libLLVM parallel compilation produces byte-identical deterministic objects" {
    if (tky_llvm_inproc_available() != 1) return error.SkipZigTest;

    const paths = [_][*:0]const u8{
        "/tmp/tky-llvm-inproc-par-0.o",
        "/tmp/tky-llvm-inproc-par-1.o",
        "/tmp/tky-llvm-inproc-par-2.o",
        "/tmp/tky-llvm-inproc-par-3.o",
    };
    defer for (paths) |p| {
        _ = c.unlink(p);
    };

    const Worker = struct {
        path: [*:0]const u8,
        ok: bool = false,
        fn run(self: *@This()) void {
            const ir: [*:0]const u8 =
                "define i32 @tky_par(i32 %x) {\n  %y = mul i32 %x, 3\n  %z = add i32 %y, 7\n  ret i32 %z\n}\n";
            const triple: [*:0]const u8 = if (is_darwin) "arm64-apple-macosx14.0.0" else "x86_64-unknown-linux-gnu";
            const res = mem.span(tky_llvm_inproc_compile_ir(ir, @intCast(mem.span(ir).len), "par.ll", self.path, triple, "", "", "default<O2>", 2, 1, 0, 0, -1, 0));
            self.ok = mem.startsWith(u8, res, "OK:");
        }
    };

    var workers = [_]Worker{
        .{ .path = paths[0] },
        .{ .path = paths[1] },
        .{ .path = paths[2] },
        .{ .path = paths[3] },
    };
    var threads: [4]std.Thread = undefined;
    for (&workers, 0..) |*w, i| {
        threads[i] = try std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, Worker.run, .{w});
    }
    for (&threads) |*t| t.join();
    for (&workers) |w| try std.testing.expect(w.ok);

    const ref_bytes = try readFileBytesAlloc(std.testing.allocator, paths[0]);
    defer std.testing.allocator.free(ref_bytes);
    for (paths[1..]) |p| {
        const bytes = try readFileBytesAlloc(std.testing.allocator, p);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualSlices(u8, ref_bytes, bytes);
    }
}
