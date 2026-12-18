# Public Memory & Retrieval Benchmarks (`claude-note v2.4.0`)

Measured on **2026-12-18** against `claude-note v2.4.0` (commit `2574669`) running 100% locally on macOS Apple Silicon with QMD `2.8.3` (`recall_server.mjs`, local GGUF embeddings + local reranker, zero cloud retrieval APIs, zero external vector databases). Every benchmark ran in an isolated temporary vault with no access to personal notes.

> **Methodology & Integrity Rules**
> - **Full official splits** (zero sampling) and **stratified samples** (fixed `seed=42`, equal questions per category) are reported in **separate tables** with exact denominators (`N`).
> - **Retrieval recall** (whether the ground-truth evidence reached the model) and **End-to-End QA** (LLM answerer + LLM-as-a-Judge) are never conflated.
> - **Failures and weaknesses are reported alongside wins** — including BEAM-100K's `0%` on whole-history summarization/event ordering and LoCoMo's open-domain inference gap.

---

## 1. Full Official Splits (Zero Sampling)

| Benchmark | Official Split & Corpus | Mode | N | Primary Metric | Secondary Metrics | Latency (p50) |
|---|---|---|---:|---|---|---:|
| **BEIR `SciFact`** | Full test split (5,183 scientific abstracts) | Hybrid + Rerank | 300 | **0.7052 NDCG@10** | R@5 `78.8%` · R@10 `81.5%` · MRR@10 `0.680` | 1,125 ms |
| **BEIR `SciFact`** | Full test split (5,183 scientific abstracts) | Lexical BM25 (`AND`+`OR`) | 300 | 0.5517 NDCG@10 | R@5 `61.4%` · R@10 `64.9%` · MRR@10 `0.529` | 32 ms |
| **BEIR `NFCorpus`** | Full test split (3,633 medical docs) | Hybrid + Rerank | 323 | **0.3210 NDCG@10** | R@10 `15.1%` · MRR@10 `0.578` | 916 ms |
| **BEIR `NFCorpus`** | Full test split (3,633 medical docs) | Lexical BM25 (`AND`+`OR`) | 323 | 0.2649 NDCG@10 | R@10 `12.4%` · MRR@10 `0.479` | 19 ms |
| **LongMemEval-S** | Full 500q (23,867 sessions) | Lexical BM25 (`AND`+`OR`) | 500 | **91.4% R@5** | R@1 `75.0%` · R@10 `92.4%` · MRR `0.821` | 129 ms |
| **MemoryAgentBench** | `factconsolidation_sh_6k` (Conflict) | Hybrid + 2-hop + Recency | 100 | **99.0% R@5** · **92.0% R@1** | R@10 `100.0%` · MRR `0.957` | 538 ms |
| **MemoryAgentBench** | `factconsolidation_sh_32k` (Conflict) | Hybrid + 2-hop + Recency | 100 | **100.0% R@5** · **94.0% R@1** | R@10 `100.0%` · MRR `0.970` | 983 ms |
| **MemoryAgentBench** | `factconsolidation_sh_64k` (Conflict) | Hybrid + 2-hop + Recency | 100 | **99.0% R@5** · **91.0% R@1** | R@10 `99.0%` · MRR `0.950` | 1,049 ms |
| **MemoryAgentBench** | `factconsolidation_sh_262k` (Conflict, 262K tok) | Hybrid + 2-hop + Recency | 100 | **97.0% R@5** · **86.0% R@1** | R@10 `97.0%` · MRR `0.910` | 1,156 ms |
| **MemoryAgentBench** | `ruler_qa1_197K` (Accurate Retrieval, 197K tok) | Hybrid + 2-hop | 100 | **95.0% R@5** | R@1 `74.0%` · R@10 `98.0%` · MRR `0.829` | 921 ms |
| **MemoryAgentBench** | `ruler_qa2_421K` (Multi-Hop, 421K tok) | Hybrid + 2-hop | 100 | **83.0% R@5** | R@1 `37.0%` · R@10 `85.0%` · MRR `0.556` | 1,196 ms |
| **LoCoMo** *(v2.3.0 baseline)* | Full non-adversarial (272 sessions, pre-BM25-OR) | Hybrid + Rerank | 1,536 | **85.1% R@5** | R@1 `65.0%` · R@10 `88.5%` · MRR `0.732` | 724 ms |
| **BEAM-100K** *(v2.5.0)* | Full 400q (20 × 100K-tok convs, 10 abilities) | Hybrid + 2-hop + Rolling `_timeline.md` | 400 | **49.8% E2E** *(strict binary YES/NO)* | `preference` **85.0%** · `instruction` **82.5%** · `abstention` **82.5%** · `knowledge_update` **70.0%** · `temporal` **55.0%** | 1,362 ms |

