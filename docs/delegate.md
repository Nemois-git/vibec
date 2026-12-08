# delegate — detailed reference

Project-local MCP delegation for Claude Code. The `delegate` MCP server exposes deterministic tools backed by either the local Mistral Vibe CLI or the local Devin CLI running with `--sandbox`.

## Why MCP and not a subagent

A Claude Code subagent inherits the current session model and conversational context. An MCP tool is deterministic and model-agnostic: Claude supplies one self-contained task string; the selected CLI performs the work. Claude remains responsible for decomposition, integration, verification, and final reporting.

## Components

| File | Role |
|---|---|
| `.mcp.json` | Registers the `delegate` MCP server: `python3 scripts/delegate_mcp.py`. |
| `scripts/delegate_mcp.py` | MCP stdio server (newline-delimited JSON-RPC 2.0) plus standalone CLI. Owns MCP argument validation, background process dispatch, aliases, wait/status/interrupt tools, and structured results. |
| `scripts/delegate.sh` | Shared wrapper. Resolves config precedence, selects the provider, captures stdout/stderr, writes run metadata, implements `--doctor`, and forwards interruption to the backend child. |
| `scripts/delegate_devin.py` | Devin CLI backend. Starts one non-interactive `devin --print` process with `--sandbox`, supervises interruption/time limits, and normalizes the CLI's ATIF export into `export.json`. |
| `.claude/commands/delegate.md` | `/delegate` slash command prompt. |
| `.claude/settings.json` | Auto-enables project MCP servers and pre-approves `mcp__delegate__*` tools. |
| `.claude/delegate.env` | Shared team defaults. It is parsed, never executed. |
| `install.sh` | Optional user-level install into `~/.claude`. |

## Provider semantics

### `provider=vibe`

Runs `vibe -p` in the project directory with `--workdir`, per-invocation `--trust`, `--output-dir`, and `--smart-approve`. Vibe edits the exact local checkout, including uncommitted files. `--max-turns`, `--max-price`, `--max-tokens`, `--time-limit`, `--output`, and `--agent` are Vibe-specific controls.

The export is Vibe's own normalized export; `cost_usd`, token usage, model, session ID, stop reason, and warnings are available when Vibe reports them.

### `provider=devin`

Runs `scripts/delegate_devin.py`, which in turn starts one local non-interactive CLI process equivalent to:

```bash
devin \
  --config <run-dir>/devin-config.json \
  --process-model in-process \
  --sandbox \
  --permission-mode autonomous \
  --respect-workspace-trust false \
  --export <run-dir>/devin-export.json \
  [--model MODEL] [--resume SESSION_ID] \
  --print < <run-dir>/prompt.txt
```

Authentication is the CLI's normal user state from `devin auth login`. This repo does not read or store Devin API keys.

`--print` writes the assistant's final prose to stdout; there is no machine-readable JSON stdout mode. `--export` writes an ATIF conversation export (`devin-export.json`) containing the session ID, agent/model metadata, steps, and `final_metrics`. The backend copies `final_metrics` into normalized `export.json` as `usage`. When the CLI reports `total_cost_usd` there, the backend also mirrors it to top-level `cost_usd`; availability can depend on the CLI version/model. This is reporting only, not a live budget control.

The generated config is deterministic and least-privilege:

- pregrants `Read(<project>/**)` and `Write(<project>/**)`;
- denies reads for common credential material such as `~/.ssh/**`, cloud credential directories, `.env*`, `*.pem`, and `*.key`;
- leaves sandbox network filtering unrestricted (`network_mode: "full"`, no domain allowlist) so package installation and repository access behave like normal CLI use.

`--sandbox` places shell commands in the CLI's OS-level sandbox. Writes are constrained to the workspace plus granted write scopes. Direct edit/write tool calls still follow permission scopes, so the generated project write grant is required for unattended autonomous operation. Sensitive reads can additionally be blocked by deny rules. Devin can see uncommitted local files because it works in the same checkout.

Supported Devin controls are `--model`, `--resume`, and wrapper-enforced `--time-limit`. The Devin CLI currently has no equivalent hard `--max-turns`, `--max-tokens`, or `--max-price` flags; those settings remain Vibe-only.

## MCP server internals (`scripts/delegate_mcp.py`)

- **Transport**: newline-delimited JSON-RPC 2.0 over stdio (MCP stdio transport).
- **Protocol version**: `2025-06-18`; responses include `structuredContent` where applicable.
- **Path resolution**: `PROJECT_DIR` = `$CLAUDE_PROJECT_DIR` (set by Claude Code); otherwise the current directory if it contains `scripts/delegate.sh`; otherwise the parent of the server's directory; otherwise the server's directory. The wrapper is resolved from `$DELEGATE_WRAPPER`, else `<project>/scripts/delegate.sh`, else next to the server script (user-level install layout).
- **Config precedence**: tool arguments > environment variables > `.claude/delegate.env` > built-in defaults.
- **Process isolation**: delegated children use `start_new_session=True`, `stdin=DEVNULL`, and never share the MCP protocol pipe.
- **Interruption**: `delegate_interrupt` resolves wrapper/backend PIDs and signals those PIDs directly, never the MCP server's own process group.

