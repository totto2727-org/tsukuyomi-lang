pub mod ast;
pub mod lexer;
pub mod parser;

use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SyntaxError {
    Lex(lexer::LexError),
    Parse(parser::ParseError),
}

impl fmt::Display for SyntaxError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            SyntaxError::Lex(e) => write!(f, "{}", e),
            SyntaxError::Parse(e) => write!(f, "{}", e),
        }
    }
}

impl std::error::Error for SyntaxError {}

pub fn parse_source(src: &str) -> Result<ast::ModuleFile, SyntaxError> {
    let tokens = lexer::lex(src).map_err(SyntaxError::Lex)?;
    let mut parser = parser::Parser::new(tokens);
    parser.parse_module_file().map_err(SyntaxError::Parse)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ast::*;

    #[test]
    fn parses_offside_fn_effects_catch_and_layer() {
        let src = r#"
pub error Timeout { ms : Int }
pub error InvalidInput { reason : String }

pub capability AuditLog {
  record : String -> Unit ! Never
}

pub layer LiveAuditLog : AuditLog with { Io } = {
  record = \msg -> @io.println msg
}

pub fn compute : Int -> Int ! [Timeout | InvalidInput] with { Clock, AuditLog }
pub fn compute x =
  let a = x + 1
  if a < 0 then
    raise (InvalidInput { reason = "negative" })
  else
    let _ = AuditLog.record "ok"
    a * 2

pub fn safe x =
  compute x
    |> catch
      | Timeout { ms } -> ms
      | InvalidInput { reason } -> 0
    |> Effect.provide LiveAuditLog
"#;
        let mf = parse_source(src).expect("should parse");
        assert_eq!(mf.decls.len(), 7);
        assert!(matches!(mf.decls[0], Decl::Error(_)));
        assert!(matches!(mf.decls[2], Decl::Capability(_)));
        assert!(matches!(mf.decls[3], Decl::Layer(_)));
        assert!(matches!(mf.decls[4], Decl::FnSig(_)));
        assert!(matches!(mf.decls[5], Decl::FnDef(_)));
        assert!(matches!(mf.decls[6], Decl::FnDef(_)));
    }
}
