"""The task record every forge component reads (GitLab #946).

A task is a dict in functional_eval's task shape — so `functional_eval.grade`
and the served evaluator can take one unchanged — plus what the loop needs to
learn from it:

    id            stable content hash: the same task gets the same id every
                  round, so the ledger and the cache can recognise it
    job           write | fix | question | tools   (functional_eval.JOBS)
    cls           the failure class the task probes: 'semantic:operand_swap',
                  'repair:<category>', 'qualifier:<name>', 'catalog:role',
                  'domain:conditionals', 'app:plan', 'feedback:<diagnostic>'
    source        which prober source made it: mutation | repair | taxonomy |
                  plan | feedback
    origin        the program or file it came from ('example:Calculator', …)
    prompt        what the user asks, exactly as `aro ask` receives it
    grade_by      execution_output | aro_check | aro_test | doc_qa |
                  tool_trajectory | run_ok
    reference     {path: text} of a known-good answer (toolchain-verified at
                  probe time) or, for `question` tasks, the reference prose;
                  absent when only the rubric knows the answer
    seed_files    the project the agent starts in (a broken main.aro to fix)
    expected_output, mode, fixtures, files, argv, test,
    must_include, must_not_include, must_call, verify_after_edit
                  as in functional_eval

`run_ok` is the one grade functional_eval does not have: the program must run
to completion, with no output to compare. It is what a `plan.md` task gets,
because the plan describes an application without fixing its strings.
"""

from __future__ import annotations

import hashlib
import json

JOBS = ('write', 'fix', 'question', 'tools')
GRADES = ('execution_output', 'aro_check', 'aro_test', 'doc_qa',
          'tool_trajectory', 'run_ok')
SOURCES = ('mutation', 'repair', 'taxonomy', 'plan', 'feedback')
REQUIRED = ('id', 'job', 'cls', 'source', 'prompt', 'grade_by')


def task_id(source, prompt, seed_files=None, extra=None):
    blob = json.dumps({'source': source, 'prompt': prompt,
                       'seed': seed_files or {}, 'extra': extra or ''},
                      sort_keys=True, ensure_ascii=False)
    return f'{source}:{hashlib.sha256(blob.encode()).hexdigest()[:14]}'


def make(source, job, cls, prompt, grade_by, *, origin='', extra_id=None, **fields):
    task = {'id': task_id(source, prompt, fields.get('seed_files'), extra_id),
            'job': job, 'cls': cls, 'source': source, 'origin': origin,
            'prompt': prompt, 'grade_by': grade_by}
    task.update({k: v for k, v in fields.items() if v is not None})
    validate(task)
    return task


def validate(task):
    missing = [k for k in REQUIRED if not task.get(k)]
    if missing:
        raise ValueError(f'task is missing {missing}: {str(task)[:200]}')
    if task['job'] not in JOBS:
        raise ValueError(f'unknown job {task["job"]!r}')
    if task['grade_by'] not in GRADES:
        raise ValueError(f'unknown grade {task["grade_by"]!r}')
    if task['grade_by'] == 'execution_output' and task.get('expected_output') is None:
        raise ValueError(f'{task["id"]}: execution_output needs expected_output')
    if task['grade_by'] == 'doc_qa':
        if not task.get('must_include'):
            raise ValueError(f'{task["id"]}: doc_qa needs a must_include rubric')
        # The rubric is a substring match: a phrase the question already
        # contains is passed by any reply that restates the question.
        prompt = task['prompt'].lower()
        for phrase in task['must_include']:
            alts = phrase if isinstance(phrase, (list, tuple)) else [phrase]
            echoed = [a for a in alts if a.lower() in prompt]
            if echoed:
                raise ValueError(f'{task["id"]}: rubric phrase {echoed[0]!r} is in the '
                                 'question, so restating the question would pass')
    return task


def is_code_task(task):
    return task.get('grade_by') != 'doc_qa'


def reference_answer(task):
    """The reference as the assistant would answer with it: a fenced
    program (or `### <file>` sections), or the reference prose."""
    ref = task.get('reference')
    if not ref:
        return None
    if isinstance(ref, str):
        return ref
    aro = {k: v for k, v in ref.items() if k.endswith('.aro')}
    if len(ref) == 1 and len(aro) == 1:
        return f'```aro\n{next(iter(aro.values())).strip()}\n```'
    parts = []
    for name in sorted(ref, key=lambda n: (not n.endswith('.yaml'), n)):
        lang = 'aro' if name.endswith('.aro') else (
            'yaml' if name.endswith(('.yaml', '.yml', '.store')) else '')
        parts.append(f'### {name}\n```{lang}\n{ref[name].strip()}\n```')
    return '\n\n'.join(parts)


def single_turn_prompt(task):
    """The task as one user turn, the seed project inlined.

    The served agent reads `main.aro` through a tool; a preference pair or a
    reference SFT row has no tool turn, so the program the agent would have
    read has to be in the prompt or the answer has nothing to answer.
    """
    prompt = task['prompt']
    seeds = task.get('seed_files') or {}
    if not seeds:
        return prompt
    parts = [prompt, '']
    for name in sorted(seeds):
        lang = 'aro' if name.endswith('.aro') else ''
        parts.append(f'{name}:\n```{lang}\n{seeds[name].rstrip()}\n```')
    return '\n'.join(parts)
