import net from "node:net";
import type { KnifeTabInfo, RuntimeKind } from "../types.js";

export interface KnifeFocusedInfo {
  tabId: number | null;
  appActive: boolean;
}

export interface KnifeOpenAgentParams {
  runtime: RuntimeKind;
  dir: string;
  resumeId?: string;
  claudeConfigDir?: string | null;
  activate?: boolean;
}

export class KnifeClient {
  readonly socketPath: string;
  readonly timeoutMs: number;

  constructor(socketPath: string, timeoutMs = 2000) {
    this.socketPath = socketPath;
    this.timeoutMs = timeoutMs;
  }

  /**
   * Sends a single command over Knife's AF_UNIX socket using half-close EOF
   * (matching `knife-job.sh` `sock()`).
   */
  sendRaw(command: string): Promise<string> {
    return new Promise((resolve, reject) => {
      const sock = net.createConnection({ path: this.socketPath });
      const chunks: Buffer[] = [];
      let settled = false;

      const timer = setTimeout(() => {
        if (!settled) {
          settled = true;
          sock.destroy();
          reject(new Error(`Knife socket timeout after ${this.timeoutMs}ms`));
        }
      }, this.timeoutMs);

      sock.on("connect", () => {
        sock.write(command);
        sock.end(); // Half-close write side so Knife returns reply and closes
      });

      sock.on("data", (chunk) => chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)));

      sock.on("end", () => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          resolve(Buffer.concat(chunks).toString("utf8"));
        }
      });

      sock.on("error", (err) => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          reject(err);
        }
      });
    });
  }

  async listTabs(): Promise<{ connected: boolean; tabs: KnifeTabInfo[] }> {
    try {
      const raw = (await this.sendRaw("tab list")).trim();
      if (!raw || raw.startsWith("error:")) {
        return { connected: false, tabs: [] };
      }
      const parsed = JSON.parse(raw) as KnifeTabInfo[];
      return { connected: true, tabs: Array.isArray(parsed) ? parsed : [] };
    } catch {
      return { connected: false, tabs: [] };
    }
  }

  async getFocused(): Promise<KnifeFocusedInfo | null> {
    try {
      const raw = (await this.sendRaw("tab focused")).trim();
      if (!raw || raw.startsWith("error:")) return null;
      const parsed = JSON.parse(raw) as { tabId?: number | null; appActive?: boolean };
      return {
        tabId: typeof parsed.tabId === "number" ? parsed.tabId : null,
        appActive: Boolean(parsed.appActive),
      };
    } catch {
      return null;
    }
  }

  async readTab(tabId: number): Promise<string | null> {
    try {
      const raw = await this.sendRaw(`tab read ${tabId}`);
      if (raw.startsWith("error:")) return null;
      return raw;
    } catch {
      return null;
    }
  }

  async focusTab(tabId: number): Promise<boolean> {
    try {
      const raw = (await this.sendRaw(`tab focus ${tabId}`)).trim();
      return raw === "ok";
    } catch {
      return false;
    }
  }

  async typeTab(tabId: number, text: string): Promise<boolean> {
    const clean = text.replace(/\r?\n/g, " ");
    const raw = (await this.sendRaw(`tab type ${tabId} ${clean}`)).trim();
    return raw === "ok";
  }

  async keyTab(tabId: number, keys: string): Promise<boolean> {
    const raw = (await this.sendRaw(`tab key ${tabId} ${keys}`)).trim();
    return raw === "ok";
  }

  async openAgent(params: KnifeOpenAgentParams): Promise<number | null> {
    const payload = JSON.stringify(params);
    const raw = (await this.sendRaw(`tab open-agent ${payload}`)).trim();
    const id = Number.parseInt(raw, 10);
    return Number.isFinite(id) ? id : null;
  }

  async closeTab(tabId: number): Promise<boolean> {
    try {
      const raw = (await this.sendRaw(`tab close ${tabId}`)).trim();
      return raw === "ok";
    } catch {
      return false;
    }
  }
}
