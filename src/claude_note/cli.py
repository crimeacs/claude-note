#!/usr/bin/env python3
"""
Main CLI entry point for claude-note.

Commands:
    enqueue   - Hook handler (reads stdin)
    worker    - Background daemon
    drain     - One-shot processing
    status    - Show queue/session status
    resynth   - Re-run synthesis for a session
    index     - Rebuild vault index
    clean     - Daily cleanup operations
"""

import argparse
import subprocess
import sys
import time
from datetime import datetime

from . import __version__
from . import config
from . import queue_manager
from . import session_tracker
from . import note_router
from . import vault_indexer
from . import cleaner
from . import enqueue as enqueue_module
from . import worker as worker_module
from . import drain as drain_module
from . import synthesizer


def cmd_enqueue(args) -> int:
    """Handle enqueue command."""
    return enqueue_module.main()


def cmd_worker(args) -> int:
    """Handle worker command."""
    return worker_module.run_worker(foreground=args.foreground, verbose=args.verbose,
                                    capture_only=getattr(args, "capture_only", False))


def cmd_drain(args) -> int:
    """Handle drain command."""
    return drain_module.main()


def _format_bytes(size: int) -> str:
    """Format bytes as human-readable string."""
    for unit in ["B", "KB", "MB", "GB"]:
        if size < 1024:
            return f"{size:.1f}{unit}" if unit != "B" else f"{size}{unit}"
        size /= 1024
    return f"{size:.1f}TB"


def _format_duration(seconds: float) -> str:
    """Format seconds as human-readable duration."""
    if seconds < 60:
        return f"{int(seconds)}s"
    elif seconds < 3600:
        return f"{int(seconds // 60)}m"
    elif seconds < 86400:
        return f"{int(seconds // 3600)}h"
    else:
        return f"{int(seconds // 86400)}d"


def cmd_status(args) -> int:
    """Handle status command - show queue and session status."""
    if getattr(args, "json", False):
        from . import health
        return health.main()
    from . import version_checker

    # Header with version
    update_status = version_checker.get_update_status()
    version_str = f"v{__version__}"
    if update_status["update_available"]:
        version_str += f" (update available: v{update_status['latest']})"

    print(f"claude-note {version_str}")
    print("=" * 50)

    # Config summary
    print(f"\nConfig")
    print(f"  Vault:     {config.VAULT_ROOT}")
    print(f"  Mode:      {config.SYNTH_MODE}")
    print(f"  Model:     {config.SYNTH_MODEL}")

    # Queue summary
    print(f"\nQueue")
    total_events = 0
    total_size = 0
    queue_files = []
    if config.QUEUE_DIR.exists():
        queue_files = sorted(config.QUEUE_DIR.glob("*.jsonl"))
        for qf in queue_files:
            total_size += qf.stat().st_size

    # Count sessions and their states
    sessions: dict[str, int] = {}
    unreadable_batches = 0
    for queue_file in queue_files:
        try:
            for event in queue_manager.read_events(queue_file):
                sessions[event.session_id] = sessions.get(event.session_id, 0) + 1
                total_events += 1
        except (OSError, ValueError, TypeError):
            unreadable_batches += 1

    written_count = 0
    pending_count = 0
    incompatible_states = 0
    for session_id in sessions:
        try:
            state = session_tracker.load_session_state(session_id)
        except (OSError, ValueError, TypeError):
            incompatible_states += 1
            continue
        if state and state.last_write_ts:
            written_count += 1
        else:
            pending_count += 1

    print(f"  Files:     {len(queue_files)} ({_format_bytes(total_size)})")
    print(f"  Events:    {total_events}")
    print(f"  Sessions:  {len(sessions)} ({written_count} written, {pending_count} pending)")
    if unreadable_batches or incompatible_states:
        print(f"  INCOMPLETE: {unreadable_batches} unreadable queue files, {incompatible_states} incompatible session states; retained for recovery")

    # State directory
    print(f"\nState")
    if config.STATE_DIR.exists():
        state_files = list(config.STATE_DIR.glob("*.json"))
        lock_files = list(config.STATE_DIR.glob("*.lock"))
        print(f"  Sessions:  {len(state_files)} state files")
        print(f"  Locks:     {len(lock_files)} active")
    else:
        print("  (not initialized)")

    # Vault index
    print(f"\nVault Index")
    if config.INDEX_PATH.exists():
        index = vault_indexer.load_index()
        if index:
            age = time.time() - index.last_full_scan
            print(f"  Notes:     {len(index.notes)}")
            print(f"  Age:       {_format_duration(age)}")
        else:
            print("  (corrupted)")
    else:
        print("  (not built - run: claude-note index)")

    # Import sweep heartbeat (Cursor, export zips, Codex rollouts)
    from . import importers
    print("\nImport Sweep")
    if importers.HEARTBEAT.exists():
        age = time.time() - importers.HEARTBEAT.stat().st_mtime
        stale = "  STALE: is the worker running?" if age > 2 * importers.SWEEP_INTERVAL + 600 else ""
        print(f"  Last run:  {_format_duration(age)} ago{stale}")
        try:
            import json
            for problem in json.loads(importers.HEARTBEAT.read_text())["counts"].get("problems", []):
                print(f"  PROBLEM: {problem}")
        except (OSError, ValueError, KeyError):
            pass
    else:
        print("  (never ran)")

    # Inbox
    print(f"\nInbox")
    if config.INBOX_PATH.exists():
        entries = note_router.get_inbox_entries(limit=3)
        if entries:
            print(f"  Recent:")
            for e in entries:
                title = e['title'][:45] + "..." if len(e['title']) > 45 else e['title']
                print(f"    {e['date']}  {title}")
        else:
            print("  (empty)")
    else:
        print("  (not created yet)")

    print()

    return 1 if unreadable_batches or incompatible_states else 0


