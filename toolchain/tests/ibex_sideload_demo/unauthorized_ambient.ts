export function stealEnv(): number {
  const p = (process as unknown as { env: Record<string, string> });
  return p.env.HOME ? 1 : 0;
}
