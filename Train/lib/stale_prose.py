"""Stale documentation prose, filtered by passage before it is mined (GitLab #928).

The miners that turn Book/, the wiki and Proposals/ into training pairs gate
the *code* they emit — `aro check`, the catalogs — but the *prose* they feed
the teacher is taken as fact. Several high-traffic passages state things the
language does not do (verbs in angle brackets, a 404 from an empty
`Retrieve`, invented verbs such as `Grant`), and history prose ("X used to …
until GitLab #NNN") states two behaviours at once. A Q&A generator grounded
in such a passage teaches whatever it says, and a model cannot tell the stale
half from the current one.

This module is the one filter every documentation miner applies (04, 06's Book
phases, 10, scripts/29). A passage is a heading plus its body; it is

* **dropped** when `data/corpus/stale_passages.json` names it (file, section,
  claim) — the list of known-stale passages, which shrinks as the sources are
  fixed;
* **dropped** when an ```aro block in it is a known-failing documentation
  example (`Scripts/doc-examples-baseline.txt`), fails `aro check` against the
  current build, or names a verb or Compute qualifier the catalogs
  (lib/aro_*_catalog.json) do not have;
* **rewritten** otherwise: history sentences are removed and issue citations
  are stripped, so what reaches the teacher is the present-tense rule only.

Fences the documentation itself marks as not-a-program (```aro-invalid,
```aro-grammar, ```aro-pseudo, or an `<!-- aro-check: skip … -->` directive)
are not judged as code: they are the "this is wrong" half of an explanation,
and the miners' ```aro extractors do not pick them up.

`aro check` verdicts are cached in the generation cache's verdict table, keyed
by the binary's content, so a rerun over unchanged documentation spawns
nothing.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

import paths

STALE_PASSAGES_FILE = paths.CORPUS_DIR / 'stale_passages.json'
DOC_BASELINE_FILE = paths.REPO_ROOT / 'Scripts' / 'doc-examples-baseline.txt'

# ── History sentences ────────────────────────────────────────────────────────
# A sentence that narrates how the language behaved before is dropped whole:
# keeping its first half ("an unknown qualifier returned its input
# unchanged") is exactly the failure this module exists to prevent.

_PASSIVE_BEFORE_USED = {'is', 'are', 'be', 'been', 'being', 'was', 'were',
                        'get', 'gets', 'got', 'getting', "isn't", "aren't"}

_HISTORY_RES = (
    # "was … until", "did not until GitLab #558"
    re.compile(r'\b(?:was|were|had|did|used)\b[^.;:]*\buntil\b', re.I),
    re.compile(r'\buntil\s+(?:GitLab\s+)?#\d+', re.I),
    re.compile(r'\b(?:before|prior to)\s+(?:GitLab\s+)?#\d+', re.I),
    re.compile(r'\bno longer\b(?!\s+(?:exists?|referenced|needed|in use)\b)', re.I),
    re.compile(r"\b(?:not|n't)\b[^.;]*\bany\s?more\b", re.I),
    # "previously" as an adverb of history, not the participle adjective in
    # "a previously recorded event stream".
    re.compile(r'\b(?:previously|formerly)\b(?!\s+(?:recorded|defined|declared|'
               r'bound|stored|published|saved|seen|registered|computed|created|'
               r'emitted|loaded|written|read|cached|installed)\b)', re.I),
    re.compile(r'\bin (?:earlier|older|previous|past) (?:versions?|releases?)\b', re.I),
    re.compile(r'\bthe old (?:behaviou?r|syntax|spelling|form|rule|way|default)\b', re.I),
    re.compile(r'\b(?:was|were) not always\b', re.I),
    re.compile(r'\bit once\b', re.I),
)
_USED_TO_RE = re.compile(r'\b(\S+)\s+used to\b', re.I)
# A GitLab citation in a sentence that is also in the past tense is bug
# history ("both fell through to 200 (GitLab #830)"); in a present-tense
# sentence it is only a citation and is rewritten away.
_ISSUE_RE = re.compile(r'GitLab\s+#\d+', re.I)
_PAST_TENSE_RE = re.compile(
    r'\b(?:was|were|had|did|fell|broke|silently|regressed|returned|accepted|'
    r'rejected|crashed|ignored|dropped)\b', re.I)
_CITATION_RES = (
    re.compile(r'\s*\((?:see\s+)?GitLab\s+#\d+(?:\s*[,;/]\s*(?:GitLab\s+)?#\d+)*'
               r'(?:[^()]{0,40})?\)', re.I),
    re.compile(r',?\s+since\s+GitLab\s+#\d+', re.I),
    re.compile(r'\s*[—–-]\s*GitLab\s+#\d+(?:\s*,\s*#\d+)*', re.I),
)

_SENTENCE_SPLIT_RE = re.compile(r'(?<=[.!?])\s+(?=[A-Z`*(\["“_])')


def is_history_sentence(sentence: str) -> bool:
    """True when `sentence` narrates a behaviour the language had before."""
    s = sentence or ''
    for m in _USED_TO_RE.finditer(s):
        if m.group(1).lower().strip('*_`') not in _PASSIVE_BEFORE_USED:
            return True
    if any(r.search(s) for r in _HISTORY_RES):
        return True
    if _ISSUE_RE.search(s) and _PAST_TENSE_RE.search(s):
        return True
    return False


def strip_citations(sentence: str) -> str:
    out = sentence
    for r in _CITATION_RES:
        out = r.sub('', out)
    return out


def _is_structural(line: str) -> bool:
    s = line.strip()
    return (not s or s.startswith('#') or s.startswith('|') or s.startswith('<!--')
            or s in ('---', '***') or s.startswith('!['))


def strip_history(text: str):
    """(text, dropped_sentences): history sentences removed, citations stripped.

    Fenced code is passed through untouched; headings and table separators are
    structure, not claims. A paragraph that loses nothing is kept byte for
    byte, so an unaffected section reaches the teacher unchanged.
    """
    dropped = []
    out_lines = []
    para = []

    def flush():
        if not para:
            return
        joined = ' '.join(l.strip() for l in para)
        prefix = ''
        m = re.match(r'^(\s*(?:[-*+]|\d+[.)]|>)\s+)', para[0])
        if m:
            prefix = m.group(1)
            joined = joined[len(m.group(1).strip()):].strip()
        sentences = _SENTENCE_SPLIT_RE.split(joined)
        kept = []
        for s in sentences:
            if is_history_sentence(s):
                dropped.append(s.strip())
            else:
                kept.append(strip_citations(s))
        if len(kept) == len(sentences) and all(
                a == b for a, b in zip(kept, sentences)):
            out_lines.extend(para)
        elif kept:
            out_lines.append(prefix + ' '.join(k.strip() for k in kept if k.strip()))
        para.clear()

    fence = None
    for line in (text or '').split('\n'):
        stripped = line.strip()
        if fence is not None:
            out_lines.append(line)
            if stripped.startswith(fence) and set(stripped) <= {fence[0]}:
                fence = None
            continue
        m = re.match(r'^\s*(`{3,}|~{3,})', line)
        if m:
            flush()
            fence = m.group(1)
            out_lines.append(line)
            continue
        if _is_structural(line):
            flush()
            if stripped.startswith('|') and is_history_sentence(stripped):
                dropped.append(stripped)
                continue
            out_lines.append(strip_citations(line) if stripped.startswith('#')
                             else line)
            continue
        if re.match(r'^\s*(?:[-*+]|\d+[.)]|>)\s+', line) and para:
            flush()     # a new list item / quote line is its own unit
        para.append(line)
    flush()
    result = re.sub(r'\n{3,}', '\n\n', '\n'.join(out_lines))
    return result, dropped


# ── The denylist ─────────────────────────────────────────────────────────────

def load_denylist(path=None) -> list:
    p = Path(path) if path else STALE_PASSAGES_FILE
    if not p.exists():
        return []
    data = json.loads(p.read_text())
    return list(data.get('passages', [])) if isinstance(data, dict) else list(data)


def source_key(path) -> str:
    """The repository-relative name a denylist entry matches against.

    Wiki pages live outside the repository (cloned on first use), so they are
    named `wiki/<page>.md` wherever the clone is.
    """
    p = Path(path)
    if 'wiki' in p.parts and p.suffix == '.md':
        return f'wiki/{p.name}'
    try:
        return str(p.resolve().relative_to(paths.REPO_ROOT.resolve()))
    except ValueError:
        return str(p)


def _file_matches(entry_file: str, key: str) -> bool:
    if entry_file in ('*', ''):
        return True
    entry_file = entry_file.rstrip('/')
    # A file, the same file named from further up, or a whole directory.
    return (key == entry_file or key.endswith('/' + entry_file)
            or key.startswith(entry_file + '/'))


def denied(key: str, heading: str, body: str, denylist) -> dict | None:
    """The denylist entry covering this passage, or None.

    An entry names a `file` (repository-relative, or `*`), and optionally a
    `section` (case-insensitive substring of the heading) and/or a `pattern`
    (a regex the passage must contain). An entry with neither covers the whole
    file.
    """
    head = (heading or '').lower()
    for entry in denylist or ():
        if not _file_matches(entry.get('file', ''), key):
            continue
        section = (entry.get('section') or '').lower()
        if section and section not in head:
            continue
        pattern = entry.get('pattern')
        if pattern and not re.search(pattern, f'{heading}\n{body}', re.M):
            continue
        return entry
    return None


def must_not_include_claims(denylist=None) -> list:
    """The stale claims, phrased as they would appear in a wrong answer —
    for the `doc_qa` rubric's must_not_include (GitLab #928)."""
    out = []
    for entry in (load_denylist() if denylist is None else denylist):
        out.extend(entry.get('must_not_include', []))
    return sorted(set(out))


