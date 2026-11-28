"""Content-addressed generation cache, and batched generation (GitLab #943, #944).

**Caching.** A full run is GPU-days, and most of it is generation that a rerun
repeated even when nothing it depended on had changed: NB11 alone is ~37 h, and
the 2026-09-29 run lost 35 of them to one kill before the stage's save step.
Every model call made through this module is stored under

    sha256(model identity, prompt token ids, max_tokens, sampling params, n)

in output/work/gen_cache/generations.sqlite, committed as soon as it returns.
A rerun asks the cache first, so it regenerates only what changed — a new
prompt, a different model or adapter, different sampling — and a killed stage
loses the call it was inside, not the hours before it.

- *Model identity* is the Hub id plus the cached snapshot revision, or the
  content digest of a local model directory, plus the content digest of the
  adapter. A fine-tuned or re-downloaded model is a different model.
- *The prompt* is the token ids the model sees — the rendered chat template,
  system prompt included — so a prompt string and the same prompt pre-encoded
  share an entry.
- *n* is how many times this process has already asked the identical question.
  Sampling the same prompt four times for best-of-N must give four samples, not
  one sample four times, and a rerun replays the same four. Greedy calls are
  deterministic and share one entry.
- `aro` is deliberately not part of the key: a language change re-validates
  what was generated (the gate cache keys verdicts on the binary), it does not
  regenerate it.

`ARO_TRAIN_GEN_CACHE=off` (training.sh --no-cache) generates every call afresh
and still records the result.

**Batching.** Decode is memory-bandwidth-bound: one stream reads every weight
for every token and leaves most of the GPU idle. `generate_many()` runs
independent prompts through mlx_lm's continuous-batching BatchGenerator, which
reads the weights once per step for the whole batch. `prefetch()` is the same
call for a stage whose loop asks one prompt at a time: it fills the cache for
the prompts the loop is about to ask, in batches, and the loop then finds each
answer already there — the loop's logic, and its order of side effects, stay
exactly as they were. Batch size: ARO_TRAIN_GEN_BATCH (default 8; 1 disables).

The call sites use the same signatures as mlx_lm (`load`, `generate`,
`make_sampler`); config.load_model() and config.ensure_mlx_lm() hand these out,
so a stage that loads its model through config is cached without knowing it.
"""

from __future__ import annotations

import hashlib
import json
import os
import sqlite3
import threading
import time
from pathlib import Path

import paths

HEARTBEAT_SECONDS = float(os.environ.get('ARO_TRAIN_HEARTBEAT_SECONDS', '120'))
_SCHEMA = 1


def _default_path():
    import paths
    return paths.WORK_DIR / 'gen_cache' / 'generations.sqlite'


def reads_enabled(env=None):
    env = os.environ if env is None else env
    return env.get('ARO_TRAIN_GEN_CACHE', 'on').strip().lower() not in (
        'off', '0', 'false', 'no', 'refresh')


def batch_size(env=None, default=8):
    env = os.environ if env is None else env
    try:
        return max(1, int(env.get('ARO_TRAIN_GEN_BATCH', default)))
    except ValueError:
        return default


