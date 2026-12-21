# `std/cloudflare` (`@cloudflare`)

Cloudflare Workers SDK and local multi-cluster `workerd` runtime bindings with
strict per-request `env` injection, fail-closed missing-secret errors, hybrid
resource resolution (existing endpoints or local S3/SQLite fallback), and
`Scope`-managed process lifecycle.

## Co-located Proofs & Tests

- `per_request_env_isolation.{fsl,testplan.json}`,
  `hybrid_resource_resolution.{fsl,testplan.json}`,
  `workerd_multicluster_lifecycle.{fsl,testplan.json}`: Formal FSL 5 specs for
  per-request `env` isolation, hybrid resource resolution, and `workerd`
  lifecycle (synced via `tky prove`).
- `cloudflare_test.tky`, `cf_env_conformance_test.tky`,
  `cf_hybrid_conformance_test.tky`, `cf_workerd_conformance_test.tky`,
  `cloudflare_e2e_pbt_oracle_test.tky`: Unit, conformance, E2E, `@pbt`, and
  `@oracle` suites.
