"""Check-passing semantic mistakes, graded by execution (GitLab #927).

The model is "reliable on grammar, unreliable on semantics": 472 runnable
blocks in the 10 007-pair corpus pass `aro check` and fail when run. Every
negative the preference stages had was a mutation the *checker* complains
about, so the class of mistake the checker cannot see had no negatives at all.

Each mutator here applies one recurring semantic mistake to a program that
runs. A mutant becomes the rejected half of a preference pair only when

* `aro check` still passes it, and raises no warning the original did not
  (otherwise the checker would have caught it, and 35's repair family already
  covers that), and
* `aro run` observably disagrees with the original: a different transcript,
  or a failure at run time.

The observed difference is recorded as the pair's `reason`, so the signal can
be audited and re-derived when the language moves.

The mistakes, each verified against the runtime:

  concat_operator     `+` between strings — a run-time type error; `++` joins text
  operand_swap        `<a> - <b>` written `<b> - <a>` (also `/`, `%`, `++`)
  wrong_operator      `+` for `-`, `*` for `/` and back
  comparison_boundary `>` for `>=`, `<` for `<=` and back
  dropped_guard       the `when` guard left off a statement
  wrong_qualifier     uppercase/lowercase, sum/avg, min/max, first/last, union/intersect
  list_index          an element index off by one — `<xs: 0>` is the LAST element
  range_end           `1->3` treated as exclusive (written `1->2`); ranges include both ends
  null_vs_empty       `is null` after a Retrieve, which binds an empty list
  emit_vs_deliver     `Emit` where the next statement needs the handler's effect, and back
"""

from __future__ import annotations

import re

# ── Masking: operate on code, never inside a string or a name ────────────────

_STRING_RE = re.compile(r'"(?:[^"\\]|\\.)*"')
_ANGLE_RE = re.compile(r'<[^<>\n]*>')
_COMMENT_RE = re.compile(r'\(\*.*?\*\)')


def _mask(line: str, angles=True) -> str:
    """`line` with string literals, comments and (optionally) the inside of
    `<…>` replaced by NULs, so a regex over the result only sees operators.
    Positions are preserved."""
    def blank(m):
        s = m.group(0)
        return s[0] + '\0' * (len(s) - 2) + s[-1] if len(s) >= 2 else s
    out = _COMMENT_RE.sub(lambda m: '\0' * len(m.group(0)), line)
    out = _STRING_RE.sub(blank, out)
    if angles:
        out = _ANGLE_RE.sub(blank, out)
    return out


def _is_statement(line: str) -> bool:
    s = line.strip()
    return bool(s) and s.endswith('.') and not s.startswith(('(*', '(', '}', '#'))


def _code_lines(code: str):
    """(index, line) for every line that is not inside a `(* … *)` comment.

    Single-line comments are masked by _mask(); a comment spanning lines
    (the banner many examples open with) is skipped here whole, so a `1->10`
    in its prose is never mistaken for a range.
    """
    out, depth = [], 0
    for i, line in enumerate(code.split('\n')):
        stripped = _COMMENT_RE.sub('', line)
        opens, closes = stripped.count('(*'), stripped.count('*)')
        if depth == 0 and opens == 0:
            out.append((i, line))
        depth = max(0, depth + opens - closes)
    return out


def _sites(code: str):
    """(index, line) for every statement line."""
    return [(i, l) for i, l in _code_lines(code) if _is_statement(l)]


def _replace_line(code, i, new_line):
    lines = code.split('\n')
    lines[i] = new_line
    return '\n'.join(lines)


# ── The mutators: code -> [(mutant, what was done)] ──────────────────────────

def concat_operator(code):
    out = []
    for i, line in _sites(code):
        m = re.search(r'\s\+\+\s', _mask(line))
        if m:
            new = line[:m.start()] + ' + ' + line[m.end():]
            out.append((_replace_line(code, i, new),
                        'joined text with `+` instead of `++`'))
    return out


_OPERAND = r'(<[^<>\n]+>|-?\d+(?:\.\d+)?|"(?:[^"\\]|\\.)*")'
_SWAP_RE = re.compile(_OPERAND + r'(\s+)(-|/|%|\+\+)(\s+)' + _OPERAND)


