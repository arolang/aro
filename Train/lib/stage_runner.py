"""Shared stage plumbing: uniform `--dry-run` / `--limit`, and a notebook
executor that cannot hang forever.

GitLab #803. Two problems, one module.

**Stages could not be smoke-tested.** Each script stage grew its own flags, so
`--dry-run` meant something slightly different in each and `--limit` existed in
exactly one. There was no way to ask the pipeline "run the data path over three
items and tell me it works", which is the only kind of run CI can afford. The
options here are the same everywhere, and notebooks read them from the
environment (`ARO_TRAIN_DRY_RUN`, `ARO_TRAIN_LIMIT`) so a notebook stage answers
to the same switches as a script stage.

**A hung stage blocked forever.** The meta pipeline set every timeout to 0 —
nbconvert `-1`, subprocess `None` — because the long stages legitimately run for
hours and a wall-clock cap kept killing healthy training runs. The result was
that an actually-wedged stage (a model download stalled behind a dead
connection, a prompt waiting on stdin nobody will type) blocked the pipeline
until someone noticed, which on a multi-day run could be the next morning.

A wall clock is the wrong instrument. What separates a healthy 6-hour fine-tune
from a wedged one is not elapsed time, it is whether anything is still being
written. `run_notebook()` therefore watches the stage's log: the stage is killed
when the log stops growing for `stall_timeout` seconds (default 2 hours),
however long it has been running. A hard `max_runtime` remains available per
stage for the few where one makes sense, and defaults to off.

That only works if the log actually reflects the stage. It did not: stages ran
under `jupyter nbconvert --execute`, which puts cell output in the output
notebook and prints nothing itself, so every log froze a second in and every
stage outliving the stall window was killed as wedged. Stages now run through
`nb_exec.py`, which streams cell output as the kernel emits it.
"""

from __future__ import annotations

import ast
import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path

DEFAULT_STALL_TIMEOUT = 2 * 60 * 60   # seconds of silence before a stage is wedged
POLL_INTERVAL = 5.0                   # how often the watchdog looks at the log
NB_EXEC = Path(__file__).with_name('nb_exec.py')   # the streaming notebook runner
_ANSI = re.compile(r'\x1b\[[0-9;]*m')     # kernel tracebacks arrive coloured


# ── Uniform stage options ───────────────────────────────────────────────────

@dataclass(frozen=True)
class StageOptions:
    """What every stage understands, however it is invoked."""

    dry_run: bool = False
    limit: int = 0                    # 0 = no limit

    @classmethod
    def from_args(cls, args):
        return cls(dry_run=bool(getattr(args, 'dry_run', False)),
                   limit=int(getattr(args, 'limit', 0) or 0))

    @classmethod
    def from_env(cls, env=None):
        """For notebook stages, which have no command line of their own."""
        env = os.environ if env is None else env
        truthy = {'1', 'true', 'yes', 'on'}
        raw_limit = (env.get('ARO_TRAIN_LIMIT') or '0').strip()
        try:
            limit = int(raw_limit)
        except ValueError:
            limit = 0
        return cls(
            dry_run=(env.get('ARO_TRAIN_DRY_RUN', '').strip().lower() in truthy),
            limit=max(0, limit),
        )

    def apply(self, items):
        """Truncate a sequence to --limit. `limit=0` means everything."""
        if self.limit <= 0:
            return items
        return list(items)[:self.limit]

    def describe(self):
        parts = []
        if self.dry_run:
            parts.append('dry-run')
        if self.limit:
            parts.append(f'limit={self.limit}')
        return ', '.join(parts) or 'full run'


def add_stage_arguments(parser):
    """Add the options every stage shares. Returns the parser."""
    parser.add_argument('--dry-run', action='store_true',
                        help='run the whole data path but save nothing')
    parser.add_argument('--limit', type=int, default=0, metavar='N',
                        help='stop after N items (0 = no limit). With --dry-run '
                             'this is the smoke test CI runs.')
    return parser


# ── Notebook executor with a stall watchdog ─────────────────────────────────

def _log_fingerprint(path: Path):
    try:
        st = path.stat()
    except OSError:
        return (0, 0.0)
    return (st.st_size, st.st_mtime)


def _signal_group(proc, sig):
    """Best-effort signal to the stage's whole process group (runner + kernel).

    Never fatal: the group may already be gone, and under test `proc` is a
    stand-in with no pid at all.
    """
    pid = getattr(proc, 'pid', None)
    if not pid:
        return
    try:
        os.killpg(os.getpgid(pid), sig)
    except (ProcessLookupError, PermissionError, OSError):
        pass


