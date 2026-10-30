"""The GGUF build of a release, so `aro ask` can run it on Linux (GitLab #940).

On Linux there is no MLX, so the only local runner `aro ask` has is
llama-server, and llama-server loads a `.gguf` file. Nothing published one:
the release was MLX safetensors only, and llama-server was handed
`<dir>/config.json`, which it cannot open. ARO-0092's "llama-server (GGUF),
downloaded on first use" was a promise with no file behind it.

This module turns the fused bf16 model NB27 already has into GGUF files:

    fused bf16 safetensors ──convert_hf_to_gguf.py──▶ <base>-BF16.gguf
                           ──llama-quantize──────────▶ <base>-Q6_K.gguf
                                                       <base>-Q4_K_M.gguf

and they are published to their own repo, `ARO-Lang/aro-coder-gguf`, not into
the MLX one: `aro ask` downloads every file of the repo it resolves, so a GGUF
beside the safetensors would double every Mac download. `ModelManager.swift`
names the repo and `PRIMARY_QUANT`'s file; `ARO_ASK_GGUF_FILE` picks another.

Why the official converter rather than mlx_lm's `--export-gguf`: mlx_lm
exports llama/mistral families only, and the student is Qwen3. The converter
needs torch, transformers and sentencepiece, which the training venv does not
have and must not grow mid-run, so it runs in an interpreter of its own:

  * `ARO_LLAMA_CPP`       a llama.cpp checkout (convert_hf_to_gguf.py, gguf-py)
  * `ARO_LLAMA_QUANTIZE`  the llama-quantize binary
  * `ARO_GGUF_PYTHON`     an interpreter that can import torch + transformers

Unset, `provision()` puts all three under `Train/output/tools/` — a shallow
clone at `LLAMA_CPP_TAG`, that tag's prebuilt binaries, and a venv with the
converter's own pinned requirements — once, so the next release reuses them.

Q6_K is the primary file because it is the format closest to the MLX release
the promotion gate measured (6-bit); Q4_K_M is the smaller option. A build
that cannot produce the primary file publishes nothing, rather than a repo in
which `aro ask` cannot find what its manifest names.
"""

from __future__ import annotations

import json
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import paths  # noqa: E402

GGUF_REPO_ID = 'ARO-Lang/aro-coder-gguf'
BASE_NAME = 'aro-coder'
PRIMARY_QUANT = 'Q6_K'                 # ModelManager.swift's manifest names this file
DEFAULT_QUANTS = (PRIMARY_QUANT, 'Q4_K_M')
LLAMA_CPP_TAG = 'b12017'               # converter and binaries from one build
LLAMA_CPP_REPO = 'https://github.com/ggml-org/llama.cpp'

TOOLS_DIR = paths.OUTPUT_DIR / 'tools'

CONVERTER_ENV = 'ARO_LLAMA_CPP'
QUANTIZE_ENV = 'ARO_LLAMA_QUANTIZE'
PYTHON_ENV = 'ARO_GGUF_PYTHON'
SERVER_ENV = 'ARO_LLAMA_SERVER'

GGUF_MAGIC = b'GGUF'


def gguf_name(quant, base=BASE_NAME):
    return f'{base}-{quant}.gguf'


# ── Finding the tools ────────────────────────────────────────────────────────

def _first_existing(*candidates):
    for c in candidates:
        if c and Path(c).exists():
            return Path(c)
    return None


def find_tools(tools_dir=TOOLS_DIR):
    """{'converter', 'quantize', 'python', 'server', 'missing'}. Environment
    first, then what `provision()` installed, then PATH."""
    tools_dir = Path(tools_dir)
    src = _first_existing(os.environ.get(CONVERTER_ENV), tools_dir / 'llama.cpp')
    converter = _first_existing(src / 'convert_hf_to_gguf.py') if src else None
    bin_dir = tools_dir / 'llama-bin'
    quantize = _first_existing(os.environ.get(QUANTIZE_ENV),
                               *(sorted(bin_dir.glob('*/llama-quantize'))),
                               shutil.which('llama-quantize'))
    server = _first_existing(os.environ.get(SERVER_ENV),
                             *(sorted(bin_dir.glob('*/llama-server'))),
                             shutil.which('llama-server'))
    python = _first_existing(os.environ.get(PYTHON_ENV),
                             tools_dir / 'gguf-venv' / 'bin' / 'python')
    found = {'converter': converter, 'quantize': quantize, 'server': server,
             'python': python}
    found['missing'] = [k for k in ('converter', 'quantize', 'python')
                        if found[k] is None or (k == 'python' and not converter_python_ok(found[k]))]
    return found


