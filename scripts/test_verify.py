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
        self.assertEqual(self.targets("affected", "compiler/types/a.tky"), ["ci-tky"])
        self.assertEqual(self.targets("integration", "docs/a.md"), ["ci"])
        self.assertEqual(self.targets("affected", "docs/COMPATIBILITY.md", "docs/a.md"),
                         ["check-compat check-js"])

    def test_native(self):
        for path in ("compiler/cli_driver/link.tky", "std/os/os.tky", "cmd/tky/main.tky"):
            self.assertEqual(self.targets("integration", path), ["ci", "ci-tky"])
        for path in ("bridges/go/main.go", "crates/tky-runtime/src/lib.rs", "nix/tasks.nix",
                     "flake.lock", "package.nix", "unknown"):
            self.assertEqual(self.targets("affected", path), ["ci", "ci"])

    def test_union(self):
        self.assertEqual(self.targets("affected", "compiler/types/a.tky", "editors/vscode/a.mjs",
                                      "docs/COMPATIBILITY.md"), ["ci-tky", "check-js test-tky"])

    def test_unknown_inputs_in_known_directories(self):
        for path in ("std/x/new.bin", "examples/demo/default.nix", "cmd/tky/preview.c",
                     "examples/advanced_demo/rust_helper/src/lib.rs"):
            self.assertEqual(self.targets("affected", path), ["ci", "ci"])

    def test_git_deletion_and_move(self):
        old = Path.cwd()
        with tempfile.TemporaryDirectory() as directory:
            try:
                os.chdir(directory)
                subprocess.run(["git", "init", "-q"], check=True)
                Path("bridges").mkdir()
                Path("bridges/native.c").write_text("native")
                Path("docs").mkdir()
                Path("docs/COMPATIBILITY.md").write_text("generated")
                subprocess.run(["git", "add", "."], check=True)
                # A tree object suffices to test git diff without author configuration.
                base = subprocess.check_output(["git", "write-tree"], text=True).strip()
                Path("bridges/native.c").rename("docs/new.md")
                Path("docs/COMPATIBILITY.md").unlink()
                subprocess.run(["git", "add", "-A"], check=True)
                paths = changed(base)
                self.assertCountEqual(paths, ["bridges/native.c", "docs/new.md", "docs/COMPATIBILITY.md"])
                self.assertEqual(self.targets("affected", *paths), ["ci", "ci"])
            finally:
                os.chdir(old)

    def test_full(self):
        self.assertEqual(self.targets("release", "docs/a.md"), ["ci", "ci"])
        self.assertEqual(self.targets("affected"), ["ci", "ci"])


if __name__ == "__main__":
    unittest.main()
