/* Prints the filter bubblewrap puts on the job: system calls that its unit
 * allows (runner.nix), and that nothing inside has a use for. Bubblewrap builds
 * the sandbox with most of them. The last two are ways into the kernel, which
 * the job shares with n9, that many of its flaws were found through.
 * test_runner_filter.py tries them. */
#include <errno.h>
#include <linux/sched.h>
#include <seccomp.h>
#include <unistd.h>

static const int refused[] = {
    SCMP_SYS(mount), SCMP_SYS(umount2), SCMP_SYS(pivot_root), SCMP_SYS(chroot),
    SCMP_SYS(open_tree), SCMP_SYS(move_mount), SCMP_SYS(fsopen), SCMP_SYS(fsmount),
    SCMP_SYS(fsconfig), SCMP_SYS(fspick), SCMP_SYS(mount_setattr),
    SCMP_SYS(unshare), SCMP_SYS(setns), SCMP_SYS(sethostname), SCMP_SYS(setdomainname),
    SCMP_SYS(add_key), SCMP_SYS(keyctl), SCMP_SYS(request_key),
    SCMP_SYS(io_uring_setup), SCMP_SYS(userfaultfd),
};
static const unsigned long namespaces[] = {
    CLONE_NEWUSER, CLONE_NEWNS, CLONE_NEWNET, CLONE_NEWPID,
    CLONE_NEWIPC, CLONE_NEWUTS, CLONE_NEWCGROUP,
};

int main(void) {
    scmp_filter_ctx filter = seccomp_init(SCMP_ACT_ALLOW);
    int failed = !filter;
    for (unsigned i = 0; i < sizeof refused / sizeof *refused; i++)
        failed |= seccomp_rule_add(filter, SCMP_ACT_ERRNO(EPERM), refused[i], 0);
    for (unsigned i = 0; i < sizeof namespaces / sizeof *namespaces; i++)
        failed |= seccomp_rule_add(filter, SCMP_ACT_ERRNO(EPERM), SCMP_SYS(clone), 1,
                                   SCMP_A0(SCMP_CMP_MASKED_EQ, namespaces[i], namespaces[i]));
    /* A filter cannot see this one's flags. Without it, C libraries use clone. */
    failed |= seccomp_rule_add(filter, SCMP_ACT_ERRNO(ENOSYS), SCMP_SYS(clone3), 0);
    return failed || seccomp_export_bpf(filter, STDOUT_FILENO);
}
