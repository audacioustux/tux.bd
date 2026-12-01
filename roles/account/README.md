# Accounts for work

An account is an ordinary user of this machine for development work and agents.
Its files stay in its own ZFS datasets (its home and `/workspaces`), its tools
come from flakes and mise, and its servers run as itself. The machine stays
clean because the account cannot write anywhere else but temporary folders.

Declared in a node's `features.local.nix` under `tux.accounts.<login>`; see
`../../nodes/n1/features.local.nix.example`.

## What it can and cannot do

| | |
|---|---|
| Log in | with its keys only; no password |
| Become root | no: no sudo, no Docker group, not a trusted Nix user |
| Local servers | only those it runs itself: others on localhost often trust every local user |
| Memory | `memoryHigh` slows it down, `memoryMax` kills its programs, never the machine's |
| Other people's files | by permissions: `/home/*` is 0700, secrets are root's |
| The network | as any user of this machine, the home network included |

It shares the machine's kernel: a kernel bug that gives root would reach
everything here, backups' keys included. relay's jobs run in their own sandbox
inside the account.

## Change it

Limits apply on `nixos-rebuild switch`, without a restart. To try a limit first:

    sudo systemctl set-property --runtime user-1001.slice MemoryHigh=6G MemoryMax=7G

A new account: a uid of its own, its keys and its datasets. Datasets are created
when missing and never destroyed.