def _stop(proc):
    """Terminate the stage's group, escalating to SIGKILL after 30 s."""
    _signal_group(proc, signal.SIGTERM)
    proc.terminate()
    try:
        proc.wait(timeout=30)
    except subprocess.TimeoutExpired:
        _signal_group(proc, signal.SIGKILL)
        proc.kill()
        proc.wait()


def _raise_exit(signum, _frame):
    raise SystemExit(128 + signum)


def _forward_termination():
    """Turn SIGTERM/SIGHUP into SystemExit while a stage runs.

    Their default action ends the interpreter without unwinding, so no
    cleanup would run. Only the main thread may install handlers; elsewhere
    this is a no-op. Returns what to restore.
    """
    if threading.current_thread() is not threading.main_thread():
        return {}
    previous = {}
    for sig in (signal.SIGTERM, signal.SIGHUP):
        try:
            previous[sig] = signal.signal(sig, _raise_exit)
        except (ValueError, OSError):
            pass
    return previous


def _restore_handlers(previous):
    for sig, handler in previous.items():
        try:
            signal.signal(sig, handler)
        except (ValueError, OSError):
            pass


def run_notebook(name, script_dir, output_dir, kernel_name,
                 stall_timeout=DEFAULT_STALL_TIMEOUT, max_runtime=0,
                 python=None, poll_interval=POLL_INTERVAL, _clock=time.time,
                 _sleep=time.sleep, _popen=subprocess.Popen):
    """Execute stage `<name>`, killing it only when it goes quiet.

    A stage is `<name>.ipynb` run through nb_exec, or `<name>.py` run
    directly — some stages were only ever written as scripts, and a stage the
    meta pipeline cannot name is a stage nobody runs (GitLab #805). The
    notebook form wins when both exist.

    Returns a dict: {'status': 'done'|'failed'|'stalled'|'timeout'|'missing',
                     'error': str|None, 'duration': float, 'log': str}.

    `stall_timeout` is seconds without the log growing. `max_runtime` is a hard
    cap in seconds, 0 for none — the default, because the stages that run for
    hours are doing their job.
    """
    # `script_dir` may be one directory or several: notebook stages live in
    # notebooks/, script stages in scripts/, and the first match wins.
    dirs = ([Path(script_dir)] if isinstance(script_dir, (str, os.PathLike))
            else [Path(d) for d in script_dir])
    notebook_src = next((d / f'{name}.ipynb' for d in dirs
                         if (d / f'{name}.ipynb').is_file()),
                        dirs[0] / f'{name}.ipynb')
    script_src = next((d / f'{name}.py' for d in dirs
                       if (d / f'{name}.py').is_file()),
                      dirs[0] / f'{name}.py')
    log_file = Path(output_dir) / f'{name}.log'
    interpreter = python or sys.executable

    if notebook_src.is_file():
        src = notebook_src
        if kernel_name is None:
            return {'status': 'failed',
                    'error': 'no Python kernel available — run the setup cell first',
                    'duration': 0.0, 'log': str(log_file)}
        # `-u` plus nb_exec's own flushing is what makes the log grow while the
        # stage runs. Under `jupyter nbconvert --execute` it did not: cell output
        # went into the output notebook and nbconvert's own stdout was three lines,
        # so the watchdog below saw a frozen log for every healthy long stage and
        # killed it at the stall timeout. See nb_exec.py.
        dest = Path(output_dir) / f'{name}.ipynb'
        cmd = [interpreter, '-u', str(NB_EXEC),
               str(src), '--output', str(dest), '--kernel', kernel_name]
    elif script_src.is_file():
        # A script needs no kernel and leaves no executed copy — its log IS the
        # record. `-u` for the same reason as above: the watchdog reads the log,
        # so a buffered stage looks wedged.
        src = script_src
        cmd = [interpreter, '-u', str(src)]
    else:
        return {'status': 'missing',
                'error': f'file not found: {name}.ipynb or {name}.py',
                'duration': 0.0, 'log': str(log_file)}

    started = _clock()
    Path(output_dir).mkdir(parents=True, exist_ok=True)
    with open(log_file, 'w') as log:
        # Own session: a stalled stage is a runner plus a kernel holding the
        # model, and terminating only the runner leaves the kernel with the
        # memory the next stage needs. Killing the group takes both down.
        proc = _popen(cmd, stdout=log, stderr=subprocess.STDOUT,
                      start_new_session=True)

        # The same session is why Ctrl-C on the terminal never reaches the
        # stage, and why killing the meta pipeline used to leave it running,
        # orphaned, with the model still loaded. So the pipeline's own
        # interruption — Ctrl-C, or a SIGTERM/SIGHUP to it — is forwarded here.
        previous = _forward_termination()
        status = None
        try:
            last_change = _clock()
            fingerprint = _log_fingerprint(log_file)
            while True:
                if proc.poll() is not None:
                    break
                _sleep(poll_interval)
                now = _clock()

                current = _log_fingerprint(log_file)
                if current != fingerprint:
                    fingerprint, last_change = current, now

                if stall_timeout and (now - last_change) > stall_timeout:
                    status = 'stalled'
                    break
                if max_runtime and (now - started) > max_runtime:
                    status = 'timeout'
                    break
        except BaseException:
            _stop(proc)
            raise
        finally:
            _restore_handlers(previous)

        if status is not None:
            _stop(proc)

    duration = _clock() - started
    if status == 'stalled':
        minutes = int(stall_timeout // 60)
        return {'status': 'stalled', 'duration': duration, 'log': str(log_file),
                'error': (f'no output for {minutes} min — killed. The stage was '
                          f'running for {duration / 60:.0f} min; see the log for '
                          'where it stopped.')}
    if status == 'timeout':
        return {'status': 'timeout', 'duration': duration, 'log': str(log_file),
                'error': f'exceeded the {max_runtime}s hard cap for this stage'}

    if proc.returncode != 0:
        return {'status': 'failed', 'duration': duration, 'log': str(log_file),
                'error': last_error_line(log_file)}
    return {'status': 'done', 'duration': duration, 'log': str(log_file),
            'error': None}


def last_error_line(log_file, default='see log'):
    """The most useful one-line summary of a failure from a stage log."""
    try:
        lines = Path(log_file).read_text(errors='replace').splitlines()
    except OSError:
        return default
    for line in reversed(lines):
        stripped = line.strip()
        if not stripped:
            continue
        # The runner prints the raised exception last; anything else is noise.
        if stripped.startswith(('[NbConvertApp]', '[nb_exec] executing',
                               '[nb_exec] wrote', 'Traceback')):
            continue
        if stripped.startswith('[nb_exec] FAILED: '):
            stripped = stripped[len('[nb_exec] FAILED: '):]
        return _ANSI.sub('', stripped)[:200]
    return default


# ── Resume: skip a stage whose inputs and code have not changed ──────────────
#
# A full run is GPU-days, and a rerun repeated every stage from 01 — the only
# ways around that were `--from NN` and `--skip`, which ask the operator to know
# which stages a change reaches. Nobody does: a FIXTRAIN rule reaches every
# pair-writing stage through `save_notebook_pairs`, a Book edit reaches 06 and
# 10, a rebuilt `aro` reaches whatever checks code.
#
# So each stage that succeeds leaves a completion record, and the next run
# compares it against the stage as it is now:
#
#   output/work/.stage_state/<stage>.json
#       fingerprint    one digest over the components below
#       components     each part separately, so a rerun can say WHY
#       outputs        what the stage produced, for the "still there" check
#
# The components are the stage's own code (code cells only — an executed copy
# with outputs saved over it is the same stage), every lib/ or scripts/ module
# it reaches through imports, the part of config.py those use (not the whole
# file: HPARAMS moving must not rerun a 37-hour generation stage that never
# reads it), the values of those config names (a model id resolved from the
# Hub or the environment), the ARO_* environment it reads, its declared
# inputs' contents (stage_graph.py), and `aro` itself where the stage checks
# code.
#
# A stage whose fingerprint matches and whose outputs still exist is reported
# cached and skipped. Nothing else propagates invalidation: a downstream stage
# reruns because the data it reads changed, not because something upstream ran,
# so an upstream rerun that reproduces its output — which the generation cache
# (gen_cache.py) makes the common case — costs the stages after it nothing.

STATE_DIRNAME = '.stage_state'
STATE_VERSION = 1

# Files above this are digested by size, mtime and their first and last MiB
# rather than read whole: model checkpoints are tens of GB, and reading every
# one on every run would cost minutes for nothing.
BIG_FILE = 64 * 1024 * 1024
_EDGE = 1024 * 1024

# Never part of a tree digest: VCS state, build products, caches.
EXCLUDE_NAMES = frozenset({'.git', '.build', '.swiftpm', '__pycache__',
                           'node_modules', '.DS_Store', '.ipynb_checkpoints',
                           '.pytest_cache', STATE_DIRNAME})

# Environment the pipeline reads for itself, not something a stage's output
# depends on. ARO_TRAIN_SESSION is fresh every run; the rest steer the runner.
VOLATILE_ENV = frozenset({
    'ARO_TRAIN_SESSION', 'ARO_TRAIN_FROM', 'ARO_TRAIN_SKIP', 'ARO_TRAIN_EXACT',
    'ARO_TRAIN_FORCE', 'ARO_TRAIN_NO_CACHE', 'ARO_TRAIN_FRESH',
    'ARO_TRAIN_STOP_ON_FAILURE', 'ARO_TRAIN_STALL_TIMEOUT', 'ARO_TRAIN_KERNEL',
    'ARO_TRAIN_HEARTBEAT_SECONDS', 'ARO_TRAIN_GATE_WORKERS', 'ARO_TRAIN_DB',
    'ARO_TRAIN_GEN_BATCH', 'ARO_TRAIN_GEN_CACHE', 'ARO_TRAIN_STAGE_CACHE',
})
# Read by every stage through StageOptions.from_env, whether or not its code
# names them: a `--limit 3` run must never satisfy a full one.
ALWAYS_ENV = ('ARO_TRAIN_DRY_RUN', 'ARO_TRAIN_LIMIT')
_ENV_NAME = re.compile(r"""['"]((?:ARO|HF|MLX)_[A-Z0-9_]+)['"]""")

# Config names whose value changes every process, by construction.
VOLATILE_CONFIG = frozenset({'SESSION_ID', 'RUN_TIMESTAMP'})

# Third-party packages whose version decides what a generation produces.
VERSIONED_PACKAGES = ('mlx', 'mlx_lm', 'transformers')

# The runner itself, not what a stage computes: a stage that borrows
# StageOptions from stage_runner must not rerun because the resume logic
# below was edited.
RUNNER_MODULES = frozenset({'stage_runner', 'stage_graph', 'nb_exec'})


def _sha_text(text: str) -> str:
    return hashlib.sha256(text.encode('utf-8', 'replace')).hexdigest()


class DigestMemo:
    """Content digests remembered by (size, mtime_ns), persisted across runs.

    A checkout rewrites mtimes without changing content; the memo then rehashes
    and arrives at the same digest, so nothing reruns. A file whose stat is
    unchanged is not read at all.
    """

    def __init__(self, path=None):
        self.path = Path(path) if path else None
        self.entries = {}
        self._dirty = False
        if self.path and self.path.is_file():
            try:
                self.entries = json.loads(self.path.read_text())
            except (OSError, ValueError):
                self.entries = {}

    def file(self, path) -> str:
        path = Path(path)
        try:
            st = path.stat()
        except OSError:
            return 'missing'
        key = str(path.resolve())
        known = self.entries.get(key)
        if known and known[0] == st.st_size and known[1] == st.st_mtime_ns:
            return known[2]
        digest = self._read(path, st)
        self.entries[key] = [st.st_size, st.st_mtime_ns, digest]
        self._dirty = True
        return digest

    @staticmethod
    def _read(path, st):
        h = hashlib.sha256()
        try:
            with open(path, 'rb') as fh:
                if st.st_size > BIG_FILE:
                    h.update(f'big:{st.st_size}:{st.st_mtime_ns}'.encode())
                    h.update(fh.read(_EDGE))
                    fh.seek(-_EDGE, os.SEEK_END)
                    h.update(fh.read(_EDGE))
                else:
                    for chunk in iter(lambda: fh.read(1 << 20), b''):
                        h.update(chunk)
        except OSError:
            return 'unreadable'
        return h.hexdigest()

    def save(self):
        if not (self.path and self._dirty):
            return
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self.path.with_suffix('.tmp')
            tmp.write_text(json.dumps(self.entries))
            os.replace(tmp, self.path)
            self._dirty = False
        except OSError:
            pass   # a lost memo costs one rehash next run, nothing more


def _walk_files(root: Path):
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in EXCLUDE_NAMES)
        for name in sorted(filenames):
            if name not in EXCLUDE_NAMES:
                yield Path(dirpath) / name


