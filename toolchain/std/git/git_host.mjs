// Target wasm-jspi host module for std/git (`tky_git`).
// Delegates requests to `globalThis.__tkyGitHost(request)` when provided,
// otherwise fails closed with a structured `host_unavailable` JSON envelope.

function errorEnvelope(kind, message) {
  return JSON.stringify({ ok: false, kind, message: String(message ?? kind) })
}

function hostUnavailableEnvelope() {
  return errorEnvelope(
    'host_unavailable',
    'wasm-jspi target delegates @git operations to globalThis.__tkyGitHost (not configured)',
  )
}

export function createJsHost(host) {
  async function runDispatch(rawReq) {
    if (typeof globalThis.__tkyGitHost !== 'function') {
      return hostUnavailableEnvelope()
    }
    try {
      const parsed = JSON.parse(rawReq)
      const res = await globalThis.__tkyGitHost(parsed)
      if (typeof res === 'string') return res
      if (res && typeof res === 'object') return JSON.stringify(res)
      return errorEnvelope('io', 'invalid response from __tkyGitHost')
    } catch (err) {
      return errorEnvelope('io', err instanceof Error ? err.message : String(err))
    }
  }

  return {
    dispatch: new WebAssembly.Suspending(async (_ctx, reqPtr) => {
      const rawReq = host.readString(reqPtr)
      const res = await runDispatch(rawReq)
      return host.allocString(res)
    }),
  }
}
