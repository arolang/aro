#!/usr/bin/env python3
"""39_translation_pairs.py — Python/Go → ARO translation pairs, verified by
execution equivalence (GitLab #929).

"Convert this Go handler", "translate this Python snippet" is a common copilot
request, and no book has ground truth for it: they contrast imperative code
with ARO, they do not translate it. The 2026-08 rounds measured translation at
0.00–0.50, and the one earlier attempt was closed as "semantically wrong" for
want of verified pairs.

So the pairs are built from the other end. The ARO side is ground truth — a
program that runs and whose output is known: the Examples whose `aro run`
matches their expected.txt, and terminating programs from the curated
material and the pairs corpus, each run twice to prove it deterministic. The
teacher writes the Python (and, where `go` is installed, the Go) program that
should print the same thing; that program is RUN, and the pair is kept only
when its stdout equals the ARO program's normalised transcript line for line.

    user:      Translate this Python program to ARO: ```python …```
    assistant: ```aro <the verified ARO program>```

The generated side is the prompt, never the target, so a teacher mistake can
cost a pair but cannot teach one. Runtime framing the interpreter adds (the
`[OK] startup` line of Application-Start's Return, `[Name]` prefixes) is not
part of the observable output and is removed before comparing.

Python runs as `python -I` with only the standard library, sandboxed
(lib/sandbox.py), offline. Go runs as `go run` with a GOCACHE under
output/work so repeat compiles are cheap; without `go` on PATH the Go half is
skipped, not failed.

    python3 Train/scripts/39_translation_pairs.py                # stage: generate + save (NB39_translation)
    python3 Train/scripts/39_translation_pairs.py --limit 5 --no-save --langs python
    python3 Train/scripts/39_translation_pairs.py --dry-run      # list the ARO sources, load nothing
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR.parent / 'lib'))

import aro_oracle  # noqa: E402
import config  # noqa: E402
import paths  # noqa: E402
import stage_runner  # noqa: E402

NOTEBOOK_TAG = 'NB39_translation'
LANGS = ('python', 'go')
MAX_ARO_CHARS = 4000            # a translation answer is one program, not an app

_LANG_NAME = {'python': 'Python', 'go': 'Go'}
GEN_PROMPT = (
    'Here is an ARO program and the exact output it prints.\n\n'
    '```aro\n{aro}\n```\n\n'
    'Output:\n```\n{output}\n```\n\n'
    'Write the equivalent {name} program: the same computation, written the '
    'way a {name} developer would, printing exactly these lines and nothing '
    'else. {rules}\nAnswer with one ```{fence} block and nothing after it.')
_RULES = {
    'python': 'Standard library only; no input, no files, no network.',
    'go': 'A single `package main` file using only the standard library; no '
          'input, no files, no network.',
}
TRANSLATE_PROMPTS = {
    'python': 'Translate this Python program to ARO:\n\n```python\n{src}\n```',
    'go': 'Translate this Go program to ARO:\n\n```go\n{src}\n```',
}


def _load_preference_stage():
    """35 owns the "runnable, deterministic ARO program" sources."""
    spec = importlib.util.spec_from_file_location(
        'preference_pairs_src', SCRIPT_DIR / '35_preference_pairs.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# ── the ARO side ─────────────────────────────────────────────────────────────

_FRAMING_RE = re.compile(r'^\[[A-Za-z]+\]\s+[\w-]+\s*$')


def observable(transcript: str) -> str:
    """What a reader of the program's output sees: normalised, without the
    runtime's own framing lines."""
    import functional_eval
    lines = [l for l in (transcript or '').replace('\r\n', '\n').split('\n')]
    # The Return of Application-Start prints `[OK] startup`; it is the
    # runtime's line, not the program's.
    while lines and not lines[-1].strip():
        lines.pop()
    if lines and _FRAMING_RE.match(lines[-1].strip()):
        lines.pop()
    return functional_eval.normalise('\n'.join(lines))


