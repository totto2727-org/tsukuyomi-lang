use crate::ast::Span;
use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TokenKind {
    // Literals
    Int(i64),
    String(String),

    // Identifiers
    LowerIdent(String),
    UpperIdent(String),
    AtIdent(String), // @alias

    // Keywords
    KwPub,
    KwAll,
    KwType,
    KwRecord,
    KwError,
    KwCapability,
    KwLayer,
    KwFn,
    KwTest,
    KwLet,
    KwIf,
    KwThen,
    KwElse,
    KwMatch,
    KwWith,
    KwRaise,
    KwCatch,
    KwTrue,
    KwFalse,
    KwWhere,
    KwRequires,
    KwEnsures,
    KwFlow,
    KwMultishot,
    KwHandle,
    KwForeign,
    KwAnd,
    KwOr,
    KwNot,

    // Punctuation & Operators
    LParen,
    RParen,
    LBracket,
    RBracket,
    LBrace,
    RBrace,
    Comma,
    Colon,
    Dot,
    Pipe,      // |
    PipeRight, // |>
    Arrow,     // ->
    Backslash, // \
    Eq,        // =
    EqEq,      // ==
    Bang,      // !
    BangEq,    // !=
    Lt,
    Le,
    Gt,
    Ge,
    Plus,
    PlusPlus,
    Minus,
    Star,
    Slash,
    Percent,
    AmpAmp,
    PipePipe,

    Eof,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Token {
    pub kind: TokenKind,
    pub span: Span,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LexError {
    pub span: Span,
    pub message: String,
}

impl fmt::Display for LexError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "lex error at {}:{}: {}", self.span.line, self.span.col, self.message)
    }
}

impl std::error::Error for LexError {}

