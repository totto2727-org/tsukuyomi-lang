//! Standalone JSON wire schema (`MirWireProgram`) for `tky-cranelift-bridge`.
//!
//! Zero dependencies on any `tky-*` crate. Designed to be emitted by the pure-`.tky`
//! self-hosted compiler and lowered directly to native Mach-O/ELF `.o` files via Cranelift.

use cranelift_codegen::ir::{types, Type};
use serde::{de, Deserialize, Deserializer};
use std::fmt;

pub type LocalId = usize;
pub type SimdLocalId = usize;

fn default_chunk_elems() -> i64 {
    2048
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum WireSimdElem {
    I8,
    U8,
    I16,
    U16,
    I32,
    U32,
    I64,
    U64,
    F32,
    F64,
}

impl WireSimdElem {
    pub fn elem_bytes(self) -> u16 {
        match self {
            WireSimdElem::I8 | WireSimdElem::U8 => 1,
            WireSimdElem::I16 | WireSimdElem::U16 => 2,
            WireSimdElem::I32 | WireSimdElem::U32 | WireSimdElem::F32 => 4,
            WireSimdElem::I64 | WireSimdElem::U64 | WireSimdElem::F64 => 8,
        }
    }

    pub fn elem_code(self) -> u8 {
        match self {
            WireSimdElem::I8 => 0,
            WireSimdElem::U8 => 1,
            WireSimdElem::I16 => 2,
            WireSimdElem::U16 => 3,
            WireSimdElem::I32 => 4,
            WireSimdElem::U32 => 5,
            WireSimdElem::I64 => 6,
            WireSimdElem::U64 => 7,
            WireSimdElem::F32 => 8,
            WireSimdElem::F64 => 9,
        }
    }

    pub fn is_signed(self) -> bool {
        matches!(
            self,
            WireSimdElem::I8 | WireSimdElem::I16 | WireSimdElem::I32 | WireSimdElem::I64
        )
    }

    pub fn is_float(self) -> bool {
        matches!(self, WireSimdElem::F32 | WireSimdElem::F64)
    }

    pub fn mask_elem(self) -> WireSimdElem {
        match self {
            WireSimdElem::F32 => WireSimdElem::I32,
            WireSimdElem::F64 => WireSimdElem::I64,
            other => other,
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "I8" => Some(WireSimdElem::I8),
            "U8" => Some(WireSimdElem::U8),
            "I16" => Some(WireSimdElem::I16),
            "U16" => Some(WireSimdElem::U16),
            "I32" => Some(WireSimdElem::I32),
            "U32" => Some(WireSimdElem::U32),
            "I64" => Some(WireSimdElem::I64),
            "U64" => Some(WireSimdElem::U64),
            "F32" => Some(WireSimdElem::F32),
            "F64" => Some(WireSimdElem::F64),
            _ => None,
        }
    }

    pub fn cl_chunk_ty(self) -> Type {
        match self {
            WireSimdElem::I8 | WireSimdElem::U8 => types::I8X16,
            WireSimdElem::I16 | WireSimdElem::U16 => types::I16X8,
            WireSimdElem::I32 | WireSimdElem::U32 => types::I32X4,
            WireSimdElem::I64 | WireSimdElem::U64 => types::I64X2,
            WireSimdElem::F32 => types::F32X4,
            WireSimdElem::F64 => types::F64X2,
        }
    }

    pub fn cl_int_chunk_ty(self) -> Type {
        match self {
            WireSimdElem::I8 | WireSimdElem::U8 => types::I8X16,
            WireSimdElem::I16 | WireSimdElem::U16 => types::I16X8,
            WireSimdElem::I32 | WireSimdElem::U32 | WireSimdElem::F32 => types::I32X4,
            WireSimdElem::I64 | WireSimdElem::U64 | WireSimdElem::F64 => types::I64X2,
        }
    }

    pub fn cl_scalar_ty(self) -> Type {
        match self {
            WireSimdElem::I8 | WireSimdElem::U8 => types::I8,
            WireSimdElem::I16 | WireSimdElem::U16 => types::I16,
            WireSimdElem::I32 | WireSimdElem::U32 => types::I32,
            WireSimdElem::I64 | WireSimdElem::U64 => types::I64,
            WireSimdElem::F32 => types::F32,
            WireSimdElem::F64 => types::F64,
        }
    }

    pub fn native128_lanes(self) -> u16 {
        16 / self.elem_bytes()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct WireSimdTy {
    pub elem: WireSimdElem,
    pub lanes: u16,
}

impl WireSimdTy {
    pub fn new(elem: WireSimdElem, lanes: u16) -> Self {
        Self { elem, lanes }
    }

    pub fn parse_str(s: &str) -> Result<Self, String> {
        let (e_str, l_str) = s
            .split_once('x')
            .ok_or_else(|| format!("invalid Simd type `{}`", s))?;
        let elem = WireSimdElem::parse(e_str)
            .ok_or_else(|| format!("unknown Simd element `{}`", e_str))?;
        let lanes: u16 = l_str
            .parse()
            .map_err(|_| format!("invalid Simd lane count `{}` in `{}`", l_str, s))?;
        if lanes == 0 || !lanes.is_power_of_two() || lanes > 64 {
            return Err(format!("invalid Simd lane count {} in `{}`", lanes, s));
        }
        Ok(Self { elem, lanes })
    }

    pub fn elem_bytes(self) -> u16 {
        self.elem.elem_bytes()
    }

    pub fn lane_bytes(self) -> i64 {
        i64::from(self.elem.elem_bytes())
    }

    pub fn total_bytes(self) -> u16 {
        self.elem.elem_bytes() * self.lanes
    }

    pub fn chunk_count(self) -> usize {
        let tb = usize::from(self.total_bytes());
        if tb <= 16 {
            1
        } else {
            tb.div_ceil(16)
        }
    }

    pub fn chunk_lanes(self) -> u16 {
        let nat = self.elem.native128_lanes();
        if self.lanes <= nat {
            self.lanes
        } else {
            nat
        }
    }

    pub fn is_sub128(self) -> bool {
        self.total_bytes() < 16
    }

    pub fn is_signed(self) -> bool {
        self.elem.is_signed()
    }

    pub fn is_float(self) -> bool {
        self.elem.is_float()
    }

    pub fn elem_code(self) -> u8 {
        self.elem.elem_code()
    }

    pub fn mask_ty(self) -> WireSimdTy {
        WireSimdTy {
            elem: self.elem.mask_elem(),
            lanes: self.lanes,
        }
    }

    pub fn chunk_ty(self) -> WireSimdTy {
        WireSimdTy {
            elem: self.elem,
            lanes: self.elem.native128_lanes(),
        }
    }

    pub fn cl_chunk_ty(self) -> Type {
        self.elem.cl_chunk_ty()
    }
}

impl<'de> Deserialize<'de> for WireSimdTy {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        struct SimdTyVisitor;
        impl<'de> de::Visitor<'de> for SimdTyVisitor {
            type Value = WireSimdTy;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a portable SIMD type string like I8x16, F32x8, or I32x16")
            }
            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E>
            where
                E: de::Error,
            {
                WireSimdTy::parse_str(v).map_err(E::custom)
            }
        }
        deserializer.deserialize_str(SimdTyVisitor)
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct WireSimdLocalTy {
    pub local: LocalId,
    pub ty: WireSimdTy,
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
    ReduceAddI64,
    Dot,
    DotI64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum WireSimdConvertOp {
    Cast,
    WidenLo,
    WidenHi,
    NarrowPair,
    // Legacy names kept for existing unit tests:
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
    MutBuf,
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

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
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
    Simd(WireSimdTy),
}

impl<'de> Deserialize<'de> for WireValTy {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        struct ValTyVisitor;
        impl<'de> de::Visitor<'de> for ValTyVisitor {
            type Value = WireValTy;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a WireValTy string such as Val, Int, F32, or Simd:F32x4")
            }
            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E>
            where
                E: de::Error,
            {
                if let Some(rest) = v.strip_prefix("Simd:") {
                    let sty = WireSimdTy::parse_str(rest).map_err(E::custom)?;
                    return Ok(WireValTy::Simd(sty));
                }
                match v {
                    "Val" => Ok(WireValTy::Val),
                    "Int" => Ok(WireValTy::Int),
                    "Bool" => Ok(WireValTy::Bool),
                    "Unit" => Ok(WireValTy::Unit),
                    "Obj" => Ok(WireValTy::Obj),
                    "I8" => Ok(WireValTy::I8),
                    "I16" => Ok(WireValTy::I16),
                    "I32" => Ok(WireValTy::I32),
                    "U8" => Ok(WireValTy::U8),
                    "U16" => Ok(WireValTy::U16),
                    "U32" => Ok(WireValTy::U32),
                    "U64" => Ok(WireValTy::U64),
                    "F32" => Ok(WireValTy::F32),
                    "F64" => Ok(WireValTy::F64),
                    other => Err(E::custom(format!("unknown WireValTy `{}`", other))),
                }
            }
        }
        deserializer.deserialize_str(ValTyVisitor)
    }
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
    pub simd_local_tys: Vec<WireSimdLocalTy>,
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
    pub simd_local_tys: Vec<WireSimdLocalTy>,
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
    SimdZero {
        dst: SimdLocalId,
        ty: WireSimdTy,
    },
    SimdFromLanes {
        dst: SimdLocalId,
        ty: WireSimdTy,
        #[serde(default)]
        lanes: Vec<LocalId>,
    },
    SimdFromArray {
        dst: SimdLocalId,
        ty: WireSimdTy,
        arr: LocalId,
    },
    SimdFromList {
        dst: SimdLocalId,
        ty: WireSimdTy,
        list: LocalId,
    },
    SimdToArray {
        dst: LocalId,
        ty: WireSimdTy,
        vec: SimdLocalId,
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
    SimdExtractLaneDyn {
        dst: LocalId,
        ty: WireSimdTy,
        vec: SimdLocalId,
        lane: LocalId,
    },
    SimdInsertLane {
        dst: SimdLocalId,
        ty: WireSimdTy,
        vec: SimdLocalId,
        #[serde(alias = "scalar")]
        val: LocalId,
        lane: u8,
    },
    SimdInsertLaneDyn {
        dst: SimdLocalId,
        ty: WireSimdTy,
        vec: SimdLocalId,
        lane: LocalId,
        val: LocalId,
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
    SimdStoreSlab {
        dst: LocalId,
        ty: WireSimdTy,
        slab: LocalId,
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
    SimdFma {
        dst: SimdLocalId,
        ty: WireSimdTy,
        a: SimdLocalId,
        b: SimdLocalId,
        c: SimdLocalId,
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
        #[serde(alias = "cond")]
        cmpop: WireSimdCmpOp,
        lhs: SimdLocalId,
        rhs: SimdLocalId,
    },
    SimdTest {
        dst: LocalId,
        ty: WireSimdTy,
        testop: WireSimdTestOp,
        #[serde(alias = "src")]
        vec: SimdLocalId,
    },
    SimdShuffle {
        dst: SimdLocalId,
        ty: WireSimdTy,
        a: SimdLocalId,
        b: SimdLocalId,
        idx: SimdLocalId,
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
        #[serde(default)]
        src_ty: Option<WireSimdTy>,
        #[serde(default)]
        dst_ty: Option<WireSimdTy>,
        cvtop: WireSimdConvertOp,
        #[serde(alias = "src")]
        lhs: SimdLocalId,
        #[serde(default)]
        rhs: Option<SimdLocalId>,
    },
    SimdBox {
        dst: LocalId,
        ty: WireSimdTy,
        src: SimdLocalId,
    },
    SimdUnbox {
        dst: SimdLocalId,
        ty: WireSimdTy,
        src: LocalId,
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
    FsListDirLstat,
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
    SysJobs,
    ProcSetJobs,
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
    RtHash,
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
    MutBufPushStrSlice,
    MutBufPushInt,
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
