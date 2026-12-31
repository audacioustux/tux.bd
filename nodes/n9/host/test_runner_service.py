"""What becomes of a job, a stop and a failure in n9's runner units.

runner-vm.nix runs this as root in its VM, and there also as GitHub. The
stand-in listener does what its registration names."""

import base64
import itertools
import json
import os
import re
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import unittest
from pathlib import Path

REPO, SHA, CHECK = "company/project", "a" * 40, 171
GITHUB = Path("/run/github")
ISSUED = GITHUB / "issued"  # a line for each registration it was asked for
EVENTS = GITHUB / "events"  # a line for each thing a listener told it
API = GITHUB / "api"  # where the VM's `gh` asks
REPLY = GITHUB / "reply"  # it answers a request for a registration once this exists
DOWN = GITHUB / "down"  # its names do not resolve while this exists
PUBLIC, RESOLVER = "203.0.113.10", "169.254.169.253"
UNITS = ["ci-pilot.service", "ci-pilot-smoke.service", "ci-egress.service", "ci-egress.socket", "ci-memory.service"]
INACTIVE = ("inactive", "failed")
RUNS = itertools.count(int(time.time()))  # none twice, also not in the next process


def github():
    """api.github.com:443 and the resolver, without TLS, and what `gh` asks."""
    for args in ("link set lo up", f"addr add {PUBLIC}/24 dev github0", "link set github0 up",
                 "route add default via 203.0.113.1", f"addr add {RESOLVER}/32 dev lo"):
        subprocess.run(["ip", *args.split()], check=True)
    GITHUB.mkdir(exist_ok=True)
    EVENTS.touch()
    lock = threading.Lock()

    def one(c):
        with c:
            c.settimeout(10)
            try:
                line = c.makefile("rb").readline(4096)
                if line.endswith(b"\n") and line[:1].isalpha():
                    with lock, EVENTS.open("ab") as f:
                        f.write(line)
                    c.sendall(b"ok\n")
            except OSError:
                pass

    def asked(c):
        with c, c.makefile("rwb") as f:
            path, behaviour = f.readline().decode().split()
            f.write(json.dumps(gh(path, behaviour, f.read())).encode())

    def serve(listener, answer):
        while True:
            threading.Thread(target=answer, args=(listener.accept()[0],), daemon=True).start()

    threading.Thread(target=serve, args=(socket.create_server((PUBLIC, 443)), one), daemon=True).start()
    api = socket.socket(socket.AF_UNIX)
    api.bind(str(API))
    api.listen()
    threading.Thread(target=serve, args=(api, asked), daemon=True).start()
    dns = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    dns.bind((RESOLVER, 53))
    while True:
        query, client = dns.recvfrom(512)
        if DOWN.exists():
            continue
        at = 12
        while query[at]:
            at += 1 + query[at]
        dns.sendto(query[:2] + struct.pack(">HHHHH", 0x8180, 1, 1, 0, 0) + query[12:at + 5]
                   + struct.pack(">HHHIH", 0xC00C, 1, 1, 0, 4) + socket.inet_aton(PUBLIC), client)


def gh(path, behaviour, body):
    group = "orgs/company/actions/runner-groups/8"
    repo = {"full_name": REPO, "id": 27, "private": True}
    if path == "orgs/company/actions/runners/generate-jitconfig":
        name = json.loads(body)["name"]
        with ISSUED.open("a") as f:
            f.write(name + "\n")
        while not REPLY.exists():
            time.sleep(0.05)
        run = int(name.split("-")[-1])
        return {"runner": {"id": 1000 + run, "name": name},
                "encoded_jit_config": registration(run, behaviour)}
    if path.startswith("repos/actions/runner/releases"):
        return [{"tag_name": "v" + os.environ["RUNNER_VERSION"], "published_at": "2026-12-16T14:41:58Z", "draft": False, "prerelease": False}]
    run = int((re.search(r"/runs/(\d+)", path) or [0, 0])[1])
    told = events(run)
    job = {"name": "arm", "status": "queued", "run_id": run, "run_attempt": 1, "head_sha": SHA, "labels": ["n9-project-pilot"],
           "check_run_url": f"https://api.github.com/repos/{REPO}/check-runs/{CHECK}", "runner_id": None}
    if (GITHUB / f"cancelled-{run}").exists():
        job["status"] = "completed"
    elif "job" in told:
        job |= {"runner_id": 1000 + run, "status": "completed" if "done" in told or "refused" in told else "in_progress"}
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


