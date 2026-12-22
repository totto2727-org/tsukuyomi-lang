use std::env;
use std::fs;
use std::path::Path;
use std::process;
use std::thread;
use target_lexicon::Triple;
use tky_cranelift_bridge::{
    build_host_isa, build_isa_for_triple, emit_object_from_json, emit_object_from_json_for_triple,
    emit_object_from_json_with_isa,
};

fn print_usage() {
    eprintln!("Usage: tky-cranelift-emit [--triple <triple>] <mir.json> <out.o>");
    eprintln!(
        "       tky-cranelift-emit [--triple <triple>] --multi [--jobs N] <mir1.json> <out1.o> [...]"
    );
}

fn emit_one_file(
    json_path: &Path,
    obj_path: &Path,
    triple: Option<&Triple>,
) -> Result<usize, String> {
    let mir_json = fs::read_to_string(json_path)
        .map_err(|e| format!("error reading {}: {}", json_path.display(), e))?;
    match triple {
        Some(t) => emit_object_from_json_for_triple(&mir_json, t, obj_path),
        None => emit_object_from_json(&mir_json, obj_path),
    }
}

struct Options {
    multi: bool,
    triple: Option<Triple>,
    jobs: usize,
    positionals: Vec<String>,
}

fn parse_flags(args: &[String]) -> Result<Options, String> {
    let mut jobs = 0;
    let mut multi = false;
    let mut triple: Option<Triple> = None;
    let mut positionals = Vec::new();
    let mut i = 0usize;
    while i < args.len() {
        let arg = args[i].as_str();
        if arg == "--" {
            positionals.extend_from_slice(&args[i + 1..]);
            break;
        } else if arg == "--multi" {
            multi = true;
            i += 1;
        } else if arg == "--jobs" || arg == "-j" {
            jobs = args
                .get(i + 1)
                .ok_or("missing job count")?
                .parse::<usize>()
                .map_err(|_| "invalid job count")?;
            i += 2;
        } else if arg == "--triple" {
            let val = args
                .get(i + 1)
                .ok_or_else(|| "missing value after --triple".to_string())?;
            let parsed: Triple = val
                .parse()
                .map_err(|e| format!("invalid target triple '{}': {}", val, e))?;
            triple = Some(parsed);
            i += 2;
        } else if let Some(val) = arg.strip_prefix("--triple=") {
            let parsed: Triple = val
                .parse()
                .map_err(|e| format!("invalid target triple '{}': {}", val, e))?;
            triple = Some(parsed);
            i += 1;
        } else {
            positionals.push(args[i].clone());
            i += 1;
        }
    }
    Ok(Options {
        multi,
        triple,
        positionals,
        jobs,
    })
}

fn main() {
    let raw_args: Vec<String> = env::args().skip(1).collect();
    let Options {
        multi,
        triple: triple_opt,
        positionals,
        jobs,
    } = match parse_flags(&raw_args) {
        Ok(parsed) => parsed,
        Err(e) => {
            eprintln!("tky-cranelift-emit error: {}", e);
            print_usage();
            process::exit(1);
        }
    };

    if multi {
        if positionals.is_empty() || !positionals.len().is_multiple_of(2) {
            print_usage();
            process::exit(1);
        }
        let isa_result = match &triple_opt {
            Some(t) => build_isa_for_triple(t),
            None => build_host_isa(),
        };
        let (isa, triple) = match isa_result {
            Ok(pair) => pair,
            Err(e) => {
                eprintln!("tky-cranelift-emit error: {}", e);
                process::exit(1);
            }
        };
        if positionals.len() == 2 {
            let json_path = Path::new(&positionals[0]);
            let obj_path = Path::new(&positionals[1]);
            let mir_json = match fs::read_to_string(json_path) {
                Ok(s) => s,
                Err(e) => {
                    eprintln!("error reading {}: {}", json_path.display(), e);
                    process::exit(1);
                }
            };
            if let Err(e) = emit_object_from_json_with_isa(&isa, &triple, &mir_json, obj_path) {
                eprintln!("tky-cranelift-emit error: {}", e);
                process::exit(1);
            }
            return;
        }
        let tasks: Vec<(&Path, &Path)> = positionals
            .as_chunks::<2>()
            .0
            .iter()
            .map(|c| (Path::new(&c[0]), Path::new(&c[1])))
            .collect();
        let limit = if jobs == 0 {
            thread::available_parallelism().map_or(1, usize::from)
        } else {
            jobs
        }
        .min(tasks.len());
        let compile = |&(jp, op): &(&Path, &Path)| -> Result<(), String> {
            let mir_json = fs::read_to_string(jp)
                .map_err(|e| format!("error reading {}: {}", jp.display(), e))?;
            emit_object_from_json_with_isa(&isa, &triple, &mir_json, op)?;
            Ok(())
        };
        let errors: Vec<String> = if limit == 1 {
            tasks
                .iter()
                .filter_map(|task| compile(task).err())
                .collect()
        } else {
            thread::scope(|s| {
                // Keep diagnostics in input order even if a later chunk finishes first.
                let handles: Vec<_> = tasks
                    .chunks(tasks.len().div_ceil(limit))
                    .map(|chunk| {
                        s.spawn(|| {
                            chunk
                                .iter()
                                .filter_map(|task| compile(task).err())
                                .collect::<Vec<_>>()
                        })
                    })
                    .collect();
                handles
                    .into_iter()
                    .flat_map(|h| {
                        h.join()
                            .unwrap_or_else(|_| vec!["worker thread panicked".to_owned()])
                    })
                    .collect()
            })
        };
        if !errors.is_empty() {
            for e in errors {
                eprintln!("tky-cranelift-emit error: {}", e);
            }
            process::exit(1);
        }
        return;
    }

    if positionals.len() != 2 {
        print_usage();
        process::exit(1);
    }
    let json_path = Path::new(&positionals[0]);
    let obj_path = Path::new(&positionals[1]);
    match emit_one_file(json_path, obj_path, triple_opt.as_ref()) {
        Ok(bytes) => {
            println!("Emitted {} ({} bytes)", obj_path.display(), bytes);
        }
        Err(e) => {
            eprintln!("tky-cranelift-emit error: {}", e);
            process::exit(1);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::parse_flags;

    #[test]
    fn multi_accepts_auto_and_explicit_limits() {
        for (flag, value, expected) in [("-j", "0", 0), ("--jobs", "3", 3)] {
            let args = ["--multi", flag, value, "--", "-j", "out.o"].map(String::from);
            let opts = parse_flags(&args).expect("valid job limit");
            assert!(opts.multi);
            assert_eq!(opts.jobs, expected);
            assert_eq!(opts.positionals, ["-j", "out.o"]);
        }
    }

    #[test]
    fn missing_or_invalid_job_counts_are_errors() {
        assert!(parse_flags(&["--jobs".into()]).is_err());
        for value in ["-1", "1.5", "many"] {
            assert!(parse_flags(&["-j".into(), value.into()]).is_err());
        }
    }
}
