"""Question tasks for the release functional benchmark (GitLab #932).

Three sources, every one tied to something the build can confirm:

  * **qualifiers** — the inverse lookup "which qualifier does X", drawn from
    the live `aro actions list --qualifiers --format json` of the binary the
    benchmark is built with, alias groups accepted as alternatives;
  * **statuses** — `Return a <…: status>` names from
    `Sources/AROParser/HTTPStatusCatalog.swift`, the single table the
    interpreter, the compiled binary and `aro check` all read;
  * **facts** — the counter-intuitive ones in `Train/docs/aro-llm-finetuning.md`
    §2.1/§2.2 and the project CLAUDE.md, each asked two or three ways. Where a
    fact can be shown by running a program, the task carries that program as
    `evidence` and build.py runs it, so a fact the runtime has stopped
    agreeing with fails the build instead of grading models against it.

The rubric is `must_include` / `must_not_include` (functional_eval doc_qa).
A phrase is a string or a list of alternatives. The rule for writing one: a
generic answer must not pass by accident, so a short name is required in
ARO syntax (`: sum>`, `` `sum` ``) rather than as a bare word, and
`must_not_include` names only what a correct answer would never write — not
the wrong form, which a good answer often quotes in order to reject it.
"""
from __future__ import annotations

import re
from pathlib import Path

# Qualifiers whose answer cannot be a stable fact (random), that do nothing
# (identity), or that need a date/clock to mean anything.
SKIP_QUALIFIERS = {'random', 'identity', 'date', 'distance', 'format'}

# A need, in the words a user would use, per qualifier group (keyed by the
# canonical name). The description from the catalog is the other phrasing.
NEEDS = {
    'absolute': 'turn a relative path like ./data/../x into an absolute one',
    'all-captures': 'collect every match of a regular expression in a line, with its named groups',
    'avg': 'get the arithmetic mean of a list of numbers',
    'base64-decode': 'decode a standard Base64 string back to text',
    'base64-encode': 'encode a string as standard Base64',
    'base64url-decode': 'decode the URL-safe Base64 used in a JWT segment',
    'base64url-encode': 'produce URL-safe Base64 for a JWT segment',
    'basename': 'get the last component of a path, extension included',
    'captures': 'pull the named groups of the first regex match out of a string as a record',
    'clip': 'truncate a long string to a fixed width',
    'difference': 'get the elements of one list that are not in another',
    'dirname': 'get everything before the last component of a path',
    'extension': 'get the file extension of a path, without the dot',
    'fixed': 'round a number to two decimal places',
    'hash': 'compute the SHA-256 hex digest of a value',
    'html-escape': 'escape user input before putting it into HTML',
    'intersect': 'get the elements two lists have in common',
    'join': 'turn a list into one string with a separator between the items',
    'json-escape': 'escape a string so it can sit inside a JSON string literal',
    'length': 'count the elements of a list or the characters of a string',
    'lines': 'split a text into its lines without a phantom empty last line',
    'lowercase': 'make a string all lower case',
    'markdown': 'render a Markdown string to HTML',
    'path-join': 'join a directory and a file name with exactly one slash',
    'replace': 'replace every occurrence of a substring in a string',
    'stem': 'get a file name without its extension',
    'sum': 'add up a list of numbers',
    'symmetric-difference': 'get the elements that are in exactly one of two lists',
    'take': 'keep only the first N elements of a list',
    'trim': 'strip leading and trailing whitespace from a string',
    'union': 'combine two lists into the set of every element in either',
    'unique': 'remove duplicates from a list while keeping the first-seen order',
    'uppercase': 'make a string all upper case',
    'url-decode': 'decode a percent-encoded query value',
    'url-defragment': 'strip the #fragment from a URL',
    'url-encode': 'percent-encode a value for a URL query string',
    'url-normalize': 'normalise a URL so two spellings of one address compare equal',
    'url-parts': 'split a URL into scheme, host, port, path, query and fragment',
    'url-resolve': 'resolve a relative link against the URL of the page it was found on',
}

# Wrong names a model is known to reach for; a correct answer never writes
# them in qualifier position (it may mention them in prose, so only the
# `: name>` form is forbidden).
CONFUSIONS = {'fixed': ['round', 'rounded', 'precision'],
              'avg': ['mean'], 'unique': ['distinct'], 'length': ['size']}


def name_forms(name):
    """Ways a correct answer names a qualifier, in syntax. Bare words only for
    names nobody writes by accident."""
    forms = [f': {name}>', f':{name}>', f'`{name}`', f"'{name}'", f'"{name}"',
             f'{name} qualifier']
    if len(name) >= 8 or '-' in name:
        forms.append(name)
    return forms


def qualifier_groups(catalog):
    """[(canonical, [names], description)] from the live qualifier catalog."""
    by_name = {q['name']: q for q in catalog if q.get('builtin')}
    groups = {}
    for name, q in by_name.items():
        m = re.search(r'\(alias of ([a-z0-9-]+)\)', q.get('description', ''))
        canon = m.group(1) if m else name
        groups.setdefault(canon, []).append(name)
    out = []
    for canon, names in sorted(groups.items()):
        if canon in SKIP_QUALIFIERS or canon not in by_name:
            continue
        desc = re.sub(r'\s*\(alias of [^)]*\)', '', by_name[canon]['description']).strip()
        out.append((canon, sorted(names, key=lambda n: (n != canon, n)), desc))
    return out


