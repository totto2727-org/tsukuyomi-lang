# Effect boundary audit

Baseline e9b4422a3b19ce984fb013dff8968dca47a315b1 . Lines refer to compiler/types/builtins.tky. Valid inputs and fixed backend semantics assumed. Bounds, malformed input and cross-backend ordering are separate from observable effects.

## Empty rows

Line | Binding | Classification and reason
---|---|---
38 | capRow | Intermediate seed. rowWithCap attaches the capability before return.
133 | schedule.recurs | Construct retry data without sleeping or executing callbacks.
134 | schedule.spaced | Construct retry data without sleeping or executing callbacks.
135 | schedule.exponential | Construct retry data without sleeping or executing callbacks.
136 | schedule.maxRetries | Construct retry data without sleeping or executing callbacks.
163 | slab.fromList | Read immutable input or build a new sequence or scalar from its content, no mutation.
164 | slab.len | Read immutable input or build a new sequence or scalar from its content, no mutation.
165 | slab.get | Read immutable input or build a new sequence or scalar from its content, no mutation.
168 | int.toString | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
171 | u64.toString | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
174 | f64.toString | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
175 | f64.toJsonString | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
176 | f64.parse | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
177 | f64.sqrt | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
178 | f64.floor | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
179 | f64.ceil | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
180 | f64.round | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
181 | f64.trunc | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
182 | f64.abs | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
183 | f64.min | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
184 | f64.max | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
185 | f64.isNaN | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
186 | f64.isInf | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
187 | f64.isFinite | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
188 | f64.toBits | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
189 | f64.fromBits | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
192 | f32.toString | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
193 | f32.toJsonString | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
194 | f32.parse | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
195 | f32.sqrt | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
196 | f32.floor | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
197 | f32.ceil | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
198 | f32.round | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
199 | f32.trunc | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
200 | f32.abs | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
201 | f32.min | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
202 | f32.max | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
203 | f32.isNaN | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
204 | f32.isInf | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
205 | f32.isFinite | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
206 | f32.toBits | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
207 | f32.fromBits | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
212 | numrt.cast | Pure numeric conversion or arithmetic on supplied bits or text, no external state.
215 | str.concat | Read immutable input or build a new sequence or scalar from its content, no mutation.
216 | str.len | Read immutable input or build a new sequence or scalar from its content, no mutation.
217 | str.byteAt | Read immutable input or build a new sequence or scalar from its content, no mutation.
218 | str.slice | Read immutable input or build a new sequence or scalar from its content, no mutation.
219 | str.fromByte | Read immutable input or build a new sequence or scalar from its content, no mutation.
220 | str.parseInt | Read immutable input or build a new sequence or scalar from its content, no mutation.
221 | str.contains | Read immutable input or build a new sequence or scalar from its content, no mutation.
222 | str.startsWith | Read immutable input or build a new sequence or scalar from its content, no mutation.
223 | str.endsWith | Read immutable input or build a new sequence or scalar from its content, no mutation.
224 | str.trim | Read immutable input or build a new sequence or scalar from its content, no mutation.
225 | str.split | Read immutable input or build a new sequence or scalar from its content, no mutation.
230 | map.empty | Persistent collection operation over supplied entries, no in-place update or external input.
231 | map.len | Persistent collection operation over supplied entries, no in-place update or external input.
232 | map.has | Persistent collection operation over supplied entries, no in-place update or external input.
233 | map.getOr | Persistent collection operation over supplied entries, no in-place update or external input.
234 | map.set | Persistent collection operation over supplied entries, no in-place update or external input.
235 | map.remove | Persistent collection operation over supplied entries, no in-place update or external input.
236 | map.keys | Persistent collection operation over supplied entries, no in-place update or external input.
237 | map.values | Persistent collection operation over supplied entries, no in-place update or external input.
238 | map.entries | Persistent collection operation over supplied entries, no in-place update or external input.
239 | map.toList | Persistent collection operation over supplied entries, no in-place update or external input.
240 | map.fromList | Persistent collection operation over supplied entries, no in-place update or external input.
244 | array.empty | Read immutable input or build a new sequence or scalar from its content, no mutation.
245 | array.fromList | Read immutable input or build a new sequence or scalar from its content, no mutation.
246 | array.toList | Read immutable input or build a new sequence or scalar from its content, no mutation.
247 | array.len | Read immutable input or build a new sequence or scalar from its content, no mutation.
248 | array.get | Read immutable input or build a new sequence or scalar from its content, no mutation.
249 | array.push | Read immutable input or build a new sequence or scalar from its content, no mutation.
250 | array.set | Read immutable input or build a new sequence or scalar from its content, no mutation.
251 | array.slice | Read immutable input or build a new sequence or scalar from its content, no mutation.
252 | array.concat | Read immutable input or build a new sequence or scalar from its content, no mutation.
253 | array.concatChunks | Read immutable input or build a new sequence or scalar from its content, no mutation.
257 | set.empty | Persistent collection operation over supplied entries, no in-place update or external input.
258 | set.len | Persistent collection operation over supplied entries, no in-place update or external input.
259 | set.has | Persistent collection operation over supplied entries, no in-place update or external input.
260 | set.add | Persistent collection operation over supplied entries, no in-place update or external input.
261 | set.remove | Persistent collection operation over supplied entries, no in-place update or external input.
262 | set.union | Persistent collection operation over supplied entries, no in-place update or external input.
263 | set.diff | Persistent collection operation over supplied entries, no in-place update or external input.
264 | set.fromList | Persistent collection operation over supplied entries, no in-place update or external input.
265 | set.toList | Persistent collection operation over supplied entries, no in-place update or external input.
266 | set.toArray | Persistent collection operation over supplied entries, no in-place update or external input.
325 | list.len | Read immutable input or build a new sequence or scalar from its content, no mutation.
326 | list.get | Read immutable input or build a new sequence or scalar from its content, no mutation.

