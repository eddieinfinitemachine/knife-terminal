/**
 * What the phone shows. A result is read by a busy person, often on a lock screen: outcome first, at most two
 * short sentences, and none of the things that only mean something at a desk (paths, branches, hashes, markup).
 */
export interface PhoneLink {
  title: string;
  url: string;
}

export const MAX_RESULT_CHARS = 220;

const HASH = /\b(?=[0-9a-f]*\d)(?=[0-9a-f]*[a-f])[0-9a-f]{7,40}\b/g;
const BRANCH = /\b(?:chief|feat|feature|fix|bugfix|hotfix|chore|wip|refactor)\/[\w.-]+(?:\/[\w.-]+)*/g;
const PATH = /(?<![\w:/])(?:~|\.{1,2}|\$HOME)?\/(?:[\w.@+-]+(?:\\ [\w.@+-]+)*\/?)+|(?<![\w:/.@-])(?:[\w.-]+\/){2,}[\w.-]+/g;
const URL = /https?:\/\/[^\s<>)\]"'`]+/g;
const JARGON = /\b(?:stdout|stderr|exit code \d+|npm|pnpm|tsc|vitest|worktree|diff|HEAD|merge-base|typecheck|SIG(?:TERM|KILL))\b/i;
const PLAIN_FAILURE = /\b(?:not|n't|cannot|failed|failure|unable|stopped|unfinished|couldn|error|without)\b|n['’]t\b/i;

function sentences(text: string): string[] {
  const seg = new Intl.Segmenter("en", { granularity: "sentence" });
  const out: string[] = [];
  for (const { segment } of seg.segment(text)) {
    const s = segment.trim();
    if (!s) continue;
    // "e.g. this" and "No. 4" are not the end of a sentence
    if (out.length > 0 && /\b(?:e\.g|i\.e|vs|approx|no|mr|mrs|ms|dr|st)\.$/i.test(out[out.length - 1])) out[out.length - 1] += ` ${s}`;
    else out.push(s);
  }
  return out;
}

function clip(text: string, max: number): string {
  if (text.length <= max) return text;
  const cut = text.slice(0, max - 1);
  const space = cut.lastIndexOf(" ");
  return `${cut.slice(0, space > max / 2 ? space : cut.length).replace(/[\s,;:(–—-]+$/, "")}…`;
}

/** Removes markup, addresses and desk-only details. Web addresses come back as links. */
export function plainText(raw: string): { text: string; links: PhoneLink[] } {
  const links: PhoneLink[] = [];
  const addLink = (title: string, url: string) => {
    const clean = url.replace(/[.,;:!?]+$/, "");
    if (!links.some((l) => l.url === clean)) links.push({ title: title.trim() || hostOf(clean), url: clean });
  };
  let t = raw
    .replace(/```[\s\S]*?(?:```|$)/g, " ")
    .replace(/!?\[([^\]]*)\]\((https?:\/\/[^)\s]+)\)/g, (_m, title: string, url: string) => {
      addLink(title, url);
      return title;
    })
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(URL, (url) => {
      addLink("", url);
      return "";
    })
    .replace(/<\/?[a-z][^>]*>/gi, "")
    .replace(/[`*]|(?<!\w)_|_(?!\w)/g, "");

  t = t
    .split("\n")
    .map((line) => line.replace(/^\s*(?:#{1,6}|[-•>]|\d+[.)])\s+/, "").trim())
    .filter((line) => line && !/^[-=|:\s]+$/.test(line))
    .map((line) => (/[.!?:;,…]$/.test(line) ? line : `${line}.`))
    .join(" ");

  t = t
    .replace(/\s*\((?:commit|branch|sha|see|at|in)?\s*(?:[0-9a-f]{7,40}|(?:chief|feat|fix|feature)\/[\w./-]+)\)/gi, "")
    .replace(/\b(?:on|to|in|from)\s+(?:the\s+)?(?:new\s+)?branch\s+[\w./-]*[\w-]/gi, "")
    .replace(/\b(commit|branch)\s+[\w./-]*(?:[0-9a-f]{7,40}|\/[\w.-]+)/gi, "the $1")
    .replace(BRANCH, "the branch")
    .replace(PATH, (p) => {
      const [, body, end] = /^(.*?)([.,]*)$/.exec(p)!;
      return body.replace(/\/+$/, "").split("/").pop()!.replace(/\\ /g, " ") + end;
    })
    .replace(HASH, "")
    .replace(/\b(at|on|in|to|see|as):?\s*(?=[.,;)]|$)/gi, "")
    .replace(/\(\s*\)/g, "")
    .replace(/\s+([.,;:!?])/g, "$1")
    .replace(/([.,;:])\1+/g, "$1")
    .replace(/:\s*\./g, ".")
    .replace(/\s{2,}/g, " ")
    .trim();
  return { text: t, links };
}

function hostOf(url: string): string {
  const host = /^https?:\/\/(?:www\.)?([^/]+)/.exec(url)?.[1] ?? "Link";
  return /^github\.com$/.test(host) && /\/pull\/\d+/.test(url) ? "Pull request" : host;
}

/** The finished text for a `result` event. Never longer than two short sentences. */
export function toResultText(raw: string, ok: boolean): { text: string; links: PhoneLink[] } {
  const { text, links } = plainText(raw);
  let all = sentences(text);
  if (all.length > 1 && /^(?:done|summary|result|finished|all set)[.!]$/i.test(all[0])) all = all.slice(1);
  if (!ok && !PLAIN_FAILURE.test(all.slice(0, 2).join(" "))) all.unshift("This didn't finish.");
  let out = all.slice(0, 2).join(" ");
  if (out.length > MAX_RESULT_CHARS) out = all[0].length >= 12 ? all[0] : out;
  out = clip(out, MAX_RESULT_CHARS);
  if (!out) out = ok ? "Done." : "This didn't finish.";
  return { text: out, links };
}

/** One plain line, for progress and for the text of a question. */
export function toLine(raw: string, max = 140): string {
  const { text } = plainText(raw);
  const line = sentences(text)[0] ?? "";
  return clip(max > 200 ? text : line, max);
}

/** Why a worker's own wording is not fit for the phone, or null when it is. */
export function problemWithResult(raw: string): string | null {
  const { text } = plainText(raw);
  const n = sentences(text).length;
  if (!text) return "The text is empty.";
  if (n > 2) return `It has ${n} sentences. Use at most two.`;
  if (raw.trim().length > MAX_RESULT_CHARS + 40) return `It is ${raw.trim().length} characters. Keep it under ${MAX_RESULT_CHARS}.`;
  if (raw.match(PATH) || raw.match(HASH) || raw.match(BRANCH)) return "It contains a file path, branch name or commit hash.";
  if (URL.test(raw)) {
    URL.lastIndex = 0;
    return "Put web addresses in --link, not in the text.";
  }
  if (JARGON.test(raw)) return "It contains technical jargon. Say what changed for him.";
  return null;
}