def qualifier_tasks(catalog):
    tasks = []
    for canon, names, desc in qualifier_groups(catalog):
        alts = [f for n in names for f in name_forms(n)]
        bad = [f': {w}>' for w in CONFUSIONS.get(canon, [])]
        ref = (f'Use the `{canon}` qualifier: '
               f'`Compute the <result: {canon}> from <value>.`')
        tasks.append(dict(
            key=f'qualifier-{canon}-desc',
            prompt=(f'Which built-in ARO Compute qualifier is described as '
                    f'"{desc}"? Show a Compute statement that uses it.'),
            must_include=[alts], must_not_include=bad, reference=ref,
            source='qualifier_catalog'))
        need = NEEDS.get(canon)
        if need:
            tasks.append(dict(
                key=f'qualifier-{canon}-need',
                prompt=(f'In ARO I want to {need}. Which qualifier goes in '
                        '`Compute the <result: …> from <value>.`?'),
                must_include=[alts], must_not_include=bad, reference=ref,
                source='qualifier_catalog'))
    return tasks


# ── HTTP status names ────────────────────────────────────────────────────────

def parse_status_catalog(swift_source):
    """({code: [names]}, {code: canonical}, {code: reason phrase})."""
    lookup = {}
    for name, code in re.findall(r'"([a-z]+)":\s*(\d{3})', swift_source):
        lookup.setdefault(int(code), []).append(name)
    canonical = {int(c): n for c, n in
                 re.findall(r'(\d{3}):\s*"([A-Za-z]+)"', swift_source)}
    reasons = {int(c): n for c, n in
               re.findall(r'(\d{3}):\s*"([A-Za-z][A-Za-z ]*[a-z])"', swift_source)
               if ' ' in n}
    return lookup, canonical, reasons


def status_tasks(swift_source):
    lookup, canonical, reasons = parse_status_catalog(swift_source)
    tasks = []
    for code in sorted(canonical):
        names = sorted(set(lookup.get(code, [])) | {canonical[code].lower()})
        alts = []
        for n in names:
            alts += [f'<{n}: status>', f'{n}: status>', f'<{n}:status>']
            if len(n) >= 10:
                alts.append(n)
        canon = canonical[code]
        ref = f'`Return a <{canon}: status> for the <result>.` answers HTTP {code}.'
        tasks.append(dict(
            key=f'status-{code}-code',
            prompt=(f'Which status name do I write in an ARO `Return a <…: status>` '
                    f'statement so that the HTTP response code is {code}?'),
            must_include=[alts], must_not_include=[], reference=ref,
            source='HTTPStatusCatalog.swift'))
        reason = reasons.get(code)
        if reason and code not in (200,):
            tasks.append(dict(
                key=f'status-{code}-reason',
                prompt=(f'Write the ARO Return statement a feature set uses to '
                        f'answer an HTTP request with {code} {reason}.'),
                must_include=[alts, ['Return a <', 'Return an <']], must_not_include=[],
                reference=ref, source='HTTPStatusCatalog.swift'))
    return tasks


# ── Facts ────────────────────────────────────────────────────────────────────

def _app(body):
    return ('(Application-Start: Evidence) {\n'
            + ''.join(f'    {b}\n' for b in body)
            + '    Return an <OK: status> for the <startup>.\n}\n')


LOG_FORMS = ['`Log`', 'Log <', 'Log "', 'Log the <']

