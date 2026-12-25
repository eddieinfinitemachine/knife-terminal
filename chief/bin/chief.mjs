#!/usr/bin/env node
import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, "..");
const distCli = path.join(root, "dist", "cli.js");
const srcCli = path.join(root, "src", "cli.ts");

const args = fs.existsSync(distCli)
  ? [distCli, ...process.argv.slice(2)]
  : ["--experimental-strip-types", srcCli, ...process.argv.slice(2)];

const child = spawn(process.execPath, args, { stdio: "inherit" });
child.on("exit", (code, signal) => {
  if (signal) process.kill(process.pid, signal);
  process.exit(code ?? 0);
});