class GenCache:
    """One sqlite file; every put is committed immediately."""

    def __init__(self, path=None):
        self.path = Path(path) if path else _default_path()
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()
        self._db = sqlite3.connect(str(self.path), timeout=60,
                                   check_same_thread=False)
        self._db.execute('PRAGMA journal_mode=WAL')
        self._db.execute(
            'CREATE TABLE IF NOT EXISTS gen (key TEXT PRIMARY KEY, text TEXT '
            'NOT NULL, model TEXT, created REAL, meta TEXT)')
        self._db.execute(
            'CREATE TABLE IF NOT EXISTS verdict (key TEXT PRIMARY KEY, '
            'returncode INTEGER, stdout TEXT, stderr TEXT, created REAL)')
        self._db.commit()
        self.hits = self.misses = 0

    def get(self, key):
        with self._lock:
            row = self._db.execute('SELECT text FROM gen WHERE key = ?',
                                   (key,)).fetchone()
        return row[0] if row else None

    def put(self, key, text, model='', meta=None):
        with self._lock:
            self._db.execute(
                'INSERT OR REPLACE INTO gen VALUES (?, ?, ?, ?, ?)',
                (key, text, model, time.time(),
                 json.dumps(meta or {}, sort_keys=True, default=str)))
            self._db.commit()

    def get_verdict(self, key):
        with self._lock:
            return self._db.execute(
                'SELECT returncode, stdout, stderr FROM verdict WHERE key = ?',
                (key,)).fetchone()

    def put_verdict(self, key, returncode, stdout, stderr):
        with self._lock:
            self._db.execute('INSERT OR REPLACE INTO verdict VALUES (?, ?, ?, ?, ?)',
                             (key, returncode, stdout, stderr, time.time()))
            self._db.commit()

    def __len__(self):
        with self._lock:
            return self._db.execute('SELECT COUNT(*) FROM gen').fetchone()[0]


_cache = None


def cache():
    global _cache
    if _cache is None:
        _cache = GenCache()
    return _cache


def set_cache(instance):
    """Swap the process-wide cache (tests; a stage that wants its own file)."""
    global _cache
    _cache = instance
    _occurrences.clear()


# ── Model identity ───────────────────────────────────────────────────────────

_IDENTITY_ATTR = '_aro_gen_identity'


def _file_digest(path):
    import stage_runner
    return stage_runner.DigestMemo().file(Path(path))


def _dir_digest(path):
    import stage_runner
    return stage_runner.digest_path(Path(path), stage_runner.DigestMemo())


def model_identity(source, adapter_path=None):
    """'<id-or-dir>@<revision-or-digest>[+adapter:<digest>]'."""
    source = str(source)
    p = Path(source)
    if p.is_dir():
        parts = p.parts
        if 'snapshots' in parts and parts.index('snapshots') > 0:
            # HF cache layout: models--org--name/snapshots/<revision>
            repo = parts[parts.index('snapshots') - 1]
            ident = f"{repo.replace('models--', '').replace('--', '/')}@{p.name}"
        else:
            ident = f'dir:{_dir_digest(p)}'
    else:
        ident = source
        try:
            import config
            snap = Path(config.local_model_path(source))
            if snap.is_dir():
                ident = f'{source}@{snap.name}'
        except Exception:
            pass
    if adapter_path:
        a = Path(adapter_path)
        digest = hashlib.sha256()
        for name in ('adapters.safetensors', 'adapter_config.json'):
            digest.update(_file_digest(a / name).encode())
        ident += f'+adapter:{digest.hexdigest()[:16]}'
    return ident


def register(model, identity):
    """Mark a loaded model with what it is. Unregistered models are not cached."""
    try:
        setattr(model, _IDENTITY_ATTR, identity)
    except Exception:
        pass
    return model


def identity_of(model):
    return getattr(model, _IDENTITY_ATTR, None)


def load(path_or_id, adapter_path=None, **kwargs):
    """mlx_lm.load, registering the model's identity for the cache."""
    from mlx_lm import load as _load
    if adapter_path is not None:
        kwargs['adapter_path'] = adapter_path
    model, tokenizer = _load(str(path_or_id), **kwargs)
    register(model, model_identity(path_or_id, adapter_path))
    return model, tokenizer


# ── Sampling parameters ──────────────────────────────────────────────────────

class TaggedSampler:
    """An mlx sampler that remembers the parameters it was made from."""

    def __init__(self, fn, params):
        self._fn = fn
        self.params = params

    def __call__(self, *args, **kwargs):
        return self._fn(*args, **kwargs)


