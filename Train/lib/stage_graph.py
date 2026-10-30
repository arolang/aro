"""What every pipeline stage reads and writes — the one table of stage I/O.

The meta pipeline skips a stage whose code and inputs have not changed since
it last succeeded and whose outputs are still there (stage_runner's completion
records). That is only as good as this table: an input missing here is a change
the pipeline cannot see. Derived from reading each stage; the wiring tests in
lib/tests/test_stage_graph.py hold the parts that can be checked mechanically
(every listed stage has an entry, every pair tag a stage writes is declared).

Spec syntax, used for inputs and outputs alike:

    repo:<rel>      the ARO-Lang checkout (Examples, Book, Sources/…), file,
                    directory or glob
    train:<rel>     Train/ (data/corpus/…, lib/*.json catalogs)
    work:<rel>      output/work — stage artefacts
    models:<rel>    output/models
    release:<rel>   output/release
    app:            the ARO-Application checkout (config.ARO_APPLICATION_ROOT)
    pairs:<TAG>     the rows of knowledge_pairs.jsonl written under TAG
    pairs:<         the rows every EARLIER stage wrote — what a pair writer's
                    dedup and repair prompts see when it runs in order
    pairs:*         every row
    git:<root>:<p>  the commits touching paths <p> (comma-separated) in <root>
                    ('repo' or 'app'; app means every repository under it)
    aro             the `aro` binary, by content
    env:<NAME>      one environment variable

An output spec ending in `?` is optional: a stage may legitimately finish
without it (a booster that declines to run).

Code is not listed: stage_runner follows each stage's imports into lib/ and
scripts/ and digests what it finds, including the part of config.py it uses.
"""

from __future__ import annotations

import hashlib
import subprocess
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class StageIO:
    inputs: tuple = ()
    outputs: tuple = ()
    cacheable: bool = True
    uncacheable_reason: str = ''
    # A stage's own resume file: the items it already did, skipped on a rerun.
    # Right after a crash that is the point; after an input changed it is stale
    # work presented as done, so the meta pipeline deletes these before running
    # a stage whose completion record no longer matches. The generation cache
    # replays whatever is still valid in them.
    resume: tuple = ()

    @property
    def pair_tags(self):
        return tuple(o.rstrip('?')[6:] for o in self.outputs
                     if o.startswith('pairs:'))


# Every pair writer goes through config.save_notebook_pairs, whose gates read
# the runtime and the catalogs 02 extracts from it. A rebuilt `aro` therefore
# reaches every one of them — cheaply: the generation cache (gen_cache.py)
# replays the model's outputs, and only the verdicts are recomputed.
_CATALOGS = ('train:lib/aro_action_catalog.json',
             'train:lib/aro_qualifier_catalog.json',
             'train:lib/aro_action_verbs.json')
_GATE = ('aro',) + _CATALOGS
_KB = 'work:02_knowledge/knowledge.json'
_EXAMPLES = 'repo:Examples'
# What lib/stale_prose.py judges a documentation passage by (GitLab #928):
# the known-stale passages, the doc examples known to fail, and the catalogs
# for when there is no binary to ask.
_STALE = ('train:data/corpus/stale_passages.json',
          'repo:Scripts/doc-examples-baseline.txt')


def _io(inputs=(), outputs=(), resume=(), **kw):
    return StageIO(tuple(inputs), tuple(outputs), resume=tuple(resume), **kw)


