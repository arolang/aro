# A file name with a space in it

Create an ARO application that shows a `File Event Handler` is run for a file
whose path contains a space, and is handed that path intact.

- `main.aro` — one `Application-Start` feature set that:
  - makes `./spaced drop` and starts the file monitor on it, then sleeps a
    second so the watch is live,
  - writes `./spaced drop/a b.txt` and sleeps two seconds,
  - retrieves everything the handler stored into `spaced-repository` and logs
    how many runs there were.
- One `File Event Handler` that extracts `<event: path>` and `<event: kind>`,
  logs the kind followed by the file's directory and name, and stores one
  record per run.

The handler logs `created spaced drop/a b.txt` and the count is `1`. Both the
directory and the file have a space in their names, so neither half of the
path can hide the other. The count goes through a repository rather than
through output, so a run that printed nothing would still be counted.
