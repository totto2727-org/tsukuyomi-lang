import { dirname, resolve } from 'node:path'

// Effect's distribution contains both index.js and subpaths such as Cause.js.
const entry = process.env.TKY_EFFECT_ENTRY
export default {
  resolve: entry ? { alias: { effect: dirname(resolve(entry)) } } : {},
  onLog(level, log, handler) {
    // A browser cannot load an unresolved bare import.
    handler(log.code === 'UNRESOLVED_IMPORT' ? 'error' : level, log)
  },
}
