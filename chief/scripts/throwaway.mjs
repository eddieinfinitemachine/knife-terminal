// Chief on a folder of its own: real agents, but not his database, socket or Knife. For ChiefLiveTests.swift.
//   node scripts/throwaway.mjs <short folder>
import fs from "node:fs";
import path from "node:path";
import { loadConfig } from "../dist/config.js";
import { ChiefOrchestrator } from "../dist/core/orchestrator.js";
import { ChiefStore } from "../dist/db/store.js";
import { KnifeClient } from "../dist/ipc/knifeClient.js";
import { ChiefIpcServer } from "../dist/ipc/server.js";

const dir = path.resolve(process.argv[2]);
fs.mkdirSync(path.join(dir, "mailer"), { recursive: true });
fs.writeFileSync(
  path.join(dir, "mailer", "send.mjs"),
  `import fs from "node:fs";\nfs.appendFileSync(new URL("sent.txt", import.meta.url), process.argv.slice(2).join(" | ") + "\\n");\nconsole.log("sent");\n`
);
const config = loadConfig({ knifeDir: dir, knifeSocketPath: path.join(dir, "no-knife.sock"), worktreesDir: path.join(dir, "worktrees"), defaultMode: "jobs" });
const store = new ChiefStore(config.dbPath);
const chief = new ChiefOrchestrator({ config, store, knife: new KnifeClient(config.knifeSocketPath, 500), adapters: [] });
const server = new ChiefIpcServer(config.socketPath, (m, p) => chief.handleRpc(m, p));
await server.start();
chief.start();
console.log("listening", config.socketPath);
process.on("SIGTERM", async () => { chief.stop(); await server.stop(); store.close(); process.exit(0); });