def aro_sources(curated: Path, pairs_file: Path, max_corpus=400):
    """[{prompt, code, output, source}] — single-file ARO programs that run,
    deterministically, with a non-empty output worth translating."""
    import example_apps
    prefs = _load_preference_stage()
    programs, report = prefs.semantic_sources(curated, pairs_file,
                                              max_corpus=max_corpus)
    out, skipped = [], {}
    for p in programs:
        files = p['files']
        if len(files) != 1 or len(next(iter(files.values()))) > MAX_ARO_CHARS:
            skipped['multi-file or long'] = skipped.get('multi-file or long', 0) + 1
            continue
        code = next(iter(files.values())).strip()
        rc1, t1 = example_apps.run_files(files)
        rc2, t2 = example_apps.run_files(files)
        o1, o2 = observable(t1), observable(t2)
        if rc1 != 0 or rc2 != 0 or o1 != o2:
            why = 'does not run' if rc1 != 0 or rc2 != 0 else 'not deterministic'
            skipped[why] = skipped.get(why, 0) + 1
            continue
        if len([l for l in o1.split('\n') if l.strip()]) < 1:
            skipped['prints nothing'] = skipped.get('prints nothing', 0) + 1
            continue
        out.append({'code': code, 'output': o1, 'source': p['source']})
    report['translatable'] = len(out)
    report['skipped'] = skipped
    return out, report


# ── the other side ───────────────────────────────────────────────────────────

def extract_code(reply: str, lang: str) -> str | None:
    fences = {'python': r'(?:python|py)', 'go': r'(?:go|golang)'}[lang]
    m = re.findall(r'```' + fences + r'[^\n]*\n(.*?)```', reply or '', re.DOTALL)
    return m[-1].strip() if m else None


def _go_env():
    cache = paths.WORK_DIR / 'translation' / 'gocache'
    cache.mkdir(parents=True, exist_ok=True)
    return {'GOCACHE': str(cache), 'GOFLAGS': '-mod=mod', 'GO111MODULE': 'off',
            'GOPATH': str(cache.parent / 'gopath'), 'CGO_ENABLED': '0',
            'GOTOOLCHAIN': 'local'}


def run_source(code: str, lang: str, timeout=60):
    """(returncode | None, stdout) of the generated program, sandboxed."""
    import sandbox
    if lang == 'python':
        argv, name, env = [sys.executable, '-I', 'main.py'], 'main.py', None
    else:
        go = shutil.which('go')
        if not go:
            return None, 'go not installed'
        argv, name, env = [go, 'run', 'main.go'], 'main.go', _go_env()
    with sandbox.program_dir(None, {name: code}, prefix='aro-translate-') as wd:
        try:
            r = sandbox.sandboxed_run(argv, wd, timeout=timeout, env_extra=env)
        except subprocess.TimeoutExpired:
            return None, f'timeout after {timeout}s'
        except OSError as exc:
            return None, str(exc)
    return r.returncode, (r.stdout or '')


def same_output(aro_output: str, stdout: str) -> bool:
    import functional_eval
    return functional_eval.normalise(stdout) == aro_output


