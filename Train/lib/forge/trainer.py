"""The trainer: cheap first, then real (GitLab #946).

  1. **Proxy** (every round): `scripts/proxy_ablation.py` (GitLab #945) trains
     the small dense proxy on this round's mixture (`<round>/data/train.jsonl`,
     SFT + RFT + anchors) with its fixed hyper-parameters and scores it on the
     functional benchmark. One number per round, comparable across rounds
     because only the data varies, and recorded in experiments.db by the
     proxy itself (notebook `proxy`, label `forge-<round>`).
  2. **Student** (`--train-student`): one mixture SFT plus the preference pass
     on the 8B student — `training.sh --exact 22` (NB22, GitLab #923) with
     two inputs handed over through the environment:
       ARO_TRAIN_FORGE_SFT            this round's SFT + RFT rows, appended
                                      to the student's training set
       ARO_TRAIN_STUDENT_PREFERENCES  the pipeline's own preference pairs
                                      plus this round's, one file
     The candidate is NB22's fused student (`models/distill/student/fused`),
     which the gate then evaluates through the served path.

Both are subprocesses: the trainer holds no model, and a training run that
dies leaves the round directory as it was.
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


def proxy_command(rid, *, python=None, iters=None, sample=None, limit=None,
                  baseline=False, model=None, tasks=None, dry_run=False):
    d = state.round_dir(rid)
    argv = [python or sys.executable, str(paths.SCRIPTS_DIR / 'proxy_ablation.py'),
            '--data', str(d / 'data'), '--label', f'forge-{rid}',
            '--workdir', str(d / 'proxy')]
    for flag, value in (('--iters', iters), ('--sample', sample), ('--limit', limit),
                        ('--model', model), ('--tasks', tasks)):
        if value is not None:
            argv += [flag, str(value)]
    if baseline:
        argv.append('--baseline')
    if dry_run:
        argv.append('--dry-run')
    return argv


def proxy_result(rid):
    results = sorted((state.round_dir(rid) / 'proxy').glob('*/result.json'),
                     key=lambda p: p.stat().st_mtime)
    return json.loads(results[-1].read_text()) if results else None


def student_inputs(rid):
    """The two files NB22 reads from the environment, written for this round."""
    d = state.round_dir(rid) / 'data'
    sft = state.read_jsonl(d / 'sft.jsonl') + state.read_jsonl(d / 'rft.jsonl')
    student_sft = d / 'student_sft.jsonl'
    state.write_jsonl(student_sft, [{k: v for k, v in r.items() if k != '_forge'}
                                    for r in sft])
    import config
    base = Path(os.environ.get('ARO_TRAIN_STUDENT_PREFERENCES')
                or config.STUDENT_PREFERENCE_FILE)
    pairs = state.read_jsonl(base) if base.exists() else []
    pairs += state.read_jsonl(d / 'preference.jsonl')
    prefs = d / 'student_preference.jsonl'
    state.write_jsonl(prefs, pairs)
    return {'ARO_TRAIN_FORGE_SFT': str(student_sft),
            'ARO_TRAIN_STUDENT_PREFERENCES': str(prefs)}, len(sft), len(pairs)


def student_candidate():
    import config
    return config.DISTILL_MODELS_DIR / 'student' / 'fused'


def train(rid, *, proxy=True, student=False, proxy_opts=None, run=subprocess.run,
          log=None):
    """Run the configured training steps; write `<round>/trainer.json`."""
    log = log or (lambda m: state.log(rid, m))
    report = {'round': rid, 'proxy': None, 'student': None, 'candidate': None}
    data = state.round_dir(rid) / 'data' / 'train.jsonl'
    n_rows = len(state.read_jsonl(data))
    report['rows'] = n_rows
    if proxy:
        if n_rows == 0:
            report['proxy'] = {'skipped': 'no training rows this round'}
        else:
            cmd = proxy_command(rid, **(proxy_opts or {}))
            log(f'trainer: proxy — {" ".join(cmd)}')
            # The proxy records its own experiments.db row; under the round's
            # session id it joins the round's other rows.
            r = run(cmd, text=True, env={**os.environ,
                                          'ARO_TRAIN_SESSION': state.session_id(rid)})
            if r.returncode != 0:
                raise RuntimeError(f'proxy training failed (exit {r.returncode})')
            result = proxy_result(rid) or {}
            metrics = result.get('metrics') or {}
            report['proxy'] = {k: metrics.get(k) for k in
                               ('pass_rate', 'base_pass_rate', 'delta_vs_base',
                                'train_seconds')}
            report['proxy']['plan'] = result.get('plan')
            report['proxy']['dry_run'] = (proxy_opts or {}).get('dry_run', False)
    if student:
        env_extra, n_sft, n_pairs = student_inputs(rid)
        cmd = ['bash', str(paths.TRAIN_ROOT / 'training.sh'), '--exact', '22']
        log(f'trainer: student — {" ".join(cmd)} ({n_sft} SFT rows, {n_pairs} pairs)')
        r = run(cmd, text=True, env={**os.environ, **env_extra,
                                      'ARO_TRAIN_SESSION': state.session_id(rid)})
        if r.returncode != 0:
            raise RuntimeError(f'student training failed (exit {r.returncode})')
        report['student'] = {'sft_rows': n_sft, 'preference_pairs': n_pairs, **env_extra}
        report['candidate'] = str(student_candidate())
    (state.round_dir(rid) / 'trainer.json').write_text(json.dumps(report, indent=1) + '\n')
    state.record('trainer', rid, config={'proxy': proxy, 'student': student,
                                         **(proxy_opts or {})},
                 metrics={'proxy': report['proxy'], 'student': report['student']},
                 artifacts={'candidate': report['candidate']}, rows_in=n_rows)
    return report
