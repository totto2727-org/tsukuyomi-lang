# `std/sandbox_local` (`@sandbox_local`)

Local host-sandbox and pure in-memory `GuestEnv` layers for VM-free unit and
integration testing.

## Key APIs

- `MemorySandboxLayer`: Pure in-memory copy-on-write filesystem and command
  simulator for deterministic tests.
- `LocalSandboxLayer`: Host-directory sandbox layer for routine tests without a
  hypervisor.

## Co-located Proofs & Tests

- `sandbox_local_test.tky`: Tests covering command execution, env, stdin,
  files, symlinks, snapshots, and terminal handling.
- `sandbox_conformance_test.tky`: Conformance replay against
  `std/sandbox_vm/std_sandbox_vm.testplan.json` plus local COW isolation checks
  using `@expect`.
