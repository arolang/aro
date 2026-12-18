"""The repairer: turn failures into verified answers (GitLab #946).

Three repairers, in order; the first that the judge accepts wins, and nothing
any of them writes becomes data without passing the judge itself:

  1. **self-repair** — already inside `aro ask`: its JSON keeps the first
     answer apart from the repaired reply. A first answer the judge rejects
     next to a final reply it accepts is a repair the candidate made itself
     (the judge has both verdicts, `judge.first_answer_sample`).
  2. **a stronger generator** — the 30B teacher, inference only, or any
     model given with `--teacher-model`; given the task, the failed attempt
     and the judge's reason. It runs through the generation cache
     (`gen_cache.load` / `gen_cache.generate`), so a rerun of the round pays
     for nothing it already asked. Opt-in (`--teacher`): it needs the GPU.
  3. **the human queue** — `output/forge/human_queue.jsonl`, published as the
     SOLARO view `output/forge/human_queue.store` (`queue.py`, #946 M4). A
     class that has been below target for `ledger.HUMAN_STREAK` (3)
     consecutive rounds is not going to be fixed by more of the same data;
     its unrepaired failures go to a person, and what they write goes to
     `data/corpus/material`.

Output: `<round>/repairs.jsonl`, one row per task repaired —
{task_id, cls, kind: self|teacher, chosen, rejected, verdict, rejected_verdict}.
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from forge import judge as J  # noqa: E402
from forge import ledger as L  # noqa: E402
from forge import state  # noqa: E402
from forge import tasks as T  # noqa: E402

TEACHER_MAX_TOKENS = 1024

TEACHER_PROMPT = """{task}

A first attempt at this was rejected by the ARO toolchain.

The attempt:
{attempt}

What the toolchain said ({failure_class}):
{reason}

