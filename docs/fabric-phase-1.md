# Fabric phase 1: canonical tunnel names (guide for an agent with Chrome)

Context: `docs/fabric.md` in this repository (github.com/audacioustux/tux.bd).
This guide does phase 1 of it in the Cloudflare dashboard. Work in the
owner's Cloudflare account that holds the tunnels (named **Tangimhossain1**
by the agent that set up DEVBOX_2), in Zero Trust and in the zone settings.

## Ground rules

- Change only what a step names. Do not touch other tunnels, policies,
  applications, DNS records or zones.
- Delete nothing except DEVBOX_1 in step 6, and only after its check passes.
- The old `*.tux.bd` hostnames stay in place. They are retired in a later
  phase, once the new names are proven.
- Never paste a tunnel token, API token or secret into the chat or the report.
  Tunnel **IDs** are fine.
- If anything differs from what a step expects, stop and report. Do not
  improvise.
- Open a new tab and close your tabs when done. Do not trigger browser
  confirm dialogs without warning the owner first: they can freeze the
  extension.

## Step 0: check the zone

1. In the account's websites list, confirm **audacioustux.com** is a zone in
   this same account (tux.bd is). Both use the name servers
   stan.ns.cloudflare.com and ariadne.ns.cloudflare.com.
2. If audacioustux.com is not in this account, **stop and report**: routes on
   it cannot be added from here.

## Step 1: rename TUXBOX to ssh-1 (the laptop)

1. Zero Trust, then Networks, then Tunnels. Open **TUXBOX** (ID
   `b74e6a03-6f87-4be8-bce7-65b3127bab3e`).
2. Note its status and connector count (expect HEALTHY, 1 connector).
3. Rename it to **ssh-1**. Renaming keeps its ID and token; the laptop's
   connector needs no change.
4. Confirm it is still HEALTHY after the rename.

## Step 2: add the ssh-1 route

On tunnel **ssh-1**, open Public hostnames (Published application routes) and
add one:

| Field | Value |
|---|---|
| Subdomain | `ssh-1` |
| Domain | `audacioustux.com` |
| Path | (empty) |
| Service type | SSH |
| URL | `localhost:22` |

Leave the existing `box.tux.bd` and `echo.tux.bd` routes exactly as they are.
Confirm that a DNS record for `ssh-1.audacioustux.com` was created (a proxied
CNAME to the tunnel).

## Step 3: rename DEVBOX_2 to ssh-2 and add its route

1. Open tunnel **DEVBOX_2**; note status and connectors; rename it to **ssh-2**;
   confirm it is still healthy.
2. Add a public hostname: subdomain `ssh-2`, domain `audacioustux.com`, service
   type SSH, URL `localhost:22`. Leave `tickify.tux.bd` as it is.
3. Confirm the DNS record for `ssh-2.audacioustux.com` was created.

## Step 4: Access applications for the new names

Create one **self-hosted** Access application per name.

| Application name | Domain | Policy | Session duration |
|---|---|---|---|
| `ssh-1` | `ssh-1.audacioustux.com` | the owner only (below) | 24 hours |
| `ssh-2` | `ssh-2.audacioustux.com` | the owner only (below) | 24 hours |

The policy allows exactly one email, **tanjimhossain.pro@gmail.com**. Reuse the
existing policy **DEVBOX_2 SSH owner** (it allows only that email) if the
dashboard lets you attach it to both applications; otherwise create a policy
named **ssh owner** with the same single email, action Allow. Do not add MFA
or other rules yet: that is open question 3 of `docs/fabric.md`.

## Step 5: close the gap on box.tux.bd

`box.tux.bd` (ssh to the laptop) has no Access application today, so anyone
with cloudflared can reach the laptop's sshd. Add `box.tux.bd` as a second
domain of the **ssh-1** application (or give it its own application with the
same policy). Leave `echo.tux.bd` alone: it is HTTP, and its future is open
question 1.

## Step 6: delete DEVBOX_1

1. Open tunnel **DEVBOX_1**. Its connector ran in a devcontainer on the laptop
   that was removed on 2026-11-25.
2. Check: status INACTIVE or DOWN, **0 connectors**. If it shows any connector,
   **stop and report**.
3. Note its ID and its routes (expect `dev.tux.bd` -> `ssh://localhost:2222`).
4. Delete the tunnel, then the DNS record for `dev.tux.bd` if Cloudflare does
   not remove it (deleting can raise a confirm dialog: warn the owner first).

## Step 7: report back

Report, without any token or secret:

- for ssh-1, ssh-2 and the deleted DEVBOX_1: tunnel ID, status and connector
  count before and after;
- each public hostname added, and its DNS record;
- each Access application: name, domains, policy, session duration;
- anything that differed from this guide, and what you did about it.

## After the report (not for the Chrome agent)

The tux.bd agent then tests from the MacBook whether its employer's Gateway
lets `ssh-1.audacioustux.com` through (expect an Access login, not a
"blocked" page), tests ssh through it, mirrors the new routes in
`nixos/cloudflared.yml`, and updates the ssh configs and READMEs.
