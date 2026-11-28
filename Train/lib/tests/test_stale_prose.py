"""Stale documentation prose is filtered by passage before it is mined (GitLab #928).

The filter is lib/stale_prose.py; the miners are 04 (proposal seeds), 06's
Book phases, 10 (Book and proposal Q&A) and scripts/29. These tests hold the
filter's rules and that every miner actually calls it.
"""

import json
import tempfile
import unittest
from pathlib import Path

import pytest

import aro_oracle
import paths
import stale_prose

TRAIN = Path(__file__).resolve().parents[2]
NB = TRAIN / 'notebooks'
needs_binary = pytest.mark.skipif(aro_oracle.aro_bin() is None,
                                  reason='no `aro` binary available')


def cells(name):
    nb = json.loads((NB / name).read_text())
    return [''.join(c['source']) for c in nb['cells']]


class TestHistorySentences(unittest.TestCase):

    def test_history_is_recognised(self):
        for s in (
            'An unrecognised qualifier used to return its input unchanged.',
            'It was two hard-coded switches until GitLab #830.',
            'This section said "five primitive types" until GitLab #831.',
            'There is no longer a reason to prefer it.',
            'The old behaviour was the opposite.',
            'Before #558 the compiled expression disagreed.',
            'Both fell through to 200 (GitLab #830).',
            'In earlier versions the shorthand behaved like S3.',
        ):
            self.assertTrue(stale_prose.is_history_sentence(s), s)

    def test_present_tense_rules_are_kept(self):
        for s in (
            'Several patterns emerge in how events are used to structure applications.',
            'Delete operations use NoContent because the resource no longer exists.',
            'The qualifier namespace is closed (GitLab #486).',
            'Event replay loads a previously recorded event stream.',
            'A Retrieve that matches nothing binds an empty list.',
        ):
            self.assertFalse(stale_prose.is_history_sentence(s), s)

    def test_strip_history_keeps_the_rule_and_drops_the_story(self):
        text = ('An unknown qualifier is an error naming the closest match. '
                'It used to return its input unchanged, until GitLab #486. '
                'Run `aro actions --qualifiers` for the set (GitLab #486).\n\n'
                '```aro\n(* this used to be fine *)\nLog "x" to the <console>.\n```\n')
        out, dropped = stale_prose.strip_history(text)
        self.assertIn('is an error naming the closest match', out)
        self.assertNotIn('used to return', out)
        self.assertNotIn('GitLab #486', out.split('```')[0])
        self.assertIn('(* this used to be fine *)', out, 'code is never rewritten')
        self.assertEqual(len(dropped), 1)

    def test_an_untouched_paragraph_is_byte_identical(self):
        text = 'Line one of a wrapped\nparagraph stays wrapped.\n\n- a list item\n'
        out, dropped = stale_prose.strip_history(text)
        self.assertEqual(out, text)
        self.assertEqual(dropped, [])


class TestDenylist(unittest.TestCase):
    DENY = [
        {'file': 'Book/TheLanguageGuide/Chapter04-StatementAnatomy.md',
         'section': '4.2 Actions', 'claim': 'verbs in brackets'},
        {'file': 'Book/AROByExample', 'pattern': 'starts-with', 'claim': 'x'},
        {'file': 'wiki/Guide-Control-Flow.md', 'pattern': r'\bGrant\b', 'claim': 'y'},
    ]

    def test_section_file_and_directory_matching(self):
        d = stale_prose.denied
        self.assertIsNotNone(d('Book/TheLanguageGuide/Chapter04-StatementAnatomy.md',
                               '4.2 Actions: The Verb', 'body', self.DENY))
        self.assertIsNone(d('Book/TheLanguageGuide/Chapter04-StatementAnatomy.md',
                            '4.4 Objects', 'body', self.DENY))
        self.assertIsNotNone(d('Book/AROByExample/Chapter08-URLFiltering.md', 'h',
                               'use starts-with here', self.DENY))
        self.assertIsNone(d('Book/AROByExample/Chapter08-URLFiltering.md', 'h',
                            'use starts with here', self.DENY))

    def test_wiki_pages_are_named_wherever_the_clone_is(self):
        key = stale_prose.source_key(Path('/somewhere/output/work/wiki/Guide-Control-Flow.md'))
        self.assertEqual(key, 'wiki/Guide-Control-Flow.md')
        self.assertIsNotNone(stale_prose.denied(key, 'h', 'Grant the <x>', self.DENY))

    def test_the_committed_denylist_parses_and_names_real_files(self):
        entries = stale_prose.load_denylist()
        self.assertTrue(entries)
        for e in entries:
            self.assertIn('claim', e)
            if e['file'].startswith(('Book/', 'Proposals/')):
                self.assertTrue((paths.REPO_ROOT / e['file']).exists(), e['file'])

    def test_every_stale_claim_is_in_the_doc_qa_rubric(self):
        tasks = json.loads((paths.EVAL_DIR / 'functional' / 'tasks.json').read_text())['tasks']
        forbidden = {p.lower() for t in tasks if t.get('grade_by') == 'doc_qa'
                     for p in t.get('must_not_include', [])}
        for claim in stale_prose.must_not_include_claims():
            self.assertIn(claim.lower(), forbidden,
                          f'{claim!r} is in stale_passages.json but no doc_qa task forbids it')


