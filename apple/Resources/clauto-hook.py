#!/usr/bin/env python3
"""Claude Code hook companion for `clauto.py`.

Runs on PostToolUse, UserPromptSubmit, and Stop inside a `clauto`-managed session.
Compares live account usage (throttled via cache) against the 90% reminder and
95% wrap-up thresholds. Never answers questions or fakes keypresses.
"""
import json
import os
import sys
import time

SCRIPT_DIR = os.path.dirname(os.path.realpath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import clauto  # noqa: E402


def main():
    raw = sys.stdin.read()
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except ValueError:
        payload = {}

    acct_id = os.environ.get("CLAUTO_ACCOUNT_ID", "")
    acct_dir = os.environ.get("CLAUTO_ACCOUNT_DIR", "") or None
    sess_dir = os.environ.get("CLAUTO_SESSION_DIR", "")
    remind_pct = int(os.environ.get("CLAUTO_REMIND_PCT", "90") or 90)
    wrap_pct = int(os.environ.get("CLAUTO_WRAP_PCT", "95") or 95)
    req_model = os.environ.get("CLAUTO_REQUESTED_MODEL", "")

    if not acct_id or not sess_dir or not os.path.isdir(sess_dir):
        sys.exit(0)

    ev = payload.get("hook_event_name") or ""
    tool = payload.get("tool_name") or ""

    # Never interrupt an interactive question to the user
    if tool == "AskUserQuestion":
        sys.exit(0)

    acct = {"id": acct_id, "config_dir": acct_dir}
    wrap_armed_file = os.path.join(sess_dir, "wrap_armed")
    reminded_file = os.path.join(sess_dir, "reminded")
    handoff_req_file = os.path.join(sess_dir, "handoff_request.json")

    # Always check freshly on Stop (zero token cost, catches 95% at end of every turn).
    # Mid-turn tool bursts throttle via CLAUTO_PROBE_TTL (default 45s).
    mid_ttl = int(os.environ.get("CLAUTO_PROBE_TTL", "45") or 45)
    max_age = 0 if ev == "Stop" else mid_ttl
    usage = clauto.get_account_usage(acct, max_age=max_age, include_auth=False)
    if not usage.get("signed_in"):
        sys.exit(0)

    wk = usage.get("week_pct") or 0
    sess = usage.get("session_pct") or 0
    bname, binfo = clauto.model_bucket_for(usage, req_model)
    mb_pct = (binfo or {}).get("pct") or 0
    peak = max(wk, sess, mb_pct)

    reason_parts = []
    if wk >= remind_pct:
        reason_parts.append(f"week {wk}%")
    if sess >= remind_pct:
        reason_parts.append(f"5h {sess}%")
    if bname and mb_pct >= remind_pct:
        reason_parts.append(f"{bname} week {mb_pct}%")
    reason = ", ".join(reason_parts) or f"{peak}% usage"

    if ev == "Stop":
        if peak >= wrap_pct or os.path.isfile(wrap_armed_file):
            req = {
                "account": acct_id,
                "reason": f"{acct_id} reached {reason}",
                "transcript_path": payload.get("transcript_path") or "",
                "cwd": payload.get("cwd") or os.getcwd(),
                "at": time.time(),
            }
            tmp = handoff_req_file + ".tmp"
            try:
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(req, f)
                os.replace(tmp, handoff_req_file)
            except OSError:
                pass
        sys.exit(0)

    # Mid-turn (PostToolUse / UserPromptSubmit)
    if peak >= wrap_pct:
        try:
            open(wrap_armed_file, "w").close()
        except OSError:
            pass
        msg = (
            f"Router notice: personal account '{acct_id}' has reached {reason} (wrap-up threshold {wrap_pct}%). "
            f"Follow your standing wrap-up instruction: finish only the current atomic step, save notes/to-dos, and stop."
        )
        print(json.dumps({
            "hookSpecificOutput": {
                "hookEventName": ev,
                "additionalContext": msg,
            }
        }))
        sys.exit(0)

    if peak >= remind_pct and not os.path.isfile(reminded_file):
        try:
            open(reminded_file, "w").close()
        except OSError:
            pass
        msg = f"Router notice: personal account '{acct_id}' is at {reason}. Keep steps clean so handoff at {wrap_pct}% is smooth."
        print(json.dumps({
            "hookSpecificOutput": {
                "hookEventName": ev,
                "additionalContext": msg,
            }
        }))
        sys.exit(0)


if __name__ == "__main__":
    main()