### Tool schemas

`delegate_run`:

- required: `task`
- optional shared: `provider` (`vibe`/`devin`), `background`, `alias`, `session_id`, `model`, `time_limit`
- Vibe-only in practice: `agent`, `max_turns`, `max_price`, `max_tokens`, `output`

`delegate_wait` (optional `timeout_s`, default 600) blocks until a run finishes, times out, or has no live processes. It returns the same structured result shape as a synchronous `delegate_run` when finished.

`delegate_status` (optional `count`, default 10) reports currently running runs, recent finished runs, the newest normalized export summary with a resume hint, and the alias registry.

`delegate_interrupt` (optional `wait_s`, default 30) sends SIGTERM and waits for the process set to exit. Both backends write a normalized export when possible. Interrupted runs use outcome `interrupted` and exit code 3.

`delegate_doctor` invokes `delegate.sh --doctor` and returns its tabular checks.

### Background execution

With `background=true`, the MCP server:

1. chooses a timestamp run ID;
2. creates `.delegate/runs/<run>/` before dispatch;
3. starts the wrapper detached with a fixed `--run-id`;
4. records the dispatch PID in `dispatch.pid`;
5. registers `alias` in `.delegate/aliases.json` when supplied;
6. returns immediately.

This makes the run addressable before the wrapper has written `started.json`.

### Direct CLI (no MCP)

The server file doubles as a CLI and prints the same result JSON on stdout:

```bash
# user-level install (install.sh):
PY="$HOME/.claude/mcp/delegate_mcp.py"
# project scope, from the repo root:
# PY="$PWD/scripts/delegate_mcp.py"

python3 "$PY" delegate "Summarize README.md"
python3 "$PY" delegate "Fix the flaky parser test" --provider devin --time-limit 1200
python3 "$PY" delegate "Long refactor" --background --alias refactor
python3 "$PY" wait refactor --timeout 600
python3 "$PY" status
python3 "$PY" interrupt refactor
python3 "$PY" doctor
```

Run with the target project as cwd or `CLAUDE_PROJECT_DIR` set. The MCP `initialize` result also carries usage instructions in its `instructions` field.

## Wrapper internals (`scripts/delegate.sh`)

Important flags:

| Flag | Meaning |
|---|---|
| `--provider vibe\|devin` | Select local Vibe or sandboxed local Devin CLI. Default `vibe`. |
| `--model NAME` | Backend model name/alias. Passed to both providers. |
| `--agent NAME` | Vibe agent profile. Ignored for Devin. |
| `--resume ID` | Resume an existing provider session ID. |
| `--run-id TS` | Fix the run directory name; used internally for background dispatch. |
| `--alias NAME` | Human-friendly name recorded in metadata and the alias registry. |
| `--max-turns N` | Vibe-only turn cap. |
| `--max-price D` | Vibe-only cost cap. |
| `--max-tokens N` | Vibe-only token cap. |
| `--time-limit S` | Wall-clock limit. Enforced for both providers. |
| `--output FMT` | Vibe-only `text`/`json`/`streaming` stdout mode. |
| `--log-dir DIR` | Run log directory. |
| `--config FILE` | Alternate `KEY=VALUE` config file. |
| `--doctor` | Health check. |

For Vibe, the wrapper always adds `-p` (or `--prompt-file`), `--workdir "$PROJECT_DIR"`, `--trust`, `--output`, `--output-dir`, and `--smart-approve`.

For Devin, the wrapper invokes `python3 scripts/delegate_devin.py` with the task or prompt file, output directory, project directory, optional model/session ID, and wall-clock limit. The helper writes the exact prompt to `prompt.txt` and pipes it to `--print`, avoiding argv length limits and ambiguity between `--print` and `--prompt-file`.

### Configuration resolution

The config file is parsed as plain `KEY=VALUE` lines (`#` comments, CRLF tolerated); it is never sourced or evaluated. Recognized keys:

- `DELEGATE_PROVIDER`
- `DELEGATE_MODEL`
- `DELEGATE_AGENT`
- `DELEGATE_MAX_TURNS`
- `DELEGATE_MAX_PRICE`
- `DELEGATE_MAX_TOKENS`
- `DELEGATE_TIME_LIMIT`
- `DELEGATE_OUTPUT`
- `DELEGATE_LOG_DIR`

Each has the same-named environment variable as its override. CLI flags win over both.

Examples:

```bash
DELEGATE_MODEL=my-fast-model DELEGATE_MAX_PRICE=2 bash scripts/delegate.sh -- "..."
DELEGATE_PROVIDER=devin bash scripts/delegate.sh --time-limit 1200 -- "..."
```

## Run logs and monitoring schema

Every run appends one TSV row to `.delegate/runs.log`:

