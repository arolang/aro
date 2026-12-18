# Fine-tuning a dedicated ARO model

What a model behind `aro ask` has to be, what it has to know about ARO, and
how it should be trained, evaluated and served — written from the language
(Proposals, the books, the wiki, CLAUDE.md) and the shipped CLI
(`Sources/AROAsk`), then held against the pipeline in this directory. The
last section is that comparison. Every improvement it names is filed as its
own GitLab issue under the `training` label.

## 1. The job

`aro ask` is an agent, not a completer. One request is a loop of up to 25
rounds over 19 built-in tools (plus the `aro_mcp_*` bridge): read the
project, write or edit a file, run `aro_check`, read the diagnostic, fix,
check again. The model is one half of a system whose other half — the
toolchain — is a perfect verifier for grammar and a good one for behaviour.
ARO-0092 §6 says it plainly: a small fine-tuned model plus a verifier beats a
large general model without one.

So the model has four jobs, and each is graded differently:

| Job | Example | What "right" means |
|---|---|---|
| **answer** | "Is `Update` a real action?" "What does Deliver do?" | true about *today's* language; refuses invented features |
| **write** | "REPL: sum these numbers", "an API for orders from this openapi.yaml" | runs, and computes what was asked |
| **fix** | a diagnostic + the file | the next `aro check` is green and nothing else changed |
| **drive tools** | any of the above in the agent loop | well-formed calls, right tool, checks before claiming success |

The fourth is not optional. A model that writes perfect ARO in a fence and
never calls `aro_check` is worse in this product than one that writes
mediocre ARO and checks it.

## 2. What the model must know about ARO

ARO is small, regular, and unlike anything in pre-training. That is the
opportunity — the space of correct programs is narrow and checkable — and the
danger: every "it's like Python" prior is wrong somewhere.

### 2.1 The grammar core

- One statement shape: `Verb [the] <result[: qualifier]> [as Type] prep [the] <object[: path]> [where …] [with …] [when …].`
  Bare, case-sensitive verb; nouns in angle brackets; final period; ten
  prepositions (`from for with to into against via on at by`). `in` and
  `through` are not prepositions.
- Feature sets `(Name: Business Activity) { … }`, triggered by name, never
  called: an `operationId`, `X Handler`, `repo Observer`, `File Event
  Handler`, `Socket Event Handler`, `Action` (callable as `Application.X`),
  `… Test`. Exactly one `Application-Start`.
- Immutable bindings — a new value needs a new name; the qualifier-as-name
  form (`<a-len: length>`) exists for exactly this.
- The qualifier namespace is closed (75 actions, 47 Compute qualifiers today;
  `aro actions`, `aro actions --qualifiers`). Plugins add `Handle.Verb` and
  `handle.qualifier`, nothing else.
- Control flow is guards and blocks: `when`, `match … otherwise`,
  `[parallel] for each`, `for <n> from a to b`, `while`, `Break.` No
  `if/else`, `try/catch`, `await`, method calls.
- Happy path only. Errors are the runtime's, reconstructed from the failing
  statement.
- REPL and notebooks take **bare statements**; an app takes feature sets. A
  `REPL:` prefix or "one line" in the request selects the first.

### 2.2 The two error classes

Every mistake a model makes in ARO is in one of two classes, and they need
different training signals.

**Caught by `aro check`** — grammar and vocabulary. Bracketed verbs
(`<Log> …`), invented verbs (`Process`, `Grant`, `Query`), wrong
prepositions, `Compute <s: sort>` (sorting is an action), invented
qualifiers (`round` → `fixed`, `money` → `as Currency`), a type in the
qualifier slot, `Map … with <expr>`, rebinding, `starts-with`, a space in
`Handler <status:paid>`. The verifier catches these, so they are cheap to
learn from: mutate a correct program, record the diagnostic, train the fix.

**Passes `aro check`, wrong at run time** — semantics. The model's own
release notes say it is "reliable on grammar, unreliable on semantics", and
measurement agrees: on the 10 007-pair corpus, 472 runnable blocks pass
`aro check` and fail when run. The recurring ones:

| Wrong | Right |
|---|---|
| `"Total: " + <n>` | `++` joins strings |
| `when <user> is null` after `Retrieve` | a miss binds `[]`; guard with `is empty` |
| expecting a 404 from an empty `Retrieve` | `Return a <NotFound: status> … when <user> is empty.` |
| `<xs: 0>` as the first element | index 0 is the **last**; `first` / `last` |
| `for <n> from 1 to 3` as 1,2,3 | exclusive; `1->3` is inclusive |
| `Compute the <p> from <a> and <b>` to combine | `Create the <p> with { a: <a>, b: <b> }` |
| `Extract the <title> from the <request: body>` | binds the whole body; `<request: body.title>` |
| `Emit` and expecting handlers to have run | `Deliver` awaits; `Store` waits for observers |
| `Publish` across business activities | visible only inside the same activity |
| a feature set named unlike the `operationId` | the route never fires |
| `Log <items: reverse>` | `Reverse the <r> for the <items>.` |

