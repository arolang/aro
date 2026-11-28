#!/usr/bin/env python3
"""Export the tool schemas `aro ask` attaches, from `aro ask --dump-request` (GitLab #919).

Training rows are rendered the way `aro ask` serves a request
(`lib/served_format.py`), and the tool schemas are the largest part of that
request. They are taken from the CLI itself, never copied by hand:

  * `aro ask --dump-request` prints the exact first request — messages and
    tool schemas — without loading a model. It is run twice: once for a
    request that names no tool's subject (the always-attached core) and once
    for one that names every subject (the full set);
  * which words attach which optional tool is `ToolScope.namedByRequest`
    (GitLab #937), read from the Swift source, so the trainer attaches a
    row's tools by the same rule the CLI applies to that row's user turns.

    python3 Train/scripts/export_served_tools.py            # rewrite the export
    python3 Train/scripts/export_served_tools.py --check    # exit 1 when stale

Re-run after any change to a tool's name, schema or description, to the
relevance table, or to the system prompt; then regenerate the datasets from
NB17 on — the model was trained on the old request.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
TRAIN = HERE.parent
REPO = TRAIN.parent
sys.path.insert(0, str(TRAIN / 'lib'))

import paths  # noqa: E402

TOOL_SCOPE = REPO / 'Sources' / 'AROAsk' / 'ToolScope.swift'
NEUTRAL_PROBE = 'Write a hello world application.'
EXPORT_VERSION = 2


def named_by_request(source=None):
    """`ToolScope.namedByRequest` as {tool: [words]}, read from the Swift file."""
    text = Path(source or TOOL_SCOPE).read_text()
    m = re.search(r'static let namedByRequest:[^=]*=\s*\[(.*?)\n\s*\]', text, re.DOTALL)
    if not m:
        raise SystemExit(f'{TOOL_SCOPE}: namedByRequest not found')
    table = {}
    for name, words in re.findall(r'"([\w.-]+)"\s*:\s*\[([^\]]*)\]', m.group(1)):
        table[name] = re.findall(r'"([^"]*)"', words)
    return table


def resolve_aro(explicit=None):
    def usable(c):
        return c and Path(c).is_file() and os.access(c, os.X_OK)
    for cand in (explicit, os.environ.get('ARO_BIN')):
        if usable(cand):
            return str(cand)
    # The newer of this checkout's builds: a debug binary left by an earlier
    # `swift test` must not answer for sources a later release build compiled.
    built = [c for c in (REPO / '.build' / 'debug' / 'aro', REPO / '.build' / 'release' / 'aro')
             if usable(c)]
    if built:
        return str(max(built, key=lambda c: c.stat().st_mtime))
    return shutil.which('aro')


def dump_request(aro, prompt):
    """The first request `aro ask` would send for `prompt`, in an empty project."""
    with tempfile.TemporaryDirectory(prefix='aro-dump-') as tmp:
        env = dict(os.environ, ARO_BIN=aro)
        out = subprocess.run([aro, 'ask', '--dump-request', prompt], cwd=tmp, env=env,
                             capture_output=True, text=True, timeout=120)
    if out.returncode != 0:
        raise SystemExit(f'aro ask --dump-request failed ({out.returncode}): {out.stderr[-500:]}')
    return json.loads(out.stdout)


def build_export(aro):
    table = named_by_request()
    neutral = dump_request(aro, NEUTRAL_PROBE)
    full = dump_request(aro, ' '.join(sorted({w for ws in table.values() for w in ws})))
    system = neutral['messages'][0]['content'] if neutral['messages'] else ''
    try:
        version = subprocess.run([aro, '--version'], capture_output=True, text=True,
                                 timeout=30).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        version = ''
    return {
        'export_version': EXPORT_VERSION,
        'generated_by': 'python3 Train/scripts/export_served_tools.py '
                        '(aro ask --dump-request, ToolScope.namedByRequest)',
        'aro_version': version,
        'tools': full.get('tools') or [],
        'core': [t['function']['name'] for t in neutral.get('tools') or []],
        'named_by_request': table,
        'neutral_probe': NEUTRAL_PROBE,
        'system_prompt_sha16': hashlib.sha256(system.encode()).hexdigest()[:16],
    }


def comparable(doc):
    """The parts that describe the served request (not who generated it)."""
    return {k: doc.get(k) for k in ('export_version', 'tools', 'core',
                                    'named_by_request', 'system_prompt_sha16')}


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--aro', help='the aro binary (default: ARO_BIN, this checkout, PATH)')
    ap.add_argument('--out', type=Path, default=paths.SERVED_TOOLS_FILE)
    ap.add_argument('--check', action='store_true', help='exit 1 when the export is stale')
    args = ap.parse_args(argv)

    aro = resolve_aro(args.aro)
    if not aro:
        print('no `aro` binary — build one (swift build --product aro) or set ARO_BIN',
              file=sys.stderr)
        return 2
    doc = build_export(aro)
    if args.check:
        committed = json.loads(args.out.read_text()) if args.out.exists() else {}
        if comparable(committed) != comparable(doc):
            print(f'{args.out} is stale against {aro}: re-run '
                  f'Train/scripts/export_served_tools.py and regenerate the datasets.')
            return 1
        print(f'{args.out} matches what {aro} serves ({len(doc["tools"])} tools).')
        return 0
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(doc, indent=2, sort_keys=True, ensure_ascii=False) + '\n')
    print(f'wrote {args.out}: {len(doc["tools"])} tools, {len(doc["core"])} always attached')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