# ── Code embedded in a passage ───────────────────────────────────────────────

_FENCE_OPEN_RE = re.compile(r'^(\s*)(`{3,}|~{3,})\s*([A-Za-z0-9_-]*)')
_SKIP_DIRECTIVE_RE = re.compile(r'<!--\s*aro-check:\s*skip\b[^>]*-->', re.I)
_NOT_A_PROGRAM_TAGS = {'aro-invalid', 'aro-grammar', 'aro-pseudo'}


def aro_fences(text: str):
    """[(body, skip_reason)] for every ```aro… fence in `text`."""
    lines = (text or '').split('\n')
    out = []
    i = 0
    while i < len(lines):
        m = _FENCE_OPEN_RE.match(lines[i])
        if not m:
            i += 1
            continue
        indent, ticks, info = m.groups()
        j = i + 1
        while j < len(lines):
            s = lines[j].strip()
            if s.startswith(ticks[0] * len(ticks)) and set(s) <= {ticks[0]}:
                break
            j += 1
        if info.lower().startswith('aro'):
            body = '\n'.join(l[len(indent):] if l.startswith(indent) else l
                             for l in lines[i + 1:j])
            reason = None
            if info.lower() in _NOT_A_PROGRAM_TAGS:
                reason = f'fence tagged {info}'
            else:
                for k in range(i - 1, max(i - 4, -1), -1):
                    if not lines[k].strip():
                        continue
                    if _SKIP_DIRECTIVE_RE.search(lines[k]):
                        reason = 'aro-check: skip'
                    break
            out.append((body, reason))
        i = j + 1
    return out