## Effectful builtins

Old line | Operation | Previous row | Required capability and linear flag
---|---|---|---
114 | sys.randomBytes | IoError only | "Random" false
115 | sys.umask | empty | "Proc" false
116 | sys.uid | empty | "Proc" false
117 | sys.exit | empty | "Proc" false
125 | fiber.yieldNow | empty | "Async" true
126 | fiber.workerId | empty | "Async" false
135 | semaphore.make | linear only | "Async" true
139 | deferred.make | linear only | "Async" true
140 | deferred.succeed | linear only | "Async" true
141 | deferred.await | linear only | "Async" true
145 | queue.bounded | linear only | "Async" true
146 | queue.unbounded | linear only | "Async" true
147 | queue.offer | linear only | "Async" true
148 | queue.take | linear only | "Async" true
149 | queue.size | empty | "Async" true
152 | ref.new | linear only | "Mut" true
153 | ref.get | linear only | "Mut" true
154 | ref.set | linear only | "Mut" true
155 | ref.inc | linear only | "Mut" true
266 | mutableArray.new | empty | "Mut" false
267 | mutableArray.withCapacity | empty | "Mut" false
268 | mutableArray.len | empty | "Mut" false
269 | mutableArray.get | empty | "Mut" false
270 | mutableArray.set | empty | "Mut" false
271 | mutableArray.push | empty | "Mut" false
272 | mutableArray.clear | empty | "Mut" false
273 | mutableArray.toArray | empty | "Mut" false
274 | mutableArray.fromArray | empty | "Mut" false
275 | mutableArray.toList | empty | "Mut" false
276 | mutableArray.fromList | empty | "Mut" false
281 | mutableMap.new | empty | "Mut" false
282 | mutableMap.len | empty | "Mut" false
283 | mutableMap.has | empty | "Mut" false
284 | mutableMap.getOr | empty | "Mut" false
285 | mutableMap.set | empty | "Mut" false
286 | mutableMap.remove | empty | "Mut" false
287 | mutableMap.clear | empty | "Mut" false
288 | mutableMap.keys | empty | "Mut" false
289 | mutableMap.values | empty | "Mut" false
290 | mutableMap.toMap | empty | "Mut" false
291 | mutableMap.fromMap | empty | "Mut" false
295 | mutableSet.new | empty | "Mut" false
296 | mutableSet.len | empty | "Mut" false
297 | mutableSet.has | empty | "Mut" false
298 | mutableSet.add | empty | "Mut" false
299 | mutableSet.remove | empty | "Mut" false
300 | mutableSet.clear | empty | "Mut" false
301 | mutableSet.toSet | empty | "Mut" false
302 | mutableSet.fromSet | empty | "Mut" false
303 | mutableSet.toList | empty | "Mut" false
306 | mutableBuffer.new | empty | "Mut" false
307 | mutableBuffer.withCapacity | empty | "Mut" false
308 | mutableBuffer.len | empty | "Mut" false
309 | mutableBuffer.byteAt | empty | "Mut" false
310 | mutableBuffer.setByte | empty | "Mut" false
311 | mutableBuffer.pushByte | empty | "Mut" false
312 | mutableBuffer.pushStr | empty | "Mut" false
313 | mutableBuffer.slice | empty | "Mut" false
314 | mutableBuffer.indexOfByte | empty | "Mut" false
315 | mutableBuffer.clear | empty | "Mut" false
316 | mutableBuffer.toString | empty | "Mut" false
317 | mutableBuffer.fromString | empty | "Mut" false
326 | test.assertEq | empty | "Test" false
327 | test.assertTrue | empty | "Test" false
330 | rt.liveAllocations | empty | "RtStats" false
331 | rt.cowReuses | empty | "RtStats" false