def cmd_import(args) -> int:
    """Sweep Cursor, export zips and Codex rollouts now (the worker also does this)."""
    from . import importers
    since = datetime.strptime(args.since, "%Y-%m-%d") if args.since else None
    counts = importers.sweep(since=since, zips=args.zips)
    for source, count in counts.items():
        print(f"  {source}: {count}")
    if counts.get("problems"):
        return 1
    print("Queued sessions are written by the worker (or run: claude-note drain).")
    return 0


CODEX_HOOK_EVENTS = {"UserPromptSubmit": 5, "Stop": 5, "SessionEnd": 3}
# Claude Code hook timeouts are seconds too.
CLAUDE_HOOK_EVENTS = {"PostToolUse": 10, "UserPromptSubmit": 10, "Stop": 10}


def _install_hooks(hooks_path, command: str, events: dict) -> bool:
    """Add `claude-note enqueue` to a hooks JSON file (backup first). Idempotent."""
    import json
    import shutil
    from pathlib import Path

    hooks_path = Path(hooks_path)
    data = json.loads(hooks_path.read_text()) if hooks_path.exists() else {}
    hooks = data.setdefault("hooks", {})
    changed = False
    for event, timeout in events.items():
        groups = hooks.setdefault(event, [])
        if any("claude-note enqueue" in h.get("command", "") for g in groups for h in g.get("hooks", [])):
            continue
        groups.append({"hooks": [{"type": "command", "command": command, "timeout": timeout}]})
        changed = True
    if changed:
        if hooks_path.exists():
            shutil.copy2(hooks_path, hooks_path.with_name(f"{hooks_path.name}.bak-{datetime.now():%Y%m%d-%H%M%S}"))
        hooks_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = hooks_path.with_name(hooks_path.name + ".tmp")
        tmp.write_text(json.dumps(data, indent=2) + "\n")
        tmp.replace(hooks_path)
    return changed


def install_codex_hooks(hooks_path, command: str) -> bool:
    """Add `claude-note enqueue` to Codex's hooks.json (backup first). Idempotent."""
    return _install_hooks(hooks_path, command, CODEX_HOOK_EVENTS)


