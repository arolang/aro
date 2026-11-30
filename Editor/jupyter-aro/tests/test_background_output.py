"""Background output reaches Jupyter when it happens (GitLab #959).

A handler that runs while no cell executes — a File Event Handler woken by a
dropped file — writes a `stream` with `"origin": "background"` and no `id`.
The shim used to queue it and hand it to whichever cell ran next. These tests
pin the replacement: the backend passes it on as soon as it is read, and the
kernel publishes it under the cell that ran last, marked.

Run with:  python3 -m unittest discover -s Editor/jupyter-aro/tests
"""

from __future__ import annotations

import os
import stat
import sys
import tempfile
import textwrap
import threading
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from aro_kernel.backend import AROBackend  # noqa: E402

# Stands in for `aro repl --json`: announces itself, emits one background line
# while idle, then answers each request with one in-cell stream and a result.
FAKE_ARO = textwrap.dedent(
    """\
    #!{python}
    import json, sys
    def out(m):
        sys.stdout.write(json.dumps(m) + "\\n"); sys.stdout.flush()
    out({{"type": "ready", "version": "test"}})
    out({{"type": "stream", "origin": "background", "name": "stdout",
          "text": "HANDLER saw ./inbox/harbor.csv\\n"}})
    for line in sys.stdin:
        req = json.loads(line)
        out({{"type": "stream", "id": req["id"], "name": "stdout", "text": "cell output\\n"}})
        out({{"type": "result", "id": req["id"], "status": "ok"}})
    """
)


class BackendDispatchTests(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        script = Path(self.tmp.name) / "fake-aro"
        script.write_text(FAKE_ARO.format(python=sys.executable))
        script.chmod(script.stat().st_mode | stat.S_IXUSR)
        self.script = str(script)

    def tearDown(self):
        self.tmp.cleanup()

    def test_background_stream_is_dispatched_without_a_request(self):
        received = []
        arrived = threading.Event()

        def on_background(name, text):
            received.append((name, text))
            arrived.set()

        backend = AROBackend(executable=self.script, on_background=on_background)
        try:
            # No request has been sent: the line must arrive on its own.
            self.assertTrue(arrived.wait(5), "background output was held back")
            self.assertEqual(received, [("stdout", "HANDLER saw ./inbox/harbor.csv\n")])
        finally:
            backend.stop()

    def test_next_cell_does_not_receive_background_output(self):
        backend = AROBackend(executable=self.script, on_background=lambda n, t: None)
        try:
            streamed = []
            result = backend.request(
                "execute", on_stream=lambda n, t: streamed.append(t), code="x", timeout=5)
            self.assertEqual(result.get("status"), "ok")
            self.assertEqual(streamed, ["cell output\n"])
        finally:
            backend.stop()


class _RecordingSession:
    def __init__(self):
        self.sent = []

    def send(self, socket, msg_type, content, parent=None, ident=None):
        self.sent.append({"type": msg_type, "content": content, "parent": parent, "ident": ident})


class _StubKernel:
    """Just the state `_publish_background` reads; no ZMQ, no event loop."""

    def __init__(self, parent):
        self.session = _RecordingSession()
        self.iopub_socket = object()
        self._background_parent = parent
        self._background_at_line_start = {}

    def _topic(self, topic):
        return b"kernel.test." + topic.encode()


try:
    from aro_kernel.kernel import AROKernel, BACKGROUND_MARKER
except ImportError:  # ipykernel not installed: the backend tests still run
    AROKernel = None


@unittest.skipIf(AROKernel is None, "ipykernel is not installed")
class KernelPublishTests(unittest.TestCase):

    def publish(self, kernel, name, text):
        AROKernel._publish_background(kernel, name, text)

    def test_published_under_the_last_cell_and_marked(self):
        parent = {"header": {"msg_id": "cell-7", "msg_type": "execute_request"}}
        kernel = _StubKernel(parent)
        self.publish(kernel, "stdout", "HANDLER saw a.csv\nHANDLER saw b.csv\n")

        [msg] = kernel.session.sent
        self.assertEqual(msg["type"], "stream")
        self.assertIs(msg["parent"], parent)
        self.assertEqual(msg["content"], {
            "name": "stdout",
            "text": f"{BACKGROUND_MARKER}HANDLER saw a.csv\n{BACKGROUND_MARKER}HANDLER saw b.csv\n",
        })

    def test_a_line_split_across_chunks_is_marked_once(self):
        kernel = _StubKernel({"header": {"msg_id": "cell-1"}})
        self.publish(kernel, "stdout", "HANDLER ")
        self.publish(kernel, "stdout", "saw a.csv\nnext")
        texts = [m["content"]["text"] for m in kernel.session.sent]
        self.assertEqual(texts, [f"{BACKGROUND_MARKER}HANDLER ", f"saw a.csv\n{BACKGROUND_MARKER}next"])

    def test_before_any_cell_it_is_published_unparented(self):
        kernel = _StubKernel(None)
        self.publish(kernel, "stderr", "boom\n")
        [msg] = kernel.session.sent
        self.assertEqual(msg["parent"], {})
        self.assertEqual(msg["content"]["name"], "stderr")


if __name__ == "__main__":
    unittest.main()
