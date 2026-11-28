"""NB27 publishes exactly this build, and NB26 validates only what NB27 published.

Wiring tests over the notebook cells, in the style of the other stage tests:
nothing here talks to the Hub.
"""

import json
import unittest
from pathlib import Path

NB_DIR = Path(__file__).resolve().parents[2] / 'notebooks'


def cells(name):
    nb = json.loads((NB_DIR / name).read_text())
    return [''.join(c['source']) for c in nb['cells']]


def joined(name):
    return '\n'.join(cells(name))


class TestPackagePublish(unittest.TestCase):

    def setUp(self):
        self.src = joined('27_package.ipynb')

    def test_manifest_is_in_the_upload_and_carries_the_version(self):
        push = self.src[self.src.index('def push_to_hf('):]
        self.assertLess(push.index('build_release_manifest()'),
                        push.index('api.upload_folder('),
                        'the manifest must be written before the upload')
        manifest_fn = self.src[self.src.index('def build_release_manifest('):]
        self.assertIn("_m['version'] = RELEASE_VERSION", manifest_fn)

    def test_published_manifest_is_written_only_after_a_verified_push(self):
        push = self.src[self.src.index('def push_to_hf('):]
        self.assertLess(push.index('_verify_push(repo_id)'),
                        push.index("(RELEASE_DIR / 'model_manifest.json').write_text"))
        self.assertIn('model_manifest.local.json', self.src)

    def test_source_model_path_is_not_uploaded(self):
        self.assertIn('ignore_patterns=[".source_model"', self.src)

    def test_no_hard_coded_eval_prompt_path(self):
        self.assertNotIn('/Users/kris/', self.src)
        self.assertIn('EVAL_PROMPTS_PATH = EVAL_PROMPTS_FILE', self.src)

    def test_teacher_push_respects_the_inference_only_flag(self):
        self.assertIn('HF_TEACHER_REPO_ID = TEACHER_MODEL_ID', self.src)
        self.assertIn('if TEACHER_IS_INFERENCE_ONLY:\n    print(\'Teacher is inference-only — no teacher upload.\')',
                      self.src)
        self.assertIn('key=_round_number', self.src)


class TestPostReleaseValidation(unittest.TestCase):

    def test_validates_the_revision_nb27_published(self):
        src = joined('26_post_release_validation.ipynb')
        self.assertIn("_published.get('hub_commit')", src)
        self.assertIn("revision=_published['hub_commit']", src)
        self.assertIn('load_fn(str(SNAPSHOT_PATH))', src)


if __name__ == '__main__':
    unittest.main()
