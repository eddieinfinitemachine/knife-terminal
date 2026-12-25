#!/usr/bin/env python3
"""Turns one agent CLI's output into live activity/text lines and structured NDJSON events.

    <agent cli> | knife-stream.py <agent> <live-log> <final-file> [session-id-file]

Env:
    KNIFE_COLOR=1              ANSI colors in <live-log>
    KNIFE_COLS=<n>             Actual terminal width for clean word wrapping
    KNIFE_STREAM_MODE=full|compact
                               'compact' emits only tool activity to <live-log> (ideal for
                               parallel multi-agent rounds so models never interleave raw prose);
                               'full' (default) also streams wrapped prose to <live-log>.
    KNIFE_EVENTS=<path>        Append structured NDJSON events (agent_tool, agent_preview)
    KNIFE_TURN=<n>             Turn number for structured events
    KNIFE_PHASE_ID=<id>        Phase id for structured events
"""
import json
import os
import re
import shutil
import sys
import time

if len(sys.argv) < 4:
    sys.stderr.write("usage: knife-stream.py <agent> <live-log> <final-file> [session-id-file]\n")
    sys.exit(2)

agent, live, outfile = sys.argv[1:4]
session_file = sys.argv[4] if len(sys.argv) >= 5 else os.environ.get("KNIFE_SESSION_OUT", "")
color = os.environ.get("KNIFE_COLOR") == "1"
stream_mode = os.environ.get("KNIFE_STREAM_MODE", "full")
events_path = os.environ.get("KNIFE_EVENTS", "")
turn_num = int(os.environ.get("KNIFE_TURN", "0") or 0)
phase_id = os.environ.get("KNIFE_PHASE_ID", "")

COLORS = {"claude": 208, "codex": 75, "gemini": 141, "agy": 43}


def get_wrap_col():
    env_c = os.environ.get("KNIFE_COLS", "")
    cols = int(env_c) if env_c.isdigit() else shutil.get_terminal_size((88, 24)).columns
    return max(44, min(cols - 6, 88))


WRAP_COL = get_wrap_col()
MIN_WRAP = min(36, WRAP_COL // 2)

# Startup noise from CLIs (especially gemini/codex) that must not pollute answers or look like errors.
NOISE_RE = re.compile(
    r"^(Ripgrep is not available\.|"
    r"Skill conflict detected:|"
    r'Skill "[^"]+" from .* is overriding|'
    r"Loaded cached credentials\.|"
    r"Reading additional input from stdin\.|"
    r"WARNING: This thread is configured to ask a human|"
    r"- To (review requests|change the thread|disable approval)|"
    r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+Z\s+(WARN|ERROR)\s+codex_)",
    re.IGNORECASE,
)

# Quota, rate-limit, and auth failures: mark <outfile>.failed so the orchestrator knows the agent didn't answer.
FATAL_ERROR_RE = re.compile(
    r"(invalid api key|not logged in|please (log|sign) in|unauthenticated|authentication failed|"
    r"individual quota reached|quota (exceeded|reached|exhausted)|rate[_ ]limit|usage limit|"
    r"weekly .* cap|hit your limit|resets in \d+[dhms]|credit balance is too low|"
    r"user location is not supported|overloaded_error|429 too many requests|"
    r"print timeout after \d+)",
    re.IGNORECASE,
)

if hasattr(sys.stdin, "reconfigure"):
    sys.stdin.reconfigure(encoding="utf-8", errors="replace")


def paint(code, s):
    return f"\x1b[{code}m{s}\x1b[0m" if color else s


