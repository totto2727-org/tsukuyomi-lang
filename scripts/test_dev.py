"""Exercise workspace dispatch with short-lived compiler and Nix fixtures."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
COMPILER = """#!/usr/bin/env bash
set -eu
[[ $PWD == "$TKY_REPO_ROOT" && $TKY_STD_DIR == "$PWD/std" ]]
[[ $TKY_NATIVE_LIB_DIR == "${PWD%/*}/lib" ]]
[[ $TKY_RT_INCLUDE_DIR == "${PWD%/*}/include" && $TKY_RT_LIB_PATH == "${PWD%/*}/runtime" ]]
echo "compiler $* cache=$TKY_CACHE_DIR" >> "$LOG"
if [[ $1 == check || $1 == test ]]; then
  [[ $0 == "$PWD/_build/bin/tky" && -f ${!#}/tky.pkg ]]
  [[ $1 != "${FAIL_AT:-}" ]] || exit 42
  exit 0
fi
[[ $6 == "$PWD/_build/dev/tools/"* ]]
[[ $1 == build && $2 == --backend && $3 == c && $5 == -o ]]
[[ $4 != "${FAIL_AT:-}" ]] || exit 42
cp "$0" "$6"
chmod +x "$6"
"""


class Development(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="workspace dev ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        for subdir in ("scripts", "nix", "tools", "toolchain/_build/bin"):
            (self.root / subdir).mkdir(parents=True)
        for script in ("dev.sh", "dev-cli.sh"):
            shutil.copy(ROOT / "scripts" / script, self.root / "scripts")
        for name in ("toolchain/tky.mod", "flake.nix"):
            (self.root / name).touch()
        self.log = self.root / "commands"
        self.executable("tools/initial", COMPILER)
        self.executable("tools/nix", """#!/usr/bin/env bash
echo "nix $*" >> "$LOG"
[[ $* == "build --no-link --no-update-lock-file --print-out-paths ..#seed" ]] || exit 44
echo /fixture/seed.wasm
""")
        self.executable("nix/bootstrap-command.sh", """#!/usr/bin/env bash
[[ -f tky.mod && -f ../flake.nix && $stage_dir == "$PWD/_build/dev/"* ]] || exit 45
echo "guest $*" >> "$LOG"
cp ../tools/initial "$stage_dir/bin/tky"
""")
        # Expose just the fixture tools and basic shell utilities, even on a
        # machine with a real tky installation or no /bin/bash.
        for name in ("bash", "sh", "cp", "chmod", "mkdir", "mktemp", "mv", "rm"):
            (self.root / "tools" / name).symlink_to(shutil.which(name))
        self.env = {
            "PATH": str(self.root / "tools"), "LOG": str(self.log),
            "TKY_DEV_ENV": "default", "TKY_HOST_TRIPLE": "fixture-host",
            "TKY_NATIVE_LIB_DIR": "lib", "TKY_RT_INCLUDE_DIR": "include",
            "TKY_RT_LIB_PATH": "runtime", "TKY_CACHE_DIR": "independent-cache",
        }

    def executable(self, path, body):
        file = self.root / path
        file.write_text(body)
        file.chmod(0o755)
        return file

    def invoke(self, *args, status=0, cwd=None, script="scripts/dev.sh", **env):
        result = subprocess.run(["bash", script, *args], cwd=cwd or self.root,
                                env={**self.env, **env}, capture_output=True, text=True)
        self.assertEqual(result.returncode, status, result.stderr)
        self.stdout = result.stdout
        return self.log.read_text().splitlines()

    def package(self, name):
        directory = self.root / name
        directory.mkdir(parents=True)
        (directory / "tky.pkg").touch()

    def isolated(self, body, lanes=2):
        import sys
        (self.root / "tools/python3").symlink_to(sys.executable)
        self.executable("tools/initial", COMPILER.replace("${PWD%/*}", "${LOG%/*}").replace(
            '  [[ $1 != "${FAIL_AT:-}" ]] || exit 42', body))
        self.env.update(TKY_PACKAGE_LANES=str(self.root / "lanes"),
                        TKY_BOOTSTRAP_CLI=str(self.root / "tools/initial"))
        for target in ("toolchain/a", "toolchain/b", "toolchain/c"):
            self.package(target)
            for i in range(lanes):
                self.package(f"lanes/{i}/src/{target}")
        for i in range(lanes):
            (self.root / f"lanes/{i}/src/toolchain/tky.mod").touch()

    def test_isolated_packages(self):
        self.isolated('  echo "PASS ${!#}"', lanes=1)
        timing = self.root / "summary.tsv"
        timing.write_text("test-toolchain-c\t1\t1\t10\t0\t10\n")
        plan = self.root / "fixed.tsv"
        plan.write_text("0\ttoolchain/a\n0\ttoolchain/b\n0\ttoolchain/c\n")
        rows = self.invoke("packages", "toolchain/a", "toolchain/b", "toolchain/c", "toolchain/a", TKY_PACKAGE_TIMINGS=str(timing),
                           TKY_PACKAGE_FIXED_PLAN=str(plan))
        report = json.loads((self.root / "lanes/results/timing.json").read_text())
        self.assertEqual(list(report["targets"]), ["toolchain/" + t for t in "cab"])
        self.assertLessEqual(report["estimated_fixed_lane_ns"]["0"], report["wall_ns"])
        self.assertEqual([r.split(" cache=")[0] for r in rows[1:]],
                         [f"compiler {cmd} {t}" for t in "cab"
                          for cmd in ("check --timings", "test --no-sync --timings")])
        self.assertEqual(self.stdout.splitlines()[1:],
                         [line for t in "abc" for line in (f"==> toolchain/{t}", f"PASS {t}", f"PASS {t}")])
        self.assertEqual(len((self.root / "lanes/0/run/summary.tsv").read_text().splitlines()), 6)

    def test_isolated_existing_compiler_and_leak(self):
        self.isolated('  echo "PERCEUS RC LEAK"', lanes=1)
        rows = self.invoke("packages", "toolchain/a", "toolchain/b", status=88,
                           TKY_PACKAGE_COMPILER=str(self.root / "tools/initial"))
        self.assertEqual(len(rows), 1)
        self.assertIn("check --timings a", rows[0])

    def test_isolated_failure_drains_active(self):
        self.isolated("""
  if [[ ${!#} == a ]]; then
    for ((i=0; i<100; i++)); do
      [[ ! -e $LOG.ready ]] || exit 42
      sleep 0.01
    done
    exit 43
  fi
  if [[ $1 == check ]]; then
    > "$LOG.ready"
    sleep 0.2
  fi""")
        (self.root / "tools/sleep").symlink_to(shutil.which("sleep"))
        rows = self.invoke("packages", "toolchain/a", "toolchain/b", "toolchain/c", status=42)
        report = json.loads((self.root / "lanes/results/timing.json").read_text())
        self.assertEqual(report["exit_code"], 42)
        self.assertNotIn("estimated_fixed_lane_ns", report)
        self.assertEqual(len(rows), 4)
        self.assertIn("test --no-sync --timings b", rows[-1])
        self.assertEqual(self.stdout.splitlines()[1:], ["==> toolchain/a", "==> toolchain/b"])

    def test_package_scope(self):
        for name in ("toolchain/compiler/a", "examples/b", "toolchain/compiler/other"):
            self.package(name)
        rows = self.invoke("packages", "toolchain/compiler/a", "toolchain/compiler/a", "examples/b",
                           TKY_BOOTSTRAP_CLI="tools/initial")
        self.assertFalse((self.root / "_build").exists())
        self.assertEqual([p.name for p in (self.root / "toolchain/_build/bin").iterdir()], ["tky"])
        self.assertEqual(len(rows), 5)
        self.assertIn("build --backend c cmd/tky ", rows[0])
        self.assertEqual([row.split(" cache=")[0] for row in rows[1:]], [
            "compiler check compiler/a", "compiler test --timings --no-sync compiler/a",
            "compiler check ../examples/b", "compiler test --timings --no-sync ../examples/b",
        ])

    def test_cli_driver_alone(self):
        for package in ("cli_driver", "foreign_emit"):
            self.package("toolchain/compiler/" + package)
        rows = self.invoke("packages", "toolchain/compiler/cli_driver",
                           TKY_BOOTSTRAP_CLI="tools/initial")
        self.assertEqual([row.split(" cache=")[0] for row in rows[1:]], [
            "compiler check compiler/cli_driver",
            "compiler test --timings --no-sync compiler/cli_driver",
        ])

    def test_reject_before_build(self):
        self.log.touch()
        self.package("toolchain/compiler/a")
        for args in [(), ("",), (".",), ("../other",), ("toolchain/compiler/a", "missing")]:
            self.assertEqual(self.invoke("packages", *args, status=2), [])

    def test_package_failure(self):
        self.package("toolchain/compiler/a")
        self.package("toolchain/compiler/b")
        for stage, count in [("cmd/tky", 1), ("check", 2), ("test", 3)]:
            self.log.write_text("")
            rows = self.invoke("packages", "toolchain/compiler/a", "toolchain/compiler/b", status=42,
                               TKY_BOOTSTRAP_CLI=str(self.root / "tools/initial"), FAIL_AT=stage)
            self.assertEqual(len(rows), count)

    def test_verify_private_logs_and_override(self):
        self.executable("tools/ael", '#!/bin/sh\necho "${TKY_TEST_BATCH_LOG_DIR:-unset}" >> "$LOG"\n')
        self.invoke("check-ael")
        self.invoke("verify", "check-ael")
        self.invoke("verify", "check-ael")
        rows = self.invoke("verify", "check-ael", TKY_TEST_BATCH_LOG_DIR="own")
        self.assertEqual(rows[0], "unset")
        self.assertNotEqual(rows[1], rows[2])
        for directory in rows[1:3]:
            self.assertEqual(Path(directory).resolve().parent, self.root / "toolchain/_build/verify")
            self.assertEqual(Path(directory).stat().st_mode & 0o077, 0)
            self.assertIn("check-ael", (Path(directory) / "run.txt").read_text())
        self.assertEqual(Path(rows[3]).resolve(), (self.root / "own").resolve())
        rows = self.invoke("verify", "check-ael", cwd=self.root / "toolchain",
                           script="../scripts/dev.sh", TKY_TEST_BATCH_LOG_DIR="own")
        self.assertEqual(Path(rows[-1]).resolve(), self.root / "toolchain/own")

    def test_isolated_evidence_outside_lane_source(self):
        self.isolated('  echo "$TKY_TEST_BATCH_LOG_DIR" >> "$LOG"', lanes=1)
        rows = self.invoke("packages", "toolchain/a")
        private = self.root / "lanes/0/run"
        self.assertEqual(Path(rows[-1]).resolve(), private / "target-0")
        self.assertEqual((private / "target-0").stat().st_mode & 0o077, 0)
        self.assertTrue((private / "summary.tsv").is_file())
        self.assertFalse((self.root / "lanes/0/src/run").exists())

    def test_cold_then_warm(self):
        rows = self.invoke("verify", "dev", "dev")
        self.assertEqual(len(rows), 5)
        self.assertEqual(rows[1], "guest /fixture/seed.wasm fixture-host")
        self.assertEqual([line.split()[4] for line in rows[2:]],
                         ["cmd/tky", "cmd/tkyx", "cmd/fsl_testgen_target_tky"])
        for row in rows[2:]:
            self.assertIn(f"cache={self.root}/independent-cache", row)
            self.assertNotIn("--release", row)
            self.assertNotIn("--no-cache", row)
        self.log.unlink()
        self.assertEqual(self.invoke("dev"), rows[2:])

    def test_local_seed_needs_no_nix_build(self):
        rows = self.invoke("dev", TKY_COMMAND_SEED="/fixture/local seed")
        self.assertEqual(rows[0], "guest /fixture/local seed fixture-host")
        self.assertEqual(len(rows), 4)

    def test_relative_seed_and_default_caches(self):
        rows = self.invoke("dev", TKY_COMMAND_SEED="local seed", TKY_CACHE_DIR="")
        self.assertEqual(rows[0], f"guest {self.root}/local seed fixture-host")
        for row in rows[1:]:
            self.assertIn(f"cache={self.root}/toolchain/_build/cache", row)
        self.assertFalse((self.root / "_build").exists())

    def test_direct_cli_and_toolchain_reentry(self):
        rows = self.invoke(script="scripts/dev-cli.sh", TKY_BOOTSTRAP_CLI="tools/initial")
        self.assertEqual(len(rows), 3)
        self.log.unlink()
        child = self.root / "toolchain"
        rows = self.invoke("dev", script="../scripts/dev.sh", cwd=child,
                           TKY_NATIVE_LIB_DIR=str(self.root / "lib"),
                           TKY_RT_INCLUDE_DIR=str(self.root / "include"),
                           TKY_RT_LIB_PATH=str(self.root / "runtime"))
        self.assertEqual(len(rows), 3)
        for row in rows:
            self.assertIn(f"cache={child}/independent-cache", row)

    def test_native_and_failed_rebuild(self):
        initial = self.root / "tools/initial"
        rows = self.invoke("dev", TKY_BOOTSTRAP_CLI="tools/initial")
        self.assertEqual(len(rows), 3)
        tools = self.root / "toolchain/_build/bin"
        before = {p.name: p.stat().st_ino for p in tools.iterdir()}
        self.invoke("dev", FAIL_AT="cmd/fsl_testgen_target_tky", status=42)
        self.assertEqual({p.name: p.stat().st_ino for p in tools.iterdir()}, before)
        self.assertEqual(initial.read_text(), COMPILER)

    def test_explicit_missing_compiler_fails_closed(self):
        self.log.touch()
        self.assertEqual(self.invoke("dev", TKY_BOOTSTRAP_CLI="/missing/compiler", status=1), [])
        self.assertEqual(list((self.root / "toolchain/_build/bin").iterdir()), [])

    def test_workspace_reuse_requires_successful_ci(self):
        for tool in ("ael", "fsl-testgen"):
            self.executable("tools/" + tool, "#!/bin/sh\nexit 0\n")
        for tool in ("node", "cargo"):
            self.executable("tools/" + tool, '#!/bin/sh\necho "$*" >> "$LOG"\n')
        for tool in ("ln", "tee", "grep", "uname"):
            (self.root / "tools" / tool).symlink_to(shutil.which(tool))
        for name in ("nix/check-js.sh", "nix/demo.sh",
                     "toolchain/tests/foreign_swift_kotlin_rt_check/run_swift_e2e.sh",
                     "toolchain/tests/foreign_swift_kotlin_rt_check/run_kotlin_e2e.sh"):
            (self.root / name).parent.mkdir(parents=True, exist_ok=True)
            (self.root / name).touch()
            if "e2e" in name or "demo.sh" in name:
                (self.root / name).write_text('echo "live $0 $*" >> "$LOG"\n')
        (self.root / "node_modules/effect").mkdir(parents=True)
        for name in ("tky", "tkyx"):
            self.executable("toolchain/_build/bin/" + name, """#!/bin/sh
if [ "$1" != docs/compatibility/gen_compatibility_docs.tkyx ]; then
  [ "$PWD" = "$TKY_REPO_ROOT" ] || exit 43
else
  [ "$PWD/toolchain" = "$TKY_REPO_ROOT" ] || exit 44
fi
echo "$* ci=${TKY_CI_DONE:-}" >> "$LOG"
if [ "${2:-}" = --e2e ] && [ "${5:-}" = . ]; then
  echo e2e >> "$LOG"
  echo "${MESSAGE:-}" >&2
  exit "${E2E_STATUS:-${STATUS:-0}}"
fi
if [ "$1" = test ]; then
  echo "${MESSAGE:-}" >&2
  exit "${STATUS:-0}"
fi
""")
        self.executable("scripts/dev-cli.sh", 'echo build >> "$LOG"\n')
        env = {"TKY_DEV_ENV": "ci", "TKY_IBEX_SOURCE": "fixture"}
        for tasks, marker in [(("workspace-test",), "0"), (("ci", "workspace-test"), "1")]:
            self.log.write_text("")
            rows = self.invoke(*tasks, **env, TKY_CI_DONE="1")
            self.assertEqual(rows.count("build"), 1)
            self.assertEqual(rows[-1], "scripts/test.tkyx ci=" + marker)
            self.assertEqual([row for row in rows if row.startswith("test ") and " ci=" in row], [
                "test --timings --no-sync ../docs/compatibility/slug ci=1",
                "test --timings --no-sync . ci=1",
            ] if marker == "1" else [])
            self.assertNotIn("e2e", rows)
            for token in ("gen_compatibility_docs", "compatibility_slug.test", "--e2e", "test --all ", "e2e_", "verify_foreign", "live ", "--features e2e", "verify_vscode"):
                self.assertFalse(any(token in row for row in rows), token)
        for gate in ("ci-tky", "test-compat"):
            self.log.write_text("")
            rows = self.invoke(gate, **env)
            self.assertEqual(rows.count("test --timings --no-sync ../docs/compatibility/slug ci="), 1)
            self.assertFalse(any("gen_compatibility_docs" in row or "--e2e" in row for row in rows))
        for code in (0, 47):
            self.log.write_text("")
            rows = self.invoke("test-e2e", status=code, **env, E2E_STATUS=str(code))
            self.assertEqual(rows.count("test --e2e --timings --no-sync . ci="), 1)
            self.assertEqual(rows.count("e2e"), 1)
            self.assertEqual(rows.count("docs/compatibility/gen_compatibility_docs.tkyx --check ci="), 1)
            targets = ["."]
            if code == 0:
                targets.extend(sorted({
                    "../" + str(path.parent.relative_to(ROOT))
                    for tree in ("projects", "examples", "docs")
                    for suffix in ("_e2e_test.tky", "_e2e_wbtest.tky")
                    for path in (ROOT / tree).rglob("*" + suffix)
                    if (path.parent / "tky.pkg").is_file()
                }))
            self.assertCountEqual([row for row in rows if row.startswith("test ") and " ci=" in row],
                                  [f"test --e2e --timings --no-sync {target} ci=" for target in targets])
            self.assertEqual(sum("--features e2e" in row for row in rows), 3 if code == 0 else 0)
            self.assertEqual(any("verify_foreign" in row for row in rows), code == 0)
        self.log.write_text("")
        rows = self.invoke("test-e2e", status=1, **env, MESSAGE="PERCEUS RC LEAK")
        self.assertFalse(any("verify_foreign" in row for row in rows))
        for failure, code in [({"STATUS": "42"}, 42), ({"MESSAGE": "PERCEUS RC LEAK"}, 1)]:
            self.log.write_text("")
            rows = self.invoke("ci", "workspace-test", status=code, **env, **failure)
            self.assertFalse(any(row.startswith("scripts/test.tkyx ci=") for row in rows))

    def test_shell_selection(self):
        self.executable("tools/nix", '#!/bin/sh\necho "$*" >> "$LOG"\n')
        for gate, shell in [("check-js", "tools"), ("check-tky", "default"),
                            ("test-tky", "ci"), ("ci", "ci")]:
            with self.subTest(gate=gate):
                cmd = self.invoke("verify", gate, TKY_DEV_ENV="")[-1]
                self.assertEqual(cmd, f"develop --no-update-lock-file .#{shell} --command bash scripts/dev.sh {gate}")

    def test_linux_tools_uses_the_source_root(self):
        self.executable("tools/sed", '#!/bin/sh\npwd -P\n')
        script = ROOT / "nix/linux-tools.sh"
        source = self.root / "toolchain"
        for cwd in (self.root, source):
            with self.subTest(cwd=cwd):
                result = subprocess.check_output(
                    ["bash", script], cwd=cwd, text=True,
                    env={"PATH": f"{self.root}/tools:{os.environ['PATH']}"},
                )
                self.assertEqual(result.strip(), str(source))

    def test_linux_unit_package_shell(self):
        self.executable("tools/nix", '#!/bin/sh\necho "$*" >> "$LOG"\n')
        self.package("toolchain/compiler/pkg")
        for name in ("toolchain/compiler/foreign_emit", "toolchain/compiler/cli_driver", "toolchain/cmd/tky", "toolchain/cmd/tky_wasm"):
            self.package(name)
            cmd = self.invoke("packages", "toolchain/compiler/pkg", name, TKY_DEV_ENV="", OSTYPE="linux-gnu")[-1]
            self.assertIn(".#default --command bash scripts/dev.sh packages", cmd)
        cmd = self.invoke("packages", "toolchain/compiler/pkg", TKY_DEV_ENV="", OSTYPE="linux-gnu")[-1]
        self.assertIn(".#default --command bash scripts/dev.sh packages", cmd)

    def test_verify_unit_package_logs_survive_shell_entry(self):
        self.executable("tools/nix", """#!/bin/sh
[ "$3" = ".#default" ] || exit 45
shift 4
export TKY_DEV_ENV=default
exec "$@"
""")
        self.executable("tools/initial", COMPILER.replace(
            '  [[ $1 != "${FAIL_AT:-}" ]] || exit 42',
            '  if [[ $1 == test ]]; then echo "$TKY_TEST_BATCH_LOG_DIR" >> "$LOG"; exit 42; fi'))
        for name in ("toolchain/compiler/foreign_emit", "toolchain/compiler/cli_driver", "toolchain/cmd/tky", "toolchain/cmd/tky_wasm"):
            self.package(name)
            rows = self.invoke("verify", "packages", name, status=42, TKY_DEV_ENV="", OSTYPE="linux-gnu",
                               TKY_BOOTSTRAP_CLI=str(self.root / "tools/initial"))
            evidence = Path(rows[-1])
            self.assertEqual(evidence.resolve().parent, self.root / "toolchain/_build/verify")
            self.assertEqual(evidence.stat().st_mode & 0o077, 0)
            self.assertIn(name, (evidence / "run.txt").read_text())

    def test_static_gate_and_repeated_targets(self):
        self.executable("tools/ael", '#!/bin/sh\necho "ael $*" >> "$LOG"\n')
        rows = self.invoke("verify", "check-ael", "check-ael", TKY_DEV_ENV="tools")
        self.assertEqual(rows, ["ael check"])


if __name__ == "__main__":
    unittest.main()
