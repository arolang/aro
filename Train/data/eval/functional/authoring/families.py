"""Program families for the release functional benchmark (GitLab #932).

Each family is a generator of small, complete, deterministic ARO applications.
An instance is

    {'family', 'key', 'spec', 'program', 'expected'}

`spec` is what the program does, phrased as the tail of a request ("logs the
sum of [3, 1, 2]"), so the same instance can be asked for as a `write` task or
as a `tools` task without the two prompts sharing more than the spec.
`expected` is the answer computed in Python, line by line, or None where the
binary's own rendering is the only honest source (float formatting, list
rendering); build.py runs every program and refuses an instance whose output
disagrees with a Python value it was given.

Nothing here reads the clock, the network or a random source the seed does
not fix, so a rebuild with the same binary reproduces the same tasks.
"""
from __future__ import annotations

import base64
import hashlib
import random
import urllib.parse

INDENT = '    '

TITLES = ['Demo', 'Report', 'Ledger', 'Inventory', 'Greeter', 'Counter',
          'Checkout', 'Roster', 'Catalog', 'Planner', 'Tally', 'Survey',
          'Scheduler', 'Library', 'Garden', 'Kitchen', 'Weather', 'Pantry']

WORDS = ['apple', 'river', 'falcon', 'meadow', 'copper', 'lantern', 'pebble',
         'harbor', 'orchid', 'thunder', 'velvet', 'canyon', 'ember', 'glacier',
         'saffron', 'willow', 'quartz', 'nectar', 'tundra', 'mosaic']
NAMES = ['Alice', 'Bob', 'Carol', 'Dave', 'Erin', 'Frank', 'Grace', 'Heidi',
         'Ivan', 'Judy', 'Mallory', 'Niaj', 'Olivia', 'Peggy', 'Rupert',
         'Sybil', 'Trent', 'Victor', 'Wendy', 'Yusuf']
PHRASES = ['good morning', 'hello world', 'aro is small', 'keep it simple',
           'happy path only', 'events not calls', 'one statement shape',
           'immutable by default', 'contract first', 'quiet harbor lights',
           'seven blue doors', 'north by northwest']


def app(title, body, extra=''):
    """A one-feature-set application around `body` (a list of statements)."""
    lines = [f'(Application-Start: {title}) {{']
    lines += [INDENT + b if b else '' for b in body]
    lines.append(INDENT + 'Return an <OK: status> for the <startup>.')
    lines.append('}')
    text = '\n'.join(lines) + '\n'
    if extra:
        text += '\n' + extra.strip('\n') + '\n'
    return text


def lit(v):
    """An ARO literal for a Python value."""
    if isinstance(v, bool):
        return 'true' if v else 'false'
    if isinstance(v, str):
        return '"' + v.replace('\\', '\\\\').replace('"', '\\"') + '"'
    if isinstance(v, (list, tuple)):
        return '[' + ', '.join(lit(x) for x in v) + ']'
    if isinstance(v, dict):
        return '{ ' + ', '.join(f'{k}: {lit(x)}' for k, x in v.items()) + ' }'
    return str(v)


def shown(v):
    """How the console renders a list the program logs whole."""
    if isinstance(v, (list, tuple)):
        return '[' + ', '.join(shown(x) for x in v) + ']'
    return str(v)


def _title(rng):
    return rng.choice(TITLES)


# ── Families ─────────────────────────────────────────────────────────────────
# Each takes an rng and yields instances. Duplicates (same key) are dropped by
# the builder, so a family may over-generate.

def arithmetic(rng):
    ops = [('+', 'the sum of', lambda a, b: a + b),
           ('-', 'the difference', lambda a, b: a - b),
           ('*', 'the product of', lambda a, b: a * b),
           ('%', 'the remainder of', lambda a, b: a % b)]
    for _ in range(60):
        a, b = rng.randint(2, 99), rng.randint(2, 40)
        sym, words, fn = rng.choice(ops)
        if sym == '-':
            spec = f'computes {a} minus {b} and logs the result'
        elif sym == '%':
            spec = f'computes the remainder of {a} divided by {b} and logs it'
        else:
            spec = f'computes {words} {a} and {b} and logs the result'
        yield dict(key=f'{a}{sym}{b}', spec=spec, expected=[str(fn(a, b))],
                   program=app(_title(rng), [
                       f'Compute the <result> from {a} {sym} {b}.',
                       'Log <result> to the <console>.']))


def expression(rng):
    for _ in range(40):
        a, b, c = rng.randint(2, 20), rng.randint(2, 20), rng.randint(2, 9)
        if rng.random() < 0.5:
            spec = (f'starts from a value of {a}, adds {b} to it, multiplies '
                    f'that by {c} and logs the result')
            body = [f'Create the <start> with {a}.',
                    f'Compute the <result> from (<start> + {b}) * {c}.',
                    'Log <result> to the <console>.']
            val = (a + b) * c
        else:
            spec = (f'has a price of {a} and a quantity of {c}, subtracts a '
                    f'discount of {b} from the line total and logs what is due')
            body = [f'Create the <price> with {a}.',
                    f'Create the <quantity> with {c}.',
                    'Compute the <line-total> from <price> * <quantity>.',
                    f'Compute the <due> from <line-total> - {b}.',
                    'Log <due> to the <console>.']
            val = a * c - b
        yield dict(key=f'{spec}', spec=spec, expected=[str(val)],
                   program=app(_title(rng), body))


