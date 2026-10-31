#!/usr/bin/env python3
"""Post-training PDF report.

Collects the charts that best describe a training round (evaluation, post-release
validation, dataset balance, fine-tune / distillation loss, action coverage),
asks the local Qwen model (via `aro ask`) to write a short passage for each plus
a management summary and a conclusion, and writes a PDF to Train/logs/reports/.

Run with the training venv:  Train/.venv/bin/python3 Train/scripts/generate_training_report.py
A training round spans several dated run dirs; the newest version of each
artifact across Train/logs/charts/<date>/ is used.

Usage:
    generate_training_report.py [--days N] [--aro <path>]

Every location comes from lib/paths.py, so a rehearsal reports on its own
tree (output/rehearsal/) and writes no passages with the local model.
"""
import argparse
import csv
import json
import os
import subprocess
import sys
import textwrap
import time
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt          # noqa: E402
import matplotlib.image as mpimg         # noqa: E402
from matplotlib.backends.backend_pdf import PdfPages  # noqa: E402

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "Train" / "lib"))
import paths  # noqa: E402

RUN_ROOT = paths.CHARTS_DIR          # one <YYYY-MM-DD>/ per day of the round
REPORT_DIR = paths.REPORTS_DIR

# Charts that describe training quality, newest-first substring match.
# (substring, human title, what-this-chart-shows focus for the passage prompt)
CHARTS = [
    ("20_evaluation", "Model Quality: Base vs Fine-tuned",
     "per-task metrics comparing the fine-tuned model against the base model: syntax pass rate, answer-quality F1, and hallucination rate"),
    ("26_post_release_validation", "Post-Release Validation Gate",
     "the released model's pass/fail rate on aro-check code probes and whether each release gate (reply rate, empty-think, syntax pass, tool leak, URL contamination) cleared its threshold"),
    ("17_dataset_assembly", "Training Dataset Composition",
     "how many training samples of each task type were assembled after dedup and caps"),
    ("18_finetune", "Fine-tune Training Loss",
     "the training/validation loss curve of the supervised fine-tune over steps — lower and converging is better"),
    ("22_distillation", "Teacher → Student Distillation",
     "the distillation loss and acceptance as the small student model learns from the larger teacher"),
    ("10_action_coverage", "Action Verb Coverage",
     "how often each ARO action verb appears in the training corpus — a long tail means rare verbs are under-represented"),
]


def newest(substring, suffix, run_dirs):
    hits = []
    for d in run_dirs:
        for p in d.glob(f"*{substring}*{suffix}"):
            hits.append(p)
    return max(hits, key=lambda p: p.stat().st_mtime) if hits else None


def read_csv(path):
    if not path or not path.exists():
        return []
    with open(path, newline="") as f:
        return list(csv.DictReader(f))


def collect_facts(run_dirs):
    """Pull headline numbers for the summary/passages."""
    facts = {}
    # The student is the released model; NB22 grades it and the teacher on
    # the same held-out prompts.
    distill = paths.WORK_DIR / "06_distill" / "metrics.json"
    if distill.exists():
        try:
            d = json.loads(distill.read_text())
            for who, key in (("student_metrics", "syntax_pass_ft"),
                             ("teacher_metrics", "syntax_pass_base")):
                m = d.get(who) or {}
                if m.get("code_total"):
                    facts[key] = f"{m['code_pass'] / m['code_total']:.0%}"
            facts["student_model"] = d.get("student_model")
            facts["teacher_model"] = d.get("teacher_model")
        except Exception:
            pass
    # NB20 (opt-in teacher stages) grades fine-tuned against base.
    ev = read_csv(newest("20_evaluation", ".csv", run_dirs))
    for r in ev:
        if r.get("task_type") == "code_generation" and r.get("metric") == "syntax_pass_rate":
            facts["syntax_pass_ft"] = r.get("fine_tuned_score")
            facts["syntax_pass_base"] = r.get("base_score")
    hall = [r for r in ev if r.get("metric") == "hallucination_rate"]
    if hall:
        facts["hallucination_ft"] = hall[0].get("fine_tuned_score")
    # dataset stats live in work/05_dataset/stats.json, not the run dirs
    stats = paths.WORK_DIR / "05_dataset" / "stats.json"
    if not stats.exists():
        stats = newest("stats", ".json", run_dirs)
    if stats and stats.exists():
        try:
            s = json.loads(stats.read_text())
            facts["dataset_total"] = s.get("total")
            facts["task_counts"] = s.get("task_counts")
        except Exception:
            pass
    vl = read_csv(newest("pertask_val_loss", ".csv", run_dirs))
    sel = [r for r in vl if r.get("selected")]
    if sel:
        facts["selected_checkpoint"] = sel[-1].get("checkpoint")
    return facts


