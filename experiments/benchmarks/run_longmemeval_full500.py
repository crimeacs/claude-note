"""Full Official 500/500 LongMemEval-S Hybrid Retrieval + E2E QA Benchmark for claude-note v2.5.0.

Pipeline:
1. Uses the embedded `lme-full500` QMD index (all 500 official LongMemEval-S questions,
   23,854 sessions isolated into per-question collections `q000..q499`).
2. Phase 1 (Hybrid Retrieval): Runs claude-note v2.5.0 (BM25-AND/OR + QMD Vector +
   Local Qwen3 Rerank + 2-hop entity-bridged recall + guarded recency tie-break)
   on all 500/500 questions. Checkpoints full retrieval results + exact R@1/R@4/R@5/R@8/R@10/MRR.
3. Phase 2 (E2E QA + Judge): Answers all 500/500 questions using `claude -p --model haiku`
   given ONLY the top-8 retrieved sessions in chronological order + `question_date`,
   and judges with `claude -p --model sonnet` using the official LongMemEval rubric.
   Checkpoints every completed question to JSONL for crash/resume safety.
4. Exports official LongMemEval hypothesis JSONL (`question_id`, `hypothesis`) plus
   full summary JSON.
"""
from __future__ import annotations

import concurrent.futures
import json
import os
import shutil
import statistics
import subprocess
import sys
import threading
import time
import urllib.request
from pathlib import Path

sys.path.insert(0, "/Users/anovosel/Documents/claude-note/src")
from claude_note import recall, setup_recall

SCRATCH = Path("/Users/anovosel/.gemini/antigravity/brain/d1fa53c5-1fae-4f91-9a66-ce10ad116158/scratch/benchmarks")
LME_PATH = SCRATCH / "longmemeval_s_cleaned.json"
CACHE_DIR = SCRATCH / "lme_cache" / "full500"
RET_CACHE_PATH = SCRATCH / "longmemeval_full500_retrieval.json"
E2E_CKPT_PATH = SCRATCH / "longmemeval_full500_e2e_ckpt.jsonl"
HYP_JSONL_PATH = SCRATCH / "longmemeval_full500_hypotheses.jsonl"
OUT_PATH = SCRATCH / "longmemeval_full500_e2e_results.json"