def string_case(rng):
    for _ in range(30):
        w = rng.choice(PHRASES + WORDS)
        up = rng.random() < 0.5
        q = 'uppercase' if up else 'lowercase'
        src = w if up else w.title()
        spec = (f'converts the text "{src}" to '
                f'{"upper" if up else "lower"} case and logs it')
        yield dict(key=f'{q}:{src}', spec=spec,
                   expected=[src.upper() if up else src.lower()],
                   program=app(_title(rng), [
                       f'Create the <text> with {lit(src)}.',
                       f'Compute the <converted: {q}> from <text>.',
                       'Log <converted> to the <console>.']))


def string_length(rng):
    for _ in range(30):
        w = rng.choice(PHRASES + WORDS + NAMES)
        spec = f'logs how many characters the text "{w}" has'
        yield dict(key=w, spec=spec, expected=[str(len(w))],
                   program=app(_title(rng), [
                       f'Create the <text> with {lit(w)}.',
                       'Compute the <size: length> from <text>.',
                       'Log <size> to the <console>.']))


def trim_replace(rng):
    for _ in range(40):
        if rng.random() < 0.5:
            w = rng.choice(PHRASES)
            pad = ' ' * rng.randint(1, 4)
            src = pad + w + ' ' * rng.randint(1, 4)
            spec = (f'strips the surrounding spaces from the text {lit(src)} '
                    'and logs the result')
            yield dict(key='trim:' + src, spec=spec, expected=[w],
                       program=app(_title(rng), [
                           f'Create the <raw> with {lit(src)}.',
                           'Compute the <clean: trim> from <raw>.',
                           'Log <clean> to the <console>.']))
        else:
            parts = rng.sample(WORDS, 3)
            sep, new = rng.choice([('-', '_'), ('_', ' '), ('.', '/'), (' ', '+')])
            src = sep.join(parts)
            spec = (f'replaces every "{sep}" in the text "{src}" with '
                    f'"{new}" and logs the result')
            yield dict(key='replace:' + src + new, spec=spec,
                       expected=[src.replace(sep, new)],
                       program=app(_title(rng), [
                           f'Create the <raw> with {lit(src)}.',
                           f'Compute the <changed: replace> from <raw> with '
                           f'{{ find: {lit(sep)}, replace: {lit(new)} }}.',
                           'Log <changed> to the <console>.']))


def concat(rng):
    for _ in range(40):
        n = rng.choice(NAMES)
        greet = rng.choice(['Hello', 'Welcome', 'Goodbye', 'Hi', 'Thanks'])
        if rng.random() < 0.5:
            spec = (f'stores the name "{n}" in a variable and logs '
                    f'`{greet}, {n}!` built from it by string concatenation')
            body = [f'Create the <name> with {lit(n)}.',
                    f'Compute the <message> from "{greet}, " ++ <name> ++ "!".',
                    'Log <message> to the <console>.']
            exp = f'{greet}, {n}!'
        else:
            k = rng.randint(2, 60)
            label = rng.choice(['Items', 'Total', 'Count', 'Score', 'Seats'])
            spec = (f'keeps the number {k} in a variable and logs '
                    f'`{label}: {k}`, joining the label and the number')
            body = [f'Create the <amount> with {k}.',
                    f'Log "{label}: " ++ <amount> to the <console>.']
            exp = f'{label}: {k}'
        yield dict(key=exp, spec=spec, expected=[exp],
                   program=app(_title(rng), body))


def aggregate(rng):
    kinds = [('sum', 'the total of', lambda xs: sum(xs)),
             ('count', 'how many numbers are in', lambda xs: len(xs)),
             ('avg', 'the average of', None)]
    for _ in range(60):
        q, words, fn = rng.choice(kinds)
        xs = [rng.randint(1, 50) for _ in range(rng.randint(3, 6))]
        if q == 'avg':
            # Integral averages only: the binary renders a fraction with its
            # own precision, and the prompt cannot state a rounding rule for
            # a number the user did not ask to round.
            rem = sum(xs) % len(xs)
            xs[0] += (len(xs) - rem) % len(xs)
            fn = lambda v: sum(v) // len(v)  # noqa: E731
        spec = f'logs {words} the list {lit(xs)}'
        yield dict(key=f'{q}{xs}', spec=spec, expected=[str(fn(xs))],
                   program=app(_title(rng), [
                       f'Create the <numbers> with {lit(xs)}.',
                       f'Compute the <answer: {q}> from <numbers>.',
                       'Log <answer> to the <console>.']))


