#!/usr/bin/env python3
"""Personal Claude Code account router (`clauto`) for Knife Terminal.

Standard library only. Each account keeps its own official Claude Code sign-in
folder (selected via CLAUDE_CONFIG_DIR; unset for the default ~/.claude account).
No token ever leaves its folder.

Behavior:
- Reads every account's live usage via `claude -p "/usage"` (zero model cost).
- Picks the eligible account whose weekly window resets soonest (so capacity
  that would expire unused gets used first).
- Skips accounts that are signed out, have paid extra usage enabled, have <10%
  of their weekly window left (>=90% used), are past 85% of their 5-hour
  window, or were left earlier in this session before their window reset.
- Runs `claude` with `--settings` (installing clauto-hook.py) and
  `--append-system-prompt-file` (standing wrap-up instruction).
- When usage hits 90%: hook injects a reminder.
- When usage hits 95%: hook tells Claude to wrap up and stop; on Stop, the
  router acquires a global handoff lock, re-reads live usage across accounts,
  waits briefly for any unsent draft, sends plain SIGTERM so Claude saves its
  session cleanly, builds a zero-model-call recap from the JSONL transcript,
  syncs project memory & folder trust, and launches a fresh session on the next
  account reading the recap.

Subcommands:
    clauto [claude args...]                 route automatically + auto-handoff
    clauto --account <id> [claude args...]  start on a specific account
    clauto --no-handoff [claude args...]    pick best account, disable auto-handoff
    clauto status [--json] [--refresh]      show live usage across all accounts
    clauto pick [--json] [--model M]        output best eligible account
"""
import argparse
import datetime
import fcntl
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time


HOME = os.path.expanduser("~")
KNIFE_DIR = os.path.join(HOME, ".knife")
ACCOUNTS_FILE = os.path.join(KNIFE_DIR, "claude-accounts.json")
ROUTER_DIR = os.path.join(KNIFE_DIR, "router")
CACHE_FILE = os.path.join(ROUTER_DIR, "usage-cache.json")
LOCK_FILE = os.path.join(ROUTER_DIR, "handoff.lock")
RECAPS_DIR = os.path.join(ROUTER_DIR, "recaps")
STATE_DIR = os.path.join(ROUTER_DIR, "sessions")

WEEK_SKIP_PCT = 90          # skip starting when <10% of week left
SESSION_SKIP_PCT = 85       # skip starting when past 85% of 5-hour window
REMIND_PCT = 90             # gentle reminder threshold during a turn
WRAP_PCT = 95               # wrap-up & handoff threshold
MAX_MOVES_PER_HOUR = 6      # loop breaker
HANDOFF_GRACE_SECS = 4      # short pause before SIGTERM so user sees notice

SCRIPT_DIR = os.path.dirname(os.path.realpath(__file__))
HOOK_SCRIPT = os.path.join(SCRIPT_DIR, "clauto-hook.py")


def ensure_dirs():
    for d in (KNIFE_DIR, ROUTER_DIR, RECAPS_DIR, STATE_DIR):
        os.makedirs(d, exist_ok=True)


def expand_path(p):
    return os.path.expanduser(p) if isinstance(p, str) and p else None


def account_files_dir(acct):
    cd = expand_path(acct.get("config_dir"))
    return cd if cd else os.path.join(HOME, ".claude")


def account_claude_json(acct):
    cd = expand_path(acct.get("config_dir"))
    return os.path.join(cd, ".claude.json") if cd else os.path.join(HOME, ".claude.json")


def account_env(acct, base_env=None):
    env = dict(base_env if base_env is not None else os.environ)
    cd = expand_path(acct.get("config_dir"))
    if cd:
        env["CLAUDE_CONFIG_DIR"] = cd
    else:
        env.pop("CLAUDE_CONFIG_DIR", None)
    return env


def discover_default_accounts():
    """Auto-discover local personal Claude Code folders (~/.claude and ~/.claude-worker)."""
    found = []
    if os.path.isdir(os.path.join(HOME, ".claude")):
        found.append({
            "id": "main",
            "label": "Account 1",
            "config_dir": None,  # unset CLAUDE_CONFIG_DIR so ~/.claude.json is used
        })
    worker = os.path.join(HOME, ".claude-worker")
    if os.path.isdir(worker):
        found.append({
            "id": "worker",
            "label": "Account 2",
            "config_dir": "~/.claude-worker",
        })
    return found


