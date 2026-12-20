use crate::ast::*;
use crate::lexer::{Token, TokenKind};
use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParseError {
    pub span: Span,
    pub message: String,
}

impl fmt::Display for ParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "parse error at {}:{}: {}", self.span.line, self.span.col, self.message)
    }
}

impl std::error::Error for ParseError {}

pub struct Parser {
    tokens: Vec<Token>,
    pos: usize,
}

impl Parser {
    pub fn new(tokens: Vec<Token>) -> Self {
        Self { tokens, pos: 0 }
    }

    fn peek(&self) -> &Token {
        self.tokens.get(self.pos).unwrap_or_else(|| self.tokens.last().unwrap())
    }

    fn peek_next(&self) -> Option<&Token> {
        self.tokens.get(self.pos + 1)
    }

    fn prev_span(&self) -> Span {
        if self.pos > 0 {
            self.tokens[self.pos - 1].span
        } else {
            self.peek().span
        }
    }

    fn bump(&mut self) -> Token {
        let tok = self.peek().clone();
        if self.pos + 1 < self.tokens.len() {
            self.pos += 1;
        }
        tok
    }

    fn check(&self, kind: &TokenKind) -> bool {
        &self.peek().kind == kind
    }

    fn eat(&mut self, kind: &TokenKind) -> bool {
        if self.check(kind) {
            self.bump();
            true
        } else {
            false
        }
    }

    fn expect(&mut self, kind: &TokenKind) -> Result<Token, ParseError> {
        if self.check(kind) {
            Ok(self.bump())
        } else {
            let t = self.peek();
            Err(ParseError {
                span: t.span,
                message: format!("expected {:?}, found {:?}", kind, t.kind),
            })
        }
    }

    fn expect_lower_ident(&mut self) -> Result<(String, Span), ParseError> {
        let t = self.peek().clone();
        match t.kind {
            TokenKind::LowerIdent(s) => {
                self.bump();
                Ok((s, t.span))
            }
            TokenKind::KwAll => {
                self.bump();
                Ok(("all".to_string(), t.span))
            }
            _ => Err(ParseError {
                span: t.span,
                message: format!("expected lowercase identifier, found {:?}", t.kind),
            }),
        }
    }

    fn expect_member_name(&mut self) -> Result<(String, Span), ParseError> {
        let t = self.peek().clone();
        let name = match t.kind {
            TokenKind::LowerIdent(s) | TokenKind::UpperIdent(s) => s,
            TokenKind::KwAll => "all".to_string(),
            TokenKind::KwRecord => "record".to_string(),
            TokenKind::KwError => "error".to_string(),
            TokenKind::KwType => "type".to_string(),
            TokenKind::KwLayer => "layer".to_string(),
            TokenKind::KwCapability => "capability".to_string(),
            TokenKind::KwTest => "test".to_string(),
            _ => {
                return Err(ParseError {
                    span: t.span,
                    message: format!("expected member name, found {:?}", t.kind),
                });
            }
        };
        self.bump();
        Ok((name, t.span))
    }

    fn expect_upper_ident(&mut self) -> Result<(String, Span), ParseError> {
        let t = self.peek().clone();
        match t.kind {
            TokenKind::UpperIdent(s) => {
                self.bump();
                Ok((s, t.span))
            }
            _ => Err(ParseError {
                span: t.span,
                message: format!("expected uppercase identifier, found {:?}", t.kind),
            }),
        }
    }

    fn parse_qualified_name(&mut self) -> Result<QualifiedName, ParseError> {
        let t = self.peek().clone();
        match t.kind {
            TokenKind::AtIdent(alias) => {
                self.bump();
                self.expect(&TokenKind::Dot)?;
                let (name, end_span) = self.expect_member_name()?;
                Ok(QualifiedName {
                    alias: Some(alias),
                    name,
                    span: Span {
                        line: t.span.line,
                        col: t.span.col,
                        start: t.span.start,
                        end: end_span.end,
                    },
                })
            }
            TokenKind::LowerIdent(name) | TokenKind::UpperIdent(name) => {
                self.bump();
                Ok(QualifiedName { alias: None, name, span: t.span })
            }
            TokenKind::KwAll => {
                self.bump();
                Ok(QualifiedName { alias: None, name: "all".to_string(), span: t.span })
            }
            _ => Err(ParseError {
                span: t.span,
                message: format!("expected identifier, found {:?}", t.kind),
            }),
        }
    }

    fn parse_qualified_upper(&mut self) -> Result<QualifiedName, ParseError> {
        let t = self.peek().clone();
        match t.kind {
            TokenKind::AtIdent(alias) => {
                self.bump();
                self.expect(&TokenKind::Dot)?;
                let (name, end_span) = self.expect_upper_ident()?;
                Ok(QualifiedName {
                    alias: Some(alias),
                    name,
                    span: Span {
                        line: t.span.line,
                        col: t.span.col,
                        start: t.span.start,
                        end: end_span.end,
                    },
                })
            }
            TokenKind::UpperIdent(name) => {
                self.bump();
                Ok(QualifiedName { alias: None, name, span: t.span })
            }
            _ => Err(ParseError {
                span: t.span,
                message: format!("expected type/constructor name, found {:?}", t.kind),
            }),
        }
    }

    pub fn parse_module_file(&mut self) -> Result<ModuleFile, ParseError> {
        let mut decls = Vec::new();
        while !self.check(&TokenKind::Eof) {
            decls.push(self.parse_decl()?);
        }
        Ok(ModuleFile { decls })
    }

    fn parse_visibility(&mut self) -> Result<Visibility, ParseError> {
        if self.eat(&TokenKind::KwPub) {
            if self.eat(&TokenKind::LParen) {
                self.expect(&TokenKind::KwAll)?;
                self.expect(&TokenKind::RParen)?;
                Ok(Visibility::PubAll)
            } else {
                Ok(Visibility::Pub)
            }
        } else {
            Ok(Visibility::Private)
        }
    }

    fn parse_decl(&mut self) -> Result<Decl, ParseError> {
        let start_span = self.peek().span;
        let decl_col = start_span.col;

        if self.eat(&TokenKind::KwTest) {
            let name_tok = self.bump();
            let name = match name_tok.kind {
                TokenKind::String(s) => s,
                _ => {
                    return Err(ParseError {
                        span: name_tok.span,
                        message: "expected string test name after `test`".to_string(),
                    });
                }
            };
            self.expect(&TokenKind::Eq)?;
            let body = self.parse_block(decl_col + 1)?;
            return Ok(Decl::Test(TestDecl { name, body, span: start_span }));
        }

        let vis = self.parse_visibility()?;
        match self.peek().kind {
            TokenKind::KwType => self.parse_type_decl(vis, start_span, decl_col),
            TokenKind::KwRecord => self.parse_record_decl(vis, start_span),
            TokenKind::KwError => self.parse_error_decl(vis, start_span),
            TokenKind::KwMultishot => {
                self.bump();
                self.parse_capability_decl(vis, true, start_span, decl_col)
            }
            TokenKind::KwCapability => self.parse_capability_decl(vis, false, start_span, decl_col),
            TokenKind::KwLayer => self.parse_layer_decl(vis, LayerParseMode::Pure, start_span, decl_col),
            TokenKind::LowerIdent(ref s)
                if s == "effect"
                    && matches!(self.peek_next().map(|t| &t.kind), Some(TokenKind::KwLayer)) =>
            {
                self.bump();
                self.parse_layer_decl(vis, LayerParseMode::Effect, start_span, decl_col)
            }
            TokenKind::LowerIdent(ref s)
                if s == "scoped"
                    && matches!(self.peek_next().map(|t| &t.kind), Some(TokenKind::KwLayer)) =>
            {
                self.bump();
                self.parse_layer_decl(vis, LayerParseMode::Scoped, start_span, decl_col)
            }
            TokenKind::KwFlow => self.parse_flow_decl(vis, start_span, decl_col),
            TokenKind::KwForeign => self.parse_foreign_fn_decl(vis, start_span),
            TokenKind::KwFn => self.parse_fn_decl(vis, start_span, decl_col),
            _ => {
                let t = self.peek();
                Err(ParseError {
                    span: t.span,
                    message: format!("expected top-level declaration, found {:?}", t.kind),
                })
            }
        }
    }