def install_claude_hooks(settings_path, command: str) -> bool:
    """Add `claude-note enqueue` to Claude Code's settings.json, keeping every other setting."""
    return _install_hooks(settings_path, command, CLAUDE_HOOK_EVENTS)


def cmd_install_claude_hooks(args) -> int:
    import shutil
    from pathlib import Path

    exe = shutil.which("claude-note") or "claude-note"
    path = Path(args.settings_file).expanduser()
    if install_claude_hooks(path, f"{exe} enqueue"):
        print(f"Added claude-note hooks to {path} (any previous file is backed up alongside).")
    else:
        print(f"{path} already has the claude-note hooks.")
    return 0


def cmd_install_codex_hooks(args) -> int:
    import shutil
    from pathlib import Path

    exe = shutil.which("claude-note") or "claude-note"
    path = Path(args.hooks_file).expanduser()
    if install_codex_hooks(path, f"{exe} enqueue"):
        print(f"Added claude-note hooks to {path} (any previous file is backed up alongside).")
    else:
        print(f"{path} already has the claude-note hooks.")
    print("Codex skips new hooks until trusted: open the ChatGPT/Codex app and approve them")
    print("in its hooks review, or run `codex` once in a terminal and accept the trust prompt.")
    return 0


def cmd_install_antigravity_hooks(args) -> int:
    import shutil
    from pathlib import Path
    from .antigravity import install_antigravity_plugin

    exe = shutil.which("claude-note") or "claude-note"
    path = Path(args.plugin_dir).expanduser()
    changes = install_antigravity_plugin(
        path,
        exe,
        include_rules=not args.no_rules,
        include_skills=not args.no_skills,
    )
    if changes:
        print(f"Configured Antigravity plugin at {path}: {', '.join(changes)}.")
    else:
        print(f"{path} already has the claude-note Antigravity plugin and hooks.")
    return 0


def _cmd_remember(args) -> int:
    from .remember import cmd_remember
    return cmd_remember(args)


def _cmd_setup(args) -> int:
    from .setup_recall import cmd_setup
    return cmd_setup(args)


def cmd_push(args) -> int:
    """Push curated notes (redacted) to the shared Foresyn vault inbox."""
    from . import push
    if args.install_agent:
        return install_push_agent()
    list_revs = getattr(args, "list_revocations", False)
    confirm_removed = getattr(args, "confirm_removed", False)
    keep_revoked = getattr(args, "keep_revoked", False)
    if getattr(args, "push_action", None) == "revocations" or list_revs or confirm_removed or keep_revoked:
        if confirm_removed and keep_revoked:
            print("claude-note push: choose either --confirm-removed or --keep", file=sys.stderr)
            return 2
        if confirm_removed or keep_revoked:
            action = "confirm-removed" if confirm_removed else "keep"
            try:
                res = push.resolve_revocations(action, getattr(args, "sources", None) or [],
                                               apply_all=getattr(args, "all", False))
            except ValueError as exc:
                print(f"claude-note push revocations: {exc}", file=sys.stderr)
                return 2
            print(f"Resolved {res['resolved']} revocation(s) ({action}); {res['remaining']} remaining.")
            return 0
        revs = push.list_revocations()
        if not revs:
            print("No queued revocations.")
            return 0
        for rev in revs:
            dest = rev.get("destination") or {}
            org = dest.get("organizationId", "") if isinstance(dest, dict) else ""
            rev_sha = str(rev.get("revision", ""))[:12]
            print(f"  {rev.get('source', '')}  reason={rev.get('reason', 'unknown')}  rev={rev_sha}  org={org}")
        print("\nResolve with: claude-note push revocations --confirm-removed <source...> (or --all)")
        print("          or: claude-note push revocations --keep <source...> (or --all)")
        return 0
    counts = push.run(dry_run=args.dry_run, limit=args.limit, resend_legacy=args.resend_legacy)
    label = "would push" if args.dry_run else "pushed"
    print(f"{label}: {counts['pushed']}  unchanged: {counts['unchanged']}  redacted: {counts['redacted']}  "
          f"skipped: {counts['skipped']}  skipped:stub: {counts['skipped_stub']}  errors: {counts['errors']}  "
          f"local only: {counts['local_only']}  policy denied: {counts['policy_denied']}  "
          f"legacy deferred: {counts['legacy_deferred']}  "
          f"unknown outcomes: {counts['unknown_outcomes']}  revocations pending: {counts['revocations_pending']}  "
          f"revocations cleared: {counts['revocations_cleared']}  (not eligible: {counts['not_eligible']})")
    for problem in counts.get("problems", []):
        print(f"blocked: {problem}")
    return 1 if counts.get("problems") or counts["errors"] else 0


