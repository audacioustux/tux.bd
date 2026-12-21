# Where checks run

[Back to n9](README.md) · [Remote command reference](../../roles/remote/README.md)

## A snapshot or a GitHub check?

```mermaid
flowchart TB
    accTitle: Developer commands and GitHub workflows have separate schedulers
    accDescr: A developer sends a Git snapshot through remote to a worker. GitHub Actions sends jobs to eligible runners. A worker exit status is not a GitHub check.
    work[Working tree] -->|snapshot| remote[remote client]
    remote -->|SSH| worker[Worker slot]
    worker -->|output and exit status| caller[Developer]
    event[Repository event] -->|trigger| actions[GitHub Actions]
    actions -->|group and labels| runner[Eligible runner]
    runner -->|job result| check[GitHub check]
```

Keep ordinary trusted builds with OMP on n9. Use `remote` for a different environment or extra capacity. A passing command cannot replace a required GitHub check. n9 is not a general-purpose CI runner.

## Before trusting a remote result

The [client](../../roles/remote/remote.py) snapshots without changing your index. The [worker](../../images/devbox/remote-serve.py) runs setup and the command in a slot. You get output and status, not generated files. There is no local fallback.

| Check | What matters |
| --- | --- |
| Inputs | `--commit` requires unchanged tracked files. Choose `--untracked` or `--tracked-only` deliberately. Inspect the snapshot and setup script for secrets. |
| Revision | On 2026-12-20 the installed client exported `REMOTE_HEAD` for a tree matching `HEAD` and an empty value otherwise. The checked-in client did not. Compare both on clean and dirty trees before relying on revision-bound checks. The worker’s synthetic commit is not the source revision. |
| Capacity | Check `remote --status` for each `REMOTE_HOME`. Slots and `-m` gate admission. `-x` needs the machine alone. Zero slots stops new starts without killing active jobs. |
| Lost connection | Confirm withdrawal or that execution never started. Otherwise the outcome is unknown. Use `--again` only for repeat-safe work. |
| [Exit status](../../roles/remote/remote.py#L26-L30) | Refusal (2), loss (69), setup or queue failure (75) and suspected collateral memory failure (76) give no verdict. Distinguish timeout (124), cancellation (130) and memory kill (137) from an assertion failure. |

## Which machines can run what?

The December 20 inventory covered one client and a sample of workflows, not a live fleet census. Its default pool included [n4](../../nodes/n4/README.md) and wakeable [n7 and n8](../../roles/spot/main.tf). Overrides included single workers, mixed pools and administrative routes. Changing the default misses those callers.

| Work | Placement and constraints |
| --- | --- |
| Trusted snapshot checks | Equally trusted, secret-free commands only. Slots reuse state under one user. Restrict SSH to the forced command. Keep wake credentials with the operator. Reserve kernel-capable work for its own host, not a separate lane on a shared kernel. |
| Public PRs and untrusted inputs | Hosted or isolated disposable runners. Don’t expose protected caches, credentials or internal networks. |
| Builds and database shards | [This repo](../../.github/workflows/checks.yml) uses hosted Ubuntu and ARM64. Before moving a job, test architecture, service containers, memory, artifacts and queue time. |
| Watches, reports and backups | Keep time-critical jobs on reliable capacity. Separate collection from privileged publication. Check who triggers each schedule. |
| Deploys and infrastructure | Preserve environment approvals, per-target serialization and short-lived permissions bound to the workflow and ref. Never retry an ambiguous apply. |

[Runner labels](https://docs.github.com/en/actions/reference/runners/self-hosted-runners) select capacity, not authority. If the HP laptop is offline, a job can queue for 24 hours and fail. It won’t automatically move to a hosted runner. The [HP runner role](../../roles/ci-runner/default.nix) has Docker access, which can confer host control. Don’t copy it onto n9.

## Proposed migration off n4

1. **Inventory callers.** Save pool overrides, forwards, setup, wake and renewal paths privately. Map Actions triggers, runner groups, approvals and permissions. The HP laptop also had user timers for watches, branch following and reports. Moving a runner doesn’t move a timer.
2. **Prove the alternate route.** Agree a minimum verdict rate and maximum wait. Compare identical inputs on both routes, including a deliberate failure, cold installs, parallel database shards and cleanup. Record queue time, memory, cost and artifacts. Test with HP and n4 offline together.
3. **Drain before switching.** Hold n4 starts and reconcile queued and running jobs separately. Move explicit callers too. Dry-run replacement schedules, disable the old trigger first, then verify one run per interval. Revert selectors and restore the old slot count on regression.
4. **Retire only after approval.** Disable the old forward and renewal, repeat the checks, then revoke only dedicated credentials. Preserve independent jumpbox access. After revocation use a proven route or fresh authorization, never a saved secret.

Before moving any privileged workflow, verify an untrusted event cannot select it. Rehearse cancellation, publication and rollback without making a real change. Test optional HP capacity one noncritical job at a time; keep the prior route available until it passes.