def events(run):
    """What the listener of this run told GitHub, in order, and with what."""
    rows = [line.split(None, 2) for line in EVENTS.read_text().splitlines()]
    return {row[0]: "".join(row[2:]) for row in rows if row[1] == str(run)}


def registration(run, behaviour):
    if behaviour == "real":
        return real_registration(run)
    return base64.b64encode(f"{behaviour} {REPO} 27 {run} {SHA} {CHECK}\n".encode()).decode()


def real_registration(run):
    """The three files GitHub sends, with a key made here for this test only."""
    der = subprocess.run("openssl genrsa 2048 2>/dev/null | openssl rsa -text -noout 2>/dev/null", shell=True,
                         stdout=subprocess.PIPE, text=True, check=True).stdout
    parts = {}
    for title, body in re.findall(r"^(\w+):((?:\n +[0-9a-f:]+)+)", der, re.M):
        parts[title] = bytes.fromhex(re.sub(r"[\s:]", "", body)).lstrip(b"\0")
    names = {"modulus": "modulus", "privateExponent": "d", "prime1": "p", "prime2": "q", "exponent1": "dp",
             "exponent2": "dq", "coefficient": "inverseQ"}
    key = {new: base64.b64encode(parts[old]).decode() for old, new in names.items()} | {"exponent": "AQAB"}
    files = {
        ".runner": {"agentId": 1000 + run, "agentName": f"n9-27-{run}", "poolId": 1, "poolName": "Default", "ephemeral": True,
                    "serverUrl": "https://pipelines.actions.githubusercontent.com/x/", "gitHubUrl": f"https://github.com/{REPO}",
                    "workFolder": "_work", "useV2Flow": True, "serverUrlV2": "https://broker.actions.githubusercontent.com/"},
        ".credentials": {"scheme": "OAuth", "data": {"clientId": "00000000-0000-0000-0000-000000000001", "requireFipsCryptography": "True",
                         "authorizationUrl": "https://token.actions.githubusercontent.com/x/"}},
        ".credentials_rsaparams": key,
    }
    return base64.b64encode(json.dumps({name: base64.b64encode(json.dumps(content).encode()).decode()
                                        for name, content in files.items()}).encode()).decode()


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


def ssh():
    """Whatever still carries a connection to n9."""
    return [int(pid) for pid in output("pgrep", "-f", "^ssh -F|open-tunnel|^[^ ]*socat - TCP:127.0.0.1:22").split()]