PUSH_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.claude-note.push</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/timeout</string><string>-k</string><string>60</string><string>3600</string>
    <string>{exe}</string><string>push</string>
  </array>
  <key>StartCalendarInterval</key><dict><key>Hour</key><integer>3</integer><key>Minute</key><integer>0</integer></dict>
  <key>StandardOutPath</key><string>{logs}/push.log</string>
  <key>StandardErrorPath</key><string>{logs}/push.log</string>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>{path}</string></dict>
</dict>
</plist>
"""


def install_push_agent() -> int:
    import os
    import shutil
    import subprocess
    from pathlib import Path

    exe = shutil.which("claude-note") or "claude-note"
    logs = Path.home() / "Library/Logs/claude-note"
    logs.mkdir(parents=True, exist_ok=True)
    plist = Path.home() / "Library/LaunchAgents/com.claude-note.push.plist"
    timeout = shutil.which("timeout") or shutil.which("gtimeout")
    body = PUSH_PLIST.format(exe=exe, logs=logs, path=os.environ.get("PATH", "/usr/bin:/bin"))
    if timeout:
        body = body.replace("/usr/bin/timeout", timeout)
    else:  # no coreutils timeout: push.py still enforces its own run deadline
        body = body.replace("    <string>/usr/bin/timeout</string><string>-k</string><string>60</string><string>3600</string>\n", "")
    plist.write_text(body)
    uid = os.getuid()
    subprocess.run(["launchctl", "bootout", f"gui/{uid}", str(plist)], capture_output=True, timeout=30)
    subprocess.run(["launchctl", "bootstrap", f"gui/{uid}", str(plist)], check=True, timeout=30)
    print(f"Installed {plist}: runs `claude-note push` daily at 03:00; log {logs}/push.log")
    return 0


def cmd_resynth(args) -> int:
    """Handle resynth command - re-run synthesis for a session."""
    session_id = args.session_id
    model = args.model

    print(f"Re-synthesizing session {session_id[:8]}...")
    if model:
        print(f"Using model: {model}")

    try:
        pack = synthesizer.resynthesize_session(session_id, model=model)

        if pack is None or pack.is_empty():
            print("No knowledge extracted from session.")
            return 0

        print(f"Extracted:")
        print(f"  Title: {pack.title}")
        print(f"  Highlights: {len(pack.highlights)}")
        print(f"  Concepts: {len(pack.concepts)}")
        print(f"  Decisions: {len(pack.decisions)}")
        print(f"  Open questions: {len(pack.open_questions)}")
        print(f"  How-tos: {len(pack.howtos)}")
        print(f"  Note ops: {len(pack.note_ops)}")

        # Apply based on mode (or use explicit mode from args)
        mode = args.mode if args.mode else config.SYNTH_MODE
        if mode == "log":
            mode = "inbox"  # For resynth, at least write to inbox

        print(f"\nApplying with mode: {mode}")
        results = note_router.apply_note_ops(pack, mode=mode)

        if results["inbox_updated"]:
            print("  Updated inbox")
        if results["notes_created"]:
            print(f"  Created: {', '.join(results['notes_created'])}")
        if results["notes_updated"]:
            print(f"  Updated: {', '.join(results['notes_updated'])}")
        if results["errors"]:
            print(f"  Errors: {', '.join(results['errors'])}")

        return 0

    except Exception as e:
        print(f"Error: {e}")
        return 1


def cmd_index(args) -> int:
    """Handle index command - rebuild vault index."""
    print("Rebuilding vault index...")

    index = vault_indexer.build_index()
    vault_indexer.save_index(index)

    summary = vault_indexer.get_index_summary()

    print(f"Indexed {summary['total_notes']} notes")
    print(f"Found {summary['unique_tags']} unique tags")
    print("\nTop tags:")
    for tag, count in summary['top_tags'][:10]:
        print(f"  #{tag}: {count}")

    return 0


def cmd_clean(args) -> int:
    """Handle clean command - daily cleanup operations."""
    # Determine what to clean
    clean_all = args.all
    clean_state = args.state or clean_all
    clean_sessions = args.sessions or clean_all
    clean_inbox = args.inbox or clean_all
    clean_topics = args.topics or clean_all

    # If nothing specified, default to all
    if not any([args.state, args.sessions, args.inbox, args.topics, args.all]):
        clean_state = clean_sessions = clean_inbox = clean_topics = True

    # Run cleanup
    results = cleaner.run_daily_clean(
        date=args.date,
        dry_run=not args.execute,
        clean_state=clean_state,
        clean_sessions=clean_sessions,
        clean_inbox=clean_inbox,
        clean_topics=clean_topics,
    )

    # Format and print results
    output = cleaner.format_clean_results(results)
    print(output)

    if not args.execute:
        print("\nThis was a dry-run. Use --execute (-x) to apply changes.")

    return 0


def cmd_ingest(args) -> int:
    """Handle ingest command - ingest external research documents."""
    from . import ingest
    return ingest.main(args)


def _restart_worker() -> bool:
    """Restart the worker daemon. Returns True if successful."""
    import platform

    system = platform.system()

    if system == "Darwin":
        # macOS - use launchctl
        import os
        uid = os.getuid()
        result = subprocess.run(
            ["launchctl", "kickstart", "-k", f"gui/{uid}/com.claude-note.worker"],
            capture_output=True
        )
        return result.returncode == 0

    elif system == "Linux":
        # Linux - use systemctl
        result = subprocess.run(
            ["systemctl", "--user", "restart", "claude-note"],
            capture_output=True
        )
        return result.returncode == 0

    return False


def cmd_update(args) -> int:
    """Handle update command - check and apply updates."""
    from . import version_checker

    print(f"Current version: {__version__}")

    status = version_checker.get_update_status()

    if status.get("managed_source"):
        import shlex
        from pathlib import Path
        source = status["managed_source"]
        print(f"Installed from {source['source']} at {source.get('commit', 'unknown')}: {source.get('path', 'unknown')}")
        if source["source"] == "git" and source.get("path"):
            script = Path(source["path"]) / "scripts/install-from-checkout.sh"
            print("Update the recorded checkout, then reinstall it with:")
            print(f"  bash {shlex.quote(str(script))}")
        else:
            print("Update through the app or bundle that installed claude-note, preserving its SOURCE_REF.")
        print("The recorded source has been preserved.")
        return 1

    if status["latest"] is None:
        print("Could not check for updates (network error)")
        return 1

    if not status["update_available"]:
        print(f"Already on latest version ({__version__})")
        return 0

    print(f"New version available: {status['latest']}")
    print("\nUpdating...")

    result = subprocess.run(
        ["uv", "tool", "install", "--force", "--upgrade",
         f"git+{version_checker.REPO_URL}.git@v{status['latest']}"],
        capture_output=False
    )

    if result.returncode == 0:
        print("\nUpdate complete!")

        if not getattr(args, "no_restart", False):
            print("Restarting worker...")
            if _restart_worker():
                print("Worker restarted.")
            else:
                print("Could not restart worker automatically.")
                print("Restart manually with: launchctl kickstart -k gui/$(id -u)/com.claude-note.worker")

    return result.returncode


def cmd_dream(args: argparse.Namespace) -> int:
    """Distill sessions/notes into `_profile.md` and `_ledger.md`."""
    from pathlib import Path
    from . import dream

    target = Path(args.directory).expanduser().resolve()
    if not target.is_dir():
        print(f"Error: directory not found: {target}", file=sys.stderr)
        return 1
    profile_p, ledger_p, count = dream.dream_directory(
        target,
        use_llm=bool(args.llm),
        model=args.model,
        backend=getattr(args, "backend", None),
        batch_size=args.batch_size,
    )
    print(f"Dreamed {count} notes -> {profile_p.name}, {ledger_p.name}")
    return 0


def main() -> int:
    """Main entry point."""
    parser = argparse.ArgumentParser(
        description="Claude Note - capture what your agents learn, recall it before they act",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )

    subparsers = parser.add_subparsers(dest="command", help="Available commands")

    # enqueue command
    enqueue_parser = subparsers.add_parser(
        "enqueue", help="Hook handler (reads JSON from stdin)"
    )
    enqueue_parser.set_defaults(func=cmd_enqueue)

    # worker command
    worker_parser = subparsers.add_parser("worker", help="Background daemon")
    worker_parser.add_argument(
        "--foreground", "-f", action="store_true", help="Run in foreground"
    )
    worker_parser.add_argument(
        "--verbose", "-v", action="store_true", help="Verbose logging"
    )
    worker_parser.add_argument("--capture-only", action="store_true",
                               help="Capture local notes while preserving pending model work")
    worker_parser.set_defaults(func=cmd_worker)

    # drain command
    drain_parser = subparsers.add_parser(
        "drain", help="One-shot processing (ignore debounce)"
    )
    drain_parser.set_defaults(func=cmd_drain)

    # status command
    status_parser = subparsers.add_parser("status", help="Show queue/session status")
    status_parser.add_argument("--json", action="store_true",
                               help="Machine-readable health report (works before setup; exit 1 if unhealthy)")
    status_parser.set_defaults(func=cmd_status)

    # update command
    update_parser = subparsers.add_parser("update", help="Check for and apply updates")
    update_parser.add_argument(
        "--no-restart", action="store_true", help="Don't restart worker after update"
    )
    update_parser.set_defaults(func=cmd_update)

    # resynth command
    resynth_parser = subparsers.add_parser(
        "resynth", help="Re-run synthesis for a session"
    )
    resynth_parser.add_argument(
        "session_id", help="Session ID (full or prefix)"
    )
    resynth_parser.add_argument(
        "--mode", "-m", choices=["inbox", "route"],
        help="Override synthesis mode"
    )
    resynth_parser.add_argument(
        "--model", help="Override model (e.g., claude-opus-4-20250514)"
    )
    resynth_parser.set_defaults(func=cmd_resynth)

    # index command
    index_parser = subparsers.add_parser(
        "index", help="Rebuild vault index"
    )
    index_parser.set_defaults(func=cmd_index)

    # clean command
    clean_parser = subparsers.add_parser(
        "clean", help="Daily cleanup (dedupe inbox, compress timelines, etc.)"
    )
    clean_parser.add_argument(
        "--date", "-d",
        help="Date to clean (YYYY-MM-DD, default: today)"
    )
    clean_parser.add_argument(
        "--execute", "-x", action="store_true",
        help="Actually execute changes (default: dry-run)"
    )
    clean_parser.add_argument(
        "--state", action="store_true",
        help="Clean state directory (orphan locks, old sessions)"
    )
    clean_parser.add_argument(
        "--sessions", action="store_true",
        help="Compress session timelines"
    )
    clean_parser.add_argument(
        "--inbox", action="store_true",
        help="Deduplicate inbox entries"
    )
    clean_parser.add_argument(
        "--topics", action="store_true",
        help="Consolidate redundant blocks in topic notes"
    )
    clean_parser.add_argument(
        "--all", "-a", action="store_true",
        help="Run all cleanup types"
    )
    clean_parser.set_defaults(func=cmd_clean)

    # import command
    import_parser = subparsers.add_parser(
        "import", help="Pick up Cursor chats, Claude/ChatGPT export zips, Codex rollouts now"
    )
    import_parser.add_argument("zips", nargs="*", help="Export zip(s) to import explicitly")
    import_parser.add_argument("--since", help="Backfill sessions updated since YYYY-MM-DD")
    import_parser.set_defaults(func=cmd_import)

    # push command
    push_parser = subparsers.add_parser(
        "push", help="Push curated notes (redacted) to the shared Foresyn vault inbox"
    )
    push_parser.add_argument("push_action", nargs="?", choices=["revocations"],
                             help="Optional sub-action: 'revocations' lists or resolves queued revocations")
    push_parser.add_argument("sources", nargs="*", help="Source path(s) for revocation resolution")
    push_parser.add_argument("--dry-run", "-n", action="store_true", help="Count only; no network")
    push_parser.add_argument("--limit", type=int, default=0, help="Push at most N notes this run")
    push_parser.add_argument("--resend-legacy", action="store_true",
                             help="Explicitly send unchanged legacy notes whose previous destination is unknown")
    push_parser.add_argument("--install-agent", action="store_true", help="Install the daily 03:00 launchd agent")
    push_parser.add_argument("--list-revocations", action="store_true", help="List queued revocations needing review")
    push_parser.add_argument("--confirm-removed", action="store_true",
                             help="Acknowledge matching queued revocation(s) as removed remotely")
    push_parser.add_argument("--keep", "--keep-revoked", dest="keep_revoked", action="store_true",
                             help="Acknowledge matching queued revocation(s) while keeping existing remote copy")
    push_parser.add_argument("--all", action="store_true", help="Apply revocation resolution to all queued items")
    push_parser.set_defaults(func=cmd_push)

    from .opencode import add_parsers as add_opencode_parsers
    add_opencode_parsers(subparsers)

    from .timeline import add_parser as add_timeline_parser
    add_timeline_parser(subparsers)

    # install-codex-hooks command
    codex_parser = subparsers.add_parser(
        "install-codex-hooks", help="Add claude-note to ~/.codex/hooks.json (Codex CLI and ChatGPT app)"
    )
    codex_parser.add_argument("--hooks-file", default="~/.codex/hooks.json")
    codex_parser.set_defaults(func=cmd_install_codex_hooks)

    # install-claude-hooks command
    claude_hooks_parser = subparsers.add_parser(
        "install-claude-hooks", help="Add claude-note to Claude Code's ~/.claude/settings.json"
    )
    claude_hooks_parser.add_argument("--settings-file", default="~/.claude/settings.json")
    claude_hooks_parser.set_defaults(func=cmd_install_claude_hooks)

    # install-antigravity-hooks command
    agy_hooks_parser = subparsers.add_parser(
        "install-antigravity-hooks",
        help="Install claude-note plugin & hooks in ~/.gemini/config/plugins/claude-note",
    )
    agy_hooks_parser.add_argument("--plugin-dir", default="~/.gemini/config/plugins/claude-note")
    agy_hooks_parser.add_argument("--no-rules", action="store_true", help="Skip rules/AGENTS.md")
    agy_hooks_parser.add_argument("--no-skills", action="store_true", help="Skip skills/ingest/SKILL.md")
    agy_hooks_parser.set_defaults(func=cmd_install_antigravity_hooks)

    # remember command
    remember_parser = subparsers.add_parser(
        "remember", help="Write a typed lesson now and reindex, so the next prompt can recall it"
    )
    remember_parser.add_argument("text", nargs="+", help="The lesson ('-' reads stdin)")
    remember_parser.add_argument("--type", "-t", default="gotcha",
                                 choices=["gotcha", "pattern", "decision", "reference", "feedback", "project"])
    remember_parser.add_argument("--title", help="Note title (default: first clause of the text)")
    remember_parser.add_argument("--tags", help="Comma-separated tags")
    remember_parser.add_argument("--why", help="Why it matters")
    remember_parser.add_argument("--how", help="How to apply it")
    remember_parser.add_argument("--folder", help="Vault subfolder (default: vault root)")
    remember_parser.add_argument("--source", action="append", help="Optional derivation source path (repeatable)")
    remember_parser.add_argument("--no-index", action="store_true", help="Skip `qmd update`")
    remember_parser.set_defaults(func=_cmd_remember)

    # setup command
    setup_parser = subparsers.add_parser(
        "setup", help="Turn capture into a loop: index, recall + sentinel hooks, rules, hourly refresh"
    )
    setup_parser.add_argument("--dry-run", "-n", action="store_true", help="Show what would change")
    setup_parser.add_argument("--codex", action="store_true", help="Also wire Codex (hooks.json, AGENTS.md)")
    setup_parser.add_argument("--antigravity", action="store_true", help="Also wire Google Antigravity plugin & hooks")
    setup_parser.add_argument("--no-claude-memory", action="store_true",
                              help="Do not index Claude Code's per-project memory files")
    setup_parser.add_argument("--no-rules", action="store_true",
                              help="Do not add the recall rule to CLAUDE.md / AGENTS.md")
    setup_parser.add_argument("--no-schedule", action="store_true",
                              help="Do not install the hourly refresh job")
    setup_parser.add_argument("--add", action="append", metavar="DIR",
                              help="Also index this folder of Markdown (repeatable)")
    setup_parser.add_argument("--vault-name", default="notes", help="QMD collection name for the vault")
    setup_parser.add_argument("--claude-settings", default="~/.claude/settings.json")
    setup_parser.add_argument("--codex-hooks", default="~/.codex/hooks.json")
    setup_parser.add_argument("--antigravity-plugin", default="~/.gemini/config/plugins/claude-note")
    setup_parser.set_defaults(func=_cmd_setup)

    # Answered in entry.py before this parser (no config import); listed for --help.
    for name, text in (("recall", "Search prior knowledge the way the recall hook does"),
                       ("doctor", "Prove the knowledge loop works end to end"),
                       ("refresh", "Refresh the QMD index (text, then vectors) with a heartbeat"),
                       ("hook", "Hook handlers: `hook recall`, `hook sentinel`, `hook antigravity`"),
                       ("eval", "Measure recall: labelled runs, live signals, answer A/B, dashboard")):
        subparsers.add_parser(name, help=text, add_help=False)

    # ingest command
    ingest_parser = subparsers.add_parser(
        "ingest", help="Ingest external research (papers, docs) as lit-* notes"
    )
    ingest_parser.add_argument(
        "file", help="Document to ingest (.pdf, .docx, .md, .txt)"
    )
    ingest_parser.add_argument(
        "--title", "-t", help="Override title (default: filename)"
    )
    ingest_parser.add_argument(
        "--model", "-m", help="Override synthesis model"
    )
    ingest_parser.add_argument(
        "--dry-run", "-n", action="store_true",
        help="Extract knowledge but don't create notes"
    )
    ingest_parser.add_argument(
        "--internal", "-i", action="store_true",
        help="Internal mode: create int-* notes in internal/ (default: lit-* in literature/)"
    )
    ingest_parser.set_defaults(func=cmd_ingest)

    # dream command
    dream_parser = subparsers.add_parser(
        "dream", help="Distill notes/sessions into rolling _profile.md and _ledger.md"
    )
    dream_parser.add_argument("directory", help="Directory of Markdown notes/sessions to distill")
    dream_parser.add_argument("--llm", action="store_true", help="Use configured LLM backend to distill atomic facts & preferences")
    dream_parser.add_argument("--model", "-m", default="haiku", help="Model for --llm mode (default: haiku; auto-mapped on Codex/Gemini)")
    dream_parser.add_argument("--backend", choices=["auto", "claude", "codex", "gemini", "antigravity"], default=None,
                              help="LLM backend for --llm (default: auto / config.toml [synthesis].backend)")
    dream_parser.add_argument("--batch-size", type=int, default=8, help="Sessions per LLM batch (default: 8)")
    dream_parser.set_defaults(func=cmd_dream)

    args = parser.parse_args()

    if not args.command:
        parser.print_help()
        return 1

    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