## Compiler and std migration

Function unification could erase nested callback effects. Compare function rows including errors and capabilities. Preserve initializer effects even for discarded let bindings. Check requires, ensures and comptime arguments in pure contexts. Require explicit capabilities on C, Rust, TS, Go, Kotlin and Swift imports even when errors are declared. Test assertions and failure require Test. Reject direct and transitive outer mutable captures and mutable returns through local scopes. Async operations need Async in addition to callback requirements.

The baseline diff below inventories declarations and local scopes by file. Previous rows omitted a capability or exposed a different row. Private scratch state can use local mutation only if no mutable result escapes. Shared state requires an explicit row. Counts include nested scopes. This snapshot does not certify outstanding diagnostics.

File | Added or changed declaration rows | Added local scopes
---|---|---
compiler/app_cli/android.tky | Mut | 2
compiler/app_cli/app_cli_wbtest.tky | Ffi, Mut, Test | 1
compiler/app_cli/apple.tky | Mut | 11
compiler/app_cli/crypto_util.tky | Mut | 14
compiler/app_cli/dev_watcher.tky | Fs, Mut | 4
compiler/app_cli/icons.tky | Ffi, Fs, Mut | 1
compiler/app_cli/linux_pkg.tky | Mut | 12
compiler/app_cli/manifest.tky | Mut | 13
compiler/app_cli/packager.tky | Fs, Mut | 7
compiler/app_cli/sign.tky | Mut | 2
compiler/app_cli/targets.tky | Mut | 1
compiler/app_cli/web_bundler.tky | Mut | 3
compiler/bench/config.tky | Mut | 1
compiler/bench/discover.tky | Fs, Mut | 4
compiler/bench/stats.tky | Clock, Mut, RtStats | 7
compiler/cache/cache.tky | CacheOs, Fs, Mut | 18
compiler/cache_native/cache_native.tky | Ffi, Fs | 0
compiler/cf_deploy/deploy_plan.tky | Mut | 2
compiler/cf_deploy/extractor.tky | Mut | 3
compiler/cf_deploy/workerd_orchestrator.tky |  | 1
compiler/check_lint/check_lint.tky | Mut | 9
compiler/check_lint/float_lint.tky | Mut | 1
compiler/check_lint/layer_lint.tky | Mut | 1
compiler/check_plugin/check_plugin.tky | Clock, Env, Fs, Mut, Proc | 11
compiler/check_plugin/sha256.tky | Mut | 1
compiler/check_plugin/wasm_sandbox.tky | Mut | 3
compiler/cli_driver/build_exec.tky | @cache.CacheOs, @wasm_runner.WasmRunner, Clock, Env, Fs, Io, Mut, Proc | 0
compiler/cli_driver/check_exec.tky | @wasm_runner.WasmRunner, Clock, Env, Fs, Io, Mut, Proc | 0
compiler/cli_driver/driver.tky | @cache.CacheOs, @wasm_runner.WasmRunner, Clock, Env, Fs, Io, Mut, Proc | 0
compiler/cli_driver/tools_exec.tky | @cache.CacheOs, Clock, Env, Fs, Io, Mut, Proc | 0
compiler/codegen_c/codegen_c.tky | Mut | 0
compiler/codegen_c/codegen_c_numeric.tky | Mut | 0
compiler/codegen_cranelift/codegen_cranelift.tky | Env, Fs, Mut, Proc | 2
compiler/codegen_cranelift/codegen_cranelift_wbtest.tky | Mut | 1
compiler/codegen_wasm/codegen_wasm.tky | Fs, Mut | 0
compiler/codegen_wasm/codegen_wasm_fast.tky | Mut | 0
compiler/codegen_wasm/codegen_wasm_numeric.tky | Mut | 0
compiler/codegen_wasm/features.tky | Mut | 0
compiler/codegen_wasm/js_wrapper.tky | Mut | 0
compiler/codegen_wasm/runtime.tky | Mut | 0
compiler/codegen_wasm/runtime_collections.tky | Mut | 0
compiler/codegen_wasm/runtime_stdlib.tky | Mut | 0
compiler/codegen_wasm/wasm_dce.tky | Mut | 0
compiler/codegen_wasm/wasm_enc.tky | Mut | 0
compiler/coverage/analyze.tky | Fs, Mut | 5
compiler/coverage/model.tky | Fs, Mut | 5
compiler/coverage/report.tky | Mut | 5
compiler/db_cli/db_migrate_conformance_test.tky | Io, Mut, Test | 0
compiler/db_cli/diff.tky | Mut | 4
compiler/db_cli/inspect.tky | @sql.SqlClient, Mut | 7
compiler/db_cli/migrate.tky | @sql.SqlClient, Mut | 11
compiler/db_cli/sql_ai_conformance_test.tky | @sql.SqlClient, Async, Ffi, Fs, Mut, Test | 0
compiler/db_cli/sql_rls_conformance_test.tky | Async, Ffi, Io, Mut, Test | 0
compiler/db_cli/targets.tky | Mut | 3
compiler/diag/diag.tky | Mut | 4
compiler/diag/render.tky | Mut | 1
compiler/docgen/extract.tky | Fs, Mut | 0
compiler/docgen/fsl_svg.tky | Fs, Mut | 0
compiler/docgen/render.tky | Fs, Mut | 0
compiler/explain/explain.tky | Mut | 6
compiler/fmt/fmt.tky | Mut | 3
compiler/foreign_emit/kotlin_emit.tky | Mut | 6
compiler/foreign_emit/swift_emit.tky | Mut | 4
compiler/foreign_go/planner.tky | Mut | 4
compiler/foreign_go/reverse_emit.tky | Mut | 1
compiler/foreign_go/types.tky | Mut | 2
compiler/foreign_go/wasm_roadmap.tky | Mut | 3
compiler/fsl_target/codegen.tky | Mut | 9
compiler/fsl_target/ordered_json.tky | Mut | 6
compiler/fsl_target/protocol.tky |  | 1
compiler/fsl_target/testplan.tky | Mut | 3
compiler/ide/ide.tky | Mut | 17
compiler/ide/index.tky | Env, Fs, Mut | 0
compiler/ide/loc.tky | Mut | 3
compiler/ide/rename.tky | Fs, Mut | 0
compiler/json/json.tky | Mut | 3
compiler/lsp/analysis.tky | Env, Fs, Mut | 0
compiler/lsp/lsp_proto.tky | Mut | 0
compiler/lsp/server.tky | Env, Fs, Io, Mut | 0
compiler/mir/dce.tky | Mut | 1
compiler/mir/fast_analysis.tky | Mut | 0
compiler/mir/go_bridge.tky | Mut | 0
compiler/mir/inline_pass.tky | Mut | 1
compiler/mir/ir.tky | Mut | 0
compiler/mir/lower.tky | Fs, Mut | 0
compiler/mir/lower_numeric.tky | Mut | 0
compiler/mir/mir_codec.tky | Mut | 0
compiler/mir/pgo.tky | Mut | 0
compiler/mir/quote_lower.tky | Mut | 0
compiler/mir/schema_lower.tky | Mut | 0
compiler/mir/simd_pass.tky | Mut | 1
compiler/mir/ui_lower.tky | Mut | 0
compiler/mir/wire_json.tky | Mut | 0
compiler/mutate/mutants.tky | Mut | 2
compiler/mutate/runner.tky | Fs | 4
compiler/pkg/link_config.tky | Fs, Mut | 2
compiler/pkg/pkg.tky | Env, Fs, Mut | 2
compiler/prove/compiler_lia_solver_contracts_fsl_adapter_test.tky | Mut | 0
compiler/prove/compiler_lia_solver_contracts_fsl_oracle_test.tky | Io, Mut, Test | 0
compiler/prove/contracts.tky | Env, Fs, Mut, Proc | 7
compiler/prove/fsl.tky | Env, Fs, Mut, Proc | 6
compiler/prove/fsl_test_sync.tky | Fs, Mut | 4
compiler/prove/prove_test.tky | Env, Fs, Mut | 0
compiler/prove/solver.tky | Mut | 11
compiler/prove/synth_constraints.tky | Fs, Mut | 2
compiler/prove/testgen.tky | Env, Fs, Mut, Proc | 2
compiler/simd_opt/autovec.tky | Mut | 3
compiler/simd_opt/c11_emit.tky |  | 3
compiler/simd_opt/compiler_simd_autovec_safety_fsl_adapter_test.tky | Mut | 0
compiler/simd_opt/compiler_simd_autovec_safety_fsl_oracle_test.tky | Io, Mut, Test | 0
compiler/simd_opt/wasm_simd.tky | Mut | 0
compiler/syntax/lexer.tky | Mut | 2
compiler/syntax/parser.tky | Mut | 0
compiler/syntax/parser_depth_wbtest.tky | Mut, Test | 1
compiler/tailwind/checker.tky | Mut | 2
compiler/tailwind/compiler.tky | Mut | 6
compiler/tailwind/parser.tky | Mut | 3
compiler/tailwind/theme.tky | Mut | 10
compiler/tkyi/format.tky | Mut | 3
compiler/tkyi/tkyi.tky | Fs, Mut | 5
compiler/tkyx/cache.tky | Fs, Mut | 3
compiler/tkyx/frontmatter.tky | Mut | 6
compiler/tkyx/resolver.tky | Mut | 2
compiler/tkyx/runner.tky | Mut | 4
compiler/types/builtins.tky | Mut | 0
compiler/types/checker.tky | Fs, Mut | 2
compiler/types/checker_numeric.tky | Mut | 0
compiler/types/comptime.tky | Mut | 0
compiler/types/fiber_safety.tky | Mut | 0
compiler/types/iface_ast_codec.tky | Mut | 0
compiler/types/iface_codec.tky | Mut | 0
compiler/types/num_parse.tky | Mut | 0
compiler/types/numeric_traits.tky | Mut | 0
compiler/types/ty.tky | Mut | 0
compiler/types/unused.tky | Mut | 0
compiler/ui_plan/ui_plan.tky | Mut | 16
compiler/wasm_cm/asyncify.tky | Env, Fs, Mut, Proc | 0
compiler/wasm_cm/canonical_abi.tky | Mut | 0
compiler/wasm_cm/component_enc.tky | Mut | 0
compiler/wasm_cm/core_js_wrapper.tky | Mut | 0
compiler/wasm_cm/sync_guard.tky | Mut | 0
compiler/wasm_cm/targets.tky | Mut | 0
compiler/wasm_cm/wit_emit.tky | Mut | 0
compiler/wasm_release/wasm_release.tky | Fs, Mut | 4
compiler/wasm_runner_native/wasm_runner_native.tky | Ffi, Fs, Io, Mut | 1
compiler/work_tools/completion.tky | Mut | 11
compiler/work_tools/graph.tky | Env, Fs, Mut | 6
compiler/work_tools/scaffold.tky | Mut | 5
compiler/work_tools/work.tky | Mut | 7
std/ai/json.tky | Mut | 2
std/ai_openai/openai_wire.tky | Mut | 1
std/archive/archive_conformance_test.tky | Io, Mut, Test | 1
std/archive/archive_coverage_wbtest.tky | Mut | 2
std/archive/archive_wbtest.tky | Mut | 1
std/archive/p3a_pbt_oracle_test.tky | Mut | 1
std/archive/path_guard.tky | Mut | 1
std/archive/stream.tky | Mut | 0
std/archive/tar.tky | Mut | 3
std/archive/zip.tky | Mut | 3
std/array/array_conformance_test.tky | Io, Mut, Test | 0
std/array/array_differential_test.tky | Test | 0
std/binary/checksum.tky | Mut | 1
std/binary/codec.tky | Mut | 10
std/binary/stream.tky | Mut | 1
std/bytes/bytes.tky | Mut | 2
std/bytes/bytes_conformance_test.tky | Io, Mut, Test | 0
std/cache/cache.tky | Async, Clock, Mut | 0
std/cache/cache_conformance_test.tky | Async, Io, Mut, Test | 0
std/cache/weighted.tky | Async, Clock, Mut | 0
std/cli/builder.tky | Mut | 1
std/cli/cli_foundation_pbt_test.tky |  | 1
std/cli/completion.tky | Mut | 4
std/cli/discovery.tky | Mut | 3
std/cli/options.tky | Mut | 3
std/cli/positions.tky | Mut | 4
std/cli/runner.tky | Mut | 3
std/cli/schema.tky | Mut | 5
std/cli/types.tky | Mut | 10
std/clipboard/clipboard.tky | Ffi | 0
std/clipboard/clipboard_wbtest.tky | Fs, Mut | 0
std/cloudflare/bindings.tky | @sql.SqlClient, Async, CfRateLimitConfig, Clock, Mut | 4
std/cloudflare/env.tky | Async, CfEnv, CfSecret, Mut | 0
std/cloudflare/http.tky | Mut | 1
std/cloudflare/worker_entry.tky | Mut | 2
std/cloudflare/workerd_runtime.tky | Mut | 3
std/compress/compress_coverage_wbtest.tky | Mut | 4
std/compress/deflate.tky | Mut | 5
std/compress/gzip.tky | Mut | 0
std/compress/xxhash64.tky | Mut | 0
std/compress/zstd.tky | Mut | 5
std/config/config.tky | Async, ConfigProvider, Mut | 0
std/config/layered.tky | Mut | 3
std/cred/cred_conformance_test.tky | Async, Io, Mut, Test | 0
std/cred/cred_p2c_integration_test.tky | Async, Mut | 0
std/cred/jwk.tky | Mut | 1
std/cred/jwt.tky | Mut | 3
std/cred/x509.tky | Mut | 5
std/crypto/crypto_test.tky | Async, Mut, Random | 0
std/crypto/csprng.tky | @random.Random, Async, Mut, Random | 2
std/crypto/ed25519.tky | Mut | 7
std/crypto/mac.tky | Mut | 4
std/crypto/p1b_conformance_test.tky | Mut | 1
std/crypto/sha256.tky | Mut | 2
std/crypto/sha512.tky | Mut | 2
std/crypto/stream.tky |  | 5
std/csv/csv.tky | Mut | 19
std/csv/csv_wbtest.tky |  | 2
std/datetime/cron.tky | Mut | 4
std/datetime/cron_conformance_test.tky | Io, Mut, Test | 0
std/datetime/datetime.tky | Mut | 1
std/deque/deque.tky | Mut | 1
std/deque/deque_conformance_test.tky | Io, Mut, Test | 0
std/deque/deque_wbtest.tky | Mut | 0
std/deque/mutable_deque.tky | Mut | 0
std/dns/dns_conformance_test.tky | Io, Mut, Test | 3
std/dns/dns_wbtest.tky | Mut, Test | 0
std/dns/resolver.tky | Async, Clock, DnsUpstream, Mut | 5
std/dns/types.tky | Mut | 5
std/dns/wire.tky | Mut | 8
std/encoding/encoding.tky | Mut | 13
std/expect/expect.tky | Mut | 1
std/fs_walk/fs_walk.tky | Async, FsMetadata, Mut | 8
std/fs_walk/fs_walk_conformance_test.tky | Io, Mut, Test | 0
std/glob/gitignore.tky | Mut | 2
std/glob/glob.tky | Mut | 2
std/glob/glob_semver_ip_conformance_test.tky | Fs, Test | 0
std/glob/path.tky | Mut | 5
std/graph/graph.tky | Mut | 7
std/graph/graph_conformance_test.tky | Io, Mut, Test | 0
std/graph/graph_wbtest.tky | Mut | 0
std/graph/rbtree.tky | Mut | 4
std/graph/trie.tky | Mut | 3
std/heap/heap.tky | Mut | 1
std/heap/heap_conformance_test.tky | Io, Mut, Test | 0
std/heap/mutable_heap.tky | Mut | 0
std/http_server/accepts.tky | Mut | 4
std/http_server/cookie.tky | Mut | 4
std/http_server/http_h2_conformance_test.tky | Io, Mut, Test | 0
std/http_server/http_helpers_test.tky | Mut, Test | 2
std/http_server/http_perf_ops_test.tky | Async, Mut, Test | 1
std/http_server/http_router_conformance_test.tky | Async, Io, Mut, Test | 0
std/http_server/http_security_test.tky | Async, Mut | 3
std/http_server/jwt.tky | Mut | 10
std/http_server/loopback_layer.tky | Async, Ffi, Mut | 0
std/http_server/middleware.tky | @metrics.Metrics, @otel.TimeSource, @otel.Tracer, Async, Mut | 2
std/http_server/middleware_ops.tky | @metrics.Metrics, @otel.TimeSource, @otel.Tracer, Async, Mut | 5
std/http_server/middleware_perf.tky | @metrics.Metrics, @otel.TimeSource, @otel.Tracer, Async, Mut | 2
std/http_server/middleware_security.tky | @metrics.Metrics, @otel.TimeSource, @otel.Tracer, Async, Mut | 2
std/http_server/openapi.tky | @metrics.Metrics, @otel.TimeSource, @otel.Tracer, Async, Mut | 11
std/http_server/proxy.tky | Async, Ffi, Mut | 3
std/http_server/router.tky | @metrics.Metrics, @otel.TimeSource, @otel.Tracer, Async, Mut | 1
std/http_server/server.tky | @metrics.Metrics, @otel.TimeSource, @otel.Tracer, Async, Mut | 0
std/http_server/sse.tky | Mut | 5
std/http_server/static_files.tky | Mut | 1
std/http_server/std_http_conditional_cache_fsl_adapter_test.tky | Async, Mut | 0
std/http_server/std_http_conditional_cache_fsl_oracle_test.tky | Async, Io, Mut, Test | 0
std/http_server/std_http_security_pipeline_fsl_adapter_test.tky | Async, Mut | 0
std/http_server/std_http_security_pipeline_fsl_oracle_test.tky | Io, Mut, Test | 0
std/http_server/std_http_websocket_fsl_adapter_test.tky | Mut | 0
std/http_server/std_http_websocket_fsl_oracle_test.tky | Io, Mut, Test | 0
std/http_server/streaming.tky | Mut | 3
std/http_server/testing.tky | Async, Mut | 1
std/http_server/types.tky | Mut | 7
std/http_server/websocket.tky | Mut | 6
std/http_tls/http_tls_conformance_test.tky | Io, Mut, Test | 0
std/http_tls/loopback_bridge.tky | Ffi | 8
std/http_tls/security.tky | Mut | 2
std/http_tls/tls_client.tky | Async, Ffi, Mut | 3
std/i18n/bcp47.tky | Mut | 8
std/i18n/catalog.tky | Mut | 1
std/i18n/i18n_conformance_test.tky | Io, Mut, Test | 0
std/i18n/locale_cap.tky | Async, Locale, Mut | 0
std/i18n/p2b_pbt_oracle_test.tky |  | 1
std/ip/ipv6.tky | Mut | 4
std/json/doc.tky | Mut | 12
std/json/json.tky | Mut | 5
std/json/json_test.tky | Test | 0
std/log/log.tky | Mut | 1
std/markdown/inline.tky | Mut | 3
std/markdown/markdown_mime_conformance_test.tky | Fs, Mut, Test | 3
std/markdown/parser.tky | Mut | 8
std/markdown/render.tky | Mut | 4
std/math/int_ops.tky | Mut | 3
std/mcp/capabilities.tky | Async, McpServer, McpTransport, Mut | 0
std/mcp/mcp_conformance_test.tky | Io, Mut, Test | 0
std/mcp/mcp_wbtest.tky | McpTransport, Mut, Test | 0
std/mcp/p3b_pbt_oracle_test.tky |  | 1
std/mcp/router.tky | Mut | 5
std/mcp/types.tky |  | 2
std/metrics/metrics_conformance_test.tky | Async, Io, Mut, Test | 0
std/metrics/registry.tky | Async, Mut | 1
std/metrics/types.tky | Mut | 5
std/mime/media.tky | Mut | 9
std/mime/mime_test.tky | Mut | 0
std/mime/multipart.tky | Mut | 10
std/num/float64.tky | Mut | 16
std/num/num_conformance_test.tky | Io, Mut, Test | 0
std/num_core/bigint.tky | Mut | 11
std/num_core/decimal.tky | Mut | 1
std/num_core/float_fmt.tky | Mut | 2
std/num_core/sort.tky | Mut | 1
std/oracle/json_conformance_test.tky | Io, Mut, Test | 0
std/oracle/model.tky |  | 9
std/oracle/schedule.tky | Mut | 9
std/otel/context.tky | Mut | 6
std/otel/otel_conformance_test.tky | Async, Io, Mut, Test | 0
std/otel/tracer.tky | @random.Random, Async, Mut, TimeSource, Tracer | 1
std/parser/combinator.tky | Mut | 5
std/parser/errors.tky | Mut | 1
std/parser/incremental.tky | Mut | 3
std/parser/parser_conformance_test.tky | Io, Mut, Test | 0
std/parser/pratt.tky | Mut | 3
std/pbt/gen.tky |  | 11
std/pbt/pbt_test.tky |  | 1
std/pbt/prng.tky | Mut | 2
std/pbt/runner.tky |  | 1
std/pbt/schema_gen.tky |  | 2
std/pbt/shrink.tky | Mut | 10
std/platform/path.tky | Mut | 1
std/platform_native/platform_native.tky | Async, Ffi, Mut | 4
std/platform_wasm/platform_wasm.tky | Async, Mut | 1
std/pool/pool.tky | Async, Clock, Mut | 0
std/posix/posix.tky | Proc | 0
std/proto/proto_conformance_test.tky | Io, Mut, Test | 0
std/proto/proto_coverage_wbtest.tky | Mut | 0
std/proto/schema_bridge.tky | Mut | 4
std/proto/wire.tky | Mut | 8
std/pubsub/pubsub.tky | Async, Mut | 0
std/quote/quote.tky | Mut | 12
std/quote/quote_conformance_test.tky | Io, Mut, Test | 0
std/quote/quote_coverage_wbtest.tky | Mut | 0
std/random/random.tky | Async, Mut, Random | 0
std/random/random_wbtest.tky |  | 1
std/random/sampling.tky | Async, Mut, Random | 2
std/regex/regex.tky | Mut | 8
std/regex/regex_coverage_test.tky | Mut, Test | 1
std/resilience/bulkhead.tky | Async, Bulkhead, Clock, Mut | 0
std/resilience/p2c_pbt_oracle_test.tky |  | 1
std/resilience/resilience.tky | Async, Clock, Mut | 0
std/resilience/resilience_conformance_test.tky | Async, Io, Mut, Test | 0
std/resilience/stream_resilience_conformance_test.tky | Async, Fs, Mut, Test | 0
std/rpc/endpoint.tky | @metrics.Metrics, @otel.TimeSource, @otel.Tracer, Async, Mut | 1
std/rpc/p2a_pbt_oracle_test.tky | Async, Fs, Mut | 1
std/rpc/rpc_conformance_test.tky | Async, Io, Mut, Test | 0
std/rpc/transport.tky | @http_server.HttpServer, @metrics.Metrics, @otel.TimeSource, @otel.Tracer, Async, Mut | 0
std/sandbox/json.tky | Mut | 6
std/sandbox/protocol.tky | Mut | 4
std/sandbox/sandbox.tky | Ffi, Mut | 5
std/sandbox_guest_driver/main.tky | Ffi, Fs, Io, Mut, Proc | 3
std/sandbox_local/sandbox_conformance_test.tky | Ffi, Fs, Mut, Test | 0
std/sandbox_local/sandbox_local.tky | Fs, Mut, Proc | 5
std/sandbox_vm/sandbox_vm.tky | Env, Ffi, Fs, Mut, Proc, SandboxVmSnapshot | 4
std/sandbox_vm/sandbox_vm_wbtest.tky | Mut | 0
std/schema/schema.tky | Mut | 19
std/semver/range.tky | Mut | 3
std/semver/std_semver_order_fsl_adapter_test.tky | Mut | 0
std/semver/std_semver_order_fsl_oracle_test.tky | Io, Mut, Test | 0
std/semver/version.tky | Mut | 3
std/simd/bits.tky | Mut | 2
std/simd/int_ops.tky | Mut | 4
std/simd/kernels.tky | Mut | 1
std/simd/types.tky | Mut | 12
std/sql/query.tky | Mut | 15
std/sql/schema_dsl.tky | Mut | 13
std/sql/sql.tky | Async, Clock, Mut, SqlClient | 3
std/sql/sql_coverage_wbtest.tky | Mut, Test | 0
std/sql_sqlite/json_codec.tky | Mut | 4
std/sql_sqlite/sqlite_coverage_wbtest.tky | @sql.SqlClient, Test | 0
std/sql_sqlite/sqlite_memory.tky | Async, Mut | 2
std/sql_sqlite/sqlite_native.tky | Async, Ffi | 0
std/stream/stream.tky | Async, Clock, Mut | 3
std/term/term.tky | MockTerminalConfig, MockTerminalStore, Mut | 5
std/term/term_conformance_test.tky | Io, Mut, Test | 0
std/toml/toml.tky | Mut | 10
std/toml/toml_coverage_test.tky | Test | 5
std/ui/host.tky | Mut, RendererHost | 0
std/ui/markdown.tky | Mut | 11
std/ui/program.tky | Mut, RendererHost | 0
std/ui/reactive.tky | Mut, RendererHost | 0
std/ui/vocabulary.tky | Mut, RendererHost | 1
std/ui_desktop/desktop_ffi.tky | Ffi, Mut | 0
std/ui_desktop/desktop_host.tky | @ui.RendererHost, Ffi, Mut | 0
std/ui_desktop/ui_desktop_test.tky | @ui.RendererHost, @ui_desktop.DesktopBridge, Test | 0
std/ui_media/media_ffi.tky | Ffi, Mut | 0
std/ui_media/media_host.tky | @ui.RendererHost, Mut | 0
std/ui_media/svg.tky | Mut | 1
std/ui_media/ui_media_wbtest.tky | Mut | 0
std/ui_media/video.tky | Mut | 0
std/ui_mobile/mobile_ffi.tky | Ffi, Mut | 0
std/ui_mobile/mobile_host.tky | @ui.RendererHost, Ffi, Mut | 0
std/ui_mobile/ui_mobile_test.tky | @ui.RendererHost, @ui_mobile.MobileBridge, Test | 0
std/ui_test/driver.tky | @ui.RendererHost, Mut | 2
std/ui_test/matchers.tky | Test, UiTestDriver | 0
std/ui_test/ui_signal_conformance_test.tky | @ui.RendererHost, Fs, Mut, Test | 0
std/ui_tui/taffy_ffi.tky | Ffi, Mut | 0
std/ui_tui/term.tky | Mut | 2
std/ui_tui/tui_host.tky | @ui.RendererHost, Ffi, Mut, TuiScreen | 2
std/ui_web/dom_bridge.tky | @ui.RendererHost, Mut, WebDomBridge | 0
std/ui_web/ssr.tky | Mut | 3
std/unicode/grapheme.tky | Mut | 3
std/unicode/norm.tky | Mut | 2
std/unicode/utf8.tky | Mut | 5
std/url/url.tky | Mut | 15
std/uuid/hash.tky | Mut | 2
std/uuid/uuid.tky | @random.Random, Mut | 11
std/uuid/uuid_unicode_varint_conformance_test.tky | Async, Fs, Mut, Test | 1
std/varint/leb128.tky | Mut | 1
std/varint/stream_codec.tky | Mut | 4
std/vscode/lsp_vscode_conformance_test.tky | Fs, Test | 0
std/vscode/mock_layers.tky | Async, Mut | 0
std/vscode/scope.tky | Async, Mut | 0
std/wasm/wasm.tky | Async, Mut | 0
std/xml/parser.tky | Mut | 6
std/xml/query_emit.tky | Mut | 28
std/xml/xml_test.tky | Mut | 0
std/yaml/emit.tky | Mut | 12
std/yaml/parser.tky | Mut | 10
std/yaml/types.tky | Mut | 2
std/yaml/yaml_coverage_test.tky | Mut, Test | 1
std/yaml/yaml_xml_conformance_test.tky | Fs, Mut, Test | 3
