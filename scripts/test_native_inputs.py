"""Compare the indexed Nix inputs on Darwin and Linux without building them."""
import json
from pathlib import Path
import subprocess
import tempfile


def evaluate(root, system):
    expression = """p: {
      native = p.tsukuyomi.nativeTools.drvPath;
      source = p.tsukuyomi.nativeTools.src.outPath;
      package = p.tsukuyomi.drvPath;
      distribution = p.tsukuyomi.src.outPath;
    }"""
    return json.loads(subprocess.check_output([
        "nix", "eval", "--offline", "--no-update-lock-file", "--json",
        f"path:{root}#packages.{system}", "--apply", expression,
    ]))


def check(root, system):
    tests = [
        "std/sql_sqlite/sql_sqlite_wbtest.tky", "std/sql_sqlite/sql_sqlite_test.tky",
        "compiler/codegen_wasm/js_wrapper_entry_wbtest.tky",
    ]
    implementation = "std/sql_sqlite/sqlite_native.tky"
    fixture = "examples/wasm_cm_demo/core_sync_app/main.tky"
    toolchain = root / "toolchain"
    baseline = evaluate(root, system)
    print(system, "baseline", json.dumps(baseline), flush=True)
    native = Path(baseline["source"])
    for path in tests:
        if (native / path).exists():
            raise RuntimeError(f"Test included in native bootstrap: {path}")
    for path in [
        implementation, "cmd/tky/main.tky", "cmd/fsl_testgen_target_tky/main.tky",
        "compiler/pkg/pkg.tky", "compiler/codegen_wasm/web_bridge.tky",
    ]:
        if (native / path).read_bytes() != (toolchain / path).read_bytes():
            raise RuntimeError(f"Missing bootstrap input: {path}")

    for path in tests + [implementation, fixture]:
        # The Wasm verification fixture is a package input outside cleanRoot.
        file = (root if path == fixture else toolchain) / path
        original = file.read_bytes()
        try:
            file.write_bytes(original + b"\n-- Input regression probe\n")
            result = evaluate(root, system)
            changed = {key for key in result if baseline[key] != result[key]}
            expected = {"package"}
            if path != fixture:
                expected.add("distribution")
            if path == implementation:
                expected.update(["native", "source"])
            if changed != expected:
                raise RuntimeError(f"{system} {path}: changed {changed}, expected {expected}")
            if path != fixture and (Path(result["distribution"]) / path).read_bytes() != file.read_bytes():
                raise RuntimeError(f"Distribution did not retain {path}")
            print(system, path, json.dumps(result), flush=True)
        finally:
            file.write_bytes(original)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory).resolve()
        subprocess.run(["git", "checkout-index", "--all", f"--prefix={root}/"], check=True)
        for system in ["aarch64-darwin", "x86_64-linux"]:
            check(root, system)