class LLM:
    def __init__(self, aro):
        self.aro = aro

    def ask(self, prompt, fallback=""):
        if paths.REHEARSAL:
            return fallback     # a rehearsal checks the report's wiring, not prose
        try:
            r = subprocess.run([self.aro, "ask", "--no-think", prompt],
                               capture_output=True, text=True, timeout=90)
            out = r.stdout.strip()
            return out if out else fallback
        except Exception:
            return fallback


def wrap(text, width=92):
    return "\n".join(textwrap.fill(p, width) for p in text.split("\n") if p.strip())


def text_page(pdf, title, body):
    fig = plt.figure(figsize=(8.27, 11.69))  # A4
    fig.text(0.08, 0.93, title, fontsize=20, fontweight="bold", va="top")
    fig.text(0.08, 0.86, wrap(body), fontsize=11, va="top", family="sans-serif")
    plt.axis("off")
    pdf.savefig(fig)
    plt.close(fig)


def notebook_coverage(run_dirs):
    """Per-notebook mining coverage written by 32_notebook_pairs.py.

    Not a chart file like the others — the notebook stage is a script, not a
    notebook, so it has no plot to drop in a run dir. The numbers are read
    from its coverage.json and drawn here.
    """
    path = paths.WORK_DIR / "32_notebooks" / "coverage.json"
    if not path.exists():
        path = newest("32_notebooks", ".json", run_dirs)
    if not path or not path.exists():
        return None
    try:
        return json.loads(path.read_text())
    except Exception:
        return None


def notebook_page(pdf, coverage, passage):
    """One page: verified vs. unverified cells per Learning notebook."""
    notebooks = coverage.get("notebooks", {})
    names = sorted(notebooks)
    verified = [notebooks[n].get("ok", 0) for n in names]
    unusable = [notebooks[n].get("code_cells", 0) - v
                for n, v in zip(names, verified)]

    fig = plt.figure(figsize=(8.27, 11.69))
    fig.text(0.08, 0.95, "Notebook Corpus Coverage (Learning/*.repl)",
             fontsize=16, fontweight="bold", va="top")
    ax = fig.add_axes([0.30, 0.45, 0.64, 0.45])
    positions = range(len(names))
    ax.barh(list(positions), verified, color="#2e7d32", label="mined")
    # One grey bar for four reasons, named in full because "not mined" on its
    # own reads as four regressions when nine of the course's cells are
    # `(* expect-error *)` and exist in order to fail. The per-reason split is
    # in coverage.json under each notebook's `coverage` key (GitLab #907).
    ax.barh(list(positions), unusable, left=verified, color="#bdbdbd",
            label="not mined (nondeterministic / failed /\nexpect-error / not reached)")
    ax.set_yticks(list(positions))
    ax.set_yticklabels([n.replace(".repl", "") for n in names], fontsize=6)
    ax.invert_yaxis()
    ax.set_xlabel("code cells", fontsize=8)
    ax.tick_params(axis="x", labelsize=7)
    ax.legend(fontsize=7, loc="lower right")
    fig.text(0.08, 0.39, wrap(passage), fontsize=10.5, va="top")
    pdf.savefig(fig)
    plt.close(fig)


def chart_page(pdf, title, img_path, passage):
    fig = plt.figure(figsize=(8.27, 11.69))
    fig.text(0.08, 0.95, title, fontsize=16, fontweight="bold", va="top")
    ax = fig.add_axes([0.06, 0.42, 0.88, 0.48])
    ax.imshow(mpimg.imread(str(img_path)))
    ax.axis("off")
    fig.text(0.08, 0.36, wrap(passage), fontsize=10.5, va="top")
    pdf.savefig(fig)
    plt.close(fig)


