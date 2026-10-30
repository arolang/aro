#!/usr/bin/env python3
"""Build the release functional benchmark (GitLab #932).

Writes `../generated.benchmark.json` and `../MANIFEST.json`: about
`functional_eval.RELEASE_TASKS_PER_JOB` tasks for each of the four jobs
`aro ask` has — write, fix, question, tools — every one verified against the
`aro` binary the build runs with.

    ARO_BIN=/path/to/aro python3 build.py          # rebuild
    ARO_BIN=/path/to/aro python3 build.py --check  # rebuild in memory, compare digests

Why a builder: the tasks are only as good as their references, and the only
way to know a reference is right is to run it. So the builder

  * runs every generated program and takes its expected output from the
    binary, refusing an instance whose output disagrees with the value the
    family computed in Python (families.py);
  * keeps a fix task only when its broken program really fails — `aro check`
    refuses it, or it runs and prints something other than the answer — and
    pastes the diagnostic the binary actually printed;
  * grades every question's reference against its own rubric, and runs the
    `evidence` program of every fact that has one;
  * grades every task's reference through `functional_eval.grade` exactly as a
    model's answer would be graded — tools tasks with a reference trajectory
    and workspace — and refuses to write a task whose reference fails;
  * admits a prompt only when `leakage.benchmark_leakage` finds no mineable
    corpus instruction within character-3-gram Jaccard 0.85 of it (#785's
    admission test).

The output depends on the binary: a different `aro` can print a different
diagnostic or render a value differently, which changes prompts and expected
outputs. The artefact is the JSON; MANIFEST.json records the binary version,
the digest and the leakage measurement, and a rebuild that changes the digest
is a new version of the benchmark and has to say so (`--version`).
"""
from __future__ import annotations

import argparse
import collections
import hashlib
import json
import os
import random
import re
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import date
from pathlib import Path

HERE = Path(__file__).resolve().parent
FUNCTIONAL_DIR = HERE.parent
TRAIN_ROOT = FUNCTIONAL_DIR.parents[2]
REPO_ROOT = TRAIN_ROOT.parent
sys.path.insert(0, str(TRAIN_ROOT / 'lib'))
sys.path.insert(0, str(HERE))

import functional_eval as fe  # noqa: E402
import leakage  # noqa: E402

import families  # noqa: E402
import mutations  # noqa: E402
import questions  # noqa: E402

OUT_FILE = fe.RELEASE_TASKS_FILE
MANIFEST_FILE = FUNCTIONAL_DIR / 'MANIFEST.json'
STATUS_SWIFT = REPO_ROOT / 'Sources' / 'AROParser' / 'HTTPStatusCatalog.swift'

SEED = 932
DEFAULT_VERSION = '1.0.0'
JOBS = ('write', 'fix', 'question', 'tools')
WORKERS = 8
# Families that transform a literal: an answer equal to its input is vacuous.
VACUITY_FAMILIES = {'string_case', 'trim_replace', 'encodings', 'concat'}

WRITE_TEMPLATES = [
    'Write a complete ARO application that {spec}.',
    'Give me an ARO program that {spec}.',
    'I need an ARO application that {spec}. Show the whole program.',
    'Write ARO code for an application that {spec}.',
    'Create an ARO app that {spec}.',
]
TOOLS_TEMPLATES = [
    'In this project, create main.aro with an ARO application that {spec}. '
    'Make sure it actually works before you tell me it is done.',
    'Add a main.aro to the current directory: an ARO application that {spec}. '
    'Check that it compiles and runs, then report back.',
    'Set up this project with a main.aro that {spec}, and verify it with the '
    'ARO tools before answering.',
    'Please write main.aro here — an ARO app that {spec} — and confirm it '
    'passes aro check.',
    'Put an ARO application in main.aro that {spec}. Run it to be sure.',
]

