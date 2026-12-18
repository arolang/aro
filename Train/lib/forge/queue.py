"""The human queue as a SOLARO view: publish it, then ingest the review
(GitLab #946, M4).

The repairer queues the unrepaired failures of a class that has failed
`ledger.HUMAN_STREAK` rounds in a row into `output/forge/human_queue.jsonl`
(`repairer.human_queue`). That file is an append-only log: a task is queued
once, `status: open`, and nothing reads it back — a queue nobody can read is
not a review queue. This module gives it the two halves a person needs:

  * `publish()` renders the queue as `output/forge/human_queue.store`, the
    `.store` file SOLARO opens as an editable table (ARO-0073). It is written
    `o+w` so a reviewer can edit it, and republishing keeps the decisions
    already made — a row a reviewer marked `fixed` stays `fixed` when a later
    round queues more.
  * `ingest()` reads the decisions back: every `fixed` row becomes a curated
    material row — `data/corpus/material/curated.jsonl`, the destination the
    repairer's docstring names — every `skip` row is marked and dropped, and
    the store is rewritten with the new statuses so no decision is taken
    twice.

The JSONL stays the append-only history; the `.store` is the live review
surface, and `aro ui Train/output/forge` opens it. The material a reviewer
writes is trusted — that is what the human queue is for — and the `train:corpus`
validator over `curated.jsonl` is the safety net that catches a typo.
"""

from __future__ import annotations

import json
import os
import stat
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import yaml  # noqa: E402

import paths  # noqa: E402
from forge import state  # noqa: E402

# The statuses a reviewer sets, and the ones ingest writes back.
OPEN = 'open'
FIXED = 'fixed'
SKIP = 'skip'
INGESTED = 'ingested'
SKIPPED = 'skipped'

# The view's columns, in the order a reviewer reads them: what was asked,
# what the model tried, what the toolchain said, then the decision.
STORE_FIELDS = ('task_id', 'cls', 'job', 'prompt', 'reference', 'attempt',
                'failure_class', 'reason', 'status', 'answer', 'round')


def store_path() -> Path:
    """The `.store` file SOLARO opens as the queue's editable table."""
    return state.forge_dir() / 'human_queue.store'


def _read_store(path):
    """The `.store`'s rows, or [] when absent or unreadable."""
    if not path.exists():
        return []
    try:
        rows = yaml.safe_load(path.read_text())
    except yaml.YAMLError:
        return []
    return [r for r in (rows or []) if isinstance(r, dict)]


def _write_store(path, rows):
    """Atomically replace the `.store`, keeping it writable (ARO-0073 §3)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + '.tmp')
    tmp.write_text(yaml.safe_dump(rows, sort_keys=False, allow_unicode=True,
                                  default_flow_style=False))
    tmp.replace(path)
    os.chmod(path, path.stat().st_mode | stat.S_IWOTH)


def _decisions():
    """{task_id: row} of the decisions a reviewer has already made."""
    return {r['task_id']: r for r in _read_store(store_path())
            if r.get('task_id')}


def publish():
    """Render the queue as a writable `.store`, keeping decisions made.

    Returns {rows, path, decisions}: how many rows were published, where, and
    how many of them carried a decision from a previous publish.
    """
    queue = state.read_jsonl(state.human_queue_path())
    prior = _decisions()
    rows = []
    for entry in queue:
        decision = prior.get(entry.get('task_id')) or {}
        row = {field: entry.get(field, '') for field in STORE_FIELDS}
        row['status'] = decision.get('status') or entry.get('status') or OPEN
        row['answer'] = decision.get('answer', '')
        rows.append(row)
    path = store_path()
    _write_store(path, rows)
    return {'rows': len(rows), 'path': str(path),
            'decisions': sum(1 for e in queue if e.get('task_id') in prior)}


def _material_instructions(curated):
    """The prompts already in the material, so a decision is not taken twice."""
    have = set()
    if not curated.exists():
        return have
    for line in curated.read_text().splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        prompt = rec.get('instruction') or rec.get('prompt')
        if isinstance(prompt, str) and prompt.strip():
            have.add(prompt.strip())
    return have


def ingest(curated=None):
    """Turn the reviewer's decisions into material; rewrite the store.

    Every `fixed` row becomes a curated material row — its `answer`, or the
    task's `reference` when the reviewer only endorsed it — and is marked
    `ingested`; every `skip` row is marked `skipped`; `open` rows are left
    alone. `curated` defaults to `paths.CURATED_FILE`. Returns a summary.
    """
    curated = Path(curated) if curated is not None else paths.CURATED_FILE
    path = store_path()
    rows = _read_store(path)
    have = _material_instructions(curated)
    seen = set()
    material = []
    ingested = skipped = open_ = duplicates = 0
    for row in rows:
        status = str(row.get('status') or OPEN).strip().lower()
        if status == FIXED:
            prompt = str(row.get('prompt') or '').strip()
            answer = (str(row.get('answer') or '').strip()
                      or str(row.get('reference') or '').strip())
            if not prompt or not answer:
                continue                      # nothing to take yet; stays fixed
            if prompt in have or prompt in seen:
                duplicates += 1
                continue
            seen.add(prompt)
            material.append({'instruction': prompt, 'output': answer,
                             'source': 'forge_human_queue',
                             'task_id': row.get('task_id'), 'cls': row.get('cls'),
                             'round': row.get('round'), 'job': row.get('job')})
            row['status'] = INGESTED
            ingested += 1
        elif status == SKIP:
            row['status'] = SKIPPED
            skipped += 1
        elif status == OPEN:
            open_ += 1
        # ingested / skipped / unknown: the row is left as it stands
    if material:
        state.append_jsonl(curated, material)
    if rows:
        _write_store(path, rows)
    return {'ingested': ingested, 'skipped': skipped, 'open': open_,
            'duplicates': duplicates, 'material': str(curated),
            'path': str(path)}