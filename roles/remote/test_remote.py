"""python3 -m unittest -v test_remote   (from this folder; needs git and bash)

Both halves against a stand-in for ssh, with real processes: what is sent, the
queue, slots, endings, lost connections, and that nothing outlives a run."""

import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SERVE = HERE.parent.parent / "images/devbox/remote-serve.py"
HOOKS = SERVE.parent / "hooks"

SSH = r"""#!/usr/bin/env python3
import os, signal, sys, time
T = os.environ["RT"]
port = sys.argv[sys.argv.index("-p") + 1]
far = T + "/far" + ("" if port == "22" else port)  # another port, another machine
with open(far + ".tries", "a") as f:
    f.write(sys.argv[-1] + "\n")
if os.path.exists(T + "/down") or os.path.exists(far + ".down"):
    print("ssh: connect to host x port 1: Connection refused", file=sys.stderr); sys.exit(255)
if os.path.exists(far + ".drop") and "-M" not in sys.argv and sys.argv[-1] != "room":  # answers, then is gone
    open(far + ".down", "w").close()
    print("Connection closed by remote host", file=sys.stderr); sys.exit(255)
control = [a.partition("=")[2] for a in sys.argv if a.startswith("ControlPath=")][0]
if "-M" in sys.argv:
    open(control, "w").close(); time.sleep(3600)
for k in [k for k in os.environ if k.startswith("GIT_")]:
    del os.environ[k]
os.environ.update(HOME=far, SSH_ORIGINAL_COMMAND=sys.argv[-1])
with open(T + "/calls", "a") as f:
    f.write(f"{os.getpid()} {sys.argv[-1]}\n")
os.execv(sys.executable, [sys.executable, os.environ["SERVE"]])
"""