    fn parse_type_decl(&mut self, vis: Visibility, start_span: Span, decl_col: usize) -> Result<Decl, ParseError> {
        self.expect(&TokenKind::KwType)?;
        let (name, _) = self.expect_upper_ident()?;
        let mut type_params = Vec::new();
        while let TokenKind::LowerIdent(tp) = self.peek().kind.clone() {
            self.bump();
            type_params.push(tp);
        }
        self.expect(&TokenKind::Eq)?;

        // Check if this is a refinement type alias: `type Amount = Int where ...`
        // Look ahead: if not starting with `|`, try parsing a base type and check for `KwWhere`.
        let saved_pos = self.pos;
        if type_params.is_empty() && !self.check(&TokenKind::Pipe) {
            if let Ok(base_ty) = self.parse_type_app_or_tuple() {
                if self.eat(&TokenKind::KwWhere) {
                    let predicate = self.parse_expr(decl_col)?;
                    return Ok(Decl::TypeRefinement(TypeRefinementDecl {
                        vis,
                        name,
                        base_ty,
                        predicate,
                        span: start_span,
                    }));
                }
            }
            self.pos = saved_pos;
        }

        let mut variants = Vec::new();
        // Optional leading `|`
        self.eat(&TokenKind::Pipe);
        loop {
            let (vname, vspan) = self.expect_upper_ident()?;
            let mut fields = Vec::new();
            while !self.check(&TokenKind::Pipe) && !self.check(&TokenKind::Eof) {
                let next = self.peek();
                if next.span.line > vspan.line && next.span.col <= decl_col {
                    break;
                }
                if self.is_type_atom_start() {
                    fields.push(self.parse_type_atom()?);
                } else {
                    break;
                }
            }
            variants.push(VariantDecl { name: vname, fields, span: vspan });
            if !self.eat(&TokenKind::Pipe) {
                break;
            }
        }
        Ok(Decl::TypeAdt(TypeAdtDecl { vis, name, type_params, variants, span: start_span }))
    }

    fn parse_flow_decl(&mut self, vis: Visibility, start_span: Span, decl_col: usize) -> Result<Decl, ParseError> {
        self.expect(&TokenKind::KwFlow)?;
        let (name, _) = self.expect_upper_ident()?;
        let (over_kw, over_span) = self.expect_lower_ident()?;
        if over_kw != "over" {
            return Err(ParseError {
                span: over_span,
                message: format!("expected `over` in flow declaration, found `{}`", over_kw),
            });
        }
        let adt = self.parse_qualified_upper()?;
        self.expect(&TokenKind::Eq)?;

        let mut init: Option<String> = None;
        let mut steps = Vec::new();
        let mut terminals = Vec::new();
        let mut invariants = Vec::new();

        let body_col = self.peek().span.col;
        while !self.check(&TokenKind::Eof) && self.peek().span.col >= body_col && self.peek().span.col > decl_col {
            let clause_col = self.peek().span.col;
            let (kw, kw_span) = self.expect_lower_ident()?;
            match kw.as_str() {
                "init" => {
                    let (v, _) = self.expect_upper_ident()?;
                    init = Some(v);
                }
                "step" => {
                    let (sname, sspan) = self.expect_lower_ident()?;
                    self.expect(&TokenKind::Colon)?;
                    let (from, _) = self.expect_upper_ident()?;
                    self.expect(&TokenKind::Arrow)?;
                    let (to, _) = self.expect_upper_ident()?;
                    steps.push(FlowStep { name: sname, from, to, span: sspan });
                }
                "terminal" => {
                    let (v, _) = self.expect_upper_ident()?;
                    terminals.push(v);
                    while self.eat(&TokenKind::Comma) {
                        let (v2, _) = self.expect_upper_ident()?;
                        terminals.push(v2);
                    }
                }
                "invariant" => {
                    let name_tok = self.bump();
                    let inv_name = match name_tok.kind {
                        TokenKind::String(s) => s,
                        TokenKind::LowerIdent(s) | TokenKind::UpperIdent(s) => s,
                        _ => {
                            return Err(ParseError {
                                span: name_tok.span,
                                message: "expected invariant name string or identifier".to_string(),
                            });
                        }
                    };
                    self.expect(&TokenKind::Eq)?;
                    let expr = self.parse_expr(clause_col)?;
                    invariants.push(FlowInvariant { name: inv_name, expr, span: kw_span });
                }
                other => {
                    return Err(ParseError {
                        span: kw_span,
                        message: format!("unexpected flow clause `{}` (expected init, step, terminal, or invariant)", other),
                    });
                }
            }
        }

        let init = init.ok_or_else(|| ParseError {
            span: start_span,
            message: format!("flow `{}` is missing `init <Variant>` clause", name),
        })?;

        Ok(Decl::Flow(FlowDecl {
            vis,
            name,
            adt,
            init,
            steps,
            terminals,
            invariants,
            span: start_span,
        }))
    }

    fn parse_foreign_fn_decl(&mut self, vis: Visibility, start_span: Span) -> Result<Decl, ParseError> {
        self.expect(&TokenKind::KwForeign)?;
        let (abi_str, abi_span) = self.expect_lower_ident()?;
        let abi = match abi_str.as_str() {
            "c" => ForeignAbi::C,
            "rust" => ForeignAbi::Rust,
            "ts" => ForeignAbi::Ts,
            other => {
                return Err(ParseError {
                    span: abi_span,
                    message: format!("expected foreign ABI `c`, `rust`, or `ts`, found `{}`", other),
                });
            }
        };
        let (module_path, symbol) = if abi == ForeignAbi::Ts {
            let mod_tok = self.bump();
            let mod_path = match mod_tok.kind {
                TokenKind::String(s) => s,
                _ => {
                    return Err(ParseError {
                        span: mod_tok.span,
                        message: "expected quoted TypeScript module path string".to_string(),
                    });
                }
            };
            let sym_tok = self.bump();
            let export_name = match sym_tok.kind {
                TokenKind::String(s) => s,
                _ => {
                    return Err(ParseError {
                        span: sym_tok.span,
                        message: "expected quoted TypeScript export name string".to_string(),
                    });
                }
            };
            (Some(mod_path), export_name)
        } else {
            let sym_tok = self.bump();
            let symbol = match sym_tok.kind {
                TokenKind::String(s) => s,
                _ => {
                    return Err(ParseError {
                        span: sym_tok.span,
                        message: "expected quoted foreign symbol string".to_string(),
                    });
                }
            };
            (None, symbol)
        };
        self.expect(&TokenKind::KwFn)?;
        let (name, _) = self.expect_lower_ident()?;
        self.expect(&TokenKind::Colon)?;
        let ty = self.parse_type_expr()?;
        Ok(Decl::ForeignFn(ForeignFnDecl {
            vis,
            abi,
            module_path,
            symbol,
            name,
            ty,
            span: start_span,
        }))
    }

