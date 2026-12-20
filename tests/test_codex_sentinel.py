"""Codex failure sentinel: PostToolUse carries no exit code, so it is read from the transcript.

Payload and transcript shapes were recorded from codex-cli 0.174.0.
"""
import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).parent.parent / "src"))

from claude_note import recall, sentinel, setup_recall

AUTH = "error: 401 Unauthorized invalid_grant\n"


def completed(call_id, code):
    return json.dumps({"type": "event_msg", "payload": {"type": "item_completed", "item": {
        "type": "CommandExecution", "id": call_id, "status": "failed" if code else "completed",
        "aggregated_output": AUTH, "exit_code": code}}})


class CodexSentinelTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.transcript = self.dir / "rollout.jsonl"

    def payload(self, output=AUTH, command="deploy", **kw):
        return {"hook_event_name": "PostToolUse", "session_id": "s", "turn_id": "t", "tool_use_id": "c1",
                "tool_name": "Bash", "tool_input": {"command": command}, "tool_response": output,
                "transcript_path": str(self.transcript), **kw}

    def hook(self, payload):
        out = io.StringIO()
        with mock.patch.object(sentinel, "_seen_path", return_value=self.dir / "seen.json"), \
                mock.patch.object(sentinel, "_settings", return_value={}), \
                mock.patch.object(recall.Settings, "load", side_effect=lambda: recall.Settings(
                    qmd="/nonexistent/qmd", engine="cli", log=False)), \
                contextlib.redirect_stdout(out):
            self.assertEqual(sentinel.hook_main(io.StringIO(json.dumps(payload))), 0)
        return out.getvalue()

    def test_failed_command_gets_advice(self):
        self.transcript.write_text("\n".join([completed("c0", 0), completed("c1", 1), '{"torn']))
        out = json.loads(self.hook(self.payload()))["hookSpecificOutput"]
        self.assertEqual(out["hookEventName"], "PostToolUse")
        self.assertIn("Failure class: authentication", out["additionalContext"])

    def test_error_words_in_successful_output_stay_quiet(self):
        self.transcript.write_text(completed("c0", 1) + "\n" + completed("c1", 0))
        self.assertEqual(self.hook(self.payload(command="cat notes.txt")), "")

    def test_unknown_exit_code_stays_quiet(self):
        self.transcript.write_text(completed("another-call", 1))
        self.assertEqual(self.hook(self.payload()), "")
        self.assertEqual(self.hook(self.payload(transcript_path=None)), "")
        self.assertEqual(self.hook(self.payload(transcript_path=str(self.dir / "gone"))), "")

    def test_expected_nonzero_stays_quiet(self):
        self.transcript.write_text(completed("c1", 1))
        self.assertEqual(self.hook(self.payload(output="< error: a\n> error: b\n", command="diff a b")), "")

    def test_claude_code_payload_is_unchanged(self):
        payload = {"tool_name": "Bash", "tool_use_id": "c1", "tool_response": AUTH}
        self.assertIs(sentinel.with_codex_exit_code(payload), payload)

    def test_setup_installs_only_events_codex_has(self):
        path = self.dir / "hooks.json"
        setup_recall.install_hooks(path, "/bin/claude-note", codex=True)
        hooks = json.loads(path.read_text())["hooks"]
        self.assertEqual(set(hooks), {"UserPromptSubmit", "PostToolUse"})  # no PostToolUseFailure in Codex
        self.assertEqual(hooks["PostToolUse"][0]["matcher"], "Bash")
        self.assertEqual(setup_recall.install_hooks(path, "/bin/claude-note", codex=True), [])


if __name__ == "__main__":
    unittest.main()