**Context vs. Published Full-Split Baselines:**
- **BEIR `SciFact`:** `claude-note v2.4.0` (`0.7052` NDCG@10) beats published BM25 (`0.665`), Contriever (`0.677`), and OpenAI `text-embedding-3-small` (`0.678`) using 100% local QMD models.
- **BEIR `NFCorpus`:** `claude-note v2.4.0` (`0.3210` NDCG@10) matches standard BM25 (`0.325`) and Contriever (`0.328`).
- **LongMemEval-S Lexical:** `claude-note v2.4.0` (`91.4%` R@5 across all 500 questions) matches the top published BM25 ceiling (`91.4%`).

---

## 2. Stratified Sample Evaluations (`seed=42`, End-to-End QA & Hybrid Ablations)

These runs evaluate End-to-End QA (retrieval → `claude -p --model haiku` answerer → `claude -p --model sonnet` LLM-as-a-Judge) on stratified samples. They are **not** official full-split leaderboard scores until executed on 100% of each test split.

| Benchmark | Sample Design | Retrieval | End-to-End QA *(Haiku + Sonnet judge)* | Notes & Reference Baselines |
|---|---|---:|---:|---|
| **LongMemEval-S** | 60q stratified (10/cat × 6 cats, 2,856 sessions) | **98.3% R@4/R@5** · **91.7% R@1** · **0.946 MRR** | **93.3%** *(56/60)* | `knowledge-update` 100%, `single-session-user` 100%, `single-session-assistant` 100%, `multi-session` 90%, `temporal-reasoning` 90%, `single-session-preference` 80%. *(Honcho full-500q: 90.4% Haiku / 92.6% Gemini 3 Pro; MemPalace full-500q retrieval: 96.6% R@5).* |
| **HotpotQA** | 100 hard QA (50 bridge + 50 comparison, shared 984-doc corpus) | **93.0% Both@10** · **85.0% Both@5** | **91.0%** *(91/100)* | Both supporting Wikipedia docs retrieved from 984-doc pool with `hops=2`. |
| **LoCoMo** | 100q stratified (25/cat × 4 cats, 272 sessions) | **96.0% R@8** *(single-hop & multi-hop)* | **81.8%** dataset-weighted *(70.0% equal-weight)* | `single-hop` **96%**, `temporal` 76%, `multi-hop` 56%, `open-domain` 52%. *(Raw Haiku baseline: 75.6%; Honcho full: 89.9%; Mem0 full: 92.5%).* |
| **BEAM-100K** *(v2.4.0 ablation, no timeline)* | 100q stratified (10/ability × 10 abilities) | Top-6 episodes (1,175 ms p50) | **45.0%** *(0.450)* | Superseded by full 400/400 `v2.5.0` run above (**49.8%** strict binary; +15 pts preference/temporal/contradiction, +12.5 pts instruction, +10 pts knowledge_update with `_timeline.md`). *(Honcho full uses partial-credit rubric: 0.630).* |

---

## 3. Honest Assessment: Where `claude-note` Wins vs. Where It Loses

- **Where `claude-note v2.4.0` wins:**
  - **Local precision retrieval at $0 API cost:** `0.7052` NDCG@10 on full BEIR SciFact, `91.4%` R@5 lexical / `98.3%` R@5 hybrid (60q) on LongMemEval-S, `97–100%` R@5 & `86–94%` R@1 on MemoryAgentBench Conflict Resolution up to 262K tokens, and `91.0%` E2E on HotpotQA multi-hop.
  - **Coding-agent operational loop:** Turnkey hooks (`Claude Code`, `Codex`, `Antigravity`, `OpenCode V1`), failure sentinel (`do-not-retry` guardrails), plain Markdown/Obsidian ownership, and fail-closed egress — none of which are captured by chat-only benchmarks.
- **Where `claude-note v2.4.0` loses today (and why):**
  - **Whole-history summarization & global event ordering (`BEAM-100K`: 0% on both):** Retrieving top-6 chunks out of 30 cannot summarize an entire 100K-token conversation. Solving this requires a rolling `summary.md` / `timeline.md` note per conversation/project (equivalent to Honcho's background dreaming).
  - **Open-domain inference on raw transcripts (`LoCoMo`: 52%):** Raw chat retrieval without atomic fact distillation or world-knowledge inference underperforms cloud memory agents that pre-synthesize user profiles.

---

## 4. Official Leaderboard Submission Requirements

Before submitting official scores to external leaderboards, the following full-split runs are required:
1. **Agent Memory Benchmark (AMB)** (`hindsightai/agent-memory-benchmark` / `lobu-ai/agent-memory-benchmark`): Implement a `claude-note` adapter PR under `src/adapters/` and run their neutral judge across full splits.
2. **LongMemEval (`xiaowu0162/LongMemEval` / `LongMemEval-V2`)**: Run Hybrid+Rerank + E2E QA across all **500/500** LongMemEval-S questions (not just the 60q stratified sample) and submit via the repository's official portal.
3. **BEIR (`SciFact` & `NFCorpus`)**: Already run on 100% of official test splits (`300/300` and `323/323`) with standard `NDCG@10` — ready to report as-is.
