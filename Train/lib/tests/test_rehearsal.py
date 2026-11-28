"""`training.sh --rehearse`: tiny models, capped work, its own tree, no uploads."""

import importlib
import json
import os
import subprocess
import sys
import importlib.util
import unittest
from pathlib import Path

LIB = Path(__file__).resolve().parents[1]
TRAIN = LIB.parent


def _fresh_import(env):
    """paths/config as a separate interpreter sees them under `env`."""
    code = ('import json, paths, config, student_training, gen_cache, experiment_db;'
            'print(json.dumps({"out": str(paths.OUTPUT_DIR), "db": str(paths.EXPERIMENTS_DB),'
            '"exp_db": str(experiment_db.DEFAULT_DB_PATH), "charts": str(paths.charts_dir()),'
            '"stage_logs": str(paths.STAGE_LOGS_DIR),'
            '"runs": str(paths.RUN_ARCHIVE_ROOT), "base": config.BASE_MODEL_ID,'
            '"student": config.STUDENT_MODEL_ID, "publish": config.PUBLISH_ALLOWED,'
            '"tok": paths.rehearsal_tokens(4096), "iters": paths.rehearsal_iters(3000),'
            '"cfg": student_training.train_config(config.hparams("student"), 3000,'
            'lr_warmup=100)["lr_schedule"]}))')
    full = dict(os.environ, PYTHONPATH=f'{LIB}:{TRAIN / "scripts"}', **env)
    full.pop('ARO_TRAIN_STUDENT_MODEL_ID', None)
    full.pop('ARO_TRAIN_DB', None)
    out = subprocess.run([sys.executable, '-c', code], env=full, capture_output=True,
                         text=True, check=True)
    return json.loads(out.stdout.strip().splitlines()[-1])


class TestRehearsal(unittest.TestCase):

    def test_rehearsal_is_isolated_tiny_and_unpublished(self):
        r = _fresh_import({'ARO_TRAIN_REHEARSAL': '1'})
        self.assertTrue(r['out'].endswith('output/rehearsal'))
        self.assertTrue(r['db'].startswith(r['out']))
        self.assertEqual(r['exp_db'], r['db'], 'experiment_db writes where paths says')
        self.assertTrue(r['charts'].startswith(r['out']))
        self.assertTrue(r['stage_logs'].startswith(r['out']))
        self.assertTrue(r['runs'].startswith(r['out']), 'never the committed logs/runs')
        self.assertEqual(r['base'], 'mlx-community/Qwen2.5-Coder-0.5B-Instruct-bf16')
        self.assertEqual(r['student'], 'mlx-community/Qwen3-0.6B-bf16')
        self.assertFalse(r['publish'])
        self.assertEqual(r['tok'], 384)
        self.assertEqual(r['iters'], 40)
        # warmup + decay = the capped run, not the 3000 asked for
        self.assertEqual(r['cfg']['warmup'] + r['cfg']['arguments'][1], 40)

    def test_a_real_run_is_untouched(self):
        r = _fresh_import({'ARO_TRAIN_REHEARSAL': ''})
        self.assertTrue(r['out'].endswith('Train/output'))
        self.assertTrue(r['stage_logs'].endswith('Train/logs/stages'))
        self.assertIn('30B', r['base'])
        self.assertTrue(r['publish'])
        self.assertEqual((r['tok'], r['iters']), (4096, 3000))

    def test_no_notebook_builds_its_own_charts_dir(self):
        # A hand-built Train/logs/charts path ignores the rehearsal redirect.
        for nb in sorted((TRAIN / 'notebooks').glob('*.ipynb')):
            src = '\n'.join(''.join(c['source']) for c in json.loads(nb.read_text())['cells'])
            with self.subTest(notebook=nb.name):
                self.assertNotIn("'logs' / 'charts'", src)
                self.assertNotIn("LOGS_DIR / 'charts'", src)

    @unittest.skipUnless(importlib.util.find_spec('matplotlib') is not None,

                         'matplotlib is not installed (train:unit installs only pytest and PyYAML)')

    def test_training_report_reads_the_run_it_reports_on(self):
        code = ('import sys; sys.argv=["x"]; import generate_training_report as g, paths;'
                'print(g.RUN_ROOT == paths.CHARTS_DIR, g.REPORT_DIR == paths.REPORTS_DIR,'
                'str(g.RUN_ROOT))')
        env = dict(os.environ, PYTHONPATH=f'{LIB}:{TRAIN / "scripts"}', ARO_TRAIN_REHEARSAL='1')
        out = subprocess.run([sys.executable, '-c', code], env=env, capture_output=True,
                             text=True, check=True).stdout.split()
        self.assertEqual(out[:2], ['True', 'True'])
        self.assertIn('output/rehearsal', out[2])
        chart_names = (TRAIN / 'scripts' / 'generate_training_report.py').read_text()
        self.assertIn('"26_post_release_validation"', chart_names)

    def test_nb27_gates_report_instead_of_refusing(self):
        nb = json.loads((TRAIN / 'notebooks' / '27_package.ipynb').read_text())
        src = '\n'.join(''.join(c['source']) for c in nb['cells'])
        self.assertEqual(src.count("if not __import__('paths').REHEARSAL:\n"), 2)
        self.assertIn("Rehearsal: comparing with the base model", src)

    def test_nb27_and_nb26_honour_it(self):
        def src(name):
            nb = json.loads((TRAIN / 'notebooks' / name).read_text())
            return '\n'.join(''.join(c['source']) for c in nb['cells'])
        self.assertIn('if _hf_ok and not PUBLISH_ALLOWED:', src('27_package.ipynb'))
        self.assertIn('raise StageSkipped(', src('26_post_release_validation.ipynb'))

    def test_training_sh_flag(self):
        sh = (TRAIN / 'training.sh').read_text()
        self.assertIn('export ARO_TRAIN_REHEARSAL=1 ARO_TRAIN_FRESH=1 ARO_GATE_SUITE=core', sh)


class TestStageSkipped(unittest.TestCase):

    def test_nb_exec_reports_a_skip_as_success(self):
        src = (LIB / 'nb_exec.py').read_text()
        self.assertIn("== 'StageSkipped'", src)
        self.assertIn('SKIPPED:', src)


if __name__ == '__main__':
    unittest.main()