FACTS = [
    dict(key='concat-operator',
         prompts=['In ARO, which operator joins two strings, for example a label and a number?',
                  'How do I build the text "Total: 5" from the string "Total: " and a variable holding 5 in ARO?',
                  'My ARO statement `Compute the <msg> from "Hi " + <name>.` fails at run time. What should I write instead?'],
         must_include=['++'], must_not_include=[],
         reference='Strings are joined with `++`: `Compute the <msg> from "Hi " ++ <name>.` — `+` only adds numbers.',
         evidence=(_app(['Create the <n> with 5.', 'Log "Total: " ++ <n> to the <console>.']), 'Total: 5')),
    dict(key='retrieve-miss-empty',
         prompts=['What does an ARO Retrieve statement bind when no record matches its where clause?',
                  'Does `Retrieve the <user> from the <user-repository> where <id> is 9.` throw when there is no user 9?'],
         must_include=[['empty list', '[]', 'empty collection', 'is empty']],
         must_not_include=['binds nil', 'binds null', 'returns nil', 'returns null'],
         reference='It does not fail: a Retrieve that matches nothing binds an empty list. Guard on it with `when <user> is empty`.',
         evidence=(_app(['Retrieve the <found> from the <thing-repository> where <id> is 9.',
                         'Log "nothing" to the <console> when <found> is empty.']), 'nothing')),
    dict(key='not-found-guard',
         prompts=['How do I make an ARO GET handler answer 404 when the record its Retrieve looked for does not exist?',
                  'In ARO, a Retrieve for a missing user does not produce a 404 by itself. How do I return Not Found?'],
         must_include=['NotFound', ['when <'], 'empty'], must_not_include=[],
         reference='Guard the return: `Return a <NotFound: status> for the <user> when <user> is empty.` A miss binds an empty list rather than failing.'),
    dict(key='index-zero-last',
         prompts=['In ARO, which element of a list does `<items: 0>` select?',
                  'I wrote `Extract the <x> from the <items: 0>.` expecting the first element of [10, 20, 30]. What do I get, and how do I get the first one?'],
         must_include=['last', [': first>', '`first`', 'first qualifier', '<items: first>']],
         must_not_include=[],
         reference='Index 0 is the last element, so you get 30. Use `Extract the <x: first> from the <items>.` for the first one.',
         evidence=(_app(['Create the <items> with [10, 20, 30].',
                         'Extract the <x: 0> from the <items>.', 'Log <x> to the <console>.']), '30')),
    dict(key='for-from-to-exclusive',
         prompts=['What numbers does `for <n> from 1 to 3 { … }` visit in ARO, and how do I loop over 1, 2 and 3?',
                  'My ARO loop `for <n> from 1 to 5` never reaches 5. Why, and what is the inclusive form?'],
         must_include=[['exclusive', 'does not include', 'excludes', 'stops before', 'not included'], '->'],
         must_not_include=[],
         reference='`from … to` is exclusive of the upper bound, so it visits 1 and 2. A range `1->3` includes both ends: `for each <n> in 1->3 { … }`.',
         evidence=(_app(['for <n> from 1 to 3 {', '    Log <n> to the <console>.', '}']), '1\n2')),
    dict(key='range-inclusive',
         prompts=['Does the ARO range `1->5` include 5?',
                  'How many numbers are in the ARO range 3->7?'],
         must_include=[['inclusive', 'both ends', 'includes 5', 'includes both', 'five numbers', '5 numbers', 'five values', '5 values']],
         must_not_include=[],
         reference='Ranges are inclusive of both ends: `1->5` is 1, 2, 3, 4, 5, and `3->7` holds five numbers.',
         evidence=(_app(['Compute the <n: count> from 3->7.', 'Log <n> to the <console>.']), '5')),
    dict(key='combine-with-create',
         prompts=['How do I combine two variables <a> and <b> into one record in ARO?',
                  'Can I write `Compute the <pair> from <a> and <b>.` in ARO to put two values together? What is the right way?'],
         must_include=['Create', ['with {', 'with{']], must_not_include=[],
         reference='Build a record with Create: `Create the <pair> with { a: <a>, b: <b> }.`'),
    dict(key='request-body-field',
         prompts=['In an ARO HTTP handler, how do I extract only the `title` field of the request body?',
                  'Why does `Extract the <title> from the <request: body>.` give me the whole body in ARO, and how do I get just the title?'],
         must_include=[['request: body.title', 'request:body.title']], must_not_include=[],
         reference='`<request: body>` binds the whole body; address the field: `Extract the <title> from the <request: body.title>.`'),
    dict(key='deliver-awaits',
         prompts=['In ARO, which statement do I use instead of Emit when the next statement depends on what the event handler did?',
                  'Does ARO\'s Emit wait for the event handlers to finish? What do I use if I need it to?'],
         must_include=['Deliver'], must_not_include=[],
         reference='Emit does not wait for its handlers. `Deliver` is the same statement awaited: `Deliver the <OrderPlaced: event> with <order>.`',
         evidence=('(Application-Start: Evidence) {\n    Create the <payload> with { n: 1 }.\n'
                   '    Deliver a <Ping: event> with <payload>.\n    Log "after" to the <console>.\n'
                   '    Return an <OK: status> for the <startup>.\n}\n\n'
                   '(On Ping: Ping Handler) {\n    Log "handler" to the <console>.\n'
                   '    Return an <OK: status> for the <notification>.\n}\n', 'handler\nafter')),
    dict(key='publish-scope',
         prompts=['Can a variable published with `Publish as` in one ARO feature set be read by a feature set with a different business activity?',
                  'How far does `Publish as <alias> <value>.` make a value visible in ARO?'],
         must_include=[['same business activity', 'same activity', 'within the business activity']],
         must_not_include=['visible everywhere', 'global to the whole application'],
         reference='Only feature sets with the same business activity see a published variable; it is not global.'),
    dict(key='operation-id-naming',
         prompts=['My ARO HTTP route never triggers its feature set. What must the feature set be named?',
                  'How does ARO connect a path in openapi.yaml to the feature set that handles it?'],
         must_include=['operationId'], must_not_include=[],
         reference='The feature set name must be the route\'s `operationId` from openapi.yaml, e.g. `(listUsers: User API) { … }`.'),
    dict(key='reverse-is-action',
         prompts=['How do I reverse a list in ARO?',
                  'Is there a `reverse` qualifier in ARO, as in `Log <items: reverse>`? How should I reverse a list?'],
         must_include=[['Reverse the <', 'Reverse the']], must_not_include=[],
         reference='Reversing is an action: `Reverse the <backwards> for the <items>.`',
         evidence=(_app(['Create the <xs> with [1, 2, 3].', 'Reverse the <r> for the <xs>.',
                         'Extract the <f: first> from the <r>.', 'Log <f> to the <console>.']), '3')),
    dict(key='sort-is-action',
         prompts=['Is `sort` a Compute qualifier in ARO? How do I sort a list?',
                  'How do I sort a list of numbers largest first in ARO?'],
         must_include=[['Sort the <', 'Sort the']], must_not_include=[],
         reference='Sorting is an action, not a qualifier: `Sort the <ordered> for the <numbers>.` and `Sort the <ordered: descending> for the <numbers>.`',
         evidence=(_app(['Create the <xs> with [2, 9, 4].', 'Sort the <s: descending> for the <xs>.',
                         'Extract the <f: first> from the <s>.', 'Log <f> to the <console>.']), '9')),
    dict(key='max-via-reduce',
         prompts=['ARO rejects `Compute the <m: max> from <xs>.`. How do I get the largest value of a list?'],
         must_include=[['Reduce', 'Sort the']], must_not_include=[],
         reference='There is no `max` qualifier. Use `Reduce the <m> from the <xs> with max().` (or sort and take the last element).',
         evidence=(_app(['Create the <xs> with [4, 9, 1].', 'Reduce the <m> from the <xs> with max().',
                         'Log <m> to the <console>.']), '9')),
    dict(key='round-is-fixed',
         prompts=['ARO says `round` is not a qualifier. Which qualifier rounds a number to two decimal places?',
                  'How do I show 3.14159 as 3.14 in ARO?'],
         must_include=[name_forms('fixed')], must_not_include=[': round>'],
         reference='Use `fixed`: `Compute the <shown: fixed> from <x>.` (two places by default, `with { places: 3 }` for more).',
         evidence=(_app(['Create the <x> with 3.14159.', 'Compute the <y: fixed> from <x>.',
                         'Log <y> to the <console>.']), '3.14')),
    dict(key='currency-exact',
         prompts=['How do I compute money in ARO so that 3 * 2.40 is exactly 7.20 rather than 7.199999?',
                  'Is there a `money` qualifier in ARO for exact amounts? What should I use?'],
         must_include=[['as Currency', 'as Decimal']], must_not_include=[': money>'],
         reference='Money is a result type: `Compute the <total> as Currency from 3 * 2.40.` is exact base-10 arithmetic.',
         evidence=(_app(['Compute the <t> as Currency from 0.1 + 0.2.', 'Log <t> to the <console>.']), '0.3')),
    dict(key='type-with-as',
         prompts=['How do I convert the string "42" to an Integer in an ARO Compute statement?',
                  'ARO rejects `Compute the <n: Integer> from <s>.`. What is the correct form?'],
         must_include=['as Integer'], must_not_include=[],
         reference='A result type uses `as`: `Compute the <n> as Integer from <s>.` — the qualifier slot selects an operation.',
         evidence=(_app(['Compute the <n> as Integer from "41".', 'Compute the <m> from <n> + 1.',
                         'Log <m> to the <console>.']), '42')),
    dict(key='starts-with-operator',
         prompts=['How do I test in an ARO when guard that a path begins with "/api"?',
                  'Is `starts-with` an ARO operator? What is the right spelling?'],
         must_include=['starts with'], must_not_include=[],
         reference='The affix operators are two words: `when <path> starts with "/api"` (and `ends with`).',
         evidence=(_app(['Create the <p> with "/api/x".',
                         'Log "api" to the <console> when <p> starts with "/api".']), 'api')),
    dict(key='no-if-else',
         prompts=['Does ARO have if/else? How do I branch?',
                  'How do I run one statement only if a condition holds in ARO, and pick between several values?'],
         must_include=['when', ['match', 'otherwise']], must_not_include=[],
         reference='There is no if/else. A statement takes a `when` guard, and `match <value> { case … otherwise … }` picks between values.'),
    dict(key='no-try-catch',
         prompts=['How do I catch an error in ARO?',
                  'Where does error handling go in ARO code?'],
         must_include=[['happy path', 'happy case', 'happy-path']], must_not_include=['try {', 'catch {'],
         reference='Nowhere: ARO code contains only the happy path. The runtime handles errors and reports the failed statement with its values.'),
    dict(key='immutable-bindings',
         prompts=['How do I change the value of a variable in ARO?',
                  'ARO says "Cannot rebind variable". What does that mean and how do I fix it?'],
         must_include=['immutable', ['new name', 'new variable', 'different name', 'another name']],
         must_not_include=[],
         reference='Bindings are immutable: compute the new value under a new name, e.g. `Compute the <doubled> from <total> * 2.`'),
    dict(key='one-entry-point',
         prompts=['How many Application-Start feature sets may an ARO application have?',
                  'Can I split my ARO app\'s startup across two Application-Start feature sets in different files?'],
         must_include=[['exactly one', 'only one', 'one and only one', 'just one']], must_not_include=[],
         reference='Exactly one Application-Start per application; zero or two is an error.'),
    dict(key='application-end',
         prompts=['How many `Application-End: Success` handlers can an ARO application have, and is one required?'],
         must_include=[['at most one', 'zero or one', 'only one']], must_not_include=[],
         reference='At most one Application-End: Success and at most one Application-End: Error; both are optional.'),
    dict(key='events-not-calls',
         prompts=['Can one ARO feature set call another like a function?',
                  'How does a feature set get executed in ARO?'],
         must_include=[['triggered by events', 'triggered by an event', 'are triggered', 'not called', 'cannot be called', 'never called']], must_not_include=[],
         reference='Feature sets are triggered by events (routes, domain events, repository changes), not called; only a feature set whose activity is `Action` is callable, as `Application.<Name>`.'),
    dict(key='user-defined-action-call',
         prompts=['How do I call an ARO feature set whose business activity is `Action`?',
                  'I defined `(DoubleValue: Action takes <number>) { … }`. How do I use it from Application-Start?'],
         must_include=['Application.'], must_not_include=[],
         reference='Call it as `Application.DoubleValue the <result> from 21.` and read the fields off the result.',
         evidence=('(DoubleValue: Action takes <number>) {\n    Extract the <n> from the <input: number>.\n'
                   '    Compute the <d> from <n> * 2.\n    Return an <OK: status> with { doubled: <d> }.\n}\n\n'
                   + _app(['Application.DoubleValue the <r> from 21.', 'Extract the <v> from the <r: doubled>.',
                           'Log <v> to the <console>.']), '42')),
    dict(key='takes-clause',
         prompts=['What does `takes <number>` mean on an ARO user-defined action?'],
         must_include=[['input: number', 'input.number', '<input: number>']], must_not_include=[],
         reference='It is sugar for one positional argument, read inside the action as `Extract the <n> from the <input: number>.`'),
    dict(key='map-field-not-expression',
         prompts=['How do I multiply every element of a list by 2 in ARO, given that Map cannot take an expression?',
                  'ARO says "Map ignores its with value". How do I compute a value per element?'],
         must_include=['for each'], must_not_include=[],
         reference='Map projects a field; to compute per element, iterate: `for each <n> in <numbers> { Compute the <d> from <n> * 2. … }`.'),
    dict(key='keepalive',
         prompts=['What does the ARO Keepalive action do and when do I need it?',
                  'My ARO HTTP server exits right after Application-Start. What am I missing?'],
         must_include=[['Keepalive the <', 'Keepalive the'], ['event', 'shutdown', 'SIGINT', 'signal', 'Ctrl+C', 'Ctrl-C']],
         must_not_include=[],
         reference='`Keepalive the <application> for the <events>.` blocks until a shutdown signal so the event loop can process events.'),
    dict(key='contract-first',
         prompts=['What happens when an ARO application has no OpenAPI contract file and starts the http-server?',
                  'Where do I declare the HTTP routes of an ARO application?'],
         must_include=['openapi.yaml', ['does not start', 'no server', 'not start', 'no port', 'routes are defined', 'contract']],
         must_not_include=[],
         reference='Routes live in the openapi.yaml contract; without it the HTTP server does not start and no port is opened.'),
    dict(key='store-file-writable',
         prompts=['When is the repository seeded from an ARO `.store` file writable?'],
         must_include=[['o+w', 'world-writable', 'writable by others', 'other-writable', 'others write']],
         must_not_include=[],
         reference='A `.store` file seeds its repository read-only unless the file is world-writable (`chmod o+w`).'),
    dict(key='prepositions',
         prompts=['List the prepositions an ARO statement can use.',
                  'Is `in` one of ARO\'s statement prepositions? Which ones are there?'],
         must_include=['against', 'via', 'into'], must_not_include=[],
         reference='The ten prepositions are from, for, with, to, into, against, via, on, at and by; `in` and `through` are not among them.'),
    dict(key='verbs-are-bare',
         prompts=['Do ARO action verbs go inside angle brackets, like `<Log> "hi" to the <console>.`?',
                  'Why does `<Compute> the <total> from <a> + <b>.` fail to parse in ARO?'],
         must_include=[['bare', 'without angle brackets', 'not in angle brackets', 'no angle brackets', 'not wrapped']],
         must_not_include=[],
         reference='Verbs are bare words; only nouns go in angle brackets: `Compute the <total> from <a> + <b>.`'),
    dict(key='domain-status-200',
         prompts=['What HTTP status code does `Return a <PendingVerification: status> for the <user>.` send in ARO?'],
         must_include=['200'], must_not_include=[],
         reference='A name that is not an HTTP status name is a domain status and answers 200.'),
    dict(key='unknown-qualifier',
         prompts=['What happens in ARO when a Compute statement uses a qualifier that does not exist, like `<n: linecount>`?'],
         must_include=[['error', 'rejected', 'refuses', 'fails']], must_not_include=['returns the input unchanged'],
         reference='The qualifier namespace is closed: it is an error, reported by `aro check` with the closest match.'),
    dict(key='count-lines',
         prompts=['How do I count the lines of a text in ARO?'],
         must_include=[name_forms('lines'), name_forms('length') + name_forms('count')],
         must_not_include=[': linecount>'],
         reference='Split with `lines`, then count: `Compute the <ls: lines> from <text>.` and `Compute the <n: length> from <ls>.`',
         evidence=(_app(['Create the <t> with "a\\nb\\n".', 'Compute the <ls: lines> from <t>.',
                         'Compute the <n: length> from <ls>.', 'Log <n> to the <console>.']), '2')),
    dict(key='path-join-absolute',
         prompts=['In ARO, what does path-join give for the directory /uploads and the name /etc/passwd?'],
         must_include=['/uploads/etc/passwd'], must_not_include=[],
         reference='`/uploads/etc/passwd` — an absolute right-hand component does not reset the path.',
         evidence=(_app(['Compute the <p: path-join> from "/uploads" with "/etc/passwd".',
                         'Log <p> to the <console>.']), '/uploads/etc/passwd')),
    dict(key='dirname-bare',
         prompts=['What does the ARO dirname qualifier return for a bare file name such as notes.txt?'],
         must_include=[['"."', '`.`', "'.'", 'a single dot', 'the current directory']], must_not_include=[],
         reference='`.` — the current directory.',
         evidence=(_app(['Compute the <d: dirname> from "notes.txt".', 'Log <d> to the <console>.']), '.')),
    dict(key='integer-division',
         prompts=['What does `Compute the <r> from 7 / 2.` give in ARO?'],
         must_include=['3'], must_not_include=['3.5'],
         reference='3 — dividing two integers is integer division.',
         evidence=(_app(['Compute the <r> from 7 / 2.', 'Log <r> to the <console>.']), '3')),
    dict(key='unique-first-wins',
         prompts=['When ARO\'s unique qualifier removes duplicates, which occurrence of each value does it keep, and in what order?'],
         must_include=['first'], must_not_include=[],
         reference='The first occurrence wins and the first-seen order is kept.',
         evidence=(_app(['Create the <xs> with ["b", "a", "b"].', 'Compute the <u: unique> from <xs>.',
                         'Extract the <f: first> from the <u>.', 'Log <f> to the <console>.']), 'b')),
    dict(key='captures-no-match',
         prompts=['What does ARO\'s captures qualifier bind when the regular expression does not match?'],
         must_include=[['empty record', 'empty object', '{}', 'empty']], must_not_include=[],
         reference='An empty record (an empty list for all-captures); a non-match does not fail.'),
    dict(key='environment',
         prompts=['How do I read the environment variable API_TOKEN in an ARO feature set?'],
         must_include=[['Require the <API_TOKEN> from the <environment>', '<environment>', 'env: API_TOKEN', '<env: API_TOKEN>']],
         must_not_include=[],
         reference='`Require the <API_TOKEN> from the <environment>.` (or `Extract the <t> from the <env: API_TOKEN>.`).'),
    dict(key='extract-default',
         prompts=['How do I give an ARO Extract a fallback value when the environment variable PORT is unset?'],
         must_include=['default'], must_not_include=[],
         reference='`Extract the <port> from the <env: PORT> default "8080".` — only an unset variable takes the default.'),
    dict(key='subset-of',
         prompts=['How do I check in an ARO when guard that every role in <required> is also in <granted>?'],
         must_include=['subset of'], must_not_include=[],
         reference='`when <required> subset of <granted>` — set semantics, and the empty set is a subset of everything.',
         evidence=(_app(['Create the <a> with ["x"].', 'Create the <b> with ["x", "y"].',
                         'Log "yes" to the <console> when <a> subset of <b>.']), 'yes')),
    dict(key='comments',
         prompts=['How do I write a comment in ARO source code?'],
         must_include=['(*'], must_not_include=[],
         reference='Comments are written `(* like this *)`.',
         evidence=(_app(['(* a comment *)', 'Log "ok" to the <console>.']), 'ok')),
    dict(key='break',
         prompts=['How do I leave an ARO loop early?'],
         must_include=[['Break.', '`Break`']], must_not_include=[],
         reference='`Break.` leaves the innermost loop.'),
    dict(key='parallel-for-each',
         prompts=['How do I make the iterations of an ARO loop run concurrently?'],
         must_include=['parallel for each'], must_not_include=[],
         reference='Write `parallel for each <item> in <items> { … }`.'),
    dict(key='statement-terminator',
         prompts=['What character ends every ARO statement?'],
         must_include=[['period', 'full stop', '`.`']], must_not_include=['semicolon is required'],
         reference='Every statement ends with a period (`.`).'),
    dict(key='observer-naming',
         prompts=['How do I write an ARO feature set that runs whenever the product-repository changes?'],
         must_include=['product-repository Observer'], must_not_include=[],
         reference='Name its business activity after the repository: `(Audit Products: product-repository Observer) { … }`.'),
    dict(key='handler-naming',
         prompts=['How do I name an ARO feature set so it handles UserCreated events?'],
         must_include=['UserCreated Handler'], must_not_include=[],
         reference='`(Send Welcome: UserCreated Handler) { … }` — the business activity is `<EventName> Handler`.'),
    dict(key='console-sink',
         prompts=['How do I print a value to standard output in ARO?'],
         must_include=[LOG_FORMS, '<console>'], must_not_include=[],
         reference='`Log <value> to the <console>.`'),
    dict(key='happy-path-retrieve-one',
         prompts=['What does an ARO Retrieve bind when its where clause matches exactly one record — a list or the record?'],
         must_include=[['the record', 'that record', 'single record', 'record itself', 'the object']],
         must_not_include=[],
         reference='With a where clause matching exactly one row it binds that record rather than a one-element list.'),
    dict(key='qualifier-as-name',
         prompts=['How do I compute the lengths of two different messages in one ARO feature set without the two results clashing?'],
         must_include=[[': length>', ':length>', ': count>']], must_not_include=[],
         reference='Name the result and put the operation in the qualifier: `Compute the <first-length: length> from <first>.` and `Compute the <second-length: length> from <second>.`',
         evidence=(_app(['Compute the <a-len: length> from "abc".', 'Compute the <b-len: length> from "de".',
                         'Log <a-len> to the <console>.', 'Log <b-len> to the <console>.']), '3\n2')),
    dict(key='compare-action',
         prompts=['How do I compare two values with ARO\'s Compare action and use the result in a guard?'],
         must_include=[['Compare the <', 'Compare the'], ['matches']], must_not_include=[],
         reference='`Compare the <same> from <a> against <b>.` binds a fresh result; `<same: matches>` is the boolean, e.g. `… when <same: matches>.`'),
    dict(key='import-application',
         prompts=['How do I use the feature sets of a separate ARO application from my application?',
                  'Two ARO applications live side by side in ModuleA and ModuleB. How does a third one serve both of their routes?'],
         must_include=[['import ../', 'import ./']], must_not_include=[],
         reference='Import it by relative path at the top of a file: `import ../ModuleA`. Every feature set of the imported application becomes visible.'),
    dict(key='no-imports-within',
         prompts=['Do I need to import my other .aro files when they are in the same ARO application directory?'],
         must_include=[['automatically', 'globally visible', 'no import', 'without import', 'not needed']],
         must_not_include=[],
         reference='No — every .aro file in the directory and its subdirectories is discovered automatically, and all feature sets are globally visible.'),
    dict(key='plugins-dir',
         prompts=['Which directory of an ARO application holds its plugins?'],
         must_include=['Plugins/'], must_not_include=[],
         reference='`Plugins/` — one subdirectory per plugin, each with a plugin.yaml manifest.'),
    dict(key='plugin-qualifier-namespace',
         prompts=['A plugin with the handle Collections provides a qualifier named pick-random. How do I use it in an ARO Compute statement?'],
         must_include=[['collections.pick-random']], must_not_include=[],
         reference='Plugin qualifiers are namespaced: `Compute the <item: Collections.pick-random> from <items>.`'),
    dict(key='plugin-action-namespace',
         prompts=['How do I call the ToHTML action of an ARO plugin whose handle is Markdown?'],
         must_include=['Markdown.ToHTML'], must_not_include=[],
         reference='Plugin actions are `Handle.Verb`: `Markdown.ToHTML the <html> from <text>.`'),
    dict(key='session-scope',
         prompts=['How do I make the cart-repository of an ARO application hold a separate partition for each session?'],
         must_include=[['"session"'], ['scope']], must_not_include=[],
         reference='`Configure the <cart-repository: scope> with "session".` — the scope value is a string.'),
    dict(key='map-field',
         prompts=['How do I collect the `name` field of every record in a list with ARO\'s Map action?'],
         must_include=[['Map the <', 'Map the'], [': name>', 'with name']], must_not_include=[],
         reference='`Map the <names: name> from the <users>.` (or `Map the <names> from the <users> with name.`).',
         evidence=(_app(['Create the <us> with [{ name: "A" }, { name: "B" }].', 'Map the <ns: name> from the <us>.',
                         'Compute the <n: count> from <ns>.', 'Log <n> to the <console>.']), '2')),
    dict(key='split-regex',
         prompts=['How do I split a string on commas or semicolons in ARO?'],
         must_include=[['Split the <', 'Split the'], ['by /']], must_not_include=[],
         reference='`Split the <parts> from the <text> by /[,;]/.`',
         evidence=(_app(['Create the <text> with "a,b;c".', 'Split the <ps> from the <text> by /[,;]/.',
                         'Compute the <n: count> from <ps>.', 'Log <n> to the <console>.']), '3')),
    dict(key='filter-records',
         prompts=['How do I keep only the records with an age of at least 18 from a list in ARO?'],
         must_include=[['Filter the <', 'Filter the', 'where <age>']], must_not_include=[],
         reference='`Filter the <adults> from the <people> where <age> >= 18.`'),
    dict(key='positional-arguments',
         prompts=['How does an ARO Application-Start declare the positional command-line arguments it reads, as in `./crawler https://example.com 3`?'],
         must_include=['takes <'], must_not_include=[],
         reference='With a `takes` clause: `(Application-Start: Crawler takes <url> <depth>) { … }`, read as `<parameter: url>`.'),
    dict(key='aro-check-command',
         prompts=['Which command checks an ARO application for errors without running it?'],
         must_include=['aro check'], must_not_include=[],
         reference='`aro check ./MyApp`.'),
    dict(key='aro-test-command',
         prompts=['Which command runs the colocated Given/When/Then tests of an ARO application?'],
         must_include=['aro test'], must_not_include=[],
         reference='`aro test ./MyApp`.'),
    dict(key='contains-operator',
         prompts=['How do I guard an ARO statement so it runs only for names that include the substring "test"?'],
         must_include=['contains'], must_not_include=[],
         reference='`… when <name> contains "test".`',
         evidence=(_app(['Create the <name> with "a-test-b".',
                         'Log "hit" to the <console> when <name> contains "test".']), 'hit')),
    dict(key='not-in-operator',
         prompts=['How do I run an ARO statement only if a tag is absent from a list of banned tags?'],
         must_include=['not in'], must_not_include=[],
         reference='`… when <tag> not in <banned>.`',
         evidence=(_app(['Create the <tag> with "x".', 'Create the <banned> with ["y"].',
                         'Log "ok" to the <console> when <tag> not in <banned>.']), 'ok')),
    dict(key='first-element',
         prompts=['How do I get the first element of a list in ARO?'],
         must_include=[[': first>', '`first`', 'first qualifier']], must_not_include=[],
         reference='`Extract the <head: first> from the <items>.`',
         evidence=(_app(['Create the <xs> with [7, 8].', 'Extract the <h: first> from the <xs>.',
                         'Log <h> to the <console>.']), '7')),
    dict(key='loop-index',
         prompts=['How do I get the position of each element while looping over a list in ARO?'],
         must_include=['at <'], must_not_include=[],
         reference='`for each <item> at <index> in <items> { … }` — the index starts at 0.',
         evidence=(_app(['for each <v> at <i> in ["a", "b"] {', '    Log <i> to the <console>.', '}']), '0\n1')),
]

