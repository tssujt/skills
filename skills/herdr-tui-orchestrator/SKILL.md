---
name: herdr-tui-orchestrator
description: >-
  Coordinate coding agents inside the Herdr TUI multiplexer (`herdr` CLI:
  `herdr workspace`, `herdr tab`, `herdr pane`, `herdr agent`). Use only when
  the user explicitly requests `herdr-tui-orchestrator` or asks to orchestrate
  workers inside a Herdr TUI (`HERDR_PANE_ID`) session; never activate merely
  because parallel work is useful.
---

# Herdr TUI Orchestrator (`herdr` CLI)

Opt-in per request for the **Herdr TUI** (`herdr` multiplexer CLI — for `herdr-core` `hc` + `herdr-app`, use `herdr-orchestrator` instead).

Before acting, resolve your pane and workspace with the read-only [herdr-tui-context.sh](./scripts/herdr-tui-context.sh) helper. It uses an exact Codex thread match from Herdr's agent registry when available and otherwise validates the inherited `HERDR_PANE_ID`. If both are missing, the helper looks up the current thread title in the local Codex session index and requires one unregistered Codex pane with that title and foreground directory. Confirm a title-based match against recent conversation text with `herdr pane read <pane_id> --lines 40` before dispatch.

```bash
context=$("<skills-dir>/herdr-tui-orchestrator/scripts/herdr-tui-context.sh") || exit 1
ORCHESTRATOR_PANE=$(jq -er .pane_id <<< "$context")
ORCHESTRATOR_WORKSPACE=$(jq -er .workspace_id <<< "$context")
```

Codex command tools can lose Herdr's environment when the app-server daemon is shared. Launch Codex from its Herdr pane with `codex --no-daemon`, keeping any model and effort flags. If the resolver still can't identify the pane or the inherited value looks stale, have the user run `herdr pane current` from the shell in the intended pane and pass the confirmed `pane_id` as the helper's first argument. A command tool without a pane ID may see whichever pane is focused, even when it belongs to another session. If the identity or server remains unresolved, stop. Never open, attach to, or stop user sessions unprompted. For a named Herdr session, preserve its `HERDR_SOCKET_PATH` in tool calls.

Use the resolved IDs as literal arguments in later tool calls when the shell is fresh. Never run bare `herdr` without subcommands. Inspect capabilities via `herdr --help` and `herdr <workspace|tab|pane|agent> --help`.

## Magpie Model Routing and Worker Harness

The current agent coordinates the task. Configure model routes only for workers. Honor explicit worker model and harness choices. Use the normal launch workflow for a model served directly by its vendor.

Read `~/.config/herdr/herdr-tui-orchestrator.toml` on the coordinator's host. This file is read by the skill and is separate from Herdr's `config.toml`. Each route supplies a full Magpie model ID and a Herdr `--kind`. Use the listed values as written.

```toml
[routes.coding]
model = "remote/group/coding"
harness = "pi"
```

Before dispatch, identify the work the request needs and select each role whose conditions apply. State the assignments and dependencies briefly. Revisit the plan when a worker reports a blocker or produces a revision for review. Honor the user's scope and explicit delegation choices.

| Route | When to dispatch and what the worker delivers |
| --- | --- |
| `fast` | Dispatch when the task needs a substantive investigation, such as tracing a producer and consumer across repositories or locating the first divergence in competing code paths. Ask for source locations and the contract or behavior they establish. A known-file lookup can stay with its owner. |
| `coding` | Dispatch implementation and regression tests once the expected behavior and file ownership are clear. Give independent changes separate owners when they can proceed concurrently. |
| `review` | Dispatch a fresh reviewer for an explicit review request or when a change affects an external contract, stored data, fallback or error behavior, or integration across components. Give the reviewer the base and candidate revisions, the expected behavior, and a read-only assignment. Return actionable findings to the implementation owner and have the reviewer check affected fixes. |
| `oracle` | Dispatch when a design choice has competing constraints, evidence supports conflicting interpretations, or debugging remains blocked after focused checks. Give the worker the decision or failure, evidence already gathered, and alternatives considered. Use its recommendation to unblock the owner. |

Start independent assignments together. If one needs another's evidence or commit, record it in the plan and dispatch it as soon as that input exists. For example, when adding an API parameter backed by another repository's data, have `fast` establish the producer contract, `coding` implement against it, and `review` inspect the resulting diff. Bring in `oracle` if the contract leaves a design question unresolved. A research-only request can finish with the `fast` report.

