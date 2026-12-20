pub mod contracts;
pub mod fsl;
pub mod solver;

use contracts::{verify_contracts, ContractProofResult};
use fsl::{verify_flows, FlowProofResult};
use std::path::Path;
use tky_types::CheckedWorkspace;

#[derive(Debug, Clone)]
pub struct ProofReport {
    pub contracts: Vec<ContractProofResult>,
    pub flows: Vec<FlowProofResult>,
}

impl ProofReport {
    pub fn all_passed(&self) -> bool {
        self.contracts.iter().all(|c| c.passed()) && self.flows.iter().all(|f| f.passed)
    }

    pub fn format_summary(&self) -> String {
        let mut out = String::new();
        for c in &self.contracts {
            let status = if c.passed() { "PROVED" } else { "FAILED" };
            out.push_str(&format!(
                "[contract] {} ({}): {} ({})\n",
                c.fn_name, c.kind, status, c.outcome
            ));
        }
        for f in &self.flows {
            let status = if f.passed { "PROVED" } else { "FAILED" };
            out.push_str(&format!(
                "[flow] {} over {}: {} ({}) [{}]\n",
                f.flow_name,
                f.adt_name,
                status,
                f.summary,
                f.fsl_path.display()
            ));
        }
        out
    }
}

pub fn prove_workspace(ws: &CheckedWorkspace, build_dir: &Path) -> Result<ProofReport, String> {
    let contracts = verify_contracts(ws);
    let flows = verify_flows(ws, build_dir)?;
    Ok(ProofReport { contracts, flows })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use tky_pkg::discover_workspace;
    use tky_types::{check_workspace, CheckMode};

    fn make_temp_project(name: &str, files: &[(&str, &str)]) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("tky_prove_test_{}_{}", name, std::process::id()));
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
    fn proves_valid_refinement_and_debit_contract() {
        let dir = make_temp_project(
            "valid_contract",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main false\n"),
                (
                    "bank.tky",
                    r#"
pub type Amount = Int where self > 0 and self <= 1000000

pub fn debitBalance : Int -> Amount -> Int
  requires balance >= amount
  ensures \next -> next >= 0 and next < balance
pub fn debitBalance balance amount =
  balance - amount

pub fn safeTransfer : Int -> Amount -> Int
pub fn safeTransfer balance amt =
  if balance >= amt then
    debitBalance balance amt
  else
    balance
"#,
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let ws = check_workspace(&graph, CheckMode::Normal).unwrap();
        let report = prove_workspace(&ws, &dir.join("_build")).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(report.all_passed(), "expected all contracts to pass:\n{}", report.format_summary());
        assert!(report.contracts.len() >= 2);
    }

    #[test]
    fn rejects_buggy_contract_with_counterexample() {
        let dir = make_temp_project(
            "buggy_contract",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main false\n"),
                (
                    "bank.tky",
                    r#"
pub type Amount = Int where self > 0 and self <= 1000000

pub fn buggyDebit : Int -> Amount -> Int
  requires balance >= amount
  ensures \next -> next >= 0 and next < balance
pub fn buggyDebit balance amount =
  balance + amount
"#,
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let ws = check_workspace(&graph, CheckMode::Normal).unwrap();
        let report = prove_workspace(&ws, &dir.join("_build")).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(!report.all_passed(), "buggyDebit must fail proof");
        let summary = report.format_summary();
        assert!(summary.contains("COUNTEREXAMPLE"), "expected counterexample, got:\n{}", summary);
    }

    #[test]
    fn verifies_valid_order_lifecycle_flow_via_fslc() {
        let dir = make_temp_project(
            "valid_flow",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main false\n"),
                (
                    "order.tky",
                    r#"
pub(all) type OrderStatus = Pending | Paid | Cancelled

pub flow OrderLifecycle over OrderStatus =
  init Pending
  step pay : Pending -> Paid
  step cancel : Pending -> Cancelled
  terminal Paid, Cancelled
  invariant "paid_never_cancels" = not (canTransition Paid Cancelled)
"#,
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let ws = check_workspace(&graph, CheckMode::Normal).unwrap();
        let report = prove_workspace(&ws, &dir.join("_build")).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(report.all_passed(), "expected OrderLifecycle to prove via fslc:\n{}", report.format_summary());
        assert_eq!(report.flows.len(), 1);
        assert!(report.flows[0].summary.contains("PROVED"));
    }

    #[test]
    fn rejects_buggy_flow_invariant_via_fslc() {
        let dir = make_temp_project(
            "buggy_flow",
            &[
                ("tky.mod", "module \"demo\"\nversion \"0.1.0\"\n"),
                ("tky.pkg", "is_main false\n"),
                (
                    "order.tky",
                    r#"
pub(all) type OrderStatus = Pending | Paid | Cancelled

pub flow BuggyOrderLifecycle over OrderStatus =
  init Pending
  step pay : Pending -> Paid
  step cancel : Pending -> Cancelled
  step badCancel : Paid -> Cancelled
  terminal Paid, Cancelled
  invariant "paid_never_cancels" = not (canTransition Paid Cancelled)
"#,
                ),
            ],
        );
        let graph = discover_workspace(&dir).unwrap();
        let ws = check_workspace(&graph, CheckMode::Normal).unwrap();
        let report = prove_workspace(&ws, &dir.join("_build")).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(!report.all_passed(), "buggy flow must be rejected by fslc");
        assert!(!report.flows[0].passed);
    }
}