class Case(unittest.TestCase):
    def setUp(self):
        self.assertTrue(eventually(API.exists, 60), "the stand-in for GitHub is not up")
        ISSUED.write_text("")
        REPLY.touch()
        DOWN.unlink(missing_ok=True)
        self.overridden = False
        self.cursor = output("journalctl", "-n0", "--show-cursor").split("cursor: ")[1].strip()
        self.addCleanup(self.reset)

    def reset(self):
        """Lets a failed case not spoil the next."""
        REPLY.touch()
        DOWN.unlink(missing_ok=True)
        for unit in UNITS:
            systemctl("stop", unit)
        if self.overridden:
            subprocess.run("rm -rf /run/systemd/system/ci-*.d", shell=True)
            systemctl("daemon-reload")
            self.overridden = False
        systemctl("reset-failed")
        subprocess.run(["rm", "-rf", "/run/ci-input"])

    def tearDown(self):
        """Whatever happened, nothing is left of it."""
        for unit in UNITS:
            self.assertTrue(eventually(lambda: show(unit, "ActiveState") in INACTIVE, 25), f"{unit} is still up")
        for path in ("/run/ci-input/n9", "/run/credentials/ci-pilot.service", "/run/ci-egress/proxy.sock"):
            self.assertFalse(os.path.lexists(path), path)
        self.assertEqual(self.processes(), [])
        self.assertTrue(eventually(lambda: subprocess.run(["flock", "-n", "/run/ci-pilot.lock", "true"]).returncode == 0),
                        "the slot is still locked")
        # The first bytes of every registration made here.
        self.assertNotRegex(self.journal(), "|".join(registration(0, b)[:12] for b in ("finish", "hold", "stuck", "unseen")))

    def processes(self):
        """The broker's, and those of any transient user."""
        rows = [line.split(None, 1) for line in output("ps", "-eo", "uid=,args=").splitlines()]
        return [row for row in rows if int(row[0]) == 1198 or 61184 <= int(row[0]) <= 65519]

    def journal(self, *args):
        return output("journalctl", "--after-cursor", self.cursor, "-o", "cat", "--no-pager", *args)

    def override(self, unit, *settings):
        self.overridden = True
        drop_in = Path(f"/run/systemd/system/{unit}.d/test.conf")
        drop_in.parent.mkdir(parents=True, exist_ok=True)
        drop_in.write_text("[Service]\n" + "\n".join(settings) + "\n")
        systemctl("daemon-reload")

    def admit(self, behaviour="finish", run=None, **env):
        self.run_id = run or next(RUNS)
        operator = subprocess.Popen(
            [sys.executable, "-B", f"{os.environ['OPERATOR']}/roles/ci-runner/issue.py", REPO, "8", str(self.run_id), SHA, "--start"],
            env={**os.environ, "BEHAVIOUR": behaviour, **env}, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True)
        self.addCleanup(operator.stdout.close)
        self.addCleanup(operator.wait)
        self.addCleanup(operator.kill)
        return operator

    def said(self, operator, seconds=120):
        return operator.communicate(timeout=seconds)[0]

    def admitted(self, *args):
        operator = self.admit(*args)
        said = self.said(operator)
        self.assertEqual(operator.returncode, 0, said)
        return self.run_id

    def refused(self, operator, why=""):
        """Before anything was used up."""
        said = self.said(operator)
        self.assertEqual(operator.returncode, 1, said)
        if why:
            self.assertRegex(said, why)

    def uncertain(self, operator, seconds=120):
        """After GitHub may have a runner of that name."""
        said = self.said(operator, seconds)
        self.assertEqual(operator.returncode, 3, said)
        self.assertRegex(said, "(?i)uncertain")
        self.assertEqual(ssh(), [], "a connection outlived the operator's tool")

    def issued(self):
        return len(ISSUED.read_text().splitlines())

    def ends(self, seconds):
        self.assertTrue(eventually(lambda: show("ci-pilot.service", "ActiveState") in INACTIVE, seconds), "the runner is still up")

    def told(self, run=None):
        return events(run or self.run_id)

    def waiting(self, behaviour="finish"):
        """An admission whose registration GitHub has yet to answer for."""
        REPLY.unlink()
        operator = self.admit(behaviour)
        self.assertTrue(eventually(self.issued, 60), "GitHub was never asked")
        self.assertEqual(show("ci-pilot.service", "ActiveState"), "active", "no runner waits for this registration")
        return operator


