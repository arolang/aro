"""The gate: promote only what is distinguishably better (GitLab #946).

The candidate a round trained (`trainer.json`'s `candidate`, NB22's fused
student) is run through the served path — `served_eval.ServedPathEvaluator`,
the real `aro ask --json` — on the functional release suite (1 000 tasks,
250 per job, GitLab #932), and `release_gate.evaluate` compares it with the
current release on the same tasks: exact McNemar per job on the served pass
flags, latency per job, and the "a metric may not disappear / the benchmark
may not shrink" refusals.

The baseline is `output/forge/release_baseline.json`, the served sweep of the
release the forge last promoted; before the first promotion it is the served
rows of the shipped release's `promotion_gate.json` (NB27), and without either
the comparison is `first-release` and says so.

Three outcomes:

  promoted  the gate passed and `--approve` was given: the candidate's sweep
            becomes the baseline, and `training.sh --exact 27` packages it
  held      the gate passed, no approval — nothing changes; rerun the gate
            step of this round with `--approve` to promote it
  refused   the gate failed; the release is unchanged and the reasons are
            recorded

A round without a candidate (proxy only) is `skipped`. The suite is the
frozen benchmark: the gate grades on it and nothing else in the forge reads
it except the curator's exclusion filter.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import paths  # noqa: E402

from forge import state  # noqa: E402


def served_sweep(rows, mode):
    """release_gate's sweep from functional_eval rows: served flags plus the
    wall time per task, so latency per job is gated too (#942)."""
    import served_eval
    results = served_eval.served_rows(rows, mode)
    by_id = {}
    for r in rows:
        if r.get('passed') is not None:
            by_id[r['id']] = r
    for res in results:
        src = by_id.get(res['id'].split(':', 1)[1]) or {}
        secs = (src.get('telemetry') or {}).get('seconds')
        if secs is not None:
            res['elapsed_s'] = secs
    return {'total': len(results), 'results': results}


def load_baseline():
    """(sweep, version) of the release the candidate must beat, or (None, None)."""
    path = state.baseline_path()
    if path.exists():
        data = json.loads(path.read_text())
        return data.get('sweep'), data.get('version')
    for gate_file in sorted(paths.RELEASE_DIR.glob('*/promotion_gate.json')):
        try:
            data = json.loads(gate_file.read_text())
        except ValueError:
            continue
        served = [r for r in data.get('results', [])
                  if str(r.get('id', '')).startswith('served:')]
        if served:
            return {'total': len(served), 'results': served}, gate_file.parent.name
    return None, None


def improved_jobs(report):
    """Jobs on which the candidate is significantly better (exact McNemar on
    the pairs the gate computed). Used by the stop rule."""
    import release_gate
    out = []
    for name, entry in (report.metrics or {}).items():
        if not name.startswith('served_') or entry.get('verdict') != 'not worse':
            continue
        b, c = entry.get('regressions'), entry.get('repairs')
        if b is None or c is None:
            continue
        if c > b and release_gate.mcnemar_p(b, c) < release_gate.REGRESSION_ALPHA:
            out.append(name)
    return out


def _pairs_for_improvement(baseline, candidate, report):
    """release_gate computes discordant pairs only for a worse metric; the
    stop rule needs them for a better one too."""
    import release_gate
    for metric in release_gate.METRICS:
        if metric.flag != 'served_pass' or metric.name not in report.metrics:
            continue
        entry = report.metrics[metric.name]
        if 'regressions' in entry or baseline is None:
            continue
        try:
            b, c, n = release_gate.paired_flags(baseline, candidate, metric)
        except Exception:  # noqa: BLE001 — no pairs: nothing to call improved
            continue
        entry.update({'regressions': b, 'repairs': c, 'pairs': n})


def gate(rid, *, candidate=None, suite='release', approve=False, limit=None,
         aro=None, evaluator=None, run=subprocess.run, log=None):
    """Write `<round>/gate.json` and append the decision to rounds.jsonl."""
    import functional_eval
    import release_gate
    import served_eval
    log = log or (lambda m: state.log(rid, m))
    d = state.round_dir(rid)
    if candidate is None:
        trainer = d / 'trainer.json'
        if trainer.exists():
            candidate = json.loads(trainer.read_text()).get('candidate')
    decision = {'round': rid, 'candidate': candidate, 'suite': suite,
                'approve': bool(approve), 'gated': False}
    if not candidate:
        decision.update(outcome='skipped', reason='no candidate this round (proxy only)')
    else:
        tasks = functional_eval.load_tasks(suite=suite)
        if limit:
            tasks = tasks[:limit]
        ev = evaluator or served_eval.ServedPathEvaluator(candidate, aro=aro)
        if not getattr(ev, 'served', True):
            decision.update(outcome='refused',
                            reason='the served path is unavailable (no `aro ask --json`); '
                                   'a model-path score cannot promote a release')
        else:
            log(f'gate: {len(tasks)} {suite} tasks through the served path')
            _summary, rows = functional_eval.run_benchmark(tasks, ev)
            sweep = served_sweep(rows, getattr(ev, 'mode', 'json'))
            # The first served turn's cost (GitLab #937), as NB27 measures it:
            # release_gate refuses a prefix that grew. Best effort — a
            # candidate whose tokenizer will not load is graded without it.
            if evaluator is None:
                try:
                    import served_prefix
                    sweep['first_turn_tokens'] = served_prefix.measure(
                        candidate, aro_bin=aro)['first_turn_tokens']
                except Exception as e:  # noqa: BLE001
                    log(f'gate: first_turn_tokens not measured ({e!s:.160})')
            baseline, version = load_baseline()
            metrics = [m for m in release_gate.METRICS if m.flag == 'served_pass']
            report = release_gate.evaluate(sweep, baseline, baseline_version=version,
                                           metrics=metrics)
            _pairs_for_improvement(baseline, sweep, report)
            decision.update(gated=True, passed=report.passed,
                            comparison=report.comparison, baseline_version=version,
                            breaches=list(report.breaches),
                            improved_jobs=improved_jobs(report),
                            metrics=report.metrics, summary=report.summary())
            (d / 'gate_sweep.json').write_text(json.dumps(sweep, default=str) + '\n')
            if not report.passed:
                decision.update(outcome='refused', reason='; '.join(report.breaches)[:2000])
            elif not approve:
                decision.update(outcome='held',
                                reason='the gate passed; promotion waits for --approve')
            else:
                decision.update(outcome='promoted', reason='gate passed and approved')
                state.baseline_path().write_text(json.dumps(
                    {'version': rid, 'candidate': candidate, 'sweep': sweep},
                    default=str) + '\n')
                cmd = ['bash', str(paths.TRAIN_ROOT / 'training.sh'), '--exact', '27']
                log(f'gate: promoted — packaging with {" ".join(cmd)}')
                r = run(cmd, text=True, env={**os.environ})
                decision['release_exit'] = r.returncode
    (d / 'gate.json').write_text(json.dumps(decision, indent=1, default=str) + '\n')
    state.append_jsonl(state.decisions_path(), [{k: decision.get(k) for k in
                       ('round', 'outcome', 'reason', 'gated', 'passed',
                        'improved_jobs', 'candidate')}])
    state.record('gate', rid, config={'suite': suite, 'approve': bool(approve)},
                 metrics={k: decision.get(k) for k in ('outcome', 'gated', 'passed',
                                                       'comparison', 'improved_jobs')},
                 artifacts={'gate': str(d / 'gate.json'), 'candidate': candidate})
    log(f'gate: {decision["outcome"]} — {decision.get("reason", "")[:300]}')
    return decision
