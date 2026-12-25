import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { ChiefConfig, ClaudeAccountConfig, OperatingMode } from "./types.js";

export function expandTilde(p: string, homeDir = os.homedir()): string {
  if (p === "~") return homeDir;
  if (p.startsWith("~/")) return path.join(homeDir, p.slice(2));
  return p;
}

export function buildFinderSafePath(currentPath: string | undefined, homeDir = os.homedir()): string {
  const required = [
    path.join(homeDir, ".local", "bin"),
    path.join(homeDir, "bin"),
    "/opt/homebrew/bin",
    "/opt/homebrew/sbin",
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
  ];
  const existing = (currentPath ?? "").split(":").filter(Boolean);
  const seen = new Set<string>();
  const out: string[] = [];
  for (const entry of [...required, ...existing]) {
    if (!seen.has(entry)) {
      seen.add(entry);
      out.push(entry);
    }
  }
  return out.join(":");
}

export function loadClaudeAccounts(knifeDir: string, homeDir = os.homedir()): ClaudeAccountConfig[] {
  const accountsFile = path.join(knifeDir, "claude-accounts.json");
  const defaultClaudeDir = path.join(homeDir, ".claude");
  try {
    const raw = JSON.parse(fs.readFileSync(accountsFile, "utf8")) as {
      accounts?: Array<{ id?: string; label?: string; config_dir?: string | null }>;
    };
    if (Array.isArray(raw.accounts) && raw.accounts.length > 0) {
      return raw.accounts.map((a, idx) => {
        const configDir = a.config_dir ? expandTilde(a.config_dir, homeDir) : null;
        return {
          id: a.id || `account-${idx + 1}`,
          label: a.label || `Account ${idx + 1}`,
          configDir,
          sessionsRoot: configDir ?? defaultClaudeDir,
        };
      });
    }
  } catch {
    // Fall back to default single account if file missing or malformed
  }
  return [
    {
      id: "main",
      label: "Account 1",
      configDir: null,
      sessionsRoot: defaultClaudeDir,
    },
  ];
}

export function parseMode(raw: unknown): OperatingMode | null {
  return raw === "live" || raw === "jobs" || raw === "shadow" ? raw : null;
}

export function loadConfig(overrides: Partial<ChiefConfig> = {}): ChiefConfig {
  const homeDir = overrides.homeDir ?? os.homedir();
  const knifeDir = overrides.knifeDir ?? path.join(homeDir, ".knife");
  const configFile = path.join(knifeDir, "chief.json");

  let fileOverrides: Record<string, unknown> = {};
  try {
    fileOverrides = JSON.parse(fs.readFileSync(configFile, "utf8")) as Record<string, unknown>;
  } catch {
    // Optional user config file
  }

  const defaultMode: OperatingMode =
    [overrides.defaultMode, fileOverrides.defaultMode].map(parseMode).find((m) => m !== null && m !== "shadow") ??
    "shadow";

  return {
    homeDir,
    knifeDir,
    dbPath: overrides.dbPath ?? path.join(knifeDir, "chief.sqlite"),
    socketPath: overrides.socketPath ?? path.join(knifeDir, "chief.sock"),
    knifeSocketPath:
      overrides.knifeSocketPath ??
      process.env.KNIFE_SOCK ??
      path.join(homeDir, ".knife-terminal.sock"),
    worktreesDir: overrides.worktreesDir ?? path.join(homeDir, "Code", ".worktrees"),
    pollIntervalMs:
      overrides.pollIntervalMs ??
      (typeof fileOverrides.pollIntervalMs === "number" ? fileOverrides.pollIntervalMs : 2500),
    focusCooldownMs:
      overrides.focusCooldownMs ??
      (typeof fileOverrides.focusCooldownMs === "number" ? fileOverrides.focusCooldownMs : 180_000),
    stallThresholdMs:
      overrides.stallThresholdMs ??
      (typeof fileOverrides.stallThresholdMs === "number" ? fileOverrides.stallThresholdMs : 90_000),
    maxConcurrentSpawned:
      overrides.maxConcurrentSpawned ??
      (typeof fileOverrides.maxConcurrentSpawned === "number" ? fileOverrides.maxConcurrentSpawned : 4),
    maxBrainCallsPerHour:
      overrides.maxBrainCallsPerHour ??
      (typeof fileOverrides.maxBrainCallsPerHour === "number" ? fileOverrides.maxBrainCallsPerHour : 60),
    defaultMode,
    agyModel:
      overrides.agyModel ??
      (typeof fileOverrides.agyModel === "string" && fileOverrides.agyModel.trim()
        ? fileOverrides.agyModel.trim()
        : "gemini-4-neon-high"),
    claudeAccounts: overrides.claudeAccounts ?? loadClaudeAccounts(knifeDir, homeDir),
    agyDbPath:
      overrides.agyDbPath ?? path.join(homeDir, ".gemini", "antigravity-cli", "conversation_summaries.db"),
    agyPresenceDir:
      overrides.agyPresenceDir ?? path.join(homeDir, ".gemini", "antigravity-cli", "presence"),
    agyBrainDir: overrides.agyBrainDir ?? path.join(homeDir, ".gemini", "antigravity-cli", "brain"),
    codexDir: overrides.codexDir ?? path.join(homeDir, ".codex"),
    augmentedPath: overrides.augmentedPath ?? buildFinderSafePath(process.env.PATH, homeDir),
  };
}

/**
 * Builds an environment object for invoking `claude` for a specific account.
 * CRITICAL: Account 1 (`configDir === null`) MUST have CLAUDE_CONFIG_DIR deleted,
 * never set to `~/.claude`, so Claude reads `~/.claude.json` (matching clauto.py).
 */
export function buildClaudeEnv(
  configDir: string | null,
  augmentedPath: string,
  baseEnv: NodeJS.ProcessEnv = process.env
): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = { ...baseEnv, PATH: augmentedPath };
  if (configDir === null) {
    delete env.CLAUDE_CONFIG_DIR;
  } else {
    env.CLAUDE_CONFIG_DIR = configDir;
  }
  return env;
}
