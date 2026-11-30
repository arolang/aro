# Show that a failing event handler fails the run, in both execution modes

Create a single-file ARO application whose only event handler throws, to pin
the exit status of such a run (GitLab #816, GitLab #955).

In `main.aro`:

1. `Application-Start: Handler Failure Exit` -- log "Emitting an order...",
   emit `<OrderReceived: event>` with an `id` and a `total`, and return OK.

2. `Reject Order: OrderReceived Handler` -- extract the `id` from the event,
   log "Rejecting the order", then `Throw` a `<Rejected: error>`.

The run must exit **1** and print `[ARO] 1 event handler failed: Reject Order`
on stderr, under `aro run` and as a binary built with `aro build`. The startup
still completes: a handler failure is recoverable for the process, not a
success for the run.

`test.sh` asserts the exit code and the message in both modes, so the
compiled `main` cannot drift from `aro run` again.
