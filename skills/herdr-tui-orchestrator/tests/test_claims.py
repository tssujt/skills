import concurrent.futures
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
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

    def test_watcher_recovers_after_process_dies_with_unrecorded_effect(self):
        claim = self.status()["claim"]
        (self.state / "tasks/worker" / f"{claim}.md").write_text(f"append once using {claim}")
        self.run_inbox("arm", "worker", claim, str(self.original), "parent-ws", "pi", "--", "--model", "test")
        self.run_inbox("write", "worker", "working", "--claim", claim)
        worker = subprocess.Popen(
            ["bash", "-c", '"$1" step "$2" worker "$3" begin append && echo once >> "$2/effects" && '
             'echo ready && exec sleep 60', "test", str(INBOX), str(self.state), claim],
            stdout=subprocess.PIPE, text=True)
        fixture = Path(__file__).with_name("recovery_herdr.py")
        (self.root / "herdr").write_text(f'#!/bin/sh\nexec "{sys.executable}" "{fixture}" "$@"\n')
        self.env.update(TEST_INBOX=str(INBOX), TEST_STATE=str(self.state), HERDR_SOCKET_PATH="")
        (self.state / "pid").write_text(str(worker.pid))
        watcher = subprocess.Popen([INBOX, "watch", self.state, "--interval", "0.1", "--stall-min", "0"],
                                   cwd=self.original, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                   text=True)
        try:
            self.assertEqual(worker.stdout.readline().strip(), "append started")
            self.assertEqual(worker.stdout.readline().strip(), "ready")
            deadline = time.monotonic() + 10
            while not (self.state / "observed-live").exists():
                self.assertLess(time.monotonic(), deadline)
                time.sleep(0.05)
            self.assertEqual(self.status()["claim"], claim)
            worker.kill()
            worker.wait()
            log, _ = watcher.communicate(timeout=20)
        finally:
            worker.kill()
            worker.communicate()
            watcher.terminate()
            watcher.communicate()
        self.assertEqual(watcher.returncode, 0, log)
        self.assertIn("automatically reassigned", log)
        self.assertNotEqual(self.status()["claim"], claim)
        self.assertEqual(self.status()["state"], "complete")
        self.assertEqual((self.state / "effects").read_text(), "once\n")
        self.assertEqual(self.status()["steps"]["append"]["state"], "done")
        self.assertEqual(json.loads((self.state / "replacement.json").read_text())["args"][-2:], ["--model", "test"])
        self.run_inbox("gate")

    def test_uncertain_step_and_registry_error_do_not_authorize_replay(self):
        claim = self.status()["claim"]
        self.run_inbox("step", "worker", claim, "begin", "publish")
        self.report(claim).write_text("test")
        self.run_inbox("write", "worker", "complete", "--claim", claim, success=False)
        self.env["IDLE_AGENT"] = "other"
        self.run_inbox("recover", "worker", claim, "replacement", success=False)
        self.assertEqual(self.status()["claim"], claim)
        self.run_inbox("step", "worker", claim, "clear", "publish", "prior call stopped, result absent")
        self.run_inbox("step", "worker", claim, "begin", "publish")
        self.run_inbox("step", "worker", claim, "done", "publish", "receipt-1")
        self.run_inbox("step", "worker", claim, "begin", "publish", success=False)