pub fn lex(src: &str) -> Result<Vec<Token>, LexError> {
    let bytes = src.as_bytes();
    let len = bytes.len();
    let mut i = 0usize;
    let mut line = 1usize;
    let mut col = 1usize;
    let mut tokens = Vec::new();

    while i < len {
        let ch = bytes[i] as char;

        // Whitespace
        if ch == ' ' || ch == '\t' || ch == '\r' {
            i += 1;
            col += 1;
            continue;
        }
        if ch == '\n' {
            i += 1;
            line += 1;
            col = 1;
            continue;
        }

        // Line comment `-- ...`
        if ch == '-' && i + 1 < len && bytes[i + 1] == b'-' {
            while i < len && bytes[i] != b'\n' {
                i += 1;
                col += 1;
            }
            continue;
        }

        let start = i;
        let start_line = line;
        let start_col = col;

        // String literal
        if ch == '"' {
            i += 1;
            col += 1;
            let mut s = String::new();
            let mut closed = false;
            while i < len {
                let c = bytes[i] as char;
                if c == '"' {
                    i += 1;
                    col += 1;
                    closed = true;
                    break;
                } else if c == '\\' {
                    i += 1;
                    col += 1;
                    if i >= len {
                        break;
                    }
                    let esc = bytes[i] as char;
                    match esc {
                        'n' => s.push('\n'),
                        't' => s.push('\t'),
                        'r' => s.push('\r'),
                        '"' => s.push('"'),
                        '\\' => s.push('\\'),
                        other => {
                            return Err(LexError {
                                span: Span { line, col, start: i, end: i + 1 },
                                message: format!("unknown escape sequence `\\{}`", other),
                            });
                        }
                    }
                    i += 1;
                    col += 1;
                } else if c == '\n' {
                    return Err(LexError {
                        span: Span { line: start_line, col: start_col, start, end: i },
                        message: "unterminated string literal".to_string(),
                    });
                } else {
                    // Handle UTF-8 multi-byte characters cleanly
                    let rest = &src[i..];
                    let ch_utf8 = rest.chars().next().unwrap();
                    s.push(ch_utf8);
                    let clen = ch_utf8.len_utf8();
                    i += clen;
                    col += 1;
                }
            }
            if !closed {
                return Err(LexError {
                    span: Span { line: start_line, col: start_col, start, end: i },
                    message: "unterminated string literal".to_string(),
                });
            }
            tokens.push(Token {
                kind: TokenKind::String(s),
                span: Span { line: start_line, col: start_col, start, end: i },
            });
            continue;
        }

        // Integer literal
        if ch.is_ascii_digit() {
            while i < len && (bytes[i].is_ascii_digit() || bytes[i] == b'_') {
                i += 1;
                col += 1;
            }
            let text: String = src[start..i].chars().filter(|&c| c != '_').collect();
            let val: i64 = text.parse().map_err(|e| LexError {
                span: Span { line: start_line, col: start_col, start, end: i },
                message: format!("invalid integer literal `{}`: {}", text, e),
            })?;
            tokens.push(Token {
                kind: TokenKind::Int(val),
                span: Span { line: start_line, col: start_col, start, end: i },
            });
            continue;
        }

        // @alias
        if ch == '@' {
            i += 1;
            col += 1;
            let id_start = i;
            while i < len && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                i += 1;
                col += 1;
            }
            if i == id_start {
                return Err(LexError {
                    span: Span { line: start_line, col: start_col, start, end: i },
                    message: "expected package alias after `@`".to_string(),
                });
            }
            let alias = src[id_start..i].to_string();
            tokens.push(Token {
                kind: TokenKind::AtIdent(alias),
                span: Span { line: start_line, col: start_col, start, end: i },
            });
            continue;
        }

        // Identifier or keyword
        if ch.is_ascii_alphabetic() || ch == '_' {
            while i < len && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                i += 1;
                col += 1;
            }
            let text = &src[start..i];
            let kind = match text {
                "pub" => TokenKind::KwPub,
                "all" => TokenKind::KwAll,
                "type" => TokenKind::KwType,
                "record" => TokenKind::KwRecord,
                "error" => TokenKind::KwError,
                "capability" => TokenKind::KwCapability,
                "layer" => TokenKind::KwLayer,
                "fn" => TokenKind::KwFn,
                "test" => TokenKind::KwTest,
                "let" => TokenKind::KwLet,
                "if" => TokenKind::KwIf,
                "then" => TokenKind::KwThen,
                "else" => TokenKind::KwElse,
                "match" => TokenKind::KwMatch,
                "with" => TokenKind::KwWith,
                "raise" => TokenKind::KwRaise,
                "catch" => TokenKind::KwCatch,
                "true" => TokenKind::KwTrue,
                "false" => TokenKind::KwFalse,
                "where" => TokenKind::KwWhere,
                "requires" => TokenKind::KwRequires,
                "ensures" => TokenKind::KwEnsures,
                "flow" => TokenKind::KwFlow,
                "multishot" => TokenKind::KwMultishot,
                "handle" => TokenKind::KwHandle,
                "foreign" => TokenKind::KwForeign,
                "and" => TokenKind::KwAnd,
                "or" => TokenKind::KwOr,
                "not" => TokenKind::KwNot,
                _ => {
                    if text.starts_with(|c: char| c.is_ascii_uppercase()) {
                        TokenKind::UpperIdent(text.to_string())
                    } else {
                        TokenKind::LowerIdent(text.to_string())
                    }
                }
            };
            tokens.push(Token {
                kind,
                span: Span { line: start_line, col: start_col, start, end: i },
            });
            continue;
        }

        // Two-character operators
        if i + 1 < len {
            let two = &src[i..i + 2];
            let two_kind = match two {
                "|>" => Some(TokenKind::PipeRight),
                "->" => Some(TokenKind::Arrow),
                "==" => Some(TokenKind::EqEq),
                "!=" => Some(TokenKind::BangEq),
                "<=" => Some(TokenKind::Le),
                ">=" => Some(TokenKind::Ge),
                "&&" => Some(TokenKind::AmpAmp),
                "||" => Some(TokenKind::PipePipe),
                "++" => Some(TokenKind::PlusPlus),
                _ => None,
            };
            if let Some(kind) = two_kind {
                i += 2;
                col += 2;
                tokens.push(Token {
                    kind,
                    span: Span { line: start_line, col: start_col, start, end: i },
                });
                continue;
            }
        }

        // Single-character punctuation & operators
        let one_kind = match ch {
            '(' => Some(TokenKind::LParen),
            ')' => Some(TokenKind::RParen),
            '[' => Some(TokenKind::LBracket),
            ']' => Some(TokenKind::RBracket),
            '{' => Some(TokenKind::LBrace),
            '}' => Some(TokenKind::RBrace),
            ',' => Some(TokenKind::Comma),
            ':' => Some(TokenKind::Colon),
            '.' => Some(TokenKind::Dot),
            '|' => Some(TokenKind::Pipe),
            '\\' => Some(TokenKind::Backslash),
            '=' => Some(TokenKind::Eq),
            '!' => Some(TokenKind::Bang),
            '<' => Some(TokenKind::Lt),
            '>' => Some(TokenKind::Gt),
            '+' => Some(TokenKind::Plus),
            '-' => Some(TokenKind::Minus),
            '*' => Some(TokenKind::Star),
            '/' => Some(TokenKind::Slash),
            '%' => Some(TokenKind::Percent),
            _ => None,
        };
        if let Some(kind) = one_kind {
            i += 1;
            col += 1;
            tokens.push(Token {
                kind,
                span: Span { line: start_line, col: start_col, start, end: i },
            });
            continue;
        }

        return Err(LexError {
            span: Span { line: start_line, col: start_col, start, end: i + 1 },
            message: format!("unexpected character `{}`", ch),
        });
    }

    tokens.push(Token {
        kind: TokenKind::Eof,
        span: Span { line, col, start: len, end: len },
    });
    Ok(tokens)
}
