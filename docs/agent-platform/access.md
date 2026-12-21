# Team access proposal

**Not deployed.** Today only the operator uses the [private n9 console](../../nodes/n9/README.md#use-and-recovery). Don’t share its token. A writable [Zellij Web](https://zellij.dev/documentation/web-client#security-considerations-and-recommendations) session gives shell access as its Linux user. A session URL is not an access rule.

## One console per developer

```mermaid
flowchart TB
    accTitle: Proposed browser access for trusted teammates
    accDescr: Cloudflare Access checks the user for the requested host. An outbound tunnel carries approved connections to a local proxy that routes only to the matching isolated console.
    client[Browser] -->|Cloudflare Access| access{User allowed?}
    access -->|No| deny[Deny]
    access -->|Cloudflare Tunnel| proxy[Proxy verifies identity and audience]
    proxy -->|Invalid| deny
    proxy -->|Alice only| alice[Alice’s Zellij token check]
    proxy -->|Bob only| bob[Bob’s Zellij token check]
```

Cloudflare Access would deny by default and allow named identities per hostname. Verify the signed identity and intended audience at the origin, including WebSocket upgrades. Reject unknown hosts. Keep Zellij authentication and separately revocable tokens. A watcher can see terminal output, so give observers a dedicated session server, not a token for the operator’s server.

**Loopback is shared.** Give each developer a separate network namespace with a loopback-only Zellij listener. Let the trusted proxy reach each namespace through a protected connector. No developer shell should be able to reach another console directly or take over its address when it stops. Different port numbers alone fail both tests.

Separate Linux users, private homes, Zellij sockets, Git identities, model keys and resource limits protect trusted teammates from one another’s mistakes. Run untrusted code elsewhere. Never route the operator’s browser relay, DevTools or personal console through the team service.

## Before granting access

1. Review the exception to the [private-only policy](../../nodes/n9/README.md#use-and-recovery) independently. Update the runbook in the same infrastructure change. Keep SSH available for rollback.
2. Test with two disposable accounts. Each must reach its own terminal and fail to reach the other by hostname, WebSocket, local socket or direct connection. Stop one server and try to impersonate it from the other account.
3. Check file and key isolation. Revoke one user’s access and tokens, close active connections, then verify both existing and new connections fail for that user only.
4. Repeat after Spot replacement. If any boundary fails, disable the team route and return to private SSH.
