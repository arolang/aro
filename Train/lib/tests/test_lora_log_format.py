"""The opt-in teacher stages read mlx_lm 0.32's loss table.

mlx_lm >= 0.31 prints its losses as a table instead of "Iter N: Train loss X"
lines. NB07/18/19/21 and NB11's RL round match the old lines with their own
regexes, so on the installed version they saw no loss: NB18's divergence and
NaN guards never fired and its loss chart was empty. Each match site now goes
through train_utils.legacy_lora_line; these tests run every notebook's own
regexes against lines the installed mlx_lm actually printed.
"""

import json
import re
import unittest
from pathlib import Path

import train_utils

NB = Path(__file__).resolve().parents[2] / 'notebooks'

# Copied from a real `mlx_lm lora` run (mlx_lm 0.32.2, NB22 rehearsal).
VAL_ROW = '\x1b[1m     1    val 1.585    9.42s\x1b[0m'
TRAIN_ROW = '    40    2.399 ▼      191     11.1k'


def _src(name):
    return '\n'.join(''.join(c['source']) for c in json.loads((NB / name).read_text())['cells'])


def _regex(src, name):
    """The pattern a notebook compiles into `name`, adjacent literals joined."""
    m = re.search(rf'{re.escape(name)}\s*=\s*\w*\.?compile\(\s*((?:r\'[^\']*\'\s*)+)', src)
    if not m:
        raise AssertionError(f'{name} not found')
    return re.compile(''.join(re.findall(r"r'([^']*)'", m.group(1))), re.IGNORECASE)


class TestLegacyLine(unittest.TestCase):

    def test_val_row(self):
        self.assertEqual(train_utils.legacy_lora_line(VAL_ROW),
                         'Iter 1: Val loss 1.585, Val took 9.42s\n')

    def test_train_row(self):
        self.assertEqual(train_utils.legacy_lora_line(TRAIN_ROW),
                         'Iter 40: Train loss 2.399, Tokens/sec 191, Trained Tokens 11100\n')

    def test_nan_train_row(self):
        self.assertIn('Train loss nan', train_utils.legacy_lora_line('     5    nan ▲      3    0.1k'))

    def test_other_lines_pass_through(self):
        self.assertEqual(train_utils.legacy_lora_line('Iter 5: Val loss 1.0'), 'Iter 5: Val loss 1.0')
        self.assertEqual(train_utils.legacy_lora_line('Loading pretrained model'),
                         'Loading pretrained model')

    def test_agrees_with_parse_lora_log(self):
        parsed = train_utils.parse_lora_log([VAL_ROW, TRAIN_ROW])
        self.assertEqual(parsed['val_iters'], [1])
        self.assertEqual(parsed['train_losses'], [2.399])


# The same rows as a terminal (or FORCE_COLOR, as under a kernel) gets them:
# each starts with ESC[2K. Stripping only colour codes left that in front of
# the iteration number, and NB22's run record came out with no loss at all.
TTY_TRAIN_ROW = ('\x1b[2K  \x1b[38;5;244m   5\x1b[0m    \x1b[1;32m1.234 ▼\x1b[0m    '
                 '\x1b[1m  100\x1b[0m    \x1b[38;5;244m  5.0k\x1b[0m')
TTY_VAL_ROW = '\x1b[2K  \x1b[38;5;244m   5\x1b[0m    \x1b[1;35mval\x1b[0m \x1b[1m1.500\x1b[0m    \x1b[38;5;244m2.00s\x1b[0m'


class TestTerminalRows(unittest.TestCase):

    def test_parse_lora_log_reads_erase_line_rows(self):
        parsed = train_utils.parse_lora_log([TTY_TRAIN_ROW + '\n', TTY_VAL_ROW + '\n'])
        self.assertEqual((parsed['train_iters'], parsed['train_losses']), ([5], [1.234]))
        self.assertEqual((parsed['val_iters'], parsed['val_losses']), ([5], [1.5]))

    def test_legacy_line_reads_them_too(self):
        self.assertEqual(train_utils.legacy_lora_line(TTY_VAL_ROW),
                         'Iter 5: Val loss 1.500, Val took 2.00s\n')
        self.assertTrue(train_utils.legacy_lora_line(TTY_TRAIN_ROW).startswith('Iter 5: Train loss 1.234'))

    def test_carriage_return_redraws_keep_the_last_frame(self):
        line = 'train ░░░ 10%\r' + TTY_TRAIN_ROW
        self.assertEqual(train_utils.parse_lora_log([line])['train_losses'], [1.234])

    def test_run_lora_turns_the_progress_bar_off(self):
        seen = {}

        class FakeProc:
            stdout = iter(['     1    val 1.585    9.42s\n'])

            def wait(self):
                return 0

        def runner(cmd, **kw):
            seen.update(kw)
            return FakeProc()

        run = train_utils.run_lora(['mlx_lm'], echo=False, runner=runner)
        self.assertEqual(seen['env']['TTY_COMPATIBLE'], '0')
        self.assertEqual(run.losses['val_losses'], [1.585])


class TestNotebooksSeeTheTable(unittest.TestCase):

    SITES = {
        '07_warmstart_finetune.ipynb': ('_train_re', '_val_re'),
        '18_finetune.ipynb': ('_train_re', '_val_re', '_val_re_sweep'),
        '19_preference_sft.ipynb': ('_train_re', '_val_re'),
        '21_iterative_loop.ipynb': ('re_train', 're_val'),
        '11_synthetic_data_generation.ipynb': ('_loss_re',),
    }

    def test_every_match_site_translates_first(self):
        for name, regexes in self.SITES.items():
            src = _src(name)
            for rx in regexes:
                with self.subTest(notebook=name, regex=rx):
                    self.assertNotRegex(src, rf'\b{rx}\.search\((?!__import__)')
                    self.assertIn(f"{rx}.search(__import__('train_utils').legacy_lora_line(", src)

    def test_the_notebook_regexes_match_translated_rows(self):
        val = train_utils.legacy_lora_line(VAL_ROW)
        train = train_utils.legacy_lora_line(TRAIN_ROW)
        for name, regexes in self.SITES.items():
            src = _src(name)
            for rx in regexes:
                pattern = _regex(src, rx)
                with self.subTest(notebook=name, regex=rx):
                    hits = [bool(pattern.search(val)), bool(pattern.search(train))]
                    self.assertTrue(any(hits), f'{rx} matches neither row')
                    if 'train' in rx:
                        m = pattern.search(train)
                        self.assertEqual((m.group(1), m.group(2)), ('40', '2.399'))
                    if 'val' in rx:
                        m = pattern.search(val)
                        self.assertEqual((m.group(1), m.group(2)), ('1', '1.585'))


if __name__ == '__main__':
    unittest.main()
