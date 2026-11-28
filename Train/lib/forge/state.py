"""Round ids, the round directory, and the records that join them (GitLab #946).

Everything a round produces is keyed by its id, `r0001`, `r0002`, …:

  * the round directory `output/forge/<round>/` — every component's input and
    output file, plus `round.json` (the configuration the round started with
    and each component's status), so a round resumes from the step that died;
  * `experiments.db` — one row per component per round, notebook
    `forge:<component>`, run name `forge-<round>-<component>`, session id
    `forge-<round>` (`record()`), so "what did round 7 cost and produce" is
    one query;
  * the generation cache — every actor and teacher entry carries the round in
    its meta;
  * the failure-class ledger, `output/forge/ledger.json` (`ledger.py`).

`ARO_FORGE_DIR` moves the whole tree (the tests use it).
"""

from __future__ import annotations

import datetime
import json
import os
import re
from pathlib import Path

import paths

ROUND_RE = re.compile(r'^r(\d{4,})$')

# Steps of one round, in order. The ARO application emits one event per
# transition; the Python fallback runs them in this order.
STEPS = ('probe', 'act', 'judge', 'repair', 'curate', 'train', 'gate', 'ledger')


def forge_dir() -> Path:
    # Not a constant in lib/paths.py: every stage imports paths, and the
    # stage cache fingerprints the modules a stage imports, so adding one
    # there would mark every stage of the pipeline as changed.
    env = os.environ.get('ARO_FORGE_DIR')
    return Path(env) if env else paths.OUTPUT_DIR / 'forge'


def ledger_path() -> Path:
    return forge_dir() / 'ledger.json'


def human_queue_path() -> Path:
    return forge_dir() / 'human_queue.jsonl'


def decisions_path() -> Path:
    return forge_dir() / 'rounds.jsonl'


def baseline_path() -> Path:
    """The served-path sweep of the current release: what the gate pairs
    every candidate against. Written on promotion."""
    return forge_dir() / 'release_baseline.json'


def round_ids() -> list:
    root = forge_dir()
    if not root.is_dir():
        return []
    return sorted(p.name for p in root.iterdir()
                  if p.is_dir() and ROUND_RE.match(p.name))


def next_round_id() -> str:
    ids = round_ids()
    n = int(ROUND_RE.match(ids[-1]).group(1)) + 1 if ids else 1
    return f'r{n:04d}'


def previous_round_id(rid):
    ids = [r for r in round_ids() if r < rid]
    return ids[-1] if ids else None


def round_dir(rid) -> Path:
    if not ROUND_RE.match(str(rid)):
        raise ValueError(f'not a round id: {rid!r} (expected r0001, r0002, …)')
    return forge_dir() / rid


# ── round.json ───────────────────────────────────────────────────────────────

def load_round(rid) -> dict:
    path = round_dir(rid) / 'round.json'
    if not path.exists():
        raise FileNotFoundError(f'no round {rid}: {path} is missing — run `forge start`')
    return json.loads(path.read_text())


def save_round(rid, data):
    path = round_dir(rid) / 'round.json'
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix('.json.tmp')
    tmp.write_text(json.dumps(data, indent=1, sort_keys=True, default=str) + '\n')
    tmp.replace(path)


def start_round(config, rid=None) -> str:
    rid = rid or next_round_id()
    d = round_dir(rid)
    d.mkdir(parents=True, exist_ok=True)
    save_round(rid, {'round': rid, 'config': dict(config),
                     'started': datetime.datetime.now().isoformat(timespec='seconds'),
                     'steps': {}})
    return rid


def mark_step(rid, step, status, **summary):
    data = load_round(rid)
    data.setdefault('steps', {})[step] = {
        'status': status,
        'at': datetime.datetime.now().isoformat(timespec='seconds'),
        **summary}
    save_round(rid, data)
    return data


def config_of(rid) -> dict:
    return load_round(rid).get('config') or {}


# ── JSONL ────────────────────────────────────────────────────────────────────

def read_jsonl(path) -> list:
    path = Path(path)
    if not path.exists():
        return []
    out = []
    for line in path.read_text().splitlines():
        line = line.strip()
        if line:
            out.append(json.loads(line))
    return out


def write_jsonl(path, rows):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + '.tmp')
    with open(tmp, 'w') as fh:
        for row in rows:
            fh.write(json.dumps(row, ensure_ascii=False, default=str) + '\n')
    tmp.replace(path)
    return len(rows)


def append_jsonl(path, rows):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, 'a') as fh:
        for row in rows:
            fh.write(json.dumps(row, ensure_ascii=False, default=str) + '\n')


def shard_paths(rid, stem):
    """`<stem>.<i>.jsonl` files a sharded step wrote, in shard order."""
    d = round_dir(rid)
    found = []
    for p in d.glob(f'{stem}.*.jsonl'):
        idx = p.name[len(stem) + 1:-len('.jsonl')]
        if idx.isdigit():
            found.append((int(idx), p))
    return [p for _, p in sorted(found)]


# ── experiments.db ───────────────────────────────────────────────────────────

def session_id(rid):
    return f'forge-{rid}'


def record(component, rid, *, config=None, metrics=None, artifacts=None,
           rows_in=None, rows_out=None, drop_reasons=None, db_path=None):
    """One experiments.db row for one component of one round.

    Recording is best effort: a round whose data is on disk must not fail
    because a SQLite file is locked by another process.
    """
    try:
        from experiment_db import record_run
        return record_run(f'forge:{component}', run_name=f'forge-{rid}-{component}',
                          config={'round': rid, **(config or {})},
                          metrics=metrics or {}, artifacts=artifacts or {},
                          session_id=session_id(rid), rows_in=rows_in,
                          rows_out=rows_out, drop_reasons=drop_reasons,
                          db_path=db_path)
    except Exception as e:  # noqa: BLE001 — see docstring
        import sys
        sys.stderr.write(f'[forge] Warning: experiments.db record for '
                         f'{component}/{rid} failed: {e}\n')
        return None


def log(rid, message):
    """A line in the round's log, and on stderr. The ARO orchestrator
    captures a step's stdout for its JSON summary and cannot show the step's
    stderr live, so the log file is how an operator follows a long step."""
    import sys
    line = f'[{datetime.datetime.now().strftime("%H:%M:%S")}] {message}'
    sys.stderr.write(f'[forge {rid}] {message}\n')
    sys.stderr.flush()
    try:
        path = round_dir(rid) / 'forge.log'
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, 'a') as fh:
            fh.write(line + '\n')
    except OSError:
        pass