def make_sampler(**params):
    from mlx_lm.sample_utils import make_sampler as _make
    return TaggedSampler(_make(**params), dict(sorted(params.items())))


def _sampler_params(sampler):
    """Parameters of a sampler, {} for greedy, or None when they are unknowable."""
    if sampler is None:
        return {}
    return getattr(sampler, 'params', None)


def _is_greedy(params):
    return not params or float(params.get('temp', 0.0) or 0.0) == 0.0


# Generation options that change the output and can be keyed; anything else
# (a prompt KV cache, a draft model, logits processors) bypasses the cache.
_KEYABLE = {'max_tokens', 'sampler', 'verbose', 'max_kv_size'}


# ── Keys ─────────────────────────────────────────────────────────────────────

_occurrences = {}
_occ_lock = threading.Lock()


def _encode(tokenizer, prompt):
    """The token ids mlx_lm's stream_generate would feed the model."""
    if isinstance(prompt, str):
        bos = getattr(tokenizer, 'bos_token', None)
        add_special = bos is None or not prompt.startswith(bos)
        try:
            return list(tokenizer.encode(prompt, add_special_tokens=add_special))
        except TypeError:
            return list(tokenizer.encode(prompt))
    try:
        return [int(t) for t in prompt]
    except TypeError:
        return [int(t) for t in prompt.tolist()]


def base_key(identity, token_ids, max_tokens, params, extra=None):
    payload = json.dumps({'v': _SCHEMA, 'model': identity, 'max_tokens': max_tokens,
                          'sampler': params, 'extra': extra or {},
                          'prompt': token_ids}, sort_keys=True, separators=(',', ':'))
    return hashlib.sha256(payload.encode()).hexdigest()


def _key_for(base, n, greedy):
    return base if greedy else f'{base}#{n}'


def _next_occurrence(base, greedy):
    if greedy:
        return 0
    with _occ_lock:
        n = _occurrences.get(base, 0)
        _occurrences[base] = n + 1
    return n


def _peek_occurrence(base, greedy, offset=0):
    if greedy:
        return 0
    with _occ_lock:
        return _occurrences.get(base, 0) + offset


# ── Heartbeat ────────────────────────────────────────────────────────────────

class _Heartbeat:
    """Speaks while work is being done, so the stall watchdog can tell a slow
    stretch from a hang. Silent when nothing arrives, which is the point."""

    def __init__(self, label, seconds=None):
        self.label = label
        self.seconds = HEARTBEAT_SECONDS if seconds is None else seconds
        self.last = time.monotonic()
        self.tokens = self.done = 0

    def tick(self, tokens=0, done=0, total=None):
        self.tokens += tokens
        self.done += done
        now = time.monotonic()
        if self.seconds > 0 and now - self.last >= self.seconds:
            of = f'/{total}' if total else ''
            print(f'    [{self.label}] {self.done}{of} done, {self.tokens} tokens '
                  f'since last report', flush=True)
            self.last = now
            self.tokens = 0


# ── Generation ───────────────────────────────────────────────────────────────

def generate(model, tokenizer, prompt, verbose=False, **kwargs):
    """mlx_lm.generate, answered from the cache when the same call was made."""
    from mlx_lm import generate as _generate
    identity = identity_of(model)
    params = _sampler_params(kwargs.get('sampler'))
    if identity is None or params is None or set(kwargs) - _KEYABLE:
        return _generate(model, tokenizer, prompt=prompt, verbose=verbose, **kwargs)
    ids = _encode(tokenizer, prompt)
    extra = {'max_kv_size': kwargs['max_kv_size']} if 'max_kv_size' in kwargs else None
    max_tokens = kwargs.get('max_tokens', 256)
    if paths.REHEARSAL and max_tokens != paths.rehearsal_tokens(max_tokens):
        kwargs['max_tokens'] = max_tokens = paths.rehearsal_tokens(max_tokens)
    base = base_key(identity, ids, max_tokens, params, extra)
    greedy = _is_greedy(params)
    key = _key_for(base, _next_occurrence(base, greedy), greedy)
    store = cache()
    if reads_enabled():
        hit = store.get(key)
        if hit is not None:
            store.hits += 1
            return hit
    store.misses += 1
    text = _generate(model, tokenizer, prompt=ids, verbose=verbose, **kwargs)
    store.put(key, text, identity, {'max_tokens': max_tokens, 'sampler': params})
    return text


