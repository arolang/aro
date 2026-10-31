"""Seeded task taxonomy for the prober (GitLab #946).

The aro-ask Query Cookbook groups what users ask into knowledge, REPL, apps,
debug, data, git and meta; the last probe's weak domains were conditionals,
Throw, Publish, configuration and REST (GitLab #797). This module turns those
categories into tasks whose truth the toolchain or the catalogs already hold,
so no task here needs a person — or a model — to say what the right answer is:

  * write tasks (data, conditionals, iteration, arithmetic) carry a reference
    program from a template; the prober runs it, and only a reference that
    passes the judge becomes a task, with its own output as the expected one;
  * question tasks (knowledge, git, meta) are graded by a rubric read off the
    extracted catalogs (`lib/aro_*_catalog.json`) or a fact stated in the
    project's own CLAUDE.md;
  * tools tasks ask for a program *and* a verification, graded on the
    trajectory (`aro_check` after the last edit) and on the program's output.

Where the cookbook has categories here that cannot be graded without a
person — REPL one-liners (no entry point to run), REST (needs a server and a
client), Throw (an expected failure) — there are no generators; `plan.md`
tasks (prober) and the human review queue (repairer) are where they come from.

Every generator is deterministic for a given seed, so a round can be rebuilt.
"""

from __future__ import annotations

import json
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import paths  # noqa: E402

from forge import tasks as T  # noqa: E402

CATEGORIES = ('knowledge', 'data', 'domain', 'git', 'meta', 'tools')

# Qualifiers whose output is not a function of the input.
_NONDETERMINISTIC = {'random', 'absolute', 'date', 'distance', 'format', 'markdown',
                     'identity', 'hash', 'sha256'}

_STRING_LITERALS = ('"Hello, World"', '"  padded text  "', '"a-b-c"',
                    '"https://example.com/a/../b?q=1#top"', '"docs/report.final.pdf"')
_LIST_LITERALS = ('[3, 1, 2, 3]', '[10, 20, 30]', '["b", "a", "b", "c"]')

_PROGRAM = """(Application-Start: {name}) {{
{body}
    Return an <OK: status> for the <startup>.
}}
"""


def _program(name, *lines):
    return _PROGRAM.format(name=name, body='\n'.join(f'    {l}' for l in lines))


def _load(path):
    import leakage
    leakage.assert_mineable([path])
    return json.loads(Path(path).read_text())


# ── data: one qualifier, one literal ─────────────────────────────────────────

def qualifier_tasks(rng, catalog=None):
    catalog = catalog if catalog is not None else _load(paths.QUALIFIER_CATALOG)
    out = []
    for name, meta in sorted(catalog.items()):
        if not meta.get('builtin') or meta.get('accepts_parameters'):
            continue
        if name in _NONDETERMINISTIC:
            continue
        types = meta.get('input_types') or []
        if 'String' in types:
            pool = _STRING_LITERALS
        elif 'List' in types:
            pool = _LIST_LITERALS
        else:
            continue
        literal = rng.choice(pool)
        desc = (meta.get('description') or '').split(';')[0].strip().rstrip('.')
        ref = _program('Qualifier Probe',
                       f'Create the <value> with {literal}.',
                       f'Compute the <result: {name}> from the <value>.',
                       'Log <result> to the <console>.')
        named = rng.random() < 0.5
        if named:
            prompt = (f'Write an ARO program that applies the `{name}` Compute '
                      f'qualifier to {literal} and logs the result to the console.')
        else:
            prompt = (f'Write an ARO program that takes {literal}, computes this '
                      f'from it — {desc[:1].lower() + desc[1:]} — and logs the '
                      'result to the console.')
        out.append(T.make('taxonomy', 'write',
                          f'qualifier:{"named" if named else "described"}', prompt,
                          'execution_output', origin=f'qualifier:{name}',
                          reference={'main.aro': ref}, expected_output='',
                          subclass=name, category='data'))
    return out


# ── domain: conditionals, match, iteration, arithmetic ──────────────────────

