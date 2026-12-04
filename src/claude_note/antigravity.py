"""First-class Google Antigravity lifecycle hooks and plugin integration.

Bridges Antigravity's protojson hook contract (`PreInvocation`, `PostToolUse`,
`PostInvocation`, `Stop`) to `claude-note`'s recall, failure sentinel, and
session capture pipeline:
  1. `PreInvocation` — strips Antigravity XML wrappers (`<USER_REQUEST>`,
     `<ADDITIONAL_METADATA>`, `<USER_SETTINGS_CHANGE>`, `<SYSTEM_MESSAGE>`),
     deduplicates per `(conversationId, prompt_sha)`, enqueues
     `UserPromptSubmit`, runs `recall.hook_main`, and emits `injectSteps`.
  2. `PostToolUse` + `PostInvocation` — maps Antigravity tool calls (`Read`,
     `Write`, `Edit`, `Bash`), enqueues tool events, runs `sentinel.hook_main`
     on failed `run_command` steps, returns `{}` on `PostToolUse`, and injects
     advisories once on `PostInvocation` / `PreInvocation`.
  3. `Stop` — syncs a Claude-Code-compatible transcript mirror with workspace
     `derivation_sources` lineage, enqueues `Stop`, and returns
     `{"decision": "allow"}`.

Scheduled sidecar cron sessions and subagent/swarm worker threads are skipped
automatically so unattended automation never pollutes the vault or recall logs.
"""

from __future__ import annotations

import contextlib
import fcntl
import glob
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path
from typing import Any, Optional

