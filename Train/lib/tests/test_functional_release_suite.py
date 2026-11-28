"""The release functional benchmark (GitLab #932).

`data/eval/functional/generated.benchmark.json` is what the promotion gate and
post-release validation grade per job. These tests hold it to the promises
build.py makes: enough tasks per job to gate on, every task well-formed for
its grade, unmineable, pinned by its manifest digest, and — where a binary is
available — references that still pass against today's `aro`.
"""

import hashlib
import json
import os
import random
import shutil
import unittest
from pathlib import Path

import functional_eval as fe
import leakage

FUNCTIONAL_DIR = fe.FUNCTIONAL_DIR
RELEASE_FILE = fe.RELEASE_TASKS_FILE
MANIFEST = FUNCTIONAL_DIR / 'MANIFEST.json'
FLOOR_PER_JOB = 200


def _release():
    return json.loads(RELEASE_FILE.read_text())['tasks']


def _have_aro():
    b = fe.aro_bin()
    return bool(os.path.isfile(b) or shutil.which(b))


class TestReleaseSuiteShape(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        cls.tasks = _release()
        cls.by_job = {}
        for t in cls.tasks:
            cls.by_job.setdefault(t['job'], []).append(t)

    def test_every_job_has_enough_tasks_to_gate(self):
        for job in fe.JOBS:
            n = len(self.by_job.get(job, []))
            self.assertGreaterEqual(
                n, FLOOR_PER_JOB,
                f'{job}: {n} tasks (target {fe.RELEASE_TASKS_PER_JOB}) — too few '
                'for eval_stats.mcnemar_required_n to resolve a 5-point move')
            self.assertLessEqual(n, fe.RELEASE_TASKS_PER_JOB)

    def test_ids_are_unique_and_disjoint_from_core(self):
        ids = [t['id'] for t in self.tasks]
        self.assertEqual(len(ids), len(set(ids)))
        core = {t['id'] for t in fe.load_tasks()}
        self.assertFalse(core & set(ids))

    def test_grade_matches_job(self):
        expected = {'write': 'execution_output', 'fix': 'execution_output',
                    'question': 'doc_qa', 'tools': 'tool_trajectory'}
        for t in self.tasks:
            self.assertEqual(t['grade_by'], expected[t['job']], t['id'])

    def test_execution_tasks_carry_reference_and_expected_output(self):
        for job in ('write', 'fix', 'tools'):
            for t in self.by_job[job]:
                self.assertTrue(t['prompt'].strip(), t['id'])
                self.assertTrue(t['reference'].strip(), t['id'])
                self.assertIn('(Application-Start:', t['reference'], t['id'])
                self.assertTrue(t['expected_output'].strip(), t['id'])
                self.assertIn(t.get('mode', 'sequence'), ('sequence', 'strict'), t['id'])
                if t.get('mode') == 'strict':
                    # the interpreter's own [OK] line, and nothing else extra
                    self.assertTrue(t['expected_output'].endswith('__STRING__'), t['id'])

    def test_fix_tasks_show_the_broken_program(self):
        for t in self.by_job['fix']:
            self.assertNotEqual(t['broken'], t['reference'], t['id'])
            self.assertIn(t['broken'].strip(), t['prompt'], t['id'])
            self.assertIn(t['caught_by'], ('check', 'run'), t['id'])
            self.assertTrue(t['mutation'] and t['diagnostic_class'], t['id'])

    def test_fix_tasks_cover_both_error_classes(self):
        # docs/aro-llm-finetuning.md §2.2: the class aro check cannot see is
        # the one a parse-only grade misses, so it must be in the set.
        caught = {t['caught_by'] for t in self.by_job['fix']}
        self.assertEqual(caught, {'check', 'run'})
        self.assertGreaterEqual(len({t['mutation'] for t in self.by_job['fix']}), 10)

    def test_question_rubrics_are_well_formed(self):
        for t in self.by_job['question']:
            self.assertTrue(t['must_include'], t['id'])
            low = t['prompt'].lower()
            for phrase in t['must_include']:
                alts = phrase if isinstance(phrase, list) else [phrase]
                self.assertTrue(alts, t['id'])
                for p in alts:
                    self.assertIsInstance(p, str)
                # a rubric the question itself satisfies grades nothing
                self.assertFalse(all(p.lower() in low for p in alts),
                                 f'{t["id"]}: {phrase!r} is in the prompt')

    def test_tools_tasks_must_verify(self):
        for t in self.by_job['tools']:
            self.assertTrue(t['must_call'], t['id'])
            names = [s['tool'] for s in t['reference_trajectory']]
            self.assertIn('write_file', names, t['id'])
            self.assertTrue(set(names) & set(fe.VERIFY_TOOLS), t['id'])

    def test_tools_and_write_programs_are_different_instances(self):
        write = {t['reference'] for t in self.by_job['write']}
        tools = {t['reference'] for t in self.by_job['tools']}
        fix = {t['reference'] for t in self.by_job['fix']}
        self.assertFalse(write & tools)
        self.assertFalse(write & fix)
        self.assertFalse(tools & fix)


class TestReleaseSuiteProvenance(unittest.TestCase):

    def test_manifest_digest_matches(self):
        m = json.loads(MANIFEST.read_text())
        digest = hashlib.sha256(RELEASE_FILE.read_bytes()).hexdigest()
        self.assertEqual(m['tasks_sha256'], digest,
                         'generated.benchmark.json changed without MANIFEST.json — '
                         'rebuild with authoring/build.py')
        tasks = _release()
        self.assertEqual(m['n_tasks'], len(tasks))
        for job in fe.JOBS:
            self.assertEqual(m['per_job'][job], sum(1 for t in tasks if t['job'] == job))
        self.assertEqual(m['leakage']['admitted_violations'], 0)
        self.assertLess(m['leakage']['admitted_max_similarity'],
                        m['leakage']['threshold'])

    def test_never_mined(self):
        self.assertTrue((FUNCTIONAL_DIR / leakage.NEVER_MINE_MARKER).exists())
        mined = {p.resolve() for p in leakage.corpus_files()}
        for f in (RELEASE_FILE, fe.TASKS_FILE, MANIFEST):
            self.assertNotIn(f.resolve(), mined)
            self.assertTrue(leakage.is_never_mined(f))
        self.assertIn('.benchmark.', RELEASE_FILE.name)

    def test_release_suite_is_core_plus_generated(self):
        core = fe.load_tasks()
        release = fe.load_tasks(suite='release')
        self.assertEqual([t['id'] for t in release[:len(core)]], [t['id'] for t in core])
        self.assertEqual(len(release), len(core) + len(_release()))
        self.assertEqual({t['job'] for t in fe.load_tasks(suite='release', jobs=['tools'])},
                         {'tools'})


@unittest.skipUnless(_have_aro(), 'no aro binary')
class TestReleaseReferencesStillPass(unittest.TestCase):
    """A deterministic sample per job, re-graded against today's binary —
    the guard against the benchmark rotting as the language moves."""

    SAMPLE = 20

    @classmethod
    def setUpClass(cls):
        rng = random.Random(932)
        cls.sample = {}
        tasks = _release()
        for job in fe.JOBS:
            sub = [t for t in tasks if t['job'] == job]
            cls.sample[job] = rng.sample(sub, min(cls.SAMPLE, len(sub)))

    def _grade(self, t):
        if t['job'] == 'tools':
            return fe.grade(t, '', trajectory=t['reference_trajectory'],
                            workspace={'main.aro': t['reference']})
        return fe.grade(t, t['reference'])

    def test_references_pass(self):
        for job in fe.JOBS:
            for t in self.sample[job]:
                with self.subTest(id=t['id']):
                    r = self._grade(t)
                    self.assertIs(r['passed'], True, f'{t["id"]}: {r["reason"]}')

    def test_broken_fix_programs_still_fail(self):
        for t in self.sample['fix']:
            with self.subTest(id=t['id']):
                self.assertIs(fe.grade(t, t['broken'])['passed'], False)

    def test_tools_grade_refuses_an_unverified_trajectory(self):
        for t in self.sample['tools'][:5]:
            r = fe.grade(t, '', trajectory=[s for s in t['reference_trajectory']
                                            if s['tool'] not in fe.VERIFY_TOOLS],
                         workspace={'main.aro': t['reference']})
            self.assertIs(r['passed'], False, t['id'])

    def test_question_evidence_runs(self):
        tasks = [t for t in _release() if t['job'] == 'question' and t.get('evidence')]
        self.assertGreaterEqual(len(tasks), 20)
        for t in tasks:
            with self.subTest(id=t['id']):
                probe = {'id': t['id'], 'grade_by': 'execution_output',
                         'expected_output': t['evidence']['expected_output']}
                self.assertIs(fe.grade(probe, t['evidence']['program'])['passed'], True)


if __name__ == '__main__':
    unittest.main()
