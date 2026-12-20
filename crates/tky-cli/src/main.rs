use std::env;
use std::process;
use tky_cli::{cmd_build, cmd_check, cmd_run, cmd_test, resolve_dir};

fn print_usage() {
    eprintln!("Tsukuyomi (tky) Stage 0 Compiler & Runtime");
    eprintln!("Usage:");
    eprintln!("  tky check [dir]");
    eprintln!("  tky build [dir]");
    eprintln!("  tky run [dir] [-- args...]");
    eprintln!("  tky test [dir]");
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
        "build" => {
            let dir = resolve_dir(rest.first().map(|s| s.as_str()));
            cmd_build(&dir).map(|out| {
                println!("Built: {}", out.binary_path.display());
                0
            })
        }
        "run" => {
            let mut dir_arg: Option<&str> = None;
            let mut prog_args: Vec<String> = Vec::new();
            let mut i = 0;
            while i < rest.len() {
                if rest[i] == "--" {
                    prog_args.extend_from_slice(&rest[i + 1..]);
                    break;
                } else if dir_arg.is_none() {
                    dir_arg = Some(rest[i].as_str());
                } else {
                    prog_args.push(rest[i].clone());
                }
                i += 1;
            }
            let dir = resolve_dir(dir_arg);
            cmd_run(&dir, &prog_args)
        }
        "test" => {
            let dir = resolve_dir(rest.first().map(|s| s.as_str()));
            cmd_test(&dir)
        }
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