# Verbs a model invents, the action that does the job, and how to ask.
INVENTED = [
    ('Display', 'print a value to the console', [LOG_FORMS], '`Log <value> to the <console>.`'),
    ('Echo', 'write a message to the console', [LOG_FORMS], '`Log "message" to the <console>.`'),
    ('Query', 'fetch the records of a repository that match a condition',
     [['Retrieve the <', 'Retrieve the', '`Retrieve`']], '`Retrieve the <rows> from the <x-repository> where <field> is <v>.`'),
    ('Lookup', 'read one record by id from a repository',
     [['Retrieve the <', 'Retrieve the', '`Retrieve`']], '`Retrieve the <user> from the <user-repository> where <id> is <id>.`'),
    ('Sum', 'add up the numbers of a list',
     [name_forms('sum')], 'Compute with the `sum` qualifier: `Compute the <total: sum> from <numbers>.`'),
    ('Average', 'get the mean of a list of numbers',
     [name_forms('avg') + name_forms('average')], '`Compute the <mean: avg> from <numbers>.`'),
    ('Distinct', 'remove the duplicates from a list',
     [name_forms('unique')], '`Compute the <tags: unique> from <all>.`'),
    ('Concat', 'join two strings',
     ['++'], 'Use the `++` operator: `Compute the <s> from <a> ++ <b>.`'),
    ('Redirect', 'answer an HTTP request with a redirect to another URL',
     [['<Found: status>', '<SeeOther: status>', '<TemporaryRedirect: status>',
       '<MovedPermanently: status>', '<PermanentRedirect: status>']],
     '`Return a <SeeOther: status> with { location: <url> }.`'),
    ('Increment', 'add one to a counter',
     [['new name', 'new variable', 'different name', 'immutable']],
     'Compute a new name: `Compute the <next> from <count> + 1.` — bindings are immutable.'),
]


