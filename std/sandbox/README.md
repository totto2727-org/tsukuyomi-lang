# `std/sandbox` (`@sandbox`)

Pure domain types, JSON/base64 protocol helpers, and the `GuestEnv` capability
for isolated command, filesystem, snapshot, and terminal execution.

## Key APIs

- `GuestEnv`: Capability for `run`, `writeFile`, `snapshot`, and `withTerminal`.
- `Command` builders: `command`, `withWorkingDir`, `withEnv`, `withUser`,
  `withStdin`, `withTimeout`.
- `SandboxError`: Typed error channel for sandbox execution failures.

## Co-located Proofs & Tests

- `sandbox_test.tky`: Unit tests for protocol helpers and command builders.
- VM lifecycle & COW isolation conformance replay lives in the enclosing
  non-cyclic package `std/sandbox_local/sandbox_conformance_test.tky` (because
  `std/expect` depends on `std/sandbox`), backed by
  `std/sandbox_vm/std_sandbox_vm.fsl` (synced via `tky prove`).
