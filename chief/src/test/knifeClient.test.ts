import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { KnifeClient } from "../ipc/knifeClient.js";

describe("KnifeClient", () => {
  let server: net.Server | null = null;
  let sockPath = "";

  afterEach(async () => {
    if (server) {
      await new Promise<void>((resolve) => server!.close(() => resolve()));
      server = null;
    }
    if (sockPath) {
      try {
        fs.unlinkSync(sockPath);
      } catch {
        // ignore
      }
    }
  });

  it("communicates with Knife's half-close AF_UNIX protocol", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-knife-"));
    sockPath = path.join(tmp, "knife.sock");
    const received: string[] = [];

    server = net.createServer((conn) => {
      let data = "";
      conn.setEncoding("utf8");
      conn.on("data", (c) => (data += c));
      conn.on("end", () => {
        received.push(data);
        if (data === "tab list") {
          conn.end(
            JSON.stringify([
              {
                id: 7,
                title: "demo",
                cwd: "/tmp/demo",
                shellPid: 1234,
                sessionId: "sess-abc",
                agyConversation: null,
                transcriptPath: null,
                agents: ["claude"],
                status: "working",
                working: true,
                attention: false,
                needsYou: false,
                askPending: false,
                limited: false,
                focused: true,
                activity: "Bash · npm test",
                lastActivityMs: 1_700_000_000_000,
              },
            ])
          );
        } else if (data === "tab focused") {
          conn.end(JSON.stringify({ tabId: 7, appActive: true }));
        } else if (data.startsWith("tab open-agent ")) {
          conn.end("99");
        } else {
          conn.end("ok");
        }
      });
    });

    await new Promise<void>((resolve) => server!.listen(sockPath, resolve));
    const client = new KnifeClient(sockPath);

    const list = await client.listTabs();
    expect(list.connected).toBe(true);
    expect(list.tabs).toHaveLength(1);
    expect(list.tabs[0].sessionId).toBe("sess-abc");

    const focused = await client.getFocused();
    expect(focused).toEqual({ tabId: 7, appActive: true });

    const opened = await client.openAgent({ runtime: "claude", dir: "/tmp/my repo with spaces" });
    expect(opened).toBe(99);
    expect(received.some((r) => r.includes("/tmp/my repo with spaces"))).toBe(true);
  });

  it("returns connected=false cleanly when Knife socket is missing", async () => {
    const client = new KnifeClient("/tmp/does-not-exist-knife-chief.sock", 200);
    const list = await client.listTabs();
    expect(list.connected).toBe(false);
    expect(list.tabs).toEqual([]);
  });
});
