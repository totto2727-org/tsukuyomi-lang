use std::env;
use std::fs;
use std::path::Path;
use std::process;
use tky_cranelift_bridge::emit_object_from_json;

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() != 2 {
        eprintln!("Usage: tky-cranelift-emit <mir.json> <out.o>");
        process::exit(1);
    }
    let json_path = Path::new(&args[0]);
    let obj_path = Path::new(&args[1]);
    let mir_json = match fs::read_to_string(json_path) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("error reading {}: {}", json_path.display(), e);
            process::exit(1);
        }
    };
    match emit_object_from_json(&mir_json, obj_path) {
        Ok(bytes) => {
            println!("Emitted {} ({} bytes)", obj_path.display(), bytes);
        }
        Err(e) => {
            eprintln!("tky-cranelift-emit error: {}", e);
            process::exit(1);
        }
    }
}
