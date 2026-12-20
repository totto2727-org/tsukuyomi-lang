use std::path::PathBuf;
use tky_syntax::ast::{BinOp, UnOp};

pub type LocalId = usize;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ForeignTy {
    Int,
    Bool,
    String,
    Unit,
    SlabInt,
    Val,
}

#[derive(Debug, Clone)]
pub struct MirForeignDecl {
    pub c_symbol: String,
    pub params: Vec<ForeignTy>,
    pub ret: ForeignTy,
}

#[derive(Debug, Clone)]
pub struct MirTsCapOpDesc {
    pub name: String,
    pub op_idx: u32,
    pub param_tys: Vec<ForeignTy>,
    pub ret_ty: ForeignTy,
}

#[derive(Debug, Clone)]
pub enum MirTsCapKind {
    User {
        cap_slot: u32,
        ops: Vec<MirTsCapOpDesc>,
    },
    BuiltinClock,
    BuiltinIo,
}

#[derive(Debug, Clone)]
pub struct MirTsCapDesc {
    pub name: String,
    pub kind: MirTsCapKind,
}

#[derive(Debug, Clone)]
pub struct MirTsForeignDecl {
    pub id: usize,
    pub filename: String,
    pub ts_source: String,
    pub export_name: String,
    pub params: Vec<ForeignTy>,
    pub ret: ForeignTy,
    pub allowed_caps: Vec<MirTsCapDesc>,
    pub ts_eval_error_tag: u32,
}

#[derive(Debug, Clone)]
pub struct MirExport {
    pub pkg_path: String,
    pub fn_name: String,
    pub c_symbol: String,
    pub param_count: usize,
}

#[derive(Debug, Clone)]
pub struct MirProgram {
    pub module_name: String,
    pub functions: Vec<MirFn>,
    pub closures: Vec<MirClosureFn>,
    pub foreign_decls: Vec<MirForeignDecl>,
    pub ts_foreign_decls: Vec<MirTsForeignDecl>,
    pub exports: Vec<MirExport>,
    pub c_sources: Vec<PathBuf>,
    pub native_libs: Vec<PathBuf>,
    pub entry_fn: String,
}

#[derive(Debug, Clone)]
pub struct MirFn {
    pub symbol: String,
    pub params: Vec<String>,
    pub locals_count: usize,
    pub body: Vec<MirStmt>,
    pub ret_local: LocalId,
}

#[derive(Debug, Clone)]
pub struct MirClosureFn {
    pub symbol: String,
    pub capture_count: usize,
    pub param_count: usize,
    pub locals_count: usize,
    pub body: Vec<MirStmt>,
    pub ret_local: LocalId,
}

