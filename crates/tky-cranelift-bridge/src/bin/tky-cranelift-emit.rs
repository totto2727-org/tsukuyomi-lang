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
    eprintln!("       tky-cranelift-emit [--triple <triple>] --multi <mir1.json> <out1.o> [...]");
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

fn parse_flags(args: &[String]) -> Result<(bool, Option<Triple>, Vec<String>), String> {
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
    Ok((multi, triple, positionals))
}

fn main() {
    let raw_args: Vec<String> = env::args().skip(1).collect();
    let (multi, triple_opt, positionals) = match parse_flags(&raw_args) {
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
        let errors: Vec<String> = thread::scope(|s| {
            let handles: Vec<_> = tasks
                .into_iter()
                .map(|(jp, op)| {
                    let isa_ref = &isa;
                    let triple_ref = &triple;
                    s.spawn(move || -> Result<(), String> {
                        let mir_json = fs::read_to_string(jp)
                            .map_err(|e| format!("error reading {}: {}", jp.display(), e))?;
                        emit_object_from_json_with_isa(isa_ref, triple_ref, &mir_json, op)?;
                        Ok(())
                    })
                })
                .collect();
            handles
                .into_iter()
                .filter_map(|h| match h.join() {
                    Ok(Ok(())) => None,
                    Ok(Err(e)) => Some(e),
                    Err(_) => Some("worker thread panicked".to_string()),
                })
                .collect()
        });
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
