#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Span {
    pub line: usize,
    pub col: usize,
    pub start: usize,
    pub end: usize,
}

impl Span {
    pub fn dummy() -> Self {
        Self { line: 1, col: 1, start: 0, end: 0 }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Visibility {
    Private,
    Pub,
    PubAll,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QualifiedName {
    /// `None` for local package symbols, `Some("alias")` for `@alias.name`
    pub alias: Option<String>,
    pub name: String,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModuleFile {
    pub decls: Vec<Decl>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Decl {
    TypeAdt(TypeAdtDecl),
    TypeRefinement(TypeRefinementDecl),
    Record(RecordDecl),
    Error(ErrorDecl),
    Capability(CapabilityDecl),
    Layer(LayerDecl),
    Flow(FlowDecl),
    ForeignFn(ForeignFnDecl),
    FnSig(FnSigDecl),
    FnDef(FnDefDecl),
    Test(TestDecl),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TypeRefinementDecl {
    pub vis: Visibility,
    pub name: String,
    pub base_ty: TypeExpr,
    pub predicate: Expr,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FlowDecl {
    pub vis: Visibility,
    pub name: String,
    pub adt: QualifiedName,
    pub init: String,
    pub steps: Vec<FlowStep>,
    pub terminals: Vec<String>,
    pub invariants: Vec<FlowInvariant>,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FlowStep {
    pub name: String,
    pub from: String,
    pub to: String,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FlowInvariant {
    pub name: String,
    pub expr: Expr,
    pub span: Span,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ForeignAbi {
    C,
    Rust,
    Ts,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ForeignFnDecl {
    pub vis: Visibility,
    pub abi: ForeignAbi,
    /// Relative module path for `foreign ts "./mod.ts" "exportName"` (None for `c`/`rust`).
    pub module_path: Option<String>,
    pub symbol: String,
    pub name: String,
    pub ty: TypeExpr,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TypeAdtDecl {
    pub vis: Visibility,
    pub name: String,
    pub type_params: Vec<String>,
    pub variants: Vec<VariantDecl>,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VariantDecl {
    pub name: String,
    pub fields: Vec<TypeExpr>,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecordDecl {
    pub vis: Visibility,
    pub name: String,
    pub fields: Vec<FieldDecl>,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FieldDecl {
    pub name: String,
    pub ty: TypeExpr,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ErrorDecl {
    pub vis: Visibility,
    pub name: String,
    pub fields: Vec<FieldDecl>,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CapabilityDecl {
    pub vis: Visibility,
    pub is_multishot: bool,
    pub name: String,
    pub ops: Vec<CapOpDecl>,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CapOpDecl {
    pub name: String,
    pub ty: TypeExpr,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LayerKind {
    Pure {
        ops: Vec<LayerOpImpl>,
    },
    Effect {
        body: Expr,
    },
    Scoped {
        acquire: Box<Expr>,
        release: Box<Expr>,
        make: Box<Expr>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LayerDecl {
    pub vis: Visibility,
    pub name: String,
    pub provides: QualifiedName,
    pub errors: Vec<QualifiedName>,
    pub requires: Vec<QualifiedName>,
    pub kind: LayerKind,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LayerOpImpl {
    pub name: String,
    pub body: Expr,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FnSigDecl {
    pub vis: Visibility,
    pub name: String,
    pub ty: TypeExpr,
    pub requires: Vec<Expr>,
    pub ensures: Vec<Expr>,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Param {
    pub name: String,
    pub ty: Option<TypeExpr>,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FnDefDecl {
    pub vis: Visibility,
    pub name: String,
    pub params: Vec<Param>,
    pub ret_ty: Option<TypeExpr>,
    pub errors: Option<Vec<QualifiedName>>,
    pub caps: Option<Vec<QualifiedName>>,
    pub requires: Vec<Expr>,
    pub ensures: Vec<Expr>,
    pub body: Expr,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TestDecl {
    pub name: String,
    pub body: Expr,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TypeExpr {
    Named(QualifiedName),
    Var(String, Span),
    App {
        head: QualifiedName,
        args: Vec<TypeExpr>,
        span: Span,
    },
    Tuple(Vec<TypeExpr>, Span),
    Fn {
        params: Vec<TypeExpr>,
        ret: Box<TypeExpr>,
        errors: Vec<QualifiedName>,
        caps: Vec<QualifiedName>,
        span: Span,
    },
    Unit(Span),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Pattern {
    Wildcard(Span),
    Var(String, Span),
    Int(i64, Span),
    Bool(bool, Span),
    String(String, Span),
    Unit(Span),
    Tuple(Vec<Pattern>, Span),
    Ctor {
        name: QualifiedName,
        args: Vec<Pattern>,
        span: Span,
    },
    Record {
        name: QualifiedName,
        fields: Vec<(String, Option<Pattern>)>,
        span: Span,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BinOp {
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UnOp {
    Neg,
    Not,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MatchArm {
    pub pat: Pattern,
    pub body: Expr,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Stmt {
    Let {
        pat: Pattern,
        ty: Option<TypeExpr>,
        value: Box<Expr>,
        span: Span,
    },
    Expr(Expr),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HandleOpArm {
    pub cap: QualifiedName,
    pub op: String,
    pub params: Vec<String>,
    pub k_param: String,
    pub body: Expr,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Expr {
    Int(i64, Span),
    Bool(bool, Span),
    String(String, Span),
    Unit(Span),
    Var(QualifiedName),
    /// Capability op invocation like `AuditLog.record` or `@worker.AuditLog.record`
    CapOp {
        cap: QualifiedName,
        op: String,
        span: Span,
    },
    /// Anonymous capability op map `{ op1 = ..., op2 = ... }` for effect/scoped layers
    OpTable {
        ops: Vec<LayerOpImpl>,
        span: Span,
    },
    RecordLit {
        name: QualifiedName,
        fields: Vec<(String, Expr)>,
        span: Span,
    },
    FieldAccess {
        target: Box<Expr>,
        field: String,
        span: Span,
    },
    Tuple(Vec<Expr>, Span),
    List(Vec<Expr>, Span),
    Block(Vec<Stmt>, Span),
    Lambda {
        params: Vec<Param>,
        body: Box<Expr>,
        span: Span,
    },
    App {
        callee: Box<Expr>,
        args: Vec<Expr>,
        span: Span,
    },
    Unary {
        op: UnOp,
        expr: Box<Expr>,
        span: Span,
    },
    Binary {
        op: BinOp,
        lhs: Box<Expr>,
        rhs: Box<Expr>,
        span: Span,
    },
    If {
        cond: Box<Expr>,
        then_branch: Box<Expr>,
        else_branch: Box<Expr>,
        span: Span,
    },
    Match {
        scrutinee: Box<Expr>,
        arms: Vec<MatchArm>,
        span: Span,
    },
    Raise {
        expr: Box<Expr>,
        span: Span,
    },
    Catch {
        expr: Box<Expr>,
        arms: Vec<MatchArm>,
        span: Span,
    },
    Provide {
        layer: Box<Expr>,
        body: Box<Expr>,
        span: Span,
    },
    ProvideMerge {
        base: Box<Expr>,
        other: Box<Expr>,
        span: Span,
    },
    Handle {
        body: Box<Expr>,
        op_arms: Vec<HandleOpArm>,
        return_arm: Option<(String, Box<Expr>)>,
        span: Span,
    },
}

impl Expr {
    pub fn span(&self) -> Span {
        match self {
            Expr::Int(_, s)
            | Expr::Bool(_, s)
            | Expr::String(_, s)
            | Expr::Unit(s)
            | Expr::CapOp { span: s, .. }
            | Expr::OpTable { span: s, .. }
            | Expr::RecordLit { span: s, .. }
            | Expr::FieldAccess { span: s, .. }
            | Expr::Tuple(_, s)
            | Expr::List(_, s)
            | Expr::Block(_, s)
            | Expr::Lambda { span: s, .. }
            | Expr::App { span: s, .. }
            | Expr::Unary { span: s, .. }
            | Expr::Binary { span: s, .. }
            | Expr::If { span: s, .. }
            | Expr::Match { span: s, .. }
            | Expr::Raise { span: s, .. }
            | Expr::Catch { span: s, .. }
            | Expr::Provide { span: s, .. }
            | Expr::ProvideMerge { span: s, .. }
            | Expr::Handle { span: s, .. } => *s,
            Expr::Var(q) => q.span,
        }
    }
}