def translate(sources, chat_fn, langs=LANGS, limit=0, attempts=2):
    """(rows, stats). One teacher call per (program, language), one retry
    with the observed difference fed back."""
    stats = {'programs': len(sources), 'asked': 0, 'no_code': 0,
             'did_not_run': 0, 'different_output': 0, 'kept': 0, 'by_lang': {}}
    rows = []
    for lang in langs:
        if lang == 'go' and not shutil.which('go'):
            print('go is not installed — the Go half is skipped')
            continue
        for src in sources:
            # --limit counts kept pairs per language
            if limit and stats['by_lang'].get(lang, 0) >= limit:
                break
            messages = [{'role': 'user', 'content': GEN_PROMPT.format(
                aro=src['code'], output=src['output'], name=_LANG_NAME[lang],
                rules=_RULES[lang], fence=lang)}]
            kept = None
            for _ in range(max(1, attempts)):
                stats['asked'] += 1
                reply = chat_fn(messages)
                code = extract_code(reply, lang)
                if not code:
                    stats['no_code'] += 1
                    why = f'Answer with one ```{lang} block.'
                else:
                    rc, out = run_source(code, lang)
                    if rc != 0:
                        stats['did_not_run'] += 1
                        why = f'That program does not run (exit {rc}):\n{out[-600:]}'
                    elif not same_output(src['output'], out):
                        stats['different_output'] += 1
                        why = ('That program prints:\n```\n'
                               f'{out.strip()[:800]}\n```\nbut it must print exactly:\n'
                               f'```\n{src["output"]}\n```')
                    else:
                        kept = code
                        break
                messages = messages + [
                    {'role': 'assistant', 'content': reply or ''},
                    {'role': 'user', 'content': why + ' Answer again.'}]
            if kept is None:
                continue
            stats['kept'] += 1
            stats['by_lang'][lang] = stats['by_lang'].get(lang, 0) + 1
            rows.append({
                'instruction': TRANSLATE_PROMPTS[lang].format(src=kept),
                'output': f'```aro\n{src["code"]}\n```',
                'task_type': 'translation',
                'source': f'translation:{lang}:{src["source"]}',
                'execution_verified': True,
                'exec_stdout': src['output'][:2000],
                '_translation': {'from': lang, 'aro_source': src['source']},
            })
    return rows, stats


def make_chat_fn(model=None):
    """The teacher, through 36's loader (config.ensure_mlx_lm → gen_cache)."""
    spec = importlib.util.spec_from_file_location(
        'full_app_loader', SCRIPT_DIR / '36_full_application_pairs.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    # No ARO system prompt: the task is writing Python/Go.
    return module.make_chat_fn(model or config.MODEL_ID, temperature=0.2,
                               max_tokens=1200, with_system_prompt=False)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    stage_runner.add_stage_arguments(parser)
    parser.add_argument('--langs', default=','.join(LANGS))
    parser.add_argument('--model', default=None)
    parser.add_argument('--source', type=Path, default=paths.CURATED_FILE)
    parser.add_argument('--pairs-source', type=Path, default=config.PAIRS_FILE)
    parser.add_argument('--max-corpus-programs', type=int, default=400)
    parser.add_argument('--no-save', action='store_true')
    parser.add_argument('--out', type=Path, help='also write the rows here')
    args = parser.parse_args(argv)
    opts = stage_runner.StageOptions.from_args(args)

    if not aro_oracle.aro_bin():
        print('no `aro` binary — the ARO side is ground truth only when it '
              'runs; nothing to do.', file=sys.stderr)
        return 2
    sources, report = aro_sources(args.source, args.pairs_source,
                                  max_corpus=args.max_corpus_programs)
    print(f'ARO sources: {report}')
    if args.dry_run:
        for s in sources[:5]:
            print(f'  {s["source"]}: {s["output"].splitlines()[:2]}')
        return 0
    chat_fn = make_chat_fn(args.model)
    if chat_fn is None:
        print('no model could be loaded — nothing generated', file=sys.stderr)
        return 0
    langs = tuple(l for l in args.langs.split(',') if l in LANGS)
    rows, stats = translate(sources, chat_fn, langs=langs, limit=opts.limit)
    print(f'translation: {stats}')
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        with open(args.out, 'w') as fh:
            for row in rows:
                fh.write(json.dumps(row) + '\n')
    if args.no_save:
        print('nothing saved (--no-save)')
        return 0
    removed = config.clean_notebook_pairs(NOTEBOOK_TAG)
    if removed:
        print(f'replaced {removed} previous pairs')
    written = config.save_notebook_pairs(NOTEBOOK_TAG, rows)
    print(f'saved {written}/{len(rows)} translation pairs ({NOTEBOOK_TAG})')
    return 0


if __name__ == '__main__':
    sys.exit(main())
