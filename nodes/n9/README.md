# n9 · Stockholm OMP host

[Architecture and failure paths](../../docs/agent-platform/README.md) · [Worker and CI routing](../../docs/agent-platform/workflows.md)

One replaceable ARM64 Spot machine, one encrypted workspace disk. The client can leave; Zellij and OMP run on n9. A replacement opens the same saved console session, **not** the old processes. Reconcile interrupted work before issuing another command. This is a trusted development host, not a runner for arbitrary pull requests.

| Owner | Scope |
|---|---|
| `flake.nix`, `host/` | ARM64 OS, SSH, metadata firewall, disk verification, browser and console |
| `image.sh`, `image-data.sh` | A private AMI built from a reviewed commit, without a workspace or credentials |
| `deploy.sh` | Preview, apply or undo a reviewed commit on the running host |
| `find-system.sh`, `pack-system.sh` | The finished system that GitHub's ARM machines build of each commit on `main` |
| `network.tf`, `volume.tf`, `group.tf` | Private SSH, disk and attachment role, launch template and one Spot group |
| `backup.tf` | Daily workspace snapshots and a separate lifecycle service role |
| `n9.sh`, `provision.sh`, `access.sh` | Operator commands, AWS preflight and private SSH |
| `initialize.sh`, `profile/` | First format and first profile, never part of boot |

This is a **new host**, not an import of the Ubuntu pilot. Never use the pilot disk: its external deletion schedule is independent of OpenTofu. Never reuse the Mumbai [worker](../../roles/spot/README.md) state. The only optional shared resource is an existing EC2 Instance Connect Endpoint (EICE); n9 neither changes nor owns it.

## Before spending

Run `task n9:check` from the repository root with Nix flakes, OpenTofu, ShellCheck and Task. It evaluates the ARM system and runs provider-mocked plans. It does not build an AMI, launch EC2 or test the network. The operator also needs AWS CLI v2, OpenSSH, jq, Git and Bun.

The group starts at zero. At one, the Spot ceiling is $0.22/h ($163.68 for 744 hours), **not a bill cap**. Budget the 384 GiB gp3 disk even when stopped, a 64 GiB root while running, public IPv4 for outbound traffic, AMI snapshots, backups, transfer, tax and other AWS workloads against the shared $200/month. The image builder is separately billed On-Demand. The host has 32 cores with 256 or 128 GiB of memory, or 16 cores with 128 GiB: AWS chooses by spare capacity first, so a smaller one can start while a larger one is available. No automatic On-Demand fallback. One zone keeps the disk attachable but cannot survive a zone outage. No recovery time is guaranteed.

Use a trusted operator account. Keep the keys, endpoint IDs, account and state out of Git. These commands create **new** keys; do not overwrite existing ones.

```sh
export AWS_PROFILE=tickify
cfg=${XDG_CONFIG_HOME:-$HOME/.config}/tux.bd/n9
install -d -m 700 "$cfg"
aws sts get-caller-identity --query Account --output text
read -r -p 'Expected AWS account ID: ' account
printf '%s\n' "$account" > "$cfg/account"
ssh-keygen -t ed25519 -f "$cfg/admin" -C n9-admin
ssh-keygen -t ed25519 -f "$cfg/dev" -C n9-dev
```

Back up these keys and `${XDG_STATE_HOME:-$HOME/.local/state}/tux.bd/n9/` privately. Use one operator and one copy of this local state. With encrypted keys, unlock them in `ssh-agent` before running tasks. Do not copy operator AWS credentials to the host.

## Build and provision

1. Review and land the changes. From the clean `main` commit run `task n9:image` and confirm the revision. A temporary `m7g.large` with no inbound rules builds NixOS from GitHub and shuts down. The script requires the success marker before imaging. Keep the printed AMI ID. If the client dies, check for the printed builder and security group; the EXIT trap cannot run after a hard kill. Retain the last working AMI and snapshot for rollback.
2. Save the selected AMI and explicit power state. Check for an existing endpoint first. If sharing one, confirm its owner will retain it through pilot teardown. The wrapper requires an exclusive security group with TCP 22 egress to the exact default subnet CIDR or all IPv4. It does not broaden permissions. If none exists, omit `existing_endpoint` and OpenTofu creates a restricted one.

