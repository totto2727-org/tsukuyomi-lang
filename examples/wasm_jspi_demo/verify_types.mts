// Run after tky build --target wasm-jspi --emit-js examples/wasm_jspi_demo
// tsc --strict --noEmit --module nodenext --target esnext examples/wasm_jspi_demo/verify_types.mts
import type { Effect, Option, Result } from 'effect'

import { loadModule, loadModuleSync } from './_build/wasm/wasm_jspi_demo.mjs'
import type { AuditLog, LoadError, RiskRejectedError, TkyModule } from './_build/wasm/wasm_jspi_demo.mjs'

declare function expectType<T>(value: T): void
declare const mod: TkyModule
declare const bytes: Uint8Array
declare const compiled: WebAssembly.Module
declare const loadError: LoadError

expectType<'LoadError'>(loadError._tag)
expectType<'read' | 'compile' | 'link' | 'jspi' | 'host'>(loadError.stage)
// @ts-expect-error The original cause must be narrowed before use.
expectType<Error>(loadError.cause)
// @ts-expect-error Loader diagnostics are immutable to consumers.
loadError._tag = 'LoadError'
// @ts-expect-error The failure stage belongs to the loader.
loadError.stage = 'host'
// @ts-expect-error A caller cannot replace the original cause.
loadError.cause = undefined

expectType<Effect.Effect<TkyModule, LoadError>>(loadModule())
expectType<Effect.Effect<TkyModule, LoadError>>(loadModule(compiled))
expectType<Result.Result<TkyModule, LoadError>>(loadModuleSync(bytes))
expectType<Effect.Effect<void>>(mod.runMain())
expectType<bigint>(mod.invoke('compute_heavyFib', 7n))
expectType<Result.Result<bigint, RiskRejectedError>>(mod.invoke('nonNegative', 3n))
expectType<Result.Result<Result.Result<bigint, string>, RiskRejectedError>>(mod.invoke('checkedScore', 0n))
expectType<Effect.Effect<Option.Option<bigint>>>(mod.invoke('delayedScore', 1n))
expectType<Effect.Effect<bigint, RiskRejectedError, AuditLog>>(mod.invoke('compute_auditedRiskCheck', 5n))
// @ts-expect-error Only public binding names are callable.
mod.invoke('tky_entry_main')
// @ts-expect-error The selected function requires a bigint.
mod.invoke('compute_heavyFib', '7')
// @ts-expect-error The synchronous loader accepts only bytes.
loadModuleSync('demo.wasm')
// @ts-expect-error An Effect is not a Promise.
loadModule().then(() => {})