def baseline_key(key: str, body: str) -> str:
    """Scripts/check-doc-examples.py's name for a block (file + text digest)."""
    normalized = '\n'.join(l.rstrip() for l in body.split('\n')).strip()
    return f'{key}:{hashlib.sha256(normalized.encode()).hexdigest()[:12]}'


_baseline_cache = {}


def load_baseline(path=None) -> set:
    p = Path(path) if path else DOC_BASELINE_FILE
    if str(p) in _baseline_cache:
        return _baseline_cache[str(p)]
    keys = set()
    if p.exists():
        for line in p.read_text().splitlines():
            line = line.split('#', 1)[0].strip()
            if line:
                keys.add(line)
    _baseline_cache[str(p)] = keys
    return keys


_FEATURE_SET_RE = re.compile(r'^\s*\([^()\n]+:[^()\n]+\)\s*(?:when[^{\n]*)?\{', re.M)
_ENTRY_POINT_RE = re.compile(r'^\s*\(\s*Application-Start\s*:', re.M)
_PREAMBLE = ('(Application-Start: Documentation Example) {\n'
             '    Return an <OK: status> for the <startup>.\n}\n\n')
_STATEMENT_KEYWORDS = None


def _keywords():
    global _STATEMENT_KEYWORDS
    if _STATEMENT_KEYWORDS is None:
        import aro_oracle
        _STATEMENT_KEYWORDS = set(aro_oracle.LANGUAGE_KEYWORDS) | {
            'given', 'then', 'expect'}
    return _STATEMENT_KEYWORDS


