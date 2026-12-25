#!/bin/bash
# Multi-agent tab: run 2+ coding agents (claude, codex, gemini, agy) together in one terminal tab.
# Modes:
#   auto     — picks solo, pair (build+review), debate, or together per prompt
#   pair     — lead builds, peer(s) review the actual git diff, lead fixes until clean
#   debate   — independent proposals → cross-critique rounds → merged plan → apply/pair/steer/keep
#   together — lead splits into parallel waves (disjoint files) → everyone reviews the diff → fix
#
# Emits structured NDJSON events to $KNIFE_DEBATE_DIR/events.jsonl for the native SwiftUI
# MultiAgentPane AND renders clean ANSI Markdown cards in raw terminal mode via knife-render.py.
# Control files in $KNIFE_DEBATE_DIR/control/ (skip.<agent>, cancel) let the UI skip a stuck
# agent or stop a turn atomically without disrupting sibling agents.
#
# Usage: knife-debate.sh claude,codex ["first prompt"]
# Env:   KNIFE_MODE=auto|pair|debate|together   KNIFE_DEBATE_ROUNDS=4   KNIFE_DEBATE_DIR=...
set -euo pipefail

die() { printf 'knife-debate: %s\n' "$1" >&2; exit "${2:-1}"; }

agents=${1:-}
first=${2:-}
max_default=${KNIFE_DEBATE_ROUNDS:-4}
mode=${KNIFE_MODE:-auto}

[ -n "$agents" ] || die "usage: knife-debate.sh claude,codex,gemini,agy [\"prompt\"]" 2
[[ "$max_default" =~ ^[1-9][0-9]*$ ]] || die "invalid KNIFE_DEBATE_ROUNDS '$max_default' (expected a positive integer)" 2
case "$mode" in
  auto|pair|debate|together) ;;
  *) die "invalid KNIFE_MODE '$mode' (expected 'auto', 'pair', 'debate' or 'together')" 2 ;;
esac

command -v python3 >/dev/null 2>&1 || die "python3 is required but not found in PATH"
cl_model=()
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STREAM="$SCRIPT_DIR/knife-stream.py"
INPUT_PY="$SCRIPT_DIR/knife-input.py"
RENDER_PY="$SCRIPT_DIR/knife-render.py"
CLAUTO_PY="$SCRIPT_DIR/clauto.py"
[ -f "$STREAM" ] || die "missing helper script: $STREAM"

IFS=, read -r -a raw_agents <<< "$agents"
ALL=()
for a in "${raw_agents[@]+"${raw_agents[@]}"}"; do
  a=${a// /}
  [ -n "$a" ] || continue
  case "$a" in
    claude|codex|gemini|agy) ;;
    *) die "unknown agent '$a' (expected: claude, codex, gemini, agy)" 2 ;;
  esac
  command -v "$a" >/dev/null 2>&1 || die "agent CLI '$a' is not installed or not in PATH"
  seen=0
  for existing in "${ALL[@]+"${ALL[@]}"}"; do
    if [ "$existing" = "$a" ]; then seen=1; break; fi
  done
  if [ "$seen" = 0 ]; then ALL+=("$a"); fi
done
[ "${#ALL[@]}" -gt 0 ] || die "no valid agents specified" 2

# KNIFE_DEBATE_DIR: persistent history, per-agent CLI sessions, structured event log & UI controls
S=${KNIFE_DEBATE_DIR:-$HOME/.knife/debates/$(date +%Y%m%d-%H%M%S)}
mkdir -p "$S/sessions" "$S/skipped" "$S/control"
[ -f "$S/history.txt" ] || : > "$S/history.txt"

LIVE="$S/live.log"
EVENTS="$S/events.jsonl"
CTRL="$S/control"
: > "$LIVE"
touch "$EVENTS"
rm -f "$CTRL/cancel" "$CTRL"/skip.* 2>/dev/null || true

off=0
pids=()
names=()
outfiles=()
rendered=()
tstarts=()
TEAM=("${ALL[@]}")
in_turn=0
cancelled=0
cur_turn=0
cur_phase_id=""
stream_mode_now="compact"

# ─── terminal colors, TTY sanity, & inline status ───
ui=0
if [ -t 0 ] && [ -t 1 ]; then ui=1; fi

ensure_sane_tty() {
  if [ "$ui" = 1 ]; then
    stty opost onlcr isig icanon echo icrnl 2>/dev/null || true
  fi
}
ensure_sane_tty

term_cols() {
  local c=""
  if [ "$ui" = 1 ]; then
    c=$(tput cols 2>/dev/null || true)
  fi
  if [[ "$c" =~ ^[0-9]+$ ]] && [ "$c" -ge 40 ]; then
    echo "$c"
  else
    echo 88
  fi
}

acolor() {
  case "$1" in
    claude) echo 208 ;;
    codex)  echo 75 ;;
    gemini) echo 141 ;;
    agy)    echo 43 ;;
    *)      echo 250 ;;
  esac
}
CC=46
if [ "$ui" = 1 ]; then
  B=$'\e[1m'; D0=$'\e[2m'; R0=$'\e[0m'; GR=$'\e[32m'; YE=$'\e[33m'; CY=$'\e[36m'; RD=$'\e[31m'
else
  B=""; D0=""; R0=""; GR=""; YE=""; CY=""; RD=""
fi

status_shown=0
clear_status() {
  if [ "$ui" = 1 ] && [ "$status_shown" = 1 ]; then
    printf '\r\e[2K\e[?25h'
    status_shown=0
  fi
}
show_status() {
  [ "$ui" = 1 ] || return 0
  printf '\e[?25l\r\e[2K %s' "$1"
  status_shown=1
}

# ─── structured NDJSON event emitter (read live by MultiAgentPane.swift) ───
join_csv() {
  local IFS=,
  echo "$*"
}

