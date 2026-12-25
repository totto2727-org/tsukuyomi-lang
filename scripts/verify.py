"""Select workspace gates for a Git snapshot, without running builds."""
import argparse
import json
import subprocess
import sys


def changed(base):
    if not base:
        return []
    try:
        # Include deleted paths and both sides of a move, even across domains.
        data = subprocess.check_output([
            "git", "diff", "--no-renames", "--no-ext-diff", "--name-only",
            "-z", "--end-of-options", base, "--",
        ])
        return data.decode().split("\0")[:-1]
    except (subprocess.CalledProcessError, UnicodeDecodeError):
        return []


def impact(path):
    # A directory alone does not establish the dependency set for a new input.
    if path.endswith(".nix") or path.startswith("examples/advanced_demo/rust_helper/"):
        return {"ci"}, True
    # Site sources and the generator used to be outside the documentation
    # shortcuts. Keep their wider checks, including for moves and deletions.
    if path.startswith("docs/site/") and path.endswith((".mjs", ".css")):
        return {"check-js", "test-compat"}, False
    if path.startswith(("docs/site/", "toolchain/cmd/docs_site/")) or path == (
        "docs/compatibility/gen_compatibility_docs.tkyx"
    ):
        return {"ci"}, True
    if path == "docs/COMPATIBILITY.md" or path.startswith("docs/compatibility/"):
        return {"check-js", "test-compat"}, False
    if path.startswith(".ael/"):
        return {"check-ael", "check-js"}, False
    if path in ("README.md", "AGENTS.md", "THREAT-MODEL.md") or (
        path.startswith("docs/") and path.endswith(".md")
    ):
        return {"check-js"}, False
    if path.startswith("projects/vscode/"):
        return {"check-js", "test-tky"}, True
    # Compiler and library changes can affect every downstream package.
    if path.startswith((
        "toolchain/compiler/", "toolchain/std/", "toolchain/cmd/", "toolchain/tests/",
        "examples/", "projects/cli/",
    )) and path.endswith((".tky", ".tkyx", ".fsl", ".pkg", ".mod")):
        portable = path.startswith((
            "toolchain/compiler/syntax/", "toolchain/compiler/types/", "toolchain/compiler/diag/",
            "toolchain/compiler/fmt/", "toolchain/compiler/explain/", "toolchain/compiler/check_lint/",
        )) and path.endswith((".tky", ".fsl"))
        return {"ci-tky"}, not portable
    # Includes Rust, bridge inputs, Nix, CI configuration and unknown paths.
    return {"ci"}, True


def plan(mode, paths):
    mac, linux = set(), set()
    if mode == "release" or not paths:
        mac.add("ci")
        linux.add("ci")
    else:
        for path in paths:
            gates, native = impact(path)
            mac.update(gates)
            if native:
                linux.update(gates)
        if mode == "integration":
            mac.add("ci")

    jobs = []
    for os, gates in (("macos-latest", mac), ("ubuntu-latest", linux)):
        if gates:
            for aggregate in ("ci", "ci-tky"):
                if aggregate in gates:
                    gates = {aggregate}
                    break
            jobs.append({"os": os, "targets": "ci test-e2e" if mode == "release" else " ".join(sorted(gates))})
    return {"include": jobs}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("affected", "integration", "release"), default="affected")
    parser.add_argument("--base", help="Git commit to compare with the current tracked tree")
    parser.add_argument("--matrix", action="store_true", help="Print compact JSON for GitHub Actions")
    args = parser.parse_args()
    paths = [] if args.mode == "release" else changed(args.base)
    if not paths and args.mode != "release":
        print("Missing or empty diff, running both full suites", file=sys.stderr)
    print(json.dumps(plan(args.mode, paths), indent=None if args.matrix else 2))