def converter_python_ok(python):
    """Can this interpreter import what convert_hf_to_gguf.py imports?"""
    if python is None:
        return False
    try:
        r = subprocess.run([str(python), '-c', 'import torch, transformers, numpy, sentencepiece'],
                           capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return r.returncode == 0


def _binary_asset_name(tag=LLAMA_CPP_TAG):
    system = platform.system()
    machine = platform.machine().lower()
    arch = 'arm64' if machine in ('arm64', 'aarch64') else 'x64'
    if system == 'Darwin':
        return f'llama-{tag}-bin-macos-{arch}.tar.gz'
    return f'llama-{tag}-bin-ubuntu-{arch}.tar.gz'


def provision(tools_dir=TOOLS_DIR, tag=LLAMA_CPP_TAG, log=print):
    """Install the converter, the binaries and a converter venv under
    `tools_dir`, skipping whatever is already there. Network; minutes."""
    tools_dir = Path(tools_dir)
    tools_dir.mkdir(parents=True, exist_ok=True)

    src = tools_dir / 'llama.cpp'
    if not (src / 'convert_hf_to_gguf.py').exists():
        log(f'[gguf] cloning llama.cpp {tag} (converter only, shallow)')
        shutil.rmtree(src, ignore_errors=True)
        subprocess.run(['git', 'clone', '-q', '--depth', '1', '--branch', tag,
                        LLAMA_CPP_REPO + '.git', str(src)], check=True)

    bin_dir = tools_dir / 'llama-bin'
    if not any(bin_dir.glob('*/llama-quantize')):
        asset = _binary_asset_name(tag)
        url = f'{LLAMA_CPP_REPO}/releases/download/{tag}/{asset}'
        log(f'[gguf] downloading {asset}')
        bin_dir.mkdir(parents=True, exist_ok=True)
        archive = bin_dir / asset
        urllib.request.urlretrieve(url, archive)    # noqa: S310 — fixed https URL
        with tarfile.open(archive) as tf:
            tf.extractall(bin_dir, filter='data')
        archive.unlink()

    venv = tools_dir / 'gguf-venv'
    py = venv / 'bin' / 'python'
    if not converter_python_ok(py):
        log('[gguf] creating the converter venv (torch, transformers, sentencepiece)')
        subprocess.run([sys.executable, '-m', 'venv', str(venv)], check=True)
        req = src / 'requirements' / 'requirements-convert_hf_to_gguf.txt'
        subprocess.run([str(py), '-m', 'pip', 'install', '-q', '-r', str(req)],
                       check=True, cwd=str(req.parent))
    return find_tools(tools_dir)


# ── Converting ───────────────────────────────────────────────────────────────

def is_gguf(path):
    try:
        with open(path, 'rb') as fh:
            return fh.read(4) == GGUF_MAGIC
    except OSError:
        return False


def _run(cmd, log, cwd=None):
    log('[gguf] $ ' + ' '.join(str(c) for c in cmd))
    t0 = time.time()
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, cwd=cwd)
    if r.returncode != 0:
        tail = '\n'.join(((r.stdout or '') + (r.stderr or '')).splitlines()[-40:])
        raise RuntimeError(f'{Path(str(cmd[0])).name} failed ({r.returncode}):\n{tail}')
    log(f'[gguf]   done in {time.time() - t0:.0f}s')
    return r


def convert(source, out_dir, quants=DEFAULT_QUANTS, base=BASE_NAME, tools=None,
            keep_intermediate=False, log=print):
    """Convert an unquantized HF/MLX-layout model directory to GGUF files.

    Returns {quant: Path}. Raises when the source is already quantized (the
    converter needs real weights; NB27 hands it the fused bf16 model, never
    the 6-bit release) or when a tool is missing.
    """
    source, out_dir = Path(source), Path(out_dir)
    cfg = json.loads((source / 'config.json').read_text())
    if 'quantization' in cfg or 'quantization_config' in cfg:
        raise ValueError(f'{source} is already quantized; convert the fused bf16 model')
    tools = tools or find_tools()
    if tools['missing']:
        raise RuntimeError(f'GGUF tools missing: {", ".join(tools["missing"])} '
                           f'(set {CONVERTER_ENV}/{QUANTIZE_ENV}/{PYTHON_ENV} or call provision())')
    out_dir.mkdir(parents=True, exist_ok=True)

    bf16 = out_dir / gguf_name('BF16', base)
    if not is_gguf(bf16):
        _run([tools['python'], tools['converter'], source, '--outtype', 'bf16',
              '--outfile', bf16], log)
    out = {}
    for q in quants:
        target = out_dir / gguf_name(q, base)
        if not is_gguf(target):
            _run([tools['quantize'], bf16, target, q], log)
        out[q] = target
    if not keep_intermediate:
        bf16.unlink(missing_ok=True)
    for q, p in out.items():
        if not is_gguf(p):
            raise RuntimeError(f'{p} is not a GGUF file')
        log(f'[gguf] {q}: {p.name} {p.stat().st_size / 1e9:.2f} GB')
    return out


# ── Checking that llama-server answers ───────────────────────────────────────

