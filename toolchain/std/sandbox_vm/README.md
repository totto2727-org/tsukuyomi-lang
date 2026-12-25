# `std/sandbox_vm` (`@sandbox_vm`)

MicroVM `GuestEnv` adapter backed by thin `unkernel-rs` C-ABI glue with
immutable snapshot capture, copy-on-write VM clones, and deterministic
`Scope`-managed teardown.

## Modules

- `sandbox_vm.tky`: Thin `unkernel-rs` C-ABI bindings, lifecycle helpers, and
  `GuestEnv` scoped layers.
- `cache.tky`: Host EROFS/snapshot cache orchestration, SHA-256 keying via
  `std/crypto` and `tky_rt_file_content_sig`, atomic copy/save, and lockdir
  synchronization.
- `guest_file.tky`: Binary-safe single-file guest transfer via `std/archive`
  UStar archives over `vmExec`.

## Co-located Proofs & Tests

- `std_sandbox_vm.fsl` / `std_sandbox_vm.testplan.json`: Formal FSL 5 model of
  VM lifecycle, snapshot COW isolation, and zero-leak `Scope` teardown (synced
  via `tky prove`).
- `sandbox_vm_test.tky` / `sandbox_vm_wbtest.tky`: Pure unit tests for VM
  adapter configuration, cache keying, lock/nix argument builders, and UStar
  single-file framing.
- `sandbox_demo_e2e_test.tky` / `sandbox_vm_cache_e2e_wbtest.tky`: Host E2E
  checks for `sha256File`, `atomicCopyFile`, lockdir contention, and bridge
  error propagation. Conformance replay with `@expect` lives in
  `std/sandbox_local/sandbox_conformance_test.tky`.
