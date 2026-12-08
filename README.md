# vibec

Delegate implementation and review work from **Claude Code** to either **Mistral Vibe** (`vibe` CLI) or the sandboxed **Devin CLI** over **MCP**.

Claude Code stays the orchestrator for long-horizon work. Self-contained subtasks — implementation, review passes, and test/fix loops — are delegated through the `delegate` MCP server. Every run is logged locally, so status, output, and usage metadata are auditable afterwards.

| Provider | Where the work runs | Best for | Result |
|---|---|---|---|
| `vibe` (default) | A local `vibe -p` subprocess in the current checkout | Tasks that should edit or inspect the exact local working tree | Files changed locally |
| `devin` | A local non-interactive `devin --print` process using `--sandbox` | Tasks that should use Devin locally with OS-level shell isolation | Files changed locally |

This repo is MCP-based on purpose: a Claude Code *subagent* always inherits the session's model, while an MCP *tool* is deterministic. Claude only calls `mcp__delegate__delegate_run`; the selected backend does the work.

## How it works

```
Claude Code (main agent -- orchestration stays here)
  |  MCP tool call: mcp__delegate__delegate_run(task, provider?, budgets?)
  v
scripts/delegate_mcp.py  (MCP stdio server, registered via .mcp.json)
  |  executes
  v
scripts/delegate.sh  (single source of config/args/logging)
  |-- provider=vibe  -> vibe -p in the local checkout
  |-- provider=devin -> scripts/delegate_devin.py -> devin --print --sandbox
  v
.delegate/runs.log + .delegate/runs/<ts>/
(stdout.txt, stderr.txt, export.json, session metadata)
  |
  +-- structured result back to Claude Code:
      answer, exit_code, run, run_dir, provider, session_id,
      usage fields where available, outcome, and provider metadata
```

## Requirements

Common:

- Claude Code (CLI, Desktop, or VS Code extension — all load project `.mcp.json`).
- `python3` (stdlib only; the MCP server and Devin backend have no pip dependencies).
- `jq` (optional) — for ad-hoc pretty-printing of `export.json`.

For `provider=vibe` (default):

- Mistral Vibe CLI (`vibe`, developed against 3.1.2): `uv tool install mistral-vibe`
- A Mistral API key in `~/.vibe/.env` (`MISTRAL_API_KEY=...`), or run `vibe --setup` once.

For `provider=devin`:

