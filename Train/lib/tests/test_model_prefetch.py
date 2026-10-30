"""model_prefetch fetches every model a default run loads (audit B19).

Only config.MODEL_ID was fetched, so the student base NB22 trains was
downloaded inside the stage, under the stall watchdog, a day into the run.
"""
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts'))

import model_prefetch as mp  # noqa: E402


class TestModelsToPrefetch(unittest.TestCase):
    def cfg(self, **kw):
        base = dict(MODEL_ID='org/teacher', STUDENT_MODEL_ID='org/student')
        base.update(kw)
        return SimpleNamespace(**base)

    def test_teacher_and_student(self):
        self.assertEqual(mp.models_to_prefetch(self.cfg(), env={}),
                         ['org/teacher', 'org/student'])

    def test_extra_and_duplicates(self):
        env = {'ARO_TRAIN_PREFETCH_EXTRA': 'org/eval-4bit, org/teacher,'}
        self.assertEqual(mp.models_to_prefetch(self.cfg(), env=env),
                         ['org/teacher', 'org/student', 'org/eval-4bit'])

    def test_a_local_directory_is_not_fetched(self):
        cfg = self.cfg(STUDENT_MODEL_ID=str(Path(__file__).parent))
        self.assertEqual(mp.models_to_prefetch(cfg, env={}), ['org/teacher'])

    def test_main_fails_when_any_download_fails(self):
        with mock.patch.object(mp, 'models_to_prefetch', return_value=['a', 'b']), \
             mock.patch.object(mp, 'prefetch', side_effect=[True, False]) as pf:
            self.assertEqual(mp.main(), 1)
            self.assertEqual(pf.call_count, 2)   # one failure does not stop the rest


if __name__ == '__main__':
    unittest.main()