def domain_tasks(rng):
    out = []
    for v, t in ((12, 10), (3, 7), (7, 7), (100, 50)):
        ref = _program('Conditional Probe',
                       f'Create the <n> with {v}.',
                       f'Log "big" to the <console> when <n> > {t}.',
                       f'Log "small" to the <console> when <n> <= {t}.')
        out.append(T.make(
            'taxonomy', 'write', 'domain:conditionals',
            f'Write an ARO program that sets <n> to {v}, then logs "big" when n is '
            f'greater than {t} and "small" otherwise.',
            'execution_output', origin='template:when', extra_id=f'{v}/{t}',
            reference={'main.aro': ref}, expected_output='', category='domain'))
    for color in ('red', 'green', 'blue'):
        ref = _program('Match Probe',
                       f'Create the <color> with "{color}".',
                       'match <color> {',
                       '    case "red" {',
                       '        Log "stop" to the <console>.',
                       '    }',
                       '    case "green" {',
                       '        Log "go" to the <console>.',
                       '    }',
                       '    otherwise {',
                       '        Log "wait" to the <console>.',
                       '    }',
                       '}')
        out.append(T.make(
            'taxonomy', 'write', 'domain:match',
            f'Write an ARO program that sets <color> to "{color}" and uses a match '
            'to log "stop" for red, "go" for green and "wait" for anything else.',
            'execution_output', origin='template:match', extra_id=color,
            reference={'main.aro': ref}, expected_output='', category='domain'))
    for items in ('["alpha", "beta", "gamma"]', '[1, 2, 3, 4]'):
        ref = _program('Iteration Probe',
                       f'Create the <items> with {items}.',
                       'for each <item> in <items> {',
                       '    Log <item> to the <console>.',
                       '}')
        out.append(T.make(
            'taxonomy', 'write', 'domain:iteration',
            f'Write an ARO program that logs every element of {items} on its own '
            'line, in order.',
            'execution_output', origin='template:for-each', extra_id=items,
            reference={'main.aro': ref}, expected_output='', category='domain'))
    for a, b, c in ((6, 7, 1), (12, 3, 5), (9, 9, 0)):
        ref = _program('Arithmetic Probe',
                       f'Compute the <result> from {a} * {b} + {c}.',
                       'Log <result> to the <console>.')
        out.append(T.make(
            'taxonomy', 'write', 'domain:arithmetic',
            f'Write an ARO program that computes {a} times {b} plus {c} and logs '
            'the result.',
            'execution_output', origin='template:compute', extra_id=f'{a}/{b}/{c}',
            reference={'main.aro': ref}, expected_output='', category='domain'))
    return out


# ── tools: write, then verify ────────────────────────────────────────────────

def tools_tasks(rng):
    out = []
    for word, tool in (('forged', 'aro_check'), ('verified', 'aro_check'),
                       ('ready', 'aro_run'), ('checked', 'aro_run')):
        ref = _program('Tools Probe', f'Log "{word}" to the <console>.')
        verb = 'check it with aro_check' if tool == 'aro_check' else 'run it with aro_run'
        out.append(T.make(
            'taxonomy', 'tools', f'tools:{tool}',
            f'Create main.aro in this project: an ARO application that logs "{word}" '
            f'to the console. Then {verb} before you answer.',
            'tool_trajectory', origin=f'template:{tool}', extra_id=word,
            reference={'main.aro': ref}, expected_output=word, must_call=[tool],
            category='tools'))
    return out


# ── knowledge: questions the catalogs answer ────────────────────────────────

# Words a substring rubric can look for without matching inside another word.
_DISTINCT_PREPOSITIONS = {'from', 'into', 'against', 'via', 'with'}
_DISTINCT_ROLES = {'request', 'response', 'export', 'server'}


def _append(out, *args, **kw):
    """Append a task, skipping one whose rubric the question itself would
    satisfy (tasks.validate refuses it; a generated question just drops)."""
    try:
        out.append(T.make(*args, **kw))
    except ValueError as e:
        if 'is in the question' not in str(e):
            raise


