# Show that a failed deferred action fails the statement that reads it

Create a single-file ARO application whose first statement is a deferred
action that fails, to pin where that failure surfaces (ARO-0088 §3, GitLab #960).

In `main.aro`:

1. `Application-Start: Deferred Failure Read` -- emit `<Report: event>` and
   return OK.
2. `Count Commits: Report Handler` -- `Retrieve` the `<log>` from
   `<git: "./not-a-repository">`, a directory that exists but is not a git
   repository, `Compute` the
   `<count: length>` from the `<log>`, `Log` "Recent commits: " joined with
   the count, and return OK.

The `Retrieve` is deferred, so its failure is noticed by the first read of
`<log>`, the `Compute`. That statement must fail with the git error. The `Log`
must not run, so "Recent commits:" is never printed. The handler failing makes
the run exit 1 (GitLab #816, GitLab #955), under `aro run` and as an
`aro build` binary.

The read sits in a handler rather than in `Application-Start` because a
compiled binary exits 0 when `Application-Start` itself fails, which is a
separate gap.

`test.sh` runs from a temporary directory that holds an empty
`not-a-repository/`, and checks both modes.
