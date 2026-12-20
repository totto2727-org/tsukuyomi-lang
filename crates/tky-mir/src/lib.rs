pub mod dce;
pub mod ir;
pub mod lower;

pub use dce::eliminate_dead_code;
pub use ir::*;
pub use lower::{lower_workspace, sanitize_ident, LowerMode};
