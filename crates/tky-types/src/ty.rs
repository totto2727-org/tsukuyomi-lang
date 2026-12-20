use std::collections::{BTreeMap, BTreeSet};
use std::fmt;

pub type PkgId = usize;
pub type TyVarId = usize;

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct DefId {
    pub pkg: PkgId,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum CapId {
    Builtin(String), // "Io", "Clock"
    User(DefId),
}

impl fmt::Display for CapId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CapId::Builtin(s) => write!(f, "{}", s),
            CapId::User(d) => write!(f, "{}", d.name),
        }
    }
}

pub const BUILTIN_REFINEMENT_ERROR_TAG: u32 = 900_001;
pub const BUILTIN_IO_ERROR_TAG: u32 = 900_002;
pub const BUILTIN_TS_EVAL_ERROR_TAG: u32 = 900_003;
pub const BUILTIN_TIMEOUT_ERROR_TAG: u32 = 900_004;

pub fn builtin_refinement_error_id() -> DefId {
    DefId {
        pkg: usize::MAX,
        name: "RefinementError".to_string(),
    }
}

pub fn builtin_io_error_id() -> DefId {
    DefId {
        pkg: usize::MAX,
        name: "IoError".to_string(),
    }
}

pub fn builtin_ts_eval_error_id() -> DefId {
    DefId {
        pkg: usize::MAX,
        name: "TsEvalError".to_string(),
    }
}

pub fn builtin_timeout_error_id() -> DefId {
    DefId {
        pkg: usize::MAX,
        name: "TimeoutError".to_string(),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct EffectRow {
    pub errors: BTreeSet<DefId>,
    pub caps: BTreeSet<CapId>,
    pub has_linear_resource: bool,
}

impl EffectRow {
    pub fn pure() -> Self {
        Self::default()
    }

    pub fn linear() -> Self {
        Self {
            errors: BTreeSet::new(),
            caps: BTreeSet::new(),
            has_linear_resource: true,
        }
    }

    pub fn union(&mut self, other: &EffectRow) {
        self.errors.extend(other.errors.iter().cloned());
        self.caps.extend(other.caps.iter().cloned());
        self.has_linear_resource |= other.has_linear_resource;
    }

    pub fn merged(&self, other: &EffectRow) -> Self {
        let mut out = self.clone();
        out.union(other);
        out
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Ty {
    Int,
    Bool,
    String,
    Unit,
    Never,
    Ref,
    Buf,
    Schedule,
    Semaphore,
    Var(TyVarId),
    Param(String),
    Tuple(Vec<Ty>),
    List(Box<Ty>),
    Vec(Box<Ty>),
    Map(Box<Ty>),
    Slab(Box<Ty>),
    Deferred(Box<Ty>),
    Queue(Box<Ty>),
    Fiber(Box<Ty>, EffectRow),
    Named(DefId),
    Applied(DefId, Vec<Ty>),
    Refined(DefId, Box<Ty>),
    Error(DefId),
    OpTable(BTreeMap<String, Ty>),
    Layer {
        provides: BTreeSet<CapId>,
        errors: BTreeSet<DefId>,
        requires: BTreeSet<CapId>,
    },
    Fn {
        params: Vec<Ty>,
        ret: Box<Ty>,
        effects: EffectRow,
    },
}

impl fmt::Display for Ty {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Ty::Int => write!(f, "Int"),
            Ty::Bool => write!(f, "Bool"),
            Ty::String => write!(f, "String"),
            Ty::Unit => write!(f, "Unit"),
            Ty::Never => write!(f, "Never"),
            Ty::Ref => write!(f, "Ref"),
            Ty::Buf => write!(f, "Buf"),
            Ty::Schedule => write!(f, "Schedule"),
            Ty::Semaphore => write!(f, "Semaphore"),
            Ty::Var(id) => write!(f, "?t{}", id),
            Ty::Param(name) => write!(f, "{}", name),
            Ty::Tuple(elems) => {
                write!(f, "(")?;
                for (i, e) in elems.iter().enumerate() {
                    if i > 0 {
                        write!(f, ", ")?;
                    }
                    write!(f, "{}", e)?;
                }
                write!(f, ")")
            }
            Ty::List(inner) => write!(f, "List {}", inner),
            Ty::Vec(inner) => write!(f, "Vec {}", inner),
            Ty::Map(inner) => write!(f, "Map {}", inner),
            Ty::Slab(inner) => write!(f, "Slab {}", inner),
            Ty::Deferred(inner) => write!(f, "Deferred {}", inner),
            Ty::Queue(inner) => write!(f, "Queue {}", inner),
            Ty::Fiber(inner, _) => write!(f, "Fiber {}", inner),
            Ty::Named(d) => write!(f, "{}", d.name),
            Ty::Applied(d, args) => {
                write!(f, "{}", d.name)?;
                for a in args {
                    write!(f, " {}", a)?;
                }
                Ok(())
            }
            Ty::Refined(d, _) => write!(f, "{}", d.name),
            Ty::Error(d) => write!(f, "error {}", d.name),
            Ty::OpTable(ops) => {
                let names: Vec<_> = ops.keys().cloned().collect();
                write!(f, "{{ {} }}", names.join(", "))
            }
            Ty::Layer { provides, errors, requires } => {
                let p: Vec<_> = provides.iter().map(|c| c.to_string()).collect();
                let r: Vec<_> = requires.iter().map(|c| c.to_string()).collect();
                write!(f, "Layer {{{}}}", p.join(", "))?;
                if !errors.is_empty() {
                    let es: Vec<_> = errors.iter().map(|e| e.name.as_str()).collect();
                    write!(f, " ! [{}]", es.join(" | "))?;
                }
                write!(f, " with {{{}}}", r.join(", "))
            }
            Ty::Fn { params, ret, effects } => {
                for p in params {
                    write!(f, "{} -> ", p)?;
                }
                write!(f, "{}", ret)?;
                if !effects.errors.is_empty() {
                    let es: Vec<_> = effects.errors.iter().map(|e| e.name.as_str()).collect();
                    write!(f, " ! [{}]", es.join(" | "))?;
                }
                if !effects.caps.is_empty() {
                    let cs: Vec<_> = effects.caps.iter().map(|c| c.to_string()).collect();
                    write!(f, " with {{{}}}", cs.join(", "))?;
                }
                Ok(())
            }
        }
    }
}