class Remote(unittest.TestCase):
    def setUp(self):
        self.t = Path(tempfile.mkdtemp(prefix="rt."))
        for d in ("bin", "far/.config/remote", "home", "repo/pkg", "cgroup", "scratch", "tmp", "shm"):
            (self.t / d).mkdir(parents=True)
        (self.t / "bin/ssh").write_text(SSH.replace("/usr/bin/env python3", sys.executable))
        (self.t / "bin/ssh").chmod(0o755)
        (self.t / "home/address").write_text("someone@x 22\n")
        (self.t / "home/demo.sh").write_text("echo prologue >&2\n")
        self.memory(20 << 30, 0)
        # Not inside a relay job, whatever runs the tests: its calls would take turns.
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("RELAY_")} | {
            "PATH": f"{self.t}/bin:{os.environ['PATH']}", "RT": str(self.t), "SERVE": str(SERVE), "REMOTE_HOME": str(self.t / "home"),
            "REMOTE_SCRATCH": str(self.t / "scratch"), "REMOTE_CGROUP": str(self.t / "cgroup"), "REMOTE_HOOKS": str(HOOKS),
            "REMOTE_TEMPS": f"{self.t}/tmp:{self.t}/shm",
            "REMOTE_GRACE": "10", "REMOTE_KEEP": "8", "REMOTE_RETRY": "8", "GIT_CONFIG_GLOBAL": "/dev/null",
            "REMOTE_STATE": str(self.t / "state"),
        }
        self.repo = self.t / "repo"
        self.git("init", "-q", "-b", "main", ".")
        for k, v in (("remote.origin.url", "https://x/Demo.git"), ("user.email", "t@t"), ("user.name", "t"), ("commit.gpgsign", "false")):
            self.git("config", k, v)
        (self.repo / ".gitignore").write_text("node_modules\nignored.txt\n.env\n")
        (self.repo / "a.txt").write_text("one\n")
        (self.repo / "pkg/p.txt").write_text("p\n")
        (self.repo / "with space.txt").write_text("odd\n")
        (self.repo / ".env.example").write_text("EXAMPLE=1\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "one")
        self.procs = []

    def tearDown(self):
        for p in self.procs:
            if p.poll() is None:
                p.kill()
            p.wait()
        mine = [int(line.split()[0]) for line in self.calls()] + self.marked()
        for pid in mine:
            try:
                if str(self.t) in Path(f"/proc/{pid}/environ").read_text():
                    os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        time.sleep(0.2)
        subprocess.run(["chmod", "-R", "u+w", str(self.t)])
        shutil.rmtree(self.t, ignore_errors=True)

    # -- helpers

    def git(self, *a):
        return subprocess.run(["git", *a], cwd=self.repo, check=True, capture_output=True, text=True, env=os.environ | {"GIT_CONFIG_GLOBAL": "/dev/null"}).stdout.strip()

    def memory(self, limit, anon, kills=0):
        (self.t / "cgroup/memory.max").write_text(f"{limit}\n")
        (self.t / "cgroup/memory.stat").write_text(f"anon {anon}\nshmem 0\nfile 99999999999\n")
        (self.t / "cgroup/memory.events").write_text(f"low 0\noom_kill {kills}\n")

    def slots(self, n):
        (self.t / "far/.config/remote/slots").write_text(f"{n}\n")

    def run_(self, *a, cwd=None, timeout=60):
        return subprocess.run([sys.executable, str(HERE / "remote.py"), *a], cwd=cwd or self.repo, env=self.env, capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)

    def start(self, *a, **kw):
        p = subprocess.Popen([sys.executable, str(HERE / "remote.py"), *a], cwd=self.repo, env=self.env | kw, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, stdin=subprocess.DEVNULL)
        self.procs.append(p)
        return p

    def calls(self):
        try:
            return (self.t / "calls").read_text().splitlines()
        except OSError:
            return []

    def marked(self):
        """Every live process of this test on the far side."""
        found = []
        for p in Path("/proc").iterdir():
            if p.name.isdigit():
                try:
                    if f"HOME={self.t}/far" in (p / "environ").read_text().split("\0"):
                        found.append(int(p.name))
                except OSError:
                    pass
        return found

    def sleeping(self, n):
        return subprocess.run(["pgrep", "-fx", f"sleep {n}"], capture_output=True).stdout.split()

    def until(self, what, seconds=30):
        end = time.monotonic() + seconds
        while not what():
            self.assertLess(time.monotonic(), end, "waited too long")
            time.sleep(0.05)

    def history(self):
        path = self.t / "far/.local/state/remote/history.jsonl"
        return [json.loads(x) for x in path.read_text().splitlines()] if path.exists() else []

    def is_running(self, n):
        return lambda: len(list((self.t / "far/.local/state/remote/active").iterdir())) == n if (self.t / "far/.local/state/remote/active").exists() else False

    # -- what is sent

    def test_files_output_and_code(self):
        (self.repo / "a.txt").write_text("one\ntwo\n")
        (self.repo / "ignored.txt").write_text("s")
        (self.repo / ".env").write_text("SECRET")
        r = self.run_("sh", "-c", "LC_ALL=C ls -A | tr '\\n' ' '; cat a.txt; echo to-err >&2; exit 7")
        self.assertEqual(r.returncode, 7, r.stderr)
        self.assertIn(".env.example .git .gitignore a.txt pkg with space.txt one\ntwo", r.stdout)
        self.assertNotIn(".env ", r.stdout)
        self.assertIn("prologue", r.stderr)
        self.assertIn("to-err", r.stderr)
        self.assertIn("+changes", r.stderr)
        self.assertEqual(self.git("diff", "--cached", "--name-only"), "")

    def test_exactly_the_commit(self):
        r = self.run_("--commit", "git", "rev-parse", "HEAD^{tree}")
        self.assertEqual(r.stdout.strip(), self.git("rev-parse", "HEAD^{tree}"), r.stderr)
        self.assertIn(self.git("rev-parse", "--short=12", "HEAD") + ")", r.stderr)
        (self.repo / "a.txt").write_text("changed")
        self.assertEqual(self.run_("--commit", "true").returncode, 2)

    def test_origin_main_and_merge_base(self):
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        (self.repo / "a.txt").write_text("later\n")
        self.git("commit", "-qam", "two")
        r = self.run_("sh", "-c", "git show origin/main:a.txt; git merge-base HEAD origin/main >/dev/null && echo has-base; git diff --name-only origin/main")
        self.assertEqual(r.stdout, "one\nhas-base\na.txt\n", r.stderr)

    def test_new_files_need_a_decision(self):
        (self.repo / "draft.txt").write_text("d")
        r = self.run_("true")
        self.assertEqual(r.returncode, 2)
        self.assertIn("draft.txt", r.stderr)
        self.assertEqual(self.run_("--untracked", "ls", "draft.txt").returncode, 0)
        self.assertNotEqual(self.run_("--tracked-only", "ls", "draft.txt").returncode, 0)

    def test_private_files_are_refused(self):
        for name in (".env.local", "pkg/server.pem", "pkg/id_ed25519"):
            (self.repo / name).write_text("x")
            self.git("add", "-f", name)
            r = self.run_("true")
            self.assertEqual(r.returncode, 2, name)
            self.assertIn(name, r.stderr)
            self.git("rm", "-qf", "--cached", name)
            (self.repo / name).unlink()
        self.assertEqual(self.calls(), [], "nothing may have been sent")

    def test_quoting(self):
        r = self.run_("printf", "%s|", "a b", "$HOME", "it's", "")
        self.assertEqual(r.stdout, "a b|$HOME|it's||", r.stderr)

    def test_a_read_only_clone(self):
        clone = self.t / "clone"
        subprocess.run(["git", "clone", "-q", str(self.repo), str(clone)], check=True)
        subprocess.run(["git", "-C", str(clone), "config", "remote.origin.url", "https://x/demo"], check=True)
        subprocess.run(["chmod", "-R", "a-w", str(clone / ".git")])
        self.assertEqual(self.run_("cat", "a.txt", cwd=clone).stdout, "one\n")

    def test_only_what_changed_is_sent_again(self):
        (self.repo / "big").write_bytes(os.urandom(300_000))
        self.git("add", "big")
        self.git("commit", "-qm", "big")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.run_("true")
        objects = self.t / "far/.local/state/remote/repo.git/objects"

        def size():
            return sum(f.stat().st_size for f in objects.rglob("*") if f.is_file())

        before = size()
        (self.repo / "a.txt").write_text("small change\n")
        self.assertEqual(self.run_("true").returncode, 0)
        self.assertLess(size() - before, 20_000)

    def test_packages_stay_and_the_rest_goes(self):
        self.run_("sh", "-c", "mkdir -p node_modules/x pkg/node_modules && touch node_modules/x/y pkg/node_modules/z junk ignored.txt; echo broken > a.txt")
        r = self.run_("sh", "-c", "ls node_modules pkg/node_modules; ls -A | tr '\\n' ' '; cat a.txt")
        self.assertIn("x\n\npkg/node_modules:\nz", r.stdout)
        self.assertNotIn("junk", r.stdout)
        self.assertTrue(r.stdout.endswith("one\n"), r.stdout)

    def test_packages_go_when_what_installed_them_changed(self):
        (self.repo / "bun.lock").write_text("one\n")
        self.git("add", "bun.lock")
        self.run_("sh", "-c", "mkdir -p node_modules/x pkg/node_modules")
        self.assertEqual(self.run_("ls", "node_modules").stdout, "x\n")
        (self.repo / "bun.lock").write_text("two\n")
        r = self.run_("sh", "-c", "ls -A . pkg")
        self.assertIn("bun.lock", r.stdout)
        self.assertNotIn("node_modules", r.stdout)

    def test_no_way_around_the_requests(self):
        def ask(text):
            env = self.env | {"HOME": str(self.t / "far"), "SSH_ORIGINAL_COMMAND": text}
            return subprocess.run([sys.executable, str(SERVE)], env=env, input=b"x" * 5, capture_output=True).returncode

        good = "run 0123456789abcdef demo " + "a" * 40 + " " + "b" * 40 + " 5 100 0 5 5 label"
        for bad in ("", "id", "bases; id", "bases ../x", "bases demo x", "status x", "run ../x", good.replace("demo", "../demo"), good.replace("label", "la bel"), good + "\nid", "attach x 0 0", "cancel ../../x"):
            self.assertEqual(ask(bad), 2, bad)
        self.assertEqual(ask(good), 2, "no such snapshot")
        self.run_("true")
        far = self.t / "far/.local/state/remote/repo.git"
        hook = subprocess.run([str(HOOKS / "pre-receive")], input=f"{'0' * 40} {'a' * 40} refs/heads/main\n", text=True, capture_output=True)
        self.assertEqual(hook.returncode, 1)
        hook = subprocess.run([str(HOOKS / "pre-receive")], input=f"{'a' * 40} {'0' * 40} refs/bases/1-{'a' * 40}\n", text=True, capture_output=True)
        self.assertEqual(hook.returncode, 1, "deleting")
        for ref, code in ((f"refs/bases/demo/1-{'a' * 40}", 0), (f"refs/bases/demo/x/1-{'a' * 40}", 1)):
            hook = subprocess.run([str(HOOKS / "pre-receive")], input=f"{'0' * 40} {'a' * 40} {ref}\n", text=True, capture_output=True)
            self.assertEqual(hook.returncode, code, ref)
        self.assertEqual(subprocess.run(["git", "-C", str(far), "for-each-ref", "refs/runs"], capture_output=True, text=True).stdout, "")

    def test_each_project_keeps_its_starting_points(self):
        self.run_("true")
        far = self.t / "far/.local/state/remote/repo.git"

        def bases(project):
            return subprocess.run(["git", "-C", str(far), "for-each-ref", "--format=%(refname)", f"refs/bases/{project}"], capture_output=True, text=True).stdout.split()

        mine = bases("demo")
        self.assertEqual(len(mine), 1)
        commit = subprocess.run(["git", "-C", str(far), "rev-parse", mine[0]], capture_output=True, text=True).stdout.strip()
        for n in range(12):  # another project's, all newer than ours
            subprocess.run(["git", "-C", str(far), "update-ref", f"refs/bases/other/9{n:09d}-{'c' * 40}", commit], check=True)
        (self.repo / "a.txt").write_text("changed\n")
        self.assertEqual(self.run_("true").returncode, 0)
        self.assertEqual(bases("demo"), mine)
        self.assertEqual(len(bases("other")), 8)

    # -- endings

    def test_time_limit(self):
        self.assertEqual(self.run_("-t", "1", "sleep", "901").returncode, 124)
        self.assertEqual(self.sleeping(901), [])

    def test_daemons_cannot_escape(self):
        r = self.run_("bash", "-c", "setsid sleep 902 >/dev/null 2>&1 & (cd / && env -i setsid setsid bash -c '(sleep 903 &) >/dev/null 2>&1 &'); sleep 0.5; echo out")
        self.assertEqual((r.returncode, r.stdout), (0, "out\n"), r.stderr)
        self.assertEqual(self.sleeping(902) + self.sleeping(903), [])

    def test_a_daemon_that_holds_the_output_open(self):
        began = time.monotonic()
        r = self.run_("bash", "-c", "setsid sleep 904 & echo out")
        self.assertEqual((r.returncode, r.stdout), (0, "out\n"))
        self.assertLess(time.monotonic() - began, 10)

    def test_read_only_leftovers_go(self):
        self.run_("sh", "-c", 'mkdir -p "$TMPDIR/ro/d" && touch "$TMPDIR/ro/d/f" && chmod -R a-w "$TMPDIR/ro"')
        self.until(lambda: not list((self.t / "scratch").iterdir()) + list((self.t / "far/.local/state/remote/runs").iterdir()))

    def test_a_run_over_what_it_declared_is_told(self):
        r = self.run_("-m", "30M", "bash", "-c", "x=$(head -c 60000000 /dev/zero | tr '\\0' x); sleep 5; echo ${#x}")
        self.assertIn("MORE than the 30 declared: say -m 1G", r.stderr)

    def test_the_scratch_folder_is_the_workers_alone_whatever_made_it_otherwise(self):
        # A run's TMPDIR is in it: a folder above it that anyone may write in, as
        # one made again in a new /tmp was found, fails checks of who may write there.
        (self.t / "scratch").chmod(0o777)
        r = self.run_("sh", "-c", 'stat -c %a "$(dirname "$TMPDIR")"')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), "700")

    def test_a_full_scratch_disk_is_one_runs_problem(self):
        (self.t / "scratch").chmod(0o500)  # nothing can be written there
        r = self.run_("true")
        self.assertEqual(r.returncode, 69, r.stderr)
        (self.t / "scratch").chmod(0o700)
        self.assertEqual(self.run_("echo", "fine").stdout, "fine\n")

    def test_a_signal_is_the_commands_own_end(self):
        self.assertEqual(self.run_("bash", "-c", "kill -9 $$").returncode, 137)

    def test_killed_for_memory(self):
        r = self.run_("sh", "-c", f"printf 'oom_kill 1\\n' > {self.t}/cgroup/memory.events; exit 1")
        self.assertEqual(r.returncode, 137)
        self.assertIn("killed for memory", r.stderr)

    def test_overlap_makes_a_memory_kill_suspect(self):
        self.slots(2)
        events = self.t / "cgroup/memory.events"
        a = self.start("-m", "1G", "sh", "-c", f"until grep -q 'kill 1' {events}; do sleep 0.1; done; exit 1")
        self.until(self.is_running(1))
        b = self.start("-m", "1G", "sh", "-c", f"sleep 1; printf 'oom_kill 1\\n' > {events}; exit 1")
        self.assertEqual(sorted((a.wait(30), b.wait(30))), [76, 76])

    def test_cancel_stops_at_once(self):
        p = self.start("sleep", "905")
        self.until(lambda: self.sleeping(905))
        p.terminate()
        self.assertEqual(p.wait(10), 130)
        self.until(lambda: not self.sleeping(905), 3)

    def test_a_killed_caller_ends_the_run_after_the_grace(self):
        p = self.start("sleep", "906")
        self.until(lambda: self.sleeping(906))
        p.kill()
        for line in self.calls():
            if " run " in line:
                os.kill(int(line.split()[0]), signal.SIGKILL)
        self.until(lambda: not self.sleeping(906), 25)
        self.until(lambda: [h["kind"] for h in self.history()] == ["abandoned"])

    def test_much_output_arrives_whole_and_is_bounded(self):
        r = self.run_("bash", "-c", "head -c 5000000 /dev/zero | tr '\\0' x; echo end")
        self.assertEqual((r.returncode, len(r.stdout)), (0, 5000004))
        r = self.run_("bash", "-c", "head -c 40000000 /dev/zero | tr '\\0' x")
        self.assertIn("the rest of this output was dropped", r.stdout)
        self.assertLess(len(r.stdout), 34_000_000)

    # -- connections

    def test_unreachable(self):
        (self.t / "down").touch()
        r = self.run_("true")
        self.assertEqual(r.returncode, 69)
        self.assertIn("nothing ran", r.stderr)

    def test_unreachable_for_a_moment(self):
        (self.t / "down").touch()
        p = self.start("echo", "fine", REMOTE_RETRY="20")
        time.sleep(2)
        (self.t / "down").unlink()
        out, err = p.communicate(timeout=40)
        self.assertEqual((p.returncode, out), (0, "fine\n"), err)

    def test_a_dropped_connection_loses_nothing(self):
        p = self.start("bash", "-c", "for i in 1 2 3 4 5 6 7 8; do echo line $i; echo err $i >&2; sleep 0.5; done; exit 5", REMOTE_RETRY="15", REMOTE_GRACE="20")
        for n in (1, 2):
            self.until(lambda n=n: len([c for c in self.calls() if " run " in c or " attach " in c]) >= n)
            time.sleep(0.9)
            os.kill(int([c for c in self.calls() if " run " in c or " attach " in c][-1].split()[0]), signal.SIGKILL)
        out, err = p.communicate(timeout=40)
        self.assertEqual(out, "".join(f"line {i}\n" for i in range(1, 9)))
        self.assertEqual([x for x in err.splitlines() if x.startswith("err")], [f"err {i}" for i in range(1, 9)])
        self.assertEqual(p.returncode, 5)
        self.assertEqual(len(self.history()), 1, "it ran once")

    def test_a_result_waits_for_its_caller(self):
        p = self.start("sh", "-c", "sleep 1; echo done; exit 3", REMOTE_RETRY="20")
        self.until(lambda: any(" run " in c for c in self.calls()))
        time.sleep(0.6)
        (self.t / "down").touch()
        os.kill(int([c for c in self.calls() if " run " in c][-1].split()[0]), signal.SIGKILL)
        time.sleep(2)
        (self.t / "down").unlink()
        out, err = p.communicate(timeout=40)
        self.assertEqual((p.returncode, out), (3, "done\n"), err)

    def test_the_machine_restarts(self):
        p = self.start("sleep", "907")
        self.until(lambda: self.sleeping(907))
        q = self.start("echo", "waited")
        self.until(lambda: "waiting: 1" in self.run_("--status").stdout)
        for pid in self.marked():
            os.kill(pid, signal.SIGKILL)
        for pid in self.sleeping(907):
            os.kill(int(pid), signal.SIGKILL)
        self.assertEqual(p.wait(30), 69, "it ran: what it did is not known")
        out, err = q.communicate(timeout=60)
        self.assertEqual((q.returncode, out), (0, "waited\n"), err)
        self.assertIn("sending it again", err)
        self.assertEqual(self.run_("echo", "works").stdout, "works\n", "nothing is left locked")

    # -- the queue and the slots

    def test_one_at_a_time_by_default(self):
        a = self.start("sh", "-c", "date +%s%N; sleep 1; date +%s%N")
        self.until(self.is_running(1))
        b = self.run_("date", "+%s%N")
        self.assertGreaterEqual(int(b.stdout), int(a.communicate()[0].split()[1]))
        self.assertIn("in the queue", b.stderr)

    def test_two_slots_run_side_by_side_apart(self):
        self.slots(2)
        a = self.start("sh", "-c", "echo $REMOTE_SLOT $PWD $TMPDIR; touch mine; sleep 2; ls")
        self.until(self.is_running(1))
        b = self.start("sh", "-c", "echo $REMOTE_SLOT $PWD $TMPDIR; sleep 0.5; ls")
        ra, rb = a.communicate(timeout=20)[0], b.communicate(timeout=20)[0]
        (sa, pa, ta), (sb, pb, tb) = ra.splitlines()[0].split(), rb.splitlines()[0].split()
        self.assertEqual({sa, sb}, {"0", "1"})
        self.assertNotEqual(pa, pb)
        self.assertNotEqual(ta, tb)
        self.assertTrue(pa.endswith("remote/demo") and pb.endswith("remote/demo.1"))
        self.assertIn("mine", ra)
        self.assertNotIn("mine", rb)
        self.assertEqual([h["beside"] for h in self.history()], [1, 1])

    def test_a_relay_jobs_calls_take_turns_and_other_jobs_do_not_wait(self):
        self.slots(3)
        a = self.start("sh", "-c", f"until [ -e {self.t}/go ]; do sleep 0.1; done; echo first", RELAY_PROJECT="p", RELAY_JOB="j1")
        self.until(self.is_running(1))
        b = self.start("sh", "-c", "echo second", RELAY_PROJECT="p", RELAY_JOB="j1")
        c = self.start("sh", "-c", "echo other", RELAY_PROJECT="p", RELAY_JOB="j2")
        self.assertEqual(c.communicate(timeout=20)[0], "other\n")
        self.assertIsNone(b.poll())
        (self.t / "go").touch()
        self.assertEqual(a.communicate(timeout=20)[0], "first\n")
        out, err = b.communicate(timeout=20)
        self.assertEqual(out, "second\n")
        self.assertIn("this one waits for it", err)

    def test_one_ending_leaves_the_other_alone(self):
        self.slots(2)
        a = self.start("sh", "-c", "sleep 4; echo survived")
        self.until(self.is_running(1))
        b = self.start("-t", "1", "bash", "-c", "setsid sleep 908 & sleep 908")
        self.assertEqual(b.wait(20), 124)
        self.assertEqual(a.communicate(timeout=20)[0], "survived\n")
        self.assertEqual(self.sleeping(908), [])

    def test_first_in_first_out(self):
        first = self.start("sh", "-c", f"until [ -e {self.t}/go ]; do sleep 0.1; done")
        self.until(self.is_running(1))
        log, others = self.t / "order", []
        for n in range(4):
            others.append(self.start("sh", "-c", f"echo {n} >> {log}"))
            self.until(lambda n=n: len(list((self.t / "far/.local/state/remote/queue").iterdir())) == n + 1)
        (self.t / "go").touch()
        for p in [first, *others]:
            self.assertEqual(p.wait(40), 0)
        self.assertEqual(log.read_text().split(), ["0", "1", "2", "3"])

    def test_small_ones_pass_a_big_one_within_its_reserve(self):
        self.slots(8)
        queue = self.t / "far/.local/state/remote/queue"
        self.start("-m", "10G", "sleep", "6")
        self.until(self.is_running(1))
        # 24G may be declared, so 15G waits; of the 16G there is, it leaves 1G to pass it
        big = self.start("-m", "15G", "sh", "-c", f"echo big >> {self.t}/order")
        self.until(lambda: len(list(queue.iterdir())) == 1)
        mid = self.start("-m", "2G", "sh", "-c", f"echo mid >> {self.t}/order")
        self.until(lambda: len(list(queue.iterdir())) == 2)
        self.assertEqual(self.run_("-m", "1G", "sh", "-c", f"echo small >> {self.t}/order; sleep 2").returncode, 0)
        self.assertEqual([p.wait(40) for p in (big, mid)], [0, 0])
        self.assertEqual((self.t / "order").read_text().split(), ["small", "big", "mid"])

    def test_nobody_passes_one_that_waits_to_be_alone(self):
        self.slots(8)
        queue = self.t / "far/.local/state/remote/queue"
        self.start("-m", "1G", "sleep", "3")
        self.until(self.is_running(1))
        alone = self.start("-x", "sh", "-c", f"echo alone >> {self.t}/order")
        self.until(lambda: len(list(queue.iterdir())) == 1)
        self.assertEqual(self.run_("-m", "1G", "sh", "-c", f"echo small >> {self.t}/order").returncode, 0)
        self.assertEqual(alone.wait(40), 0)
        self.assertEqual((self.t / "order").read_text().split(), ["alone", "small"])

    def test_waiting_has_an_end(self):
        self.start("sleep", "909")
        self.until(lambda: self.sleeping(909))
        r = self.run_("--wait", "1", "true")
        self.assertEqual(r.returncode, 75)

    def test_a_waiting_caller_that_leaves_loses_its_place(self):
        a = self.start("sleep", "3")
        self.until(self.is_running(1))
        b = self.start("sh", "-c", f"touch {self.t}/b-ran")
        queue = self.t / "far/.local/state/remote/queue"
        self.until(lambda: len(list(queue.iterdir())) == 1)
        b.terminate()
        self.assertEqual(b.wait(10), 130)
        self.until(lambda: not list(queue.iterdir()), 3)
        a.wait(20)
        self.assertFalse((self.t / "b-ran").exists())

    def test_memory_decides_before_slots(self):
        self.slots(8)
        self.start("-m", "10G", "sleep", "910")
        self.until(lambda: self.sleeping(910))
        # 16G to give out, so 24G may be declared: over-provisioned, by half
        self.assertEqual(self.run_("-m", "15G", "--wait", "1", "true").returncode, 75)
        self.assertEqual(self.run_("-m", "14G", "--wait", "5", "true").returncode, 0)
        r = self.run_("-m", "17G", "true")
        self.assertEqual(r.returncode, 2)

    def test_what_is_really_used_counts(self):
        self.slots(8)
        self.start("-m", "1G", "sleep", "911")
        self.until(lambda: self.sleeping(911))
        self.memory(20 << 30, 14 << 30)
        self.assertEqual(self.run_("-m", "4G", "--wait", "1", "true").returncode, 75)
        self.memory(20 << 30, 1 << 30)
        self.assertEqual(self.run_("-m", "4G", "--wait", "5", "true").returncode, 0)

    def test_alone(self):
        self.slots(4)
        a = self.start("sleep", "2")
        self.until(self.is_running(1))
        x = self.start("-x", "sh", "-c", "echo $REMOTE_SLOT; sleep 1")
        queue = self.t / "far/.local/state/remote/queue"
        self.until(lambda: len(list(queue.iterdir())) == 1)
        c = self.start("true")
        for p in (a, x, c):
            self.assertEqual(p.wait(30), 0)
        kinds = {h["exclusive"]: h["beside"] for h in self.history()}
        self.assertEqual(kinds[1], 0)

    def test_many_at_the_same_moment(self):
        self.slots(4)
        ps = [self.start("-m", "1G", "echo", str(n)) for n in range(6)]
        for n, p in enumerate(ps):
            out, err = p.communicate(timeout=60)
            self.assertEqual((p.returncode, out), (0, f"{n}\n"), err)

    def test_fewer_slots_drain(self):
        self.slots(2)
        a, b = self.start("sh", "-c", "sleep 2; echo a"), None
        self.until(self.is_running(1))
        b = self.start("sh", "-c", "sleep 2; echo b")
        self.until(self.is_running(2))
        self.slots(1)
        c = self.start("echo", "c")
        self.assertEqual([p.communicate(timeout=30)[0] for p in (a, b, c)], ["a\n", "b\n", "c\n"])

    def test_none_holds_what_waits_and_not_what_runs(self):
        a = self.start("sh", "-c", "sleep 2; echo a")
        self.until(self.is_running(1))
        self.slots(0)
        self.assertEqual(self.run_("--wait", "1", "true").returncode, 75)
        self.assertIn("slots 0 ", self.run_("--status").stdout)
        self.assertEqual(a.communicate(timeout=30)[0], "a\n")
        self.assertEqual(self.run_("--wait", "1", "true").returncode, 75)  # nothing runs, and still
        self.slots(1)
        self.assertEqual(self.run_("true").returncode, 0)

    def test_nonsense_in_the_slots_file_is_one(self):
        for text in ("", "many", "-3"):
            (self.t / "far/.config/remote/slots").write_text(text)
            self.assertEqual(self.run_("true").returncode, 0)
        self.slots(99)
        self.assertIn("slots 16 ", self.run_("--status").stdout)

    def test_status_and_history(self):
        busy = "i=0; while [ $i -lt 300000 ]; do i=$((i+1)); done"
        r = self.run_("-m", "2G", "sh", "-c", busy)
        self.assertRegex(r.stderr, r"\d+ s, [0-9.]+ s of CPU, \d+ MiB at most")
        (self.t / "cgroup/cpu.stat").write_text("usage_usec 5000\n")
        r = self.run_("--status")
        self.assertIn("waiting: 0", r.stdout)
        self.assertRegex(r.stdout, r"cpu 0.0 of \d+ cores, load [0-9.]+")
        self.assertRegex(r.stdout, r"exit 0 [0-9a-f]{12}: waited [0-9.]+ s, [0-9.]+ s in all, \d+ of 2048 MiB, cpu [0-9.]+ s \([0-9.]+ cores\), beside 0")

    def test_status_shows_what_a_run_uses_now(self):
        p = self.start("-m", "1G", "sh", "-c", "while :; do :; done")
        self.until(self.is_running(1))
        time.sleep(1)
        r = self.run_("--status")
        self.assertRegex(r.stdout, r"slot 0: [0-9a-f]{12}, 1024 MiB, \d+ s; now (0\.[3-9]|1\.[0-9]) cores, \d+ MiB")
        p.terminate()
        self.assertEqual(p.wait(10), 130)

    def test_a_broken_checkout_is_made_again(self):
        self.run_("true")
        (self.t / "far/remote/demo/.git/index").write_text("garbage")
        (self.t / "far/remote/demo/.git/HEAD").write_text("garbage")
        self.assertEqual(self.run_("cat", "a.txt").stdout, "one\n")

    def test_nothing_is_left(self):
        mine = lambda: {p for p in Path(tempfile.gettempdir()).glob("remote.*") if p.stat().st_uid == os.getuid()}
        before = mine()  # what callers killed on purpose by other tests left
        for _ in range(3):
            self.run_("sh", "-c", "sleep 0.1 & true")
        self.until(lambda: not list((self.t / "scratch").iterdir()) + list((self.t / "far/.local/state/remote/runs").iterdir()))
        self.until(lambda: self.marked() == [])
        state = self.t / "far/.local/state/remote"
        self.assertEqual(list((state / "queue").iterdir()) + [p for p in (state / "active").iterdir()], [])
        self.assertEqual(mine() - before, set())

    def test_shared_memory_of_a_killed_run_goes(self):
        # The way PostgreSQL makes one: nothing attached, and its maker killed at the run's end.
        make = f"{sys.executable} -c 'import ctypes, time; print(ctypes.CDLL(None).shmget(0, 64, 0o1600), flush=True); time.sleep(60)'"
        r = self.run_("sh", "-c", f"{make} & sleep 1")
        self.assertEqual(r.returncode, 0, r.stderr)
        segment = r.stdout.split()[0]
        self.assertGreaterEqual(int(segment), 0)
        self.assertNotIn(segment, [line.split()[1] for line in Path("/proc/sysvipc/shm").read_text().splitlines()[1:]])

    def test_files_left_outside_tmpdir_go_when_no_run_is_left(self):
        self.slots(2)
        tmp, shm = self.t / "tmp", self.t / "shm"
        old = "touch -d '2 minutes ago'"
        long = self.start("sh", "-c", f"mkdir -p $RT/tmp/dir/sub && echo x > $RT/tmp/dir/sub/f && echo x > $RT/shm/seg && {old} $RT/tmp/dir/sub/f $RT/tmp/dir/sub $RT/tmp/dir $RT/shm/seg; sleep 3")
        (tmp / "young").write_text("x")
        with open(tmp / "open", "w"):
            subprocess.run(["touch", "-d", "2 minutes ago", str(tmp / "open")], check=True)
            self.until(lambda: (shm / "seg").exists())
            self.assertEqual(self.run_("true").returncode, 0)
            time.sleep(1)
            self.assertTrue((shm / "seg").exists(), "a run is still going")
            self.assertEqual(long.wait(30), 0)
            self.until(lambda: not (shm / "seg").exists() and not (tmp / "dir").exists())
            self.assertEqual(sorted(p.name for p in tmp.iterdir()), ["open", "young"])
            self.assertTrue((self.t / "scratch").is_dir())

    # -- several machines

    def two_machines(self, first="one someone@x 22", second="two someone@x 2"):
        (self.t / "far2/.config/remote").mkdir(parents=True)
        (self.t / "home/address").write_text(f"{first}\n{second}\n")

    def test_a_run_goes_where_it_fits_now(self):
        self.two_machines()
        a = self.start("sh", "-c", "echo $HOME; sleep 3")
        self.until(lambda: any((self.t / "far/.local/state/remote/active").glob("*")))
        b = self.run_("sh", "-c", "echo $HOME")
        self.assertEqual((b.returncode, b.stdout.strip()), (0, str(self.t / "far2")), b.stderr)
        self.assertIn("remote: on two", b.stderr)
        out, err = a.communicate(timeout=30)
        self.assertEqual((a.returncode, out.strip()), (0, str(self.t / "far")), err)
        self.assertIn("remote: on one", err)

    def test_a_machine_that_does_not_answer_is_left_out(self):
        self.two_machines("two someone@x 2", "one someone@x 22")
        (self.t / "far2.down").touch()
        r = self.run_("sh", "-c", "echo $HOME")
        self.assertEqual((r.returncode, r.stdout.strip()), (0, str(self.t / "far")), r.stderr)
        s = self.run_("--status")
        self.assertEqual(s.returncode, 0, s.stderr)
        self.assertRegex(s.stdout, r"^== two\nnot reached\n== one\nslots 1 ")

    def asleep(self, name="two"):
        """`name` (on port 2) sleeps, and its wake script wakes it."""
        (self.t / "far2.down").touch()
        wake = self.t / "home/wake" / name
        wake.parent.mkdir(exist_ok=True)
        wake.write_text(f"#!/bin/sh\nrm {self.t}/far2.down\n")
        wake.chmod(0o755)

    def test_a_sleeping_machine_wakes_when_runs_queue_and_not_before(self):
        self.two_machines()
        self.asleep()
        self.env["REMOTE_WAKE_WAITING"] = "1"
        # The runs that hold the machine end when the test says, not after a time
        # a loaded machine may take just to start the next client.
        hold = f"until [ -e {self.t}/go ]; do sleep 0.1; done"
        a = self.start("sh", "-c", f"{hold}; echo a")
        self.until(self.is_running(1))
        b = self.start("echo", "b")
        self.until(lambda: "waiting: 1" in self.run_("--status").stdout)
        self.assertTrue((self.t / "far2.down").exists(), "woken for no queue")
        # A run that queues wakes the sleeping one; it waits where it was sent.
        c = self.start("echo", "c")
        self.until(lambda: not (self.t / "far2.down").exists())
        (self.t / "go").touch()
        out, err = c.communicate(timeout=60)
        self.assertIn("waking two", err)
        self.assertEqual((c.returncode, out), (0, "c\n"), err)
        self.assertEqual([p.communicate(timeout=30)[0] for p in (a, b)], ["a\n", "b\n"])
        (self.t / "go").unlink()
        d = self.start("sh", "-c", hold)
        self.until(self.is_running(1))
        e = self.run_("sh", "-c", "echo $HOME")
        self.assertEqual(e.stdout.strip(), str(self.t / "far2"), e.stderr)
        (self.t / "go").touch()
        d.communicate(timeout=30)

    def test_the_one_woken_longest_ago_wakes_and_one_that_never_comes_up_waits(self):
        (self.t / "far3/.config/remote").mkdir(parents=True)
        self.two_machines()
        (self.t / "home/address").write_text("one someone@x 22\ntwo someone@x 2\nthree someone@x 3\n")
        (self.t / "home/wake").mkdir()
        for name, port in (("two", 2), ("three", 3)):
            (self.t / f"far{port}.down").touch()
            wake = self.t / "home/wake" / name
            wake.write_text(f"#!/bin/sh\ntouch {self.t}/woke-{name}\n")  # and does not come up
            wake.chmod(0o755)
        self.env["REMOTE_WAKE_WAITING"] = "1"
        a = self.start("sh", "-c", "sleep 20; echo a")
        self.until(self.is_running(1))
        b = self.start("echo", "b")
        self.until(lambda: "waiting: 1" in self.run_("--status").stdout)
        c = self.start("echo", "c")
        self.until(lambda: (self.t / "woke-two").exists())
        # Five minutes on, two has not answered: three is woken, not two again.
        state = self.t / "state"
        def woken(name, times, ago):
            (state / f"woken-{name}").write_text(str(times))
            os.utime(state / f"woken-{name}", (time.time() - ago,) * 2)
        woken("two", 1, 400)
        d = self.start("echo", "d")
        self.until(lambda: (self.t / "woke-three").exists())
        # Two has failed three wakes in a row: though woken longest ago, it waits.
        (self.t / "woke-three").unlink()
        woken("two", 3, 500)
        woken("three", 1, 400)
        e = self.start("echo", "e")
        self.until(lambda: (self.t / "woke-three").exists())
        errors = [p.communicate(timeout=60)[1] for p in (a, b, c, d, e)]
        self.assertIn("waking two", errors[2])
        self.assertIn("waking three", errors[3])
        self.assertIn("waking three", errors[4])

    def test_with_nothing_else_answering_a_sleeping_one_is_woken_and_used(self):
        self.two_machines()
        self.asleep()
        (self.t / "far.down").touch()
        r = self.run_("sh", "-c", "echo $HOME")
        self.assertEqual((r.returncode, r.stdout.strip()), (0, str(self.t / "far2")), r.stderr)
        self.assertIn("waking two: nothing else answers", r.stderr)

    def test_a_sleeping_machine_alone_in_its_pool_is_woken_and_used(self):
        (self.t / "far2/.config/remote").mkdir(parents=True)
        (self.t / "home/address").write_text("two someone@x 2\n")
        self.asleep()
        r = self.run_("sh", "-c", "echo $HOME")
        self.assertEqual((r.returncode, r.stdout.strip()), (0, str(self.t / "far2")), r.stderr)
        self.assertIn("waking two: nothing else answers", r.stderr)

    def test_sends_take_turns_and_a_holder_that_dies_frees_its_turn(self):
        hold = ("import importlib.util as u, sys, time\n"
                "s = u.spec_from_file_location('client', sys.argv[1]); c = u.module_from_spec(s); s.loader.exec_module(c)\n"
                "with c.turn():\n    print('in', flush=True)\n    time.sleep(float(sys.argv[2]))\n")

        def client(seconds):
            p = subprocess.Popen([sys.executable, "-c", hold, str(HERE / "remote.py"), seconds], env=self.env | {"REMOTE_SENDS": "1"}, stdout=subprocess.PIPE, text=True)
            self.procs.append(p)
            return p

        first = client("60")
        self.assertEqual(first.stdout.readline(), "in\n")
        second = client("0")
        time.sleep(1.5)
        self.assertIsNone(second.poll(), "took a turn that was held")
        first.kill()
        self.assertEqual(second.communicate(timeout=10)[0], "in\n")

    def test_a_state_that_cannot_be_written_stops_no_run(self):
        """As in a sandbox whose home is read-only: the marks are skipped."""
        (self.t / "no-state").touch()
        self.env["REMOTE_STATE"] = str(self.t / "no-state/remote")
        self.two_machines()
        r = self.run_("true")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.asleep()
        (self.t / "far.down").touch()
        r = self.run_("sh", "-c", "echo $HOME")
        self.assertEqual((r.returncode, r.stdout.strip()), (0, str(self.t / "far2")), r.stderr)
        self.assertIn("waking two: nothing else answers", r.stderr)

    def test_a_machine_gone_before_the_files_arrive_leaves_the_run_to_another(self):
        self.two_machines()
        (self.t / "far.drop").touch()
        r = self.run_("sh", "-c", "echo $HOME")
        self.assertEqual((r.returncode, r.stdout.strip()), (0, str(self.t / "far2")), r.stderr)
        self.assertIn("sending it again", r.stderr)

    def lose_far(self):
        """The first machine goes for good, as a spot unit AWS stops."""
        (self.t / "far.down").touch()
        for pid in self.marked():
            os.kill(pid, signal.SIGKILL)
        for pid in self.sleeping(907):
            os.kill(int(pid), signal.SIGKILL)

    def test_a_spot_unit_taken_back_sends_what_waits_there_to_another(self):
        self.two_machines()
        (self.t / "far2.down").touch()  # so both go to the first
        a = self.start("sleep", "907", REMOTE_RETRY="3")
        self.until(lambda: self.sleeping(907))
        b = self.start("sh", "-c", "echo $HOME", REMOTE_RETRY="3")
        self.until(lambda: "waiting: 1" in self.run_("--status").stdout)
        self.slots(0)  # as reclaim.sh does on the unit
        (self.t / "far/.local/state/remote/reclaim").write_text("{}\n")
        time.sleep(1)
        self.lose_far()
        (self.t / "far2.down").unlink()
        out, err = b.communicate(timeout=60)
        self.assertEqual((b.returncode, out.strip()), (0, str(self.t / "far2")), err)
        self.assertIn("AWS is taking this machine back", err)
        self.assertIn("AWS took the machine back before it started; sending it again", err)
        self.assertEqual(a.wait(30), 69, "it ran: it is not sent again unasked")
        self.assertIn("AWS took the machine back (a spot stop); the command did not finish", a.stderr.read())

    def test_again_runs_a_command_cut_by_a_lost_machine_once_more_elsewhere(self):
        self.two_machines()
        (self.t / "far2.down").touch()
        far = self.t / "far"
        p = self.start("--again", "sh", "-c", f'echo $HOME; [ "$HOME" != {far} ] || exec sleep 907; echo end', REMOTE_RETRY="3")
        self.until(lambda: self.sleeping(907))
        time.sleep(1)  # its first line has come back
        (self.t / "far2.down").unlink()
        self.lose_far()
        out, err = p.communicate(timeout=60)
        self.assertEqual((p.returncode, out), (0, f"{far}\n{far}2\nend\n"), err)
        self.assertIn("--again: running it once more", err)

    def withdraw(self, id):
        return subprocess.run([str(self.t / "bin/ssh"), "-o", "ControlPath=" + str(self.t / "no-master"), "-p", "22", "x", f"withdraw {id}"],
                              env=self.env, capture_output=True, text=True, timeout=30).stdout.strip()

    def test_only_a_run_that_waits_is_taken_back(self):
        hold = f"until [ -e {self.t}/go ]; do sleep 0.1; done"
        a = self.start("sh", "-c", f"{hold}; echo a")
        self.until(self.is_running(1))
        b = self.start("echo", "b")
        queue = self.t / "far/.local/state/remote/queue"
        self.until(lambda: len(list(queue.iterdir())) == 1)
        waiting = next(queue.iterdir()).name.partition("-")[2]
        running = json.loads(next((self.t / "far/.local/state/remote/active").iterdir()).read_text())["id"]
        self.assertEqual(self.withdraw(running), "started")
        self.assertEqual(self.withdraw("0123456789abcdef"), "unknown")
        self.assertEqual(self.withdraw(waiting), "withdrawn")
        self.until(lambda: any(h["kind"] == "withdrawn" for h in self.history()))
        # Its caller, with nowhere else to go, sends it again and it runs in its turn.
        (self.t / "go").touch()
        self.assertEqual(a.communicate(timeout=30)[0], "a\n")
        out, err = b.communicate(timeout=60)
        self.assertEqual((b.returncode, out), (0, "b\n"), err)
        self.assertEqual([h["kind"] for h in self.history()].count("exit"), 2)

    def test_a_run_waiting_in_a_queue_moves_to_a_machine_that_has_room(self):
        self.two_machines()
        (self.t / "far2.down").touch()  # so both go to the first
        hold = f"until [ -e {self.t}/go ]; do sleep 0.1; done"
        a = self.start("sh", "-c", f"{hold}; echo $HOME", REMOTE_MOVE_EVERY="1")
        self.until(self.is_running(1))
        b = self.start("sh", "-c", "echo $HOME", REMOTE_MOVE_EVERY="1")
        self.until(lambda: "waiting: 1" in self.run_("--status").stdout)
        (self.t / "far2.down").unlink()  # room there now
        out, err = b.communicate(timeout=60)
        self.assertEqual((b.returncode, out.strip()), (0, str(self.t / "far2")), err)
        self.assertIn("two has room now; moving this there", err)
        self.assertIn("withdrawn", [h["kind"] for h in self.history()])
        self.assertFalse(a.poll(), "what runs stays where it runs")
        (self.t / "go").touch()
        out, err = a.communicate(timeout=30)
        self.assertEqual((a.returncode, out.strip()), (0, str(self.t / "far")), err)
        self.assertNotIn("moving", err)

    def test_a_run_that_waits_wakes_a_sleeping_machine_and_moves_there(self):
        self.two_machines()
        self.asleep()
        hold = f"until [ -e {self.t}/go ]; do sleep 0.1; done"
        a = self.start("sh", "-c", f"{hold}; echo $HOME")
        self.until(self.is_running(1))
        # Only one waits, so sending it woke nothing; waiting on, it wakes two and goes there.
        b = self.start("sh", "-c", "echo $HOME", REMOTE_MOVE_EVERY="1")
        out, err = b.communicate(timeout=60)
        self.assertEqual((b.returncode, out.strip()), (0, str(self.t / "far2")), err)
        self.assertIn("waking two: runs are waiting and there is no room", err)
        self.assertIn("two has room now; moving this there", err)
        (self.t / "go").touch()
        self.assertEqual(a.communicate(timeout=30)[0].strip(), str(self.t / "far"))

    def test_a_woken_machine_is_given_the_time_it_takes_to_start(self):
        (self.t / "far2/.config/remote").mkdir(parents=True)
        (self.t / "home/address").write_text("two someone@x 2\n")
        self.asleep()
        wake = self.t / "home/wake/two"
        wake.write_text(f"#!/bin/sh\n(sleep 12; rm {self.t}/far2.down) >/dev/null 2>&1 &\n")  # longer than REMOTE_RETRY
        began = time.monotonic()
        r = self.run_("sh", "-c", "echo $HOME", timeout=90)
        self.assertEqual((r.returncode, r.stdout.strip()), (0, str(self.t / "far2")), r.stderr)
        self.assertGreater(time.monotonic() - began, 12)

    def test_a_unit_whose_wakes_failed_says_so_and_when_it_is_woken_again(self):
        (self.t / "far2/.config/remote").mkdir(parents=True)
        (self.t / "home/address").write_text("two someone@x 2\n")
        self.asleep()
        state = self.t / "state"
        state.mkdir(exist_ok=True)
        (state / "woken-two").write_text("3")  # three wakes in a row, the last past WAKE_PAUSE
        os.utime(state / "woken-two", (time.time() - 400,) * 2)
        r = self.run_("--wait", "1", "true", timeout=90)
        self.assertEqual(r.returncode, 69, r.stderr)
        self.assertIn("two is asleep and its last 3 wakes did not bring it up", r.stderr)
        self.assertIn("it is woken again after ", r.stderr)
        self.assertTrue((self.t / "far2.down").exists(), "it was not woken")

    def test_a_wake_that_fails_ends_the_wait_at_once(self):
        (self.t / "far2/.config/remote").mkdir(parents=True)
        (self.t / "home/address").write_text("two someone@x 2\n")
        self.asleep()
        wake = self.t / "home/wake/two"
        wake.write_text("#!/bin/sh\necho 'An error occurred (InsufficientInstanceCapacity)' >&2\nexit 254\n")
        began = time.monotonic()
        r = self.run_("true", timeout=90)
        self.assertEqual(r.returncode, 69, r.stderr)
        self.assertIn("two did not start: its wake ended 254", r.stderr)
        self.assertLess(time.monotonic() - began, 30)
        self.assertIn("InsufficientInstanceCapacity", (self.t / "state/wake.log").read_text())

    def test_with_room_the_machine_that_is_always_there_goes_first(self):
        self.two_machines("two someone@x 2", "one someone@x 22")
        wake = self.t / "home/wake/two"
        wake.parent.mkdir()
        wake.write_text("#!/bin/sh\n")
        wake.chmod(0o755)
        r = self.run_("sh", "-c", "echo $HOME")
        self.assertEqual(r.stdout.strip(), str(self.t / "far"), r.stderr)
        s = self.run_("--status")
        self.assertIn("== two\nslots 1 ", s.stdout)

    def test_a_sleeping_machine_is_not_asked_again_at_once(self):
        self.two_machines()
        self.asleep()
        tries = self.t / "far2.tries"
        self.assertEqual(self.run_("true").returncode, 0)
        self.assertTrue(tries.exists(), "asked at first")
        tries.unlink()
        self.assertEqual(self.run_("true").returncode, 0)
        self.assertFalse(tries.exists(), "not asked again so soon")
        self.assertIn("== two\nasleep", self.run_("--status").stdout)

    # -- the command line

    def test_help_and_mistakes(self):
        r = self.run_("--help")
        self.assertEqual(r.returncode, 0)
        self.assertIn("Exit codes", r.stdout)
        for bad in ([], ["--nope", "x"], ["-t", "0", "x"], ["-t"], ["-m", "4", "x"], ["--wait", "soon", "x"]):
            self.assertEqual(self.run_(*bad).returncode, 2, bad)


if __name__ == "__main__":
    unittest.main()
