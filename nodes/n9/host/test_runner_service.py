"""What becomes of a job, a stop and a failure in n9's runner units.

runner-vm.nix runs this as root in its VM, and again as `gh`, for GitHub."""

import base64
import itertools
import json
import os
import re
import signal
import subprocess
import sys
import time
import unittest
from pathlib import Path

REPO, SHA, CHECK = "company/project", "a" * 40, 171
ISSUED = Path("/run/issued")  # a line for each registration GitHub was asked for
REPLY = Path("/run/reply")  # GitHub answers such a request once this exists
UNITS = ["ci-pilot.service", "ci-pilot-smoke.service", "ci-egress.service", "ci-egress.socket"]
RUNS = itertools.count(1)


def gh(path):
    group = "orgs/company/actions/runner-groups/8"
    repo = {"full_name": REPO, "id": 27, "private": True}
    run = int((re.search(r"/runs/(\d+)", path) or [0, 0])[1])
    job = {"name": "arm", "status": "queued", "run_id": run, "run_attempt": 1, "head_sha": SHA, "labels": ["n9-project-pilot"],
           "check_run_url": f"https://api.github.com/repos/{REPO}/check-runs/{CHECK}"}
    if path == "orgs/company/actions/runners/generate-jitconfig":
        name = json.load(sys.stdin)["name"]
        with ISSUED.open("a") as f:
            f.write(name + "\n")
        while not REPLY.exists():
            time.sleep(0.05)
        return {"runner": {"id": 5, "name": name},
                "encoded_jit_config": registration(name.split("-")[-1], os.environ["BEHAVIOUR"])}
    return {
        group: {"id": 8, "visibility": "selected", "inherited": False, "allows_public_repositories": False,
                "restricted_to_workflows": False},
        f"{group}/repositories": {"total_count": 1, "repositories": [repo]},
        f"repos/{REPO}/commits/main": {"sha": SHA},
        f"repos/{REPO}/actions/runs/{run}": {
            "id": run, "event": "workflow_dispatch", "run_attempt": 1, "path": ".github/workflows/runner-pilot.yml",
            "head_branch": "main", "head_sha": SHA, "status": "queued", "repository": repo, "head_repository": repo},
        f"repos/{REPO}/actions/runs/{run}/attempts/1/jobs": {"total_count": 1, "jobs": [job]},
    }[path]


def registration(run, behaviour):
    return base64.b64encode(f"{behaviour} {REPO} 27 {run} {SHA} {CHECK}\n".encode()).decode()


def output(*command):
    return subprocess.run(command, stdout=subprocess.PIPE, text=True).stdout


def systemctl(*args):
    return subprocess.run(["systemctl", *args], capture_output=True, text=True, timeout=120)


def show(unit, key):
    return output("systemctl", "show", "-p", key, "--value", unit).strip()


def eventually(check, seconds=10):
    deadline = time.monotonic() + seconds
    while not (result := check()) and time.monotonic() < deadline:
        time.sleep(0.05)
    return result