def load_accounts():
    ensure_dirs()
    if os.path.isfile(ACCOUNTS_FILE):
        try:
            data = json.load(open(ACCOUNTS_FILE, encoding="utf-8"))
            accts = data.get("accounts") if isinstance(data, dict) else data
            if isinstance(accts, list) and accts:
                return accts
        except Exception:
            pass
    accts = discover_default_accounts()
    if accts:
        try:
            with open(ACCOUNTS_FILE, "w", encoding="utf-8") as f:
                json.dump({"accounts": accts}, f, indent=2)
        except OSError:
            pass
    return accts


def claude_bin():
    return shutil.which("claude") or os.path.join(HOME, ".local", "bin", "claude")


def read_configured_model(acct):
    p = os.path.join(account_files_dir(acct), "settings.json")
    try:
        d = json.load(open(p, encoding="utf-8"))
        m = str(d.get("model") or "").strip().lower()
        if m.startswith("claude-"):
            m = m[7:]
        return m
    except Exception:
        return ""


def parse_reset_time(reset_str, now=None):
    """Parse Claude /usage reset phrases like 'Dec 22 at 1pm' or 'Dec 21 at 11:20am' to epoch secs."""
    if not reset_str:
        return None
    now_dt = datetime.datetime.fromtimestamp(now if now is not None else time.time())
    clean = re.sub(r"\s*\([^)]*\)\s*", "", reset_str).strip()

    # Relative form: 'in 2h 30m', 'in 45m', 'in 2d 3h'
    m_rel = re.match(r"^(?:in\s+)?(?:(\d+)d)?\s*(?:(\d+)h)?\s*(?:(\d+)m)?$", clean, re.I)
    if m_rel and any(m_rel.groups()):
        days = int(m_rel.group(1) or 0)
        hrs = int(m_rel.group(2) or 0)
        mins = int(m_rel.group(3) or 0)
        return (now_dt + datetime.timedelta(days=days, hours=hrs, minutes=mins)).timestamp()

    # Calendar form: 'Dec 22 at 1pm', 'Dec 21 at 11:20am', 'Jan 2, 2pm'
    m_cal = re.match(
        r"^([A-Za-z]{3,9})\s+(\d{1,2})(?:\s+at|\s*,)?\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)?$",
        clean, re.I
    )
    if m_cal:
        mon_s, day_s, hr_s, min_s, ampm = m_cal.groups()
        months = {
            "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
            "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12,
        }
        mon = months.get(mon_s[:3].lower())
        if mon:
            day = int(day_s)
            hr = int(hr_s)
            minute = int(min_s or 0)
            if ampm:
                ap = ampm.lower()
                if ap == "pm" and hr < 12:
                    hr += 12
                elif ap == "am" and hr == 12:
                    hr = 0
            year = now_dt.year
            try:
                cand = datetime.datetime(year, mon, day, hr, minute)
            except ValueError:
                return None
            # Handle year rollover (e.g. Dec 29 → Jan 3)
            if cand < now_dt - datetime.timedelta(days=30):
                try:
                    cand = datetime.datetime(year + 1, mon, day, hr, minute)
                except ValueError:
                    pass
            return cand.timestamp()

    # Time-only form: '11am', '2:30pm'
    m_tm = re.match(r"^(\d{1,2})(?::(\d{2}))?\s*(am|pm)$", clean, re.I)
    if m_tm:
        hr = int(m_tm.group(1))
        minute = int(m_tm.group(2) or 0)
        ap = m_tm.group(3).lower()
        if ap == "pm" and hr < 12:
            hr += 12
        elif ap == "am" and hr == 12:
            hr = 0
        cand = now_dt.replace(hour=hr, minute=minute, second=0, microsecond=0)
        if cand <= now_dt:
            cand += datetime.timedelta(days=1)
        return cand.timestamp()

    return None


