# One write, one handler run

Create an ARO application that shows a `File Event Handler` runs once per
`Write`, and is handed the file that was written — not the temporary file an
atomic write renames into place.

- `main.aro` — one `Application-Start` feature set that:
  - makes `./drop-once` and starts the file monitor on it, then sleeps a
    second so the watch is live,
  - writes `./drop-once/harbor.csv`, sleeps two seconds, overwrites it with
    more rows, sleeps two seconds,
  - retrieves everything the handler stored into `drop-repository` and logs
    how many runs there were.
- One `File Event Handler` whose name asks for no particular kind, so it
  receives all three. It extracts `<event: path>` and `<event: kind>`, logs
  the kind and the file's basename, and stores one record per run.

The handler logs `created harbor.csv`, then `modified harbor.csv`, and the
count is `2` — one run per write. The count goes through a repository rather
than through output, so a run that printed nothing would still be counted.