def _is_glob(part: str) -> bool:
    return any(ch in part for ch in '*?[')


def digest_path(path, memo: DigestMemo) -> str:
    """Digest of a file, a directory tree, or a glob; 'missing' if absent."""
    path = Path(path)
    parts = path.parts
    if any(_is_glob(p) for p in parts):
        first = next(i for i, p in enumerate(parts) if _is_glob(p))
        anchor = Path(*parts[:first])
        pattern = str(Path(*parts[first:]))
        hits = sorted(p for p in anchor.glob(pattern) if p.is_file()
                      and not (set(p.relative_to(anchor).parts) & EXCLUDE_NAMES))
        h = hashlib.sha256()
        for p in hits:
            h.update(f'{p.relative_to(anchor)}\0{memo.file(p)}\n'.encode())
        return h.hexdigest() if hits else 'missing'
    if path.is_file():
        return memo.file(path)
    if path.is_dir():
        h = hashlib.sha256()
        n = 0
        for p in _walk_files(path):
            h.update(f'{p.relative_to(path)}\0{memo.file(p)}\n'.encode())
            n += 1
        return h.hexdigest() if n else 'empty'
    return 'missing'


def path_present(path) -> bool:
    """An output is present when it is a file, or a directory holding one."""
    path = Path(path)
    if path.is_file():
        return True
    if path.is_dir():
        return next(_walk_files(path), None) is not None
    return False


