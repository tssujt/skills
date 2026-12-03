import json
import os
from pathlib import Path
import subprocess
import sys


directory = Path(os.environ["TEST_STATE"])
registry = directory / "replacement.json"
status_file = directory / "status/worker.json"
command, action, *args = sys.argv[1:]
result = {}
if command == "agent" and action == "get":
    if args[0] == "parent":
        result = {"agent": {"agent_status": "idle", "pane_id": "parent-pane"}}
    elif args[0] == "worker" and (directory / "pid").exists():
        try:
            os.kill(int((directory / "pid").read_text()), 0)
        except ProcessLookupError:
            print(json.dumps({"error": {"code": "agent_not_found"}}))
            sys.exit(1)
        (directory / "observed-live").touch()
        result = {"agent": {"agent_status": "working", "pane_id": "original-pane"}}
    elif registry.exists() and json.loads(registry.read_text())["name"] == args[0]:
        result = {"agent": {"agent_status": "idle", "pane_id": "replacement-pane"}}
    else:
        print(json.dumps({"error": {"code": "agent_not_found"}}))
        sys.exit(1)
elif (command, action) == ("workspace", "list"):
    result = {"workspaces": []}
elif (command, action) == ("workspace", "get"):
    result = {"workspace": {"workspace_id": args[0]}}
elif (command, action) == ("status", "server"):
    print('{"socket":""}')
    sys.exit()
elif (command, action) == ("workspace", "create"):
    (directory / "cwd").write_text(args[args.index("--cwd") + 1])
    result = {"root_pane": {"workspace_id": "test-ws", "pane_id": "replacement-pane", "tab_id": "tab"}}
elif (command, action) == ("agent", "start"):
    registry.write_text(json.dumps({"name": args[0], "args": args}))
elif (command, action) == ("agent", "wait"):
    pass
elif (command, action) == ("agent", "prompt"):
    if args[0] == "parent":
        (directory / "notice").write_text(args[1])
    else:
        cwd = (directory / "cwd").read_text()
        inbox = os.environ["TEST_INBOX"]
        status = json.loads(status_file.read_text())
        claim = status["claim"]
        spec = directory / "tasks/worker" / f"{claim}.md"
        assert str(spec) in args[1] and claim in spec.read_text()
        subprocess.run([inbox, "write", directory, "worker", "working", "--claim", claim], cwd=cwd, check=True,
                       stdout=subprocess.DEVNULL)
        step = [inbox, "step", directory, "worker", claim]
        attempt = subprocess.run(step + ["begin", "append"], cwd=cwd, stdout=subprocess.DEVNULL)
        assert attempt.returncode == 11
        assert (directory / "effects").read_text().splitlines() == ["once"]
        subprocess.run(step + ["done", "append", "verified one matching record"], check=True, stdout=subprocess.DEVNULL)
        (directory / "reports/worker" / f"{claim}.md").write_text("recovered")
        subprocess.run([inbox, "write", directory, "worker", "complete", "--claim", claim], cwd=cwd, check=True,
                       stdout=subprocess.DEVNULL)
else:
    sys.exit(f"unexpected Herdr invocation: {sys.argv[1:]}")
print(json.dumps({"result": result}))
