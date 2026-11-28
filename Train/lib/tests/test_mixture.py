"""One mixture SFT on the student instead of the booster fuse chain (GitLab #923)."""

import json
import unittest
from pathlib import Path

import config
import mixture

NB = Path(__file__).resolve().parents[2] / 'notebooks'


def cells(name):
    nb = json.loads((NB / name).read_text())
    return [''.join(c['source']) for c in nb['cells']]


def row(prompt, source='corpus', task='code_generation'):
    return {'messages': [{'role': 'user', 'content': prompt},
                         {'role': 'assistant', 'content': 'a'}],
            'source': source, 'task_type': task}


class TestBuildMixture(unittest.TestCase):
    SPEC = {'material': {'share': 0.10, 'max_repeat': 2},
            'conversation': {'share': 0.10, 'max_repeat': 1}}

    def test_shares_and_tags(self):
        base = [row(f'q{i}') for i in range(80)]
        slices = {'material': [row(f'm{i}') for i in range(50)],
                  'conversation': [row(f'c{i}') for i in range(5)]}
        rows, rep = mixture.build_mixture(base, slices, self.SPEC)
        self.assertEqual(rep['slices']['material']['taken'], 10)    # 0.1 * 80/0.8
        self.assertEqual(rep['slices']['conversation']['taken'], 5)  # capped by max_repeat
        self.assertTrue(rep['slices']['conversation']['capped_by_max_repeat'])
        self.assertEqual(rep['by_source'], {'corpus': 80, 'material': 10, 'conversation': 5})
        self.assertTrue(all('mixture_source' in r for r in rows))

    def test_small_slice_is_repeated_up_to_its_cap(self):
        base = [row(f'q{i}') for i in range(90)]
        rows, rep = mixture.build_mixture(base, {'material': [row('m0'), row('m1')]},
                                          {'material': {'share': 0.1, 'max_repeat': 3}})
        self.assertEqual(rep['slices']['material']['taken'], 6)
        self.assertEqual(rep['slices']['material']['repeats'], 3.0)

    def test_a_slice_row_is_governed_by_one_share_only(self):
        # NB05 already seeded material into the corpus; it must not count twice.
        base = [row('Shared Prompt'), row('q1')]
        rows, rep = mixture.build_mixture(base, {'material': [row('shared  prompt')]},
                                          {'material': {'share': 0.5, 'max_repeat': 1}})
        self.assertEqual(rep['base_rows_kept'], 1)
        self.assertEqual(rep['by_source']['material'], 1)

    def test_strata_are_never_trained(self):
        base = [row('held'), row('q1')]
        rows, _ = mixture.build_mixture(base, {'material': [row('held'), row('m')]},
                                        {'material': {'share': 0.2, 'max_repeat': 1}},
                                        exclude_keys={mixture.prompt_key(row('held'))})
        self.assertNotIn('held', [mixture.prompt_key(r) for r in rows])

    def test_shares_must_leave_room_for_the_corpus(self):
        with self.assertRaises(ValueError):
            mixture.build_mixture([row('q')], {'material': [row('m')]},
                                  {'material': {'share': 1.0}})


class TestStrata(unittest.TestCase):

    def test_split_strata_shrinks_for_a_small_slice(self):
        held, train = mixture.split_strata(
            {'conversation': [row(f'c{i}') for i in range(24)],
             'thinking': [row(f't{i}') for i in range(1000)]},
            {'conversation': 6, 'thinking': 120})
        self.assertEqual(len(held['conversation']), 4)
        self.assertEqual(len(train['conversation']), 20)
        self.assertEqual(len(held['thinking']), 120)

    def test_evaluate_strata(self):
        code = {'messages': [{'role': 'user', 'content': 'x'},
                             {'role': 'assistant', 'content': '```aro\nLog "a" to the <console>.\n```'}]}
        prose = row('why')
        out = mixture.evaluate_strata(
            {'material': [code], 'thinking': [prose]},
            generate=lambda msgs: '```aro\nok\n```' if msgs[-1]['content'] == 'x' else 'short',
            check_code=lambda c: c == 'ok')
        self.assertEqual(out['material'], {'n': 1, 'pass': 1, 'rate': 1.0})
        self.assertEqual(out['thinking']['pass'], 0)


class TestCorpora(unittest.TestCase):

    def test_the_committed_slices_load(self):
        slices = mixture.load_slices()
        self.assertGreater(len(slices['material']), 100)
        self.assertGreater(len(slices['thinking']), 100)
        self.assertGreater(len(slices['conversation']), 0)


class TestConfig(unittest.TestCase):

    def test_spec_is_documented_and_leaves_room(self):
        self.assertEqual(set(config.STUDENT_MIXTURE), set(mixture.SLICES))
        self.assertLess(sum(v['share'] for v in config.STUDENT_MIXTURE.values()), 0.5)
        self.assertEqual(set(config.STUDENT_STRATA_SIZES), set(mixture.SLICES))
        self.assertEqual(config.BOOSTER_STAGES, ('23', '24', '25'))


class TestWiring(unittest.TestCase):

    def test_nb22_trains_one_mixture_and_scores_the_strata(self):
        src = '\n'.join(cells('22_distillation.ipynb'))
        self.assertIn('mixture.build_mixture(', src)
        self.assertIn('curriculum.order_by_curriculum(', src)
        self.assertIn('mixture.evaluate_strata(', src)
        self.assertIn('if BOOSTER_CHAIN:', src)
        self.assertNotIn('random.shuffle(deduped)', src, 'a shuffle undoes the curriculum')

    def test_meta_pipeline_skips_the_chain_unless_asked(self):
        run = [c for c in cells('00_META_PIPELINE.ipynb') if 'ARO_TRAIN_EXACT' in c][0]
        self.assertIn('if not config.BOOSTER_CHAIN:', run)
        self.assertIn('SKIP |= set(config.BOOSTER_STAGES)', run)
        self.assertLess(run.index('config.BOOSTER_STAGES'), run.index("'ARO_TRAIN_FROM'"))

    def test_packaging_prefers_boosters_only_for_a_chain_run(self):
        sel = [c for c in cells('27_package.ipynb') if 'def find_best_fused_model' in c][0]
        self.assertIn("if BOOSTER_CHAIN else ()", sel)
        self.assertIn('for _lbl, _sub in _chain:', sel)


if __name__ == '__main__':
    unittest.main()
