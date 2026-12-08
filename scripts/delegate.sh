#!/usr/bin/env bash
# Copyright (c) 2026 Jeongcheol Kim
# Licensed under the MIT License; see LICENSE at the repository root.
# SPDX-License-Identifier: MIT
# Delegates one task to Mistral Vibe locally (vibe -p) or to the sandboxed Devin CLI.
#
# Config precedence: CLI flags > environment variables > .claude/delegate.env > built-in defaults.
# Each run appends one index line to <log>/runs.log and writes <log>/runs/<ts>/ containing
# stdout.txt, stderr.txt and export.json (normalized usage, cost, stop reason, warnings).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"
CONFIG_FILE="$PROJECT_DIR/.claude/delegate.env"

MODEL="" AGENT="" RESUME="" RUN_ID="" ALIAS="" MAX_TURNS="" MAX_PRICE="" MAX_TOKENS="" TIME_LIMIT="" OUTPUT="" LOG_DIR="" TASK_FILE="" DOCTOR=0
PROVIDER=""
TASK=""

usage() {
  cat <<'EOF'
Usage: delegate.sh [options] -- "<task prompt>"
       delegate.sh [options] --task-file PATH
       delegate.sh --doctor

Options:
  --provider NAME   Delegation backend: vibe (default) or devin
  --model NAME      Backend model name/alias (--model); empty = backend default routing
  --agent NAME      Vibe agent profile (--agent), e.g. from ~/.vibe/agents/; vibe only
  --resume ID       Resume existing backend session ID; the task is
                    appended to that session as a follow-up message. The session
                    keeps its saved model unless --model is supplied.
  --run-id TS       Fix the run directory name (used by scripts/delegate_mcp.py for
                    background runs so the caller knows run_dir up front).
  --alias NAME      Human-friendly name for this run, recorded in started.json /
                    meta.json and in the MCP server's aliases.json registry, so
                    delegate_wait / delegate_interrupt / delegate_status can address the run
                    by NAME instead of the timestamp.
  --max-turns N     Max assistant turns (--max-turns); vibe only
  --max-price D     Max cumulative cost in USD (--max-price); vibe only
  --max-tokens N    Max cumulative tokens (--max-tokens); vibe only
  --time-limit S    Interrupt the run after S seconds (--time-limit)
  --output FMT      vibe -p output: text (default) | json | streaming; vibe only
  --log-dir DIR     Run log dir (absolute, or relative to the project root)
  --config FILE     Config file (default: .claude/delegate.env)
  --doctor          Check the integration without running a task
  -h, --help        This help

Config keys (file .claude/delegate.env or environment):
  DELEGATE_PROVIDER, DELEGATE_MODEL, DELEGATE_AGENT,
  DELEGATE_MAX_TURNS, DELEGATE_MAX_PRICE, DELEGATE_MAX_TOKENS,
  DELEGATE_TIME_LIMIT, DELEGATE_OUTPUT, DELEGATE_LOG_DIR
  DELEGATE_META_FILE (internal: JSON run metadata path used by scripts/delegate_mcp.py)
EOF
}