USER_REQUEST_RE = re.compile(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", re.S)
STRIP_BLOCKS_RE = re.compile(
    r"<(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE|SYSTEM_MESSAGE)>.*?"
    r"</(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE|SYSTEM_MESSAGE)>",
    re.S,
)
EXIT_CODE_RE = re.compile(r"Command exited with code (-?\d+)\.")
STEP_OUTPUT_HEADER_RE = re.compile(
    r"^(?:Created At: [^\n]*\n|Completed At: [^\n]*\n)+", re.M
)

AUTOMATED_PROMPT_PREFIXES = (
    "Handoff from Hourly ",
    "Hourly Trade Forensics",
    "You are the Hourly Trade Forensics",
    "Daily Codebase Maintenance",
    "Run the disk health check and tiered cleanup script",
)

IGNORED_CAPTURE_TOOLS = {
    "update_focus",
    "update_steps",
}

INGEST_SKILL_MD = """---
name: ingest
description: Turn a supplied research paper, article, PDF, DOCX, Markdown, TXT, or fetched URL into source-backed atomic notes in the configured claude-note vault. Use whenever asked to ingest documents or papers into claude-notes.
---

# Document Ingestion (`claude-note ingest`)

Use the installed `claude-note ingest` command to preserve the vault's writing, provenance, and merge behavior. The CLI accepts one local `.pdf`, `.docx`, `.md`, or `.txt` file per invocation and calls the local Claude CLI for extraction.

```bash
claude-note ingest "/path/to/paper.pdf"
claude-note ingest "/path/to/runbook.md" --internal --title "Service Runbook"
claude-note ingest "/path/to/paper.pdf" --dry-run
```

Resolve the configured vault before writing. `CLAUDE_NOTE_VAULT` overrides `vault_root` in `${XDG_CONFIG_HOME:-~/.config}/claude-note/config.toml`. `claude-note status --json` reports configuration; `claude-note ingest --help` lists supported flags.

## Sources and Output

For a URL, fetch its readable content, save an explicitly named local document, and include the original URL in that source. Then pass the saved file to the CLI and retain the URL on the resulting source note. Do not pass a URL directly to the CLI. For several files, invoke the command once per file.

Literature mode writes `literature/lit-*.md` with `type: literature`; internal mode writes `internal/int-*.md` with `type: source`. Each document produces a source index and source-linked concept notes. Keep source findings, interpretation, and unanswered questions distinguishable.
"""


def _home() -> Path:
    return Path.home()


def default_plugin_dir() -> Path:
    return _home() / ".gemini/config/plugins/claude-note"


def default_state_path() -> Path:
    return _home() / ".local/share/claude-note/antigravity-hook-state.json"


def default_mirror_dir() -> Path:
    return _home() / ".local/share/claude-note/transcripts/antigravity"


def default_sidecars_glob() -> str:
    return str(_home() / ".gemini/config/sidecars/*/sidecar.json")


def _ensure_path() -> None:
    home = _home()
    extra = [
        str(home / ".local/bin"),
        str(home / ".bun/bin"),
        "/opt/homebrew/bin",
        "/usr/local/bin",
    ]
    current = os.environ.get("PATH", "")
    parts = [p for p in current.split(os.pathsep) if p]
    prepend = [p for p in extra if p not in parts]
    if prepend:
        os.environ["PATH"] = os.pathsep.join(prepend + parts)


def _hooks_disabled() -> bool:
    for key in ("CLAUDE_NOTE_HOOKS_ENABLED", "CLAUDE_CODE_HOOKS_ENABLED"):
        if os.environ.get(key, "").strip().lower() == "false":
            return True
    return False


def valid_conversation_id(conv_id: str) -> bool:
    return bool(conv_id and re.fullmatch(r"[A-Za-z0-9_-]{1,200}", conv_id))


def clean_user_prompt(raw: str) -> str:
    """Extract the human prompt from Antigravity's XML wrapper tags."""
    if not isinstance(raw, str) or not raw.strip():
        return ""
    stripped = raw.strip()
    if stripped.startswith("The following is a <SYSTEM_MESSAGE>") or (
        stripped.startswith("<SYSTEM_MESSAGE>") and "<USER_REQUEST>" not in stripped
    ):
        return ""
    match = USER_REQUEST_RE.search(raw)
    if match:
        return match.group(1).strip()
    return STRIP_BLOCKS_RE.sub("", raw).strip()


def decode_antigravity_arg(value: Any) -> Any:
    """Antigravity transcript tool_calls encode arg values as JSON strings."""
    if not isinstance(value, str):
        return value
    text = value.strip()
    if len(text) >= 2 and text[0] in ('"', "[", "{") and text[-1] in ('"', "]", "}"):
        try:
            return json.loads(text)
        except ValueError:
            return value
    return value


def map_tool_call(name: str, raw_args: Any) -> tuple[str, dict[str, Any]]:
    args: dict[str, Any] = {}
    if isinstance(raw_args, dict):
        args = {k: decode_antigravity_arg(v) for k, v in raw_args.items()}
    if name == "read_file":
        return "Read", {"file_path": str(args.get("Path") or args.get("file_path") or "")}
    if name == "write_file":
        return "Write", {"file_path": str(args.get("Path") or args.get("file_path") or "")}
    if name == "edit_file":
        return "Edit", {"file_path": str(args.get("Path") or args.get("file_path") or "")}
    if name == "run_command":
        return "Bash", {"command": str(args.get("CommandLine") or args.get("command") or "")}
    return name or "unknown", args


def parse_command_step_output(content: str) -> tuple[Optional[int], str]:
    """Extract (exit_code, command_output) from an Antigravity GENERIC step."""
    if not isinstance(content, str) or not content:
        return None, ""
    match = EXIT_CODE_RE.search(content)
    code = int(match.group(1)) if match else None
    marker = "Command output:\n"
    idx = content.find(marker)
    if idx >= 0:
        body = content[idx + len(marker) :]
    else:
        body = STEP_OUTPUT_HEADER_RE.sub("", content, count=1)
    return code, body.replace("\r\n", "\n").strip()


def resolve_antigravity_transcript(payload: dict[str, Any], conv_id: str) -> Optional[Path]:
    """Locate Antigravity's compact `transcript.jsonl` for this conversation."""
    candidates: list[Path] = []
    tp = payload.get("transcriptPath")
    if isinstance(tp, str) and tp:
        p = Path(tp)
        candidates.append(p)
        candidates.append(p.parent / ".system_generated/logs/transcript.jsonl")
    ad = payload.get("artifactDirectoryPath")
    if isinstance(ad, str) and ad:
        ap = Path(ad)
        candidates.append(ap / ".system_generated/logs/transcript.jsonl")
        candidates.append(ap / "transcript.jsonl")
    if valid_conversation_id(conv_id):
        home = _home()
        for surface in ("antigravity", "antigravity-ide", "antigravity-cli"):
            candidates.append(
                home / ".gemini" / surface / "brain" / conv_id / ".system_generated/logs/transcript.jsonl"
            )
    for candidate in candidates:
        try:
            if candidate.is_file():
                return candidate
        except OSError:
            continue
    return None


def _load_sidecar_prompts(sidecar_glob: Optional[str] = None) -> set[str]:
    pattern = sidecar_glob if sidecar_glob is not None else default_sidecars_glob()
    prompts: set[str] = set()
    for path in glob.glob(pattern):
        try:
            data = json.loads(Path(path).read_text(encoding="utf-8"))
            args = data.get("args")
            if isinstance(args, list) and "--" in args:
                idx = args.index("--")
                if idx + 1 < len(args) and isinstance(args[idx + 1], str):
                    prompt = args[idx + 1].strip()
                    if prompt:
                        prompts.add(prompt)
        except Exception:
            continue
    return prompts


def is_automated_session(
    agy_transcript: Optional[Path],
    cleaned_prompt: str,
    *,
    sidecar_glob: Optional[str] = None,
) -> bool:
    """Skip scheduled sidecar cron runs and subagent/swarm worker threads."""
    first_prompt = cleaned_prompt
    if agy_transcript and agy_transcript.is_file():
        try:
            with agy_transcript.open("rb") as fh:
                raw_line = fh.readline(131072)
            if raw_line:
                first = json.loads(raw_line.decode("utf-8", errors="replace"))
                if isinstance(first, dict):
                    if first.get("source") == "SYSTEM":
                        return True
                    extracted = clean_user_prompt(str(first.get("content") or ""))
                    if extracted:
                        first_prompt = extracted
        except Exception:
            pass
    for candidate in (first_prompt, cleaned_prompt):
        if candidate and candidate.startswith(AUTOMATED_PROMPT_PREFIXES):
            return True
    if first_prompt or cleaned_prompt:
        scheduled = _load_sidecar_prompts(sidecar_glob)
        if first_prompt in scheduled or cleaned_prompt in scheduled:
            return True
    return False


@contextlib.contextmanager
def _locked_state(state_path: Optional[Path] = None):
    """Bounded flock over local Antigravity hook state; fails open on contention."""
    path = state_path or default_state_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.with_suffix(".lock")
    fd: Optional[int] = None
    locked = False
    try:
        fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
        deadline = time.monotonic() + 0.1
        while time.monotonic() < deadline:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                locked = True
                break
            except BlockingIOError:
                time.sleep(0.005)
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if not isinstance(data, dict):
                data = {}
        except Exception:
            data = {}
        yield data
        if locked:
            now = time.time()
            convs = data.get("conversations")
            if isinstance(convs, dict):
                kept = {
                    k: v
                    for k, v in convs.items()
                    if isinstance(v, dict) and now - float(v.get("updated_at", 0)) < 14 * 86400
                }
                kept = dict(
                    sorted(kept.items(), key=lambda kv: float(kv[1].get("updated_at", 0)))[-500:]
                )
                data["conversations"] = kept
            tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
            tmp.write_text(json.dumps(data, separators=(",", ":")) + "\n", encoding="utf-8")
            os.replace(tmp, path)
    finally:
        if fd is not None:
            if locked:
                with contextlib.suppress(OSError):
                    fcntl.flock(fd, fcntl.LOCK_UN)
            with contextlib.suppress(OSError):
                os.close(fd)


def sync_mirror_transcript(
    conv_id: str,
    cwd: str,
    agy_transcript: Optional[Path],
    *,
    mirror_dir: Optional[Path] = None,
) -> str:
    """Convert Antigravity's `transcript.jsonl` into Claude-Code JSONL format."""
    if not valid_conversation_id(conv_id) or not agy_transcript or not agy_transcript.is_file():
        return ""
    out_dir = mirror_dir or default_mirror_dir()
    out_dir.mkdir(parents=True, exist_ok=True)
    target = out_dir / f"{conv_id}.jsonl"
    try:
        st = agy_transcript.stat()
        if st.st_size == 0 or st.st_size > 128 * 1024 * 1024:
            return str(target) if target.is_file() else ""
    except OSError:
        return ""

    origins: list[str] = []
    if cwd:
        try:
            cwd_path = Path(cwd).resolve()
            if cwd_path.exists():
                origins.append(str(cwd_path))
        except OSError:
            pass

    out_lines: list[str] = []
    pending_calls: list[tuple[str, str]] = []

    try:
        with agy_transcript.open("r", encoding="utf-8", errors="replace") as fh:
            for line_no, raw in enumerate(fh, 1):
                raw = raw.strip()
                if not raw:
                    continue
                try:
                    row = json.loads(raw)
                except ValueError:
                    continue
                if not isinstance(row, dict):
                    continue
                step_idx = row.get("step_index", line_no)
                ts = str(row.get("created_at") or "")
                rtype = row.get("type")
                source = row.get("source")

                base_meta: dict[str, Any] = {
                    "sessionId": conv_id,
                    "cwd": cwd,
                    "timestamp": ts,
                    "source": "antigravity",
                    "source_id": conv_id,
                }
                if origins:
                    base_meta["derivation_sources"] = origins

                if rtype == "USER_INPUT" and source == "USER_EXPLICIT":
                    pending_calls.clear()
                    text = clean_user_prompt(str(row.get("content") or ""))
                    if text:
                        rec = {
                            **base_meta,
                            "uuid": f"{conv_id}-u-{step_idx}",
                            "type": "user",
                            "message": {"role": "user", "content": text},
                        }
                        out_lines.append(json.dumps(rec, ensure_ascii=False))
                elif rtype == "PLANNER_RESPONSE":
                    pending_calls.clear()
                    blocks: list[dict[str, Any]] = []
                    thinking = str(row.get("thinking") or "").strip()
                    if thinking:
                        blocks.append({"type": "thinking", "thinking": thinking[:2000]})
                    content_text = str(row.get("content") or "").strip()
                    if content_text:
                        blocks.append({"type": "text", "text": content_text})
                    tool_calls = row.get("tool_calls")
                    if isinstance(tool_calls, list):
                        for j, tc in enumerate(tool_calls):
                            if not isinstance(tc, dict):
                                continue
                            raw_name = str(tc.get("name") or "unknown")
                            call_id = f"call_{step_idx}_{j}"
                            mapped_name, mapped_input = map_tool_call(raw_name, tc.get("args"))
                            blocks.append(
                                {
                                    "type": "tool_use",
                                    "id": call_id,
                                    "name": mapped_name,
                                    "input": mapped_input,
                                }
                            )
                            pending_calls.append((call_id, raw_name))
                    if blocks:
                        rec = {
                            **base_meta,
                            "uuid": f"{conv_id}-a-{step_idx}",
                            "type": "assistant",
                            "message": {"role": "assistant", "content": blocks},
                        }
                        out_lines.append(json.dumps(rec, ensure_ascii=False))
                elif rtype == "GENERIC" and pending_calls:
                    status = str(row.get("status") or "")
                    if status == "RUNNING":
                        continue
                    call_id, raw_name = pending_calls.pop(0)
                    err_str = str(row.get("error") or "")
                    raw_content = str(row.get("content") or "")
                    exit_code, cleaned_out = parse_command_step_output(raw_content)
                    is_err = status == "ERROR" or bool(err_str) or (
                        exit_code is not None and exit_code != 0
                    )
                    out_text = err_str if (err_str and not cleaned_out) else cleaned_out
                    if raw_name in IGNORED_CAPTURE_TOOLS and not is_err:
                        continue
                    rec = {
                        **base_meta,
                        "uuid": f"{conv_id}-tr-{step_idx}",
                        "type": "tool_result",
                        "tool_use_id": call_id,
                        "content": out_text[:16000],
                        "is_error": is_err,
                        "exit_code": exit_code if exit_code is not None else (1 if is_err else 0),
                    }
                    out_lines.append(json.dumps(rec, ensure_ascii=False))
    except Exception:
        return str(target) if target.is_file() else ""

    if not out_lines:
        return ""

    raw_bytes = ("\n".join(out_lines) + "\n").replace("\x00", "").encode("utf-8")
    tmp = target.with_name(f".{target.name}.tmp.{os.getpid()}")
    tmp.write_bytes(raw_bytes)
    os.replace(tmp, target)
    return str(target)


def _default_runner(subargs: list[str], payload: dict[str, Any], timeout: float) -> str:
    """Invoke claude-note subsystems in-process for sub-20ms hook latency."""
    raw_in = json.dumps(payload, ensure_ascii=False)
    try:
        if subargs == ["enqueue"]:
            from . import models, queue_manager

            event = models.QueuedEvent.from_hook_input(payload)
            queue_manager.enqueue_event(event)
            return ""
        if subargs == ["hook", "recall"]:
            from . import recall as recall_mod

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                recall_mod.hook_main(io.StringIO(raw_in))
            return buf.getvalue()
        if subargs == ["hook", "sentinel"]:
            from . import sentinel as sentinel_mod

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                sentinel_mod.hook_main(io.StringIO(raw_in))
            return buf.getvalue()
    except Exception:
        return ""

    exe = shutil.which("claude-note") or str(_home() / ".local/bin/claude-note")
    try:
        proc = subprocess.run(
            [exe, *subargs],
            input=raw_in,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        return proc.stdout or ""
    except Exception:
        return ""


def _extract_additional_context(raw_stdout: str) -> str:
    if not raw_stdout or not raw_stdout.strip():
        return ""
    try:
        obj = json.loads(raw_stdout)
        hso = obj.get("hookSpecificOutput") if isinstance(obj, dict) else None
        ctx = hso.get("additionalContext") if isinstance(hso, dict) else ""
        return ctx.strip() if isinstance(ctx, str) else ""
    except ValueError:
        return ""


def _read_step_command_result(
    payload: dict[str, Any], agy_transcript: Optional[Path]
) -> tuple[Optional[int], str]:
    """Read exit code and output for the just-completed `run_command` step."""
    step_idx = payload.get("stepIdx")
    ad = payload.get("artifactDirectoryPath")
    if isinstance(ad, str) and ad and isinstance(step_idx, int):
        step_out = Path(ad) / ".system_generated/steps" / str(step_idx) / "output.txt"
        try:
            if step_out.is_file():
                text = step_out.read_text(encoding="utf-8", errors="replace")
                return parse_command_step_output(text)
        except OSError:
            pass

    if agy_transcript and agy_transcript.is_file():
        try:
            with agy_transcript.open("rb") as fh:
                fh.seek(0, os.SEEK_END)
                size = fh.tell()
                fh.seek(max(0, size - 262144), os.SEEK_SET)
                tail = fh.read().decode("utf-8", errors="replace")
            best_content = ""
            for line in reversed(tail.splitlines()):
                line = line.strip()
                if not line:
                    continue
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(row, dict) or row.get("type") != "GENERIC":
                    continue
                if isinstance(step_idx, int) and row.get("step_index") == step_idx:
                    return parse_command_step_output(str(row.get("content") or ""))
                if not best_content and row.get("status") in ("DONE", "ERROR"):
                    best_content = str(row.get("content") or "")
            if best_content:
                return parse_command_step_output(best_content)
        except OSError:
            pass
    return None, ""


def handle_payload(
    payload: dict[str, Any],
    *,
    state_path: Optional[Path] = None,
    mirror_dir: Optional[Path] = None,
    sidecar_glob: Optional[str] = None,
    runner=_default_runner,
) -> dict[str, Any]:
    """Process one Antigravity hook JSON payload and return the stdout dict."""
    event = str(payload.get("hookEventName") or "")
    if _hooks_disabled():
        return {"decision": "allow"} if event == "Stop" else {}

    conv_id = str(payload.get("conversationId") or "")
    workspace_paths = payload.get("workspacePaths")
    fallback_cwd = (
        workspace_paths[0]
        if isinstance(workspace_paths, list) and workspace_paths and isinstance(workspace_paths[0], str)
        else ""
    )
    cwd = str(payload.get("cwd") or fallback_cwd or "")
    agy_transcript = resolve_antigravity_transcript(payload, conv_id)
    cleaned_prompt = clean_user_prompt(str(payload.get("lastUserInput") or ""))
    automated = is_automated_session(agy_transcript, cleaned_prompt, sidecar_glob=sidecar_glob)
    resolved_mirror_dir = mirror_dir or default_mirror_dir()

    if event == "PreInvocation":
        injected_parts: list[str] = []
        should_recall = False
        prompt_sha = hashlib.sha256(cleaned_prompt.encode("utf-8")).hexdigest()[:24] if cleaned_prompt else ""

        if valid_conversation_id(conv_id):
            with _locked_state(state_path) as state:
                convs = state.setdefault("conversations", {})
                entry = convs.setdefault(conv_id, {})
                entry["updated_at"] = time.time()
                pending = entry.pop("pending_sentinel", None)
                if isinstance(pending, list):
                    injected_parts.extend(str(p) for p in pending if p)
                if not automated and prompt_sha and entry.get("last_prompt_sha") != prompt_sha:
                    entry["last_prompt_sha"] = prompt_sha
                    should_recall = True
        elif not automated and cleaned_prompt:
            should_recall = True

        if should_recall:
            mirror_path = (
                sync_mirror_transcript(conv_id, cwd, agy_transcript, mirror_dir=resolved_mirror_dir)
                if valid_conversation_id(conv_id)
                else ""
            )
            recall_payload = {
                "hook_event_name": "UserPromptSubmit",
                "session_id": conv_id or "antigravity-ephemeral",
                "transcript_path": mirror_path,
                "cwd": cwd,
                "prompt": cleaned_prompt,
            }
            if valid_conversation_id(conv_id):
                runner(["enqueue"], recall_payload, 3.0)
            raw_recall = runner(["hook", "recall"], recall_payload, 8.0)
            recall_ctx = _extract_additional_context(raw_recall)
            if recall_ctx:
                injected_parts.insert(0, recall_ctx)

        if injected_parts:
            return {
                "injectSteps": [
                    {
                        "systemMessage": {
                            "systemMessage": "\n\n".join(injected_parts),
                        }
                    }
                ]
            }
        return {}

    if event == "PostToolUse":
        tool_call = payload.get("toolCall") if isinstance(payload.get("toolCall"), dict) else {}
        raw_tool_name = str(tool_call.get("name") or "")
        mapped_name, mapped_input = map_tool_call(raw_tool_name, tool_call.get("args"))
        tool_error = str(payload.get("error") or "")

        exit_code: Optional[int] = None
        cmd_output = ""
        if raw_tool_name == "run_command":
            exit_code, cmd_output = _read_step_command_result(payload, agy_transcript)

        failed = bool(tool_error) or (exit_code is not None and exit_code != 0)
        claude_event = "PostToolUseFailure" if failed else "PostToolUse"

        if not automated and valid_conversation_id(conv_id) and raw_tool_name not in IGNORED_CAPTURE_TOOLS:
            mirror_file = resolved_mirror_dir / f"{conv_id}.jsonl"
            enqueue_payload = {
                "hook_event_name": claude_event,
                "session_id": conv_id,
                "transcript_path": str(mirror_file) if mirror_file.is_file() else "",
                "cwd": cwd,
                "tool_name": mapped_name,
                "tool_input": mapped_input,
            }
            runner(["enqueue"], enqueue_payload, 3.0)

        if not automated and raw_tool_name == "run_command" and (failed or cmd_output):
            sentinel_payload = {
                "hook_event_name": claude_event,
                "session_id": conv_id or "antigravity-ephemeral",
                "transcript_path": "",
                "cwd": cwd,
                "tool_name": "Bash",
                "tool_input": mapped_input,
                "error": tool_error,
                "tool_response": {
                    "exit_code": exit_code if exit_code is not None else (1 if tool_error else 0),
                    "stderr": "" if exit_code is not None else tool_error,
                    "stdout": cmd_output[-8000:],
                    "is_error": failed,
                },
            }
            raw_sentinel = runner(["hook", "sentinel"], sentinel_payload, 8.0)
            advisory = _extract_additional_context(raw_sentinel)
            if advisory and valid_conversation_id(conv_id):
                with _locked_state(state_path) as state:
                    convs = state.setdefault("conversations", {})
                    entry = convs.setdefault(conv_id, {})
                    entry["updated_at"] = time.time()
                    pending = entry.setdefault("pending_sentinel", [])
                    if isinstance(pending, list) and advisory not in pending:
                        pending.append(advisory)
                        del pending[:-3]
        return {}

    if event == "PostInvocation":
        if valid_conversation_id(conv_id):
            advisories: list[str] = []
            with _locked_state(state_path) as state:
                convs = state.get("conversations")
                entry = convs.get(conv_id) if isinstance(convs, dict) else None
                if isinstance(entry, dict):
                    pending = entry.pop("pending_sentinel", None)
                    if isinstance(pending, list):
                        advisories.extend(str(p) for p in pending if p)
                    entry["updated_at"] = time.time()
            if advisories:
                return {
                    "injectSteps": [
                        {
                            "systemMessage": {
                                "systemMessage": "\n\n".join(advisories),
                            }
                        }
                    ]
                }
        return {}

    if event == "Stop":
        if not automated and valid_conversation_id(conv_id):
            mirror_path = sync_mirror_transcript(
                conv_id, cwd, agy_transcript, mirror_dir=resolved_mirror_dir
            )
            stop_payload = {
                "hook_event_name": "Stop",
                "session_id": conv_id,
                "transcript_path": mirror_path,
                "cwd": cwd,
            }
            runner(["enqueue"], stop_payload, 4.0)
        return {"decision": "allow"}

    return {}


def hook_main(stdin=None) -> int:
    """`claude-note hook antigravity`: reads Antigravity hook JSON on stdin."""
    _ensure_path()
    raw = ""
    try:
        raw = (stdin or sys.stdin).read()
        if not raw or not raw.strip():
            sys.stdout.write("{}\n")
            return 0
        payload = json.loads(raw)
        if not isinstance(payload, dict):
            sys.stdout.write("{}\n")
            return 0
        out = handle_payload(payload)
        sys.stdout.write(json.dumps(out, ensure_ascii=False) + "\n")
        return 0
    except Exception:
        fallback = '{"decision":"allow"}\n' if '"Stop"' in raw else "{}\n"
        sys.stdout.write(fallback)
        return 0


# --------------------------------------------------------------------------- #
# Antigravity plugin installer & doctor status
# --------------------------------------------------------------------------- #


def build_antigravity_hooks_config(exe: str) -> dict[str, Any]:
    """Return Antigravity `hooks.json` structure invoking `<exe> hook antigravity`."""
    cmd = f"{exe} hook antigravity"
    return {
        "claude-note-recall": {
            "PreInvocation": [
                {
                    "type": "command",
                    "command": cmd,
                    "timeout": 12,
                }
            ]
        },
        "claude-note-tool-tracker": {
            "PostToolUse": [
                {
                    "matcher": "*",
                    "hooks": [
                        {
                            "type": "command",
                            "command": cmd,
                            "timeout": 10,
                        }
                    ],
                }
            ],
            "PostInvocation": [
                {
                    "type": "command",
                    "command": cmd,
                    "timeout": 5,
                }
            ],
        },
        "claude-note-capture-stop": {
            "Stop": [
                {
                    "type": "command",
                    "command": cmd,
                    "timeout": 8,
                }
            ]
        },
    }


def _write_json_backup(path: Path, data: dict[str, Any]) -> None:
    if path.exists():
        shutil.copy2(path, path.with_name(f"{path.name}.bak-{datetime.now():%Y%m%d-%H%M%S}"))
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)


def install_antigravity_plugin(
    plugin_dir: Optional[Path] = None,
    exe: Optional[str] = None,
    *,
    include_rules: bool = True,
    include_skills: bool = True,
    dry_run: bool = False,
) -> list[str]:
    """Install or update `~/.gemini/config/plugins/claude-note/` idempotently."""
    from . import __version__
    from .setup_recall import install_rule

    target_dir = Path(plugin_dir).expanduser() if plugin_dir is not None else default_plugin_dir()
    resolved_exe = exe or shutil.which("claude-note") or str(_home() / ".local/bin/claude-note")
    changes: list[str] = []

    manifest_path = target_dir / "plugin.json"
    wanted_manifest = {
        "name": "claude-note",
        "displayName": "Claude Note",
        "version": __version__,
        "description": "Knowledge recall, command-failure sentinel, session capture, and document ingestion via claude-note.",
        "suggestedPrompts": [
            "Search claude-notes for prior decisions and gotchas on this subsystem",
            "Ingest a PDF or markdown spec into the configured claude-note vault",
            "Check claude-note recall health and recent hit rates",
        ],
    }
    try:
        current_manifest = json.loads(manifest_path.read_text(encoding="utf-8")) if manifest_path.exists() else None
    except (OSError, ValueError):
        current_manifest = None
    if current_manifest != wanted_manifest:
        changes.append("plugin.json")
        if not dry_run:
            _write_json_backup(manifest_path, wanted_manifest)

    hooks_path = target_dir / "hooks.json"
    wanted_hooks = build_antigravity_hooks_config(resolved_exe)
    try:
        current_hooks = json.loads(hooks_path.read_text(encoding="utf-8")) if hooks_path.exists() else None
    except (OSError, ValueError):
        current_hooks = None
    if not isinstance(current_hooks, dict):
        merged_hooks = wanted_hooks
    else:
        merged_hooks = dict(current_hooks)
        merged_hooks.update(wanted_hooks)
    if current_hooks != merged_hooks:
        changes.append("hooks.json (PreInvocation, PostToolUse, PostInvocation, Stop)")
        if not dry_run:
            _write_json_backup(hooks_path, merged_hooks)

    if include_rules:
        rules_path = target_dir / "rules/AGENTS.md"
        verdict = install_rule(rules_path, dry_run=dry_run)
        if verdict not in ("up to date",):
            changes.append(f"rules/AGENTS.md ({verdict})")

    if include_skills:
        skill_path = target_dir / "skills/ingest/SKILL.md"
        existing_skill = skill_path.read_text(encoding="utf-8") if skill_path.exists() else ""
        if existing_skill != INGEST_SKILL_MD:
            changes.append("skills/ingest/SKILL.md")
            if not dry_run:
                skill_path.parent.mkdir(parents=True, exist_ok=True)
                skill_path.write_text(INGEST_SKILL_MD, encoding="utf-8")

    return changes


def antigravity_hooks_status(path: Optional[Path] = None) -> dict[str, bool]:
    """Inspect an Antigravity plugin directory or `hooks.json` for claude-note hooks."""
    target = Path(path).expanduser() if path is not None else default_plugin_dir()
    hooks_path = target / "hooks.json" if target.is_dir() else target
    try:
        data = json.loads(hooks_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {"recall": False, "sentinel": False, "capture": False}
    if not isinstance(data, dict):
        return {"recall": False, "sentinel": False, "capture": False}

    def _commands_for(event: str) -> list[str]:
        cmds: list[str] = []
        for spec in data.values():
            if not isinstance(spec, dict) or spec.get("enabled") is False:
                continue
            items = spec.get(event)
            if not isinstance(items, list):
                continue
            for item in items:
                if not isinstance(item, dict):
                    continue
                if "hooks" in item and isinstance(item["hooks"], list):
                    for h in item["hooks"]:
                        if isinstance(h, dict) and isinstance(h.get("command"), str):
                            cmds.append(h["command"])
                elif isinstance(item.get("command"), str):
                    cmds.append(item["command"])
        return cmds

    def _matches(cmds: list[str]) -> bool:
        return any("hook antigravity" in c or "antigravity_hook.py" in c for c in cmds)

    pre = _commands_for("PreInvocation")
    post_tool = _commands_for("PostToolUse")
    post_inv = _commands_for("PostInvocation")
    stop = _commands_for("Stop")
    return {
        "recall": _matches(pre),
        "sentinel": _matches(post_tool) and (_matches(post_inv) or _matches(pre)),
        "capture": _matches(stop) and _matches(pre),
    }
