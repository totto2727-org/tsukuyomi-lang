pub mod analysis;
pub mod protocol;

use crate::analysis::{Diagnostic, WorkspaceAnalyzer};
use crate::protocol::{
    notification, path_to_uri, read_message, response_err, response_ok, span_to_lsp_range,
    uri_to_path, write_message,
};
use serde_json::{json, Value};
use std::io::{self, BufRead, BufReader, BufWriter, Write};
use std::path::Path;

pub struct LspServer {
    analyzer: WorkspaceAnalyzer,
    shutdown_requested: bool,
}

impl Default for LspServer {
    fn default() -> Self {
        Self::new()
    }
}

impl LspServer {
    pub fn new() -> Self {
        Self {
            analyzer: WorkspaceAnalyzer::new(),
            shutdown_requested: false,
        }
    }

    /// Run the LSP server over standard input / standard output (`tky lsp`).
    pub fn run_stdio() -> Result<(), String> {
        let stdin = io::stdin();
        let stdout = io::stdout();
        let reader = BufReader::new(stdin.lock());
        let writer = BufWriter::new(stdout.lock());
        let mut server = Self::new();
        server.run_with_io(reader, writer)
    }

    /// Run the JSON-RPC 2.0 `Content-Length` message loop over arbitrary `BufRead` / `Write`.
    pub fn run_with_io<R: BufRead, W: Write>(
        &mut self,
        mut reader: R,
        mut writer: W,
    ) -> Result<(), String> {
        while let Some(msg) = read_message(&mut reader)? {
            let method = msg
                .get("method")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let id = msg.get("id").cloned();
            let params = msg.get("params").cloned().unwrap_or(Value::Null);

            match method.as_str() {
                "initialize" => {
                    if let Some(req_id) = id {
                        let result = json!({
                            "capabilities": {
                                "textDocumentSync": {
                                    "openClose": true,
                                    "change": 1,
                                    "save": { "includeText": true }
                                },
                                "hoverProvider": true,
                                "definitionProvider": true
                            },
                            "serverInfo": {
                                "name": "tky-lsp",
                                "version": env!("CARGO_PKG_VERSION")
                            }
                        });
                        write_message(&mut writer, &response_ok(req_id, result))?;
                    }
                }
                "initialized" => {}
                "shutdown" => {
                    self.shutdown_requested = true;
                    if let Some(req_id) = id {
                        write_message(&mut writer, &response_ok(req_id, Value::Null))?;
                    }
                }
                "exit" => {
                    break;
                }
                "textDocument/didOpen" => {
                    if let Some((path, text)) = extract_did_open(&params) {
                        self.analyzer.set_overlay(path.clone(), text);
                        self.publish_diagnostics(&path, &mut writer)?;
                    }
                }
                "textDocument/didChange" => {
                    if let Some((path, text)) = extract_did_change(&params) {
                        self.analyzer.set_overlay(path.clone(), text);
                        self.publish_diagnostics(&path, &mut writer)?;
                    }
                }
                "textDocument/didSave" => {
                    if let Some((path, maybe_text)) = extract_did_save(&params) {
                        if let Some(text) = maybe_text {
                            self.analyzer.set_overlay(path.clone(), text);
                        }
                        self.publish_diagnostics(&path, &mut writer)?;
                    }
                }
                "textDocument/hover" => {
                    if let Some(req_id) = id {
                        let result = match extract_text_doc_pos(&params) {
                            Some((path, line, col)) => match self.analyzer.hover_at(&path, line, col) {
                                Some(md) => json!({
                                    "contents": {
                                        "kind": "markdown",
                                        "value": md
                                    }
                                }),
                                None => Value::Null,
                            },
                            None => Value::Null,
                        };
                        write_message(&mut writer, &response_ok(req_id, result))?;
                    }
                }
                "textDocument/definition" => {
                    if let Some(req_id) = id {
                        let result = match extract_text_doc_pos(&params) {
                            Some((path, line, col)) => {
                                match self.analyzer.definition_at(&path, line, col) {
                                    Some(loc) => json!({
                                        "uri": path_to_uri(&loc.file),
                                        "range": span_to_lsp_range(loc.span)
                                    }),
                                    None => Value::Null,
                                }
                            }
                            None => Value::Null,
                        };
                        write_message(&mut writer, &response_ok(req_id, result))?;
                    }
                }
                _ => {
                    if let Some(req_id) = id {
                        write_message(
                            &mut writer,
                            &response_err(req_id, -32601, &format!("method not found: {}", method)),
                        )?;
                    }
                }
            }
        }
        Ok(())
    }