def join_unique(rng):
    for _ in range(40):
        if rng.random() < 0.5:
            items = rng.sample(WORDS, rng.randint(2, 5))
            sep = rng.choice([', ', ' | ', '-', ' / ', ';'])
            spec = (f'joins the list {lit(items)} into one line separated by '
                    f'"{sep}" and logs it')
            yield dict(key='join' + sep + ''.join(items), spec=spec,
                       expected=[sep.join(items)],
                       program=app(_title(rng), [
                           f'Create the <items> with {lit(items)}.',
                           f'Compute the <line: join> from <items> with '
                           f'{{ separator: {lit(sep)} }}.',
                           'Log <line> to the <console>.']))
        else:
            base = rng.sample(WORDS, rng.randint(3, 4))
            items = base + rng.sample(base, 2)
            rng.shuffle(items)
            uniq = list(dict.fromkeys(items))
            spec = (f'removes the duplicates from {lit(items)}, keeping the '
                    'first occurrence of each, and logs every remaining '
                    'value on its own line')
            yield dict(key='uniq' + ''.join(items), spec=spec, expected=uniq,
                       program=app(_title(rng), [
                           f'Create the <tags> with {lit(items)}.',
                           'Compute the <distinct: unique> from <tags>.',
                           'for each <tag> in <distinct> {',
                           INDENT + 'Log <tag> to the <console>.',
                           '}']))


def sort_reverse(rng):
    for _ in range(50):
        xs = rng.sample(range(1, 99), rng.randint(3, 6))
        mode = rng.choice(['asc', 'desc', 'reverse', 'max'])
        if mode == 'asc':
            spec = (f'sorts {lit(xs)} smallest first and logs each value on '
                    'its own line')
            body = [f'Create the <values> with {lit(xs)}.',
                    'Sort the <ordered> for the <values>.',
                    'for each <v> in <ordered> {',
                    INDENT + 'Log <v> to the <console>.', '}']
            exp = [str(v) for v in sorted(xs)]
        elif mode == 'desc':
            spec = (f'sorts {lit(xs)} largest first and logs each value on '
                    'its own line')
            body = [f'Create the <values> with {lit(xs)}.',
                    'Sort the <ordered: descending> for the <values>.',
                    'for each <v> in <ordered> {',
                    INDENT + 'Log <v> to the <console>.', '}']
            exp = [str(v) for v in sorted(xs, reverse=True)]
        elif mode == 'reverse':
            spec = (f'reverses the order of {lit(xs)} and logs each value '
                    'on its own line')
            body = [f'Create the <values> with {lit(xs)}.',
                    'Reverse the <backwards> for the <values>.',
                    'for each <v> in <backwards> {',
                    INDENT + 'Log <v> to the <console>.', '}']
            exp = [str(v) for v in reversed(xs)]
        else:
            spec = f'logs the largest number in {lit(xs)}'
            body = [f'Create the <values> with {lit(xs)}.',
                    'Sort the <ordered> for the <values>.',
                    'Extract the <largest: last> from the <ordered>.',
                    'Log <largest> to the <console>.']
            exp = [str(max(xs))]
        yield dict(key=mode + str(xs), spec=spec, expected=exp,
                   program=app(_title(rng), body))


def first_last(rng):
    for _ in range(30):
        xs = rng.sample(NAMES, rng.randint(3, 5))
        which = rng.choice(['first', 'last', 'both'])
        body = [f'Create the <queue> with {lit(xs)}.']
        if which in ('first', 'both'):
            body += ['Extract the <head: first> from the <queue>.',
                     'Log <head> to the <console>.']
        if which in ('last', 'both'):
            body += ['Extract the <tail: last> from the <queue>.',
                     'Log <tail> to the <console>.']
        exp = ([xs[0]] if which != 'last' else []) + ([xs[-1]] if which != 'first' else [])
        spec = {'first': f'logs the first name in the list {lit(xs)}',
                'last': f'logs the last name in the list {lit(xs)}',
                'both': (f'logs the first and then the last name in the list '
                         f'{lit(xs)}, one per line')}[which]
        yield dict(key=which + str(xs), spec=spec, expected=exp,
                   program=app(_title(rng), body))