def fact_tasks():
    tasks = []
    for f in FACTS:
        for i, prompt in enumerate(f['prompts']):
            t = dict(key=f'{f["key"]}-{i + 1}', prompt=prompt,
                     must_include=f['must_include'],
                     must_not_include=f['must_not_include'],
                     reference=f['reference'], source='facts')
            if f.get('evidence'):
                t['evidence'] = {'program': f['evidence'][0],
                                 'expected_output': f['evidence'][1]}
            tasks.append(t)
    return tasks


def invented_tasks(live_verbs):
    tasks = []
    for verb, need, rubric, ref in INVENTED:
        if verb.lower() in live_verbs:
            continue        # it became real; asking would grade a fiction
        tasks.append(dict(
            key=f'invented-{verb.lower()}-1',
            prompt=f'ARO has no `{verb}` action. How do I {need}?',
            must_include=rubric, must_not_include=[f'{verb} the <'],
            reference=ref, source='invented_verbs'))
        tasks.append(dict(
            key=f'invented-{verb.lower()}-2',
            prompt=f'My ARO statement starting with `{verb} the …` does not compile. Which ARO statement should I use to {need}?',
            must_include=rubric, must_not_include=[f'{verb} the <'],
            reference=ref, source='invented_verbs'))
    return tasks


def all_tasks(qualifier_catalog, status_swift, live_verbs):
    return (qualifier_tasks(qualifier_catalog) + status_tasks(status_swift)
            + fact_tasks() + invented_tasks(live_verbs))
