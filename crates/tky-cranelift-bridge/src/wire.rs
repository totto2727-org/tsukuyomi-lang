//! Standalone JSON wire schema (`MirWireProgram`) for `tky-cranelift-bridge`.
//!
//! Zero dependencies on any `tky-*` crate. Designed to be emitted by the pure-`.tky`
//! self-hosted compiler and lowered directly to native Mach-O/ELF `.o` files via Cranelift.

use serde::Deserialize;

pub type LocalId = usize;
pub type SimdLocalId = usize;

fn default_chunk_elems() -> i64 {
    2048
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireSimdTy {
    I8x16,
    U8x16,
    I16x8,
    U16x8,
    I32x4,
    U32x4,
    I64x2,
    U64x2,
    F32x4,
    F64x2,
}

impl WireSimdTy {
    pub fn lanes(self) -> u8 {
        match self {
            WireSimdTy::I8x16 | WireSimdTy::U8x16 => 16,
            WireSimdTy::I16x8 | WireSimdTy::U16x8 => 8,
            WireSimdTy::I32x4 | WireSimdTy::U32x4 | WireSimdTy::F32x4 => 4,
            WireSimdTy::I64x2 | WireSimdTy::U64x2 | WireSimdTy::F64x2 => 2,
        }
    }

    pub fn lane_bytes(self) -> i64 {
        match self {
            WireSimdTy::I8x16 | WireSimdTy::U8x16 => 1,
            WireSimdTy::I16x8 | WireSimdTy::U16x8 => 2,
            WireSimdTy::I32x4 | WireSimdTy::U32x4 | WireSimdTy::F32x4 => 4,
            WireSimdTy::I64x2 | WireSimdTy::U64x2 | WireSimdTy::F64x2 => 8,
        }
    }

    pub fn is_signed(self) -> bool {
        matches!(
            self,
            WireSimdTy::I8x16 | WireSimdTy::I16x8 | WireSimdTy::I32x4 | WireSimdTy::I64x2
        )
    }

    pub fn is_float(self) -> bool {
        matches!(self, WireSimdTy::F32x4 | WireSimdTy::F64x2)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireSimdBufKind {
    Slab,
    MutBuf,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireSimdUnaryOp {
    Neg,
    Abs,
    Sqrt,
    Not,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireSimdBinaryOp {
    Add,
    Sub,
    Mul,
    Div,
    AddSat,
    SubSat,
    Min,
    Max,
    And,
    Or,
    Xor,
    Swizzle,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireSimdShiftOp {
    Shl,
    Sshr,
    Ushr,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireSimdCmpOp {
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireSimdTestOp {
    Bitmask,
    AnyTrue,
    AllTrue,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireSimdReduceOp {
    ReduceAdd,
    Dot,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireSimdConvertOp {
    I32x4ToF32x4,
    U32x4ToF32x4,
    F32x4ToI32x4Sat,
    F32x4ToU32x4Sat,
    I8x16WidenLowToI16x8,
    I8x16WidenHighToI16x8,
    U8x16WidenLowToU16x8,
    U8x16WidenHighToU16x8,
    I16x8WidenLowToI32x4,
    I16x8WidenHighToI32x4,
    U16x8WidenLowToU32x4,
    U16x8WidenHighToU32x4,
    I32x4WidenLowToI64x2,
    I32x4WidenHighToI64x2,
    U32x4WidenLowToU64x2,
    U32x4WidenHighToU64x2,
}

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

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireValTy {
    #[default]
    Val,
    Int,
    Bool,
    Unit,
    Obj,
    I8,
    I16,
    I32,
    U8,
    U16,
    U32,
    U64,
    F32,
    F64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireNumTy {
    I8,
    I16,
    I32,
    I64,
    U8,
    U16,
    U32,
    U64,
    F32,
    F64,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MirWireTsCapOpDesc {
    pub name: String,
    pub op_idx: u32,
    #[serde(default)]
    pub param_tys: Vec<WireForeignTy>,
    pub ret_ty: WireForeignTy,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum MirWireTsCapKind {
    User,
    Clock,
    Io,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MirWireTsCapDesc {
    pub name: String,
    pub kind: MirWireTsCapKind,
    #[serde(default)]
    pub cap_slot: u32,
    #[serde(default)]
    pub ops: Vec<MirWireTsCapOpDesc>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MirWireTsForeignDecl {
    pub id: usize,
    pub filename: String,
    pub ts_source: String,
    pub export_name: String,
    #[serde(default)]
    pub params: Vec<WireForeignTy>,
    pub ret: WireForeignTy,
    #[serde(default)]
    pub allowed_caps: Vec<MirWireTsCapDesc>,
    pub ts_eval_error_tag: u32,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MirWireExternFastSig {
    pub symbol: String,
    #[serde(default)]
    pub param_tys: Vec<WireValTy>,
    #[serde(default)]
    pub ret_ty: WireValTy,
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
    pub ts_foreign_decls: Vec<MirWireTsForeignDecl>,
    #[serde(default)]
    pub exports: Vec<MirWireExport>,
    #[serde(default)]
    pub extern_fast_sigs: Vec<MirWireExternFastSig>,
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
    pub simd_locals_count: usize,
    #[serde(default)]
    pub body: Vec<WireStmt>,
    pub ret_local: LocalId,
    #[serde(default)]
    pub is_fast: bool,
    #[serde(default)]
    pub param_tys: Vec<WireValTy>,
    #[serde(default)]
    pub ret_ty: WireValTy,
    #[serde(default)]
    pub local_tys: Vec<WireValTy>,
    #[serde(default)]
    pub invariant_obj_params: Vec<bool>,
    #[serde(default)]
    pub borrowed_param: Vec<i32>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MirWireClosureFn {
    pub symbol: String,
    pub capture_count: usize,
    pub param_count: usize,
    pub locals_count: usize,
    #[serde(default)]
    pub simd_locals_count: usize,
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
    ConstNum {
        dst: LocalId,
        num_ty: WireNumTy,
        bits: i64,
    },
    NumUnary {
        dst: LocalId,
        num_ty: WireNumTy,
        unop: WireUnOp,
        operand: LocalId,
    },
    NumBinary {
        dst: LocalId,
        num_ty: WireNumTy,
        binop: WireBinOp,
        lhs: LocalId,
        rhs: LocalId,
    },
    NumCast {
        dst: LocalId,
        src_ty: WireNumTy,
        dst_ty: WireNumTy,
        operand: LocalId,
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
    BinarySafe {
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
    CallBuiltinUnchecked {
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
    SimdSplat {
        dst: SimdLocalId,
        ty: WireSimdTy,
        scalar: LocalId,
    },
    SimdConst {
        dst: SimdLocalId,
        ty: WireSimdTy,
        bytes: [u8; 16],
    },
    SimdExtractLane {
        dst: LocalId,
        ty: WireSimdTy,
        vec: SimdLocalId,
        lane: u8,
    },
    SimdInsertLane {
        dst: SimdLocalId,
        ty: WireSimdTy,
        vec: SimdLocalId,
        scalar: LocalId,
        lane: u8,
    },
    SimdLoad {
        dst: SimdLocalId,
        ty: WireSimdTy,
        buf_kind: WireSimdBufKind,
        buf: LocalId,
        byte_offset: LocalId,
        #[serde(default)]
        aligned: bool,
    },
    SimdStore {
        ty: WireSimdTy,
        buf_kind: WireSimdBufKind,
        buf: LocalId,
        byte_offset: LocalId,
        src: SimdLocalId,
        #[serde(default)]
        aligned: bool,
    },
    SimdScalarLoad {
        dst: LocalId,
        ty: WireSimdTy,
        buf_kind: WireSimdBufKind,
        buf: LocalId,
        byte_offset: LocalId,
    },
    SimdScalarStore {
        ty: WireSimdTy,
        buf_kind: WireSimdBufKind,
        buf: LocalId,
        byte_offset: LocalId,
        src: LocalId,
    },
    SimdUnary {
        dst: SimdLocalId,
        ty: WireSimdTy,
        unop: WireSimdUnaryOp,
        src: SimdLocalId,
    },
    SimdBinary {
        dst: SimdLocalId,
        ty: WireSimdTy,
        binop: WireSimdBinaryOp,
        lhs: SimdLocalId,
        rhs: SimdLocalId,
    },
    SimdShift {
        dst: SimdLocalId,
        ty: WireSimdTy,
        shiftop: WireSimdShiftOp,
        vec: SimdLocalId,
        shift: LocalId,
    },
    SimdBitselect {
        dst: SimdLocalId,
        ty: WireSimdTy,
        mask: SimdLocalId,
        on_true: SimdLocalId,
        on_false: SimdLocalId,
    },
    SimdCmp {
        dst: SimdLocalId,
        ty: WireSimdTy,
        cond: WireSimdCmpOp,
        lhs: SimdLocalId,
        rhs: SimdLocalId,
    },
    SimdTest {
        dst: LocalId,
        ty: WireSimdTy,
        testop: WireSimdTestOp,
        src: SimdLocalId,
    },
    SimdReduce {
        dst: LocalId,
        ty: WireSimdTy,
        reduceop: WireSimdReduceOp,
        lhs: SimdLocalId,
        #[serde(default)]
        rhs: Option<SimdLocalId>,
    },
    SimdConvert {
        dst: SimdLocalId,
        cvtop: WireSimdConvertOp,
        src: SimdLocalId,
    },
    SimdCheckOverlap {
        dst: LocalId,
        buf_a_kind: WireSimdBufKind,
        buf_a: LocalId,
        offset_a: LocalId,
        len_a: LocalId,
        buf_b_kind: WireSimdBufKind,
        buf_b: LocalId,
        offset_b: LocalId,
        len_b: LocalId,
    },
    StripMinedLoop {
        index_local: LocalId,
        start: LocalId,
        end: LocalId,
        step: i64,
        #[serde(default = "default_chunk_elems")]
        chunk_elems: i64,
        #[serde(default)]
        body: Vec<WireStmt>,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireBuiltinOp {
    IoPrintln,
    IoPrint,
    IoEprintln,
    IoReadLine,
    IoReadBytes,
    IoReadStdinBytes,
    IoWriteStdoutBytes,
    IoIsTty,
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
    FsReadFile,
    FsWriteFile,
    FsWriteBuffer,
    FsLstat,
    FsStat,
    FsListDirTypes,
    FsReadBytes,
    FsWriteBytes,
    FsAppendBytes,
    FsListDir,
    FsIsDir,
    FsExists,
    FsMkdirAll,
    FsRemoveAll,
    FsReadlink,
    FsChmod,
    FsMkdtemp,
    EnvArgs,
    EnvGetOr,
    EnvEntries,
    SysRandomBytes,
    SysUmask,
    SysUid,
    SysExit,
    ProcRun,
    ProcCapture,
    ProcSetExitCode,
    ListLen,
    ListGet,
    ListMap,
    ListFold,
    TestAssertEq,
    TestAssertTrue,
    RtLiveAllocations,
    RtCowReuses,
    RtTodoPanic,
    RtContractPanic,
    CovInit,
    CovHit,
    CovDump,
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
    ArrayConcatChunks,
    ArrayMap,
    ArrayFold,
    ArrayFilter,
    ArrayTabulate,
    ArrayMapWithIndex,
    ArrayParallelFill,
    ArrayParallelMap,
    ArrayParallelMapWithIndex,
    ArrayParallelFillChunked,
    ArrayParallelMapChunked,
    ArrayParallelMapWithIndexChunked,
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
    MutBufSetByte,
    MutBufPushByte,
    MutBufPushStr,
    MutBufSlice,
    MutBufIndexOfByte,
    MutBufClear,
    MutBufToString,
    MutBufFromString,
    SlabAllocBytes,
    SlabAllocI64,
    SlabByteLen,
    SlabIsAligned64,
    MutBufResizeZero,
    MutBufIsAligned64,
    U64ToString,
    F64ToString,
    F64ToJsonString,
    F64Parse,
    F64Sqrt,
    F64Floor,
    F64Ceil,
    F64Round,
    F64Trunc,
    F64Abs,
    F64Min,
    F64Max,
    F64IsNaN,
    F64IsInf,
    F64IsFinite,
    F64ToBits,
    F64FromBits,
    F32ToString,
    F32ToJsonString,
    F32Parse,
    F32Sqrt,
    F32Floor,
    F32Ceil,
    F32Round,
    F32Trunc,
    F32Abs,
    F32Min,
    F32Max,
    F32IsNaN,
    F32IsInf,
    F32IsFinite,
    F32ToBits,
    F32FromBits,
    ArrayGetOr,
    ArrayUnsafeGet,
    ArraySetOpt,
    ArrayUnsafeSet,
    ArraySliceOpt,
    ArraySliceClamped,
    ArrayUnsafeSlice,
    ListGetOpt,
    ListGetOr,
    ListUnsafeGet,
    SlabGetOpt,
    SlabGetOr,
    SlabUnsafeGet,
    MutArrayGetOpt,
    MutArrayGetOr,
    MutArrayUnsafeGet,
    MutArraySetOpt,
    MutArrayUnsafeSet,
    MutMapWithCapacity,
    MutSetWithCapacity,
    MutBufByteAtOpt,
    MutBufByteAtOr,
    MutBufUnsafeByteAt,
    MutBufSetByteOpt,
    MutBufUnsafeSetByte,
    MutBufSliceOpt,
    MutBufSliceClamped,
    MutBufUnsafeSlice,
    StrByteAtOpt,
    StrByteAtOr,
    StrUnsafeByteAt,
    StrSliceOpt,
    StrSliceClamped,
    StrUnsafeSlice,
    StrParseIntOpt,
    StrParseIntOr,
    StrUnsafeParseInt,
    F64ParseOpt,
    F64UnsafeParse,
    F32ParseOpt,
    F32UnsafeParse,
    IntWrappingShl,
    IntWrappingShr,
    IntUnsafeDiv,
    IntUnsafeMod,
}
