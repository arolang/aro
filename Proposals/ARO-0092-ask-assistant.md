# ARO-0092: The `aro ask` Assistant

* Proposal: ARO-0092
* Author: ARO Language Team
* Status: **Implemented**
* Requires: ARO-0034, ARO-0084

## Abstract

`aro ask` is a coding assistant that ships inside the `aro` binary and runs a
local language model. It reads and writes files in the project, runs the
toolchain, searches the specification, and answers in ARO. This proposal
specifies its backends, its tools, its approval model, and the `.context` file
it keeps.

It supersedes ARO-0084, which specified `aro lm` — a prompt-in, text-out
subcommand with no tools, removed in 0.10.0. Until now the shipped assistant had
no proposal at all (GitLab #833), which is a gap worth naming: `aro ask` writes
files and executes shell commands, so its boundaries belong in the
specification rather than only in `--help`.

## Motivation

ARO's vocabulary is closed and its grammar is regular, so a model can be held to
it — and, unusually, *checked*. `aro check` knows every preposition and every
qualifier and names the closest match when one is wrong, which makes it a real
oracle rather than a similarity score. That is the bet `aro ask` is built on: a
small fine-tuned model plus a verifier beats a large general model with none.

The alternative — copying documentation into a cloud assistant — fails twice
over. The assistant does not know the language, and the project's own files are
what it most needs to see.

## 1. Invocation

```bash
aro ask                              # interactive REPL
aro ask "write a feature set that greets a user"
aro ask /fix ./MyApp/main.aro
aro ask /plugin my-analytics
aro ask /docs ./MyApp
```

| Flag | Meaning |
|------|---------|
| `--model <id>` | Model identifier; default `ARO-Lang/aro-coder-6bit` |
| `--yes` | Approve every tool call without prompting |
| `--no-mcp` | Do not connect to any MCP server |
| `--temperature <t>` | Sampling temperature, default `0.2` |
| `--max-tokens <n>` | Cap every generation of the turn at `n` tokens (default: what the context budget allows, up to 16 384); an answer may be cut short |
| `--max-rounds <n>` | At most `n` tool-call rounds per turn, default `25` |
| `--seed <n>` | Sample from seed `n` instead of the clock (§2.7); `$ARO_ASK_SEED` does the same, and the flag wins |
| `--verbose` | Print backend chatter and the raw output, `<think>` blocks included |
| `--no-think` | Disable the model's thinking mode for this turn |
| `--file <path>` | Treat this file as "the open file"; its content is injected into every request |
| `--read-only` | Withhold the tools that write or execute; the model explains the change instead |
| `--stats` | After the answer, print what the run cost and what the harness corrected (stderr) — §2.3 |
| `--json` | One-shot, for machines: print the turn as one JSON object (§7) |
| `--serve [--idle-timeout <s>]` | Keep the model loaded for one-shot invocations — §2.6 |
| `--no-resident` | Load the model in-process even when a server is running — §2.6 |
| `--no-stream` | Print the answer when it is finished instead of as it is generated — §2.5 |
| `--telemetry-log <file>` | Append one JSON line per generation to `<file>` (also `$ARO_ASK_TELEMETRY_LOG`) — §2.3 |
| `--dump-request` | Print the first request the prompt would send — messages and tool schemas, as JSON — and exit without loading a model |
| `--export-training <dir>` | Export `.context.repairs.jsonl` as training seeds (§5.1) |

In the REPL, `/file <path>` changes the focused file and `/clean` discards the
conversation.

## 2. Backends

Inference is delegated to a local runner speaking an OpenAI-compatible
`/v1/chat/completions` dialect. Selection is automatic, in this order:

1. `$ARO_ASK_ENDPOINT` — any OpenAI-compatible URL;
2. native MLX on Apple Silicon;
3. `llama-server` (GGUF via llama.cpp), downloaded on first use.

The model is fetched on first run and cached. `aro ask` is not available on
Windows (GitLab #701).

Every backend renders the same prompt from the same conversation. The native
MLX backend renders it in-process through the model's `chat_template.jinja`;
the others send OpenAI JSON and the server renders it. So that the two agree
byte for byte:

- an assistant turn carries its `tool_calls`, with the arguments as the string
  the model generated, and the template re-renders them as `<tool_call>`
  blocks; tool results are `role: tool`;
- tool schemas are serialised the way Python's `json.dumps(…, sort_keys=True,
  ensure_ascii=False)` writes them, on MLX by the backend and on the wire by a
  key-sorted encoder;
- generation is read token by token, so a `<tool_call>` span always reaches the
  call parser.

`ChatTemplateParityTests` holds the MLX rendering of a multi-round conversation
to a reference produced by jinja2.

### 2.1 The context window

The model manifest states the context window (8 192 tokens for
`aro-coder-6bit`). Every request — the answer, each corrective retry, each
self-repair attempt, the compaction summary, `/fix` — is sent with a
`max_tokens` ceiling equal to what the window has left after the prompt, capped
at 16 384. The prompt is priced as sent, tool schemas included: from the last
exact count the backend reported, plus an estimate for what was added since.

When less than 512 tokens would be left, the conversation is shrunk first —
earlier tool results are elided down to their paths, then older turns are
summarised — and if it still does not fit the request is refused with the
numbers and a suggestion to `/clean`. A request is never sent without a
ceiling. The native MLX backend enforces the window itself on the exact token
count; `llama-server` is started with it as `--ctx-size`.

### 2.2 The prompt cache

The native MLX backend keeps the KV cache of its last generation together with
the tokens it holds. A new prompt is fed to the model only from the first token
where it differs from them: the next tool round reuses the previous round's
prompt, and a new conversation reuses the system prompt and tools block. The
transient OPEN PROJECT and OPEN FILE blocks are placed just before the latest
user turn, after the stable history, so editing a file does not invalidate it.
`ARO_ASK_NO_PROMPT_CACHE=1` disables the cache. `llama-server` is started with
`--cache-reuse 256`. Telemetry reports the reused tokens as `cached_tokens`.

### 2.3 Telemetry

Every generation is measured where it runs and recorded as a round:

| Field | Meaning |
|---|---|
| `kind` | `answer`, `retry:no-think`, `retry:code-only`, `retry:tool-call-nudge`, `repair`, `summary`, `fix`, `fix:handler` |
| `round` | Tool-call round within the turn, from 0 |
| `backend`, `model`, `model_revision` | Who generated it; the revision is the commit the model was downloaded at |
| `prompt_tokens`, `cached_tokens` | Prompt length, and how much of it came from a prompt cache |
| `prefill_s`, `ttft_s` | Reading the prompt; request start to first generated token |
| `ttfvt_s` | Request start to the first token a reader can see (§2.5) |
| `generated_tokens`, `decode_tok_s` | Output length and decode speed |
| `total_s` | Request start to reply |

The native MLX backend measures all of them; llama-server's own `timings` fill
them in for that backend; a remote endpoint gives what its `usage` says.
`--stats` prints the totals; `--telemetry-log` appends the rows as JSON lines.
The release gate records the median and p90 wall time per benchmark job next
to the pass rates, and refuses a release whose p90 grew by more than 25 %.

### 2.4 The system prompt

There is one system prompt: the one the model is trained on,
`build_system_prompt()` in `Train/lib/config.py`, generated from the action and
qualifier catalogues. It is resolved once per session, in this order:

1. `$ARO_SYSTEM_PROMPT_FILE`;
2. `aro_system_prompt.txt` in the working directory (a project override);
3. `aro_system_prompt.txt` bundled in the model's own cache directory
   (`~/.cache/aro/ask/<org>--<name>/`, or `$HF_HOME`), and then in a
   HuggingFace hub snapshot — in both cases only when the `model_manifest.json`
   beside it records the file's hash as `system_prompt_hash`;
4. the training prompt compiled into the CLI (`TrainedSystemPrompt.swift`,
   written from the generator by `Train/scripts/sync_served_prompt.py`).

A release bundles the prompt and the manifest with the weights and is refused
when the two disagree. The resolved prompt is sent byte for byte as the first
message of every request, including `/fix` and a conversation resumed from an
older `.context`; nothing is appended to it. The list of attached tools is the
template's own tools block. A `--read-only` notice is a separate system message.

### 2.5 Streaming

When standard output is a terminal, the answer is printed as it is generated:
the visible text of each answer and corrective retry, with `<think>` and
`<tool_call>` spans held back (they are parsed and stripped from the finished
text as before). The finished answer is not printed a second time unless a
retry, a repair or the whitespace normalisation changed it. A pipe, `--json`
and `--no-stream` get the finished answer only. Embedders receive the same text
as `AskEvent.textDelta`. The native MLX backend streams; the OpenAI-compatible
backends return whole replies. Telemetry records the time to the first visible
token as `ttfvt_s`.

### 2.6 The resident model

`aro ask --serve` loads the model once and answers generation requests from
one-shot `aro ask` invocations on a Unix socket beside the model cache
(`serve-<org>--<name>.sock`, owner-only). A one-shot that finds a server for
its model generates there instead of loading the model; tools, approvals,
`.context` and MCP still run in the invocation, in its own directory. The
server owns the backend and its prompt cache, so a new one-shot starts with
the system prompt and tools block already prefilled. It serves one request at
a time, exits after `--idle-timeout` seconds without one (900 by default),
drops its prompt cache under memory pressure and exits when the pressure turns
critical. It is opt-in — nothing runs unless it was started — and
`--no-resident` (or `ARO_ASK_NO_RESIDENT=1`) loads in-process regardless. The
REPL and embedders load the model themselves.

### 2.7 Reproducible sampling

Unseeded, every request is sampled from a random state seeded by the clock, so
the same prompt does not produce the same tokens twice. `--seed <n>` (or
`ARO_ASK_SEED=<n>`) fixes that: with a seed, the same prompt, model and
settings on the same backend sample the same tokens (GitLab #953).

```
              --seed 7 / ARO_ASK_SEED=7
                        |
                        v
   AskSessionConfig.seed ---> SeededBackend --- stamps seed on EVERY request
                                   |               (turn rounds, self-repair
                                   |                retries, compaction)
                                   v
                        LMChatRequest { ..., seed: 7 }
                          |                       |
                 native MLX                llama-server / remote
                          |                       |
   a fresh sampler for this request,     "seed": 7 in the request body
   its RandomState reseeded to 7          (OpenAI `seed`)
```

The seed is a property of the **request**, not of the process. Each request
starts its sampler from the seed it carries, so its tokens depend on nothing
that ran earlier in the same process: no request counter, no random state
shared between requests. Any one request can therefore be replayed on its own,
which is what a batch line or a request to a long-lived server needs. Every
request of a run carries the same seed. The self-repair loop still varies the
*temperature* between attempts, so a retry does not reproduce the failure it is
retrying. A caller that wants k different samples varies the seed itself
(`n`, `n+1`, …).

Rules:

- The flag wins over the environment. An empty `ARO_ASK_SEED` is unset; any
  other value that is not an integer in `0 … 4294967294` is a usage error, not
  an unseeded run. The ceiling is llama.cpp's: its seed is a `uint32` whose top
  value means "use the clock", so a larger seed would be truncated or silently
  random, and would mean different things on macOS and Linux.
- Without a seed nothing changes. The request carries no `seed` field, and each
  backend samples exactly as before.
- A seed reproduces a run on **one** backend. MLX and llama.cpp sample with
  different random generators, so the same seed draws different tokens on each.
- Temperature `0` is greedy decoding and needs no seed.
- The seed travels with the request wherever the request goes: across the
  resident server's socket (§2.6), into `--dump-request`'s output, and into the
  `--json` record as `seed` (§7). A `--batch` line may carry its own `seed`,
  which replaces the batch's seed for that line only; a line whose `seed` is
  not a seed is answered with an error record, not sampled from the clock.
- A seed fixes the sampler, not the arithmetic. With the KV prefix cache (§2.6)
  warm, the shared prefix is not recomputed and the rest of the prompt is
  prefilled in a different shape than a cold run would prefill it, so the
  logits may differ in their last bits. Two in-process runs of one prompt go
  through the same cache states and are not affected. A resident server's
  cache holds whatever the previous one-shot left in it, and a `--batch` line
  starts from the line before it, so a request that must replay on its own
  there is run with `ARO_ASK_NO_PROMPT_CACHE=1` (on the server, for `--serve`),
  which makes every request cold.

On MLX, the library's samplers each hold their own `RandomState`, and every
draw runs inside that state. A global `MLXRandom.seed` cannot reach it, and
neither can an outer `withRandomState`. The native backend builds the same
sampler from the same parameters and reseeds that state, then drives the same
token loop. The sampling chain is the library's (top-p, then min-p, then
top-k), not a copy of it. If a dependency update stops exposing the state, a
seeded run fails with an error rather than sampling unseeded, and the unit
tests fail before that.

## 3. Tools

The model acts through a fixed registry (`Sources/AROAsk/Tools`), not through
free-form shell:

| Group | Tools |
|---|---|
| Toolchain | `aro_check`, `aro_run`, `aro_test`, `aro_build`, `parse_aro`, `list_actions` |
| Files | `read_file`, `write_file`, `edit_file`, `list_dir`, `grep` |
| Project | `create_plugin`, `write_openapi`, `generate_docs` |
| Specification | `aro_knowledge`, `list_proposals`, `read_proposal` |
| Escape hatch | `run_shell` |

`aro_check` is the one that matters most: the assistant is expected to check
what it wrote before claiming it works, and the checker's diagnostics go back
into the conversation.

Additional tools may come from MCP servers, unless `--no-mcp` is given. The
built-in `aro mcp` bridge contributes only what the registry lacks
(`aro_mcp_aro_graph_diff`, `aro_mcp_aro_plugins`, `aro_mcp_aro_examples`,
`aro_mcp_aro_qualifiers`); its check, run, test, compile, parse, actions and
syntax tools duplicate built-ins and are not attached.

Each request is given the tools it can use. Most are always attached; the few
whose use a request has to name — `create_plugin` (a plugin), `write_openapi`
(a contract, an API, a route), `generate_docs` (a README or docs), and the
bridged graph-diff, plugin, example and qualifier listings — are attached once
any user turn of the conversation names their subject, and stay attached for
the rest of it. `--read-only` additionally withholds every tool that writes or
executes, and says so.

Every tool schema is part of the first turn, so this is a cost the user pays
before saying anything. The release gate records `first_turn_tokens` — the
first request of `aro ask --dump-request "write a feature set that greets a
user"`, rendered by the model's tokenizer — refuses a release whose prefix
grew, and reports it against a budget of 3 000 tokens.

## 4. Approval

Every tool call that writes a file or runs a command is shown and approved
before it runs. `--yes` approves everything for the session and is the
documented way to use `aro ask` non-interactively; it should not be the default
in anything that runs unattended against a repository you care about.

Paths are confined by `PathGuard` to the working directory. `run_shell` is the
deliberate hole in that: it runs what it is given, under the same approval
prompt, and it exists because the alternative is a model that cannot run the
project's own build.

## 5. Context

The conversation is persisted as YAML in `.context` in the current working
directory, so a session survives restarting the process and two projects do not
share a history. `/clean` deletes it. `.context` records the prompts, the
replies and the tool calls; treat it as you would a shell history — it can
contain whatever was in the files the model read.

Project files are indexed for retrieval (`Sources/AROAsk/Retrieval`), so the
model can search the project by meaning rather than only by `grep`.

### 5.1 Self-repair and the repair log

When a final answer contains a complete ARO program (a fenced ```aro block with
a feature-set header) and `aro check` rejects it, the assistant feeds the
diagnostic back and asks for a corrected program, up to three times at rising
temperature, within a 90-second budget. The conversation keeps only the final
answer.

Every repair that ends in code `aro check` accepts appends one line to
`.context.repairs.jsonl` in the working directory:

| Field | Content |
|---|---|
| `broken_output` | The answer the user was first given — the one `aro check` rejected |
| `error_prompt` | The diagnostic that rejected it |
| `fixed_output` | The answer that passed |
| `attempts` | How many repair generations it took (1 when the first worked) |
| `timestamp` | ISO-8601 |

A repair that gives up writes nothing: it has no fixed side. `/fix` writes the
same record, with the files as the user had them on the broken side. Nothing in
the file leaves the directory unless `aro ask --export-training <dir>` is run,
which re-validates each pair, anonymises it and labels it with its diagnostic
class.

## 6. Relationship to the training pipeline

The model is fine-tuned on this repository's own corpus — the proposals, the
examples and the books. That is why the documentation layers' correctness is a
functional concern and not only a courtesy: a proposal that teaches a verb the
parser rejects teaches it to the assistant too. `Scripts/check-doc-examples.py`
exists for that reason (GitLab #834), and grading the pipeline on `aro check`
rather than on text similarity follows from the same argument.

## 7. Machine interface: `aro ask --json`

`aro ask --json "<prompt>"` runs one turn without streaming, without prompts
(the model must already be installed) and with nothing on stdout but one JSON
object; a failed turn is the object's `error` and a non-zero exit. It is the
interface the self-improving training loop drives (GitLab #946).

| Key | Content |
|---|---|
| `schema` | `1` |
| `id` | Echoed from a `--batch` request line |
| `prompt`, `model`, `backend` | What was asked, of which model, on which backend |
| `seed` | The seed the turn was sampled from (§2.7); absent when it was sampled from the clock |
| `system_prompt` | `{source, sha256, hash}`: where the prompt came from (§2.4), its SHA-256 and the 16-digit release hash |
| `reply` | The final answer, as `aro ask` prints it; `null` on failure |
| `first_answer` | The answer before self-repair — equal to `reply` when none ran |
| `messages` | The turn from the user's request to the first final answer: assistant turns with `tool_calls`, `tool` results, the harness's corrective nudges |
| `trajectory` | Each dispatched tool call: `{round, tool, arguments (object), ok, result}` |
| `tool_calls` | The same calls as dispatched: `round`, `id`, `name`, `arguments` (the string the model wrote), `output`, `failed` |
| `repairs` | Each self-repair attempt: `{attempt, diagnostic, reply}`; empty when none ran |
| `self_repair` | `null`, or `{original, original_error, attempts: [{error, reply}], succeeded}` |
| `rendered_trajectory` | The conversation as the chat template renders it, system prompt and tools block included, when the backend renders prompts itself (native MLX); otherwise `null` |
| `events` | The status lines the harness emitted |
| `telemetry` | `{backend, prompt_tokens, completion_tokens, turns, seconds, rounds, totals}` — `rounds` are the per-generation rows of §2.3 |
| `tally` | Retries, repairs, forced calls and the rest of the session tally |
| `error` | Why the turn failed, or `null` |

`--max-tokens` and `--max-rounds` bound a machine-driven turn: the training
loop runs hundreds of them and needs each one finite more than complete.
Without `--seed` the sampler is seeded from the clock, so two runs of one
prompt at a non-zero temperature need not agree; with one, the record's `seed`
says how to sample the turn again (§2.7).

`aro ask --json --batch` reads one request per stdin line —
`{"prompt": "…", "cwd": "/path", "fresh": true, "id": …, "seed": 7}`, every
key but `prompt` optional, `seed` replacing `--seed` for that line — and
prints one record per line, flushing after each, with
the model loaded once for the whole batch. Each request runs in a session of
its own in its `cwd` (the current directory by default), with its own tools and
`.context`; `fresh: true` deletes that `.context` first. A line that is not a
request is answered with a record that carries only `error`.

Repair turns are never part of `messages`: a first answer that failed `aro
check` and the repaired one are two samples, not one.

## 8. Out of scope

- Cloud models. `$ARO_ASK_ENDPOINT` will point at whatever you give it, but
  nothing ships configured to send a project anywhere.
- Editing outside the working directory.
- Any claim that the output is correct because the model said so. The checker
  says so, or nothing does.

## References

- ARO-0084 — `aro lm`, superseded
- ARO-0034 — Language Server Protocol, the other tool that consumes the parser
- `Book/TheLanguageGuide/Chapter49-LocalLLM.md`
