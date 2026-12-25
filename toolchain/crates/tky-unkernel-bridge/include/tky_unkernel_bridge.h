#ifndef TKY_UNKERNEL_BRIDGE_H
#define TKY_UNKERNEL_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Thin C11 ABI bridge to `unkernel-rs` for Tsukuyomi / Sandbox VM.
 *
 * Ownership contract for all functions returning `const char*`:
 *   - Returned pointers reference a thread-local NUL-terminated UTF-8 JSON buffer
 *     owned by the bridge.
 *   - Callers must NOT free returned pointers.
 *   - The buffer is overwritten on the next bridge call on the same thread.
 *   - Any interior NUL byte in a formatted message is replaced with an ASCII space.
 *
 * Handle IDs (`snapshot_id`, `vm_id`) are monotonically increasing positive 64-bit
 * integers scoped to the current process.
 */

/**
 * Return runtime version and host platform metadata for cache keying in `.tky`.
 *
 * Output JSON:
 *   {"ok":true,"unkernelVersion":"...","arch":"...","os":"..."}
 *   or {"ok":false,"error":"..."}
 */
const char* tky_unkernel_runtime_info(void);

/**
 * Boot a VM from `distroFile`, wait for readiness (`id -u`), capture a live RAM
 * snapshot, shut down the warmup VM, and register the snapshot handle.
 *
 * Input JSON:
 *   {
 *     "distroFile": string,
 *     "unkernelCacheDir"?: string,
 *     "memoryMib"?: uint32,
 *     "cpus"?: uint32,
 *     "defaultUser"?: string,
 *     "defaultHome"?: string,
 *     "offline"?: bool
 *   }
 *
 * Output JSON: {"ok":true,"snapshotId":1,"savedBytes":12345}
 *   or {"ok":false,"error":"..."}
 */
const char* tky_unkernel_snapshot_create(const char* req_json);

/**
 * Save a registered RAM snapshot to a gzip-compressed `.ukram` file at `path`.
 *
 * Output JSON: {"ok":true} or {"ok":false,"error":"..."}
 */
const char* tky_unkernel_snapshot_save(int64_t snapshot_id, const char* path);

/**
 * Load a `.ukram` RAM snapshot from disk and register it.
 *
 * Input JSON:
 *   {
 *     "snapshotPath": string,
 *     "distroFile"?: string,
 *     "memoryMib"?: uint32,
 *     "cpus"?: uint32,
 *     "defaultUser"?: string,
 *     "defaultHome"?: string,
 *     "offline"?: bool,
 *     "unkernelCacheDir"?: string
 *   }
 *
 * Output JSON: {"ok":true,"snapshotId":1,"savedBytes":12345}
 *   or {"ok":false,"error":"..."}
 */
const char* tky_unkernel_snapshot_load(const char* req_json);

/**
 * Remove a registered RAM snapshot handle from the registry. Returns 0.
 */
int64_t tky_unkernel_snapshot_free(int64_t snapshot_id);

/**
 * Restore a fresh isolated VM from a registered RAM snapshot and register it.
 *
 * Output JSON: {"ok":true,"vmId":1,"restoreMs":25}
 *   or {"ok":false,"error":"..."}
 */
const char* tky_unkernel_vm_clone(int64_t snapshot_id);

/**
 * Execute argv inside a registered VM without an implicit shell.
 *
 * Input JSON:
 *   {
 *     "args": [string, ...],
 *     "env"?: { "KEY": "VALUE", ... },
 *     "envEntries"?: [ "KEY=VALUE", ... ],
 *     "cwd"?: string,
 *     "user"?: string,
 *     "stdinBase64"?: string,
 *     "timeoutMs"?: uint64
 *   }
 *
 * `env` entries are applied before `envEntries` when both are supplied.
 * If the guest exits due to a signal without an exit code, `exitCode` is set
 * to `128 + signal`.
 *
 * Output JSON:
 *   {"ok":true,"exitCode":0,"signal":null,"stdoutBase64":"...","stderrBase64":"..."}
 *   or {"ok":false,"error":"..."}
 */
const char* tky_unkernel_vm_exec(int64_t vm_id, const char* req_json);

/**
 * Remove a registered VM handle from the registry and shut down the VM. Returns 0.
 */
int64_t tky_unkernel_vm_destroy(int64_t vm_id);

#ifdef __cplusplus
}
#endif

#endif /* TKY_UNKERNEL_BRIDGE_H */