def operand_swap(code):
    out = []
    for i, line in _sites(code):
        masked = _mask(line, angles=False)
        for m in _SWAP_RE.finditer(line):
            if '\0' in masked[m.start(2):m.end(4)]:
                continue            # the operator sits inside a string
            a, op, b = m.group(1), m.group(3), m.group(5)
            if a == b:
                continue
            new = line[:m.start()] + f'{b}{m.group(2)}{op}{m.group(4)}{a}' + line[m.end():]
            out.append((_replace_line(code, i, new),
                        f'swapped the operands of `{op}`'))
            break
    return out


_OP_SWAPS = {'+': '-', '-': '+', '*': '/', '/': '*'}


def wrong_operator(code):
    out = []
    for i, line in _sites(code):
        if not re.match(r'\s*Compute\b', line):
            continue
        masked = _mask(line)
        m = re.search(r'(?<=\s)([-+*/])(?=\s)', masked)
        if m and masked[m.start() - 2:m.start()] != '++' and \
                masked[m.end():m.end() + 1] != '+':
            op = m.group(1)
            new = line[:m.start()] + _OP_SWAPS[op] + line[m.end():]
            out.append((_replace_line(code, i, new),
                        f'used `{_OP_SWAPS[op]}` where the program needs `{op}`'))
    return out


_CMP_SWAPS = {'>=': '>', '>': '>=', '<=': '<', '<': '<='}


def comparison_boundary(code):
    out = []
    for i, line in _code_lines(code):
        if not re.search(r'\b(?:when|where)\b', line):
            continue
        masked = _mask(line)
        m = re.search(r'(?<=\s)(>=|<=|>|<)(?=\s)', masked)
        if m:
            op = m.group(1)
            new = line[:m.start()] + _CMP_SWAPS[op] + line[m.end():]
            out.append((_replace_line(code, i, new),
                        f'compared with `{_CMP_SWAPS[op]}` where the boundary needs `{op}`'))
    return out


def dropped_guard(code):
    out = []
    for i, line in _sites(code):
        masked = _mask(line)
        m = re.search(r'\s+when\s+.*\.\s*$', masked)
        if m and not line.lstrip().startswith(('for ', 'parallel ')):
            new = line[:m.start()] + '.'
            out.append((_replace_line(code, i, new),
                        'left the `when` guard off the statement'))
    return out


_QUALIFIER_SWAPS = {
    'uppercase': 'lowercase', 'lowercase': 'uppercase',
    'sum': 'avg', 'avg': 'sum', 'average': 'sum',
    'first': 'last', 'last': 'first',            # Extract specifiers
    'union': 'intersect', 'intersect': 'union', 'difference': 'intersect',
    'symmetric-difference': 'difference',
    'basename': 'dirname', 'dirname': 'basename',
    'extension': 'stem', 'stem': 'extension',
}


def wrong_qualifier(code):
    out = []
    for i, line in _sites(code):
        masked = _mask(line, angles=False)
        for m in re.finditer(r'<([\w-]+):\s*([a-z][\w-]*)\s*>', line):
            if '\0' in masked[m.start():m.end()]:
                continue
            q = m.group(2)
            if q in _QUALIFIER_SWAPS:
                new = (line[:m.start(2)] + _QUALIFIER_SWAPS[q] + line[m.end(2):])
                out.append((_replace_line(code, i, new),
                            f'used the `{_QUALIFIER_SWAPS[q]}` qualifier where the program needs `{q}`'))
                break
    return out


_FIRST_RE = re.compile(
    r'^(\s*Extract\s+(?:the\s+|an?\s+)?)<([\w-]+):\s*first\s*>(\s+from\s+(?:the\s+)?)<([\w-]+)>')


def list_index(code):
    out = []
    for i, line in _sites(code):
        # The recurring one: `<xs: 0>` written for the first element.
        m = _FIRST_RE.match(line)
        if m:
            new = (f'{m.group(1)}<{m.group(2)}>{m.group(3)}<{m.group(4)}: 0>'
                   + line[m.end():])
            out.append((_replace_line(code, i, new),
                        'read `<xs: 0>` as the first element; index 0 is the last'))
            continue
        masked = _mask(line, angles=False)
        for m in re.finditer(r'<([\w-]+):\s*(\d+)\s*>', line):
            if '\0' in masked[m.start():m.end()]:
                continue
            k = int(m.group(2))
            new = line[:m.start(2)] + str(k + 1) + line[m.end(2):]
            out.append((_replace_line(code, i, new),
                        f'indexed element {k + 1} where the program needs {k} '
                        f'(index 0 is the last element)'))
            break
    return out