class TestCodeInPassages(unittest.TestCase):

    def test_baselined_blocks_drop_their_passage_without_a_binary(self):
        body = 'Text.\n\n```aro\n<Sum> the <total> from the <prices>.\n```\n'
        key = 'Proposals/ARO-0002-control-flow.md'
        baseline = {stale_prose.baseline_key(key, '<Sum> the <total> from the <prices>.')}
        v = stale_prose.filter_passage(body, paths.REPO_ROOT / key, 'h', check=False,
                                       denylist=[], baseline=baseline)
        self.assertFalse(v.kept)
        self.assertIn('doc-examples-baseline', v.reasons[0])

    def test_without_a_binary_the_catalogs_judge(self):
        body = '```aro\nCompute the <s: variance> from the <xs>.\n```\n'
        problems = stale_prose.code_problems(body, 'Book/x.md', check=False, baseline=set())
        self.assertEqual(problems, ["unknown Compute qualifier 'variance'"])

    def test_fences_marked_not_a_program_are_not_judged(self):
        body = ('<!-- aro-check: skip — grammar sketch -->\n```aro\n<Verb> the <x>.\n```\n'
                '```aro-invalid\nGrant the <x> for the <y>.\n```\n')
        self.assertEqual(stale_prose.code_problems(body, 'Book/x.md', check=False,
                                                   baseline=set()), [])

    def test_headings_inside_fences_do_not_split_sections(self):
        text = '# T\n\n## A\n\n```yaml\n# not a heading\nk: v\n```\n\n## B\n\nx\n'
        titles = [t for _h, t, _b in stale_prose.split_sections(text)]
        self.assertEqual(titles, ['', 'T', 'A', 'B'])

    @needs_binary
    def test_check_failure_drops_and_a_passing_block_keeps(self):
        bad = 'Prose.\n\n```aro\nGrant the <access> for the <user>.\n```\n'
        good = 'Prose.\n\n```aro\nLog "hi" to the <console>.\n```\n'
        self.assertFalse(stale_prose.filter_passage(bad, None, 'h', denylist=[]).kept)
        self.assertTrue(stale_prose.filter_passage(good, None, 'h', denylist=[]).kept)

    @needs_binary
    def test_excerpt_artefacts_are_not_staleness(self):
        alternatives = ('```aro\nCompute the <x> from 1 + 2.\n'
                        'Compute the <x> from 3 + 4.\n```\n')
        self.assertEqual(stale_prose.code_problems(alternatives, 'Book/x.md',
                                                   baseline=set()), [])

    def test_clean_document_drops_a_denied_section_only(self):
        doc = '# Ch\n\nIntro.\n\n## 4.2 Actions\n\nStale.\n\n## 4.3 Results\n\nFresh rule.\n'
        deny = [{'file': '*', 'section': '4.2 actions', 'claim': 'c'}]
        out, report = stale_prose.clean_document(doc, None, check=False,
                                                 denylist=deny, baseline=set())
        self.assertNotIn('Stale.', out)
        self.assertIn('## 4.3 Results', out)
        self.assertIn('Fresh rule.', out)
        self.assertEqual([t for t, _r in report['dropped']], ['4.2 Actions'])

    def test_the_switch_turns_it_off(self):
        import os
        os.environ['ARO_TRAIN_STALE_FILTER'] = '0'
        try:
            v = stale_prose.filter_passage('It used to fail.', None, 'h')
            self.assertEqual(v.text, 'It used to fail.')
        finally:
            del os.environ['ARO_TRAIN_STALE_FILTER']


class TestMinersApplyTheFilter(unittest.TestCase):
    """Wiring: every documentation miner routes its passages through the filter."""

    def test_04_filters_proposal_seeds(self):
        src = '\n'.join(cells('04_knowledge_extraction.ipynb'))
        self.assertIn('stale_prose.filter_passage(body, md_path, heading)', src)
        self.assertIn("'aro_code_blocks': kept_blocks", src)

    def test_06_book_phases_read_cleaned_chapters(self):
        src = '\n'.join(cells('06_llm_knowledge_extraction.ipynb'))
        self.assertIn('stale_prose.clean_document(', src)
        self.assertEqual(src.count('content = _fresh_chapter(chapter_path)'), 2)
        self.assertNotIn('content = chapter_path.read_text()', src)

    def test_10_filters_book_and_proposal_sections(self):
        src = '\n'.join(cells('10_book_qa_pairs.ipynb'))
        self.assertIn("fresh_sections(ch['path'], split_into_sections(content))", src)
        self.assertIn('fresh_sections(path, split_into_sections(content))', src)
        self.assertNotIn('earlier versions?', src, 'the prompt must not ask for history')

    def test_29_filters_its_sections(self):
        src = (TRAIN / 'scripts' / '29_multimodel_doc_qa.py').read_text()
        self.assertIn('stale_prose.filter_passage(body, path, title', src)

    def test_the_stage_graph_sees_the_denylist(self):
        import stage_graph
        for name in ('04_knowledge_extraction', '06_llm_knowledge_extraction',
                     '10_book_qa_pairs'):
            self.assertIn('train:data/corpus/stale_passages.json',
                          stage_graph.STAGES[name].inputs, name)