emit_ev() { # emit_ev <type> [key=val | key:int=n | key:bool=1 | key:list=a,b | key:file=path | key:json=...]
  python3 -I - "$EVENTS" "$@" <<'PY' 2>/dev/null || true
import json, os, sys, time
path, ev_type = sys.argv[1], sys.argv[2]
obj = {"type": ev_type, "ts": round(time.time(), 3)}
for kv in sys.argv[3:]:
    if "=" not in kv:
        continue
    k, v = kv.split("=", 1)
    if k.endswith(":int"):
        k = k[:-4]
        try: obj[k] = int(v)
        except ValueError: obj[k] = 0
    elif k.endswith(":bool"):
        k = k[:-5]
        obj[k] = v in ("1", "true", "True", "yes")
    elif k.endswith(":list"):
        k = k[:-5]
        obj[k] = [x for x in v.split(",") if x]
    elif k.endswith(":file"):
        k = k[:-5]
        try:
            with open(v, "r", encoding="utf-8", errors="replace") as f:
                obj[k] = f.read().strip()
        except OSError:
            obj[k] = ""
    elif k.endswith(":json"):
        k = k[:-5]
        try: obj[k] = json.loads(v)
        except ValueError: obj[k] = None
    else:
        obj[k] = v
fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
try:
    os.write(fd, (json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8", errors="replace"))
finally:
    os.close(fd)
PY
}

# Ctrl-C cancels the active turn and returns to the prompt; SIGTERM exits the tab cleanly.
kill_pid_tree() {
  local pid=$1
  pkill -TERM -P "$pid" 2>/dev/null || true
  kill -TERM "$pid" 2>/dev/null || true
}

on_int() {
  if [ "$in_turn" = 1 ]; then
    cancelled=1
    local p
    for p in "${pids[@]+"${pids[@]}"}"; do
      kill_pid_tree "$p"
    done
  fi
}
trap on_int INT
trap 'exit 143' TERM

# Suppress child CLI hooks so sub-turns don't spam notifications; this loop reports turn-level hooks.
TAB=${KNIFE_TAB:-}; unset KNIFE_TAB
busy=0
tabnote() { # tabnote <hook event> [last message]
  [ -n "$TAB" ] || return 0
  { printf '%s ' "$TAB"; python3 -I -c 'import json,sys; print(json.dumps({"hook_event_name": sys.argv[1], "last_assistant_message": sys.argv[2][:400]}))' "$1" "${2:-}"; } \
    | nc -U -w 1 "${KNIFE_SOCK:-$HOME/.knife-terminal.sock}" >/dev/null 2>&1 || true
}

leave() {
  clear_status
  [ "$ui" = 1 ] && printf '\e[?25h'
  ensure_sane_tty
  if [ "$busy" = 1 ]; then tabnote SessionEnd; fi
  local p
  for p in "${pids[@]+"${pids[@]}"}"; do
    kill_pid_tree "$p"
  done
}
trap leave EXIT

# Read input via knife-input.py (bracketed paste, multi-line editing, history).
# Sets $REPLY. Returns 0 on submit, 1 on EOF, 130 on Ctrl-C on empty draft.
input() { # input <prompt> [single_line]
  local prompt_text=$1 single=${2:-} tmp="$S/.prompt.tmp" rc=0
  clear_status
  ensure_sane_tty
  if [ "$busy" = 1 ]; then busy=0; tabnote Stop "${final:-}"; fi
  rm -f "$tmp"
  if [ -f "$INPUT_PY" ]; then
    local args=(--prompt "$prompt_text" --out "$tmp")
    if [ -n "$single" ]; then
      args+=(--single-line)
    else
      args+=(--history "$S/input_history.json")
    fi
    set +e
    python3 -I "$INPUT_PY" "${args[@]}"
    rc=$?
    set -e
    ensure_sane_tty
    if [ "$rc" -ne 0 ]; then
      REPLY=""
      return "$rc"
    fi
    REPLY=$(cat "$tmp" 2>/dev/null || true)
    rm -f "$tmp"
    return 0
  fi
  if ! read -r -e -p "$prompt_text" REPLY; then
    return 1
  fi
  return 0
}

# Print whatever agents have streamed to $LIVE since last drain.
drain() {
  local sz
  sz=$(stat -f%z "$LIVE" 2>/dev/null || stat -c%s "$LIVE" 2>/dev/null || echo 0)
  if [ "$sz" -gt "$off" ]; then
    clear_status
    tail -c +"$((off+1))" "$LIVE" | head -c "$((sz-off))" || true
    off=$sz
  fi
}

# Render one clean Markdown card to the terminal via knife-render.py (no repeated gutter per line).
render_card() { # render_card <256-color> <title> <file> [meta] [heavy]
  local c=$1 t=$2 f=$3 meta=${4:-} heavy=${5:-}
  [ -r "$f" ] && [ -s "$f" ] || return 0
  clear_status
  if [ -f "$RENDER_PY" ]; then
    local rargs=(--color "$c" --title "$t" --file "$f")
    [ -n "$meta" ] && rargs+=(--meta "$meta")
    [ -n "$heavy" ] && rargs+=(--heavy)
    KNIFE_COLOR=$ui KNIFE_COLS=$(term_cols) python3 -I "$RENDER_PY" "${rargs[@]}"
  else
    printf '\n── %s%s\n' "$t" "${meta:+ · $meta}"
    cat "$f"
    printf '\n'
  fi
}

extract_verdict() { # extract_verdict <file> -> AGREE | DISAGREE | LGTM | ISSUES | ""
  local f=$1 line=""
  [ -r "$f" ] || return 0
  line=$({ tail -n 4 "$f" 2>/dev/null || true; } | grep -Eo 'VERDICT: (AGREE|DISAGREE|LGTM|ISSUES)' | tail -n 1 || true)
  printf '%s' "${line#VERDICT: }"
}

strip_verdict_file() { # strip_verdict_file <in> <out>
  grep -v '^VERDICT: ' "$1" > "$2" 2>/dev/null || : > "$2"
}

# ─── configured model detection (checks per-tab overrides.json first, then CLI configs) ───
configured_models_json() {
  python3 -I - "$S/overrides.json" "${ALL[@]}" <<'PY' 2>/dev/null || echo '{}'
import json, os, re, sys

ov_path = sys.argv[1]
overrides = {}
if os.path.isfile(ov_path):
    try:
        overrides = json.load(open(ov_path, encoding="utf-8"))
        if not isinstance(overrides, dict): overrides = {}
    except Exception:
        overrides = {}

def clean(m):
    if not isinstance(m, str): return ""
    m = m.strip()
    if m.startswith("claude-"): m = m[len("claude-"):]
    return m

def from_override(a):
    ov = overrides.get(a)
    if not isinstance(ov, dict): return ""
    lbl = str(ov.get("label") or "").strip()
    if lbl: return lbl
    m = clean(ov.get("model") or "")
    e = str(ov.get("effort") or "").strip()
    if m and e and e != "auto": return f"{m} · {e}"
    return m or e

def detect(a):
    ov_lbl = from_override(a)
    if ov_lbl: return ov_lbl
    home = os.path.expanduser("~")
    if a == "claude":
        cfg_dir = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(home, ".claude")
        try:
            d = json.load(open(os.path.join(cfg_dir, "settings.json"), encoding="utf-8"))
            m = clean(d.get("model") or "")
            eff = str(d.get("effortLevel") or "").strip()
            if m and eff: return f"{m} · {eff}"
            return m
        except Exception:
            return ""
    if a == "codex":
        try:
            txt = open(os.path.join(home, ".codex", "config.toml"), encoding="utf-8").read()
            mm = re.search(r'^\s*model\s*=\s*"([^"]+)"', txt, re.M)
            em = re.search(r'^\s*model_reasoning_effort\s*=\s*"([^"]+)"', txt, re.M)
            m = mm.group(1).strip() if mm else ""
            e = em.group(1).strip() if em else ""
            return f"{m} · {e}" if (m and e) else m
        except Exception:
            return ""
    if a == "agy":
        for p in (os.path.join(home, ".gemini", "antigravity-cli", "settings.json"),
                  os.path.join(home, ".gemini", "config", "settings.json")):
            if os.path.isfile(p):
                try:
                    d = json.load(open(p, encoding="utf-8"))
                    m = str(d.get("model") or "").strip()
                    if m: return m
                except Exception:
                    pass
        return ""
    if a == "gemini":
        try:
            d = json.load(open(os.path.join(home, ".gemini", "settings.json"), encoding="utf-8"))
            mv = d.get("model")
            if isinstance(mv, dict):
                return str(mv.get("name") or "").strip()
            if isinstance(mv, str) and mv.strip():
                return mv.strip()
            return str(d.get("selectedModel") or "").strip()
        except Exception:
            return ""
    return ""

out = {}
for a in sys.argv[2:]:
    m = detect(a)
    if m: out[a] = m
print(json.dumps(out, ensure_ascii=False))
PY
}

configured_model() { # configured_model <agent>
  python3 -I - "$S/overrides.json" "$1" <<'PY' 2>/dev/null || true
import json, os, re, sys
ov_path, a = sys.argv[1], sys.argv[2]
if os.path.isfile(ov_path):
    try:
        ov = (json.load(open(ov_path, encoding="utf-8")) or {}).get(a)
        if isinstance(ov, dict):
            lbl = str(ov.get("label") or "").strip()
            if lbl:
                print(lbl); sys.exit(0)
            m = str(ov.get("model") or "").strip()
            if m.startswith("claude-"): m = m[7:]
            e = str(ov.get("effort") or "").strip()
            val = f"{m} · {e}" if (m and e and e != "auto") else (m or e)
            if val:
                print(val); sys.exit(0)
    except Exception:
        pass
home = os.path.expanduser("~")
if a == "claude":
    cfg_dir = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(home, ".claude")
    try:
        d = json.load(open(os.path.join(cfg_dir, "settings.json"), encoding="utf-8"))
        m = str(d.get("model") or "").strip()
        if m.startswith("claude-"): m = m[7:]
        eff = str(d.get("effortLevel") or "").strip()
        print(f"{m} · {eff}" if (m and eff) else m)
    except Exception: pass
elif a == "codex":
    try:
        txt = open(os.path.join(home, ".codex", "config.toml"), encoding="utf-8").read()
        mm = re.search(r'^\s*model\s*=\s*"([^"]+)"', txt, re.M)
        em = re.search(r'^\s*model_reasoning_effort\s*=\s*"([^"]+)"', txt, re.M)
        m = mm.group(1).strip() if mm else ""
        e = em.group(1).strip() if em else ""
        print(f"{m} · {e}" if (m and e) else m)
    except Exception: pass
elif a == "agy":
    try:
        d = json.load(open(os.path.join(home, ".gemini", "antigravity-cli", "settings.json"), encoding="utf-8"))
        print(str(d.get("model") or "").strip())
    except Exception: pass
elif a == "gemini":
    try:
        d = json.load(open(os.path.join(home, ".gemini", "settings.json"), encoding="utf-8"))
        mv = d.get("model")
        print((mv.get("name") if isinstance(mv, dict) else (mv or d.get("selectedModel") or "")).strip())
    except Exception: pass
PY
}

set_override_field() { # set_override_field <agent> <field:model|effort|reset> <value>
  python3 -I - "$S/overrides.json" "$1" "$2" "${3:-}" <<'PY' 2>/dev/null || return 1
import json, os, sys
path, agent, field, val = sys.argv[1:5]
data = {}
if os.path.isfile(path):
    try:
        loaded = json.load(open(path, encoding="utf-8"))
        if isinstance(loaded, dict): data = loaded
    except Exception:
        data = {}
if field == "reset" or val in ("default", "reset", "clear"):
    if field == "reset":
        data.pop(agent, None)
    else:
        cur = data.get(agent) or {}
        cur.pop(field, None)
        cur.pop("label", None)
        if cur: data[agent] = cur
        else: data.pop(agent, None)
else:
    cur = data.get(agent)
    if not isinstance(cur, dict): cur = {}
    cur[field] = val
    m = str(cur.get("model") or "").strip()
    e = str(cur.get("effort") or "").strip()
    if m and e and e != "auto":
        cur["label"] = f"{m} · {e}"
    elif m:
        cur["label"] = m
    elif e:
        cur["label"] = e
    else:
        cur.pop("label", None)
    data[agent] = cur
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False)
os.replace(tmp, path)
PY
}

# Finish a completed job k inside track(): emit agent_done event & render card ONCE (unless silent).
finish_tracked_job() { # finish_tracked_job <index> <elapsed> <silent> [forced_status] [forced_err]
  local k=$1 elapsed=$2 silent=$3 forced_status=${4:-} forced_err=${5:-}
  local a="${names[k]}" outf="${outfiles[k]:-}"
  local status="ok" err="" verdict="" body_file="" rmodel=""

  if [ -n "$outf" ] && [ -s "$outf.model" ]; then
    rmodel=$(tr -d '\r\n' < "$outf.model" 2>/dev/null || true)
  fi
  [ -z "$rmodel" ] && rmodel=$(configured_model "$a")

  if [ -n "$forced_status" ]; then
    status="$forced_status"
    err="$forced_err"
  elif [ -n "$outf" ]; then
    if [ -f "$outf.failed" ] || [ ! -s "$outf" ]; then
      status="failed"
      err=$(cat "$outf.failed" 2>/dev/null || echo "no output")
    else
      verdict=$(extract_verdict "$outf")
      body_file="$outf.clean"
      strip_verdict_file "$outf" "$body_file"
    fi
  fi

  if [ -n "$cur_phase_id" ]; then
    if [ "$status" = "ok" ] && [ -n "$body_file" ]; then
      emit_ev agent_done "turn:int=$cur_turn" "phase_id=$cur_phase_id" "agent=$a" \
        "model=$rmodel" "status=$status" "elapsed:int=$elapsed" "verdict=$verdict" "text:file=$body_file"
    else
      emit_ev agent_done "turn:int=$cur_turn" "phase_id=$cur_phase_id" "agent=$a" \
        "model=$rmodel" "status=$status" "elapsed:int=$elapsed" "error=$err"
    fi
  fi

  if [ "$silent" != "1" ] && [ -n "$outf" ]; then
    if [ "$status" = "ok" ] && [ -n "$body_file" ] && [ -s "$body_file" ]; then
      local meta="${elapsed}s"
      [ -n "$rmodel" ] && meta="${rmodel} · ${meta}"
      [ -n "$verdict" ] && meta+=" · $verdict"
      render_card "$(acolor "$a")" "$a" "$body_file" "$meta"
    elif [ "$status" = "skipped" ]; then
      clear_status
      printf '  %s⊘ %s skipped%s%s\n' "$YE" "$a" "$R0" "${err:+ ($err)}"
    elif [ "$status" = "failed" ]; then
      clear_status
      printf '  %s✖ %s failed%s%s\n' "$YE" "$a" "$R0" "${err:+ ($err)}"
    fi
  fi
}

# Track background jobs in $pids ($names, $outfiles) with live inline spinner until all finish,
# individual agents are skipped via $CTRL/skip.<agent>, or Ctrl-C / $CTRL/cancel cancels.
# Usage: track <label> [silent=0|1]
# Returns 0 on normal completion, 130 if cancelled.
track() {
  local label=$1 silent=${2:-0} i=0 t0=$SECONDS k line alive frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  in_turn=1
  cancelled=0
  rendered=()
  tstarts=()
  rm -f "$CTRL/cancel" "$CTRL"/skip.* 2>/dev/null || true
  for k in "${!pids[@]}"; do
    rendered+=("0")
    tstarts+=("$SECONDS")
  done

  while :; do
    if [ -f "$CTRL/cancel" ]; then
      rm -f "$CTRL/cancel"
      cancelled=1
    fi
    if [ "$cancelled" = 1 ]; then
      clear_status
      local p
      for k in "${!pids[@]}"; do
        if [ "${rendered[k]}" = "0" ]; then
          kill_pid_tree "${pids[k]}"
          finish_tracked_job "$k" "$((SECONDS - tstarts[k]))" 1 "cancelled" "cancelled by user"
          rendered[k]="1"
        fi
      done
      if [ "${#pids[@]}" -gt 0 ]; then wait "${pids[@]}" 2>/dev/null || true; fi
      pids=(); names=(); outfiles=()
      in_turn=0
      drain
      printf '\n%s⏹ cancelled — back at prompt%s\n' "$YE" "$R0"
      emit_ev notice "turn:int=$cur_turn" "level=warn" "text=Cancelled — back at prompt"
      emit_ev turn_done "turn:int=$cur_turn" "status=cancelled"
      return 130
    fi

    drain
    alive=0
    line="${B}$label${R0}"
    for k in "${!pids[@]}"; do
      local aname="${names[k]}"
      # Check per-agent user skip request from native UI
      if [ "${rendered[k]}" = "0" ] && [ -f "$CTRL/skip.$aname" ]; then
        rm -f "$CTRL/skip.$aname"
        kill_pid_tree "${pids[k]}"
        wait "${pids[k]}" 2>/dev/null || true
        if [ -n "${outfiles[k]:-}" ]; then
          printf 'skipped by user\n' > "${outfiles[k]}.failed"
        fi
        rendered[k]="1"
        finish_tracked_job "$k" "$((SECONDS - tstarts[k]))" "$silent" "skipped" "skipped by user"
        line+="  ${YE}⊘${R0} ${aname}"
        continue
      fi

      if kill -0 "${pids[k]}" 2>/dev/null; then
        alive=1
        line+="  ${YE}${frames:i%10:1}${R0} ${aname} $((SECONDS - tstarts[k]))s"
      else
        if [ "${rendered[k]}" = "0" ]; then
          wait "${pids[k]}" 2>/dev/null || true
          rendered[k]="1"
          drain
          finish_tracked_job "$k" "$((SECONDS - tstarts[k]))" "$silent"
        fi
        line+="  ${GR}✔${R0} ${aname}"
      fi
    done

    [ "$alive" = 0 ] && break
    show_status "$line"
    sleep 0.15 || true
    i=$((i+1))
  done
  if [ "${#pids[@]}" -gt 0 ]; then
    wait "${pids[@]}" 2>/dev/null || true
  fi
  pids=(); names=(); outfiles=()
  in_turn=0
  drain
  clear_status
  return 0
}

# ─── agent health / skip tracking (file-backed so subshells share state) ───
is_skipped() { [ -f "$S/skipped/$1" ]; }
skip_reason() { cat "$S/skipped/$1" 2>/dev/null || true; }
mark_skipped() { printf '%s\n' "$2" > "$S/skipped/$1"; }
unskip_agent() { rm -f "$S/skipped/$1"; }

is_quota_or_auth_error() {
  printf '%s' "$1" | grep -qiE 'invalid api key|not logged in|please (log|sign) in|unauthenticated|authentication failed|individual quota reached|quota (exceeded|reached|exhausted)|rate[_ ]limit|usage limit|weekly .* cap|hit your limit|resets in [0-9]+[dhms]|credit balance is too low|user location is not supported|429 too many requests'
}

active_team() {
  ACTIVE_A=()
  local a
  for a in "${TEAM[@]}"; do
    if ! is_skipped "$a"; then ACTIVE_A+=("$a"); fi
  done
  if [ "${#ACTIVE_A[@]}" -eq 0 ]; then
    ACTIVE_A=("${TEAM[@]}")
  fi
}

# ─── agy read-only sandbox wrapper ───
ro() {
  local cwd; cwd=$(pwd -P)
  case "$HOME/" in "$cwd"/*) "$@"; return ;; esac
  command -v sandbox-exec >/dev/null 2>&1 || { "$@"; return; }
  sandbox-exec -D CWD="$cwd" -p '(version 1)(allow default)(deny file-write* (subpath (param "CWD")))' "$@"
}

# ─── agent invocation with persistent session resume + automatic fresh fallback ───
has_session() { [ -s "$S/sessions/$1.id" ]; }
get_session() { tr -d '\r\n' < "$S/sessions/$1.id" 2>/dev/null || true; }
clear_session() { rm -f "$S/sessions/$1.id"; }

run_cli_once() { # run_cli_once <agent> <prompt> <out> <write-flag> <sid-or-empty> <sess-out>
  local a=$1 p=$2 out=$3 w=$4 sid=$5 sess_out=$6 err="$3.err"
  local cols; cols=$(term_cols)
  local ov_model="" ov_effort="" ov_account="" ov_label=""
  if [ -f "$S/overrides.json" ]; then
    {
      IFS= read -r ov_model || true
      IFS= read -r ov_effort || true
      IFS= read -r ov_account || true
      IFS= read -r ov_label || true
    } < <(python3 -I - "$S/overrides.json" "$a" <<'PY' 2>/dev/null || true
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8")).get(sys.argv[2]) or {}
    for k in ("model", "effort", "account", "label"):
        v = d.get(k)
        print("" if v is None else str(v).replace("\n", " ").strip())
except Exception:
    pass
PY
)
  fi
  local cfg_model; cfg_model=$(configured_model "$a")
  local eff_hint="$ov_effort"
  if [ -z "$eff_hint" ] && [[ "$cfg_model" == *" · "* ]]; then
    eff_hint="${cfg_model##* · }"
  fi
  if [ "$a" = "claude" ] && [ "${#cl_model[@]}" -gt 0 ]; then
    eff_hint=""
  fi
  rm -f "$out" "$out.failed" "$out.clean" "$out.model" "$err"
  : > "$err"
  case "$a" in
    claude)
      # Pick the personal Claude account with headroom on first turn (respecting KNIFE_CLAUDE_CONFIG_DIR / Knife 2
      # and any per-tab account override in overrides.json), and pin that account for --resume.
      local acct_file="$S/sessions/claude.account"
      local cdir="${CLAUDE_CONFIG_DIR:-}"
      if [ -z "$cdir" ]; then
        if [ -n "$ov_account" ] && [ "$ov_account" != "auto" ]; then
          cdir=$(python3 -I - "$ov_account" <<'PY' 2>/dev/null || true
import json, os, sys
target = sys.argv[1]
p = os.path.expanduser("~/.knife/claude-accounts.json")
home_claude = os.path.realpath(os.path.expanduser("~/.claude"))
try:
    for a in (json.load(open(p, encoding="utf-8")).get("accounts") or []):
        if a.get("id") == target:
            cd = os.path.expanduser(a.get("config_dir") or "")
            if cd and os.path.realpath(cd) != home_claude:
                print(cd)
            break
except Exception:
    pass
PY
)
          if [ -n "$sid" ] && [ -f "$acct_file" ]; then
            local prev_cdir; prev_cdir=$(cat "$acct_file" 2>/dev/null || true)
            if [ "$prev_cdir" != "$cdir" ]; then
              sid=""
              clear_session claude
            fi
          fi
          [ -n "$sess_out" ] && printf '%s\n' "$cdir" > "$acct_file" 2>/dev/null || true
        elif [ -f "$CLAUTO_PY" ]; then
          if [ -n "$sid" ] && [ -f "$acct_file" ]; then
            cdir=$(cat "$acct_file" 2>/dev/null || true)
          elif [ -z "$sid" ]; then
            cdir=$(python3 -I "$CLAUTO_PY" pick 2>/dev/null || true)
            [ -n "$sess_out" ] && printf '%s\n' "$cdir" > "$acct_file" 2>/dev/null || true
          fi
        fi
      fi
      local cargs=(-p)
      [ -n "$sid" ] && cargs+=(--resume "$sid")
      if [ "${#cl_model[@]}" -gt 0 ]; then
        cargs+=("${cl_model[@]}")
      else
        [ -n "$ov_model" ] && cargs+=(--model "$ov_model")
        [ -n "$ov_effort" ] && [ "$ov_effort" != "auto" ] && cargs+=(--effort "$ov_effort")
      fi
      cargs+=(--output-format stream-json --verbose --include-partial-messages --permission-mode "$([ -n "$w" ] && echo acceptEdits || echo plan)" "$p")
      if [ -n "$cdir" ]; then
        CLAUDE_CONFIG_DIR="$cdir" claude "${cargs[@]}"
      else
        env -u CLAUDE_CONFIG_DIR claude "${cargs[@]}"
      fi
      ;;
    codex)
      local smode; smode=$([ -n "$w" ] && echo workspace-write || echo read-only)
      local cx_extra=()
      [ -n "$ov_model" ] && cx_extra+=(-m "$ov_model")
      [ -n "$ov_effort" ] && cx_extra+=(-c "model_reasoning_effort=\"$ov_effort\"")
      if [ -n "$sid" ]; then
        codex exec resume --json -c "sandbox_mode=\"$smode\"" -c 'approval_policy="never"' --skip-git-repo-check "${cx_extra[@]+"${cx_extra[@]}"}" "$sid" "$p"
      else
        codex exec --json -s "$smode" -c 'approval_policy="never"' --skip-git-repo-check "${cx_extra[@]+"${cx_extra[@]}"}" "$p"
      fi
      ;;
    gemini)
      local gargs=(--skip-trust --approval-mode "$([ -n "$w" ] && echo auto_edit || echo plan)" -o stream-json)
      [ -n "$ov_model" ] && [ "$ov_model" != "auto" ] && gargs+=(-m "$ov_model")
      [ -n "$sid" ] && gargs+=(--resume "$sid")
      gargs+=(-p "$p")
      gemini "${gargs[@]}"
      ;;
    agy)
      local aargs=(--output-format stream-json --dangerously-skip-permissions --print-timeout "${KNIFE_AGY_TIMEOUT:-600s}")
      [ -n "$ov_model" ] && aargs+=(--model "$ov_model")
      [ -n "$ov_effort" ] && aargs+=(--effort "$ov_effort")
      [ -n "$sid" ] && aargs+=(--conversation "$sid")
      if [ -n "$w" ]; then
        agy "${aargs[@]}" -p="$p"
      else
        ro agy "${aargs[@]}" -p="Read-only turn: reply in this chat only; do not create, edit or delete any files. $p"
      fi
      ;;
    *)
      printf 'unknown agent %s\n' "$a" >&2; return 1
      ;;
  esac </dev/null 2>"$err" | \
    KNIFE_COLOR=$ui KNIFE_COLS="$cols" KNIFE_STREAM_MODE="$stream_mode_now" KNIFE_MODEL="${ov_label:-$cfg_model}" KNIFE_EFFORT="$eff_hint" \
    KNIFE_EVENTS="$EVENTS" KNIFE_TURN="$cur_turn" KNIFE_PHASE_ID="$cur_phase_id" \
    python3 -I "$STREAM" "$a" "$LIVE" "$out" "$sess_out" || true

  if [ ! -s "$out" ] && [ -s "$err" ]; then
    cp "$err" "$out" 2>/dev/null || true
    if [ ! -f "$out.failed" ]; then
      head -c 200 "$err" | tr '\r\n' '  ' > "$out.failed" 2>/dev/null || : > "$out.failed"
    fi
  fi
  rm -f "$err"
}

# One headless turn, streamed live: run <agent> <prompt> <final-file> [write] [fresh-fallback-prompt]
run() {
  local a=$1 p=$2 out=$3 w=${4:-} fallback_p=${5:-$2}
  local sid="" sess_out="$S/sessions/$a.id"
  if [ "${KNIFE_NO_RESUME:-0}" = 1 ]; then
    sess_out=""
  elif has_session "$a"; then
    sid=$(get_session "$a")
  fi

  run_cli_once "$a" "$p" "$out" "$w" "$sid" "$sess_out"

  # If a resumed turn failed for a non-quota/auth reason (e.g. stale/expired session id), retry once fresh.
  if [ -n "$sid" ] && [ -f "$out.failed" ]; then
    local reason; reason=$(cat "$out.failed" 2>/dev/null || true)
    if ! is_quota_or_auth_error "$reason" && ! printf '%s' "$reason" | grep -qiE 'print timeout|skipped by user'; then
      clear_session "$a"
      run_cli_once "$a" "$fallback_p" "$out" "$w" "" "$sess_out"
    fi
  fi

  # Remember quota/auth failures so the agent sits out cleanly until /retry.
  if [ -f "$out.failed" ]; then
    local reason; reason=$(cat "$out.failed" 2>/dev/null || true)
    if is_quota_or_auth_error "$reason"; then
      mark_skipped "$a" "$reason"
    fi
  fi
}

# ─── git snapshot & turn-diff helper (works even on a dirty working tree!) ───
snapshot_tree() { # snapshot_tree <snapshot-json>
  python3 -I - "$1" <<'PY'
import hashlib, json, os, subprocess, sys
out = sys.argv[1]
def git(*args):
    r = subprocess.run(["git", *args], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    return r.stdout if r.returncode == 0 else None
in_git = git("rev-parse", "--is-inside-work-tree")
if not in_git or in_git.strip() != "true":
    with open(out, "w") as f: json.dump({"git": False}, f)
    sys.exit(0)
head = (git("rev-parse", "HEAD") or "").strip()
status = git("status", "--porcelain", "-uall") or ""
files = {}
for line in status.splitlines():
    if len(line) < 4: continue
    path = line[3:].split(" -> ")[-1].strip().strip('"')
    if os.path.isfile(path):
        try:
            with open(path, "rb") as fp:
                files[path] = hashlib.sha256(fp.read()).hexdigest()
        except OSError:
            pass
    else:
        files[path] = "DELETED"
with open(out, "w") as f:
    json.dump({"git": True, "head": head, "files": files}, f)
PY
}

turn_diff() { # turn_diff <snapshot-json> <patch-out> <stat-out>
  python3 -I - "$1" "$2" "$3" <<'PY'
import hashlib, json, os, subprocess, sys
snap_path, patch_out, stat_out = sys.argv[1:4]
with open(snap_path) as f:
    before = json.load(f)
if not before.get("git"):
    open(patch_out, "w").close()
    open(stat_out, "w").close()
    sys.exit(1)

def git(*args):
    r = subprocess.run(["git", *args], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    return r.stdout if r.returncode == 0 else ""

head_now = git("rev-parse", "HEAD").strip()
status = git("status", "--porcelain", "-uall")
before_files = before.get("files", {})
changed = []
untracked_new = []
for line in status.splitlines():
    if len(line) < 4: continue
    code = line[:2]
    path = line[3:].split(" -> ")[-1].strip().strip('"')
    if os.path.isfile(path):
        try:
            with open(path, "rb") as fp:
                h = hashlib.sha256(fp.read()).hexdigest()
        except OSError:
            h = "ERR"
    else:
        h = "DELETED"
    if before_files.get(path) != h:
        changed.append(path)
        if code == "??":
            untracked_new.append(path)

committed_diff = ""
if before.get("head") and head_now and before["head"] != head_now:
    committed_diff = git("diff", f"{before['head']}..{head_now}")

if not changed and not committed_diff:
    open(patch_out, "w").close()
    open(stat_out, "w").close()
    sys.exit(1)

parts = []
if committed_diff:
    parts.append("=== COMMITTED CHANGES ===\n" + committed_diff)
tracked_changed = [p for p in changed if p not in untracked_new]
if tracked_changed:
    parts.append(git("diff", "HEAD", "--", *tracked_changed))
for p in untracked_new:
    if os.path.isfile(p):
        try:
            with open(p, "r", encoding="utf-8", errors="replace") as fp:
                body = fp.read(12000)
            parts.append(f"=== NEW FILE: {p} ===\n{body}\n")
        except OSError:
            pass

full_patch = "\n".join(x for x in parts if x)
if len(full_patch) > 40000:
    full_patch = full_patch[:40000] + "\n... (diff truncated at 40KB; inspect changed files directly)\n"
with open(patch_out, "w", encoding="utf-8") as f:
    f.write(full_patch)

stat_lines = []
if tracked_changed:
    st = git("diff", "--stat", "HEAD", "--", *tracked_changed).strip()
    if st: stat_lines.append(st)
for p in untracked_new:
    stat_lines.append(f" {p} (new file)")
if before.get("head") and head_now and before["head"] != head_now:
    stat_lines.append(f" (committed {before['head'][:7]}..{head_now[:7]})")
with open(stat_out, "w", encoding="utf-8") as f:
    f.write("\n".join(stat_lines) + ("\n" if stat_lines else ""))
sys.exit(0)
PY
}

print_diff_stat() { # print_diff_stat <stat-file> [patch-file]
  local sf=$1 pf=${2:-}
  if [ -s "$sf" ]; then
    printf '%s── files changed:%s\n' "$D0" "$R0"
    sed "s/^/  $D0/;s/$/$R0/" "$sf"
    emit_ev diff "turn:int=$cur_turn" "stat:file=$sf" "patch_path=$pf"
  fi
}

# ─── context builder ───
build_context() {
  local hist
  hist=$(tail -c 8000 "$S/history.txt" 2>/dev/null || true)
  ctx=""
  if [ -n "${KNIFE_PRIOR:-}" ] && [ -f "$KNIFE_PRIOR" ]; then
    ctx="EARLIER IN THIS TAB the user worked with Claude Code; its session transcript (JSONL) is at $KNIFE_PRIOR — read its tail if useful.

"
  fi
  if [ -n "$hist" ]; then
    ctx+="EARLIER IN THIS SESSION (user prompts, outcomes, and saved artifact paths):
$hist

"
  fi
}

record_history() { # record_history <prompt> <label> <text> [artifact-path]
  local p=$1 label=$2 body=$3 artifact=${4:-}
  local summary
  summary=$(printf '%s' "$body" | head -c 1600)
  {
    printf 'USER: %s\n' "$p"
    printf 'OUTCOME (%s): %s\n' "$label" "$summary"
    if [ -n "$artifact" ] && [ -f "$artifact" ]; then
      printf 'ARTIFACT: %s\n' "$artifact"
    fi
    printf '\n'
  } >> "$S/history.txt"
}

# ─── shared cross-review & fix loop ───
review_and_fix() {
  local task=$1 D=$2 snap=$3 builder=$4 reviewers_csv=$5 work_summary=$6
  local rround=1 rmax=$(( max_default < 3 ? max_default : 3 ))
  local -a reviewers=()
  IFS=, read -r -a reviewers <<< "$reviewers_csv"
  review_ok=1; review_issues=""; review_skipped=""

  while :; do
    if ! turn_diff "$snap" "$D/diff-r$rround.patch" "$D/stat-r$rround.txt"; then
      printf '  %s(no file changes to review)%s\n' "$D0" "$R0"
      review_ok=1
      return 0
    fi
    if [ "$rround" = 1 ]; then print_diff_stat "$D/stat-r$rround.txt" "$D/diff-r$rround.patch"; fi

    local active_rev=() a
    for a in "${reviewers[@]+"${reviewers[@]}"}"; do
      [ -n "$a" ] && ! is_skipped "$a" && active_rev+=("$a")
    done
    if [ "${#active_rev[@]}" -eq 0 ]; then
      review_skipped="all reviewers skipped"
      review_ok=0
      printf '  %s✖ no active reviewers available%s\n' "$YE" "$R0"
      return 0
    fi

    pids=(); names=(); outfiles=(); review_issues=""; review_skipped=""
    cur_phase_id="${cur_turn}-rev${rround}"
    emit_ev phase "turn:int=$cur_turn" "phase_id=$cur_phase_id" "kind=review" \
      "label=Review $rround/$rmax · checking the diff" "agents:list=$(join_csv "${active_rev[@]}")" \
      "round:int=$rround" "total:int=$rmax"
    printf '\n%s── review %s/%s · %s checking the diff%s\n' "$CY" "$rround" "$rmax" "${active_rev[*]}" "$R0"
    local diff_text; diff_text=$(cat "$D/diff-r$rround.patch" 2>/dev/null || true)
    for a in "${active_rev[@]}"; do
      local rp="You are $a, reviewing the changes made for the user's request (read-only). Focus ONLY on real bugs, broken behaviour, edge cases, regressions, or missing requirements — skip style nitpicks. Inspect surrounding files if needed. Finish with exactly one last line: 'VERDICT: LGTM' if solid as-is, otherwise 'VERDICT: ISSUES'.

REQUEST: $task

SUMMARY OF CHANGES:
$work_summary

TURN DIFF (also saved at $D/diff-r$rround.patch):
$diff_text"
      local rp_full="${ctx}${rp}"
      local send_p="$rp"; has_session "$a" || send_p="$rp_full"
      local rf="$D/review$rround-$a.txt"
      emit_ev agent_start "turn:int=$cur_turn" "phase_id=$cur_phase_id" "agent=$a" "role=review"
      ( run "$a" "$send_p" "$rf" "" "$rp_full" ) &
      pids+=($!); names+=("$a"); outfiles+=("$rf")
    done
    track "review $rround/$rmax" || return 130

    local lgtm=0 failed_rev=0 f reason
    for a in "${active_rev[@]}"; do
      f="$D/review$rround-$a.txt"
      if [ -f "$f.failed" ] || [ ! -s "$f" ]; then
        reason=$(cat "$f.failed" 2>/dev/null || echo "no output")
        failed_rev=$((failed_rev+1))
        review_skipped+="$a ($reason); "
      elif { tail -n 4 "$f" 2>/dev/null || true; } | grep -q 'VERDICT: LGTM'; then
        lgtm=$((lgtm+1))
      else
        review_issues+="--- $a ---
$(grep -v '^VERDICT: ' "$f" 2>/dev/null || true)
"
      fi
    done

    if [ -z "$review_issues" ]; then
      if [ "$lgtm" -gt 0 ] && [ "$failed_rev" -eq 0 ]; then
        review_ok=1
        printf '%s✔ reviewed and approved by %s%s\n' "$GR" "${active_rev[*]}" "$R0"
      elif [ "$lgtm" -gt 0 ]; then
        review_ok=1
        printf '%s✔ LGTM from %s/%s reviewers (%s skipped)%s\n' "$GR" "$lgtm" "${#active_rev[@]}" "$failed_rev" "$R0"
      else
        review_ok=0
        printf '%s✖ review could not complete (%s)%s\n' "$YE" "${review_skipped%; }" "$R0"
      fi
      return 0
    fi

    if [ "$rround" -ge "$rmax" ]; then
      review_ok=0
      printf '%s✖ review still has open issues after %s rounds%s\n' "$YE" "$rround" "$R0"
      return 0
    fi

    # Builder fixes the reported issues
    pids=(); names=("$builder"); outfiles=("$D/fix$rround.txt")
    cur_phase_id="${cur_turn}-fix${rround}"
    emit_ev phase "turn:int=$cur_turn" "phase_id=$cur_phase_id" "kind=fix" \
      "label=Fix $rround · $builder addressing review notes" "agents:list=$builder" "round:int=$rround" "total:int=$rmax"
    emit_ev agent_start "turn:int=$cur_turn" "phase_id=$cur_phase_id" "agent=$builder" "role=fix"
    printf '\n%s── %s fixing review issues (round %s)%s\n' "$CY" "$builder" "$rround" "$R0"
    local fp="Your peer reviewer(s) inspected the diff and reported the issues below. Fix the real bugs now (edit files and re-run relevant checks), skip false positives or style nitpicks, and finish with a 2-4 line summary of what you fixed.

REQUEST: $task

REVIEW NOTES:
$review_issues"
    local fp_full="${ctx}${fp}"
    local send_fp="$fp"; has_session "$builder" || send_fp="$fp_full"
    ( run "$builder" "$send_fp" "$D/fix$rround.txt" write "$fp_full" ) &
    pids+=($!); track "fixing" || return 130
    if turn_diff "$snap" "$D/diff-fix$rround.patch" "$D/stat-fix$rround.txt"; then
      print_diff_stat "$D/stat-fix$rround.txt" "$D/diff-fix$rround.patch"
    fi
    work_summary+=$'\n'"- $builder (fix $rround): $(tail -c 1500 "$D/fix$rround.txt" 2>/dev/null || true)"
    rround=$((rround+1))
  done
}

# ─── PAIR MODE: lead builds, peer(s) review actual diff, lead fixes until clean ───
pair() {
  local task=$1 D="$S/$2" builder reviewers_csv="" a
  mkdir -p "$D"
  active_team
  A=("${ACTIVE_A[@]}")
  builder=${A[0]}
  final=""
  build_context
  snapshot_tree "$D/snap-before.json"

  if [ "${#A[@]}" -lt 2 ]; then
    printf '  %sOnly %s is active; running solo.%s\n' "$YE" "$builder" "$R0"
    solo "$task" "$2" "$builder"
    return $?
  fi
  for a in "${A[@]:1}"; do
    reviewers_csv+="${reviewers_csv:+,}$a"
  done

  cur_phase_id="${cur_turn}-build"
  emit_ev phase "turn:int=$cur_turn" "phase_id=$cur_phase_id" "kind=build" \
    "label=Build · $builder implementing" "agents:list=$builder"
  emit_ev agent_start "turn:int=$cur_turn" "phase_id=$cur_phase_id" "agent=$builder" "role=build"
  printf '\n%s── build · %s implementing (then %s reviews the diff)%s\n' "$CY" "$builder" "${A[*]:1}" "$R0"
  local bp="You are $builder, pairing with ${A[*]:1} on this request. Implement the changes cleanly in the repository, run relevant checks/tests if quick, and finish with a concise 3-6 line summary of what changed and what you verified.

REQUEST: $task"
  local bp_full="${ctx}${bp}"
  local send_bp="$bp"; has_session "$builder" || send_bp="$bp_full"
  pids=(); names=("$builder"); outfiles=("$D/build.txt")
  ( run "$builder" "$send_bp" "$D/build.txt" write "$bp_full" ) &
  pids+=($!); track "building ($builder)" || return 130

  if [ -f "$D/build.txt.failed" ] || [ ! -s "$D/build.txt" ]; then
    local reason; reason=$(cat "$D/build.txt.failed" 2>/dev/null || echo "no output")
    printf '  %s✖ %s failed (%s) — handing off to %s%s\n' "$YE" "$builder" "$reason" "${A[1]}" "$R0"
    solo "$task" "$2" "${A[1]}"
    return $?
  fi

  local build_out; build_out=$(cat "$D/build.txt" 2>/dev/null || true)
  review_and_fix "$task" "$D" "$D/snap-before.json" "$builder" "$reviewers_csv" "$build_out" || return $?

  final="$build_out"
  if [ -s "$D/fix1.txt" ]; then
    final+=$'\n\n'"Fixes applied after review:"$'\n'"$(cat "$D"/fix*.txt 2>/dev/null || true)"
  fi
  local badge="review open"
  if [ "$review_ok" = 1 ]; then
    badge="LGTM"
    final+=$'\n\n'"Reviewed by ${A[*]:1}: LGTM."
  elif [ -n "$review_issues" ]; then
    final+=$'\n\n'"Open review notes:"$'\n'"$review_issues"
  elif [ -n "$review_skipped" ]; then
    final+=$'\n\n'"Review skipped: ${review_skipped%; }"
  fi
  printf '%s\n' "$final" > "$D/final.txt"
  emit_ev consensus "turn:int=$cur_turn" "title=Pair complete ($builder built · ${A[*]:1} reviewed)" \
    "badge=$badge" "text:file=$D/final.txt" "artifact=$D/final.txt"
  render_card "$CC" "PAIR COMPLETE" "$D/final.txt" "$builder built · ${A[*]:1} reviewed · $badge" 1
  record_history "$task" "pair: $builder + ${A[*]:1}" "$final" "$D/final.txt"
}

# ─── DEBATE MODE: independent proposals → cross-critique → merged plan → apply/pair/steer/keep ───
debate() {
  local task=$1 D="$S/$2" round=1 a b p p_full others keep f agree=0 all lead reason steer=""
  mkdir -p "$D"
  active_team
  A=("${ACTIVE_A[@]}")
  final=""
  build_context

  if [ "${#A[@]}" -lt 2 ]; then
    printf '  %sOnly %s is active; proposing solo.%s\n' "$YE" "${A[0]}" "$R0"
    cur_phase_id="${cur_turn}-r1"
    emit_ev phase "turn:int=$cur_turn" "phase_id=$cur_phase_id" "kind=round" "label=Proposal · ${A[0]}" "agents:list=${A[0]}" "round:int=1" "total:int=1"
    emit_ev agent_start "turn:int=$cur_turn" "phase_id=$cur_phase_id" "agent=${A[0]}" "role=proposal"
    pids=(); names=("${A[0]}"); outfiles=("$D/final.txt")
    ( run "${A[0]}" "${ctx}Inspect the code (read-only) and propose your best concrete solution.

REQUEST: $task" "$D/final.txt" ) &
    pids+=($!); track "proposing (${A[0]})" || return 130
    final=$(cat "$D/final.txt" 2>/dev/null || true)
    [ -n "$final" ] && emit_ev consensus "turn:int=$cur_turn" "title=Proposal (${A[0]})" "badge=solo" "text:file=$D/final.txt" "artifact=$D/final.txt"
    return 0
  fi

  run_debate_rounds() {
    local start_round=$1 end_round=$2 extra_steer=${3:-}
    round=$start_round
    while :; do
      pids=(); names=(); outfiles=()
      cur_phase_id="${cur_turn}-r${round}"
      local plabel
      if [ "$round" = 1 ]; then
        plabel="Round 1/$end_round · Independent proposals"
        printf '\n%s── round 1 · %s proposing independently%s\n' "$CY" "${A[*]}" "$R0"
      else
        plabel="Round $round/$end_round · Cross-checking & revising"
        printf '\n%s── round %s · cross-checking disagreements and revising%s\n' "$CY" "$round" "$R0"
      fi
      emit_ev phase "turn:int=$cur_turn" "phase_id=$cur_phase_id" "kind=round" \
        "label=$plabel" "agents:list=$(join_csv "${A[@]}")" "round:int=$round" "total:int=$end_round"

      for a in "${A[@]}"; do
        if [ "$round" = 1 ]; then
          p="You are one of ${#A[@]} engineers (${A[*]}) independently solving the user's request in this repository. Inspect the code as needed (read-only). Propose your best solution concisely (~250-400 words): approach, exact files to change, key edge cases/risks.

REQUEST: $task"
          p_full="${ctx}${p}"
          local send_p="$p"; has_session "$a" || send_p="$p_full"
        else
          others=""
          for b in "${A[@]}"; do
            if [ "$b" != "$a" ]; then
              others+="--- $b's latest position ---
$(cat "$D/r$((round-1))-$b.txt" 2>/dev/null || true)

"
            fi
          done
          local steer_blk=""
          [ -n "$extra_steer" ] && steer_blk=$'\n'"USER STEERING NOTE: $extra_steer"$'\n'
          p="You are $a, debating with ${A[*]} on this request (read-only). Read the other position(s), verify claims against the code, and respond concisely with:
1. What you agree on
2. Any real flaw or missing case in the other position(s) (skip nitpicks)
3. Your revised concrete plan (adopt better ideas freely)
Finish with exactly one last line: 'VERDICT: AGREE' if the group's approach is sound with no material disagreement left, otherwise 'VERDICT: DISAGREE'.
${steer_blk}
REQUEST: $task

$others"
          p_full="${ctx}${p}
YOUR PREVIOUS POSITION:
$(cat "$D/r$((round-1))-$a.txt" 2>/dev/null || true)"
          local send_p="$p"; has_session "$a" || send_p="$p_full"
        fi
        local rf="$D/r$round-$a.txt"
        emit_ev agent_start "turn:int=$cur_turn" "phase_id=$cur_phase_id" "agent=$a" "role=$([ "$round" = 1 ] && echo proposal || echo critique)"
        ( s=$SECONDS; run "$a" "$send_p" "$rf" "" "$p_full"; echo $((SECONDS-s)) > "$D/t$round-$a" ) &
        pids+=($!); names+=("$a"); outfiles+=("$rf")
      done
      track "round $round/$end_round" || return 130

      # Drop agents that failed, timed out, or were skipped by user so they never block the rest
      keep=()
      for a in "${A[@]}"; do
        f="$D/r$round-$a.txt"
        if [ -f "$f.failed" ] || [ ! -s "$f" ]; then
          :
        else
          keep+=("$a")
        fi
      done
      A=("${keep[@]+"${keep[@]}"}")
      if [ "${#A[@]}" -lt 2 ]; then
        if [ "${#A[@]}" = 1 ]; then
          printf '  %sOnly %s produced a usable answer; using it.%s\n' "$D0" "${A[0]}" "$R0"
          strip_verdict_file "$D/r$round-${A[0]}.txt" "$D/final.txt"
          final=$(cat "$D/final.txt" 2>/dev/null || true)
          [ -n "$final" ] && emit_ev consensus "turn:int=$cur_turn" "title=Answer (${A[0]} — peer unavailable)" "badge=single" "text:file=$D/final.txt" "artifact=$D/final.txt"
        else
          printf '  %s✖ no agents produced a usable answer%s\n' "$YE" "$R0"
          final=""
        fi
        return 2
      fi

      agree=0
      for a in "${A[@]}"; do
        local elapsed; elapsed=$(cat "$D/t$round-$a" 2>/dev/null || echo "?")
        if [ "$round" = 1 ]; then
          printf '  %s✔%s %s proposed (%ss)\n' "$GR" "$R0" "$a" "$elapsed"
        elif { tail -n 4 "$D/r$round-$a.txt" 2>/dev/null || true; } | grep -q 'VERDICT: AGREE'; then
          agree=$((agree+1))
          printf '  %s✔%s %s agrees (%ss)\n' "$GR" "$R0" "$a" "$elapsed"
        else
          printf '  %s↻%s %s still wants changes (%ss)\n' "$YE" "$R0" "$a" "$elapsed"
        fi
      done
      if [ "$round" -gt 1 ] && [ "$agree" -eq "${#A[@]}" ]; then
        printf '%s✔ consensus after %s rounds%s\n' "$GR" "$round" "$R0"
        break
      fi
      if [ "$round" -ge "$end_round" ]; then
        printf '%s✖ no full agreement after %s rounds (%s/%s agree) — merging best of both%s\n' "$YE" "$round" "$agree" "${#A[@]}" "$R0"
        break
      fi
      round=$((round+1))
      extra_steer=""
    done
    return 0
  }

  merge_positions() {
    lead=${A[0]}; all=""
    for a in "${A[@]}"; do
      strip_verdict_file "$D/r$round-$a.txt" "$D/answer-$a.txt"
      all+="--- $a ---
$(cat "$D/answer-$a.txt")

"
    done
    cur_phase_id="${cur_turn}-merge-${round}"
    emit_ev phase "turn:int=$cur_turn" "phase_id=$cur_phase_id" "kind=merge" \
      "label=Merging common plan ($lead)" "agents:list=$lead"
    emit_ev agent_start "turn:int=$cur_turn" "phase_id=$cur_phase_id" "agent=$lead" "role=merge"
    printf '\n%s── %s merging the common plan%s\n' "$CY" "$lead" "$R0"
    local mp="Merge these final positions into one crisp, concrete implementation plan (files, changes, verification). Where positions differed, pick the stronger choice and state why in 1 line. Output only the plan.

REQUEST: $task

$all"
    local mp_full="${ctx}${mp}"
    local send_mp="$mp"; has_session "$lead" || send_mp="$mp_full"
    pids=(); names=("$lead"); outfiles=("$D/final.txt")
    ( run "$lead" "$send_mp" "$D/final.txt" "" "$mp_full" ) &
    pids+=($!); track "merging" 1 || return 130
    final=$(grep -v '^VERDICT: ' "$D/final.txt" 2>/dev/null || true)
    if [ -z "$final" ] && [ -s "$D/answer-$lead.txt" ]; then
      final=$(cat "$D/answer-$lead.txt")
    fi
    printf '%s\n' "$final" > "$D/final.txt"
    local badge
    badge=$([ "$agree" -eq "${#A[@]}" ] && echo "agreed by all" || echo "best of both")
    emit_ev consensus "turn:int=$cur_turn" "title=Merged Plan" "badge=$badge" \
      "text:file=$D/final.txt" "artifact=$D/final.txt"
    render_card "$CC" "MERGED PLAN" "$D/final.txt" "$badge" 1
  }

  local rc=0
  run_debate_rounds 1 "$max" "" || rc=$?
  [ "$rc" = 130 ] && return 130
  if [ "$rc" = 0 ]; then
    merge_positions || return $?
  fi
  [ -n "$final" ] || return 0
  cp "$D/final.txt" "$S/last_plan.txt" 2>/dev/null || true

  # Post-debate action loop
  while :; do
    lead=${A[0]}
    local can_rev=0; [ "${#A[@]}" -ge 2 ] && can_rev=1
    emit_ev awaiting_action "turn:int=$cur_turn" "lead=$lead" "agents:list=$(join_csv "${A[@]}")" "can_review:bool=$can_rev"
    local opts="Enter/y = apply ($lead)"
    [ "$can_rev" = 1 ] && opts+=" · p = apply+review"
    opts+=" · r [note] = steer · <agent> = pick · n = plan only"
    local irc=0
    input "Next [$opts]: " single || irc=$?
    if [ "$irc" = 1 ]; then
      emit_ev action_taken "turn:int=$cur_turn" "action=keep" "by=$lead"
      record_history "$task" "debate — plan only" "$final" "$D/final.txt"
      return 1
    fi
    if [ "$irc" = 130 ]; then
      emit_ev action_taken "turn:int=$cur_turn" "action=keep" "by=$lead"
      printf '  %s(kept plan in context — not applied)%s\n' "$D0" "$R0"
      record_history "$task" "debate — plan only" "$final" "$D/final.txt"
      return 0
    fi
    local ans ans_lc
    ans=$(printf '%s' "$REPLY" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    ans_lc=$(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]')

    if [ "$ans_lc" = "n" ] || [ "$ans_lc" = "no" ] || [ "$ans_lc" = "plan" ]; then
      emit_ev action_taken "turn:int=$cur_turn" "action=keep" "by=$lead"
      printf '  %s✔ plan saved in context (%s)%s\n' "$D0" "$D/final.txt" "$R0"
      record_history "$task" "debate — plan only" "$final" "$D/final.txt"
      return 0
    fi

    if [ "$ans_lc" = "r" ] || [[ "$ans_lc" == r\ * ]]; then
      if [ "${#A[@]}" -lt 2 ]; then
        printf '  %sNeed 2+ active agents for another round.%s\n' "$YE" "$R0"
        continue
      fi
      local note=""; [[ "$ans" == *" "* ]] && note="${ans#* }"
      emit_ev action_taken "turn:int=$cur_turn" "action=steer" "note=$note"
      busy=1; tabnote UserPromptSubmit
      local next_r=$((round + 1))
      rc=0
      run_debate_rounds "$next_r" "$next_r" "$note" || rc=$?
      [ "$rc" = 130 ] && { record_history "$task" "debate — plan only" "$final" "$D/final.txt"; return 130; }
      [ "$rc" = 0 ] && { merge_positions || return $?; }
      cp "$D/final.txt" "$S/last_plan.txt" 2>/dev/null || true
      continue
    fi

    local who="" do_review=0 plan_src="$D/final.txt"
    case "$ans_lc" in
      ""|y|yes|ok|apply|go) who=$lead ;;
      p|pair|review) who=$lead; do_review=1 ;;
      *)
        if [[ "$ans_lc" =~ ^[1-9]$ ]] && [ "$ans_lc" -le "${#A[@]}" ]; then
          who="${A[$((ans_lc-1))]}"
        else
          local cand
          for cand in "${ALL[@]}"; do
            if [ "$ans_lc" = "$cand" ]; then who=$cand; break; fi
          done
        fi
        ;;
    esac

    if [ -z "$who" ]; then
      printf '  %sUnrecognized choice "%s" — use Enter/y, p, r [note], an agent name (%s), or n.%s\n' "$YE" "$ans" "${ALL[*]}" "$R0"
      continue
    fi

    emit_ev action_taken "turn:int=$cur_turn" "action=$([ "$do_review" = 1 ] && echo pair || echo apply)" "by=$who"
    busy=1; tabnote UserPromptSubmit
    snapshot_tree "$D/snap-apply.json"
    cur_phase_id="${cur_turn}-apply"
    emit_ev phase "turn:int=$cur_turn" "phase_id=$cur_phase_id" "kind=apply" \
      "label=Applying plan ($who)" "agents:list=$who"
    emit_ev agent_start "turn:int=$cur_turn" "phase_id=$cur_phase_id" "agent=$who" "role=apply"
    printf '\n%s── %s applying the plan%s\n' "$CY" "$who" "$R0"
    local ap="Implement this plan in the repository now, run quick relevant checks, and summarize in 3-5 lines what you changed.

REQUEST: $task

PLAN (also at $plan_src):
$(cat "$plan_src")"
    local ap_full="${ctx}${ap}"
    local send_ap="$ap"; has_session "$who" || send_ap="$ap_full"
    pids=(); names=("$who"); outfiles=("$D/apply.txt")
    ( run "$who" "$send_ap" "$D/apply.txt" write "$ap_full" ) &
    pids+=($!); track "applying ($who)" || { record_history "$task" "debate — plan only" "$final" "$D/final.txt"; return 130; }
    local out; out=$(cat "$D/apply.txt" 2>/dev/null || true)

    if [ "$do_review" = 1 ] && [ "${#A[@]}" -ge 2 ]; then
      local revs="" c
      for c in "${A[@]}"; do [ "$c" != "$who" ] && revs+="${revs:+,}$c"; done
      review_and_fix "$task" "$D" "$D/snap-apply.json" "$who" "$revs" "$out" || return $?
      if [ -s "$D/fix1.txt" ]; then out+=$'\n\n'"Fixes:"$'\n'"$(cat "$D"/fix*.txt 2>/dev/null || true)"; fi
    elif turn_diff "$D/snap-apply.json" "$D/diff-apply.patch" "$D/stat-apply.txt"; then
      print_diff_stat "$D/stat-apply.txt" "$D/diff-apply.patch"
    fi
    final="$out"
    record_history "$task" "debate — applied by $who$([ "$do_review" = 1 ] && echo " + reviewed")" "$out" "$D/final.txt"
    return 0
  done
}

# ─── WORK TOGETHER MODE: parallel waves (disjoint files) → shared git-diff review → fix ───
together() {
  local task=$1 D="$S/$2" a lead
  mkdir -p "$D"
  active_team
  A=("${ACTIVE_A[@]}")
  lead=${A[0]}
  final=""
  build_context

  if [ "${#A[@]}" -lt 2 ]; then
    printf '  %sOnly %s is active; running solo.%s\n' "$YE" "$lead" "$R0"
    solo "$task" "$2" "$lead"
    return $?
  fi

  local wc_prompt; wc_prompt=$(printf '%s' "$task" | wc -w | tr -d ' ')
  if [ "$wc_prompt" -le 3 ] && printf '%s' "$task" | grep -qiE '^(hi|hello|hey|yo|sup|thanks|thank you|ok|okay|ping|test|status)\b'; then
    solo "$task" "$2" "$lead"
    return $?
  fi

  snapshot_tree "$D/snap-before.json"

  cur_phase_id="${cur_turn}-plan"
  emit_ev phase "turn:int=$cur_turn" "phase_id=$cur_phase_id" "kind=plan" \
    "label=Planning parallel waves ($lead)" "agents:list=$lead"
  emit_ev agent_start "turn:int=$cur_turn" "phase_id=$cur_phase_id" "agent=$lead" "role=plan"
  printf '\n%s── planning · %s splitting work across %s%s\n' "$CY" "$lead" "${A[*]}" "$R0"
  local plan_p="You lead ${#A[@]} engineers (${A[*]}) working together in this repository. Inspect the code read-only, then split the task into waves of concrete steps. Steps in the SAME wave run IN PARALLEL and MUST touch disjoint files; later waves build on earlier waves. Assign every engineer at least one step when the task naturally splits. Output ONLY lines of the form:
WAVE <number> | <engineer> | <files or scope> | <what to do>
using engineer names exactly as written (${A[*]}). No other text.

REQUEST: $task"
  local plan_full="${ctx}${plan_p}"
  local send_plan="$plan_p"; has_session "$lead" || send_plan="$plan_full"
  pids=(); names=("$lead"); outfiles=("$D/plan.txt")
  ( run "$lead" "$send_plan" "$D/plan.txt" "" "$plan_full" ) &
  pids+=($!); track "planning" 1 || return 130

  python3 -I - "$D/plan.txt" "$D/steps.tsv" "$D/steps.json" "${A[*]}" <<'PY'
import json, re, sys
plan_file, out_file, json_file, agents_str = sys.argv[1:5]
valid = set(agents_str.split())
try:
    lines = open(plan_file, encoding="utf-8").read().splitlines()
except OSError:
    lines = []

parsed = []
wave_re = re.compile(r"^\s*[\d.*-]*\s*WAVE\s+(\d+)\s*\|\s*([a-z]+)\s*\|\s*([^|]*)\|\s*(.+)$", re.I)
step_re = re.compile(r"^\s*[\d.*-]*\s*STEP\s+([a-z]+)\s*:\s*(.+)$", re.I)
seq = 1
for line in lines:
    m = wave_re.match(line)
    if m:
        w, who, scope, desc = int(m.group(1)), m.group(2).lower(), m.group(3).strip(), m.group(4).strip()
        if who in valid and desc:
            parsed.append((w, who, scope or "(unspecified)", desc))
        continue
    m2 = step_re.match(line)
    if m2:
        who, desc = m2.group(1).lower(), m2.group(2).strip()
        if who in valid and desc:
            parsed.append((seq, who, "(unspecified)", desc))
            seq += 1

parsed.sort(key=lambda x: x[0])
with open(out_file, "w", encoding="utf-8") as f:
    for w, who, scope, desc in parsed:
        f.write(f"{w}\t{who}\t{scope.replace(chr(9), ' ')}\t{desc.replace(chr(9), ' ')}\n")
with open(json_file, "w", encoding="utf-8") as jf:
    json.dump([{"wave": w, "agent": who, "scope": sc, "task": ds} for w, who, sc, ds in parsed], jf)
PY

  if [ ! -s "$D/steps.tsv" ]; then
    printf '  %sNo structured plan from %s — switching to pair (build + review).%s\n' "$YE" "$lead" "$R0"
    pair "$task" "$2"
    return $?
  fi

  emit_ev plan_waves "turn:int=$cur_turn" "waves:json=$(cat "$D/steps.json")"

  local plan_text=""
  printf '%s  plan:%s\n' "$D0" "$R0"
  local w_num w_who w_scope w_desc idx=0
  local -a s_wave=() s_who=() s_scope=() s_desc=()
  while IFS=$'\t' read -r w_num w_who w_scope w_desc; do
    s_wave+=("$w_num"); s_who+=("$w_who"); s_scope+=("$w_scope"); s_desc+=("$w_desc")
    plan_text+="WAVE $w_num | $w_who | $w_scope | $w_desc"$'\n'
    printf '   %s▌%s w%s %-7s %s%s%s — %s\n' \
      "$([ "$ui" = 1 ] && printf '\e[38;5;%sm' "$(acolor "$w_who")" || true)" "$R0" \
      "$w_num" "$w_who" "$D0" "[$w_scope]" "$R0" "$w_desc"
  done < "$D/steps.tsv"

  local done_so_far="" wave_list unique_w
  wave_list=$(cut -f1 "$D/steps.tsv" | sort -nu)
  local w_idx=0 total_waves
  total_waves=$(printf '%s\n' "$wave_list" | wc -l | tr -d ' ')

  for unique_w in $wave_list; do
    w_idx=$((w_idx+1))
    local -a batch_idx=()
    for idx in "${!s_wave[@]}"; do
      [ "${s_wave[idx]}" = "$unique_w" ] && batch_idx+=("$idx")
    done

    local sub_b=0
    while [ "${#batch_idx[@]}" -gt 0 ]; do
      sub_b=$((sub_b+1))
      local -a run_now=() defer=() used_agents=()
      for idx in "${batch_idx[@]}"; do
        local who="${s_who[idx]}" dup=0 u
        for u in "${used_agents[@]+"${used_agents[@]}"}"; do
          [ "$u" = "$who" ] && dup=1 && break
        done
        if [ "$dup" = 0 ]; then
          run_now+=("$idx"); used_agents+=("$who")
        else
          defer+=("$idx")
        fi
      done

      pids=(); names=(); outfiles=()
      cur_phase_id="${cur_turn}-w${w_idx}-${sub_b}"
      emit_ev phase "turn:int=$cur_turn" "phase_id=$cur_phase_id" "kind=wave" \
        "label=Wave $w_idx/$total_waves · ${used_agents[*]}" "agents:list=$(join_csv "${used_agents[@]}")" \
        "round:int=$w_idx" "total:int=$total_waves"
      printf '\n%s── wave %s/%s · %s%s\n' "$CY" "$w_idx" "$total_waves" "${used_agents[*]}" "$R0"
      for idx in "${run_now[@]}"; do
        local who="${s_who[idx]}" sc="${s_scope[idx]}" ds="${s_desc[idx]}"
        local sf="$D/step-$idx-$who.txt"
        local sp="You are $who, working together with ${A[*]} on this request. Edit ONLY your assigned files/scope so you do not conflict with teammates running in parallel.

REQUEST: $task

THE PLAN:
$plan_text
DONE SO FAR:
${done_so_far:-(nothing yet)}

YOUR STEP (wave $unique_w · $sc): $ds

Complete your step now and finish with a 2-4 line summary of what you changed."
        local sp_full="${ctx}${sp}"
        local send_sp="$sp"; has_session "$who" || send_sp="$sp_full"
        emit_ev agent_start "turn:int=$cur_turn" "phase_id=$cur_phase_id" "agent=$who" "role=$sc"
        ( run "$who" "$send_sp" "$sf" write "$sp_full" ) &
        pids+=($!); names+=("$who"); outfiles+=("$sf")
      done
      track "wave $w_idx/$total_waves" || return 130

      for idx in "${run_now[@]}"; do
        local who="${s_who[idx]}" outf="$D/step-$idx-$who.txt"
        local sout; sout=$(tail -c 1800 "$outf" 2>/dev/null || true)
        if [ -f "$outf.failed" ] || [ -z "$sout" ]; then
          local reason; reason=$(cat "$outf.failed" 2>/dev/null || echo "no output")
          sout="(failed: $reason)"
        fi
        done_so_far+="- $who [${s_scope[idx]}]: $sout"$'\n'
      done

      batch_idx=("${defer[@]+"${defer[@]}"}")
    done
  done

  local all_csv=""
  for a in "${A[@]}"; do all_csv+="${all_csv:+,}$a"; done
  review_and_fix "$task" "$D" "$D/snap-before.json" "$lead" "$all_csv" "$done_so_far" || return $?

  final="$done_so_far"
  local badge="review open"
  if [ "$review_ok" = 1 ]; then
    badge="reviewed and approved"
    final+=$'\n'"Reviewed by ${A[*]}: LGTM."
  elif [ -n "$review_issues" ]; then
    final+=$'\n'"Open review notes:"$'\n'"$review_issues"
  elif [ -n "$review_skipped" ]; then
    final+=$'\n'"Review skipped: ${review_skipped%; }"
  fi
  printf '%s\n' "$final" > "$D/final.txt"
  emit_ev consensus "turn:int=$cur_turn" "title=Worked Together (${A[*]})" \
    "badge=$badge" "text:file=$D/final.txt" "artifact=$D/final.txt"
  render_card "$CC" "WORKED TOGETHER" "$D/final.txt" "$badge" 1
  record_history "$task" "worked together (${A[*]})" "$final" "$D/final.txt"
}

# ─── SOLO MODE ───
solo() {
  local task=$1 D="$S/$2" who=${3:-} a
  mkdir -p "$D"
  if [ -z "$who" ]; then
    active_team
    who=${ACTIVE_A[0]}
  fi
  build_context
  snapshot_tree "$D/snap-before.json"
  cur_phase_id="${cur_turn}-solo"
  emit_ev phase "turn:int=$cur_turn" "phase_id=$cur_phase_id" "kind=solo" \
    "label=$who handling solo" "agents:list=$who"
  emit_ev agent_start "turn:int=$cur_turn" "phase_id=$cur_phase_id" "agent=$who" "role=solo"
  printf '\n%s── %s handles this on its own%s\n' "$CY" "$who" "$R0"
  local sp="$task"
  local sp_full="${ctx}${task}"
  has_session "$who" || sp="$sp_full"
  pids=(); names=("$who"); outfiles=("$D/solo.txt")
  ( run "$who" "$sp" "$D/solo.txt" write "$sp_full" ) &
  pids+=($!); track "$who" || return 130
  if turn_diff "$D/snap-before.json" "$D/diff.patch" "$D/stat.txt"; then
    print_diff_stat "$D/stat.txt" "$D/diff.patch"
  fi
  final=$(cat "$D/solo.txt" 2>/dev/null || true)
  record_history "$task" "$who alone" "$final" "$D/solo.txt"
}

# ─── Intent & Triage ───
in_all() { local x; for x in "${ALL[@]}"; do [ "$x" = "$1" ] && return 0; done; return 1; }

intent() {
  local lc tok a named=() team_words=0 all_words=0 together_words=0 pair_words=0 mapped note=""
  lc=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  for tok in claude codex gemini agy antigravity; do
    printf '%s' "$lc" | grep -Eqw "$tok" || continue
    case "$tok" in
      antigravity) mapped=agy ;;
      gemini) if in_all gemini; then mapped=gemini; elif in_all agy; then mapped=agy; note=" (gemini → agy)"; else mapped=""; fi ;;
      *) mapped=$tok ;;
    esac
    [ -n "$mapped" ] && in_all "$mapped" || continue
    for a in ${named[@]+"${named[@]}"}; do [ "$a" = "$mapped" ] && continue 2; done
    named+=("$mapped")
  done
  printf '%s' "$lc" | grep -Eq "(^|[^a-z])(both|all of you|everyone|each of you|you two|you all|the two of you|all agents)([^a-z]|$)|debate|agree|cross-check|second opinion|consensus|compare notes" && team_words=1
  printf '%s' "$lc" | grep -Eq "(^|[^a-z])(both|all of you|everyone|each of you|you two|you all|the two of you|all agents)([^a-z]|$)" && all_words=1
  printf '%s' "$lc" | grep -Eq "work(ing)? together|collaborat|split the work|divide the work|build it together|in parallel" && together_words=1
  printf '%s' "$lc" | grep -Eq "pair on|build and review|code and review|review each other|cross[- ]review" && pair_words=1

  if [ "${#named[@]}" -ge 2 ]; then TEAM=("${named[@]}"); why="you asked for ${named[*]}$note"
  elif [ "$all_words" = 1 ] && [ "${#ALL[@]}" -ge 2 ]; then TEAM=("${ALL[@]}"); why="you asked for all of them"
  elif [ "${#named[@]}" = 1 ] && [ "$team_words" = 0 ] && [ "$together_words" = 0 ] && [ "$pair_words" = 0 ]; then
    how=solo; direct=${named[0]}; why="you asked for ${named[0]}$note"; return 0
  elif [ "$team_words" = 1 ] || [ "$together_words" = 1 ] || [ "$pair_words" = 1 ]; then
    [ "${#ALL[@]}" -ge 2 ] || return 1; TEAM=("${ALL[@]}"); why="you asked for several agents"
  else return 1; fi

  if [ "$pair_words" = 1 ]; then how=pair
  elif [ "$together_words" = 1 ]; then how=together
  else how=debate; fi

  if printf '%s' "$lc" | grep -Eq "(until|till|so that|so) (you|they|it)( both| all)? (agree|are agreed|is agreed)|until (it'?s|its|there'?s) (agreed|consensus)|till (it'?s|its) agreed|until (you )?(reach|have) (a )?consensus"; then
    max=8; why="$why — up to $max rounds"
  fi
  return 0
}

triage() {
  local t=$1 words judge="" line a
  words=$(printf '%s' "$t" | wc -w | tr -d ' ')
  how=solo; why=""
  [ "$words" -le 5 ] && { why="short request"; return; }
  case "$t" in *\?) [ "$words" -le 25 ] && { why="a question"; return; } ;; esac

  for a in "${ALL[@]}"; do [ "$a" = claude ] && ! is_skipped claude && judge=claude; done
  if [ -z "$judge" ]; then
    if printf '%s' "$t" | grep -qiE '\b(architect|design|compare|tradeoff|should we|approach|plan|proposal|review)\b'; then
      how=debate; why="design / tradeoff prompt"
    elif [ "$words" -ge 15 ]; then
      how=pair; why="build + cross-review"
    else
      how=solo; why="straightforward request"
    fi
    return
  fi

  local sv=$LIVE sv_ev=$EVENTS; LIVE=/dev/null; EVENTS=/dev/null; cl_model=(--model haiku)
  pids=(); names=("$judge"); outfiles=("$S/triage.txt"); cur_phase_id=""
  ( KNIFE_NO_RESUME=1 run "$judge" "Decide how many engineers this request deserves. Answer with exactly one line, no tools needed.
SOLO: questions, explanations, lookups, tiny edits, obvious one-line bug fixes.
PAIR: building/implementing a feature or non-trivial fix where one engineer codes and another reviews the diff.
DEBATE: architecture/design decisions, ambiguous or risky changes, comparing approaches, reviewing proposals.
TOGETHER: a large multi-component build cleanly separable into parallel files.
When unsure between SOLO and PAIR for real code changes, choose PAIR; for simple questions choose SOLO.
Format: SOLO: <reason> | PAIR: <reason> | DEBATE: <reason> | TOGETHER: <reason>

REQUEST: $t" "$S/triage.txt" ) &
  pids+=($!); track "deciding how to handle this" 1 || { LIVE=$sv; EVENTS=$sv_ev; cl_model=(); return 130; }
  LIVE=$sv; EVENTS=$sv_ev; cl_model=()
  line=$(grep -m1 -E '^(SOLO|PAIR|DEBATE|TOGETHER)' "$S/triage.txt" 2>/dev/null || true)
  case "$line" in
    PAIR*) how=pair ;;
    DEBATE*) how=debate ;;
    TOGETHER*) how=together ;;
    *) how=solo ;;
  esac
  why=${line#*: }; [ -n "$line" ] || why="straightforward request"
}

# ─── Banner & helper commands ───
emit_session_state() {
  local mjson; mjson=$(configured_models_json)
  emit_ev session "agents:list=$(join_csv "${ALL[@]}")" "mode=$mode" "lead=${ALL[0]}" "dir=$S" "models:json=$mjson"
}

show_status_cmd() {
  printf '%sTeam:%s %s  %sLead:%s %s  %sMode:%s %s\n' "$B" "$R0" "${ALL[*]}" "$B" "$R0" "${ALL[0]}" "$B" "$R0" "$mode"
  local a sid
  for a in "${ALL[@]}"; do
    sid=$(get_session "$a")
    if is_skipped "$a"; then
      printf '  %s✖ %-7s skipped%s (%s)\n' "$YE" "$a" "$R0" "$(skip_reason "$a")"
    elif [ -n "$sid" ]; then
      printf '  %s● %-7s active%s  session %s\n' "$GR" "$a" "$R0" "$sid"
    else
      printf '  %s○ %-7s ready%s   (new session on next turn)\n' "$D0" "$a" "$R0"
    fi
  done
  printf '%sTranscripts:%s %s\n' "$D0" "$R0" "$S"
}

show_help_cmd() {
  cat <<EOF
Commands:
  /pair <prompt>      lead builds, peer(s) review the git diff, lead fixes until LGTM
  /debate <prompt>    independent proposals → cross-critique → merged plan → apply/pair/steer/keep
  /together <prompt>  parallel waves on disjoint files → shared diff review → fix
  /solo <prompt>      lead handles it alone
  /<agent> <prompt>   send directly to one agent (${ALL[*]})
  /mode <m>           switch default mode (auto | pair | debate | together)
  /model <agent> <m>  override model for an agent (or "default" to reset)
  /effort <agent> <e> override reasoning effort for an agent (or "default")
  /swap               rotate who leads/builds (${ALL[*]})
  /status             show agents, active session IDs, skipped agents
  /retry [agent]      re-enable a skipped/quota-limited agent
  /reset              clear persisted CLI session IDs (fresh agent memory)
  /exit               leave session
Multi-line: paste normally (bracketed paste) or press Alt+Enter / Ctrl-J; Ctrl-C cancels a running turn.
EOF
}

print_banner() {
  local legend="" a modetxt
  for a in "${ALL[@]}"; do
    if [ "$ui" = 1 ]; then
      legend+="$(printf '\e[38;5;%sm● %s\e[0m  ' "$(acolor "$a")" "$a")"
    else
      legend+="$a "
    fi
  done
  case "$mode" in
    auto)     modetxt="auto (solo · pair · debate · together)" ;;
    pair)     modetxt="pair (${ALL[0]} builds · ${ALL[*]:1} reviews)" ;;
    debate)   modetxt="debating" ;;
    together) modetxt="working together in waves" ;;
  esac
  printf '%sTeam:%s %s— %s\n%sPer prompt: /pair /debate /together /solo /<agent> · /swap /status /help · Ctrl-C cancels turn · /exit leaves%s\n%sTranscripts: %s%s\n' \
    "$B" "$R0" "$legend" "$modetxt" "$D0" "$R0" "$D0" "$S" "$R0"
}

emit_session_state
print_banner

# Resume turn numbering cleanly if this tab relaunched into an existing debate dir
n=$(python3 -I - "$EVENTS" <<'PY' 2>/dev/null || echo 0
import json, sys
mx = 0
try:
    for line in open(sys.argv[1], encoding="utf-8"):
        try:
            t = int(json.loads(line).get("turn") or 0)
            if t > mx: mx = t
        except Exception:
            pass
except OSError:
    pass
print(mx)
PY
)
prompt=$first
while :; do
  if [ -z "$prompt" ]; then
    irc=0
    input "‹${ALL[*]} · ${mode}› " || irc=$?
    if [ "$irc" = 1 ]; then break; fi
    if [ "$irc" = 130 ]; then
      printf '%s(Ctrl-D or /exit to leave)%s\n' "$D0" "$R0"
      continue
    fi
    prompt=$REPLY
  fi
  trimmed=$(printf '%s' "$prompt" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  case "$trimmed" in
    "") prompt=""; continue ;;
    /exit|/quit|exit) break ;;
    /help) show_help_cmd; prompt=""; continue ;;
    /status) show_status_cmd; prompt=""; continue ;;
    /swap)
      if [ "${#ALL[@]}" -ge 2 ]; then
        ALL=("${ALL[@]:1}" "${ALL[0]}")
        printf '%s↻ lead is now %s%s (%s)\n' "$CY" "${ALL[0]}" "$R0" "${ALL[*]}"
        emit_session_state
        emit_ev notice "level=info" "text=Lead rotated to ${ALL[0]} (${ALL[*]})"
      fi
      prompt=""; continue
      ;;
    /reset)
      rm -f "$S"/sessions/*.id
      printf '%s↻ cleared per-agent session IDs — next turn starts fresh contexts%s\n' "$CY" "$R0"
      emit_ev notice "level=info" "text=Cleared per-agent session IDs — next turn starts fresh"
      prompt=""; continue
      ;;
    /retry|/retry\ *)
      target="${trimmed#/retry}"; target=${target# }
      if [ -n "$target" ]; then
        unskip_agent "$target"
        printf '%s↻ %s re-enabled%s\n' "$GR" "$target" "$R0"
        emit_ev notice "level=ok" "text=${target} re-enabled"
      else
        rm -f "$S"/skipped/*
        printf '%s↻ all skipped agents re-enabled%s\n' "$GR" "$R0"
        emit_ev notice "level=ok" "text=All skipped agents re-enabled"
      fi
      prompt=""; continue
      ;;
    /auto|/pair|/debate|/together)
      mode="${trimmed#/}"
      printf '%s↻ mode is now %s%s\n' "$CY" "$mode" "$R0"
      emit_session_state
      emit_ev notice "level=info" "text=Default mode switched to ${mode}"
      prompt=""; continue
      ;;
    /solo)
      printf '%susage: /solo <prompt>%s\n' "$YE" "$R0"
      prompt=""; continue
      ;;
    /mode\ *)
      newm="${trimmed#/mode }"
      case "$newm" in
        auto|pair|debate|together)
          mode=$newm
          printf '%s↻ mode is now %s%s\n' "$CY" "$mode" "$R0"
          emit_session_state
          emit_ev notice "level=info" "text=Default mode switched to ${mode}"
          ;;
        *) printf '%sunknown mode "%s" (expected: auto, pair, debate, together)%s\n' "$YE" "$newm" "$R0" ;;
      esac
      prompt=""; continue
      ;;
    /model\ *)
      rest="${trimmed#/model }"
      read -r m_agent m_val <<< "$rest"
      if [ -n "$m_agent" ] && in_all "$m_agent" && [ -n "$m_val" ]; then
        set_override_field "$m_agent" model "$m_val"
        printf '%s↻ %s model set to %s%s\n' "$CY" "$m_agent" "$m_val" "$R0"
        emit_session_state
        emit_ev notice "level=info" "text=${m_agent} model set to ${m_val}"
      else
        printf '%susage: /model <%s> <model|default>%s\n' "$YE" "$(join_csv "${ALL[@]}")" "$R0"
      fi
      prompt=""; continue
      ;;
    /effort\ *)
      rest="${trimmed#/effort }"
      read -r e_agent e_val <<< "$rest"
      if [ -n "$e_agent" ] && in_all "$e_agent" && [ -n "$e_val" ]; then
        set_override_field "$e_agent" effort "$e_val"
        printf '%s↻ %s effort set to %s%s\n' "$CY" "$e_agent" "$e_val" "$R0"
        emit_session_state
        emit_ev notice "level=info" "text=${e_agent} effort set to ${e_val}"
      else
        printf '%susage: /effort <%s> <effort|default>%s\n' "$YE" "$(join_csv "${ALL[@]}")" "$R0"
      fi
      prompt=""; continue
      ;;
  esac

  printf '\n%s› %s%s\n' "$B" "$prompt" "$R0"
  n=$((n+1)); cur_turn=$n; final=""
  emit_ev user "turn:int=$cur_turn" "text=$prompt"
  busy=1; tabnote UserPromptSubmit
  how=$mode; direct=""; slash=0; TEAM=("${ALL[@]}"); max=$max_default
  case "$trimmed" in
    "/solo "*) how=solo; slash=1; prompt=${trimmed#/solo } ;;
    "/pair "*) how=pair; slash=1; prompt=${trimmed#/pair } ;;
    "/debate "*) how=debate; slash=1; prompt=${trimmed#/debate } ;;
    "/together "*) how=together; slash=1; prompt=${trimmed#/together } ;;
    /*" "*)
      for a in "${ALL[@]}"; do
        case "$trimmed" in
          "/$a "*) how=solo; slash=1; direct=$a; prompt=${trimmed#/$a } ;;
        esac
      done
      ;;
  esac

  why=""
  if [ "$slash" = 0 ] && intent "$prompt"; then
    printf '  %s⇢ %s%s  %s%s%s\n' "$B" "$how" "$R0" "$D0" "$why" "$R0"
  elif [ "$how" = auto ]; then
    trc=0
    triage "$prompt" || trc=$?
    if [ "$trc" = 130 ]; then prompt=""; continue; fi
    printf '  %s⇢ %s%s  %s%s%s\n' "$B" "$how" "$R0" "$D0" "$why — /solo, /pair, /debate or /together to override" "$R0"
  fi
  emit_ev route "turn:int=$cur_turn" "how=$how" "why=$why" "team:list=$(join_csv "${TEAM[@]}")"

  turn_rc=0
  case "$how" in
    solo)     solo "$prompt" "$n" "$direct" || turn_rc=$? ;;
    pair)     pair "$prompt" "$n" || turn_rc=$? ;;
    together) together "$prompt" "$n" || turn_rc=$? ;;
    debate)   debate "$prompt" "$n" || turn_rc=$? ;;
  esac
  if [ "$turn_rc" != 130 ]; then
    emit_ev turn_done "turn:int=$cur_turn" "status=ok"
  fi
  if [ "$turn_rc" = 1 ]; then break; fi
  prompt=""
done