# ── knowledge_pairs.jsonl: one shared file, digested per writer ──────────────
# Most data stages append to the same file, each under its own `notebook` tag,
# and replace only their own rows on rerun. A whole-file digest would make every
# writer depend on every other; a per-tag digest lets 12 depend on what 01–11
# wrote and on nothing after it. Provenance carries the session id and a
# timestamp that differ on every run, so those are not part of a row's digest.

_VOLATILE_PROVENANCE = ('session_id', 'run_timestamp')
_pairs_memo = {}


def _canonical_row(line: str):
    try:
        rec = json.loads(line)
    except ValueError:
        return None, line.encode('utf-8', 'replace')
    if not isinstance(rec, dict):
        return None, line.encode('utf-8', 'replace')
    if '_metadata' in rec and 'instruction' not in rec and 'messages' not in rec:
        return '__metadata__', b''
    prov = rec.get('provenance')
    if isinstance(prov, dict):
        rec = dict(rec)
        rec['provenance'] = {k: v for k, v in prov.items()
                             if k not in _VOLATILE_PROVENANCE}
    return rec.get('notebook'), json.dumps(rec, sort_keys=True).encode()


def pair_tag_digests(pairs_file) -> dict:
    """{tag: (rows, digest)} for every writer tag in the pairs file."""
    pairs_file = Path(pairs_file)
    try:
        st = pairs_file.stat()
    except OSError:
        return {}
    key = (str(pairs_file), st.st_size, st.st_mtime_ns)
    if key in _pairs_memo:
        return _pairs_memo[key]
    hashes, counts = {}, {}
    with open(pairs_file, encoding='utf-8', errors='replace') as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            tag, canon = _canonical_row(line)
            if tag == '__metadata__':
                continue
            tag = str(tag)
            hashes.setdefault(tag, hashlib.sha256()).update(canon + b'\n')
            counts[tag] = counts.get(tag, 0) + 1
    result = {t: (counts[t], h.hexdigest()) for t, h in hashes.items()}
    _pairs_memo.clear()
    _pairs_memo[key] = result
    return result


