"""python3 test_deploy.py   (Linux with nix, user namespaces and a systemd user session)

deploy.sh as root would run it on n9, in a namespace of its own. Real are Nix,
with an empty store for n9's, dev's systemd and services, and NixOS's own
planner for these. The system's half of a plan, GitHub and Orca are stand-ins."""

import hashlib
import http.server
import json
import os
import shutil
import subprocess
import sys
import threading
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REV = "a" * 40
W = Path("/tmp/w")  # the namespace's own /tmp
OLD, NEW, BIN = W / "old", W / "new", W / "bin"
NEXT, SWITCHED = Path("/run/n9-deploy/system"), Path("/run/switched")

FIXTURE = """
let
  pkgs = (builtins.getFlake "path:%s").inputs.nixpkgs.legacyPackages.${builtins.currentSystem};
  inherit (pkgs) lib;
  # Small enough to bring along how it is built.
  own = derivation { name = "own-tool"; system = builtins.currentSystem; builder = "/bin/sh"; args = [ "-c" "echo own > $out" ]; };
  # What n9 gets from the public cache, and what only our build has.
  system = pkgs.runCommand "nixos-system-n9-test" { } ''
    mkdir -p $out/bin
    echo ${own} ${pkgs.cacert} > $out/uses
    printf '#!%%s\\necho "would activate the configuration..."\\n' ${pkgs.runtimeShell} > $out/bin/switch-to-configuration
    chmod +x $out/bin/switch-to-configuration
  '';
in pkgs.writeText "n9-deploy-test.json" (builtins.toJSON {
  inherit own system;
  recipe = builtins.unsafeDiscardOutputDependency own.drvPath;
  public = pkgs.cacert;
  systemd = pkgs.systemd;
  dbus = pkgs.dbus;
  planner = "${pkgs.switch-to-configuration-ng}/bin/switch-to-configuration";
  bash = "${pkgs.bash}/bin/bash";
  path = lib.makeBinPath (with pkgs; [ bash coreutils curl gawk gnugrep gnused jq nix unzip util-linux zip zstd ]);
})
"""

STUBS = {
    # The system's manager. A unit's dependents are the lines of /run/deps/UNIT.
    "systemctl": """
case $1 in
  is-active) [[ $* != *user@1100* || ! -e /run/no-dev ]] ;;
  show) shift; for u; do [[ $u == -* ]] || cat "/run/deps/$u" 2>/dev/null || true; done ;;
esac""",
    "systemd-run": "touch /run/switched; [[ ! -e /run/on-switch ]] || . /run/on-switch",
    # Only root is mapped here, so dev is root too.
    "setpriv": 'while [[ $1 == --* ]]; do shift; done; exec "$@"',
    "journalctl": "", "mountpoint": "",
}


def run(*command, **options):
    return subprocess.run([str(part) for part in command], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **options)


def deploy(*args, **env):
    # As over SSH: bash reads the script from stdin, and so could its children.
    with (HERE / "deploy.sh").open() as text:
        result = run("bash", "-s", "--", *args, stdin=text, env={**os.environ, **env}, timeout=60)
    return result.returncode, result.stdout


def script(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"#!{FIX['bash']}\n{text}\n")
    path.chmod(0o755)


