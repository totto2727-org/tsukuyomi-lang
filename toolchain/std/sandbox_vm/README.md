# `std/sandbox_vm` (`@sandbox_vm`)

MicroVM `GuestEnv` adapter backed by `unkernel-rs` with immutable snapshot
capture, copy-on-write VM clones, and deterministic `Scope`-managed teardown.

## Co-located Proofs & Tests

- `std_sandbox_vm.fsl` / `std_sandbox_vm.testplan.json`: Formal FSL 5 model of
  VM lifecycle, snapshot COW isolation, and zero-leak `Scope` teardown (synced
  via `tky prove`).
- `sandbox_vm_test.tky`: Unit tests for VM adapter configuration and protocol
  framing. Conformance replay with `@expect` lives in
  `std/sandbox_local/sandbox_conformance_test.tky`.