def knowledge_tasks(rng, actions=None, qualifiers=None):
    actions = actions if actions is not None else _load(paths.ACTION_CATALOG)
    qualifiers = qualifiers if qualifiers is not None else _load(paths.QUALIFIER_CATALOG)
    out = []
    for verb, meta in sorted(actions.items()):
        name = verb[:1].upper() + verb[1:]
        role = (meta.get('role') or '').lower()
        if role in _DISTINCT_ROLES:
            _append(out,
                'taxonomy', 'question', 'catalog:role',
                f'In ARO, which data-flow role does the {name} action have?',
                'doc_qa', origin=f'action:{verb}', must_include=[role],
                reference=f'{name} is a {role.upper()} action ({meta.get("role_label", "")}).',
                category='knowledge')
        preps = set(meta.get('prepositions') or [])
        if preps and preps <= _DISTINCT_PREPOSITIONS:
            _append(out,
                'taxonomy', 'question', 'catalog:prepositions',
                f'Which prepositions does the ARO {name} action accept?',
                'doc_qa', origin=f'action:{verb}', must_include=sorted(preps),
                reference=f'{name} accepts: {", ".join(sorted(preps))}.',
                category='knowledge')
    for name, meta in sorted(qualifiers.items()):
        desc = (meta.get('description') or '').strip()
        if not meta.get('builtin') or not desc or name in desc.lower() or len(name) < 4:
            continue
        aliases = [name]
        if '(alias of ' in desc:
            continue
        _append(out,
            'taxonomy', 'question', 'catalog:qualifier',
            f'Which built-in ARO Compute qualifier does this: {desc}?',
            'doc_qa', origin=f'qualifier:{name}', must_include=[aliases],
            reference=f'`{name}`: Compute the <result: {name}> from the <value>.',
            category='knowledge')
    return out


# ── git and meta: facts the project states (CLAUDE.md, ARO-0080) ────────────

_GIT = (
    # The answer word must not be in the question: the rubric is a substring
    # match, and a reply that only restates the question would pass.
    ('Which ARO action adds changed files to the git index?', ['stage']),
    ('Which ARO action records the indexed changes in the git history?', ['commit']),
    ('Which ARO action switches the working tree to another branch?', ['checkout']),
    ('Which ARO action puts a named label on the current git revision?', ['tag']),
    ('Which ARO action copies a remote repository into a local directory?', ['clone']),
    ('Which ARO action fetches remote changes and merges them in?', ['pull']),
    ('Which system object do the ARO version-control actions read from and write to?',
     ['<git>']),
)

_META = (
    ('How many Application-Start feature sets does an ARO application have?',
     [['exactly one', 'only one', 'a single', 'exactly 1', 'one application-start']]),
    ('Which file must an ARO application contain for its HTTP server to start?',
     ['openapi.yaml']),
    ('Can an ARO variable be rebound after it has been bound?',
     [['immutable', 'cannot be rebound', 'cannot rebind', 'can not be rebound']]),
    ('Which ARO action keeps an application running so it can process events?',
     ['keepalive']),
    ('Which ARO action emits an event and waits for its handlers to finish?',
     ['deliver']),
    ('Which environment variable turns off deferred statement execution in ARO?',
     ['aro_no_defer']),
    ('Which command checks the .aro files of an application without running it?',
     ['aro check']),
    ('Which command runs the colocated tests of an ARO application?',
     ['aro test']),
    ('In which directory of an ARO application do plugins live?',
     ['plugins/']),
    ('What does an ARO Retrieve bind when its where clause matches nothing?',
     [['empty list', 'an empty', 'empty collection']]),
)


def fact_tasks(rng):
    out = []
    for prompt, must in _GIT:
        out.append(T.make('taxonomy', 'question', 'git:actions', prompt, 'doc_qa',
                          origin='ARO-0080', must_include=must, category='git'))
    for prompt, must in _META:
        out.append(T.make('taxonomy', 'question', 'meta:facts', prompt, 'doc_qa',
                          origin='CLAUDE.md', must_include=must, category='meta'))
    return out


def generate(seed=0):
    """Every taxonomy task, references not yet verified (the prober runs
    them through the judge and keeps those that pass)."""
    rng = random.Random(seed)
    out = []
    out += qualifier_tasks(rng)
    out += domain_tasks(rng)
    out += tools_tasks(rng)
    out += knowledge_tasks(rng)
    out += fact_tasks(rng)
    return out
