use std::env;
use std::fs;
use std::path::Path;
use std::process;
use std::thread;
use tky_cranelift_bridge::{build_host_isa, emit_object_from_json, emit_object_from_json_with_isa};

fn emit_one_file(json_path: &Path, obj_path: &Path) -> Result<usize, String> {
    let mir_json = fs::read_to_string(json_path)
        .map_err(|e| format!("error reading {}: {}", json_path.display(), e))?;
    emit_object_from_json(&mir_json, obj_path)
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.first().map(String::as_str) == Some("--multi") {
        let pairs = &args[1..];
        if pairs.is_empty() || !pairs.len().is_multiple_of(2) {
            eprintln!("Usage: tky-cranelift-emit --multi <mir1.json> <out1.o> [...]");
            process::exit(1);
        }
        let (isa, triple) = match build_host_isa() {
            Ok(pair) => pair,
            Err(e) => {
                eprintln!("tky-cranelift-emit error: {}", e);
                process::exit(1);
            }
        };
        if pairs.len() == 2 {
            let json_path = Path::new(&pairs[0]);
            let obj_path = Path::new(&pairs[1]);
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
        let tasks: Vec<(&Path, &Path)> = pairs
            .chunks_exact(2)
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

    if args.len() != 2 {
        eprintln!("Usage: tky-cranelift-emit <mir.json> <out.o>");
        eprintln!("       tky-cranelift-emit --multi <mir1.json> <out1.o> [...]");
        process::exit(1);
    }
    let json_path = Path::new(&args[0]);
    let obj_path = Path::new(&args[1]);
    match emit_one_file(json_path, obj_path) {
        Ok(bytes) => {
            println!("Emitted {} ({} bytes)", obj_path.display(), bytes);
        }
        Err(e) => {
            eprintln!("tky-cranelift-emit error: {}", e);
            process::exit(1);
        }
    }
}