# Prints the value of the first KEY=VALUE line in FILE; never evaluates the file.
cfg_get() {
  local file="$1" key="$2" line k v
  [[ -f "$file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    k="${line%%=*}"; v="${line#*=}"
    k="${k//[[:space:]]/}"
    if [[ "$k" == "$key" ]]; then printf '%s' "$v"; return 0; fi
  done < "$file"
  return 1
}

doctor() {
  local fails=0
  check() {
    printf '%s\t%s\t%s\n' "$1" "$2" "$3"
    [[ "$1" == "FAIL" ]] && fails=$((fails + 1))
    return 0
  }
  if [[ "$PROVIDER" == "devin" ]]; then
    if command -v python3 >/dev/null 2>&1; then
      check PASS "python3" "$(python3 --version 2>&1)"
    else
      check FAIL "python3" "python3 not on PATH (required by scripts/delegate_devin.py)"
    fi
    local devin_bin devin_bin_expanded auth_out auth_rc devin_ok=0
    devin_bin="${DELEGATE_DEVIN_CLI:-devin}"
    devin_bin_expanded="$(python3 -c 'import os,sys; print(os.path.expanduser(sys.argv[1]))' "$devin_bin" 2>/dev/null || true)"
    [[ -n "$devin_bin_expanded" ]] && devin_bin="$devin_bin_expanded"
    if command -v "$devin_bin" >/dev/null 2>&1 || [[ -x "$devin_bin" ]]; then
      devin_ok=1
      check PASS "devin-cli" "$("$devin_bin" --version 2>&1 | head -1)"
    else
      check FAIL "devin-cli" "devin not on PATH (install: https://docs.devin.ai/cli)"
    fi
    if [[ "$devin_ok" -eq 1 ]]; then
      auth_rc=0
      auth_out="$("$devin_bin" auth status 2>&1)" || auth_rc=$?
      if [[ "$auth_rc" -ne 0 ]]; then
        check FAIL "devin-auth" "devin auth status failed: $(printf '%s' "$auth_out" | head -1)"
      elif [[ -z "$auth_out" ]]; then
        check FAIL "devin-auth" "devin auth status produced no output"
      elif printf '%s' "$auth_out" | grep -qi 'not logged in'; then
        check FAIL "devin-auth" "not logged in; run devin auth login"
      else
        check PASS "devin-auth" "$(printf '%s' "$auth_out" | head -1)"
      fi
      case "$(uname -s 2>/dev/null)" in
        Darwin)
          check PASS "devin-sandbox" "macOS Seatbelt sandbox available" ;;
        Linux)
          if command -v bwrap >/dev/null 2>&1 && command -v socat >/dev/null 2>&1; then
            check PASS "devin-sandbox" "bubblewrap and socat available"
          else
            check FAIL "devin-sandbox" "install bubblewrap and socat, or run devin sandbox setup"
          fi ;;
        MINGW*|MSYS*|CYGWIN*|Windows_NT)
          check FAIL "devin-sandbox" "Devin CLI OS sandboxing is not supported on Windows" ;;
        *)
          check WARN "devin-sandbox" "unknown platform; verify devin --sandbox manually" ;;
      esac
    else
      check FAIL "devin-auth" "requires the devin CLI"
      check FAIL "devin-sandbox" "requires the devin CLI"
    fi
    if command -v vibe >/dev/null 2>&1; then
      check PASS "vibe-cli" "$(vibe --version 2>&1) (available for --provider vibe)"
    else
      check WARN "vibe-cli" "vibe not on PATH; only needed for --provider vibe"
    fi
  else
    if command -v vibe >/dev/null 2>&1; then
      check PASS "vibe-cli" "$(vibe --version 2>&1)"
    else
      check FAIL "vibe-cli" "vibe not on PATH (install: uv tool install mistral-vibe)"
    fi
    if command -v "${DELEGATE_DEVIN_CLI:-devin}" >/dev/null 2>&1 || [[ -x "${DELEGATE_DEVIN_CLI:-devin}" ]]; then
      check PASS "devin-cli" "available for --provider devin"
    else
      check WARN "devin-cli" "devin not on PATH; only needed for --provider devin"
    fi
  fi
  if command -v claude >/dev/null 2>&1; then
    check PASS "claude-code" "$(claude --version 2>&1 | head -1)"
  else
    check WARN "claude-code" "claude not on PATH here; .claude/ still loads in any Claude Code session on this repo"
  fi
  if [[ -f "$CONFIG_FILE" ]]; then
    local n
    n="$(grep -cE '^[A-Za-z_][A-Za-z0-9_]*=' "$CONFIG_FILE" || true)"
    check PASS "config" "$CONFIG_FILE ($n keys)"
  else
    check WARN "config" "$CONFIG_FILE missing; built-in defaults apply"
  fi
  if mkdir -p "$LOG_DIR_ABS/runs" 2>/dev/null && [[ -w "$LOG_DIR_ABS" ]]; then
    check PASS "log-dir" "$LOG_DIR_ABS writable"
  else
    check FAIL "log-dir" "$LOG_DIR_ABS not writable"
  fi
  if [[ -f "$PROJECT_DIR/.mcp.json" && -f "$SCRIPT_DIR/delegate_mcp.py" ]]; then
    check PASS "mcp" ".mcp.json + scripts/delegate_mcp.py present (tools: mcp__delegate__delegate_run/wait/status/interrupt/doctor)"
  else
    check FAIL "mcp" ".mcp.json or scripts/delegate_mcp.py missing"
  fi
  if command -v jq >/dev/null 2>&1; then
    check PASS "jq" "available for export.json pretty-printing"
  else
    check WARN "jq" "not found; exports are read as raw json"
  fi
  echo "doctor: $fails failure(s)"
  [[ "$fails" -eq 0 ]]
}

