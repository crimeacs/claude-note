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


if __name__ == "__main__":
    unittest.main()