    fn parse_field_list_braced(&mut self) -> Result<Vec<FieldDecl>, ParseError> {
        self.expect(&TokenKind::LBrace)?;
        let mut fields = Vec::new();
        while !self.check(&TokenKind::RBrace) && !self.check(&TokenKind::Eof) {
            let (fname, fspan) = self.expect_member_name()?;
            self.expect(&TokenKind::Colon)?;
            let ty = self.parse_type_expr()?;
            fields.push(FieldDecl { name: fname, ty, span: fspan });
            self.eat(&TokenKind::Comma);
        }
        self.expect(&TokenKind::RBrace)?;
        Ok(fields)
    }

    fn parse_record_decl(&mut self, vis: Visibility, start_span: Span) -> Result<Decl, ParseError> {
        self.expect(&TokenKind::KwRecord)?;
        let (name, _) = self.expect_upper_ident()?;
        let fields = self.parse_field_list_braced()?;
        Ok(Decl::Record(RecordDecl { vis, name, fields, span: start_span }))
    }

    fn parse_error_decl(&mut self, vis: Visibility, start_span: Span) -> Result<Decl, ParseError> {
        self.expect(&TokenKind::KwError)?;
        let (name, _) = self.expect_upper_ident()?;
        let fields = if self.check(&TokenKind::LBrace) {
            self.parse_field_list_braced()?
        } else {
            Vec::new()
        };
        Ok(Decl::Error(ErrorDecl { vis, name, fields, span: start_span }))
    }

    fn parse_capability_decl(&mut self, vis: Visibility, is_multishot: bool, start_span: Span, decl_col: usize) -> Result<Decl, ParseError> {
        self.expect(&TokenKind::KwCapability)?;
        let (name, _) = self.expect_upper_ident()?;
        let mut ops = Vec::new();
        if self.eat(&TokenKind::LBrace) {
            while !self.check(&TokenKind::RBrace) && !self.check(&TokenKind::Eof) {
                let (op_name, op_span) = self.expect_member_name()?;
                self.expect(&TokenKind::Colon)?;
                let ty = self.parse_type_expr()?;
                ops.push(CapOpDecl { name: op_name, ty, span: op_span });
                self.eat(&TokenKind::Comma);
            }
            self.expect(&TokenKind::RBrace)?;
        } else {
            // Indentation-based capability body
            let body_col = self.peek().span.col;
            if body_col > decl_col {
                while !self.check(&TokenKind::Eof) && self.peek().span.col >= body_col {
                    let (op_name, op_span) = self.expect_member_name()?;
                    self.expect(&TokenKind::Colon)?;
                    let ty = self.parse_type_expr()?;
                    ops.push(CapOpDecl { name: op_name, ty, span: op_span });
                }
            }
        }
        Ok(Decl::Capability(CapabilityDecl { vis, is_multishot, name, ops, span: start_span }))
    }

    fn parse_layer_decl(
        &mut self,
        vis: Visibility,
        mode: LayerParseMode,
        start_span: Span,
        decl_col: usize,
    ) -> Result<Decl, ParseError> {
        self.expect(&TokenKind::KwLayer)?;
        let (name, _) = self.expect_upper_ident()?;
        self.expect(&TokenKind::Colon)?;
        let provides = self.parse_qualified_upper()?;
        let errors = if self.eat(&TokenKind::Bang) {
            self.parse_error_union()?
        } else {
            Vec::new()
        };
        let requires = if self.eat(&TokenKind::KwWith) {
            self.parse_cap_set()?
        } else {
            Vec::new()
        };
        self.expect(&TokenKind::Eq)?;

        let kind = match mode {
            LayerParseMode::Pure => {
                if !errors.is_empty() {
                    return Err(ParseError {
                        span: start_span,
                        message: format!(
                            "pure `layer {}` cannot declare construction errors; use `effect layer` or `scoped layer`",
                            name
                        ),
                    });
                }
                let mut ops = Vec::new();
                if self.eat(&TokenKind::LBrace) {
                    while !self.check(&TokenKind::RBrace) && !self.check(&TokenKind::Eof) {
                        let (op_name, op_span) = self.expect_member_name()?;
                        self.expect(&TokenKind::Eq)?;
                        let body = self.parse_expr(0)?;
                        ops.push(LayerOpImpl { name: op_name, body, span: op_span });
                        self.eat(&TokenKind::Comma);
                    }
                    self.expect(&TokenKind::RBrace)?;
                } else {
                    let body_col = self.peek().span.col;
                    if body_col > decl_col {
                        while !self.check(&TokenKind::Eof) && self.peek().span.col == body_col {
                            let (op_name, op_span) = self.expect_member_name()?;
                            self.expect(&TokenKind::Eq)?;
                            let body = self.parse_block(body_col + 1)?;
                            ops.push(LayerOpImpl { name: op_name, body, span: op_span });
                        }
                    }
                }
                LayerKind::Pure { ops }
            }
            LayerParseMode::Effect => {
                let body = self.parse_block(decl_col + 1)?;
                LayerKind::Effect { body }
            }
            LayerParseMode::Scoped => {
                self.expect(&TokenKind::LBrace)?;
                let mut acquire: Option<Expr> = None;
                let mut release: Option<Expr> = None;
                let mut make: Option<Expr> = None;
                while !self.check(&TokenKind::RBrace) && !self.check(&TokenKind::Eof) {
                    let (field_name, field_span) = self.expect_member_name()?;
                    self.expect(&TokenKind::Eq)?;
                    let val = self.parse_expr(0)?;
                    match field_name.as_str() {
                        "acquire" => acquire = Some(val),
                        "release" => release = Some(val),
                        "make" => make = Some(val),
                        other => {
                            return Err(ParseError {
                                span: field_span,
                                message: format!(
                                    "unexpected field `{}` in scoped layer `{}` (expected `acquire`, `release`, or `make`)",
                                    other, name
                                ),
                            });
                        }
                    }
                    self.eat(&TokenKind::Comma);
                }
                self.expect(&TokenKind::RBrace)?;
                let acquire = acquire.ok_or_else(|| ParseError {
                    span: start_span,
                    message: format!("scoped layer `{}` is missing `acquire`", name),
                })?;
                let release = release.ok_or_else(|| ParseError {
                    span: start_span,
                    message: format!("scoped layer `{}` is missing `release`", name),
                })?;
                let make = make.ok_or_else(|| ParseError {
                    span: start_span,
                    message: format!("scoped layer `{}` is missing `make`", name),
                })?;
                LayerKind::Scoped {
                    acquire: Box::new(acquire),
                    release: Box::new(release),
                    make: Box::new(make),
                }
            }
        };
        Ok(Decl::Layer(LayerDecl {
            vis,
            name,
            provides,
            errors,
            requires,
            kind,
            span: start_span,
        }))
    }

