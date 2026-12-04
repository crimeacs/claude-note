"""Synthetic-fixture tests for Google Antigravity hooks, plugin install, and transcript reader."""

from __future__ import annotations

import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

_TMP = Path(tempfile.mkdtemp())
os.environ.setdefault("CLAUDE_NOTE_VAULT_ROOT", str(_TMP / "vault"))
os.environ.setdefault("CLAUDE_NOTE_VAULT", str(_TMP / "vault"))

from claude_note import antigravity, enqueue, entry, queue_manager, config  # noqa: E402
from claude_note.transcript_reader import antigravity_session_meta, read_transcript  # noqa: E402


class AntigravityIntegrationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.state_path = self.tmp / "state/agy-hook-state.json"
        self.mirror_dir = self.tmp / "transcripts/antigravity"
        self.sidecar_dir = self.tmp / "sidecars/disk-health"
        self.sidecar_dir.mkdir(parents=True)
        (self.sidecar_dir / "sidecar.json").write_text(
            json.dumps(
                {
                    "builtin": "schedule",
                    "args": ["0 * * * *", "agentapi", "new-conversation", "--", "Scheduled cron check ABC"],
                }
            ),
            encoding="utf-8",
        )
        self.sidecar_glob = str(self.tmp / "sidecars/*/sidecar.json")
        q_patch = mock.patch.object(config, "QUEUE_DIR", self.tmp / "queue")
        s_patch = mock.patch.object(config, "STATE_DIR", self.tmp / "session_state")
        q_patch.start()
        s_patch.start()
        self.addCleanup(q_patch.stop)
        self.addCleanup(s_patch.stop)

    def test_clean_user_prompt_strips_wrappers_and_ignores_system_wakeup(self) -> None:
        raw = (
            "<USER_REQUEST>\nVerify payment idempotency retry key\n</USER_REQUEST>\n"
            "<ADDITIONAL_METADATA>\nThe current local time is: 2026-12-04\n</ADDITIONAL_METADATA>\n"
            "<USER_SETTINGS_CHANGE>\nModel Selection changed\n</USER_SETTINGS_CHANGE>"
        )
        self.assertEqual(antigravity.clean_user_prompt(raw), "Verify payment idempotency retry key")

        wakeup = (
            "The following is a <SYSTEM_MESSAGE> not actually sent by the user.\n"
            "<SYSTEM_MESSAGE>Background task finished</SYSTEM_MESSAGE>"
        )
        self.assertEqual(antigravity.clean_user_prompt(wakeup), "")

    def test_native_antigravity_transcript_reader_and_enqueue_background_filter(self) -> None:
        brain_dir = self.tmp / ".gemini/antigravity/brain/conv-native-001/.system_generated/logs"
        brain_dir.mkdir(parents=True)
        tr_path = brain_dir / "transcript.jsonl"
        rows = [
            {
                "step_index": 0,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": "2026-12-04T15:00:00Z",
                "content": "<USER_REQUEST>\nAudit retry key handling\n</USER_REQUEST>",
            },
            {
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-04T15:00:02Z",
                "thinking": "Inspect retry module and run unit suite.",
                "tool_calls": [
                    {"name": "update_focus", "args": {"focus": json.dumps("Auditing retry module")}},
                    {"name": "read_file", "args": {"Path": json.dumps("/repo/retry.py")}},
                    {"name": "run_command", "args": {"CommandLine": json.dumps("pytest -q")}},
                ],
            },
            {
                "step_index": 2,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "created_at": "2026-12-04T15:00:03Z",
                "content": "OK",
            },
            {
                "step_index": 3,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "created_at": "2026-12-04T15:00:03Z",
                "content": "def send_payment(): pass",
            },
            {
                "step_index": 4,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "created_at": "2026-12-04T15:00:04Z",
                "content": "Command exited with code 1.\n\nCommand output:\nAssertionError: duplicate charge",
            },
            {
                "step_index": 5,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-04T15:00:06Z",
                "content": "Found missing idempotency key reuse.",
            },
        ]
        tr_path.write_text("\n".join(json.dumps(r) for r in rows) + "\n", encoding="utf-8")

        meta = antigravity_session_meta(tr_path, strict=True)
        self.assertEqual(meta["id"], "conv-native-001")
        self.assertFalse(meta["background"])

        parsed = read_transcript(tr_path)
        self.assertEqual(parsed.session_id, "conv-native-001")
        self.assertEqual(parsed.user_prompts, ["Audit retry key handling"])
        self.assertEqual(parsed.assistant_texts, ["Found missing idempotency key reuse."])
        self.assertEqual(parsed.thinking_snippets, ["Inspect retry module and run unit suite."])
        self.assertEqual([t.name for t in parsed.tool_uses], ["Read", "Bash"])
        self.assertIn("/repo/retry.py", parsed.files_touched)
        self.assertTrue(parsed.tool_uses[0].success)
        self.assertFalse(parsed.tool_uses[1].success)
        self.assertTrue(any("duplicate charge" in e for e in parsed.errors))

        # Subagent transcript (source == SYSTEM) is flagged as background and skipped by enqueue
        sub_dir = self.tmp / ".gemini/antigravity/brain/conv-sub-002/.system_generated/logs"
        sub_dir.mkdir(parents=True)
        sub_tr = sub_dir / "transcript.jsonl"
        sub_tr.write_text(
            json.dumps({"step_index": 0, "source": "SYSTEM", "type": "SYSTEM_MESSAGE", "content": "Worker brief"})
            + "\n",
            encoding="utf-8",
        )
        self.assertTrue(antigravity_session_meta(sub_tr)["background"])
        with mock.patch.object(sys, "stdin", io.StringIO(json.dumps({
            "session_id": "conv-sub-002",
            "hook_event_name": "Stop",
            "cwd": "/repo",
            "transcript_path": str(sub_tr),
        }))):
            self.assertEqual(enqueue.main(), 0)
        self.assertEqual(list(queue_manager.read_all_events()), [])

    def test_pre_invocation_post_tool_sentinel_and_stop_contracts(self) -> None:
        calls: list[tuple[list[str], dict]] = []

        def fake_runner(subargs: list[str], payload: dict, timeout: float) -> str:
            calls.append((subargs, payload))
            if subargs == ["hook", "recall"]:
                return json.dumps({
                    "hookSpecificOutput": {
                        "hookEventName": "UserPromptSubmit",
                        "additionalContext": "Recalled note: qmd://notes/idempotency.md",
                    }
                })
            if subargs == ["hook", "sentinel"]:
                return json.dumps({
                    "hookSpecificOutput": {
                        "hookEventName": "PostToolUseFailure",
                        "additionalContext": "claude-note sentinel: 401 invalid_grant",
                    }
                })
            return ""

        out1 = antigravity.handle_payload(
            {
                "hookEventName": "PreInvocation",
                "conversationId": "conv-hook-1",
                "cwd": str(self.tmp),
                "invocationNum": 1,
                "lastUserInput": "<USER_REQUEST>\nFix OAuth token refresh\n</USER_REQUEST>",
            },
            state_path=self.state_path,
            mirror_dir=self.mirror_dir,
            sidecar_glob=self.sidecar_glob,
            runner=fake_runner,
        )
        self.assertEqual(
            out1,
            {"injectSteps": [{"systemMessage": {"systemMessage": "Recalled note: qmd://notes/idempotency.md"}}]},
        )
        # Repeat PreInvocation within same user prompt does not re-recall
        calls.clear()
        out2 = antigravity.handle_payload(
            {
                "hookEventName": "PreInvocation",
                "conversationId": "conv-hook-1",
                "cwd": str(self.tmp),
                "invocationNum": 2,
                "lastUserInput": "<USER_REQUEST>\nFix OAuth token refresh\n</USER_REQUEST>",
            },
            state_path=self.state_path,
            mirror_dir=self.mirror_dir,
            sidecar_glob=self.sidecar_glob,
            runner=fake_runner,
        )
        self.assertEqual(out2, {})
        self.assertEqual(calls, [])

        # PostToolUse on failed run_command returns {} and stashes sentinel for PostInvocation
        step_dir = self.tmp / "brain/.system_generated/steps/4"
        step_dir.mkdir(parents=True)
        (step_dir / "output.txt").write_text(
            "Command exited with code 1.\n\nCommand output:\nError: 401 invalid_grant\n",
            encoding="utf-8",
        )
        post_tool = antigravity.handle_payload(
            {
                "hookEventName": "PostToolUse",
                "conversationId": "conv-hook-1",
                "artifactDirectoryPath": str(self.tmp / "brain"),
                "stepIdx": 4,
                "cwd": str(self.tmp),
                "toolCall": {"id": "t1", "name": "run_command", "args": {"CommandLine": "python sync.py"}},
            },
            state_path=self.state_path,
            mirror_dir=self.mirror_dir,
            sidecar_glob=self.sidecar_glob,
            runner=fake_runner,
        )
        self.assertEqual(post_tool, {})
        post_inv = antigravity.handle_payload(
            {
                "hookEventName": "PostInvocation",
                "conversationId": "conv-hook-1",
                "cwd": str(self.tmp),
            },
            state_path=self.state_path,
            mirror_dir=self.mirror_dir,
            sidecar_glob=self.sidecar_glob,
            runner=fake_runner,
        )
        self.assertEqual(
            post_inv,
            {"injectSteps": [{"systemMessage": {"systemMessage": "claude-note sentinel: 401 invalid_grant"}}]},
        )

        # Scheduled sidecar cron run is skipped cleanly
        calls.clear()
        cron_out = antigravity.handle_payload(
            {
                "hookEventName": "PreInvocation",
                "conversationId": "conv-cron-9",
                "cwd": str(self.tmp),
                "lastUserInput": "<USER_REQUEST>\nScheduled cron check ABC\n</USER_REQUEST>",
            },
            state_path=self.state_path,
            mirror_dir=self.mirror_dir,
            sidecar_glob=self.sidecar_glob,
            runner=fake_runner,
        )
        self.assertEqual(cron_out, {})
        self.assertEqual(calls, [])

        # Stop contract via CLI entry (`claude-note hook antigravity`)
        buf = io.StringIO()
        with mock.patch.object(sys, "argv", ["claude-note", "hook", "antigravity"]), mock.patch.object(
            sys, "stdin", io.StringIO(json.dumps({"hookEventName": "Stop", "conversationId": ""}))
        ), redirect_stdout(buf):
            rc = entry.main()
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(buf.getvalue()), {"decision": "allow"})

    def test_install_antigravity_plugin_is_idempotent_and_verified_by_status(self) -> None:
        plugin_dir = self.tmp / "plugins/claude-note"
        first = antigravity.install_antigravity_plugin(plugin_dir, "/opt/bin/claude-note")
        self.assertTrue(first)
        self.assertTrue((plugin_dir / "plugin.json").is_file())
        self.assertTrue((plugin_dir / "hooks.json").is_file())
        self.assertTrue((plugin_dir / "rules/AGENTS.md").is_file())
        self.assertTrue((plugin_dir / "skills/ingest/SKILL.md").is_file())

        st = antigravity.antigravity_hooks_status(plugin_dir)
        self.assertEqual(st, {"recall": True, "sentinel": True, "capture": True})

        # Second run is a clean no-op
        second = antigravity.install_antigravity_plugin(plugin_dir, "/opt/bin/claude-note")
        self.assertEqual(second, [])


if __name__ == "__main__":
    unittest.main()