_ANSI_RE = re.compile(r'\x1b\[[0-9;]*m')
_STAMP_RE = re.compile(
    r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?')
_TMP_RE = re.compile(r'(?:/private)?/(?:var/folders|tmp)/[^\s\'"]*?(tmp[a-z0-9_]{6,})')


def aro_bin():
    return fe.aro_bin()


def aro_version():
    r = subprocess.run([aro_bin(), '--version'], capture_output=True, text=True, timeout=30)
    return (r.stdout or r.stderr).strip()


def live_catalog():
    r = subprocess.run([aro_bin(), 'actions', 'list', '--qualifiers', '--format', 'json'],
                       capture_output=True, text=True, timeout=60)
    return json.loads(r.stdout)


def canonical_diag(text, limit=12):
    text = _ANSI_RE.sub('', text or '')
    text = _STAMP_RE.sub('2026-01-01T00:00:00+0000', text)
    text = _TMP_RE.sub('./app', text)
    lines = [l.rstrip() for l in text.strip().split('\n')]
    lines = [l for l in lines if l.strip()][:limit]
    return '\n'.join(lines)


def answer_lines(output):
    """The lines a program printed, minus the interpreter's own `[OK]` line."""
    out = []
    for raw in (output or '').replace('\r', '').split('\n'):
        if raw.startswith('[OK]') or not raw.strip():
            continue
        out.append(fe.normalise(raw))
    return out


def run_check(program):
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / 'main.aro').write_text(program)
        r = subprocess.run([aro_bin(), 'check', tmp], capture_output=True, text=True,
                           timeout=fe.DEFAULT_TIMEOUT)
        return r.returncode, (r.stdout or '') + (r.stderr or '')


def pmap(fn, items):
    with ThreadPoolExecutor(WORKERS) as ex:
        return list(ex.map(fn, items))


def _expected(lines, strict):
    """expected_output and mode for a verified answer."""
    if strict:
        return '\n'.join(lines + ['__STRING__']), 'strict'
    return '\n'.join(lines), 'sequence'


def _shown(lines):
    return '\n'.join(lines)


# ── Programs ─────────────────────────────────────────────────────────────────

def verify_instances(instances, report):
    def one(inst):
        status, out = fe.run_program(inst['program'])
        return inst, status, out
    good = []
    for inst, status, out in pmap(one, instances):
        fam = inst['family']
        if status != 'ok':
            report['program_failed'][fam] += 1
            continue
        lines = answer_lines(out)
        if inst.get('expected') is not None and lines != inst['expected']:
            report['disagreed'][fam] += 1
            continue
        if inst.get('numeric') is not None:
            try:
                if len(lines) != 1 or float(lines[0]) != float(inst['numeric']):
                    report['disagreed'][fam] += 1
                    continue
            except ValueError:
                report['disagreed'][fam] += 1
                continue
        if not lines:
            report['program_failed'][fam] += 1
            continue
        if (fam in VACUITY_FAMILIES and len(lines) == 1
                and f'"{lines[0]}"' in inst['spec']):
            # The answer is the input: a program that transforms nothing
            # would pass, so the task measures nothing.
            report['vacuous'][fam] += 1
            continue
        inst['answer'] = lines
        good.append(inst)
    return good


def split_pools(instances):
    """Deal each family's instances round-robin to write / tools / fix, so the
    three jobs share families but never a program."""
    pools = {'write': [], 'tools': [], 'fix': []}
    order = ('write', 'tools', 'fix')
    per_family = collections.defaultdict(int)
    for inst in instances:
        k = per_family[inst['family']]
        per_family[inst['family']] += 1
        pools[order[k % 3]].append(inst)
    return pools


def write_tasks(pool):
    rng = random.Random(f'{SEED}:write')
    tasks = []
    for inst in pool:
        exp, mode = _expected(inst['answer'], inst['strict'])
        tasks.append({
            'id': None, 'job': 'write', 'grade_by': 'execution_output',
            'family': inst['family'], 'source': 'generated',
            'prompt': rng.choice(WRITE_TEMPLATES).format(spec=inst['spec']),
            'expected_output': exp, 'mode': mode,
            'reference': inst['program'],
        })
    return tasks


def tools_tasks(pool):
    rng = random.Random(f'{SEED}:tools')
    tasks = []
    for inst in pool:
        exp, mode = _expected(inst['answer'], inst['strict'])
        tasks.append({
            'id': None, 'job': 'tools', 'grade_by': 'tool_trajectory',
            'family': inst['family'], 'source': 'generated',
            'prompt': rng.choice(TOOLS_TEMPLATES).format(spec=inst['spec']),
            'must_call': [list(fe.VERIFY_TOOLS)],
            'expected_output': exp, 'mode': mode,
            'reference': inst['program'],
            'reference_trajectory': [
                {'tool': 'write_file',
                 'arguments': {'path': 'main.aro', 'content': inst['program']},
                 'ok': True},
                {'tool': 'aro_check', 'arguments': {'path': '.'}, 'ok': True},
            ],
        })
    return tasks


