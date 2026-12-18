"""`python -m forge <step>` — one command per component (GitLab #946).

Each step reads and writes the round directory and prints ONE JSON object as
its last line of stdout — the summary the ARO orchestrator parses
(`Parse the <x: json> from the <result: output>`); progress goes to stderr
and to `<round>/forge.log`.

    python -m forge start  --tasks 200 --k 2 --model DIR [...]   → {"round": "r0001", …}
    python -m forge probe  --round r0001
    python -m forge act    --round r0001
    python -m forge judge  --round r0001 [--shard I --shards N | --merge]
    python -m forge repair --round r0001
    python -m forge curate --round r0001
    python -m forge train  --round r0001
    python -m forge gate   --round r0001 [--approve]
    python -m forge ledger --round r0001
    python -m forge queue  publish|ingest                         the human queue's SOLARO view
    python -m forge round  --rounds 3 --tasks 200 [...]           the Python fallback:
                                                                   every step, every round
    python -m forge status

`start` takes the round's whole configuration and stores it in
`round.json`; later steps read it from there, so the ARO application passes
nothing but the round id from step to step.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from forge import state  # noqa: E402

DEFAULT_MODEL = 'ARO-Lang/aro-coder-6bit'


def _emit(obj):
    sys.stdout.write(json.dumps(obj, default=str, ensure_ascii=False) + '\n')
    sys.stdout.flush()
    return 0


def _quiet_stdout(fn):
    """Run `fn` with file descriptor 1 pointed at stderr, then restore it.

    The orchestrator parses a step's whole stdout as one JSON object, and
    `import config` prints, mlx_lm prints, and a child process (the proxy,
    training.sh) inherits the descriptor and prints too. Redirecting the
    descriptor, not just `sys.stdout`, keeps all of it out of the summary.
    """
    sys.stdout.flush()
    saved = os.dup(1)
    os.dup2(2, 1)
    try:
        return fn()
    finally:
        sys.stdout.flush()
        os.dup2(saved, 1)
        os.close(saved)


def resolve_model(arg=None):
    """The candidate the actor runs: explicit, then the forge's last promoted
    candidate, then $ARO_FORGE_MODEL, then the shipped release from the HF
    cache."""
    if arg:
        p = Path(arg).expanduser()
        if p.exists():
            return str(p.resolve())
        import config
        local = config.complete_local_snapshot(arg)
        if local:
            return str(local)
        raise SystemExit(f'forge: model {arg!r} is neither a directory nor a cached '
                         'Hub snapshot')
    base = state.baseline_path()
    if base.exists():
        cand = json.loads(base.read_text()).get('candidate')
        if cand and Path(cand).exists():
            return cand
    return resolve_model(os.environ.get('ARO_FORGE_MODEL') or DEFAULT_MODEL)


# ── configuration ───────────────────────────────────────────────────────────

def add_config_arguments(ap):
    g = ap.add_argument_group('round configuration (stored in round.json)')
    g.add_argument('--tasks', type=int, default=200, help='tasks per round')
    g.add_argument('--k', type=int, default=1, help='samples per task')
    g.add_argument('--model', default=None, help='candidate: MLX directory or Hub id')
    g.add_argument('--aro', default=None, help='aro binary (default: aro_oracle\'s)')
    g.add_argument('--temperature', type=float, default=None,
                   help='default: the served one (aro ask\'s 0.2)')
    g.add_argument('--no-think', action='store_true')
    g.add_argument('--max-tokens', type=int, default=None,
                   help='aro ask --max-tokens per generation')
    g.add_argument('--max-rounds', type=int, default=None,
                   help='aro ask --max-rounds per attempt')
    g.add_argument('--timeout', type=int, default=300,
                   help='seconds one attempt may take before it is called hung')
    g.add_argument('--sources', default=','.join(
        ('mutation', 'repair', 'taxonomy', 'plan')),
        help='prober sources (feedback is added by --feedback)')
    g.add_argument('--feedback', action='store_true',
                   help='opt-in: also probe from aro ask --export-training seeds')
    g.add_argument('--max-corpus', type=int, default=200,
                   help='curated programs the mutation sources draw from')
    g.add_argument('--seed', type=int, default=0)
    g.add_argument('--target', type=float, default=0.9, help='per-class pass target')
    g.add_argument('--teacher', action='store_true',
                   help='repair with a stronger generator (inference only; needs the GPU)')
    g.add_argument('--teacher-model', default=None,
                   help='default: config.MODEL_ID, the 30B teacher')
    g.add_argument('--no-proxy', action='store_true', help='skip the proxy training')
    g.add_argument('--proxy-iters', type=int, default=None)
    g.add_argument('--proxy-sample', type=int, default=None)
    g.add_argument('--proxy-limit', type=int, default=None,
                   help='benchmark tasks the proxy is scored on')
    g.add_argument('--proxy-dry-run', action='store_true',
                   help='plan the proxy run, train nothing')
    g.add_argument('--train-student', action='store_true',
                   help='M3: train the 8B student (training.sh --exact 22)')
    g.add_argument('--approve', action='store_true',
                   help='M3: promote a candidate that passes the gate')
    g.add_argument('--suite', default='release', choices=('core', 'release'),
                   help='gate suite')
    g.add_argument('--gate-limit', type=int, default=None)
    g.add_argument('--judge-workers', type=int, default=4)
    g.add_argument('--shards', type=int, default=4, help='judge shards (ARO fan-out)')
    g.add_argument('--no-cache', action='store_true',
                   help='generate every attempt afresh (still recorded)')
    return ap


def config_from(args):
    sources = [s for s in args.sources.split(',') if s]
    if args.feedback and 'feedback' not in sources:
        sources.append('feedback')
    return {
        'tasks': args.tasks, 'k': args.k, 'model': resolve_model(args.model),
        'aro': args.aro, 'temperature': args.temperature, 'no_think': args.no_think,
        'max_tokens': args.max_tokens, 'max_rounds': args.max_rounds,
        'timeout': args.timeout, 'sources': sources, 'max_corpus': args.max_corpus,
        'seed': args.seed, 'target': args.target, 'teacher': args.teacher,
        'teacher_model': args.teacher_model, 'proxy': not args.no_proxy,
        'proxy_opts': {k: v for k, v in (('iters', args.proxy_iters),
                                         ('sample', args.proxy_sample),
                                         ('limit', args.proxy_limit)) if v is not None}
        | ({'dry_run': True} if args.proxy_dry_run else {}),
        'train_student': args.train_student, 'approve': args.approve,
        'suite': args.suite, 'gate_limit': args.gate_limit,
        'judge_workers': args.judge_workers, 'shards': max(1, args.shards),
        'use_cache': not args.no_cache,
    }


def _env_for(cfg):
    if cfg.get('aro'):
        os.environ['ARO_BIN'] = cfg['aro']


# ── steps ───────────────────────────────────────────────────────────────────

def step_start(args):
    cfg = config_from(args)
    rid = state.start_round(cfg)
    state.log(rid, f'round started: {json.dumps(cfg, default=str)}')
    return {'round': rid, 'dir': str(state.round_dir(rid)), 'shards': list(range(cfg['shards'])),
            'train_student': cfg['train_student'], 'approve': cfg['approve']}


def step_probe(rid):
    from forge import prober
    cfg = state.config_of(rid)
    summary = prober.probe(rid, cfg['tasks'], sources=cfg['sources'], seed=cfg['seed'],
                           target=cfg['target'], max_corpus=cfg.get('max_corpus', 200))
    state.mark_step(rid, 'probe', 'done', tasks=summary['tasks'])
    return {**summary, 'shards': list(range(cfg['shards']))}


def step_act(rid):
    from forge import actor
    cfg = state.config_of(rid)
    tasks = state.read_jsonl(state.round_dir(rid) / 'tasks.jsonl')
    summary = actor.act(rid, tasks, model=cfg['model'], aro=cfg.get('aro'), k=cfg['k'],
                        temperature=cfg.get('temperature'), no_think=cfg.get('no_think'),
                        max_tokens=cfg.get('max_tokens'), max_rounds=cfg.get('max_rounds'),
                        timeout=cfg.get('timeout', 300),
                        use_cache=cfg.get('use_cache', True))
    state.mark_step(rid, 'act', 'done', samples=summary['samples'])
    return summary


def _shard(rows, i, n):
    return [r for j, r in enumerate(rows) if j % n == i]


def step_judge(rid, shard=None, shards=None, merge=False):
    from forge import judge
    from forge import ledger as L
    cfg = state.config_of(rid)
    d = state.round_dir(rid)
    if merge:
        verdicts = []
        parts = state.shard_paths(rid, 'verdicts')
        for p in parts:
            verdicts += state.read_jsonl(p)
        state.write_jsonl(d / 'verdicts.jsonl', verdicts)
        for p in parts:
            p.unlink()
    else:
        tasks = {t['id']: t for t in state.read_jsonl(d / 'tasks.jsonl')}
        samples = state.read_jsonl(d / 'samples.jsonl')
        if shard is not None:
            samples = _shard(samples, shard, shards or cfg['shards'])
        verdicts = judge.judge_many(tasks, samples, workers=cfg.get('judge_workers', 4),
                                    log=lambda m: state.log(rid, m))
        if shard is not None:
            state.write_jsonl(d / f'verdicts.{shard}.jsonl', verdicts)
            return {'round': rid, 'shard': shard, 'verdicts': len(verdicts),
                    'passed': sum(1 for v in verdicts if v.get('passed'))}
        state.write_jsonl(d / 'verdicts.jsonl', verdicts)
    ledger = L.update(L.load(), rid, verdicts, target=cfg.get('target'))
    L.save(ledger)
    finals = [v for v in verdicts if v.get('variant', 'final') == 'final']
    judged = [v for v in finals if v.get('passed') is not None]
    passed = sum(1 for v in judged if v['passed'])
    modes = {}
    for v in finals:
        if v.get('passed') is False:
            modes[v['failure_class']] = modes.get(v['failure_class'], 0) + 1
    summary = {'round': rid, 'verdicts': len(verdicts), 'final': len(finals),
               'judged': len(judged), 'passed': passed,
               'pass_rate': round(passed / len(judged), 4) if judged else None,
               'unreachable': len(finals) - len(judged),
               'failure_modes': dict(sorted(modes.items(), key=lambda kv: -kv[1])[:12]),
               'weak_classes': L.weak_classes(ledger, rid)}
    state.record('judge', rid, metrics=summary, rows_in=len(finals), rows_out=len(judged))
    state.mark_step(rid, 'judge', 'done', passed=passed, judged=len(judged))
    return summary


def step_repair(rid):
    from forge import repairer
    cfg = state.config_of(rid)
    d = state.round_dir(rid)
    tasks = state.read_jsonl(d / 'tasks.jsonl')
    verdicts = state.read_jsonl(d / 'verdicts.jsonl')
    samples = state.read_jsonl(d / 'samples.jsonl')
    teacher = None
    if cfg.get('teacher'):
        teacher = repairer.TeacherRepairer(cfg.get('teacher_model'))
    summary = repairer.repair(rid, tasks, verdicts, samples, teacher=teacher)
    state.mark_step(rid, 'repair', 'done', self=summary['self'], teacher=summary['teacher'])
    return summary


def step_curate(rid):
    from forge import curator
    d = state.round_dir(rid)
    report = curator.curate(rid, state.read_jsonl(d / 'tasks.jsonl'),
                            state.read_jsonl(d / 'verdicts.jsonl'),
                            state.read_jsonl(d / 'samples.jsonl'),
                            state.read_jsonl(d / 'repairs.jsonl'))
    state.mark_step(rid, 'curate', 'done', mixture=report['mixture'],
                    preference=report['preference'])
    return {k: v for k, v in report.items() if k not in ('opts', 'rows_added')}


def step_train(rid):
    from forge import trainer
    cfg = state.config_of(rid)
    report = trainer.train(rid, proxy=cfg.get('proxy', True),
                           student=cfg.get('train_student', False),
                           proxy_opts=cfg.get('proxy_opts') or {})
    state.mark_step(rid, 'train', 'done', candidate=report.get('candidate'))
    return {**report, 'has_candidate': bool(report.get('candidate'))}


def step_gate(rid, approve=None):
    from forge import gate
    cfg = state.config_of(rid)
    approve = cfg.get('approve', False) if approve is None else approve
    decision = gate.gate(rid, suite=cfg.get('suite', 'release'), approve=approve,
                         limit=cfg.get('gate_limit'), aro=cfg.get('aro'))
    state.mark_step(rid, 'gate', decision['outcome'])
    return {k: decision.get(k) for k in ('round', 'outcome', 'reason', 'gated', 'passed',
                                         'improved_jobs', 'comparison')}


def step_ledger(rid):
    from forge import ledger as L
    d = state.round_dir(rid)
    ledger = L.load()
    report = json.loads((d / 'curation.json').read_text()) if (d / 'curation.json').exists() else {}
    L.set_rows_added(ledger, rid, report.get('rows_added') or {})
    L.save(ledger)
    stop, why = L.should_stop(ledger, state.read_jsonl(state.decisions_path()))
    rows = {}
    for cls, data in ledger['classes'].items():
        e = data['rounds'].get(rid)
        if e:
            rows[cls] = {k: e[k] for k in ('n', 'passed', 'rate', 'low', 'high')}
    state.mark_step(rid, 'ledger', 'done', stop=stop)
    return {'round': rid, 'stop': stop, 'stop_reason': why,
            'overall': ledger.get('overall', {}).get(rid),
            'jobs': {j: data['rounds'].get(rid) for j, data in ledger['jobs'].items()
                     if data['rounds'].get(rid)},
            'classes': rows, 'ledger': str(state.ledger_path()),
            'table': str(state.ledger_path().with_suffix('.md'))}


def run_round(args):
    """The Python fallback orchestrator: every step of `--rounds` rounds,
    stopping early on the ledger's stop rule."""
    results = []
    for n in range(args.rounds):
        start = step_start(args)
        rid = start['round']
        _env_for(state.config_of(rid))
        out = {'round': rid}
        for name, fn in (('probe', step_probe), ('act', step_act), ('judge', step_judge),
                         ('repair', step_repair), ('curate', step_curate),
                         ('train', step_train), ('gate', step_gate),
                         ('ledger', step_ledger)):
            state.log(rid, f'step {name}')
            out[name] = fn(rid)
        results.append(out)
        if out['ledger']['stop']:
            state.log(rid, f'stopping: {out["ledger"]["stop_reason"]}')
            break
    return {'rounds': [r['round'] for r in results], 'last': results[-1] if results else None}


