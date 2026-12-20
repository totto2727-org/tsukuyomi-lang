# `std/` Priority 3 Shard B (`@dns`, `@proto`, `@mcp`) Verification Report

## Summary

All three pure portable Effect-native `.tky` standard library packages (`std/dns/`, `std/proto/`, `std/mcp/`), all three FSL 5 specifications (`specs/std_p3b_dns_proto_mcp/*.fsl` + `*.testplan.json`), the three wired `fsl-testgen` conformance harnesses, and the native `tky prove` + `@pbt` + `@oracle` suite (`examples/std_p3b_dns_proto_mcp_proof/`) pass every verification layer with **0 errors**, **0 warnings**, **0 counterexamples**, **0 failures**, **0 skips**, and **0 Perceus RC leaks**.

| Layer | Artifact | Tool / Command | Result |
| --- | --- | --- | --- |
| **FSL 5 DNS Pointer-Loop Guard** | `specs/std_p3b_dns_proto_mcp/dns_pointer_loop_guard.fsl` | `fslc check`, `verify`, `verify --engine induction`, `verify --engine explicit --depth 12 --deadlock error --vacuity error` | `check`: `ok` (0 warnings); `verify`: `verified`; `induction`: **`proved`** (unbounded); `explicit` (`--depth 12`): **`proved`** (105 states, depth 8, 0 warnings); 6 invariants, 6 reachables |
| **FSL 5 Proto Wire Round-Trip** | `specs/std_p3b_dns_proto_mcp/proto_wire_roundtrip.fsl` | `fslc check`, `verify`, `verify --engine induction`, `verify --engine explicit --deadlock error --vacuity error` | `check`: `ok` (0 warnings); `verify`: `verified`; `induction`: **`proved`** (unbounded); `explicit`: **`proved`** (10 states, depth 3, 0 warnings); 5 invariants, 6 reachables |
| **FSL 5 MCP Session Lifecycle** | `specs/std_p3b_dns_proto_mcp/mcp_session_capability_lifecycle.fsl` | `fslc check`, `verify`, `verify --engine induction`, `verify --engine explicit --deadlock error --vacuity error` | `check`: `ok` (0 warnings); `verify`: `verified`; `induction`: **`proved`** (unbounded); `explicit`: **`proved`** (12 states, depth 3, 0 warnings); 7 invariants, 6 reachables |
| **FSL 5 Conformance Testplans** | `specs/std_p3b_dns_proto_mcp/*.testplan.json` | `fslc testplan --depth 4` | `dns_pointer_loop_guard`: 349 cases (538,439 B, 349/495 vectors); `proto_wire_roundtrip`: 62 cases (83,870 B, 62/80 vectors); `mcp_session_capability_lifecycle`: 82 cases (111,689 B, 82/120 vectors); total **733,998 bytes** (each strictly < 1 MB) |
| **`fsl-testgen` Plugin & Generation** | `examples/std_p3b_dns_proto_mcp_proof/*_conformance/*_conformance.tky` | `fsl-testgen plugin-check fsl-testgen-target-tky`, `fsl-testgen generate --target tky`, `fsl-testgen-target-tky --testplan` | `plugin-check`: **24 checks, 0 failed**; generated & wired: **dns** (3,166 lines, 15 scenarios, 4-step walk, 349 plan cases), **proto** (853 lines, 14 scenarios, 3-step walk, 62 plan cases), **mcp** (1,047 lines, 16 scenarios, 3-step walk, 82 plan cases); standalone `--testplan` exit 0 on all 3 |
| **Workspace & Wasm Checks** | `.` & `examples/std_p3b_dns_proto_mcp_proof` | `./_build/bin/tky check .`, `tky check examples/std_p3b_dns_proto_mcp_proof`, `tky check --target wasm examples/std_p3b_dns_proto_mcp_proof` | All exit 0; **0 `foreign` declarations** across all 3 packages |
| **Native `tky prove`** | `examples/std_p3b_dns_proto_mcp_proof/proofs.tky` | `./_build/bin/tky prove examples/std_p3b_dns_proto_mcp_proof` | Exit 0: **16 contract obligation(s) and 3 flow(s) PROVED** (`DnsNameDecodeFlow`, `ProtoCodecFlow`, `McpLifecycleFlow`) |
| **Cranelift Conformance Replay** | `examples/std_p3b_dns_proto_mcp_proof` | `./_build/bin/tky run --backend cranelift examples/std_p3b_dns_proto_mcp_proof` | Exit 0: `dns_conformance=365/365`, `proto_conformance=77/77`, `mcp_conformance=99/99` (**541/541 PASS**, 0 skips) |
| **Full Test Suite (`tky test`)** | `examples/std_p3b_dns_proto_mcp_proof` | `./_build/bin/tky test examples/std_p3b_dns_proto_mcp_proof` | Exit 0: **797/797 PASS** (556 whitebox + 241 blackbox; includes 17 P3-B unit tests, 541 wired `fsl-testgen` conformance tests, 8 `@pbt`/`@oracle`/contract/integration tests, and bundled stdlib tests), 0 failures, **0 Perceus RC leaks** |

