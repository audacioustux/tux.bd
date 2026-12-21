# What survives a terminal disconnect?

**Local trial, 2026-12-20 UTC · Zellij 0.43.1, OMP 19.8.6.** Reattaching to a live server preserved the running programs and interactive input. After server death, even a saved layout with the correct commands gave us **new processes**, not the old work. In one common layout the command did not come back at all. Keep the project, working directory and OMP session identity independently of Zellij. [n9 disables layout serialization](../../nodes/n9/host/n9.kdl).

## Client loss versus server loss

Two named sessions ran concurrently: two counter panes in one, interactive OMP in the other. Each counter appended its PID once at startup and wrote a sequence number every 200 ms. In OMP we typed `Anthropic` into the first-run provider search without signing in. A second arrangement put OMP and a counter side by side.

| Intervention | Observed result |
|---|---|
| Detach both clients with Ctrl-o then d | Both counters advanced from 83 to 93 in 1.88 s without clients. The same two counter PIDs and OMP PID survived. Fresh `zellij attach` clients showed the counters in 169 ms and the setup screen in 171 ms, with `Search: Anthropic` intact. |
| Kill only the Zellij client of the OMP/counter split with SIGKILL | Both children remained under the original server. Reattachment showed the same search and advancing counter in 279 ms. |
| Kill that split's server with SIGKILL after serialization | `zellij ls` reported `EXITED - attach to resurrect`. Both original children were gone. Ordinary attach showed two `Waiting to run:` prompts in 253 ms. Enter in the OMP pane reached setup in another 1.43 s with a new PID, the initial selection and no previous search. The other pane still waited. |
| Kill the original two sessions' servers after serialization | The two-counter split returned with both commands suspended. Enter on the left restarted only that counter at zero: two startup records on the left, one on the right. The single OMP pane returned to a shell. |
| Force command execution on a separate, disposable two-counter split after server death | `attach --force-run-commands` started both at zero in 266 ms. Each startup log now had two entries, with different PIDs. No confirmation was needed. |

Times are single local observations from launching a new PTY client to detecting the screen text, or from sending Enter to seeing setup. They include harness overhead and roughly 50 ms polling, not the time to detect failure, recover storage or get a useful model result.

## Inspect the saved tab, not just the command name

With a single top-level `pane command=…` in the input layout, the serialized **active tab was empty**, even though the command appeared under `new_tab_template`. A lone counter reproduced that layout shape without OMP. In the two-pane case, the active tab contained both commands, arguments, 50/50 split and `start_suspended true`. This is a result for these layouts and version, not a claim about every single-pane session.

```text
Single OMP pane, saved layout (paths and arguments abbreviated):
    tab name="Tab #1" focus=true hide_floating_panes=true {
    }
    new_tab_template {
        pane command="omp" {

Split after ordinary attach (one prompt per pane):
    Waiting to run: omp --no-session --offline …
    <ENTER> run, <ESC> drop to shell, <Ctrl-c> exit
```

On a live server, attach by the exact session name. On a dead one, inspect the saved active tab, paths and arguments **before attaching**, then reconcile interrupted effects before starting anything. Do not force-run all panes. A startup entry written twice is harmless for this probe; a publish or deployment may not be. Protect layout files as private data: they contained command arguments and working directories.

## Trial conditions and limits

- Linux, fresh temporary home, XDG directories, `TMPDIR` and `ZELLIJ_SOCKET_DIR`, with an empty inherited environment apart from the executable search path and fixture location. A private tmux 3.6a socket supplied 160×42 PTYs and screen capture only. No user sessions or SSH connections were involved.
- Started named sessions with `zellij -s NAME -n ./layout.kdl`. Enabled `session_serialization`, set `serialization_interval 1` (seconds), disabled `serialize_pane_viewport` and startup notices. Checked the saved `session-layout.kdl` under `$XDG_CACHE_HOME/zellij/0.43.1/session_info/NAME/` before injecting server loss. Only the fixture servers identified by their private socket paths were targeted.
- OMP ran with `--no-session --offline --no-tools --no-skills --no-rules --no-context-files --no-extensions --motion none`. This exercised an interactive setup screen, not an authenticated turn, transcript recovery or `--restore`. No model prompt was submitted.
- This was process loss with the same filesystem still present, not a reboot, SSH outage, power loss or host replacement. It does not bound unsaved changes between serializations or prove that other workloads die with their terminal. The test did not cover detached descendants, external jobs, provider availability or recovery of in-flight side effects.