STAGES = {
    '01_init': _io(
        inputs=('train:data/corpus/FIXTRAIN.md', 'git:app:*.aro',
                'git:repo:Examples,Book,Proposals', *_GATE),
        outputs=('pairs:NB00_fix', 'pairs:NB00_git',
                 'work:fix_pairs', 'work:git_pairs')),
    '02_action_reference': _io(
        inputs=('aro',),
        outputs=_CATALOGS),
    '03_corpus_collection': _io(
        inputs=(_EXAMPLES, 'repo:Proposals', 'repo:Book',
                'repo:Sources/ARORuntime/Actions', 'repo:CLAUDE.md',
                'repo:README.md', 'repo:OVERVIEW.md', 'app:'),
        outputs=('work:02_knowledge/manifest.json',)),
    '04_knowledge_extraction': _io(
        inputs=('work:02_knowledge/manifest.json',
                'repo:Sources/ARORuntime/Actions', _EXAMPLES, 'aro',
                *_STALE, *_CATALOGS),
        outputs=(_KB,)),
    '05_material_seeding': _io(
        inputs=('train:data/corpus/material', 'pairs:<', *_GATE),
        outputs=('pairs:03_material', 'pairs:03_material_runner')),
    '06_llm_knowledge_extraction': _io(
        inputs=(_KB, 'app:', 'repo:Book', 'pairs:<', *_GATE, *_STALE),
        outputs=('pairs:NB04',)),
    '07_warmstart_finetune': _io(
        inputs=(_KB, 'pairs:<', *_GATE),
        outputs=('work:adapters/warm_start', 'work:warm_start_sft', _KB)),
    '08_actions_training': _io(
        inputs=(_KB, 'pairs:<', *_GATE),
        outputs=('work:04b_actions/actions_pairs.jsonl', 'pairs:NB06'),
        resume=('work:04b_actions/actions_pairs.jsonl',)),
    '09_repl_execution_training': _io(
        inputs=(_EXAMPLES, _KB, 'pairs:<', *_GATE),
        outputs=('work:05_exec_pairs/exec_pairs.jsonl', 'pairs:NB07'),
        resume=('work:05_exec_pairs/exec_pairs.jsonl',)),
    '10_book_qa_pairs': _io(
        inputs=('repo:Book', 'repo:Proposals', _KB, 'pairs:<', *_GATE,
                *_STALE),
        outputs=('pairs:NB08',)),
    '11_synthetic_data_generation': _io(
        inputs=(_KB, 'pairs:<', _EXAMPLES, 'app:', *_GATE),
        outputs=('work:03_raw_generated/samples.jsonl', 'work:GEN_TODO.md?'),
        resume=('work:03_raw_generated/samples.jsonl',
                'work:03_raw_generated/repair_rejects.jsonl')),
    '12_function_calling': _io(
        inputs=('repo:Sources/AROAsk', 'pairs:<', *_GATE),
        outputs=('pairs:NB11', 'work:12_function_calling'),
        resume=('work:12_function_calling',)),
    # Clones the arolang GitHub organisation, which no local digest can see.
    # The clones it left are an input, so a cached 13 is "the same repos as
    # last time"; `--force 13` fetches upstream again.
    '13_external_repo_training': _io(
        inputs=('app:', 'pairs:<', *_GATE),
        outputs=('work:external_repos', 'pairs:NB13')),
    '14_comment_extraction': _io(
        inputs=(_EXAMPLES, 'app:', 'pairs:<', *_GATE),
        outputs=('work:comment_pairs.jsonl', 'pairs:NB12'),
        resume=('work:comment_pairs.jsonl',)),
    '32_notebook_pairs': _io(
        inputs=('repo:Learning', 'pairs:<', *_GATE),
        outputs=('pairs:NB32_notebooks', 'work:32_notebooks/coverage.json')),
    # Repair-loop thinking traces (GitLab #926): reasons from a real `aro
    # check` diagnostic; its rows carry the served system prompt, whose tool
    # catalogue is the Swift export.
    '34_thinking_pairs': _io(
        inputs=('train:data/corpus/material/curated.jsonl',
                'train:data/served/ask_tools.json', 'pairs:<', *_GATE),
        outputs=('pairs:NB34_thinking',)),
    '15_validation': _io(
        inputs=('work:03_raw_generated/samples.jsonl', *_GATE),
        outputs=('work:04_validated/valid_samples.jsonl',
                 'work:04_validated/all_samples.jsonl')),
    '16_eval_derived_merge': _io(
        inputs=('train:data/corpus/eval_derived', 'pairs:<', *_GATE),
        outputs=('pairs:NB15b',)),
    # Script stages that write training data (GitLab #797); see Train/README.md.
    '28_diagnostic_repairs': _io(
        inputs=('train:data/corpus/seeds/28_repairs', 'pairs:<', *_GATE),
        outputs=('pairs:NB28_repairs',)),
    '30_fim_pairs': _io(
        inputs=(_EXAMPLES, 'app:', 'pairs:<', *_GATE),
        outputs=('pairs:NB30_fim',)),
    # Ground-truth applications, tests and plugin scaffolds; the teacher
    # writes the tests for examples that have none (its prompts need the KB's
    # system prompt).
    '36_full_application_pairs': _io(
        inputs=(_EXAMPLES, _KB, 'pairs:<', *_GATE),
        outputs=('pairs:NB36_apps', 'pairs:NB36_tests?', 'pairs:NB36_plugins')),
    # Python/Go written by the teacher, kept on identical output (GitLab #929).
    # Optional output: without a model (or `go`) it may legitimately add none.
    '39_translation_pairs': _io(
        inputs=('train:data/corpus/material/curated.jsonl', _EXAMPLES,
                'pairs:<', *_GATE),
        outputs=('pairs:NB39_translation?',)),
    '38_ask_feedback_pairs': _io(
        inputs=('train:data/corpus/seeds/ask_feedback', 'pairs:<', *_GATE),
        outputs=('pairs:NB38_ask?', 'work:preference/ask_feedback_pairs.jsonl?')),
    # Preference pairs for the student (GitLab #799, #927). Rewritten whole
    # on every run; the schema is in scripts/35_preference_pairs.py and the
    # paths in lib/paths.py (PREFERENCE_DIR). Its sources are every earlier
    # pair, the curated material, and the Examples run against expected.txt.
    '35_preference_pairs': _io(
        inputs=('train:data/corpus/material/curated.jsonl', _EXAMPLES,
                'pairs:<', *_GATE),
        outputs=('work:preference/semantic_pairs.jsonl',
                 'work:preference/repair_pairs.jsonl')),
    '17_dataset_assembly': _io(
        inputs=('work:04_validated/valid_samples.jsonl',
                'work:04_validated/all_samples.jsonl', 'pairs:*', _KB,
                'train:data/eval', 'train:data/served', *_CATALOGS),
        # valid.jsonl is the student's validation set (GitLab #923); every row
        # is rendered from data/served (#919).
        outputs=('work:05_dataset/train.jsonl', 'work:05_dataset/valid.jsonl',
                 'work:05_dataset/test.jsonl', 'work:05_dataset/stats.json',
                 'work:05_dataset/mlx/train.jsonl')),
    '18_finetune': _io(
        inputs=('work:05_dataset', 'aro'),
        outputs=('models:finetune',)),
    '19_preference_sft': _io(
        inputs=('models:finetune', 'work:05_dataset',
                'work:04_validated/rejects_for_dpo.jsonl', 'work:dpo', 'aro'),
        outputs=('models:dpo',)),
    '20_evaluation': _io(
        inputs=('models:finetune', 'work:05_dataset', 'aro'),
        outputs=('work:07_eval',)),
    '21_iterative_loop': _io(
        inputs=('models:finetune', 'models:dpo', 'work:05_dataset', 'aro'),
        outputs=('models:iterative', 'work:rounds')),
    # One mixture SFT (GitLab #923): the corpus, the teacher's rows and the
    # three former booster corpora, rendered as served (#919); then the
    # optional preference pass, when work:preference holds pairs (#927).
    '22_distillation': _io(
        inputs=('work:05_dataset/train.jsonl', 'work:05_dataset/valid.jsonl',
                'work:05_dataset/test.jsonl',
                'pairs:*', 'models:finetune', 'models:dpo', 'models:iterative',
                'work:rounds', 'train:data/corpus/material',
                'train:data/corpus/eval_derived', 'train:data/served',
                'work:preference', 'aro'),
        outputs=('work:06_distill/teacher_outputs.jsonl',
                 'work:06_distill/mixture_report.json',
                 'models:distill/student/meta.json',
                 'models:distill/student/fused/config.json'),
        resume=('work:06_distill/teacher_outputs.jsonl',)),
    '23_material_finetune': _io(
        inputs=('models:distill/student/fused', 'train:data/corpus/material',
                'train:data/served', 'aro'),
        outputs=('models:material/fused/config.json?',)),
    '24_thinking_finetune': _io(
        inputs=('models:material/fused', 'models:distill/student/fused',
                'train:data/corpus/eval_derived', 'train:data/served', 'aro'),
        outputs=('models:thinking/fused/config.json?',)),
    '25_conversation_finetune': _io(
        inputs=('models:thinking/fused', 'models:material/fused',
                'models:distill/student/fused', 'train:data/corpus/eval_derived',
                'train:data/served', 'aro'),
        outputs=('models:conversation/fused/config.json?',)),
    '27_package': _io(
        inputs=('models:conversation/fused', 'models:thinking/fused',
                'models:material/fused', 'models:distill/student/fused',
                'models:dpo', 'models:iterative', 'models:finetune',
                'work:rounds', 'work:05_dataset/stats.json', _KB, 'pairs:*',
                'train:data/eval/eval_prompts.json', 'aro',
                # the functional benchmark the gate grades (GitLab #932)
                'train:data/eval/functional',
                # DWQ calibrates on these rows when RELEASE_QUANT asks for it
                'work:05_dataset/valid.jsonl',
                # which suite, which format, whether the served path or the
                # GGUF step runs (GitLab #931, #938, #940)
                'env:ARO_GATE_SUITE', 'env:ARO_RELEASE_QUANT',
                'env:ARO_SERVED_EVAL_MODE', 'env:ARO_SKIP_GGUF'),
        outputs=('release:aro-coder-6bit', 'release:release_state.json',
                 'release:aro-coder-gguf?')),
    # Validates what is on the Hub, which another machine may have replaced
    # since; a cached result would vouch for a model it never downloaded.
    '26_post_release_validation': _io(
        inputs=('release:aro-coder-6bit', 'aro', 'train:data/eval/functional'),
        outputs=('release:eval/last-run.json',),
        cacheable=False,
        uncacheable_reason='validates the published model, which can change remotely'),
}