def empty_pair_outputs(io, pairs_file):
    """The required `pairs:<TAG>` outputs of a stage that hold no rows.

    A stage that generates nothing usable still exits 0 — a teacher whose
    template stopped parsing, a prompt the model never answers in the
    expected format — and every later stage then trains on less without
    anyone being told. Optional outputs (`…?`) are exempt.
    """
    counts = pair_tag_digests(pairs_file)
    return [o[len('pairs:'):] for o in io.outputs
            if o.startswith('pairs:') and not o.endswith('?')
            and o[len('pairs:'):] not in ('<', '*')
            and counts.get(o[len('pairs:'):], (0, ''))[0] == 0]


def pairs_digest(pairs_file, tags) -> str:
    """One digest over the rows of `tags` ('*' for every tag)."""
    per_tag = pair_tag_digests(pairs_file)
    wanted = sorted(per_tag) if tags == '*' else sorted(set(tags))
    h = hashlib.sha256()
    for tag in wanted:
        rows, digest = per_tag.get(tag, (0, 'none'))
        h.update(f'{tag}\0{rows}\0{digest}\n'.encode())
    return h.hexdigest()


# ── What code a stage runs ───────────────────────────────────────────────────

def stage_code(path) -> str:
    """The executable text of a stage: a script, or a notebook's code cells."""
    path = Path(path)
    if path.suffix == '.ipynb':
        try:
            nb = json.loads(path.read_text())
        except (OSError, ValueError):
            return ''
        cells = [c for c in nb.get('cells', []) if c.get('cell_type') == 'code']
        return '\n# %%\n'.join(''.join(c.get('source', [])) for c in cells)
    try:
        return path.read_text()
    except OSError:
        return ''


def _parse(text):
    """ast for notebook-flavoured Python: IPython magics become `pass`."""
    lines = []
    for line in text.splitlines():
        stripped = line.lstrip()
        if stripped.startswith(('%', '!')):
            line = line[:len(line) - len(stripped)] + 'pass  # ' + stripped
        lines.append(line)
    source = '\n'.join(lines)
    try:
        return ast.parse(source)
    except SyntaxError:
        # One unparsable cell must not hide the other cells' imports.
        body = []
        for chunk in source.split('\n# %%\n'):
            try:
                body.extend(ast.parse(chunk).body)
            except SyntaxError:
                pass
        return ast.Module(body=body, type_ignores=[])