def _run_batch(model, tokenizer, token_lists, max_tokens, sampler, size, on_done,
               heartbeat, total):
    """Continuous batching over `token_lists`; on_done(i, text) as each ends."""
    from mlx_lm.generate import BatchGenerator
    gen = BatchGenerator(model,
                         stop_tokens=[[t] for t in tokenizer.eos_token_ids],
                         sampler=sampler, completion_batch_size=size,
                         prefill_batch_size=min(size, 8))
    try:
        uids = gen.insert(token_lists, list(max_tokens))
        index = {uid: i for i, uid in enumerate(uids)}
        tokens = {uid: [] for uid in uids}
        while True:
            responses = gen.next_generated()
            if not responses:
                break
            for r in responses:
                if r.finish_reason != 'stop':
                    tokens[r.uid].append(r.token)
                if r.finish_reason is not None:
                    on_done(index[r.uid], tokenizer.decode(tokens[r.uid]))
                    heartbeat.tick(done=1, total=total)
            heartbeat.tick(tokens=len(responses), total=total)
    finally:
        gen.close()


def generate_many(model, tokenizer, prompts, *, max_tokens=256, sampler=None,
                  batch=None, label='llm-batch', _batch_runner=None):
    """Generate every prompt; misses go through the GPU in batches.

    Returns the texts in prompt order. Each prompt counts as one call for the
    occurrence numbering, exactly as a loop of generate() calls would, so a
    loop and a batch over the same prompts hit the same entries.
    """
    texts, todo, aliases = _plan(model, tokenizer, prompts, max_tokens, sampler,
                                 advance=True)
    _fill(model, tokenizer, todo, sampler, batch, label, _batch_runner,
          into=texts)
    by_key = {key: texts[i] for i, key, _ids, _mt in todo if key is not None}
    for i, key in aliases:
        texts[i] = by_key[key]
    return texts


def prefetch(model, tokenizer, prompts, *, max_tokens=256, sampler=None,
             batch=None, label='llm-prefetch', _batch_runner=None):
    """Fill the cache for calls a sequential loop is about to make.

    Does not advance the occurrence counters: the loop's own generate() calls
    still count, find their answers in the cache, and behave exactly as
    before. Returns how many prompts were generated.
    """
    _texts, todo, _aliases = _plan(model, tokenizer, prompts, max_tokens,
                                   sampler, advance=False)
    _fill(model, tokenizer, todo, sampler, batch, label, _batch_runner)
    return len(todo)


def _plan(model, tokenizer, prompts, max_tokens, sampler, advance):
    identity = identity_of(model)
    params = _sampler_params(sampler)
    prompts = list(prompts)
    texts = [None] * len(prompts)
    todo = []         # (i, key, token ids, max_tokens)
    aliases = []      # (i, key): the same greedy call again — generated once
    queued = set()
    if isinstance(max_tokens, int):
        max_tokens = [max_tokens] * len(prompts)
    max_tokens = [paths.rehearsal_tokens(mt) for mt in max_tokens]
    greedy = _is_greedy(params or {})
    pending = {}
    store = cache() if identity is not None and params is not None else None
    for i, (prompt, mt) in enumerate(zip(prompts, max_tokens)):
        ids = _encode(tokenizer, prompt)
        if store is None:
            todo.append((i, None, ids, mt))
            continue
        base = base_key(identity, ids, mt, params)
        if advance:
            n = _next_occurrence(base, greedy)
        else:
            n = _peek_occurrence(base, greedy, pending.get(base, 0))
            pending[base] = pending.get(base, 0) + 1
        key = _key_for(base, n, greedy)
        hit = store.get(key) if reads_enabled() else None
        if hit is not None:
            store.hits += 1
            texts[i] = hit
        elif key in queued:
            aliases.append((i, key))
        else:
            queued.add(key)
            todo.append((i, key, ids, mt))
    return texts, todo, aliases