    fn publish_diagnostics<W: Write>(&mut self, file: &Path, writer: &mut W) -> Result<(), String> {
        let diags_by_file = self.analyzer.analyze_for_file(file);
        for (path, diags) in diags_by_file {
            let lsp_diags: Vec<Value> = diags.iter().map(diagnostic_to_lsp).collect();
            let notif = notification(
                "textDocument/publishDiagnostics",
                json!({
                    "uri": path_to_uri(&path),
                    "diagnostics": lsp_diags
                }),
            );
            write_message(writer, &notif)?;
        }
        Ok(())
    }
}

fn diagnostic_to_lsp(d: &Diagnostic) -> Value {
    json!({
        "range": span_to_lsp_range(d.span),
        "severity": d.severity,
        "source": d.source,
        "message": d.message
    })
}

fn extract_did_open(params: &Value) -> Option<(std::path::PathBuf, String)> {
    let td = params.get("textDocument")?;
    let uri = td.get("uri")?.as_str()?;
    let text = td.get("text")?.as_str()?.to_string();
    let path = uri_to_path(uri)?;
    Some((path, text))
}

fn extract_did_change(params: &Value) -> Option<(std::path::PathBuf, String)> {
    let uri = params.get("textDocument")?.get("uri")?.as_str()?;
    let path = uri_to_path(uri)?;
    let changes = params.get("contentChanges")?.as_array()?;
    let last = changes.last()?;
    let text = last.get("text")?.as_str()?.to_string();
    Some((path, text))
}

fn extract_did_save(params: &Value) -> Option<(std::path::PathBuf, Option<String>)> {
    let uri = params.get("textDocument")?.get("uri")?.as_str()?;
    let path = uri_to_path(uri)?;
    let text = params.get("text").and_then(Value::as_str).map(|s| s.to_string());
    Some((path, text))
}