def roots_from_paths(paths_module=None, config_module=None, aro_bin=None):
    """The directories specs resolve against, from lib/paths.py (+ config)."""
    if paths_module is None:
        import paths as paths_module
    roots = {
        'repo': paths_module.REPO_ROOT,
        'train': paths_module.TRAIN_ROOT,
        'work': paths_module.WORK_DIR,
        'models': paths_module.MODELS_DIR,
        'release': paths_module.RELEASE_DIR,
        'pairs_file': paths_module.WORK_DIR / '02_knowledge' / 'knowledge_pairs.jsonl',
    }
    app = getattr(config_module, 'ARO_APPLICATION_ROOT', None)
    if app is not None:
        roots['app'] = Path(app)
    if aro_bin:
        roots['aro_bin'] = Path(aro_bin)
    return roots


def resolve_spec(spec, roots):
    """(kind, target) for a spec: ('path', Path) | ('pairs', tag) | …"""
    if spec == 'aro':
        return 'aro', roots.get('aro_bin')
    if spec.startswith('pairs:'):
        return 'pairs', spec[6:]
    if spec.startswith('env:'):
        return 'env', spec[4:]
    if spec.startswith('git:'):
        root, _, rel = spec[4:].partition(':')
        return 'git', (roots.get(root), rel)
    if spec == 'app:' or spec.startswith('app:'):
        base = roots.get('app')
        rel = spec[4:]
        return 'path', (Path(base) / rel if rel else Path(base)) if base else None
    prefix, sep, rel = spec.partition(':')
    if not sep or prefix not in roots:
        raise ValueError(f'unknown stage I/O spec: {spec!r}')
    return 'path', Path(roots[prefix]) / rel


