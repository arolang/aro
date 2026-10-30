"""What the first served turn costs, measured on the served path (GitLab #937).

`aro ask --dump-request` prints the exact first request the CLI would send —
the system prompt, any transient context, the user's message and every tool
schema — without loading a model. Rendering it with the model's own tokenizer
and chat template gives `first_turn_tokens`: what every conversation pays
before the user has said anything substantial, and what every prefill round
re-reads unless it is cached.

Tokenizer only: no weights are loaded, so this runs anywhere the tokenizer
files are, including in the release notebook next to a model it has already
freed.

    python lib/served_prefix.py --tokenizer ~/.cache/aro/ask/ARO-Lang--aro-coder-6bit \\
        "write a feature set that greets a user"
"""
import json
import subprocess
import sys
import tempfile
from pathlib import Path

import aro_oracle

# The request the release metric is measured on: an ordinary code-writing ask,
# so the tools a question would not be given are not counted in its favour.
REFERENCE_PROMPT = 'write a feature set that greets a user'


def dump_request(prompt=REFERENCE_PROMPT, aro_bin=None, cwd=None, mcp=True, timeout=120):
    """The first request `aro ask` would send for `prompt`, as a dict."""
    binary = aro_bin or aro_oracle.aro_bin()
    if not binary:
        raise RuntimeError('no aro binary: build it or set ARO_BIN')
    args = [binary, 'ask', '--dump-request'] + ([] if mcp else ['--no-mcp']) + [prompt]
    with tempfile.TemporaryDirectory() as tmp:
        r = subprocess.run(args, cwd=cwd or tmp, capture_output=True, text=True,
                           timeout=timeout)
    if r.returncode != 0:
        raise RuntimeError(f'aro ask --dump-request failed: {(r.stderr or r.stdout)[:300]}')
    return json.loads(r.stdout)


def _messages(request):
    out = []
    for m in request.get('messages', []):
        msg = {k: v for k, v in m.items() if v is not None}
        msg.setdefault('content', '')
        out.append(msg)
    return out


def first_turn_tokens(tokenizer, request, chat_template=None):
    """Token counts for a dumped request, rendered as the template renders it.

    Returns `first_turn_tokens` (the whole rendered prompt, generation prompt
    included), `system_prompt_tokens`, `tool_schema_tokens` (what the tools
    block adds) and `tools`.
    """
    msgs = _messages(request)
    tools = request.get('tools') or None
    kwargs = {'tokenize': False, 'add_generation_prompt': True}
    if chat_template is not None:
        kwargs['chat_template'] = chat_template
    full = tokenizer.apply_chat_template(msgs, tools=tools, **kwargs)
    bare = tokenizer.apply_chat_template(msgs, tools=None, **kwargs)

    def n(text):
        return len(tokenizer(text, add_special_tokens=False)['input_ids'])

    system = msgs[0]['content'] if msgs and msgs[0].get('role') == 'system' else ''
    return {
        'first_turn_tokens': n(full),
        'system_prompt_tokens': n(system),
        'tool_schema_tokens': n(full) - n(bare),
        'tools': len(tools or []),
    }


def load_tokenizer(model_dir):
    """The tokenizer and chat template of a model directory, no weights."""
    from transformers import AutoTokenizer
    model_dir = Path(model_dir)
    tok = AutoTokenizer.from_pretrained(str(model_dir))
    template_file = model_dir / 'chat_template.jinja'
    return tok, (template_file.read_text() if template_file.exists() else None)


def measure(model_dir, prompt=REFERENCE_PROMPT, aro_bin=None, mcp=True):
    """`first_turn_tokens` for the model in `model_dir`, on the served path."""
    tok, template = load_tokenizer(model_dir)
    return first_turn_tokens(tok, dump_request(prompt, aro_bin=aro_bin, mcp=mcp), template)


def _main(argv=None):  # pragma: no cover - a convenience for humans
    import argparse
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--tokenizer', required=True, help='model directory with tokenizer files')
    ap.add_argument('--no-mcp', action='store_true')
    ap.add_argument('prompt', nargs='?', default=REFERENCE_PROMPT)
    args = ap.parse_args(argv)
    print(json.dumps(measure(args.tokenizer, args.prompt, mcp=not args.no_mcp), indent=1))
    return 0


if __name__ == '__main__':  # pragma: no cover
    sys.exit(_main())
