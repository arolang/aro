"""The generation cache (GitLab #943) and batched generation (GitLab #944).

mlx_lm is replaced by a counting stand-in, so "a rerun generates only what
changed" and "a batch hits the same entries a loop would" are asserted
without a model.
"""
import json
import sys
import tempfile
import types
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent))

import gen_cache as gc  # noqa: E402

TRAIN = Path(__file__).resolve().parents[2]


class FakeTokenizer:
    bos_token = None
    eos_token_ids = [0]

    def encode(self, text, add_special_tokens=True):
        return [ord(c) for c in text]

    def decode(self, ids):
        return ''.join(chr(i) for i in ids)


class FakeModel:
    pass


class Fakes(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        gc.set_cache(gc.GenCache(Path(self._tmp.name) / 'g.sqlite'))
        self.calls = []
        counter = {'n': 0}

        def fake_generate(model, tokenizer, prompt, verbose=False, **kw):
            counter['n'] += 1
            self.calls.append((tuple(prompt), kw.get('max_tokens')))
            return f'out{counter["n"]}'

        def fake_make_sampler(**params):
            return lambda logits: logits

        mlx = types.ModuleType('mlx_lm')
        mlx.generate = fake_generate
        su = types.ModuleType('mlx_lm.sample_utils')
        su.make_sampler = fake_make_sampler
        self._saved = {k: sys.modules.get(k) for k in ('mlx_lm', 'mlx_lm.sample_utils')}
        sys.modules['mlx_lm'] = mlx
        sys.modules['mlx_lm.sample_utils'] = su
        self.model = gc.register(FakeModel(), 'org/model@rev1')
        self.tok = FakeTokenizer()
        self.env = dict(gc.os.environ)

    def tearDown(self):
        for k, v in self._saved.items():
            if v is None:
                sys.modules.pop(k, None)
            else:
                sys.modules[k] = v
        gc.os.environ.clear()
        gc.os.environ.update(self.env)
        gc.set_cache(None)
        self._tmp.cleanup()

    def gen(self, prompt, temp=0.0, max_tokens=64, model=None):
        return gc.generate(model or self.model, self.tok, prompt=prompt,
                           max_tokens=max_tokens, verbose=False,
                           sampler=gc.make_sampler(temp=temp))

    def new_process(self):
        """A rerun: same cache file, fresh occurrence counters."""
        gc.set_cache(gc.GenCache(gc.cache().path))


class TestCache(Fakes):
    def test_a_rerun_generates_nothing(self):
        first = [self.gen('a'), self.gen('b')]
        self.new_process()
        self.assertEqual([self.gen('a'), self.gen('b')], first)
        self.assertEqual(len(self.calls), 2)

    def test_only_the_changed_prompt_is_generated(self):
        self.gen('a'); self.gen('b')
        self.new_process()
        self.gen('a'); self.gen('b, revised')
        self.assertEqual(len(self.calls), 3)

    def test_model_sampling_and_length_are_part_of_the_key(self):
        self.gen('a')
        other = gc.register(FakeModel(), 'org/model@rev2')
        self.gen('a', model=other)
        self.gen('a', temp=0.7)
        self.gen('a', max_tokens=65)
        self.assertEqual(len(self.calls), 4)

    def test_a_string_and_its_tokens_share_an_entry(self):
        self.gen('abc')
        self.gen([97, 98, 99])
        self.assertEqual(len(self.calls), 1)

    def test_repeated_sampling_gives_distinct_samples_and_replays_them(self):
        # best-of-N must not get one sample N times.
        first = [self.gen('a', temp=0.8) for _ in range(3)]
        self.assertEqual(len(set(first)), 3)
        self.new_process()
        self.assertEqual([self.gen('a', temp=0.8) for _ in range(3)], first)
        self.assertEqual(len(self.calls), 3)

    def test_greedy_repeats_share_one_entry(self):
        self.gen('a'); self.gen('a')
        self.assertEqual(len(self.calls), 1)

    def test_no_cache_regenerates_and_records(self):
        self.gen('a')
        gc.os.environ['ARO_TRAIN_GEN_CACHE'] = 'off'
        self.new_process()
        self.gen('a')
        self.assertEqual(len(self.calls), 2)
        del gc.os.environ['ARO_TRAIN_GEN_CACHE']
        self.new_process()
        self.assertEqual(self.gen('a'), 'out2')     # the refreshed answer

    def test_an_unregistered_model_is_never_cached(self):
        anon = FakeModel()
        gc.generate(anon, self.tok, prompt='a', max_tokens=4)
        gc.generate(anon, self.tok, prompt='a', max_tokens=4)
        self.assertEqual(len(self.calls), 2)

    def test_unkeyable_options_bypass(self):
        gc.generate(self.model, self.tok, prompt='a', max_tokens=4, prompt_cache=[])
        gc.generate(self.model, self.tok, prompt='a', max_tokens=4, prompt_cache=[])
        self.assertEqual(len(self.calls), 2)

    def test_each_generation_is_committed_immediately(self):
        # A killed stage loses the call it was inside, not the ones before.
        self.gen('a')
        conn = gc.sqlite3.connect(str(gc.cache().path))
        self.assertEqual(conn.execute('select count(*) from gen').fetchone()[0], 1)


class TestBatching(Fakes):
    def runner(self, model, tokenizer, token_lists, max_tokens, sampler, size,
               on_done, heartbeat, total):
        self.batches.append((len(token_lists), size))
        for j, ids in enumerate(token_lists):
            on_done(j, 'B:' + tokenizer.decode(ids))

    def setUp(self):
        super().setUp()
        self.batches = []

    def test_generate_many_returns_in_order_and_batches_only_misses(self):
        self.gen('b')
        texts = gc.generate_many(self.model, self.tok, ['a', 'b', 'c'],
                                 max_tokens=64, sampler=gc.make_sampler(temp=0.0),
                                 batch=8, _batch_runner=self.runner)
        self.assertEqual(texts, ['B:a', 'out1', 'B:c'])
        self.assertEqual(self.batches, [(2, 8)])

    def test_prefetch_then_the_loop_hits(self):
        # The loop's own calls find the batched answers: same logic, same
        # order of side effects, GPU used in batches.
        sampler = gc.make_sampler(temp=0.7)
        n = gc.prefetch(self.model, self.tok, ['a', 'b', 'a'], max_tokens=64,
                        sampler=sampler, batch=4, _batch_runner=self.runner)
        self.assertEqual(n, 3)          # sampled: the repeat is a second sample
        got = [self.gen(p, temp=0.7) for p in ('a', 'b', 'a')]
        self.assertEqual(got, ['B:a', 'B:b', 'B:a'])
        self.assertEqual(self.calls, [])

    def test_prefetch_does_not_consume_occurrences(self):
        sampler = gc.make_sampler(temp=0.7)
        gc.prefetch(self.model, self.tok, ['a'], max_tokens=64, sampler=sampler,
                    batch=4, _batch_runner=self.runner)
        gc.prefetch(self.model, self.tok, ['a'], max_tokens=64, sampler=sampler,
                    batch=4, _batch_runner=self.runner)
        self.assertEqual(self.batches, [(1, 4)])     # second prefetch: all cached

    def test_greedy_duplicates_in_one_batch_are_generated_once(self):
        texts = gc.generate_many(self.model, self.tok, ['a', 'a'], max_tokens=8,
                                 batch=4, _batch_runner=self.runner)
        self.assertEqual(texts, ['B:a', 'B:a'])
        self.assertEqual(self.batches, [(1, 4)])

    def test_batch_one_uses_the_single_stream_path(self):
        texts = gc.generate_many(self.model, self.tok, ['a', 'b'], max_tokens=8,
                                 batch=1, _batch_runner=self.runner)
        self.assertEqual(texts, ['out1', 'out2'])
        self.assertEqual(self.batches, [])

    def test_batch_size_from_env(self):
        self.assertEqual(gc.batch_size({'ARO_TRAIN_GEN_BATCH': '16'}), 16)
        self.assertEqual(gc.batch_size({'ARO_TRAIN_GEN_BATCH': 'x'}), 8)
        self.assertEqual(gc.batch_size({}), 8)


class TestCheckVerdicts(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        gc.set_cache(gc.GenCache(root / 'g.sqlite'))
        self.log = root / 'calls.log'
        self.binary = root / 'fake-aro'
        self.binary.write_text(f'#!/bin/sh\necho "$@" >> {self.log}\n'
                               'grep -q bad "$2/main.aro" && { echo error >&2; exit 1; }\n'
                               'echo ok\n')
        self.binary.chmod(0o755)
        self.app = root / 'app'
        self.app.mkdir()

    def tearDown(self):
        gc.set_cache(None)
        self._tmp.cleanup()

    def check(self, code):
        (self.app / 'main.aro').write_text(code)
        return gc.aro_check_dir(self.app, binary=str(self.binary))

    def spawns(self):
        return len(self.log.read_text().splitlines()) if self.log.exists() else 0

    def test_same_code_is_checked_once(self):
        r1, r2 = self.check('good'), self.check('good')
        self.assertEqual((r1.returncode, r1.stdout), (r2.returncode, r2.stdout))
        self.assertEqual(self.spawns(), 1)

    def test_failures_are_cached_with_their_message(self):
        self.check('bad'); r = self.check('bad')
        self.assertEqual((r.returncode, r.stderr.strip()), (1, 'error'))
        self.assertEqual(self.spawns(), 1)

    def test_new_code_or_a_rebuilt_binary_is_rechecked(self):
        self.check('good'); self.check('good 2')
        self.binary.write_text(self.binary.read_text() + '# rebuilt\n')
        self.check('good')
        self.assertEqual(self.spawns(), 3)


class TestIdentity(unittest.TestCase):
    def test_hf_snapshot_dir_names_its_revision(self):
        with tempfile.TemporaryDirectory() as tmp:
            snap = Path(tmp) / 'models--org--m' / 'snapshots' / 'abc123'
            snap.mkdir(parents=True)
            self.assertEqual(gc.model_identity(snap), 'org/m@abc123')

    def test_adapter_content_is_part_of_the_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            a = Path(tmp) / 'adapter'
            a.mkdir()
            (a / 'adapters.safetensors').write_bytes(b'one')
            first = gc.model_identity('org/m', a)
            (a / 'adapters.safetensors').write_bytes(b'two')
            self.assertNotEqual(gc.model_identity('org/m', a), first)
            self.assertIn('+adapter:', first)


class TestWiring(unittest.TestCase):
    def code(self, name):
        p = TRAIN / 'notebooks' / f'{name}.ipynb'
        if p.exists():
            nb = json.loads(p.read_text())
            return '\n'.join(''.join(c['source']) for c in nb['cells']
                             if c['cell_type'] == 'code')
        return (TRAIN / 'scripts' / f'{name}.py').read_text()

    def test_config_hands_out_the_cached_functions(self):
        src = (TRAIN / 'lib' / 'config.py').read_text()
        self.assertIn('return gen_cache.load, gen_cache.generate, gen_cache.make_sampler', src)

    def test_no_generation_stage_imports_mlx_lm_generate_directly(self):
        # Everything else reaches the model through config.load_model /
        # ensure_mlx_lm, which return gen_cache's functions.
        for name in ('06_llm_knowledge_extraction', '08_actions_training',
                     '09_repl_execution_training', '10_book_qa_pairs',
                     '11_synthetic_data_generation', '12_function_calling',
                     '13_external_repo_training', '14_comment_extraction',
                     '15_validation', '29_multimodel_doc_qa'):
            code = self.code(name)
            self.assertNotRegex(code, r'from mlx_lm import [^\n]*generate',
                                f'{name} bypasses the generation cache')
            self.assertNotIn('from mlx_lm.sample_utils import make_sampler', code, name)

    def test_generation_stages_cache_their_aro_checks(self):
        for name in ('06_llm_knowledge_extraction', '08_actions_training',
                     '09_repl_execution_training', '10_book_qa_pairs',
                     '11_synthetic_data_generation', '15_validation'):
            code = self.code(name)
            self.assertIn('gen_cache.aro_check_dir(', code, name)
            self.assertNotRegex(code, r"subprocess\.run\(\s*\[\s*['\"]?\w*['\"]?,\s*'check'", name)

    def test_nb11_prefetches_its_exploration_in_batches(self):
        self.assertIn('gen_cache.prefetch(', self.code('11_synthetic_data_generation'))

    def test_nb06_batches_its_chapter_phases(self):
        code = self.code('06_llm_knowledge_extraction')
        self.assertEqual(code.count('chat_prefetch(['), 2)
        self.assertIn('messages = _guide_messages(chapter_name, content)', code)
        self.assertIn('messages = _by_example_messages(chapter_name, content)', code)

    def test_every_notebook_cell_still_parses(self):
        import ast
        for nb_path in sorted((TRAIN / 'notebooks').glob('*.ipynb')):
            nb = json.loads(nb_path.read_text())
            for i, cell in enumerate(nb['cells']):
                if cell['cell_type'] != 'code':
                    continue
                lines = [('pass' if l.lstrip().startswith(('%', '!')) else l)
                         for l in ''.join(cell['source']).splitlines()]
                try:
                    ast.parse('\n'.join(lines))
                except SyntaxError as exc:
                    self.fail(f'{nb_path.name} cell {i}: {exc}')

    def test_nb11_runs_under_the_stall_watchdog(self):
        nb = json.loads((TRAIN / 'notebooks' / '00_META_PIPELINE.ipynb').read_text())
        runner = next(''.join(c['source']) for c in nb['cells']
                      if c.get('id') == 'meta-runner')
        self.assertIn('STALL_TIMEOUT_OVERRIDES = {}', runner)


if __name__ == '__main__':
    unittest.main()
