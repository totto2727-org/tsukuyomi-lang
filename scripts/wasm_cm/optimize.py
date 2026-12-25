"""Optimize only the program Core in a statistics-enabled compiler Command."""
import argparse
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory


def uleb(value):
    if value < 128:
        return bytes([value])
    return bytes([128 | (value & 127)]) + uleb(value >> 7)


def program_range(data):
    if data[:8] != b"\0asm\x0d\0\x01\0":
        raise ValueError("expected a Component")
    modules = []
    pos = 8
    while pos < len(data):
        section = data[pos]
        pos += 1
        start = pos
        size = 0
        for shift in range(0, 35, 7):
            byte = data[pos]
            pos += 1
            size |= (byte & 127) << shift
            if byte < 128:
                break
        else:
            raise ValueError("invalid section size")
        if pos + size > len(data):
            raise ValueError("truncated section")
        if section == 1:
            modules.append((start, pos, pos + size))
        pos += size
    if len(modules) != 3:
        raise ValueError("expected the prelude, adapter and program modules")
    return modules[2]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("optimizer", nargs="?", default="wasm-opt")
    args = parser.parse_args()
    data = args.source.read_bytes()
    start, body, end = program_range(data)
    flags = ["--enable-simd", "--enable-multivalue", "--enable-tail-call", "--enable-bulk-memory",
             "--enable-sign-ext", "--enable-mutable-globals"]
    with TemporaryDirectory() as directory:
        raw = Path(directory) / "program.wasm"
        opt = Path(directory) / "optimized.wasm"
        raw.write_bytes(data[body:end])
        subprocess.run([args.optimizer, "-Oz", "--always-inline-max-function-size=0",
                        "--flexible-inline-max-function-size=0",
                        "--one-caller-inline-max-function-size=0",
                        *flags, raw, "-o", opt], check=True)
        subprocess.run([args.optimizer, *flags, "--reorder-functions-by-name",
                        opt, "-o", opt], check=True)
        program = opt.read_bytes()
        result = data[:start] + uleb(len(program)) + program + data[end:]
        if len(result) >= 25 * 1024 * 1024:
            raise ValueError("compiler Command reaches the 25 MiB limit")
        candidate = Path(directory) / "command.wasm"
        candidate.write_bytes(result)
        subprocess.run(["wasm-tools", "validate", candidate], check=True)
        args.output.write_bytes(result)


if __name__ == "__main__":
    main()
