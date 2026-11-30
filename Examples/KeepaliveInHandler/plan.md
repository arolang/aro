# Keep an application alive from inside an event handler

Create a single-file ARO application whose `Keepalive` sits in an event
handler rather than in `Application-Start` (GitLab #956).

In `main.aro`:

1. `Application-Start: Keepalive In Handler` -- emit `<Boot: event>` and return OK.

2. `Serve On Boot: Boot Handler` -- start the `<file-monitor>` on ".", log
   "watching", then `Keepalive the <application> for the <events>.`

The application must stay up until SIGINT/SIGTERM and then exit 0, in
`aro run` and as an `aro build` binary. A Keepalive is waiting on purpose, so
the exit-time drain (ARO-0088 §7, GitLab #947) counts it as busy and does not
abandon the handler.

`test.sh` shortens the drain's stall window to 1 s with
`ARO_EVENT_HANDLER_TIMEOUT=1`, checks the process is still up after 4 s,
sends SIGINT and expects exit 0, in both modes.
