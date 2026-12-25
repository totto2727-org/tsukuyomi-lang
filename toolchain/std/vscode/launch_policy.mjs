import { isAbsolute } from 'node:path'

export function trustedSetting(cfg, key) {
  const value = cfg?.inspect?.(key)?.globalValue
  return typeof value === 'string' && isAbsolute(value) ? value : undefined
}

export function serverLaunch(spec, cfg, envSource) {
  const command = trustedSetting(cfg, 'tkyPath') ?? (isAbsolute(envSource.TKY_BIN ?? '') ? envSource.TKY_BIN : 'tky')
  if (spec.command !== command) throw new Error('Unexpected language server executable')
  if (spec.args?.length !== 1 || spec.args[0] !== 'lsp') throw new Error('Unexpected language server arguments')
  const stdDir = trustedSetting(cfg, 'stdDir')
  const env = { ...envSource }
  if (stdDir) env.TKY_STD_DIR = stdDir
  return { command, env }
}