- Devin CLI (`devin`). Install it from [the Devin CLI documentation](https://docs.devin.ai/cli).
- Authenticate once with `devin auth login`.
- macOS needs no extra sandbox setup; Linux requires bubblewrap and socat.

The integration uses the CLI's own login state. No Devin API key is read or stored by this repo.

Note for **Claude Code Desktop on macOS**: it is a GUI app with a minimal PATH, so `~/.local/bin` may not be visible. If `vibe` or `devin` is not found there, symlink it into a GUI-visible directory such as `/opt/homebrew/bin`.

## Install

**Project level (default): nothing to do.** Clone the repo and open it in Claude Code. `.mcp.json` registers the `delegate` MCP server, `.claude/settings.json` auto-enables project MCP servers (`enableAllProjectMcpServers`) and pre-approves the `mcp__delegate__*` tools, and `.claude/commands/delegate.md` adds the `/delegate` slash command.

**User level (optional, every project):**

```bash
./install.sh            # installs /delegate and the MCP server into ~/.claude and registers "delegate" (user scope)
./install.sh --dry-run  # prints what would change; touches nothing
```

Re-running `install.sh` updates the installed copy. It also migrates an earlier install under the name `vibe`: the old command and server files move to `~/.claude/migrated/vibe-<timestamp>/`, the user-scope `vibe` server is removed, and `delegate` is registered in its place. `--skip-existing` keeps files that already exist.

**Verify the setup**:

```text
mcp__delegate__delegate_doctor
# or
bash scripts/delegate.sh --doctor
bash scripts/delegate.sh --provider devin --doctor   # check the Devin backend prerequisites
```

`--doctor` checks the active provider's requirements, Claude/MCP files, config parsing, log-dir writability, and `jq`. One `PASS`/`WARN`/`FAIL` line per check; exit code is non-zero on any `FAIL`.

## Quick start

Local Vibe delegation:

```text
/delegate "Add input validation to every CLI flag in scripts/ and make bash -n pass"
```

Sandboxed Devin CLI delegation:

```text
/delegate --provider devin \
  "Fix the flaky parser test. Acceptance: focused tests pass."
```

Or call the tool directly:

```text
mcp__delegate__delegate_run(
  task="Fix the flaky parser test. Acceptance: focused tests pass.",
  provider="devin",
  model="opus",
  time_limit=1200
)
```

Useful follow-ups:

```text
mcp__delegate__delegate_status            # recent runs + newest export.json
mcp__delegate__delegate_doctor            # health check
```

Suggested line for an org-level system prompt:

> If the delegate MCP server is connected, call mcp__delegate__delegate_run for simple file edits, implementation, and review work. Use provider="vibe" for Mistral Vibe or provider="devin" for a sandboxed Devin CLI worker; both operate on the local checkout. Orchestration, planning, and final integration decisions stay with you — never delegate those.

## Background runs

Every MCP tool call blocks until it returns, so long delegations should be started detached to keep the orchestrator free:

```text
mcp__delegate__delegate_run(task="...", provider="devin", background=true, alias="auth-refactor")
# returns immediately: alias, run (timestamp), run_dir, pid
mcp__delegate__delegate_status                         # running + finished runs + aliases
mcp__delegate__delegate_wait(alias="auth-refactor")    # block until done
mcp__delegate__delegate_interrupt(alias="auth-refactor")  # graceful stop
mcp__delegate__delegate_run(task="follow-up...", provider="devin", session_id="<id>")
```

Runs are addressable by timestamp or caller-chosen `alias` (stored in `.delegate/aliases.json`). `delegate_interrupt` and `delegate_wait` find a run's processes through the alias registry, the run's `dispatch.pid`, or `pgrep -f` on its command line.

For Devin runs, interrupting sends SIGTERM to the local `devin` CLI process group. The backend still writes the normalized export, and `session_id` can resume the CLI conversation. For Vibe runs, interrupting sends SIGTERM to `vibe`, which writes its export before exiting.

## Direct CLI

The installed server file is also a standalone CLI: `python3 <delegate_mcp.py> <command>` prints the same JSON result object the corresponding MCP tool returns. Use it for shell scripts, CI, and external monitors because MCP calls block and are not suitable for watch loops:

```bash
# user-level install (install.sh):
PY="$HOME/.claude/mcp/delegate_mcp.py"
# project scope, from the repo root:
# PY="$PWD/scripts/delegate_mcp.py"

python3 "$PY" delegate "Summarize README.md" --max-price 2
python3 "$PY" delegate "Fix the flaky parser test" \
  --provider devin --model opus --time-limit 1200
python3 "$PY" delegate "Refactor the arg parsing..." --background --alias auth-refactor
python3 "$PY" status
python3 "$PY" wait auth-refactor --timeout 600
python3 "$PY" interrupt auth-refactor
python3 "$PY" doctor
```

Run it with the target project as the working directory (or `CLAUDE_PROJECT_DIR` set). Run log paths: `.delegate/runs/<run>/{started.json,meta.json,export.json,stdout.txt,stderr.txt}`, `.delegate/runs.log`, `.delegate/aliases.json`.

## Tools

| Tool | Purpose | Key arguments |
|---|---|---|
| `mcp__delegate__delegate_run` | Delegate one self-contained task; blocks until done, or returns immediately with `background=true` | `task` (required), `provider`, `background`, `alias`, `session_id`, `model`, `agent`, `max_turns`, `max_price`, `max_tokens`, `time_limit`, `output` |
| `mcp__delegate__delegate_wait` | Block until a background run finishes, then return the full result | `run` or `alias`, `timeout_s` (default 600) |
| `mcp__delegate__delegate_status` | Running + recent finished runs, newest `export.json`, and the alias registry | `count` (default 10) |
| `mcp__delegate__delegate_interrupt` | Gracefully stop a running delegation; resume afterwards via `session_id` (small follow-up only) | `run` or `alias`, `wait_s` (default 30) |
| `mcp__delegate__delegate_doctor` | Integration health check | — |

`session_id` is for resuming a run or making a small follow-up on it, not for handing new tasks to the same agent. Each new task starts a new delegation without `session_id`.

`delegate_run` returns `structuredContent` with: `answer`, `exit_code`, `duration_s`, `run`, `run_dir`, `provider`, `mode`, `model`, `session_id`, `cost_usd`, `usage`, `outcome`, `stop_reason`, `stderr_tail`, plus provider-specific fields such as `vibe_version` or `devin_version`/`devin_export`/`sandbox`.

## Configuration

All defaults live in `.claude/delegate.env` (shared by the team). Precedence:

```
tool arguments / CLI flags  >  environment variables  >  .claude/delegate.env  >  built-in defaults
```

| Key | Default | Meaning |
|---|---|---|
| `DELEGATE_PROVIDER` | `vibe` | Delegation backend: `vibe` or `devin`. |
| `DELEGATE_MODEL` | (empty) | Backend model name/alias. For Vibe define aliases in `~/.vibe/config.toml` (`[[models]]`); for Devin use a Devin CLI model UID or family. Empty = backend default. |
| `DELEGATE_AGENT` | (empty) | Optional Vibe agent profile (`--agent`). Only for `vibe`. |
| `DELEGATE_MAX_TURNS` | `200` | Max assistant turns of a Vibe run. Only for `vibe`. |
| `DELEGATE_MAX_PRICE` | `10` | Max cumulative cost. Only for `vibe`; the Devin CLI has no equivalent hard budget flag. |
| `DELEGATE_MAX_TOKENS` | (empty) | Max cumulative prompt+completion tokens. Only for `vibe`. |
| `DELEGATE_TIME_LIMIT` | `3600` | Wall-clock interrupt after this many seconds. |
| `DELEGATE_OUTPUT` | `text` | `vibe -p` output. Only for `vibe`. |
| `DELEGATE_LOG_DIR` | `.delegate` | Run log dir, relative to the project root unless absolute. |

The config file is parsed line-by-line (`KEY=VALUE`, `#` comments); it is never sourced or evaluated.

## Approval and safety semantics

For `provider=vibe`, headless mode (`vibe -p`) never prompts, and every run passes `--smart-approve`: a classifier auto-runs the tool calls it judges safe and denies the risky ones. Denied calls are printed in the run's `stderr.txt` and recorded in `export.json`. There is no blanket-approve mode, so a delegated run cannot widen its own permissions.

When a legitimate Vibe call is denied, narrow the task or grant exactly that capability with a bounded agent profile (`agent` / `DELEGATE_AGENT`, `[tools.bash] allowlist = [...]`); `--smart-approve` enforces allowlists instead of bypassing them.

For `provider=devin`, execution happens locally through `devin --print --sandbox --permission-mode autonomous`. The generated per-run config pregrants read/write access inside the project and denies common credential paths (`~/.ssh`, cloud credentials, `.env`, private keys). Shell commands run in the CLI's OS-level sandbox; file edits are bounded by the granted write scopes. Devin can see uncommitted local files. Because the CLI currently offers no hard token/cost budget flag, only `--time-limit` bounds Devin runs.

## Monitoring and status

Every run appends one TSV line to `.delegate/runs.log` and writes `.delegate/runs/<timestamp>/` containing:

- `stdout.txt` — the worker's final answer
- `stderr.txt` — warnings, CLI/setup errors, and denied tool calls where applicable
- `export.json` — normalized metadata: provider, session ID, usage fields, stop reason, outcome, exit code, and provider-specific fields
- `started.json` / `meta.json` — local lifecycle metadata used for status and wait
- `devin-export.json` — Devin CLI ATIF export for Devin runs
- `session/` — a copy of the Vibe session journal for Vibe runs, when produced

```text
mcp__delegate__delegate_status [count]   # table of recent runs + newest export summary
vibe -c                                  # resume the latest local Vibe session
vibe --resume <id>                       # <id> = session_id from a Vibe export.json
```

For Devin runs, inspect `devin-export.json` in the run directory. Resume through `delegate_run(provider="devin", session_id=..., task=<small follow-up>)`.

Logs stay on the machine (`.delegate/` is gitignored) and never enter version control.

## Security notes

- The repo's `.mcp.json` / `.claude/` files are trusted code once you open the repo in Claude Code — review them like any other repo config. `enableAllProjectMcpServers` auto-enables project MCP servers; drop it if you prefer approving each server manually.
- The delegate config is parsed, never executed; the wrapper runs Vibe with `--workdir` pinned to the repo and `--trust` scoped to that single invocation.
- Budget guards (`--max-turns`/`--max-price`/`--max-tokens`) bound Vibe runs. `--time-limit` bounds both providers; the Devin CLI exposes no equivalent token/cost budget flags.
- Devin CLI authentication is user-managed (`devin auth login`). Do not copy CLI credential files into the repo or CI.
- A Devin delegation inherits the CLI account's model access, but its local shell writes are sandboxed to the project/granted scopes.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `vibe` tool not found / `vibe: command not found` | `uv tool install mistral-vibe`; on Desktop (macOS) also symlink into `/opt/homebrew/bin`; then `mcp__delegate__delegate_doctor` |
| `devin not on PATH` | Install the Devin CLI; then `mcp__delegate__delegate_doctor` |
| `not logged in` / `Login canceled` | Run `devin auth login` |
| `sandbox prerequisites missing` | On Linux install bubblewrap and socat, or run `devin sandbox setup` |
| Devin cannot write outside the project | Expected: this is the `--sandbox` filesystem boundary. Narrow the task or use a provider without OS sandboxing if truly needed |
| `delegate` MCP server not listed | Open the repo root; check `.mcp.json`; remove `enableAllProjectMcpServers` if you want a manual approval prompt instead |
| Tool call needs approval every time | Keep `.claude/settings.json` permissions for `mcp__delegate__*` |
| Auth errors from vibe | Put `MISTRAL_API_KEY` in `~/.vibe/.env` or run `vibe --setup` |
| `Tool call denied: ...` in a Vibe run's `stderr.txt` | The smart classifier judged the call risky. Narrow the task, or grant that capability with a bounded agent profile (`DELEGATE_AGENT`), not a blanket approval |
| Empty answer | Read `stderr.txt`, `export.json`, and (for Devin) `devin-export.json` in the run dir |
| Cost/turn overruns | Lower `DELEGATE_MAX_PRICE` / `DELEGATE_MAX_TURNS` in `.claude/delegate.env` |

## File map

```
.mcp.json                     # registers the "delegate" MCP server (python3 scripts/delegate_mcp.py)
.claude/
+-- commands/delegate.md      # /delegate <task> -- delegates via mcp__delegate__delegate_run
+-- delegate.env              # shared defaults (provider, models, budgets, log dir)
+-- settings.json             # enableAllProjectMcpServers + pre-approved mcp__delegate__* tools
scripts/
+-- delegate_mcp.py           # MCP stdio server + standalone CLI
+-- delegate.sh               # wrapper: config resolution, provider dispatch, logging, --doctor
+-- delegate_devin.py         # Devin CLI backend: sandboxed --print lifecycle + ATIF export normalization
install.sh                    # optional user-level install into ~/.claude
docs/delegate.md              # detailed reference (MCP protocol notes, schemas, extension points)
```

See [docs/delegate.md](docs/delegate.md) for the full reference.

## License

MIT. See [LICENSE](LICENSE). Each source file carries the same copyright and SPDX header.

## Trademarks and affiliation

This project is independent. It is not affiliated with, endorsed by, or sponsored by Anthropic, Cognition AI, or Mistral AI.
"Claude", "Claude Code" and "Anthropic" belong to Anthropic, PBC. "Devin" and "Cognition" belong to Cognition AI. "Mistral", "Mistral AI" and "Mistral Vibe" belong to Mistral AI.
They appear here only to describe what this project works with. Claude Code, Devin, and Mistral Vibe are not included in this repository;
install or access them separately and follow their own terms.
