"""Local Dreaming Engine (`claude-note dream`): distill raw sessions into `_profile.md` & `_ledger.md`.

While hybrid retrieval (BM25-OR + local vector + rerank) excels at pinpoint lookup,
three classes of questions defeat raw chunk retrieval alone:
  1. Multi-session aggregation / counting across 3-6+ scattered sessions
  2. Implicit user preferences & recurring habits spread across history
  3. Cross-session temporal reasoning & fact supersession

`claude-note dream` solves all three locally in plain Markdown:
  - Deterministic mode (default, 0 LLM calls): extracts dated preference, update,
    and numeric/event lines into `_profile.md` and `_ledger.md`.
  - LLM dreaming mode (`--llm`, uses `claude -p` on your existing Claude subscription,
    $0 memory SaaS bill): incrementally distills sessions in batches (cached by
    content SHA-256) into compact dated atomic facts (`_ledger.md`) and a rolling
    user/project profile (`_profile.md`) with explicit supersession and `[[note]]`
    provenance links.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import json
import os
import re
import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Optional

from . import egress

PROFILE_FILENAME = "_profile.md"
LEDGER_FILENAME = "_ledger.md"
CACHE_FILENAME = ".dream-cache.json"

_DATE_RE = re.compile(
    r"\b((?:19|20)\d{2}[-/]\d{1,2}[-/]\d{1,2}"
    r"|(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\s+\d{1,2},?\s+(?:19|20)\d{2})\b",
    re.I,
)
_PREF_RE = re.compile(
    r"\b(prefer|favorite|favourite|love|hate|dislike|always|never|usually|avoid|recommend|allergic|vegetarian|vegan|budget)\b",
    re.I,
)
_UPDATE_RE = re.compile(
    r"\b(switched|changed|moved|updated|replaced|upgraded|bought|sold|quit|started|joined|adopted|new|now\s+(?:use|live|work|have|own))\b",
    re.I,
)
_NUM_RE = re.compile(r"\b\d+(?:\.\d+)?\s*(?:times|days|weeks|months|years|hours|minutes|dollars|\$|%|km|miles|books|episodes|sessions|cups|lbs|kg)\b", re.I)


@dataclass
class DreamSession:
    session_id: str
    date: str
    text: str
    sha256: str = ""
    source_path: str = ""

    def __post_init__(self) -> None:
        if not self.sha256:
            self.sha256 = hashlib.sha256(self.text.encode("utf-8")).hexdigest()[:16]


@dataclass
class DreamSummary:
    session_id: str
    date: str
    facts: list[str]
    preferences: list[str]


def _extract_date(text: str, fallback: str = "") -> str:
    for line in text.splitlines()[:15]:
        low = line.lower().strip()
        if low.startswith(("date:", "created:", "updated:")):
            val = line.split(":", 1)[1].strip().strip('"\'')
            if val:
                return val
    m = _DATE_RE.search(text[:600])
    return m.group(1) if m else fallback


def _strip_frontmatter(text: str) -> str:
    if not text.startswith("---\n"):
        return text
    end = text.find("\n---\n", 4)
    return text[end + 5:] if end != -1 else text


def load_sessions_from_dir(directory: Path) -> list[DreamSession]:
    """Load Markdown notes/sessions from `directory`, skipping managed dream/timeline files."""
    skip = {PROFILE_FILENAME, LEDGER_FILENAME, "_timeline.md"}
    sessions: list[DreamSession] = []
    for p in sorted(directory.glob("*.md")):
        if p.name in skip or p.name.startswith("."):
            continue
        raw = p.read_text(encoding="utf-8", errors="replace")
        date = _extract_date(raw)
        body = _strip_frontmatter(raw).strip()
        sessions.append(DreamSession(session_id=p.stem, date=date, text=body, source_path=str(p.resolve())))
    sessions.sort(key=lambda s: (s.date or "9999-99-99", s.session_id))
    return sessions


def distill_deterministic(session: DreamSession, max_facts: int = 8) -> DreamSummary:
    """Fast stdlib-only fact & preference distillation (0 LLM calls)."""
    facts: list[str] = []
    prefs: list[str] = []
    seen: set[str] = set()
    for raw_line in session.text.splitlines():
        line = raw_line.strip().lstrip("-*• ").strip()
        if len(line) < 16 or line.startswith("#"):
            continue
        compact = re.sub(r"\s+", " ", line)[:220]
        key = compact.lower()
        if key in seen:
            continue
        is_pref = bool(_PREF_RE.search(compact))
        is_fact = bool(_UPDATE_RE.search(compact) or _NUM_RE.search(compact))
        if is_pref and len(prefs) < 4:
            seen.add(key)
            prefs.append(compact)
        elif is_fact and len(facts) < max_facts:
            seen.add(key)
            facts.append(compact)
    return DreamSummary(
        session_id=session.session_id,
        date=session.date,
        facts=facts,
        preferences=prefs,
    )


def _default_claude_caller(
    prompt: str,
    model: str = "haiku",
    timeout: float = 120.0,
    backend: Optional[str] = None,
    sources: Optional[list[str]] = None,
) -> str:
    from . import llm_backend
    prepared = egress.prepare(prompt, audience="model", sources=sources or [])
    return llm_backend.run_prompt(prepared, model=model, backend=backend, timeout=timeout)


def build_batch_distill_prompt(sessions: list[DreamSession], max_chars_per_session: int = 3200) -> str:
    """Build a compact batch distillation prompt returning strict JSON keyed by session_id."""
    blocks = []
    for s in sessions:
        snippet = s.text[:max_chars_per_session]
        blocks.append(f"=== SESSION id={s.session_id} date={s.date or 'unknown'} ===\n{snippet}")
    joined = "\n\n".join(blocks)
    return (
        "You are distilling user conversation sessions into a compact, high-precision personal memory ledger.\n"
        "For EACH session below, extract ONLY concrete, user-specific facts:\n"
        "  1. `facts`: 2-6 ultra-concise dated bullets capturing every specific user event, count/quantity, "
        "purchase, trip, project, person/pet name, schedule, location, or fact update (e.g. 'Switched from X to Y').\n"
        "  2. `preferences`: 0-3 concise bullets capturing user tastes, constraints, dislikes, hobbies, style, or explicit preferences.\n"
        "Preserve exact names, numbers, dates, and brands. Omit generic assistant filler.\n"
        "Return ONLY valid JSON mapping each session `id` to `{\"facts\": [...], \"preferences\": [...]}`.\n\n"
        f"{joined}\n\nJSON:"
    )


def _parse_json_object(raw: str) -> dict:
    cleaned = raw.strip()
    if "```" in cleaned:
        m = re.search(r"```(?:json)?\s*(\{.*?\})\s*```", cleaned, re.S)
        if m:
            cleaned = m.group(1)
    start = cleaned.find("{")
    end = cleaned.rfind("}")
    if start != -1 and end > start:
        cleaned = cleaned[start:end + 1]
    return json.loads(cleaned)


def distill_sessions_llm(
    sessions: list[DreamSession],
    *,
    cache: dict[str, dict] | None = None,
    batch_size: int = 8,
    model: str = "haiku",
    backend: Optional[str] = None,
    caller: Optional[Callable[[str, str], str]] = None,
    max_workers: int = 6,
) -> list[DreamSummary]:
    """Distill sessions in batches with SHA-256 caching; falls back cleanly to deterministic on parse/egress failure."""
    cache = cache if cache is not None else {}

    missing = [s for s in sessions if s.sha256 not in cache]
    batches = [missing[i:i + max(1, batch_size)] for i in range(0, len(missing), max(1, batch_size))]

    def _run_batch(batch: list[DreamSession]) -> tuple[list[DreamSession], dict]:
        prompt = build_batch_distill_prompt(batch)
        try:
            if caller is not None:
                raw = caller(prompt, model)
            else:
                batch_sources = [s.source_path for s in batch if s.source_path]
                raw = _default_claude_caller(prompt, model=model, backend=backend, sources=batch_sources)
            parsed = _parse_json_object(raw)
        except Exception:
            parsed = {}
        return batch, parsed

    workers = max(1, min(max_workers, len(batches))) if batches else 1
    if workers == 1:
        results = [_run_batch(b) for b in batches]
    else:
        results = []
        with ThreadPoolExecutor(max_workers=workers) as pool:
            futs = [pool.submit(_run_batch, b) for b in batches]
            for fut in as_completed(futs):
                results.append(fut.result())

    # Only persist verified LLM results into `cache`; keep deterministic fallbacks transient
    # so granting egress or retrying later still runs the LLM on previously-skipped sessions.
    fallbacks: dict[str, dict] = {}
    for batch, parsed in results:
        for s in batch:
            entry = parsed.get(s.session_id)
            if isinstance(entry, dict):
                facts = [str(x).strip() for x in (entry.get("facts") or []) if str(x).strip()][:8]
                prefs = [str(x).strip() for x in (entry.get("preferences") or []) if str(x).strip()][:4]
                cache[s.sha256] = {"facts": facts, "preferences": prefs}
            else:
                det = distill_deterministic(s)
                fallbacks[s.sha256] = {"facts": det.facts, "preferences": det.preferences}

    out: list[DreamSummary] = []
    for s in sessions:
        entry = cache.get(s.sha256) or fallbacks.get(s.sha256) or {}
        out.append(DreamSummary(
            session_id=s.session_id,
            date=s.date,
            facts=list(entry.get("facts") or []),
            preferences=list(entry.get("preferences") or []),
        ))
    return out


def render_ledger_md(summaries: list[DreamSummary], title: str = "Dream Memory Ledger") -> str:
    """Render chronological atomic facts across all sessions as plain Markdown."""
    lines = [
        "---",
        "type: reference",
        f'title: "{title}"',
        "tags: [dream, ledger]",
        "---",
        "",
        f"# {title}",
        "",
    ]
    for s in summaries:
        if not s.facts:
            continue
        hdr = f"## {s.date or 'undated'} · [[{s.session_id}]]"
        lines.append(hdr)
        for f in s.facts:
            lines.append(f"- {f}")
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def render_profile_md(summaries: list[DreamSummary], title: str = "Dream User Profile") -> str:
    """Render consolidated preferences & traits across all sessions as plain Markdown."""
    lines = [
        "---",
        "type: reference",
        f'title: "{title}"',
        "tags: [dream, profile]",
        "---",
        "",
        f"# {title}",
        "",
    ]
    seen: set[str] = set()
    for s in summaries:
        for p in s.preferences:
            key = p.lower()
            if key in seen:
                continue
            seen.add(key)
            tag = f" ({s.date}, [[{s.session_id}]])" if s.date else f" ([[{s.session_id}]])"
            lines.append(f"- {p}{tag}")
    lines.append("")
    return "\n".join(lines)


def _upsert_managed_markdown(path: Path, full_doc: str, block_id: str) -> None:
    """Write or update only the managed block in `path`, preserving any human edits outside it."""
    start_marker = f"<!-- claude-note:{block_id}:start -->"
    end_marker = f"<!-- claude-note:{block_id}:end -->"

    # Split generated document into frontmatter+title header vs managed body
    body_start = full_doc.find("\n# ")
    if body_start != -1:
        after_title = full_doc.find("\n", body_start + 1)
        header = full_doc[:after_title + 1] if after_title != -1 else ""
        body = full_doc[after_title + 1:].strip() if after_title != -1 else full_doc.strip()
    else:
        header = ""
        body = full_doc.strip()

    managed = f"{start_marker}\n{body}\n{end_marker}"
    if not path.exists():
        content = f"{header}\n{managed}\n" if header else f"{managed}\n"
        path.write_text(content, encoding="utf-8")
        return

    existing = path.read_text(encoding="utf-8", errors="replace")
    s_idx = existing.find(start_marker)
    e_idx = existing.find(end_marker)
    if s_idx != -1 and e_idx != -1 and e_idx > s_idx:
        updated = existing[:s_idx] + managed + existing[e_idx + len(end_marker):]
    else:
        updated = existing.rstrip() + "\n\n" + managed + "\n"
    path.write_text(updated, encoding="utf-8")


def dream_directory(
    directory: Path,
    *,
    use_llm: bool = False,
    model: str = "haiku",
    backend: Optional[str] = None,
    batch_size: int = 8,
    caller: Optional[Callable[[str, str], str]] = None,
) -> tuple[Path, Path, int]:
    """Run local dreaming on `directory`, updating managed blocks in `_profile.md` and `_ledger.md`."""
    sessions = load_sessions_from_dir(directory)
    cache_path = directory / CACHE_FILENAME
    cache: dict[str, dict] = {}
    if cache_path.is_file():
        try:
            cache = json.loads(cache_path.read_text(encoding="utf-8"))
        except Exception:
            cache = {}

    if use_llm:
        summaries = distill_sessions_llm(
            sessions, cache=cache, batch_size=batch_size, model=model, backend=backend, caller=caller
        )
        cache_path.write_text(json.dumps(cache, indent=1), encoding="utf-8")
    else:
        summaries = [distill_deterministic(s) for s in sessions]

    ledger_path = directory / LEDGER_FILENAME
    profile_path = directory / PROFILE_FILENAME
    _upsert_managed_markdown(ledger_path, render_ledger_md(summaries), "dream-ledger")
    _upsert_managed_markdown(profile_path, render_profile_md(summaries), "dream-profile")
    return profile_path, ledger_path, len(sessions)


_STOPWORDS = frozenset(
    "a an the and or but if then else when where what which who whom whose how why "
    "is are was were be been being have has had do does did will would could should "
    "can may might must i me my mine we us our you your yours he him his she her hers "
    "it its they them their this that these those in on at to for of with by from as "
    "about into over after before during between out up down off above below any some "
    "many much more most other another such no not only own same so than too very just "
    "also get got give tell know think want need like really currently recently".split()
)


def dream_expand_sessions(
    query: str,
    summaries: list[DreamSummary],
    already_selected: list[str],
    *,
    max_extra: int = 4,
) -> list[str]:
    """Select up to `max_extra` additional session_ids whose distilled dream facts/preferences
    strongly match `query` but were outside the initial top-K QMD retrieval."""
    tokens = [
        t for t in re.findall(r"[a-z0-9]{3,}", query.lower())
        if t not in _STOPWORDS
    ]
    if not tokens:
        return []
    # Build simple stems (strip trailing s/es/ed/ing) for higher recall on plurals/verbs
    stems = {re.sub(r"(?:ing|ed|es|s)$", "", t) or t for t in tokens}
    selected = set(already_selected)
    scored: list[tuple[float, str]] = []
    for s in summaries:
        if s.session_id in selected:
            continue
        blob = " ".join(s.facts + s.preferences).lower()
        if not blob:
            continue
        blob_words = set(re.findall(r"[a-z0-9]{3,}", blob))
        blob_stems = {re.sub(r"(?:ing|ed|es|s)$", "", w) or w for w in blob_words}
        exact_hits = sum(1 for t in tokens if t in blob_words)
        stem_hits = sum(1 for st in stems if st in blob_stems)
        score = exact_hits * 2.0 + stem_hits * 1.0
        if score >= 1.0:
            scored.append((score, s.session_id))
    scored.sort(key=lambda x: (-x[0], x[1]))
    return [sid for _, sid in scored[:max_extra]]


def compose_dream_context(
    summaries: list[DreamSummary],
    retrieved_sessions_text: str,
    *,
    max_ledger_chars: int = 24000,
) -> str:
    """Combine full-history dream profile + dated fact ledger with verbatim retrieved sessions."""
    profile_lines = []
    ledger_lines = []
    for s in summaries:
        for p in s.preferences:
            profile_lines.append(f"- [{s.date or 'undated'}] {p}")
        if s.facts:
            joined = "; ".join(s.facts)
            ledger_lines.append(f"- [{s.date or 'undated'} | {s.session_id}] {joined}")

    parts = []
    if profile_lines:
        parts.append("=== USER PROFILE & PREFERENCES (ALL SESSIONS) ===\n" + "\n".join(profile_lines))
    if ledger_lines:
        ledger_block = "\n".join(ledger_lines)
        if len(ledger_block) > max_ledger_chars:
            ledger_block = ledger_block[-max_ledger_chars:]
        parts.append("=== CHRONOLOGICAL FACT LEDGER (ALL SESSIONS) ===\n" + ledger_block)
    parts.append("=== TOP RETRIEVED VERBATIM SESSIONS (CHRONOLOGICAL) ===\n" + retrieved_sessions_text)
    return "\n\n".join(parts)
