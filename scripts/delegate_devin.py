#!/usr/bin/env python3
# Copyright (c) 2026 Jeongcheol Kim
# Licensed under the MIT License; see LICENSE at the repository root.
# SPDX-License-Identifier: MIT
"""Sandboxed Devin CLI execution backend for delegate.sh.

Runs one non-interactive `devin --print` session with OS-level sandboxing,
forwards interruption/time-limit signals to the CLI process, and normalizes the
CLI's ATIF conversation export into the export.json shape used by delegate.sh.
Stdlib only; authentication is the CLI's own `devin auth login` state.
"""

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

terminate_requested = False
STOP_GRACE_S = 5


def on_term(_signum, _frame):
    global terminate_requested
    terminate_requested = True


def read_json_file(path: Path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return {}


def write_export(output_dir: Path, raw: dict, outcome: str, exit_code: int,
                 stop_reason: str, error: str = "") -> None:
    final_metrics = raw.get("final_metrics") or {}
    agent = raw.get("agent") or {}
    export = {
        "provider": "devin",
        "schema_version": 1,
        "session_id": raw.get("session_id"),
        "usage": final_metrics,
        "outcome": outcome,
        "exit_code": exit_code,
        "stop_reason": stop_reason,
        "devin_version": agent.get("version"),
        "model": agent.get("model_name"),
        "permission_mode": "autonomous",
        "sandbox": True,
        "devin_export": "devin-export.json",
    }
    cost = final_metrics.get("total_cost_usd", final_metrics.get("cost_usd"))
    if isinstance(cost, (int, float)):
        export["cost_usd"] = cost
    if error:
        export["error"] = error
    output_dir.mkdir(parents=True, exist_ok=True)
    (output_dir / "export.json").write_text(json.dumps(export, indent=2) + "\n", encoding="utf-8")


def fail_before_start(output_dir: Path, message: str, rc: int = 2) -> int:
    print(message, file=sys.stderr)
    write_export(output_dir, {}, "failed", rc, "setup_error", message)
    return rc


def parse_args(argv):
    p = argparse.ArgumentParser(description="Run one delegated task in the sandboxed Devin CLI")
    p.add_argument("--task")
    p.add_argument("--prompt-file")
    p.add_argument("--output-dir", required=True)
    p.add_argument("--project-dir", required=True)
    p.add_argument("--session-id")
    p.add_argument("--model")
    p.add_argument("--time-limit")
    return p.parse_args(argv)


def write_cli_config(output_dir: Path, project_dir: Path) -> Path:
    project_glob = str(project_dir.resolve()).rstrip("/") + "/**"
    sensitive_globs = [
        "~/.ssh/**",
        "~/.aws/**",
        "~/.config/gcloud/**",
        "/**/.env*",
        "/**/*.pem",
        "/**/*.key",
    ]
    config = {
        "permissions": {
            "allow": [
                "Read(" + project_glob + ")",
                "Write(" + project_glob + ")",
            ],
            "deny": ["Read(" + pattern + ")" for pattern in sensitive_globs],
            "ask": [],
        },
        "sandbox": {
            "allowed_domains": [],
            "denied_domains": [],
            "network_mode": "full",
        },
    }
    path = output_dir / "devin-config.json"
    path.write_text(json.dumps(config, indent=2) + "\n", encoding="utf-8")
    return path


def process_group_exists(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def stop_process_group(proc: subprocess.Popen) -> None:
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError):
        return
    deadline = time.time() + STOP_GRACE_S
    while time.time() < deadline:
        if proc.poll() is not None and not process_group_exists(proc.pid):
            return
        time.sleep(0.05)
    if process_group_exists(proc.pid):
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
    proc.wait()
    deadline = time.time() + 2
    while process_group_exists(proc.pid) and time.time() < deadline:
        time.sleep(0.05)


def main(argv=None) -> int:
    args = parse_args(argv or sys.argv[1:])
    signal.signal(signal.SIGTERM, on_term)
    output_dir = Path(args.output_dir)
    output_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(output_dir, 0o700)

    task = args.task or ""
    if args.prompt_file:
        task = Path(args.prompt_file).read_text(encoding="utf-8")
    if not task.strip():
        return fail_before_start(output_dir, "delegate-devin: empty task")

    raw_export = output_dir / "devin-export.json"
    try:
        raw_export.unlink()
    except FileNotFoundError:
        pass

    devin_cli = os.environ.get("DELEGATE_DEVIN_CLI") or "devin"
    if os.path.sep not in devin_cli and not shutil.which(devin_cli):
        return fail_before_start(
            output_dir,
            "delegate-devin: devin CLI not found on PATH (install: https://docs.devin.ai/cli)",
        )
    if os.path.sep in devin_cli:
        devin_path = Path(devin_cli).expanduser()
        if not devin_path.is_absolute():
            devin_path = (Path.cwd() / devin_path).resolve()
        if not devin_path.is_file():
            return fail_before_start(output_dir, "delegate-devin: devin CLI not found: " + devin_cli)
        devin_cli = str(devin_path)

    config_path = write_cli_config(output_dir, Path(args.project_dir))
    cmd = [
        devin_cli,
        "--config", str(config_path),
        "--process-model", "in-process",
        "--sandbox",
        "--permission-mode", "autonomous",
        "--respect-workspace-trust", "false",
        "--export", str(raw_export),
    ]
    if args.model:
        cmd += ["--model", args.model]
    if args.session_id:
        cmd += ["--resume", args.session_id]
    cmd += ["--print"]

    prompt_path = output_dir / "prompt.txt"
    fd = os.open(prompt_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(task)

    started = time.time()
    try:
        time_limit = float(args.time_limit or 3600)
    except (TypeError, ValueError):
        time_limit = 3600.0
    if time_limit <= 0:
        time_limit = 3600.0
    prompt_stdin = prompt_path.open("rb")
    try:
        proc = subprocess.Popen(cmd, cwd=args.project_dir, stdin=prompt_stdin, start_new_session=True)
    except OSError as e:
        prompt_stdin.close()
        return fail_before_start(output_dir, "delegate-devin: failed to start devin CLI: " + str(e), 1)
    prompt_stdin.close()

    outcome = "success"
    stop_reason = "finished"
    interrupted = False
    while True:
        if terminate_requested or time.time() - started >= time_limit:
            interrupted = True
            stop_reason = "interrupted" if terminate_requested else "time_limit_exceeded"
            stop_process_group(proc)
            rc = proc.returncode if proc.returncode is not None else -signal.SIGTERM
            break
        rc = proc.poll()
        if rc is not None:
            break
        time.sleep(0.1)

    if interrupted:
        outcome = "interrupted"
        exit_code = 3
    elif rc == 0:
        exit_code = 0
    else:
        outcome = "failed"
        stop_reason = "error"
        exit_code = rc if rc and rc > 0 else 1

    raw = read_json_file(raw_export)
    write_export(output_dir, raw, outcome, exit_code, stop_reason)
    return exit_code


if __name__ == "__main__":
    sys.exit(main())
