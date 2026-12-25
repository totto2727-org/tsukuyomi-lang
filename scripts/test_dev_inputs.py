"""Check cold Nix derivation closures for both hosts without building anything."""
import json
from pathlib import Path
import subprocess


EXPRESSION = """let f = builtins.getFlake ("git+file://" + toString ./.);
in builtins.map (system: let
  p=f.packages.${system};
  s=f.devShells.${system};
  a=f.apps.${system};
in {
  inherit system;
  shells=builtins.mapAttrs (_: value: value.drvPath) s;
  apps=builtins.mapAttrs (_: app: builtins.attrNames (builtins.getContext app.program)) a;
  native=p.tsukuyomi.nativeTools.drvPath;
  package=p.tsukuyomi.drvPath;
  default=p.default.drvPath;
  seed=p.seed.drvPath;
  bridges=p.bridges.drvPath;
  hooks=builtins.mapAttrs (_: shell: shell.shellHook) s;
  openssl=builtins.mapAttrs (_: shell: shell.TKY_OPENSSL or "") s;
  opensslInputs=builtins.mapAttrs (_: shell: builtins.attrNames (builtins.getContext (shell.TKY_OPENSSL or ""))) s;
  cliInputs=builtins.mapAttrs (_: shell: (map (x: x.outPath) shell.nativeBuildInputs)) s;
}) ["aarch64-darwin" "x86_64-linux" "aarch64-linux"]"""


def closure(paths):
    return set(subprocess.check_output(
        ["nix-store", "--query", "--requisites", *paths], text=True
    ).splitlines())


def check(row):
    print(row["system"], flush=True)
    release = {row["native"], row["package"]}
    if not release | {row["seed"]} <= closure([row["default"]]):
        raise AssertionError("Distribution must still bootstrap and verify the compiler")
    if not all(flag in Path(row["native"]).read_text() for flag in [
        "stageB/tky", "stageC/tky", "--release", "cmp ",
    ]):
        raise AssertionError("Missing release fixed-point comparison")

    apps = row["apps"]
    for key in ("default", "tky", "tkyx"):
        if apps[key] != [row["package"]]:
            raise AssertionError(f"Unexpected distribution app: {key}")
    workspace = {k: v for k, v in apps.items() if k not in ("default", "tky", "tkyx")}
    if not {"dev", "verify", "ci", "check-tky", "test-tky", "check", "test"} <= workspace.keys():
        raise AssertionError("Missing workspace task")
    groups = {**row["shells"], "launchers": [drv for v in workspace.values() for drv in v]}
    for name, paths in groups.items():
        deps = closure(paths if isinstance(paths, list) else [paths])
        unexpected = deps & (release | {row["default"], row["seed"]})
        if unexpected:
            raise AssertionError(f"{name} builds the distribution: {unexpected}")
        if name in ("default", "ci"):
            has_swift = any("-swift-" in Path(p).name for p in row["cliInputs"][name])
            if has_swift != (name == "ci"):
                raise AssertionError(f"{name} has incorrect Swift compiler inputs")
            if row["bridges"] not in deps:
                raise AssertionError(f"{name} lost the native bridges")
            openssl = row["openssl"][name]
            inputs = set(row["opensslInputs"][name])
            if not openssl.endswith("/bin/openssl") or not inputs or not inputs <= deps:
                raise AssertionError(f"{name} lost the OpenSSL executable for keygen")
            if not any("-zstd-" in p and p.endswith("-bin") for p in row["cliInputs"][name]):
                raise AssertionError(f"{name} lost zstd")
            if not any("-gzip-" in p for p in row["cliInputs"][name]):
                raise AssertionError(f"{name} lost gzip")
            if not any(f'export CC="{p}/bin/clang"' in row["hooks"][name]
                       for p in row["cliInputs"][name] if "-clang-wrapper-" in p):
                raise AssertionError(f"{name} must select its Clang after stdenv setup")
        print(name, len(deps), "dependencies, no release or seed", flush=True)


if __name__ == "__main__":
    rows = json.loads(subprocess.check_output([
        "nix", "eval", "--offline", "--no-update-lock-file", "--impure", "--json",
        "--expr", EXPRESSION,
    ]))
    for result in rows:
        check(result)