    fn parse_contracts(&mut self, decl_col: usize) -> Result<(Vec<Expr>, Vec<Expr>), ParseError> {
        let mut requires = Vec::new();
        let mut ensures = Vec::new();
        while self.check(&TokenKind::KwRequires) || self.check(&TokenKind::KwEnsures) {
            let kw_col = self.peek().span.col;
            if kw_col < decl_col {
                break;
            }
            if self.eat(&TokenKind::KwRequires) {
                requires.push(self.parse_expr(kw_col)?);
            } else if self.eat(&TokenKind::KwEnsures) {
                ensures.push(self.parse_expr(kw_col)?);
            }
        }
        Ok((requires, ensures))
    }

    fn parse_fn_decl(&mut self, vis: Visibility, start_span: Span, decl_col: usize) -> Result<Decl, ParseError> {
        self.expect(&TokenKind::KwFn)?;
        let (name, _) = self.expect_lower_ident()?;

        // Form A: `pub fn compute : Int -> Int ! [Timeout] with { Clock }`
        if self.eat(&TokenKind::Colon) {
            let ty = self.parse_type_expr()?;
            let (requires, ensures) = self.parse_contracts(decl_col)?;
            return Ok(Decl::FnSig(FnSigDecl { vis, name, ty, requires, ensures, span: start_span }));
        }

        // Form B / C: `pub fn compute x y = ...` or `pub fn compute (x : Int) : Int ! [...] with {...} = ...`
        let mut params = Vec::new();
        while !self.check(&TokenKind::Eq)
            && !self.check(&TokenKind::Colon)
            && !self.check(&TokenKind::KwRequires)
            && !self.check(&TokenKind::KwEnsures)
            && !self.check(&TokenKind::Eof)
        {
            if self.eat(&TokenKind::LParen) {
                if self.eat(&TokenKind::RParen) {
                    // `fn main () = ...` -> unit parameter
                    params.push(Param {
                        name: "_".to_string(),
                        ty: Some(TypeExpr::Unit(self.prev_span())),
                        span: self.prev_span(),
                    });
                } else {
                    let (pname, pspan) = self.expect_lower_ident()?;
                    let pty = if self.eat(&TokenKind::Colon) {
                        Some(self.parse_type_expr()?)
                    } else {
                        None
                    };
                    self.expect(&TokenKind::RParen)?;
                    params.push(Param { name: pname, ty: pty, span: pspan });
                }
            } else {
                let (pname, pspan) = self.expect_lower_ident()?;
                params.push(Param { name: pname, ty: None, span: pspan });
            }
        }

        let mut ret_ty = None;
        let mut errors = None;
        let mut caps = None;
        if self.eat(&TokenKind::Colon) {
            ret_ty = Some(self.parse_type_app_or_tuple()?);
            if self.eat(&TokenKind::Bang) {
                errors = Some(self.parse_error_union()?);
            }
            if self.eat(&TokenKind::KwWith) {
                caps = Some(self.parse_cap_set()?);
            }
        }

        let (requires, ensures) = self.parse_contracts(decl_col)?;

        self.expect(&TokenKind::Eq)?;
        let body = self.parse_block(decl_col + 1)?;
        Ok(Decl::FnDef(FnDefDecl {
            vis,
            name,
            params,
            ret_ty,
            errors,
            caps,
            requires,
            ensures,
            body,
            span: start_span,
        }))
    }

    // ---- Types ----

    fn parse_error_union(&mut self) -> Result<Vec<QualifiedName>, ParseError> {
        if self.eat(&TokenKind::LBracket) {
            let mut errs = Vec::new();
            if !self.check(&TokenKind::RBracket) {
                errs.push(self.parse_qualified_upper()?);
                while self.eat(&TokenKind::Pipe) || self.eat(&TokenKind::Comma) {
                    errs.push(self.parse_qualified_upper()?);
                }
            }
            self.expect(&TokenKind::RBracket)?;
            Ok(errs)
        } else {
            let q = self.parse_qualified_upper()?;
            if q.alias.is_none() && q.name == "Never" {
                Ok(Vec::new())
            } else {
                Ok(vec![q])
            }
        }
    }

    fn parse_cap_set(&mut self) -> Result<Vec<QualifiedName>, ParseError> {
        if self.eat(&TokenKind::LBrace) {
            let mut caps = Vec::new();
            while !self.check(&TokenKind::RBrace) && !self.check(&TokenKind::Eof) {
                caps.push(self.parse_qualified_upper()?);
                self.eat(&TokenKind::Comma);
            }
            self.expect(&TokenKind::RBrace)?;
            Ok(caps)
        } else {
            Ok(vec![self.parse_qualified_upper()?])
        }
    }

    fn parse_type_expr(&mut self) -> Result<TypeExpr, ParseError> {
        let start = self.peek().span;
        let first = self.parse_type_app_or_tuple()?;
        if self.eat(&TokenKind::Arrow) {
            let mut chain = vec![first];
            loop {
                chain.push(self.parse_type_app_or_tuple()?);
                if !self.eat(&TokenKind::Arrow) {
                    break;
                }
            }
            let errors = if self.eat(&TokenKind::Bang) {
                self.parse_error_union()?
            } else {
                Vec::new()
            };
            let caps = if self.eat(&TokenKind::KwWith) {
                self.parse_cap_set()?
            } else {
                Vec::new()
            };
            let ret = chain.pop().unwrap();
            Ok(TypeExpr::Fn {
                params: chain,
                ret: Box::new(ret),
                errors,
                caps,
                span: start,
            })
        } else {
            // Allow `Unit ! [Err] with { Cap }` as 0-arg or return effectful type
            if self.check(&TokenKind::Bang) || self.check(&TokenKind::KwWith) {
                let errors = if self.eat(&TokenKind::Bang) {
                    self.parse_error_union()?
                } else {
                    Vec::new()
                };
                let caps = if self.eat(&TokenKind::KwWith) {
                    self.parse_cap_set()?
                } else {
                    Vec::new()
                };
                Ok(TypeExpr::Fn {
                    params: Vec::new(),
                    ret: Box::new(first),
                    errors,
                    caps,
                    span: start,
                })
            } else {
                Ok(first)
            }
        }
    }

    fn parse_type_app_or_tuple(&mut self) -> Result<TypeExpr, ParseError> {
        let start = self.peek().span;
        let head = self.parse_type_atom()?;
        if let TypeExpr::Named(q) = head {
            let mut args = Vec::new();
            while self.is_type_atom_start() && self.peek().span.line == start.line {
                args.push(self.parse_type_atom()?);
            }
            if args.is_empty() {
                Ok(TypeExpr::Named(q))
            } else {
                Ok(TypeExpr::App { head: q, args, span: start })
            }
        } else {
            Ok(head)
        }
    }

    fn is_type_atom_start(&self) -> bool {
        matches!(
            self.peek().kind,
            TokenKind::UpperIdent(_)
                | TokenKind::LowerIdent(_)
                | TokenKind::AtIdent(_)
                | TokenKind::LParen
        )
    }

