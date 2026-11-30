"""The ARO Jupyter kernel.

A thin translation layer: Jupyter messages in, `aro repl --json` requests
out. Everything language-shaped — splitting a cell, deciding what to display,
formatting an error — happens on the ARO side, so a notebook and an editor
embedding the same protocol behave identically.
"""

from __future__ import annotations

from typing import Any, Dict, List, Optional

from ipykernel.kernelbase import Kernel

from .backend import AROBackend, AROBackendError

__version__ = "0.1.0"

# Drawn at the start of every background line, as Solaro does: output a cell
# did not print must not pass for that cell's own (ARO-0091, GitLab #917).
BACKGROUND_MARKER = "\u29bf "


class AROKernel(Kernel):
    implementation = "aro"
    implementation_version = __version__

    language_info = {
        "name": "aro",
        "version": "0.1",
        "mimetype": "text/x-aro",
        "file_extension": ".aro",
        # No Pygments lexer exists for ARO yet, so `text` keeps nbconvert
        # from failing on export; editors highlight from their own grammar
        # (Editor/vscode-aro) keyed off the language name above.
        "pygments_lexer": "text",
        "codemirror_mode": "aro",
    }

    banner = (
        "ARO — business features as Action-Result-Object statements.\n"
        "Statements share the session: define a feature set in one cell, call it in the next.\n"
        "Meta-commands work too — try :vars, :fs, :help."
    )

    help_links = [
        {"text": "ARO Language Guide", "url": "https://github.com/arolang/aro/wiki"},
    ]

    def __init__(self, **kwargs):
        super().__init__(**kwargs)
        self._backend_error: str | None = None
        # The `execute_request` that ran last: where background output goes
        # (GitLab #959). Kept here because ipykernel's current parent is
        # replaced by every shell message, and a completion request sent
        # while the user types is not a cell.
        self._background_parent: Optional[Dict[str, Any]] = None
        self._background_at_line_start: Dict[str, bool] = {}
        try:
            self.backend: AROBackend | None = AROBackend(on_background=self._publish_background)
        except AROBackendError as exc:
            # Failing here would leave the client with a kernel that dies at
            # startup and no explanation. Start anyway and report the reason
            # in the first cell the user runs.
            self.backend = None
            self._backend_error = str(exc)

    # -- execute ------------------------------------------------------

    def do_execute(
        self,
        code,
        silent,
        store_history=True,
        user_expressions=None,
        allow_stdin=False,
        *,
        cell_id=None,
    ):
        if self.backend is None:
            return self._fail("KernelError", self._backend_error or "ARO backend unavailable")

        if not code.strip():
            return self._ok()

        if not silent:
            self._set_background_target(self.get_parent("shell"))

        def on_stream(name: str, text: str) -> None:
            if silent or not text:
                return
            self.send_response(
                self.iopub_socket,
                "stream",
                {"name": "stderr" if name == "stderr" else "stdout", "text": text},
            )

        def on_input(prompt: str, password: bool) -> str:
            # ipykernel's own channel: `input_request` on stdin, which is
            # what `input()` uses in IPython. The ARO protocol's message
            # is shaped the same way, so this is a relay (GitLab #690).
            return self.getpass(prompt) if password else self.raw_input(prompt)

        try:
            result = self.backend.request(
                "execute",
                on_stream=on_stream,
                # Only pass the answerer when the front-end promised to
                # answer; otherwise the ARO side fails the statement with
                # the reason rather than waiting on nobody.
                on_input=on_input if allow_stdin else None,
                code=code,
                allowStdin=bool(allow_stdin),
            )
        except KeyboardInterrupt:
            # The cell is blocked inside the ARO runtime, which cannot be
            # unwound from here. Replace the process and say so — a silently
            # restarted session that has lost its variables is worse than an
            # interruption the user knows about.
            self.backend.restart()
            self._set_background_target(None)
            return self._fail(
                "Interrupted",
                "Execution was interrupted. The ARO session has been restarted, "
                "so variables and feature sets defined earlier are gone.",
            )
        except AROBackendError as exc:
            return self._fail("KernelError", str(exc))

        if result.get("status") == "error":
            error = result.get("error", {})
            payload = {
                "ename": error.get("ename", "AROError"),
                "evalue": error.get("evalue", ""),
                "traceback": error.get("traceback", []),
            }
            if not silent:
                self.send_response(self.iopub_socket, "error", payload)
            return {"status": "error", "execution_count": self.execution_count, **payload}

        display = result.get("display")
        if display and not silent:
            self.send_response(
                self.iopub_socket,
                "execute_result",
                {
                    "execution_count": self.execution_count,
                    "data": display,
                    "metadata": {},
                },
            )
        return self._ok()

    # -- completion & inspection --------------------------------------

    def do_complete(self, code, cursor_pos):
        empty = {
            "matches": [],
            "cursor_start": cursor_pos,
            "cursor_end": cursor_pos,
            "metadata": {},
            "status": "ok",
        }
        if self.backend is None:
            return empty
        try:
            result = self.backend.request("complete", code=code, cursor=cursor_pos, timeout=5)
        except AROBackendError:
            return empty

        return {
            "matches": result.get("matches", []),
            "cursor_start": result.get("cursorStart", cursor_pos),
            "cursor_end": result.get("cursorEnd", cursor_pos),
            "metadata": {},
            "status": "ok",
        }

    def do_inspect(self, code, cursor_pos, detail_level=0, omit_sections=()):
        missing = {"status": "ok", "found": False, "data": {}, "metadata": {}}
        if self.backend is None:
            return missing
        try:
            result = self.backend.request("inspect", code=code, cursor=cursor_pos, timeout=5)
        except AROBackendError:
            return missing

        if not result.get("found"):
            return missing
        return {
            "status": "ok",
            "found": True,
            "data": {"text/plain": result.get("text", "")},
            "metadata": {},
        }

    def do_is_complete(self, code):
        if self.backend is None:
            return {"status": "unknown"}
        try:
            result = self.backend.request("is_complete", code=code, timeout=5)
        except AROBackendError:
            return {"status": "unknown"}

        status = result.get("status", "complete")
        if status == "incomplete":
            return {"status": "incomplete", "indent": result.get("indent", "    ")}
        if status == "invalid":
            return {"status": "invalid"}
        return {"status": "complete"}

    # -- lifecycle ----------------------------------------------------

    def do_shutdown(self, restart):
        if self.backend is not None:
            # A restart ends the session and any watcher it started; the
            # cell that ran last no longer owns anything.
            self._set_background_target(None)
            if restart:
                self.backend.restart()
            else:
                self.backend.stop()
                self.backend = None
        return {"status": "ok", "restart": restart}

    # -- background output --------------------------------------------

    def _set_background_target(self, parent: Optional[Dict[str, Any]]) -> None:
        self._background_parent = parent
        self._background_at_line_start = {}

    def _publish_background(self, name: str, text: str) -> None:
        """Show output that arrived while no cell was executing (GitLab #959).

        Called on the backend's reader thread, as soon as the line is read.
        It goes under the cell that ran last — in the common case the one
        that started the watcher, and where Jupyter puts output from threads
        a cell started — marked so it does not pass for that cell's own.
        Before any cell has run there is nothing to attach it to, so it is
        published unparented. `iopub_socket` is ipykernel's thread-safe
        background socket, so publishing from here is allowed.
        """
        if not text:
            return
        stream = "stderr" if name == "stderr" else "stdout"
        at_start = self._background_at_line_start.get(stream, True)
        marked = []
        for piece in text.splitlines(keepends=True):
            marked.append((BACKGROUND_MARKER if at_start else "") + piece)
            at_start = piece.endswith("\n")
        self._background_at_line_start[stream] = at_start
        self.session.send(
            self.iopub_socket,
            "stream",
            {"name": stream, "text": "".join(marked)},
            parent=self._background_parent or {},
            ident=self._topic("stream"),
        )

    # -- helpers ------------------------------------------------------

    def _ok(self) -> Dict[str, Any]:
        return {
            "status": "ok",
            "execution_count": self.execution_count,
            "payload": [],
            "user_expressions": {},
        }

    def _fail(self, name: str, message: str) -> Dict[str, Any]:
        traceback: List[str] = message.split("\n")
        self.send_response(
            self.iopub_socket,
            "error",
            {"ename": name, "evalue": traceback[0], "traceback": traceback},
        )
        return {
            "status": "error",
            "execution_count": self.execution_count,
            "ename": name,
            "evalue": traceback[0],
            "traceback": traceback,
        }
