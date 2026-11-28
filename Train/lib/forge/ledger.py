"""The failure-class ledger: what still fails, round by round (GitLab #946).

The 2026-08 probe found 10–15 recurring failure classes, not a long tail, so
the loop is steered by class: each round's pass rate per class, with its 95 %
Wilson interval and the rows the curator added for it, in one file the next
round's prober reads (`output/forge/ledger.json`):

    {"target": 0.9,
     "classes": {"semantic:operand_swap": {
         "rounds": {"r0001": {"n": 12, "passed": 3, "rate": 0.25,
                              "low": 0.09, "high": 0.53, "tasks": 6,
                              "rows_added": {"sft": 2, "preference": 5, "rft": 1},
                              "failure_modes": {"run:wrong_output": 7, …}}}}},
     "jobs":  {"fix": {"rounds": {"r0001": {…}}}},
     "rounds": ["r0001", …]}

A class is counted on the actor's final answers only; first answers and
repairs are training material, not a measurement of the candidate.

`ledger.md` beside it is the same table for people. The stop rule the issue
sets lives here too: no class below target, or the loop has stopped moving.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import eval_stats  # noqa: E402

from forge import state  # noqa: E402

DEFAULT_TARGET = 0.9
# A class failing this many consecutive rounds goes to the human queue.
HUMAN_STREAK = 3


def load(path=None):
    path = Path(path) if path else state.ledger_path()
    if not path.exists():
        return {'target': DEFAULT_TARGET, 'classes': {}, 'jobs': {}, 'rounds': []}
    return json.loads(path.read_text())


def save(ledger, path=None):
    path = Path(path) if path else state.ledger_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix('.json.tmp')
    tmp.write_text(json.dumps(ledger, indent=1, sort_keys=True) + '\n')
    tmp.replace(path)
    path.with_suffix('.md').write_text(render(ledger) + '\n')
    return path


def _entry(passed, n, tasks):
    p = eval_stats.proportion(passed, n)
    return {'n': n, 'passed': passed, 'rate': p['rate'],
            'low': round(p['low'], 4), 'high': round(p['high'], 4), 'tasks': tasks}


def update(ledger, rid, verdicts, rows_added=None, target=None):
    """Fold one round's final-answer verdicts into the ledger (idempotent:
    recomputing a round replaces it)."""
    if target is not None:
        ledger['target'] = target
    finals = [v for v in verdicts if v.get('variant', 'final') == 'final'
              and v.get('passed') is not None]
    for key, field in (('classes', 'cls'), ('jobs', 'job')):
        groups = {}
        for v in finals:
            groups.setdefault(v.get(field) or '?', []).append(v)
        for name, rows in groups.items():
            entry = _entry(sum(1 for r in rows if r['passed']), len(rows),
                           len({r['task_id'] for r in rows}))
            modes = {}
            for r in rows:
                if not r['passed'] and r.get('failure_class'):
                    modes[r['failure_class']] = modes.get(r['failure_class'], 0) + 1
            entry['failure_modes'] = dict(sorted(modes.items(), key=lambda kv: -kv[1]))
            if key == 'classes':
                entry['rows_added'] = (rows_added or {}).get(name, {})
            ledger[key].setdefault(name, {'rounds': {}})['rounds'][rid] = entry
    overall = _entry(sum(1 for v in finals if v['passed']), len(finals),
                     len({v['task_id'] for v in finals}))
    ledger.setdefault('overall', {})[rid] = overall
    if rid not in ledger['rounds']:
        ledger['rounds'] = sorted(set(ledger['rounds']) | {rid})
    return ledger


def set_rows_added(ledger, rid, rows_added):
    for cls, counts in (rows_added or {}).items():
        entry = ledger['classes'].get(cls, {}).get('rounds', {}).get(rid)
        if entry is not None:
            entry['rows_added'] = counts
    return ledger


def class_rates(ledger, rid):
    """{cls: rate} measured in round `rid`."""
    out = {}
    for cls, data in ledger.get('classes', {}).items():
        entry = data.get('rounds', {}).get(rid)
        if entry and entry.get('rate') is not None:
            out[cls] = entry['rate']
    return out


def weak_classes(ledger, rid, target=None):
    target = ledger.get('target', DEFAULT_TARGET) if target is None else target
    return sorted(c for c, r in class_rates(ledger, rid).items() if r < target)


def failing_streak(ledger, cls, upto=None, target=None):
    """Consecutive rounds, ending at `upto` (default the last), in which `cls`
    was measured below target. A round that did not measure it ends the
    streak: an unmeasured class is not a failing one."""
    target = ledger.get('target', DEFAULT_TARGET) if target is None else target
    rounds = [r for r in ledger.get('rounds', []) if upto is None or r <= upto]
    entries = ledger.get('classes', {}).get(cls, {}).get('rounds', {})
    streak = 0
    for rid in reversed(rounds):
        e = entries.get(rid)
        if not e or e.get('rate') is None or e['rate'] >= target:
            break
        streak += 1
    return streak


def should_stop(ledger, decisions=None, patience=2):
    """(stop, reason) — the issue's stopping rule.

    Stop when no measured class is below target in the last round, or when
    the last `patience` gated rounds were indistinguishable from the release
    on every job, or — for rounds without a gate (proxy only) — when the
    overall probe pass rate has not moved for `patience` rounds at the
    precision it has (eval_stats.converged_by_overlap).
    """
    rounds = ledger.get('rounds', [])
    if not rounds:
        return False, 'no round recorded'
    last = rounds[-1]
    rates = class_rates(ledger, last)
    if rates and not weak_classes(ledger, last):
        return True, f'no class below target {ledger.get("target")} in {last}'
    gated = [d for d in (decisions or []) if d.get('gated')]
    if len(gated) >= patience and all(not d.get('improved_jobs')
                                      for d in gated[-patience:]):
        return True, (f'the last {patience} gated rounds were indistinguishable '
                      'from the release on every job')
    series = [(e['passed'], e['n']) for rid, e in sorted(ledger.get('overall', {}).items())]
    converged, why = eval_stats.converged_by_overlap(series, patience=patience)
    if converged:
        return True, why
    return False, why


def render(ledger):
    rounds = ledger.get('rounds', [])[-6:]
    head = '| class | ' + ' | '.join(rounds) + ' | streak | rows added |'
    sep = '|---|' + '---|' * len(rounds) + '---|---|'
    lines = [f'# Forge ledger (target {ledger.get("target", DEFAULT_TARGET):.0%})', '',
             '## Per class', '', head, sep]

    def cell(e):
        if not e:
            return '—'
        return (f'{e["rate"]:.0%} [{e["low"]:.0%}–{e["high"]:.0%}] n={e["n"]}'
                if e.get('rate') is not None else '—')

    def added(e):
        rows = (e or {}).get('rows_added') or {}
        return ', '.join(f'{k} {v}' for k, v in sorted(rows.items())) or '—'

    last = rounds[-1] if rounds else None
    for cls in sorted(ledger.get('classes', {})):
        entries = ledger['classes'][cls]['rounds']
        lines.append(f'| {cls} | ' + ' | '.join(cell(entries.get(r)) for r in rounds)
                     + f' | {failing_streak(ledger, cls)} | {added(entries.get(last))} |')
    lines += ['', '## Per job', '', head.replace('class', 'job'), sep]
    for job in sorted(ledger.get('jobs', {})):
        entries = ledger['jobs'][job]['rounds']
        lines.append(f'| {job} | ' + ' | '.join(cell(entries.get(r)) for r in rounds)
                     + ' | | |')
    overall = ledger.get('overall', {})
    lines.append('| **all** | ' + ' | '.join(cell(overall.get(r)) for r in rounds) + ' | | |')
    if rounds:
        modes = {}
        for cls, data in ledger.get('classes', {}).items():
            for m, c in (data['rounds'].get(last, {}).get('failure_modes') or {}).items():
                modes[m] = modes.get(m, 0) + c
        if modes:
            lines += ['', f'## Failure modes in {last}', '']
            for m, c in sorted(modes.items(), key=lambda kv: -kv[1])[:15]:
                lines.append(f'- `{m}`: {c}')
    return '\n'.join(lines)
