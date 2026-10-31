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
| `--seed <n>` | Sample from seed `n` instead of the clock (§2.1); `$ARO_ASK_SEED` does the same, and the flag wins |
| `--verbose` | Print backend chatter and the raw output, `<think>` blocks included |
| `--no-think` | Disable the model's thinking mode for this turn |
| `--file <path>` | Treat this file as "the open file"; its content is injected into every request |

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

### 2.1 Reproducible sampling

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

Additional tools may come from MCP servers, unless `--no-mcp` is given.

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

## 6. Relationship to the training pipeline

The model is fine-tuned on this repository's own corpus — the proposals, the
examples and the books. That is why the documentation layers' correctness is a
functional concern and not only a courtesy: a proposal that teaches a verb the
parser rejects teaches it to the assistant too. `Scripts/check-doc-examples.py`
exists for that reason (GitLab #834), and grading the pipeline on `aro check`
rather than on text similarity follows from the same argument.

## 7. Out of scope

- Cloud models. `$ARO_ASK_ENDPOINT` will point at whatever you give it, but
  nothing ships configured to send a project anywhere.
- Editing outside the working directory.
- Any claim that the output is correct because the model said so. The checker
  says so, or nothing does.

## References

- ARO-0084 — `aro lm`, superseded
- ARO-0034 — Language Server Protocol, the other tool that consumes the parser
- `Book/TheLanguageGuide/Chapter49-LocalLLM.md`