def catalog_problems(code: str, catalog=None) -> list:
    """Verbs and Compute qualifiers the catalogs do not have."""
    import fact_check
    cat = catalog or fact_check.load_catalog()
    if not cat.get('verbs'):
        return []
    problems = []
    for verb in fact_check.hallucinated_verbs(code, cat):
        if verb.lower() not in _keywords():
            problems.append(f'unknown verb {verb!r}')
    for q in fact_check.hallucinated_qualifiers(code, cat):
        problems.append(f'unknown Compute qualifier {q!r}')
    return problems


def _aro_binary():
    try:
        import aro_oracle
        return aro_oracle.aro_bin()
    except Exception:
        return None


def check_code(body: str, binary=None, timeout=30):
    """(ok, errors) the way Scripts/check-doc-examples.py judges a block.

    A block with a feature-set header is checked as an application (an
    `Application-Start` supplied when it has none); a run of statements goes
    through `aro check --syntax`. Warnings do not count. `ok is None` means no
    binary — never that the block is fine.
    """
    binary = binary or _aro_binary()
    if not binary:
        return None, 'aro_not_found'
    import gen_cache
    # An elided line (`...`, `…`) is the document saying "and so on", not
    # code; leaving it in turns every abridged example into a parse error.
    body = '\n'.join(l for l in body.split('\n')
                     if l.strip() not in ('...', '…', '(* ... *)'))
    has_fs = bool(_FEATURE_SET_RE.search(body))
    digest = gen_cache._binary_digest(binary)
    key = None
    store = None
    if digest:
        key = hashlib.sha256(
            f'stale_prose\0{digest}\0{has_fs}\0{body}'.encode()).hexdigest()
        try:
            store = gen_cache.cache()
            if gen_cache.reads_enabled():
                row = store.get_verdict(key)
                if row is not None:
                    return row[0] == 0, row[1]
        except Exception:
            store = None
    with tempfile.TemporaryDirectory() as tmp:
        if has_fs:
            source = (body if _ENTRY_POINT_RE.search(body)
                      else _PREAMBLE + body)
            (Path(tmp) / 'main.aro').write_text(source.rstrip('\n') + '\n')
            cmd = [binary, 'check', tmp, '--no-warnings']
        else:
            target = Path(tmp) / 'snippet.aro'
            target.write_text(body.rstrip('\n') + '\n')
            cmd = [binary, 'check', '--syntax', str(target), '--no-warnings']
        try:
            r = subprocess.run(cmd, capture_output=True, text=True,
                               timeout=timeout, cwd=tmp)
        except subprocess.TimeoutExpired:
            return False, 'timeout'
        except OSError as exc:
            return None, f'aro_not_runnable: {exc}'
    output = (r.stdout or '') + (r.stderr or '')
    errors = '\n'.join(l.strip() for l in output.splitlines()
                       if 'error:' in l and 'Found' not in l)[:1000]
    if store is not None and key:
        store.put_verdict(key, r.returncode, errors, '')
    return r.returncode == 0, errors


# Documentation of plugins: the verbs its examples call are the plugin's own
# (`Hash`, `Resize`, `Encrypt`), which neither the built-in catalogs nor a
# plugin-less `aro check` know. An unknown verb there is not a stale claim.
_PLUGIN_DOC_PREFIXES = ('Book/ThePluginGuide/',)
_UNKNOWN_VERB_ERROR_RE = re.compile(r"is not a verb of any action|Unknown action", re.I)
_EXCERPT_ERROR_RE = re.compile(
    r'Cannot rebind variable|Unknown user-defined action', re.I)


def is_plugin_doc(key: str) -> bool:
    return key.startswith(_PLUGIN_DOC_PREFIXES) or '/Plugins/' in key


