#!/usr/bin/env bash
# Copyright (c) 2026 Jeongcheol Kim
# Licensed under the MIT License; see LICENSE at the repository root.
# SPDX-License-Identifier: MIT
# Fake devin CLI for coverage driving: honours --print/--export/--resume/--model;
# SLEEP tasks block until SIGTERM. Records argv beside the requested export.
orig_args=("$@")

if [[ "${1:-}" == "auth" && "${2:-}" == "status" ]]; then
  echo "Logged in as fake-devin"
  exit 0
fi
if [[ "${1:-}" == "sandbox" && "${2:-}" == "setup" ]]; then
  echo "No sandbox setup is required"
  exit 0
fi

prompt="" resume="" export_path="" model=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) echo "devin 3000.0.0-fake"; exit 0 ;;
    --export) export_path="$2"; shift 2 ;;
    --resume) resume="$2"; shift 2 ;;
    --model) model="$2"; shift 2 ;;
    --prompt-file) prompt="$(cat "$2")"; shift 2 ;;
    -p|--print)
      if [[ $# -gt 1 && "$2" != -* ]]; then prompt="$2"; shift 2; else prompt="$(cat)"; shift; fi ;;
    --) shift; prompt="$*"; break ;;
    *) shift ;;
  esac
done

run_dir="$(dirname "$export_path")"
[[ -n "$export_path" ]] && printf '%s\n' "${orig_args[@]}" > "$run_dir/argv.txt"
sid="${resume:-fake-devin-session-1}"
model="${model:-fake-devin-model}"
export_run() {
  printf '{"schema_version":"ATIF-v1.7","session_id":"%s","agent":{"name":"devin","version":"3000.0.0-fake","model_name":"%s"},"steps":[],"final_metrics":{"total_prompt_tokens":10,"total_completion_tokens":2,"total_cached_tokens":3,"total_cost_usd":0.01,"total_steps":1}}\n' \
    "$sid" "$model" > "$export_path"
}
on_term() { kill "$child" 2>/dev/null; export_run; exit 3; }
trap on_term TERM
if [[ "$prompt" == *SLEEP* ]]; then
  sleep 60 &
  child=$!
  wait "$child"
fi
echo "DEVIN_ANSWER: $prompt"
export_run
