"""The prober: what the candidate should try this round (GitLab #946).

Five sources, each producing tasks that carry their job, the failure class
they probe and how to grade them (`tasks.py`):

  mutation  check-passing semantic mistakes (`lib/semantic_mutations.py`,
            GitLab #927) applied to programs that run — verified Examples and
            curated corpus programs. A `fix` task: the mutant is the project,
            the original's output is the expected output.
  repair    the check-failing mutations of `35_preference_pairs.py` (the
            34_thinking_pairs table): a `fix` task whose broken program
            `aro check` rejects.
  taxonomy  the cookbook categories and weak domains (`taxonomy.py`).
  plan      `plan.md` of each runnable Example: a `write` task whose
            reference is the Example itself (`run_ok`: the plan does not fix
            the application's strings, so the output is not compared).
  feedback  opt-in (`--feedback`): `aro ask --export-training` repair seeds
            (data/corpus/seeds/ask_feedback, GitLab #800, #930), re-validated
            here against this build and refused when they still name a user.

Every task's reference is put through the judge before the task is kept: a
task whose own answer does not pass measures the prober, not the model.

**The prober never reads the benchmark.** Every file it opens goes through
`leakage.assert_mineable`, which refuses anything under a `.never-mine`
directory (data/eval/benchmark, data/eval/functional) or named
`*.benchmark.*`; the near-duplicate filter against the benchmark is the
curator's job, at the boundary where rows become training data.

Selection is driven by the failure-class ledger: a class below its target
last round gets three times the draw of an unseen one, a class at target half
of it, and tasks already probed are not drawn again — except earlier
failures, once a class has nothing new left, because whether the model now
solves what it failed is exactly what the ledger asks.
"""

from __future__ import annotations

import hashlib
import importlib.util
import json
import random
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import paths  # noqa: E402

from forge import judge as J  # noqa: E402
from forge import state  # noqa: E402
from forge import tasks as T  # noqa: E402
from forge import taxonomy  # noqa: E402

SOURCES = ('mutation', 'repair', 'taxonomy', 'plan', 'feedback')
DEFAULT_SOURCES = ('mutation', 'repair', 'taxonomy', 'plan')   # feedback is opt-in
WEAK_WEIGHT, NEW_WEIGHT, STRONG_WEIGHT = 3.0, 1.0, 0.5
# Expected outputs longer than this are a transcript, not an answer the user
# could state in a request.
MAX_EXPECTED_LINES = 30
FEEDBACK_DIR = paths.SEEDS_DIR / 'ask_feedback'
# Part of the pool cache key: bump it when a generator changes what it makes.
POOL_VERSION = 2
# Mutation sites per class per program file.
MUTANTS_PER_CLASS = 2


def _guard(paths_):
    """Every input file, through the benchmark guard (GitLab #785)."""
    import leakage
    return leakage.assert_mineable([Path(p) for p in paths_])