def _imported_modules(tree, text):
    names = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            names.update(a.name.split('.')[0] for a in node.names)
        elif isinstance(node, ast.ImportFrom) and node.module and not node.level:
            names.add(node.module.split('.')[0])
    # Modules reached by file name — `subprocess.run([python, SCRIPTS / 'x.py'])`
    # — or through importlib.
    names.update(re.findall(r"""['"]([A-Za-z_]\w*)\.py['"]""", text))
    names.update(re.findall(r"""import_module\(\s*['"]([A-Za-z_]\w*)""", text))
    return names


def _identifiers(tree, bare_names=True):
    """Names a module could be reading from config: bare names, `config.X`.

    Bare names count only where config's names are in scope bare — a stage
    notebook (`from config import *`). In a lib module a parameter called
    `hparams` is not config.hparams, and counting it would make half the
    pipeline depend on HPARAMS.
    """
    ids = set()
    star = any(isinstance(n, ast.ImportFrom) and n.module == 'config'
               and any(a.name == '*' for a in n.names) for n in ast.walk(tree))
    bare_names = bare_names or star
    for node in ast.walk(tree):
        if isinstance(node, ast.Name):
            if bare_names:
                ids.add(node.id)
        elif isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name) \
                and node.value.id in ('config', 'cfg', '_cfg', '_config'):
            ids.add(node.attr)
        elif isinstance(node, ast.ImportFrom) and node.module == 'config':
            ids.update(a.name for a in node.names)
    return ids


class _ConfigIndex:
    """config.py as top-level units: what each defines, what each reads."""

    def __init__(self, path):
        self.path = Path(path)
        self.text = self.path.read_text() if self.path.is_file() else ''
        tree = _parse(self.text)
        self.units = []          # (defines, refs, source)
        self.always = []         # side-effect statements: part of every closure
        for node in tree.body:
            src = ast.get_source_segment(self.text, node) or ast.dump(node)
            defines = self._defines(node)
            refs = {n.id for n in ast.walk(node) if isinstance(n, ast.Name)}
            if defines:
                self.units.append((defines, refs, src))
            elif not (isinstance(node, ast.Expr)
                      and isinstance(node.value, ast.Constant)):
                self.always.append((set(), refs, src))   # docstrings excluded
        self.by_name = {}
        for i, (defines, _r, _s) in enumerate(self.units):
            for name in defines:
                self.by_name.setdefault(name, []).append(i)

    @staticmethod
    def _defines(node):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            return {node.name}
        found = set()
        stack = [node]
        while stack:
            n = stack.pop()
            if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                found.add(n.name)
                continue           # a nested def's body is not module scope
            if isinstance(n, ast.Name) and isinstance(n.ctx, ast.Store):
                found.add(n.id)
            if isinstance(n, (ast.Import, ast.ImportFrom)):
                found.update((a.asname or a.name).split('.')[0] for a in n.names)
            stack.extend(ast.iter_child_nodes(n))
        return found

    def closure(self, used):
        """(names, source) of every config unit `used` reaches."""
        todo = [n for n in used if n in self.by_name]
        for _d, refs, _s in self.always:
            todo.extend(r for r in refs if r in self.by_name)
        seen_names, seen_units = set(), set()
        while todo:
            name = todo.pop()
            if name in seen_names:
                continue
            seen_names.add(name)
            for i in self.by_name.get(name, ()):
                if i not in seen_units:
                    seen_units.add(i)
                    todo.extend(r for r in self.units[i][1]
                                if r in self.by_name and r not in seen_names)
        self.last_units_source = '\n'.join(self.units[i][2]
                                           for i in sorted(seen_units))
        parts = [s for _d, _r, s in self.always]
        parts += [self.units[i][2] for i in sorted(seen_units)]
        return seen_names, '\n'.join(parts)


_config_index_memo = {}


def _config_index(path):
    key = (str(path), Path(path).stat().st_mtime_ns)
    if key not in _config_index_memo:
        _config_index_memo[key] = _ConfigIndex(path)
    return _config_index_memo[key]