```
run  exit_code  duration_s  mode  model  agent  max_turns  max_price  task_preview
```

Each `.delegate/runs/<timestamp>/` contains some or all of:

| File | Meaning |
|---|---|
| `started.json` | Present while/after the run starts; includes command metadata, mode, model, task preview, and wrapper PID. |
| `meta.json` | Final lifecycle metadata used by `delegate_wait`: run ID, exit code, duration, mode, model, run directory. |
| `stdout.txt` | Backend stdout. For both providers this is intended to be the final answer text. |
| `stderr.txt` | Backend stderr. Devin CLI subprocess output can be verbose because `--print` does not suppress it. |
| `export.json` | Normalized cross-provider result. |
| `prompt.txt` | Exact prompt streamed to `devin --print` on stdin. |
| `devin-config.json` | Generated least-privilege Devin CLI config. |
| `devin-export.json` | Raw ATIF export produced by the Devin CLI. |
| `session/` | Copied Vibe session journal when available. |

Normalized Devin `export.json` includes:

```json
{
  "provider": "devin",
  "schema_version": 1,
  "session_id": "...",
  "usage": {"total_prompt_tokens": 0},
  "outcome": "success|failed|interrupted|partial",
  "exit_code": 0,
  "stop_reason": "finished|error|interrupted|time_limit_exceeded|missing_export",
  "devin_version": "...",
  "model": "...",
  "permission_mode": "autonomous",
  "sandbox": true,
  "devin_export": "devin-export.json"
}
```

`usage` is copied from ATIF `final_metrics`; exact keys depend on the CLI version. Cost is omitted unless the CLI itself starts reporting it.

## Devin doctor checks

`bash scripts/delegate.sh --provider devin --doctor` checks:

1. `python3` is available;
2. the `devin` binary is executable (`DELEGATE_DEVIN_CLI` can point at a non-PATH binary);
3. `devin auth status` does not report `Not logged in` (the CLI exits 0 even when logged out, so output must be parsed);
4. platform sandbox prerequisites exist (Seatbelt on macOS; `bwrap` and `socat` on Linux);
5. MCP/project files and the log directory are usable.

## Extension points

- **Different Devin binary**: set `DELEGATE_DEVIN_CLI` when the binary is not on PATH.
- **Additional backends**: add a provider branch in `delegate.sh`; keep the wrapper/MCP interface unchanged.
- **User-level MCP install**: `install.sh` copies `delegate_mcp.py`, `delegate.sh`, and `delegate_devin.py` to `~/.claude/mcp/`; register with `claude mcp add delegate --scope user -- python3 "$HOME/.claude/mcp/delegate_mcp.py"`.
- **Custom Devin permission policy**: today the helper intentionally generates a deterministic config. Extending it should preserve least-privilege project write scopes and credential deny rules.

## Examples

```bash
# MCP handshake smoke test (no backend call)
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"0"}}}' \
  | python3 scripts/delegate_mcp.py

# 1. Smoke test through the Vibe wrapper (no tool calls, price cap)
bash scripts/delegate.sh --max-turns 2 --max-price 0.10 -- \
  "Reply with exactly: DELEGATE_OK. Do not use tools."

# 2. Delegate a local refactor through Vibe
bash scripts/delegate.sh -- \
  "In scripts/delegate.sh, extract repeated log-dir resolution into a shell function. Acceptance: bash -n passes."

# 3. Delegate through the sandboxed Devin CLI
bash scripts/delegate.sh --provider devin --time-limit 1200 -- \
  "Fix the flaky parser test. Acceptance: focused tests pass."

# 4. Long task from a file
bash scripts/delegate.sh --provider devin --task-file /tmp/delegate-task.md

# 5. Inspect runs
ls -lt .delegate/runs | head
cat .delegate/runs/<ts>/export.json
cat .delegate/runs/<ts>/devin-export.json   # Devin runs
```

## FAQ

**Q: Can Claude continue while a delegated task runs?**

A: Yes — start it with `background=true`, continue orchestration, then collect with `delegate_wait`. `delegate_status` is non-blocking.

**Q: What happens on interrupt?**

A: The wrapper forwards SIGTERM. Vibe writes its export and exits. The Devin backend terminates the CLI process group, normalizes any available ATIF export, records outcome `interrupted`, and uses exit code 3. Resume only for small follow-ups with `session_id`; unrelated tasks need a new session.

**Q: Can Devin see uncommitted local files?**

A: Yes. It runs locally in the same checkout. Sandbox filesystem restrictions apply, but they do not hide uncommitted project files.

**Q: Why can a Devin run not write outside the project?**

A: That is deliberate. `--sandbox` plus the generated `Write(<project>/**)` scope is the security boundary. Do not bypass it with dangerous permission modes.

**Q: Why no Devin cost budget?**

A: The Devin CLI exposes no hard cost/turn/token budget flags for non-interactive use. The integration enforces `--time-limit` and reports final token/cost metrics when the CLI exports them, but does not pretend that a spend cap exists.
