"""Unit tests for claude_note.dream (local dreaming engine)."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

from claude_note import dream


class DreamTests(unittest.TestCase):
    def test_deterministic_dream_writes_profile_and_ledger(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "s1.md").write_text(
                "---\ndate: 2026-01-10\n---\n# s1\n"
                "User: I prefer pour-over coffee over espresso.\n"
                "User: I bought 3 pairs of running shoes in January.\n",
                encoding="utf-8",
            )
            (root / "s2.md").write_text(
                "---\ndate: 2026-02-14\n---\n# s2\n"
                "User: I switched from Redis to SQLite WAL mode for the worker queue.\n",
                encoding="utf-8",
            )
            profile_p, ledger_p, count = dream.dream_directory(root, use_llm=False)
            self.assertEqual(count, 2)
            self.assertTrue(profile_p.is_file())
            self.assertTrue(ledger_p.is_file())
            prof = profile_p.read_text(encoding="utf-8")
            ledg = ledger_p.read_text(encoding="utf-8")
            self.assertIn("type: reference", prof)
            self.assertIn("pour-over coffee", prof)
            self.assertIn("SQLite WAL mode", ledg)
            self.assertIn("2026-01-10", ledg)
            self.assertIn("2026-02-14", ledg)

    def test_llm_dream_batches_and_caches_by_sha256(self) -> None:
        calls = []

        def fake_caller(prompt: str, model: str) -> str:
            calls.append((model, prompt))
            return json.dumps({
                "s1": {
                    "facts": ["Bought 3 running shoes on 2026-01-10"],
                    "preferences": ["Prefers pour-over coffee"],
                },
                "s2": {
                    "facts": ["Switched worker queue from Redis to SQLite WAL"],
                    "preferences": [],
                },
            })

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "s1.md").write_text("---\ndate: 2026-01-10\n---\nSession one content.", encoding="utf-8")
            (root / "s2.md").write_text("---\ndate: 2026-02-14\n---\nSession two content.", encoding="utf-8")

            profile_p, ledger_p, n1 = dream.dream_directory(root, use_llm=True, model="haiku", caller=fake_caller)
            self.assertEqual(n1, 2)
            self.assertEqual(len(calls), 1)
            self.assertIn("Prefers pour-over coffee", profile_p.read_text(encoding="utf-8"))
            self.assertIn("Switched worker queue from Redis to SQLite WAL", ledger_p.read_text(encoding="utf-8"))

            # Second run hits SHA-256 cache -> zero new LLM calls.
            dream.dream_directory(root, use_llm=True, model="haiku", caller=fake_caller)
            self.assertEqual(len(calls), 1)

    def test_compose_dream_context_combines_all_sections(self) -> None:
        sums = [
            dream.DreamSummary("s1", "2026-01-10", ["Bought 2 bikes"], ["Prefers gravel bikes"]),
            dream.DreamSummary("s2", "2026-02-14", ["Bought 1 road bike"], []),
        ]
        ctx = dream.compose_dream_context(sums, "Verbatim session text here.")
        self.assertIn("USER PROFILE & PREFERENCES", ctx)
        self.assertIn("Prefers gravel bikes", ctx)
        self.assertIn("CHRONOLOGICAL FACT LEDGER", ctx)
        self.assertIn("Bought 2 bikes", ctx)
        self.assertIn("Bought 1 road bike", ctx)
        self.assertIn("Verbatim session text here.", ctx)

    def test_dream_expand_sessions_pulls_missing_matching_sessions(self) -> None:
        sums = [
            dream.DreamSummary("s1", "2026-01-10", ["Owns a Fender electric guitar"], []),
            dream.DreamSummary("s2", "2026-02-01", ["Owns a Yamaha acoustic guitar"], []),
            dream.DreamSummary("s3", "2026-02-15", ["Visited Paris museum"], []),
        ]
        extra = dream.dream_expand_sessions("How many guitars do I own?", sums, already_selected=["s1"], max_extra=2)
        self.assertEqual(extra, ["s2"])

    def test_dream_preserves_hand_edits_and_never_caches_fallback_on_egress_denied(self) -> None:
        from unittest.mock import patch
        from claude_note import egress

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            note = root / "s1.md"
            note.write_text("---\ndate: 2026-01-10\n---\nI prefer pour-over coffee.\n", encoding="utf-8")
            profile_p = root / dream.PROFILE_FILENAME
            profile_p.write_text("# My Hand-Edited Profile\n\nKeep this custom note.\n", encoding="utf-8")

            seen_sources: list[list[str]] = []

            def deny_egress(prompt, *, audience, sources):
                seen_sources.append(list(sources))
                raise egress.EgressDenied("model egress not granted")

            with patch.object(dream.egress, "prepare", side_effect=deny_egress):
                dream.dream_directory(root, use_llm=True, model="haiku")

            # Source path was passed to egress.prepare, fallback was NOT cached, and hand edit survived.
            self.assertEqual(seen_sources, [[str(note.resolve())]])
            cache_data = json.loads((root / dream.CACHE_FILENAME).read_text(encoding="utf-8"))
            self.assertEqual(cache_data, {})
            updated_profile = profile_p.read_text(encoding="utf-8")
            self.assertIn("Keep this custom note.", updated_profile)
            self.assertIn("<!-- claude-note:dream-profile:start -->", updated_profile)


if __name__ == "__main__":
    unittest.main()