def range_end(code):
    out = []
    for i, line in _code_lines(code):
        masked = _mask(line)
        m = re.search(r'(-?\d[\d_]*)\s*->\s*(-?\d[\d_]*)\b', masked)
        lo = int(m.group(1).replace('_', '')) if m else 0
        hi = int(m.group(2).replace('_', '')) if m else 0
        if m and hi > lo:
            new = line[:m.start(2)] + str(hi - 1) + line[m.end(2):]
            out.append((_replace_line(code, i, new),
                        f'wrote the range as if it excluded {m.group(2)}; '
                        f'`{m.group(1)}->{m.group(2)}` includes both ends'))
    return out


def null_vs_empty(code):
    out = []
    for i, line in _code_lines(code):
        masked = _mask(line)
        m = re.search(r'\bis\s+(not\s+)?empty\b', masked)
        if m:
            neg = m.group(1) or ''
            new = line[:m.start()] + f'is {neg}null' + line[m.end():]
            out.append((_replace_line(code, i, new),
                        f'tested `is {neg}null` where an empty result is `is {neg}empty`'))
    return out


def emit_vs_deliver(code):
    out = []
    for i, line in _sites(code):
        m = re.match(r'(\s*)(Emit|Deliver)\b', line)
        if m:
            other = 'Emit' if m.group(2) == 'Deliver' else 'Deliver'
            new = m.group(1) + other + line[m.end(2):]
            why = ('`Emit` does not wait for its handlers' if other == 'Emit'
                   else '`Deliver` waits for the handlers the program meant to run alongside')
            out.append((_replace_line(code, i, new),
                        f'used `{other}` where the program needs `{m.group(2)}`: {why}'))
    return out


MUTATORS = (
    ('concat_operator', concat_operator),
    ('operand_swap', operand_swap),
    ('wrong_operator', wrong_operator),
    ('comparison_boundary', comparison_boundary),
    ('dropped_guard', dropped_guard),
    ('wrong_qualifier', wrong_qualifier),
    ('list_index', list_index),
    ('range_end', range_end),
    ('null_vs_empty', null_vs_empty),
    ('emit_vs_deliver', emit_vs_deliver),
)
CLASSES = tuple(name for name, _fn in MUTATORS)


def mutants(code, per_class=2):
    """[(class, mutant, description)], at most `per_class` sites per class."""
    out = []
    for name, fn in MUTATORS:
        seen = set()
        for mutant, desc in fn(code):
            if mutant == code or mutant in seen:
                continue
            seen.add(mutant)
            out.append((name, mutant, desc))
            if len(seen) >= per_class:
                break
    return out


# ── Grading ──────────────────────────────────────────────────────────────────

def first_difference(a: str, b: str):
    """(line in a, line in b) at the first point the transcripts differ."""
    la, lb = a.split('\n'), b.split('\n')
    for x, y in zip(la, lb):
        if x != y:
            return x, y
    if len(la) != len(lb):
        return (la[len(lb)] if len(la) > len(lb) else '(nothing)',
                lb[len(la)] if len(lb) > len(la) else '(nothing)')
    return '', ''


def observed_difference(base_output, rc, output):
    """(kind, reason) for a mutant's run, or None when it behaves the same.

    `base_output` and `output` are normalised transcripts.
    """
    if rc is None:
        return None              # did not finish: not a verdict anybody can train on
    if rc != 0:
        # The error, not whatever the program printed before it.
        lines = [l for l in output.split('\n') if l.strip()]
        err = next((l for l in lines if re.search(r'error|mismatch|cannot', l, re.I)),
                   lines[-1] if lines else 'exit status')
        return 'runtime_error', (f'passes `aro check`, but fails at run time: '
                                 f'{err.strip()[:200]}')
    if output == base_output:
        return None
    want, got = first_difference(base_output, output)
    return 'output_differs', (f'passes `aro check`, but `aro run` prints '
                              f'{got[:120]!r} where the correct program prints '
                              f'{want[:120]!r}')
