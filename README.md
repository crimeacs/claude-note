<div align="center">

# Claude Note

**Your agents already solved this. Claude Note makes sure they remember.**

A local, multi-assistant memory loop for **Claude Code**, **Codex**, **Google Antigravity**, **OpenCode**, **Cursor**, **Claude**, and **ChatGPT** — backed by plain Markdown notes in your own Obsidian vault.

[![Release](https://img.shields.io/github/v/release/crimeacs/claude-note?color=2ea44f&label=release)](https://github.com/crimeacs/claude-note/releases/latest)
[![Python 3.11+](https://img.shields.io/badge/python-3.11%2B-3776ab)](pyproject.toml)
[![Zero Dependencies](https://img.shields.io/badge/runtime%20deps-stdlib%20only-0969da)](pyproject.toml)
[![LongMemEval-S 500q](https://img.shields.io/badge/LongMemEval--S%20500q-96.8%25%20R%405%20%7C%2095.2%25%20E2E-2ea44f)](docs/benchmarks.md)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

[Quick Install](#quick-install) · [How It Works](#how-the-memory-loop-works) · [Supported Assistants](#supported-assistants) · [Free Bonus: Meeting Recorder](#free-bonus-mac-meeting-recorder-personal-assistant) · [Benchmarks](docs/benchmarks.md) · [Docs](#documentation)

**Verified full-split benchmarks (local Markdown + 100% local QMD retrieval, $0 memory SaaS):** **96.8% R@5 / 97.6% R@8** local retrieval on LongMemEval-S (500q, 0 LLM calls) · **95.2% E2E (476/500)** with `claude-note dream` + Sonnet (standalone harness; [scripts](experiments/benchmarks/)) · **91.7% (1,377/1,502)** on official AMB `locomo-fixed` (`gemini-2.5-flash`) · **0.7052 NDCG@10** on BEIR SciFact · [Full report & caveats →](docs/benchmarks.md)

</div>

---

Every coding agent starts every session with amnesia. Claude Note captures what your sessions learn, distills it into typed Markdown notes (`gotcha`, `pattern`, `decision`, `reference`, `project`, `literature`), and surfaces the exact right notes **before** an agent acts — on every prompt, and again the moment a shell command fails.

![The same question with and without Claude Note recall: without it Claude Code says yes; with it the team's note comes back and the answer is no](docs/assets/claude-note-recall.gif)

*Two recorded runs of Claude Code 2.1.296: same model, same question, one with recall ([raw runs](docs/examples/recall-demo/runs/qmd-query-question.json)).*

> **Deep dive:** Read how we run this across a company of agents on a 15,000-note vault in **[Memory Engineering 101: our approach to building a company brain](https://getsweat.ai/blog/claude-note-recall/)**, or watch the walkthrough below.

[![Claude Note 2.0: recall before action](docs/assets/claude-note-2-poster.jpg)](docs/assets/claude-note-2.mp4)

[Watch the 2½-minute walkthrough](docs/assets/claude-note-2.mp4) · [Captions](docs/assets/claude-note-2.vtt) · [How it was filmed](docs/demo.md)

---

## Why Claude Note?

- **Local-first, plain Markdown, zero lock-in:** Your knowledge lives as ordinary `.md` files in your Obsidian vault. Pure Python 3.11+ standard library runtime — no SaaS backend, no vector database daemon to babysit.
- **Recall *before* action, not after:** Hooks inject a bounded, source-linked shortlist before the model responds, and the **Failure Sentinel** surfaces known fixes the instant a command exits non-zero (flagging auth, quota, and disk-full errors as *do not retry*).
- **Built for real 15,000+ note vaults:** Multi-rung BM25 + semantic vector search + local reranking via [QMD](https://github.com/tobi/qmd), bounded by strict wall-clock budgets so recall always fails open and never blocks a prompt.
- **Fail-closed provenance & egress policy:** Local capture and host recall work out of the box. External model synthesis and team staging require explicit per-source owner grants, preserve human edits around managed blocks, and redact secrets before anything leaves your laptop.

---

<a id="install"></a>

## Quick install

**Requirements:** Python 3.11+, [uv](https://docs.astral.sh/uv/), [QMD](https://github.com/tobi/qmd) for local search, and **any one** of [Claude Code](https://code.claude.com/docs/en/overview) (`claude`), [OpenAI Codex](https://developers.openai.com/codex/cli) (`codex`), or **Google Antigravity / Gemini** (`GEMINI_API_KEY` or `gemini` CLI) for synthesis (auto-detected via `backend = "auto"`).

```bash
git clone https://github.com/crimeacs/claude-note.git ~/src/claude-note
cd ~/src/claude-note

# 1. Install CLI + background worker + capture hooks
scripts/install-from-checkout.sh --non-interactive \
  --vault ~/Documents/notes --author you@example.com --claude-hooks --antigravity-hooks

# 2. Wire QMD collections, recall + sentinel hooks, agent rules, and hourly refresh
claude-note setup --codex --antigravity

# 3. Optional: also install the OpenCode V1 global plugin
claude-note install-opencode

# 4. Prove the entire loop works end to end
claude-note doctor
```

Or install directly from GitHub without a local checkout:

```bash
uv tool install https://github.com/crimeacs/claude-note.git
```

<details>
<summary><strong>What <code>claude-note setup</code> configures (idempotent, backs up every file)</strong></summary>

Run `claude-note setup --dry-run` first to preview every change:

1. **Registers QMD collections** for your vault and Claude Code's per-project memory files so one search spans both.
2. **Installs recall & sentinel hooks** (`UserPromptSubmit`, `PostToolUse`, `PostToolUseFailure`) for Claude Code, `--codex` for Codex, and `--antigravity` for Google Antigravity (`~/.gemini/config/plugins/claude-note/`).
3. **Adds a short *recall before action* rule** to `~/.claude/CLAUDE.md` and `~/.codex/AGENTS.md` so agents search deliberately when automatic lookup misses.
4. **Schedules hourly `claude-note refresh`** (text index, then vectors, with a lock, hard timeouts, and freshness proofs).

- **Codex note:** Codex runs new hooks only after you trust them — run `codex` once and accept the prompt.
- **Upgrades:** Upgrades retain the installed tool's external Python. Pass `--python 3.11` to `scripts/install-from-checkout.sh` or set `UV_PYTHON=3.11` to reselect ([installer policy](docs/developments.md#216--retain-the-installed-python-on-upgrades)).

</details>

---

## How the memory loop works

```mermaid
flowchart LR
    A["1. Capture<br/>Hooks &amp; importers"] --> B["2. Curate<br/>Typed Markdown notes"]
    B --> C["3. Index<br/>QMD BM25 + vectors"]
    C --> D["4. Recall &amp; Sentinel<br/>Before prompt &amp; on error"]
    D --> E["5. Act &amp; Remember<br/>Verify, fix, write back"]
    E --> B
```

| Stage | What happens | Command |
|---|---|---|
| **Capture** | Hooks queue every session asynchronously; a background worker extracts decisions, gotchas, and patterns into typed notes without blocking the agent. | automatic |
| **Recall** | Before the model sees a prompt, a hook searches your vault and injects a short, source-linked shortlist. Misses are announced explicitly, never silent. | automatic · `claude-note recall "…"` |
| **Sentinel** | When a shell command fails, the known fix for that error is surfaced before the agent retries. Auth, quota, and disk-full failures are flagged *do not retry*. | automatic |
| **Remember** | Write a durable lesson immediately and reindex so the very next prompt recalls it. Appends dated managed blocks instead of overwriting existing notes. | `claude-note remember` |
| **Ingest** | Turn PDFs, Word docs, Markdown, or text files into source-linked atomic notes (`literature/` or `internal/`). | `claude-note ingest <file>` |
| **Doctor** | Verifies configuration, freshness proofs, the warm recall server, isolated CLI hooks, and live hit-rate metrics separately. | `claude-note doctor` |

### What it looks like in practice

A real Claude Code session with recall installed. The agent was never told about the team's build rule — the hook surfaced the note, the agent opened it, and answered accurately:

```text
> We deploy our Next.js app to the 4 GB production server. Can I just run npm run build on the box?

  ⎿ claude-note recall (hook context, abbreviated):
    - Never run the production build on the 4 GB box (decision)  [notes/never-build-on-a-small-box.md]

● No. Your team's notes say `npm run build` runs out of memory on the 4 GB box and takes the live
  app down with it. Build on your laptop or in CI, ship the standalone output, and have the server
  just switch the symlink and restart.
```

Without recall, the same model answered *"You can, but…"*. Codex, with the same hook, answered *"No"* and linked the note. Both transcripts are in [docs/demo.md](docs/demo.md).

---

## Supported assistants

| Assistant | Auto Recall | Failure Sentinel | Session Capture | Setup |
|---|:---:|:---:|:---:|---|
| **Claude Code** | Yes | Yes | Hooks + recovery sweep | `claude-note setup` |
| **Codex CLI / Desktop** | Yes | Yes | Hooks + rollout sweep (skips subagents) | `claude-note setup --codex` |
| **Google Antigravity** | Yes | Yes | Managed plugin (`PreInvocation` / `PostToolUse` / `PostInvocation` / `Stop`) + native reader | `claude-note setup --antigravity` |
| **OpenCode V1** | Yes | Yes | Managed global plugin (idle/error & pre-compaction; skips child sessions) | `claude-note install-opencode` ([docs](docs/opencode.md)) |
| **Cursor** | — | — | Read-only local chat DB importer | `claude-note import` / worker sweep |
| **Claude Desktop / Web & ChatGPT** | — | — | Export `.zip` importer | `claude-note import <export.zip>` |

---

## Everyday use

```bash
# Search prior knowledge the same way the hook does
claude-note recall "gmail 403 after adding calendar scope"

# Write a typed lesson immediately (gotcha | pattern | decision | reference | feedback | project)
claude-note remember --type gotcha --tags oauth \
  "Adding a Google scope does not upgrade existing tokens: delete the token, re-consent with all scopes"

claude-note remember --type decision --why "the 4 GB box OOMs" \
  "Build on the laptop or CI, never on the production server"

# Ingest a research paper, RFC, or runbook into source-linked atomic notes
claude-note ingest paper.pdf
claude-note ingest runbook.md --internal --title "Service Runbook"

# Check system health, freshness proofs, and hook hit rate
claude-note doctor
claude-note recall --stats
claude-note status --json
```

Types matter: the sentinel prioritizes `gotcha` notes when a command fails, `remember` appends dated managed blocks when a title already exists, and recall displays the newest block first.

---

## Why recall actually finds things

Plain BM25 over a 15,000-note vault is fast (~0.3 s) but conjunctive: *"how should I organise obsidian note types and the graph view"* returns **zero hits**, while *"obsidian note types graph view"* returns seven. Claude Note's recall pipeline was engineered against those real-world failures:

- **Query distillation:** Strips stopwords, imperative verbs, file paths, URLs, and dates; splits hyphenated and underscored tokens (`task-backed`, `source_unchanged`, `config.toml`) that otherwise zero out BM25.
- **Multi-rung pooling + hybrid fusion:** Searches the full query alongside progressively narrower rungs (top 5, 3, and 2 discriminating terms), fuses with semantic vector search via the warm recall server, and reranks the exact delivered passage.
- **Signal over noise:** Skips raw session transcripts and inbox logs, reserves dedicated slots for short hand-written `agentmem` notes, and extracts specific error identifiers (`ENOSPC`, `invalid_grant`, `insufficientPermissions`) on command failures.
- **Explicit misses & hard deadlines:** Every miss announces the exact query tried so agents never confuse a broken hook with "nothing is known". Strict wall-clock budgets guarantee recall never stalls a prompt.

Full details: [docs/recall.md](docs/recall.md).

---

## Privacy, provenance & team sharing

- **Local by default (fail-closed):** Capture and host recall work immediately with no external calls. External model synthesis and shared staging require explicit per-source grants in `[egress]` ([egress reference](docs/configuration.md#source-egress-policy)).
- **Human edits protected:** Managed blocks own only their delimited section; conflicting edits are staged for review rather than overwriting your prose.
- **Crash-resilient opt-in controls:** `[egress]` supports opt-in `allow_missing` globs (for reboot-wiped scratch dirs), `opaque_binaries = true` (for images/checkpoints), and `allow_nul_padding = true` (for crashed mid-append JSONL lines) — all off by default.
- **Curated team push:** `claude-note push` stages eligible, secret-redacted knowledge notes (`pattern`, `gotcha`, `decision`, `reference`, `project`, `literature` — including `remember` notes when the vault is granted `staging`), skipping sessions, `private/` folders, and `share: false` notes. Review or resolve queued revocations anytime with:
  ```bash
  claude-note push revocations                                  # list queued revocations
  claude-note push revocations --confirm-removed --all          # clear after remote removal
  claude-note push revocations --keep <source...>               # keep existing remote copy
  ```

---

## Measure it

Recall is only valuable if it puts the *right* note in front of the agent. `claude-note eval` builds frozen dev/test probes from your own notes, scores every run against plain keyword search, tracks live hook hit rates, and renders a dashboard:

```bash
claude-note eval probes -n 80     # generate frozen probes from your notes (once)
claude-note eval run              # did recall inject the target note?
claude-note eval live             # real prompts: hit rate, latency, opened notes
claude-note eval answers -n 10    # blind A/B answer quality with vs. without recall
claude-note eval dashboard        # trends, failing probes, and next fixes
claude-note eval report --json    # machine-readable report for agents
```

See [docs/evals.md](docs/evals.md) and the opt-in [captured-experience learning loop study](experiments/learning_curve/README.md) ([public study results](docs/learning-loop-public-study-2026-10-30.md)).

### Public Memory & Retrieval Benchmarks (`v2.7.4`, Local Markdown + Local QMD Retrieval, $0 Memory SaaS)

Measured with `claude-note` + QMD `2.8.3` in isolated temporary vaults (100% local storage, embeddings, and retrieval; optional `claude-note dream --llm` synthesis runs on your existing Claude Code, Codex, or Antigravity/Gemini setup). Full methodology, ablations, and caveats: **[docs/benchmarks.md](docs/benchmarks.md)** · Reproduction scripts: **[experiments/benchmarks/](experiments/benchmarks/)**.

**Full Official Splits (zero sampling):**
| Benchmark | Official Split | Metric | `claude-note` | Reference Baselines |
|---|---|---|---:|---|
| **LongMemEval-S (Dream + Hybrid)** | Full 500q (standalone harness: `claude-note dream` + dream-expanded QMD top-12 → Sonnet, Sonnet judge) | **E2E Accuracy** | **95.2%** *(476/500)* | Reference: Mastra OM GPT-5-mini (`94.9%`), Hindsight Gemini 3.1 Pro (`94.6%`), Honcho Gemini 3 Pro (`92.6%`) |
| **AMB `locomo-fixed` (Official Harness)** | Full 1,502q (`locomo10`, QMD + `dream --llm` → `gemini-2.5-flash`, `gemini-3.1-flash-lite` judge) | **E2E Accuracy** | **91.7%** *(1,377/1,502)* | `+6.2` pts over AMB `hindsight-gemma4` (`85.5%`) ([AMB PR #124](https://github.com/hindsightai/agent-memory-benchmark/pull/124)) |
| **LongMemEval-S (Dream + Hybrid)** | Full 500q (standalone harness: `claude-note dream` + QMD top-8 → Haiku, Sonnet judge) | **E2E Accuracy** | **88.2%** *(441/500)* | Reference: Mastra GPT-4o `84.2%` · Zep `71.2%` · Full-Ctx GPT-4o `60.2%` (`+2.8` pts over no-dream `85.4%`) |
| **AMB `longmemeval/s` (Official Harness)** | Full 500q (QMD + `dream --llm` → `gemini-2.5-flash`, `gemini-3.1-flash-lite` judge) | **E2E Accuracy** | **85.0%** *(425/500)* | `+11.0` pts over AMB `hybrid-search` (`74.0%`, Gemini 3.1 Pro); AMB `hindsight` Gemini 3.1 Pro is `94.6%` ([AMB PR #124](https://github.com/hindsightai/agent-memory-benchmark/pull/124)) |
| **LongMemEval-S (Retrieval Only)** | Full 500q (23,854 sessions, 100% local QMD, 0 LLM calls) | **R@5** / **R@8** / **MRR** | **96.8%** / **97.6%** / **0.929** | MemPalace `96.6%` R@5 · Lexical BM25 ceiling `91.4%` |
| **BEIR `SciFact`** | Full test (300q, 5,183 docs, 100% local) | **NDCG@10** / R@10 | **0.7052** / **81.5%** | BM25 `0.665` · Contriever `0.677` · OpenAI-3-small `0.678` |
| **BEIR `NFCorpus`** | Full test (323q, 3,633 docs, 100% local) | **NDCG@10** / MRR@10 | **0.3210** / **0.5784** | BM25 `0.325` · Contriever `0.328` |
| **MemoryAgentBench** | Full Conflict (`6K–262K`, 400q, 100% local) | **R@5** / **R@1** | **97–100%** / **86–94%** | Long-context LLMs degrade sharply past 32K |
| **MemoryAgentBench** | Full Retrieval (`197K` / `421K` multi-hop, 200q) | **R@5** / R@10 | **95% / 83%** · **98% / 85%** | +10 to +21 pts from 2-hop entity bridging |
| **BEAM-100K** | Full 400q (20 × 100K-tok convs, rolling `_timeline.md`) | **E2E QA** *(strict binary)* | **49.8%** *(85% pref · 82.5% instr/abst · 70% update)* | Full 10-ability breakdown in [docs/benchmarks.md](docs/benchmarks.md) |
| **PrecisionMemBench** | Full `single-turn` (77q, AMB `retrieval` mode) | **Mean Recall** / Passes | **0.98** / `28/77` | Verified via [AMB PR #124](https://github.com/hindsightai/agent-memory-benchmark/pull/124) |

**Stratified Samples (`seed=42`, End-to-End QA with Haiku + Sonnet judge):**
- **HotpotQA Multi-Hop (100 hard QA, 984-doc pool):** **93.0% Both@10**, **91.0% E2E QA**.
- **LoCoMo (100q, 25/cat):** **96.0% single-hop E2E**, **81.8%** dataset-weighted E2E.

**Summary:** With `claude-note dream`, `claude-note` reaches **95.2% (476/500)** on full LongMemEval-S (Sonnet answer + Sonnet judge in our standalone harness; scripts in [experiments/benchmarks/](experiments/benchmarks/)) and **91.7% (1,377/1,502)** on official AMB `locomo-fixed` (`gemini-2.5-flash` answer, `gemini-3.1-flash-lite` judge) — while keeping 100% local Markdown ownership, 100% local QMD retrieval (**96.8% R@5 / 97.6% R@8**, 0 LLM calls), and **$0 memory SaaS cost**. Full breakdown and caveats in **[docs/benchmarks.md](docs/benchmarks.md)**.

---

## Free Bonus: Mac Meeting Recorder (`Personal Assistant`)

Companion repo: **[`crimeacs/personal-assistant`](https://github.com/crimeacs/personal-assistant)** — a free, MIT-licensed native macOS 15+ menu bar Swift app that records your meetings and turns every call into a searchable note inside your `claude-note` vault:

[![Personal Assistant: macOS meeting recorder and note-taker demo](https://raw.githubusercontent.com/crimeacs/personal-assistant/main/docs/assets/demo.gif)](https://crimeacs.github.io/personal-assistant/)

**[▶ Watch the 60-second narrated demo with audio & captions](https://crimeacs.github.io/personal-assistant/)** · [Captions](https://github.com/crimeacs/personal-assistant/blob/main/docs/assets/demo.vtt) · [Repository](https://github.com/crimeacs/personal-assistant)

- **Auto-records Google Meet, Zoom & Teams** (or manual `⇧⌘R`) using native `ScreenCaptureKit` — zero virtual audio driver required, separate mic + system audio tracks, crash-safe WAV recovery.
- **Live + diarized final transcription** via ElevenLabs Scribe v2 (echo-cancelled so your mic never duplicates the other side's voice).
- **Zero-API-key summaries via your Claude subscription:** runs `claude -p` to extract title, summary, decisions, action items, open questions, topics, and participants (auto-named from your Google Calendar via `gws`).
- **Native `claude-note` vault integration:** writes one `type: meeting` Markdown file per call to `~/Documents/claude-notes/meetings/` (never overwriting notes you edited), where QMD indexes it so Claude Code, Codex, Antigravity, and OpenCode recall your meetings automatically before acting.

```bash
git clone https://github.com/crimeacs/personal-assistant.git ~/src/personal-assistant
cd ~/src/personal-assistant
bash Install.sh                           # build, sign, install to /Applications, open
personal-assistant configure-elevenlabs   # or Settings › Transcription
personal-assistant check
```

---

## Configuration

`~/.config/claude-note/config.toml`:

```toml
vault_root = "/Users/you/Documents/notes"
author = "you@example.com"

[synthesis]
mode = "route"                    # log | inbox | route
backend = "auto"                  # auto | claude | codex | gemini | antigravity
# model = "gpt-5.2-codex"         # optional: override model (Claude aliases auto-map on Codex/Gemini)

[recall]
collections = []                  # empty = search every QMD collection
memory_collections = ["agentmem"] # reserved slots for short agent memories
inject = 4                        # max notes injected per prompt
timeout = 6                       # seconds per search (wall clock)
# rerank_command = "my-judge"     # optional external relevance judge

[sentinel]
enabled = true
# [[sentinel.rules]]
# match = "ECONNREFUSED 127.0.0.1:5432"
# advice = "Local Postgres is not running: `brew services start postgresql`."
```

Disable recall for a single shell with `CLAUDE_NOTE_RECALL=off`. Override the synthesis backend per-command with `--backend codex|claude|antigravity` or `CLAUDE_NOTE_BACKEND=codex`. On slow/GPU hosts, raise the warm recall server startup budget with `CLAUDE_NOTE_RECALL_STARTUP_MS=60000`. Full reference: [docs/configuration.md](docs/configuration.md).

---

## Operate & develop

```bash
claude-note status --json                              # health check (works pre-config)
claude-note doctor --json                              # configured / exercised / in-use probes
claude-note drain                                      # process queued sessions now
claude-note worker --capture-only                      # capture sessions without model calls
claude-note index-refresh reconcile --apply            # reconcile notes edited outside claude-note

# Run test suites from checkout
PYTHONPATH=src python3 -m unittest discover -s tests
node --test tests/*.test.mjs
```

---

## Documentation

| Guide | What it covers |
|---|---|
| [Getting started](docs/getting-started.md) | First install and verifying your first captured session |
| [Recall, sentinel & remember](docs/recall.md) | Multi-rung search, hybrid fusion, warm server, and sentinel rules |
| [OpenCode V1 integration](docs/opencode.md) | Plugin setup, capture lifecycle, and recovery |
| [Document ingestion](docs/document-ingestion.md) | Turning PDFs, DOCX, and Markdown into atomic vault notes |
| [Personal Assistant (Mac App)](https://github.com/crimeacs/personal-assistant) | Free companion macOS menu bar meeting recorder & note-taker |
| [Evals](docs/evals.md) & [Public Benchmarks](docs/benchmarks.md) | Measuring recall precision, live hit rate, and public benchmark results |
| [Commands](docs/commands.md) & [Configuration](docs/configuration.md) | Complete CLI and `config.toml` / `[egress]` reference |
| [Hooks](docs/hook-setup.md) & [Services](docs/service-setup.md) | Hook payloads, launchd/systemd units, and schedules |
| [Architecture](docs/architecture.md) & [Current system](docs/current-system.md) | Stages, trust boundaries, provenance, and freshness proofs |
| [Troubleshooting](docs/troubleshooting.md) & [Developments](docs/developments.md) | Diagnostics, recovery, and release history |

---

MIT licensed.