def code_closure(stage_path, module_dirs, config_name='config'):
    """What a stage executes, beyond itself.

    Returns {'files': {path: digest}, 'config_names': set, 'config_source': str,
    'env_names': set, 'packages': set}. Every lib/ or scripts/ module the stage
    reaches through imports — its own or those of the config functions it
    calls — is included whole; config.py by the units that are used.
    """
    module_dirs = [Path(d) for d in module_dirs]

    def find(mod):
        for d in module_dirs:
            p = d / f'{mod}.py'
            if p.is_file():
                return p
        return None

    config_path = find(config_name)
    index = _config_index(config_path) if config_path else None
    files, used, texts, packages = {}, set(), [], set()
    config_names, config_source = set(), ''
    todo, seen = [Path(stage_path)], set()
    while True:
        while todo:
            path = todo.pop()
            key = str(path.resolve())
            if key in seen:
                continue
            seen.add(key)
            text = stage_code(path)
            texts.append(text)
            files[str(path)] = _sha_text(text)
            tree = _parse(text)
            used |= _identifiers(tree, bare_names=(path == Path(stage_path)))
            for mod in _imported_modules(tree, text):
                if mod in VERSIONED_PACKAGES:
                    packages.add(mod)
                skip = mod == config_name or mod in RUNNER_MODULES
                found = None if skip else find(mod)
                if found is not None:
                    todo.append(found)
        if index is None:
            break
        # Config's own functions import modules lazily (revalidate_corpus from
        # the pair gate); those are as much the stage's code as its own imports.
        config_names, config_source = index.closure(used)
        ctree = _parse(config_source)
        # Packages only from units the stage reaches by name: config's
        # import-time side effects (the generation heartbeat) touch mlx_lm in
        # every stage, and a stage that never generates does not depend on it.
        units_text = index.last_units_source
        for mod in _imported_modules(_parse(units_text), units_text):
            if mod in VERSIONED_PACKAGES:
                packages.add(mod)
        for mod in _imported_modules(ctree, config_source):
            skip = mod == config_name or mod in RUNNER_MODULES
            found = None if skip else find(mod)
            if found is not None and str(found.resolve()) not in seen:
                todo.append(found)
        if not todo:
            break
    texts.append(config_source)
    env_names = set()
    for text in texts:
        env_names.update(_ENV_NAME.findall(text))
    env_names -= VOLATILE_ENV
    return {'files': files, 'config_names': config_names,
            'config_source': config_source, 'env_names': env_names,
            'packages': packages}


def _package_version(name):
    try:
        from importlib import metadata
        return metadata.version(name.replace('_', '-'))
    except Exception:
        return 'absent'


def _unserialisable(obj):
    raise TypeError(type(obj).__name__)


def config_values(config_module, names):
    """JSON-able values of the config names a stage uses.

    The source of `MODEL_ID = resolve_model_id()` does not say which model it
    resolved to; the value does. A value naming a Hub model is followed by the
    snapshot revision in the local cache, so re-downloaded weights are a change.
    """
    out = {}
    if config_module is None:
        return out
    for name in sorted(names):
        if name in VOLATILE_CONFIG or name.startswith('__'):
            continue
        try:
            value = getattr(config_module, name)
        except Exception:
            continue
        if isinstance(value, Path):
            value = str(value)
        if isinstance(value, (str, int, float, bool)) or value is None:
            out[name] = value
        elif isinstance(value, (tuple, list, frozenset, set, dict)):
            if isinstance(value, (set, frozenset)):
                value = sorted(value, key=str)
            try:
                # No default=str: a compiled regex or a function renders with
                # its memory address, which differs in every process. Values
                # that are not plain data are covered by their source instead.
                text = json.dumps(value, sort_keys=True,
                                  default=lambda o: str(o) if isinstance(o, Path)
                                  else _unserialisable(o))
            except (TypeError, ValueError):
                continue
            out[name] = text if len(text) <= 4096 else _sha_text(text)
        if isinstance(value, str) and name.endswith('MODEL_ID') and '/' in value:
            resolver = getattr(config_module, 'local_model_path', None)
            try:
                snapshot = Path(resolver(value)) if resolver else None
            except Exception:
                snapshot = None
            if snapshot is not None and snapshot.is_dir():
                out[f'{name}@revision'] = snapshot.name
    return out


# ── Fingerprint, record, decide ──────────────────────────────────────────────

def state_dir(work_dir) -> Path:
    return Path(work_dir) / STATE_DIRNAME


def stage_fingerprint(stage_path, io, roots, memo, *, module_dirs, env=None,
                      config_module=None, earlier_tags=(), aro_digest=None):
    """Every component a stage's result depends on, digested separately."""
    import stage_graph
    env = os.environ if env is None else env
    closure = code_closure(stage_path, module_dirs)
    train = Path(roots.get('train', '.')).resolve()

    def rel(p):
        try:
            return str(Path(p).resolve().relative_to(train))
        except ValueError:
            return str(p)

    components = {f'code:{rel(p)}': d for p, d in sorted(closure['files'].items())}
    components['config'] = _sha_text(closure['config_source'])
    components['config-values'] = _sha_text(json.dumps(
        config_values(config_module, closure['config_names']),
        sort_keys=True, default=str))
    env_names = sorted(set(closure['env_names']) | set(ALWAYS_ENV)
                       | {s[4:] for s in io.inputs if s.startswith('env:')})
    components['env'] = _sha_text(json.dumps(
        {k: env.get(k) for k in env_names}, sort_keys=True))
    if closure['packages']:
        components['packages'] = _sha_text(json.dumps(
            {p: _package_version(p) for p in sorted(closure['packages'])}))
    for spec in io.inputs:
        if not spec.startswith('env:'):
            components[f'in:{spec}'] = stage_graph.digest_spec(
                spec, roots, memo, earlier_tags=earlier_tags,
                aro_digest=aro_digest)
    return components


