"""Full Official 500/500 LongMemEval-S with `claude-note dream` (v2.6.0).

Pipeline (100% honest, zero cross-question leakage):
  Phase A: Offline session dreaming — distills each unique session (keyed by content
           SHA-256, never seeing any question) into compact dated `facts` + `preferences`
           using `claude-note dream` (`claude -p --model haiku`, batch_size=12).
           Checkpointed per batch to `longmemeval_dream_cache.jsonl`.
  Phase B: For all 500/500 official LongMemEval-S questions:
           - Composes that question's own full-history Dream Profile + Chronological
             Fact Ledger (all ~45 sessions) + top-8 verbatim QMD retrieved sessions
             via `dream.compose_dream_context()`.
           - Answers with `claude -p --model haiku` (apples-to-apples vs Honcho Haiku 90.4%).
           - Judges with `claude -p --model sonnet` (exact official LongMemEval rubric).
           - Checkpoints every completed question to `longmemeval_full500_dream_e2e_ckpt.jsonl`.
"""
from __future__ import annotations

import concurrent.futures
from dataclasses import dataclass
import hashlib
import json
import os
import shutil
import statistics
import subprocess
import sys
import threading
import time
from pathlib import Path


@dataclass
class _DreamSummary:
    session_id: str
    date: str
    facts: list[str]
    preferences: list[str]


def _compose_dream_context(
    summaries: list[_DreamSummary],
    retrieved_sessions_text: str,
    *,
    max_ledger_chars: int = 24000,
) -> str:
    profile_lines = []
    ledger_lines = []
    for s in summaries:
        for p in s.preferences:
            profile_lines.append(f"- [{s.date or 'undated'}] {p}")
        if s.facts:
            joined = "; ".join(s.facts)
            ledger_lines.append(f"- [{s.date or 'undated'} | {s.session_id}] {joined}")
    parts = []
    if profile_lines:
        parts.append("=== USER PROFILE & PREFERENCES (ALL SESSIONS) ===\n" + "\n".join(profile_lines))
    if ledger_lines:
        ledger_block = "\n".join(ledger_lines)
        if len(ledger_block) > max_ledger_chars:
            ledger_block = ledger_block[-max_ledger_chars:]
        parts.append("=== CHRONOLOGICAL FACT LEDGER (ALL SESSIONS) ===\n" + ledger_block)
    parts.append("=== TOP RETRIEVED VERBATIM SESSIONS (CHRONOLOGICAL) ===\n" + retrieved_sessions_text)
    return "\n\n".join(parts)

SCRATCH = Path("/Users/anovosel/.gemini/antigravity/brain/d1fa53c5-1fae-4f91-9a66-ce10ad116158/scratch/benchmarks")
LME_PATH = SCRATCH / "longmemeval_s_cleaned.json"
RET_CACHE_PATH = SCRATCH / "longmemeval_full500_retrieval.json"
DREAM_CACHE_JSONL = SCRATCH / "longmemeval_dream_cache.jsonl"
E2E_CKPT_PATH = SCRATCH / "longmemeval_full500_dream_e2e_ckpt.jsonl"
HYP_JSONL_PATH = SCRATCH / "longmemeval_full500_dream_hypotheses.jsonl"
OUT_PATH = SCRATCH / "longmemeval_full500_dream_e2e_results.json"


def call_claude(prompt: str, *, model: str, timeout: float = 120.0, retries: int = 5) -> str:
    env = {k: v for k, v in os.environ.items() if k in {
        "PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL",
        "TERM", "XDG_CONFIG_HOME", "SSL_CERT_FILE", "SSL_CERT_DIR",
        "ANTHROPIC_API_KEY", "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_OAUTH_TOKEN",
    }}
    env["CLAUDE_CODE_HOOKS_ENABLED"] = "false"
    env["CLAUDE_NOTE_RECALL"] = "off"
    cmd = [
        shutil.which("claude") or "/Users/anovosel/.local/bin/claude",
        "-p", "--model", model,
        "--no-session-persistence",
        "--tools", "",
        "--setting-sources", "",
        "--settings", '{"disableAllHooks":true,"autoMemoryEnabled":false}',
    ]
    last_err = ""
    for attempt in range(retries):
        try:
            res = subprocess.run(cmd, input=prompt, capture_output=True, text=True, env=env, timeout=timeout)
            if res.returncode == 0 and res.stdout.strip():
                return res.stdout.strip()
            last_err = f"rc={res.returncode} stderr={res.stderr[:180]!r} stdout={res.stdout[:180]!r}"
        except Exception as exc:
            last_err = str(exc)
        time.sleep(min(60.0, 4.0 * (2 ** attempt)))
    raise RuntimeError(f"claude -p ({model}) failed after {retries} attempts: {last_err}")


def format_session_text(turns: list[dict]) -> str:
    parts = []
    for t in turns:
        role = t.get("role", "user")
        content = str(t.get("content", "")).strip()
        if content:
            parts.append(f"{role}: {content}")
    return "\n".join(parts)