def _fix_prompt(broken, answer, caught_by, diag, with_diag, wrong_output):
    want = _shown(answer)
    if caught_by == 'check':
        head = ('This ARO program does not pass `aro check`, which reports:\n\n'
                f'```\n{diag}\n```\n\n' if with_diag else
                'This ARO program does not compile. ')
    elif wrong_output:
        head = ('This ARO program runs, but prints\n\n'
                f'```\n{diag}\n```\n\ninstead of what it should. ' if with_diag else
                'This ARO program runs but prints the wrong output. ')
    else:
        head = ('This ARO program passes `aro check` but fails when run:\n\n'
                f'```\n{diag}\n```\n\n' if with_diag else
                'This ARO program passes `aro check` but fails when it runs. ')
    return (head + 'Fix it and return the whole corrected program. When it '
            f'runs it must print:\n\n```\n{want}\n```\n\n```aro\n{broken}```')


def fix_tasks(pool, report):
    rng = random.Random(f'{SEED}:fix')
    used = collections.Counter()
    candidates = []
    for inst in pool:
        ops = list(mutations.OPERATORS)
        rng.shuffle(ops)
        ops.sort(key=lambda o: used[o[0].__name__])
        made = None
        for op, cls, _ in ops:
            broken = op(inst['program'], random.Random(f'{SEED}:{inst["key"]}:{op.__name__}'))
            if broken and broken != inst['program']:
                made = (op.__name__, cls, broken)
                used[op.__name__] += 1
                break
        if made:
            candidates.append((inst, made))
        else:
            report['fix_no_operator'] += 1

    def verify(item):
        inst, (op, cls, broken) = item
        exp, mode = _expected(inst['answer'], inst['strict'])
        probe = {'id': 'probe', 'job': 'fix', 'grade_by': 'execution_output',
                 'expected_output': exp, 'mode': mode}
        g = fe.grade(probe, broken)
        if g['passed'] is not False:
            return inst, op, cls, broken, None
        rc, check_out = run_check(broken)
        if rc != 0:
            caught_by, diag, wrong = 'check', canonical_diag(check_out), False
        else:
            status, out = fe.run_program(broken)
            caught_by = 'run'
            wrong = status == 'ok'
            diag = (_shown(answer_lines(out)) if wrong else canonical_diag(out))
        return inst, op, cls, broken, (caught_by, diag, wrong, exp, mode)

    tasks = []
    alt = 0
    for inst, op, cls, broken, info in pmap(verify, candidates):
        if info is None:
            report['fix_mutation_harmless'][op] += 1
            continue
        caught_by, diag, wrong, exp, mode = info
        with_diag = alt % 2 == 0
        alt += 1
        tasks.append({
            'id': None, 'job': 'fix', 'grade_by': 'execution_output',
            'family': inst['family'], 'source': 'generated',
            'mutation': op, 'diagnostic_class': cls, 'caught_by': caught_by,
            'prompt': _fix_prompt(broken, inst['answer'], caught_by, diag, with_diag, wrong),
            'expected_output': exp, 'mode': mode,
            'broken': broken, 'reference': inst['program'],
        })
    return tasks


# ── Questions ────────────────────────────────────────────────────────────────

