# Where commands and workflows run

**2026-12-20 UTC · Current configuration and proposed changes.** See the [agent platform architecture](README.md). No workloads have moved. n9 is a proposed EC2 development host, not a deployed runner. The observations below come from source, one installed client and its local settings, and a sample of application workflow definitions. They do not establish which machines are online, which runner groups GitHub permits, or which jobs actually ran.

## Two schedulers, different inputs

Keep `remote` for a developer or agent testing a repository snapshot, including uncommitted changes. Keep GitHub Actions for repository events, schedules, approvals and published results. A successful `remote` command does not satisfy a required GitHub check. Adding a machine to one pool does not enroll it in the other.

### `remote` today

The [client](../../roles/remote/remote.py) builds a temporary Git snapshot without changing the caller's index. `--commit` requires unchanged tracked files. For new, non-ignored files choose `--untracked` to include them in a working-tree run or `--tracked-only` to exclude them. Review the inputs: the private-filename filter is not a secret scanner.

The client sends the snapshot over SSH and prepends a caller-supplied project setup script to the command. The [worker](../../images/devbox/remote-serve.py) queues it, checks it out in a slot, runs it and cleans up its processes. Setup can provision per-slot databases and tools. Output and exit status return, not generated files. There is no local fallback.

**Installed client differs from source.** The inspected installation exports `REMOTE_HEAD` before setup: the caller's full commit ID if the snapshot tree equals `HEAD`, otherwise an empty value. The checked-in client does not set it. The worker's synthetic snapshot commit is not the caller's commit. Before reinstalling from source, inventory consumers and compare clean and changed trees with both clients. Reconcile this difference before any revision-bound remote verification; never credit a changed tree to a clean commit.

| Pool | Evidence and limits |
|---|---|
| Default on the inspected caller | [n4](../../nodes/n4/README.md), the office MacBook guest, plus wakeable AWS Spot workers n7 and n8. The older [role overview](../../roles/remote/README.md) mentions n5; neither n5 nor n6 appears in this default list. |
| Alternate `REMOTE_HOME` settings | Single-worker selections, a mixed n4/n8 pool, administrative selections and a project-specific n7 pool exist. A changed default will not redirect those callers. |
| Special capabilities | The [Spot role](../../roles/spot/README.md) defines a separate n7 BPF lane with network and kernel capabilities. It shares the unit's kernel and storage; a different lane is not a separate trust boundary. The [unit definitions](../../roles/spot/main.tf) select a group for n8, not n7. This is desired configuration, not a live AWS inventory. |

The client prefers an immediate fit, then a non-wakeable worker among immediate fits, using queue depth and free memory to break ties. If nothing fits it can queue, waking a sleeping worker when none answers or, by default, at least two jobs are already waiting. The worker admits by slots and memory (`-m`); smaller jobs may pass only while preserving room for the waiting job. `-x` requires the machine alone. Zero slots holds new starts without killing active jobs.

A waiting job can move after withdrawal under the worker's start lock. A lost job known not to have started can be resent within the wait budget. Once execution may have begun, loss is an unknown outcome; `--again` opts into one more attempt only for repeat-safe work. Treat refusal (2), loss (69), queue/setup failure (75) and suspected collateral memory failure (76) as **no verdict**. Record timeout (124), cancellation (130) and memory kill (137) separately from a test assertion. Inspect `remote --status` for each selected pool, not just the default.

## GitHub Actions: schedule by job, not repository