def main():
    ap = argparse.ArgumentParser()
    default_aro = os.environ.get("ARO_BIN") or next(
        (str(c) for c in (REPO / ".build" / "release" / "aro", REPO / ".build" / "debug" / "aro")
         if c.exists()), "aro")
    ap.add_argument("--aro", default=default_aro)
    ap.add_argument("--days", type=int, default=8, help="how many most-recent run dirs to scan")
    args = ap.parse_args()

    run_dirs = sorted([p for p in RUN_ROOT.glob("[0-9][0-9][0-9][0-9]-*") if p.is_dir()],
                      key=lambda p: p.name, reverse=True)[:args.days]
    if not run_dirs:
        raise SystemExit(f"no run dirs found under {RUN_ROOT}")
    label = run_dirs[0].name
    llm = LLM(args.aro)
    facts = collect_facts(run_dirs)
    REPORT_DIR.mkdir(parents=True, exist_ok=True)
    out_pdf = REPORT_DIR / f"training_report_{label}.pdf"

    print(f"[report] run={label} facts={facts}")

    # Management summary
    summary_ctx = (
        f"Trained model{' ' + facts['student_model'] if facts.get('student_model') else ''}: "
        f"syntax pass rate {facts.get('syntax_pass_ft')} "
        f"(reference {facts.get('teacher_model') or 'base'}: {facts.get('syntax_pass_base')}). "
        f"Hallucination rate: {facts.get('hallucination_ft')}. "
        f"Training dataset size: {facts.get('dataset_total')} samples. "
        f"Selected checkpoint: {facts.get('selected_checkpoint')}."
    )
    summary = llm.ask(
        "Write a 4-5 sentence management summary of this ARO language-model training round. "
        "Be concrete and non-technical. Data: " + summary_ctx,
        fallback=summary_ctx)

    with PdfPages(out_pdf) as pdf:
        text_page(pdf, f"ARO Model Training Report — {label}",
                  "MANAGEMENT SUMMARY\n\n" + summary + "\n\n\nKey figures\n" + summary_ctx)

        for sub, title, focus in CHARTS:
            img = newest(sub, ".png", run_dirs)
            if not img:
                continue
            extra = ""
            if sub == "17_dataset_assembly" and facts.get("task_counts"):
                extra = " Sample counts by task type: " + json.dumps(facts["task_counts"]) + "."
            elif sub == "20_evaluation":
                extra = (f" Syntax pass rate went {facts.get('syntax_pass_base')}→{facts.get('syntax_pass_ft')}; "
                         f"hallucination rate {facts.get('hallucination_ft')}.")
            passage = llm.ask(
                f"Write 2-3 sentences for a training report explaining ONLY the '{title}' chart. "
                f"This chart shows {focus}.{extra} "
                f"Describe what this specific chart tells us about training quality. "
                f"Do not restate unrelated overall metrics.",
                fallback=f"{title}: see chart.")
            chart_page(pdf, title, img, passage)
            print(f"[report] added {title} ({img.name})")

        coverage = notebook_coverage(run_dirs)
        if coverage:
            totals = coverage.get("totals", {})
            check = coverage.get("aro_check") or {}
            context = (
                f"{len(coverage.get('notebooks', {}))} Learning notebooks were "
                f"executed through `aro repl --json`; "
                f"{totals.get('ok')} of {totals.get('code_cells')} code cells "
                f"produced an output reproducible across "
                f"{coverage.get('repeats')} runs "
                f"({totals.get('nondeterministic')} were not reproducible, "
                f"{totals.get('failed')} failed or are deliberate errors). "
                f"Pairs by type: {json.dumps(coverage.get('pairs_by_type', {}))}."
                + (f" Of the ARO emitted in those pairs, {check.get('passed')}"
                   f"/{check.get('checked')} blocks pass `aro check`."
                   if check else ""))
            passage = llm.ask(
                "Write 2-3 sentences for a training report explaining ONLY the "
                "'Notebook Corpus Coverage' chart. It shows, per notebook of the "
                "ARO Learning course, how many code cells produced a verified "
                "reproducible output that became training data. Data: " + context,
                fallback=context)
            notebook_page(pdf, coverage, passage)
            print("[report] added Notebook Corpus Coverage")

        conclusion = llm.ask(
            "Write a 3-4 sentence conclusion for this ARO model training round, noting the main "
            "strength and the top area to improve next. Data: " + summary_ctx,
            fallback="Conclusion: training improved syntax validity; reduce hallucination next.")
        text_page(pdf, "Conclusion", conclusion)

    print(f"[report] wrote {out_pdf}")


if __name__ == "__main__":
    main()