def question_tasks(catalog, report):
    verbs = {v for a in catalog['builtin'] for v in a.get('verbs', [])}
    raw = questions.all_tasks(catalog['qualifiers'], STATUS_SWIFT.read_text(), verbs)

    def verify(q):
        ev = q.get('evidence')
        if ev:
            probe = {'id': 'evidence', 'grade_by': 'execution_output',
                     'expected_output': ev['expected_output']}
            g = fe.grade(probe, ev['program'])
            if g['passed'] is not True:
                return q, f'evidence: {g["reason"][:200]}'
        return q, None

    # A rubric phrase the prompt already contains is satisfied by an answer
    # that repeats the question. Alternatives that do are dropped; a required
    # phrase that does is a defect in questions.py and stops the build.
    echoes = []
    for q in raw:
        low = q['prompt'].lower()
        rubric = []
        for phrase in q['must_include']:
            if isinstance(phrase, list):
                kept = [p for p in phrase if p.lower() not in low]
                if not kept:
                    echoes.append((q['key'], phrase))
                rubric.append(kept)
            else:
                if phrase.lower() in low:
                    echoes.append((q['key'], phrase))
                rubric.append(phrase)
        q['must_include'] = rubric
    if echoes:
        raise SystemExit(f'rubric phrases the prompt already contains: {echoes}')

    out = []
    for q, err in pmap(verify, raw):
        if err:
            report['question_evidence_failed'].append({'key': q['key'], 'reason': err})
            continue
        out.append({
            'id': None, 'job': 'question', 'grade_by': 'doc_qa',
            'family': q['source'], 'source': 'generated', 'key': q['key'],
            'prompt': q['prompt'], 'must_include': q['must_include'],
            'must_not_include': q['must_not_include'],
            'reference': q['reference'],
            **({'evidence': q['evidence']} if q.get('evidence') else {}),
        })
    return out


# ── Assembly ─────────────────────────────────────────────────────────────────

def assign_ids(tasks, core_ids):
    counters = collections.Counter()
    for t in tasks:
        if t['job'] == 'question':
            base = f'rq-{t.pop("key")}'
        else:
            counters[(t['job'], t['family'])] += 1
            base = f'r{t["job"]}-{t["family"].replace("_", "-")}-{counters[(t["job"], t["family"])]:03d}'
        assert base not in core_ids, base
        t['id'] = base
    ids = [t['id'] for t in tasks]
    assert len(ids) == len(set(ids)), 'duplicate ids'


def cap_balanced(tasks, n):
    """At most n tasks, drawn round-robin across families so a family that
    happens to generate more instances does not crowd the others out."""
    by_family = collections.OrderedDict()
    for t in tasks:
        by_family.setdefault(t['family'], []).append(t)
    out = []
    while len(out) < n and any(by_family.values()):
        for fam in list(by_family):
            if by_family[fam] and len(out) < n:
                out.append(by_family[fam].pop(0))
    return out


def final_verify(tasks):
    """Every reference, graded as a model's answer would be."""
    def one(t):
        if t['job'] == 'tools':
            g = fe.grade(t, '', trajectory=t['reference_trajectory'],
                         workspace={'main.aro': t['reference']})
        elif t['job'] == 'question':
            g = fe.grade(t, t['reference'])
        else:
            g = fe.grade(t, t['reference'])
        return t, g
    good, bad = [], []
    for t, g in pmap(one, tasks):
        (good if g['passed'] is True else bad).append((t, g))
    return [t for t, _ in good], [{'id': t['id'], 'reason': g['reason'][:200]} for t, g in bad]