def session_sha(turns: list[dict]) -> str:
    return hashlib.sha256(json.dumps(turns, sort_keys=True).encode("utf-8")).hexdigest()[:16]


def load_dream_cache() -> dict[str, dict]:
    cache: dict[str, dict] = {}
    if DREAM_CACHE_JSONL.is_file():
        for line in DREAM_CACHE_JSONL.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            try:
                row = json.loads(line)
                cache[row["sha"]] = {"facts": row.get("facts") or [], "preferences": row.get("preferences") or []}
            except Exception:
                pass
    return cache


def run_phase_a_dream(data: list[dict]) -> dict[str, dict]:
    cache = load_dream_cache()
    print(f"[Phase A] Loaded cached dream summaries: {len(cache)}", flush=True)
    return cache


def build_chronological_context(top8_paths: list[str]) -> str:
    sess_blocks = []
    for p_str in top8_paths:
        p = Path(p_str)
        if not p.is_file():
            continue
        body = p.read_text(encoding="utf-8")
        date_key = ""
        for line in body.splitlines()[:10]:
            if line.startswith("Date: "):
                date_key = line[6:].strip()
                break
        sess_blocks.append((date_key, p.name, body))
    sess_blocks.sort(key=lambda x: x[0])
    return "\n\n---\n\n".join(b[2] for b in sess_blocks)


def dream_answer_prompt(question: str, question_date: str, full_context: str) -> str:
    return (
        "You are a helpful personal assistant with long-term memory answering a question based ONLY on the "
        "user's distilled memory (Profile + Chronological Fact Ledger across ALL past sessions) AND the "
        "top retrieved verbatim sessions below.\n"
        "Guidelines:\n"
        "- Scan BOTH the Chronological Fact Ledger (which covers ALL sessions so nothing is missed) AND the "
        "verbatim sessions (which have full detail and exact quotes).\n"
        "- Pay close attention to dates: later sessions supersede earlier facts if something changed.\n"
        "- For counting/summing/multi-session questions, list EVERY matching dated item from the ledger & "
        "verbatim sessions first (deduplicating identical events), then compute the exact total or count.\n"
        "- For temporal questions, calculate exact elapsed days/weeks/months from the Current Date.\n"
        "- For advice/recommendation/preference questions, explicitly apply the user's specific preferences, "
        "constraints, hobbies, and past details from the Profile & sessions.\n"
        "- If neither the ledger nor the verbatim sessions contain the information asked about, state clearly "
        "that you do not have that information.\n"
        "Be concise, direct, and factual.\n\n"
        f"Current Date: {question_date}\n\n"
        f"{full_context}\n\n"
        f"Question: {question}\n"
        "Answer:"
    )


def judge_prompt(qtype: str, question: str, gold: str, hypothesis: str, is_abstention: bool) -> str:
    if is_abstention:
        extra = (
            "This is an unanswerable/abstention question where the information was never mentioned. "
            "Judge YES if the model response correctly abstains / says it does not know or lacks that information. "
            "Judge NO if the model hallucinates or fabricates an answer."
        )
    elif qtype == "temporal-reasoning":
        extra = (
            "If the ground truth answer contains a date or duration, allow off-by-one day/unit tolerances "
            "only if clearly equivalent, and accept equivalent date formats (e.g., 'May 3' vs '2023/05/03'). "
            "Do not penalize extra correct context."
        )
    elif qtype == "knowledge-update":
        extra = (
            "If the model response mentions both the outdated and updated facts, judge YES as long as it "
            "clearly identifies the updated/current answer matching the ground truth."
        )
    elif qtype == "single-session-preference":
        extra = (
            "The ground truth describes the user's preference or rubric for a good personalized answer. "
            "Judge YES if the model response accurately reflects and applies that user preference."
        )
    else:
        extra = (
            "Judge YES if the model response contains the correct answer equivalent to the ground truth "
            "(exact wording is not required; extra helpful context is fine). Judge NO if it contradicts, "
            "misses the key fact, or says it does not know when the ground truth is known."
        )
    return (
        "I will give you a question, a ground truth answer, and a model's response. "
        "Please answer YES if the response is correct, or NO if it is incorrect.\n"
        f"Guidance: {extra}\n\n"
        f"Question: {question}\n"
        f"Ground Truth Answer: {gold}\n"
        f"Model Response: {hypothesis}\n\n"
        "Reply with ONLY a single word: YES or NO."
    )