def parse_usage_text(text, now=None):
    """Parse `claude -p "/usage"` stdout/stderr into structured usage metrics."""
    clean = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", text or "")
    out = {
        "signed_in": True,
        "extra_usage": False,
        "session_pct": None,
        "session_reset": "",
        "session_reset_ts": None,
        "week_pct": None,
        "week_reset": "",
        "week_reset_ts": None,
        "model_buckets": {},  # lowercase name -> {pct, reset, reset_ts}
        "error": "",
    }

    if re.search(r"not logged in|please (log|sign) in|invalid api key|authentication failed|unauthenticated|claude auth login", clean, re.I):
        out["signed_in"] = False
        out["error"] = "not signed in"
        return out

    if re.search(r"configuration file not found", clean, re.I) and "Current session:" not in clean:
        out["signed_in"] = False
        out["error"] = "config missing"
        return out

    # Detect paid extra usage / overage enabled (rule: never spend paid credits)
    if re.search(r"extra usage\s*[:·-]?\s*(on|enabled|active)|paying for extra usage|extra usage:\s*\$[0-9]|overage.*enabled", clean, re.I):
        if not re.search(r"extra usage\s*[:·-]?\s*(off|disabled|not enabled)", clean, re.I):
            out["extra_usage"] = True

    for raw_line in clean.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        # Current session: 3% used · 49m of 5h · resets Dec 21 at 11am (Asia/Shanghai)
        ms = re.search(r"Current session:\s*(\d+)%\s*used(?:.*?resets\s+(.+))?$", line, re.I)
        if ms:
            out["session_pct"] = int(ms.group(1))
            rstr = (ms.group(2) or "").strip()
            out["session_reset"] = rstr
            out["session_reset_ts"] = parse_reset_time(rstr, now=now)
            continue

        # Current week (all models): 60% used · day 6 of 7 · resets Dec 22 at 1pm (Asia/Shanghai)
        mw = re.search(r"Current week\s*\(([^)]+)\):\s*(\d+)%\s*used(?:.*?resets\s+(.+))?$", line, re.I)
        if mw:
            bucket = mw.group(1).strip().lower()
            pct = int(mw.group(2))
            rstr = (mw.group(3) or "").strip()
            rts = parse_reset_time(rstr, now=now)
            if bucket == "all models" or bucket == "all":
                out["week_pct"] = pct
                out["week_reset"] = rstr
                out["week_reset_ts"] = rts
            else:
                out["model_buckets"][bucket] = {"pct": pct, "reset": rstr, "reset_ts": rts}
            continue

        # Fallback: "Current week: 40% used · resets ..."
        mw2 = re.search(r"Current week:\s*(\d+)%\s*used(?:.*?resets\s+(.+))?$", line, re.I)
        if mw2 and out["week_pct"] is None:
            out["week_pct"] = int(mw2.group(1))
            rstr = (mw2.group(2) or "").strip()
            out["week_reset"] = rstr
            out["week_reset_ts"] = parse_reset_time(rstr, now=now)

    if out["session_pct"] is None and out["week_pct"] is None:
        out["signed_in"] = False
        first_err = next((l.strip() for l in clean.splitlines() if l.strip()), "unable to read /usage")
        out["error"] = first_err[:120]
    return out


