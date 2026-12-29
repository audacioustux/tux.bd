# Browser access to n9

| Address | After Cloudflare Access | Issue a token privately |
| --- | --- | --- |
| [Owner](https://n9.audacioustux.com/) | Tickify by default, [Cortex](https://n9.audacioustux.com/cortex), [TheGrid](https://n9.audacioustux.com/thegrid) or [Anydrop](https://n9.audacioustux.com/anydrop) in separate tabs, or `/n9` for the general console | `task n9:token` |
| [Team](https://tickify-n9.audacioustux.com/) | Read-only service status, no shell or coordinator output | `task n9:viewer-token` |

Use a separate token per person. Never send an owner token to a viewer. A writable [Zellij Web](https://zellij.dev/documentation/web-client#security-considerations-and-recommendations) session gives shell access as its Linux user. File requests in [Tickify #255](https://github.com/stage-crew/tickify/issues/255). If the timestamp is more than two minutes old, treat the viewer as stale.

## Orca Desktop (owner only)

Orca gives the paired desktop shell access as `dev`. `orca.audacioustux.com` is a TCP tunnel, not a website. Keep the server on `127.0.0.1:6768` and use a separate pairing for each trusted device.

1. On n9 as `dev`, check `systemctl --user is-active orca-n9.service` and `orca-ide status`. Sign in **on n9** with `orca-ide account add --agent claude` or `orca-ide account add --agent codex`. Complete any browser approval privately. Check `orca-ide account list`.
2. On the desktop, keep `cloudflared access tcp --hostname orca.audacioustux.com --url 127.0.0.1:6768` running. Stop if that port is in use. Approve Cloudflare Access in the browser when the desktop connects.
3. In a private n9 terminal run `orca-ide pair --address 127.0.0.1`. Paste the link only into **Settings → Remote hosts → Add server** on that desktop. Name it `n9`, then set **New projects open on** to `n9`. Skip local provider imports.
4. Open an n9 project. In its terminal, `pwd` should point into `/srv/n9/dev/workspaces` for the coordinator checkout. If the connection drops, reconnect the tunnel before reopening the project. Existing jobs run on n9.

## Access checks

```mermaid
flowchart TB
    accTitle: Owner and viewer access
    accDescr: Cloudflare checks the email for the requested host. The connector checks the signed audience and routes to the matching isolated console.
    client[Browser] -->|Cloudflare Access| access{User allowed?}
    access -->|No| deny[Deny]
    access -->|Cloudflare Tunnel| proxy[Connector checks signed audience]
    proxy -->|Invalid| deny
    proxy -->|Owner host| owner[Owner Zellij token check]
    proxy -->|Team host| viewer[Read-only Zellij token check]
```

## First activation

1. [Recover the coordinator](../../nodes/n9/README.md#recover-the-tickify-coordinator) and keep private SSH open. Apply the [console stack](../../nodes/n9/console/main.tf) with separate private state, distinct exact `owner` and `viewer` emails, the Access `team_name` slug and `publish=false`. Verify each policy and connector audience against its hostname.
2. As root, confirm `systemctl is-active n9-volume` and `findmnt /srv/n9` both succeed. On that disk create a root-owned `/srv/n9/console` directory and install the connector credential privately as `tunnel-token` inside it (root, `0600`). Do not put it in Git, OpenTofu state or shell arguments.
3. The opt-in file takes effect at boot. On an already running host start the services explicitly, without restarting the workspace:

   ```sh
   touch /srv/n9/console/enabled
   systemctl start n9-status.timer n9-viewer-tickify n9-viewer-gateway n9-owner-gateway
   systemctl start n9-tunnel
   systemctl is-active n9-status.timer n9-viewer-tickify n9-viewer-web n9-viewer-gateway n9-web n9-owner-gateway n9-tunnel
   cat /run/n9-status/tickify.txt
   ```

4. Require **every** unit to report `active`, a fresh status timestamp and a healthy connector. Check each local gateway at `/run/n9-{owner,viewer}-gateway/http.sock` with its exact Host and HTTPS Origin. Each must reject the other role’s disposable token and allow its own terminal and control WebSockets. Revoke test tokens. Only then apply `publish=true` and retain it on future plans. Verify both logins in separate browsers: the viewer must see only status. Repeat after replacement.

## Revoke access

For immediate containment, stop `n9-tunnel` over [private SSH](../../nodes/n9/README.md#use-and-recovery) and remove `/srv/n9/console/enabled` to prevent a restart.

For permanent offboarding, first replace the departing identity in the Access policy through OpenTofu and verify the old address is no longer allowed. If there is no replacement, keep the route offline. Revoke Access sessions separately. A shared email cannot identify one person: remove their mailbox access and rotate all shared tokens.

For token rotation or offboarding, confirm the token name with `--list-tokens` in the matching account. As root, run `runuser -u n9-viewer -- env HOME=/srv/n9/viewer XDG_DATA_HOME=/srv/n9/viewer/.local/share zellij web --revoke-token token_N` for a viewer. As `dev`, run `zellij web --revoke-token token_N` for an owner. Restart the affected gateway as root to disconnect existing sockets, then verify the old login and cookie both fail.

## Before adding personal developer shells

**Loopback is shared.** Give each developer a separate network namespace with a loopback-only Zellij listener. Let the trusted proxy reach each namespace through a protected connector. No developer shell should be able to reach another console directly or take over its address when it stops. Different port numbers alone fail both tests.

Separate Linux users, private homes, Zellij sockets, Git identities, model keys and resource limits protect trusted teammates from one another’s mistakes. Run untrusted code elsewhere. Never route the operator’s browser relay, DevTools or personal console through the team service.

1. Use individual identities. Review the new boundary independently and keep SSH available for rollback.
2. Test with two disposable accounts. Each must reach its own terminal and fail to reach the other by hostname, WebSocket, local socket or direct connection. Stop one server and try to impersonate it from the other account.
3. Check file and key isolation. Revoke one user’s access and tokens, close active connections, then verify both existing and new connections fail for that user only.
4. Repeat after Spot replacement. If any boundary fails, disable the team route and return to private SSH.