def _git_log(repo, pathspecs):
    try:
        r = subprocess.run(['git', '-C', str(repo), 'log', '--format=%H', '--',
                            *pathspecs], capture_output=True, text=True,
                           timeout=60)
    except (OSError, subprocess.SubprocessError):
        return 'unavailable'
    return r.stdout if r.returncode == 0 else 'unavailable'


def git_digest(root, rel):
    """The commits touching `rel` in `root`, or in every repository under it."""
    if root is None or not Path(root).exists():
        return 'missing'
    root = Path(root)
    pathspecs = [p for p in rel.split(',') if p] or ['.']
    repos = [root] if (root / '.git').exists() else sorted(
        d for d in root.iterdir() if d.is_dir() and (d / '.git').exists())
    h = hashlib.sha256()
    for repo in repos:
        h.update(f'{repo.name}\0{_git_log(repo, pathspecs)}\n'.encode())
    return h.hexdigest()


def aro_identity(aro_bin, memo):
    """The binary's content digest: a worktree build reports version 'dev'
    whatever its grammar, so the version string cannot be trusted alone."""
    if not aro_bin or not Path(aro_bin).exists():
        return 'unavailable'
    return memo.file(Path(aro_bin))


def digest_spec(spec, roots, memo, *, earlier_tags=(), aro_digest=None):
    import os
    import stage_runner
    kind, target = resolve_spec(spec, roots)
    if kind == 'aro':
        return aro_digest if aro_digest is not None else aro_identity(target, memo)
    if kind == 'pairs':
        tags = '*' if target == '*' else (tuple(earlier_tags) if target == '<'
                                          else (target,))
        return stage_runner.pairs_digest(roots['pairs_file'], tags)
    if kind == 'env':
        return str(os.environ.get(target))
    if kind == 'git':
        return git_digest(*target)
    if target is None:
        return 'missing'
    return stage_runner.digest_path(target, memo)


def drop_resume_files(io, roots):
    """Delete a stage's resume files; returns the paths removed."""
    import shutil
    removed = []
    for spec in io.resume:
        kind, target = resolve_spec(spec, roots)
        if kind != 'path' or target is None or not target.exists():
            continue
        if target.is_dir():
            shutil.rmtree(target)
        else:
            target.unlink()
        removed.append(target)
    return removed


def earlier_pair_tags(order, name):
    """Tags written by every stage before `name` in run order `order`."""
    tags = []
    for stage in order:
        if stage == name:
            break
        io = STAGES.get(stage)
        if io:
            tags.extend(io.pair_tags)
    return tuple(tags)
