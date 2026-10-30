"""The resume loop: a stage that succeeded and has not changed is skipped.

stage_runner records a fingerprint of each successful stage under
output/work/.stage_state/<stage>.json and stage_graph.py declares what every
stage reads and writes. These tests build a miniature pipeline in a temporary
directory — a config.py, a helper module, two fake stages — and drive the same
functions the meta notebook calls, so "what makes a stage rerun" is asserted
without a kernel, a model or a GPU.
"""
import json
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent))

import stage_graph as sg  # noqa: E402
import stage_runner as sr  # noqa: E402

TRAIN = Path(__file__).resolve().parents[2]
META = TRAIN / 'notebooks' / '00_META_PIPELINE.ipynb'

CONFIG = '''\
import os
from pathlib import Path
MODEL_ID = os.environ.get('ARO_FAKE_MODEL', 'org/model-a')
HPARAMS = {'lr': 1e-5}
def hparams(stage):
    return HPARAMS[stage]
FOO = 3
def foo_twice():
    return FOO * 2
'''


def notebook(code):
    return json.dumps({'cells': [
        {'cell_type': 'markdown', 'source': ['# fake stage\n']},
        {'cell_type': 'code', 'source': code.splitlines(keepends=True),
         'outputs': []}]})


class FakePipeline(unittest.TestCase):
    """A two-stage pipeline: `gen` writes pair rows, `use` reads a file."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        self.lib = root / 'lib'
        self.nbs = root / 'notebooks'
        self.work = root / 'work'
        self.repo = root / 'repo'
        for d in (self.lib, self.nbs, self.work / '02_knowledge', self.repo):
            d.mkdir(parents=True)
        (self.lib / 'config.py').write_text(CONFIG)
        (self.lib / 'helper.py').write_text('def help():\n    return 1\n')
        (self.repo / 'Book').mkdir()
        (self.repo / 'Book' / 'ch1.md').write_text('chapter one')
        self.pairs = self.work / '02_knowledge' / 'knowledge_pairs.jsonl'
        self.stage = self.nbs / 'use.ipynb'
        self.stage.write_text(notebook(
            '%pip install -q nothing\n'
            'from config import *\n'
            'import helper\n'
            'print(foo_twice(), MODEL_ID)\n'))
        self.roots = {'repo': self.repo, 'train': root, 'work': self.work,
                      'models': root / 'models', 'release': root / 'release',
                      'pairs_file': self.pairs}
        self.io = sg.StageIO(inputs=('repo:Book', 'pairs:<'),
                             outputs=('work:out.txt',))
        self.state = sr.state_dir(self.work)
        self.memo = sr.DigestMemo(self.state / 'digests.json')
        sr._config_index_memo.clear()
        sr._pairs_memo.clear()
        import importlib.util
        spec = importlib.util.spec_from_file_location('fake_config',
                                                      self.lib / 'config.py')
        self.config = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.config)

    def tearDown(self):
        self._tmp.cleanup()

    # helpers
    def fingerprint(self, env=None, io=None, tags=('A',)):
        return sr.stage_fingerprint(
            self.stage, io or self.io, self.roots, self.memo,
            module_dirs=[self.lib], env=env or {}, config_module=self.config,
            earlier_tags=tags, aro_digest='aro-1')

    def succeed(self, env=None, io=None, tags=('A',)):
        """Run the fake stage: write its output, record success."""
        comps = self.fingerprint(env, io, tags)
        (self.work / 'out.txt').write_text('done')
        sr.record_success('use', comps, io or self.io, self.roots, self.memo,
                          self.state, earlier_tags=tags, aro_digest='aro-1')

    def decide(self, env=None, io=None, tags=('A',), **kw):
        comps = self.fingerprint(env, io, tags)
        return sr.cache_decision('use', comps, io or self.io, self.roots,
                                 self.state, **kw)

    def write_pairs(self, rows):
        self.pairs.write_text('\n'.join(json.dumps(r) for r in rows) + '\n')
        sr._pairs_memo.clear()

    def touch_later(self, path, text):
        path.write_text(text)
        st = path.stat()
        os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns + 10_000_000))


class TestCachedWhenNothingChanged(FakePipeline):
    def test_first_run_has_no_record(self):
        self.assertEqual(self.decide()[0], 'run')
        self.assertIn('no completion record', self.decide()[1])

    def test_a_second_run_is_cached(self):
        self.succeed()
        decision, reason = self.decide()
        self.assertEqual(decision, 'cached', reason)

    def test_the_record_is_only_written_by_record_success(self):
        self.fingerprint()
        self.assertFalse((self.state / 'use.json').exists())

    def test_a_touched_but_identical_input_stays_cached(self):
        # A checkout rewrites mtimes; content decides.
        self.succeed()
        self.touch_later(self.repo / 'Book' / 'ch1.md', 'chapter one')
        self.assertEqual(self.decide()[0], 'cached')

    def test_an_unused_config_change_stays_cached(self):
        # HPARAMS moving must not rerun a stage that never reads it.
        self.succeed()
        (self.lib / 'config.py').write_text(
            CONFIG.replace("{'lr': 1e-5}", "{'lr': 2e-5}"))
        self.assertEqual(self.decide()[0], 'cached')

    def test_magics_and_saved_outputs_do_not_matter(self):
        self.succeed()
        nb = json.loads(self.stage.read_text())
        nb['cells'][1]['outputs'] = [{'output_type': 'stream', 'text': 'x'}]
        nb['cells'][0]['source'] = ['# a different heading\n']
        self.stage.write_text(json.dumps(nb))
        self.assertEqual(self.decide()[0], 'cached')

    def test_volatile_environment_is_ignored(self):
        self.succeed(env={'ARO_TRAIN_SESSION': 'one'})
        self.assertEqual(self.decide(env={'ARO_TRAIN_SESSION': 'two'})[0], 'cached')


class TestRerunWhenSomethingChanged(FakePipeline):
    def setUp(self):
        super().setUp()
        self.succeed()

    def test_stage_code(self):
        self.stage.write_text(notebook('from config import *\nprint(FOO)\n'))
        decision, reason = self.decide()
        self.assertEqual(decision, 'run')
        self.assertIn('code:notebooks/use.ipynb', reason)

    def test_an_imported_lib_module(self):
        (self.lib / 'helper.py').write_text('def help():\n    return 2\n')
        decision, reason = self.decide()
        self.assertEqual(decision, 'run')
        self.assertIn('code:lib/helper.py', reason)

    def test_a_config_name_the_stage_reaches_transitively(self):
        # The stage calls foo_twice(), which reads FOO.
        (self.lib / 'config.py').write_text(CONFIG.replace('FOO = 3', 'FOO = 4'))
        sr._config_index_memo.clear()
        decision, reason = self.decide()
        self.assertEqual(decision, 'run')
        self.assertIn('config', reason)

    def test_a_config_value_resolved_from_the_environment(self):
        # Same source, different model: the value is what changed.
        os.environ['ARO_FAKE_MODEL'] = 'org/model-b'
        try:
            import importlib.util
            spec = importlib.util.spec_from_file_location(
                'fake_config2', self.lib / 'config.py')
            self.config = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(self.config)
        finally:
            del os.environ['ARO_FAKE_MODEL']
        decision, reason = self.decide(env={'ARO_FAKE_MODEL': 'org/model-b'})
        self.assertEqual(decision, 'run')
        self.assertIn('config-values', reason)

    def test_a_limit_run_never_satisfies_a_full_one(self):
        self.assertEqual(self.decide(env={'ARO_TRAIN_LIMIT': '3'})[0], 'run')

    def test_input_content(self):
        self.touch_later(self.repo / 'Book' / 'ch1.md', 'chapter one, revised')
        decision, reason = self.decide()
        self.assertEqual(decision, 'run')
        self.assertIn('in:repo:Book', reason)

    def test_a_new_input_file(self):
        (self.repo / 'Book' / 'ch2.md').write_text('two')
        self.assertEqual(self.decide()[0], 'run')

    def test_output_deleted(self):
        (self.work / 'out.txt').unlink()
        decision, reason = self.decide()
        self.assertEqual(decision, 'run')
        self.assertIn('output missing', reason)

    def test_force(self):
        self.assertEqual(self.decide(force=True), ('run', 'forced (--force)'))

    def test_no_cache(self):
        self.assertEqual(self.decide(enabled=False)[0], 'run')

    def test_aro_rebuilt(self):
        io = sg.StageIO(inputs=('aro',), outputs=('work:out.txt',))
        comps = self.fingerprint(io=io)
        sr.record_success('use', comps, io, self.roots, self.memo, self.state,
                          aro_digest='aro-1')
        comps2 = sr.stage_fingerprint(
            self.stage, io, self.roots, self.memo, module_dirs=[self.lib],
            env={}, config_module=self.config, aro_digest='aro-2')
        decision, reason = sr.cache_decision('use', comps2, io, self.roots,
                                             self.state)
        self.assertEqual(decision, 'run')
        self.assertIn('in:aro', reason)

    def test_uncacheable_stage_always_runs(self):
        io = sg.StageIO(cacheable=False, uncacheable_reason='remote state')
        self.assertEqual(self.decide(io=io), ('run', 'remote state'))


class TestSharedPairsFile(FakePipeline):
    """knowledge_pairs.jsonl is digested per writer tag."""

    ROWS = [
        {'_metadata': {'artifact': 'knowledge_pairs.jsonl'}},
        {'notebook': 'A', 'instruction': 'a1', 'output': 'x',
         'provenance': {'session_id': 's1', 'run_timestamp': 't1', 'notebook': 'A'}},
        {'notebook': 'B', 'instruction': 'b1', 'output': 'y'},
    ]

    def test_upstream_rows_are_an_input(self):
        self.write_pairs(self.ROWS)
        self.succeed(tags=('A',))
        rows = self.ROWS + [{'notebook': 'A', 'instruction': 'a2', 'output': 'z'}]
        self.write_pairs(rows)
        decision, reason = self.decide(tags=('A',))
        self.assertEqual(decision, 'run')
        self.assertIn('in:pairs:<', reason)

    def test_rows_of_later_stages_are_not(self):
        # On a rerun the file also holds what LATER stages wrote; a stage
        # depends only on the tags written before it.
        self.write_pairs(self.ROWS)
        self.succeed(tags=('A',))
        self.write_pairs(self.ROWS + [{'notebook': 'B', 'instruction': 'b2'}])
        self.assertEqual(self.decide(tags=('A',))[0], 'cached')

    def test_session_stamps_are_not_content(self):
        self.write_pairs(self.ROWS)
        self.succeed(tags=('A',))
        rows = json.loads(json.dumps(self.ROWS))
        rows[1]['provenance'].update(session_id='s2', run_timestamp='t2')
        self.write_pairs(rows)
        self.assertEqual(self.decide(tags=('A',))[0], 'cached')

    def test_own_rows_wiped_means_rerun(self):
        # What 01_init --fresh, or a writer cleaning the wrong tag, does.
        io = sg.StageIO(inputs=(), outputs=('pairs:B',))
        self.write_pairs(self.ROWS)
        self.succeed(io=io)
        self.write_pairs(self.ROWS[:2])
        decision, reason = self.decide(io=io)
        self.assertEqual(decision, 'run')
        self.assertIn('pairs:B', reason)

    def test_whole_file_digest_ignores_metadata_header(self):
        self.write_pairs(self.ROWS)
        a = sr.pairs_digest(self.pairs, '*')
        rows = [{'_metadata': {'artifact': 'other', 'num_pairs': 9}}] + self.ROWS[1:]
        self.write_pairs(rows)
        self.assertEqual(sr.pairs_digest(self.pairs, '*'), a)


class TestSelfModifiedInput(FakePipeline):
    def test_a_stage_that_rewrites_its_own_input_stays_cached(self):
        # 07 adds its adapter path to knowledge.json, which it also reads.
        kb = self.work / 'kb.json'
        kb.write_text('{}')
        io = sg.StageIO(inputs=('work:kb.json',), outputs=('work:kb.json',))
        comps = self.fingerprint(io=io)
        self.touch_later(kb, '{"warm_start_adapter": "x"}')
        sr.record_success('use', comps, io, self.roots, self.memo, self.state)
        self.assertEqual(self.decide(io=io)[0], 'cached')


class TestDigests(unittest.TestCase):
    def test_memo_does_not_reread_an_unchanged_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / 'f'
            p.write_text('one')
            memo = sr.DigestMemo(Path(tmp) / 'memo.json')
            first = memo.file(p)
            memo.save()
            memo2 = sr.DigestMemo(Path(tmp) / 'memo.json')
            memo2._read = lambda *_a: self.fail('re-read an unchanged file')
            self.assertEqual(memo2.file(p), first)

    def test_glob_and_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            memo = sr.DigestMemo()
            self.assertEqual(sr.digest_path(Path(tmp) / 'nope', memo), 'missing')
            (Path(tmp) / 'a.aro').write_text('x')
            (Path(tmp) / 'b.txt').write_text('y')
            d1 = sr.digest_path(Path(tmp) / '*.aro', memo)
            (Path(tmp) / 'b.txt').write_text('changed')
            self.assertEqual(sr.digest_path(Path(tmp) / '*.aro', memo), d1)

    def test_config_values_skip_objects_that_render_with_an_address(self):
        # FIXTRAIN_RULES holds compiled regexes; str() of one differs in every
        # process, which made every pair writer look changed on every run.
        import re
        from types import SimpleNamespace
        cfg = SimpleNamespace(RULES=[(re.compile('x'), lambda s: s)],
                              NAMES=('a', 'b'), ROOT=Path('/tmp/r'))
        values = sr.config_values(cfg, {'RULES', 'NAMES', 'ROOT'})
        self.assertNotIn('RULES', values)
        self.assertEqual(values['ROOT'], '/tmp/r')
        self.assertIn('NAMES', values)

    def test_real_config_values_are_stable_across_processes(self):
        import subprocess
        code = ('import json, stage_runner as sr, config; from pathlib import Path;'
                'cl = sr.code_closure(Path("notebooks/10_book_qa_pairs.ipynb"), ["lib", "scripts"]);'
                'print(json.dumps(sr.config_values(config, cl["config_names"]), sort_keys=True))')
        env = dict(os.environ, PYTHONPATH=f'{TRAIN / "lib"}:{TRAIN / "scripts"}')
        outs = [subprocess.run([sys.executable, '-c', code], cwd=TRAIN, env=env,
                               capture_output=True, text=True).stdout.strip().splitlines()[-1]
                for _ in range(2)]
        self.assertEqual(outs[0], outs[1])

    def test_parse_stage_list(self):
        self.assertEqual(sr.parse_stage_list('11, 14b,22_distillation,'),
                         {'11', '14b', '22'})


class TestRealGraph(unittest.TestCase):
    """The table against the stages that are actually on disk."""

    def stage_names(self):
        import re
        nb = json.loads(META.read_text())
        src = next(''.join(c['source']) for c in nb['cells']
                   if 'NOTEBOOKS = [' in ''.join(c['source']))
        return re.findall(r"^\s*\('[^']+',\s*'([^']+)'", src, re.M)

    def stage_file(self, name):
        nb = TRAIN / 'notebooks' / f'{name}.ipynb'
        return nb if nb.exists() else TRAIN / 'scripts' / f'{name}.py'

    def test_every_stage_has_an_entry_and_nothing_else_does(self):
        names = self.stage_names()
        self.assertEqual(sorted(names), sorted(sg.STAGES))

    def test_every_pair_tag_a_stage_writes_is_declared(self):
        import re
        pat = re.compile(r"save_notebook_pairs?\(\s*'([^']+)'")
        for name, io in sg.STAGES.items():
            code = sr.stage_code(self.stage_file(name))
            tags = set(pat.findall(code))
            m = re.search(r"NOTEBOOK_TAG\s*=\s*'([^']+)'", code)
            if m and 'save_notebook_pairs(NOTEBOOK_TAG' in code:
                tags.add(m.group(1))
            self.assertLessEqual(tags, set(io.pair_tags),
                                 f'{name} writes undeclared pair tags')

    def test_every_spec_resolves(self):
        roots = sg.roots_from_paths()
        roots['app'] = Path('/nonexistent')
        for name, io in sg.STAGES.items():
            for spec in io.inputs + io.outputs + io.resume:
                sg.resolve_spec(spec.rstrip('?'), roots)

    def test_pair_tags_are_unique_to_one_stage(self):
        seen = {}
        for name, io in sg.STAGES.items():
            for tag in io.pair_tags:
                self.assertNotIn(tag, seen, f'{tag} declared by {seen.get(tag)} and {name}')
                seen[tag] = name

    def test_earlier_tags_follow_run_order(self):
        order = self.stage_names()
        tags = sg.earlier_pair_tags(order, '10_book_qa_pairs')
        self.assertIn('NB04', tags)          # 06 ran before 10
        self.assertNotIn('NB08', tags)       # 10's own
        self.assertNotIn('NB11', tags)       # 12 runs after

    def test_a_generation_stage_does_not_depend_on_training_hparams(self):
        closure = sr.code_closure(self.stage_file('11_synthetic_data_generation'),
                                  [TRAIN / 'lib', TRAIN / 'scripts'])
        self.assertNotIn('HPARAMS', closure['config_names'])
        self.assertTrue(closure['config_names'], 'config closure came back empty')

    def test_fingerprinting_the_real_pipeline_is_quick(self):
        start = time.time()
        for name in ('06_llm_knowledge_extraction', '17_dataset_assembly'):
            sr.code_closure(self.stage_file(name), [TRAIN / 'lib', TRAIN / 'scripts'])
        self.assertLess(time.time() - start, 30)


class TestWiring(unittest.TestCase):
    def cell(self, cid):
        nb = json.loads(META.read_text())
        return next(''.join(c['source']) for c in nb['cells'] if c.get('id') == cid)

    def test_the_loop_checks_before_running_and_records_after_success(self):
        run = self.cell('meta-run')
        self.assertLess(run.index('check_stage('), run.index('run_notebook('))
        done = run.index("if status == 'done':")
        self.assertGreater(run.index('record_stage('), done)
        self.assertLess(run.index('record_stage('), run.index('else:', done))

    def test_exact_forces_its_stage(self):
        self.assertIn('FORCE |= _matches', self.cell('meta-run'))

    def test_fresh_clears_the_records(self):
        self.assertIn('clear_state', self.cell('meta-runner'))

    def test_training_sh_flags(self):
        sh = (TRAIN / 'training.sh').read_text()
        for flag, env in (('--force', 'ARO_TRAIN_FORCE'),
                          ('--no-cache', 'ARO_TRAIN_NO_CACHE')):
            self.assertIn(f'    {flag})', sh)
            self.assertIn(env, sh)


class TestMetaLoop(unittest.TestCase):
    """The meta notebook's own cells, twice, with every stage stubbed.

    The first pass runs everything that is not default-skipped; the second
    must cache all of it except the stage that is uncacheable by design.
    """

    def run_pass(self, cells, work):
        import paths
        g = {'__name__': '__main__'}
        setup = cells['meta-setup'].replace('specs = _list_kernels()',
                                            "specs = {'fake-kernel': {}}")
        old = {k: getattr(paths, k) for k in ('WORK_DIR', 'MODELS_DIR', 'RELEASE_DIR')}
        paths.WORK_DIR, paths.MODELS_DIR, paths.RELEASE_DIR = (
            work, work / 'models', work / 'release')
        cwd = os.getcwd()
        os.chdir(TRAIN / 'notebooks')
        try:
            exec(compile(setup, 'meta-setup', 'exec'), g)
            for cid in ('meta-helpers', 'meta-runner'):
                exec(compile(cells[cid], cid, 'exec'), g)

            def fake_run(num, name, kernel):
                for spec in sg.STAGES[name].outputs:
                    kind, target = sg.resolve_spec(spec.rstrip('?'), g['_ROOTS'])
                    if kind == 'path' and target is not None and not target.exists():
                        if target.suffix:
                            target.parent.mkdir(parents=True, exist_ok=True)
                            target.write_text('x')
                        else:
                            target.mkdir(parents=True, exist_ok=True)
                            (target / 'f').write_text('x')
                return 'done', None

            g['run_notebook'] = fake_run
            exec(compile(cells['meta-run'], 'meta-run', 'exec'), g)
        finally:
            os.chdir(cwd)
            for k, v in old.items():
                setattr(paths, k, v)
        return {r['name']: r['status'] for r in g['rows']}

    def test_second_pass_is_cached(self):
        nb = json.loads(META.read_text())
        cells = {c.get('id'): ''.join(c['source']) for c in nb['cells']}
        keys = ('KERNEL_NAME', 'ARO_TRAIN_FORCE', 'ARO_TRAIN_NO_CACHE',
                'ARO_TRAIN_EXACT', 'ARO_TRAIN_FROM', 'ARO_TRAIN_SKIP',
                'ARO_TRAIN_FRESH', 'ARO_TRAIN_STAGE_CACHE')
        saved = {k: os.environ.get(k) for k in keys}
        for k in keys:
            os.environ.pop(k, None)
        os.environ['KERNEL_NAME'] = 'fake-kernel'
        try:
            with tempfile.TemporaryDirectory() as tmp:
                first = self.run_pass(cells, Path(tmp))
                second = self.run_pass(cells, Path(tmp))
                os.environ['ARO_TRAIN_FORCE'] = '15'
                forced = self.run_pass(cells, Path(tmp))
        finally:
            for k, v in saved.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
        ran = sorted(n for n, s in first.items() if s == 'done')
        self.assertGreater(len(ran), 15)
        again = sorted(n for n, s in second.items() if s == 'done')
        self.assertEqual(again, ['26_post_release_validation'])
        self.assertEqual(sorted(n for n, s in forced.items() if s == 'done'),
                         ['15_validation', '26_post_release_validation'])


if __name__ == '__main__':
    unittest.main()