These need the **run** oracle (`aro run`, `aro test`, REPL output) and
preference pairs whose rejected side *passes* the checker — otherwise the
training signal is silent exactly where the model is weakest.

### 2.3 Where the truth lives, and where it does not

The project's priority order is Proposals → code → wiki → website → books,
but for training the order that matters is **what the binary does**. Every
written source carries stale text, and the model cannot tell stale from
current:

- ~210 proposal code blocks fail today's checker
  (`Scripts/doc-examples-baseline.txt`); ARO-0002 §4.4 alone has ~20
  bracketed-verb lines and invented verbs (`<Sum>`, `<Take>`, `<Distinct>`).
  The EBNF in ARO-0001/0006/0015 still writes verbs in brackets.
- The books are not covered by the doc-example checker (GitLab #836). The
  Language Guide teaches verbs in brackets (Ch4 §4.2), types in qualifiers
  (§4.3, ~33 lines), equality-only `where` (§4.8, App. C), a 404 from an empty
  `Retrieve` (Ch12, Ch30, Primer §3.6), invented verbs (App. C: `Grant`,
  `Deduct`, `Redirect`). AROByExample teaches `starts-with`.
- The wiki has invented verbs in Guide-Control-Flow (`Grant` ×10, `Deduct`,
  `Transfer`) and Reference-Statements (`Redirect`), and the status fallback
  that no longer exists.
- Prose carries history ("used to … until GitLab #NNN") — 19 instances in the
  Language Guide alone. A Q&A generator that keeps both halves teaches both
  behaviours.

A code block can be checked. A prose claim cannot, so prose from a source
with known stale passages must either be fixed at the source or filtered by
passage before it becomes a training target.

## 3. Data

### 3.1 The verification ladder

Every training target climbs as far up this ladder as its shape allows, and
the rung it reached travels with it as its weight:

1. FIXTRAIN lint + closed-namespace checks (milliseconds, catches known tics)
2. verbs and prepositions against the extracted catalogs
3. `aro check` (~50 ms per call, measured)
4. `aro run` with `ARO_NO_DEFER=1` and the output captured (~65 ms)
5. `aro test` against Given/When/Then (ARO-0015)
6. a person, for a stratified slice

Rungs 4–5 are the only ones that see semantics. A pair that cannot reach
them (a server, a prose answer) is not worthless, but it must not outweigh
one that did.

### 3.2 Sources, by trust

| Source | Trust | Why |
|---|---|---|
| Programs that pass `aro test` / run with expected output (`Examples/` with `expected.txt`, Learning cells run twice) | highest | executed |
| Hand-curated, check-validated material (`data/corpus/material`) | high | reviewed, but grammar-validated only |
| Toolchain-generated pairs (mutations with the real diagnostic, FIM from real files) | high | the oracle wrote the label |
| Real `aro ask` sessions: repairs, accepted edits, rejected answers | high, on-policy | the model's own mistakes on real requests |
| Teacher generations that pass check + run | medium | grows coverage; inherits teacher priors |
| Book/proposal/wiki Q&A | medium-low | prose cannot be checked; stale passages |
| git history diffs | low | supervision is a commit message |

### 3.3 Coverage

Task types, with the job they train: `code_generation` and `full_application`
(write), `repl_one_liner` (write, bare statements), `correction` and
`debugging` (fix), `syntax_qa` / `code_explanation` (answer),
`tool_calling` trajectories (drive tools), `fim`, `code_transformation`
(refactor), translation from Python/Go (write; no book has ground truth for
it, so pairs must be execution-equivalence-checked), plugin authoring in five
languages (ThePluginGuide). The weak domains the last eval measured —
conditionals 0 %, Throw 2 %, Publish 3 %, configuration 7 %, REST 19 %
(GitLab #797) — are where new data goes first.

Volume is not the lever. The 2026-08 probe found failures are ~10–15
systematic classes, not a long tail, and the corpus target that held up is
500–1 000 *verified* curated examples for the app/devops domain, grown in
batches aimed at the failing classes until the held-out pass rate plateaus.

### 3.4 On-policy data

The richest data is what the shipped model gets wrong on real requests,
because it is exactly the distribution it will see. `aro ask` already writes
`.context.repairs.jsonl` and `--export-training` re-validates and anonymises
it. Closing that loop — sample, verify, keep the verified fix, train, gate,
release, sample again — is the forge (`lib/forge/`, orchestrated by the ARO
application `scripts/forge/`, `training.sh --forge`; GitLab #946): the
candidate attempts tasks through the real `aro ask --json --batch`, the
deterministic judge grades every attempt rung by rung, and only rows the judge
passed reach the proxy and, behind `--train-student`, the student.

## 4. The format contract: train exactly what is served

A fine-tune learns a conditional distribution over a token sequence. If the
served sequence differs from the trained one, the model is evaluated
off-distribution on every request. The contract has six parts, and each must
be enforced by a test that compares the **rendered tokens** of a training row
with what the CLI sends:

1. the same system prompt, byte for byte, and the same fallback when no
   prompt file is found;
2. the same chat template, rendered with the same `tools=` schema block;
3. tool calls in the template's own `<tool_call>` format and tool results as
   `role: tool` (`<tool_response>`), not prose in a user turn;
4. the same history shape the backend sends on round 2+ (including the
   assistant's own calls);
5. the same thinking control (`enable_thinking` / `/no_think`) in both modes;
6. a training sequence length that covers a served multi-round conversation
   (the first served turn is already ~5–6k tokens).

## 5. Training recipe

- **Base**: a dense model (sparse models transfer worse to a new domain and
  every recorded training failure here was MoE-specific). Qwen3-8B is the
  incumbent; `base_model_ab.py` decides against Qwen3-14B,
  Qwen2.5-Coder-14B and Seed-Coder-8B on the functional benchmark.
- **One supervised mixture, one adapter.** Train every task type together,
  weighted by verification rung, ordered by the curriculum (one statement →
  one feature set → several files → repairs). Sequential LoRA "boosters"
  fused one after another forget what the previous one taught and make the
  regressions unattributable.
- **Capacity to match the job.** A new language is not a style transfer:
  LoRA rank 8 on 16 layers is a style-transfer budget. Sweep rank (8 → 64)
  and target modules (attention + MLP, all layers), or full fine-tune the 8B,
  and let the functional benchmark decide.
- **Mask the prompt.** Loss on the assistant tokens only; a 2 k-token system
  prompt repeated on every row is otherwise most of the gradient.
- **Then preference/RL on the verifier.** DPO with length-matched pairs whose
  rejected side is the same program with one thing wrong — including
  check-passing semantic mistakes graded by execution — then rejection
  sampling/RFT on the student's own samples with the execution result as the
  reward (`37_best_of_n_rft.py` has the mechanism).
- **Distillation is data, not logits.** The teacher generates; the toolchain
  filters; the student trains. That makes the teacher replaceable by any
  stronger generator without touching the student recipe.

## 6. Evaluation

- **Through the served path.** The release gate must measure the model the
  way `aro ask` runs it — the same prompt assembly, tools and backend — or
  the gate measures a different system from the one users get.
- **Execution-graded, per job.** `functional_eval` (run output / `aro test`)
  for write and fix, a must-include/must-not-include rubric for answer, a
  tool-trajectory check for drive-tools. Report per job; a headline number
  hides a model that writes well and cannot debug.
- **Large enough to decide.** Wilson intervals, McNemar against the previous
  release, and enough tasks per job that a 5-point change is visible
  (~200–300 per job, not 26 overall).
- **Frozen and unmineable.** `data/eval/benchmark` with its `.never-mine`
  marker; generators of new training data never read it.

## 7. Serving

- **Prefix caching is the first latency lever.** Every request is ~5–6k tokens
  of system prompt + tool schemas followed by a short user turn, and a tool
  loop sends that prefix up to 25 times. Prefill dominates; a cached prefix
  removes most of it.
- **Stream** tokens, keep the model **resident** across invocations (a
  one-shot `aro ask` reloads ~7 GB today), **quantize** to the smallest format
  the promotion gate cannot tell apart (4-bit DWQ or mixed 4/6-bit), add a
  small **draft model** for speculative decoding — ARO's regularity makes
  acceptance high.
- **Control thinking**: no-think for one-liners and fixes, think for new
  applications; train both modes explicitly.
- **Every backend gets a model it can load**: MLX safetensors on Apple
  Silicon, GGUF for llama.cpp on Linux.
- **Measure**: time to first token, prefill tokens, decode tokens/s per
  request, so each change above has a number.

## 8. The current pipeline, held against this

Scored ✅ in place · ⚠️ partly · ❌ missing or contradicting. Issue numbers are
in the GitLab tracker under the `training` label.

| Area | State | Finding |
|---|---|---|
| Verification ladder | ✅ | lint → catalogs → check → run → test exist (`revalidate_corpus --run`, `aro_oracle`, `functional_eval`) |
| Frozen benchmark, leakage gate | ✅ | 301 prompts, sha-versioned, never-mine marker, test-enforced |
| Stats on pass rates | ✅ | Wilson intervals, McNemar gate, loop refuses indistinguishable rounds |
| Provenance, reproducibility | ✅ | session ids, pinned stack, committed run records |
| Dense base, inference-only teacher | ✅ | decided in config; A/B harness exists |
| Train = serve: system prompt | ❌ | three different prompts: trained (`build_system_prompt`, ~2.1k tok), bundled on HF (pre-#808, ~3.5k tok), and the baked-in fallback users actually get (~1.3k tok), because the CLI looks for the bundled file in a cache layout its own downloader does not use |
| Train = serve: tools | ✅ | every student-path row is rendered by `lib/served_format.py` from `data/served/ask_tools.json`, exported from `aro ask --dump-request` (`scripts/export_served_tools.py`): the served prompt, the tools `ToolScope.relevant` would attach to that row, calls as `tool_calls`, results as `role: tool`; the trainer reproduces `ChatTemplateParityTests`' expected render byte for byte, and the prompt's tool signatures are read off the served schemas (#919) |
| Train = serve: history | ❌ | the MLX backend drops the assistant's own tool calls from history on round 2+ |
| Train = serve: length | ✅ | `max_seq_len` is the served window (8192, the manifest's `context_length`, checked against `ModelManager.swift`); the served first turn measures ~3.8k tokens (16 core tools, #937) and each tool round adds to it; an over-length row is first recovered by splitting it at assistant-turn boundaries into the prefixes that fit (#964 — the longest rows are the hardest, so they are not lost whole), and what no prefix of fits is dropped and counted per `length_policy`, with a histogram and per-task drop rates in stats.json — never truncated (#925); the assembly stage fails if the drop rate exceeds `seq_length.MAX_DROP_RATE` (#964) |
| Train = serve: thinking | ✅ | `lib/thinking_control.py`: templated traces dropped, no-think for one-liners/completions/Q&A, think where a real repair-loop trace exists (`34_thinking_pairs.py`, stage 14c); a fraction of each mode carries the exact `/no_think ` prefix the CLI sends; NB22 reports think-stall rate and median generated tokens per job (#926). `enable_thinking` is still never passed by the bridge, so it is not trained |
| Prompt masking | ✅ | `--mask-prompt` on every `mlx_lm lora` call; `HPARAMS[*]['mask_prompt']` and `check_hparams.py` fail CI on a call or row without it (#922) |
| One mixture, one adapter | ⚠️ | NB22 trains one adapter on one mixture (corpus + teacher + material + thinking + conversation at `config.STUDENT_MIXTURE` shares, curriculum-ordered) and fuses once; the slices are evaluation strata. The A/B against the chain (`ARO_TRAIN_BOOSTER_CHAIN=1`) on `functional_eval` has not been run (#923), and the shares themselves are still priors that `scripts/mixture_sweep.py` measures (#966) — neither sweep has been run yet |
| Capacity | ⚠️ | rank, blocks, scale, target modules and full FT are HPARAMS knobs checked by `check_hparams.py` and carried to mlx_lm by one builder (`lib/student_training.py`); the student defaults to rank 64 on every block and every linear (rsLoRA scale 7.07, ~175M parameters); `scripts/capacity_sweep.py` measures the grid on the functional benchmark — the sweep on the 8B has not been run (#924) |
| Semantic negatives | ⚠️ | `35_preference_pairs` (stage 16f) builds run-graded pairs for ten check-passing mistakes into `output/work/preference/semantic_pairs.jsonl`, with a `semantic:<class>` benchmark stratum per mistake; HTTP-only mistakes (`operationId` mismatch, `Extract … from <request: body>`) and `Publish` scope have no mutator yet, and the preference pass has to read the file |
| Stale prose sources | ⚠️ | every doc miner (04, 06, 10, 29) filters by passage through `lib/stale_prose.py`: denylisted passages (`data/corpus/stale_passages.json`), passages whose code is baselined or fails `aro check`, and history sentences are left out; the denylist is hand-kept and only as complete as the last audit |
| On-policy data | ⚠️ | repair log export exists, but the chat repair logger records the first *repair attempt* as `broken_output` and never logs first-try fixes |
| Self-improving loop | ⚠️ | `training.sh --forge` (#946): prober (mutations, repair mutations, cookbook taxonomy, `plan.md`, opt-in repair seeds; never the benchmark) → actor (`aro ask --json --batch`, sandboxed, cached) → judge (verdict per rung, no model) → repairer (self, teacher, human queue) → curator (served format, benchmark/corpus dedup, caps, anchors, generated-share ceiling) → proxy → student behind `--train-student` → served-path gate, promotion behind `--approve`; failure-class ledger with intervals. Orchestrated by an ARO application. Measured once on a 0.6B actor (M1); no unattended multi-round run on the student yet. The human queue is a SOLARO view: `lib/forge/queue.py` publishes it as the editable `human_queue.store` and `queue ingest` takes a reviewer's decisions into `data/corpus/material` (#946 M4) |
| Translation ground truth | ⚠️ | `39_translation_pairs` (stage 16d): the teacher writes Python/Go for a verified ARO program and the pair is kept only on identical output; a `translation` benchmark stratum grades the same way. Yield is unmeasured at scale (smoke: 6 of 14 teacher calls kept) |
| NL → application, tests, plugins | ⚠️ | `36_full_application_pairs` (stage 16c): plan.md → whole application from Examples (verified by check + run against expected.txt + tests), ARO-0015 test pairs (existing, and teacher-written ones kept only when they kill a semantic mutant), `aro new plugin` scaffolds built and loaded; mutating applications into every `aro check` diagnostic class is not done here |
| Eval through served path | ❌ | NB26/NB27 render prompts in Python without `tools=`; the gate never measures what users run |
| Eval size | ⚠️ | functional benchmark: 26 tasks over three jobs |
| Inference: prefix cache, streaming, residency | ❌ | none on MLX; every tool round re-prefills; one-shot reloads ~7 GB |
| Inference: Linux | ❌ | no GGUF is published; llama-server is pointed at `config.json` |
| Inference: speculative / quantization study | ❌ | 6-bit gs32 chosen once; no draft model |
| Telemetry | ❌ | counts only; no TTFT, prefill tokens, tokens/s |
| Training speed | ⚠️ | GPU-days end to end; long generation stages (NB11 ~37 h, NB29 26–44 h) regenerate from scratch; no cheap proxy for data ablations; the repeated system prompt is most of each row's tokens |

## 9. Filed improvements

One GitLab issue per improvement, filed 2026-10-30.

**Model quality as a copilot**

- #919 train rows are not rendered the way `aro ask` serves them (tools block, `<tool_call>`, `role: tool`)
- #920 three system prompts: trained, bundled, served
- #921 native MLX backend drops the assistant's tool calls from history
- #922 boosters NB23/NB24 train on the system prompt (no `--mask-prompt`)
- #923 one mixture SFT instead of the sequential booster fuse chain
- #924 adapter capacity sweep (LoRA rank 8 / 16 layers everywhere)
- #925 `max_seq_len` 4096 is shorter than one served turn
- #926 thinking mode: train no-think and think with the serve-time switch
- #927 preference pairs for check-passing semantic mistakes, graded by execution
- #928 stale prose in Book/wiki/proposals is mined as fact
- #929 execution-verified Python/Go → ARO translation pairs
- #930 repair log mislabels `broken_output` and drops first-try fixes
- #931 release gate does not measure the served path
- #932 functional benchmark too small to gate per job

**Inference performance**

- #934 no prompt/KV-cache reuse on MLX (measured 12.0 s cold vs 0.59 s cached prefill)
- #935 stream tokens
- #936 keep the model resident across one-shot invocations
- #937 cut the ~6–7k-token first-turn prefix
- #938 quantization study (DWQ, mixed precision, KV-cache bits)
- #939 speculative decoding with an ARO-tuned draft model
- #940 publish a GGUF, so Linux works
- #941 token-budget fallback and missing `maxTokens`
- #942 latency telemetry

**Training speed**

- #933 the "inference-only" teacher is still LoRA-trained by NB07/NB11/NB21
- #943 content-addressed caching of generation stages
- #944 batched / parallel teacher generation
- #945 proxy-model loop for data ablations

**The self-improving loop:** #946 — `lib/forge/` (components),
`scripts/forge/` (the ARO orchestrator), `training.sh --forge`; README
"The forge". M1 (a judged round end to end) and M2 (prober, repairer, curator,
proxy per round, unattended) are in place; M3 (student training and served-path
gating per round, promotion behind `--approve`) is wired and untested on the 8B;
M4's ingestion of exported repair logs is `--feedback`, and its SOLARO review
view is `lib/forge/queue.py`: `queue publish` renders the queue as the editable
`human_queue.store`, and `queue ingest` takes a reviewer's decisions into
`data/corpus/material`.
