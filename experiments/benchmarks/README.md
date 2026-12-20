# Reproducing Public Memory Benchmarks

This directory contains the standalone evaluation scripts used to measure `claude-note` on full official **LongMemEval-S** (`500` questions, `23,854` sessions):

- [`run_longmemeval_full500.py`](run_longmemeval_full500.py) — Builds isolated per-question QMD collections, runs 100% local hybrid retrieval (`BM25-OR + local GGUF embeddings + reranker`, `96.8%` R@5 / `97.6%` R@8 / `0.9285` MRR, 0 LLM calls), and optionally evaluates E2E QA without Dream.
- [`run_longmemeval_full500_dream.py`](run_longmemeval_full500_dream.py) — Runs `claude-note dream` (`_profile.md` + `_ledger.md` + `dream_expand_sessions`) on top of the QMD retrieval index (`88.2%` E2E with Haiku, `95.2%` E2E with Sonnet).

## Dataset

Download `longmemeval_s_cleaned.json` from the official LongMemEval release (`xiaowu0162/longmemeval-cleaned` on Hugging Face) and pass its path via `--data` (or place it in the script's expected data path).

## Official Agent Memory Benchmark (AMB)

The official AMB runs (`locomo-fixed` `91.7%`, `longmemeval/s` `85.0%`, `precisionmembench` `0.98` mean recall) use the upstream AMB harness and our adapter PR: [`hindsightai/agent-memory-benchmark#124`](https://github.com/hindsightai/agent-memory-benchmark/pull/124).

```bash
OMB_ANSWER_LLM=gemini OMB_ANSWER_MODEL=gemini-2.5-flash \
OMB_JUDGE_LLM=gemini OMB_JUDGE_MODEL=gemini-3.1-flash-lite \
CLAUDE_NOTE_DREAM=1 CLAUDE_NOTE_DREAM_LLM=1 \
uv run amb run --dataset locomo-fixed --split locomo10 --memory claude-note --llm gemini
```
