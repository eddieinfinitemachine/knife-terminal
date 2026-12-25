import type { GoalKind, RuntimeKind } from "../types.js";
import { MAX_RESULT_CHARS } from "./jobText.js";

/** The words a worker gets with a phone job. Wording guides it; the tool gate and the sandbox enforce it. */
export interface BriefInput {
  kind: GoalKind;
  runtime: RuntimeKind;
  jobId: string;
  chief: string;
  request: string;
  context: string;
  projectName: string | null;
}

const RESULT_RULES = `He reads it on his phone: outcome first, at most two short sentences and ${MAX_RESULT_CHARS} characters, no file paths, branch names, commit hashes or jargon. If something did not get finished, say so plainly.`;

/** Codex and agy cannot reach the chief command from their sandbox, so their last message carries the outcome. */
export const canUseChief = (runtime: RuntimeKind) => runtime === "claude";

export function reportRules(runtime: RuntimeKind, jobId: string, chief: string): string {
  if (!canUseChief(runtime))
    return [
      `Your final message is shown to him as the result. ${RESULT_RULES}`,
      "If you cannot go on without a decision from him, make your final message one line that starts with QUESTION: and ask only that.",
    ].join("\n");
  return [
    "Talk to him only through this command:",
    `- When finished: ${chief} job done --job ${jobId} --text "…" (add --link "title|https://…" or --image /path/to/picture.png when useful, --failed when it did not work). ${RESULT_RULES}`,
    `- When only he can decide: ${chief} job ask --job ${jobId} --text "…" --choice "…" --choice "…" and then end your turn. His answer arrives as your next message.`,
    `- A useful step in a long job: ${chief} job note --job ${jobId} --text "…" (one plain line).`,
    "Sending anything to a person, deploying, spending, merging to main, deleting outside your own working copy and changing a database's structure all need his yes, for that exact action.",
    "Prepare it completely, then just make the call, once. Chief holds the call itself, shows him exactly what it contains and runs it only if he approves. Do not ask him first in any way: he would be asked twice for the same thing.",
    `The one exception is an action that is not a tool call Chief can see (a click in an app, a step inside a program you wrote), stop before that step and ask: ${chief} job approve --job ${jobId} --title "…" --kind send|deploy|spend|merge|delete|schema|other --exact-file FILE (exit 0 approved, 3 declined, 4 not answered yet).`,
    "If he declines, do not do it another way. If the answer has not come yet, end your turn: you will be woken when it does. Never look for a way around this.",
  ].join("\n");
}

export function buildBrief(b: BriefInput): string {
  const where = b.projectName ? `You are in his project "${b.projectName}".` : "You are in his home folder; no project is involved.";
  const kind =
    b.kind === "question"
      ? "This is a question. Find the answer and change nothing: only tools that read will run."
      : b.kind === "errand"
        ? "This is an errand on his Mac, not a code change. If he wants a new project, make its folder where his CLAUDE.md says new projects go, and tell him its name. Do it, check that it worked, and leave everything else alone."
        : "This is a code change in your own working copy.";
  return [
    "Eddie sent this from his phone by voice, so names may be misspelled (Claude, the AI, often arrives as car, clot, cloud or clause). He is away from the Mac and cannot see this session.",
    `Request: ${b.request.trim()}`,
    b.context ? `Earlier in the conversation:\n${b.context}` : "",
    `${kind} ${b.kind === "code" ? "" : where}`.trim(),
    reportRules(b.runtime, b.jobId, b.chief),
  ]
    .filter(Boolean)
    .join("\n\n");
}

/** Added to a follow-up, because a long session may have lost sight of the rules. */
export function followUp(text: string, runtime: RuntimeKind, jobId: string, chief: string): string {
  return canUseChief(runtime) ? `${text}\n\n(Same rules as before. Finish with: ${chief} job done --job ${jobId} --text "…")` : text;
}

export const INTERRUPTED =
  "You were cut off in the middle of this. First check what is already done. Never repeat a step that sent, ordered, paid for or deleted something. Then finish the request.";
