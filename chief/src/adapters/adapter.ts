import type { KnifeTabInfo, ObservedThread, RuntimeKind } from "../types.js";

export interface AdapterObserveContext {
  knifeTabs: KnifeTabInfo[];
  knifeConnected: boolean;
  now: number;
  readTabScreen: (tabId: number) => Promise<string | null>;
}

export interface RuntimeAdapter {
  readonly nodeId: string;
  readonly runtime: RuntimeKind;
  observe(ctx: AdapterObserveContext): Promise<ObservedThread[]>;
}