#[derive(Debug, Clone)]
pub enum MirStmt {
    /// Insert `tky_safepoint(ctx)` cooperative yield & cancellation check
    Safepoint,
    /// Perceus RC: retain copy from src local/param/capture into dst local
    AssignCopy { dst: LocalId, src: MirPlace },
    /// Perceus RC: explicit release of a local (resets to unit)
    Release(LocalId),
    /// Constants
    ConstInt { dst: LocalId, value: i64 },
    ConstBool { dst: LocalId, value: bool },
    ConstString { dst: LocalId, value: String },
    ConstUnit { dst: LocalId },
    /// Operators
    Unary { dst: LocalId, op: UnOp, operand: LocalId },
    Binary { dst: LocalId, op: BinOp, lhs: LocalId, rhs: LocalId },
    /// Heap Box (Record / ADT / Tuple / Error)
    MakeBox { dst: LocalId, kind: BoxKind, tag: u32, fields: Vec<LocalId> },
    BoxGet { dst: LocalId, target: LocalId, index: u32 },
    BoxTag { dst: LocalId, target: LocalId },
    /// List
    MakeList { dst: LocalId, elems: Vec<LocalId> },
    /// Closure
    MakeClosure { dst: LocalId, fn_symbol: String, captures: Vec<LocalId> },
    /// Direct top-level call
    CallDirect { dst: LocalId, symbol: String, args: Vec<LocalId>, env_var: Option<String> },
    /// Indirect closure call
    CallClosure { dst: LocalId, closure: LocalId, args: Vec<LocalId>, env_var: Option<String> },
    /// Builtin runtime call
    CallBuiltin { dst: LocalId, builtin: BuiltinOp, args: Vec<LocalId>, env_var: Option<String> },
    /// Foreign C / Rust FFI call (zero-copy Slab pointer when ForeignTy::SlabInt)
    CallForeign {
        dst: LocalId,
        c_symbol: String,
        args: Vec<(LocalId, ForeignTy)>,
        ret: ForeignTy,
    },
    /// Foreign TypeScript call executed in-process via embedded expo/ibex VM
    CallForeignTs {
        dst: LocalId,
        decl_id: usize,
        args: Vec<(LocalId, ForeignTy)>,
        ret: ForeignTy,
        env_var: Option<String>,
    },
    /// Capability operation lookup from TkyEnv
    CapGetOp { dst: LocalId, cap_slot: u32, op_idx: u32, env_var: Option<String> },
    /// Layer construction / merge
    MakeLayerSingle { dst: LocalId, cap_slot: u32, vtable: LocalId },
    MakeLayerEffect { dst: LocalId, cap_slot: u32, build_fn: LocalId },
    MakeLayerScoped {
        dst: LocalId,
        cap_slot: u32,
        acquire_fn: LocalId,
        release_fn: LocalId,
        make_fn: LocalId,
    },
    LayerMerge { dst: LocalId, base: LocalId, other: LocalId },
    /// Evidence passing: create child env with layer applied, run body, store result in dst
    WithLayerEnv {
        env_name: String,
        parent_env: Option<String>,
        layer: LocalId,
        body: Vec<MirStmt>,
    },
    /// Raise typed error (sets out->value = retain(err_local), returns TKY_DONE_ERR)
    Raise { err: LocalId },
    /// Control flow: If
    If {
        cond: LocalId,
        then_body: Vec<MirStmt>,
        else_body: Vec<MirStmt>,
        dst: LocalId,
        then_val: LocalId,
        else_val: LocalId,
    },
    /// Catch block: runs `try_body`; if status == TKY_DONE_ERR, matches `err_local` against error tags
    Catch {
        try_body: Vec<MirStmt>,
        try_val: LocalId,
        err_local: LocalId,
        arms: Vec<MirCatchArm>,
        dst: LocalId,
    },
    /// Pattern match branch
    Match {
        scrutinee: LocalId,
        arms: Vec<MirMatchArm>,
        dst: LocalId,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BoxKind {
    Record,
    Adt,
    Tuple,
    Error,
}

#[derive(Debug, Clone)]
pub enum MirPlace {
    Local(LocalId),
    Param(usize),
    Capture(usize),
}

#[derive(Debug, Clone)]
pub struct MirCatchArm {
    /// `None` means wildcard catch-all
    pub error_tag: Option<u32>,
    pub err_bind: Option<LocalId>,
    pub field_binds: Vec<(u32, LocalId)>,
    pub body: Vec<MirStmt>,
    pub result_val: LocalId,
}

#[derive(Debug, Clone)]
pub struct MirMatchArm {
    pub cond: MirPatCond,
    pub binds: Vec<(Vec<u32>, LocalId)>,
    pub body: Vec<MirStmt>,
    pub result_val: LocalId,
}

#[derive(Debug, Clone)]
pub enum MirPatCond {
    Always,
    IntEq(i64),
    BoolEq(bool),
    StrEq(String),
    TagEq(u32),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BuiltinOp {
    IoPrintln,
    IoPrint,
    IoEprintln,
    IoReadLine,
    IoReadBytes,
    ClockSleepMs,
    ClockNowMs,
    FiberYieldNow,
    FiberWorkerId,
    FiberFork,
    FiberJoin,
    FiberZip,
    FiberAll,
    FiberRace,
    ClockTimeout,
    ScopeAcquireRelease,
    ScopeEnsuring,
    ScopeOnInterrupt,
    LayerProvide,
    ScheduleRecurs,
    ScheduleSpaced,
    ScheduleExponential,
    ScheduleMaxRetries,
    ScheduleRetry,
    DeferredMake,
    DeferredSucceed,
    DeferredAwait,
    QueueBounded,
    QueueUnbounded,
    QueueOffer,
    QueueTake,
    QueueSize,
    SemaphoreMake,
    SemaphoreWithPermits,
    SlabFromList,
    SlabLen,
    SlabGet,
    IntToString,
    StrConcat,
    StrLen,
    StrByteAt,
    StrSlice,
    StrFromByte,
    StrParseInt,
    StrContains,
    StrStartsWith,
    StrEndsWith,
    StrTrim,
    StrSplit,
    BufNew,
    BufPushStr,
    BufPushByte,
    BufLen,
    BufToString,
    VecNew,
    VecPush,
    VecGet,
    VecSet,
    VecLen,
    VecToList,
    MapNew,
    MapSet,
    MapGetOr,
    MapHas,
    MapRemove,
    MapKeys,
    FsReadFile,
    FsWriteFile,
    FsWriteBuf,
    FsListDir,
    FsIsDir,
    FsExists,
    FsMkdirAll,
    EnvArgs,
    EnvGetOr,
    ProcRun,
    ProcCapture,
    ListLen,
    ListGet,
    ListMap,
    ListFold,
    TestAssertEq,
    TestAssertTrue,
    RtLiveAllocations,
    RefNew,
    RefGet,
    RefSet,
    RefInc,
}
