# Public Memory & Retrieval Benchmarks (`claude-note v2.7.4`)

Measured on **2026-12-18–20** against `claude-note v2.4.0–v2.7.4` on macOS Apple Silicon with QMD `2.8.3` (`recall_server.mjs`, local GGUF embeddings `embeddinggemma-300M-Q8_0` + local Qwen3 reranker, 100% local storage & retrieval, $0 memory SaaS). Optional `claude-note dream --llm` synthesis runs on your configured backend (`auto` | `claude` | `codex` | `gemini` / `antigravity`). Standalone LongMemEval reproduction scripts live in [`experiments/benchmarks/`](../experiments/benchmarks/). Every benchmark ran in an isolated temporary vault with zero cross-question leakage and no access to personal notes.

> **Methodology & Integrity Rules**
> - **Full official splits** (zero sampling) and **stratified samples** (fixed `seed=42`, equal questions per category) are reported in **separate tables** with exact denominators (`N`).
> - **Retrieval recall** (whether the ground-truth evidence reached the model) and **End-to-End QA** (LLM answerer + LLM-as-a-Judge) are never conflated.
> - **Failures and weaknesses are reported alongside wins** — including BEAM-100K's global summarization/event-ordering limits, LongMemEval-S's `multi-session` (`72.9%`) and `single-session-preference` (`60.0%`) gaps on Haiku, and LoCoMo's open-domain inference gap.

---

## 1. Full Official Splits (Zero Sampling)