class Service(Case):
    def test_smoke(self):
        result = systemctl("start", "ci-pilot-smoke")
        self.assertEqual(result.returncode, 0, self.journal("-u", "ci-pilot-smoke"))
        self.assertIn("Runner isolation passed", self.journal("-u", "ci-pilot-smoke"))

    def test_a_job_runs_to_its_end(self):
        self.admitted("finish")
        self.assertEqual(self.issued(), 1)
        self.ends(15)
        self.assertEqual(show("ci-pilot.service", "Result"), "success")
        self.assertEqual(list(self.told()), ["session", "job", "done", "closed"])

    # Before GitHub is asked: nothing is used up.

    def test_no_registration_without_a_working_runner(self):
        broken = ("ci-egress.service", "ExecStart=", "ExecStart=/run/current-system/sw/bin/false")
        hanging = ("ci-egress.service", "ExecStart=", "ExecStart=/run/current-system/sw/bin/sleep infinity")
        for name, settings, why in (
            ("a broken broker", broken, "broker"), ("a hanging broker", hanging, "broker"),
            ("GitHub out of reach", (), "GitHub cannot be reached"),
            ("masked settings", ("ci-pilot.service", "ProtectKernelTunables=yes"), "bwrap"),
            ("a masked log", ("ci-pilot.service", "ProtectKernelLogs=yes"), "bwrap"),
        ):
            with self.subTest(name):
                run = next(RUNS)
                if settings:
                    self.override(*settings)
                else:
                    DOWN.touch()
                self.refused(self.admit("finish", run), why)
                self.assertEqual(self.issued(), 0, "GitHub was asked for a runner that cannot run")
                self.ends(5)
                self.reset()
                if name == "a hanging broker":  # the same dispatch works once it is repaired
                    self.admitted("finish", run)
                    self.ends(15)
            ISSUED.write_text("")
            self.reset()

    def test_no_registration_on_a_full_or_busy_n9(self):
        says = Path("/run/n9-says")
        idle, full = "1.00 1.00 1.00 1/100 1\n", "MemAvailable: 33554432 kB\n"
        try:
            for file, text, why in (("loadavg", "12.50 3.00 1.00 9/100 1\n", "busy"), ("loadavg", "3.00 12.50 1.00 9/100 1\n", "busy"),
                                    ("meminfo", "MemAvailable: 20000000 kB\n", "memory")):
                with self.subTest(file=file, text=text):
                    (says / file).write_text(text)
                    self.refused(self.admit(), why)
                    (says / "loadavg").write_text(idle)
                    (says / "meminfo").write_text(full)
            with self.subTest("39 GB free"):
                subprocess.run(["mount", "-o", "remount,size=39000000000", "/srv/n9"], check=True)
                self.refused(self.admit(), "disk")
        finally:
            subprocess.run(["mount", "-o", "remount,size=60G", "/srv/n9"], check=True)
        self.assertEqual(self.issued(), 0)

    def test_no_registration_for_a_job_that_is_gone(self):
        run = next(RUNS)
        DOWN.touch()  # holds the runner's proof up, so that this comes first
        operator = self.admit("finish", run)
        self.assertTrue(eventually(lambda: show("ci-pilot.service", "ActiveState") == "active", 60), "no runner was started")
        (GITHUB / f"cancelled-{run}").touch()
        DOWN.unlink()
        self.refused(operator)
        self.assertEqual(self.issued(), 0)

    # One slot.

    def test_one_of_two_admissions_wins(self):
        REPLY.unlink()
        both = [self.admit("hold"), self.admit("hold")]
        self.assertTrue(eventually(lambda: any(o.poll() is not None for o in both), 60), "both are still waiting")
        winner, loser = sorted(both, key=lambda o: o.poll() is not None)
        self.refused(loser)
        self.assertTrue(eventually(self.issued, 60), "GitHub was never asked")
        REPLY.touch()
        said = self.said(winner)
        self.assertEqual(winner.returncode, 0, said)
        self.refused(self.admit(), "occupied")  # nor while the job runs
        self.assertEqual(self.issued(), 1)
        self.assertEqual(systemctl("stop", "ci-pilot").returncode, 0)

    def test_a_dispatch_is_admitted_once(self):
        run = self.admitted("finish")
        self.ends(15)
        EVENTS.write_text("")  # as if GitHub still had the job in its queue
        self.refused(self.admit("finish", run), "(?i)already attempted")
        # From another operator's machine, which has no claim of its own.
        self.refused(self.admit("finish", run, XDG_STATE_HOME="/run/another-operator"), "(?i)already attempted")
        self.assertEqual(self.issued(), 1)
        # After n9 was replaced, which had the other claim.
        subprocess.run(["rm", "-rf", "/run/ci-claims"], check=True)
        self.refused(self.admit("finish", run), "(?i)already attempted")
        self.assertEqual(self.issued(), 1)

    def test_not_beside_the_smoke_test(self):
        # Until this case stops it, however long the operator takes to arrive.
        self.override("ci-pilot-smoke.service", "TimeoutStartSec=infinity", "ExecStart=",
                      "ExecStart=/run/current-system/sw/bin/sleep infinity")
        systemctl("start", "--no-block", "ci-pilot-smoke")
        self.refused(self.admit(), "occupied")
        systemctl("stop", "ci-pilot-smoke")
        self.assertEqual(self.issued(), 0)

    # Once GitHub was asked: never "failed", never again, and nothing later.

    def test_a_lost_operator_frees_the_slot(self):
        operator = self.waiting()
        run = self.run_id
        operator.kill()
        self.ends(5)
        REPLY.touch()
        self.refused(self.admit("finish", run), "(?i)already attempted")
        self.assertEqual(self.issued(), 1)

    def test_a_lost_receiver_frees_the_slot(self):
        operator = self.waiting()
        subprocess.run(["pkill", "-KILL", "-f", "bin/ci-receive"], check=True)
        self.ends(25)
        REPLY.touch()
        self.uncertain(operator)
        self.assertEqual(self.told(), {})

    def test_a_receiver_lost_after_delivery_ends_the_runner(self):
        operator = self.admit("unseen")
        self.assertTrue(eventually(self.told, 60), "the listener never opened its session")
        subprocess.run(["pkill", "-KILL", "-f", "bin/ci-receive"], check=True)
        self.ends(25)
        self.uncertain(operator)
        self.assertEqual(list(self.told()), ["session", "closed"], "the listener was cut off")

    def test_a_frozen_connection_starts_nothing_later(self):
        # Where no runner waits for its registration, this fails in waiting().
        # The late delivery itself shows once issue.py ends only its script
        # and not the connection below it.
        operator = self.waiting()
        frozen = ssh()
        self.assertTrue(frozen)
        for pid in frozen:
            os.kill(pid, signal.SIGSTOP)
        REPLY.touch()
        # Not for its output: a connection left behind would hold that open
        # until n9's own minute is over, and hide what it can still deliver.
        self.assertEqual(operator.wait(120), 3)
        with self.subTest("nothing is left of the connection"):
            self.assertEqual(ssh(), [])
        for pid in frozen:  # were it still there, it would now deliver
            try:
                os.kill(pid, signal.SIGCONT)
            except ProcessLookupError:
                pass
        self.ends(65)
        time.sleep(3)
        self.assertIn(show("ci-pilot.service", "ActiveState"), INACTIVE)
        self.assertEqual(self.told(), {})
        self.assertRegex(self.said(operator), "(?i)uncertain")

    def test_a_silent_github_ends_the_wait(self):
        operator = self.waiting()
        self.uncertain(operator, 65)
        self.ends(5)

    def test_a_runner_github_never_sees_is_stopped(self):
        operator = self.admit("unseen")
        self.assertTrue(eventually(self.told, 60), "the listener never opened its session")
        start = time.monotonic()
        self.uncertain(operator)
        self.assertLess(time.monotonic() - start, 90)
        self.ends(1)
        self.assertEqual(list(self.told()), ["session", "closed"], "the listener was cut off")

    # The wrong job.

    def test_another_job_is_refused_before_it_runs(self):
        for field in ("GITHUB_REPOSITORY", "GITHUB_SHA", "GITHUB_REF", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT", "CI_CHECK_RUN_ID"):
            with self.subTest(field):
                self.admitted(f"wrong:{field}")
                self.ends(15)
                self.assertEqual(list(self.told()), ["session", "job", "refused", "closed"])

    # Ends.

    def test_a_stopped_listener_can_still_report(self):
        self.admitted("hold")
        self.assertTrue(eventually(lambda: "job" in self.told()), "the job never started")
        self.assertEqual(systemctl("stop", "ci-pilot").returncode, 0)
        self.assertEqual(list(self.told()), ["session", "job", "done", "closed"], "the listener was cut off")
        self.assertEqual(show("ci-pilot.service", "Result"), "success")

    def test_the_time_limit_lets_the_listener_report(self):
        self.override("ci-pilot.service", "RuntimeMaxSec=20s")
        self.admitted("hold")
        self.ends(30)
        self.assertEqual(show("ci-pilot.service", "Result"), "timeout")
        self.assertEqual(list(self.told()), ["session", "job", "done", "closed"], "the listener was cut off")

    def test_the_runner_ends_when_n9_gets_short_of_memory(self):
        # test_runner_memory.py has the amounts.
        says = Path("/run/n9-says/meminfo")
        self.admitted("hold")
        self.assertTrue(eventually(lambda: "job" in self.told()), "the job never started")
        try:
            says.write_text("MemAvailable: 12000000 kB\n")
            self.ends(15)
        finally:
            says.write_text("MemAvailable: 33554432 kB\n")
        self.assertEqual(list(self.told()), ["session", "job", "done", "closed"], "the listener was cut off")

    def test_a_stop_ends_in_20_seconds(self):
        # Everyone's disk is unmounted only after the runner has ended.
        self.admitted("stuck")
        self.assertTrue(eventually(lambda: "job" in self.told()), "the job never started")
        start = time.monotonic()
        try:
            systemctl("stop", "n9-volume")
            took = time.monotonic() - start
        finally:
            systemctl("start", "n9-volume")
        self.assertGreater(took, 15, "the listener was not given its time")
        self.assertLess(took, 25)

    # Limits.

    def test_a_job_cannot_leave_its_sandbox(self):
        settings = ("kernel/shmmax", "kernel/sysrq", "kernel/hostname", "user/max_user_namespaces")
        before = [Path("/proc/sys", name).read_text() for name in settings]
        self.admitted("escape")
        self.ends(60)
        self.assertEqual(self.told().get("done"), "")
        self.assertEqual([Path("/proc/sys", name).read_text() for name in settings], before)

    def test_other_users_do_not_see_the_registration(self):
        run = self.admitted("hold")
        seen = output("runuser", "-u", "neighbour", "--", "sh", "-c",
                      "ps -ef; systemctl show ci-pilot; systemctl show-environment; journalctl; cat /proc/*/environ; "
                      "ls -laR /run/ci-input /run/credentials; cat /run/ci-input/n9/* /run/credentials/ci-pilot.service/*; true")
        self.assertIn("ci-pilot", seen)
        self.assertNotIn(registration(run, "hold")[:12], seen)
        self.assertNotIn("Runner.Listener " + registration(run, "hold")[:12], output("ps", "-ef"))
        self.assertFalse(Path("/run/ci-input/n9").exists())
        systemctl("stop", "ci-pilot")

    def test_a_job_that_fills_its_disks(self):
        self.override("ci-pilot.service", "MemoryMax=400M", "Environment=work_size=67108864 tmp_size=67108864 shm_size=67108864")
        self.admitted("fill")
        self.ends(60)
        written = dict(item.split("=") for item in self.told().get("done", "").split())
        self.assertEqual(written.pop("/dev", None), "0", "a disk without a limit")
        self.assertEqual({path for path, size in written.items() if 0 < int(size) <= 67108864}, {"/work", "/tmp", "/dev/shm"}, written)

    def test_a_job_that_takes_all_memory(self):
        self.override("ci-pilot.service", "MemoryMax=200M")
        self.admitted("memory")
        self.ends(60)
        # Only the greedy step ends, so GitHub hears of it at once.
        self.assertEqual(self.told().get("done"), "", self.journal("-u", "ci-pilot"))
        self.assertEqual(show("n9-omp", "ActiveState"), "active")

    def test_a_job_that_starts_endless_processes(self):
        self.override("ci-pilot.service", "TasksMax=60")
        self.admitted("forks")
        cgroup = Path("/sys/fs/cgroup" + show("ci-pilot", "ControlGroup"))
        self.assertTrue(eventually(lambda: "max 0" not in (cgroup / "pids.events").read_text(), 8), "it never met its limit")
        self.assertLess(self.timed("true"), 2)
        self.ends(60)
        self.assertEqual(self.told().get("done"), "")

    def timed(self, *command):
        start = time.monotonic()
        subprocess.run(["systemd-run", "--quiet", "--wait", "--collect", *command], check=True)
        return time.monotonic() - start

    def test_other_work_comes_first(self):
        """Orca runs below user.slice, the coordinators below system.slice."""
        self.admitted("spin")
        for place in ("user", "system"):
            subprocess.run(["systemd-run", "--quiet", "--collect", f"--unit=busy-{place}", f"--slice={place}.slice", "sh", "-c",
                            "for i in 1 2 3 4; do while :; do :; done & done; wait"], check=True)
            self.addCleanup(systemctl, "stop", f"busy-{place}")

        def used(unit):
            return int(re.search(r"usage_usec (\d+)", Path("/sys/fs/cgroup" + show(unit, "ControlGroup"), "cpu.stat").read_text())[1])

        units = ("ci-pilot", "busy-user", "busy-system")
        before = [used(unit) for unit in units]
        time.sleep(5)
        runner, *others = [used(unit) - was for unit, was in zip(units, before)]
        for place in ("user", "system"):
            systemctl("stop", f"busy-{place}")
        self.assertLess(runner, 0.1 * min(others))
        self.ends(40)

    def test_a_job_cannot_push_other_logs_out(self):
        self.admitted("flood")
        self.ends(120)
        self.assertEqual(self.told().get("done"), "")
        self.assertLess(self.journal("-t", "ci_egress").count("\n"), 3500)

    # A deploy.

    def deploy(self, seconds=0):
        """deploy.sh with a system that does nothing for so long."""
        system = Path("/run/next-system")
        (system / "bin").mkdir(parents=True, exist_ok=True)
        switch = system / "bin/switch-to-configuration"
        switch.write_text("#!/bin/sh\nPATH=/run/current-system/sw/bin\n"
                          f"[ $1 != test ] || {{ touch /run/switched; sleep {seconds}; }}\n")
        switch.chmod(0o755)
        Path("/run/n9-deploy").mkdir(exist_ok=True)
        subprocess.run(["ln", "-sfn", system, "/run/n9-deploy/system"], check=True)
        Path("/run/switched").unlink(missing_ok=True)
        deploy = subprocess.Popen(["bash", f"{os.environ['OPERATOR']}/nodes/n9/deploy.sh", "switch", system], stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.addCleanup(deploy.stdout.close)
        self.addCleanup(deploy.wait)
        self.addCleanup(deploy.kill)
        return deploy

    def test_a_deploy_refuses_while_a_job_runs(self):
        self.admitted("hold")
        deploy = self.deploy()
        said = self.said(deploy, 30)
        self.assertNotEqual(deploy.returncode, 0, said)
        self.assertRegex(said, "Refused.*runner")
        self.assertFalse(Path("/run/switched").exists(), "it switched under a running job")
        self.assertEqual(show("ci-pilot.service", "ActiveState"), "active")
        systemctl("stop", "ci-pilot")
        deploy = self.deploy()
        self.said(deploy, 30)
        self.assertTrue(Path("/run/switched").exists(), "it never switches")

    def test_no_job_starts_during_a_deploy(self):
        deploy = self.deploy(30)
        self.addCleanup(systemctl, "stop", "n9-deploy")
        self.assertTrue(eventually(lambda: Path("/run/switched").exists()), "it never switched")
        deploy.kill()  # the connection may go; the deploy goes on
        self.refused(self.admit(), "(?i)deploy")
        self.assertEqual(self.issued(), 0)
        systemctl("stop", "n9-deploy")


class Real(Case):
    """GitHub's own listener, for what a stand-in cannot show."""

    def test_the_listener_starts_and_stops_under_the_filters(self):
        operator = self.admit("real")
        self.assertTrue(eventually(self.issued, 120), "the listener did not run under the filters")
        # It gets no session from a server without TLS, and keeps trying.
        self.uncertain(operator, 150)
        self.ends(1)
        self.assertEqual(show("ci-pilot.service", "Result"), "success", "the listener did not end by itself")


class Boot(Case):
    def test_nothing_starts_by_itself(self):
        for unit in UNITS:
            self.assertEqual(show(unit, "ActiveState"), "inactive", unit)
            self.assertEqual(show(unit, "ActiveEnterTimestampMonotonic"), "0", unit)


if __name__ == "__main__":
    if sys.argv[1:] == ["github"]:
        github()
    elif sys.argv[1:] == ["hold-on"]:  # leaves a job that will not stop
        case = Case()
        case.addCleanup = lambda *args: None
        ISSUED.write_text("")
        case.admitted("stuck")
        assert eventually(lambda: "job" in case.told()), "the job never started"
    else:
        unittest.main()