For automatic dispatch, use the assignment's configured route. Report a missing file, missing route, or invalid entry before creating the workspace. Explicit model or harness choices from the user take precedence. Resolve a user-supplied group name to its unique full catalog ID. When the user supplies a model without a harness, first reuse an unambiguous configured harness for that exact model. Otherwise use the verified model maker's native harness when available, or Pi. An unconfigured routing group defaults to Pi.

| Model maker or fallback | Herdr `--kind` | Model arguments after `--` |
| --- | --- | --- |
| OpenAI | `codex` | `-m "$MODEL"`, plus the Codex startup arguments in step 3 |
| Anthropic | `claude` | `--model "$MODEL"` |
| Google | `gemini` | `--model "$MODEL"` |
| Pi fallback | `pi` | `--provider magpie --model "$MODEL"` |

Before creating the workspace, run `magpie healthcheck` on the worker's host and check that the selected harness is installed, configured for Magpie, and shows the exact `MODEL` in `magpie models <harness>`. For Pi, also verify the exact ID under the `magpie` provider with `pi --list-models "$MODEL"`. Keep any gateway prefix in the launch argument. For a harness outside the table, verify that Herdr supports it and that the CLI supports session-scoped model selection. Report an unavailable configured route before dispatch.

Use the selected harness's configured reasoning defaults. For a user-requested level, validate both the model's advertised levels and the harness's session options. Codex uses `-c "model_reasoning_effort=\"$EFFORT\""`, Claude Code uses `--effort "$EFFORT"`, and Pi uses `--thinking "$EFFORT"`. Report an unsupported level before dispatch.

## Core Workflow

