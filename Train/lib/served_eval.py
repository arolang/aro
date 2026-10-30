"""Evaluate a model through `aro ask` itself — the path users run (GitLab #931).

NB26 and NB27 used to build each prompt in Python with `apply_chat_template`,
the trained system prompt and no tools. Users get something else: the prompt
`aro ask` resolves, the tool schemas, the `OPEN FILE` and context injection,
the self-repair loop, the `/no_think` retries and the MLX history shape. A
gate that measured the Python path certified a system nobody runs, and the
distance between the two was invisible.

`ServedPathEvaluator` runs one benchmark task as one `aro ask` invocation of
the real binary, against a candidate model directory, inside a throwaway
project directory:

    evaluator = ServedPathEvaluator(QUANT_DIR)
    summary, rows = functional_eval.run_benchmark(tasks, evaluator)

Each call returns `{'reply', 'trajectory', 'workspace', 'repairs',
'telemetry', 'mode', 'error'}`, which `functional_eval.run_benchmark` grades:
the reply's ARO when it printed some, the `.aro` files the agent left in its
project when it wrote them instead, and the tool trajectory for the `tools`
job.

Three modes, chosen once per evaluator and recorded on every row:

  * `json`  — `aro ask --json`: one JSON object with the final reply, the tool
              trajectory, the repair attempts and telemetry. The served path,
              fully observed. Used whenever the binary's `aro ask --help`
              lists `--json`.
  * `text`  — `aro ask --yes --stats`: the served path, but only the answer
              and the files are observable, not the trajectory, so the `tools`
              job is unmeasured. Opt-in (`ARO_SERVED_EVAL_MODE=text`), because
              it costs a model load per task for half the information.
  * `mlx`   — the in-process generation the notebooks always did, kept as the
              fallback when the binary has no `--json`. It measures the MODEL,
              not the served system, and says so loudly — on stderr when the
              evaluator is built and in every row's `mode`, so a release gate
              can never mistake it for the served score.

The `--json` contract this module reads (the Swift side owns the schema; the
parser below is lenient about key names so the two can converge):

    {
      "reply": "final answer text, <think> stripped",
      "trajectory": [{"tool": "aro_check", "arguments": {...},
                      "ok": true, "result": "..."}],
      "repairs": [{"attempt": 1, "diagnostic": "..."}],   # or a count
      "telemetry": {"backend": "mlx-native", "prompt_tokens": 0,
                    "completion_tokens": 0, "turns": 0, "seconds": 0.0},
      "system_prompt": {"source": "...", "sha256": "..."}  # optional
    }

The sandbox: the project directory holds only the task's files and fixtures;
`HOME`, `TMPDIR` and the XDG dirs point inside it (`sandbox.sandbox_env`), so
the operator's MCP configuration, `.context` and HF cache are out of reach,
and `HF_HOME` holds one link — `<model_id with / → -->` → the candidate
directory — which is exactly where `ModelManager` looks for an installed
model. Nothing is downloaded. `--no-mcp` keeps the run hermetic.

The system prompt is *not* injected: `aro ask` resolves it the way it does
for a user, which is the point. Pass `system_prompt=<path>` only to measure a
specific prompt (it sets `ARO_SYSTEM_PROMPT_FILE`, the CLI's own override).
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from functools import lru_cache
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import sandbox  # noqa: E402

MODES = ('json', 'text', 'mlx')
MODE_ENV = 'ARO_SERVED_EVAL_MODE'

# The id the candidate is installed under inside the sandbox. Deliberately not
# a Hub id: ModelManager's update check must find nothing to update.
DEFAULT_MODEL_ID = 'aro-candidate/local'

# One task may run a tool loop of up to 25 turns on an 8B model; ten minutes
# is generous and still bounds a hung invocation.
DEFAULT_TIMEOUT = 600

# Files the agent leaves in its project that are worth grading. `.context*` is
# the conversation record, not the answer.
_WORKSPACE_SUFFIXES = ('.aro', '.yaml', '.yml', '.json', '.txt', '.md', '.store')
_WORKSPACE_MAX_BYTES = 256 * 1024


def resolve_aro(aro=None):
    """The binary to evaluate: explicit, then ARO_BIN, then aro_oracle's
    resolution (a worktree build before PATH)."""
    if aro:
        return str(aro)
    import aro_oracle
    return aro_oracle.aro_bin() or 'aro'


@lru_cache(maxsize=8)
def ask_help(aro):
    """`aro ask --help`, or '' when the binary cannot answer."""
    try:
        r = subprocess.run([aro, 'ask', '--help'], capture_output=True,
                           text=True, timeout=30,
                           stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired):
        return ''
    return (r.stdout or '') + (r.stderr or '')


def supports_json(aro):
    """Does this build have the one-shot `--json` mode?"""
    return '--json' in ask_help(aro)


def resolve_mode(aro, requested=None):
    """(mode, note). `requested` or $ARO_SERVED_EVAL_MODE wins when it can be
    honoured; otherwise json when the binary has it, else the mlx fallback."""
    requested = requested or os.environ.get(MODE_ENV) or None
    if requested and requested not in MODES:
        raise ValueError(f'unknown served-eval mode {requested!r}: {MODES}')
    has_json = supports_json(aro)
    if requested == 'json' and not has_json:
        raise RuntimeError(
            f'{aro} has no `aro ask --json`; build a binary that does, or '
            f'unset {MODE_ENV} to fall back')
    if requested:
        return requested, ''
    if has_json:
        return 'json', ''
    return 'mlx', (
        f'`aro ask --json` is not available in {aro} — falling back to '
        'IN-PROCESS mlx generation. This measures the MODEL, not the system '
        'users run (no tools, no repair loop, the Python-side prompt). The '
        'served-path score is NOT measured and must not be read as one '
        '(GitLab #931).')


def loud(note, stream=None):
    """Print a note nobody scrolling a log can miss."""
    stream = stream or sys.stderr
    bar = '!' * 78
    stream.write(f'\n{bar}\n! SERVED-PATH EVALUATION: {note}\n{bar}\n\n')
    stream.flush()


def sanitized_model_dir_name(model_id):
    """ModelManager.modelDirectory(for:) — `/` becomes `--`."""
    return model_id.replace('/', '--')


def parse_json_reply(stdout):
    """The `--json` object, tolerant of log lines printed before it.

    Returns a dict with the keys this module promises, whatever names the
    binary used for them.
    """
    text = (stdout or '').strip()
    obj = None
    try:
        obj = json.loads(text)
    except ValueError:
        # The last line that parses as an object: a backend may still print
        # a progress line to stdout ahead of the payload.
        for line in reversed(text.splitlines()):
            line = line.strip()
            if line.startswith('{'):
                try:
                    obj = json.loads(line)
                    break
                except ValueError:
                    continue
    if not isinstance(obj, dict):
        raise ValueError('no JSON object in `aro ask --json` output')

    def first(*keys, default=None):
        for k in keys:
            if k in obj and obj[k] is not None:
                return obj[k]
        return default

    steps = []
    for s in first('trajectory', 'tool_calls', 'tools', 'steps', default=[]) or []:
        if not isinstance(s, dict):
            continue
        fn = s.get('function') if isinstance(s.get('function'), dict) else {}
        name = s.get('tool') or s.get('name') or fn.get('name') or ''
        args = s.get('arguments', fn.get('arguments', {}))
        if isinstance(args, str):
            try:
                args = json.loads(args)
            except ValueError:
                args = {'raw': args}
        ok = s.get('ok')
        if ok is None and 'error' in s:
            ok = not s.get('error')
        steps.append({'tool': name, 'arguments': args, 'ok': ok,
                      'result': str(s.get('result', s.get('output', '')))[:2000]})
    repairs = first('repairs', 'repair_attempts', default=[])
    return {
        'reply': str(first('reply', 'answer', 'final', 'text', 'content',
                           default='') or ''),
        'trajectory': steps,
        'repairs': repairs,
        'telemetry': first('telemetry', 'stats', default={}) or {},
        'system_prompt': first('system_prompt', default=None),
    }


def collect_workspace(project, seeded):
    """Text files the agent created or changed in its project."""
    out = {}
    project = Path(project)
    for path in sorted(project.rglob('*')):
        if not path.is_file():
            continue
        rel = path.relative_to(project).as_posix()
        if '/.' in f'/{rel}':
            continue        # .context, .context.index, .aro-cache, …
        if path.suffix not in _WORKSPACE_SUFFIXES:
            continue
        if path.stat().st_size > _WORKSPACE_MAX_BYTES:
            continue
        try:
            content = path.read_text()
        except (OSError, UnicodeDecodeError):
            continue
        if seeded.get(rel) == content:
            continue        # a task file the agent never touched
        out[rel] = content
    return out


class ServedPathEvaluator:
    """`generate` for functional_eval.run_benchmark, through `aro ask`.

    model_dir: the candidate (MLX safetensors directory, or a directory
        holding a GGUF for the llama.cpp backend).
    aro: the binary; ARO_BIN / a worktree build / PATH when omitted.
    mode: 'json' | 'text' | 'mlx'; resolved from the binary when omitted.
    fallback_generate: callable(prompt) -> reply for the mlx mode. The
        notebooks pass the in-process generator they already have loaded.
    """

    wants_task = True

    def __init__(self, model_dir, aro=None, mode=None, fallback_generate=None,
                 model_id=DEFAULT_MODEL_ID, temperature=0.2,
                 timeout=DEFAULT_TIMEOUT, system_prompt=None, no_think=False,
                 extra_env=None, keep_sandboxes=False, quiet=False,
                 _runner=subprocess.run):
        self.model_dir = Path(model_dir).resolve()
        self.aro = resolve_aro(aro)
        self.mode, self.note = resolve_mode(self.aro, mode)
        self.fallback_generate = fallback_generate
        self.model_id = model_id
        self.temperature = temperature
        self.timeout = timeout
        self.system_prompt = system_prompt
        self.no_think = no_think
        self.extra_env = dict(extra_env or {})
        self.keep_sandboxes = keep_sandboxes
        self._runner = _runner
        self.calls = 0
        self.failures = 0
        if self.note and not quiet:
            loud(self.note)
        if self.mode == 'mlx' and self.fallback_generate is None:
            self.fallback_generate = _mlx_generator(self.model_dir)

    @property
    def served(self):
        """True when the scores are of the served system."""
        return self.mode in ('json', 'text')

    def describe(self):
        return {'mode': self.mode, 'served': self.served, 'aro': self.aro,
                'model_dir': str(self.model_dir), 'note': self.note}

    # ── one task ────────────────────────────────────────────────────────────

    def command(self, prompt):
        argv = [self.aro, 'ask', '--yes', '--no-mcp',
                '--model', self.model_id,
                '--temperature', str(self.temperature)]
        if self.no_think:
            argv.append('--no-think')
        argv.append('--json' if self.mode == 'json' else '--stats')
        argv.append(prompt)
        return argv

    def _install(self, root):
        """HF_HOME/<sanitized id> → the candidate, the way ModelManager finds
        an installed model."""
        hf_home = Path(root) / 'hf'
        target = hf_home / sanitized_model_dir_name(self.model_id)
        target.mkdir(parents=True, exist_ok=True)
        # A real directory of per-file links, not one link to the directory:
        # the MLX loader enumerates `*.safetensors` without following a
        # directory symlink, finds no weights, and fails with "Key … not
        # found". Nothing is copied, so a 7 GB candidate costs nothing here.
        for src in self.model_dir.rglob('*'):
            if not src.is_file():
                continue
            rel = src.relative_to(self.model_dir)
            if rel.name == '.commit_sha':
                continue
            dst = target / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            if not dst.exists():
                dst.symlink_to(src.resolve())
        return hf_home

    @staticmethod
    def _bridge_metallib(home):
        """The one thing from the real HOME the binary needs: MLX's shader
        library, which a dev build looks for in ~/.cache/aro/mlx/ when it has
        none beside itself (NativeMLXBackend.ensureMetalLib). Linked, not
        copied, and only that file."""
        real = Path.home() / '.cache' / 'aro' / 'mlx' / 'mlx.metallib'
        if real.exists():
            target = Path(home) / '.cache' / 'aro' / 'mlx' / 'mlx.metallib'
            target.parent.mkdir(parents=True, exist_ok=True)
            if not target.exists():
                target.symlink_to(real)

    def __call__(self, task):
        task = task if isinstance(task, dict) else {'prompt': str(task)}
        prompt = task['prompt']
        self.calls += 1
        if self.mode == 'mlx':
            t0 = time.time()
            try:
                reply = self.fallback_generate(prompt)
                err = None
            except Exception as e:      # one bad generation is one failed task
                reply, err = '', f'{type(e).__name__}: {e}'
                self.failures += 1
            return {'reply': reply or '', 'trajectory': None, 'workspace': {},
                    'repairs': None, 'mode': 'mlx', 'error': err,
                    'telemetry': {'seconds': round(time.time() - t0, 2)}}

        root = Path(tempfile.mkdtemp(prefix='aro-served-'))
        try:
            # HOME and TMPDIR live beside the project, not in it: the agent
            # lists its project, and a stray home/ would be part of the answer.
            sandbox.prepare_workdir(root)
            self._bridge_metallib(root / 'home')
            project = root / 'project'
            project.mkdir()
            seeded = {}
            # `seed_files` is the project the agent starts from (a broken
            # main.aro to fix in place); unlike `files` it is not merged back
            # over the agent's work when grading.
            for name, content in {**(task.get('seed_files') or {}),
                                  **(task.get('files') or {}),
                                  **(task.get('fixtures') or {})}.items():
                target = project / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content)
                seeded[name] = content
            extra = {'HF_HOME': str(self._install(root)),
                     'ARO_BIN': self.aro, **self.extra_env}
            if self.system_prompt:
                extra['ARO_SYSTEM_PROMPT_FILE'] = str(self.system_prompt)
            env = sandbox.sandbox_env(root, extra=extra)
            env['PWD'] = str(project)
            t0 = time.time()
            try:
                r = self._runner(self.command(prompt), cwd=str(project), env=env,
                                 capture_output=True, text=True,
                                 timeout=self.timeout, stdin=subprocess.DEVNULL)
                stdout, stderr, code = r.stdout or '', r.stderr or '', r.returncode
                err = None if code == 0 else f'exit {code}: {stderr.strip()[-1500:]}'
            except subprocess.TimeoutExpired:
                stdout, stderr, err = '', '', f'no answer within {self.timeout}s'
            except OSError as e:
                stdout, stderr, err = '', '', f'could not run {self.aro}: {e}'
            seconds = round(time.time() - t0, 2)

            out = {'reply': '', 'trajectory': None, 'repairs': None,
                   'telemetry': {'seconds': seconds}, 'mode': self.mode,
                   'error': err}
            if self.mode == 'json' and stdout.strip():
                try:
                    parsed = parse_json_reply(stdout)
                    out.update(parsed)
                    out['telemetry'] = {'seconds': seconds,
                                        **(parsed.get('telemetry') or {})}
                except ValueError as e:
                    out['error'] = (err + '; ' if err else '') + str(e)
            elif self.mode == 'text':
                out['reply'] = stdout.strip()
                out['telemetry']['stats'] = stderr.strip()[-2000:]
            if out['error']:
                self.failures += 1
            out['workspace'] = collect_workspace(project, seeded)
            return out
        finally:
            if not self.keep_sandboxes:
                shutil.rmtree(root, ignore_errors=True)


def _mlx_generator(model_dir, max_tokens=600):
    """The in-process fallback when the caller has none of its own: load the
    model with mlx_lm and prompt it the way NB27 always has."""
    import config  # noqa: F401 — heavy; only reached in the fallback
    load_fn, generate_fn, _ = config.ensure_mlx_lm()
    model, tokenizer = load_fn(str(model_dir))
    bundled = Path(model_dir) / 'aro_system_prompt.txt'
    system = (bundled.read_text() if bundled.exists()
              else config.build_system_prompt(config.load_knowledge()))

    def generate(prompt):
        msgs = [{'role': 'system', 'content': system},
                {'role': 'user', 'content': prompt}]
        text = tokenizer.apply_chat_template(msgs, tokenize=False,
                                             add_generation_prompt=True)
        return generate_fn(model, tokenizer, prompt=text,
                           max_tokens=max_tokens, verbose=False)

    return generate


# ── Reporting ────────────────────────────────────────────────────────────────

def served_rows(fn_rows, mode):
    """Per-task rows for release_gate: `served_pass` under `served:<id>` when
    the evaluator ran the served path, `model_pass` under `model:<id>` when it
    fell back — never both, so the gate can never read a model score as a
    served one, and a fallback run cannot pair with a served baseline."""
    served = mode in ('json', 'text')
    flag, prefix = ('served_pass', 'served') if served else ('model_pass', 'model')
    out = []
    for r in fn_rows:
        if r.get('passed') is None:
            continue    # unreachable: not a pass and not a fail
        out.append({'id': f'{prefix}:{r["id"]}', 'cat': 'functional',
                    'job': r.get('job', 'write'), flag: bool(r['passed']),
                    'served_mode': mode})
    return out


def skew_report(served_summary, model_summary):
    """The train/serve gap: served-path pass rate minus model-path pass rate,
    overall and per job. Negative means users get less than the model card
    says (GitLab #931)."""
    def rate(s, job=None):
        if not s:
            return None
        block = (s.get('by_job') or {}).get(job) if job else s.get('pass_rate')
        return (block or {}).get('rate')

    jobs = sorted(set((served_summary or {}).get('by_job', {}))
                  | set((model_summary or {}).get('by_job', {})))
    out = {'overall': None, 'by_job': {}}
    for job in [None] + jobs:
        s, m = rate(served_summary, job), rate(model_summary, job)
        entry = {'served': s, 'model': m,
                 'gap': (s - m) if s is not None and m is not None else None}
        if job is None:
            out['overall'] = entry
        else:
            out['by_job'][job] = entry
    return out


def format_skew(report):
    def pct(v):
        return f'{v:6.1%}' if isinstance(v, (int, float)) else '     —'

    lines = ['                served   model     gap']
    rows = [('overall', report.get('overall') or {})]
    rows += sorted((report.get('by_job') or {}).items())
    for name, e in rows:
        gap = e.get('gap')
        g = f'{gap:+6.1%}' if isinstance(gap, (int, float)) else '     —'
        lines.append(f'  {name:<12} {pct(e.get("served"))}  {pct(e.get("model"))}  {g}')
    return '\n'.join(lines)


def _main(argv=None):
    import argparse
    import functional_eval

    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('model_dir')
    ap.add_argument('--aro', default=None)
    ap.add_argument('--mode', choices=MODES, default=None)
    ap.add_argument('--suite', default='release', choices=('core', 'release'))
    ap.add_argument('--jobs', default=None, help='comma-separated job filter')
    ap.add_argument('--limit', type=int, default=None, help='first N tasks')
    ap.add_argument('--out', default=None, help='write rows + summary here')
    args = ap.parse_args(argv)

    jobs = args.jobs.split(',') if args.jobs else None
    tasks = functional_eval.load_tasks(suite=args.suite, jobs=jobs)
    if args.limit:
        tasks = tasks[:args.limit]
    ev = ServedPathEvaluator(args.model_dir, aro=args.aro, mode=args.mode)
    summary, rows = functional_eval.run_benchmark(tasks, ev)
    summary['evaluator'] = ev.describe()
    print(json.dumps({k: v for k, v in summary.items()}, indent=2, default=str))
    if args.out:
        Path(args.out).write_text(json.dumps({'summary': summary, 'rows': rows},
                                             indent=2, default=str))
    return 0


if __name__ == '__main__':  # pragma: no cover
    raise SystemExit(_main())
