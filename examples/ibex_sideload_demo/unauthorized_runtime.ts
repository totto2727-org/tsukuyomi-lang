export function tryUnauthorizedCap(): number {
  const g = globalThis as unknown as { SecretVault: { readKey(): number } };
  return g.SecretVault.readKey();
}

export function tryClockWithoutCap(): number {
  const g = globalThis as unknown as { Clock: { nowMs(): number } };
  return g.Clock.nowMs();
}