```sh
aws ec2 describe-instance-connect-endpoints --region eu-north-1 \
  --query 'InstanceConnectEndpoints[].[InstanceConnectEndpointId,SecurityGroupIds,State]'
read -r -p 'Reviewed AMI: ' ami
jq -n --arg ami "$ami" '{ami_id:$ami, running:false}' > "$cfg/host.tfvars.json"
# To reuse an endpoint, add this property to the object with the actual IDs:
# "existing_endpoint": {"id":"eice-…", "security_group_id":"sg-…"}
task n9:plan
task n9:apply
```

3. Inspect the plan before confirming. Expect new n9 resources only, **no replacements, no pilot or worker edits**. A stopped apply still creates billable storage. To start, change `running` to `true`, re-plan and apply. Wait for one in-service instance and the host key on the EC2 console. The first boot attaches the empty disk but cannot start the workspace. `task n9:ssh` opens a root recovery shell independently of that disk.
4. Check the disk ID against the apply output, then run `task n9:initialize` once. It requires the exact ID and refuses a mounted device, partitions or signatures. If interrupted after formatting, inspect the disk as root; never wipe it to make a retry pass.
5. Prepare a dedicated capped OmniRoute key at `$cfg/omni.tux.bd.key` (mode 0600). Review the local `~/.omp/agent/{config,models}.yml` and `~/.agents/skills` first. Run `task n9:profile` once. It installs the selected preferences and skills as `dev`, fixes the endpoint to `omni.tux.bd`, disables auto-update and personal browser use by default, and sets a $0.25 session guard, not a gateway spending limit. It does not transfer login databases, session history, project files or Git credentials. Choose project access and any optional delivery tooling separately.

## Workspace backups

Amazon Data Lifecycle Manager (DLM) starts a daily snapshot within an hour of 20:00 UTC and keeps the latest three, even when the host is stopped. Only the encrypted `n9-data` volume is in scope. Reserve that name for the live disk; don't give it to a restore. The snapshots inherit the disk's encryption and contain the entire profile, including credentials. Limit access accordingly. They are crash-consistent, not a database export or protection against loss of the account.

For an existing host, `task n9:plan` should add only the DLM policy, its IAM role and inline permissions. No new image or restart is needed. The operator needs `iam:PassRole` on `n9-workspace-backup`. The disk uses the AWS-managed `aws/ebs` key; verify key access separately if using a customer-managed key.

After `task n9:apply`, verify a completed encrypted snapshot after the first window and check regularly thereafter. An enabled policy alone is not evidence of a backup. Set `volume` to the workspace volume ID from the apply output:

```sh
aws ec2 describe-snapshots --region eu-north-1 --owner-ids self \
  --filters "Name=volume-id,Values=${volume:?}" Name=tag:aws:dlm:lifecycle-schedule-name,Values=n9-workspace-daily \
  --query 'reverse(sort_by(Snapshots,&StartTime))[].[StartTime,State,Encrypted,SnapshotId]' --output table
```

After the fourth successful run, check that rotation settles at three. If the newest backup is stale or the count keeps growing, check the volume tag, DLM policy status and IAM errors. Storage is billed for retained blocks and changes, not three full copies by default. A day of heavy test runs can change most of the disk. Manual snapshots aren't rotated. Removing the policy leaves stored snapshots billable.

Before moving unique work, restore a completed snapshot to a new encrypted volume in an isolated recovery host's zone. Mount only the disposable copy, allowing ext4 journal recovery, and verify known files. Never start the restored agents or attach the copy alongside the original. Remove the test volume after verification.

## Recover the Tickify coordinator

Use an image with the [project unit](host/workspace.nix) and the verified workspace disk. The profile installer does **not** create project checkouts or conversations. From `task n9:ssh`, check `systemctl is-active n9-volume` and `findmnt /srv/n9` before touching workspace files.

1. As `dev`, restore the dedicated `/workspaces/tickify-coordinator` checkout, including its private `.omp/rules/n9-coordinator.md`, and the matching `~/.omp/agent/sessions/-workspaces-tickify-coordinator/` directory. A Git clone alone omits both the local rules and the conversation. Stop if the transcript is missing or another process owns it.
2. Preserve `~/.config/n9/tickify.session`. If absent, copy the existing conversation UUID from the matching transcript filename (after `_`, before `.jsonl`). As `dev`, run the following in Bash. Never generate a new ID for recovery.

   ```bash
   set -eC
   umask 077
   mkdir -p ~/.config/n9
   read -rp 'Existing conversation UUID: ' id
   [[ $id =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]]
   test -s ~/.omp/agent/sessions/-workspaces-tickify-coordinator/*_"$id".jsonl
   printf '%s\n' "$id" > ~/.config/n9/tickify.session
   ```

