import concurrent.futures
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


INBOX = Path(__file__).resolve().parents[1] / "scripts" / "herdr-tui-inbox.sh"


class InboxClaims(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.state = self.root / "state"
        self.original = self.root / "original"
        self.replacement = self.root / "replacement"
        subprocess.run(["git", "init", "-q", str(self.original)], check=True)
        git = ["git", "-C", str(self.original)]
        subprocess.run(git + ["-c", "user.name=Test", "-c", "user.email=test@example.org",
                              "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty",
                              "-m", "baseline"], check=True)
        subprocess.run(git + ["worktree", "add", "-q", "--detach", str(self.replacement)], check=True)
        herdr = self.root / "herdr"
        herdr.write_text(
            '#!/bin/sh\n[ "$1 $2" = "agent get" ] || exit 1\n'
            '[ "$3" = "$IDLE_AGENT" ] || exit 1\n'
            """echo '{"result":{"agent":{"agent_status":"idle"}}}'\n"""
        )
        herdr.chmod(0o755)
        self.env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}", IDLE_AGENT="worker")
        self.run_inbox("init", "parent", "worker")
        self.status_path = self.state / "status" / "worker.json"

    def run_inbox(self, command, *args, cwd=None, success=True):
        result = subprocess.run([str(INBOX), command, str(self.state), *args],
                                cwd=cwd or self.original, env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result.stdout.strip()

    def status(self):
        return json.loads(self.status_path.read_text())

    def report(self, claim):
        return self.state / "reports" / "worker" / f"{claim}.md"

    def test_replaced_worker_returns_after_completion(self):
        first = self.status()["claim"]
        self.run_inbox("write", "worker", "working", "--claim", first)
        self.run_inbox("init", "parent", "worker")
        self.assertEqual(first, self.status()["claim"])
        second = self.run_inbox("reopen", "worker", "retry", "--agent", "replacement")
        self.assertNotEqual(first, second)
        self.env["IDLE_AGENT"] = "replacement"
        self.report(second).write_text("replacement evidence")
        self.run_inbox("write", "worker", "complete", "--claim", second, cwd=self.replacement)
        accepted = self.status()
        self.assertEqual(accepted["worktree"], str(self.replacement))
        self.report(first).write_text("late evidence")
        for state in ("working", "blocked", "complete"):
            options = ["--needs", "stale request"] if state == "blocked" else []
            self.run_inbox("write", "worker", state, "--claim", first, *options, success=False)
        self.run_inbox("write", "worker", "working", success=False)
        self.assertEqual(accepted, self.status())
        self.assertEqual(self.report(second).read_text(), "replacement evidence")
        self.assertIn("gate: ready", self.run_inbox("gate"))
        self.report(second).write_text("altered after acceptance")
        self.assertIn("report differs", self.run_inbox("gate", success=False))

    def test_parallel_progress_is_preserved(self):
        claim = self.status()["claim"]

        def submit(index):
            self.run_inbox("write", "worker", "working", "--claim", claim,
                           "--check", f"job{index}=pass")

        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            list(pool.map(submit, range(6)))
        self.assertEqual(self.status()["checks"], {f"job{index}": "pass" for index in range(6)})
        self.assertEqual(self.status()["seq"], 7)

    def test_existing_assignment_migrates_on_reopen(self):
        legacy = self.status()
        del legacy["claim"], legacy["agent"]
        self.status_path.write_text(json.dumps(legacy))
        (self.state / "reports" / "worker.md").write_text("legacy evidence")
        self.run_inbox("write", "worker", "complete")
        self.run_inbox("gate")
        claim = self.run_inbox("reopen", "worker", "follow-up")
        self.run_inbox("write", "worker", "working", success=False)
        self.run_inbox("write", "worker", "complete", "--claim", claim, success=False)
        self.report(claim).write_text("current evidence")
        self.run_inbox("write", "worker", "complete", "--claim", claim)
        self.run_inbox("gate")
