"""The forge: a self-improving loop for `aro-coder` (GitLab #946).

`aro ask` attempts real tasks, the ARO toolchain judges every attempt, and only
verified work goes back into training. The model never grades itself.

    Prober ─▶ Actor ─▶ Judge ─▶ Repairer ─▶ Curator ─▶ Trainer ─▶ Gate ─▶ Release
      ▲      (aro ask  (lint, catalog, check,  (self-repair,  (SFT, pairs,  (proxy,   (served
      │       --json    run, test, rubric,      teacher,       RFT, caps,    student)  path,
      │       --batch)  trajectory)             human queue)   anchors)                McNemar)
      └──────────────────── failure-class ledger ◀──────────────────────────────────────┘

One module per component, each a library call with a file contract, so the
same boundaries serve two orchestrators: the ARO application in
`Train/scripts/forge/` (events, repositories, `parallel for each`) and the
in-process fallback `python -m forge round` (`cli.py`). Every component reads
and writes the round directory `output/forge/<round>/` (`state.py`); nothing is
passed only in memory, so a round can be resumed from the step that died and
the ARO application never has to hold a sample.

    probe   → tasks.jsonl        prober.py   (never reads the benchmark)
    act     → samples.jsonl      actor.py    (real `aro ask --json --batch`)
    judge   → verdicts.jsonl     judge.py    (deterministic verdict vector)
    repair  → repairs.jsonl      repairer.py (every repair re-judged)
    curate  → data/*.jsonl       curator.py  (served format, dedup, caps)
    train   → trainer.json       trainer.py  (proxy; student behind a flag)
    gate    → gate.json          gate.py     (release_gate on the served path)
    ledger  → ../ledger.json     ledger.py   (per class, per round, interval)
"""

JOBS = ('write', 'fix', 'question', 'tools')