def wait_server(url: str, timeout: float = 120.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(f"{url}/health", timeout=2) as r:
                if r.status == 200:
                    return True
        except Exception:
            time.sleep(0.5)
    return False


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
            last_err = f"rc={res.returncode} stderr={res.stderr[:200]!r} stdout={res.stdout[:200]!r}"
        except Exception as exc:
            last_err = str(exc)
        time.sleep(min(60.0, 5.0 * (2 ** attempt)))
    raise RuntimeError(f"claude -p ({model}) failed after {retries} attempts: {last_err}")


def answer_prompt(question: str, question_date: str, sessions_text: str) -> str:
    return (
        "You are a helpful personal assistant answering a question based ONLY on the retrieved past conversation passages below.\n"
        "Guidelines:\n"
        "- Pay close attention to session dates: later sessions supersede earlier facts if something changed.\n"
        "- For counting/summing/multi-session questions, carefully scan EVERY session block below, list each matching item with its date/value, and compute the exact total or count.\n"
        "- For temporal questions, calculate elapsed days/weeks/months accurately from the Current Date.\n"
        "- For advice/recommendation questions, explicitly reference the user's specific past details, preferences, names, and history from the sessions.\n"
        "- If the retrieved sessions genuinely do not contain the information asked about, state clearly that you do not have that information.\n"
        "Be concise, direct, and factual.\n\n"
        f"Current Date: {question_date}\n\n"
        f"=== RETRIEVED EVIDENCE (CHRONOLOGICAL) ===\n{sessions_text}\n=== END EVIDENCE ===\n\n"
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


def summarize_retrieval(rows: list[dict]) -> dict:
    n = len(rows)
    if not n:
        return {}
    lat = sorted(r["retrieval_ms"] for r in rows)
    return {
        "n": n,
        "recall_at_1": round(sum(r["r1"] for r in rows) / n, 4),
        "recall_at_4": round(sum(r["r4"] for r in rows) / n, 4),
        "recall_at_5": round(sum(r["r5"] for r in rows) / n, 4),
        "recall_at_8": round(sum(r["r8"] for r in rows) / n, 4),
        "recall_at_10": round(sum(r["r10"] for r in rows) / n, 4),
        "all_answer_at_5": round(sum(r["all5"] for r in rows) / n, 4),
        "all_answer_at_8": round(sum(r["all8"] for r in rows) / n, 4),
        "all_answer_at_10": round(sum(r["all10"] for r in rows) / n, 4),
        "mrr": round(sum(r["rr"] for r in rows) / n, 4),
        "p50_ms": round(statistics.median(lat), 1),
        "p95_ms": round(lat[int(0.95 * (n - 1))], 1),
    }


def run_phase1_retrieval(data: list[dict]) -> tuple[list[dict], float]:
    if RET_CACHE_PATH.is_file():
        cached = json.loads(RET_CACHE_PATH.read_text(encoding="utf-8"))
        if len(cached.get("items", [])) == len(data):
            print(f"[Phase 1] Reusing cached 500/500 retrieval from {RET_CACHE_PATH}", flush=True)
            return cached["items"], float(cached.get("retrieval_s", 0.0))

    qmd = setup_recall.qmd_exe()
    sdk = setup_recall.qmd_sdk(qmd)
    node = shutil.which("node") or "/opt/homebrew/bin/node"

    cfg_dir = CACHE_DIR / "config"
    cache_dir = CACHE_DIR / "cache"
    idx = "lme-full500"
    db_path = cache_dir / "qmd" / f"{idx}.sqlite"
    yml_path = cfg_dir / "qmd" / f"{idx}.yml"
    assert db_path.exists() and yml_path.exists(), f"Missing index at {CACHE_DIR}"

    env = {**os.environ, "XDG_CONFIG_HOME": str(cfg_dir), "XDG_CACHE_HOME": str(cache_dir)}
    os.environ["XDG_CONFIG_HOME"] = str(cfg_dir)
    os.environ["XDG_CACHE_HOME"] = str(cache_dir)
    os.environ["CLAUDE_NOTE_RECALL_INDEX"] = idx
    os.environ["CLAUDE_NOTE_RECALL_LOG"] = "0"

    port = 18192
    server_script = Path("/Users/anovosel/Documents/claude-note/src/claude_note/recall_server.mjs")
    srv_env = {**env, "CLAUDE_NOTE_INDEX_ID": idx, "CLAUDE_NOTE_RECALL_STARTUP_MS": "120000"}
    server_proc = subprocess.Popen(
        [node, str(server_script), str(sdk), str(port), str(db_path), str(yml_path)],
        env=srv_env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
    )
    server_url = f"http://127.0.0.1:{port}"
    items: list[dict] = []
    t_ret_start = time.monotonic()
    try:
        if not wait_server(server_url, timeout=120.0):
            err = server_proc.stderr.read() if server_proc.stderr else ""
            raise RuntimeError(f"Recall server failed: {err}")
        print(f"[Phase 1] Warm recall server ready on {server_url}; retrieving all {len(data)} questions...", flush=True)

        for i, q in enumerate(data):
            coll = f"q{i:03d}"
            settings = recall.Settings(
                enabled=True,
                collections=[coll],
                memory_collections=[],
                inject=10,
                search_n=15,
                timeout=10.0,
                budget=12.0,
                min_prompt=3,
                index=idx,
                skip_paths=[],
                engine="server",
                server_url=server_url,
                vector=True,
                rerank=True,
                rerank_top=15,
                hops=2,
                recency_boost=0.06,
                log=False,
            )
            t0 = time.monotonic()
            res = recall.recall(q["question"], settings)
            ms = (time.monotonic() - t0) * 1000.0
            gold_files = {f"{sid}.md" for sid in q["answer_session_ids"]}
            ranked_files = [Path(h.path or h.uri).name for h in res.hits]
            hit_paths = [str(h.path) for h in res.hits[:8] if h.path and Path(h.path).is_file()]

            rr = 0.0
            for rank, fname in enumerate(ranked_files, 1):
                if fname in gold_files:
                    rr = 1.0 / rank
                    break

            items.append({
                "idx": i,
                "question_id": q["question_id"],
                "question_type": q["question_type"],
                "is_abstention": str(q["question_id"]).endswith("_abs"),
                "question": q["question"],
                "question_date": q["question_date"],
                "gold_answer": str(q["answer"]),
                "gold_files": sorted(gold_files),
                "retrieved_files": ranked_files[:10],
                "top8_paths": hit_paths,
                "r1": bool(gold_files & set(ranked_files[:1])),
                "r4": bool(gold_files & set(ranked_files[:4])),
                "r5": bool(gold_files & set(ranked_files[:5])),
                "r8": bool(gold_files & set(ranked_files[:8])),
                "r10": bool(gold_files & set(ranked_files[:10])),
                "all5": gold_files.issubset(set(ranked_files[:5])),
                "all8": gold_files.issubset(set(ranked_files[:8])),
                "all10": gold_files.issubset(set(ranked_files[:10])),
                "rr": rr,
                "retrieval_ms": round(ms, 1),
            })
            if (i + 1) % 50 == 0 or (i + 1) == len(data):
                s = summarize_retrieval(items)
                print(
                    f"  [Phase 1 {i+1}/{len(data)}] R@1={s['recall_at_1']:.4f} R@5={s['recall_at_5']:.4f} "
                    f"R@8={s['recall_at_8']:.4f} R@10={s['recall_at_10']:.4f} MRR={s['mrr']:.4f} p50={s['p50_ms']}ms",
                    flush=True,
                )
    finally:
        server_proc.terminate()
        try:
            server_proc.wait(timeout=5)
        except Exception:
            server_proc.kill()

    t_ret = time.monotonic() - t_ret_start
    by_type: dict[str, list[dict]] = {}
    for it in items:
        by_type.setdefault(it["question_type"], []).append(it)
    ret_payload = {
        "benchmark": "LongMemEval-S Official Full 500/500 Hybrid Retrieval",
        "retriever": "claude-note v2.5.0 (BM25-AND/OR + QMD Vector + Local Qwen3 Rerank + 2-hop + recency_boost=0.06)",
        "retrieval_s": round(t_ret, 2),
        "overall": summarize_retrieval(items),
        "by_type": {k: summarize_retrieval(v) for k, v in sorted(by_type.items())},
        "items": items,
    }
    RET_CACHE_PATH.write_text(json.dumps(ret_payload, indent=2), encoding="utf-8")
    print(f"[Phase 1] Saved retrieval summary to {RET_CACHE_PATH}: {json.dumps(ret_payload['overall'])}", flush=True)
    return items, t_ret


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


def main() -> None:
    data = json.loads(LME_PATH.read_text(encoding="utf-8"))
    print(f"Loaded {len(data)} official LongMemEval-S questions.", flush=True)

    items, t_ret = run_phase1_retrieval(data)

    # Load any existing E2E checkpoints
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
        print(f"[Phase 2] Resuming with {len(done_by_qid)}/{len(items)} already completed E2E items.", flush=True)

    todo = [it for it in items if it["question_id"] not in done_by_qid]
    lock = threading.Lock()

    def run_one(item: dict) -> dict:
        ctx = build_chronological_context(item["top8_paths"])
        ap = answer_prompt(item["question"], item["question_date"], ctx)
        hyp = call_claude(ap, model="haiku")
        jp = judge_prompt(
            item["question_type"],
            item["question"],
            item["gold_answer"],
            hyp,
            bool(item.get("is_abstention", False)),
        )
        verdict_raw = call_claude(jp, model="sonnet")
        correct = verdict_raw.strip().upper().startswith("YES")
        out = {k: v for k, v in item.items() if k != "top8_paths"}
        out["context_chars"] = len(ctx)
        out["hypothesis"] = hyp
        out["judge_raw"] = verdict_raw
        out["correct"] = correct
        return out

    t_qa_start = time.monotonic()
    if todo:
        print(f"[Phase 2] Running E2E Haiku answerer + Sonnet judge on {len(todo)} remaining questions...", flush=True)
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            futs = [pool.submit(run_one, it) for it in todo]
            for fut in concurrent.futures.as_completed(futs):
                row = fut.result()
                with lock:
                    done_by_qid[row["question_id"]] = row
                    with E2E_CKPT_PATH.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps(row) + "\n")
                    done_n = len(done_by_qid)
                    if done_n % 25 == 0 or done_n == len(items):
                        acc_so_far = sum(r["correct"] for r in done_by_qid.values()) / done_n
                        print(f"  [Phase 2 {done_n}/{len(items)}] E2E accuracy so far: {acc_so_far:.2%}", flush=True)
    t_qa = time.monotonic() - t_qa_start

    completed = [done_by_qid[it["question_id"]] for it in items]
    completed.sort(key=lambda r: r["idx"])

    def summarize_e2e(rows: list[dict]) -> dict:
        n = len(rows)
        return {
            "n": n,
            "e2e_accuracy": round(sum(r["correct"] for r in rows) / n, 4),
            "recall_at_1": round(sum(r["r1"] for r in rows) / n, 4),
            "recall_at_5": round(sum(r["r5"] for r in rows) / n, 4),
            "recall_at_8": round(sum(r["r8"] for r in rows) / n, 4),
            "recall_at_10": round(sum(r["r10"] for r in rows) / n, 4),
            "all_answer_at_8": round(sum(r["all8"] for r in rows) / n, 4),
            "mrr": round(sum(r["rr"] for r in rows) / n, 4),
            "median_context_chars": int(statistics.median(r["context_chars"] for r in rows)),
            "p50_retrieval_ms": round(statistics.median(r["retrieval_ms"] for r in rows), 1),
        }

    by_t: dict[str, list[dict]] = {}
    for r in completed:
        by_t.setdefault(r["question_type"], []).append(r)

    summary = {
        "benchmark": "LongMemEval-S Official Full 500/500 E2E QA",
        "retriever": "claude-note v2.5.0 (BM25-AND/OR + QMD Vector + Local Qwen3 Rerank + 2-hop + recency_boost=0.06, top-8 chronological)",
        "answerer": "claude-haiku (via claude -p)",
        "judge": "claude-sonnet (official LongMemEval rubric)",
        "retrieval_s": round(t_ret, 2),
        "qa_judge_s": round(t_qa, 2),
        "overall": summarize_e2e(completed),
        "by_type": {k: summarize_e2e(v) for k, v in sorted(by_t.items())},
        "items": completed,
    }
    OUT_PATH.write_text(json.dumps(summary, indent=2), encoding="utf-8")

    # Official LongMemEval hypothesis JSONL export
    with HYP_JSONL_PATH.open("w", encoding="utf-8") as fh:
        for r in completed:
            fh.write(json.dumps({"question_id": r["question_id"], "hypothesis": r["hypothesis"]}) + "\n")

    print("FINAL 500/500 E2E:", json.dumps(summary["overall"]), flush=True)
    print("BY TYPE:", json.dumps({k: v["e2e_accuracy"] for k, v in summary["by_type"].items()}), flush=True)
    print(f"Exported official hypotheses JSONL to {HYP_JSONL_PATH}", flush=True)


if __name__ == "__main__":
    main()
