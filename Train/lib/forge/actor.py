"""The actor: the candidate attempts each task the way users run it (GitLab #946).

NB21 generated with a different prompt from the served one and drifted
(#787). The actor therefore *is* the served path: the real `aro ask` binary,
`--json --batch` so the model is loaded once for the whole round, `--yes`
and `--no-mcp`, with the system prompt, tools, self-repair loop and backend
it resolves for a user — nothing injected from Python. Every train/serve fix
(#919, #920, #921) is measured by it automatically.

Sandboxing (`lib/sandbox.py`): one throwaway root per batch holding HOME,
TMPDIR, the XDG dirs and an HF_HOME with the candidate linked in under
`aro-candidate/local` (served_eval's installation); each attempt gets its own
project directory under it, seeded with the task's files, and its own
`.context` (`fresh: true`). What the agent leaves in its project is collected
as the attempt's `workspace`.

k samples per task, at the served sampling settings unless the round says
otherwise. `aro ask`'s MLX sampler is seeded from the clock, so a sample
cannot be reproduced by re-asking; it is reproduced by the generation cache
instead: every attempt is stored under sha256(model identity, aro binary,
prompt, seed project, flags, sample index) with the round in its meta, and a
rerun of the round replays it rather than re-generating.

A hung request cannot stall the round: when no record arrives within
`timeout` seconds the batch process is killed, the in-flight request is
recorded as timed out, and the rest are resubmitted to a new process.
"""

from __future__ import annotations

import hashlib
import json
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import sandbox  # noqa: E402
import served_eval  # noqa: E402

from forge import state  # noqa: E402

DEFAULT_TIMEOUT = 300


def _digest(obj):
    return hashlib.sha256(json.dumps(obj, sort_keys=True, ensure_ascii=False,
                                     default=str).encode()).hexdigest()