| Benchmark | Official Split & Corpus | Mode | N | Primary Metric | Secondary Metrics | Latency (p50) |
|---|---|---|---:|---|---|---:|
| **LongMemEval-S Dream + Hybrid (Sonnet)** *(v2.6.1)* | Full 500q (standalone harness: `claude-note dream` + `dream_expand_sessions` top-12 → Sonnet + Sonnet official rubric) | Dream + Hybrid + Rerank | 500 | **95.2% E2E** *(476/500)* | `update` **100.0%** · `user` **98.6%** · `assistant` **96.4%** · `temporal` **96.2%** · `multi` **94.0%** · `pref` **73.3%** | 1,083 ms |
| **AMB `locomo-fixed` (Official Harness)** *(v2.7.1)* | Full 1,502q (`locomo10`, QMD + `dream --llm` → `gemini-2.5-flash` answer, `gemini-3.1-flash-lite` judge, [AMB PR #124](https://github.com/hindsightai/agent-memory-benchmark/pull/124)) | Dream + Hybrid + Rerank | 1,502 | **91.7% E2E** *(1,377/1,502)* | `+6.2` pts over AMB `hindsight-gemma4` (`85.5%`) | ~1,100 ms |
| **AMB `longmemeval/s` (Official Harness)** *(v2.7.1)* | Full 500q (QMD + `dream --llm` → `gemini-2.5-flash` answer, `gemini-3.1-flash-lite` judge, [AMB PR #124](https://github.com/hindsightai/agent-memory-benchmark/pull/124)) | Dream + Hybrid + Rerank | 500 | **85.0% E2E** *(425/500)* | `+11.0` pts over AMB `hybrid-search` (`74.0%`, Gemini 3.1 Pro); AMB `hindsight` Gemini 3.1 Pro is `94.6%` | ~7,500 ms |
| **LongMemEval-S Dream + Hybrid (Haiku)** *(v2.6.0)* | Full 500q (`claude-note dream` `_profile`/`_ledger` + top-8 chronological → Haiku + Sonnet official rubric) | Dream + Hybrid + Rerank | 500 | **88.2% E2E** *(441/500)* | `assistant` **100.0%** · `user` **95.7%** · `update` **92.3%** · `temporal` **89.5%** · `multi` **79.7%** · `pref` **70.0%** | 1,083 ms |
| **LongMemEval-S** *(v2.5.0)* | Full 500q (23,854 sessions, per-question collections, 0 LLM calls) | Hybrid + 2-hop + Rerank | 500 | **96.8% R@5** · **97.6% R@8** | R@1 `89.6%` · R@4 `96.4%` · All@8 `88.4%` · MRR `0.9285` | 1,083 ms |
| **LongMemEval-S E2E (No Dream)** *(v2.5.0)* | Full 500q (top-8 chronological sessions → Haiku + Sonnet official rubric) | Hybrid + 2-hop + Rerank | 500 | **85.4% E2E** *(427/500)* | `assistant` **100.0%** · `user` **95.7%** · `update` **94.9%** · `temporal` **86.5%** · `multi` `72.9%` · `pref` `60.0%` | 1,083 ms |
| **LongMemEval-S** | Full 500q (23,867 sessions) | Lexical BM25 (`AND`+`OR`) | 500 | **91.4% R@5** | R@1 `75.0%` · R@10 `92.4%` · MRR `0.821` | 129 ms |
| **BEIR `SciFact`** | Full test split (5,183 scientific abstracts) | Hybrid + Rerank | 300 | **0.7052 NDCG@10** | R@5 `78.8%` · R@10 `81.5%` · MRR@10 `0.680` | 1,125 ms |
| **BEIR `SciFact`** | Full test split (5,183 scientific abstracts) | Lexical BM25 (`AND`+`OR`) | 300 | 0.5517 NDCG@10 | R@5 `61.4%` · R@10 `64.9%` · MRR@10 `0.529` | 32 ms |
| **BEIR `NFCorpus`** | Full test split (3,633 medical docs) | Hybrid + Rerank | 323 | **0.3210 NDCG@10** | R@10 `15.1%` · MRR@10 `0.578` | 916 ms |
| **BEIR `NFCorpus`** | Full test split (3,633 medical docs) | Lexical BM25 (`AND`+`OR`) | 323 | 0.2649 NDCG@10 | R@10 `12.4%` · MRR@10 `0.479` | 19 ms |
| **MemoryAgentBench** | `factconsolidation_sh_6k` (Conflict) | Hybrid + 2-hop + Recency | 100 | **99.0% R@5** · **92.0% R@1** | R@10 `100.0%` · MRR `0.957` | 538 ms |
| **MemoryAgentBench** | `factconsolidation_sh_32k` (Conflict) | Hybrid + 2-hop + Recency | 100 | **100.0% R@5** · **94.0% R@1** | R@10 `100.0%` · MRR `0.970` | 983 ms |
| **MemoryAgentBench** | `factconsolidation_sh_64k` (Conflict) | Hybrid + 2-hop + Recency | 100 | **99.0% R@5** · **91.0% R@1** | R@10 `99.0%` · MRR `0.950` | 1,049 ms |
| **MemoryAgentBench** | `factconsolidation_sh_262k` (Conflict, 262K tok) | Hybrid + 2-hop + Recency | 100 | **97.0% R@5** · **86.0% R@1** | R@10 `97.0%` · MRR `0.910` | 1,156 ms |
| **MemoryAgentBench** | `ruler_qa1_197K` (Accurate Retrieval, 197K tok) | Hybrid + 2-hop | 100 | **95.0% R@5** | R@1 `74.0%` · R@10 `98.0%` · MRR `0.829` | 921 ms |
| **MemoryAgentBench** | `ruler_qa2_421K` (Multi-Hop, 421K tok) | Hybrid + 2-hop | 100 | **83.0% R@5** | R@1 `37.0%` · R@10 `85.0%` · MRR `0.556` | 1,196 ms |
| **LoCoMo** *(v2.3.0 baseline)* | Full non-adversarial (272 sessions, pre-BM25-OR) | Hybrid + Rerank | 1,536 | **85.1% R@5** | R@1 `65.0%` · R@10 `88.5%` · MRR `0.732` | 724 ms |
| **BEAM-100K** *(v2.5.0)* | Full 400q (20 × 100K-tok convs, 10 abilities) | Hybrid + 2-hop + Rolling `_timeline.md` | 400 | **49.8% E2E** *(strict binary YES/NO)* | `preference` **85.0%** · `instruction` **82.5%** · `abstention` **82.5%** · `knowledge_update` **70.0%** · `temporal` **55.0%** | 1,362 ms |
| **PrecisionMemBench** *(v2.5.0)* | Full `single-turn` (35 beliefs, 13 categories, AMB `retrieval` mode) | Hybrid + Rerank (via AMB adapter) | 77 | **0.98 Mean Recall** · `28/77` passes | Mean precision `0.41` · `source_id=182` exact ID resolution | 34s total |

### Full 500/500 LongMemEval-S Per-Category Breakdown (`claude-note v2.5.0`)

| Category | N | R@1 | R@5 | R@8 | MRR | E2E Accuracy *(Haiku + Sonnet judge)* |
|---|---:|---:|---:|---:|---:|---:|
| `single-session-assistant` | 56 | 94.6% | **100.0%** | **100.0%** | 0.9702 | **100.0%** *(56/56)* |
| `single-session-user` | 70 | 90.0% | **97.1%** | **97.1%** | 0.9321 | **95.7%** *(67/70)* |
| `knowledge-update` | 78 | 97.4% | **98.7%** | **98.7%** | 0.9808 | **94.9%** *(74/78)* |
| `temporal-reasoning` | 133 | 85.0% | **95.5%** | **97.0%** | 0.8955 | **86.5%** *(115/133)* |
| `multi-session` | 133 | 89.5% | **97.0%** | **97.7%** | 0.9298 | **72.9%** *(97/133)* |
| `single-session-preference` | 30 | 80.0% | **90.0%** | **93.3%** | 0.8472 | **60.0%** *(18/30)* |
| **Overall (Full Official Split)** | **500** | **89.6%** | **96.8%** | **97.6%** | **0.9285** | **85.4%** *(427/500)* |

**Context vs. Published Full-Split Baselines:**
- **LongMemEval-S Retrieval:** `claude-note v2.5.0` (**96.8% R@5 / 97.6% R@8 / 0.9285 MRR** across all 500 questions) beats MemPalace's published full-500q retrieval (`96.6%` R@5) and beats the top published BM25 lexical ceiling (`91.4%` R@5) by +5.4 points using 100% local models.
- **LongMemEval-S E2E QA:** `claude-note v2.5.0` (**85.4%** on all 500 questions with `claude-haiku` + `claude-sonnet` official rubric) beats full-context GPT-4o (`60.2%`), Zep (`71.2%`), and Mastra Observational Memory on GPT-4o (`84.2%`), while running retrieval 100% locally at $0 memory API cost.
- **BEIR `SciFact`:** `claude-note` (`0.7052` NDCG@10) beats published BM25 (`0.665`), Contriever (`0.677`), and OpenAI `text-embedding-3-small` (`0.678`).
- **BEIR `NFCorpus`:** `claude-note` (`0.3210` NDCG@10) matches standard BM25 (`0.325`) and Contriever (`0.328`).

### How `claude-note v2.6.0` Compares to Cloud & Local Memory Systems

| System | Infrastructure & Memory Cost | LongMemEval-S Retrieval (500q) | LongMemEval-S E2E (500q) | Coding-Agent Hooks & Sentinel |
|---|---|---:|---:|---|
| **`claude-note v2.6.1` (Dream + Sonnet)** | **Local Markdown + local QMD ($0 memory SaaS)** | **96.8% R@5 · 97.6% R@8** | **95.2%** *(476/500)* | **Claude Code, Codex, Antigravity, OpenCode** |
| **Mastra OM (GPT-5-mini)** | Paid cloud LLM observational memory | — | 94.9% | — |
| **Honcho (Gemini 3 Pro)** | Paid cloud API + background LLM dreaming | Not published | 92.6% | Chat memory API only |
| **Honcho (Haiku)** | Paid cloud API + background LLM dreaming | Not published | 90.4% | Chat memory API only |
| **`claude-note v2.6.0` (Dream + Haiku)** | **Local Markdown + local QMD ($0 memory SaaS)** | **96.8% R@5 · 97.6% R@8** | **88.2%** *(441/500)* | **Claude Code, Codex, Antigravity, OpenCode** |
| **Mastra OM (GPT-4o)** | Cloud LLM observational memory | — | 84.2% | — |
| **Zep (Graphiti)** | Cloud/self-hosted KG + LLM | — | 71.2% | — |
| **Full-Context GPT-4o** | Cloud LLM (115K+ tok/query) | — | 60.2% | — |
| **MemPalace** | Local vector store | 96.6% R@5 | — | — |

---

## 2. Stratified Sample Evaluations (`seed=42`, End-to-End QA & Ablations)

These runs evaluate End-to-End QA on stratified samples and are **not** official full-split leaderboard scores.

| Benchmark | Sample Design | Retrieval | End-to-End QA *(Haiku + Sonnet judge)* | Notes & Reference Baselines |
|---|---|---:|---:|---|
| **HotpotQA** | 100 hard QA (50 bridge + 50 comparison, shared 984-doc corpus) | **93.0% Both@10** · **85.0% Both@5** | **91.0%** *(91/100)* | Both supporting Wikipedia docs retrieved from 984-doc pool with `hops=2`. |
| **LoCoMo** | 100q stratified (25/cat × 4 cats, 272 sessions) | **96.0% R@8** *(single-hop & multi-hop)* | **81.8%** dataset-weighted *(70.0% equal-weight)* | `single-hop` **96%**, `temporal` 76%, `multi-hop` 56%, `open-domain` 52%. *(Raw Haiku baseline: 75.6%; Honcho full: 89.9%; Mem0 full: 92.5%).* |
| **BEAM-100K** *(v2.4.0 ablation, no timeline)* | 100q stratified (10/ability × 10 abilities) | Top-6 episodes (1,175 ms p50) | **45.0%** *(0.450)* | Superseded by full 400/400 `v2.5.0` run above (**49.8%** strict binary; +15 pts preference/temporal/contradiction, +12.5 pts instruction, +10 pts knowledge_update with `_timeline.md`). |

---

## 3. Honest Assessment: Where `claude-note` Wins vs. Where It Loses

- **Where `claude-note v2.5.0` wins:**
  - **Local precision retrieval at $0 API cost:** `96.8%` R@5 / `97.6%` R@8 on full 500/500 LongMemEval-S, `0.7052` NDCG@10 on full BEIR SciFact, `97–100%` R@5 & `86–94%` R@1 on MemoryAgentBench Conflict Resolution up to 262K tokens, and `91.0%` E2E on HotpotQA multi-hop.
  - **Single-session, update, and temporal E2E QA:** `100.0%` (`single-session-assistant`), `95.7%` (`single-session-user`), `94.9%` (`knowledge-update`), and `86.5%` (`temporal-reasoning`) on the full 500/500 LongMemEval-S split using Haiku.
  - **Coding-agent operational loop:** Turnkey hooks (`Claude Code`, `Codex`, `Antigravity`, `OpenCode V1`), failure sentinel (`do-not-retry` guardrails), plain Markdown/Obsidian ownership, and fail-closed egress — none of which are captured by chat-only benchmarks.
- **Where `claude-note v2.5.0` loses today (and why):**
  - **Multi-session aggregation & implicit preferences on small answerers (`LongMemEval-S`: `72.9%` multi-session, `60.0%` preference):** Even when retrieval reaches `97.7%` R@8 (multi-session) and `93.3%` R@8 (preference), Haiku sometimes misses items when counting across 4–6 sessions or under-personalizes implicit preference rubrics.
  - **Global whole-history summarization & event ordering (`BEAM-100K`):** Rolling `_timeline.md` lifted BEAM-100K to `49.8%` strict binary (`85%` preference, `82.5%` instruction/abstention, `70%` knowledge_update), but exact global ordering across 200+ events still trails cloud memory agents that run dedicated background synthesis LLMs.
  - **Open-domain inference on raw transcripts (`LoCoMo`: `52%`):** Raw chat retrieval without atomic fact distillation underperforms cloud memory agents that pre-synthesize user profiles.

---

## 4. Public Leaderboard & Registry Submissions

- **Agent Memory Benchmark (AMB):** Provider PR open at [hindsightai/agent-memory-benchmark#124](https://github.com/hindsightai/agent-memory-benchmark/pull/124) (`ClaudeNoteMemoryProvider`, 7/7 pytest passed, live `PrecisionMemBench` verified at `0.98` mean recall).
- **Awesome Agent Memory:** Listing PR open at [mnemoverse/awesome-agent-memory#145](https://github.com/mnemoverse/awesome-agent-memory/pull/145).
- **LongMemEval (`xiaowu0162/LongMemEval`):** Full 500/500 official split completed (`96.8%` R@5 / `97.6%` R@8, `85.4%` E2E QA) with official `question_id`/`hypothesis` JSONL exported. (`LongMemEval-V2` requires separate `web` + `enterprise` splits submitted via its [Google Form](https://forms.gle/rxUpiuRKDERqpqSi9)).