### 0. Pragmatic Orchestrator Role & User Communication
- **Delegate substantive & worker-owned work; handle quick/meta tasks directly:**
  - **Delegate to workers:** Multi-step feature/experiment code, heavy builds/test suites/trainings, parallel workstreams, and follow-up edits inside an existing worker's isolated worktree/branch (`herdr agent prompt <name> "..."`) so your context stays lean and you never collide with a `working` agent.
  - **Do directly yourself (don't spawn a worker for 5-second chores):** Orchestration/skill/tooling setup, git/worktree/PR housekeeping, quick read-only checks, tiny standalone config/doc tweaks when no worker owns that branch, and **anything the user explicitly asks you to do directly**.
- **Use worker `<name>` with the user:** In all user-facing messages, refer to workers by their descriptive agent name (e.g. `docs-update-readme-status`), **never** raw pane IDs (e.g. `w1:p4`).

### 1. Centralized Worktree Isolation, Branch Discipline & Preflight
- **One centralized worktree + branch per worker:** Create every worker's isolated git worktree under the standardized XDG state directory `${XDG_STATE_HOME:-$HOME/.local/state}/herdr/<project-slug>/worktrees/<worker-name>` (never pollute `../` parent workspace folders or share the main checkout):
  ```sh
  STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/herdr/<project-slug>"
  mkdir -p "$STATE_DIR"/{worktrees,tasks,reports,assets,locks,logs,status}
  git worktree add "$STATE_DIR/worktrees/<type>-<topic>" -b <type>/<topic> <base>
  ```
- **Gitignored dependencies in fresh worktrees:** `git worktree add` omits gitignored directories (`.venv`, `upstream/`, `data/`). Check if tests/scripts need them; symlink **read-only** shared directories (`ln -s`) or document setup in the handoff spec (**never** symlink writable output directories back into the main checkout).
- **No unprompted merges:** Never merge worker branches into `main` or fold separate worktrees into one catch-all branch/PR unless the user explicitly asks. Use stacked branches or ask first when tasks depend on unmerged work.
- **Preflight shared blockers once:** Run quick read-only checks on credentials, remote access (`git ls-remote`), and `gh auth status` before spawning workers.

### 2. Naming & Centralized XDG State Layout
- **Naming rules (`/` in git branches, `-` in agent, workspace & worktree folder names):**
  - **Git branch:** `<type>/<topic>` (e.g. `docs/update-readme-status`)
  - **Herdr agent `<name>` & worktree directory:** `<type>-<topic>` — `1–32` chars of `a-z 0-9 - _ .`, starting with `[a-z0-9]`, **no `/`**.
  - **Worker workspace label:** `└ <type>-<topic>` (set by `herdr-tui-spawn.sh`; the `└ ` prefix marks it as a child of the orchestrator's workspace in the sidebar).
- **Centralized project state & worktree root (`${XDG_STATE_HOME:-$HOME/.local/state}/herdr/<project-slug>/`):**
  - `worktrees/<worker-name>/` — isolated `git worktree` checkouts (1:1 match with agent `<name>`).
  - `tasks/<task>/<claim>.md` — durable handoff for one assignment (see [handoff-template.md](./references/handoff-template.md)). The initial worker name is the stable task key.
  - `reports/<task>/<claim>.md` — completion report for that assignment.
  - `assets/<worker-name>-*.png` — user-provided screenshots/reference images. Always copy user images here (never into a git worktree) and pass the path in the handoff spec or prompt.
  - `status/` — worker status inbox written by `herdr-tui-inbox.sh`: `roster.json`, `<worker-name>.json` (current state), `<worker-name>.log` (append-only, tail-friendly).
  - `locks/<resource>.lock` and `logs/` — shared GPU/resource locks and detached logs.

### 3. Spawn Worker Subtree Workspaces & Start Tracked Agents
Before prompting a worker, initialize its task and capture the claim for the handoff:

```sh
INBOX="<skills-dir>/herdr-tui-orchestrator/scripts/herdr-tui-inbox.sh"
"$INBOX" init "$STATE_DIR" "$ORCHESTRATOR_PANE" "$TASK"
CLAIM=$(jq -er .claim "$STATE_DIR/status/$TASK.json")
```

`init` preserves existing assignments. For new work on an existing task, use `reopen` below. Fill in the literal claim, status command, worktree and report path in `tasks/$TASK/$CLAIM.md` before dispatch. Give the worker that exact path. Workers and their background monitors keep the claim from that handoff for every update. A rejected claim ends that assignment.

Unlike `hc run --bg`, `herdr` TUI first provisions a shell pane and then attaches lifecycle tracking via `herdr agent start`:
- **One child workspace per worker, nested under yours (default):** Use the bundled [herdr-tui-spawn.sh](./scripts/herdr-tui-spawn.sh). It runs `herdr workspace create --no-focus` with label `└ <worker-name>`, then reorders it directly below the orchestrator's workspace (`$ORCHESTRATOR_WORKSPACE`, after any existing `└ ` siblings) via the raw-socket `workspace.move` request (the CLI has no `workspace move`). Focus is never stolen. If the move fails (herdr protocol < 16), the worker still runs at the end of the sidebar and a warning is printed.
- **Do not** use `herdr tab create` in your own workspace for workers. Only use `herdr pane split "$ORCHESTRATOR_PANE" --direction right --no-focus` when the user explicitly asks for side-by-side splits.
  ```sh
  # 1. Create the child workspace rooted at the centralized worktree (prints JSON: workspace_id, tab_id, pane_id, label, moved)
  SPAWN_JSON=$("<skills-dir>/herdr-tui-orchestrator/scripts/herdr-tui-spawn.sh" <type>-<topic> "$STATE_DIR/worktrees/<type>-<topic>" "$ORCHESTRATOR_WORKSPACE")
  PANE_ID=$(printf '%s' "$SPAWN_JSON" | jq -r .pane_id)

  # 2. Start the selected harness in that pane with its interactive launch flags.
  # This Codex example includes the linked worktree's shared Git metadata.
  GIT_COMMON=$(git -C "$STATE_DIR/worktrees/<type>-<topic>" rev-parse --path-format=absolute --git-common-dir)
  flags=(--no-daemon --add-dir "$GIT_COMMON" --add-dir "$STATE_DIR/status" --add-dir "$STATE_DIR/reports" <agent-flags>)
  "$INBOX" arm "$STATE_DIR" "$TASK" "$CLAIM" "$STATE_DIR/worktrees/$TASK" "$ORCHESTRATOR_WORKSPACE" codex -- "${flags[@]}"
  herdr agent start "$TASK" --kind codex --pane "$PANE_ID" -- "${flags[@]}"

  # 3. Wait briefly ONLY for startup readiness (idle; accept workspace trust prompt via send-keys enter if blocked), then submit
  herdr agent wait <type>-<topic> --until idle --timeout 30000
  herdr agent prompt <type>-<topic> "Use herdr-tui-worker. Execute $STATE_DIR/tasks/$TASK/$CLAIM.md using its exact status command and report path. No subagents."
  ```
  *(For a different harness, replace the Codex launch with `herdr agent start <type>-<topic> --kind <kind> --pane "$PANE_ID" -- <harness-flags>`. Check that the worker's permissions cover its worktree, handoff, status, and report paths. Pass the exact installed path to `herdr-tui-worker/SKILL.md`. Pass `--machine "<label-or-id>"` before subcommands when targeting a saved remote SSH machine, and inline `herdr-tui-worker` rules if the remote host lacks the skill file.)*

### 4. Non-Blocking Monitoring ("Release-to-Idle" Across `claude`, `omp`, `codex`, `agy`)
- **NEVER block your turn on completion waits:** Running `herdr agent wait <name>` or `herdr pane wait-output` in a foreground tool call—**or** inside an `omp` background bash job (`bg_*` keeps `omp` stuck in `waiting on 1 job` / `working`!) or an open-FD `&` command in `codex`—locks your pane status in `working` and **blocks the user from chatting** (only use `herdr agent wait --until idle --timeout <ms>` for the brief 1–5s startup readiness step above, never `--wait` on `herdr agent prompt`).
- **Confirm each assignment before reporting startup.** `agent_prompted` acknowledges submission. After dispatching the batch, run `"$INBOX" read "$STATE_DIR" --all`. A worker's `working` update for the current claim confirms it started. Report a fresh `blocked` or `complete` at its actual stage and apply the existing completion checks. `assigned` or `reopened` with `pane=idle` means startup is unconfirmed.
- For unconfirmed workers, inspect `herdr agent read <name> --source recent` for activity specific to the handoff, then recheck the inbox once after a few seconds. Prompt text echoed in the terminal, a busy pane alone, and a running watcher are insufficient evidence. Retry the same handoff once only if inspection establishes it was missed and the worker is ready for input and still owns the claim. Check again after the retry. If evidence remains ambiguous, report the named worker as awaiting acknowledgment and leave monitoring active. Apply the same check to follow-ups.
- **Return to idle after the startup check.** Start the detached watcher at dispatch so ongoing work can wake you:
  1. **Default: status inbox + LLM-free watcher ([herdr-tui-inbox.sh](./scripts/herdr-tui-inbox.sh)).** Start the watcher on the initialized roster at dispatch:
     ```sh
     "$INBOX" watch "$STATE_DIR" --detach            # nohup setsid, closed FDs; returns at once in every CLI
     ```
     The watcher checks `status/*.json` and `herdr agent get` every 15s. It sends you **one line** only when a worker is `blocked` or sets `needs`, a worker pane waits on a permission prompt, a worker is idle 20m+ while its status still says working (stalled, interrupted, or never wrote status), a worker agent remains missing for the stall threshold (20m by default, even if its last status was `complete`), or every worker is `complete` **and** idle (`--each` also wakes per completed worker). Wakes queue while you are busy and are delivered once you are idle. Progress never wakes you. The watcher exits after the all-complete wake; restart it after a follow-up.
  2. **Reading updates (cheap):** `"$INBOX" read "$STATE_DIR"` prints one line per worker that changed since your last read, or `no changes`. `"$INBOX" tail "$STATE_DIR" [worker] -n 3` prints the last status lines (`working [at=<epoch>] rev=abc123: <summary>`), like `tail -3 status/<worker>.log | cut -c1-300`. Use `read --all` for a full snapshot. Never poll in a loop yourself.
  3. **CLI-Native Timers (`agy` & `claude` only — never `omp` `bg_*` or `codex`):** In `agy` (`schedule`) or `claude` (`ScheduleWakeup` / `CronCreate` / `run_in_background`), you may add a native out-of-turn timer that lets your turn finish to `idle`. It is optional; the watcher already works in every CLI.
- **Inspect & steer when woken:** Start with `read` / `tail`. Go deeper only when needed: `herdr agent get <name>`, `herdr agent read <name> --source recent`, or `herdr pane read "<pane_id>" --lines 80` (`herdr agent explain <name>` to debug state detection). For long-running builds/GPU jobs and `esc` mid-flight steering, follow [long-running-jobs.md](./references/long-running-jobs.md).
- **Verify every worker claim:** Verify the report for the active claim, `git status --short`, `git diff <base> --stat`, test/link/row counts, and remote SHAs before reporting completion.

#### Worker reports and user updates

Register the selected harness and its exact session arguments with `arm` for every new dispatch and follow-up, before prompting. Run the watcher on the same Herdr host and socket as the worker. After confirmed `agent_not_found` for the stall interval, the watcher claims an unfinished task for a replacement, provisions its own worktree and pane, launches the same harness and submits a claim-specific handoff. It can replace a worker three times per dispatch. A registry outage keeps the assignment intact. Existing unarmed assignments can be armed with their current handoff and launch arguments. A completed assignment with a missing pane goes to the coordinator for verification.

The coordinator owns help requests. When `blocked --needs` arrives, arrange the dependency, prompt the appropriate worker, and relay the outcome to the requester. For an uncertain side effect, use the step evidence in the handoff before authorizing a retry.

- Record the worker, acceptance checks and integrated verification owner in each handoff. For a follow-up with a settled worker, capture `CLAIM=$("$INBOX" reopen "$STATE_DIR" "$TASK" "<reason>")`. For a replacement, append `--agent "$REPLACEMENT"` to that command and use a fresh branch and worktree under the replacement's name, starting at the last verified commit. Write a new claim-specific handoff before prompting the assigned agent, then restart the watcher. Leave previous handoffs and reports in place.
- Existing tokenless assignments keep their original commands and `reports/<worker>.md` until `reopen` issues their first claim. Before migrating a running assignment, ensure all participants use this inbox version and retire old monitors that invoke an older script or write status directly.
- Workers record `working`, `blocked` (with `--needs`), or `complete` with their tested revision, checks, pending items, and a one-line summary. `write complete` refuses while checks are pending or failed, tracked files are uncommitted, or the report is missing or older than the current round. On a handoff between workers, name the receiving owner and keep the check pending until that owner acknowledges it. A worker's `complete` covers its assigned scope only.
- **Readiness gate (mandatory):** Before any user-facing "done", "ready", or "complete" claim, run `"$INBOX" gate "$STATE_DIR"`. It exits 0 only when every assigned worker is `complete`, its agent is idle, its status `rev` is the worktree HEAD with no uncommitted tracked changes, nothing is pending, and its report is current. If it fails, report verification as pending and ask the failing workers what remains. A passing gate covers worker scope only; integrated checks below still apply.
- Track delivery separately: local commit, pushed branch, open PR, and merge are observable milestones. Publishing a PR while checks run is fine when authorized. Say which revision was published, which checks passed, and which checks are pending, failed, or blocked with their owners.
- Before declaring the task complete, check the dispatch plan for dependent assignments that became actionable, including review of the candidate revision. The inbox gate covers workers already registered. Before reporting readiness or completion, verify all assigned reports, the integrated revision and required checks, and any requested remote delivery. Match evidence to the delivered SHA (or verified identical tree for content checks). Report baseline failures and explicit user-accepted exceptions. When the integrated code changes, rerun affected checks before closing them.

Example user update: “PR #42 was updated to `abc123`. Production build passed. The workspace worker is checking mobile dialogs on that build. Review readiness is pending.”

### 5. Remote Sync, Conflict Resolution, PR Creation & Cleanup
- **Always `git fetch origin` before any remote git or PR action:** Have the worker fetch `origin` first, check for and resolve any conflicts against `origin/<base>` cleanly inside its isolated worktree, re-run verification checks, and push.
- **PR creation (`gh` vs. fallback):** Have the worker check `gh auth status` and `gh pr list --head <branch> --state all`:
  - If authenticated: create (`gh pr create --base <base> --head <branch> --title "<clear title>" --body "<concise summary + verification>"`) or update an existing `OPEN` PR and report its URL + mergeability.
  - If `gh` is unavailable or unauthenticated: push the branch and report the compare URL plus a ready-to-paste PR title and concise summary.
- **Release compute & keep workers warm:** Immediately stop billable remote compute (`colab stop`, cloud VMs), cancel active timers, and stop any leftover inbox watcher (`"$INBOX" stop "$STATE_DIR"`), but **leave completed worker workspaces open (`idle`)** so revisions can be sent instantly via `herdr agent prompt <name> "<feedback>"`.
- **Proactive cleanup prompt:** Closing a worker workspace (`herdr workspace close "<workspace_id>"`) does **not** delete git worktrees, branches, caches, or state files. When work finishes, list the completed workers, their `└ <name>` workspaces, worktrees (`$STATE_DIR/worktrees/<name>`), branches, and state/asset files and ask user confirmation before running `git worktree remove "$STATE_DIR/worktrees/<name>"` + `git worktree prune`, `herdr workspace close "<workspace_id>"` (or `herdr pane close "<pane_id>"` for user-requested splits), and state cleanup (never stopping `herdr server` or closing user-owned workspaces/panes — only close `└ ` workspaces you spawned).