run_task() {
  local ts run_dir out err start dur rc rc2 preview alias_json args=()
  ts="${RUN_ID:-$(date +%Y%m%d-%H%M%S)}"
  run_dir="$LOG_DIR_ABS/runs/$ts"
  mkdir -p "$run_dir"
  chmod 700 "$run_dir" 2>/dev/null || true
  out="$run_dir/stdout.txt"; err="$run_dir/stderr.txt"
  preview="$(printf '%s' "$TASK$TASK_FILE" | tr '\t\n\r"\\' '    ' | cut -c1-160)"
  alias_json="$(printf '%s' "$ALIAS" | tr -d '"\\')"
  local run_mode=smart
  [[ "$PROVIDER" == "devin" ]] && run_mode=sandbox
  printf '{"run":"%s","alias":"%s","wrapper_pid":%s,"started_at":"%s","provider":"%s","mode":"%s","model":"%s","agent":"%s","resume":"%s","task_preview":"%s"}\n' \
    "$ts" "$alias_json" "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$PROVIDER" "$run_mode" "${MODEL:-}" "${AGENT:-}" "${RESUME:-}" "$preview" \
    > "$run_dir/started.json"

  local cmd=()
  if [[ "$PROVIDER" == "devin" ]]; then
    cmd=(python3 "$SCRIPT_DIR/delegate_devin.py" --output-dir "$run_dir" --project-dir "$PROJECT_DIR")
    if [[ -n "$TASK_FILE" ]]; then cmd+=(--prompt-file "$TASK_FILE"); else cmd+=(--task "$TASK"); fi
    [[ -n "$MODEL" ]] && cmd+=(--model "$MODEL")
    [[ -n "$RESUME" ]] && cmd+=(--session-id "$RESUME")
    [[ -n "$TIME_LIMIT" ]] && cmd+=(--time-limit "$TIME_LIMIT")
  else
    if [[ -n "$TASK_FILE" ]]; then args+=(--prompt-file "$TASK_FILE"); else args+=(-p "$TASK"); fi
    args+=(--workdir "$PROJECT_DIR" --trust --output "$OUTPUT" --output-dir "$run_dir")
    args+=(--smart-approve)
    [[ -n "$MODEL" ]] && args+=(--model "$MODEL")
    [[ -n "$AGENT" ]] && args+=(--agent "$AGENT")
    [[ -n "$RESUME" ]] && args+=(--resume "$RESUME")
    [[ -n "$MAX_TURNS" ]] && args+=(--max-turns "$MAX_TURNS")
    [[ -n "$MAX_PRICE" ]] && args+=(--max-price "$MAX_PRICE")
    [[ -n "$MAX_TOKENS" ]] && args+=(--max-tokens "$MAX_TOKENS")
    [[ -n "$TIME_LIMIT" ]] && args+=(--time-limit "$TIME_LIMIT")
    cmd=(vibe "${args[@]}")
  fi

  start="$(date +%s)"
  "${cmd[@]}" >"$out" 2>"$err" &
  child_pid=$!
  trap 'kill -TERM "$child_pid" 2>/dev/null' TERM
  set +e
  wait "$child_pid"
  rc=$?
  if [[ "$rc" -eq 143 ]]; then
    # A trapped SIGTERM can interrupt bash's wait before the child has finished
    # cleanup. Wait once more so the backend can write export.json and exit itself.
    wait "$child_pid" 2>/dev/null
    rc2=$?
    [[ "$rc2" -ne 127 ]] && rc=$rc2
  fi
  set -e
  trap - TERM
  dur=$(( $(date +%s) - start ))

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$ts" "$rc" "$dur" "$run_mode" "${MODEL:-default}" "${AGENT:--}" "$MAX_TURNS" "$MAX_PRICE" "$preview" \
    >> "$LOG_DIR_ABS/runs.log"

  if [[ -n "${DELEGATE_META_FILE:-}" ]]; then
    printf '{"run":"%s","alias":"%s","rc":%s,"duration_s":%s,"run_dir":"%s","provider":"%s","mode":"%s","model":"%s","agent":"%s"}\n' \
      "$ts" "$alias_json" "$rc" "$dur" "$run_dir" "$PROVIDER" "$run_mode" "${MODEL:-}" "${AGENT:-}" > "$DELEGATE_META_FILE"
  fi

  cat "$out"
  echo "[delegate] rc=$rc duration=${dur}s provider=$PROVIDER mode=$run_mode model=${MODEL:-default} run=$ts logs=$run_dir" >&2
  exit "$rc"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode|--mode=*)
      echo "delegate: --mode was removed; delegated runs always use --smart-approve" >&2
      exit 2 ;;
    --provider) PROVIDER="$2"; shift 2 ;;
    --model) MODEL="$2"; shift 2 ;;
    --agent) AGENT="$2"; shift 2 ;;
    --resume) RESUME="$2"; shift 2 ;;
    --run-id) RUN_ID="$2"; shift 2 ;;
    --alias) ALIAS="$2"; shift 2 ;;
    --max-turns) MAX_TURNS="$2"; shift 2 ;;
    --max-price) MAX_PRICE="$2"; shift 2 ;;
    --max-tokens) MAX_TOKENS="$2"; shift 2 ;;
    --time-limit) TIME_LIMIT="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    --log-dir) LOG_DIR="$2"; shift 2 ;;
    --config) CONFIG_FILE="$2"; shift 2 ;;
    --task-file) TASK_FILE="$2"; shift 2 ;;
    --doctor) DOCTOR=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    *) break ;;
  esac
