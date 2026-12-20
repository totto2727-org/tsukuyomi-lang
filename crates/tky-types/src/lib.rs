pub mod checker;
pub mod ty;
pub mod unused;

pub use checker::{
    check_workspace, AdtInfo, CapabilityInfo, CheckMode, CheckedPackage, CheckedTest,
    CheckedWorkspace, ErrorInfo, FlowInfo, FnInfo, ForeignFnInfo, LayerInfo, RecordInfo,
    RefinementInfo, TypeError, VariantInfo,
};
pub use ty::{
    builtin_io_error_id, builtin_refinement_error_id, builtin_timeout_error_id,
    builtin_ts_eval_error_id, CapId, DefId, EffectRow, PkgId, Ty, BUILTIN_IO_ERROR_TAG,
    BUILTIN_REFINEMENT_ERROR_TAG, BUILTIN_TIMEOUT_ERROR_TAG, BUILTIN_TS_EVAL_ERROR_TAG,
};

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use tky_pkg::discover_workspace;

    fn make_temp_project(name: &str, files: &[(&str, &str)]) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("tky_types_test_{}_{}", name, std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        for (rel, content) in files {
            let p = dir.join(rel);
            if let Some(parent) = p.parent() {
                fs::create_dir_all(parent).unwrap();
            }
            fs::write(p, content).unwrap();
        }
        dir
    }

    #[test]
    fn rejects_opaque_pub_type_construction_across_packages() {
        let dir = make_temp_project(
            "opaque_pub",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("dom/tky.pkg", "is_main false\n"),
                (
                    "dom/amount.tky",
                    "pub record Amount { cents : Int }\npub fn makeAmount x = Amount { cents = x }\n",
                ),
                (
                    "app/tky.pkg",
                    "is_main true\nimport {\n  \"demo/dom\" as @dom\n}\n",
                ),
                (
                    "app/main.tky",
                    "pub fn main () = @dom.Amount { cents = 10 }\n",
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let err = check_workspace(&graph, CheckMode::Normal).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(err.message.contains("opaque `pub` record"), "got: {}", err.message);
    }

    #[test]
    fn rejects_unhandled_error_and_allows_catch_subtraction() {
        let dir = make_temp_project(
            "catch_sub",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main true\n"),
                (
                    "main.tky",
                    r#"
pub error Boom { code : Int }

pub fn fail : Int -> Int ! [Boom]
pub fn fail x = raise (Boom { code = x })

pub fn bad : Int -> Int ! Never
pub fn bad x = fail x
"#,
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let err = check_workspace(&graph, CheckMode::Normal).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(err.message.contains("unhandled error"), "got: {}", err.message);

        // Now with catch subtraction -> succeeds!
        let dir2 = make_temp_project(
            "catch_sub_ok",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main true\n"),
                (
                    "main.tky",
                    r#"
pub error Boom { code : Int }

pub fn fail : Int -> Int ! [Boom]
pub fn fail x = raise (Boom { code = x })

pub fn good : Int -> Int ! Never
pub fn good x =
  fail x
    |> catch
      | Boom { code } -> code + 1

pub fn main () =
  let _ = good 5
  ()
"#,
                ),
            ],
        );
        let graph2 = discover_workspace(&dir2).unwrap();
        check_workspace(&graph2, CheckMode::Normal).expect("catch should subtract Boom");
        let _ = fs::remove_dir_all(&dir2);
    }

    #[test]
    fn rejects_missing_capability_and_accepts_layer_provide_merge() {
        let dir = make_temp_project(
            "cap_missing",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main true\n"),
                (
                    "main.tky",
                    r#"
pub capability AuditLog {
  record : String -> Unit ! Never
}

pub fn needsAudit : Unit -> Unit ! Never with { AuditLog }
pub fn needsAudit () = AuditLog.record "hi"

pub fn main () = needsAudit ()
"#,
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let err = check_workspace(&graph, CheckMode::Normal).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(err.message.contains("unprovided capability"), "got: {}", err.message);

        // Now with Layer.provideMerge + Effect.provide -> succeeds!
        let dir2 = make_temp_project(
            "cap_provide_merge",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main true\n"),
                (
                    "main.tky",
                    r#"
pub capability AuditLog {
  record : String -> Unit ! Never
}
pub capability Metrics {
  inc : Int -> Unit ! Never
}

pub layer LiveAudit : AuditLog with { Io } = {
  record = \msg -> @io.println msg
}
pub layer LiveMetrics : Metrics with { AuditLog } = {
  inc = \n -> AuditLog.record (@int.toString n)
}

pub fn work : Unit -> Unit ! Never with { Metrics, AuditLog }
pub fn work () =
  let _ = AuditLog.record "start"
  Metrics.inc 1

pub fn main () =
  let fullLayer = Layer.provideMerge LiveAudit LiveMetrics
  Effect.provide fullLayer (work ())
"#,
                ),
            ],
        );
        let graph2 = discover_workspace(&dir2).unwrap();
        check_workspace(&graph2, CheckMode::Normal).expect("Layer.provideMerge should satisfy Metrics + AuditLog");
        let _ = fs::remove_dir_all(&dir2);
    }

    #[test]
    fn multishot_rejects_linear_resources_popl2024() {
        let cases = [
            (
                "ref_inc",
                r#"
pub multishot capability Nondet { choose : List Int -> Int }
pub fn bad : Ref -> Int with { Nondet }
pub fn bad r =
  let x = Nondet.choose [1, 2]
  let _ = @ref.inc r
  x
"#,
            ),
            (
                "scope_acquire",
                r#"
pub multishot capability Nondet { choose : List Int -> Int }
pub fn bad : Int -> Int with { Nondet }
pub fn bad _ =
  let x = Nondet.choose [1, 2]
  @scope.acquireRelease (\() -> x) (\_ -> ()) (\v -> v + 1)
"#,
            ),
            (
                "fiber_zip",
                r#"
pub multishot capability Nondet { choose : List Int -> Int }
pub fn bad : Int -> (Int, Int) with { Nondet }
pub fn bad _ =
  let x = Nondet.choose [1, 2]
  @fiber.zip (\() -> x) (\() -> x + 1)
"#,
            ),
            (
                "fiber_fork",
                r#"
pub multishot capability Nondet { choose : List Int -> Int }
pub fn bad : Int -> Int with { Nondet }
pub fn bad _ =
  let x = Nondet.choose [1, 2]
  let f = @fiber.fork (\() -> x + 1)
  @fiber.join f
"#,
            ),
            (
                "foreign_call",
                r#"
pub multishot capability Nondet { choose : List Int -> Int }
pub foreign c "c_helper" fn cHelper : Int -> Int
pub fn bad : Int -> Int with { Nondet }
pub fn bad _ =
  let x = Nondet.choose [1, 2]
  cHelper x
"#,
            ),
        ];

        for (label, src) in cases {
            let dir = make_temp_project(
                &format!("multishot_linear_{}", label),
                &[
                    ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                    ("tky.pkg", "is_main false\n"),
                    ("main.tky", src),
                ],
            );
            let graph = discover_workspace(&dir).unwrap();
            let err = check_workspace(&graph, CheckMode::Normal).unwrap_err();
            let _ = fs::remove_dir_all(&dir);
            assert!(
                err.message.contains("control-flow linearity violation"),
                "case `{}` expected control-flow linearity error, got: {}",
                label,
                err.message
            );
        }
    }

    #[test]
    fn flow_rejects_unknown_adt_variant() {
        let dir = make_temp_project(
            "flow_bad_variant",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main false\n"),
                (
                    "main.tky",
                    r#"
pub(all) type OrderStatus = Pending | Paid | Cancelled
pub flow BadFlow over OrderStatus =
  init Pending
  step ship : Pending -> Shipped
  terminal Paid
"#,
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let err = check_workspace(&graph, CheckMode::Normal).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(err.message.contains("unknown variant `Shipped`"), "got: {}", err.message);
    }

    #[test]
    fn rejects_unused_pkg_import() {
        let dir = make_temp_project(
            "unused_import",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("util/tky.pkg", "is_main false\n"),
                ("util/util.tky", "pub fn helper x = x + 1\n"),
                (
                    "app/tky.pkg",
                    "is_main true\nimport {\n  \"demo/util\" as @util\n}\n",
                ),
                ("app/main.tky", "pub fn main () = ()\n"),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let err = check_workspace(&graph, CheckMode::Normal).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(
            err.message.contains("unused package import"),
            "expected unused package import error, got: {}",
            err.message
        );
    }

    #[test]
    fn rejects_unused_private_function() {
        let dir = make_temp_project(
            "unused_private_fn",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main true\n"),
                (
                    "main.tky",
                    r#"
fn deadHelper : Int -> Int
fn deadHelper x = x + 1

pub fn main () = ()
"#,
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let err = check_workspace(&graph, CheckMode::Normal).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(
            err.message.contains("unused private function `deadHelper`"),
            "expected unused private function error, got: {}",
            err.message
        );
    }

    #[test]
    fn rejects_unused_local_variable_and_allows_underscore_prefix() {
        let dir = make_temp_project(
            "unused_local",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main true\n"),
                (
                    "main.tky",
                    r#"
pub fn main () =
  let unusedVal = 42
  ()
"#,
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let err = check_workspace(&graph, CheckMode::Normal).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(
            err.message.contains("unused local variable `unusedVal`"),
            "expected unused local variable error, got: {}",
            err.message
        );

        let dir_ok = make_temp_project(
            "unused_local_underscore_ok",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main true\n"),
                (
                    "main.tky",
                    r#"
pub fn main () =
  let _ignored = 42
  ()
"#,
                ),
            ],
        );
        let graph_ok = discover_workspace(&dir_ok).unwrap();
        let res = check_workspace(&graph_ok, CheckMode::Normal);
        let _ = fs::remove_dir_all(&dir_ok);
        assert!(res.is_ok(), "underscore-prefixed local must be allowed: {:?}", res.err());
    }

    #[test]
    fn rejects_unused_param_and_pattern_bindings() {
        let dir_param = make_temp_project(
            "unused_param",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main false\n"),
                ("main.tky", "pub fn f x y = x\n"),
            ],
        );
        let graph_param = discover_workspace(&dir_param).unwrap();
        let err_param = check_workspace(&graph_param, CheckMode::Normal).unwrap_err();
        let _ = fs::remove_dir_all(&dir_param);
        assert!(
            err_param.message.contains("unused parameter `y`"),
            "expected unused parameter error, got: {}",
            err_param.message
        );

        let dir_pat = make_temp_project(
            "unused_pat",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main false\n"),
                (
                    "main.tky",
                    r#"
pub(all) type Boxed = Wrap Int
pub fn unwrap b =
  match b with
    | Wrap inner -> 0
"#,
                ),
            ],
        );
        let graph_pat = discover_workspace(&dir_pat).unwrap();
        let err_pat = check_workspace(&graph_pat, CheckMode::Normal).unwrap_err();
        let _ = fs::remove_dir_all(&dir_pat);
        assert!(
            err_pat.message.contains("unused pattern binding `inner`"),
            "expected unused pattern binding error, got: {}",
            err_pat.message
        );
    }

    #[test]
    fn rejects_unhandled_effect_layer_construction_error() {
        let dir = make_temp_project(
            "effect_layer_err",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main true\n"),
                (
                    "main.tky",
                    r#"
pub error InitError { reason : String }
pub capability Cfg { get : Unit -> Int ! Never }
pub effect layer BadCfg : Cfg ! [InitError] =
  let _ = raise (InitError { reason = "boom" })
  { get = \_ -> 1 }

pub fn main () =
  let _ = Cfg.get () |> Effect.provide BadCfg
  ()
"#,
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let err = check_workspace(&graph, CheckMode::Normal).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(
            err.message.contains("InitError"),
            "expected unhandled InitError diagnostic, got: {}",
            err.message
        );
    }

    #[test]
    fn rejects_scoped_layer_missing_requires_capability() {
        let dir = make_temp_project(
            "scoped_layer_missing_cap",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main false\n"),
                (
                    "main.tky",
                    r#"
pub capability Logger { log : String -> Unit ! Never }
pub capability Store { read : Unit -> Int ! Never }
pub scoped layer BadStore : Store = {
  acquire = (
    let _ = Logger.log "open"
    1
  ),
  release = \_ -> (),
  make = \n -> { read = \_ -> n }
}
"#,
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let err = check_workspace(&graph, CheckMode::Normal).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(
            err.message.contains("Logger"),
            "expected missing capability Logger diagnostic, got: {}",
            err.message
        );
    }

    #[test]
    fn rejects_unhandled_timeout_error() {
        let dir = make_temp_project(
            "unhandled_timeout",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main true\n"),
                (
                    "main.tky",
                    r#"
pub fn main () =
  let _ = @clock.timeout 10 (\() -> 1)
  ()
"#,
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let err = check_workspace(&graph, CheckMode::Normal).unwrap_err();
        let _ = fs::remove_dir_all(&dir);
        assert!(
            err.message.contains("TimeoutError"),
            "expected unhandled TimeoutError diagnostic, got: {}",
            err.message
        );
    }
}
