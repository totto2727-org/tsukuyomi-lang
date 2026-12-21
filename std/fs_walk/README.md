# `std/fs_walk` (`@fs_walk`)

Effect-native filesystem metadata capability (`FsMetadata`), hierarchical
`.gitignore`/`.ignore` rule stack, symlink guards, inode deduplication, and
parallel directory walking.

## Co-located Proofs & Tests

- `std_fs_ignore_walk.fsl` / `std_fs_ignore_walk.testplan.json`: Formal FSL 5
  specification ensuring pruned and symlink-skipped entries never enter allowed
  traversal output (synced via `tky prove`).
- `fs_walk_test.tky`, `fs_walk_wbtest.tky`, `fs_walk_conformance_test.tky`:
  Blackbox, mock-layer whitebox, and FSL conformance tests.