def llama_server_smoke(gguf, server, prompt='Write one ARO statement that logs Hello.',
                       timeout=180, port=None, log=print):
    """Start llama-server on `gguf`, ask one chat question, return the reply.

    The same flags `aro ask` passes (LlamaCppBackend.arguments), so a GGUF
    that loads here loads there.
    """
    import socket
    if port is None:
        with socket.socket() as s:
            s.bind(('127.0.0.1', 0))
            port = s.getsockname()[1]
    cmd = [str(server), '--model', str(gguf), '--host', '127.0.0.1', '--port', str(port),
           '--ctx-size', '8192', '--jinja', '-ngl', '99', '--cache-reuse', '256']
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    base = f'http://127.0.0.1:{port}'
    try:
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                with urllib.request.urlopen(base + '/health', timeout=2) as r:  # noqa: S310
                    if r.status == 200:
                        break
            except OSError:
                pass
            if proc.poll() is not None:
                raise RuntimeError(f'llama-server exited ({proc.returncode}) loading {gguf}')
            time.sleep(0.5)
        else:
            raise RuntimeError(f'llama-server not ready within {timeout}s')
        # `/no_think`: a Qwen3 that spends the budget thinking returns empty
        # `content` (the reasoning lands in `reasoning_content`), which says
        # nothing about whether the file loads. Either field counts.
        body = json.dumps({'messages': [{'role': 'user', 'content': '/no_think ' + prompt}],
                           'max_tokens': 256, 'temperature': 0.2}).encode()
        req = urllib.request.Request(base + '/v1/chat/completions', data=body,
                                     headers={'Content-Type': 'application/json'})
        with urllib.request.urlopen(req, timeout=timeout) as r:  # noqa: S310
            message = json.loads(r.read())['choices'][0]['message']
            reply = message.get('content') or message.get('reasoning_content') or ''
        log(f'[gguf] llama-server answered {len(reply)} chars')
        return reply
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()


# ── Publishing ───────────────────────────────────────────────────────────────

def gguf_manifest(mlx_manifest, files, primary=PRIMARY_QUANT, repo_id=GGUF_REPO_ID):
    """The MLX release's manifest, re-pointed at the GGUF build. Same version,
    same provenance hashes: these are the same weights in another format."""
    m = dict(mlx_manifest or {})
    m.update({
        'model_id': repo_id,
        'format': 'gguf',
        'mlx_model_id': (mlx_manifest or {}).get('model_id'),
        'primary_file': gguf_name(primary),
        'files': {q: Path(p).name for q, p in files.items()},
        'sizes': {q: Path(p).stat().st_size for q, p in files.items()},
    })
    m.pop('hub_commit', None)
    m.pop('hub_tag', None)
    return m


def model_card(manifest, files, mlx_repo):
    version = manifest.get('version', '?')
    rows = '\n'.join(f'| `{Path(p).name}` | {q} | {Path(p).stat().st_size / 1e9:.1f} GB |'
                     for q, p in files.items())
    return f"""---
language: en
license: mit
tags: [aro, code-generation, dsl, gguf, llama.cpp]
base_model: {mlx_repo}
pipeline_tag: text-generation
---

# ARO Coder — GGUF — v{version}

The llama.cpp build of [{mlx_repo}](https://huggingface.co/{mlx_repo}) v{version}:
the same fused weights, converted with `convert_hf_to_gguf.py` and quantized with
`llama-quantize` (llama.cpp {LLAMA_CPP_TAG}).

| File | Quantization | Size |
|---|---|---|
{rows}

`aro ask` uses this repo wherever MLX is unavailable (Linux) and downloads only
`{gguf_name(PRIMARY_QUANT)}`; `ARO_ASK_GGUF_FILE=aro-coder-Q4_K_M.gguf` picks the
smaller file, `ARO_ASK_FORMAT=gguf` uses it on a Mac.

```bash
llama-server --model {gguf_name(PRIMARY_QUANT)} --jinja -ngl 99 --cache-reuse 256
```

The prompt the model was trained on ships beside the weights as
`aro_system_prompt.txt`; provenance (checksum, catalog and corpus hashes) is in
`model_manifest.json`.
"""


def publish(out_dir, files, manifest, system_prompt, mlx_repo, repo_id=GGUF_REPO_ID,
            version=None, api=None, log=print):
    """Upload the GGUF files, prompt, manifest and card; tag `v<version>`."""
    if api is None:
        from huggingface_hub import HfApi
        api = HfApi()
    out_dir = Path(out_dir)
    (out_dir / 'aro_system_prompt.txt').write_text(system_prompt)
    (out_dir / 'model_manifest.json').write_text(json.dumps(manifest, indent=2))
    (out_dir / 'README.md').write_text(model_card(manifest, files, mlx_repo))
    api.create_repo(repo_id=repo_id, repo_type='model', exist_ok=True)
    keep = {Path(p).name for p in files.values()} | {
        'aro_system_prompt.txt', 'model_manifest.json', 'README.md'}
    commit = api.upload_folder(
        folder_path=str(out_dir), repo_id=repo_id, repo_type='model',
        allow_patterns=sorted(keep),
        delete_patterns=['*.gguf'],
        commit_message=f'Release v{version} — ARO Coder GGUF ({", ".join(files)})')
    if version:
        try:
            api.create_tag(repo_id=repo_id, repo_type='model', tag=f'v{version}',
                           revision=getattr(commit, 'oid', None))
        except Exception as e:   # an identical re-push keeps its tag
            log(f'[gguf] tag v{version} not created ({e!s:.100})')
    log(f'[gguf] published https://huggingface.co/{repo_id}')
    return commit