    fn parse_type_atom(&mut self) -> Result<TypeExpr, ParseError> {
        let t = self.peek().clone();
        match t.kind {
            TokenKind::LParen => {
                self.bump();
                if self.eat(&TokenKind::RParen) {
                    return Ok(TypeExpr::Unit(t.span));
                }
                let first = self.parse_type_expr()?;
                if self.eat(&TokenKind::Comma) {
                    let mut elems = vec![first];
                    elems.push(self.parse_type_expr()?);
                    while self.eat(&TokenKind::Comma) {
                        elems.push(self.parse_type_expr()?);
                    }
                    self.expect(&TokenKind::RParen)?;
                    Ok(TypeExpr::Tuple(elems, t.span))
                } else {
                    self.expect(&TokenKind::RParen)?;
                    Ok(first)
                }
            }
            TokenKind::UpperIdent(_) | TokenKind::AtIdent(_) => {
                let q = self.parse_qualified_upper()?;
                Ok(TypeExpr::Named(q))
            }
            TokenKind::LowerIdent(name) => {
                self.bump();
                Ok(TypeExpr::Var(name, t.span))
            }
            _ => Err(ParseError {
                span: t.span,
                message: format!("expected type, found {:?}", t.kind),
            }),
        }
    }

    // ---- Blocks & Expressions ----

    fn parse_block(&mut self, min_col: usize) -> Result<Expr, ParseError> {
        let first = self.peek().clone();
        let block_col = first.span.col;
        let start_line = first.span.line;
        let mut stmts = Vec::new();

        loop {
            if self.check(&TokenKind::Eof) {
                break;
            }
            let cur = self.peek().clone();
            if !stmts.is_empty() {
                // Must be on a new line at the same column to be another statement in this block
                if cur.span.line == start_line && cur.span.col != block_col {
                    break;
                }
                if cur.span.col != block_col {
                    break;
                }
                if cur.span.col < min_col {
                    break;
                }
                if matches!(
                    cur.kind,
                    TokenKind::RParen
                        | TokenKind::RBracket
                        | TokenKind::RBrace
                        | TokenKind::Pipe
                        | TokenKind::KwElse
                        | TokenKind::KwThen
                        | TokenKind::KwWith
                ) {
                    break;
                }
            }

            if self.eat(&TokenKind::KwLet) {
                let pat = self.parse_pattern()?;
                let ty = if self.eat(&TokenKind::Colon) {
                    Some(self.parse_type_expr()?)
                } else {
                    None
                };
                self.expect(&TokenKind::Eq)?;
                let value = self.parse_block(block_col + 1)?;
                stmts.push(Stmt::Let { pat, ty, value: Box::new(value), span: cur.span });
            } else {
                let expr = self.parse_expr(block_col)?;
                stmts.push(Stmt::Expr(expr));
            }
        }

        if stmts.is_empty() {
            return Err(ParseError {
                span: first.span,
                message: format!("expected expression in block, found {:?}", first.kind),
            });
        }
        if stmts.len() == 1 {
            if let Stmt::Expr(e) = &stmts[0] {
                return Ok(e.clone());
            }
        }
        Ok(Expr::Block(stmts, first.span))
    }

    fn parse_expr(&mut self, block_col: usize) -> Result<Expr, ParseError> {
        self.parse_pipe_expr(block_col)
    }

    fn can_continue(&self, block_col: usize, prev_line: usize) -> bool {
        let next = self.peek();
        if next.kind == TokenKind::Eof {
            return false;
        }
        if next.span.line == prev_line {
            true
        } else {
            block_col == 0 || next.span.col > block_col
        }
    }

    fn parse_pipe_expr(&mut self, block_col: usize) -> Result<Expr, ParseError> {
        let mut lhs = self.parse_or_expr(block_col)?;
        while self.check(&TokenKind::PipeRight) && self.can_continue(block_col, self.prev_span().line) {
            let pipe_tok = self.bump();
            if self.eat(&TokenKind::KwCatch) {
                let arms = self.parse_match_arms(pipe_tok.span.col)?;
                lhs = Expr::Catch {
                    expr: Box::new(lhs),
                    arms,
                    span: pipe_tok.span,
                };
            } else {
                let rhs = self.parse_or_expr(block_col)?;
                // Desugar `body |> Effect.provide layer` and `base |> Layer.provideMerge other`
                lhs = desugar_pipe(lhs, rhs, pipe_tok.span);
            }
        }
        Ok(lhs)
    }

    fn parse_or_expr(&mut self, block_col: usize) -> Result<Expr, ParseError> {
        let mut lhs = self.parse_and_expr(block_col)?;
        while (self.check(&TokenKind::PipePipe) || self.check(&TokenKind::KwOr))
            && self.can_continue(block_col, self.prev_span().line)
        {
            let op_tok = self.bump();
            let rhs = self.parse_and_expr(block_col)?;
            lhs = Expr::Binary {
                op: BinOp::Or,
                lhs: Box::new(lhs),
                rhs: Box::new(rhs),
                span: op_tok.span,
            };
        }
        Ok(lhs)
    }

    fn parse_and_expr(&mut self, block_col: usize) -> Result<Expr, ParseError> {
        let mut lhs = self.parse_cmp_expr(block_col)?;
        while (self.check(&TokenKind::AmpAmp) || self.check(&TokenKind::KwAnd))
            && self.can_continue(block_col, self.prev_span().line)
        {
            let op_tok = self.bump();
            let rhs = self.parse_cmp_expr(block_col)?;
            lhs = Expr::Binary {
                op: BinOp::And,
                lhs: Box::new(lhs),
                rhs: Box::new(rhs),
                span: op_tok.span,
            };
        }
        Ok(lhs)
    }

    fn parse_cmp_expr(&mut self, block_col: usize) -> Result<Expr, ParseError> {
        let mut lhs = self.parse_add_expr(block_col)?;
        loop {
            if !self.can_continue(block_col, self.prev_span().line) {
                break;
            }
            let op = match self.peek().kind {
                TokenKind::EqEq => BinOp::Eq,
                TokenKind::BangEq => BinOp::Neq,
                TokenKind::Lt => BinOp::Lt,
                TokenKind::Le => BinOp::Le,
                TokenKind::Gt => BinOp::Gt,
                TokenKind::Ge => BinOp::Ge,
                _ => break,
            };
            let op_tok = self.bump();
            let rhs = self.parse_add_expr(block_col)?;
            lhs = Expr::Binary {
                op,
                lhs: Box::new(lhs),
                rhs: Box::new(rhs),
                span: op_tok.span,
            };
        }
        Ok(lhs)
    }

    fn parse_add_expr(&mut self, block_col: usize) -> Result<Expr, ParseError> {
        let mut lhs = self.parse_mul_expr(block_col)?;
        loop {
            if !self.can_continue(block_col, self.prev_span().line) {
                break;
            }
            let op = match self.peek().kind {
                TokenKind::Plus => BinOp::Add,
                TokenKind::Minus => BinOp::Sub,
                TokenKind::PlusPlus => BinOp::Concat,
                _ => break,
            };
            let op_tok = self.bump();
            let rhs = self.parse_mul_expr(block_col)?;
            lhs = Expr::Binary {
                op,
                lhs: Box::new(lhs),
                rhs: Box::new(rhs),
                span: op_tok.span,
            };
        }
        Ok(lhs)
    }

