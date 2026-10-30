#!/usr/bin/env python3
"""Quantization study: which release format can the gate not tell from bf16? (GitLab #938)

Quantizes one fused bf16 model several ways and measures each the same way:

  * size on disk, and prefill / decode tok/s and peak memory on one fixed
    `aro ask`-shaped prompt (system prompt + a benchmark task);
  * perplexity on held-out chat rows, answer tokens only;
  * the functional benchmark per job (write / fix / question / tools), on the
    in-process model path or — with `--served` and a binary that has
    `aro ask --json` — through `aro ask` itself (`served_eval`);
  * an exact McNemar test per job against the bf16 model on the same tasks
    (`release_gate`), which is the decision: the recommended format is the
    smallest one that no job can tell apart from bf16 at alpha 0.05.

and, separately, the KV-cache arm: the chosen format again with
`kv_bits=8` and `4` (`max_kv_size` set to the window), which halves or
quarters cache memory in a long agent session.

Every format lands in `Train/logs/experiments.db` as a `quant_study` run, and
the table goes to `<out>/quant_study.json` and `.md` for the model card.

    # the study the issue asks for, on the 8B student (hours; needs the GPU):
    python3 Train/scripts/quant_study.py \\
        --source Train/output/models/conversation/fused \\
        --heldout Train/output/work/05_dataset/test.jsonl \\
        --calibration Train/output/work/05_dataset/valid.jsonl \\
        --suite release --kv-bits 8,4

    # a rehearsal on a toy (minutes):
    python3 Train/scripts/quant_study.py --source <tiny bf16 dir> \\
        --formats 4bit-gs64,mixed_4_6 --suite core --limit-per-job 3 --ppl-rows 8

The shipped default (`config.RELEASE_QUANT`, 6-bit gs32) changes only on the
student's numbers; set `ARO_RELEASE_QUANT=<format>` to ship another.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

LIB = Path(__file__).resolve().parents[1] / 'lib'
sys.path.insert(0, str(LIB))

import paths  # noqa: E402
import quantization  # noqa: E402
import release_gate  # noqa: E402

JOBS = ('write', 'fix', 'question', 'tools')
REFERENCE = 'bf16'
DEFAULT_OUT = paths.WORK_DIR / 'quant_study'
SPEED_MAX_TOKENS = 128


def _per_job_metrics(flag='study_pass'):
    return [release_gate.Metric(f'{job}_pass_rate', flag, True, 'all',
                                required=False, job=job) for job in JOBS]


def rows_for_gate(fn_rows):
    """functional_eval rows → the per-task flags release_gate pairs on."""
    return [{'id': r['id'], 'job': r.get('job', 'write'), 'study_pass': bool(r['passed'])}
            for r in fn_rows if r.get('passed') is not None]


def compare(candidate_rows, reference_rows, label):
    """Paired McNemar per job against the bf16 rows. Returns (passed, report)."""
    report = release_gate.evaluate({'results': candidate_rows},
                                   {'results': reference_rows},
                                   baseline_version=label,
                                   metrics=_per_job_metrics())
    return report.passed, report


def recommend(results):
    """The smallest format no job can tell from bf16, or None.

    None as well when the bf16 reference passes nothing: then every format
    is "indistinguishable" from it and the comparison has measured nothing
    (a toy rehearsal does exactly this).
    """
    ref = next((r for r in results if r['format'] == REFERENCE), None)
    if ref is not None and not ref.get('pass_rate'):
        return None
    ok = [r for r in results if r['format'] != REFERENCE and r.get('kv_bits') is None
          and r.get('indistinguishable')]
    return min(ok, key=lambda r: r['size_bytes'])['format'] if ok else None


def select_tasks(functional_eval, suite, jobs, limit_per_job):
    tasks = functional_eval.load_tasks(suite=suite, jobs=jobs)
    if limit_per_job:
        out, seen = [], {}
        for t in sorted(tasks, key=lambda t: t.get('id') or ''):
            j = t.get('job', 'write')
            if seen.get(j, 0) < limit_per_job:
                out.append(t)
                seen[j] = seen.get(j, 0) + 1
        tasks = out
    return tasks


def measure(model_dir, label, args, tasks, system_prompt, heldout_rows,
            kv=None, log=print):
    """Load one format and measure it. Returns a result dict + gate rows."""
    import functional_eval
    from mlx_lm import generate, load

    kv = kv or {}
    t0 = time.time()
    model, tokenizer = load(str(model_dir))
    out = {'format': label, 'model_dir': str(model_dir),
           'size_bytes': quantization.size_bytes(model_dir),
           'kv_bits': kv.get('kv_bits'), 'load_seconds': round(time.time() - t0, 1)}

    if heldout_rows and not kv:
        out['perplexity'] = quantization.perplexity(model, tokenizer, heldout_rows)

    def chat(prompt):
        msgs = [{'role': 'system', 'content': system_prompt},
                {'role': 'user', 'content': prompt}]
        return tokenizer.apply_chat_template(msgs, tokenize=False,
                                             add_generation_prompt=True)

    speed_prompt = chat(tasks[0]['prompt'] if tasks else 'Write an ARO hello world.')
    prefill, decode, peak = quantization.speed(model, tokenizer, speed_prompt,
                                               max_tokens=SPEED_MAX_TOKENS, **kv)
    out.update(prefill_tps=prefill, decode_tps=decode, peak_memory_gb=peak)

    if args.served:
        import served_eval
        generate_fn = served_eval.ServedPathEvaluator(model_dir, mode=args.served_mode)
        out['evaluator'] = generate_fn.describe()
    else:
        def generate_fn(prompt):
            return generate(model, tokenizer, prompt=chat(prompt),
                            max_tokens=args.max_tokens, verbose=False, **kv)
    summary, fn_rows = functional_eval.run_benchmark(tasks, generate_fn)
    out['pass_rate'] = (summary.get('pass_rate') or {}).get('rate')
    out['by_job'] = {j: b.get('rate') for j, b in (summary.get('by_job') or {}).items()}
    out['n_by_job'] = {j: b.get('n') for j, b in (summary.get('by_job') or {}).items()}
    log(f'[study] {label}: {out["size_bytes"] / 1e9:.2f} GB  ppl={out.get("perplexity")}  '
        f'decode={decode} tok/s  pass={out["pass_rate"]}')
    del model
    return out, rows_for_gate(fn_rows)


def record(result, args, db_path=None):
    try:
        import experiment_db
    except Exception:       # bookkeeping never fails a study
        return None
    spec = quantization.FORMATS.get(result['format'], {'name': result['format']})
    return experiment_db.record_run(
        'quant_study',
        config={'format': result['format'], 'spec': spec, 'kv_bits': result.get('kv_bits'),
                'max_kv_size': args.max_kv_size if result.get('kv_bits') else None,
                'suite': args.suite, 'served': bool(args.served),
                'source': str(args.source)},
        metrics={k: v for k, v in result.items()
                 if k in ('size_bytes', 'perplexity', 'prefill_tps', 'decode_tps',
                          'peak_memory_gb', 'pass_rate', 'by_job', 'n_by_job',
                          'indistinguishable', 'mcnemar')},
        artifacts={'model_dir': result['model_dir']},
        run_name=f'quant_study-{result["format"]}' + (
            f'-kv{result["kv_bits"]}' if result.get('kv_bits') else ''),
        db_path=db_path)


def markdown(results, recommended):
    def f(v, fmt):
        return fmt.format(v) if isinstance(v, (int, float)) else '—'

    lines = ['| Format | Size | Perplexity | Prefill tok/s | Decode tok/s | '
             + ' | '.join(JOBS) + ' | vs bf16 |',
             '|---' * (6 + len(JOBS)) + '|']
    for r in results:
        name = r['format'] + (f' + kv{r["kv_bits"]}' if r.get('kv_bits') else '')
        verdict = ('reference' if r['format'] == REFERENCE and not r.get('kv_bits')
                   else ('indistinguishable' if r.get('indistinguishable') else 'REGRESSION'))
        lines.append(f'| {name} | {f(r["size_bytes"] / 1e9, "{:.2f} GB")} | '
                     f'{f(r.get("perplexity"), "{:.3f}")} | {f(r.get("prefill_tps"), "{:.0f}")} | '
                     f'{f(r.get("decode_tps"), "{:.1f}")} | '
                     + ' | '.join(f((r.get('by_job') or {}).get(j), '{:.1%}') for j in JOBS)
                     + f' | {verdict} |')
    lines.append('')
    lines.append(f'Recommended (smallest format no job can tell from bf16): '
                 f'**{recommended or "none — keep the current default"}**')
    return '\n'.join(lines) + '\n'


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--source', required=True, help='fused bf16 model directory')
    ap.add_argument('--formats', default=','.join(quantization.STUDY_FORMATS))
    ap.add_argument('--out', default=str(DEFAULT_OUT))
    ap.add_argument('--heldout', default=str(paths.WORK_DIR / '05_dataset' / 'test.jsonl'),
                    help='chat jsonl for perplexity (held out from training)')
    ap.add_argument('--calibration', default=str(paths.WORK_DIR / '05_dataset' / 'valid.jsonl'),
                    help='chat jsonl DWQ calibrates on')
    ap.add_argument('--ppl-rows', type=int, default=200)
    ap.add_argument('--suite', default='release', choices=('core', 'release'))
    ap.add_argument('--jobs', default=','.join(JOBS))
    ap.add_argument('--limit-per-job', type=int, default=None)
    ap.add_argument('--max-tokens', type=int, default=600)
    ap.add_argument('--kv-bits', default='', help='e.g. 8,4: the KV-cache arm')
    ap.add_argument('--max-kv-size', type=int, default=8192,
                    help='aro ask\'s window; the rotating cache size for the KV arm')
    ap.add_argument('--system-prompt', default=str(paths.RELEASE_DIR / 'aro_system_prompt.txt'))
    ap.add_argument('--served', action='store_true',
                    help='grade through `aro ask` (served_eval) instead of in-process')
    ap.add_argument('--served-mode', default=None, choices=(None, 'json', 'text', 'mlx'))
    ap.add_argument('--dwq-samples', type=int, default=quantization.DWQ_DEFAULTS['num_samples'])
    ap.add_argument('--db', default=None, help='experiments.db (default: Train/logs)')
    args = ap.parse_args(argv)

    import functional_eval

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    formats = [f for f in args.formats.split(',') if f]
    for f in formats:
        quantization.spec(f)                       # fail before hours of work
    jobs = [j for j in args.jobs.split(',') if j]
    tasks = select_tasks(functional_eval, args.suite, jobs, args.limit_per_job)
    sp = Path(args.system_prompt)
    system_prompt = sp.read_text() if sp.exists() else ''
    if not system_prompt:
        print(f'[study] no system prompt at {sp} — generating without one')
    heldout = (quantization.chat_rows(args.heldout, limit=args.ppl_rows)
               if Path(args.heldout).exists() else [])
    print(f'[study] {len(tasks)} tasks, {len(heldout)} held-out rows, formats: {formats}')

    results = []
    ref, ref_rows = measure(args.source, REFERENCE, args, tasks, system_prompt, heldout)
    results.append(ref)
    record(ref, args, args.db)

    by_name = {}
    for name in formats:
        s = quantization.spec(name)
        dest = out_dir / name
        overrides = {'num_samples': args.dwq_samples}
        if s.get('dwq'):
            quantization.quantize(args.source, dest, s, calibration=args.calibration,
                                  dwq_overrides=overrides)
        else:
            quantization.quantize(args.source, dest, s)
        r, rows = measure(dest, name, args, tasks, system_prompt, heldout)
        ok, report = compare(rows, ref_rows, REFERENCE)
        r['indistinguishable'] = ok
        r['mcnemar'] = {k: {kk: v.get(kk) for kk in ('regressions', 'repairs', 'p', 'verdict')}
                        for k, v in report.metrics.items()}
        results.append(r)
        by_name[name] = dest
        record(r, args, args.db)

    recommended = recommend(results)
    kv_target = recommended or (formats[0] if formats else None)
    for bits in [int(b) for b in args.kv_bits.split(',') if b]:
        if kv_target is None:
            break
        kv = {'kv_bits': bits, 'kv_group_size': 64, 'max_kv_size': args.max_kv_size}
        r, rows = measure(by_name[kv_target], kv_target, args, tasks, system_prompt,
                          heldout, kv=kv)
        ok, report = compare(rows, ref_rows, REFERENCE)
        r['indistinguishable'] = ok
        results.append(r)
        record(r, args, args.db)

    summary = {'source': str(args.source), 'suite': args.suite, 'n_tasks': len(tasks),
               'recommended': recommended, 'results': results}
    (out_dir / 'quant_study.json').write_text(json.dumps(summary, indent=2, default=str))
    (out_dir / 'quant_study.md').write_text(markdown(results, recommended))
    print(markdown(results, recommended))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
