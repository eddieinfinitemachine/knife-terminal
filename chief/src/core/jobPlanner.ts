import fs from "node:fs";
import path from "node:path";
import type { GoalKind, RuntimeKind } from "../types.js";

/** Works out what a dictated request is about: which project, which kind of job, which agent. */
export interface ProjectCandidate {
  name: string;
  path: string;
  description?: string;
  /** Milliseconds; 0 when unknown. */
  lastTouched: number;
  /** How well the spoken words match the name, 0 to 1. */
  match: number;
  /** Name match first, then recency. */
  rank: number;
}

export interface JobPlan {
  kind: GoalKind;
  projectPath: string | null;
  projectName: string | null;
  runtime: RuntimeKind;
  /** How sure we are about the project (or that none is needed), 0 to 1. */
  confidence: number;
  title: string;
  /** Best guesses to offer when confidence is low. */
  choices: Array<{ name: string; path: string }>;
}

export const CONFIDENT = 0.6;

/** What dictation writes for names it does not know. Applied to the spoken text before matching. */
const HEARD_AS: Array<[RegExp, string]> = [
  [/\b(easy|e\s?c|ez|ec)[\s-]?pads?\b/gi, "ec pad"],
  [/\b(all[\s-]?toe?s?|alto|alta|ulto|otto|oldo|auto)\b(?=\s+(site|app|website|page|deck|price|pricing|accessor|store|config|model|dashboard))/gi, "olto"],
  [/\b(all[\s-]toe|ulto|olta|oltoe)\b/gi, "olto"],
  [/\b(claud|clawed|clod|cloud)(?=\s+(code|agent)\b)/gi, "claude"],
  [/\bclawed\b/gi, "claude"],
  [/\b(anti[\s-]?gravity|auntie gravity)\b/gi, "antigravity"],
  [/\b(codecs|code x|co decks|kodex)\b/gi, "codex"],
  [/\b(see two|sea two|c two)\b/gi, "c2"],
  [/\b(knife|night) terminal\b/gi, "knife terminal"],
];

export function normaliseSpeech(text: string): string {
  let t = text;
  for (const [re, to] of HEARD_AS) t = t.replace(re, to);
  return t;
}

/** Folds spelling differences that sound the same, so "tennis" and "tenis" or "zilo" and "silo" agree. */
function fold(s: string): string {
  return s
    .toLowerCase()
    .replace(/[^a-z0-9]/g, "")
    .replace(/ph/g, "f")
    .replace(/ck|q|c(?![eiyh])/g, "k")
    .replace(/c(?=[eiy])|z/g, "s")
    .replace(/ee|ea|y|ie/g, "e")
    .replace(/(.)\1+/g, "$1");
}

