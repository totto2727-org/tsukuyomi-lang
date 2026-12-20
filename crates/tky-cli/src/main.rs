use std::env;
use std::process;
use tky_cli::{
    cmd_build_cranelift, cmd_build_wasm, cmd_build_with_options, cmd_check, cmd_lsp, cmd_prove,
    cmd_run, cmd_run_cranelift, cmd_run_wasm, cmd_test, resolve_dir,
};

fn print_usage() {
    eprintln!("Tsukuyomi (tky) Stage 0 Compiler & Runtime");
    eprintln!("Usage:");
    eprintln!("  tky check [dir]");
    eprintln!("  tky prove [dir]");
    eprintln!("  tky build [--target native|wasm] [--backend c|cranelift] [--emit-header] [dir]");
    eprintln!("  tky run [--target native|wasm] [--backend c|cranelift] [dir] [-- args...]");
    eprintln!("  tky test [dir]");
    eprintln!("  tky lsp");
}

struct BuildRunArgs<'a> {
    target: String,
    backend: String,
    emit_header: bool,
    dir_arg: Option<&'a str>,
    prog_args: Vec<String>,
}

fn parse_target_and_args<'a>(rest: &'a [String]) -> Result<BuildRunArgs<'a>, String> {
    let mut target = "native".to_string();
    let mut backend = "c".to_string();
    let mut emit_header = false;
    let mut dir_arg: Option<&'a str> = None;
    let mut prog_args: Vec<String> = Vec::new();
    let mut i = 0;
    while i < rest.len() {
        let a = rest[i].as_str();
        if a == "--" {
            prog_args.extend_from_slice(&rest[i + 1..]);
            break;
        } else if a == "--target" {
            if i + 1 >= rest.len() {
                return Err(
                    "missing value for --target (expected `native` or `wasm`)".to_string(),
                );
            }
            target = rest[i + 1].clone();
            i += 2;
            continue;
        } else if let Some(val) = a.strip_prefix("--target=") {
            target = val.to_string();
            i += 1;
            continue;
        } else if a == "--backend" {
            if i + 1 >= rest.len() {
                return Err(
                    "missing value for --backend (expected `c` or `cranelift`)".to_string(),
                );
            }
            backend = rest[i + 1].clone();
            i += 2;
            continue;
        } else if let Some(val) = a.strip_prefix("--backend=") {
            backend = val.to_string();
            i += 1;
            continue;
        } else if a == "--emit-header" {
            emit_header = true;
            i += 1;
            continue;
        } else if dir_arg.is_none() {
            dir_arg = Some(a);
        } else {
            prog_args.push(rest[i].clone());
        }
        i += 1;
    }
    if target != "native" && target != "wasm" {
        return Err(format!(
            "unknown target `{}` (expected `native` or `wasm`)",
            target
        ));
    }
    if backend != "c" && backend != "cranelift" {
        return Err(format!(
            "unknown backend `{}` (expected `c` or `cranelift`)",
            backend
        ));
    }
    Ok(BuildRunArgs {
        target,
        backend,
        emit_header,
        dir_arg,
        prog_args,
    })
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.is_empty() {
        print_usage();
        process::exit(1);
    }

    let sub = args[0].as_str();
    let rest = &args[1..];

    let res: Result<i32, String> = match sub {
        "check" => {
            let dir = resolve_dir(rest.first().map(|s| s.as_str()));
            cmd_check(&dir).map(|()| {
                println!("OK: checked {}", dir.display());
                0
            })
        }
        "prove" => {
            let dir = resolve_dir(rest.first().map(|s| s.as_str()));
            cmd_prove(&dir).map(|report| {
                print!("{}", report.format_summary());
                println!(
                    "OK: proved {} contract obligation(s) and {} flow(s) in {}",
                    report.contracts.len(),
                    report.flows.len(),
                    dir.display()
                );
                0
            })
        }
        "build" => match parse_target_and_args(rest) {
            Err(e) => Err(e),
            Ok(parsed) => {
                let dir = resolve_dir(parsed.dir_arg);
                if parsed.target == "wasm" {
                    cmd_build_wasm(&dir).map(|out| {
                        println!(
                            "Built Wasm ({} bytes): {} + {} + {}",
                            out.wasm_size_bytes,
                            out.wasm_path.display(),
                            out.mjs_path.display(),
                            out.dts_path.display()
                        );
                        0
                    })
                } else if parsed.backend == "cranelift" {
                    cmd_build_cranelift(&dir).map(|out| {
                        println!(
                            "Built Cranelift object ({} bytes): {}",
                            out.object_size_bytes,
                            out.object_path.display()
                        );
                        if out.binary_path.is_file() {
                            println!("Built: {}", out.binary_path.display());
                        }
                        0
                    })
                } else {
                    cmd_build_with_options(&dir, parsed.emit_header).map(|out| {
                        if out.binary_path.is_file() {
                            println!("Built: {}", out.binary_path.display());
                        }
                        if let Some(h) = &out.abi_header {
                            println!("Header: {}", h.display());
                        }
                        if let Some(a) = &out.static_archive {
                            println!("Archive: {}", a.display());
                        }
                        0
                    })
                }
            }
        },
        "run" => match parse_target_and_args(rest) {
            Err(e) => Err(e),
            Ok(parsed) => {
                let dir = resolve_dir(parsed.dir_arg);
                if parsed.target == "wasm" {
                    cmd_run_wasm(&dir, &parsed.prog_args)
                } else if parsed.backend == "cranelift" {
                    cmd_run_cranelift(&dir, &parsed.prog_args)
                } else {
                    cmd_run(&dir, &parsed.prog_args)
                }
            }
        },
        "test" => {
            let dir = resolve_dir(rest.first().map(|s| s.as_str()));
            cmd_test(&dir)
        }
        "lsp" => cmd_lsp().map(|()| 0),
        "-h" | "--help" | "help" => {
            print_usage();
            Ok(0)
        }
        other => Err(format!("unknown subcommand `{}`", other)),
    };

    match res {
        Ok(code) => process::exit(code),
        Err(msg) => {
            eprintln!("error: {}", msg);
            process::exit(1);
        }
    }
}
