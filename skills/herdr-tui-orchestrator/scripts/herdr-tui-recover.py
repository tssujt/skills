import fcntl
import json
import subprocess
import sys
from pathlib import Path


def output(*args):
    return subprocess.check_output(args, text=True, timeout=45).strip()


def herdr(*args):
    reply = json.loads(output("herdr", *args))
    if "error" in reply:
        raise ValueError(reply["error"])
    return reply["result"]


def launch(directory, task, claim):
    task_dir = directory / "tasks" / task
    status_file = directory / "status" / f"{task}.json"
    status = json.loads(status_file.read_text())
    sent = task_dir / f"{claim}.sent"
    if status["claim"] != claim or status["state"] != "reopened" or sent.exists():
        return
    previous = status["recovered_from"]
    old = json.loads((task_dir / f"{previous}.status.json").read_text())
    plan = status["recovery"]
    agent = status["agent"]
    tree = directory / "worktrees" / agent
    source = Path(old["worktree"] or plan["tree"])
    revision = old["rev"] or plan["revision"]
    branch = f"recovery/{agent}"
    if not tree.exists():
        tree.parent.mkdir(parents=True, exist_ok=True)
        output("git", "-C", source, "worktree", "add", "-b", branch, tree, revision)
    if (output("git", "-C", tree, "branch", "--show-current") != branch
            or Path(output("git", "-C", tree, "rev-parse", "--show-toplevel")) != tree):
        raise ValueError(f"unexpected recovery worktree {tree}")
    original_claim = plan["original_claim"]
    previous_spec = (task_dir / f"{original_claim}.md").read_text()
    spec = task_dir / f"{claim}.md"
    previous_branch = output("git", "-C", plan["tree"], "branch", "--show-current")
    text = previous_spec.replace(original_claim, claim).replace(plan["tree"], str(tree))
    text = text.replace(f"**Worker Agent Name (`herdr`):** `{plan['original_agent']}`",
                        f"**Worker Agent Name (`herdr`):** `{agent}`")
    if previous_branch:
        text = text.replace(f"`{previous_branch}`", f"`{branch}`")
    text += (f"\n## Current recovery assignment\n\nUse agent `{agent}`, worktree `{tree}`, "
             f"branch `{branch}`, and stable inbox task `{task}`. Use claim `{claim}` for every "
             f"write. Save the report to `{directory}/reports/{task}/{claim}.md`. "
             f"Check `{status_file}` for outstanding steps before resuming. "
             f"The previous worktree `{source}` and its uncommitted files are available for inspection.\n")
    spec.write_text(text)
    workspaces = [item for item in herdr("workspace", "list")["workspaces"]
                  if item["label"] == f"└ {agent}"]
    if workspaces:
        if len(workspaces) != 1:
            raise ValueError(f"ambiguous recovery workspace for {agent}")
        panes = [item["pane_id"] for item in herdr("pane", "list")["panes"]
                 if item["workspace_id"] == workspaces[0]["workspace_id"]
                 and Path(item["cwd"] or "").resolve() == tree]
        if len(panes) != 1:
            raise ValueError(f"cannot identify recovery pane for {agent}")
        pane = panes[0]
    else:
        spawn = Path(__file__).with_name("herdr-tui-spawn.sh")
        pane = json.loads(output(spawn, agent, tree, plan["parent"]))["pane_id"]
    lookup = subprocess.run(["herdr", "agent", "get", agent], capture_output=True, text=True, timeout=15)
    info = json.loads(lookup.stdout or lookup.stderr)
    if info.get("error", {}).get("code") == "agent_not_found":
        flags = [arg.replace(plan["tree"], str(tree)) for arg in plan["flags"]]
        herdr("agent", "start", agent, "--kind", plan["kind"], "--pane", pane, "--", *flags)
    elif info.get("result", {}).get("agent", {}).get("pane_id") != pane:
        raise ValueError(f"unexpected agent registered as {agent}")
    herdr("agent", "wait", agent, "--until", "idle", "--timeout", "30000")
    latest = json.loads(status_file.read_text())
    if latest["claim"] == claim and latest["state"] == "reopened":
        herdr("agent", "prompt", agent, f"Use herdr-tui-worker. Execute {spec}. Start by writing working "
              f"with claim {claim}. Reconcile recorded steps before performing any effects. No subagents.")
        sent.touch()


if __name__ == "__main__":
    directory = Path(sys.argv[1]).resolve()
    task, claim = sys.argv[2:]
    with (directory / "tasks" / task / ".dispatch.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit(0)
        try:
            launch(directory, task, claim)
        except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
            sys.exit(f"replacement dispatch: {error}")