def fetch_auth_email(acct):
    """Best-effort account email & plan from `claude auth status` (cached beside usage)."""
    try:
        r = subprocess.run(
            [claude_bin(), "auth", "status"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=account_env(acct),
            timeout=10,
        )
        d = json.loads(r.stdout or "{}")
        return {
            "logged_in": bool(d.get("loggedIn")),
            "email": str(d.get("email") or ""),
            "plan": str(d.get("planTier") or d.get("subscriptionType") or ""),
        }
    except Exception:
        return {"logged_in": None, "email": "", "plan": ""}


def read_usage_live(acct, include_auth=False):
    """Read live usage for one account using `claude -p "/usage"` (zero model cost)."""
    now = time.time()
    try:
        r = subprocess.run(
            [claude_bin(), "-p", "/usage"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            env=account_env(acct),
            timeout=15,
        )
        u = parse_usage_text(r.stdout, now=now)
    except subprocess.TimeoutExpired:
        u = {"signed_in": False, "extra_usage": False, "session_pct": None, "week_pct": None,
             "session_reset": "", "session_reset_ts": None, "week_reset": "", "week_reset_ts": None,
             "model_buckets": {}, "error": "timed out reading /usage"}
    except Exception as exc:
        u = {"signed_in": False, "extra_usage": False, "session_pct": None, "week_pct": None,
             "session_reset": "", "session_reset_ts": None, "week_reset": "", "week_reset_ts": None,
             "model_buckets": {}, "error": str(exc)[:120]}

    u["checked_at"] = now
    u["configured_model"] = read_configured_model(acct)
    if include_auth:
        auth = fetch_auth_email(acct)
        if auth["email"]:
            u["email"] = auth["email"]
        if auth["plan"]:
            u["plan"] = auth["plan"]
        if auth["logged_in"] is False:
            u["signed_in"] = False
            u["error"] = "not signed in"
    return u


def load_cache():
    try:
        return json.load(open(CACHE_FILE, encoding="utf-8"))
    except Exception:
        return {}


def save_cache(cache):
    ensure_dirs()
    tmp = CACHE_FILE + f".{os.getpid()}.tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(cache, f, indent=2)
        os.replace(tmp, CACHE_FILE)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass


def get_account_usage(acct, max_age=25, include_auth=False):
    cache = load_cache()
    aid = acct["id"]
    cached = cache.get(aid)
    now = time.time()
    if cached and max_age > 0 and (now - cached.get("checked_at", 0)) < max_age:
        if not include_auth or cached.get("email"):
            return cached
    fresh = read_usage_live(acct, include_auth=include_auth or not (cached and cached.get("email")))
    if cached and not fresh.get("email") and cached.get("email"):
        fresh["email"] = cached["email"]
    if cached and not fresh.get("plan") and cached.get("plan"):
        fresh["plan"] = cached["plan"]
    cache[aid] = fresh
    save_cache(cache)
    return fresh


def model_bucket_for(usage, requested_model=""):
    """Return matching model-specific weekly bucket (e.g. 'fable' when using fable) if any."""
    target = (requested_model or usage.get("configured_model") or "").lower()
    if not target:
        return None, None
    for bname, binfo in (usage.get("model_buckets") or {}).items():
        if bname in target or target in bname:
            return bname, binfo
    return None, None


def evaluate_account(acct, usage, requested_model="", left_until=None, now=None):
    """Return (eligible: bool, reason: str, sort_key: tuple)."""
    now = now if now is not None else time.time()
    aid = acct["id"]
    if left_until and aid in left_until and now < left_until[aid]:
        rem_m = max(1, int((left_until[aid] - now) / 60))
        return False, f"left earlier (resets in {rem_m}m)", (9, 1e18, 999, 999)
    if not usage.get("signed_in"):
        return False, usage.get("error") or "not signed in", (9, 1e18, 999, 999)
    if usage.get("extra_usage"):
        return False, "paid extra usage enabled", (9, 1e18, 999, 999)

    wk = usage.get("week_pct")
    sess = usage.get("session_pct")
    if wk is not None and wk >= WEEK_SKIP_PCT:
        return False, f"week {wk}% used (<10% left)", (9, usage.get("week_reset_ts") or 1e18, wk, sess or 0)
    if sess is not None and sess > SESSION_SKIP_PCT:
        return False, f"5h window {sess}% used (>85%)", (9, usage.get("session_reset_ts") or 1e18, wk or 0, sess)

    bname, binfo = model_bucket_for(usage, requested_model)
    if binfo and binfo.get("pct") is not None and binfo["pct"] >= WEEK_SKIP_PCT:
        return False, f"{bname} week {binfo['pct']}% used", (9, binfo.get("reset_ts") or 1e18, binfo["pct"], sess or 0)

    # Soonest weekly reset goes first — capacity that would expire unused gets used first!
    reset_ts = usage.get("week_reset_ts") or (now + 30 * 86400)
    return True, "ready", (0, reset_ts, wk or 0, sess or 0)


def pick_best_account(accounts, requested_model="", left_until=None, max_age=25, include_auth=False):
    """Evaluate all accounts and return (chosen_acct_or_None, rows_list)."""
    rows = []
    now = time.time()
    for acct in accounts:
        u = get_account_usage(acct, max_age=max_age, include_auth=include_auth)
        ok, reason, sk = evaluate_account(acct, u, requested_model=requested_model, left_until=left_until, now=now)
        rows.append({
            "account": acct,
            "usage": u,
            "eligible": ok,
            "reason": reason,
            "sort_key": sk,
        })
    eligible = [r for r in rows if r["eligible"]]
    eligible.sort(key=lambda r: r["sort_key"])
    chosen = eligible[0]["account"] if eligible else None
    return chosen, rows


def soonest_reset_summary(rows):
    cands = []
    for r in rows:
        u = r["usage"]
        for key in ("session_reset_ts", "week_reset_ts"):
            ts = u.get(key)
            if ts and ts > time.time():
                label = u.get("session_reset") if key == "session_reset_ts" else u.get("week_reset")
                cands.append((ts, r["account"]["id"], label))
    if not cands:
        return "unknown reset time"
    cands.sort(key=lambda x: x[0])
    _, aid, lbl = cands[0]
    return f"{aid} resets {lbl}"


# ─── Zero-model-call recap builder & cross-account memory/trust sync ───

def slug_for_cwd(cwd):
    return "".join(ch if ch.isalnum() else "-" for ch in cwd)


def build_recap_from_transcript(transcript_path, cwd, from_label, to_label, reason):
    """Build a concise handoff recap directly from the local JSONL transcript (no model call).

    Carries over: last 10 user messages, last 10 Claude replies, files edited, and open to-dos.
    """
    user_msgs = []
    assistant_msgs = []
    edited_files = []
    edited_seen = set()
    open_todos = []

    if transcript_path and os.path.isfile(transcript_path):
        try:
            with open(transcript_path, "r", encoding="utf-8", errors="replace") as f:
                for raw in f:
                    raw = raw.strip()
                    if not raw or not raw.startswith("{"):
                        continue
                    try:
                        obj = json.loads(raw)
                    except ValueError:
                        continue
                    t = obj.get("type")
                    msg = obj.get("message") or {}
                    content = msg.get("content")
                    if t == "user" and not obj.get("isMeta") and not obj.get("isSidechain"):
                        text = ""
                        if isinstance(content, str):
                            text = content.strip()
                        elif isinstance(content, list):
                            parts = [b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text"]
                            text = "\n".join(p for p in parts if p).strip()
                        if text and not re.match(r"^(<[a-z-]+>|\[Request interrupted|Caveat:)", text, re.I):
                            user_msgs.append(text[:1200])
                    elif t == "assistant" and isinstance(content, list):
                        atext_parts = []
                        for b in content:
                            if not isinstance(b, dict):
                                continue
                            bt = b.get("type")
                            if bt == "text" and b.get("text"):
                                atext_parts.append(b["text"].strip())
                            elif bt == "tool_use":
                                name = str(b.get("name") or "")
                                inp = b.get("input") if isinstance(b.get("input"), dict) else {}
                                if name in ("Edit", "Write", "MultiEdit", "NotebookEdit"):
                                    fp = inp.get("file_path") or inp.get("path") or inp.get("notebook_path")
                                    if isinstance(fp, str) and fp and fp not in edited_seen:
                                        edited_seen.add(fp)
                                        edited_files.append(fp)
                                elif name == "TodoWrite" and isinstance(inp.get("todos"), list):
                                    open_todos = [
                                        f"- [{ 'x' if td.get('status') == 'completed' else '~' if td.get('status') == 'in_progress' else ' ' }] {td.get('content', '')}"
                                        for td in inp["todos"]
                                        if isinstance(td, dict) and td.get("content")
                                    ]
                        joined = "\n".join(p for p in atext_parts if p).strip()
                        if joined:
                            assistant_msgs.append(joined[:1600])
        except OSError:
            pass

    lines = [
        "# Account Handoff Recap",
        "",
        f"- **From:** `{from_label}` → **To:** `{to_label}`",
        f"- **Reason:** {reason}",
        f"- **Working directory:** `{cwd}`",
        f"- **Time:** {datetime.datetime.now().strftime('%Y-%m-%d %H:%M:%S')}",
        "",
    ]

    if edited_files:
        lines.append("## Files edited in previous session")
        for fp in edited_files[-40:]:
            lines.append(f"- `{fp}`")
        lines.append("")

    if open_todos:
        lines.append("## Open to-dos")
        lines.extend(open_todos)
        lines.append("")

    if user_msgs:
        lines.append("## Last user messages (up to 10)")
        for idx, m in enumerate(user_msgs[-10:], 1):
            lines.append(f"### User {idx}")
            lines.append(m)
            lines.append("")

    if assistant_msgs:
        lines.append("## Last Claude replies (up to 10)")
        for idx, m in enumerate(assistant_msgs[-10:], 1):
            lines.append(f"### Claude {idx}")
            lines.append(m)
            lines.append("")

    lines.append("Continue seamlessly from where the previous session stopped without re-explaining the handoff unless asked.")

    ensure_dirs()
    recap_path = os.path.join(RECAPS_DIR, f"handoff-{int(time.time())}-{os.getpid()}.md")
    with open(recap_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    return recap_path


def sync_project_memory(src_acct, dst_acct, cwd):
    """Copy Claude's saved project memory files between accounts (newer/missing only)."""
    slug = slug_for_cwd(cwd)
    src_mem = os.path.join(account_files_dir(src_acct), "projects", slug, "memory")
    dst_mem = os.path.join(account_files_dir(dst_acct), "projects", slug, "memory")
    if not os.path.isdir(src_mem):
        return
    os.makedirs(dst_mem, exist_ok=True)
    for name in os.listdir(src_mem):
        sp = os.path.join(src_mem, name)
        dp = os.path.join(dst_mem, name)
        if not os.path.isfile(sp):
            continue
        try:
            if not os.path.exists(dp) or os.path.getmtime(sp) > os.path.getmtime(dp):
                shutil.copy2(sp, dp)
        except OSError:
            pass


def ensure_folder_trust(acct, cwd):
    """Mark `cwd` trusted in target account's .claude.json so the handoff never prompts for trust."""
    cjson = account_claude_json(acct)
    os.makedirs(os.path.dirname(cjson), exist_ok=True)
    data = {}
    if os.path.isfile(cjson):
        try:
            loaded = json.load(open(cjson, encoding="utf-8"))
            if isinstance(loaded, dict):
                data = loaded
        except Exception:
            return  # never clobber an unreadable .claude.json
    projects = data.setdefault("projects", {})
    if not isinstance(projects, dict):
        return
    entry = projects.setdefault(cwd, {})
    if isinstance(entry, dict) and not entry.get("hasTrustDialogAccepted"):
        entry["hasTrustDialogAccepted"] = True
        tmp = cjson + f".{os.getpid()}.tmp"
        try:
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(data, f, indent=2)
            os.replace(tmp, cjson)
        except OSError:
            try:
                os.unlink(tmp)
            except OSError:
                pass


def write_runtime_hooks_settings(session_dir, acct):
    """Write a temporary --settings JSON adding clauto-hook.py on PostToolUse, UserPromptSubmit, Stop."""
    cmd = f"python3 -I {shlex.quote(HOOK_SCRIPT)}"
    entry = [{"matcher": "", "hooks": [{"type": "command", "command": cmd}]}]
    cfg = {
        "hooks": {
            "PostToolUse": entry,
            "UserPromptSubmit": entry,
            "Stop": entry,
        }
    }
    path = os.path.join(session_dir, f"settings-{acct['id']}.json")
    with open(path, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2)
    return path


def write_wrap_prompt(session_dir):
    path = os.path.join(session_dir, "wrap-prompt.md")
    text = (
        "ACCOUNT ROUTER STANDING INSTRUCTION:\n"
        "This session is managed by an automatic personal account router. "
        "If a hook notice reports that this account has reached 95% usage, finish ONLY the single atomic step "
        "currently in progress, save any brief progress notes or updated to-dos, and stop your turn immediately "
        "so the router can hand your work off cleanly to the next personal account. Do not start a new multi-step task "
        "after a 95% wrap-up notice.\n"
    )
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    return path


def extract_cli_model(claude_args):
    for i, a in enumerate(claude_args):
        if a == "--model" and i + 1 < len(claude_args):
            return claude_args[i + 1]
        if a.startswith("--model="):
            return a.split("=", 1)[1]
    return ""


def strip_resume_args(claude_args):
    """When handing off to a fresh session on another account, keep model/permission flags but drop --resume/-c."""
    out = []
    skip_next = False
    for a in claude_args:
        if skip_next:
            skip_next = False
            continue
        if a in ("--resume", "-r", "--session-id"):
            skip_next = True
            continue
        if a in ("-c", "--continue"):
            continue
        if a.startswith("--resume=") or a.startswith("--session-id="):
            continue
        out.append(a)
    return out


def run_routed_session(accounts, pinned_id, allow_handoff, claude_args):
    ensure_dirs()
    req_model = extract_cli_model(claude_args)
    cwd = os.getcwd()
    left_until = {}  # acct_id -> reset_ts
    move_timestamps = []

    if pinned_id:
        matches = [a for a in accounts if a["id"] == pinned_id]
        if not matches:
            sys.stderr.write(f"clauto: unknown account '{pinned_id}' (available: {', '.join(a['id'] for a in accounts)})\n")
            return 2
        current = matches[0]
        cur_usage = get_account_usage(current, max_age=25, include_auth=True)
        print(f"clauto: starting on {current.get('label', current['id'])} ({cur_usage.get('email') or current['id']})")
    else:
        current, rows = pick_best_account(accounts, requested_model=req_model, max_age=25, include_auth=True)
        if not current:
            sys.stderr.write(f"clauto: no personal Claude account has headroom right now ({soonest_reset_summary(rows)}). Refusing paid extra usage.\n")
            return 1
        cur_row = next(r for r in rows if r["account"]["id"] == current["id"])
        u = cur_row["usage"]
        print(
            f"clauto: picked {current.get('label', current['id'])} ({u.get('email') or current['id']})"
            f" — week {u.get('week_pct', '?')}% · 5h {u.get('session_pct', '?')}%"
            + (f" · resets {u['week_reset']}" if u.get("week_reset") else "")
        )

    session_dir = tempfile.mkdtemp(prefix=f"sess-{os.getpid()}-", dir=STATE_DIR)
    wrap_prompt_file = write_wrap_prompt(session_dir)
    current_args = list(claude_args)
    handoff_prompt = None

    try:
        while True:
            ensure_folder_trust(current, cwd)
            settings_file = write_runtime_hooks_settings(session_dir, current)
            handoff_req = os.path.join(session_dir, "handoff_request.json")
            wrap_armed = os.path.join(session_dir, "wrap_armed")
            for f in (handoff_req, wrap_armed):
                try:
                    os.unlink(f)
                except OSError:
                    pass

            cmd = [claude_bin()]
            if allow_handoff and len(accounts) > 1:
                cmd += ["--settings", settings_file, "--append-system-prompt-file", wrap_prompt_file]
            cmd += current_args
            if handoff_prompt:
                cmd.append(handoff_prompt)

            env = account_env(current)
            env["CLAUTO_ACCOUNT_ID"] = current["id"]
            env["CLAUTO_ACCOUNT_DIR"] = expand_path(current.get("config_dir")) or ""
            env["CLAUTO_SESSION_DIR"] = session_dir
            env["CLAUTO_REMIND_PCT"] = str(REMIND_PCT)
            env["CLAUTO_WRAP_PCT"] = str(WRAP_PCT)
            env["CLAUTO_REQUESTED_MODEL"] = req_model

            proc = subprocess.Popen(cmd, env=env)
            handoff_data = None

            # Poll while child runs: detect handoff_request.json written by Stop hook
            while proc.poll() is None:
                if allow_handoff and len(accounts) > 1 and os.path.isfile(handoff_req):
                    try:
                        handoff_data = json.load(open(handoff_req, encoding="utf-8"))
                    except Exception:
                        handoff_data = {}
                    break
                time.sleep(0.35)

            if not handoff_data:
                return proc.returncode or 0

            # ─── Coordinated Handoff under global flock ───
            now = time.time()
            move_timestamps = [t for t in move_timestamps if (now - t) < 3600]
            if len(move_timestamps) >= MAX_MOVES_PER_HOUR:
                sys.stderr.write(f"\nclauto: stopped auto-handoff after {MAX_MOVES_PER_HOUR} moves in an hour.\n")
                try:
                    os.unlink(handoff_req)
                except OSError:
                    pass
                return proc.wait()

            # Mark current account left until its soonest reset window
            cur_u = read_usage_live(current, include_auth=False)
            reset_ts = cur_u.get("session_reset_ts") or cur_u.get("week_reset_ts") or (now + 3600)
            left_until[current["id"]] = max(reset_ts, now + 600)

            with open(LOCK_FILE, "w") as lf:
                fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
                try:
                    # Re-read live usage freshly under lock so concurrent tabs never pile onto one account
                    nxt, rows = pick_best_account(
                        accounts,
                        requested_model=req_model,
                        left_until=left_until,
                        max_age=0,
                        include_auth=False,
                    )
                    if not nxt:
                        sys.stderr.write(
                            f"\nclauto: {current['id']} reached {WRAP_PCT}%, and no other account has room "
                            f"({soonest_reset_summary(rows)}). Staying put.\n"
                        )
                        try:
                            os.unlink(handoff_req)
                        except OSError:
                            pass
                        # Wait for user's current session to end normally
                        return proc.wait()

                    # Short warning grace period so user can see the move (and Ctrl-C if typing)
                    sys.stderr.write(
                        f"\nclauto: {current.get('label', current['id'])} reached {WRAP_PCT}% — "
                        f"moving to {nxt.get('label', nxt['id'])} in {HANDOFF_GRACE_SECS}s…\n"
                    )
                    sys.stderr.flush()
                    time.sleep(HANDOFF_GRACE_SECS)

                    # Plain SIGTERM: Claude Code saves conversation and exits cleanly
                    if proc.poll() is None:
                        proc.send_signal(signal.SIGTERM)
                        try:
                            proc.wait(timeout=8)
                        except subprocess.TimeoutExpired:
                            proc.kill()
                            proc.wait()

                    recap = build_recap_from_transcript(
                        handoff_data.get("transcript_path", ""),
                        handoff_data.get("cwd") or cwd,
                        current.get("label", current["id"]),
                        nxt.get("label", nxt["id"]),
                        handoff_data.get("reason") or f"{current['id']} reached {WRAP_PCT}% usage",
                    )
                    sync_project_memory(current, nxt, handoff_data.get("cwd") or cwd)
                    ensure_folder_trust(nxt, handoff_data.get("cwd") or cwd)

                    move_timestamps.append(time.time())
                    current = nxt
                    current_args = strip_resume_args(current_args)
                    handoff_prompt = f"Read the handoff recap at {recap}, then continue where the last session left off."
                finally:
                    fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
    finally:
        shutil.rmtree(session_dir, ignore_errors=True)


def cmd_status(accounts, as_json=False, refresh=False, req_model=""):
    chosen, rows = pick_best_account(
        accounts,
        requested_model=req_model,
        max_age=0 if refresh else 25,
        include_auth=True,
    )
    payload = {
        "recommended": chosen["id"] if chosen else None,
        "soonest_reset": soonest_reset_summary(rows) if not chosen else "",
        "accounts": [
            {
                "id": r["account"]["id"],
                "label": r["account"].get("label") or r["account"]["id"],
                "config_dir": r["account"].get("config_dir"),
                "files_dir": account_files_dir(r["account"]),
                "email": r["usage"].get("email") or "",
                "plan": r["usage"].get("plan") or "",
                "configured_model": r["usage"].get("configured_model") or "",
                "signed_in": bool(r["usage"].get("signed_in")),
                "extra_usage": bool(r["usage"].get("extra_usage")),
                "session_pct": r["usage"].get("session_pct"),
                "session_reset": r["usage"].get("session_reset") or "",
                "week_pct": r["usage"].get("week_pct"),
                "week_reset": r["usage"].get("week_reset") or "",
                "week_reset_ts": r["usage"].get("week_reset_ts"),
                "model_buckets": r["usage"].get("model_buckets") or {},
                "eligible": r["eligible"],
                "reason": r["reason"],
                "error": r["usage"].get("error") or "",
            }
            for r in rows
        ],
    }
    if as_json:
        print(json.dumps(payload, ensure_ascii=False))
        return 0
    for a in payload["accounts"]:
        mark = "★" if a["id"] == payload["recommended"] else ("●" if a["eligible"] else "✖")
        who = f"{a['label']} ({a['email'] or a['id']})"
        if a["signed_in"]:
            buckets = "  ".join(f"{k}:{v['pct']}%" for k, v in a["model_buckets"].items())
            print(
                f"  {mark} {who:<42}  wk {a['week_pct']}%  5h {a['session_pct']}%  "
                f"{buckets}  [{a['reason']}]"
                + (f"  resets {a['week_reset']}" if a["week_reset"] else "")
            )
        else:
            print(f"  {mark} {who:<42}  [{a['reason']}]")
    if payload["recommended"]:
        print(f"Next session → {payload['recommended']} (soonest weekly reset with room)")
    else:
        print(f"No account has room ({payload['soonest_reset']})")
    return 0


def main():
    accounts = load_accounts()
    argv = sys.argv[1:]
    if argv and argv[0] == "status":
        p = argparse.ArgumentParser(prog="clauto status")
        p.add_argument("--json", action="store_true")
        p.add_argument("--refresh", action="store_true")
        p.add_argument("--model", default="")
        ns = p.parse_args(argv[1:])
        sys.exit(cmd_status(accounts, as_json=ns.json, refresh=ns.refresh, req_model=ns.model))

    if argv and argv[0] == "pick":
        p = argparse.ArgumentParser(prog="clauto pick")
        p.add_argument("--json", action="store_true")
        p.add_argument("--refresh", action="store_true")
        p.add_argument("--model", default="")
        ns = p.parse_args(argv[1:])
        chosen, rows = pick_best_account(accounts, requested_model=ns.model, max_age=0 if ns.refresh else 25)
        if not chosen:
            if ns.json:
                print(json.dumps({"id": None, "config_dir": None, "soonest_reset": soonest_reset_summary(rows)}))
            sys.exit(1)
        out = {
            "id": chosen["id"],
            "label": chosen.get("label") or chosen["id"],
            "config_dir": expand_path(chosen.get("config_dir")),
            "files_dir": account_files_dir(chosen),
        }
        print(json.dumps(out) if ns.json else (out["config_dir"] or ""))
        sys.exit(0)

    pinned = None
    allow_handoff = True
    claude_args = []
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--account" and i + 1 < len(argv):
            pinned = argv[i + 1]
            i += 2
            continue
        if a.startswith("--account="):
            pinned = a.split("=", 1)[1]
            i += 1
            continue
        if a == "--no-handoff":
            allow_handoff = False
            i += 1
            continue
        claude_args = argv[i:]
        break

    sys.exit(run_routed_session(accounts, pinned, allow_handoff, claude_args))


if __name__ == "__main__":
    main()