Write a corrected answer for the same request.{shape}"""


def _final(verdicts):
    return [v for v in verdicts if v.get('variant', 'final') == 'final']


def best_failure(verdicts, samples_by_key):
    """The failed attempt that got furthest, with its sample."""
    order = {name: i for i, name in enumerate(J.LADDER)}
    failed = [v for v in verdicts if v.get('passed') is False]
    if not failed:
        return None, None

    def progress(v):
        rungs = v.get('rungs') or {}
        passed = [n for n in J.LADDER if (rungs.get(n) or {}).get('status') == J.PASS]
        return max((order[n] for n in passed), default=-1)

    v = max(failed, key=progress)
    return v, samples_by_key.get((v['task_id'], v['sample']))


def answer_text(task, verdict, sample):
    """The attempt as an assistant answer: the reply, or — when the agent
    wrote the project instead of printing it — the files it left."""
    if task.get('grade_by') == 'doc_qa':
        return (sample or {}).get('reply') or ''
    if (verdict or {}).get('origin') == 'workspace':
        files = {k: v for k, v in (verdict.get('files') or {}).items()
                 if k not in (task.get('files') or {})}
        return T.reference_answer({'reference': files}) or ''
    return (sample or {}).get('reply') or ''


def self_repairs(tasks_by_id, verdicts, samples):
    """Repairs `aro ask` made itself: first answer rejected, final accepted."""
    by_key = {(v['task_id'], v['sample'], v.get('variant', 'final')): v for v in verdicts}
    samples_by_key = {(s['task_id'], s['sample']): s for s in samples}
    out = []
    for (tid, j, variant), first in by_key.items():
        if variant != 'first_answer' or first.get('passed') is not False:
            continue
        final = by_key.get((tid, j, 'final'))
        if not final or final.get('passed') is not True:
            continue
        task = tasks_by_id[tid]
        sample = samples_by_key.get((tid, j)) or {}
        out.append({'task_id': tid, 'cls': task['cls'], 'job': task['job'],
                    'kind': 'self', 'sample': j,
                    'chosen': answer_text(task, final, sample),
                    'rejected': sample.get('first_answer') or '',
                    'verdict': _slim(final), 'rejected_verdict': _slim(first)})
    return out


def _slim(v):
    return {k: v.get(k) for k in ('passed', 'highest_rung', 'weight', 'failure_class',
                                  'reason', 'origin')}


class TeacherRepairer:
    """A stronger model, inference only, through the generation cache."""

    def __init__(self, model_id=None, max_tokens=TEACHER_MAX_TOKENS, temperature=0.3):
        import config
        import gen_cache
        self.model_id = model_id or config.MODEL_ID
        source = config.complete_local_snapshot(self.model_id) or self.model_id
        self.model, self.tokenizer = gen_cache.load(source)
        self.max_tokens = max_tokens
        self.sampler = gen_cache.make_sampler(temp=temperature)
        from forge import curator
        self.system = curator.system_prompt()

    def __call__(self, task, attempt, verdict):
        import gen_cache
        shape = ('' if task.get('grade_by') == 'doc_qa' else
                 '\nAnswer with the complete program in one ```aro block.')
        user = TEACHER_PROMPT.format(task=T.single_turn_prompt(task),
                                     attempt=attempt or '(no answer)',
                                     failure_class=verdict.get('failure_class'),
                                     reason=(verdict.get('reason') or '')[:1200],
                                     shape=shape)
        msgs = ([{'role': 'system', 'content': self.system}] if self.system else [])
        msgs.append({'role': 'user', 'content': user})
        prompt = self.tokenizer.apply_chat_template(msgs, tokenize=False,
                                                    add_generation_prompt=True)
        return gen_cache.generate(self.model, self.tokenizer, prompt=prompt,
                                  max_tokens=self.max_tokens, sampler=self.sampler)


def teacher_repairs(tasks_by_id, verdicts, samples, teacher, *, timeout=None, log=None):
    """For each task none of whose attempts passed (even after self-repair),
    one teacher answer, judged; kept only when it passes."""
    finals = _final(verdicts)
    samples_by_key = {(s['task_id'], s['sample']): s for s in samples}
    by_task = {}
    for v in finals:
        by_task.setdefault(v['task_id'], []).append(v)
    out, stats = [], {'tried': 0, 'kept': 0, 'rejected': {}}
    for tid, vs in by_task.items():
        if any(v.get('passed') for v in vs):
            continue
        failed, sample = best_failure(vs, samples_by_key)
        if failed is None:
            continue
        task = tasks_by_id[tid]
        attempt = answer_text(task, failed, sample)
        stats['tried'] += 1
        reply = teacher(task, attempt, failed)
        verdict = J.judge(task, {'reply': reply, 'workspace': {}, 'variant': 'teacher'},
                          timeout=timeout)
        if not verdict.get('passed'):
            fc = verdict.get('failure_class') or 'unreachable'
            stats['rejected'][fc] = stats['rejected'].get(fc, 0) + 1
            continue
        stats['kept'] += 1
        out.append({'task_id': tid, 'cls': task['cls'], 'job': task['job'],
                    'kind': 'teacher', 'sample': failed['sample'],
                    'chosen': answer_text(task, verdict, {'reply': reply}),
                    'rejected': attempt, 'verdict': _slim(verdict),
                    'rejected_verdict': _slim(failed)})
        if log and stats['tried'] % 10 == 0:
            log(f'teacher: {stats["kept"]}/{stats["tried"]} repaired')
    return out, stats


def human_queue(rid, tasks_by_id, verdicts, samples, repaired_ids, ledger, *,
                streak=L.HUMAN_STREAK):
    """Queue the unrepaired failures of classes failing `streak` rounds in a
    row. Returns the rows appended (a task already queued is not repeated)."""
    path = state.human_queue_path()
    queued = {r.get('task_id') for r in state.read_jsonl(path)}
    samples_by_key = {(s['task_id'], s['sample']): s for s in samples}
    by_task = {}
    for v in _final(verdicts):
        by_task.setdefault(v['task_id'], []).append(v)
    rows = []
    for tid, vs in sorted(by_task.items()):
        task = tasks_by_id[tid]
        if tid in queued or tid in repaired_ids or any(v.get('passed') for v in vs):
            continue
        if L.failing_streak(ledger, task['cls'], upto=rid) < streak:
            continue
        failed, sample = best_failure(vs, samples_by_key)
        rows.append({'round': rid, 'task_id': tid, 'cls': task['cls'],
                     'job': task['job'], 'prompt': T.single_turn_prompt(task),
                     'reference': T.reference_answer(task),
                     'attempt': answer_text(task, failed, sample)[:4000],
                     'failure_class': (failed or {}).get('failure_class'),
                     'reason': ((failed or {}).get('reason') or '')[:600],
                     'status': 'open'})
    if rows:
        state.append_jsonl(path, rows)
    return rows


def repair(rid, tasks, verdicts, samples, *, teacher=None, timeout=None, log=None):
    """Write `<round>/repairs.jsonl`; returns a summary."""
    log = log or (lambda m: state.log(rid, m))
    tasks_by_id = {t['id']: t for t in tasks}
    rows = self_repairs(tasks_by_id, verdicts, samples)
    summary = {'round': rid, 'self': len(rows), 'teacher': 0, 'human_queued': 0}
    repaired = {r['task_id'] for r in rows}
    if teacher is not None:
        unrepaired = [v for v in verdicts if v['task_id'] not in repaired]
        t_rows, t_stats = teacher_repairs(tasks_by_id, unrepaired, samples, teacher,
                                          timeout=timeout, log=log)
        rows += t_rows
        repaired |= {r['task_id'] for r in t_rows}
        summary['teacher'] = len(t_rows)
        summary['teacher_stats'] = t_stats
    # The ledger this round is folded in by the judge step, so the streak
    # includes this round's measurement.
    queued = human_queue(rid, tasks_by_id, verdicts, samples, repaired, L.load())
    summary['human_queued'] = len(queued)
    # Keep the SOLARO view of the queue fresh; best effort, like record().
    try:
        from forge import queue
        queue.publish()
    except Exception:  # noqa: BLE001 — the view is a convenience, not the round
        pass
    state.write_jsonl(state.round_dir(rid) / 'repairs.jsonl', rows)
    state.record('repairer', rid, config={'teacher': bool(teacher)},
                 metrics=summary, rows_out=len(rows),
                 artifacts={'repairs': str(state.round_dir(rid) / 'repairs.jsonl'),
                            'human_queue': str(state.human_queue_path())})
    log(f'repair: {summary}')
    return summary