def status():
    from forge import ledger as L
    out = []
    for rid in state.round_ids():
        try:
            data = state.load_round(rid)
        except FileNotFoundError:
            continue
        out.append({'round': rid, 'steps': {k: v.get('status') for k, v in
                                            (data.get('steps') or {}).items()}})
    ledger = L.load()
    return {'rounds': out, 'stop': L.should_stop(ledger, state.read_jsonl(state.decisions_path())),
            'dir': str(state.forge_dir())}


def main(argv=None):
    ap = argparse.ArgumentParser(prog='python -m forge', description=__doc__.split('\n\n')[0])
    sub = ap.add_subparsers(dest='cmd', required=True)
    add_config_arguments(sub.add_parser('start', help='begin a round'))
    for name in ('probe', 'act', 'repair', 'curate', 'train', 'ledger'):
        sub.add_parser(name).add_argument('--round', required=True)
    j = sub.add_parser('judge')
    j.add_argument('--round', required=True)
    j.add_argument('--shard', type=int, default=None)
    j.add_argument('--shards', type=int, default=None)
    j.add_argument('--merge', action='store_true')
    g = sub.add_parser('gate')
    g.add_argument('--round', required=True)
    g.add_argument('--approve', action='store_true', default=None)
    r = add_config_arguments(sub.add_parser('round', help='run whole rounds in Python'))
    r.add_argument('--rounds', type=int, default=1)
    q = sub.add_parser('queue', help="the human queue's SOLARO view")
    q.add_argument('action', choices=('publish', 'ingest'))
    sub.add_parser('status')
    args = ap.parse_args(argv)

    return _emit(_quiet_stdout(lambda: dispatch(args)))


def dispatch(args):
    if args.cmd == 'start':
        _env_for({'aro': args.aro})
        return step_start(args)
    if args.cmd == 'round':
        _env_for({'aro': args.aro})
        return run_round(args)
    if args.cmd == 'status':
        return status()
    if args.cmd == 'queue':
        from forge import queue
        return queue.publish() if args.action == 'publish' else queue.ingest()
    rid = args.round
    _env_for(state.config_of(rid))
    if args.cmd == 'judge':
        return step_judge(rid, args.shard, args.shards, args.merge)
    if args.cmd == 'gate':
        return step_gate(rid, args.approve)
    return {'probe': step_probe, 'act': step_act, 'repair': step_repair,
            'curate': step_curate, 'train': step_train,
            'ledger': step_ledger}[args.cmd](rid)


if __name__ == '__main__':
    raise SystemExit(main())