function similarity(a: string, b: string): number {
  if (!a || !b) return 0;
  if (a === b) return 1;
  let prev = Array.from({ length: b.length + 1 }, (_, i) => i);
  for (let i = 1; i <= a.length; i++) {
    const row = [i];
    for (let j = 1; j <= b.length; j++)
      row[j] = Math.min(prev[j] + 1, row[j - 1] + 1, prev[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
    prev = row;
  }
  return 1 - prev[b.length] / Math.max(a.length, b.length);
}

const FILLER = new Set(
  "a an and app apple are as at be build by can check code do does email fix for from get go have help home how i image in install into is it just ios iphone link look mac make me my new of on or open phone please project projects repo run see send set show site skill so test that the then there this to u up update use want web website what when where with work write you your".split(" ")
);
/** Parts of a project name that say nothing about which project it is. */
const WEAK_PARTS = new Set(["app", "im", "ios", "web", "site", "the", "my", "project", "new", "test", "tool", "tools", "main"]);

export function matchName(spoken: string, name: string): number {
  const said = normaliseSpeech(spoken).toLowerCase().match(/[a-z0-9]+/g) ?? [];
  const parts = name.replace(/([a-z])([A-Z])/g, "$1 $2").toLowerCase().match(/[a-z0-9]+/g) ?? [];
  if (parts.length === 0 || said.length === 0) return 0;

  // The whole name, against every run of spoken words about as long
  const whole = fold(parts.join(""));
  let best = 0;
  for (let size = 1; size <= Math.min(said.length, parts.length + 2); size++) {
    for (let i = 0; i + size <= said.length; i++) {
      const window = said.slice(i, i + size);
      if (window.every((w) => FILLER.has(w)) && window.join("") !== parts.join("")) continue;
      const s = similarity(fold(window.join("")), whole);
      if (s > best) best = s;
    }
  }
  if (whole.length <= 4 && best < 1) best = 0;
  // A one-word name that is an ordinary word ("water", "home") needs a cue that a project is meant
  if (parts.length === 1 && best > 0.8) {
    const cue = new RegExp(`\\b(in|on|for|the|my)\\s+${parts[0]}\\b|\\b${parts[0]}\\s+(project|repo|app|site|website|dashboard)\\b`, "i");
    best = FILLER.has(parts[0]) ? 0 : cue.test(normaliseSpeech(spoken)) ? best : best * 0.75;
  }
  if (best < 0.75) best = 0;

  // Or its telling parts, anywhere in the request ("the creative library" for im-creative-library)
  const telling = parts.filter((p) => !WEAK_PARTS.has(p) && !FILLER.has(p));
  if (telling.length > 0 && parts.length > 1) {
    const hit = telling.filter((p) => said.some((w) => similarity(fold(w), fold(p)) >= 0.84)).length;
    const covered = hit / telling.length;
    best = Math.max(best, covered === 1 ? (telling.length > 1 ? 0.92 : 0.8) : covered * 0.6);
  }
  return best;
}

export interface ManifestEntry {
  name?: string;
  path?: string;
  description?: string;
  lastTouched?: string | number;
}

export function readManifest(knifeDir: string): ManifestEntry[] {
  try {
    const items = JSON.parse(fs.readFileSync(path.join(knifeDir, "manifest.json"), "utf8")) as unknown;
    return Array.isArray(items) ? (items as ManifestEntry[]) : [];
  } catch {
    return [];
  }
}

export function rankProjects(text: string, entries: ManifestEntry[], now: number, limit = 25): ProjectCandidate[] {
  const seen = new Set<string>();
  const all: ProjectCandidate[] = [];
  for (const e of entries) {
    if (!e.path || seen.has(e.path)) continue;
    seen.add(e.path);
    const lastTouched = Number(e.lastTouched ?? 0) * 1000 || 0;
    const name = e.name || path.basename(e.path);
    const match = Math.max(matchName(text, name), matchName(text, path.basename(e.path)));
    const recency = lastTouched > 0 ? Math.exp(-Math.max(0, now - lastTouched) / (30 * 86_400_000)) : 0;
    all.push({ name, path: e.path, description: e.description, lastTouched, match, rank: match + recency * 0.25 });
  }
  all.sort((a, b) => b.rank - a.rank);
  const out: ProjectCandidate[] = [];
  for (const c of all) {
    if (out.length >= limit) break;
    if (fs.existsSync(c.path)) out.push(c);
  }
  return out;
}

/** The agent he named, if he named one as the one to do the work. */
export function runtimeFromText(text: string): RuntimeKind | null {
  const t = normaliseSpeech(text).toLowerCase();
  const names = "claude(?: code)?|codex|antigravity|agy|gemini|gpt|sol";
  const m =
    new RegExp(`\\b(?:use|using|with|via|have|ask|let|tell|get|through|run (?:it|this) (?:in|on|with))\\s+(${names})\\b`).exec(t) ??
    new RegExp(`^(?:hey\\s+)?(${names})[,:]`).exec(t) ??
    new RegExp(`\\b(${names})\\s+(?:should|can|to)\\s+(?:do|fix|build|make|handle|check)`).exec(t);
  if (!m) return null;
  if (m[1].startsWith("claude")) return "claude";
  return /codex|gpt|sol/.test(m[1]) ? "codex" : "agy";
}

const ASKS =
  /^(?:hey\s+|ok(?:ay)?\s+|so\s+|and\s+)*(?:what|when|where|who|why|which|how|is|are|was|were|do|does|did|has|have|will|would|should|any)\b/i;
const ORDERS = /\b(?:please|can you|could you|go ahead and|make sure)\b/i;
const CHANGES = /\b(?:fix|add|build|implement|refactor|redesign|rename|rewrite|change|remove|update|create|make|improve|migrate|debug|style|restyle|needs?)\b/i;
const DOES = /\b(?:download|install|send|email|text|reply|order|book|deploy|open|upload|move|print|schedule|clean up|look up|draft)\b/i;

const NEW_PROJECT = /\b(?:make|start|create|set up|begin|open)\b(?:\s+\w+){0,2}\s+(?:new|fresh)\s+(?:project|repo|folder)\b/i;

/** Kind from the words alone. The planner model overrules this when it answers. */
export function guessKind(text: string): GoalKind {
  const t = text.trim();
  if (NEW_PROJECT.test(t)) return "errand";
  if ((ASKS.test(t) || t.endsWith("?")) && !ORDERS.test(t)) return "question";
  if (DOES.test(t) && !/^(?:fix|add|build|implement|refactor)/i.test(t)) return "errand";
  return CHANGES.test(t) ? "code" : "errand";
}

export function titleFrom(text: string): string {
  const first = text.replace(/https?:\/\/\S+/g, "").trim().split(/[\n.?!]/)[0].trim() || "New request";
  return first.length <= 60 ? first : `${first.slice(0, 59).replace(/\s+\S*$/, "")}…`;
}

function choicesFrom(cands: ProjectCandidate[]): Array<{ name: string; path: string }> {
  const out: Array<{ name: string; path: string }> = [];
  for (const c of cands) {
    if (out.some((o) => o.name.toLowerCase() === c.name.toLowerCase())) continue;
    out.push({ name: c.name, path: c.path });
    if (out.length === 3) break;
  }
  return out;
}

/** A plan from the words alone: used when the model is unavailable, and as the model's fallback for each field. */
export function planFromWords(text: string, cands: ProjectCandidate[]): JobPlan {
  const kind = guessKind(text);
  if (NEW_PROJECT.test(text)) return { kind, projectPath: null, projectName: null, runtime: runtimeFromText(text) ?? "claude", confidence: 1, title: titleFrom(text), choices: [] };
  const best = cands[0];
  const second = cands.find((c) => c.path !== best?.path && c.name.toLowerCase() !== best?.name.toLowerCase());
  const named = best !== undefined && best.match >= 0.75;
  const clear = named && best.match - (second?.match ?? 0) >= 0.1;
  const confidence = named ? (clear && best.match >= 0.9 ? Math.min(0.95, best.match) : 0.45) : kind === "code" ? 0.2 : 0.7;
  return {
    kind,
    projectPath: named ? best.path : null,
    projectName: named ? best.name : null,
    runtime: runtimeFromText(text) ?? "claude",
    confidence,
    title: titleFrom(text),
    choices: choicesFrom(cands),
  };
}

export function planPrompt(text: string, context: string, cands: ProjectCandidate[]): string {
  const head = [
    "Sort one dictated request so the right coding agent can start on it. The owner dictated it on his phone, so names may be misspelled.",
    "kind:",
    '- "code": change, build or fix something inside one software project.',
    '- "question": he wants to know something. Nothing gets changed.',
    '- "errand": anything else: download, install, look up and act, send, tidy, run something.',
    "He may open with small talk or a stray question: sort by what he wants to end up with.",
    '"Claude" is often misheard as car, clot, cloud, clod or clause.',
    "project: the number of the project it is about, or 0 when it is not about one of these projects. Never guess a project he did not mean.",
    "confidence: 0 to 1, how sure you are about project (0 counts as an answer too).",
    `Request: ${text.slice(0, 1500)}`,
    context ? `Earlier in this conversation:\n${context.slice(0, 800)}` : "",
    "Projects, best name matches and most recent first:",
  ].filter(Boolean);
  const tail =
    'Reply with ONLY JSON: {"kind":"code|question|errand","project":0,"confidence":0.0,"title":"<at most 6 words>","maybe":[<up to 3 other project numbers it could be>]}';
  let budget = 6000 - head.join("\n").length - tail.length;
  const lines: string[] = [];
  for (const [i, c] of cands.entries()) {
    const line = `${i + 1}. ${c.name}${c.description ? ` | ${c.description.replace(/\s+/g, " ").slice(0, 90)}` : ""}`;
    if ((budget -= line.length + 1) < 0) break;
    lines.push(line);
  }
  return [...head, ...lines, tail].join("\n");
}

/** Reads the model's answer. Only projects from the list we sent are ever accepted. */
export function planFromAnswer(obj: Record<string, unknown>, text: string, cands: ProjectCandidate[]): JobPlan {
  const words = planFromWords(text, cands);
  const title = typeof obj.title === "string" && obj.title.trim() ? obj.title.trim().slice(0, 60) : words.title;
  // A new project belongs to none of the listed ones, and the model tends to pick the nearest
  if (NEW_PROJECT.test(text)) return { ...words, title };
  const kind = obj.kind === "code" || obj.kind === "question" || obj.kind === "errand" ? obj.kind : words.kind;
  const n = Number(obj.project);
  if (!Number.isInteger(n) || n < 0 || n > cands.length) return { ...words, kind };
  const picked = n > 0 ? cands[n - 1] : null;
  const stated = typeof obj.confidence === "number" ? Math.min(1, Math.max(0, obj.confidence)) : words.confidence;
  // Two projects of the same name: the model saw only the name, so it cannot have told them apart
  const twins = picked ? cands.filter((c) => c.name.toLowerCase() === picked.name.toLowerCase()) : [];
  const project = twins.length > 1 ? twins.reduce((a, b) => (b.lastTouched > a.lastTouched ? b : a)) : picked;
  const maybe = (Array.isArray(obj.maybe) ? obj.maybe : []).map((m) => cands[Number(m) - 1]).filter((c): c is ProjectCandidate => Boolean(c));
  return {
    kind,
    projectPath: project?.path ?? null,
    projectName: project?.name ?? null,
    runtime: words.runtime,
    confidence: stated,
    title,
    choices: choicesFrom([...(project ? [project] : []), ...maybe, ...cands]),
  };
}

/** Code work with no clear project, or any work whose named project is a coin toss, is asked about first. */
export function mustAskWhichProject(plan: JobPlan): boolean {
  if (plan.confidence >= CONFIDENT && (plan.kind !== "code" || plan.projectPath)) return false;
  return plan.choices.length > 0 && (plan.kind === "code" || plan.projectPath !== null);
}

/** Maps his answer ("the second one", "easy pad", a button) back to a project. */
export function projectFromAnswer(
  answer: string,
  choices: Array<{ name: string; path: string }>,
  entries: ManifestEntry[],
  now: number
): { name: string; path: string } | null {
  const exact = choices.find((c) => c.name.toLowerCase() === answer.trim().toLowerCase());
  if (exact) return exact;
  const nth = /\b(first|second|third|last)\b/i.exec(answer)?.[1]?.toLowerCase();
  if (nth) return choices[nth === "last" ? choices.length - 1 : ["first", "second", "third"].indexOf(nth)] ?? null;
  const near = choices.map((c) => ({ c, m: matchName(answer, c.name) })).sort((a, b) => b.m - a.m)[0];
  if (near && near.m >= 0.75) return near.c;
  const any = rankProjects(answer, entries, now, 1)[0];
  return any && any.match >= 0.75 ? { name: any.name, path: any.path } : null;
}
