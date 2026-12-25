import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from verify import changed, plan


class Verification(unittest.TestCase):
    def targets(self, mode, *paths):
        jobs = plan(mode, paths)["include"]
        self.assertEqual([j["os"] for j in jobs], ["macos-latest", "ubuntu-latest"][:len(jobs)])
        return [j["targets"] for j in jobs]

    def test_portable(self):
        self.assertEqual(self.targets("affected", "toolchain/compiler/types/a.tky"), ["ci-tky"])
        self.assertEqual(self.targets("integration", "docs/a.md"), ["ci"])
        self.assertEqual(self.targets("affected", "docs/COMPATIBILITY.md", "docs/a.md"),
                         ["check-js test-compat"])

    def test_native(self):
        for path in ("toolchain/compiler/cli_driver/link.tky", "toolchain/std/os/os.tky", "toolchain/cmd/tky/main.tky"):
            self.assertEqual(self.targets("integration", path), ["ci", "ci-tky"])
        for path in ("toolchain/bridges/go/main.go", "toolchain/crates/tky-runtime/src/lib.rs", "nix/tasks.nix",
                     "flake.lock", "toolchain/package.nix", "unknown"):
            self.assertEqual(self.targets("affected", path), ["ci", "ci"])

    def test_union(self):
        self.assertEqual(self.targets("affected", "toolchain/compiler/types/a.tky", "projects/vscode/a.mjs",
                                      "docs/COMPATIBILITY.md"), ["ci-tky", "check-js test-tky"])

    def test_unknown_inputs_in_known_directories(self):
        for path in ("toolchain/std/x/new.bin", "examples/demo/default.nix", "toolchain/cmd/tky/preview.c",
                     "examples/advanced_demo/rust_helper/src/lib.rs"):
            self.assertEqual(self.targets("affected", path), ["ci", "ci"])

    def test_git_deletion_and_move(self):
        old = Path.cwd()
        with tempfile.TemporaryDirectory() as directory:
            try:
                os.chdir(directory)
                subprocess.run(["git", "init", "-q"], check=True)
                Path("toolchain/bridges").mkdir(parents=True)
                Path("toolchain/bridges/native.c").write_text("native")
                Path("docs").mkdir()
                Path("docs/COMPATIBILITY.md").write_text("generated")
                subprocess.run(["git", "add", "."], check=True)
                # A tree object suffices to test git diff without author configuration.
                base = subprocess.check_output(["git", "write-tree"], text=True).strip()
                Path("toolchain/bridges/native.c").rename("docs/new.md")
                Path("docs/COMPATIBILITY.md").unlink()
                subprocess.run(["git", "add", "-A"], check=True)
                paths = changed(base)
                self.assertCountEqual(paths, ["toolchain/bridges/native.c", "docs/new.md", "docs/COMPATIBILITY.md"])
                self.assertEqual(self.targets("affected", *paths), ["ci", "ci"])
            finally:
                os.chdir(old)

    def test_layout_boundaries(self):
        for path in ("projects/cli/tjq/main.tky", "toolchain/tests/foreign_go_demo/tky.pkg",
                     "toolchain/cmd/fsl_testgen_target_tky/main.tky",
                     "examples/wasm_cm_demo/async_jspi_app/main.tky",
                     "toolchain/compiler/codegen_wasm/web_bridge.tky"):
            self.assertEqual(self.targets("affected", path), ["ci-tky", "ci-tky"])
        for path in ("docs/site/verify_docs_site.mjs", "docs/site/site.css"):
            self.assertEqual(self.targets("affected", path), ["check-js test-compat"])
        for path in ("docs/site/content/index.md", "docs/site/search/tky.mod",
                     "docs/compatibility/gen_compatibility_docs.tkyx", "toolchain/cmd/docs_site/main.tky",
                     "toolchain/scripts/wasm_cm/optimize.py", "examples/wasm_cm_demo/verify_workerd.mjs",
                     "examples/wasm_jspi_demo/verify_types.mts", "toolchain/std/new.bin"):
            self.assertEqual(self.targets("affected", path), ["ci", "ci"])
        self.assertEqual(self.targets("affected", "projects/vscode/core.tky"),
                         ["check-js test-tky", "check-js test-tky"])
        self.assertEqual(self.targets("affected", "toolchain/compiler/types/old.tky",
                                     "toolchain/compiler/codegen_wasm/new.tky"),
                         ["ci-tky", "ci-tky"])

    def test_full(self):
        self.assertEqual(self.targets("release", "docs/a.md"), ["ci test-e2e", "ci test-e2e"])
        self.assertEqual(self.targets("affected"), ["ci", "ci"])


if __name__ == "__main__":
    unittest.main()
