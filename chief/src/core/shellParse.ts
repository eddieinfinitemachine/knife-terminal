/**
 * A small shell splitter for the safety gate. It is not a shell: it finds the simple commands inside a
 * command line (across ; && || | newlines, subshells, $(…) and backticks) so each can be judged by the
 * program it runs, not by words that happen to appear in its text.
 */
export interface ShellCommand {
  /** Words after quote removal. Variables are left as written ("$HOME/x"). */
  words: string[];
  /** Files written with > or >> (stderr/stdout merges such as 2>&1 are not listed). */
  writes: string[];
  /** Files read with <. */
  reads: string[];
  /** Leading NAME=value assignments. */
  env: string[];
  /** True when stdin comes from the previous command in a pipe. */
  piped: boolean;
  /** Here-doc or here-string text, when there is one. */
  stdin: string | null;
  /** True when a word contains $(…), `…` or an unquoted/double-quoted $VAR. */
  dynamic: boolean;
}

export interface ShellParse {
  commands: ShellCommand[];
  /** False when the text could not be read as shell (unbalanced quotes and the like). */
  ok: boolean;
}

const KEYWORDS = new Set(["do", "then", "else", "elif", "if", "while", "until", "!", "{", "}", "time", "fi", "done", "esac"]);

function matchParen(text: string, open: number): number {
  let depth = 0;
  let quote: string | null = null;
  for (let i = open; i < text.length; i++) {
    const c = text[i];
    if (quote) {
      if (c === "\\" && quote === '"') i++;
      else if (c === quote) quote = null;
    } else if (c === "\\") i++;
    else if (c === "'" || c === '"') quote = c;
    else if (c === "(") depth++;
    else if (c === ")" && --depth === 0) return i;
  }
  return -1;
}

