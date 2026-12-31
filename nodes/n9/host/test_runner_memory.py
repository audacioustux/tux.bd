"""python3 test_runner_memory.py   (needs nix, user namespaces and a systemd user session)

The runner ends when n9 gets short of memory, before earlyoom looks for a
process to end: it could take someone's build first. Real are systemd, the unit
that watches and how the runner's unit depends on it, as n9 has them. The runner
itself and what /proc/meminfo says are stand-ins."""

import json
import os
import subprocess
import sys
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
RUN = Path("/run/user/0")
MEMINFO = Path("/run/meminfo")
GIB = 1 << 20  # in KiB, as the kernel counts

FIXTURE = """
let
  n9 = (builtins.getFlake "path:%s").nixosConfigurations.n9.extendModules {
    modules = [ ({ lib, ... }: { nixpkgs.hostPlatform = lib.mkForce builtins.currentSystem; }) ];
  };
  inherit (n9) config pkgs;
  inherit (pkgs) lib;
in pkgs.writeText "runner-memory-test.json" (builtins.toJSON {
  watchers = lib.mapAttrs (_: unit: unit.unit) (lib.filterAttrs (name: _: name == "ci-memory.service") config.systemd.units);
  runner = removeAttrs config.systemd.services.ci-pilot.unitConfig [ "AssertPathExists" ];
  earlyoom = config.services.earlyoom.freeMemThreshold;
  systemd = pkgs.systemd;
  mount = "${pkgs.util-linux}/bin/mount";
  sleep = "${pkgs.coreutils}/bin/sleep";
})
"""


def memory(total, available):
    """In one write and always of one length, so that nobody reads half of it."""
    text = f"MemTotal:       {int(total * GIB):12d} kB\nMemFree:        {1:12d} kB\nMemAvailable:   {int(available * GIB):12d} kB\n"
    file = os.open(MEMINFO, os.O_WRONLY | os.O_CREAT)
    os.pwrite(file, text.encode(), 0)
    os.close(file)


def systemctl(*args):
    return subprocess.run([f"{FIX['systemd']}/bin/systemctl", "--user", *args], env={"XDG_RUNTIME_DIR": str(RUN)}, text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout.strip()


def state(unit):
    return systemctl("show", "-P", "ActiveState", unit)


def ended(unit, seconds):
    deadline = time.monotonic() + seconds
    while state(unit) not in ("inactive", "failed"):
        if time.monotonic() > deadline:
            return False
        time.sleep(0.1)
    return True


class Memory(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        units = Path("/run/units")
        units.mkdir()
        sleep = f"[Service]\nExecStart={FIX['sleep']} infinity\n"
        relations = "".join(f"{key}={value if isinstance(value, str) else ' '.join(value)}\n" for key, value in FIX["runner"].items())
        for name, text in {"ci-pilot.service": f"[Unit]\n{relations}{sleep}", "n9-volume.service": sleep, "ci-egress.service": sleep,
                           "ci-egress.socket": "[Socket]\nListenStream=%t/egress\n", "default.target": "[Unit]\n"}.items():
            (units / name).write_text(text)
        for name, folder in FIX["watchers"].items():
            (units / name).symlink_to(f"{folder}/{name}")
            (units / f"{name}.d").mkdir()
            (units / f"{name}.d/test.conf").write_text("[Service]\nDynamicUser=no\n")  # only root is mapped here
        cls.manager = subprocess.Popen(
            [f"{FIX['systemd']}/lib/systemd/systemd", "--user", "--unit=default.target"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            env={"XDG_RUNTIME_DIR": str(RUN), "HOME": "/run", "SYSTEMD_UNIT_PATH": f"{units}:{FIX['systemd']}/example/systemd/user"})
        deadline = time.monotonic() + 20
        while state("default.target") != "active":
            assert time.monotonic() < deadline, "systemd does not run"
            time.sleep(0.1)

    @classmethod
    def tearDownClass(cls):
        cls.manager.terminate()
        cls.manager.wait(20)

    def start(self, total=123, available=100):
        memory(total, available)
        said = systemctl("start", "ci-pilot")
        self.assertEqual(state("ci-pilot"), "active", said)

    def tearDown(self):
        systemctl("stop", "ci-pilot")
        self.assertTrue(ended("ci-memory", 5), "the watcher outlives the runner")
        systemctl("reset-failed")

    def test_the_runner_ends_below_the_reserve_and_not_before(self):
        # The sizes AWS may give n9: 16 cores with 128 GiB, 32 with 256.
        for total, enough, short in ((123, 12.5, 11.9), (248, 23, 22)):
            with self.subTest(total=total):
                self.start(total)
                memory(total, enough)
                time.sleep(3)
                self.assertEqual(state("ci-pilot"), "active", "it was stopped too early")
                memory(total, short)
                self.assertTrue(ended("ci-pilot", 8), "it goes on")
                self.assertEqual(systemctl("show", "-P", "Result", "ci-pilot"), "success", "it was not asked to stop")
                self.assertGreater(short, total * FIX["earlyoom"] / 100 + 4, "earlyoom would have acted by then")

    def test_a_short_dip_does_not_end_it(self):
        self.start()
        for _ in range(3):  # nor do several, with enough in between
            memory(123, 11.9)
            time.sleep(1.3)
            memory(123, 100)
            time.sleep(1.7)
            self.assertEqual(state("ci-pilot"), "active", "a dip of 1.3 seconds stopped it")

    def test_no_runner_without_its_watcher(self):
        self.start()
        systemctl("kill", "--signal=KILL", "ci-memory")
        self.assertTrue(ended("ci-pilot", 5), "it goes on unwatched")

    def test_it_ends_if_the_memory_cannot_be_read(self):
        self.start()
        file = os.open(MEMINFO, os.O_WRONLY)
        os.pwrite(file, b"X" * MEMINFO.stat().st_size, 0)
        os.close(file)
        self.assertTrue(ended("ci-pilot", 5), "it goes on unwatched")


if __name__ == "__main__":
    if "MEMORY_FIXTURE" not in os.environ:
        os.environ["MEMORY_FIXTURE"] = subprocess.run(
            ["nix", "build", "--impure", "--no-link", "--print-out-paths", "--expr", FIXTURE % HERE.parent],
            stdout=subprocess.PIPE, text=True, check=True).stdout.strip()
        # A user manager needs a control group that it may divide.
        os.execvp("systemd-run", ["systemd-run", "--user", "--scope", "--quiet", "-p", "Delegate=yes", "-p", "MemoryMax=1G", "--",
                                  "unshare", "--user", "--map-root-user", "--mount", "--pid", "--fork", "--mount-proc",
                                  sys.executable, "-B", __file__, *sys.argv[1:]])
    FIX = json.loads(Path(os.environ["MEMORY_FIXTURE"]).read_text())
    subprocess.run([FIX["mount"], "-t", "tmpfs", "none", "/run"], check=True)
    RUN.mkdir(parents=True, mode=0o700)
    Path("/run/systemd/system").mkdir(parents=True)  # or systemd won't start
    memory(123, 100)
    subprocess.run([FIX["mount"], "--bind", MEMINFO, "/proc/meminfo"], check=True)
    unittest.main()