fn extract_text_doc_pos(params: &Value) -> Option<(std::path::PathBuf, u32, u32)> {
    let uri = params.get("textDocument")?.get("uri")?.as_str()?;
    let path = uri_to_path(uri)?;
    let pos = params.get("position")?;
    let line = pos.get("line")?.as_u64()? as u32;
    let col = pos.get("character")?.as_u64()? as u32;
    Some((path, line, col))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::io::Cursor;
    use std::path::PathBuf;

    fn frame(msg: &Value) -> Vec<u8> {
        let mut buf = Vec::new();
        write_message(&mut buf, msg).expect("frame message");
        buf
    }

    fn read_all_messages(bytes: &[u8]) -> Vec<Value> {
        let mut cursor = Cursor::new(bytes);
        let mut out = Vec::new();
        while let Some(m) = read_message(&mut cursor).expect("read response") {
            out.push(m);
        }
        out
    }

    fn repo_root() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .expect("crates dir")
            .parent()
            .expect("repo root")
            .to_path_buf()
    }

    #[test]
    fn lsp_hover_and_cross_package_definition_on_parallel_demo() {
        let demo = repo_root().join("examples/parallel_demo");
        let main_file = demo.join("cmd/main/main.tky");
        let amount_file = demo.join("domain/amount.tky");
        let decision_file = demo.join("domain/decision.tky");
        let main_src = fs::read_to_string(&main_file).expect("read main.tky");
        let decision_src = fs::read_to_string(&decision_file).expect("read decision.tky");

        // Locate `@dom.makeAmount` in main.tky
        let (make_amt_line, make_amt_col) = main_src
            .lines()
            .enumerate()
            .find_map(|(i, l)| l.find("@dom.makeAmount").map(|c| (i as u32, (c + 6) as u32)))
            .expect("find @dom.makeAmount");

        // Locate `runScopedCancel` in main.tky (has `! [RiskRejected] with { Clock, AuditLog, Metrics }`)
        let (scoped_line, scoped_col) = main_src
            .lines()
            .enumerate()
            .find_map(|(i, l)| l.find("fn runScopedCancel :").map(|c| (i as u32, (c + 5) as u32)))
            .expect("find runScopedCancel");

        // Locate `secretScale` in decision.tky (same-package multi-file reference to amount.tky)
        let (secret_line, secret_col) = decision_src
            .lines()
            .enumerate()
            .find_map(|(i, l)| l.find("secretScale").map(|c| (i as u32, (c + 2) as u32)))
            .expect("find secretScale");

        let mut input = Vec::new();
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {}
        })));
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "method": "initialized",
            "params": {}
        })));
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "method": "textDocument/didOpen",
            "params": {
                "textDocument": {
                    "uri": path_to_uri(&main_file),
                    "languageId": "tsukuyomi",
                    "version": 1,
                    "text": main_src
                }
            }
        })));
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "textDocument/hover",
            "params": {
                "textDocument": { "uri": path_to_uri(&main_file) },
                "position": { "line": make_amt_line, "character": make_amt_col }
            }
        })));
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "textDocument/hover",
            "params": {
                "textDocument": { "uri": path_to_uri(&main_file) },
                "position": { "line": scoped_line, "character": scoped_col }
            }
        })));
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "textDocument/definition",
            "params": {
                "textDocument": { "uri": path_to_uri(&main_file) },
                "position": { "line": make_amt_line, "character": make_amt_col }
            }
        })));
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "id": 5,
            "method": "textDocument/definition",
            "params": {
                "textDocument": { "uri": path_to_uri(&decision_file) },
                "position": { "line": secret_line, "character": secret_col }
            }
        })));
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "id": 6,
            "method": "shutdown",
            "params": null
        })));
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "method": "exit",
            "params": null
        })));

        let mut output = Vec::new();
        let mut server = LspServer::new();
        server
            .run_with_io(Cursor::new(input), &mut output)
            .expect("run LSP session");

        let msgs = read_all_messages(&output);

        // 1. Initialize response
        let init_resp = msgs.iter().find(|m| m.get("id") == Some(&json!(1))).unwrap();
        assert_eq!(init_resp["result"]["capabilities"]["hoverProvider"], json!(true));
        assert_eq!(init_resp["result"]["capabilities"]["definitionProvider"], json!(true));

        // 2. Hover on `@dom.makeAmount`: `pub fn makeAmount : Int -> Amount ! [InvalidAmount]`
        let hover_amt = msgs.iter().find(|m| m.get("id") == Some(&json!(2))).unwrap();
        let hover_amt_md = hover_amt["result"]["contents"]["value"].as_str().unwrap();
        assert!(
            hover_amt_md.contains("pub fn makeAmount : Int -> Amount ! [InvalidAmount]"),
            "unexpected hover for @dom.makeAmount:\n{}",
            hover_amt_md
        );

        // 3. Hover on `runScopedCancel`: shows `A ! E with R`
        let hover_scoped = msgs.iter().find(|m| m.get("id") == Some(&json!(3))).unwrap();
        let hover_scoped_md = hover_scoped["result"]["contents"]["value"].as_str().unwrap();
        assert!(
            hover_scoped_md.contains("private fn runScopedCancel")
                && hover_scoped_md.contains("! [RiskRejected]")
                && hover_scoped_md.contains("with {")
                && hover_scoped_md.contains("AuditLog"),
            "unexpected hover for runScopedCancel:\n{}",
            hover_scoped_md
        );

        // 4. Cross-package go-to-definition `@dom.makeAmount` -> `domain/amount.tky`
        let def_amt = msgs.iter().find(|m| m.get("id") == Some(&json!(4))).unwrap();
        let def_amt_uri = def_amt["result"]["uri"].as_str().unwrap();
        let def_amt_path = uri_to_path(def_amt_uri).unwrap();
        assert_eq!(
            fs::canonicalize(&def_amt_path).unwrap(),
            fs::canonicalize(&amount_file).unwrap()
        );

        // 5. Same-package multi-file go-to-definition `secretScale` in `decision.tky` -> `amount.tky`
        let def_sec = msgs.iter().find(|m| m.get("id") == Some(&json!(5))).unwrap();
        let def_sec_uri = def_sec["result"]["uri"].as_str().unwrap();
        let def_sec_path = uri_to_path(def_sec_uri).unwrap();
        assert_eq!(
            fs::canonicalize(&def_sec_path).unwrap(),
            fs::canonicalize(&amount_file).unwrap()
        );
    }

    #[test]
    fn lsp_publishes_diagnostics_for_type_effect_visibility_and_contract_errors_with_overlays() {
        let tmp = std::env::temp_dir().join(format!("tky_lsp_diag_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(tmp.join("dom")).unwrap();
        fs::create_dir_all(tmp.join("app")).unwrap();
        fs::write(tmp.join("tky.mod"), "module \"demo\"\nversion \"0.1.0\"\n").unwrap();
        fs::write(tmp.join("dom/tky.pkg"), "is_main false\n").unwrap();
        fs::write(
            tmp.join("dom/amount.tky"),
            r#"pub record SecretBox {
  value : Int
}

pub type PosInt = Int where self > 0

pub fn checkedSub : Int -> PosInt -> Int
  requires balance >= amt
  ensures \next -> next >= 0 and next < balance
pub fn checkedSub balance amt =
  balance - amt
"#,
        )
        .unwrap();
        fs::write(
            tmp.join("app/tky.pkg"),
            "is_main true\nimport {\n  \"demo/dom\" as @dom\n}\n",
        )
        .unwrap();
        let app_main = tmp.join("app/main.tky");
        let valid_main = r#"pub fn main () =
  let _ = @dom.checkedSub 100 10
  ()
"#;
        fs::write(&app_main, valid_main).unwrap();

        let dom_file = tmp.join("dom/amount.tky");
        let broken_visibility = "pub fn main () = @dom.SecretBox { value = 42 }\n";
        let broken_effect = r#"pub error Boom { code : Int }
pub fn fail : Int -> Int ! [Boom]
pub fn fail x = raise (Boom { code = x })
pub fn bad : Int -> Int ! Never
pub fn bad x = fail x
pub fn main () = ()
"#;
        let broken_contract = r#"pub record SecretBox {
  value : Int
}

pub type PosInt = Int where self > 0

pub fn checkedSub : Int -> PosInt -> Int
  requires balance >= amt
  ensures \next -> next >= 0 and next < balance
pub fn checkedSub balance amt =
  balance + amt
"#;

        let mut input = Vec::new();
        input.extend(frame(&json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {} })));
        // Open valid main -> hover on `@dom.checkedSub` should show requires/ensures + refinement!
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "method": "textDocument/didOpen",
            "params": {
                "textDocument": {
                    "uri": path_to_uri(&app_main),
                    "languageId": "tsukuyomi",
                    "version": 1,
                    "text": valid_main
                }
            }
        })));
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "textDocument/hover",
            "params": {
                "textDocument": { "uri": path_to_uri(&app_main) },
                "position": { "line": 1, "character": 16 }
            }
        })));
        // Change main.tky in-memory to violate opaque `pub` record visibility
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "method": "textDocument/didChange",
            "params": {
                "textDocument": { "uri": path_to_uri(&app_main), "version": 2 },
                "contentChanges": [{ "text": broken_visibility }]
            }
        })));
        // Change main.tky in-memory to violate unhandled effect error
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "method": "textDocument/didChange",
            "params": {
                "textDocument": { "uri": path_to_uri(&app_main), "version": 3 },
                "contentChanges": [{ "text": broken_effect }]
            }
        })));
        // Restore main.tky and break `checkedSub` contract in-memory
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "method": "textDocument/didChange",
            "params": {
                "textDocument": { "uri": path_to_uri(&app_main), "version": 4 },
                "contentChanges": [{ "text": valid_main }]
            }
        })));
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "method": "textDocument/didChange",
            "params": {
                "textDocument": { "uri": path_to_uri(&dom_file), "version": 2 },
                "contentChanges": [{ "text": broken_contract }]
            }
        })));
        input.extend(frame(&json!({ "jsonrpc": "2.0", "id": 3, "method": "shutdown", "params": null })));
        input.extend(frame(&json!({ "jsonrpc": "2.0", "method": "exit", "params": null })));

        let mut output = Vec::new();
        let mut server = LspServer::new();
        server
            .run_with_io(Cursor::new(input), &mut output)
            .expect("run LSP diagnostics session");

        let msgs = read_all_messages(&output);

        // Verify hover includes contracts (`requires` / `ensures`) and `where` refinement
        let hover_sub = msgs.iter().find(|m| m.get("id") == Some(&json!(2))).unwrap();
        let hover_md = hover_sub["result"]["contents"]["value"].as_str().unwrap();
        assert!(
            hover_md.contains("requires balance >= amt")
                && hover_md.contains("ensures")
                && hover_md.contains("where self > 0"),
            "expected contracts and refinement in hover:\n{}",
            hover_md
        );

        let all_diag_msgs: Vec<String> = msgs
            .iter()
            .filter(|m| m.get("method") == Some(&json!("textDocument/publishDiagnostics")))
            .flat_map(|m| {
                m["params"]["diagnostics"]
                    .as_array()
                    .cloned()
                    .unwrap_or_default()
            })
            .filter_map(|d| d.get("message").and_then(Value::as_str).map(|s| s.to_string()))
            .collect();

        assert!(
            all_diag_msgs.iter().any(|m| m.contains("opaque `pub` record")),
            "expected visibility diagnostic, got: {:?}",
            all_diag_msgs
        );
        assert!(
            all_diag_msgs.iter().any(|m| m.contains("unhandled error")),
            "expected unhandled effect diagnostic, got: {:?}",
            all_diag_msgs
        );
        assert!(
            all_diag_msgs.iter().any(|m| m.contains("COUNTEREXAMPLE")),
            "expected tky-prove contract counterexample diagnostic, got: {:?}",
            all_diag_msgs
        );

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn lsp_hover_displays_effect_and_scoped_layer_construction_errors() {
        let demo = repo_root().join("examples/effect_stdlib_demo");
        let main_file = demo.join("main.tky");
        let main_src = fs::read_to_string(&main_file).expect("read effect_stdlib_demo/main.tky");

        let (eff_line, eff_col) = main_src
            .lines()
            .enumerate()
            .find_map(|(i, l)| l.find("Effect.provide LiveConfig").map(|c| (i as u32, (c + 16) as u32)))
            .expect("find LiveConfig");
        let (sc_line, sc_col) = main_src
            .lines()
            .enumerate()
            .find_map(|(i, l)| l.find("BaseConnLayer |>").map(|c| (i as u32, (c + 2) as u32)))
            .expect("find BaseConnLayer");

        let mut input = Vec::new();
        input.extend(frame(&json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {} })));
        input.extend(frame(&json!({ "jsonrpc": "2.0", "method": "initialized", "params": {} })));
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "textDocument/hover",
            "params": {
                "textDocument": { "uri": path_to_uri(&main_file) },
                "position": { "line": eff_line, "character": eff_col }
            }
        })));
        input.extend(frame(&json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "textDocument/hover",
            "params": {
                "textDocument": { "uri": path_to_uri(&main_file) },
                "position": { "line": sc_line, "character": sc_col }
            }
        })));
        input.extend(frame(&json!({ "jsonrpc": "2.0", "id": 4, "method": "shutdown", "params": null })));
        input.extend(frame(&json!({ "jsonrpc": "2.0", "method": "exit", "params": null })));

        let mut out = Vec::new();
        let mut server = LspServer::new();
        server
            .run_with_io(Cursor::new(input), &mut out)
            .expect("run LSP session");
        let resps = read_all_messages(&out);

        let h_eff = resps.iter().find(|m| m.get("id") == Some(&json!(2))).expect("eff hover");
        let eff_text = h_eff["result"]["contents"]["value"].as_str().unwrap();
        assert!(
            eff_text.contains("effect layer LiveConfig : Config ! [InitError] with { Trace }"),
            "unexpected effect layer hover: {}",
            eff_text
        );

        let h_sc = resps.iter().find(|m| m.get("id") == Some(&json!(3))).expect("scoped hover");
        let sc_text = h_sc["result"]["contents"]["value"].as_str().unwrap();
        assert!(
            sc_text.contains("scoped layer BaseConnLayer : BaseConn ! [InitError] with { Trace }"),
            "unexpected scoped layer hover: {}",
            sc_text
        );
    }
}