class BatchActor:
    """Runs tasks × k through one `aro ask --json --batch` process.

    model_dir: the candidate (MLX directory); aro: the binary;
    max_tokens / max_rounds: `aro ask --max-tokens/--max-rounds`, the bound
    on one attempt; temperature: None keeps the served default.
    """

    def __init__(self, model_dir, aro=None, *, k=1, temperature=None,
                 no_think=False, max_tokens=None, max_rounds=None,
                 timeout=DEFAULT_TIMEOUT, cache=None, read_cache=True,
                 round_id=None, log=None, _popen=subprocess.Popen):
        self.evaluator = served_eval.ServedPathEvaluator(
            model_dir, aro=aro, mode='json', quiet=True)
        self.aro = self.evaluator.aro
        self.model_dir = Path(model_dir).resolve()
        self.k = max(1, int(k))
        self.temperature = temperature
        self.no_think = no_think
        self.max_tokens = max_tokens
        self.max_rounds = max_rounds
        self.timeout = timeout
        self.cache = cache
        self.read_cache = read_cache
        self.round_id = round_id
        self.log = log or (lambda m: None)
        self._popen = _popen
        self.stats = {'requests': 0, 'cached': 0, 'generated': 0, 'errors': 0,
                      'timeouts': 0, 'restarts': 0, 'seconds': 0.0}

    # ── identity ────────────────────────────────────────────────────────────

    def flags(self):
        argv = [self.aro, 'ask', '--yes', '--no-mcp', '--model',
                self.evaluator.model_id, '--json', '--batch']
        if self.temperature is not None:
            argv += ['--temperature', str(self.temperature)]
        if self.no_think:
            argv.append('--no-think')
        if self.max_tokens:
            argv += ['--max-tokens', str(int(self.max_tokens))]
        if self.max_rounds:
            argv += ['--max-rounds', str(int(self.max_rounds))]
        return argv

    def identity(self):
        import gen_cache
        try:
            model = gen_cache.model_identity(self.model_dir)
        except Exception:  # noqa: BLE001 — a directory digest needs stage_runner
            model = str(self.model_dir)
        try:
            binary = gen_cache._binary_digest(self.aro)
        except Exception:  # noqa: BLE001
            binary = self.aro
        return {'model': model, 'aro': binary, 'flags': self.flags()[2:]}

    def key(self, task, j, identity):
        return 'forge-actor:' + _digest({
            'identity': identity, 'prompt': task['prompt'],
            'seed': {**(task.get('seed_files') or {}), **(task.get('files') or {}),
                     **(task.get('fixtures') or {})},
            'sample': j})

    # ── one batch ───────────────────────────────────────────────────────────

    def _prepare(self, root, requests):
        sandbox.prepare_workdir(root)
        self.evaluator._bridge_metallib(root / 'home')
        hf_home = self.evaluator._install(root)
        seeded = {}
        for req in requests:
            project = root / 'projects' / req['slot']
            project.mkdir(parents=True, exist_ok=True)
            files = {}
            task = req['task']
            for name, content in {**(task.get('seed_files') or {}),
                                  **(task.get('files') or {}),
                                  **(task.get('fixtures') or {})}.items():
                target = project / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content)
                files[name] = content
            seeded[req['slot']] = (project, files)
        env = sandbox.sandbox_env(root, extra={'HF_HOME': str(hf_home),
                                               'ARO_BIN': self.aro})
        return env, seeded

    def _spawn(self, env, cwd, lines):
        proc = self._popen(self.flags(), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, text=True, env=env, cwd=str(cwd),
                           bufsize=1)
        out = queue.Queue()

        def pump():
            for line in proc.stdout:
                out.put(line)
            out.put(None)

        def feed():
            try:
                for line in lines:
                    proc.stdin.write(line + '\n')
                proc.stdin.close()
            except (BrokenPipeError, OSError, ValueError):
                pass

        err_tail = []

        def drain():
            for line in proc.stderr:
                err_tail.append(line)
                del err_tail[:-40]

        for fn in (pump, feed, drain):
            threading.Thread(target=fn, daemon=True).start()
        return proc, out, err_tail

    def _run_batch(self, requests, root):
        """{slot: record} for every request; restarts after a hang."""
        env, seeded = self._prepare(root, requests)
        records = {}
        pending = list(requests)
        while pending:
            lines = [json.dumps({'prompt': r['task']['prompt'],
                                 'cwd': str(seeded[r['slot']][0]),
                                 'fresh': True, 'id': r['slot']}) for r in pending]
            proc, out, err_tail = self._spawn(env, root, lines)
            hung = False
            while True:
                try:
                    line = out.get(timeout=self.timeout)
                except queue.Empty:
                    hung = True
                    break
                if line is None:
                    break
                line = line.strip()
                if not line.startswith('{'):
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                slot = obj.get('id')
                if slot is None:
                    continue
                records[slot] = obj
                done = len(records)
                if done % 10 == 0 or done == len(requests):
                    self.log(f'actor: {done}/{len(requests)} attempts')
            if hung:
                proc.kill()
            try:
                proc.wait(timeout=30)
            except subprocess.TimeoutExpired:
                proc.kill()
            remaining = [r for r in pending if r['slot'] not in records]
            if not remaining:
                break
            # The first unanswered request is the one that hung (or crashed
            # the process); it is recorded as such, the rest go again.
            stuck = remaining[0]
            why = (f'no record within {self.timeout}s' if hung else
                   f'aro ask exited {proc.returncode}: {"".join(err_tail)[-800:]}')
            records[stuck['slot']] = {'id': stuck['slot'], 'error': why, 'reply': None}
            if hung:
                self.stats['timeouts'] += 1
            self.stats['restarts'] += 1
            pending = remaining[1:]
            self.log(f'actor: restarting batch ({len(pending)} left) — {why[:200]}')
        return records, seeded

    # ── public ──────────────────────────────────────────────────────────────

    def run(self, tasks):
        """[sample] — one per task × k, in task order."""
        identity = self.identity()
        requests, samples = [], {}
        for task in tasks:
            for j in range(self.k):
                key = self.key(task, j, identity)
                slot = f's{len(requests):05d}'
                hit = (self.cache.get(key) if self.cache is not None and self.read_cache
                       else None)
                self.stats['requests'] += 1
                if hit:
                    rec = json.loads(hit)
                    rec['cached'] = True
                    samples[(task['id'], j)] = rec
                    self.stats['cached'] += 1
                    continue
                requests.append({'slot': slot, 'task': task, 'sample': j, 'key': key})
        if requests:
            t0 = time.time()
            root = Path(tempfile.mkdtemp(prefix='aro-forge-actor-'))
            try:
                records, seeded = self._run_batch(requests, root)
                for req in requests:
                    project, files = seeded[req['slot']]
                    rec = self._sample(req['task'], req['sample'],
                                       records.get(req['slot']) or {},
                                       served_eval.collect_workspace(project, files))
                    samples[(req['task']['id'], req['sample'])] = rec
                    if self.cache is not None and not rec.get('error'):
                        self.cache.put(req['key'], json.dumps(rec), model=identity['model'],
                                       meta={'round': self.round_id, 'component': 'actor',
                                             'task': req['task']['id'],
                                             'sample': req['sample']})
                    self.stats['generated'] += 1
            finally:
                shutil.rmtree(root, ignore_errors=True)
            self.stats['seconds'] = round(time.time() - t0, 1)
        out = []
        for task in tasks:
            for j in range(self.k):
                rec = dict(samples[(task['id'], j)])
                rec['round'] = self.round_id
                if rec.get('error'):
                    self.stats['errors'] += 1
                out.append(rec)
        return out

    def _sample(self, task, j, obj, workspace):
        parsed = {}
        if obj.get('reply') is not None or obj.get('trajectory'):
            try:
                parsed = served_eval.parse_json_reply(json.dumps(obj))
            except ValueError:
                parsed = {}
        reply = parsed.get('reply') or ''
        first = obj.get('first_answer')
        return {
            'task_id': task['id'], 'sample': j,
            'reply': reply,
            'first_answer': first if first is not None else (reply or None),
            'trajectory': parsed.get('trajectory') if obj.get('trajectory') is not None else None,
            'messages': obj.get('messages') or [],
            'self_repair': obj.get('self_repair'),
            'repairs': obj.get('repairs') or [],
            'tally': obj.get('tally') or {},
            'events': obj.get('events') or [],
            'telemetry': obj.get('telemetry') or {},
            'system_prompt': obj.get('system_prompt'),
            'workspace': workspace,
            'error': obj.get('error'),
            'cached': False,
        }