    fn parse_mul_expr(&mut self, block_col: usize) -> Result<Expr, ParseError> {
        let mut lhs = self.parse_unary_expr(block_col)?;
        loop {
            if !self.can_continue(block_col, self.prev_span().line) {
                break;
            }
            let op = match self.peek().kind {
                TokenKind::Star => BinOp::Mul,
                TokenKind::Slash => BinOp::Div,
                TokenKind::Percent => BinOp::Mod,
                _ => break,
            };
            let op_tok = self.bump();
            let rhs = self.parse_unary_expr(block_col)?;
            lhs = Expr::Binary {
                op,
                lhs: Box::new(lhs),
                rhs: Box::new(rhs),
                span: op_tok.span,
            };
        }
        Ok(lhs)
    }

    fn parse_unary_expr(&mut self, block_col: usize) -> Result<Expr, ParseError> {
        match self.peek().kind {
            TokenKind::Minus => {
                let tok = self.bump();
                let e = self.parse_unary_expr(block_col)?;
                Ok(Expr::Unary { op: UnOp::Neg, expr: Box::new(e), span: tok.span })
            }
            TokenKind::Bang | TokenKind::KwNot => {
                let tok = self.bump();
                let e = self.parse_unary_expr(block_col)?;
                Ok(Expr::Unary { op: UnOp::Not, expr: Box::new(e), span: tok.span })
            }
            TokenKind::KwRaise => {
                let tok = self.bump();
                let e = self.parse_app_expr(block_col)?;
                Ok(Expr::Raise { expr: Box::new(e), span: tok.span })
            }
            _ => self.parse_app_expr(block_col),
        }
    }

    fn is_atom_start(&self) -> bool {
        matches!(
            self.peek().kind,
            TokenKind::Int(_)
                | TokenKind::String(_)
                | TokenKind::KwTrue
                | TokenKind::KwFalse
                | TokenKind::LowerIdent(_)
                | TokenKind::UpperIdent(_)
                | TokenKind::AtIdent(_)
                | TokenKind::KwAll
                | TokenKind::LParen
                | TokenKind::LBracket
                | TokenKind::Backslash
        )
    }

    fn parse_app_expr(&mut self, block_col: usize) -> Result<Expr, ParseError> {
        // Control-flow / keyword expressions don't participate as callee in juxtaposition
        match self.peek().kind {
            TokenKind::KwIf => return self.parse_if_expr(block_col),
            TokenKind::KwMatch => return self.parse_match_expr(block_col),
            TokenKind::KwHandle => return self.parse_handle_expr(block_col),
            TokenKind::Backslash => return self.parse_lambda_expr(),
            _ => {}
        }

        let start = self.peek().span;
        let callee = self.parse_postfix_expr()?;
        let mut args = Vec::new();
        while self.is_atom_start() && self.can_continue(block_col, self.prev_span().line) {
            args.push(self.parse_postfix_expr()?);
        }

        if args.is_empty() {
            Ok(callee)
        } else {
            Ok(desugar_app(callee, args, start))
        }
    }

    fn parse_postfix_expr(&mut self) -> Result<Expr, ParseError> {
        let mut expr = self.parse_atom_expr()?;
        while self.eat(&TokenKind::Dot) {
            let (field, fspan) = self.expect_member_name()?;
            let span = Span {
                line: expr.span().line,
                col: expr.span().col,
                start: expr.span().start,
                end: fspan.end,
            };
            // If `expr` is an uppercase name (like `AuditLog` or `@worker.AuditLog`), this is a CapOp!
            if let Expr::Var(q) = &expr {
                if q.name.starts_with(|c: char| c.is_ascii_uppercase()) {
                    expr = Expr::CapOp {
                        cap: q.clone(),
                        op: field,
                        span,
                    };
                    continue;
                }
            }
            expr = Expr::FieldAccess {
                target: Box::new(expr),
                field,
                span,
            };
        }
        Ok(expr)
    }

    fn parse_atom_expr(&mut self) -> Result<Expr, ParseError> {
        let t = self.peek().clone();
        match t.kind {
            TokenKind::Int(v) => {
                self.bump();
                Ok(Expr::Int(v, t.span))
            }
            TokenKind::String(s) => {
                self.bump();
                Ok(Expr::String(s, t.span))
            }
            TokenKind::KwTrue => {
                self.bump();
                Ok(Expr::Bool(true, t.span))
            }
            TokenKind::KwFalse => {
                self.bump();
                Ok(Expr::Bool(false, t.span))
            }
            TokenKind::Backslash => self.parse_lambda_expr(),
            TokenKind::LParen => {
                self.bump();
                if self.eat(&TokenKind::RParen) {
                    return Ok(Expr::Unit(t.span));
                }
                let first = self.parse_block(0)?;
                if self.eat(&TokenKind::Comma) {
                    let mut elems = vec![first];
                    elems.push(self.parse_block(0)?);
                    while self.eat(&TokenKind::Comma) {
                        elems.push(self.parse_block(0)?);
                    }
                    self.expect(&TokenKind::RParen)?;
                    Ok(Expr::Tuple(elems, t.span))
                } else {
                    self.expect(&TokenKind::RParen)?;
                    Ok(first)
                }
            }
            TokenKind::LBracket => {
                self.bump();
                let mut elems = Vec::new();
                while !self.check(&TokenKind::RBracket) && !self.check(&TokenKind::Eof) {
                    elems.push(self.parse_expr(0)?);
                    if !self.eat(&TokenKind::Comma) {
                        break;
                    }
                }
                self.expect(&TokenKind::RBracket)?;
                Ok(Expr::List(elems, t.span))
            }
            TokenKind::LBrace => {
                self.bump();
                let mut ops = Vec::new();
                while !self.check(&TokenKind::RBrace) && !self.check(&TokenKind::Eof) {
                    let (op_name, op_span) = self.expect_member_name()?;
                    self.expect(&TokenKind::Eq)?;
                    let body = self.parse_expr(0)?;
                    ops.push(LayerOpImpl { name: op_name, body, span: op_span });
                    self.eat(&TokenKind::Comma);
                }
                self.expect(&TokenKind::RBrace)?;
                Ok(Expr::OpTable { ops, span: t.span })
            }
            TokenKind::AtIdent(_) | TokenKind::UpperIdent(_) | TokenKind::LowerIdent(_) | TokenKind::KwAll => {
                let q = self.parse_qualified_name()?;
                // Record or error literal: `TypeName { field = expr, ... }`
                if q.name.starts_with(|c: char| c.is_ascii_uppercase()) && self.check(&TokenKind::LBrace) {
                    self.bump();
                    let mut fields = Vec::new();
                    while !self.check(&TokenKind::RBrace) && !self.check(&TokenKind::Eof) {
                        let (fname, _) = self.expect_member_name()?;
                        let val = if self.eat(&TokenKind::Eq) {
                            self.parse_expr(0)?
                        } else {
                            // Field punning `{ ms }` -> `{ ms = ms }`
                            Expr::Var(QualifiedName { alias: None, name: fname.clone(), span: self.prev_span() })
                        };
                        fields.push((fname, val));
                        self.eat(&TokenKind::Comma);
                    }
                    self.expect(&TokenKind::RBrace)?;
                    Ok(Expr::RecordLit { name: q, fields, span: t.span })
                } else {
                    Ok(Expr::Var(q))
                }
            }
            _ => Err(ParseError {
                span: t.span,
                message: format!("expected expression, found {:?}", t.kind),
            }),
        }
    }

