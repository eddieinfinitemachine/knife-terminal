import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { buildClaudeEnv, buildFinderSafePath, loadClaudeAccounts, loadConfig } from "../config.js";

describe("config & claude account env", () => {
  it("augments Finder stripped PATH with ~/.local/bin and /opt/homebrew/bin", () => {
    const p = buildFinderSafePath("/usr/bin:/bin", "/Users/tester");
    expect(p.split(":")).toContain("/Users/tester/.local/bin");
    expect(p.split(":")).toContain("/opt/homebrew/bin");
    expect(p.split(":")).toContain("/usr/bin");
  });

  it("loads claude-accounts.json preserving null config_dir for Account 1", () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-cfg-"));
    const knifeDir = path.join(tmp, ".knife");
    fs.mkdirSync(knifeDir, { recursive: true });
    fs.writeFileSync(
      path.join(knifeDir, "claude-accounts.json"),
      JSON.stringify({
        accounts: [
          { id: "main", label: "Account 1", config_dir: null },
          { id: "worker", label: "Account 2", config_dir: "~/.claude-worker" },
        ],
      })
    );

    const accounts = loadClaudeAccounts(knifeDir, tmp);
    expect(accounts).toHaveLength(2);
    expect(accounts[0].configDir).toBeNull();
    expect(accounts[0].sessionsRoot).toBe(path.join(tmp, ".claude"));
    expect(accounts[1].configDir).toBe(path.join(tmp, ".claude-worker"));
    expect(accounts[1].sessionsRoot).toBe(path.join(tmp, ".claude-worker"));
  });

  it("unsets CLAUDE_CONFIG_DIR when configDir is null and sets it otherwise", () => {
    const env1 = buildClaudeEnv(null, "/usr/bin", { CLAUDE_CONFIG_DIR: "/stale" });
    expect("CLAUDE_CONFIG_DIR" in env1).toBe(false);

    const env2 = buildClaudeEnv("/Users/eddie/.claude-worker", "/usr/bin", {});
    expect(env2.CLAUDE_CONFIG_DIR).toBe("/Users/eddie/.claude-worker");
  });

  it("defaults to shadow mode, Gemini Neon brain model, and ~/.knife paths", () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-def-"));
    const cfg = loadConfig({ homeDir: tmp });
    expect(cfg.defaultMode).toBe("shadow");
    expect(cfg.agyModel).toBe("gemini-4-neon-high");
    expect(cfg.dbPath).toBe(path.join(tmp, ".knife", "chief.sqlite"));
    expect(cfg.socketPath).toBe(path.join(tmp, ".knife", "chief.sock"));
    expect(cfg.maxConcurrentSpawned).toBe(4);
    expect(cfg.focusCooldownMs).toBe(180_000);

    // Supports overriding agyModel from ~/.knife/chief.json
    fs.mkdirSync(path.join(tmp, ".knife"), { recursive: true });
    fs.writeFileSync(
      path.join(tmp, ".knife", "chief.json"),
      JSON.stringify({ agyModel: "gemini-4-neon-xhigh" })
    );
    const overridden = loadConfig({ homeDir: tmp });
    expect(overridden.agyModel).toBe("gemini-4-neon-xhigh");
  });
});