def act(rid, tasks, *, model, aro=None, k=1, temperature=None, no_think=False,
        max_tokens=None, max_rounds=None, timeout=DEFAULT_TIMEOUT, use_cache=True,
        log=None, shard=None):
    """Write `<round>/samples.jsonl` (or `samples.<shard>.jsonl`)."""
    import gen_cache
    log = log or (lambda m: state.log(rid, m))
    # Written always, read unless the round or ARO_TRAIN_GEN_CACHE=off
    # (training.sh --no-cache) says to generate afresh — gen_cache's rule.
    cache = gen_cache.GenCache()
    actor = BatchActor(model, aro, k=k, temperature=temperature, no_think=no_think,
                       max_tokens=max_tokens, max_rounds=max_rounds, timeout=timeout,
                       cache=cache, read_cache=use_cache and gen_cache.reads_enabled(),
                       round_id=rid, log=log)
    log(f'actor: {len(tasks)} tasks × {actor.k} through {" ".join(actor.flags()[1:])}')
    samples = actor.run(tasks)
    name = 'samples.jsonl' if shard is None else f'samples.{shard}.jsonl'
    state.write_jsonl(state.round_dir(rid) / name, samples)
    tele = [s.get('telemetry') or {} for s in samples if not s.get('cached')]
    secs = sorted(t.get('seconds') or 0 for t in tele if t)
    summary = {'round': rid, 'samples': len(samples), **actor.stats,
               'median_seconds': secs[len(secs) // 2] if secs else None,
               'identity': actor.identity()}
    state.record('actor', rid, config={'model': str(model), 'k': actor.k,
                                       'flags': actor.flags()[2:]},
                 metrics={k_: v for k_, v in summary.items() if k_ != 'identity'},
                 artifacts={'samples': str(state.round_dir(rid) / name),
                            'identity': summary['identity']},
                 rows_in=len(tasks), rows_out=len(samples))
    return summary
