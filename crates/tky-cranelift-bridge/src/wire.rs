//! Standalone JSON wire schema (`MirWireProgram`) for `tky-cranelift-bridge`.
//!
//! Zero dependencies on any `tky-*` crate. Designed to be emitted by the pure-`.tky`
//! self-hosted compiler and lowered directly to native Mach-O/ELF `.o` files via Cranelift.

use serde::Deserialize;

pub type LocalId = usize;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireForeignTy {
    Int,
    Bool,
    String,
    Unit,
    SlabInt,
    Val,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MirWireForeignDecl {
    pub c_symbol: String,
    #[serde(default)]
    pub params: Vec<WireForeignTy>,
    pub ret: WireForeignTy,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MirWireExport {
    pub pkg_path: String,
    pub fn_name: String,
    pub c_symbol: String,
    pub param_count: usize,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MirWireProgram {
    #[serde(default)]
    pub module_name: String,
    #[serde(default)]
    pub functions: Vec<MirWireFn>,
    #[serde(default)]
    pub closures: Vec<MirWireClosureFn>,
    #[serde(default)]
    pub foreign_decls: Vec<MirWireForeignDecl>,
    #[serde(default)]
    pub exports: Vec<MirWireExport>,
    #[serde(default)]
    pub entry_fn: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MirWireFn {
    pub symbol: String,
    #[serde(default)]
    pub params: Vec<String>,
    pub locals_count: usize,
    #[serde(default)]
    pub body: Vec<WireStmt>,
    pub ret_local: LocalId,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MirWireClosureFn {
    pub symbol: String,
    pub capture_count: usize,
    pub param_count: usize,
    pub locals_count: usize,
    #[serde(default)]
    pub body: Vec<WireStmt>,
    pub ret_local: LocalId,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireUnOp {
    Neg,
    Not,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireBinOp {
    Add,
    Sub,
    Mul,
    Div,
    Mod,
    Eq,
    Neq,
    Lt,
    Le,
    Gt,
    Ge,
    And,
    Or,
    Concat,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireBoxKind {
    Record,
    Adt,
    Tuple,
    Error,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "kind")]
pub enum WirePlace {
    Local { index: LocalId },
    Param { index: usize },
    Capture { index: usize },
}

#[derive(Debug, Clone, Deserialize)]
pub struct WireForeignArg {
    pub local: LocalId,
    pub ty: WireForeignTy,
}

#[derive(Debug, Clone, Deserialize)]
pub struct WireFieldBind {
    pub index: u32,
    pub local: LocalId,
}

#[derive(Debug, Clone, Deserialize)]
pub struct WireCatchArm {
    #[serde(default)]
    pub error_tag: Option<u32>,
    #[serde(default)]
    pub err_bind: Option<LocalId>,
    #[serde(default)]
    pub field_binds: Vec<WireFieldBind>,
    #[serde(default)]
    pub body: Vec<WireStmt>,
    pub result_val: LocalId,
}

#[derive(Debug, Clone, Deserialize)]
pub struct WirePatBind {
    pub path: Vec<u32>,
    pub local: LocalId,
}

#[derive(Debug, Clone, Deserialize)]
pub struct WireMatchArm {
    pub cond: WirePatCond,
    #[serde(default)]
    pub binds: Vec<WirePatBind>,
    #[serde(default)]
    pub body: Vec<WireStmt>,
    pub result_val: LocalId,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "kind")]
pub enum WirePatCond {
    Always,
    IntEq { value: i64 },
    BoolEq { value: bool },
    StrEq { value: String },
    TagEq { tag: u32 },
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "op")]
pub enum WireStmt {
    Safepoint,
    AssignCopy {
        dst: LocalId,
        src: WirePlace,
    },
    Release {
        local: LocalId,
    },
    ConstInt {
        dst: LocalId,
        value: i64,
    },
    ConstBool {
        dst: LocalId,
        value: bool,
    },
    ConstString {
        dst: LocalId,
        value: String,
    },
    ConstUnit {
        dst: LocalId,
    },
    Unary {
        dst: LocalId,
        unop: WireUnOp,
        operand: LocalId,
    },
    Binary {
        dst: LocalId,
        binop: WireBinOp,
        lhs: LocalId,
        rhs: LocalId,
    },
    MakeBox {
        dst: LocalId,
        kind: WireBoxKind,
        tag: u32,
        #[serde(default)]
        fields: Vec<LocalId>,
    },
    BoxGet {
        dst: LocalId,
        target: LocalId,
        index: u32,
    },
    BoxTag {
        dst: LocalId,
        target: LocalId,
    },
    MakeList {
        dst: LocalId,
        #[serde(default)]
        elems: Vec<LocalId>,
    },
    MakeClosure {
        dst: LocalId,
        fn_symbol: String,
        #[serde(default)]
        captures: Vec<LocalId>,
    },
    CallDirect {
        dst: LocalId,
        symbol: String,
        #[serde(default)]
        args: Vec<LocalId>,
        #[serde(default)]
        env_var: Option<String>,
    },
    CallClosure {
        dst: LocalId,
        closure: LocalId,
        #[serde(default)]
        args: Vec<LocalId>,
        #[serde(default)]
        env_var: Option<String>,
    },
    CallBuiltin {
        dst: LocalId,
        builtin: WireBuiltinOp,
        #[serde(default)]
        args: Vec<LocalId>,
        #[serde(default)]
        env_var: Option<String>,
    },
    CallForeign {
        dst: LocalId,
        c_symbol: String,
        #[serde(default)]
        args: Vec<WireForeignArg>,
        ret: WireForeignTy,
    },
    CallForeignTs {
        dst: LocalId,
        decl_id: usize,
        #[serde(default)]
        args: Vec<WireForeignArg>,
        ret: WireForeignTy,
        #[serde(default)]
        env_var: Option<String>,
    },
    CapGetOp {
        dst: LocalId,
        cap_slot: u32,
        op_idx: u32,
        #[serde(default)]
        env_var: Option<String>,
    },
    MakeLayerSingle {
        dst: LocalId,
        cap_slot: u32,
        vtable: LocalId,
    },
    MakeLayerEffect {
        dst: LocalId,
        cap_slot: u32,
        build_fn: LocalId,
    },
    MakeLayerScoped {
        dst: LocalId,
        cap_slot: u32,
        acquire_fn: LocalId,
        release_fn: LocalId,
        make_fn: LocalId,
    },
    LayerMerge {
        dst: LocalId,
        base: LocalId,
        other: LocalId,
    },
    WithLayerEnv {
        env_name: String,
        #[serde(default)]
        parent_env: Option<String>,
        layer: LocalId,
        #[serde(default)]
        body: Vec<WireStmt>,
    },
    Raise {
        err: LocalId,
    },
    If {
        cond: LocalId,
        #[serde(default)]
        then_body: Vec<WireStmt>,
        #[serde(default)]
        else_body: Vec<WireStmt>,
        dst: LocalId,
        then_val: LocalId,
        else_val: LocalId,
    },
    Catch {
        #[serde(default)]
        try_body: Vec<WireStmt>,
        try_val: LocalId,
        err_local: LocalId,
        #[serde(default)]
        arms: Vec<WireCatchArm>,
        dst: LocalId,
    },
    Match {
        scrutinee: LocalId,
        #[serde(default)]
        arms: Vec<WireMatchArm>,
        dst: LocalId,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireBuiltinOp {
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
    FsWriteBuffer,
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
    RtCowReuses,
    RefNew,
    RefGet,
    RefSet,
    RefInc,
    ArrayEmpty,
    ArrayFromList,
    ArrayToList,
    ArrayLen,
    ArrayGet,
    ArrayGetOpt,
    ArrayPush,
    ArraySet,
    ArraySlice,
    ArrayConcat,
    ArrayMap,
    ArrayFold,
    ArrayFilter,
    ImapEmpty,
    ImapLen,
    ImapHas,
    ImapGetOpt,
    ImapGetOr,
    ImapSet,
    ImapRemove,
    ImapKeys,
    ImapValues,
    ImapEntries,
    ImapFromList,
    ImapToList,
    SetEmpty,
    SetLen,
    SetHas,
    SetAdd,
    SetRemove,
    SetUnion,
    SetDiff,
    SetFromList,
    SetToList,
    SetToArray,
    MutArrayNew,
    MutArrayWithCapacity,
    MutArrayLen,
    MutArrayGet,
    MutArraySet,
    MutArrayPush,
    MutArrayPop,
    MutArrayClear,
    MutArrayToArray,
    MutArrayFromArray,
    MutArrayToList,
    MutArrayFromList,
    MutMapNew,
    MutMapLen,
    MutMapHas,
    MutMapGetOpt,
    MutMapGetOr,
    MutMapSet,
    MutMapRemove,
    MutMapClear,
    MutMapKeys,
    MutMapValues,
    MutMapToMap,
    MutMapFromMap,
    MutSetNew,
    MutSetLen,
    MutSetHas,
    MutSetAdd,
    MutSetRemove,
    MutSetClear,
    MutSetToSet,
    MutSetFromSet,
    MutSetToList,
    MutBufNew,
    MutBufWithCapacity,
    MutBufLen,
    MutBufByteAt,
    MutBufPushByte,
    MutBufPushStr,
    MutBufSlice,
    MutBufClear,
    MutBufToString,
    MutBufFromString,
}
