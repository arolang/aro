"""The repository's example applications as executable ground truth.

`Examples/<Name>/` is an application directory with an `expected.txt` (its
executable contract: a `# Type:` / `# Command:` header, `---`, then the
transcript), a `test.hint` (how the integration harness runs it) and usually a
`plan.md` (the prompt it was written from). That makes each one a verified
program in the strongest sense the pipeline has — it runs and prints what the
contract says — and three data stages build on exactly that:

* 35 mutates them into check-passing, output-changing negatives (GitLab #927);
* 39 pairs them with a Python/Go program that prints the same thing (#929);
* 36 turns plan.md → the whole application into a spec→app pair (#797).

`runnable()` is deliberately strict: a console application that terminates
on its own, needs no plugin, no stub server, no pre-script and no arguments.
Everything here runs through lib/sandbox.py, in a throwaway copy of the
application directory, with ARO_NO_DEFER=1 so two runs print the same thing.
"""

from __future__ import annotations

import re
import subprocess
from dataclasses import dataclass, field
from pathlib import Path

import paths

EXAMPLES_DIR = paths.REPO_ROOT / 'Examples'

# Files that describe an example rather than being part of it.
_META_FILES = {'expected.txt', 'test.hint', 'README.md', 'plan.md', '.gitignore'}
_TEXT_SUFFIXES = {'.aro', '.yaml', '.yml', '.store', '.json', '.csv', '.txt',
                  '.md', '.html', '.htm', '.tpl', '.tsv', '.xml', '.toml'}
_HINT_BLOCKERS = ('pre-script', 'test-script', 'workdir', 'keep-alive', 'skip',
                  'random-output', 'request-delay', 'include-server-output')


@dataclass
class ExampleApp:
    name: str
    dir: Path
    files: dict                       # relative path -> text: the application
    expected: str = ''                # transcript body (after the header)
    header: dict = field(default_factory=dict)
    hint: dict = field(default_factory=dict)
    plan: str = ''

    @property
    def aro_files(self):
        return {k: v for k, v in self.files.items() if k.endswith('.aro')}

    @property
    def match_mode(self):
        return 'occurrence' if str(self.hint.get('occurrence-check')).lower() == 'true' \
            else 'strict'


def parse_expected(text: str):
    """(header, body) of an expected.txt."""
    header, body = {}, text or ''
    lines = (text or '').split('\n')
    for i, line in enumerate(lines):
        if line.strip() == '---':
            for h in lines[:i]:
                m = re.match(r'^#\s*([A-Za-z-]+):\s*(.*)$', h)
                if m:
                    header[m.group(1).lower()] = m.group(2).strip()
            body = '\n'.join(lines[i + 1:])
            break
    return header, body


def parse_hint(text: str) -> dict:
    hint = {}
    for line in (text or '').splitlines():
        line = line.strip()
        if not line or line.startswith('#') or ':' not in line:
            continue
        k, v = line.split(':', 1)
        hint[k.strip().lower()] = v.strip()
    return hint


def load(directory) -> ExampleApp | None:
    d = Path(directory)
    exp = d / 'expected.txt'
    if not exp.exists():
        return None
    files = {}
    for f in sorted(d.rglob('*')):
        if not f.is_file() or f.suffix.lower() not in _TEXT_SUFFIXES:
            continue
        rel = str(f.relative_to(d))
        if rel in _META_FILES or rel.startswith('.') or '/.' in rel:
            continue
        try:
            files[rel] = f.read_text()
        except UnicodeDecodeError:
            continue
    header, body = parse_expected(exp.read_text(errors='replace'))
    hint = parse_hint((d / 'test.hint').read_text()) if (d / 'test.hint').exists() else {}
    plan = (d / 'plan.md').read_text() if (d / 'plan.md').exists() else ''
    return ExampleApp(d.name, d, files, body, header, hint, plan)


def discover(root=None) -> list:
    root = Path(root) if root else EXAMPLES_DIR
    apps = []
    for d in sorted(p for p in root.iterdir() if p.is_dir()):
        app = load(d)
        if app is not None and app.aro_files:
            apps.append(app)
    return apps


