"""python3 test_runner_filter.py   (needs nix and unprivileged user namespaces)

The filter exactly as the runner's unit gives it to bubblewrap, and a probe that
makes each system call in a sandbox with it and in one without."""

import subprocess
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
FIXTURE = """
let
  flake = builtins.getFlake "path:%s";
  system = flake.inputs.nixpkgs.lib.nixosSystem {
    modules = [ %s/runner.nix { nixpkgs.hostPlatform = builtins.currentSystem; } ];
  };
  inherit (system) config pkgs;
  probe = pkgs.runCommandCC "runner-filter-probe" { } ''
    $CC -Wall -Wextra -Werror -o $out ${pkgs.writeText "probe.c" ''%s''}
  '';
in pkgs.writeShellScript "runner-filter-test" ''
  sandbox() {
    ${pkgs.bubblewrap}/bin/bwrap --unshare-all --unshare-user --disable-userns --cap-drop ALL \\
      --ro-bind /nix/store /nix/store --proc /proc --dev /dev --tmpfs /tmp "$@" ${probe}
  }
  case $1 in
    with) sandbox --seccomp 9 9< ${config.systemd.services.ci-pilot.environment.filter} ;;
    without) sandbox ;;
  esac
''
"""
# Every call with arguments that the kernel would accept from a job, where there
# are any: only then is a refusal the filter's doing.
PROBE = r"""
#define _GNU_SOURCE
#include <errno.h>
#include <linux/io_uring.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

static void tell(const char *name, long result) {
    printf("%s %s\n", name, result < 0 ? strerrorname_np(errno) : "ok");
}
static void *nothing(void *arg) { return arg; }

int main(void) {
    struct io_uring_params params = { 0 };
    pthread_t thread;
    tell("io_uring_setup", syscall(SYS_io_uring_setup, 1, &params));
    tell("userfaultfd", syscall(SYS_userfaultfd, 1 /* UFFD_USER_MODE_ONLY */));
    tell("keyctl", syscall(SYS_keyctl, 0 /* KEYCTL_GET_KEYRING_ID */, -3, 1));
    tell("unshare", unshare(CLONE_NEWUSER));
    tell("mount", syscall(SYS_mount, "none", "/tmp", "tmpfs", 0, 0));
    tell("clone3", syscall(SYS_clone3, 0, 0));
    errno = pthread_create(&thread, 0, nothing, 0);
    tell("thread", errno ? -1 : pthread_join(thread, 0));
    pid_t child = fork();
    if (!child) _exit(0);
    tell("fork", child < 0 ? -1 : waitpid(child, 0, 0));
    return 0;
}
"""


class Filter(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        probe = PROBE.replace("''", "'''").replace("${", "''${")
        test = subprocess.run(["nix", "build", "--impure", "--no-link", "--print-out-paths", "--expr", FIXTURE % (HERE.parent, HERE, probe)],
                              stdout=subprocess.PIPE, text=True, check=True).stdout.strip()

        def told(how):
            said = subprocess.run([test, how], stdout=subprocess.PIPE, text=True, check=True).stdout
            return dict(line.split() for line in said.splitlines())

        cls.with_, cls.without = told("with"), told("without")

    def test_what_a_job_has_no_use_for_is_refused(self):
        refused = ("io_uring_setup", "userfaultfd", "keyctl", "unshare", "mount")
        self.assertEqual({name: self.with_[name] for name in refused}, dict.fromkeys(refused, "EPERM"))
        self.assertEqual(self.with_["clone3"], "ENOSYS")  # C libraries then use clone

    def test_the_refusals_are_the_filters(self):
        # The sandbox alone already refuses unshare and mount.
        self.assertNotIn("EPERM", (self.without["io_uring_setup"], self.without["userfaultfd"], self.without["keyctl"]))

    def test_what_a_job_needs_works(self):
        self.assertEqual((self.with_["thread"], self.with_["fork"]), ("ok", "ok"))


if __name__ == "__main__":
    unittest.main()