3. If `zellij ls --short` as `dev` already lists `tickify`, attach with `task n9:tickify` from the laptop. The service skips a manually started session. Otherwise, as root run `systemctl start n9-project-tickify` and `systemctl is-active n9-project-tickify`. If skipped, check `journalctl -b -u n9-project-tickify` and the inputs above. Attach and confirm the conversation and checkout match before resuming work. Never replay a push or deploy without checking its destination.

## ARM runner pilot

The pilot is off by default. It runs one reviewed job, not pull requests or regular CI. A label is not an authorization. The GitHub group must select just the intended private repository. Use a separate group for each repository. If the group restricts workflows, allow its `runner-pilot.yml` on `main`. Review the workflow and the full commit on `main` before dispatching it. Do not allow automatic updates to replace the reviewed worker.

**The runner's version is ours to update.** GitHub gives a runner no jobs once a newer version has been out for 63 days, or sooner after a critical security update. `issue.py` compares the two at every run, warns from day 30 and refuses from day 55. To update, set the new `version` and an empty `hash` in `host/runner-version.json` and run this from the repository root. It names the right hash; enter it and run it again, and it writes `host/runner-deps.json` (about 1 GB of downloads):

```sh
$(nix-build --no-out-link -A fetch-deps -E '(builtins.getFlake "path:${toString ./nodes/n9}").inputs.nixpkgs.legacyPackages.${builtins.currentSystem}.callPackage ./nodes/n9/host/approved-runner.nix { }')
```

Read the release's changes to `src/Runner.Worker/JobRunner.cs`, where our check of the job is added. The `n9` job of the `checks` workflow then builds it on ARM and runs GitHub's tests with ours.

1. Run `task n9:check` and, on Linux with unprivileged user namespaces and a systemd user session, `task n9:check-runner`. The latter exercises the broker, address rules, listener, system call filter and memory watcher against a private test network. With KVM, `task n9:check-service` puts jobs, stops and failures through the real units in a virtual machine with a stand-in for GitHub; it takes about 20 minutes and 1 GB of memory. None of them registers a runner. After an approved host deployment, run `systemctl start ci-pilot-smoke` on n9 and inspect `journalctl -u ci-pilot-smoke`. This tests the isolated toolchain, not GitHub or the broker.
2. For an approved manual dispatch, from the operator checkout run `python3 roles/ci-runner/issue.py OWNER/REPO GROUP_ID RUN_ID FULL_SHA`. Check the proposed runner and the repository, run, commit and check IDs against the queued ARM job. Stop if anything differs. The dry run does not reserve the job or check host capacity.
3. **Only with approval to register**, repeat that command with `--start` once. n9 refuses with less than 40 GB free on `/srv/n9`, less than 24 GiB of memory available (34 on a host with 256) or a load of 12 or more. It then starts a runner, which must reach GitHub through its broker before GitHub is asked for a registration. The command succeeds once GitHub shows the job on this runner. The outcome of the job is in GitHub. The broker journal (`journalctl -t ci_egress`) records destination classes and outcomes, not URLs.
4. After a refusal nothing is used up: repair the cause and repeat the command. If it says the dispatch is used up, use a new one. After **`Uncertain`**, never repeat it, and do what it says: either n9 stops its runner within three minutes, or the job is already running and may go on for up to 15. Remove a leftover `n9-…` runner in GitHub and use a new approved dispatch. One Ctrl-C is enough; the command then takes up to a minute to end the runner and its connection. Never paste registration input into a terminal or ticket.

n9 stops the runner by itself once less than 12 GiB of memory is available, or 9% on a larger host, in three readings a second apart, so that `earlyoom` does not have to choose between it and an agent's build: `journalctl -u ci-memory`. To stop a job yourself, run `systemctl stop ci-pilot`. The runner has 20 seconds to report to GitHub, also at the 15-minute limit and at a shutdown; then everything of it is killed. Nothing starts it again. A deploy refuses while a job runs, and no job starts during a deploy.

**What holds a job.** It runs in a bubblewrap sandbox **on n9's own kernel, not in a virtual machine**.

- It holds against mistakes and ordinary misbehaviour. The job has a user, process list and files of its own, all gone when it ends. It sees nothing of `/srv/n9`, `dev`, Docker, Nix's daemon or n9's services. Its only network is the broker, to GitHub. It gets four CPUs that all other work comes before, 12 GB of memory including its disks, 512 processes and 15 minutes.
- It does not hold against a flaw in the Linux kernel. Code that uses one is on n9, with every project there. The system call filter makes that harder, not impossible.
- It does not keep data in. A job can send what it has out through GitHub, and can read its own runner's registration, as on any GitHub runner. That is worth nothing once the job has ended.

