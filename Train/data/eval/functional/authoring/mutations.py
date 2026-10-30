"""Mutation operators for the `fix` job (GitLab #932).

Each operator takes a verified program and returns the broken version, or
None when the program has nothing it can break. The classes follow
`Train/docs/aro-llm-finetuning.md` §2.2: most are caught by `aro check`
(grammar and vocabulary), and a share pass the checker and go wrong when run —
the class the docs single out as the one a model is weakest at, and the one a
parse-only grade cannot see.

An operator does not decide whether its mutation worked. build.py runs the
broken program and keeps the task only when it really fails — either the
checker refuses it or it runs and prints something other than the answer —
so an operator that turns out to be harmless on some program is dropped there
rather than shipped as a fix task with nothing to fix.
"""
from __future__ import annotations

import re

_STMT_RE = re.compile(r'^(\s+)([A-Z][A-Za-z]*)( .*\.)$')


def _lines(program):
    return program.split('\n')


def _join(lines):
    return '\n'.join(lines)


def _statement_indices(lines):
    return [i for i, l in enumerate(lines) if _STMT_RE.match(l)]


def missing_period(program, rng):
    lines = _lines(program)
    idx = [i for i in _statement_indices(lines) if not lines[i].strip().startswith('Return')]
    if not idx:
        return None
    i = rng.choice(idx)
    lines[i] = lines[i][:-1]
    return _join(lines)


def missing_brace(program, rng):
    lines = _lines(program)
    # The Application-Start's own closing brace: the first column-0 '}'.
    for i, l in enumerate(lines):
        if l == '}':
            del lines[i]
            return _join(lines)
    return None


def bracketed_verb(program, rng):
    lines = _lines(program)
    idx = [i for i in _statement_indices(lines)
           if not lines[i].strip().startswith(('Return', 'Application.'))]
    if not idx:
        return None
    i = rng.choice(idx)
    m = _STMT_RE.match(lines[i])
    lines[i] = f'{m.group(1)}<{m.group(2)}>{m.group(3)}'
    return _join(lines)


INVENTED_FOR_LOG = ('Display', 'Echo', 'Console')


def invented_verb(program, rng):
    lines = _lines(program)
    idx = [i for i, l in enumerate(lines) if re.match(r'^\s+Log <', l)]
    if not idx:
        return None
    i = rng.choice(idx)
    lines[i] = lines[i].replace('Log <', rng.choice(INVENTED_FOR_LOG) + ' <', 1)
    return _join(lines)


def wrong_preposition(program, rng):
    lines = _lines(program)
    idx = [i for i, l in enumerate(lines) if ' to the <console>.' in l]
    if not idx:
        return None
    i = rng.choice(idx)
    lines[i] = lines[i].replace(' to the <console>.',
                                rng.choice([' into the <console>.', ' from the <console>.']))
    return _join(lines)


# Plausible names that are not qualifiers — the ones a model reaches for.
INVENTED_QUALIFIERS = {
    'length': 'size', 'count': 'size', 'sum': 'total', 'avg': 'mean',
    'uppercase': 'upper', 'lowercase': 'lower', 'trim': 'strip',
    'join': 'concat', 'unique': 'distinct', 'replace': 'substitute',
    'basename': 'filename', 'extension': 'ext', 'stem': 'name-only',
    'dirname': 'parent', 'base64-encode': 'base64', 'url-encode': 'urlencode',
    'html-escape': 'escape', 'sha256': 'sha-256', 'lines': 'linecount',
    'fixed': 'round', 'captures': 'groups', 'all-captures': 'findall',
    'union': 'merge', 'intersect': 'intersection', 'difference': 'minus',
    'symmetric-difference': 'xor',
}


def invented_qualifier(program, rng):
    hits = []
    for m in re.finditer(r'<([a-z][a-z0-9-]*): ([a-z0-9-]+)>', program):
        if m.group(2) in INVENTED_QUALIFIERS and 'Compute the' in program[max(0, m.start() - 20):m.start()]:
            hits.append(m)
    if not hits:
        return None
    m = rng.choice(hits)
    new = f'<{m.group(1)}: {INVENTED_QUALIFIERS[m.group(2)]}>'
    return program[:m.start()] + new + program[m.end():]


_BIND_RE = re.compile(r'^\s+(?:Create|Compute) the <([a-z][a-z0-9-]*)')


