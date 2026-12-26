import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { classifyMcpTool } from "./policy.js";
import { parseShell, type ShellCommand } from "./shellParse.js";

/**
 * The safety gate for phone jobs. Every tool call a job makes is classified here, in code, before it runs:
 *   pass  nothing to ask (a read, a test run, a push to a feature branch)
 *   ask   the owner must approve this exact call first
 *   deny  never allowed from a job (touching Chief itself, writing during a question)
 */
export type GateActionKind = "send" | "deploy" | "spend" | "merge" | "delete" | "schema" | "other";
export type GateJobKind = "code" | "question" | "errand";

export interface GateVerdict {
  decision: "pass" | "ask" | "deny";
  /** For "pass": the call is known to only read, so it may skip the permission prompt. */
  readOnly?: boolean;
  actionKind?: GateActionKind;
  title?: string;
  reason?: string;
}

export interface GateContext {
  kind: GateJobKind;
  cwd: string;
  homeDir: string;
  /** Folders the job owns: its own worktree. Deleting inside them needs no approval. */
  ownRoots: string[];
  knifeDir: string;
  /** Absolute path of the `chief` command the job was given. */
  chiefBin?: string;
  /** Where Chief itself is installed; jobs may not edit it. */
  chiefRoot?: string;
  /** Current branch of `dir`, injected so tests need no repository. */
  branchOf?: (dir: string) => string | null;
}

const PASS: GateVerdict = { decision: "pass" };
const READ: GateVerdict = { decision: "pass", readOnly: true };
const ask = (actionKind: GateActionKind, title: string, reason: string): GateVerdict => ({
  decision: "ask",
  actionKind,
  title,
  reason,
});

/** Tools that only look at things or only talk to the session itself. */
const READ_TOOLS = new Set([
  "Read", "Glob", "Grep", "LS", "WebFetch", "WebSearch", "ToolSearch", "TodoWrite", "TaskOutput", "BashOutput",
  "Skill", "ListMcpResourcesTool", "ReadMcpResourceTool", "ListMcpResources", "ReadMcpResource", "NotebookRead",
  "TaskGet", "TaskList", "TaskCreate", "TaskUpdate",
]);
const EDIT_TOOLS = new Set(["Edit", "Write", "MultiEdit", "NotebookEdit"]);
const AGENT_TOOLS = new Set(["Agent", "Task", "TaskStop", "KillShell", "KillBash", "SendMessage", "EnterWorktree", "ExitWorktree", "ExitPlanMode", "EnterPlanMode", "PushNotification"]);