def fingerprint_of(components) -> str:
    return _sha_text(json.dumps(components, sort_keys=True))


def load_state(directory, name):
    try:
        state = json.loads((Path(directory) / f'{name}.json').read_text())
    except (OSError, ValueError):
        return None
    return state if state.get('version') == STATE_VERSION else None


def clear_state(directory):
    """Forget every completion record (--fresh)."""
    directory = Path(directory)
    removed = 0
    if directory.is_dir():
        for p in directory.glob('*.json'):
            try:
                p.unlink()
                removed += 1
            except OSError:
                pass
    return removed


def output_snapshot(io, roots, memo):
    """What a stage produced, as recorded on success."""
    import stage_graph
    return {spec.rstrip('?'): stage_graph.digest_spec(spec.rstrip('?'), roots, memo)
            for spec in io.outputs}


def outputs_missing(io, roots, recorded):
    """Declared outputs that are gone, or pair rows that changed under us."""
    import stage_graph
    missing = []
    for spec in io.outputs:
        optional = spec.endswith('?')
        bare = spec.rstrip('?')
        kind, target = stage_graph.resolve_spec(bare, roots)
        if kind == 'pairs':
            # The rows a stage wrote are its output; 01_init wiping the file,
            # or a writer cleaning the wrong tag, makes them not so.
            if pairs_digest(roots['pairs_file'], [target]) != recorded.get(bare):
                missing.append(bare)
        elif kind == 'path' and not optional and not path_present(target):
            missing.append(bare)
    return missing


def cache_decision(name, components, io, roots, directory, *, force=False,
                   enabled=True):
    """('cached', reason) or ('run', reason) for one stage."""
    if not enabled:
        return 'run', 'stage cache disabled (--no-cache)'
    if force:
        return 'run', 'forced (--force)'
    if not io.cacheable:
        return 'run', io.uncacheable_reason or 'not cacheable'
    state = load_state(directory, name)
    if state is None:
        return 'run', 'no completion record'
    if state.get('fingerprint') != fingerprint_of(components):
        old = state.get('components', {})
        changed = sorted(k for k in set(old) | set(components)
                         if old.get(k) != components.get(k))
        shown = ', '.join(changed[:4]) + (' …' if len(changed) > 4 else '')
        return 'run', f'changed: {shown}' if changed else 'fingerprint changed'
    gone = outputs_missing(io, roots, state.get('outputs', {}))
    if gone:
        return 'run', f'output missing or changed: {", ".join(gone[:4])}'
    return 'cached', f'unchanged since {state.get("finished_at", "?")}'


def record_success(name, components, io, roots, memo, directory, *,
                   duration=None, earlier_tags=(), aro_digest=None):
    """Write the completion record. Only ever called after a stage succeeded.

    `components` is the fingerprint taken BEFORE the stage ran: code edited
    while a 37-hour stage was running must not be recorded as the code that
    produced its output. The exception is an input the stage itself rewrites
    (07 adds its adapter path to knowledge.json); that one is taken after, or
    the stage would look changed by its own hand on every run.
    """
    import stage_graph
    components = dict(components)
    for spec in set(io.inputs) & {o.rstrip('?') for o in io.outputs}:
        components[f'in:{spec}'] = stage_graph.digest_spec(
            spec, roots, memo, earlier_tags=earlier_tags, aro_digest=aro_digest)
    state = {
        'version': STATE_VERSION,
        'stage': name,
        'fingerprint': fingerprint_of(components),
        'components': components,
        'outputs': output_snapshot(io, roots, memo),
        'finished_at': time.strftime('%Y-%m-%dT%H:%M:%S'),
        'duration': duration,
    }
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    tmp = directory / f'{name}.json.tmp'
    tmp.write_text(json.dumps(state, indent=1, sort_keys=True))
    os.replace(tmp, directory / f'{name}.json')
    memo.save()
    return state


def parse_stage_list(raw):
    """'11,14b, 22' → {'11', '14b', '22'} — the --force / --skip spelling."""
    return {s.strip().split("_")[0] for s in (raw or "").split(",") if s.strip()}
