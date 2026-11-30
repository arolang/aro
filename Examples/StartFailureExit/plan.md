# A failing entry point fails the run

Create an ARO application whose `Application-Start` fails, to show that the
run's exit status says so, both interpreted and compiled.

- `main.aro` — one `Application-Start` feature set that logs `starting`,
  reads `./missing-settings.yaml` (a file that does not exist), logs what it
  read, and returns `OK`.

The read fails, so the run prints the error naming `missing-settings.yaml`,
never logs the settings, and exits 1. `test.sh` runs it with `aro run` and
as an `aro build` binary and asserts the same three things for both.
