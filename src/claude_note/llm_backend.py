"""Unified native LLM synthesis backend for Claude Code, Codex, and Antigravity/Gemini.

Allows claude-note (`worker`, `dream`, `timeline`, `ingest`) to run natively on
whichever coding assistant or model backend the user already has installed —
zero lock-in to Claude CLI:

  - `auto` (default): detects `claude` -> `codex` -> `gemini` CLI / `GEMINI_API_KEY`
  - `claude`: Claude Code CLI (`claude -p --no-session-persistence --tools "" ...`)
  - `codex`: OpenAI Codex CLI (`codex exec --ephemeral --skip-git-repo-check --sandbox read-only -o <file> -`)
  - `gemini` / `antigravity`: Gemini CLI (`gemini -p`) or Gemini REST API via `GEMINI_API_KEY` (stdlib `urllib`)

Configure via:
  - `~/.config/claude-note/config.toml`: `[synthesis] backend = "auto" | "claude" | "codex" | "gemini"`
  - Env var: `CLAUDE_NOTE_BACKEND=codex` (or `claude`, `gemini`, `antigravity`, `auto`)
  - CLI flag: `--backend codex`
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import urllib.error
import urllib.request
from pathlib import Path
from typing import Optional

from . import egress

VALID_BACKENDS = ("auto", "claude", "codex", "gemini", "antigravity")

_CLAUDE_MODEL_PREFIXES = ("claude-", "haiku", "sonnet", "opus")


def _which(name: str) -> Optional[str]:
    found = shutil.which(name)
    if found:
        return found
    for prefix in (
        Path.home() / ".local" / "bin",
        Path("/opt/homebrew/bin"),
        Path("/usr/local/bin"),
        Path.home() / ".bun" / "bin",
    ):
        cand = prefix / name
        if cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
    return None


def _is_claude_model_name(model: Optional[str]) -> bool:
    if not model:
        return False
    low = model.strip().lower()
    return any(low == p or low.startswith(p) for p in _CLAUDE_MODEL_PREFIXES)


def _gemini_api_key(env: dict[str, str]) -> str:
    return (env.get("GEMINI_API_KEY") or os.environ.get("GEMINI_API_KEY") or "").strip()


def resolve_backend(requested: Optional[str] = None, env: Optional[dict[str, str]] = None) -> str:
    """Resolve `auto` / alias to concrete backend: 'claude', 'codex', or 'gemini'."""
    raw = (
        requested
        or os.environ.get("CLAUDE_NOTE_BACKEND")
        or "auto"
    ).strip().lower()
    if raw == "antigravity":
        return "gemini"
    if raw in ("claude", "codex", "gemini"):
        return raw
    if raw != "auto":
        raise ValueError(f"Unknown backend '{raw}'. Expected one of: {', '.join(VALID_BACKENDS)}")

    e = env or dict(os.environ)
    if _which("claude"):
        return "claude"
    if _which("codex"):
        return "codex"
    if _which("gemini") or _gemini_api_key(e):
        return "gemini"
    raise RuntimeError(
        "No LLM backend found. Install Claude Code (`claude`), OpenAI Codex (`codex`), "
        "Gemini CLI (`gemini`), or set `GEMINI_API_KEY` (or run `worker --capture-only`)."
    )


def _run_claude(prompt: str, *, model: Optional[str], timeout: float, env: dict[str, str], cwd: str) -> str:
    claude_bin = _which("claude") or "claude"
    cmd = egress.model_command(claude_bin, "", model=model or "haiku")[:-1]
    res = subprocess.run(
        cmd,
        input=prompt,
        capture_output=True,
        text=True,
        env=env,
        cwd=cwd,
        timeout=timeout,
    )
    if res.returncode != 0 or not res.stdout.strip():
        raise RuntimeError(f"Claude CLI failed (rc={res.returncode}): {res.stderr[:250] or res.stdout[:250]}")
    return res.stdout.strip()


def _run_codex(prompt: str, *, model: Optional[str], timeout: float, env: dict[str, str], cwd: str) -> str:
    codex_bin = _which("codex") or "codex"
    out_file = Path(cwd) / "codex_last_message.txt"
    cmd = [
        codex_bin,
        "exec",
        "--ephemeral",
        "--skip-git-repo-check",
        "--sandbox", "read-only",
        "-c", 'approval_policy="never"',
        "-c", "features.hooks=false",
        "--output-last-message", str(out_file),
    ]
    # Only pass -m if the caller supplied a non-Claude model (e.g., o3, gpt-5.2-codex)
    if model and not _is_claude_model_name(model):
        cmd.extend(["--model", model])
    cmd.append("-")

    # Preserve PATH/HOME/OPENAI/CODEX auth while disabling claude-note recall recursion
    run_env = {**os.environ, **env}
    run_env["CLAUDE_NOTE_RECALL"] = "off"
    res = subprocess.run(
        cmd,
        input=prompt,
        capture_output=True,
        text=True,
        env=run_env,
        cwd=cwd,
        timeout=timeout,
    )
    if out_file.is_file():
        text = out_file.read_text(encoding="utf-8").strip()
        if text:
            return text
    if res.returncode != 0:
        detail = (res.stderr.strip() or res.stdout.strip())[-400:]
        raise RuntimeError(f"Codex CLI failed (rc={res.returncode}): {detail}")
    out = res.stdout.strip()
    if not out:
        raise RuntimeError("Codex CLI returned empty output")
    return out


def _run_gemini(prompt: str, *, model: Optional[str], timeout: float, env: dict[str, str], cwd: str) -> str:
    gemini_model = "gemini-2.5-flash" if (not model or _is_claude_model_name(model)) else model
    key = _gemini_api_key(env)
    if key:
        url = f"https://generativelanguage.googleapis.com/v1beta/models/{gemini_model}:generateContent?key={key}"
        payload = json.dumps({
            "contents": [{"parts": [{"text": prompt}]}],
            "generationConfig": {"temperature": 0.1},
        }).encode("utf-8")
        req = urllib.request.Request(
            url,
            data=payload,
            headers={"Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                data = json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", errors="ignore")[:250]
            raise RuntimeError(f"Gemini API failed (HTTP {exc.code}): {detail}") from exc
        parts = (((data.get("candidates") or [{}])[0].get("content") or {}).get("parts") or [])
        text = "".join(str(p.get("text", "")) for p in parts).strip()
        if not text:
            raise RuntimeError("Gemini API returned empty response")
        return text

    gemini_bin = _which("gemini")
    if gemini_bin:
        run_env = {**os.environ, **env}
        run_env["CLAUDE_NOTE_RECALL"] = "off"
        res = subprocess.run(
            [gemini_bin, "-p", prompt],
            capture_output=True,
            text=True,
            env=run_env,
            cwd=cwd,
            timeout=timeout,
        )
        if res.returncode != 0 or not res.stdout.strip():
            raise RuntimeError(f"Gemini CLI failed (rc={res.returncode}): {res.stderr[:250]}")
        return res.stdout.strip()

    raise RuntimeError("Gemini/Antigravity backend requested, but neither GEMINI_API_KEY nor `gemini` CLI is available.")


def available_backends(env: Optional[dict[str, str]] = None) -> list[str]:
    """Return all installed/configured backends in auto-detection priority order."""
    found: list[str] = []
    if _which("claude"):
        found.append("claude")
    if _which("codex"):
        found.append("codex")
    if _gemini_api_key(env) or _which("gemini"):
        found.append("gemini")
    return found


def run_prompt(
    prompt: str,
    *,
    backend: Optional[str] = None,
    model: Optional[str] = None,
    timeout: float = 180.0,
    env: Optional[dict[str, str]] = None,
    cwd: Optional[str] = None,
) -> str:
    """Execute a non-interactive text synthesis prompt on the selected/auto-detected backend.

    When `backend` is `"auto"` (or omitted and `CLAUDE_NOTE_BACKEND` is `"auto"`),
    automatically fails over to the next installed/configured backend if the
    primary backend raises an error (e.g., quota/rate limit or transient failure).
    """
    run_env = dict(env) if env is not None else egress.model_env()
    run_env["CLAUDE_CODE_HOOKS_ENABLED"] = "false"
    run_env["CLAUDE_NOTE_RECALL"] = "off"

    raw = (backend or run_env.get("CLAUDE_NOTE_BACKEND") or os.environ.get("CLAUDE_NOTE_BACKEND") or "auto").strip().lower()
    if raw == "auto":
        candidates = available_backends(run_env) or [resolve_backend("auto", env=run_env)]
    else:
        candidates = [resolve_backend(raw, env=run_env)]

    errors: list[str] = []
    for candidate in candidates:
        try:
            if cwd is not None:
                return _dispatch(candidate, prompt, model=model, timeout=timeout, env=run_env, cwd=cwd)
            with tempfile.TemporaryDirectory(prefix=f"claude-note-{candidate}-") as tmp_dir:
                return _dispatch(candidate, prompt, model=model, timeout=timeout, env=run_env, cwd=tmp_dir)
        except Exception as exc:
            errors.append(f"{candidate}: {exc}")
            if len(candidates) == 1:
                raise
    raise RuntimeError("All synthesis backends failed (" + "; ".join(errors) + ")")


def run_fallbacks(
    prompt: str,
    *,
    failed: str,
    primary_error: Exception,
    model: Optional[str] = None,
    timeout: float = 180.0,
    env: Optional[dict[str, str]] = None,
    cwd: Optional[str] = None,
) -> str:
    """Try remaining installed backends in priority order after `failed` errored."""
    run_env = env if env is not None else dict(os.environ)
    candidates = [b for b in available_backends(run_env) if b != failed]
    if not candidates:
        raise primary_error
    errors = [f"{failed}: {primary_error}"]
    for candidate in candidates:
        try:
            return run_prompt(
                prompt,
                model=model,
                backend=candidate,
                timeout=timeout,
                cwd=cwd,
                env=run_env,
            )
        except Exception as exc:
            errors.append(f"{candidate}: {exc}")
    raise RuntimeError("All synthesis backends failed (" + "; ".join(errors) + ")")


def _dispatch(
    candidate: str,
    prompt: str,
    *,
    model: Optional[str],
    timeout: float,
    env: dict[str, str],
    cwd: str,
) -> str:
    if candidate == "claude":
        return _run_claude(prompt, model=model, timeout=timeout, env=env, cwd=cwd)
    if candidate == "codex":
        return _run_codex(prompt, model=model, timeout=timeout, env=env, cwd=cwd)
    return _run_gemini(prompt, model=model, timeout=timeout, env=env, cwd=cwd)