def iterate(rng):
    for _ in range(50):
        mode = rng.choice(['plain', 'numbered', 'filtered'])
        if mode == 'plain':
            xs = rng.sample(WORDS, rng.randint(2, 5))
            spec = f'logs each word of {lit(xs)} on its own line'
            body = [f'Create the <words> with {lit(xs)}.',
                    'for each <word> in <words> {',
                    INDENT + 'Log <word> to the <console>.', '}']
            exp = xs
        elif mode == 'numbered':
            xs = rng.sample(NAMES, rng.randint(2, 4))
            spec = (f'logs the names {lit(xs)} as a numbered list starting at '
                    '1, in the form `1. Name`')
            body = [f'Create the <names> with {lit(xs)}.',
                    'for each <name> at <index> in <names> {',
                    INDENT + 'Compute the <position> from <index> + 1.',
                    INDENT + 'Log <position> ++ ". " ++ <name> to the <console>.',
                    '}']
            exp = [f'{i + 1}. {n}' for i, n in enumerate(xs)]
        else:
            xs = rng.sample(range(1, 60), rng.randint(4, 7))
            k = sorted(xs)[len(xs) // 2]
            spec = (f'goes through {lit(xs)} and logs only the numbers greater '
                    f'than {k}, in their original order')
            body = [f'Create the <numbers> with {lit(xs)}.',
                    f'for each <n> in <numbers> where <n> > {k} {{',
                    INDENT + 'Log <n> to the <console>.', '}']
            exp = [str(x) for x in xs if x > k]
        yield dict(key=mode + str(xs), spec=spec, expected=exp,
                   program=app(_title(rng), body))


def ranges(rng):
    for _ in range(40):
        lo, hi = rng.randint(1, 5), rng.randint(6, 12)
        mode = rng.choice(['each', 'sum', 'squares'])
        if mode == 'each':
            spec = (f'logs every whole number from {lo} to {hi}, both '
                    'included, one per line')
            body = [f'for each <n> in {lo}->{hi} {{',
                    INDENT + 'Log <n> to the <console>.', '}']
            exp = [str(i) for i in range(lo, hi + 1)]
        elif mode == 'sum':
            spec = f'adds up the whole numbers {lo} through {hi} inclusive and logs the total'
            body = [f'Compute the <total: sum> from {lo}->{hi}.',
                    'Log <total> to the <console>.']
            exp = [str(sum(range(lo, hi + 1)))]
        else:
            hi = lo + rng.randint(2, 4)
            spec = (f'logs the square of each number from {lo} to {hi} '
                    'inclusive, one per line')
            body = [f'for each <n> in {lo}->{hi} {{',
                    INDENT + 'Compute the <square> from <n> * <n>.',
                    INDENT + 'Log <square> to the <console>.', '}']
            exp = [str(i * i) for i in range(lo, hi + 1)]
        yield dict(key=f'{mode}{lo}-{hi}', spec=spec, expected=exp,
                   program=app(_title(rng), body))


def guards(rng):
    for _ in range(50):
        mode = rng.choice(['threshold', 'equals', 'affix', 'membership'])
        if mode == 'threshold':
            x, t = rng.randint(1, 100), rng.randint(20, 80)
            hi_l, lo_l = rng.choice([('high', 'low'), ('over budget', 'within budget'),
                                     ('hot', 'cold'), ('pass', 'fail')])
            spec = (f'holds the value {x} and logs `{hi_l}` when it is above '
                    f'{t}, otherwise `{lo_l}`')
            body = [f'Create the <value> with {x}.',
                    f'Log "{hi_l}" to the <console> when <value> > {t}.',
                    f'Log "{lo_l}" to the <console> when <value> <= {t}.']
            exp = [hi_l if x > t else lo_l]
        elif mode == 'equals':
            role = rng.choice(['admin', 'editor', 'guest', 'owner'])
            actual = rng.choice(['admin', 'editor', 'guest', 'owner'])
            spec = (f'has a user role of "{actual}" and logs `access granted` '
                    f'only when the role is "{role}", and `access denied` otherwise')
            body = [f'Create the <role> with {lit(actual)}.',
                    f'Log "access granted" to the <console> when <role> == {lit(role)}.',
                    f'Log "access denied" to the <console> when <role> != {lit(role)}.']
            exp = ['access granted' if role == actual else 'access denied']
        elif mode == 'affix':
            path = rng.choice(['/api/users', '/static/app.js', '/api/orders/7',
                               '/health', '/static/logo.png', '/docs/index.html'])
            pre = rng.choice(['/api', '/static', '/docs'])
            suf = rng.choice(['.js', '.png', '.html', 's'])
            spec = (f'checks the path "{path}" and logs `prefix` if it starts '
                    f'with "{pre}" and `suffix` if it ends with "{suf}" '
                    '(either, both or neither)')
            body = [f'Create the <path> with {lit(path)}.',
                    f'Log "prefix" to the <console> when <path> starts with {lit(pre)}.',
                    f'Log "suffix" to the <console> when <path> ends with {lit(suf)}.',
                    'Log "checked" to the <console>.']
            exp = (['prefix'] if path.startswith(pre) else []) + \
                  (['suffix'] if path.endswith(suf) else []) + ['checked']
            spec += ', then logs `checked`'
        else:
            banned = rng.sample(WORDS, 3)
            tag = rng.choice(banned + rng.sample(WORDS, 2))
            spec = (f'logs `allowed` when the tag "{tag}" is not in the banned '
                    f'list {lit(banned)} and `blocked` when it is')
            body = [f'Create the <tag> with {lit(tag)}.',
                    f'Create the <banned> with {lit(banned)}.',
                    'Log "allowed" to the <console> when <tag> not in <banned>.',
                    'Log "blocked" to the <console> when <tag> in <banned>.']
            exp = ['blocked' if tag in banned else 'allowed']
        yield dict(key=mode + spec, spec=spec, expected=exp,
                   program=app(_title(rng), body))


def matching(rng):
    for _ in range(40):
        if rng.random() < 0.5:
            m = rng.choice(['GET', 'POST', 'PUT', 'DELETE', 'PATCH'])
            spec = (f'matches the HTTP method "{m}" and logs `read` for GET, '
                    '`create` for POST, `remove` for DELETE and `other` for '
                    'anything else')
            body = [f'Create the <method> with {lit(m)}.',
                    'match <method> {',
                    INDENT + 'case "GET" {',
                    INDENT * 2 + 'Log "read" to the <console>.',
                    INDENT + '}',
                    INDENT + 'case "POST" {',
                    INDENT * 2 + 'Log "create" to the <console>.',
                    INDENT + '}',
                    INDENT + 'case "DELETE" {',
                    INDENT * 2 + 'Log "remove" to the <console>.',
                    INDENT + '}',
                    INDENT + 'otherwise {',
                    INDENT * 2 + 'Log "other" to the <console>.',
                    INDENT + '}',
                    '}']
            exp = [{'GET': 'read', 'POST': 'create', 'DELETE': 'remove'}.get(m, 'other')]
            key = 'm' + m
        else:
            code = rng.choice([200, 201, 404, 500, 302, 418])
            spec = (f'matches the status code {code} and logs `ok` for 200, '
                    '`created` for 201, `missing` for 404 and `unexpected` '
                    'otherwise')
            body = [f'Create the <code> with {code}.',
                    'match <code> {',
                    INDENT + 'case 200 {',
                    INDENT * 2 + 'Log "ok" to the <console>.',
                    INDENT + '}',
                    INDENT + 'case 201 {',
                    INDENT * 2 + 'Log "created" to the <console>.',
                    INDENT + '}',
                    INDENT + 'case 404 {',
                    INDENT * 2 + 'Log "missing" to the <console>.',
                    INDENT + '}',
                    INDENT + 'otherwise {',
                    INDENT * 2 + 'Log "unexpected" to the <console>.',
                    INDENT + '}',
                    '}']
            exp = [{200: 'ok', 201: 'created', 404: 'missing'}.get(code, 'unexpected')]
            key = f'c{code}'
        yield dict(key=key + str(rng.random())[:0], spec=spec, expected=exp,
                   program=app(_title(rng), body))


def user_actions(rng):
    for _ in range(40):
        if rng.random() < 0.5:
            f, word, verb = rng.choice([(2, 'Double', 'doubles'), (3, 'Triple', 'triples'),
                                        (10, 'TimesTen', 'multiplies by ten'),
                                        (4, 'Quadruple', 'quadruples')])
            n = rng.randint(2, 50)
            spec = (f'defines a user-defined action `{word}` that takes a '
                    f'number and {verb} it, calls it as `Application.{word}` '
                    f'with {n} from Application-Start and logs the result')
            action = '\n'.join([
                f'({word}: Action takes <number>) {{',
                INDENT + 'Extract the <n> from the <input: number>.',
                INDENT + f'Compute the <result> from <n> * {f}.',
                INDENT + 'Return an <OK: status> with { result: <result> }.',
                '}'])
            body = [f'Application.{word} the <outcome> from {n}.',
                    'Extract the <value> from the <outcome: result>.',
                    'Log <value> to the <console>.']
            exp = [str(n * f)]
            key = f'{word}{n}'
        else:
            a, b = rng.randint(2, 30), rng.randint(2, 30)
            word = rng.choice(['Area', 'Product', 'Multiply'])
            spec = (f'defines a user-defined action `{word}` that multiplies '
                    'two inputs `a` and `b`, calls it from Application-Start '
                    f'with a = {a} and b = {b}, and logs the result')
            action = '\n'.join([
                f'({word}: Action) {{',
                INDENT + 'Extract the <a> from the <input: a>.',
                INDENT + 'Extract the <b> from the <input: b>.',
                INDENT + 'Compute the <result> from <a> * <b>.',
                INDENT + 'Return an <OK: status> with { result: <result> }.',
                '}'])
            body = [f'Application.{word} the <outcome> with {{ a: {a}, b: {b} }}.',
                    'Extract the <value> from the <outcome: result>.',
                    'Log <value> to the <console>.']
            exp = [str(a * b)]
            key = f'{word}{a}x{b}'
        yield dict(key=key, spec=spec, expected=exp,
                   program=app(_title(rng), body, extra=action))


def split_regex(rng):
    for _ in range(40):
        parts = rng.sample(WORDS, rng.randint(3, 5))
        seps = [rng.choice([',', ';', '|']) for _ in parts[:-1]]
        text = parts[0] + ''.join(s + p for s, p in zip(seps, parts[1:]))
        if rng.random() < 0.5:
            spec = (f'splits the text "{text}" on any of the characters , ; '
                    'or | and logs each piece on its own line')
            body = [f'Create the <text> with {lit(text)}.',
                    'Split the <pieces> from the <text> by /[,;|]/.',
                    'for each <piece> in <pieces> {',
                    INDENT + 'Log <piece> to the <console>.', '}']
            exp = parts
        else:
            spec = (f'splits the text "{text}" on any of , ; or | and logs '
                    'how many pieces there are')
            body = [f'Create the <text> with {lit(text)}.',
                    'Split the <pieces> from the <text> by /[,;|]/.',
                    'Compute the <n: count> from <pieces>.',
                    'Log <n> to the <console>.']
            exp = [str(len(parts))]
        yield dict(key=text + str(len(exp)), spec=spec, expected=exp,
                   program=app(_title(rng), body))


def set_ops(rng):
    ops = [('union', 'every value that is in either list', None),
           ('intersect', 'the values the two lists share', None),
           ('difference', 'the values of the first list that are not in the second', None),
           ('symmetric-difference', 'the values that are in exactly one of the two lists', None)]
    for _ in range(40):
        a = sorted(rng.sample(range(1, 15), rng.randint(3, 5)))
        b = sorted(rng.sample(range(1, 15), rng.randint(3, 5)))
        q, words, _ = rng.choice(ops)
        if q == 'union':
            val = list(dict.fromkeys(a + b))
        elif q == 'intersect':
            val = [x for x in a if x in b]
        elif q == 'difference':
            val = [x for x in a if x not in b]
        else:
            val = [x for x in a if x not in b] + [x for x in b if x not in a]
        if not val:
            continue
        spec = (f'takes the lists {lit(a)} and {lit(b)} and logs the count of '
                f'{words}')
        yield dict(key=f'{q}{a}{b}', spec=spec, expected=[str(len(val))],
                   program=app(_title(rng), [
                       f'Create the <first> with {lit(a)}.',
                       f'Create the <second> with {lit(b)}.',
                       f'Compute the <combined: {q}> from <first> with <second>.',
                       'Compute the <size: count> from <combined>.',
                       'Log <size> to the <console>.']))


def subset(rng):
    for _ in range(25):
        have = rng.sample(['read', 'write', 'delete', 'admin', 'share', 'audit'], 3)
        need = rng.sample(['read', 'write', 'delete', 'admin', 'share', 'audit'], 2)
        ok = set(need) <= set(have)
        spec = (f'logs `authorised` when every role in {lit(need)} is among the '
                f'granted roles {lit(have)}, and `refused` otherwise')
        yield dict(key=str(need) + str(have), spec=spec,
                   expected=['authorised' if ok else 'refused'],
                   program=app(_title(rng), [
                       f'Create the <required> with {lit(need)}.',
                       f'Create the <granted> with {lit(have)}.',
                       'Log "authorised" to the <console> when <required> subset of <granted>.',
                       'Log "refused" to the <console> when not (<required> subset of <granted>).']))


def captures(rng):
    keys = ['name', 'city', 'color', 'level', 'mode', 'owner']
    for _ in range(30):
        k = rng.choice(keys)
        v = rng.choice(WORDS + NAMES)
        if rng.random() < 0.5:
            spec = (f'extracts the value from the setting line "{k}={v}" with a '
                    'regular expression capture group and logs it')
            body = [f'Create the <line> with "{k}={v}".',
                    'Compute the <parts: captures> from <line> by /(?<key>\\w+)=(?<value>.*)/.',
                    'Log <parts: value> to the <console>.']
            exp = [v]
        else:
            n = rng.randint(2, 4)
            pairs = [f'{kk}={rng.randint(1, 9)}' for kk in rng.sample(keys, n)]
            line = ' '.join(pairs)
            spec = (f'counts the `key=digit` pairs in "{line}" with a regular '
                    'expression and logs the count')
            body = [f'Create the <line> with {lit(line)}.',
                    'Compute the <pairs: all-captures> from <line> by /(?<k>\\w+)=(?<v>\\d)/.',
                    'Compute the <n: count> from <pairs>.',
                    'Log <n> to the <console>.']
            exp = [str(n)]
        yield dict(key=spec, spec=spec, expected=exp, program=app(_title(rng), body))


def currency(rng):
    for _ in range(30):
        qty = rng.randint(2, 9)
        cents = rng.choice([40, 10, 99, 25, 5, 70, 15])
        whole = rng.randint(1, 19)
        price = f'{whole}.{cents:02d}'
        spec = (f'computes the exact cost of {qty} items at {price} each as a '
                'Currency amount and logs it')
        from decimal import Decimal
        val = Decimal(price) * qty
        yield dict(key=f'{qty}x{price}', spec=spec, expected=None,
                   numeric=str(val),
                   program=app(_title(rng), [
                       f'Compute the <cost> as Currency from {qty} * {price}.',
                       'Log <cost> to the <console>.']))


def paths(rng):
    files = ['/srv/data/report.final.csv', '/home/ann/notes.txt',
             '/var/log/app/server.log', '/tmp/archive.tar.gz', '/etc/hosts',
             '/opt/site/index.html', '/data/images/photo.jpeg',
             '/projects/aro/main.aro', '/usr/share/doc/README.md']
    qs = [('basename', 'the file name', lambda p: p.rsplit('/', 1)[1]),
          ('dirname', 'the directory part', lambda p: p.rsplit('/', 1)[0]),
          ('extension', 'the extension, without the dot', None),
          ('stem', 'the file name without its extension', None)]
    for _ in range(36):
        p = rng.choice(files)
        q, words, fn = rng.choice(qs)
        base = p.rsplit('/', 1)[1]
        if q == 'extension':
            val = base.rsplit('.', 1)[1] if '.' in base else ''
        elif q == 'stem':
            val = base.rsplit('.', 1)[0] if '.' in base else base
        else:
            val = fn(p)
        if not val:
            continue
        spec = f'logs {words} of the path "{p}"'
        yield dict(key=q + p, spec=spec, expected=[val],
                   program=app(_title(rng), [
                       f'Create the <path> with {lit(p)}.',
                       f'Compute the <part: {q}> from <path>.',
                       'Log <part> to the <console>.']))


def encodings(rng):
    for _ in range(36):
        s = rng.choice(PHRASES + WORDS + NAMES)
        q = rng.choice(['base64-encode', 'url-encode', 'sha256', 'html-escape'])
        if q == 'base64-encode':
            val = base64.b64encode(s.encode()).decode()
            spec = f'Base64-encodes the text {lit(s)} and logs the result'
        elif q == 'url-encode':
            # Always a character that encoding changes: a task whose answer is
            # its own input passes a program that never encodes anything.
            s = s + rng.choice([' & more', '?x=1', ' / two', ' #1'])
            val = urllib.parse.quote(s, safe='')
            spec = (f'percent-encodes the text {lit(s)} for use as a URL query '
                    'value and logs the result')
        elif q == 'sha256':
            val = hashlib.sha256(s.encode()).hexdigest()
            spec = f'logs the SHA-256 hex digest of the text {lit(s)}'
        else:
            s = f'<b>{s}</b>' if rng.random() < 0.5 else f'{s} & "{rng.choice(NAMES)}"'
            val = (s.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;')
                   .replace('"', '&quot;').replace("'", '&#39;'))
            spec = f'escapes the text {lit(s)} for HTML and logs the result'
        yield dict(key=q + s, spec=spec, expected=[val],
                   program=app(_title(rng), [
                       f'Create the <text> with {lit(s)}.',
                       f'Compute the <encoded: {q}> from <text>.',
                       'Log <encoded> to the <console>.']))


def records(rng):
    for _ in range(40):
        n = rng.choice(NAMES)
        age = rng.randint(18, 90)
        city = rng.choice(['Berlin', 'Lisbon', 'Osaka', 'Quito', 'Oslo', 'Lagos'])
        mode = rng.choice(['field', 'two', 'nested'])
        if mode == 'field':
            spec = (f'creates a user record with name "{n}", age {age} and city '
                    f'"{city}", then logs only the city')
            body = [f'Create the <user> with {{ name: {lit(n)}, age: {age}, city: {lit(city)} }}.',
                    'Extract the <home> from the <user: city>.',
                    'Log <home> to the <console>.']
            exp = [city]
        elif mode == 'two':
            spec = (f'creates a user record with name "{n}" and age {age}, and '
                    'logs `<name> is <age>` built from the two fields')
            body = [f'Create the <user> with {{ name: {lit(n)}, age: {age} }}.',
                    'Extract the <name> from the <user: name>.',
                    'Extract the <age> from the <user: age>.',
                    'Log <name> ++ " is " ++ <age> to the <console>.']
            exp = [f'{n} is {age}']
        else:
            spec = (f'creates an order whose customer is a nested record with '
                    f'name "{n}" and city "{city}", and logs the customer\'s name')
            body = [f'Create the <order> with {{ id: {age}, customer: {{ name: {lit(n)}, city: {lit(city)} }} }}.',
                    'Extract the <buyer> from the <order: customer.name>.',
                    'Log <buyer> to the <console>.']
            exp = [n]
        yield dict(key=mode + n + str(age) + city, spec=spec, expected=exp,
                   program=app(_title(rng), body))


def filter_map(rng):
    for _ in range(40):
        people = [{'name': n, 'age': rng.randint(5, 80)}
                  for n in rng.sample(NAMES, rng.randint(3, 5))]
        t = rng.choice([18, 21, 30, 40, 65])
        if rng.random() < 0.5:
            keep = [p['name'] for p in people if p['age'] >= t]
            if not keep:
                continue
            spec = (f'keeps the people aged {t} or over from {lit(people)} and '
                    'logs each of their names on its own line')
            body = [f'Create the <people> with {lit(people)}.',
                    f'Filter the <selected> from the <people> where <age> >= {t}.',
                    'for each <person> in <selected> {',
                    INDENT + 'Log <person: name> to the <console>.', '}']
            exp = keep
        else:
            spec = (f'collects the names out of {lit(people)} into a list and '
                    'logs how many there are, then the first one')
            body = [f'Create the <people> with {lit(people)}.',
                    'Map the <names: name> from the <people>.',
                    'Compute the <n: count> from <names>.',
                    'Log <n> to the <console>.',
                    'Extract the <lead: first> from the <names>.',
                    'Log <lead> to the <console>.']
            exp = [str(len(people)), people[0]['name']]
        yield dict(key=spec, spec=spec, expected=exp, program=app(_title(rng), body))


def events(rng):
    events_ = ['OrderPlaced', 'UserRegistered', 'InvoicePaid', 'TicketOpened',
               'ParcelShipped', 'CommentPosted']
    for _ in range(30):
        ev = rng.choice(events_)
        field = rng.choice(['total', 'id', 'count'])
        val = rng.randint(1, 500)
        spec = (f'delivers a {ev} event carrying a record with {field} {val} '
                f'to a {ev} Handler feature set that logs the {field}, and logs '
                '`done` in Application-Start only after the handler has run')
        extra = '\n'.join([
            f'(Handle {ev}: {ev} Handler) {{',
            INDENT + 'Extract the <payload> from the <event: payload>.',
            INDENT + f'Log <payload: {field}> to the <console>.',
            INDENT + 'Return an <OK: status> for the <notification>.',
            '}'])
        body = [f'Create the <payload> with {{ {field}: {val} }}.',
                f'Deliver a <{ev}: event> with <payload>.',
                'Log "done" to the <console>.']
        yield dict(key=ev + field + str(val), spec=spec, expected=[str(val), 'done'],
                   program=app(_title(rng), body, extra=extra))


def repository(rng):
    repos = ['user', 'product', 'book', 'ticket', 'plant']
    for _ in range(30):
        r = rng.choice(repos)
        names = rng.sample(WORDS, rng.randint(2, 4))
        pick = rng.randint(1, len(names))
        if rng.random() < 0.5:
            spec = (f'stores {len(names)} records named {lit(names)} with ids 1 '
                    f'upwards in the {r}-repository, retrieves the one with id '
                    f'{pick} and logs its name')
            body = [f'Store the <r{i + 1}> into the <{r}-repository> with '
                    f'{{ id: {i + 1}, name: {lit(n)} }}.' for i, n in enumerate(names)]
            body += [f'Retrieve the <found> from the <{r}-repository> where <id> is {pick}.',
                     'Log <found: name> to the <console>.']
            exp = [names[pick - 1]]
        else:
            spec = (f'stores {len(names)} records named {lit(names)} in the '
                    f'{r}-repository and logs how many it holds')
            body = [f'Store the <r{i + 1}> into the <{r}-repository> with '
                    f'{{ id: {i + 1}, name: {lit(n)} }}.' for i, n in enumerate(names)]
            body += [f'Retrieve the <all> from the <{r}-repository>.',
                     'Compute the <n: count> from <all>.',
                     'Log <n> to the <console>.']
            exp = [str(len(names))]
        yield dict(key=spec, spec=spec, expected=exp, program=app(_title(rng), body))


def text_lines(rng):
    for _ in range(25):
        ls = rng.sample(PHRASES, rng.randint(2, 5))
        text = '\\n'.join(ls)
        spec = (f'counts the lines of the text "{text}" (the \\n are line breaks) '
                'and logs the count')
        yield dict(key=text, spec=spec, expected=[str(len(ls))],
                   program=app(_title(rng), [
                       f'Create the <text> with "{text}".',
                       'Compute the <rows: lines> from <text>.',
                       'Compute the <n: count> from <rows>.',
                       'Log <n> to the <console>.']))


def conversion(rng):
    for _ in range(25):
        s, k = rng.randint(10, 999), rng.randint(2, 50)
        if rng.random() < 0.5:
            spec = (f'parses the text "{s}" as an Integer, adds {k} and logs '
                    'the result')
            body = [f'Create the <raw> with "{s}".',
                    'Compute the <number> as Integer from <raw>.',
                    f'Compute the <result> from <number> + {k}.',
                    'Log <result> to the <console>.']
            exp = [str(s + k)]
        else:
            x = round(rng.uniform(1, 99), 4)
            p = rng.choice([1, 2, 3])
            spec = f'rounds {x} to {p} decimal places and logs it'
            body = [f'Create the <raw> with {x}.',
                    f'Compute the <shown: fixed> from <raw> with {{ places: {p} }}.',
                    'Log <shown> to the <console>.']
            exp = None
        yield dict(key=spec, spec=spec, expected=exp, program=app(_title(rng), body))


# Families whose answer is a *selection* — one branch of a guard, the rows a
# filter kept, the survivors of `unique`. `sequence` matching accepts extra
# lines, so a program that ignores the condition and logs every candidate
# would pass it. These are graded `strict`: the expected lines, then exactly
# one more (the interpreter's `[OK] <startup>` line, matched by __STRING__).
STRICT_FAMILIES = {'guards', 'matching', 'subset', 'join_unique', 'first_last',
                   'iterate', 'filter_map', 'sort_reverse'}


FAMILIES = [
    arithmetic, expression, string_case, string_length, trim_replace, concat,
    aggregate, join_unique, sort_reverse, first_last, iterate, ranges, guards,
    matching, user_actions, split_regex, set_ops, subset, captures, currency,
    paths, encodings, records, filter_map, events, repository, text_lines,
    conversion,
]


def generate(seed):
    """Every instance of every family, de-duplicated by (family, key)."""
    out = []
    for fam in FAMILIES:
        rng = random.Random(f'{seed}:{fam.__name__}')
        seen = set()
        for inst in fam(rng):
            k = (fam.__name__, inst['key'])
            if k in seen:
                continue
            seen.add(k)
            inst['family'] = fam.__name__
            inst.setdefault('strict', fam.__name__ in STRICT_FAMILIES)
            out.append(inst)
    return out
