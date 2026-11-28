"""The forge actor: real `aro ask --json --batch`, sandboxed, cached,
restarted after a hang (GitLab #946). The binary is faked here."""

import json
import threading

import pytest

import aro_oracle
import gen_cache
import served_eval
from forge import actor as A


class FakeProc:
    """A `aro ask --json --batch` stand-in: answers each stdin line by
    `respond(request) -> record | None` (None = hang)."""

    def __init__(self, argv, respond, calls, **kw):
        self.argv = argv
        self.kw = kw
        self.returncode = None
        self._lines = []
        self._respond = respond
        self._done = threading.Event()
        calls.append(self)

        class In:
            def __init__(s):
                s.buf = []

            def write(s, text):
                s.buf.append(text)

            def close(s):
                for line in ''.join(s.buf).splitlines():
                    req = json.loads(line)
                    self._lines.append(req)
                self._done.set()

        self.stdin = In()
        self.stderr = iter(())
        self.stdout = self._stdout()

    def _stdout(self):
        self._done.wait(5)
        for req in self._lines:
            rec = self._respond(req)
            if rec is None:
                threading.Event().wait(10)       # hang; killed by the actor
                return
            yield json.dumps(rec) + '\n'
        self.returncode = 0

    def kill(self):
        self.returncode = -9

    def wait(self, timeout=None):
        return self.returncode


@pytest.fixture
def model_dir(tmp_path, monkeypatch):
    monkeypatch.setattr(served_eval, 'supports_json', lambda aro: True)
    d = tmp_path / 'model'
    d.mkdir()
    (d / 'config.json').write_text('{}')
    (d / 'model.safetensors').write_text('x')
    return d


def _task(i, **kw):
    return dict({'id': f't{i}', 'job': 'write', 'cls': 'c', 'prompt': f'write {i}',
                 'grade_by': 'run_ok'}, **kw)


def _make(model_dir, respond, calls, tmp_path, **kw):
    def popen(argv, **pkw):
        return FakeProc(argv, respond, calls, **pkw)
    cache = gen_cache.GenCache(tmp_path / 'gen.sqlite')
    return A.BatchActor(model_dir, aro='/bin/true', cache=cache, round_id='r0001',
                        _popen=popen, **kw)


def test_batch_requests_one_project_each_with_the_bounds(model_dir, tmp_path):
    calls = []

    def respond(req):
        # The agent writes its answer into its own project.
        from pathlib import Path
        (Path(req['cwd']) / 'main.aro').write_text(f'(* {req["id"]} *)')
        return {'id': req['id'], 'reply': 'done', 'first_answer': 'draft',
                'trajectory': [{'tool': 'write_file', 'arguments': {'path': 'main.aro'},
                                'ok': True}],
                'messages': [{'role': 'user', 'content': 'x'}], 'events': [],
                'tally': {}, 'telemetry': {'seconds': 1.5}, 'error': None}

    actor = _make(model_dir, respond, calls, tmp_path, k=2, max_tokens=256,
                  max_rounds=3, no_think=True)
    tasks = [_task(1, seed_files={'data.txt': 'a\n'}), _task(2)]
    samples = actor.run(tasks)
    assert len(calls) == 1                          # one process, model loaded once
    argv = calls[0].argv
    for flag in ('--json', '--batch', '--yes', '--no-mcp', '--no-think'):
        assert flag in argv
    assert argv[argv.index('--max-tokens') + 1] == '256'
    assert argv[argv.index('--max-rounds') + 1] == '3'
    reqs = calls[0]._lines
    assert len(reqs) == 4 and all(r['fresh'] is True for r in reqs)
    assert len({r['cwd'] for r in reqs}) == 4       # a project per attempt
    env = calls[0].kw['env']
    assert env['HF_HOME'].startswith(calls[0].kw['cwd'])
    assert [s['task_id'] for s in samples] == ['t1', 't1', 't2', 't2']
    assert [s['sample'] for s in samples] == [0, 1, 0, 1]
    s = samples[0]
    assert s['reply'] == 'done' and s['first_answer'] == 'draft'
    assert s['trajectory'][0]['tool'] == 'write_file'
    assert 'main.aro' in s['workspace'] and 'data.txt' not in s['workspace']


def test_a_rerun_replays_from_the_cache(model_dir, tmp_path):
    calls = []
    respond = (lambda req: {'id': req['id'], 'reply': 'ok', 'messages': [],
                            'trajectory': [], 'error': None})
    actor = _make(model_dir, respond, calls, tmp_path)
    first = actor.run([_task(1)])
    again = _make(model_dir, respond, calls, tmp_path)
    second = again.run([_task(1)])
    assert len(calls) == 1 and again.stats['cached'] == 1
    assert second[0]['cached'] is True and second[0]['reply'] == first[0]['reply']
    fresh = _make(model_dir, respond, calls, tmp_path, read_cache=False)
    fresh.run([_task(1)])
    assert len(calls) == 2


def test_a_hung_request_is_recorded_and_the_rest_resubmitted(model_dir, tmp_path):
    calls = []

    def respond(req):
        if req['prompt'] == 'write 2':
            return None
        return {'id': req['id'], 'reply': req['prompt'], 'messages': [],
                'trajectory': [], 'error': None}

    actor = _make(model_dir, respond, calls, tmp_path, timeout=1)
    samples = actor.run([_task(1), _task(2), _task(3)])
    assert len(calls) == 2
    assert [s['reply'] for s in samples] == ['write 1', '', 'write 3']
    assert 'no record within 1s' in samples[1]['error']
    assert actor.stats['timeouts'] == 1 and actor.stats['errors'] == 1
    # A failed attempt is not cached: the next run tries it again.
    rerun = _make(model_dir, respond, calls, tmp_path, timeout=1)
    rerun.run([_task(2)])
    assert rerun.stats['cached'] == 0


@pytest.mark.skipif(aro_oracle.aro_bin() is None, reason='no `aro` binary available')
def test_aro_ask_has_the_bounds_the_actor_passes():
    """`--max-tokens` and `--max-rounds` (ARO-0092 §1) bound a machine-driven
    turn; the actor passes them, so a binary without them would reject every
    batch."""
    served_eval.ask_help.cache_clear()
    help_text = served_eval.ask_help(aro_oracle.aro_bin())
    assert '--max-tokens' in help_text and '--max-rounds' in help_text
    assert '--batch' in help_text and '--json' in help_text