def rebinding(program, rng):
    """Give a Compute the name of something already bound, the way a Python
    habit (`total = total * 2`) would, and carry the rename downstream."""
    lines = _lines(program)
    bound = []
    for i, l in enumerate(lines):
        m = re.match(r'^(\s+)Compute the <([a-z][a-z0-9-]*)(:[^>]*)?> from (.*)$', l)
        if m and bound:
            reads = [b for b in bound if f'<{b}>' in m.group(4)]
            if reads:
                old, new = m.group(2), reads[-1]
                lines[i] = l.replace(f'<{old}', f'<{new}', 1)
                for j in range(i + 1, len(lines)):
                    lines[j] = (lines[j].replace(f'<{old}>', f'<{new}>')
                                .replace(f'<{old}:', f'<{new}:'))
                return _join(lines)
        b = _BIND_RE.match(l)
        if b:
            bound.append(b.group(1))
    return None


def type_in_qualifier(program, rng):
    m = re.search(r'Compute the <([a-z-]+)> as (Integer|Float|Currency) from', program)
    if not m:
        return None
    return program[:m.start()] + f'Compute the <{m.group(1)}: {m.group(2)}> from' + program[m.end():]


def hyphenated_operator(program, rng):
    for a, b in ((' starts with ', ' starts-with '), (' ends with ', ' ends-with '),
                 (' subset of ', ' subset-of ')):
        if a in program:
            return program.replace(a, b, 1)
    return None


def unbracketed_noun(program, rng):
    lines = _lines(program)
    idx = [i for i, l in enumerate(lines) if re.match(r'^\s+Log <[a-z-]+> to', l)]
    if not idx:
        return None
    i = rng.choice(idx)
    lines[i] = re.sub(r'Log <([a-z-]+)>', r'Log \1', lines[i], count=1)
    return _join(lines)


def action_as_qualifier(program, rng):
    m = re.search(r'(Sort|Reverse) the <([a-z-]+)(: descending)?> for the <([a-z-]+)>\.', program)
    if not m:
        return None
    q = 'reverse' if m.group(1) == 'Reverse' else 'sort'
    return (program[:m.start()] + f'Compute the <{m.group(2)}: {q}> from <{m.group(4)}>.'
            + program[m.end():])


def if_for_when(program, rng):
    if ' when <' not in program:
        return None
    return program.replace(' when <', ' if <', 1)


# ── Pass the checker, fail when run ──────────────────────────────────────────

def plus_concat(program, rng):
    if ' ++ ' not in program:
        return None
    return program.replace(' ++ ', ' + ', 1)


def exclusive_range(program, rng):
    m = re.search(r'for each <([a-z]+)> in (\d+)->(\d+) \{', program)
    if not m:
        return None
    return (program[:m.start()] + f'for <{m.group(1)}> from {m.group(2)} to {m.group(3)} {{'
            + program[m.end():])


def index_zero(program, rng):
    if ': first>' not in program:
        return None
    return program.replace(': first>', ': 0>', 1)


def undefined_variable(program, rng):
    lines = _lines(program)
    idx = [i for i, l in enumerate(lines) if re.match(r'^\s+Log <[a-z-]+>', l)]
    if not idx:
        return None
    i = rng.choice(idx)
    lines[i] = re.sub(r'Log <([a-z-]+)>', lambda m: f'Log <{m.group(1)}s>', lines[i], count=1)
    return _join(lines)


# (operator, diagnostic class, what the prompt says is wrong)
OPERATORS = [
    (missing_period, 'syntax', 'check'),
    (missing_brace, 'syntax', 'check'),
    (bracketed_verb, 'syntax', 'check'),
    (unbracketed_noun, 'syntax', 'check'),
    (if_for_when, 'syntax', 'check'),
    (hyphenated_operator, 'syntax', 'check'),
    (invented_verb, 'vocabulary', 'check'),
    (invented_qualifier, 'vocabulary', 'check'),
    (action_as_qualifier, 'vocabulary', 'check'),
    (type_in_qualifier, 'vocabulary', 'check'),
    (rebinding, 'immutability', 'check'),
    (wrong_preposition, 'preposition', 'run'),
    (plus_concat, 'semantics', 'run'),
    (exclusive_range, 'semantics', 'run'),
    (index_zero, 'semantics', 'run'),
    (undefined_variable, 'semantics', 'run'),
]
