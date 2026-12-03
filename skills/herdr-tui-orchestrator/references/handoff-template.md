# Worker Handoff Spec Template (Herdr TUI)

Save each assignment to `${XDG_STATE_HOME:-$HOME/.local/state}/herdr/<project-slug>/tasks/<task>/<claim>.md`. Substitute the literal task key and claim before dispatch.

```markdown
# Worker Handoff: <worker-name>

- **Worker Agent Name (`herdr`):** `<type>-<topic>` (<= 32 chars, no `/`)
- **Agent Kind & Flags:** `<e.g., --kind pi -- --provider opencode-go --model deepseek-v4.1-flash>`
- **Worktree:** `${XDG_STATE_HOME:-$HOME/.local/state}/herdr/<project-slug>/worktrees/<worker-name>`
- **Branch:** `<type>/<topic>` (branched from `<base>` at `<sha>`)
- **Orchestrator Pane / Agent:** `<resolved orchestrator pane ID or agent name>`
- **Report File:** `<state-dir>/reports/<task>/<claim>.md`
- **Status Inbox:** `INBOX=<skills-dir>/herdr-tui-orchestrator/scripts/herdr-tui-inbox.sh`, `STATE_DIR=<state-dir>` — write with `"$INBOX" write "$STATE_DIR" <task> <working|blocked|complete> --claim <claim> --summary "<one line>" [--check name=pass|pending|fail|baseline] [--pending "<item> (owner)"] [--needs "<unblock>"]`
- Use this report path and command for every update, including detached jobs. On claim mismatch stop and notify the coordinator. Only the coordinator issues a new handoff. If the inbox is unavailable, report the error directly and leave the status file intact.

## Objective
<1-3 sentences stating what the worker owns and what "done" looks like.>

## Scope & Boundaries
- **Owned files/dirs:** `<exact paths inside worktree>`
- **Shared/gitignored dependencies:** `<e.g., read-only symlinked .venv / upstream / data, or lockfiles under state dir — never symlink writable output dirs back to main checkout>`
- **Reference assets (if any):** `<paths under ~/.local/state/herdr/<project-slug>/assets/ — read-only, never copy into git>`
- Do **not** modify unrelated files, merge into `<base>`, or spawn sub-agents.

## Reporting and integration
- For each operation that could create a duplicate on retry, use a stable step ID for its intended effect (for example `open-feature-pr`). Run `"$INBOX" step "$STATE_DIR" <task> <claim> begin <step-id>` immediately before performing it. Only exit 0 grants permission to execute. Exit 10 means it already finished. Exit 11 means an earlier attempt may have executed it. Look up the actual result using its stable external identifier. Record verified success with `step "$STATE_DIR" <task> <claim> done <step-id> "<receipt>"`. Only use `clear` with evidence when the prior attempt has stopped and the effect was confirmed absent, then `begin` again. If the result is ambiguous, report `blocked --needs` to the coordinator. Reuse the same step ID across claims and give a genuinely new intended effect its own ID.
- **Assigned checks and owners:** <include who verifies the combined build and who reports readiness>
- **Expected evidence:** <tested commit/build, command or browser scenario, outcome, log/screenshot path>
- **Status, not prompts:** Write `working` at start and after milestones, `blocked --needs` for decisions or dependencies, and `complete` last (after commits and the report). Do not `herdr agent prompt` the orchestrator for progress; its watcher wakes it when needed.
- **Follow-up or transfer:** Record reopened checks here and write `working` before starting them. Confirm the receiving owner before closing your part.

## Acceptance & Verification Gates
1. `<test / link / lint / metric verification commands>`
2. Clean `git status` in worktree; commits strictly on `<type>/<topic>`.
3. If PR requested: `git fetch origin`, resolve any conflicts vs. `origin/<base>` in worktree, re-verify gates, push, check `gh pr list --head <branch> --state all`, and open/update PR via `gh pr create` (with clear title + concise summary) if `gh auth status` succeeds — otherwise record compare URL + ready-to-paste title & summary.
4. Write the verified summary to the assigned report file, submit `complete` using the status command above, then stay idle.
```