export function parseShell(text: string, depth = 0): ShellParse {
  const commands: ShellCommand[] = [];
  let ok = true;
  if (depth > 6) return { commands, ok: false };

  const fresh = (piped: boolean): ShellCommand => ({ words: [], writes: [], reads: [], env: [], piped, stdin: null, dynamic: false });
  let cur = fresh(false);
  let word: string | null = null;
  let redirect: "write" | "read" | "herestring" | null = null;
  const heredocs: Array<{ tag: string; strip: boolean; cmd: ShellCommand }> = [];

  const sub = (inner: string) => {
    const r = parseShell(inner, depth + 1);
    if (!r.ok) ok = false;
    commands.push(...r.commands);
  };
  const endWord = () => {
    if (word === null) return;
    const w = word;
    word = null;
    if (redirect === "write") {
      if (!/^&?\d$|^&-$/.test(w)) cur.writes.push(w.replace(/^&/, ""));
    } else if (redirect === "herestring") cur.stdin = w;
    else if (redirect === "read") cur.reads.push(w);
    else if (redirect === null) {
      if (cur.words.length === 0 && /^[A-Za-z_]\w*\+?=/.test(w)) cur.env.push(w);
      else if (cur.words.length === 0 && KEYWORDS.has(w)) {
        /* control word: the command follows it */
      } else cur.words.push(w);
    }
    redirect = null;
  };
  const endCommand = (piped: boolean) => {
    endWord();
    if (cur.words.length > 0 || cur.writes.length > 0 || cur.env.length > 0) commands.push(cur);
    cur = fresh(piped);
  };

  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (c === "\\") {
      if (text[i + 1] === "\n") i++;
      else {
        word = (word ?? "") + (text[i + 1] ?? "");
        i++;
      }
    } else if (c === "'") {
      const end = text.indexOf("'", i + 1);
      if (end < 0) return { commands: [...commands, cur], ok: false };
      word = (word ?? "") + text.slice(i + 1, end);
      i = end;
    } else if (c === '"') {
      word = word ?? "";
      let closed = false;
      for (i++; i < text.length; i++) {
        const d = text[i];
        if (d === '"') {
          closed = true;
          break;
        }
        if (d === "\\" && i + 1 < text.length) {
          const n = text[++i];
          word += '"\\$`'.includes(n) ? n : n === "\n" ? "" : `\\${n}`;
        } else if (d === "$" && text[i + 1] === "(" && text[i + 2] !== "(") {
          const end = matchParen(text, i + 1);
          if (end < 0) return { commands: [...commands, cur], ok: false };
          sub(text.slice(i + 2, end));
          cur.dynamic = true;
          word += text.slice(i, end + 1);
          i = end;
        } else if (d === "`") {
          const end = text.indexOf("`", i + 1);
          if (end < 0) return { commands: [...commands, cur], ok: false };
          sub(text.slice(i + 1, end));
          cur.dynamic = true;
          word += text.slice(i, end + 1);
          i = end;
        } else {
          if (d === "$") cur.dynamic = true;
          word += d;
        }
      }
      if (!closed) return { commands: [...commands, cur], ok: false };
    } else if ((c === "$" || c === "<" || c === ">") && text[i + 1] === "(" && !(c === "$" && text[i + 2] === "(")) {
      const end = matchParen(text, i + 1);
      if (end < 0) return { commands: [...commands, cur], ok: false };
      sub(text.slice(i + 2, end));
      cur.dynamic = true;
      word = (word ?? "") + text.slice(i, end + 1);
      i = end;
    } else if (c === "`") {
      const end = text.indexOf("`", i + 1);
      if (end < 0) return { commands: [...commands, cur], ok: false };
      sub(text.slice(i + 1, end));
      cur.dynamic = true;
      word = (word ?? "") + text.slice(i, end + 1);
      i = end;
    } else if (c === "#" && word === null) {
      while (i + 1 < text.length && text[i + 1] !== "\n") i++;
    } else if (c === "\n") {
      endCommand(false);
      // Bodies of here-docs opened on the line that just ended
      while (heredocs.length > 0) {
        const h = heredocs.shift()!;
        const lines: string[] = [];
        let closed = false;
        while (i + 1 < text.length) {
          let nl = text.indexOf("\n", i + 1);
          if (nl < 0) nl = text.length;
          const line = text.slice(i + 1, nl);
          i = nl;
          if ((h.strip ? line.replace(/^\t+/, "") : line) === h.tag) {
            closed = true;
            break;
          }
          lines.push(line);
          if (nl === text.length) break;
        }
        if (!closed) ok = false;
        h.cmd.stdin = lines.join("\n");
      }
    } else if (c === " " || c === "\t" || c === "\r") {
      endWord();
    } else if (c === ";" || c === "(" || c === ")") {
      endCommand(false);
    } else if (c === "&") {
      if (text[i + 1] === ">") {
        endWord();
        redirect = "write";
        i++;
        if (text[i + 1] === ">") i++;
      } else if (redirect === "write" && word === null) {
        word = "&";
      } else {
        endCommand(false);
        if (text[i + 1] === "&") i++;
      }
    } else if (c === "|") {
      const or = text[i + 1] === "|";
      endCommand(!or);
      if (or || text[i + 1] === "&") i++;
    } else if (c === ">" || c === "<") {
      if (word !== null && /^\d+$/.test(word)) word = null; // 2> and friends
      endWord();
      if (c === ">") {
        if (text[i + 1] === ">" || text[i + 1] === "|") i++;
        redirect = "write";
      } else if (text.startsWith("<<<", i)) {
        i += 2;
        redirect = "herestring";
      } else if (text[i + 1] === "<") {
        i++;
        let strip = false;
        if (text[i + 1] === "-") {
          strip = true;
          i++;
        }
        while (text[i + 1] === " ") i++;
        const m = /^(['"]?)([^\s'"|;&<>()]+)\1/.exec(text.slice(i + 1).replace(/^\\/, ""));
        if (!m) return { commands: [...commands, cur], ok: false };
        i += m[0].length + (text[i + 1] === "\\" ? 1 : 0);
        heredocs.push({ tag: m[2], strip, cmd: cur });
      } else redirect = "read";
    } else {
      if (c === "$") cur.dynamic = true;
      word = (word ?? "") + c;
    }
  }
  if (heredocs.length > 0) ok = false;
  endCommand(false);
  return { commands, ok };
}

/** Quotes one word for /bin/sh. */
export function shellQuote(word: string): string {
  return /^[\w@%+=:,./-]+$/.test(word) ? word : `'${word.replace(/'/g, `'\\''`)}'`;
}
