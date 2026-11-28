"""
Make sure every model a default run loads is fully on disk before any stage starts.

Run by training.sh after the mlx preflight. A stage that has to download its
model does so silently, inside the stall watchdog: the Hub's progress bars
never reach the stage log, so a 60 GB download looks like a hang and a slow
one is killed as a hang (NB14, after the HF cache was wiped). Here it
runs in the terminal, with visible progress and no watchdog, and an
interrupted download resumes where it stopped.

Only the teacher used to be fetched here, so the student base (NB22 onwards)
was still downloaded inside a stage, under the watchdog, a day into the run
(audit B19). The list is now every Hub model the default stage sequence
loads: the teacher (config.MODEL_ID) and the student base
(config.STUDENT_MODEL_ID). ARO_TRAIN_PREFETCH_EXTRA adds more, comma-separated
— for a run that enables a stage loading something else.

The published model 26 validates is deliberately not here: 26 downloads what 27
just uploaded, and a copy fetched before the run would be the previous release.

Exit codes: 0 every model is complete, 1 a download failed.
Set ARO_TRAIN_SKIP_MODEL_PREFETCH=1 to skip.
"""

import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))

import config

ATTEMPTS = 5


def models_to_prefetch(cfg=config, env=None):
    """Hub ids a default run loads, in the order the run needs them."""
    env = os.environ if env is None else env
    wanted = [cfg.MODEL_ID, getattr(cfg, 'STUDENT_MODEL_ID', None)]
    wanted += [m.strip() for m in env.get('ARO_TRAIN_PREFETCH_EXTRA', '').split(',')]
    seen, out = set(), []
    for model_id in wanted:
        # A local directory is already on disk; nothing to fetch.
        if not model_id or model_id in seen or Path(str(model_id)).exists():
            continue
        seen.add(model_id)
        out.append(model_id)
    return out


def prefetch(model_id, snapshot_download=None, sleep=time.sleep):
    if config.complete_local_snapshot(model_id):
        print(f'model prefetch OK — {model_id} is cached')
        return True
    if snapshot_download is None:
        from huggingface_hub import snapshot_download
    print(f'model prefetch — {model_id} is not fully cached; downloading')
    for attempt in range(1, ATTEMPTS + 1):
        try:
            snapshot_download(model_id)
        except Exception as exc:          # network errors: retry, resume
            print(f'  attempt {attempt}/{ATTEMPTS} failed: {exc}', file=sys.stderr)
            sleep(min(60, 10 * attempt))
            continue
        if config.complete_local_snapshot(model_id):
            print(f'model prefetch OK — {model_id} downloaded')
            return True
    print(f'model prefetch FAILED — {model_id} is still incomplete', file=sys.stderr)
    return False


def main():
    ok = True
    for model_id in models_to_prefetch():
        ok = prefetch(model_id) and ok
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
