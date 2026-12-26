# `std/cloudflare` (`@cloudflare`)

Cloudflare Workers SDK bindings with strict per-request `env` injection,
fail-closed missing-secret errors, typed D1/R2/KV/Queue/DO/Workflow/AI/Email/
RateLimit/ServiceBinding capabilities, HTTP middleware guards, and thin
`wasm-jspi` ESM Worker entry generation.

## Co-located Proofs & Tests

- `per_request_env_isolation.{fsl,testplan.json}`: Formal FSL 5 spec for
  per-request `env` isolation and scoped cleanup (synced via `tky prove`).
- `cloudflare_test.tky`, `cf_env_conformance_test.tky`,
  `cloudflare_coverage_wbtest.tky`, `cloudflare_e2e_pbt_oracle_test.tky`:
  Unit, conformance, coverage, E2E, `@pbt`, and `@oracle` suites.
