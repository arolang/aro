"""The proxy-model loop for data ablations (GitLab #945).

Training and scoring are replaced by stand-ins, so what is asserted is the
part that decides whether two proxy numbers can be compared at all: the same
draw from the same rows, fixed hyper-parameters with a hash, the result
recorded next to the dataset hash, and the training.sh entry point.
"""
import json
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

TRAIN = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(TRAIN / 'scripts'))

import proxy_ablation as pa  # noqa: E402


def rows(n, start=0):
    return [{'instruction': f'task {i}', 'output': f'```aro\nLog {i}.\n```'}
            for i in range(start, start + n)]


class TestSampling(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def write(self, name, data):
        d = self.dir / name
        d.mkdir()
        with open(d / 'train.jsonl', 'w') as fh:
            fh.write(json.dumps({'_metadata': {'artifact': 'x'}}) + '\n')
            for r in data:
                fh.write(json.dumps(r) + '\n')
        return d

    def hp(self, **kw):
        hp = dict(pa.PROXY_HP, sample=50, valid=10)
        hp.update(kw)
        return hp

    def test_pairs_become_chat_rows_and_the_header_is_skipped(self):
        train, valid, _ = pa.sample_rows(self.write('a', rows(40)), self.hp())
        self.assertTrue(all('messages' in r for r in train + valid))
        self.assertEqual(len(train) + len(valid), 40)

    def test_the_draw_is_deterministic(self):
        d = self.write('a', rows(200))
        self.assertEqual(pa.sample_rows(d, self.hp()), pa.sample_rows(d, self.hp()))

    def test_a_variant_that_drops_rows_keeps_the_rest_of_the_draw(self):
        # The difference between two proxy runs must be the data change.
        base, _v, _ = pa.sample_rows(self.write('base', rows(300)),
                                     self.hp(valid=0))
        variant, _v2, _ = pa.sample_rows(self.write('variant', rows(300)[10:]),
                                         self.hp(valid=0))
        dropped = {json.dumps(pa.to_mlx(r), sort_keys=True) for r in rows(10)}
        kept = [json.dumps(r, sort_keys=True) for r in base
                if json.dumps(r, sort_keys=True) not in dropped]
        variant_set = {json.dumps(r, sort_keys=True) for r in variant}
        self.assertTrue(set(kept) <= variant_set)

    def test_the_system_prompt_is_served_as_trained(self):
        data = [{'messages': [{'role': 'system', 'content': 'SYS'},
                              {'role': 'user', 'content': 'q'},
                              {'role': 'assistant', 'content': 'a'}]}] * 3
        _t, _v, system = pa.sample_rows(self.write('a', data), self.hp())
        self.assertEqual(system, 'SYS')


class TestRun(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        self.data = root / 'data'
        self.data.mkdir()
        with open(self.data / 'train.jsonl', 'w') as fh:
            for r in rows(30):
                fh.write(json.dumps(r) + '\n')
        self.db = root / 'exp.db'
        self.args = SimpleNamespace(
            data=self.data, label='unit', model='org/tiny', tasks=None, limit=2,
            sample=None, iters=None, seed=None, baseline=True,
            workdir=root / 'work', dry_run=False)
        self.trained = []

    def tearDown(self):
        self._tmp.cleanup()

    def fake_train(self, model, data_dir, adapter, hp):
        self.trained.append((model, data_dir))
        adapter.mkdir(parents=True)
        (adapter / 'adapters.safetensors').write_bytes(b'x')

    def fake_score(self, model, adapter, system, hp, tasks, label='proxy'):
        rate = 0.5 if adapter else 0.25
        return {'pass_rate': {'rate': rate, 'n': len(tasks)}}, []

    def run_once(self):
        return pa.run(self.args, train_fn=self.fake_train,
                      score_fn=self.fake_score, db_path=self.db)

    def test_records_the_result_next_to_the_dataset_hash(self):
        result = self.run_once()
        self.assertEqual(result['metrics']['delta_vs_base'], 0.25)
        row = sqlite3.connect(self.db).execute(
            "select config, metrics, artifacts from runs where notebook='proxy'").fetchone()
        config, metrics, artifacts = (json.loads(x) for x in row)
        self.assertEqual(config['hp_hash'], pa.hp_hash(result['plan']['hp']))
        self.assertEqual(artifacts['dataset_hash'], result['plan']['dataset_hash'])
        self.assertEqual(metrics['pass_rate'], 0.5)

    def test_an_unchanged_variant_is_not_retrained(self):
        self.run_once()
        self.run_once()
        self.assertEqual(len(self.trained), 1)

    def test_dry_run_trains_nothing_and_records_nothing(self):
        self.args.dry_run = True
        out = self.run_once()
        self.assertIn('plan', out)
        self.assertEqual(self.trained, [])
        self.assertFalse(self.db.exists() and sqlite3.connect(self.db).execute(
            "select count(*) from sqlite_master where name='runs'").fetchone()[0]
            and sqlite3.connect(self.db).execute(
                "select count(*) from runs where notebook='proxy'").fetchone()[0])

    def test_hyper_parameters_are_fixed_in_the_script(self):
        cmd = pa.train_command('m', 'd', 'a', pa.PROXY_HP, python='py')
        self.assertIn('--mask-prompt', cmd)
        self.assertEqual(cmd[cmd.index('--iters') + 1], str(pa.PROXY_HP['iters']))
        self.assertNotIn('HPARAMS', (TRAIN / 'scripts' / 'proxy_ablation.py').read_text()
                         .split('"""', 2)[2])

    def test_window_holds_a_served_row(self):
        # GitLab #946: at 2048 the proxy truncated every served agent row
        # (~5-7k tokens) that the real stage trains on whole.
        from seq_length import SERVED_CONTEXT_WINDOW
        self.assertEqual(pa.PROXY_HP['max_seq_length'], SERVED_CONTEXT_WINDOW)
        cmd = pa.train_command('m', 'd', 'a', pa.PROXY_HP, python='py')
        self.assertEqual(cmd[cmd.index('--max-seq-length') + 1], str(SERVED_CONTEXT_WINDOW))


class TestEntryPoint(unittest.TestCase):
    def test_training_sh_has_proxy(self):
        sh = (TRAIN / 'training.sh').read_text()
        self.assertIn('    --proxy)', sh)
        self.assertIn('proxy_ablation.py', sh)
        # The proxy must not wait for the 60 GB teacher prefetch.
        self.assertLess(sh.index('proxy_ablation.py" ${EXTRA_ARGS'),
                        sh.index('==> model prefetch'))


if __name__ == '__main__':
    unittest.main()
