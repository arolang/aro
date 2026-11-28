#!/usr/bin/env python3
"""36_full_application_pairs.py — recover the GEN_TODO failures as full
applications, graded by running them.

GEN_TODO.md holds 369 prompts that NB10 code generation failed on. Nearly every
one describes a whole application — a todo-list API, an inbox file classifier,
a UUID batch writer — and each is a prompt the model family has actually
failed on, which is the most valuable shape of instruction data there is. The
corpus's application rung is ~5% of the data; the repair rung got years of
attention and the model is correspondingly lopsided: better at fixing broken
ARO than at first-drafting working ARO.

This stage takes those prompts (and same-shaped prompts from a file the
operator hands it) and runs the loop the corpus otherwise never runs:

    generate → extract openapi.yaml + main.aro → `aro check`
             → repair attempts with the checker's own error fed back
             → `aro run`  (sandboxed, only when the program terminates alone)
             → `aro test` when the program carries colocated tests
             → keep only what runs, or what is honestly a server

Every kept pair is a complete multi-file application, and the full grade
record travels with it so an audit can tell a kept program from a merely
parsed one. Nothing is kept that the toolchain did not verify.

The stage needs the GPU and so runs then; it is dry-runnable now, and its
unit tests use a fake model with the real binary as the judge.

**Ground-truth applications (GitLab #797).** The product goal is "natural
language in, a valid ARO application out", and the corpus had almost none of
it: 14 multi-file rows, zero `full_application`, no Given/When/Then at all.
The repository already holds the answer key — every `Examples/<Name>/` was
written from its `plan.md` and has an `expected.txt` it must reproduce — so
the pipeline-stage run of this script (no arguments) mines it, no model
needed for the first three sources:

  examples   plan.md → the whole application (`## <file>` per file),
             kept when `aro check` passes on the directory, `aro run` matches
             expected.txt where the example terminates on its own, and its
             colocated tests pass where it has them;
  tests      application → its ARO-0015 test file, kept when `aro test` passes;
  plugins    "scaffold a <lang> plugin" → `aro new plugin … --lang <lang>` and
             the files it writes, kept when the scaffold builds and an
             application that calls its action runs (where the toolchain for
             that language is installed);
  teacher-tests  the teacher writes Given/When/Then tests for a verified
             example that has none; kept when `aro test` passes on the
             original AND fails on a semantic mutant of it (a test that
             cannot tell a broken program from a working one teaches
             nothing). Needs the model; skipped when it cannot be loaded.

  gen_todo   the GEN_TODO recovery loop above (needs --model or the teacher).

    python3 Train/scripts/36_full_application_pairs.py              # stage: examples,tests,plugins,teacher-tests
    python3 Train/scripts/36_full_application_pairs.py --source examples,tests --no-save
    python3 Train/scripts/36_full_application_pairs.py --source gen_todo --dry-run
    python3 Train/scripts/36_full_application_pairs.py --source gen_todo \
        --model models/distill/fused --n 120
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR.parent / 'lib'))

import aro_oracle  # noqa: E402
import config  # noqa: E402
import eval_metrics  # noqa: E402
import gen_todo  # noqa: E402
import sandbox  # noqa: E402

DEFAULT_TAG = 'NB36_recovery'
JOURNAL_NAME = 'nb36_journal.jsonl'

HTTP_RE = re.compile(r'\b(api|rest|endpoint|webhook|http)\b', re.IGNORECASE)

# The response shape NB21's own eval parses: contract first, then program.
OPENAPI_PROMPT = (
    'Write a complete ARO HTTP API for: {prompt}.\n'
    'Include openapi.yaml and main.aro with Application-Start and all '
    'operationId handlers.\n'
    'Format the answer as two fenced blocks: a ```yaml block holding the '
    'openapi.yaml contract and a ```aro block holding the application.')
PROGRAM_PROMPT = (
    'Write a complete ARO program for the following use case:\n\n'
    '{prompt}\n\n'
    'Answer with a single ```aro fenced block: an (Application-Start) entry '
    'point, every feature set the program needs, and its outputs. Every ARO '
    'statement ends with a period; strings concatenate with ++.')


def build_instruction(prompt: str) -> tuple[str, bool]:
    """(instruction, is_contract). HTTP-shaped prompts get the contract-first
    framing the corpus and NB21's eval both use; the rest ask for a runnable
    program outright."""
    if HTTP_RE.search(prompt or ''):
        return OPENAPI_PROMPT.format(prompt=prompt.strip()), True
    return PROGRAM_PROMPT.format(prompt=prompt.strip()), False


# The canonicalizer is env-gated (ARO_TRAIN_CANONICALIZE, default off) for
# the corpus, but this stage's job is to deposit canonical programs, so the
# generated code is canonicalized explicitly before the first check — an
# alias spelt at generation time must not be what the repair loop then
# preserves.
def _canonicalize(main_aro, openapi_yaml):
    if not config.canonicalize_enabled():
        return main_aro, openapi_yaml
    if main_aro:
        main_aro = config.canonicalize_aro_code(main_aro)
    return main_aro, openapi_yaml


def extract_answer(text: str) -> tuple[str | None, str | None]:
    """(main.aro, openapi.yaml) out of a generated answer."""
    yaml_blocks = re.findall(r'```yaml\w*\s*\n(.*?)```', text or '', re.DOTALL)
    openapi = next((b.strip() for b in yaml_blocks
                    if 'openapi' in b.lower()), None)
    blocks = aro_oracle.aro_blocks(text or '')
    if not blocks:
        return None, openapi
    return '\n\n'.join(b.strip() for b in blocks), openapi


def _extra_files(openapi_yaml):
    return {'openapi.yaml': openapi_yaml} if openapi_yaml else None


def repair_followup(instruction, error):
    """The text of a repair turn. The checker's own complaint is the signal;
    the ask is repeated so a distracted restart does not drift off-template."""
    return (
        'That program does not check clean yet. `aro check` says:\n\n'
        f'```\n{(error or "").strip()[:1500]}\n```\n\n'
        'Fix exactly that, and answer again with the same fenced blocks — '
        'nothing added and nothing removed but the repair. The original ask, '
        f'for reference:\n\n{instruction.strip()}')


def _attempt(chat_fn, instruction, attempts):
    """One prompt's generation + self-repair. On each repair attempt the
    checker's complaint is fed back verbatim, the way NB21 does it.

    Returns (main_aro, openapi) from the LAST attempt, whatever it was: how
    it graded is the caller's question.
    """
    system_prompt = getattr(chat_fn, 'system_prompt', None)
    messages = [{'role': 'user', 'content': instruction}]
    if system_prompt:
        messages = [{'role': 'system', 'content': system_prompt}] + messages
    output = chat_fn(messages)
    repair_turns = 0
    for _ in range(max(0, attempts - 1)):
        main_aro, _openapi = _canonicalize(*extract_answer(output))
        if main_aro:
            # The repair loop checks the program alone; a half-repaired
            # contract is itself one of the things worth reporting.
            ok, error = aro_oracle.check_block(main_aro)
            if ok is True:
                break
        else:
            error = 'no ```aro block in the answer'
        messages = messages + [
            {'role': 'assistant', 'content': output},
            {'role': 'user', 'content': repair_followup(instruction, error)},
        ]
        output = chat_fn(messages)
        repair_turns += 1
    main_aro, openapi = _canonicalize(*extract_answer(output))
    return main_aro, openapi, repair_turns


def _sandbox_run_and_test(main_aro, openapi_yaml, run_timeout):
    """(run_ok, run_out, test_ok, test_out), sandboxed (GitLab #804).

    run_ok None means the question was not asked — server or network shape
    that never terminates, or no entry point — which is not a failure.
    test_ok None means the program carries no tests.
    """
    run_ok = run_out = None
    if eval_metrics.is_safely_runnable(main_aro):
        try:
            ok, out = eval_metrics.run_aro_program(
                main_aro, openapi_yaml=openapi_yaml, timeout=run_timeout)
            run_ok, run_out = ok, (out or '')[:2000]
        except subprocess.TimeoutExpired:
            run_ok, run_out = False, f'timeout after {run_timeout}s'
    else:
        run_out = ('not a batch program (server or network shape, or no '
                   'Application-Start) — not run')
    test_ok = test_out = None
    if aro_oracle.has_tests(main_aro):
        try:
            r = sandbox.run_program_dir(
                ['aro', 'test'], main_aro, extra_files=_extra_files(openapi_yaml),
                timeout=30)
            test_ok = r.returncode == 0
            test_out = ((r.stdout or '') + (r.stderr or '')).strip()[:2000]
            if 'No tests found' in test_out:
                test_ok, test_out = None, 'no tests'
        except FileNotFoundError:
            test_ok, test_out = None, 'aro binary unavailable'
        except subprocess.TimeoutExpired:
            test_ok, test_out = False, 'timeout after 30s'
    return run_ok, run_out, test_ok, test_out


def grade_application(main_aro, openapi_yaml, run_timeout=10):
    """(accepted, reason, grade) — the decision this stage exists for.

    Parsing is the floor, not the bar: `check` must pass; a program that can
    run must actually run (the recorded failure class "valid but wrong" is
    exactly what `aro run` sees and `aro check` does not); colocated tests
    must pass; and, when the model emitted an openapi contract, its handlers
    must satisfy it.
    """
    if not (main_aro or '').strip():
        return False, 'no ```aro block in the output', {}
    check_ok, check_out = aro_oracle.check_block(
        main_aro, extra_files=_extra_files(openapi_yaml))
    if check_ok is not True:
        return False, f'check failed: {(check_out or "")[:200]}', {
            'check': check_ok, 'check_output': (check_out or '')[:2000],
            'aro_version': aro_oracle.aro_version(),
        }
    run_ok, run_out, test_ok, test_out = _sandbox_run_and_test(
        main_aro, openapi_yaml, run_timeout)
    grade = {
        'check': True,
        'run': run_ok, 'run_output': run_out,
        'test': test_ok, 'test_output': test_out,
        'aro_version': aro_oracle.aro_version(),
    }
    if run_ok is False:
        return False, f'passes check but does not run: {(run_out or "")[:200]}', grade
    if test_ok is False:
        return False, f'colocated tests fail: {(test_out or "")[:200]}', grade
    if openapi_yaml and config.check_openapi_contract(main_aro, openapi_yaml):
        # a non-empty list of contract problems, not a boolean (the checker's
        # own convention): the handlers must satisfy the contract, because
        # "the API answers to an operation nobody declared" is precisely the
        # failure NB12's contract-aware eval was built to catch.
        return False, 'openapi contract does not match the emitted handlers', grade
    return True, 'accepted', grade


def make_chat_fn(model_path, temperature=0.6, max_tokens=1600,
                 with_system_prompt=True):
    """The model as a chat function, the way the notebooks build one.
    Returns None when mlx or the model itself cannot be loaded — the caller
    decides whether that is fatal or a dry run.

    The ARO system prompt is built before the model is loaded: it needs the
    knowledge base, and finding that missing after a 60 GB load wastes the
    load. A caller whose task is not ARO (39 asks for Python) passes
    with_system_prompt=False."""
    system_prompt = config.build_system_prompt() if with_system_prompt else None
    try:
        load, generate, make_sampler = config.ensure_mlx_lm()
        model, tokenizer = load(str(config.local_model_path(model_path)))
    except Exception as exc:                      # pragma: no cover — GPU only
        print(f'cannot load model {model_path}: {exc}', file=sys.stderr)
        return None
    sampler = make_sampler(temp=temperature)

    def chat(messages, max_toks=max_tokens):
        prompt = tokenizer.apply_chat_template(
            messages, tokenize=False, add_generation_prompt=True)
        return generate(model, tokenizer, prompt=prompt,
                        max_tokens=max_toks, sampler=sampler, verbose=False)

    chat.system_prompt = system_prompt
    return chat


def recover(prompts, chat_fn, *, attempts=3, novel=None):
    """(rows, stats). One row per prompt that ended in a kept application.

    `novel` is a config.NearDuplicateIndex the caller seeds with the corpus;
    None disables the novelty check.
    """
    stats = {'prompts': 0, 'no_answer': 0, 'repair_turns': 0,
             'kept': 0, 'dropped_check': 0, 'dropped_run': 0,
             'dropped_tests': 0, 'dropped_contract': 0, 'dropped_novelty': 0,
             'by_kind': {}}
    rows = []
    for prompt in prompts:
        stats['prompts'] += 1
        if novel is not None and novel.seen(prompt):
            stats['dropped_novelty'] += 1
            continue
        instruction, is_contract = build_instruction(prompt)
        main_aro, openapi, repair_turns = _attempt(
            chat_fn, instruction, attempts)
        stats['repair_turns'] += repair_turns
        accepted, reason, grade = grade_application(main_aro, openapi)
        kind = 'contract' if is_contract else 'program'
        _journal(prompt, kept=accepted, reason=reason, kind=kind,
                 repair_turns=repair_turns)
        if not accepted:
            key = ('no_answer' if reason.startswith('no ```aro')
                   else 'dropped_run' if reason.startswith('passes check but does not run')
                   else 'dropped_tests' if reason.startswith('colocated tests')
                   else 'dropped_contract' if reason.startswith('openapi contract')
                   else 'dropped_check')
            stats[key] += 1
            continue
        kind = 'contract' if is_contract else 'program'
        stats['kept'] += 1
        stats['by_kind'][kind] = stats['by_kind'].get(kind, 0) + 1
        if openapi:
            output = (f'## openapi.yaml\n```yaml\n{openapi}\n```\n\n'
                      f'## main.aro\n```aro\n{main_aro.strip()}\n```')
        else:
            output = main_aro.strip()
        rows.append({
            'instruction': instruction,
            'output': output,
            'task_type': 'full_application',
            'source': 'gen_todo_recovery',
            '_gen_todo_recovery': {
                'prompt': prompt, 'kind': kind,
                'reason': reason, 'grade': grade, 'openapi': bool(openapi),
            },
        })
    return rows, stats


def _journal(prompt, kept, reason, kind, repair_turns):
    """One line per prompt, whatever the outcome — an interrupted run's
    record of what was tried, so nothing is tried twice by accident."""
    path = config.RUNS_DIR / JOURNAL_NAME
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, 'a') as fh:
            fh.write(json.dumps({'prompt': prompt, 'kept': kept,
                                 'reason': reason[:300], 'kind': kind,
                                 'repair_turns': repair_turns}) + '\n')
    except OSError:                               # pragma: no cover
        pass


def prompt_pool(source: Path | None, limit: int, seed: int) -> list[str]:
    """The prompts this run tries, shuffled once under a recorded seed."""
    import random
    if source:
        prompts = [ln.strip() for ln in source.read_text().splitlines()
                   if ln.strip()]
    else:
        prompts = [e['prompt'] for e in gen_todo.parse() if e['prompt']]
    random.Random(seed).shuffle(prompts)
    return prompts[:limit] if limit else prompts


# ── Ground-truth applications, tests and plugin scaffolds (GitLab #797) ──────

APPS_TAG = 'NB36_apps'
TESTS_TAG = 'NB36_tests'
PLUGINS_TAG = 'NB36_plugins'
# A whole application is one assistant turn; past this it no longer fits the
# student's sequence budget next to the system prompt, and is left out.
MAX_APP_CHARS = 14000
_FENCE_LANG = {'.aro': 'aro', '.yaml': 'yaml', '.yml': 'yaml', '.store': 'yaml',
               '.json': 'json', '.csv': 'csv', '.html': 'html', '.md': 'markdown',
               '.c': 'c', '.h': 'c', '.cpp': 'cpp', '.hpp': 'cpp', '.py': 'python',
               '.rs': 'rust', '.swift': 'swift', '.toml': 'toml'}


def render_files(files: dict) -> str:
    """`## <path>` + a fenced block per file: the multi-file answer shape
    config.looks_like_multi_file_application() recognises. The contract
    first, then main.aro, then the rest."""
    def order(name):
        return (name != 'openapi.yaml', name != 'main.aro', name)
    parts = []
    for name in sorted(files, key=order):
        lang = _FENCE_LANG.get(Path(name).suffix.lower(), '')
        if name == 'Makefile':
            lang = 'makefile'
        parts.append(f'## {name}\n```{lang}\n{files[name].rstrip()}\n```')
    return '\n\n'.join(parts)


def _is_test_file(name, text):
    return name.endswith('.aro') and aro_oracle.has_tests(text)


def example_application_pairs(apps=None):
    """plan.md → the whole verified application. (rows, stats)."""
    import example_apps
    stats = {'examples': 0, 'kept': 0, 'by_rung': {}, 'skipped': {}}
    rows = []

    def skip(why):
        stats['skipped'][why] = stats['skipped'].get(why, 0) + 1

    for app in (example_apps.discover() if apps is None else apps):
        stats['examples'] += 1
        if not app.plan.strip():
            skip('no plan.md')
            continue
        if (app.dir / 'Plugins').exists() or (app.dir / 'plugins').exists():
            skip('needs a plugin')
            continue
        if sum(len(t) for t in app.files.values()) > MAX_APP_CHARS:
            skip('too long for one answer')
            continue
        ok, out = example_apps.check_files(app.files)
        if ok is not True:
            skip('aro check fails')
            continue
        grade = {'check': True, 'run': None, 'test': None,
                 'aro_version': aro_oracle.aro_version()}
        runs, _why = example_apps.runnable(app)
        if runs:
            matched, _out, why = example_apps.verify(app)
            if not matched:
                skip('run does not match expected.txt')
                continue
            grade['run'] = True
        if any(_is_test_file(n, t) for n, t in app.files.items()):
            test_ok, _out = example_apps.test_files(app.files)
            if test_ok is False:
                skip('aro test fails')
                continue
            grade['test'] = test_ok
        rung = 'test' if grade['test'] else 'run' if grade['run'] else 'check'
        stats['by_rung'][rung] = stats['by_rung'].get(rung, 0) + 1
        stats['kept'] += 1
        rows.append({
            'instruction': app.plan.strip(),
            'output': render_files(app.files),
            'task_type': 'full_application',
            'source': f'example_app:{app.name}',
            'verification_rung': rung,
            'execution_verified': rung in ('run', 'test'),
            '_example_application': {'name': app.name, 'grade': grade,
                                     'files': sorted(app.files)},
        })
    return rows, stats


TEST_INSTRUCTION = (
    'Write ARO-0015 colocated tests for this ARO application: a file `{name}` '
    'of Given/When/Then feature sets whose business activity ends in `Test`, '
    'checking the values the application computes. `aro test` must pass.\n\n'
    '{app}')
# What the teacher is told on top: a test that recomputes the answer in its
# own statements passes whatever the application does.
# The 30B teacher's first attempt (smoke, 2026-10-31) put `Test` in the
# feature-set NAME and wrote `from the Application.X` — neither is a test
# to `aro test` — so the shape is shown, not described.
TEACHER_TEST_HINT = (
    '\n\nEach test binds the inputs with `Given`, calls a feature set of the '
    'application with `When`, and asserts with `Then`. The BUSINESS ACTIVITY '
    '(after the colon) ends in `Test`, and the called feature set is named in '
    'angle brackets:\n\n'
    '```aro\n(remaining-stock-test: Shop Test) {\n'
    '    Given the <stock> with 10.\n'
    '    Given the <sold> with 3.\n'
    '    When the <left> from the <remaining-stock>.\n'
    '    Then the <left> with 7.\n}\n```\n\n'
    'Answer with one ```aro block holding the whole file.')
# A feature set a test can call: not the entry point, and it returns a value.
_CALLABLE_RE = re.compile(
    r'^\((?!Application-)([^():\n]+):[^()\n]*\)\s*\{(?:(?!^\().)*?'
    r'Return an? <\w+: status> with <', re.M | re.S)


def _without_tests(files):
    return {n: t for n, t in files.items() if not _is_test_file(n, t)}


def existing_test_pairs(apps=None):
    """Application → its own, passing ARO-0015 test file. (rows, stats)."""
    import example_apps
    stats = {'with_tests': 0, 'kept': 0, 'skipped': {}}
    rows = []
    for app in (example_apps.discover() if apps is None else apps):
        tests = {n: t for n, t in app.files.items() if _is_test_file(n, t)}
        if not tests:
            continue
        stats['with_tests'] += 1
        if (app.dir / 'Plugins').exists():
            stats['skipped']['needs a plugin'] = stats['skipped'].get('needs a plugin', 0) + 1
            continue
        ok, _out = example_apps.test_files(app.files)
        if ok is not True:
            stats['skipped']['aro test fails'] = stats['skipped'].get('aro test fails', 0) + 1
            continue
        body = _without_tests(app.files)
        if sum(len(t) for t in body.values()) > MAX_APP_CHARS:
            continue
        for name, text in tests.items():
            rows.append({
                'instruction': TEST_INSTRUCTION.format(name=name, app=render_files(body)),
                'output': f'## {name}\n```aro\n{text.rstrip()}\n```',
                'task_type': 'test_authoring',
                'source': f'example_tests:{app.name}',
                'verification_rung': 'test',
                'execution_verified': True,
            })
            stats['kept'] += 1
    return rows, stats


def teacher_test_pairs(chat_fn, apps=None, limit=0):
    """The teacher writes tests for verified examples that have none.

    Kept when `aro test` passes on the application and FAILS once one of
    lib/semantic_mutations' mistakes is made in it — the tests must be able
    to tell a broken program from the working one.
    """
    import example_apps
    import semantic_mutations as sm
    stats = {'candidates': 0, 'asked': 0, 'no_block': 0, 'not_a_test_file': 0,
             'fails_on_original': 0,
             'blind_to_mutants': 0, 'kept': 0}
    rows = []
    for app in (example_apps.discover() if apps is None else apps):
        if limit and stats['asked'] >= limit:
            break
        if any(_is_test_file(n, t) for n, t in app.files.items()):
            continue
        aro_files = app.aro_files
        if len(aro_files) != 1 or len(app.files) != 1:
            continue                    # one-file applications: the test sits beside it
        runs, _ = example_apps.runnable(app)
        if not runs or not example_apps.verify(app)[0]:
            continue
        name, code = next(iter(aro_files.items()))
        if not _CALLABLE_RE.search(code):
            continue                    # nothing a `When` can call
        candidates = [m for _c, m, _d in sm.mutants(code)]
        if not candidates:
            continue
        stats['candidates'] += 1
        instruction = TEST_INSTRUCTION.format(name='tests.aro',
                                              app=render_files(app.files))
        stats['asked'] += 1
        reply = chat_fn([{'role': 'user', 'content': instruction + TEACHER_TEST_HINT}])
        blocks = aro_oracle.aro_blocks(reply or '')
        test_code = next((b.strip() for b in blocks if aro_oracle.has_tests(b)), None)
        if not test_code:
            stats['no_block' if not blocks else 'not_a_test_file'] += 1
            continue
        ok, _out = example_apps.test_files({**app.files, 'tests.aro': test_code})
        if ok is not True:
            stats['fails_on_original'] += 1
            continue
        killed = 0
        for mutant in candidates[:6]:
            m_ok, _m_out = example_apps.test_files({name: mutant, 'tests.aro': test_code})
            if m_ok is False:
                killed += 1
        if not killed:
            stats['blind_to_mutants'] += 1
            continue
        stats['kept'] += 1
        rows.append({
            'instruction': instruction,
            'output': f'## tests.aro\n```aro\n{test_code}\n```',
            'task_type': 'test_authoring',
            'source': f'teacher_tests:{app.name}',
            'verification_rung': 'test',
            'execution_verified': True,
            '_teacher_tests': {'mutants_killed': killed,
                               'mutants_tried': min(6, len(candidates))},
        })
    return rows, stats


PLUGIN_LANGS = ('c', 'cpp', 'python', 'aro', 'rust', 'swift')
# `aro run` builds a Swift plugin itself, in ~5 minutes on a cold cache; Rust
# (cargo, warm registry) and C take seconds, Python and ARO need no build.
_SLOW_LANGS = {'swift'}
_LANG_NAME = {'c': 'C', 'cpp': 'C++', 'python': 'Python', 'aro': 'ARO',
              'rust': 'Rust', 'swift': 'Swift'}
PLUGIN_SPECS = (
    ('text-tools', ('--actions',), 'with an example action'),
    ('unit-convert', ('--actions', '--qualifiers'), 'with an action and a qualifier'),
)
# Files the scaffold vendors verbatim (the SDK headers): named in the answer,
# not reproduced — they are the SDK's, not the plugin author's.
_VENDORED = re.compile(r'(^|/)include/aro_plugin_sdk\.h(pp)?$')
# The scaffold still writes the deprecated `handler:` key inside `provides:`,
# which the runtime warns about (GitLab #825); the answer teaches the
# manifest the runtime wants, so the legacy line is left out — and the
# manifest is verified WITHOUT it.
_LEGACY_HANDLER = re.compile(r'^\s*handler:\s*\S+\s*\n', re.M)


def _handle(name):
    return ''.join(part.capitalize() for part in name.split('-'))


def _build_plugin(plugin_dir: Path, lang: str, timeout=600):
    """Build what `aro run` does not build itself. (ok, note)."""
    # `aro run` builds C (cc), Rust (cargo) and Swift (swift build) plugins on
    # first load; a C++ scaffold ships a Makefile it does not run.
    cmd = None
    if lang == 'cpp' and (plugin_dir / 'Makefile').exists():
        cmd = ['make']
    if cmd is None:
        return True, 'built by aro run'
    import shutil as _sh
    if not _sh.which(cmd[0]):
        return None, f'{cmd[0]} not installed'
    try:
        r = subprocess.run(cmd, cwd=plugin_dir, capture_output=True, text=True,
                           timeout=timeout)
    except subprocess.TimeoutExpired:
        return False, f'{cmd[0]} timed out'
    return r.returncode == 0, ((r.stderr or r.stdout).strip()[-300:] or 'built')


def scaffold_plugin(name, lang, flags, *, build=True, binary=None):
    """Scaffold, clean, build and load one plugin. (files, grade) or (None, why)."""
    import tempfile
    binary = binary or aro_oracle.aro_bin()
    with tempfile.TemporaryDirectory(prefix='aro-plugin-') as tmp:
        app = Path(tmp)
        r = subprocess.run([binary, 'new', 'plugin', name, '--lang', lang,
                            *flags, '-d', str(app)], capture_output=True,
                           text=True, cwd=app, timeout=60)
        if r.returncode != 0:
            return None, f'aro new plugin failed: {(r.stderr or r.stdout)[:200]}'
        root = app / 'Plugins' / name
        manifest = root / 'plugin.yaml'
        if manifest.exists():
            manifest.write_text(_LEGACY_HANDLER.sub('', manifest.read_text()))
        files = {}
        vendored = []
        for f in sorted(root.rglob('*')):
            if not f.is_file():
                continue
            rel = str(f.relative_to(app))
            if _VENDORED.search(rel):
                vendored.append(rel)
                continue
            files[rel] = f.read_text()
        grade = {'scaffold': True, 'build': None, 'load': None,
                 'vendored': vendored, 'aro_version': aro_oracle.aro_version()}
        if not build:
            return files, grade
        ok, note = _build_plugin(root, lang)
        grade['build'], grade['build_note'] = ok, note
        if ok is not True:
            return files, grade
        handle = _handle(name)
        (app / 'main.aro').write_text(
            '(Application-Start: Use Plugin) {\n'
            f'    {handle}.Example the <result> from "x".\n'
            '    Log <result> to the <console>.\n'
            '    Return an <OK: status> for the <startup>.\n}\n')
        try:
            run = subprocess.run([binary, 'run', str(app)], capture_output=True,
                                 text=True, cwd=app, timeout=300)
        except subprocess.TimeoutExpired:
            grade['load'] = False
            return files, grade
        err = run.stderr or ''
        grade['load'] = (run.returncode == 0 and 'Failed to load' not in err
                         and 'deprecated' not in err)
        grade['load_output'] = (run.stdout or '').strip()[:300]
        return files, grade


def plugin_scaffold_pairs(langs=PLUGIN_LANGS, build_slow=False):
    """`aro new plugin` scaffolds as authoring pairs. (rows, stats)."""
    import shutil as _sh
    stats = {'tried': 0, 'kept': 0, 'by_rung': {}, 'dropped': {}}
    rows = []
    for lang in langs:
        for name, flags, what in PLUGIN_SPECS:
            if lang == 'aro' and '--qualifiers' in flags:
                continue                     # an ARO plugin provides feature sets, not qualifiers
            stats['tried'] += 1
            build = lang not in _SLOW_LANGS or build_slow
            files, grade = scaffold_plugin(name, lang, flags, build=build)
            if files is None:
                stats['dropped'][grade] = stats['dropped'].get(grade, 0) + 1
                continue
            if grade.get('build') is False or grade.get('load') is False:
                why = 'does not build' if grade.get('build') is False else 'does not load'
                stats['dropped'][why] = stats['dropped'].get(why, 0) + 1
                continue
            rung = 'load' if grade.get('load') else 'scaffold'
            stats['by_rung'][rung] = stats['by_rung'].get(rung, 0) + 1
            handle = _handle(name)
            cmd = f'aro new plugin {name} --lang {lang} {" ".join(flags)}'.strip()
            vendored = ''.join(f'\n- `{v}` — the SDK header, copied in unchanged'
                               for v in grade['vendored'])
            output = (
                f'Scaffold it with:\n\n```bash\n{cmd}\n```\n\n'
                f'That writes `Plugins/{name}/` with the handle `{handle}`: '
                f'actions are called as `{handle}.Verb the <result> from <source>.`'
                + (f', qualifiers as `<value: {handle}.qualifier>`'
                   if '--qualifiers' in flags else '')
                + f'.{vendored}\n\n' + render_files(files))
            rows.append({
                'instruction': (f'Create a new {_LANG_NAME[lang]} plugin for ARO '
                                f'named `{name}` {what}. Show the command and the '
                                f'files it gives me.'),
                'output': output,
                'task_type': 'plugin_authoring',
                'source': f'plugin_scaffold:{lang}:{name}',
                'verification_rung': rung,
                'execution_verified': rung == 'load',
                '_plugin_scaffold': grade,
            })
            stats['kept'] += 1
    return rows, stats


def _save(tag, rows, no_save):
    if no_save or not rows:
        return 0
    config.clean_notebook_pairs(tag)
    return config.save_notebook_pairs(tag, rows)


STAGE_SOURCES = ('examples', 'tests', 'plugins', 'teacher-tests')


def run_ground_truth(sources, *, no_save=False, model=None, limit=0,
                     build_slow=False):
    """The #797 sources. Returns {source: (written, stats)}."""
    results = {}
    if 'examples' in sources:
        rows, stats = example_application_pairs()
        print(f'examples → full applications: {stats}')
        results['examples'] = (_save(APPS_TAG, rows, no_save), stats)
    test_rows = []
    if 'tests' in sources:
        rows, stats = existing_test_pairs()
        print(f'examples → their ARO-0015 tests: {stats}')
        test_rows += rows
        results['tests'] = (len(rows), stats)
    if 'teacher-tests' in sources:
        chat_fn = make_chat_fn(model or config.MODEL_ID, temperature=0.3)
        if chat_fn is None:
            print('teacher-tests: no model could be loaded — skipped')
            results['teacher-tests'] = (0, {'skipped': 'no model'})
        else:
            rows, stats = teacher_test_pairs(chat_fn, limit=limit)
            print(f'teacher-written tests: {stats}')
            test_rows += rows
            results['teacher-tests'] = (len(rows), stats)
    if 'tests' in sources or 'teacher-tests' in sources:
        written = _save(TESTS_TAG, test_rows, no_save)
        print(f'test-authoring pairs: {len(test_rows)} offered, {written} written')
    if 'plugins' in sources:
        rows, stats = plugin_scaffold_pairs(build_slow=build_slow)
        print(f'plugin scaffolds: {stats}')
        results['plugins'] = (_save(PLUGINS_TAG, rows, no_save), stats)
    return results


def main(argv=None):
    parser = argparse.ArgumentParser(
        description=__doc__.split('\n')[0],
        formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--source', default=','.join(STAGE_SOURCES),
                        help='comma-separated: examples, tests, plugins, '
                             'teacher-tests, gen_todo (default: every source '
                             'but gen_todo)')
    parser.add_argument('--build-slow-plugins', action='store_true',
                        help='also build and load the Swift scaffolds (~5 '
                             'minutes each); without it they are kept at the '
                             'scaffold rung')
    parser.add_argument('--prompts', type=Path, default=None,
                        help='prompt file (one per line); default GEN_TODO.md')
    parser.add_argument('--n', type=int, default=0,
                        help='try at most this many prompts (default all)')
    parser.add_argument('--seed', type=int, default=0)
    parser.add_argument('--attempts', type=int, default=3)
    parser.add_argument('--model', default=None,
                        help='model dir or HF id; default config.MODEL_ID')
    parser.add_argument('--temperature', type=float, default=0.6)
    parser.add_argument('--out', type=Path, default=None,
                        help='write pairs as jsonl here; the corpus is not touched')
    parser.add_argument('--no-save', action='store_true',
                        help='report only, write nothing')
    parser.add_argument('--dry-run', action='store_true',
                        help='print the pool and the framing, and stop')
    args = parser.parse_args(argv)

    sources = {s.strip() for s in args.source.split(',') if s.strip()}
    unknown = sources - set(STAGE_SOURCES) - {'gen_todo'}
    if unknown:
        parser.error(f'unknown --source {sorted(unknown)}')
    # --prompts or --model without --source is the generation loop's command
    # line from before the ground-truth sources existed; keep its meaning.
    if (args.prompts or args.model) and args.source == parser.get_default('source'):
        sources = {'gen_todo'}
    ground = sources - {'gen_todo'}
    if ground:
        if args.dry_run:
            print(f'would mine: {sorted(ground)}')
        elif not aro_oracle.aro_bin():
            print('no `aro` binary — nothing here is kept without it.',
                  file=sys.stderr)
            return 2
        else:
            run_ground_truth(ground, no_save=args.no_save or bool(args.out),
                             model=args.model, limit=args.n,
                             build_slow=args.build_slow_plugins)
    if 'gen_todo' not in sources:
        return 0

    prompts = prompt_pool(args.prompts, args.n, args.seed)
    print(f'prompt pool: {len(prompts)} prompts')
    if args.dry_run:
        for p in prompts[:5]:
            instruction, is_contract = build_instruction(p)
            print(f'  [{"contract" if is_contract else "program":8s}] '
                  f'{instruction.splitlines()[0][:110]}')
        return 0
    if not aro_oracle.aro_bin():
        print('no `aro` binary — nothing here is kept without it.',
              file=sys.stderr)
        return 2
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)

    chat_fn = make_chat_fn(args.model or config.MODEL_ID,
                           temperature=args.temperature)
    if chat_fn is None:
        return 2

    rows, stats = recover(prompts, chat_fn, attempts=args.attempts)
    print(stats)
    graded = (stats['dropped_check'] + stats['dropped_run']
              + stats['dropped_tests'] + stats['dropped_contract'])
    print(f'kept {stats["kept"]}/{stats["prompts"]} prompts '
          f'({graded} graded drops, {stats["dropped_novelty"]} near-duplicates)')
    if args.out:
        with open(args.out, 'w') as fh:
            for row in rows:
                fh.write(json.dumps(row) + '\n')
        print(f'wrote {len(rows)} pairs -> {args.out}')
        return 0
    if args.no_save:
        print('nothing written (--no-save)')
        return 0
    written = config.save_notebook_pairs(DEFAULT_TAG, rows)
    print(f'saved {written}/{len(rows)} pairs to the corpus ({DEFAULT_TAG})')
    return 0


if __name__ == '__main__':
    sys.exit(main())