    fn parse_lambda_expr(&mut self) -> Result<Expr, ParseError> {
        let start = self.expect(&TokenKind::Backslash)?.span;
        let mut params = Vec::new();
        while !self.check(&TokenKind::Arrow) && !self.check(&TokenKind::Eof) {
            if self.eat(&TokenKind::LParen) {
                if self.eat(&TokenKind::RParen) {
                    params.push(Param {
                        name: "_".to_string(),
                        ty: Some(TypeExpr::Unit(self.prev_span())),
                        span: self.prev_span(),
                    });
                } else {
                    let (pname, pspan) = self.expect_lower_ident()?;
                    let pty = if self.eat(&TokenKind::Colon) {
                        Some(self.parse_type_expr()?)
                    } else {
                        None
                    };
                    self.expect(&TokenKind::RParen)?;
                    params.push(Param { name: pname, ty: pty, span: pspan });
                }
            } else {
                let (pname, pspan) = self.expect_lower_ident()?;
                params.push(Param { name: pname, ty: None, span: pspan });
            }
        }
        self.expect(&TokenKind::Arrow)?;
        let body = self.parse_block(0)?;
        Ok(Expr::Lambda { params, body: Box::new(body), span: start })
    }

    fn parse_if_expr(&mut self, block_col: usize) -> Result<Expr, ParseError> {
        let start = self.expect(&TokenKind::KwIf)?.span;
        let cond = self.parse_expr(block_col)?;
        self.expect(&TokenKind::KwThen)?;
        let then_branch = self.parse_block(block_col + 1)?;
        self.expect(&TokenKind::KwElse)?;
        let else_branch = self.parse_block(block_col + 1)?;
        Ok(Expr::If {
            cond: Box::new(cond),
            then_branch: Box::new(then_branch),
            else_branch: Box::new(else_branch),
            span: start,
        })
    }

    fn parse_handle_expr(&mut self, block_col: usize) -> Result<Expr, ParseError> {
        let start = self.expect(&TokenKind::KwHandle)?.span;
        let body = self.parse_block(block_col + 1)?;
        self.expect(&TokenKind::KwWith)?;

        let mut op_arms = Vec::new();
        let mut return_arm: Option<(String, Box<Expr>)> = None;

        let arm_col = if self.check(&TokenKind::Pipe) {
            self.peek().span.col
        } else {
            return Err(ParseError {
                span: self.peek().span,
                message: "expected `|` to start handle arm".to_string(),
            });
        };

        while self.check(&TokenKind::Pipe) {
            let pspan = self.peek().span;
            if pspan.col < block_col && block_col > 0 {
                break;
            }
            if (!op_arms.is_empty() || return_arm.is_some()) && pspan.col != arm_col {
                break;
            }
            self.bump();

            if matches!(&self.peek().kind, TokenKind::LowerIdent(s) if s == "return") {
                self.bump();
                let (vname, _) = self.expect_lower_ident()?;
                self.expect(&TokenKind::Arrow)?;
                let arm_body = self.parse_block(arm_col + 1)?;
                return_arm = Some((vname, Box::new(arm_body)));
            } else {
                let cap = self.parse_qualified_upper()?;
                self.expect(&TokenKind::Dot)?;
                let (op, _) = self.expect_member_name()?;
                let mut idents = Vec::new();
                while !self.check(&TokenKind::Arrow) && !self.check(&TokenKind::Eof) {
                    let (p, _) = self.expect_lower_ident()?;
                    idents.push(p);
                }
                if idents.is_empty() {
                    return Err(ParseError {
                        span: pspan,
                        message: format!("handle arm `{}.{}` must bind continuation parameter `k`", cap.name, op),
                    });
                }
                let k_param = idents.pop().unwrap();
                self.expect(&TokenKind::Arrow)?;
                let arm_body = self.parse_block(arm_col + 1)?;
                op_arms.push(HandleOpArm {
                    cap,
                    op,
                    params: idents,
                    k_param,
                    body: arm_body,
                    span: pspan,
                });
            }
        }

        Ok(Expr::Handle {
            body: Box::new(body),
            op_arms,
            return_arm,
            span: start,
        })
    }

    fn parse_match_expr(&mut self, block_col: usize) -> Result<Expr, ParseError> {
        let start = self.expect(&TokenKind::KwMatch)?.span;
        let scrutinee = self.parse_expr(block_col)?;
        self.expect(&TokenKind::KwWith)?;
        let arms = self.parse_match_arms(block_col)?;
        Ok(Expr::Match {
            scrutinee: Box::new(scrutinee),
            arms,
            span: start,
        })
    }

    fn parse_match_arms(&mut self, min_col: usize) -> Result<Vec<MatchArm>, ParseError> {
        let mut arms = Vec::new();
        let arm_col = if self.check(&TokenKind::Pipe) {
            self.peek().span.col
        } else {
            return Err(ParseError {
                span: self.peek().span,
                message: "expected `|` to start match/catch arm".to_string(),
            });
        };
        while self.check(&TokenKind::Pipe) {
            let pspan = self.peek().span;
            if pspan.col < min_col && min_col > 0 {
                break;
            }
            if !arms.is_empty() && pspan.col != arm_col {
                break;
            }
            self.bump();
            let pat = self.parse_pattern()?;
            self.expect(&TokenKind::Arrow)?;
            let body = self.parse_block(arm_col + 1)?;
            arms.push(MatchArm { pat, body, span: pspan });
        }
        Ok(arms)
    }

    // ---- Patterns ----

    fn parse_pattern(&mut self) -> Result<Pattern, ParseError> {
        let t = self.peek().clone();
        match t.kind {
            TokenKind::LowerIdent(ref s) if s == "_" => {
                self.bump();
                Ok(Pattern::Wildcard(t.span))
            }
            TokenKind::LowerIdent(s) => {
                self.bump();
                Ok(Pattern::Var(s, t.span))
            }
            TokenKind::KwAll => {
                self.bump();
                Ok(Pattern::Var("all".to_string(), t.span))
            }
            TokenKind::Int(v) => {
                self.bump();
                Ok(Pattern::Int(v, t.span))
            }
            TokenKind::Minus => {
                self.bump();
                let next = self.bump();
                match next.kind {
                    TokenKind::Int(v) => Ok(Pattern::Int(-v, t.span)),
                    _ => Err(ParseError {
                        span: next.span,
                        message: "expected integer after `-` in pattern".to_string(),
                    }),
                }
            }
            TokenKind::KwTrue => {
                self.bump();
                Ok(Pattern::Bool(true, t.span))
            }
            TokenKind::KwFalse => {
                self.bump();
                Ok(Pattern::Bool(false, t.span))
            }
            TokenKind::String(s) => {
                self.bump();
                Ok(Pattern::String(s, t.span))
            }
            TokenKind::LParen => {
                self.bump();
                if self.eat(&TokenKind::RParen) {
                    return Ok(Pattern::Unit(t.span));
                }
                let first = self.parse_pattern()?;
                if self.eat(&TokenKind::Comma) {
                    let mut elems = vec![first];
                    elems.push(self.parse_pattern()?);
                    while self.eat(&TokenKind::Comma) {
                        elems.push(self.parse_pattern()?);
                    }
                    self.expect(&TokenKind::RParen)?;
                    Ok(Pattern::Tuple(elems, t.span))
                } else {
                    self.expect(&TokenKind::RParen)?;
                    Ok(first)
                }
            }
            TokenKind::UpperIdent(_) | TokenKind::AtIdent(_) => {
                let q = self.parse_qualified_upper()?;
                if self.eat(&TokenKind::LBrace) {
                    let mut fields = Vec::new();
                    while !self.check(&TokenKind::RBrace) && !self.check(&TokenKind::Eof) {
                        let (fname, _) = self.expect_member_name()?;
                        let subpat = if self.eat(&TokenKind::Eq) || self.eat(&TokenKind::Colon) {
                            Some(self.parse_pattern()?)
                        } else {
                            None
                        };
                        fields.push((fname, subpat));
                        self.eat(&TokenKind::Comma);
                    }
                    self.expect(&TokenKind::RBrace)?;
                    Ok(Pattern::Record { name: q, fields, span: t.span })
                } else {
                    let mut args = Vec::new();
                    while self.is_pattern_atom_start() && self.peek().span.line == t.span.line {
                        args.push(self.parse_pattern_atom()?);
                    }
                    Ok(Pattern::Ctor { name: q, args, span: t.span })
                }
            }
            _ => Err(ParseError {
                span: t.span,
                message: format!("expected pattern, found {:?}", t.kind),
            }),
        }
    }

