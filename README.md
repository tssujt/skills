# skills

## Available Skills

### herdr-tui-orchestrator

Coordinate coding agents in Herdr TUI with isolated worktrees and inbox-based monitoring. Invoke the [orchestrator](skills/herdr-tui-orchestrator/SKILL.md) explicitly from an agent running inside Herdr TUI. Make the companion skill available in each worker's environment. [Upstream `herdr-tui-worker` skill](https://github.com/xphiwork-dot/herdr-skills/tree/c1b8c1f17321dedff3c6009793e0cfc0adc6e380/skills/herdr-tui-worker)

The helpers require Bash 4+, `jq`, and Python 3. On macOS, put GNU `paste` ahead of the system `paste` in `PATH` so the inbox can report why a readiness check failed. Detached monitoring uses `setsid` on macOS.

For Magpie-routed workers, connect Codex to the Magpie gateway and give the routing groups names that indicate their purpose. The skill matches a group by name from `magpie models codex` and passes its full ID, including any remote gateway prefix, to the worker. [Magpie routing groups documentation](https://github.com/yetone/magpie/blob/main/docs/reference.md#routing-groups)

The orchestrator includes the upstream MIT license. [xphiwork-dot/herdr-skills at `c1b8c1f`](https://github.com/xphiwork-dot/herdr-skills/tree/c1b8c1f17321dedff3c6009793e0cfc0adc6e380)

### worklog-report

Generate worklog reports from Git commits, Claude Code sessions, Codex sessions, Kimi Code sessions, and Cursor sessions with AI summary.

**Usage:**

```
/worklog-report
```

**Data sources:**

- **Git Commits** - scans all git repos under `WORKSPACE_ROOT`, filters by author
- **Claude Code Sessions** - reads `~/.claude/projects/*/sessions-index.json`
- **Codex Sessions** - reads thread data from `~/.codex/state_5.sqlite`
- **Kimi Code Sessions** - reads `session_index.jsonl` and session state from `KIMI_CODE_HOME` (defaults to `~/.kimi-code`)
- **Cursor Sessions** - reads Cursor's `workspaceStorage/*/state.vscdb` (composer data)

**Output:**

Directly outputs the report in the conversation, containing:

- AI-generated summary (grouped by project)
- Git Commits (with timestamps)
- Claude Code Sessions (with time ranges and message counts)
- Codex Sessions (with time ranges)
- Kimi Code Sessions (with time ranges)
- Cursor Sessions (with time ranges and modes)