done
TASK="$*"

if [[ -z "$PROVIDER" ]]; then PROVIDER="${DELEGATE_PROVIDER:-$(cfg_get "$CONFIG_FILE" DELEGATE_PROVIDER || true)}"; fi
if [[ -z "$MODEL" ]]; then MODEL="${DELEGATE_MODEL:-$(cfg_get "$CONFIG_FILE" DELEGATE_MODEL || true)}"; fi
if [[ -z "$AGENT" ]]; then AGENT="${DELEGATE_AGENT:-$(cfg_get "$CONFIG_FILE" DELEGATE_AGENT || true)}"; fi
if [[ -z "$MAX_TURNS" ]]; then MAX_TURNS="${DELEGATE_MAX_TURNS:-$(cfg_get "$CONFIG_FILE" DELEGATE_MAX_TURNS || true)}"; fi
if [[ -z "$MAX_PRICE" ]]; then MAX_PRICE="${DELEGATE_MAX_PRICE:-$(cfg_get "$CONFIG_FILE" DELEGATE_MAX_PRICE || true)}"; fi
if [[ -z "$MAX_TOKENS" ]]; then MAX_TOKENS="${DELEGATE_MAX_TOKENS:-$(cfg_get "$CONFIG_FILE" DELEGATE_MAX_TOKENS || true)}"; fi
if [[ -z "$TIME_LIMIT" ]]; then TIME_LIMIT="${DELEGATE_TIME_LIMIT:-$(cfg_get "$CONFIG_FILE" DELEGATE_TIME_LIMIT || true)}"; fi
if [[ -z "$OUTPUT" ]]; then OUTPUT="${DELEGATE_OUTPUT:-$(cfg_get "$CONFIG_FILE" DELEGATE_OUTPUT || true)}"; fi
if [[ -z "$LOG_DIR" ]]; then LOG_DIR="${DELEGATE_LOG_DIR:-$(cfg_get "$CONFIG_FILE" DELEGATE_LOG_DIR || true)}"; fi
: "${PROVIDER:=vibe}"
case "$PROVIDER" in
  vibe|devin) ;;
  *) echo "delegate: unsupported --provider '$PROVIDER' (expected vibe or devin)" >&2; exit 2 ;;
esac

: "${OUTPUT:=text}"
: "${MAX_TURNS:=200}"
: "${MAX_PRICE:=10}"
: "${TIME_LIMIT:=3600}"
: "${LOG_DIR:=.delegate}"

case "$LOG_DIR" in
  /*) LOG_DIR_ABS="$LOG_DIR" ;;
  *)  LOG_DIR_ABS="$PROJECT_DIR/$LOG_DIR" ;;
esac

if [[ "$DOCTOR" -eq 1 ]]; then
  doctor
  exit $?
fi

if [[ -z "$TASK" && -z "$TASK_FILE" ]]; then
  usage >&2
  exit 2
fi

run_task