    fn is_pattern_atom_start(&self) -> bool {
        matches!(
            self.peek().kind,
            TokenKind::LowerIdent(_)
                | TokenKind::UpperIdent(_)
                | TokenKind::AtIdent(_)
                | TokenKind::Int(_)
                | TokenKind::String(_)
                | TokenKind::KwTrue
                | TokenKind::KwFalse
                | TokenKind::LParen
        )
    }

    fn parse_pattern_atom(&mut self) -> Result<Pattern, ParseError> {
        let t = self.peek().clone();
        match t.kind {
            TokenKind::UpperIdent(_) | TokenKind::AtIdent(_) => {
                let q = self.parse_qualified_upper()?;
                Ok(Pattern::Ctor { name: q, args: Vec::new(), span: t.span })
            }
            _ => self.parse_pattern(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LayerParseMode {
    Pure,
    Effect,
    Scoped,
}

fn is_cap_op(expr: &Expr, cap_name: &str, op_name: &str) -> bool {
    matches!(expr, Expr::CapOp { cap, op, .. } if cap.alias.is_none() && cap.name == cap_name && op == op_name)
}

fn wrap_in_unit_thunk(body: Expr, span: Span) -> Expr {
    Expr::Lambda {
        params: vec![Param {
            name: "_".to_string(),
            ty: Some(TypeExpr::Unit(span)),
            span,
        }],
        body: Box::new(body),
        span,
    }
}

fn builtin_var(alias: &str, name: &str, span: Span) -> Expr {
    Expr::Var(QualifiedName {
        alias: Some(alias.to_string()),
        name: name.to_string(),
        span,
    })
}

fn desugar_app(callee: Expr, mut args: Vec<Expr>, span: Span) -> Expr {
    if is_cap_op(&callee, "Effect", "provide") && args.len() == 2 {
        let body = args.pop().unwrap();
        let layer = args.pop().unwrap();
        return Expr::Provide {
            layer: Box::new(layer),
            body: Box::new(body),
            span,
        };
    }
    if is_cap_op(&callee, "Layer", "provideMerge") && args.len() == 2 {
        let other = args.pop().unwrap();
        let base = args.pop().unwrap();
        return Expr::ProvideMerge {
            base: Box::new(base),
            other: Box::new(other),
            span,
        };
    }
    if is_cap_op(&callee, "Effect", "timeout") && args.len() == 2 {
        let body = args.pop().unwrap();
        let ms = args.pop().unwrap();
        return Expr::App {
            callee: Box::new(builtin_var("clock", "timeout", span)),
            args: vec![ms, wrap_in_unit_thunk(body, span)],
            span,
        };
    }
    if is_cap_op(&callee, "Effect", "ensuring") && args.len() == 2 {
        let body = args.pop().unwrap();
        let fin = args.pop().unwrap();
        return Expr::App {
            callee: Box::new(builtin_var("scope", "ensuring", span)),
            args: vec![wrap_in_unit_thunk(body, span), fin],
            span,
        };
    }
    if is_cap_op(&callee, "Effect", "onInterrupt") && args.len() == 2 {
        let body = args.pop().unwrap();
        let on_int = args.pop().unwrap();
        return Expr::App {
            callee: Box::new(builtin_var("scope", "onInterrupt", span)),
            args: vec![wrap_in_unit_thunk(body, span), on_int],
            span,
        };
    }
    if is_cap_op(&callee, "Effect", "retry") && args.len() == 2 {
        let thunk = args.pop().unwrap();
        let sched = args.pop().unwrap();
        return Expr::App {
            callee: Box::new(builtin_var("schedule", "retry", span)),
            args: vec![sched, thunk],
            span,
        };
    }
    Expr::App {
        callee: Box::new(callee),
        args,
        span,
    }
}

fn desugar_pipe(lhs: Expr, rhs: Expr, span: Span) -> Expr {
    match rhs {
        Expr::App { callee, mut args, .. } => {
            if is_cap_op(&callee, "Effect", "provide") && args.len() == 1 {
                let layer = args.pop().unwrap();
                return Expr::Provide {
                    layer: Box::new(layer),
                    body: Box::new(lhs),
                    span,
                };
            }
            if is_cap_op(&callee, "Layer", "provideMerge") && args.len() == 1 {
                let other = args.pop().unwrap();
                return Expr::ProvideMerge {
                    base: Box::new(lhs),
                    other: Box::new(other),
                    span,
                };
            }
            if is_cap_op(&callee, "Effect", "timeout") && args.len() == 1 {
                let ms = args.pop().unwrap();
                return Expr::App {
                    callee: Box::new(builtin_var("clock", "timeout", span)),
                    args: vec![ms, wrap_in_unit_thunk(lhs, span)],
                    span,
                };
            }
            if is_cap_op(&callee, "Effect", "ensuring") && args.len() == 1 {
                let fin = args.pop().unwrap();
                return Expr::App {
                    callee: Box::new(builtin_var("scope", "ensuring", span)),
                    args: vec![wrap_in_unit_thunk(lhs, span), fin],
                    span,
                };
            }
            if is_cap_op(&callee, "Effect", "onInterrupt") && args.len() == 1 {
                let on_int = args.pop().unwrap();
                return Expr::App {
                    callee: Box::new(builtin_var("scope", "onInterrupt", span)),
                    args: vec![wrap_in_unit_thunk(lhs, span), on_int],
                    span,
                };
            }
            if is_cap_op(&callee, "Effect", "retry") && args.len() == 1 {
                let sched = args.pop().unwrap();
                return Expr::App {
                    callee: Box::new(builtin_var("schedule", "retry", span)),
                    args: vec![sched, lhs],
                    span,
                };
            }
            args.push(lhs);
            desugar_app(*callee, args, span)
        }
        other => Expr::App {
            callee: Box::new(other),
            args: vec![lhs],
            span,
        },
    }
}
