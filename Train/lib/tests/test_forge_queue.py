"""The human queue's SOLARO view: publish it as a `.store`, and ingest the
reviewer's decisions into the material (GitLab #946, M4)."""

import json
import os
import stat
import subprocess
import sys

import pytest
import yaml

import paths
from forge import cli
from forge import queue as Q
from forge import state


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    monkeypatch.setenv('ARO_FORGE_DIR', str(tmp_path / 'forge'))
    return tmp_path


def _row(i, status='open', **kw):
    row = {'round': 'r0003', 'task_id': f't{i}', 'cls': 'semantic:x', 'job': 'fix',
           'prompt': f'Fix program {i}.',
           'reference': f'```aro\n(A: B) {{ fixed {i} }}\n```',
           'attempt': f'broken {i}', 'failure_class': 'run:wrong_output',
           'reason': 'prints 3 not 4', 'status': status}
    row.update(kw)
    return row


def _queue(*rows):
    state.append_jsonl(state.human_queue_path(), list(rows))


def _store():
    return yaml.safe_load(Q.store_path().read_text())


def _edit(**changes):
    """Simulate a reviewer editing the store in SOLARO."""
    rows = _store()
    for row in rows:
        row.update({k: v for k, v in changes.items()})
    Q._write_store(Q.store_path(), rows)


# ── publish ──────────────────────────────────────────────────────────────────

def test_publish_writes_a_writable_store_of_the_queue():
    _queue(_row(1), _row(2))
    summary = Q.publish()
    assert summary['rows'] == 2 and summary['decisions'] == 0
    rows = _store()
    assert [r['task_id'] for r in rows] == ['t1', 't2']
    assert all(r['status'] == 'open' and r['answer'] == '' for r in rows)
    # the other-write bit is what makes the store editable in SOLARO (ARO-0073)
    assert Q.store_path().stat().st_mode & stat.S_IWOTH


def test_publish_keeps_the_decisions_a_reviewer_has_made():
    _queue(_row(1))
    Q.publish()
    _edit(status='fixed', answer='the verified fix')
    _queue(_row(2))                        # a later round queues more
    Q.publish()
    rows = {r['task_id']: r for r in _store()}
    assert rows['t1']['status'] == 'fixed' and rows['t1']['answer'] == 'the verified fix'
    assert rows['t2']['status'] == 'open' and rows['t2']['answer'] == ''


# ── ingest ───────────────────────────────────────────────────────────────────

def test_ingest_appends_a_fixed_row_to_the_material_and_marks_it(tmp_path):
    curated = tmp_path / 'curated.jsonl'
    _queue(_row(1))
    Q.publish()
    _edit(status='fixed', answer='the verified fix')
    summary = Q.ingest(curated=curated)
    assert summary['ingested'] == 1 and summary['open'] == 0
    material = state.read_jsonl(curated)
    assert len(material) == 1
    assert material[0]['instruction'] == 'Fix program 1.'
    assert material[0]['output'] == 'the verified fix'
    assert material[0]['source'] == 'forge_human_queue'
    assert _store()[0]['status'] == 'ingested'          # the decision is taken once


def test_ingest_endorsing_the_reference_uses_it_as_the_answer(tmp_path):
    curated = tmp_path / 'curated.jsonl'
    _queue(_row(1))
    Q.publish()
    _edit(status='fixed')                               # no answer written
    Q.ingest(curated=curated)
    assert state.read_jsonl(curated)[0]['output'] == '```aro\n(A: B) { fixed 1 }\n```'


def test_ingest_marks_skips_and_leaves_open_rows_alone(tmp_path):
    curated = tmp_path / 'curated.jsonl'
    _queue(_row(1), _row(2))
    Q.publish()
    rows = _store()
    rows[0]['status'] = 'skip'
    Q._write_store(Q.store_path(), rows)                # row 2 stays open
    summary = Q.ingest(curated=curated)
    assert summary['skipped'] == 1 and summary['open'] == 1 and summary['ingested'] == 0
    assert state.read_jsonl(curated) == []              # nothing became material
    assert {r['task_id']: r['status'] for r in _store()} == {'t1': 'skipped', 't2': 'open'}


def test_ingest_does_not_take_a_decision_twice(tmp_path):
    curated = tmp_path / 'curated.jsonl'
    _queue(_row(1))
    Q.publish()
    _edit(status='fixed')
    assert Q.ingest(curated=curated)['ingested'] == 1
    Q.publish()                                         # republish keeps the status
    assert _store()[0]['status'] == 'ingested'
    assert Q.ingest(curated=curated)['ingested'] == 0
    assert len(state.read_jsonl(curated)) == 1


def test_ingest_dedups_against_material_already_there(tmp_path):
    curated = tmp_path / 'curated.jsonl'
    state.append_jsonl(curated, [{'instruction': 'Fix program 1.', 'output': 'x'}])
    _queue(_row(1))
    Q.publish()
    _edit(status='fixed')
    summary = Q.ingest(curated=curated)
    assert summary['ingested'] == 0 and summary['duplicates'] == 1
    assert len(state.read_jsonl(curated)) == 1          # the existing row stands


# ── the CLI ──────────────────────────────────────────────────────────────────

def test_queue_publish_and_ingest_are_one_json_object_each(isolated):
    _queue(_row(1))
    env = {**os.environ, 'PYTHONPATH': f'{paths.LIB_DIR}{os.pathsep}{paths.SCRIPTS_DIR}',
           'ARO_FORGE_DIR': str(Q.store_path().parent)}
    r = subprocess.run([sys.executable, '-m', 'forge', 'queue', 'publish'],
                       capture_output=True, text=True, env=env, timeout=60)
    assert r.returncode == 0, r.stderr
    lines = [l for l in r.stdout.splitlines() if l.strip()]
    assert len(lines) == 1 and json.loads(lines[0])['rows'] == 1
    _edit(status='skip')
    r = subprocess.run([sys.executable, '-m', 'forge', 'queue', 'ingest'],
                       capture_output=True, text=True, env=env, timeout=60)
    assert r.returncode == 0, r.stderr
    lines = [l for l in r.stdout.splitlines() if l.strip()]
    assert json.loads(lines[-1])['skipped'] == 1