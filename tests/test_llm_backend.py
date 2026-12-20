"""Unit tests for claude_note.llm_backend (Claude Code, Codex, Antigravity/Gemini)."""

from __future__ import annotations

import json
import types
import unittest
from pathlib import Path
from unittest.mock import patch

from claude_note import llm_backend


class LlmBackendTests(unittest.TestCase):
    def test_resolve_backend_aliases_and_auto_fallback(self) -> None:
        self.assertEqual(llm_backend.resolve_backend("codex"), "codex")
        self.assertEqual(llm_backend.resolve_backend("claude"), "claude")
        self.assertEqual(llm_backend.resolve_backend("antigravity"), "gemini")
        self.assertEqual(llm_backend.resolve_backend("gemini"), "gemini")

        # When claude is absent but codex is installed, auto picks codex.
        with patch.object(llm_backend, "_which", side_effect=lambda name: "/opt/homebrew/bin/codex" if name == "codex" else None):
            self.assertEqual(llm_backend.resolve_backend("auto", env={}), "codex")

        # When neither claude nor codex is installed, auto picks gemini if GEMINI_API_KEY is set.
        with patch.object(llm_backend, "_which", return_value=None):
            self.assertEqual(llm_backend.resolve_backend("auto", env={"GEMINI_API_KEY": "test-key"}), "gemini")

    def test_codex_backend_uses_ephemeral_stdin_and_drops_claude_model_alias(self) -> None:
        captured = {}

        def fake_run(cmd, input=None, **kwargs):
            captured["cmd"] = cmd
            captured["input"] = input
            out_idx = cmd.index("--output-last-message") + 1
            Path(cmd[out_idx]).write_text('{"ok": true}', encoding="utf-8")
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        with (
            patch.object(llm_backend, "_which", return_value="/opt/homebrew/bin/codex"),
            patch("subprocess.run", side_effect=fake_run),
        ):
            out = llm_backend.run_prompt("Summarize this", backend="codex", model="claude-sonnet-4-5-20250929")

        self.assertEqual(out, '{"ok": true}')
        self.assertIn("exec", captured["cmd"])
        self.assertIn("--ephemeral", captured["cmd"])
        self.assertIn("--skip-git-repo-check", captured["cmd"])
        self.assertNotIn("--model", captured["cmd"])  # Claude alias stripped cleanly!
        self.assertEqual(captured["cmd"][-1], "-")
        self.assertEqual(captured["input"], "Summarize this")

    def test_gemini_backend_calls_rest_api_with_stdlib_urllib(self) -> None:
        class _FakeResp:
            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

            def read(self):
                return json.dumps({
                    "candidates": [{"content": {"parts": [{"text": "Gemini synthesis OK"}]}}]
                }).encode("utf-8")

        captured = {}

        def fake_urlopen(req, timeout=None):
            captured["url"] = req.full_url
            return _FakeResp()

        with patch("urllib.request.urlopen", side_effect=fake_urlopen):
            out = llm_backend.run_prompt(
                "Distill facts",
                backend="antigravity",
                model="haiku",
                env={"GEMINI_API_KEY": "dummy-key"},
            )

        self.assertEqual(out, "Gemini synthesis OK")
        self.assertIn("gemini-2.5-flash:generateContent", captured["url"])

    def test_auto_mode_fails_over_when_primary_backend_errors(self):
        tried = []

        def fake_dispatch(candidate, prompt, *, model, timeout, env, cwd):
            tried.append((candidate, cwd))
            if candidate == "claude":
                raise RuntimeError("rate limit exceeded")
            if candidate == "codex":
                raise RuntimeError("usage limit reached")
            return "Gemini failover OK"

        with patch.object(llm_backend, "available_backends", return_value=["claude", "codex", "gemini"]), \
             patch.object(llm_backend, "_dispatch", side_effect=fake_dispatch):
            out = llm_backend.run_prompt("Hello", backend="auto", cwd="/tmp")

        self.assertEqual(out, "Gemini failover OK")
        self.assertEqual([c for c, _ in tried], ["claude", "codex", "gemini"])
        self.assertTrue(all(d == "/tmp" for _, d in tried))

    def test_synthesizer_auto_fails_over_from_claude_to_codex_and_gemini(self) -> None:
        from claude_note import config, egress, synthesizer, transcript_reader, vault_indexer

        transcript = transcript_reader.TranscriptContent(
            session_id="sess-failover",
            user_prompts=["Test failover"],
        )
        valid_json = json.dumps({"title": "Recovered Session", "highlights": [], "note_ops": [], "claims": []})

        # Case 1: claude exits nonzero -> codex fails -> gemini succeeds
        tried = []

        def fake_run_prompt(prompt, *, model=None, backend=None, timeout=None, cwd=None, env=None):
            tried.append(backend)
            if backend == "codex":
                raise RuntimeError("codex usage limit reached")
            return valid_json

        with (
            patch.object(config, "SYNTH_BACKEND", "auto"),
            patch.object(config, "SYNTH_RESUME_AFTER", ""),
            patch.object(egress, "prepare", side_effect=lambda text, **kw: text),
            patch.object(llm_backend, "resolve_backend", return_value="claude"),
            patch.object(llm_backend, "available_backends", return_value=["claude", "codex", "gemini"]),
            patch.object(llm_backend, "run_prompt", side_effect=fake_run_prompt),
            patch.object(synthesizer.subprocess, "run", return_value=types.SimpleNamespace(returncode=1, stdout="", stderr="rate limit")),
        ):
            pack = synthesizer.synthesize_session(transcript, vault_indexer.VaultIndex())

        self.assertEqual(pack.title, "Recovered Session")
        self.assertEqual(tried, ["codex", "gemini"])

        # Case 2: claude missing (FileNotFoundError) -> codex succeeds
        with (
            patch.object(config, "SYNTH_BACKEND", "auto"),
            patch.object(config, "SYNTH_RESUME_AFTER", ""),
            patch.object(egress, "prepare", side_effect=lambda text, **kw: text),
            patch.object(llm_backend, "resolve_backend", return_value="claude"),
            patch.object(llm_backend, "available_backends", return_value=["claude", "codex"]),
            patch.object(llm_backend, "run_prompt", return_value=valid_json) as rp,
            patch.object(synthesizer.subprocess, "run", side_effect=FileNotFoundError("claude")),
        ):
            pack = synthesizer.synthesize_session(transcript, vault_indexer.VaultIndex())

        self.assertEqual(pack.title, "Recovered Session")
        self.assertEqual(rp.call_args.kwargs["backend"], "codex")

        # Case 3: explicit backend="claude" does NOT fail over
        with (
            patch.object(config, "SYNTH_RESUME_AFTER", ""),
            patch.object(egress, "prepare", side_effect=lambda text, **kw: text),
            patch.object(llm_backend, "resolve_backend", return_value="claude"),
            patch.object(llm_backend, "available_backends", return_value=["claude", "codex"]),
            patch.object(llm_backend, "run_prompt") as rp,
            patch.object(synthesizer.subprocess, "run", return_value=types.SimpleNamespace(returncode=1, stdout="", stderr="rate limit")),
        ):
            with self.assertRaisesRegex(RuntimeError, "Claude CLI failed: rate limit"):
                synthesizer.synthesize_session(transcript, vault_indexer.VaultIndex(), backend="claude")
        rp.assert_not_called()

    def test_ingest_and_open_questions_auto_fail_over_from_claude(self) -> None:
        from claude_note import config, egress, ingest, open_questions

        with (
            patch.object(config, "SYNTH_BACKEND", "auto"),
            patch.object(egress, "prepare", side_effect=lambda text, **kw: text),
            patch.object(llm_backend, "resolve_backend", return_value="claude"),
            patch.object(llm_backend, "available_backends", return_value=["claude", "codex"]),
            patch.object(llm_backend, "run_prompt", return_value='{"source_summary": "ok", "notes": []}') as rp,
            patch.object(ingest.subprocess, "run", return_value=types.SimpleNamespace(returncode=1, stdout="", stderr="limit")),
        ):
            parsed = ingest._extract_section_knowledge("short text", "Title", "doc.md")

        self.assertEqual(parsed["source_summary"], "ok")
        self.assertEqual(rp.call_args.kwargs["backend"], "codex")

        with (
            patch.object(config, "SYNTH_BACKEND", "auto"),
            patch.object(egress, "prepare", side_effect=lambda text, **kw: text),
            patch.object(llm_backend, "resolve_backend", return_value="claude"),
            patch.object(llm_backend, "available_backends", return_value=["claude", "codex"]),
            patch.object(llm_backend, "run_prompt", return_value='{"action": "KEEP", "reason": "good"}') as rp,
            patch.object(open_questions.subprocess, "run", side_effect=FileNotFoundError("claude")),
        ):
            kept = open_questions.filter_questions_with_llm(["How does WAL checkpointing affect tail latency?"])

        self.assertEqual(kept, ["How does WAL checkpointing affect tail latency?"])
        self.assertEqual(rp.call_args.kwargs["backend"], "codex")

    def test_refresh_maybe_dream_respects_config_and_is_non_fatal(self) -> None:
        from claude_note import config, dream, setup_recall

        with (
            patch.object(config, "DREAM_ENABLED", False),
            patch.object(dream, "dream_directory") as dd,
        ):
            setup_recall._maybe_dream()
        dd.assert_not_called()

        with (
            patch.object(config, "DREAM_ENABLED", True),
            patch.object(config, "DREAM_USE_LLM", True),
            patch.object(dream, "dream_directory", return_value=(Path("/p"), Path("/l"), 3)) as dd,
            patch.object(setup_recall, "_log") as log,
        ):
            setup_recall._maybe_dream()
        dd.assert_called_once_with(config.VAULT_ROOT, use_llm=True)
        log.assert_called_once()

        with (
            patch.object(config, "DREAM_ENABLED", True),
            patch.object(config, "DREAM_USE_LLM", False),
            patch.object(dream, "dream_directory", side_effect=RuntimeError("boom")),
            patch.object(setup_recall, "_log") as log,
        ):
            setup_recall._maybe_dream()
        self.assertIn("DREAM skipped: RuntimeError", log.call_args.args[0])


if __name__ == "__main__":
    unittest.main()