def _fill(model, tokenizer, todo, sampler, batch, label, batch_runner, into=None):
    if not todo:
        return
    size = batch_size() if batch is None else max(1, int(batch))
    identity = identity_of(model)
    params = _sampler_params(sampler)
    store = cache()
    heartbeat = _Heartbeat(label)

    def done(j, text):
        i, key, _ids, mt = todo[j]
        if key is not None:
            store.misses += 1
            store.put(key, text, identity, {'max_tokens': mt, 'sampler': params,
                                            'batched': size > 1})
        if into is not None:
            into[i] = text

    if size <= 1:
        from mlx_lm import generate as _generate
        kw = {'sampler': sampler} if sampler is not None else {}
        for j, (_i, _k, ids, mt) in enumerate(todo):
            done(j, _generate(model, tokenizer, prompt=ids, max_tokens=mt,
                              verbose=False, **kw))
            heartbeat.tick(done=1, total=len(todo))
    else:
        runner = batch_runner or _run_batch
        runner(model, tokenizer, [ids for _i, _k, ids, _mt in todo],
               [mt for _i, _k, _ids, mt in todo], sampler, size, done,
               heartbeat, len(todo))


def stats():
    store = _cache
    if store is None:
        return 'gen-cache: unused'
    total = store.hits + store.misses
    rate = f'{100 * store.hits / total:.0f}%' if total else '—'
    return (f'gen-cache: {store.hits} hits, {store.misses} generated '
            f'({rate} replayed) — {store.path}')


# ── `aro check` verdicts ─────────────────────────────────────────────────────
# The generation stages each shell out to `aro check` with their own helper,
# several times per item. On a rerun whose generations all come from the cache
# those spawns are what is left, so they are cached too: keyed by the binary's
# content (a worktree build reports version 'dev' whatever its grammar) and
# every file in the checked directory. A rebuilt `aro` re-checks everything —
# validation follows the language, generation does not.

_binary_digests = {}


def _binary_digest(binary):
    import shutil
    path = shutil.which(binary) or binary
    try:
        st = os.stat(path)
    except OSError:
        return None
    key = (path, st.st_size, st.st_mtime_ns)
    if key not in _binary_digests:
        h = hashlib.sha256()
        with open(path, 'rb') as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b''):
                h.update(chunk)
        _binary_digests[key] = h.hexdigest()
    return _binary_digests[key]


def aro_check_dir(directory, timeout=10, binary='aro', extra_args=()):
    """`subprocess.run([binary, 'check', directory, ...])`, cached.

    Returns a CompletedProcess. A timeout or a missing binary raises exactly as
    subprocess.run would, and is never cached.
    """
    import subprocess
    cmd = [binary, 'check', str(directory), *extra_args]
    digest = _binary_digest(binary)
    if digest is None:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    h = hashlib.sha256(f'{digest}\0{list(extra_args)}\n'.encode())
    root = Path(directory)
    for f in sorted(p for p in root.rglob('*') if p.is_file()):
        h.update(f'{f.relative_to(root)}\0'.encode())
        h.update(f.read_bytes())
        h.update(b'\n')
    key = h.hexdigest()
    store = cache()
    if reads_enabled():
        row = store.get_verdict(key)
        if row is not None:
            return subprocess.CompletedProcess(cmd, row[0], row[1], row[2])
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    store.put_verdict(key, r.returncode, r.stdout, r.stderr)
    return r
