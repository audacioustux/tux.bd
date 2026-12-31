# tux.bd

The configuration of the owner's machines: a NixOS laptop, worker machines that
run heavy commands, and a development host in AWS. A **node** is a machine, a
**role** is what a machine does, and an **image** is what a container runs from.

**Merging here changes no machine.** Each node is updated by hand, as below.

## Where to look first

| You want to | Open |
| --- | --- |
| Use or recover the development host | [n9](nodes/n9/README.md), and [where OMP runs](docs/agent-platform/README.md) |
| Run a build or test on another machine | [`remote`](roles/remote/README.md), and [where checks run](docs/agent-platform/workflows.md) |
| Fix or update a worker | [Guest workers](roles/guest/README.md) for n4 to n6, [spot workers](roles/spot/README.md) for n7 and n8 |
| Change the laptop | [`configuration.nix`](nodes/n1/configuration.nix), and [its options](nodes/n1/features.local.nix.example) |
| Reach a machine by SSH | [Jumpbox](images/jumpbox/README.md). [Fabric](docs/fabric.md) records the tunnels as of November 2026 |
| See every command | `task --list`, from this folder |

## Nodes

| Node | Machine | Purpose |
| --- | --- | --- |
| [`n1`](nodes/n1/configuration.nix) | HP laptop, NixOS | Work accounts, a CI runner, Garage storage, tunnels and backups |
| [`n4`](nodes/n4/README.md) | MacBook, in Docker | Worker for `remote` |
| [`n5`](nodes/n5/README.md) | A second, borrowed Mac, in Docker | Worker for `remote` |
| [`n6`](nodes/n6/README.md) | Mac mini, in Docker | Small worker for `remote` |
| [`n7`, `n8`](roles/spot/README.md) | AWS Spot, Mumbai | Workers that start when runs wait and stop when idle. Defined in `roles/spot`, not `nodes/` |
| [`n9`](nodes/n9/README.md) | AWS Spot, Stockholm | Development host for OMP. Optional [single-job ARM pilot](nodes/n9/README.md#arm-runner-pilot), not a general CI pool |

`n3` in comments means the development environment on n1. Nothing here defines
an `n2`.

## Roles

| Role | Purpose | Used by |
| --- | --- | --- |
| [`account`](roles/account/README.md) | An ordinary user for development work | n1 |
| [`devbox`](roles/devbox/README.md) | A development virtual machine | n1, when declared in `features.local.nix` |
| [`dev-environment.nix`](roles/dev-environment.nix), [`dev-web`](roles/dev-web/default.nix) | Tools, and web access to development servers | `account` and `devbox` |
| [`ci-runner`](roles/ci-runner/default.nix) | GitHub Actions runner for the `nobinalo` organisation | n1 |
| [`tunnel`](roles/tunnel/default.nix) | Cloudflare tunnel connectors | n1; the iMac through `setup-ubuntu.sh` |
| [`backup-sender`](roles/backup-sender/default.nix) | Snapshots, and encrypted copies sent off the machine | n1 |
| [`backup-target`](roles/backup-target/setup-ubuntu.sh) | Receives those copies | The iMac |
| [`guest`](roles/guest/README.md) | A locked-down worker in containers | n4 to n8 |
| [`spot`](roles/spot/README.md) | The AWS machines around that worker | n7, n8 |
| [`remote`](roles/remote/README.md) | The client that sends a command to a worker | The development account on n1 |

## Images

[`images/flake.nix`](images/flake.nix) builds all three.

| Image | Purpose |
| --- | --- |
| [`devbox`](images/devbox/default.nix) | The worker's shell, SSH server and `remote-serve`, the only command `remote`'s key may run |
| [`proxy`](images/proxy/default.nix) | The worker's only way out, to public web addresses |
| [`jumpbox`](images/jumpbox/README.md) | The owner's SSH client, kept apart from the workers |

## Applying a change

Open a pull request and wait for [`checks`](.github/workflows/checks.yml). After
the merge, update the affected machine:

| Changed | Apply |
| --- | --- |
| n1, or a role it uses | On n1, in the administrator's checkout: `git pull`, `task n1:preview`, then `task n1:switch`. A changed devbox restarts |
| `guest`, or the worker's `devbox` or `proxy` image | Every worker, n4 to n8, by the rows below |
| n4 | On that Mac: `git pull && task n4:update`. It waits for running work |
| n5 | The same with `task n5:update`, in the shell [its README](nodes/n5/README.md) describes |
| n6 | Copy an archive over first, as [its README](nodes/n6/README.md) says, then `task n6:update` |
| n7, n8 | Follow [updates](roles/spot/README.md#how-it-holds-together) for n7 and [group machines](roles/spot/README.md#units-that-are-a-groups-machine) for n8 |
| n9 | Follow [build and provision](nodes/n9/README.md#build-and-provision): image, plan, then apply |
| `remote`'s client | No task installs it. The copy in use is `~/.local/bin/remote` of the account that runs it |

**On n1, saving a file in `~/tux.bd` commits it, and a daily timer pushes it.**
Edit in another clone unless you mean that.

Run the checks for what you touched: `task lint` for scripts, `task test` for
`remote`, `task spot:check`, `task n9:check`. No check evaluates n1, so
`task n1:preview` is its first test.

## Secrets

Never commit one. Machine-only settings go in `nodes/n1/*.local.nix`, which git
ignores; copy the `.example` beside each. Tokens live on the machine that uses
them.

[`POST-BOOT.md`](nodes/n1/POST-BOOT.md) sets up a new n1. Its sections 1 and 5
describe a backup service removed in November 2026; use
[`backup-sender`](roles/backup-sender/default.nix) instead.
