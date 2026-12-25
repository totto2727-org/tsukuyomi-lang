export interface IslandState {
  release(): void;
}
export interface DomOpBatch {
  fields: [{ data: BigInt64Array; release(): void }, string[], bigint];
}
export interface IslandClient {
  module: TkyModule;
  state: unknown;
  apply(batch: DomOpBatch): void;
  dispatch(slot: string, type: string, value: string): Promise<void>;
  idle(): Promise<void>;
  refresh(): Promise<void>;
  dispose(): Promise<void>;
}
export function mount(root: HTMLElement, context?: unknown): Promise<IslandClient>;
export function hydrate(root: HTMLElement, context?: unknown): Promise<IslandClient>;