def _preference_stage():
    """35_preference_pairs: the program sources and the repair mutation
    table, shared so the forge and the data stage agree on both."""
    path = paths.SCRIPTS_DIR / '35_preference_pairs.py'
    spec = importlib.util.spec_from_file_location('preference_pairs_35', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# ── programs that run ───────────────────────────────────────────────────────

def verified_programs(max_corpus=200):
    """[{prompt, files, source}] — Examples whose run matches expected.txt,
    and single-block curated programs."""
    pp = _preference_stage()
    _guard([paths.REPO_ROOT / 'Examples', paths.CURATED_FILE])
    examples, _skipped = pp.example_programs()
    corpus = pp.corpus_programs(paths.CURATED_FILE, 'curated', limit=max_corpus)
    return examples + corpus


_STATUS_RE = None


def _strip_status(raw):
    """The program's output without the interpreter's closing `[OK] <name>`
    line: that line names the Return's object, which a correct answer is free
    to call something else, so it is not part of what the task asks for."""
    import re
    global _STATUS_RE
    _STATUS_RE = _STATUS_RE or re.compile(r'^\s*\[OK\]\s+[\w-]+\s*$')
    lines = (raw or '').rstrip('\n').split('\n')
    while lines and not lines[-1].strip():
        lines.pop()
    if lines and _STATUS_RE.match(lines[-1]):
        lines.pop()
    return '\n'.join(lines)


def _run(files, timeout=20):
    import example_apps
    import functional_eval as fe
    rc, out = example_apps.run_files(files, timeout=timeout)
    return rc, fe.normalise(_strip_status(out))


def _expected_ok(output):
    lines = [l for l in (output or '').split('\n') if l.strip()]
    return 0 < len(lines) <= MAX_EXPECTED_LINES


def semantic_fix_tasks(program, per_class=1, timeout=20):
    """Fix tasks from one running program: each check-passing mutant whose
    run observably disagrees with the original."""
    import example_apps
    import semantic_mutations as sm
    files = program['files']
    ok, base_check = example_apps.check_files(files)
    if ok is not True:
        return []
    rc1, out1 = _run(files, timeout)
    rc2, out2 = _run(files, timeout)
    if rc1 != 0 or rc2 != 0 or out1 != out2 or not _expected_ok(out1):
        return []
    base_warnings = example_apps.warnings_of(base_check)
    out = []
    for target in sorted(k for k in files if k.endswith('.aro')):
        for cls, mutant, desc in sm.mutants(files[target], per_class=per_class):
            bad = dict(files, **{target: mutant})
            ok, check_out = example_apps.check_files(bad)
            if ok is not True or example_apps.warnings_of(check_out) != base_warnings:
                continue
            rc_m, out_m = _run(bad, timeout)
            verdict = sm.observed_difference(out1, rc_m, out_m)
            if verdict is None:
                continue
            prompt = (f'`{target}` in this project runs, but it does the wrong '
                      'thing. It should print:\n'
                      f'```\n{out1}\n```\n'
                      'Fix the program so that it prints exactly that.')
            out.append(T.make('mutation', 'fix', f'semantic:{cls}', prompt,
                              'execution_output', origin=program['source'],
                              seed_files=bad, reference=dict(files),
                              expected_output=out1, mutation=desc,
                              observed=verdict[0]))
    return out


def repair_fix_tasks(program, rng, timeout=20):
    """At most one fix task per program: a mutation `aro check` rejects."""
    import aro_oracle
    files = program['files']
    if list(files) != ['main.aro']:
        return []
    code = files['main.aro']
    pp = _preference_stage()
    order = list(pp.thinking.MUTATIONS)
    rng.shuffle(order)
    rc, out = _run(files, timeout)
    runs = rc == 0 and _expected_ok(out) and not aro_oracle.is_server_program(code)
    for category, mutate, oracle in order:
        if oracle not in ('check', 'catalog'):
            continue
        result = mutate(code)
        if not result:
            continue
        broken, _explanation = result
        if broken.strip() == code.strip():
            continue
        ok, _ = aro_oracle.check_block(broken.strip())
        if ok is not False:
            continue
        prompt = ('`aro check` rejects main.aro in this project. Fix it so that it '
                  'passes, without changing what the program does.')
        fields = dict(seed_files={'main.aro': broken.strip() + '\n'},
                      reference=dict(files))
        if runs:
            return [T.make('repair', 'fix', f'repair:{category}', prompt,
                           'execution_output', origin=program['source'],
                           expected_output=out, **fields)]
        return [T.make('repair', 'fix', f'repair:{category}', prompt, 'aro_check',
                       origin=program['source'], **fields)]
    return []


def plan_tasks(programs):
    out = []
    for p in programs:
        if not str(p.get('source', '')).startswith('example:'):
            continue
        prompt = (p['prompt'].strip() + '\n\nWrite this as an ARO application in '
                  'this project.')
        out.append(T.make('plan', 'write', 'app:plan', prompt, 'run_ok',
                          origin=p['source'], reference=dict(p['files'])))
    return out


# ── opt-in real usage (M4) ──────────────────────────────────────────────────

def feedback_tasks(directory=None):
    """Fix tasks from exported `aro ask` repair seeds, re-validated now.

    A seed's `chosen` side must still check clean and its `rejected` side must
    still fail; a seed that still carries an absolute user path is refused —
    anonymisation happened on another machine and is not trusted here
    (the same rules as scripts/38_ask_feedback_pairs.py).
    """
    import re
    import aro_oracle
    directory = Path(directory) if directory else FEEDBACK_DIR
    files = sorted(directory.glob('*.jsonl')) if directory.is_dir() else []
    _guard([directory, *files])
    user_path = re.compile(r'/(?:Users|home)/[^/\s"\']+')
    out, dropped = [], {}

    def drop(why):
        dropped[why] = dropped.get(why, 0) + 1

    for path in files:
        for line in path.read_text().splitlines():
            if not line.strip():
                continue
            try:
                seed = json.loads(line)
            except ValueError:
                drop('not json')
                continue
            blob = json.dumps(seed)
            if user_path.search(blob):
                drop('names a user path')
                continue
            chosen = aro_oracle.aro_blocks(seed.get('chosen') or '')
            rejected = aro_oracle.aro_blocks(seed.get('rejected') or '')
            if len(chosen) != 1 or len(rejected) != 1 or not seed.get('prompt'):
                drop('not one program per side')
                continue
            ok_c, _ = aro_oracle.check_block(chosen[0].strip())
            ok_r, _ = aro_oracle.check_block(rejected[0].strip())
            if ok_c is not True or ok_r is not False:
                drop('claim no longer true')
                continue
            ref = {'main.aro': chosen[0].strip() + '\n'}
            rc, output = _run(ref)
            prompt = (f'{seed["prompt"].strip()}\n\nmain.aro in this project does not '
                      'pass `aro check`. Fix it.')
            fields = dict(seed_files={'main.aro': rejected[0].strip() + '\n'},
                          reference=ref, diagnostic=seed.get('diagnostic_class'))
            cls = f'feedback:{seed.get("diagnostic_class") or "other"}'
            if rc == 0 and _expected_ok(output) and not aro_oracle.is_server_program(chosen[0]):
                out.append(T.make('feedback', 'fix', cls, prompt, 'execution_output',
                                  origin=path.name, expected_output=output, **fields))
            else:
                out.append(T.make('feedback', 'fix', cls, prompt, 'aro_check',
                                  origin=path.name, **fields))
    return out, dropped


# ── reference verification ──────────────────────────────────────────────────

def verify_reference(task, timeout=20):
    """(task or None, reason). Fills an empty expected_output from the
    reference's own run (taxonomy templates); drops a task whose reference
    does not pass the judge."""
    task = dict(task)
    ref = task.get('reference')
    if task['grade_by'] == 'doc_qa':
        if isinstance(ref, str):
            v = J.judge(task, {'reply': ref}, timeout=timeout)
            if not v['passed']:
                return None, f'reference prose fails its rubric: {v["reason"]}'
        return task, 'ok'
    if not isinstance(ref, dict) or not ref:
        return None, 'no reference program'
    if task.get('expected_output') == '':
        rc1, out1 = _run(ref, timeout)
        rc2, out2 = _run(ref, timeout)
        if rc1 != 0 or rc2 != 0 or out1 != out2 or not _expected_ok(out1):
            return None, 'reference does not run deterministically'
        task['expected_output'] = out1
    probe = dict(task)
    if probe['grade_by'] == 'tool_trajectory':
        probe['grade_by'] = 'execution_output'
    v = J.judge(probe, {'reply': '', 'workspace': ref}, timeout=timeout)
    if not v['passed']:
        return None, f'reference fails the judge: {v["failure_class"]}: {v["reason"][:120]}'
    return task, 'ok'


# ── the pool ────────────────────────────────────────────────────────────────

def _aro_identity():
    import aro_oracle
    import gen_cache
    binary = aro_oracle.aro_bin() or 'aro'
    try:
        return gen_cache._binary_digest(binary)
    except Exception:  # noqa: BLE001 — an unreadable binary still has a name
        return binary


def _inputs_identity(sources, feedback_dir=None):
    """What the committed inputs look like now: a changed corpus or a new
    export of repair seeds must not be answered from an old pool."""
    out = []
    files = [paths.CURATED_FILE]
    if 'feedback' in sources:
        d = Path(feedback_dir) if feedback_dir else FEEDBACK_DIR
        files += sorted(d.glob('*.jsonl')) if d.is_dir() else []
    for f in files:
        if f.exists():
            st = f.stat()
            out.append((f.name, st.st_size, int(st.st_mtime)))
    return out


def pool_path(sources, seed, max_corpus=200, feedback_dir=None):
    key = hashlib.sha256(json.dumps({'sources': sorted(sources), 'seed': seed,
                                     'version': POOL_VERSION, 'max_corpus': max_corpus,
                                     'inputs': _inputs_identity(sources, feedback_dir),
                                     'aro': _aro_identity()}).encode()).hexdigest()[:16]
    return state.forge_dir() / 'pool' / f'{key}.jsonl'


def build_pool(sources=DEFAULT_SOURCES, seed=0, workers=6, max_corpus=200,
               log=print, feedback_dir=None):
    """Every candidate task of every source, references verified.

    Cached per (sources, seed, inputs, aro binary): the pool is a function of
    the language and the committed corpus, not of the round, so rebuilding it
    every round would only re-run the same programs.
    """
    path = pool_path(sources, seed, max_corpus, feedback_dir)
    if path.exists():
        pool = state.read_jsonl(path)
        log(f'pool: {len(pool)} tasks from cache {path.name}')
        return pool, {'cached': True, 'path': str(path)}
    rng = random.Random(seed)
    stats = {'by_source': {}, 'dropped': {}}
    # The check verdicts are cached in gen_cache's sqlite file, whose first
    # open switches it to WAL mode; opened by six threads at once, all but one
    # fail with "database is locked". Open it here, once, before the pools.
    import gen_cache
    gen_cache.cache()
    candidates = []
    programs = []
    if {'mutation', 'repair', 'plan'} & set(sources):
        programs = verified_programs(max_corpus=max_corpus)
        log(f'pool: {len(programs)} verified programs')
    if 'mutation' in sources:
        with ThreadPoolExecutor(max_workers=workers) as ex:
            for tasks_ in ex.map(lambda p: semantic_fix_tasks(p, MUTANTS_PER_CLASS),
                                 programs):
                candidates += tasks_
    if 'repair' in sources:
        rngs = [random.Random(rng.random()) for _ in programs]
        with ThreadPoolExecutor(max_workers=workers) as ex:
            for tasks_ in ex.map(repair_fix_tasks, programs, rngs):
                candidates += tasks_
    if 'plan' in sources:
        candidates += plan_tasks(programs)
    if 'taxonomy' in sources:
        candidates += taxonomy.generate(seed)
    if 'feedback' in sources:
        fb, dropped = feedback_tasks(feedback_dir)
        candidates += fb
        stats['dropped'].update({f'feedback: {k}': v for k, v in dropped.items()})
    log(f'pool: verifying {len(candidates)} candidate references')
    seen = set()
    pool = []
    with ThreadPoolExecutor(max_workers=workers) as ex:
        for task, (kept, why) in zip(candidates, ex.map(verify_reference, candidates)):
            if kept is None:
                stats['dropped'][why.split(':')[0]] = stats['dropped'].get(why.split(':')[0], 0) + 1
                continue
            if kept['id'] in seen:
                continue
            seen.add(kept['id'])
            pool.append(kept)
            stats['by_source'][kept['source']] = stats['by_source'].get(kept['source'], 0) + 1
    state.write_jsonl(path, pool)
    stats.update(cached=False, path=str(path))
    log(f'pool: {len(pool)} tasks kept {stats["by_source"]}, dropped {stats["dropped"]}')
    return pool, stats


# ── selection ───────────────────────────────────────────────────────────────

def history(before_rid=None):
    """({task_id: passed_any}) over the tasks earlier rounds probed."""
    out = {}
    for rid in state.round_ids():
        if before_rid and rid >= before_rid:
            continue
        verdicts = state.read_jsonl(state.round_dir(rid) / 'verdicts.jsonl')
        for v in verdicts:
            if v.get('variant', 'final') != 'final':
                continue
            tid = v.get('task_id')
            out[tid] = out.get(tid, False) or bool(v.get('passed'))
        for t in state.read_jsonl(state.round_dir(rid) / 'tasks.jsonl'):
            out.setdefault(t['id'], False)
    return out


def class_weights(classes, ledger_rates, target):
    """{cls: weight} from last round's per-class pass rates."""
    out = {}
    for cls in classes:
        rate = ledger_rates.get(cls)
        if rate is None:
            out[cls] = NEW_WEIGHT
        elif rate < target:
            out[cls] = WEAK_WEIGHT
        else:
            out[cls] = STRONG_WEIGHT
    return out


def select(pool, n, *, seed=0, ledger_rates=None, target=0.9, seen=None):
    """`n` tasks, weighted by class, fresh before re-probed failures, never a
    task an earlier round already saw passing."""
    rng = random.Random(seed)
    seen = seen or {}
    by_class = {}
    for t in pool:
        if seen.get(t['id']) is True:
            continue            # solved in an earlier round
        by_class.setdefault(t['cls'], []).append(t)
    queues = {}
    for cls, items in by_class.items():
        fresh = [t for t in items if t['id'] not in seen]
        retry = [t for t in items if t['id'] in seen]
        rng.shuffle(fresh)
        rng.shuffle(retry)
        queues[cls] = fresh + retry
    weights = class_weights(sorted(queues), ledger_rates or {}, target)
    chosen = []
    while len(chosen) < n:
        live = [c for c in sorted(queues) if queues[c]]
        if not live:
            break
        cls = rng.choices(live, weights=[weights[c] for c in live])[0]
        chosen.append(queues[cls].pop(0))
    return chosen, weights


def probe(rid, n, *, sources=DEFAULT_SOURCES, seed=0, target=0.9, workers=6,
          max_corpus=200, log=None, feedback_dir=None):
    """Write `<round>/tasks.jsonl`; returns a summary."""
    from forge import ledger as L
    log = log or (lambda m: state.log(rid, m))
    pool, pool_stats = build_pool(sources, seed=seed, workers=workers,
                                  max_corpus=max_corpus, log=log,
                                  feedback_dir=feedback_dir)
    prev = state.previous_round_id(rid)
    rates = L.class_rates(L.load(), prev) if prev else {}
    round_seed = int(hashlib.sha256(f'{seed}:{rid}'.encode()).hexdigest()[:8], 16)
    chosen, weights = select(pool, n, seed=round_seed, ledger_rates=rates,
                             target=target, seen=history(before_rid=rid))
    state.write_jsonl(state.round_dir(rid) / 'tasks.jsonl', chosen)
    summary = {'round': rid, 'tasks': len(chosen), 'pool': len(pool),
               'by_source': _count(chosen, 'source'), 'by_job': _count(chosen, 'job'),
               'by_class': _count(chosen, 'cls'),
               'weak_classes': sorted(c for c, w in weights.items() if w == WEAK_WEIGHT),
               'pool_stats': pool_stats}
    state.record('prober', rid, config={'sources': list(sources), 'seed': seed,
                                        'target': target},
                 metrics={k: summary[k] for k in ('tasks', 'pool', 'by_source',
                                                  'by_job', 'by_class')},
                 artifacts={'tasks': str(state.round_dir(rid) / 'tasks.jsonl'),
                            'pool': pool_stats.get('path')},
                 rows_in=len(pool), rows_out=len(chosen))
    return summary


def _count(rows, key):
    out = {}
    for r in rows:
        out[r.get(key)] = out.get(r.get(key), 0) + 1
    return dict(sorted(out.items(), key=lambda kv: (-kv[1], str(kv[0]))))