So it is for one reviewed job at a time, of a reviewed commit on `main`. It is **not** for pull requests, for code or dependencies that nobody here has reviewed, or for a job that is given a secret.

## Use and recovery

The profile keeps OmniRoute fallbacks only. It copies the operator's advisor settings but uses the reviewed `profile/WATCHDOG.yml`, not a personal watchdog. With the advisor enabled, the Engineering reviewer follows the advisor role, inspects the main session every five turns and has read-only tools. Check `/advisor status` for usage. A project can add its own watchdogs. Existing hosts need a separate settings update; don't rerun `profile`.

- `task n9:status` checks the mount, OMP, Chromium, services and terminal. `task n9:attach` joins the managed console. `task n9:tickify` joins the existing Tickify coordinator. For [browser access](../../docs/agent-platform/access.md), use `task n9:token` privately for the owner or `task n9:viewer-token` for read-only status. For an SSH-only fallback, keep `task n9:web` running and visit `http://127.0.0.1:8082/n9`. EICE closes tunnels after at most one hour. Reconnect then or after replacement.
- Use OMP's own headless browser for UI checks. `app: "relay"` requires a separately approved tunnel to loopback port 19222. The old iMac pilot grant does not apply. Processes that can reach a live relay can control signed-in tabs. Never expose relay, DevTools or Zellij Web publicly.
- Stop by draining work and setting `running` to `false` before plan/apply. The root is disposable. For a clean checkpoint, snapshot the detached data disk. A restored copy has the original identities and marker: keep it offline, rotate credentials and verify the source before rebinding it. Never force-detach or start two writers.
- To grow the workspace disk, raise `size` in `volume.tf`, apply, then run `resize2fs` on the `/srv/n9` device as root. Both steps work while the host runs. AWS cannot shrink a disk.
- For most host changes, land them on `main` and run `task n9:deploy`. It takes the finished system that the `checks` workflow built of that commit, once all of its checks have passed, compares it with the SHA-256 GitHub recorded, shows what would restart, `dev`'s own services included, and asks before applying. GitHub keeps that system for 14 days. If `main` hasn't changed for longer, `gh workflow run checks.yml --ref main` builds the same one again in about seven minutes. **Nothing is compiled on n9:** if a store path is missing, it is named and the deploy refused. So is a change that would stop agent sessions, Orca or the user manager it runs under, the workspace disk or the firewall. The operator needs `gh` access to this repository. Running agents keep their current OMP and Zellij until their session restarts. A stopped console or project unit may start again.
- `task n9:rollback` returns to the system that ran before the last deploy. It is refused if that system predates this command, because it would restart every session.
- A deploy lasts until the host restarts. A rebooted or replaced host starts from its image, so **run `task n9:deploy` again after either.** Build a new image for a kernel update, a refused change, or before a planned move.
- A deploy needs 10 GiB free on the system disk. Old builds stay there: as root, `nix-collect-garbage` removes those that nothing uses.
- Each session unit may use 40% of the memory. Above that the kernel ends one of its processes, normally a job. If it was OMP itself, the unit still shows as active: attach and look. When less than 6% of the host's memory is available, `earlyoom` ends a job and spares sessions and SSH where it can: `journalctl -u earlyoom`.
- For an image release, build a reviewed image and change `ami_id`. The launch template changes the **next** start only. To switch or roll back, first stop and verify the old attachment is gone, then select the tested AMI and start. Do not remove the data volume from configuration or bypass `prevent_destroy`.
- If a service is down, use `task n9:ssh` and `journalctl -b -u n9-volume -u n9-web -u n9-omp`. EC2 health alone does not detect an unusable workspace. Check the volume ID, ownership, marker and profile before restarting a unit. Reload rather than stop the firewall: stopping it also stops SSH and the workspace. If no host launches, inspect the group's activity history and compare current Spot prices to the ceiling.

Before accepting a real project, rehearse a replacement with disposable data: verify the same `/workspaces` file, session ID and dirty checkout return, no interrupted action repeats, metadata access as `dev` is denied, both browser viewports render, and no public listener is reachable. Time until useful work resumes, not just until EC2 reports healthy. Keep the previous host available for rollback until that drill passes.