## Package Deliverables & Effect-ization Design

1. **`std/dns/` (`@dns`, ref: `moonbitstack/moondns` `4a2ae36997ebc9ec18efded41bc53c0e3b635a8c`)**:
   - Pure Sans-IO RFC 1035 / RFC 9460 packet encoder & decoder with suffix-table label compression (`< 16384` offset; `HTTPS` target name encoded uncompressed per RFC 9460) and strict **pointer-loop / jump-limit / out-of-bounds / label-length / name-length** defense (`! [DnsError] with {}`).
   - Full RDATA codecs for `A`, `AAAA`, `CNAME`, `MX`, `TXT`, `SRV`, `HTTPS` (plus `RDataRaw`), IPv4/IPv6 strict parsing & formatting.
   - Schema-derived `DnsErrorKind` & `DnsErrorInfo`, `DnsResolver` / `DnsUpstream` / `DnsCacheConfig` / `DnsZoneConfig` capabilities, `StaticZoneUpstreamLayer`, `StaticDnsResolverLayer`, and `scoped layer CachedDnsResolverLayer` (`Semaphore`-guarded LRU cache with `Clock`-aware TTL expiry, remaining TTL decrement, non-caching of `NxDomain`/`ServFail`, and clean `release` clearing).

2. **`std/proto/` (`@proto`, ref: `moonbitstack/moonproto` `ab437652a32edf955a32c0f0016d586d69c4bce2`, atop `@binary`)**:
   - Pure Sans-IO Protocol Buffers v3 wire encoder/decoder: varints, overflow-free two-limb ZigZag `sint32`/`sint64` (exact across `i64Min`..`i64Max`), `fixed32`/`sfixed32`/`fixed64`/`sfixed64`, length-delimited strings/bytes/submessages, packed repeated fields, recursion-depth limiting (default 64), and lossless unknown-field preservation (`! [ProtoError] with {}`).
   - Schema-derived `ProtoErrorKind` & `ProtoErrorInfo`, `@schema` bridge (`decodeToJsonWithUnknown`, `encodeFromJsonWithUnknown`, `decodeWithSchema`, `encodeWithSchema`), `ProtoCodec` & `ProtoCodecConfig` capabilities, `DefaultProtoCodecConfig`, and `StandardProtoCodecLayer`.

3. **`std/mcp/` (`@mcp`, ref: `moonbitstack/moonmcp` `9c8870d177627dac985487250c7e92e606e7ffdd`, atop `@json` + `@schema`)**:
   - Pure Sans-IO JSON-RPC 2.0 & MCP client/server router enforcing `Uninitialized -> Initializing -> Ready -> Closed` across `initialize`, `initialized` / `notifications/initialized`, `tools/list`, `tools/call` (`@schema`-validated arguments with published `inputSchema`), `resources/list`, `resources/read`, `prompts/list`, `prompts/get` (`! [McpError]`).
   - Schema-derived `McpErrorKind`, `McpErrorInfo`, and domain records (`ImplementationInfo`, `ServerCapabilities`, `InitializeParams`, `InitializeResult`, `ContentBlock`, `ToolCallResult`, `ResourceDescriptor`, `ResourceContent`, `PromptArgument`, `PromptDescriptor`, `PromptMessage`, `PromptGetResult`, `SessionPhase`).
   - `McpRouterConfig`, `McpServer`, `McpTransport` capabilities, `scoped layer InMemoryMcpServerLayer`, `scoped layer LoopbackTransportLayer`, and `Scope`-bound `withMcpSession` (`@scope.acquireRelease` ensuring deterministic transport/session release on normal exit, raised `McpError`, or cancellation).

## Proven `tky prove` Obligations (`examples/std_p3b_dns_proto_mcp_proof/proofs.tky`)

- Refinement types: `DnsLabelLen` (`1..63`), `DnsJumpBudget` (`0..16`), `ProtoFieldNum` (`1..536870911`), `ProtoWireCode` (`0..5`), `McpRpcId` (`1..1000000`).
- Contracts (16/16 PROVED): `advanceDnsWireOffset`, `consumeDnsJump`, `protoTagValue`, `protoPreservedUnknownTotal`, `mcpNextRequestId`, `safeDecodeMcpId`, and all call-site refinement/`requires` obligations in `main.tky`.
- Native flows (3/3 PROVED): `DnsNameDecodeFlow`, `ProtoCodecFlow`, `McpLifecycleFlow`.

## Hygiene & Boundary Verification

- Writable boundary: strictly `std/dns/`, `std/proto/`, `std/mcp/`, `specs/std_p3b_dns_proto_mcp/`, and `examples/std_p3b_dns_proto_mcp_proof/`.
- `allow(` -> 0 matches.
- `<<` -> 0 matches.
- `Layer.merge` -> 0 matches.
- `foreign ` -> 0 matches (excluding `_build`).
- No `_build/`, `target/`, or compiled binaries committed.
