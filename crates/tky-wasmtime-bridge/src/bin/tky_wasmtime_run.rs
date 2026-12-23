use std::process::ExitCode;

use tky_wasmtime_bridge::core_runner::{
    MAX_CORE_MEMORY_MIB, TRUSTED_CLI_MAX_MEMORY_BYTES, parse_env_max_memory_bytes,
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
        "Usage:\n  tky-wasmtime-run [--entry <fn>] [--fuel-yield <n>] [--max-memory-mib <1..={MAX_CORE_MEMORY_MIB}>] [--print-stats] <file.wasm> [-- args...]\n  tky-wasmtime-run --component <file.wasm> [--invoke <expr>] [--print-stats] [-- args...]\n  tky-wasmtime-run --eval-plugin <file.wasm> --input <json> [--fuel-limit <n>] [--print-stats]\nTrusted core runs default to {MAX_CORE_MEMORY_MIB} MiB. --max-memory-mib overrides TKY_WASMTIME_MAX_MEMORY_MIB.\n  Invalid or zero environment values use the default, larger values are capped. Plugin limits are independent."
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

fn core_memory_limit(max_memory_mib: Option<usize>, env: Option<&str>) -> usize {
    max_memory_mib.map_or_else(
        || parse_env_max_memory_bytes(env, TRUSTED_CLI_MAX_MEMORY_BYTES),
        |mib| mib * 1024 * 1024,
    )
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
            let env = std::env::var("TKY_WASMTIME_MAX_MEMORY_MIB").ok();
            let max_memory_bytes = core_memory_limit(cli.max_memory_mib, env.as_deref());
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
                            "[tky-wasmtime-run] mode=core exit_code={} elapsed_us={} live_allocations={} fuel_consumed={} peak_memory_bytes={} peak_memory_mib={:.4}",
                            resp.exit_code,
                            resp.elapsed_us,
                            resp.live_allocations,
                            resp.fuel_consumed,
                            resp.peak_memory_bytes,
                            resp.peak_memory_bytes as f64 / 1_048_576.0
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

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_pointer_width = "64")]
    #[test]
    fn trusted_core_default_allows_all_wasm32_pages() -> Result<(), Box<dyn std::error::Error>> {
        use tky_wasmtime_bridge::{core_runner, engine};

        let engine = engine::build_engine()?;
        let runtime = engine::build_tokio_runtime()?;
        let module = wasmtime::Module::new(
            &engine,
            r#"
            (module
              (memory (export "memory") 1)
              (func (export "tky_live_allocations") (result i64) (i64.const 0))
              (func (export "tky_main") (result i32)
                (memory.grow (i32.const 65535))))
        "#,
        )?;
        for (flag, env, expected_pages) in [
            (None, None, 65536),
            (None, Some("1024"), 1),
            (Some(4096), Some("1024"), 65536),
            (Some(128), Some("4096"), 1),
        ] {
            let response =
                runtime.block_on(core_runner::run_core_module_async_with_memory_limit(
                    &engine,
                    &module,
                    "tky_main",
                    Vec::new(),
                    10_000,
                    true,
                    core_memory_limit(flag, env),
                ))?;
            assert_eq!(response.peak_memory_bytes, expected_pages * 65536);
            assert_eq!(
                response.result_json,
                if expected_pages == 1 { "-1" } else { "1" }
            );
        }
        Ok(())
    }

    #[test]
    fn core_memory_flag_accepts_only_representable_wasm32_limits() {
        assert!(parse_max_memory_mib("0").is_err());
        assert_eq!(parse_max_memory_mib("1"), Ok(1));
        assert_eq!(
            parse_max_memory_mib(&MAX_CORE_MEMORY_MIB.to_string()),
            Ok(MAX_CORE_MEMORY_MIB)
        );
        assert!(parse_max_memory_mib(&(MAX_CORE_MEMORY_MIB + 1).to_string()).is_err());
        assert_eq!(
            MAX_CORE_MEMORY_MIB.checked_mul(1024 * 1024),
            Some(TRUSTED_CLI_MAX_MEMORY_BYTES)
        );
    }
}