agent_dot = paint(f"38;5;{COLORS.get(agent, 250)}", f"● {agent:<6}")
try:
    fd = os.open(live, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
except OSError as exc:
    sys.stderr.write(f"knife-stream.py: cannot open live log {live!r}: {exc}\n")
    sys.exit(1)

ev_fd = -1
if events_path:
    try:
        ev_fd = os.open(events_path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
    except OSError:
        ev_fd = -1

buf = ""
final = []     # explicit final answer segments
streamed = []  # streamed text deltas (fallback if CLI exits before a final event)
raw = []       # non-JSON lines (plain-text output or CLI errors)
errors = []    # explicit structured error messages
session_id = ""
resolved_model = os.environ.get("KNIFE_MODEL", "").strip()
effort_hint = os.environ.get("KNIFE_EFFORT", "").strip()
emitted_model = ""
last_preview_at = 0.0


def clean_model_name(m):
    if not isinstance(m, str):
        return ""
    m = m.strip()
    if not m or m.startswith("<"):
        return ""
    if m.startswith("claude-"):
        m = m[len("claude-"):]
    return m


def record_model(m):
    global resolved_model, emitted_model
    cm = clean_model_name(m)
    if not cm:
        return
    if agent in ("claude", "codex") and effort_hint and effort_hint != "auto" and " · " not in cm:
        cm = f"{cm} · {effort_hint}"
    resolved_model = cm
    if cm != emitted_model:
        emitted_model = cm
        emit_event({"type": "agent_model", "agent": agent, "model": cm})


def emit_event(obj):
    if ev_fd < 0:
        return
    obj["ts"] = round(time.time(), 3)
    if turn_num:
        obj["turn"] = turn_num
    if phase_id:
        obj["phase_id"] = phase_id
    try:
        os.write(ev_fd, (json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8", errors="replace"))
    except OSError:
        pass


def record_session(sid):
    global session_id
    if isinstance(sid, str):
        sid = sid.strip()
        if sid and re.match(r"^[A-Za-z0-9_.:-]+$", sid):
            session_id = sid


def emit(line, dim=False, with_agent=False):
    if not line.strip() and not with_agent:
        return
    body = paint("2", line) if dim else line
    prefix = f"  {agent_dot} " if with_agent else "  "
    try:
        os.write(fd, f"{prefix}{body}\n".encode("utf-8", errors="replace"))
    except OSError:
        pass


def push_preview(force=False):
    global last_preview_at
    if ev_fd < 0:
        return
    now = time.time()
    if not force and (now - last_preview_at) < 0.45:
        return
    preview = "".join(streamed)
    if not preview:
        return
    last_preview_at = now
    emit_event({"type": "agent_preview", "agent": agent, "text": preview[-24000:]})


def text(s, record_delta=False):
    """Buffer streamed text; show it cleanly wrapped in full mode, and update live preview events."""
    global buf
    if not s:
        return
    if record_delta:
        streamed.append(s)
        push_preview(force="\n" in s)
    if stream_mode == "compact":
        return
    buf += s.replace("\r\n", "\n").replace("\r", "\n")
    while True:
        if "\n" in buf:
            line, buf = buf.split("\n", 1)
            if line.strip():
                emit(line)
        elif len(buf) > WRAP_COL:
            cut = buf.rfind(" ", MIN_WRAP, WRAP_COL)
            if cut > 0:
                emit(buf[:cut])
                buf = buf[cut + 1:]
            else:
                emit(buf[:WRAP_COL])
                buf = buf[WRAP_COL:]
        else:
            return


def flush():
    global buf
    if buf.strip() and stream_mode != "compact":
        emit(buf)
    buf = ""


def activity(name, detail=""):
    flush()
    clean = " ".join(str(detail or "").split())
    max_detail = max(24, WRAP_COL - len(str(name)) - 16)
    shown = clean[: max_detail - 1] + "…" if len(clean) > max_detail else clean
    emit(f"▸ {name} {shown}".rstrip(), dim=True, with_agent=True)
    emit_event({"type": "agent_tool", "agent": agent, "tool": str(name), "detail": clean[:300]})


def first_value(d):
    if isinstance(d, str):
        try:
            d = json.loads(d)
        except (ValueError, TypeError):
            return ""
    if not isinstance(d, dict):
        return ""
    for k in (
        "file_path", "path", "Path", "AbsolutePath", "TargetFile", "DirectoryPath", "SearchPath",
        "pattern", "Query", "query", "command", "CommandLine", "cmd", "url", "description",
    ):
        val = d.get(k)
        if isinstance(val, str) and val:
            return val
    return next((v for v in d.values() if isinstance(v, str) and v), "")


def format_cmd(cmd):
    if isinstance(cmd, list):
        return " ".join(str(x) for x in cmd)
    return str(cmd or "")


blocks = {}
try:
    for line in sys.stdin:
        line = line.rstrip("\r\n")
        if not line:
            if agent == "gemini" and final:
                text("\n")
                final.append("")
            continue

        j = None
        if line.startswith("{"):
            try:
                parsed = json.loads(line)
                if isinstance(parsed, dict):
                    j = parsed
            except ValueError:
                j = None

        if j is None:  # plain text: gemini fallback output, or CLI error/noise
            if NOISE_RE.match(line):
                continue
            if agent == "gemini":
                text(line + "\n")
                final.append(line)
            else:
                raw.append(line)
                text(line + "\n")
            continue

        if agent == "claude":
            record_session(j.get("session_id"))
            t = j.get("type")
            if t == "system":
                record_model(j.get("model"))
            elif t == "assistant":
                record_model((j.get("message") or {}).get("model"))
            elif t == "stream_event":
                e = j.get("event") or {}
                et = e.get("type")
                i = e.get("index")
                if et == "message_start":
                    record_model((e.get("message") or {}).get("model"))
                elif et == "content_block_start":
                    cb = e.get("content_block") or {}
                    blocks[i] = {"type": cb.get("type"), "name": cb.get("name") or "tool", "json": ""}
                elif et == "content_block_delta":
                    d = e.get("delta") or {}
                    dt = d.get("type")
                    if dt == "text_delta":
                        text(d.get("text") or "", record_delta=True)
                    elif dt == "input_json_delta" and i in blocks:
                        blocks[i]["json"] += d.get("partial_json") or ""
                elif et == "content_block_stop":
                    b = blocks.pop(i, None)
                    if b and b["type"] == "tool_use":
                        activity(b["name"], first_value(b["json"]))
                    else:
                        flush()
                elif et == "error":
                    err = (e.get("error") or {}).get("message") or e.get("message") or "stream error"
                    activity("⚠", err)
                    errors.append(str(err))
                    raw.append(str(err))
            elif t == "result":
                mu = j.get("modelUsage")
                if isinstance(mu, dict) and mu:
                    record_model(next(iter(mu.keys())))
                res = j.get("result")
                if j.get("is_error"):
                    errs = j.get("errors")
                    msg = "; ".join(str(x) for x in errs) if isinstance(errs, list) and errs else (res or "error")
                    activity("⚠", msg)
                    errors.append(str(msg))
                    raw.append(str(msg))
                elif isinstance(res, str) and res.strip():
                    if not streamed:
                        text(res + "\n")
                    final = [res]
            elif t == "error":
                err = (j.get("error") or {}).get("message") or j.get("message") or "error"
                activity("⚠", err)
                errors.append(str(err))
                raw.append(str(err))

        elif agent == "agy":
            record_session(j.get("conversation_id"))
            ev = j.get("event")
            if ev == "init":
                init_obj = j.get("init") or {}
                record_session(j.get("conversation_id") or init_obj.get("conversation_id"))
                record_model(j.get("model") or init_obj.get("model") or init_obj.get("model_name"))
                emit_event({"type": "agent_tool", "agent": agent, "tool": "init", "detail": "connected"})
            elif ev == "step_update":
                su = j.get("step_update") or {}
                st = su.get("step_type")
                if st == "tool" and su.get("state") == "ACTIVE":
                    ti = su.get("tool_info") or {}
                    name = su.get("tool_name") or ti.get("name") or "tool"
                    activity(name, first_value(ti.get("parameters") or {}))
                elif st == "agent_response":
                    if su.get("text_delta"):
                        text(su["text_delta"], record_delta=True)
                    if su.get("state") == "DONE":
                        flush()
            elif ev == "result":
                r = j.get("result") or {}
                record_session(r.get("conversation_id"))
                err = r.get("error")
                if err:
                    activity("⚠", err)
                    errors.append(str(err))
                    raw.append(str(err))
                else:
                    ans = r.get("response") or r.get("status") or ""
                    if ans:
                        if not streamed:
                            text(ans + "\n")
                        final = [ans]
            elif ev == "error":
                err = j.get("error") or j.get("message") or "error"
                activity("⚠", err)
                errors.append(str(err))
                raw.append(str(err))

        elif agent == "codex":
            record_session(j.get("thread_id") or j.get("session_id"))
            record_model(j.get("model"))
            m = j.get("msg")
            if isinstance(m, dict):
                record_session(m.get("session_id") or m.get("thread_id"))
                record_model(m.get("model"))
                t = m.get("type")
                if t == "agent_message":
                    msg = m.get("message") or ""
                    text(msg + "\n")
                    final.append(msg)
                elif t == "agent_message_delta":
                    text(m.get("delta") or "", record_delta=True)
                elif t == "exec_command_begin":
                    activity("run", format_cmd(m.get("command")))
                elif t == "patch_apply_begin":
                    activity("patch", first_value(m.get("changes") or m))
                elif t == "mcp_tool_call_begin":
                    inv = m.get("invocation") or {}
                    activity(inv.get("tool") or "tool", first_value(inv.get("arguments") or {}))
                elif t in ("background_event", "error", "stream_error"):
                    err = m.get("message") or ""
                    activity("⚠", err)
                    if t in ("error", "stream_error") and err:
                        errors.append(err)
                        raw.append(err)
                continue

            # Top-level event schema emitted by newer `codex exec --json` versions
            t = j.get("type")
            item = j.get("item") if isinstance(j.get("item"), dict) else {}
            itype = item.get("type")
            if t == "item.started" and itype == "command_execution":
                activity("run", format_cmd(item.get("command")))
            elif t == "item.completed":
                if itype in ("agent_message", "assistant_message"):
                    msg = item.get("text") or item.get("message") or ""
                    if msg:
                        text(msg + "\n")
                        final.append(msg)
                elif itype == "file_change":
                    changes = item.get("changes")
                    first_path = changes[0].get("path", "") if isinstance(changes, list) and changes and isinstance(changes[0], dict) else ""
                    activity("edit", first_path)
            elif t in ("error", "turn.failed"):
                err = (j.get("error") or {}).get("message") if isinstance(j.get("error"), dict) else (j.get("message") or j.get("error") or "")
                if err:
                    activity("⚠", err)
                    errors.append(str(err))
                    raw.append(str(err))

        elif agent == "gemini":
            record_session(j.get("session_id"))
            t = j.get("type")
            if t == "init":
                record_session(j.get("session_id"))
                record_model(j.get("model"))
            elif t == "message":
                if j.get("role") == "assistant":
                    chunk = j.get("content") or j.get("text") or ""
                    if chunk:
                        text(str(chunk), record_delta=True)
                        if not j.get("delta"):
                            final.append(str(chunk))
            elif t == "tool_use":
                activity(j.get("tool_name") or j.get("name") or "tool", first_value(j.get("parameters") or j.get("arguments") or {}))
            elif t == "result":
                if j.get("status") == "error" or j.get("error"):
                    err = (j.get("error") or {}).get("message") if isinstance(j.get("error"), dict) else (j.get("error") or "error")
                    activity("⚠", err)
                    errors.append(str(err))
                    raw.append(str(err))
                else:
                    res = j.get("response") or j.get("result") or ""
                    if isinstance(res, str) and res.strip():
                        final = [res]
            elif t == "error":
                err = (j.get("error") or {}).get("message") if isinstance(j.get("error"), dict) else (j.get("message") or j.get("error") or "error")
                activity("⚠", err)
                errors.append(str(err))
                raw.append(str(err))
            else:
                msg = j.get("response") or j.get("text") or j.get("message") or ""
                if msg:
                    text(str(msg) + "\n")
                    final.append(str(msg))
finally:
    flush()
    os.close(fd)
    if ev_fd >= 0:
        os.close(ev_fd)

clean_answer = (
    "\n".join(x for x in final if x).strip()
    or "".join(streamed).strip()
)
answer = clean_answer or "\n".join(x for x in raw if x).strip()

# Mark failure if we got only structured errors, empty output, or a short quota/auth error message.
fail_reason = ""
if not answer:
    fail_reason = "; ".join(errors) if errors else "no output"
elif not clean_answer and errors:
    fail_reason = "; ".join(errors)
elif len(answer) < 500 and FATAL_ERROR_RE.search(answer):
    fail_reason = " ".join(answer.splitlines()).strip()[:200]

if session_file and session_id:
    try:
        parent = os.path.dirname(session_file)
        if parent:
            os.makedirs(parent, exist_ok=True)
        with open(session_file, "w", encoding="utf-8") as sf:
            sf.write(session_id + "\n")
    except OSError:
        pass

if resolved_model:
    try:
        with open(outfile + ".model", "w", encoding="utf-8") as mf:
            mf.write(resolved_model + "\n")
    except OSError:
        pass

if fail_reason:
    try:
        with open(outfile + ".failed", "w", encoding="utf-8") as ff:
            ff.write(fail_reason + "\n")
    except OSError:
        pass

try:
    with open(outfile, "w", encoding="utf-8") as f:
        f.write(answer + "\n" if answer else "")
except OSError as exc:
    sys.stderr.write(f"knife-stream.py: cannot write {outfile!r}: {exc}\n")
    sys.exit(1)
