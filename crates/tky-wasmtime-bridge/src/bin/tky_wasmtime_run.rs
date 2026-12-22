use std::process::ExitCode;

use tky_wasmtime_bridge::core_runner::{
    DEFAULT_CORE_MAX_MEMORY_BYTES, MAX_CORE_MEMORY_MIB, resolve_core_max_memory_bytes,
};
use tky_wasmtime_bridge::{eval_check_plugin, run_component, run_core_module_with_memory_limit};

enum Mode {
    Core,
    Component,
    Plugin,
}

struct CliArgs {
    mode: Mode,
    wasm_path: String,
    entry: String,
    invoke: String,
    input_json: String,
    fuel_yield: i64,
    fuel_limit: i64,
    max_memory_mib: Option<usize>,
    print_stats: bool,
    pass_args: Vec<String>,
}

fn print_usage() {
    eprintln!(
        "Usage:\n  tky-wasmtime-run [--entry <fn>] [--fuel-yield <n>] [--max-memory-mib <1..={MAX_CORE_MEMORY_MIB}>] [--print-stats] <file.wasm> [-- args...]\n  tky-wasmtime-run --component <file.wasm> [--invoke <expr>] [--print-stats] [-- args...]\n  tky-wasmtime-run --eval-plugin <file.wasm> --input <json> [--fuel-limit <n>] [--print-stats]"
    );
}

fn parse_i64(flag: &str, raw: &str) -> Result<i64, String> {
    raw.parse::<i64>()
        .map_err(|e| format!("invalid integer for {flag}: `{raw}` ({e})"))
}

fn parse_max_memory_mib(raw: &str) -> Result<usize, String> {
    let mib = raw
        .parse::<usize>()
        .map_err(|e| format!("invalid integer for --max-memory-mib: `{raw}` ({e})"))?;
    if mib == 0 || mib > MAX_CORE_MEMORY_MIB {
        return Err(format!(
            "--max-memory-mib must be between 1 and {MAX_CORE_MEMORY_MIB}, got {mib}"
        ));
    }
    Ok(mib)
}

fn parse_args(args: &[String]) -> Result<CliArgs, String> {
    let mut mode = Mode::Core;
    let mut wasm_path = String::new();
    let mut entry = String::new();
    let mut invoke = String::new();
    let mut input_json = "{}".to_string();
    let mut fuel_yield = 10_000i64;
    let mut fuel_limit = 100_000_000i64;
    let mut max_memory_mib = None;
    let mut print_stats = false;
    let mut pass_args = Vec::new();
    let mut i = 0usize;

    while i < args.len() {
        let a = &args[i];
        if a == "--" {
            pass_args.extend(args[i + 1..].iter().cloned());
            break;
        } else if a == "--component" && i + 1 < args.len() {
            mode = Mode::Component;
            wasm_path = args[i + 1].clone();
            i += 2;
        } else if a == "--eval-plugin" && i + 1 < args.len() {
            mode = Mode::Plugin;
            wasm_path = args[i + 1].clone();
            i += 2;
        } else if a == "--entry" && i + 1 < args.len() {
            entry = args[i + 1].clone();
            i += 2;
        } else if a == "--invoke" && i + 1 < args.len() {
            invoke = args[i + 1].clone();
            i += 2;
        } else if a == "--input" && i + 1 < args.len() {
            input_json = args[i + 1].clone();
            i += 2;
        } else if a == "--fuel-yield" && i + 1 < args.len() {
            fuel_yield = parse_i64("--fuel-yield", &args[i + 1])?;
            i += 2;
        } else if a == "--fuel-limit" && i + 1 < args.len() {
            fuel_limit = parse_i64("--fuel-limit", &args[i + 1])?;
            i += 2;
        } else if a == "--max-memory-mib" && i + 1 < args.len() {
            max_memory_mib = Some(parse_max_memory_mib(&args[i + 1])?);
            i += 2;
        } else if a == "--print-stats" {
            print_stats = true;
            i += 1;
        } else if a == "--help" || a == "-h" {
            return Err("HELP".to_string());
        } else if wasm_path.is_empty() {
            wasm_path = a.clone();
            i += 1;
        } else {
            pass_args.push(a.clone());
            i += 1;
        }
    }

    if wasm_path.is_empty() {
        return Err("missing <file.wasm> argument".to_string());
    }

    Ok(CliArgs {
        mode,
        wasm_path,
        entry,
        invoke,
        input_json,
        fuel_yield,
        fuel_limit,
        max_memory_mib,
        print_stats,
        pass_args,
    })
}

fn main() -> ExitCode {
    let raw_args: Vec<String> = std::env::args().skip(1).collect();
    let cli = match parse_args(&raw_args) {
        Ok(parsed) => parsed,
        Err(msg) if msg == "HELP" => {
            print_usage();
            return ExitCode::SUCCESS;
        }
        Err(msg) => {
            eprintln!("tky-wasmtime-run error: {msg}");
            print_usage();
            return ExitCode::from(2);
        }
    };

    match cli.mode {
        Mode::Core => {
            let max_memory_bytes = cli.max_memory_mib.map_or_else(
                || resolve_core_max_memory_bytes(DEFAULT_CORE_MAX_MEMORY_BYTES),
                |mib| mib * 1024 * 1024,
            );
            match run_core_module_with_memory_limit(
                &cli.wasm_path,
                &cli.entry,
                cli.pass_args,
                cli.fuel_yield,
                false,
                max_memory_bytes,
            ) {
                Ok(resp) => {
                    if cli.print_stats {
                        eprintln!(
                            "[tky-wasmtime-run] mode=core exit_code={} elapsed_us={} live_allocations={} fuel_consumed={}",
                            resp.exit_code,
                            resp.elapsed_us,
                            resp.live_allocations,
                            resp.fuel_consumed
                        );
                    }
                    if resp.live_allocations != 0 {
                        eprintln!(
                            "PERCEUS RC LEAK DETECTED (Wasmtime): {} live allocations remaining",
                            resp.live_allocations
                        );
                        return ExitCode::from(2);
                    }
                    if resp.exit_code != 0 {
                        return ExitCode::from(u8::try_from(resp.exit_code).unwrap_or(1));
                    }
                    ExitCode::SUCCESS
                }
                Err(err) => {
                    eprintln!("tky-wasmtime-run error: {err}");
                    ExitCode::from(1)
                }
            }
        }
        Mode::Component => match run_component(&cli.wasm_path, &cli.invoke, cli.pass_args) {
            Ok(resp) => {
                if !resp.output.is_empty() {
                    println!("{}", resp.output);
                }
                if cli.print_stats {
                    eprintln!(
                        "[tky-wasmtime-run] mode=component elapsed_us={} live_allocations={}",
                        resp.elapsed_us, resp.live_allocations
                    );
                }
                ExitCode::SUCCESS
            }
            Err(err) => {
                eprintln!("tky-wasmtime-run error: {err}");
                ExitCode::from(1)
            }
        },
        Mode::Plugin => match eval_check_plugin(&cli.wasm_path, &cli.input_json, cli.fuel_limit) {
            Ok(resp) => {
                println!("{}", resp.diagnostics_json);
                if cli.print_stats {
                    eprintln!(
                        "[tky-wasmtime-run] mode=plugin cache_hit={} elapsed_us={} live_allocations={} sha256={}",
                        resp.cache_hit, resp.elapsed_us, resp.live_allocations, resp.module_sha256
                    );
                }
                ExitCode::SUCCESS
            }
            Err(err) => {
                eprintln!("tky-wasmtime-run error: {err}");
                ExitCode::from(1)
            }
        },
    }
}