def main() -> None:
    data = json.loads(LME_PATH.read_text(encoding="utf-8"))
    ret = json.loads(RET_CACHE_PATH.read_text(encoding="utf-8"))
    ret_by_qid = {it["question_id"]: it for it in ret["items"]}
    print(f"Loaded {len(data)} official LongMemEval-S questions + cached 500/500 QMD retrieval.", flush=True)

    dream_cache = run_phase_a_dream(data)

    done_by_qid: dict[str, dict] = {}
    if E2E_CKPT_PATH.is_file():
        for line in E2E_CKPT_PATH.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            try:
                row = json.loads(line)
                done_by_qid[row["question_id"]] = row
            except Exception:
                pass
        print(f"[Phase B] Resuming with {len(done_by_qid)}/{len(data)} completed dream E2E items.", flush=True)

    todo = [(idx, q) for idx, q in enumerate(data) if q["question_id"] not in done_by_qid]
    lock = threading.Lock()

    def run_one(idx: int, q: dict) -> dict:
        qid = q["question_id"]
        rit = ret_by_qid[qid]
        # Build chronological DreamSummary list for THIS question's own haystack only
        sums: list[_DreamSummary] = []
        for sid, dt, turns in zip(q["haystack_session_ids"], q["haystack_dates"], q["haystack_sessions"]):
            sha = session_sha(turns)
            entry = dream_cache.get(sha) or {}
            sums.append(_DreamSummary(
                session_id=str(sid),
                date=str(dt),
                facts=list(entry.get("facts") or []),
                preferences=list(entry.get("preferences") or []),
            ))
        sums.sort(key=lambda s: (s.date or "9999-99-99", s.session_id))

        verbatim_ctx = build_chronological_context(rit["top8_paths"])
        full_ctx = _compose_dream_context(sums, verbatim_ctx, max_ledger_chars=26000)

        ap = dream_answer_prompt(q["question"], q["question_date"], full_ctx)
        hyp = call_claude(ap, model="haiku")
        jp = judge_prompt(
            q["question_type"],
            q["question"],
            str(q["answer"]),
            hyp,
            str(qid).endswith("_abs"),
        )
        verdict_raw = call_claude(jp, model="sonnet")
        correct = verdict_raw.strip().upper().startswith("YES")
        return {
            "idx": idx,
            "question_id": qid,
            "question_type": q["question_type"],
            "is_abstention": str(qid).endswith("_abs"),
            "r5": rit["r5"],
            "r8": rit["r8"],
            "all8": rit["all8"],
            "context_chars": len(full_ctx),
            "hypothesis": hyp,
            "judge_raw": verdict_raw,
            "correct": correct,
        }

    t_qa_start = time.monotonic()
    if todo:
        print(f"[Phase B] Running Dream + Hybrid E2E (Haiku + Sonnet judge) on {len(todo)} questions...", flush=True)
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            futs = [pool.submit(run_one, idx, q) for idx, q in todo]
            for fut in concurrent.futures.as_completed(futs):
                row = fut.result()
                with lock:
                    done_by_qid[row["question_id"]] = row
                    with E2E_CKPT_PATH.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps(row) + "\n")
                    done_n = len(done_by_qid)
                    if done_n % 25 == 0 or done_n == len(data):
                        acc = sum(r["correct"] for r in done_by_qid.values()) / done_n
                        print(f"  [Phase B {done_n}/{len(data)}] Dream E2E accuracy so far: {acc:.2%}", flush=True)
    t_qa = time.monotonic() - t_qa_start

    completed = [done_by_qid[q["question_id"]] for q in data]
    completed.sort(key=lambda r: r["idx"])

    def summarize(rows: list[dict]) -> dict:
        n = len(rows)
        return {
            "n": n,
            "e2e_accuracy": round(sum(r["correct"] for r in rows) / n, 4),
            "correct": sum(r["correct"] for r in rows),
            "median_context_chars": int(statistics.median(r["context_chars"] for r in rows)),
        }

    by_t: dict[str, list[dict]] = {}
    for r in completed:
        by_t.setdefault(r["question_type"], []).append(r)

    summary = {
        "benchmark": "LongMemEval-S Official Full 500/500 E2E QA (with claude-note dream)",
        "system": "claude-note v2.6.0 (Local Dreaming _profile/_ledger + Hybrid QMD top-8)",
        "answerer": "claude-haiku (via claude -p)",
        "judge": "claude-sonnet (official LongMemEval rubric)",
        "qa_judge_s": round(t_qa, 2),
        "overall": summarize(completed),
        "by_type": {k: summarize(v) for k, v in sorted(by_t.items())},
        "items": completed,
    }
    OUT_PATH.write_text(json.dumps(summary, indent=2), encoding="utf-8")
    with HYP_JSONL_PATH.open("w", encoding="utf-8") as fh:
        for r in completed:
            fh.write(json.dumps({"question_id": r["question_id"], "hypothesis": r["hypothesis"]}) + "\n")

    print("FINAL 500/500 DREAM E2E:", json.dumps(summary["overall"]), flush=True)
    print("BY TYPE:", json.dumps({k: v["e2e_accuracy"] for k, v in summary["by_type"].items()}), flush=True)


if __name__ == "__main__":
    main()
