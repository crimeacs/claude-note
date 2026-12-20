import tempfile
import unittest
from pathlib import Path

from claude_note import timeline


class TimelineTests(unittest.TestCase):
    def test_is_global_query_detects_summary_ordering_and_contradiction_cues(self):
        self.assertTrue(timeline.is_global_query("Summarize everything we built so far"))
        self.assertTrue(timeline.is_global_query("Put these milestones in chronological order"))
        self.assertTrue(timeline.is_global_query("What standing instructions did I give you?"))
        self.assertFalse(timeline.is_global_query("What port does Postgres listen on?"))

    def test_deterministic_timeline_preserves_order_and_frontmatter(self):
        eps = [
            timeline.Episode("ep-01", "2024-03-15", "Started Flask prototype with SQLite."),
            timeline.Episode("ep-02", "2024-03-22", "Migrated database from SQLite to PostgreSQL."),
        ]
        md = timeline.build_rolling_timeline(eps, title="Flask Project")
        self.assertIn("type: reference", md)
        self.assertIn("tags: [timeline, summary]", md)
        self.assertLess(md.index("ep-01"), md.index("ep-02"))
        self.assertIn("PostgreSQL", md)

    def test_llm_rolling_timeline_folds_batches_incrementally(self):
        eps = [
            timeline.Episode("ep-01", "2024-01-01", "A" * 100),
            timeline.Episode("ep-02", "2024-01-02", "B" * 100),
            timeline.Episode("ep-03", "2024-01-03", "C" * 100),
        ]
        seen = []
        def fake_consolidator(prev, lbl, txt):
            seen.append((bool(prev), lbl))
            return (prev + "\n" if prev else "") + f"- Consolidated {lbl}"
        md = timeline.build_rolling_timeline(eps, title="Demo", batch_chars=150, consolidator=fake_consolidator)
        self.assertEqual(len(seen), 3)
        self.assertFalse(seen[0][0])
        self.assertTrue(seen[1][0])
        self.assertIn("Consolidated ep-01", md)
        self.assertIn("Consolidated ep-03", md)

    def test_llm_timeline_enforces_egress_prepare_with_sources(self):
        from unittest.mock import patch
        from claude_note import egress

        seen_sources = []

        def deny_egress(prompt, *, audience, sources):
            seen_sources.append((audience, list(sources)))
            raise egress.EgressDenied("private note denied")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            n1 = root / "ep1.md"
            n1.write_text("---\nprivate: true\n---\nAKIAIOSFODNN7EXAMPLE\n", encoding="utf-8")
            with patch.object(timeline.egress, "prepare", side_effect=deny_egress):
                with self.assertRaises(egress.EgressDenied):
                    timeline.build_for_directory(root, use_llm=True, model="haiku")

        self.assertEqual(seen_sources, [("model", [str(n1.resolve())])])


if __name__ == "__main__":
    unittest.main()