class Case(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        for name, text in STUBS.items():
            script(BIN / name, text)

    def setUp(self):
        SWITCHED.unlink(missing_ok=True)
        shutil.rmtree("/run/deps", ignore_errors=True)
        Path("/run/deps").mkdir()
        for name in ("no-dev", "on-switch"):
            Path("/run", name).unlink(missing_ok=True)


class Prebuilt(Case):
    """n9 only takes a finished system."""

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.files = W / "files"
        cls.files.mkdir()
        packed = run("bash", HERE / "pack-system.sh", FIX["system"], W / "packed")
        assert packed.returncode == 0, packed.stdout
        assert (W / "packed/own").read_text().split() == sorted([FIX["own"], FIX["system"]]), "public paths would be sent along"
        assert run("nix", "--extra-experimental-features", "nix-command", "copy", "--to", f"file://{W}/cache?compression=none",
                   *(W / "packed/public").read_text().split()).returncode == 0
        handler = type("Files", (http.server.SimpleHTTPRequestHandler,), {
            "__init__": lambda self, *a: http.server.SimpleHTTPRequestHandler.__init__(self, *a, directory=str(cls.files)),
            "log_message": lambda *a: None})
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def setUp(self):
        super().setUp()
        Path("/run/no-dev").touch()  # what the guard does is for Sessions
        NEXT.unlink(missing_ok=True)
        self.store = W / "n9"
        run("chmod", "-R", "u+w", self.store)
        shutil.rmtree(self.store, ignore_errors=True)
        self.cache = f"file://{W}/cache"

    def nix(self):
        # This store could compile, as n9's can.
        return {"NIX_REMOTE": f"local?root={self.store}", "NIX_CONFIG": f"substituters = {self.cache}\nbuild-users-group =\n"
                "sandbox = false\nfilter-syscalls = false\nrequire-drop-supplementary-groups = false"}

    def valid(self, path):
        return subprocess.run(["nix-store", "--check-validity", path], env={**os.environ, **self.nix()}, stderr=subprocess.DEVNULL).returncode == 0

    def preview(self, change=lambda folder: None, system=None, digest=None):
        folder = W / "changed"
        shutil.rmtree(folder, ignore_errors=True)
        shutil.copytree(W / "packed", folder)
        change(folder)
        archive = self.files / "system.zip"
        archive.unlink(missing_ok=True)
        assert run("zip", "-q0", archive, *os.listdir(folder), cwd=folder).returncode == 0
        digest = digest or hashlib.sha256(archive.read_bytes()).hexdigest()
        return deploy("preview", system or FIX["system"], digest, f"http://127.0.0.1:{self.server.server_port}/system.zip", **self.nix())

    def refused(self, answer, *words):
        status, said = answer
        self.assertNotEqual(status, 0, said)
        for word in words:
            self.assertIn(word, said)
        self.assertFalse(os.path.lexists(NEXT), "it could be switched to")

    def test_a_finished_system_is_taken(self):
        status, said = self.preview()
        self.assertEqual(status, 0, said)
        self.assertEqual(os.readlink(NEXT), FIX["system"])
        self.assertTrue(self.valid(FIX["own"]) and self.valid(FIX["public"]))
        self.assertEqual(list(Path("/var/tmp").iterdir()), [])

    def test_a_path_the_cache_lacks_is_named(self):
        self.cache = f"file://{W}/empty"
        self.refused(self.preview(), "Refused", FIX["public"])

    @staticmethod
    def without_own(folder):
        exported = subprocess.run(["nix-store", "--export", FIX["system"]], stdout=subprocess.PIPE, check=True).stdout
        subprocess.run(["zstd", "-qf", "-o", folder / "own.nar.zst"], input=exported, check=True)

    def test_a_path_the_build_lacks_is_named(self):
        self.refused(self.preview(self.without_own), "Refused", FIX["own"])

    def test_a_missing_path_is_not_compiled(self):
        exported = subprocess.run(["nix-store", "--export", FIX["recipe"]], stdout=subprocess.PIPE, check=True).stdout
        subprocess.run(["nix-store", "--import"], input=exported, env={**os.environ, **self.nix()}, stdout=subprocess.DEVNULL, check=True)
        self.assertTrue(self.valid(FIX["recipe"]), "n9 would not know how to")
        self.refused(self.preview(self.without_own), "Refused", FIX["own"])
        self.assertFalse(self.valid(FIX["own"]), "it was compiled")
        # Asked to, this store does it, so the refusal is deploy.sh's doing.
        subprocess.run(["nix-store", "--realise", FIX["recipe"]], env={**os.environ, **self.nix()}, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, check=True)
        self.assertTrue(self.valid(FIX["own"]))

    def test_other_bytes_are_refused_unread(self):
        self.refused(self.preview(digest="0" * 64), "Refused")
        self.assertFalse(self.valid(FIX["own"]))

    def test_another_commits_system_is_refused(self):
        other = FIX["system"].replace("nixos-system-n9-test", "nixos-system-n9-other")
        self.refused(self.preview(system=other), "Refused", other)

    def test_a_list_of_other_things_is_refused(self):
        self.refused(self.preview(lambda folder: (folder / "public").write_text("--option\nsubstitute\n")), "Refused")


class Sessions(Case):
    """No deploy ends Orca, or the user manager it runs under."""

    home = Path("/tmp/.config/systemd/user")

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        units = OLD / "etc/systemd/user"
        units.mkdir(parents=True)
        Path("/etc/systemd").mkdir()
        Path("/etc/systemd/user").symlink_to(units)
        sleep = shutil.which("sleep")
        for name, text in {
            "dbus.socket": "[Socket]\nListenStream=%t/bus\n",
            "dbus.service": "[Unit]\nRequires=dbus.socket\n[Service]\nType=notify\n"
                            f"ExecStart={FIX['dbus']}/bin/dbus-daemon --config-file={FIX['dbus']}/share/dbus-1/session.conf "
                            "--address=systemd: --nofork --nopidfile --systemd-activation\n",
            "orca-n9.service": f"[Unit]\nRequires=helper.service\nAfter=helper.service\n[Service]\nExecStart={sleep} infinity\n",
            "helper.service": f"[Service]\nExecStart={sleep} infinity\n",
            "other.service": f"[Service]\nExecStart={sleep} infinity\n",
            "default.target": "[Unit]\nWants=dbus.socket orca-n9.service other.service\nAfter=dbus.socket\n",
        }.items():
            (units / name).write_text(text)
        (OLD / "sw").mkdir()
        (OLD / "sw/bin").mkdir()
        for folder in [f"{FIX['systemd']}/bin", *FIX["path"].split(":")]:
            for tool in Path(folder).iterdir():
                if not (OLD / "sw/bin" / tool.name).is_symlink():
                    (OLD / "sw/bin" / tool.name).symlink_to(tool)
        Path("/run/current-system").symlink_to(OLD)
        cls.manager = subprocess.Popen(
            [f"{FIX['systemd']}/lib/systemd/systemd", "--user", "--unit=default.target"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            env={"PATH": "/run/current-system/sw/bin", "XDG_RUNTIME_DIR": "/run/user/1100", "HOME": "/tmp",
                 "SYSTEMD_UNIT_PATH": f"{cls.home}:/etc/systemd/user:{FIX['systemd']}/example/systemd/user"})
        deadline = time.monotonic() + 20
        while cls.orca() == "0" and time.monotonic() < deadline:
            time.sleep(0.1)
        assert cls.orca() != "0", "the stand-in for Orca does not run"

    @classmethod
    def tearDownClass(cls):
        cls.manager.terminate()
        cls.manager.wait(20)

    @staticmethod
    def orca():
        return subprocess.run(["/run/current-system/sw/bin/systemctl", "--user", "show", "-P", "MainPID", "orca-n9"], text=True,
                              env={"XDG_RUNTIME_DIR": "/run/user/1100"}, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout.strip() or "0"

    def setUp(self):
        super().setUp()
        shutil.rmtree(NEW, ignore_errors=True)
        shutil.copytree(OLD / "etc", NEW / "etc")
        self.units = NEW / "etc/systemd/user"
        (NEW / "bin").mkdir()
        (NEW / "bin/.switch-to-configuration-wrapped").symlink_to(FIX["planner"])
        self.plan()
        previous = Path("/nix/var/nix/gcroots/n9-previous")
        previous.unlink(missing_ok=True)
        previous.symlink_to(NEW)
        self.before = self.orca()
        self.assertNotEqual(self.before, "0")

    def plan(self, *lines):
        """What the system's half would say."""
        script(NEW / "bin/switch-to-configuration",
               "[[ $1 != dry-activate ]] || cat >&2 <<'E'\nwould activate the configuration...\n" + "\n".join(lines) + "\nE")

    def add(self, unit, text):
        with (self.units / unit).open("a") as f:
            f.write(text + "\n")

    def tearDown(self):
        self.assertEqual(self.orca(), self.before, "only looking ended Orca")

    def refused(self, *words):
        # The rollback shows the plan too; both go through the same guard.
        status, said = deploy("rollback")
        self.assertNotEqual(status, 0, said)
        self.assertIn("Refused", said)
        for word in words:
            self.assertIn(word, said)
        NEXT.parent.mkdir(exist_ok=True)
        NEXT.unlink(missing_ok=True)
        NEXT.symlink_to(NEW)
        self.assertNotEqual(deploy("switch", NEW)[0], 0)
        self.assertFalse(SWITCHED.exists(), "it switched all the same")

    def goes_on(self, *words):
        status, said = deploy("rollback")
        self.assertEqual(status, 0, said)
        for word in words:
            self.assertIn(word, said)
        self.assertTrue(SWITCHED.exists())

    def test_a_deploy_without_changes_goes_on(self):
        self.goes_on()

    def test_a_changed_orca_is_refused(self):
        self.add("orca-n9.service", "Environment=NEW=1")
        self.refused("user units: orca-n9.service")

    def test_a_removed_orca_is_refused(self):
        (self.units / "orca-n9.service").unlink()
        self.refused("would stop the following user units: orca-n9.service")

    def test_a_change_orca_goes_down_with_is_refused(self):
        self.add("helper.service", "Environment=NEW=1")
        self.refused("user units: helper.service", "orca-n9.service")

    def test_orcas_own_unit_in_devs_home_is_left_alone(self):
        # So it is on n9. It wins over the system's, which may then change.
        reload = ["/run/current-system/sw/bin/systemctl", "--user", "daemon-reload"]
        env = {"XDG_RUNTIME_DIR": "/run/user/1100"}
        self.home.mkdir(parents=True)
        shutil.copy(OLD / "etc/systemd/user/orca-n9.service", self.home)
        try:
            subprocess.run(reload, env=env, check=True)
            self.add("orca-n9.service", "Environment=NEW=1")
            self.goes_on("orca-n9: still running")
            SWITCHED.unlink()
            self.add("helper.service", "Environment=NEW=1")  # it still needs this one
            self.refused("orca-n9.service")
        finally:
            shutil.rmtree(self.home)
            subprocess.run(reload, env=env, check=True)

    def test_a_change_that_waits_for_orcas_restart_is_shown(self):
        self.add("orca-n9.service", "Environment=NEW=1\nX-RestartIfChanged=false")
        self.goes_on("would NOT restart the following user units: orca-n9.service")

    def test_a_change_to_another_user_service_is_shown(self):
        self.add("other.service", "Environment=NEW=1")
        self.goes_on("user units: other.service")

    def test_the_user_manager_is_kept(self):
        for name in ("user@1100.service", "user-runtime-dir@1100.service"):
            for verb in ("stop", "restart"):
                with self.subTest(name=name, verb=verb):
                    self.plan(f"would {verb} the following units: cron.service, {name}, zfs.service")
                    self.refused(name)

    def test_a_unit_the_user_manager_goes_down_with_is_refused(self):
        self.plan("would restart the following units: base.service")
        self.goes_on()
        SWITCHED.unlink()
        Path("/run/deps/base.service").write_text("\nmiddle.service\n")
        Path("/run/deps/middle.service").write_text("user-1100.slice other.service\n")
        Path("/run/deps/user-1100.slice").write_text("user@1100.service\n")
        self.refused("user@1100.service")

    def test_an_end_to_lingering_is_refused(self):
        # As nixpkgs writes it. Without it dev's services end with dev's last login.
        unit, command = NEW / "etc/systemd/system/linger-users.service", W / "linger-users"
        unit.parent.mkdir()
        for users, refused in (("alloy dev nobody", True), ("alloy developer", False)):
            with self.subTest(users=users):
                script(command, f"declare -a lingeringUserNames=()\ndeclare -a nonLingeringUserNames=({users})")
                unit.write_text(f"[Service]\nExecStart={command}\n")
                self.refused("dev") if refused else self.goes_on()

    def test_other_protected_units_still_are(self):
        for name in ("n9-volume.service", "n9-omp.service", "n9-project-tickify.service", "nftables.service", "srv-n9.mount"):
            with self.subTest(name):
                self.plan(f"would stop the following units: {name}")
                self.refused(name)

    def test_a_planner_that_cannot_answer_is_refused(self):
        link = NEW / "bin/.switch-to-configuration-wrapped"
        for name, text in (("fails", "# would NOT restart\nexit 1"), ("is of an age that would act instead", "exit 0")):
            with self.subTest(name):
                script(W / "planner", text)
                link.unlink()
                link.symlink_to(W / "planner")
                self.refused("user services")

    def test_without_the_user_manager_there_is_nothing_to_lose(self):
        Path("/run/no-dev").touch()
        self.add("orca-n9.service", "Environment=NEW=1")
        self.goes_on()

    def test_a_switch_that_ended_orca_says_so(self):
        # Should all of this be wrong one day.
        Path("/run/on-switch").write_text(
            "env -i XDG_RUNTIME_DIR=/run/user/1100 /run/current-system/sw/bin/systemctl --user restart orca-n9\n")
        status, said = deploy("rollback")
        self.assertNotEqual(status, 0, said)
        self.assertIn("orca-n9: was restarted", said)
        self.before = self.orca()


class Found(Case):
    """Which build of GitHub's is taken for a commit."""

    def find(self, runs=None, artifacts=None):
        run_ = {"id": 5, "path": ".github/workflows/checks.yml", "event": "workflow_dispatch", "head_branch": "main", "head_sha": REV,
                "conclusion": "success", "repository": {"id": 1}, "head_repository": {"id": 1}}
        artifact = {"id": 7, "name": "n9-system", "expired": False, "digest": "sha256:" + "b" * 64, "created_at": "2026-12-31T10:00:00Z"}
        (W / "runs").write_text(json.dumps({"workflow_runs": [{**run_, **change} for change in (runs if runs is not None else [{}])]}))
        (W / "artifacts").write_text(json.dumps({"artifacts": [{**artifact, **change} for change in (artifacts if artifacts is not None else [{}])]}))
        script(BIN / "gh", f"case $* in 'auth token') echo secret-token ;; *'/runs?'*) cat {W}/runs ;; *runs/5/artifacts*) cat {W}/artifacts ;; *) exit 1 ;; esac")
        script(BIN / "curl", f'echo "$*" > {W}/curl-args; [[ $(cat) == *secret-token* && $* == */artifacts/7/zip ]] && printf https://signed.example/x')
        try:
            result = run("bash", HERE / "find-system.sh", REV)
        finally:
            (BIN / "gh").unlink()
            (BIN / "curl").unlink()
        return result.returncode, result.stdout

    def test_the_commits_own_build(self):
        self.assertEqual(self.find(), (0, "b" * 64 + " https://signed.example/x\n"))
        self.assertNotIn("secret-token", (W / "curl-args").read_text())

    def test_a_push_leaves_none(self):
        # Its run is no reason to overlook the one started by hand.
        self.assertEqual(self.find([{"id": 6, "event": "push"}, {}])[0], 0)
        status, said = self.find([{"event": "push"}])
        self.assertNotEqual(status, 0, said)
        self.assertIn("gh workflow run checks.yml --ref main\n", said)

    def test_the_latest_of_several(self):
        # After a re-run. n9 looks for the commit's own store path in it.
        older = {"id": 9, "created_at": "2026-12-30T10:00:00Z", "digest": "sha256:" + "c" * 64}
        for artifacts in ([{}, older], [older, {}], [older, {}, {"id": 11, "created_at": "2026-12-31T11:00:00Z", "expired": True}]):
            with self.subTest(artifacts=artifacts):
                self.assertEqual(self.find(None, artifacts), (0, "b" * 64 + " https://signed.example/x\n"))

    def test_no_other_build(self):
        for runs, artifacts in (
            ([], None), ([{"head_sha": "c" * 40}], None), ([{"conclusion": "failure"}], None), ([{"head_branch": "topic"}], None),
            ([{"event": "pull_request"}], None), ([{"path": ".github/workflows/other.yml"}], None), ([{"head_repository": {"id": 2}}], None),
            (None, []), (None, [{"expired": True}]), (None, [{"name": "other"}]), (None, [{"digest": None}]),
        ):
            with self.subTest(runs=runs, artifacts=artifacts):
                status, said = self.find(runs, artifacts)
                self.assertNotEqual(status, 0, said)
                self.assertIn(REV, said)


def namespace():
    """/run, /tmp, /etc and n9's system roots are empty and our own."""
    for path in ("/tmp", "/run", "/var/tmp", "/nix/var/nix/gcroots"):
        subprocess.run([FIX["path"].split(":")[-3] + "/mount", "-t", "tmpfs", "none", path], check=True)
    W.mkdir()
    Path("/tmp/etc").mkdir()
    subprocess.run([FIX["path"].split(":")[-3] + "/mount", "--bind", "/tmp/etc", "/etc"], check=True)
    Path("/etc/passwd").write_text("root:x:0:0::/tmp:/bin/sh\n")
    Path("/etc/group").write_text("root:x:0:\n")
    Path("/run/systemd/system").mkdir(parents=True)
    Path("/run/user/1100").mkdir(parents=True, mode=0o700)
    os.environ["PATH"] = f"{BIN}:{FIX['path']}"


if __name__ == "__main__":
    if "DEPLOY_FIXTURE" not in os.environ:
        built = subprocess.run(["nix", "build", "--impure", "--no-link", "--print-out-paths", "--expr", FIXTURE % HERE],
                               stdout=subprocess.PIPE, text=True, check=True).stdout.strip()
        os.environ["DEPLOY_FIXTURE"] = built
        # A user manager needs a control group that it may divide.
        os.execvp("systemd-run", ["systemd-run", "--user", "--scope", "--quiet", "-p", "Delegate=yes", "-p", "MemoryMax=1G", "--",
                                  "unshare", "--user", "--map-root-user", "--mount", "--pid", "--fork", "--mount-proc",
                                  sys.executable, "-B", __file__, *sys.argv[1:]])
    FIX = json.loads(Path(os.environ["DEPLOY_FIXTURE"]).read_text())
    namespace()
    unittest.main()
