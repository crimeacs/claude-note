"""Rolling chronological timeline & executive summary builder (`_timeline.md`).

Retrieval over chunked sessions excels at pinpoint facts, but whole-history
questions (summarization, global event ordering, standing instructions, and
cross-session contradictions) require a compact, rolling view of an entire
project or conversation.

This module builds and incrementally updates a single `_timeline.md` note per
project/conversation directory using either:
  1. Pure stdlib deterministic extraction (zero LLM calls), or
  2. Optional rolling LLM consolidation (e.g. `claude -p --model haiku`),
     bounded per batch and honoring `egress.model_env()`.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Optional

from . import egress

TIMELINE_FILENAME = "_timeline.md"

GLOBAL_QUERY_CUES = frozenset(
    "summarize summary overview timeline chronological order sequence history "
    "everything overall recap contradict contradiction conflict changed updated "
    "preference preferences instruction instructions rules always never".split()
)

_DATE_RE = re.compile(r"\b((?:19|20)\d{2}[-/]\d{1,2}[-/]\d{1,2}|(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\s+\d{1,2},?\s+(?:19|20)\d{2})\b", re.I)


@dataclass
class Episode:
    episode_id: str
    date: str
    text: str
    source_path: str = ""


def is_global_query(prompt: str) -> bool:
    """True when a query asks for whole-history synthesis, ordering, or standing rules."""
    tokens = {w.lower() for w in re.findall(r"[A-Za-z]+", prompt or "")}
    return bool(tokens & GLOBAL_QUERY_CUES)


def deterministic_timeline(episodes: list[Episode], *, title: str = "Project Timeline & Summary",
                           max_chars: int = 12000) -> str:
    """Build a compact deterministic `_timeline.md` without calling any external model."""
    lines = [
        "---",
        f'title: "{title.replace(chr(34), chr(39))}"',
        "type: reference",
        "tags: [timeline, summary]",
        "---",
        "",
        f"# {title}",
        "",
        "## Chronological Timeline",
        "",
    ]
    used = sum(len(l) + 1 for l in lines)
    per_ep_budget = max(180, (max_chars - used) // max(1, len(episodes)))
    for ep in episodes:
        body = re.sub(r"\A\ufeff?---\s*\r?\n.*?\r?\n---\s*\r?\n?", "", ep.text, count=1, flags=re.S).strip()
        dates = _DATE_RE.findall(body)
        stamp = ep.date or (dates[0] if dates else ep.episode_id)
        snippet = re.sub(r"\s+", " ", body)[:per_ep_budget].strip()
        entry = f"- **[{stamp}] ({ep.episode_id}):** {snippet}"
        if used + len(entry) + 1 > max_chars:
            break
        lines.append(entry)
        used += len(entry) + 1
    lines.append("")
    return "\n".join(lines)


def _default_llm_consolidate(prior_summary: str, batch_label: str, batch_text: str, *,
                             model: str = "haiku", backend: Optional[str] = None,
                             timeout: float = 120.0,
                             sources: Optional[list[str]] = None) -> str:
    """Incrementally update a rolling timeline/summary using the configured synthesis backend."""
    from . import llm_backend
    prompt = (
        "You are maintaining a concise, high-signal rolling memory note (`_timeline.md`) for an ongoing project/conversation.\n"
        "Update the existing memory note with the NEW EPISODE BATCH below.\n"
        "Keep the total output compact (3,500-5,500 characters max) using these exact 5 sections:\n"
        "1. `## Executive Summary` — 1-2 short paragraphs covering the full arc so far.\n"
        "2. `## Chronological Event Timeline` — concise numbered list of every major event/decision/milestone in exact chronological order with dates/batches.\n"
        "3. `## Current State & Updates` — every fact, goal, plan, or preference that CHANGED or CONTRADICTED an earlier statement (`old -> new`).\n"
        "4. `## Standing Instructions & Preferences` — every explicit user instruction, formatting rule, constraint, or personal preference.\n"
        "5. `## Key Entities & Facts` — names, tools, numbers, and technical details.\n\n"
        "Never drop earlier timeline milestones or standing instructions; stay concise.\n"
        "Output ONLY the updated Markdown sections (no YAML frontmatter, no preamble).\n\n"
        f"=== EXISTING TIMELINE & SUMMARY ===\n{prior_summary or '(empty — first batch)'}\n=== END EXISTING ===\n\n"
        f"=== NEW EPISODE BATCH ({batch_label}) ===\n{batch_text[:180000]}\n=== END NEW BATCH ===\n"
    )
    prepared = egress.prepare(prompt, audience="model", sources=sources or [])
    return llm_backend.run_prompt(prepared, model=model, backend=backend, timeout=timeout)


def build_rolling_timeline(
    episodes: list[Episode],
    *,
    title: str = "Project Timeline & Summary",
    use_llm: bool = False,
    model: str = "haiku",
    backend: Optional[str] = None,
    batch_chars: int = 45000,
    consolidator: Optional[Callable[[str, str, str], str]] = None,
) -> str:
    """Build a `_timeline.md` Markdown note from chronological episodes.

    When `use_llm=False`, uses deterministic stdlib extraction.
    When `use_llm=True` (or a custom `consolidator` is passed), folds episodes
    incrementally in bounded batches so even 100K-1M token histories compress
    into one lossless chronological summary note.
    """
    if not use_llm and consolidator is None:
        return deterministic_timeline(episodes, title=title)

    # Group episodes into bounded batches in chronological order
    batches: list[tuple[str, str, list[str]]] = []
    cur_parts: list[str] = []
    cur_labels: list[str] = []
    cur_sources: list[str] = []
    cur_len = 0
    for ep in episodes:
        chunk = f"### {ep.episode_id}" + (f" ({ep.date})" if ep.date else "") + f"\n{ep.text.strip()}"
        if cur_parts and cur_len + len(chunk) > batch_chars:
            lbl = f"{cur_labels[0]}..{cur_labels[-1]}" if len(cur_labels) > 1 else cur_labels[0]
            batches.append((lbl, "\n\n".join(cur_parts), list(cur_sources)))
            cur_parts, cur_labels, cur_sources, cur_len = [], [], [], 0
        cur_parts.append(chunk)
        cur_labels.append(ep.episode_id)
        if ep.source_path:
            cur_sources.append(ep.source_path)
        cur_len += len(chunk)
    if cur_parts:
        lbl = f"{cur_labels[0]}..{cur_labels[-1]}" if len(cur_labels) > 1 else cur_labels[0]
        batches.append((lbl, "\n\n".join(cur_parts), list(cur_sources)))

    running = ""
    for lbl, btext, bsources in batches:
        if consolidator is not None:
            running = consolidator(running, lbl, btext)
        else:
            running = _default_llm_consolidate(
                running, lbl, btext, model=model, backend=backend, sources=bsources
            )

    safe_title = title.replace('"', "'")
    front = (
        "---\n"
        f'title: "{safe_title}"\n'
        "type: reference\n"
        "tags: [timeline, summary]\n"
        "---\n\n"
        f"# {title}\n\n"
    )
    return front + running.strip() + "\n"


def find_timeline_notes(collections: list[str], index: str = "") -> list[Path]:
    """Locate `_timeline.md` notes in the scoped QMD collections, if present."""
    from .recall import _collection_dirs
    dirs = _collection_dirs(index)
    out: list[Path] = []
    targets = collections if collections else list(dirs.keys())
    for coll in targets:
        root = dirs.get(coll)
        if not root:
            continue
        candidate = root / TIMELINE_FILENAME
        if candidate.is_file() and not candidate.is_symlink():
            out.append(candidate)
    return out


def build_for_directory(directory: Path, *, title: str = "", use_llm: bool = False,
                        model: str = "haiku", backend: Optional[str] = None) -> Path:
    """Build or update `<directory>/_timeline.md` from all Markdown notes in `<directory>`."""
    directory = Path(directory).expanduser().resolve()
    if not directory.is_dir():
        raise ValueError(f"Not a directory: {directory}")
    episodes: list[Episode] = []
    for p in sorted(directory.glob("*.md")):
        if p.name == TIMELINE_FILENAME or p.is_symlink():
            continue
        text = p.read_text(encoding="utf-8", errors="replace")
        dates = _DATE_RE.findall(text[:512])
        episodes.append(Episode(p.stem, dates[0] if dates else "", text, source_path=str(p.resolve())))
    if not episodes:
        raise ValueError(f"No Markdown notes found in {directory}")
    md = build_rolling_timeline(episodes, title=title or f"{directory.name} Timeline & Summary",
                                use_llm=use_llm, model=model, backend=backend)
    target = directory / TIMELINE_FILENAME
    target.write_text(md, encoding="utf-8")
    return target


def add_parser(subparsers) -> None:
    p = subparsers.add_parser("timeline", help="Build/update rolling _timeline.md summary for a folder")
    p.add_argument("directory", help="Folder of Markdown notes to summarize chronologically")
    p.add_argument("--title", default="", help="Title for _timeline.md")
    p.add_argument("--llm", action="store_true", help="Use configured LLM backend for rolling consolidation (default: deterministic)")
    p.add_argument("--model", default="haiku", help="Model for --llm (default: haiku; auto-mapped on Codex/Gemini)")
    p.add_argument("--backend", choices=["auto", "claude", "codex", "gemini", "antigravity"], default=None,
                   help="LLM backend for --llm (default: auto / config.toml [synthesis].backend)")
    p.set_defaults(func=cmd_timeline)


def cmd_timeline(args) -> int:
    try:
        out = build_for_directory(
            Path(args.directory),
            title=args.title,
            use_llm=args.llm,
            model=args.model,
            backend=getattr(args, "backend", None),
        )
        print(f"Wrote {out}")
        return 0
    except (OSError, ValueError, RuntimeError) as exc:
        print(f"claude-note timeline: {exc}")
        return 1