def runnable(app: ExampleApp):
    """(ok, reason): can `aro run` finish this one on its own, offline?"""
    if (app.dir / 'Plugins').exists() or (app.dir / 'plugins').exists():
        return False, 'needs a plugin'
    kind = app.header.get('type', 'console').lower()
    if kind != 'console':
        return False, f'type {kind}'
    command = app.header.get('command', '')
    if command and not re.fullmatch(r'aro run \./Examples/[\w-]+/?', command):
        return False, 'needs arguments or a different command'
    for k in _HINT_BLOCKERS:
        if k in app.hint and app.hint[k].lower() not in ('false', 'no', ''):
            return False, f'test.hint {k}'
    if app.hint.get('mode', 'both') == 'test':
        return False, 'test-only example'
    if app.hint.get('type', 'console') not in ('console',):
        return False, f'test.hint type {app.hint.get("type")}'
    joined = '\n'.join(app.aro_files.values())
    import aro_oracle
    if aro_oracle.is_server_program(joined):
        return False, 'waits for events'
    if not app.expected.strip():
        return False, 'empty expected.txt'
    return True, ''


def run_files(files: dict, timeout=20, argv=(), binary=None):
    """`aro run` an application given as {relative path: text}.

    Returns (returncode | None, output). None means it did not finish (no
    binary, or the timeout).
    """
    import aro_oracle
    import sandbox
    binary = binary or aro_oracle.aro_bin()
    if not binary:
        return None, 'aro_not_found'
    with sandbox.program_dir(None, files) as workdir:
        try:
            r = sandbox.sandboxed_run([binary, 'run', str(workdir), *argv],
                                      workdir, timeout=timeout,
                                      env_extra={'ARO_NO_DEFER': '1'})
        except subprocess.TimeoutExpired:
            return None, f'timeout after {timeout}s'
        except OSError as exc:
            return None, f'aro_not_runnable: {exc}'
    return r.returncode, (r.stdout or '') + (r.stderr or '')


def check_files(files: dict, binary=None, timeout=20):
    """(ok | None, output) of `aro check` on the application; cached."""
    import aro_oracle
    import gen_cache
    import sandbox
    binary = binary or aro_oracle.aro_bin()
    if not binary:
        return None, 'aro_not_found'
    with sandbox.program_dir(None, files) as workdir:
        try:
            r = gen_cache.aro_check_dir(workdir, timeout=timeout, binary=binary)
        except subprocess.TimeoutExpired:
            return False, 'timeout'
    return r.returncode == 0, (r.stdout or '') + (r.stderr or '')


def test_files(files: dict, binary=None, timeout=60):
    """(ok | None, output) of `aro test`; None when there are no tests."""
    import aro_oracle
    import sandbox
    binary = binary or aro_oracle.aro_bin()
    if not binary:
        return None, 'aro_not_found'
    with sandbox.program_dir(None, files) as workdir:
        try:
            r = sandbox.sandboxed_run([binary, 'test', str(workdir)], workdir,
                                      timeout=timeout)
        except subprocess.TimeoutExpired:
            return False, f'timeout after {timeout}s'
    out = (r.stdout or '') + (r.stderr or '')
    if 'No tests found' in out:
        return None, out
    return r.returncode == 0, out


def warnings_of(check_output: str) -> list:
    """The warning lines of an `aro check` transcript, position-free."""
    out = []
    for line in (check_output or '').splitlines():
        m = re.search(r'warning:\s*(.*)$', line)
        if m:
            out.append(m.group(1).strip())
    return sorted(out)


def verify(app: ExampleApp, timeout=20):
    """(ok, output, reason): the example runs and matches its expected.txt."""
    import functional_eval
    rc, out = run_files(app.files, timeout=timeout)
    if rc is None:
        return False, out, out
    if rc != 0 and str(app.hint.get('allow-error')).lower() != 'true':
        return False, out, f'exit {rc}'
    ok, why = functional_eval.matches(out, app.expected, mode=app.match_mode)
    return ok, out, why
