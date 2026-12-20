pub mod checker;
pub mod ty;

pub use checker::{
    check_workspace, AdtInfo, CapabilityInfo, CheckMode, CheckedPackage, CheckedTest,
    CheckedWorkspace, ErrorInfo, FnInfo, LayerInfo, RecordInfo, TypeError, VariantInfo,
};
pub use ty::{CapId, DefId, EffectRow, PkgId, Ty};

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
}