def code_problems(text: str, key: str = '', *, check=True, baseline=None,
                  binary=None) -> list:
    """Why the ```aro code in `text` makes the passage untrustworthy ([] = fine)."""
    problems = []
    baseline = load_baseline() if baseline is None else baseline
    plugin_doc = is_plugin_doc(key)
    for body, skip in aro_fences(text):
        if skip or not body.strip():
            continue
        if key and baseline_key(key, body) in baseline:
            problems.append('known-failing documentation example '
                            '(Scripts/doc-examples-baseline.txt)')
            continue
        ok, err = check_code(body, binary=binary) if check else (None, '')
        if ok is None:
            # No verdict from the binary: the catalogs are what is left. With
            # a binary they would only add false positives — the checker
            # already rejects unknown verbs and qualifiers, and a regex over
            # the text reads a line of a multi-line string as a statement.
            cat = [p for p in catalog_problems(body)
                   if not (plugin_doc and p.startswith('unknown verb'))]
            problems.extend(cat)
            continue
        if ok is True:
            continue
        lines = [l for l in (err or '').splitlines() if l.strip()]
        if plugin_doc and lines and all(
                _UNKNOWN_VERB_ERROR_RE.search(l) for l in lines):
            continue
        # A run of bare statements is often a list of alternatives ("either
        # of these works"), which rebinds by construction; or it calls an
        # action another block defines. Neither is a stale claim.
        if (lines and not _FEATURE_SET_RE.search(body) and all(
                _EXCERPT_ERROR_RE.search(l) for l in lines)):
            continue
        first = lines[0] if lines else 'aro check failed'
        problems.append(f'aro check: {first[:160]}')
    return problems


# ── The passage verdict ──────────────────────────────────────────────────────

@dataclass
class Verdict:
    text: str | None                     # None = drop the passage
    reasons: list = field(default_factory=list)
    dropped_sentences: list = field(default_factory=list)

    @property
    def kept(self) -> bool:
        return self.text is not None


def enabled(env=None) -> bool:
    env = os.environ if env is None else env
    return env.get('ARO_TRAIN_STALE_FILTER', '1').strip().lower() not in (
        '0', 'off', 'false', 'no')


def filter_passage(body: str, source=None, heading: str = '', *, check=True,
                   denylist=None, baseline=None, binary=None,
                   min_chars: int = 0) -> Verdict:
    """Drop or rewrite one passage (a heading's body). See the module doc."""
    if not enabled():
        return Verdict(body)
    key = source_key(source) if source else ''
    deny = load_denylist() if denylist is None else denylist
    entry = denied(key, heading, body, deny)
    if entry is not None:
        return Verdict(None, [f"denylisted: {entry.get('claim', '')}"])
    problems = code_problems(body, key, check=check, baseline=baseline,
                             binary=binary)
    if problems:
        return Verdict(None, problems)
    cleaned, dropped = strip_history(body)
    if min_chars and len(cleaned.strip()) < min_chars:
        return Verdict(None, ['nothing left after removing history prose'],
                       dropped)
    return Verdict(cleaned, [], dropped)


_HEADING_RE = re.compile(r'^(#{1,3})\s+(.+?)\s*$')


def split_sections(text: str):
    """[(hashes, title, body)] — headings outside fenced code only.

    A `# comment` inside a ```yaml or ```bash block is not a heading; a
    regex over the whole text splits the fence in two and leaves both halves
    unbalanced.
    """
    chunks = [['', '', []]]
    fence = None
    for line in (text or '').split('\n'):
        s = line.strip()
        if fence is not None:
            chunks[-1][2].append(line)
            if s.startswith(fence) and set(s) <= {fence[0]}:
                fence = None
            continue
        m = re.match(r'^\s*(`{3,}|~{3,})', line)
        if m:
            fence = m.group(1)
            chunks[-1][2].append(line)
            continue
        h = _HEADING_RE.match(line)
        if h:
            chunks.append([h.group(1), h.group(2), []])
            continue
        chunks[-1][2].append(line)
    return [(h, t, '\n'.join(b)) for h, t, b in chunks]


def clean_document(text: str, source=None, *, check=True, denylist=None,
                   baseline=None, binary=None):
    """(text, report): every `#`–`###` section filtered, kept ones rejoined.

    For miners that hand the teacher a whole chapter at once. The report is
    {'sections', 'dropped': [(heading, reasons)], 'sentences_dropped'}.
    """
    report = {'sections': 0, 'dropped': [], 'sentences_dropped': 0}
    if not enabled():
        return text, report
    out = []
    for hashes, title, body in split_sections(text):
        if not hashes and not body.strip():
            continue
        report['sections'] += 1
        v = filter_passage(body, source, title, check=check, denylist=denylist,
                           baseline=baseline, binary=binary)
        report['sentences_dropped'] += len(v.dropped_sentences)
        if not v.kept:
            report['dropped'].append((title, v.reasons))
            continue
        if hashes:
            out.append(f'{hashes} {strip_citations(title)}')
        out.append(v.text.strip('\n'))
    return re.sub(r'\n{3,}', '\n\n', '\n\n'.join(o for o in out if o)), report