class Service(unittest.TestCase):
    def setUp(self):
        ISSUED.write_text("")
        REPLY.touch()
        self.cursor = output("journalctl", "-n0", "--show-cursor").split("cursor: ")[1].strip()
        self.addCleanup(self.reset)

    def reset(self):
        """Lets a failed case not spoil the next."""
        REPLY.touch()
        for unit in UNITS:
            systemctl("stop", unit)
            systemctl("revert", unit)
        systemctl("reset-failed")
        subprocess.run(["rm", "-rf", "/run/ci-input"])

    def tearDown(self):
        """Whatever happened, nothing is left of it."""
        for unit in UNITS:
            self.assertTrue(eventually(lambda: show(unit, "ActiveState") in ("inactive", "failed")), f"{unit} is still up")
        for path in ("/run/ci-input/n9", "/run/credentials/ci-pilot.service", "/run/ci-egress/proxy.sock"):
            self.assertFalse(os.path.lexists(path), path)
        self.assertEqual(self.processes(), [])
        self.assertEqual(subprocess.run(["flock", "-n", "/run/ci-pilot.lock", "true"]).returncode, 0, "the slot is still locked")
        # The first bytes of every registration made here.
        self.assertNotRegex(self.journal(), "|".join(registration(0, b)[:12] for b in ("finish", "hold", "stuck")))

    def processes(self):
        """The broker's, and those of any transient user."""
        rows = [line.split(None, 1) for line in output("ps", "-eo", "uid=,args=").splitlines()]
        return [row for row in rows if int(row[0]) == 1198 or 61184 <= int(row[0]) <= 65519]

    def journal(self, *args):
        return output("journalctl", "--after-cursor", self.cursor, "-o", "cat", "--no-pager", *args)

    def requests(self):
        """How many times the broker has answered."""
        return len(re.findall("^denied status=403", self.journal("-t", "ci_egress"), re.M))

    def override(self, unit, *settings):
        drop_in = Path(f"/run/systemd/system/{unit}.d/test.conf")
        drop_in.parent.mkdir(parents=True, exist_ok=True)
        drop_in.write_text("[Service]\n" + "\n".join(settings) + "\n")
        systemctl("daemon-reload")

    def admit(self, behaviour="finish", run=None):
        operator = subprocess.Popen(
            [sys.executable, "-B", f"{os.environ['OPERATOR']}/roles/ci-runner/issue.py", REPO, "8", str(run or next(RUNS)), SHA, "--start"],
            env={**os.environ, "BEHAVIOUR": behaviour}, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True)
        self.addCleanup(operator.stdout.close)
        self.addCleanup(operator.wait)
        self.addCleanup(operator.kill)
        return operator

    def admitted(self, *args):
        operator = self.admit(*args)
        said = operator.communicate(timeout=60)[0]
        self.assertEqual(operator.returncode, 0, said)

    def refused(self, operator):
        said = operator.communicate(timeout=60)[0]
        self.assertNotEqual(operator.returncode, 0, said)

    def issued(self):
        return len(ISSUED.read_text().splitlines())

    def ends(self, seconds):
        self.assertTrue(eventually(lambda: show("ci-pilot.service", "ActiveState") in ("inactive", "failed"), seconds),
                        "the runner is still up")

    def waiting(self, behaviour="finish"):
        """An admission whose registration GitHub has yet to answer for."""
        REPLY.unlink()
        operator = self.admit(behaviour)
        self.assertTrue(eventually(self.issued, 30), "GitHub was never asked")
        self.assertEqual(show("ci-pilot.service", "ActiveState"), "active", "no runner waits for this registration")
        return operator

    def test_smoke(self):
        result = systemctl("start", "ci-pilot-smoke")
        self.assertEqual(result.returncode, 0, self.journal("-u", "ci-pilot-smoke"))
        self.assertIn("Runner isolation passed", self.journal("-u", "ci-pilot-smoke"))

    def test_a_job_runs_to_its_end(self):
        self.admitted("finish")
        self.assertEqual(self.issued(), 1)
        self.ends(15)
        self.assertEqual(show("ci-pilot.service", "Result"), "success")
        self.assertEqual(self.requests(), 4)

    def test_no_registration_without_a_working_runner(self):
        for unit, *settings in (
            ("ci-egress.service", "ExecStart=", "ExecStart=/run/current-system/sw/bin/false"),
            ("ci-egress.service", "ExecStart=", "ExecStart=/run/current-system/sw/bin/sleep infinity"),
            ("ci-pilot.service", "ProtectKernelTunables=yes"),
        ):
            with self.subTest(unit=unit, settings=settings):
                run = next(RUNS)
                self.override(unit, *settings)
                self.refused(self.admit("finish", run))
                self.assertEqual(self.issued(), 0, "GitHub was asked for a runner that cannot run")
                self.ends(5)
                # Nothing was spent, so the same dispatch works once repaired.
                self.reset()
                self.admitted("finish", run)
                self.ends(15)
            ISSUED.write_text("")
            self.reset()

    def test_one_of_two_admissions_wins(self):
        REPLY.unlink()
        both = [self.admit("hold"), self.admit("hold")]
        self.assertTrue(eventually(lambda: any(o.poll() is not None for o in both), 60), "both are still waiting")
        winner, loser = sorted(both, key=lambda o: o.poll() is not None)
        self.refused(loser)
        self.assertTrue(eventually(self.issued, 30), "GitHub was never asked")
        REPLY.touch()
        said = winner.communicate(timeout=60)[0]
        self.assertEqual(winner.returncode, 0, said)
        self.refused(self.admit())  # nor while the job runs
        self.assertEqual(self.issued(), 1)
        self.assertEqual(systemctl("stop", "ci-pilot").returncode, 0)
        self.assertEqual(self.requests(), 4)

    def test_a_lost_operator_frees_the_slot(self):
        operator = self.waiting()
        operator.kill()
        self.ends(5)
        run = int(ISSUED.read_text().split("-")[-1])
        REPLY.touch()
        self.refused(self.admit("finish", run))  # GitHub may have registered it
        self.assertEqual(self.issued(), 1)

    def test_a_lost_receiver_frees_the_slot(self):
        self.waiting()
        subprocess.run(["pkill", "-KILL", "-f", "bin/ci-receive"], check=True)
        self.ends(5)

    def test_a_silent_connection_frees_the_slot(self):
        self.waiting()
        ssh = [int(pid) for pid in output("pgrep", "-x", "ssh").split()]
        self.assertTrue(ssh)
        for pid in ssh:
            os.kill(pid, signal.SIGSTOP)
            self.addCleanup(os.kill, pid, signal.SIGKILL)
        self.ends(60)

    def test_a_stopped_listener_can_still_report(self):
        self.admitted("hold")
        self.assertTrue(eventually(lambda: self.requests() == 2), "the listener never opened its session")
        self.assertEqual(systemctl("stop", "ci-pilot").returncode, 0)
        self.assertEqual(self.requests(), 4, "the listener was cut off")
        self.assertEqual(show("ci-pilot.service", "Result"), "success")

    def test_the_time_limit_lets_the_listener_report(self):
        self.override("ci-pilot.service", "RuntimeMaxSec=5s")
        self.admitted("hold")
        self.ends(15)
        self.assertEqual(show("ci-pilot.service", "Result"), "timeout")
        self.assertEqual(self.requests(), 4, "the listener was cut off")

    def test_a_stop_does_not_wait_forever(self):
        self.override("ci-pilot.service", "TimeoutStopSec=3s")
        self.admitted("stuck")
        self.assertTrue(eventually(lambda: self.requests() == 2), "the listener never opened its session")
        start = time.monotonic()
        systemctl("stop", "ci-pilot")
        self.assertLess(time.monotonic() - start, 10)


if __name__ == "__main__":
    if sys.argv[1:2] == ["gh"]:
        print(json.dumps(gh(sys.argv[5])))
    else:
        unittest.main()
