"""The prompt `aro ask` serves is the prompt the model is trained on (GitLab #920).

There were three: `build_system_prompt()` in training, a pre-#808 file bundled
with the HuggingFace upload, and a hand-written fallback in ContextStore.swift
that users actually got. `test_the_training_prompt_is_the_served_prompt`
compared two Python functions and never what Swift sends.

Now there is one source, the generator. `scripts/sync_served_prompt.py` renders
it into `Sources/AROAsk/TrainedSystemPrompt.swift`; these tests hold that file,
the committed chat rows, the release bundle check and — when a built `aro` is
at hand — the request the CLI would really send, to `build_system_prompt()`.
"""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import config
import release_metadata
import sync_served_prompt as sync

PROMPT = config.build_system_prompt({})
REPO = Path(__file__).resolve().parents[3]


class TestOneSource(unittest.TestCase):

    def test_the_cli_compiles_in_the_training_prompt(self):
        self.assertEqual(sync.embedded_prompt(), PROMPT,
                         'TrainedSystemPrompt.swift is stale: run '
                         'python Train/scripts/sync_served_prompt.py')

    def test_the_swift_file_is_exactly_what_the_generator_writes(self):
        self.assertEqual(sync.main(['--check']), 0)

    def test_the_hash_is_release_metadata_hash(self):
        text = sync.SWIFT_FILE.read_text()
        self.assertIn(f'public static let hash = "{release_metadata.system_prompt_hash(PROMPT)}"', text)
        self.assertEqual(sync.prompt_hash(PROMPT), release_metadata.system_prompt_hash(PROMPT))

    def test_committed_chat_rows_carry_the_prompt(self):
        for path in sync.CORPUS_FILES:
            for line in path.read_text().splitlines():
                for msg in json.loads(line)['messages']:
                    if msg['role'] == 'system':
                        self.assertEqual(msg['content'], PROMPT, path.name)

    def test_the_conversation_generator_has_no_other_prompt(self):
        gen = (REPO / 'Train' / 'data' / 'corpus' / 'eval_derived' / 'generators'
               / 'gen_conversations.py').read_text()
        self.assertIn('build_system_prompt', gen)
        self.assertNotIn('except Exception:\n    SYSTEM', gen)

    def test_a_prompt_that_cannot_be_a_swift_raw_string_is_refused(self):
        with self.assertRaises(ValueError):
            sync.render_swift('ends """# here')


class TestReleaseBundle(unittest.TestCase):
    """What NB27 uploads, and refuses to upload."""

    def test_a_written_bundle_verifies(self):
        with tempfile.TemporaryDirectory() as d:
            manifest = {'system_prompt_hash': release_metadata.system_prompt_hash(PROMPT)}
            release_metadata.write_bundle(d, system_prompt=PROMPT, manifest=manifest)
            self.assertEqual(release_metadata.verify_bundle(d, expected_prompt=PROMPT), [])

    def test_a_hash_mismatch_is_a_problem(self):
        with tempfile.TemporaryDirectory() as d:
            release_metadata.write_bundle(d, system_prompt=PROMPT,
                                          manifest={'system_prompt_hash': 'deadbeefdeadbeef'})
            self.assertTrue(release_metadata.verify_bundle(d))

    def test_a_missing_manifest_is_a_problem(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / release_metadata.PROMPT_FILE).write_text(PROMPT)
            self.assertTrue(release_metadata.verify_bundle(d))

    def test_another_prompt_is_a_problem_even_when_self_consistent(self):
        with tempfile.TemporaryDirectory() as d:
            old = 'the pre-#808 prompt'
            release_metadata.write_bundle(
                d, system_prompt=old,
                manifest={'system_prompt_hash': release_metadata.system_prompt_hash(old)})
            self.assertEqual(release_metadata.verify_bundle(d), [])
            self.assertTrue(release_metadata.verify_bundle(d, expected_prompt=PROMPT))

    def test_nb27_writes_and_verifies_the_bundle_before_and_after_upload(self):
        nb = json.loads((REPO / 'Train' / 'notebooks' / '27_package.ipynb').read_text())
        cell = next(c for c in nb['cells'] if c.get('id') == '14_c07')
        src = ''.join(cell['source'])
        upload = src.index('api.upload_folder(\n        folder_path=str(local_dir)')
        self.assertLess(src.index('_relmeta.write_bundle(local_dir'), upload)
        self.assertLess(src.index('_relmeta.verify_bundle(local_dir'), upload)
        verify = src.index('def _verify_push')
        self.assertIn('verify_bundle(_bundle_dir', src[verify:])


def _built_aro():
    """The aro this checkout built, if any. Never an installed one: that would
    test a release, not these sources."""
    env = os.environ.get('ARO_BIN')
    if env and Path(env).exists():
        return Path(env)
    # The newest of the two builds: a debug binary left by an earlier
    # `swift test` would otherwise answer for sources it was not built from.
    built = [c for c in (REPO / '.build' / 'debug' / 'aro', REPO / '.build' / 'release' / 'aro')
             if c.exists() and os.access(c, os.X_OK)]
    return max(built, key=lambda c: c.stat().st_mtime) if built else None


@unittest.skipIf(_built_aro() is None, 'no aro built in this checkout')
class TestTheBuiltCLI(unittest.TestCase):
    """Run the CLI and compare the request it would send."""

    def test_aro_ask_sends_build_system_prompt(self):
        aro = _built_aro()
        with tempfile.TemporaryDirectory() as cwd, tempfile.TemporaryDirectory() as cache:
            env = {k: v for k, v in os.environ.items() if k != 'ARO_SYSTEM_PROMPT_FILE'}
            # An empty model cache: no bundle, so the built-in prompt is used.
            env['HF_HOME'] = cache
            r = subprocess.run([str(aro), 'ask', '--dump-request', '--no-mcp',
                                'write a feature set that greets a user'],
                               cwd=cwd, env=env, capture_output=True, text=True, timeout=120)
            if r.returncode != 0 and 'dump-request' in (r.stderr + r.stdout):
                self.skipTest(f'{aro} predates --dump-request; rebuild it')
            self.assertEqual(r.returncode, 0, r.stderr)
            request = json.loads(r.stdout)
            self.assertEqual(request['messages'][0]['role'], 'system')
            self.assertEqual(request['messages'][0]['content'], PROMPT)
            self.assertEqual(request['messages'][1]['role'], 'user')


if __name__ == '__main__':
    unittest.main()