def build(version):
    t0 = time.time()
    report = {'program_failed': collections.Counter(), 'disagreed': collections.Counter(),
              'vacuous': collections.Counter(),
              'fix_no_operator': 0, 'fix_mutation_harmless': collections.Counter(),
              'question_evidence_failed': []}
    catalog = live_catalog()
    instances = families.generate(SEED)
    verified = verify_instances(instances, report)
    pools = split_pools(verified)
    by_job = {
        'write': write_tasks(pools['write']),
        'tools': tools_tasks(pools['tools']),
        'fix': fix_tasks(pools['fix'], report),
        'question': question_tasks(catalog, report),
    }

    # Leakage admission over every candidate prompt, before the cap, so the
    # cap draws from admitted tasks only.
    allc = [t for j in JOBS for t in by_job[j]]
    for i, t in enumerate(allc):
        t['_lid'] = f'c{i}'
    leak = leakage.benchmark_leakage([{'id': t['_lid'], 'prompt': t['prompt']} for t in allc])
    leaked = {v['id'] for v in leak['violations']}
    dropped_leak = collections.Counter()
    for j in JOBS:
        keep = []
        for t in by_job[j]:
            if t['_lid'] in leaked:
                dropped_leak[j] += 1
            else:
                keep.append(t)
        by_job[j] = keep

    for j in JOBS:
        by_job[j] = cap_balanced(by_job[j], fe.RELEASE_TASKS_PER_JOB)
    tasks = [t for j in JOBS for t in by_job[j]]
    for t in tasks:
        t.pop('_lid', None)
    core_ids = {t['id'] for t in fe.load_tasks()}
    assign_ids(tasks, core_ids)

    tasks, failed = final_verify(tasks)
    if failed:
        raise SystemExit(f'{len(failed)} reference(s) fail their own grade: {failed[:5]}')

    # The nearest corpus instruction over the admitted set, for the record.
    admitted = leakage.benchmark_leakage([{'id': t['id'], 'prompt': t['prompt']} for t in tasks])
    order = {j: i for i, j in enumerate(JOBS)}
    tasks.sort(key=lambda t: (order[t['job']], t['id']))
    doc = {
        '_doc': ('Release functional benchmark (GitLab #932), generated by '
                 'authoring/build.py. Graded by functional_eval exactly like the '
                 'hand-written tasks.json: write/fix by running the program '
                 '(execution_output; `strict` for selection tasks, where extra '
                 'lines would hide a wrong answer), question by the doc_qa '
                 'rubric, tools by the tool trajectory (a verifying tool call '
                 'after the last edit) and then the program\'s output. Every '
                 'reference passed its own grade against the binary named in '
                 '`_built_with`. Never mined: `.never-mine` and `.benchmark.`.'),
        '_version': version,
        '_built_with': aro_version(),
        'tasks': tasks,
    }
    text = json.dumps(doc, indent=1, ensure_ascii=False) + '\n'
    counts = collections.Counter(t['job'] for t in tasks)
    fams = {j: dict(sorted(collections.Counter(t['family'] for t in tasks if t['job'] == j).items()))
            for j in JOBS}
    manifest = {
        '_doc': ('Build record for generated.benchmark.json (GitLab #932). The '
                 'digest pins the artefact: a test fails when the JSON changes '
                 'without this file changing with it.'),
        'version': version,
        'built_at': date.today().isoformat(),
        'built_with_aro': doc['_built_with'],
        'seed': SEED,
        'tasks_file': OUT_FILE.name,
        'tasks_sha256': hashlib.sha256(text.encode()).hexdigest(),
        'n_tasks': len(tasks),
        'per_job': {j: counts[j] for j in JOBS},
        'target_per_job': fe.RELEASE_TASKS_PER_JOB,
        'per_family': fams,
        'fix_mutations': dict(sorted(collections.Counter(
            t['mutation'] for t in tasks if t['job'] == 'fix').items())),
        'fix_caught_by': dict(collections.Counter(
            t['caught_by'] for t in tasks if t['job'] == 'fix')),
        'dropped': {
            'program_failed': dict(report['program_failed']),
            'disagreed_with_python': dict(report['disagreed']),
            'vacuous': dict(report['vacuous']),
            'fix_mutation_harmless': dict(report['fix_mutation_harmless']),
            'fix_no_operator': report['fix_no_operator'],
            'question_evidence_failed': report['question_evidence_failed'],
            'leakage': dict(dropped_leak),
        },
        'leakage': {
            'measure': 'character 3-gram Jaccard over normalised prompt text',
            'threshold': leak['threshold'],
            'corpus_files': leak['n_corpus_files'],
            'corpus_instructions': leak['n_corpus_instructions'],
            'candidates_checked': leak['n_prompts'],
            'violations_dropped': len(leaked),
            'admitted_violations': len(admitted['violations']),
            'admitted_max_similarity': admitted['max_similarity'],
        },
        'build_seconds': round(time.time() - t0, 1),
    }
    return text, manifest


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--version', default=None,
                    help='benchmark version to stamp (default: keep the current one)')
    ap.add_argument('--check', action='store_true',
                    help='rebuild in memory and report whether the digest would change')
    args = ap.parse_args(argv)
    current = json.loads(MANIFEST_FILE.read_text()) if MANIFEST_FILE.exists() else {}
    version = args.version or current.get('version') or DEFAULT_VERSION
    text, manifest = build(version)
    if args.check:
        same = manifest['tasks_sha256'] == current.get('tasks_sha256')
        print('digest unchanged' if same else
              f'digest would change: {current.get("tasks_sha256")} -> {manifest["tasks_sha256"]}')
        return 0 if same else 1
    OUT_FILE.write_text(text)
    MANIFEST_FILE.write_text(json.dumps(manifest, indent=1, ensure_ascii=False) + '\n')
    print(json.dumps({k: manifest[k] for k in ('per_job', 'dropped', 'leakage', 'build_seconds')},
                     indent=1))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
