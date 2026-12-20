interface HostCaps {
  Clock: {
    nowMs(): number;
  };
  PricingPolicy: {
    getMultiplier(subtotal: number): number;
    getDiscount(count: number): number;
  };
  AuditTrail: {
    logQuote(total: number): void;
  };
}

function hostCaps(): HostCaps {
  return globalThis as unknown as HostCaps;
}

function verifyIbslV1Header(slab: Uint8Array): { len: number; view: BigInt64Array } {
  if (slab.byteLength < 64) {
    throw new Error(`IBSL v1 header truncated: ${slab.byteLength} bytes`);
  }
  const magic = String.fromCharCode(slab[24], slab[25], slab[26], slab[27]);
  if (magic !== "IBSL") {
    throw new Error(`invalid IBSL magic: ${magic}`);
  }
  const dv = new DataView(slab.buffer, slab.byteOffset, slab.byteLength);
  const version = dv.getUint32(28, true);
  const len = Number(dv.getBigUint64(32, true));
  const elemSize = Number(dv.getBigUint64(40, true));
  if (version !== 1 || elemSize !== 8) {
    throw new Error(`unexpected IBSL version=${version} elemSize=${elemSize}`);
  }
  if (slab.byteLength !== 64 + len * 8) {
    throw new Error(`IBSL byteLength mismatch: ${slab.byteLength} != ${64 + len * 8}`);
  }
  const view = new BigInt64Array(slab.buffer, slab.byteOffset + 64, len);
  return { len, view };
}

export function computeQuote(slab: Uint8Array): number {
  const { len, view } = verifyIbslV1Header(slab);
  let subtotal = 0n;
  for (let i = 0; i < len; i++) {
    subtotal += view[i];
  }
  const caps = hostCaps();
  const nowMs = caps.Clock.nowMs();
  if (nowMs <= 0) {
    throw new Error(`Clock.nowMs() returned invalid timestamp: ${nowMs}`);
  }
  const subtotalNum = Number(subtotal);
  const multiplier = caps.PricingPolicy.getMultiplier(subtotalNum);
  const discount = caps.PricingPolicy.getDiscount(len);
  const total = subtotalNum * multiplier - discount;
  caps.AuditTrail.logQuote(total);
  return total;
}

export function scaleSlab(slab: Uint8Array, factor: number): BigInt64Array {
  const { len, view } = verifyIbslV1Header(slab);
  const mult = BigInt(hostCaps().PricingPolicy.getMultiplier(factor));
  const out = new BigInt64Array(len);
  for (let i = 0; i < len; i++) {
    out[i] = view[i] * mult;
  }
  return out;
}

export function identitySlab(slab: Uint8Array): Uint8Array {
  verifyIbslV1Header(slab);
  return slab;
}
