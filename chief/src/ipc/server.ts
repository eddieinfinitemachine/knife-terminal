import fs from "node:fs";
import net from "node:net";
import path from "node:path";
import type { ChiefSnapshot } from "../types.js";

export interface RpcRequest {
  id?: string | number | null;
  method: string;
  params?: Record<string, unknown>;
}

export interface RpcResponse {
  id: string | number | null;
  result?: unknown;
  error?: { code: number; message: string };
}

export type RpcHandler = (method: string, params: Record<string, unknown>) => Promise<unknown>;

export class ChiefIpcServer {
  readonly socketPath: string;
  private server: net.Server | null = null;
  private subscribers = new Set<net.Socket>();
  private readonly handler: RpcHandler;

  constructor(socketPath: string, handler: RpcHandler) {
    this.socketPath = socketPath;
    this.handler = handler;
  }

  async start(): Promise<void> {
    fs.mkdirSync(path.dirname(this.socketPath), { recursive: true });
    try {
      fs.unlinkSync(this.socketPath);
    } catch {
      // No stale socket
    }

    await new Promise<void>((resolve, reject) => {
      const srv = net.createServer((sock) => this.handleConnection(sock));
      this.server = srv;
      srv.on("error", reject);
      srv.listen(this.socketPath, () => {
        try {
          fs.chmodSync(this.socketPath, 0o600);
        } catch {
          // Best-effort permission tightening
        }
        resolve();
      });
    });
  }

  async stop(): Promise<void> {
    for (const sock of this.subscribers) {
      sock.destroy();
    }
    this.subscribers.clear();
    if (this.server) {
      await new Promise<void>((resolve) => this.server!.close(() => resolve()));
      this.server = null;
    }
    try {
      fs.unlinkSync(this.socketPath);
    } catch {
      // Already cleaned
    }
  }

  broadcastSnapshot(snapshot: ChiefSnapshot): void {
    if (this.subscribers.size === 0) return;
    const line = JSON.stringify({ event: "state.patch", data: snapshot }) + "\n";
    for (const sock of [...this.subscribers]) {
      if (sock.destroyed || !sock.writable) {
        this.subscribers.delete(sock);
        continue;
      }
      sock.write(line);
    }
  }

  private handleConnection(sock: net.Socket): void {
    let buf = "";
    sock.setEncoding("utf8");

    sock.on("data", (chunk: string) => {
      buf += chunk;
      let idx = buf.indexOf("\n");
      while (idx !== -1) {
        const line = buf.slice(0, idx).trim();
        buf = buf.slice(idx + 1);
        if (line) {
          void this.dispatchLine(sock, line);
        }
        idx = buf.indexOf("\n");
      }
    });

    sock.on("close", () => {
      this.subscribers.delete(sock);
    });
    sock.on("error", () => {
      this.subscribers.delete(sock);
    });
  }

  private async dispatchLine(sock: net.Socket, line: string): Promise<void> {
    let req: RpcRequest;
    try {
      req = JSON.parse(line) as RpcRequest;
    } catch {
      this.writeJson(sock, { id: null, error: { code: -32700, message: "Parse error" } });
      return;
    }

    const reqId = req.id ?? null;
    if (typeof req.method !== "string" || !req.method) {
      this.writeJson(sock, { id: reqId, error: { code: -32600, message: "Invalid request" } });
      return;
    }

    if (req.method === "subscribe") {
      this.subscribers.add(sock);
      try {
        const snap = await this.handler("snapshot", {});
        this.writeJson(sock, { id: reqId, result: { subscribed: true, snapshot: snap } });
      } catch (err: unknown) {
        this.writeJson(sock, {
          id: reqId,
          error: { code: -32000, message: err instanceof Error ? err.message : String(err) },
        });
      }
      return;
    }

    try {
      const result = await this.handler(req.method, req.params ?? {});
      // Notifications (id omitted/undefined) don't require a response if client closed
      if (req.id !== undefined) {
        this.writeJson(sock, { id: reqId, result });
      }
    } catch (err: unknown) {
      if (req.id !== undefined) {
        this.writeJson(sock, {
          id: reqId,
          error: { code: -32000, message: err instanceof Error ? err.message : String(err) },
        });
      }
    }
  }

  private writeJson(sock: net.Socket, payload: RpcResponse): void {
    if (!sock.destroyed && sock.writable) {
      sock.write(JSON.stringify(payload) + "\n");
    }
  }
}