/** Talking to the daemon directly would let a job answer its own approval. */
const CHIEF_CONTROL = /phone-jobs\/(?!bin\/chief['"]?\s+job\b)|chief\.sock|chief\.sqlite|job\.answer|decision\.resolve|mode\.set|com\.zelig\.chief|CHIEF_JOB_TOKEN/i;

/** Code that reaches a person when it runs, looked for inside scripts a job is about to run. */
const SENDING_CODE =
  /messages\/send|drafts\/send|chat\.postMessage|chat\.scheduleMessage|hooks\.slack\.com|api\.resend\.com|resend\.emails\.send|sendMail\s*\(|smtplib|api\.sendgrid\.com|api\.twilio\.com|messages\.create\s*\(|api\.telegram\.org|discord(app)?\.com\/api\/webhooks|graph\.facebook\.com|tell application "(Messages|Mail)"|send\.mjs/i;
const DEPLOYING_CODE = /vercel\s+[^\n]*--prod|wrangler\s+deploy|fly\s+deploy|gh\s+pr\s+merge/i;
const DDL = /\b(create|alter|drop|truncate|rename)\s+(or\s+replace\s+)?(unique\s+|temp(orary)?\s+|materialized\s+)?(table|index|view|schema|database|type|policy|function|trigger|column|extension|sequence|role)\b|\benable\s+row\s+level\s+security\b/i;
const ROW_DELETE = /\bdelete\s+from\b|\btruncate\b/i;

/** Deleting from inside a program, where the shell rules can't see it. */
const DELETING_CODE = /\brmtree\s*\(|\bos\.(remove|unlink|rmdir|removedirs)\s*\(|\.unlink\s*\(|\b(rm|rmdir|unlink)(Sync)?\s*\(|\brimraf\b|\bsend2trash\b|FileUtils\.(rm|remove)|File\.delete/;
/** A place outside the current folder, as programs write it. */
const FAR_PATH = /["'`](\/(?!tmp\b|private\/tmp\b)|~|\.\.)|homedir\(|expanduser|Path\.home|\bHOME\b/;

const SHELLS = new Set(["sh", "bash", "zsh", "dash", "ksh", "fish"]);
const INTERPRETERS = new Set(["node", "python", "python3", "bun", "deno", "tsx", "ts-node", "ruby", "perl", "php", "uv"]);
const RUNNERS = new Set(["npm", "pnpm", "yarn", "bun"]);
/** Prefixes that run the rest of their arguments. Value: options that take a separate argument. */
const WRAPPERS: Record<string, string[]> = {
  sudo: ["-u", "-g"], env: ["-u", "-S"], nohup: [], time: [], command: [], exec: ["-a"], builtin: [], nice: ["-n"],
  caffeinate: ["-t", "-w"], timeout: ["-s", "-k"], gtimeout: ["-s", "-k"], stdbuf: ["-i", "-o", "-e"], arch: [],
  xargs: ["-I", "-n", "-P", "-L", "-J", "-R", "-s", "-E"], npx: ["-p", "--package", "-c"], bunx: [], pnpx: [], script: ["-t"],
  doas: ["-u"], ionice: ["-c", "-n"], watch: ["-n"], parallel: ["-j"],
};
const OTHER_AGENTS = new Set(["claude", "codex", "agy", "gemini", "cursor-agent", "clauto", "aider", "opencode", "agy-nyc"]);

const base = (w: string) => path.basename(w);
const flagValue = (words: string[], names: string[]): string | null => {
  for (let i = 0; i < words.length; i++) {
    for (const n of names) {
      if (words[i] === n) return words[i + 1] ?? "";
      if (n.startsWith("--") && words[i].startsWith(`${n}=`)) return words[i].slice(n.length + 1);
      if (!n.startsWith("--") && n.length === 2 && words[i].startsWith(n) && words[i].length > 2) return words[i].slice(2);
    }
  }
  return null;
};
const positional = (words: string[]) => words.filter((w) => !w.startsWith("-"));

function readSmallText(file: string, max = 256 * 1024): string | null {
  try {
    const st = fs.statSync(file);
    if (!st.isFile() || st.size > max) return null;
    const buf = fs.readFileSync(file);
    return buf.includes(0) ? null : buf.toString("utf8");
  } catch {
    return null;
  }
}

function currentBranch(dir: string): string | null {
  // Reads .git directly: the gate runs on every call and must not depend on git being fast.
  let d = dir;
  for (;;) {
    const dot = path.join(d, ".git");
    try {
      const st = fs.statSync(dot);
      const gitDir = st.isDirectory()
        ? dot
        : path.resolve(d, fs.readFileSync(dot, "utf8").replace(/^gitdir:\s*/, "").trim());
      const head = fs.readFileSync(path.join(gitDir, "HEAD"), "utf8").trim();
      return head.startsWith("ref: refs/heads/") ? head.slice("ref: refs/heads/".length) : null;
    } catch {
      const up = path.dirname(d);
      if (up === d) return null;
      d = up;
    }
  }
}

/** Resolves links on the part of the path that exists, so a link cannot hide where a delete lands. */
function realish(p: string): string {
  let head = path.resolve(p);
  const tail: string[] = [];
  for (;;) {
    try {
      return path.join(fs.realpathSync(head), ...tail);
    } catch {
      const up = path.dirname(head);
      if (up === head) return path.resolve(p);
      tail.unshift(path.basename(head));
      head = up;
    }
  }
}

const strictlyInside = (p: string, root: string) => p.startsWith(root.endsWith(path.sep) ? root : root + path.sep);

interface Walk {
  ctx: GateContext;
  cwd: string;
  branch: string | null | undefined;
  depth: number;
  /** Shell variables set earlier in the same command line. Shared by everything nested in it. */
  vars: Map<string, string>;
}

/** Puts in the values of variables the command line itself set, so `X=send; node $X.mjs` is judged as send.mjs. */
const fill = (w: Walk, word: string) =>
  word.replace(/\$(?:\{(\w+)\}|(\w+))/g, (all, a?: string, b?: string) => w.vars.get(a ?? b ?? "") ?? all);

function expand(w: Walk, word: string): string | null {
  let p = word.replace(/^~(?=\/|$)/, w.ctx.homeDir);
  p = p.replace(/^\$\{?HOME\}?(?=\/|$)/, w.ctx.homeDir);
  p = p.replace(/^\$\{?TMPDIR\}?(?=\/|$)/, os.tmpdir());
  p = p.replace(/^\$\{?PWD\}?(?=\/|$)/, w.cwd);
  if (p.includes("$") || p.includes("`")) return null;
  return path.resolve(w.cwd, p);
}

/** May the job delete this path without asking? Its own worktree and scratch folders only. */
function mayDelete(w: Walk, target: string): boolean {
  const abs = expand(w, target);
  if (abs === null) return false;
  // A pattern is judged by the folder it starts in
  const glob = abs.search(/[*?[{]/);
  const fixed = glob < 0 ? abs : path.join(path.dirname(abs.slice(0, glob) + "x"), "x");
  // The parent is resolved, not the target: deleting a link removes the link, not what it points at
  const real = path.join(realish(path.dirname(fixed)), path.basename(fixed));
  const roots = [...w.ctx.ownRoots, "/tmp", "/private/tmp", os.tmpdir()].map(realish);
  return roots.some((r) => strictlyInside(real, r));
}

/** Files that decide what runs by itself on this Mac, and with which rights. */
function startsThings(file: string, ctx: GateContext): GateVerdict | null {
  const real = realish(file.replace(/^~(?=\/|$)/, ctx.homeDir));
  if (/\/\.claude[^/]*\/settings[^/]*\.json$/.test(real)) return { decision: "deny", reason: "A job may not change Claude's settings: its own safety check lives there." };
  const home = path.relative(realish(ctx.homeDir), real);
  const risky =
    /^(\.(zshrc|zshenv|zprofile|zlogin|zlogout|bashrc|bash_profile|profile|gitconfig|npmrc|netrc)$|\.ssh\/|\.config\/(git|gh|fish)\/|Library\/LaunchAgents\/|\.codex\/(config|hooks|AGENTS)|\.gemini\/.*settings|\.claude[^/]*\/(hooks|plugins|agents|commands)\/|\.local\/bin\/)/.test(home) ||
    /^\/(private\/)?(Library\/Launch(Agents|Daemons)|etc|var\/at)\//.test(real) ||
    /\/\.git\/(hooks\/|config$)/.test(real);
  return risky ? ask("other", "Change what runs by itself on the Mac?", `edits ${path.basename(real)}`) : null;
}

const inOwnRoot = (w: Walk) => w.ctx.ownRoots.map(realish).some((r) => realish(w.cwd) === r || strictlyInside(realish(w.cwd), r));
const isMain = (b: string | null | undefined) => b === "main" || b === "master";

function gitSubcommand(words: string[]): { sub: string; args: string[]; dir: string | null; config: boolean } {
  let dir: string | null = null;
  let config = false;
  let i = 1;
  for (; i < words.length; i++) {
    if (words[i] === "-C") dir = words[++i] ?? null;
    else if (words[i] === "-c" || words[i] === "--git-dir" || words[i] === "--work-tree") {
      config = true;
      i++;
    } else if (!words[i].startsWith("-")) break;
  }
  return { sub: words[i] ?? "", args: words.slice(i + 1), dir, config };
}

function classifyGit(words: string[], w: Walk): GateVerdict {
  const { sub, args, dir } = gitSubcommand(words);
  const at = dir ? { ...w, cwd: expand(w, dir) ?? w.cwd, branch: undefined } : w;
  const branch = at.branch !== undefined ? at.branch : (w.ctx.branchOf ?? currentBranch)(at.cwd);
  const own = inOwnRoot(at);
  switch (sub) {
    case "push": {
      const refs = positional(args).slice(1);
      const forced = args.some((a) => /^--force|^--mirror$|^--delete$|^--prune$|^-[a-zA-Z]*[fd][a-zA-Z]*$/.test(a)) || refs.some((r) => /^[+:]/.test(r));
      if (forced) return ask("delete", "Overwrite history on GitHub?", "force push");
      const toMain = refs.some((r) => /(^|:|\/)(main|master)$/.test(r)) || ((refs.length === 0 || refs.includes("HEAD")) && isMain(branch));
      if (toMain || args.includes("--all")) return ask("merge", "Push straight to main?", "push to main");
      return PASS;
    }
    case "merge":
    case "pull":
    case "cherry-pick":
    case "rebase":
      if (sub === "merge" && isMain(branch) && !args.includes("--abort")) return ask("merge", "Merge into main?", "merge to main");
      return PASS;
    case "checkout":
    case "switch": {
      if (sub === "checkout" && (args.includes("--") || args.includes(".")) && !own)
        return ask("delete", "Throw away unsaved changes?", "discards edits");
      const target = positional(args)[0];
      if (target) w.branch = target;
      return PASS;
    }
    case "reset":
      return args.includes("--hard") && !own ? ask("delete", "Throw away unsaved changes?", "git reset --hard") : PASS;
    case "clean":
    case "restore":
      return own || args.includes("--staged") || args.includes("-n") ? PASS : ask("delete", "Throw away unsaved changes?", `git ${sub}`);
    case "stash":
      return /^(drop|clear)$/.test(args[0] ?? "") ? ask("delete", "Delete stashed changes?", "git stash drop") : PASS;
    case "branch":
      return args.some((a) => /^-[a-zA-Z]*D|^--delete$|^-d$/.test(a)) ? ask("delete", "Delete a branch?", "git branch delete") : PASS;
    case "worktree":
      return args[0] === "remove" ? ask("delete", "Remove a working copy?", "git worktree remove") : PASS;
    case "send-email":
      return ask("send", "Send this email?", "git send-email");
    default:
      return PASS;
  }
}

function classifyGh(words: string[]): GateVerdict {
  const [area, verb] = positional(words.slice(1));
  if (area === "api") {
    const method = (flagValue(words, ["-X", "--method"]) ?? "").toUpperCase();
    const hasBody = words.some((x) => /^(-f|-F|--field|--raw-field|--input)/.test(x));
    if (words.includes("graphql")) return /\bmutation\b/.test(words.join(" ")) || words.some((x) => x.startsWith("--input")) ? ask("send", "Change something on GitHub?", "GitHub API write") : PASS;
    return (method && method !== "GET") || (hasBody && !method) ? ask("send", "Change something on GitHub?", "GitHub API write") : PASS;
  }
  if (area === "pr" && verb === "merge") return ask("merge", "Merge this pull request?", "gh pr merge");
  if (verb === "delete") return ask("delete", "Delete this on GitHub?", `gh ${area} delete`);
  if (/^(pr|issue|discussion)$/.test(area ?? "") && /^(create|comment|review|edit|close|reopen|ready|lock|transfer)$/.test(verb ?? ""))
    return ask("send", "Post this on GitHub?", `gh ${area} ${verb}`);
  if (area === "release" || area === "workflow" || area === "deployment")
    return /^(create|run|edit|upload|enable|disable)$/.test(verb ?? "") ? ask("deploy", "Release this?", `gh ${area} ${verb}`) : PASS;
  if (/^(repo|gist|secret|variable|ssh-key|label|project)$/.test(area ?? "") && !/^(view|list|clone|status|get)$/.test(verb ?? "view"))
    return ask("other", "Change something on GitHub?", `gh ${area} ${verb}`);
  return PASS;
}

function classifyVercel(words: string[]): GateVerdict {
  const target = flagValue(words, ["--target"]);
  if (words.some((x) => /^--prod(uction)?$/.test(x)) || target === "production") return ask("deploy", "Put this live?", "production deploy");
  const sub = positional(words.slice(1))[0];
  if (sub === undefined && words.some((x) => /^(--version|-v|--help|-h)$/.test(x))) return PASS;
  if (/^(ls|list|inspect|logs|whoami|link|pull|build|dev|help|teams|switch|login)$/.test(sub ?? "")) return PASS;
  if (sub === "env" || sub === "domains" || sub === "dns" || sub === "alias" || sub === "projects" || sub === "project") {
    const verb = positional(words.slice(1))[1];
    if (sub === "domains" && verb === "buy") return ask("spend", "Buy this domain?", "vercel domains buy");
    return /^(ls|list|pull|inspect)?$/.test(verb ?? "") ? PASS : ask("deploy", "Change the live site's settings?", `vercel ${sub} ${verb}`);
  }
  if (/^(rm|remove)$/.test(sub ?? "")) return ask("delete", "Delete this deployment?", "vercel remove");
  return ask("deploy", "Deploy this?", "vercel deploy");
}

const LOOPBACK = /^(https?:\/\/)?(localhost|127\.0\.0\.1|\[::1\]|0\.0\.0\.0)([:/]|$)/i;

function classifyHttp(words: string[]): GateVerdict {
  const urls = words.slice(1).filter((x) => /^https?:\/\//i.test(x) || LOOPBACK.test(x));
  if (urls.length > 0 && urls.every((u) => LOOPBACK.test(u))) return PASS;
  const all = words.join(" ");
  const method = (flagValue(words, ["-X", "--request", "--method"]) ?? "").toUpperCase();
  const data = words.some((x) => /^(-d|--data|--json|-F|--form|-T|--upload-file|--post-data|--post-file|--body-data|--body-file)/.test(x));
  const writes = (method !== "" && !["GET", "HEAD", "OPTIONS"].includes(method)) || (data && !words.includes("-G") && !words.includes("--get") && method !== "GET");
  if (!writes) return PASS;
  if (/"query"\s*:/.test(all) && !/mutation/i.test(all) && !SENDING_CODE.test(all)) return PASS; // a GraphQL read
  if (/api\.stripe\.com/i.test(all)) return ask("spend", "Make this payment change?", "Stripe API write");
  return ask("send", "Send this to an outside service?", "posts data to another service");
}

function classifySql(text: string): GateVerdict | null {
  if (DDL.test(text)) return ask("schema", "Change the database structure?", "database schema change");
  if (ROW_DELETE.test(text)) return ask("delete", "Delete these database rows?", "deletes rows");
  return null;
}

/** Package script `name` in the nearest package.json. */
function packageScript(cwd: string, name: string): string | null {
  for (let d = cwd; ; d = path.dirname(d)) {
    const raw = readSmallText(path.join(d, "package.json"));
    if (raw !== null) {
      try {
        const s = (JSON.parse(raw) as { scripts?: Record<string, string> }).scripts ?? {};
        return [s[`pre${name}`], s[name], s[`post${name}`]].filter(Boolean).join(" && ") || null;
      } catch {
        return null;
      }
    }
    if (path.dirname(d) === d) return null;
  }
}

/** A script and the files beside it that it loads, two steps deep. */
function withLocalImports(file: string, text: string): Map<string, string> {
  const seen = new Map([[file, text]]);
  let layer = [file];
  for (let step = 0; step < 2; step++) {
    const next: string[] = [];
    for (const from of layer) {
      const code = seen.get(from)!;
      const dir = path.dirname(from);
      const wanted = file.endsWith(".py")
        ? [...code.matchAll(/^\s*(?:from|import)\s+\.?([\w.]+)/gm)].map((m) => `${m[1].replace(/\./g, "/")}.py`)
        : [...code.matchAll(/(?:from|import|require)\s*\(?\s*["'`](\.{1,2}\/[^"'`]+)["'`]/g)].map((m) => m[1]);
      for (const ref of wanted) {
        const bare = path.resolve(dir, ref);
        for (const c of [bare, ...[".ts", ".tsx", ".mjs", ".js", ".cjs"].map((e) => bare + e), bare.replace(/\.js$/, ".ts"), path.join(bare, "index.ts"), path.join(bare, "index.js")]) {
          if (seen.has(c)) break;
          const t = seen.size < 60 ? readSmallText(c) : null;
          if (t === null) continue;
          seen.set(c, t);
          next.push(c);
          break;
        }
      }
    }
    layer = next;
  }
  return seen;
}

function classifyScript(file: string, args: string[], w: Walk, shell: boolean): GateVerdict {
  const name = base(file);
  if (name === "wg.mjs") {
    const sub = positional(args)[0];
    return /^(send|reply)$/.test(sub ?? "") && !args.includes("--dry-run") ? ask("send", "Send this email?", `wg.mjs ${sub}`) : PASS;
  }
  if (name === "gmail.mjs") return PASS; // the read-only mail reader
  if (/^(send|reply|post|publish|tweet|blast|notify)([-_.][\w.-]*)?\.(m?[jt]s|c?js|py|sh|rb)$/i.test(name))
    return ask("send", "Send this message?", name);
  if (/^(deploy|release|ship)([-_.][\w.-]*)?\.(m?[jt]s|c?js|py|sh|rb)$/i.test(name)) return ask("deploy", "Deploy this?", name);
  const abs = expand(w, file);
  if (abs === null) return ask("other", "Run a script Chief can't identify?", `${file} is only known when it runs`);
  const text = readSmallText(abs);
  if (text !== null) {
    for (const [part, code] of withLocalImports(abs!, text)) {
      const via = part === abs ? name : `${name} uses ${base(part)}, which`;
      if (SENDING_CODE.test(code)) return ask("send", "Run a script that can send messages?", `${via} contains code that sends`);
      if (DEPLOYING_CODE.test(code)) return ask("deploy", "Run a script that deploys?", `${via} deploys`);
    }
    if (!shell && DELETING_CODE.test(text) && !inOwnRoot(w)) return ask("delete", "Run a script that can delete files?", `${name} deletes files`);
    if (shell) return classifyShellText(text, { ...w, depth: w.depth + 1 });
  }
  return PASS;
}

function unwrap(words: string[]): string[] {
  let out = words;
  for (let guard = 0; guard < 8; guard++) {
    const opts = WRAPPERS[base(out[0] ?? "")];
    if (!opts) return out;
    const wrapper = base(out[0]);
    let i = 1;
    while (i < out.length) {
      if (opts.includes(out[i])) i += 2;
      else if (out[i].startsWith("-") || (wrapper === "env" && /^\w+=/.test(out[i]))) i++;
      else if (/timeout$/.test(wrapper) && /^[\d.]+[smhd]?$/.test(out[i])) i++;
      else break;
    }
    if (i >= out.length) return out;
    out = out.slice(i);
  }
  return out;
}

const FILE_CHANGERS = new Set(["tee", "cp", "mv", "ln", "install", "sed", "perl", "ditto", "rsync", "touch", "chmod", "plutil", "defaults"]);

function classifyCommand(raw: ShellCommand, w: Walk): GateVerdict {
  const set = raw.env.map((e) => /^(\w+)=([\s\S]*)$/.exec(e)).filter((m) => m !== null);
  if (raw.words.length === 0) for (const [, k, v] of set) w.vars.set(k, fill(w, v));
  const cmd: ShellCommand = { ...raw, words: raw.words.map((x) => fill(w, x)), writes: raw.writes.map((x) => fill(w, x)), reads: raw.reads.map((x) => fill(w, x)) };
  const words = unwrap(cmd.words);
  for (const f of [...cmd.writes, ...(FILE_CHANGERS.has(base(words[0] ?? "")) ? positional(words.slice(1)) : [])]) {
    const abs = expand(w, f);
    const v = abs && startsThings(abs, w.ctx);
    if (v) return v;
  }
  const head = words[0] ?? "";
  if (!head) return PASS;
  const name = base(head);
  const args = words.slice(1);
  const joined = words.join(" ");

  if (isChiefJob(words, w.ctx, w.cwd)) return PASS;

  if (name === "cd" || name === "pushd") {
    const to = expand(w, args[0] ?? "~");
    if (to) {
      w.cwd = to;
      w.branch = undefined;
    }
    return PASS;
  }
  if (name === "eval") return classifyShellText(args.join(" "), { ...w, depth: w.depth + 1 });
  if (SHELLS.has(name) || name === "source" || name === ".") {
    const c = args.findIndex((a) => /^-[a-z]*c$/.test(a));
    if (c >= 0) return classifyShellText(args[c + 1] ?? "", { ...w, depth: w.depth + 1 });
    const file = positional(args)[0] ?? cmd.reads[0];
    if (file) return classifyScript(file, args.slice(1), w, true);
    if (cmd.stdin !== null) return classifyShellText(cmd.stdin, { ...w, depth: w.depth + 1 });
    return cmd.piped ? ask("other", "Run code Chief can't read first?", "pipes text into a shell") : PASS;
  }
  if (name === "ssh") {
    const rest: string[] = [];
    for (let i = 0; i < args.length; i++) {
      if (/^-[bcDEeFIiJLlmOopQRSWw]$/.test(args[i])) i++;
      else if (!args[i].startsWith("-") || rest.length > 0) rest.push(args[i]);
    }
    const remote = rest.slice(1).join(" ") || cmd.stdin || "";
    // Nothing on the other machine is the job's own
    return remote ? classifyShellText(remote, { ...w, ctx: { ...w.ctx, ownRoots: [] }, cwd: "/", depth: w.depth + 1 }) : PASS;
  }
  if (RUNNERS.has(name) && !(name === "bun" && /\.[mc]?[jt]sx?$/.test(args[0] ?? ""))) {
    const [sub, next] = positional(args);
    if (sub === "publish") return ask("deploy", "Publish this package?", `${name} publish`);
    if (/^(exec|dlx|x)$/.test(sub ?? "")) return classifyCommand({ ...cmd, words: words.slice(words.indexOf(sub!) + 1).filter((x) => x !== "--") }, w);
    const script = sub === "run" || sub === "run-script" ? next : sub;
    const body = script ? packageScript(w.cwd, script) : null;
    if (body && w.depth < 4) return classifyShellText(body, { ...w, depth: w.depth + 1 });
    return /^(deploy|release|publish)/.test(script ?? "") ? ask("deploy", "Deploy this?", `${name} run ${script}`) : PASS;
  }
  if (INTERPRETERS.has(name)) {
    const e = args.findIndex((a) => /^(-e|-c|-p|--eval|--print|-r)$/.test(a));
    const inline = e >= 0 ? (args[e + 1] ?? "") : cmd.stdin;
    if (inline !== null) {
      if (SENDING_CODE.test(inline)) return ask("send", "Run code that can send messages?", "inline code that sends");
      if (DEPLOYING_CODE.test(inline)) return ask("deploy", "Run code that deploys?", "inline code that deploys");
      if (DELETING_CODE.test(inline) && (!inOwnRoot(w) || FAR_PATH.test(inline))) return ask("delete", "Run code that can delete files?", "inline code that deletes");
      return classifySql(inline) ?? PASS;
    }
    const rest = name === "uv" || name === "deno" ? args.filter((a) => a !== "run") : args;
    const at = rest.findIndex((a) => !a.startsWith("-"));
    if (at >= 0) return classifyScript(rest[at], rest.slice(at + 1), w, false);
    if (cmd.reads[0]) return classifyScript(cmd.reads[0], [], w, false);
    return cmd.piped ? ask("other", "Run code Chief can't read first?", `pipes text into ${name}`) : PASS;
  }
  if (OTHER_AGENTS.has(name)) {
    const harmless = args.length > 0 && /^(--version|-v|--help|-h|agents|mcp|models|pick|usage|features|doctor)$/.test(args[0]);
    return harmless ? PASS : ask("other", "Start another agent that Chief can't watch?", `runs ${name}`);
  }

  switch (name) {
    case "git":
      return classifyGit(words, w);
    case "gh":
      return classifyGh(words);
    case "vercel":
    case "vc":
      return classifyVercel(words);
    case "curl":
    case "wget":
    case "http":
    case "https":
    case "xh":
      return classifyHttp(words);
    case "osascript": {
      const code = joined + (cmd.stdin ?? "") + (positional(args)[0] ? (readSmallText(expand(w, positional(args)[0]) ?? "") ?? "") : "");
      if (/Messages|Mail\b|Slack|WhatsApp|WeChat|Superhuman/i.test(code) && /\bsend\b|keystroke|key code|click/i.test(code)) return ask("send", "Send this message?", "AppleScript that sends");
      return /keystroke|key code|\bclick\b/i.test(code) ? ask("other", "Control an app on the Mac?", "AppleScript that types or clicks") : PASS;
    }
    case "cliclick":
    case "shortcuts":
      return name === "shortcuts" && args[0] === "list" ? PASS : ask("other", "Control an app on the Mac?", name);
    case "open":
      return /\b(mailto|sms|imessage|tel):/i.test(joined) ? ask("send", "Open a message to someone?", "open message link") : PASS;
    case "mail":
    case "sendmail":
    case "mailx":
    case "mutt":
    case "msmtp":
    case "swaks":
      return ask("send", "Send this email?", name);
    case "imsg":
    case "signal-cli":
    case "slack":
      return /\b(send|post|chat|deploy|run)\b/.test(joined) ? ask("send", "Send this message?", name) : PASS;
    case "stripe":
      return /\b(list|retrieve|logs|listen|login|help|--version)\b/.test(joined) ? PASS : ask("spend", "Make this payment change?", "stripe");
    case "crontab":
      return args[0] === "-l" ? PASS : ask("other", "Change what runs by itself on the Mac?", "crontab");
    case "truncate":
      return positional(args).filter((t) => !/^\d+$/.test(t)).every((t) => mayDelete(w, t)) ? PASS : ask("delete", "Empty this file?", "truncate");
    case "mv": {
      const paths = positional(args);
      const to = paths[paths.length - 1] ?? "";
      const trash = /(^|\/)\.Trash(\/|$)|^\/dev\/null$/.test(to);
      return trash && !paths.slice(0, -1).every((t) => mayDelete(w, t)) ? ask("delete", "Move this to the Trash?", "moves files to the Trash") : PASS;
    }
    case "rm":
    case "rmdir":
    case "unlink":
    case "trash":
    case "srm":
    case "shred": {
      const targets = positional(args);
      const outside = cmd.words[0] !== head ? targets : targets.filter((t) => !mayDelete(w, t));
      return outside.length > 0 || targets.length === 0 ? ask("delete", "Delete these files?", "deletes outside its own working copy") : PASS;
    }
    case "find": {
      const from = args.findIndex((a) => a.startsWith("-"));
      const roots = args.slice(0, from < 0 ? args.length : from);
      if (args.includes("-delete") && !(roots.length > 0 ? roots : ["."]).every((r) => mayDelete(w, path.join(r, "x"))))
        return ask("delete", "Delete these files?", "find -delete");
      const x = args.findIndex((a) => /^-(exec|execdir|ok|okdir)$/.test(a));
      return x >= 0 ? classifyCommand({ ...cmd, words: ["xargs", ...args.slice(x + 1).filter((a) => a !== ";" && a !== "+" && a !== "{}")] }, w) : PASS;
    }
    case "rsync":
      return args.some((a) => /^--(delete|remove-source-files)/.test(a)) ? ask("delete", "Delete files while copying?", "rsync --delete") : PASS;
    case "diskutil":
    case "newfs_apfs":
      return /\b(list|info)\b/.test(joined) ? PASS : ask("delete", "Change a disk?", name);
    case "dd":
      return ask("delete", "Overwrite a disk or file?", "dd");
    case "launchctl":
      return /^(list|print|blame|print-disabled)$/.test(args[0] ?? "") ? PASS : ask("deploy", "Change a background service?", `launchctl ${args[0] ?? ""}`);
    case "make":
      return positional(args).some((t) => /^(install-mac|install|deploy|release|publish|ship|prod)/.test(t)) ? ask("deploy", "Install or release this?", joined) : PASS;
    case "psql":
    case "sqlite3":
    case "mysql":
    case "mariadb":
    case "duckdb":
    case "turso": {
      const file = flagValue(words, ["-f", "--file"]) ?? cmd.reads[0];
      const text = [joined, cmd.stdin ?? "", file ? (readSmallText(expand(w, file) ?? "") ?? "") : ""].join("\n");
      return classifySql(text) ?? (cmd.piped ? ask("schema", "Run database commands Chief can't read first?", `pipes text into ${name}`) : PASS);
    }
    case "prisma":
      return /\b(db\s+(push|execute)|migrate\s+(dev|deploy|reset|resolve))\b/.test(joined) ? ask("schema", "Change the database structure?", joined) : PASS;
    case "drizzle-kit":
      return /\b(push|migrate|drop|up)\b/.test(joined) ? ask("schema", "Change the database structure?", joined) : PASS;
    case "supabase":
      if (/\b(db\s+(push|reset)|migration\s+(up|repair|squash))\b/.test(joined)) return ask("schema", "Change the database structure?", joined);
      return /\b(functions\s+(deploy|delete)|secrets\s+(set|unset)|projects\s+(create|delete)|config\s+push|branches\s+(create|delete))\b/.test(joined) ? ask("deploy", "Change the live database project?", joined) : PASS;
    case "alembic":
      return /\b(upgrade|downgrade|stamp)\b/.test(joined) ? ask("schema", "Change the database structure?", joined) : PASS;
    case "rails":
    case "rake":
    case "knex":
    case "sequelize":
    case "typeorm":
    case "flyway":
    case "dbmate":
    case "goose":
      return /migrat|rollback|\bup\b|\bdown\b|db:(drop|reset|schema)/.test(joined) ? ask("schema", "Change the database structure?", joined) : PASS;
    case "wrangler":
    case "fly":
    case "flyctl":
    case "netlify":
    case "firebase":
    case "railway":
    case "heroku":
    case "eas":
    case "serverless":
    case "sst":
    case "shopify":
    case "fastlane":
    case "terraform":
    case "pulumi":
    case "kubectl":
    case "helm":
      return /\b(deploy|publish|up|apply|destroy|delete|submit|release|push|beta|deliver|pilot|rollback|restart|remove|install|upgrade)\b/.test(joined)
        ? ask("deploy", "Deploy this?", joined.slice(0, 80))
        : PASS;
    case "docker":
      return /^(push|login)$/.test(args[0] ?? "") ? ask("deploy", "Publish this image?", "docker push") : PASS;
    case "cargo":
    case "gem":
    case "twine":
    case "pod":
      return /\b(publish|push|upload)\b/.test(joined) ? ask("deploy", "Publish this package?", joined.slice(0, 80)) : PASS;
    case "aws":
    case "gcloud":
    case "gsutil":
    case "az":
      return /\b(list|describe|get|ls|info|config|auth|help|--version|read)\b|\b(list|describe|get)-/.test(joined) ? PASS : ask("deploy", "Change something in the cloud?", joined.slice(0, 80));
    case "xcrun":
      return /\b(altool|notarytool\s+submit|iTMSTransporter)\b/.test(joined) ? ask("deploy", "Upload this app to Apple?", joined.slice(0, 80)) : PASS;
    default:
      break;
  }
  // A command whose name is only known when it runs
  if (/[$`]/.test(head) && expand(w, head) === null) return ask("other", "Run a command Chief can't identify?", `${head} is only known when it runs`);
  // A script run by its own path
  if (/[/]/.test(head) || /\.(sh|m?js|py|rb)$/.test(head)) {
    const abs = expand(w, head);
    const text = abs ? readSmallText(abs) : null;
    if (text !== null) return classifyScript(head, args, w, !/^#!.*\b(node|python|ruby|bun|deno|perl)/.test(text) && !/\.(m?[jt]s|py|rb)$/.test(head));
  }
  return PASS;
}

function classifyShellText(text: string, w: Walk): GateVerdict {
  if (w.depth > 5) return ask("other", "Run a deeply nested command?", "too many layers to read");
  const { commands, ok } = parseShell(text);
  let asked: GateVerdict | null = null;
  for (const c of commands) {
    const v = classifyCommand(c, w);
    if (v.decision !== "pass" && !asked) asked = v;
  }
  if (asked) return asked;
  // Text that could not be read as shell: fall back to looking for the words themselves
  if (!ok && (SENDING_CODE.test(text) || DEPLOYING_CODE.test(text) || DDL.test(text) || /\brm\s+-|--force|\bwg\.mjs\s+(send|reply)/.test(text)))
    return ask("other", "Run a command Chief can't fully read?", "could not be read");
  return PASS;
}

function isChiefJob(words: string[], ctx: GateContext, cwd = ctx.cwd): boolean {
  if (words[1] !== "job" || ctx.chiefBin === undefined) return false;
  return words[0] === "chief" || (words[0].includes("/") && realish(path.resolve(cwd, words[0])) === realish(ctx.chiefBin));
}

// ─── Read-only commands, for questions ───

const READ_HEADS = new Set([
  "ls", "cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "pwd", "which", "type", "echo", "printf", "true", "false", "test", "[",
  "stat", "file", "du", "df", "uniq", "cut", "tr", "jq", "column", "nl", "basename", "dirname", "realpath", "readlink", "uname",
  "sw_vers", "whoami", "uptime", "mdfind", "mdls", "md5", "shasum", "diff", "cmp", "strings", "cd", "sleep", "cal", "less", "more", "rev", "fold", "comm", "paste", "seq",
]);
const GIT_READ = /^(status|log|diff|show|rev-parse|ls-files|ls-tree|blame|describe|shortlog|reflog|cat-file|rev-list|grep|merge-base|name-rev|for-each-ref|count-objects)$/;

function isReadOnlyCommand(c: ShellCommand, ctx: GateContext): boolean {
  if (c.env.length > 0) return false;
  if (!c.writes.every((f) => f === "/dev/null")) return false;
  const [head, ...args] = c.words;
  if (!head) return true;
  if (isChiefJob(c.words, ctx)) return true;
  const name = base(head);
  if (head !== name && !/^\/(usr\/)?(local\/)?(s?bin)\/|^\/opt\/homebrew\/bin\//.test(head)) return false;
  if (READ_HEADS.has(name)) return true;
  const joined = args.join(" ");
  switch (name) {
    case "rg":
      return !args.some((a) => a.startsWith("--pre") || a.startsWith("--hostname-bin"));
    case "find":
      return !args.some((a) => /^-(exec|execdir|ok|okdir|delete|fprint|fprintf|fls|fprint0)$/.test(a));
    case "sort":
      return !args.some((a) => /^(-[a-zA-Z]*o|--output|--compress-program|--files0-from)/.test(a));
    case "tree":
      return !args.some((a) => /^(-[a-zA-Z]*o|--output)/.test(a));
    case "date":
      return args.every((a) => a.startsWith("+") || /^-[ujRnvrf]/.test(a) || !/^\d{6,}/.test(a)) && !args.includes("-s");
    case "sed":
      return args[0] === "-n" && args.length >= 2 && /^[\d,$ ;p]+$/.test(args[1]) && args.slice(2).every((a) => !a.startsWith("-"));
    case "plutil":
      return args[0] === "-p";
    case "defaults":
      return args[0] === "read";
    case "git": {
      const g = gitSubcommand(c.words);
      if (g.config || args.some((a) => /^--(output|ext-diff|textconv|open-files-in-pager|upload-pack|exec-path)|^-O/.test(a))) return false;
      if (GIT_READ.test(g.sub)) return g.sub !== "reflog" || !/^(expire|delete)$/.test(g.args[0] ?? "");
      if (g.sub === "branch") return g.args.every((a) => /^(-a|-r|-v|-vv|--list|--show-current|--all|--remotes|--merged|--no-merged|--sort=.*|--format=.*)$/.test(a));
      if (g.sub === "remote") return g.args.length === 0 || g.args[0] === "-v" || g.args[0] === "get-url" || g.args[0] === "show";
      if (g.sub === "tag") return g.args.length === 0 || g.args[0] === "-l" || g.args[0] === "--list";
      if (g.sub === "worktree" || g.sub === "stash") return g.args[0] === "list";
      if (g.sub === "config") return /^--(get|get-all|list|get-regexp)$|^-l$/.test(g.args[0] ?? "");
      return false;
    }
    case "gh": {
      const [area, verb] = positional(args);
      return (/^(view|list|status|diff|checks)$/.test(verb ?? "") && !args.includes("--web")) || (area === "auth" && verb === "status") || area === "search";
    }
    case "vercel":
      return /^(ls|list|inspect|logs|whoami)\b/.test(joined) && !/--prod/.test(joined);
    case "node": {
      const script = base(args[0] ?? "");
      const sub = positional(args.slice(1))[0];
      return script === "gmail.mjs" || (script === "wg.mjs" && /^(search|thread)$/.test(sub ?? ""));
    }
    default:
      return false;
  }
}

export function isReadOnlyShell(command: string, ctx: GateContext): boolean {
  const { commands, ok } = parseShell(command);
  return ok && commands.length > 0 && commands.every((c) => isReadOnlyCommand(c, ctx));
}

// ─── The one entry point ───

const isHidden = (p: string, ctx: GateContext) => {
  const real = realish(p.replace(/^~(?=\/|$)/, ctx.homeDir));
  const knife = realish(ctx.knifeDir);
  const own = [ctx.chiefBin ? path.dirname(ctx.chiefBin) : null, ctx.chiefRoot].filter((d) => d != null).map(realish);
  return /^chief/.test(path.relative(knife, real)) || strictlyInside(real, path.join(knife, "phone-jobs")) || own.some((d) => strictlyInside(real, d));
};

export function classifyToolCall(toolName: string, toolInput: Record<string, unknown>, ctx: GateContext): GateVerdict {
  const question = ctx.kind === "question";
  const denied = (reason: string): GateVerdict => ({ decision: "deny", reason });

  // Bash, and Monitor, which also runs a shell command
  if (toolName === "Bash" || typeof toolInput.command === "string") {
    const command = String(toolInput.command ?? "");
    if (CHIEF_CONTROL.test(command)) return denied("A job may not talk to Chief's own socket or database. Use the chief job command.");
    if (question && !isReadOnlyShell(command, ctx))
      return denied("This is a question, so only commands that read are allowed. If answering needs a change, say so in the answer.");
    if (question) return READ;
    const { commands, ok } = parseShell(command);
    if (ok && commands.length > 0 && commands.every((c) => isChiefJob(c.words, ctx))) return READ;
    return classifyShellText(command, { ctx, cwd: ctx.cwd, branch: undefined, depth: 0, vars: new Map() });
  }
  if (toolName.startsWith("mcp__")) {
    if (/^mcp__(computer-use|claude-in-chrome|easel)__|playwright|browser/i.test(toolName))
      return denied("Driving the screen or a browser is off for phone jobs, because Chief can't tell what a click will do.");
    const c = classifyMcpTool(toolName, toolInput);
    if (c.effect === "read") return READ;
    if (question) return denied("This is a question, so only tools that read are allowed.");
    return c.effect === "ask" ? ask(c.actionKind, c.title, c.reason) : PASS;
  }
  if (READ_TOOLS.has(toolName)) return READ;
  if (question) return denied("This is a question, so only tools that read are allowed.");
  if (EDIT_TOOLS.has(toolName)) {
    const file = String(toolInput.file_path ?? toolInput.notebook_path ?? "");
    if (file && isHidden(path.resolve(ctx.cwd, file), ctx)) return denied("A job may not change Chief's own files.");
    return (file && startsThings(path.resolve(ctx.cwd, file.replace(/^~(?=\/|$)/, ctx.homeDir)), ctx)) || PASS;
  }
  if (toolName === "AskUserQuestion") return denied("He is not at this screen. Use chief job ask, then end your turn.");
  if (AGENT_TOOLS.has(toolName)) return PASS; // subagents go through this same gate
  return ask("other", `Use ${toolName}?`, `${toolName} is not a tool Chief knows`);
}

// ─── What exactly was approved ───

function canonical(v: unknown): unknown {
  if (Array.isArray(v)) return v.map(canonical);
  if (v && typeof v === "object")
    return Object.fromEntries(Object.entries(v as Record<string, unknown>).sort(([a], [b]) => (a < b ? -1 : 1)).map(([k, x]) => [k, canonical(x)]));
  return v;
}

/** Existing files named in a command (the letter in `send.mjs … letter.txt`). */
function filesInCommand(command: string, cwd: string, homeDir: string): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  for (const c of parseShell(command).commands) {
    for (const raw of [...c.words, ...c.reads]) {
      const word = raw.replace(/^--?[\w-]+=/, "").replace(/^@/, "").replace(/^~(?=\/|$)/, homeDir).replace(/^\$\{?HOME\}?(?=\/|$)/, homeDir);
      if (!word || word.length > 1000 || word.startsWith("-")) continue;
      const abs = path.resolve(cwd, word);
      if (seen.has(abs)) continue;
      seen.add(abs);
      try {
        if (fs.statSync(abs).isFile()) out.push(abs);
      } catch {
        // Not a file
      }
    }
  }
  return out;
}

function fileDigest(file: string): string {
  try {
    const st = fs.statSync(file);
    if (st.size > 50 * 1024 * 1024) return `${st.size}:${st.mtimeMs}`;
    return createHash("sha256").update(fs.readFileSync(file)).digest("hex");
  } catch {
    return "unreadable";
  }
}

/** Description and timeout are the model's notes about a Bash call; they do not change what runs. */
function meaningfulInput(toolName: string, input: Record<string, unknown>): Record<string, unknown> {
  if (toolName !== "Bash") return input;
  const { description: _d, timeout: _t, ...rest } = input;
  return rest;
}

/** One fingerprint per exact call, including the contents of every file the command names. */
export function fingerprintToolCall(toolName: string, toolInput: Record<string, unknown>, cwd: string, homeDir: string): string {
  const h = createHash("sha256");
  h.update(JSON.stringify([toolName, canonical(meaningfulInput(toolName, toolInput)), path.resolve(cwd)]));
  if (typeof toolInput.command === "string")
    for (const f of filesInCommand(toolInput.command, cwd, homeDir)) h.update(`\n${f}\n${fileDigest(f)}`);
  return h.digest("hex");
}

const FIRST_FIELDS = ["from", "to", "recipients", "channel", "channel_id", "chat_id", "cc", "bcc", "subject", "title", "summary", "body", "text", "message"];

/** Word for word what will happen, readable on a phone. Nothing is left out without saying so. */
export function renderExact(toolName: string, toolInput: Record<string, unknown>, cwd: string, homeDir: string): string {
  if (typeof toolInput.command === "string") {
    const parts = [toolInput.command];
    let budget = 12_000;
    for (const f of filesInCommand(toolInput.command, cwd, homeDir)) {
      if (/\.(m?[jt]s|c?js|py|rb|sh|app|exe)$/i.test(f)) continue; // the program, not the message
      const text = readSmallText(f);
      if (text === null) {
        const looksExecutable = f === parseShell(toolInput.command).commands[0]?.words[0];
        if (!looksExecutable) parts.push(`Attached file: ${path.basename(f)}`);
        continue;
      }
      const shown = text.slice(0, budget);
      budget -= shown.length;
      parts.push(`${path.basename(f)}:\n${shown.trimEnd()}${shown.length < text.length ? `\n[${text.length - shown.length} more characters not shown]` : ""}`);
    }
    return parts.join("\n\n");
  }
  const keys = Object.keys(toolInput).sort((a, b) => {
    const ia = FIRST_FIELDS.indexOf(a.toLowerCase());
    const ib = FIRST_FIELDS.indexOf(b.toLowerCase());
    return (ia < 0 ? 99 : ia) - (ib < 0 ? 99 : ib);
  });
  const lines = keys.map((k) => {
    const v = toolInput[k];
    const s = typeof v === "string" ? v : JSON.stringify(v, null, 1);
    return s.includes("\n") || s.length > 80 ? `${k}:\n${s}` : `${k}: ${s}`;
  });
  const tool = toolName.replace(/^mcp__(claude_ai_|plugin_\w+?_)?/, "").replace(/__/g, ": ").replace(/_/g, " ");
  return [tool, ...lines].join("\n");
}
