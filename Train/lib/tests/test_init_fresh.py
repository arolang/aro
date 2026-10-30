"""01_init: --fresh is fresh, a cached rerun wipes nothing.

Before, 01 cleared the main stage directories but not the files stages resume
from — 04b_actions/actions_pairs.jsonl, 05_exec_pairs/exec_pairs.jsonl,
comment_pairs.jsonl, 12_function_calling/ — so a "fresh" run quietly
continued 08, 09 and 14 from the last run's items. And with the meta
pipeline's stage cache, a 01 that wipes everything turns "01 changed" into
"every stage reruns". The clear cell is executed here against a temporary
tree, the way the notebook runs it.
"""
import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent))

import config  # noqa: E402

NB = Path(__file__).resolve().parents[2] / 'notebooks' / '01_init.ipynb'


def cells():
    nb = json.loads(NB.read_text())
    return {c.get('id'): ''.join(c['source']) for c in nb['cells']}


class TestStageDirs(unittest.TestCase):
    def test_every_resume_file_is_cleared_on_fresh(self):
        preview = cells()['01_init_preview']
        for name in ('04b_actions', '05_exec_pairs', '12_function_calling',
                     '32_notebooks', 'warm_start_sft', 'comment_pairs.jsonl',
                     'generation_failures.jsonl', 'GEN_TODO.md',
                     'FIX_PAIRS_DIR', 'GIT_PAIRS_DIR'):
            self.assertIn(name, preview, f'01 does not clear {name}')

    def test_git_pairs_dir_is_created_before_it_is_written(self):
        git = cells()['8xmxtu05ndv']
        self.assertLess(git.index('GIT_PAIRS_DIR.mkdir'),
                        git.index("open('w')"))

    def test_files_count_for_the_fresh_guard(self):
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp) / 'comment_pairs.jsonl'
            f.write_text('{}\n')
            self.assertEqual(config._files_in(f), 1)


class TestClearCell(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.dir_ = self.root / '04b_actions'
        self.dir_.mkdir()
        (self.dir_ / 'actions_pairs.jsonl').write_text('{}\n')
        self.file_ = self.root / 'comment_pairs.jsonl'
        self.file_.write_text('{}\n')
        self.state = self.root / '.stage_state'
        self.state.mkdir()
        (self.state / '08_actions_training.json').write_text('{}')

    def tearDown(self):
        self._tmp.cleanup()

    def run_cell(self, resume, fresh):
        ns = {
            'STAGE_DIRS': [(self.dir_, 'dir'), (self.file_, 'file')],
            'RESUME_MODE': resume, 'Path': Path, 'shutil': shutil,
            'DATA_ROOT': self.root, 'ADAPTER_DIR': self.root / 'adapters',
            'assert_fresh_allowed':
                lambda dirs: config.assert_fresh_allowed(dirs, fresh=fresh),
        }
        exec(cells()['01_init_clear'], ns)
        return ns

    def test_fresh_wipes_dirs_files_and_records(self):
        self.run_cell(resume=False, fresh=True)
        self.assertTrue(self.dir_.is_dir())
        self.assertEqual(list(self.dir_.iterdir()), [])
        self.assertFalse(self.file_.exists())
        self.assertEqual(list(self.state.glob('*.json')), [])

    def test_resume_mode_wipes_nothing(self):
        self.run_cell(resume=True, fresh=False)
        self.assertTrue((self.dir_ / 'actions_pairs.jsonl').exists())
        self.assertTrue(self.file_.exists())
        self.assertTrue((self.state / '08_actions_training.json').exists())

    def test_without_cache_or_fresh_the_guard_still_refuses(self):
        with self.assertRaises(config.NotAFreshRun):
            self.run_cell(resume=False, fresh=False)

    def test_resume_mode_is_off_when_fresh_is_asked_for(self):
        preview = cells()['01_init_preview']
        self.assertIn("os.environ.get('ARO_TRAIN_STAGE_CACHE') == '1'", preview)
        self.assertIn('not fresh_requested()', preview)


if __name__ == '__main__':
    unittest.main()