[This repository's checks](../../.github/workflows/checks.yml) use hosted Ubuntu for lint, tests and Spot configuration checks and hosted ARM64 for image builds. A separate application sample showed the following patterns. They are examples, not an organization-wide runner inventory or a proposed transfer of deployment rights to HP.

| Work | Observed scheduling | Proposed placement |
|---|---|---|
| PR and push checks, docs, security scans | Ref-scoped cancellation for superseded checks; small jobs can select a smaller pool. Security also runs weekly. | Hosted for public or untrusted code. Consider HP only for trusted, explicitly allowed workflows and inputs. |
| Builds, sharded suites and database services | Push, PR, nightly and manual runs. Hosted decision jobs; two self-hosted test shards by default, four on explicit hosted dispatch in the sample. | Benchmark trusted jobs on HP against hosted or disposable EC2. Verify service containers, memory, architecture and shard balance first. |
| Watches, reports, policy checks and backups | Completion events, manual dispatch and schedules ranging from quarter-hourly watches to daily checks. Some split collection from privileged publication. | Use reliable capacity for time-sensitive work; keep privileged publication and backup access separate from collection. |
| Environment promotion, infrastructure changes and operational queries | Branch or manual triggers, reusable branch gates and job dependencies, including green checks before promotion. Some groups deliberately do not cancel active runs. | Preserve protected runners, environment approvals, per-target serialization and scoped credentials. Never turn a delayed apply into a second concurrent apply. |

[GitHub routes by eligible group and matching labels](https://docs.github.com/en/actions/reference/runners/self-hosted-runners). An offline HP does not cause automatic hosted fallback: unmatched work can queue for 24 hours and then fail. For critical jobs choose reliable capacity up front. For repeat-safe checks provide an explicit alternate dispatch or another eligible runner; first reconcile the original run and cancel stale queued work. A runner selector is not authorization.

**Check who starts the job.** The inspected HP user timer list (`systemctl --user list-timers --all`, 2026-12-20 UTC) also included environment watches, branch-following, board sync, nightly checks and source-size reporting. Moving a runner does not move a trigger. Trace each timer to its service and destination. For essential schedules, test a hosted schedule or an independent cloud trigger in dry-run mode, disable the old trigger before enabling the new one and verify one run per intended interval with HP offline. On rollback disable the replacement and reconcile missed or already dispatched intervals before restarting the old schedule.

## Trust boundaries

- `remote` slots share a user and reusable state. Run only equally trusted, secret-free commands together. Limit execution callers to the forced-command key and tunnel access. Keep wake permission with the trusted operator, never in the agent account. Do not send credentials in setup scripts, arguments or snapshots. Reserve kernel-capable work for a dedicated unit with no unrelated tenants.
- The [HP/n1 runner role](../../roles/ci-runner/default.nix) specifies a runner group, persistent workspace and Docker group access. A rootful Docker socket grants effective host control. A separate Unix account or resource quota does not protect agent sessions, backups, other guests or registration credentials from such a job. Verify actual group allowlists and isolate host duties before widening access. Prefer short-lived registration over a reusable management token accessible to jobs.
- Keep personal GitHub, model, tunnel administration and AWS credentials off workflow runners. Grant job-specific permissions and short-lived cloud access only after the appropriate trust and environment checks. Do not expose protected caches, artifacts, networks or secrets to untrusted PRs. Use hosted or isolated single-job disposable machines and discard their state. Do not copy the HP Docker runner onto n9.

Authorize the exact revision, workflow definition, trigger, dependencies and setup scripts, not just the repository name. Bind cloud federation to the intended issuer, audience, repository and protected ref or environment. Check which job can actually request a token.

## Proposed transition and rollback

1. **Establish the baseline.** Inventory callers, overrides, setup scripts, forwards and credential renewal, plus each Actions job's event, reusable workflows, runner group, permissions, environment, dependencies and concurrency rules. Save the previous routing privately. Identify any laptop-only wake or tunnel dependency: a cloud worker reached only through HP still depends on HP.
2. **Prove a route without n4.** Pilot an explicit AWS-only pool from a caller independent of the laptops. Agree a minimum verdict rate and maximum time to verdict for representative repeated runs first; count lost runs as missing verdicts, including during reclamation. If unmet, retain an authorized alternate route. Check setup and capability requirements before changing defaults. Drain n4 by holding starts, account for queued jobs and let active jobs finish. Migrate pinned, mixed and administrative callers and project instructions as well as the default. If checks regress, restore the saved selections and prior slot count while the old route is still authorized.
3. **Retire only after the pilot passes.** Disable the n4 forward and its credential renewal, repeat the checks with the route unavailable, then retire the guest and connector and revoke only dedicated credentials. Preserve independent jumpbox access. Before revocation, rollback means re-enabling the old route; afterwards use the proven cloud route or obtain fresh authorization, not a saved secret.
4. **Pilot HP as optional workflow capacity.** Move one trusted, noncritical job at a time after isolating HP from agent and sensitive host duties. Keep the previous runner available. On failure restore the previous job selector, stop admitting new work to HP and drain it. Keep n7/n8 until n9 recovery, workload compatibility, cost and independent connectivity are proven; removing n4 does not require provisioning n9.

### Evidence required before accepting a move

For each candidate compare the same revision and inputs on both routes. Record the event, snapshot cleanliness, actual runner class and architecture, queue and execution times, peak resource use, cost, result and expected artifacts or checks. Keep identifying details private.

- Exercise a known pass and a deliberate failure, clean and changed snapshots, a cold install, parallel database shards and cleanup. Check native tools and container images on the target CPU; a successful ARM image build alone does not validate an application job.
- In an isolated pilot, interrupt a queued and a running command separately. Verify withdrawal versus unknown outcome, no silent local execution and no duplicate side effects. Test HP offline and n4 unreachable together; agents and required workflows must still progress on their intended routes.
- Confirm an untrusted event cannot select protected capacity or obtain credentials. Use a non-mutating rehearsal to check branch gates, approval, cancellation, publication and rollback. A green test shard alone is insufficient if the required check, artifact or downstream gate is missing.
