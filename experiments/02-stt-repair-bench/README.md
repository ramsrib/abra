# Experiment 02 — STT, Live Repair & Shadow Teacher Benchmark

**Date:** 2026-12-14  
**Corpus:** 30 real accented-English developer dictation clips (384.3s total), scored against **21 verified failure checkpoints** where `parakeet-tdt-0.6b-v3` failed (e.g., `"we want temple"`→`"we own Temple"`, `"Would be really nude"`→`"What do we really need"`, `"clot session"`→`"Claude session"`, `"D platform"`→`"The platform"`, `"aux length"`→`"oxlint"`, `"T Max"`→`"tmux"`, `"Q tasks"`→`"queued tasks"`, `"contacts"`→`"context"`, `"working file"`→`"working fine"`, `"Protection"`→`"production"`, plus domain proper nouns).

## Key Conclusions

1. **Parakeet (v3 & v2) was the primary acoustic bottleneck.** On the exact same audio where Parakeet heard `"Would be really nude here with events"` and `"we want temple"`, newer models heard `"What do we really need here with events?"` and `"we own Temple"`.
2. **Local LLMs on an M2 MacBook Air (24 GB) are killed for live repair.** `Qwen3-1.7B-4bit` (`1015 ms`, `1.55 GB` peak, `4.8%`) and `Qwen2.5-3B-Instruct-4bit` (`1449 ms`, `2.21 GB` peak, `28.6%`) are too slow, add heavy RAM pressure, and hallucinate/truncate. Even `Qwen3-8B-4bit` on an M6 Mac mini (32 GB, `1263 ms`) only hit `52.4%`.
3. **`mlx-community/cohere-transcribe-2.0-8bit` wins for standalone local Mac STT:**
   - **M2 MacBook Air (24 GB):** **573 ms p50**, flat **2.46 GB RAM (2.61 GB peak)**, 0 truncations, native `clean` mode, and HF PEFT LoRA support for future personal voice fine-tuning.
   - **M6 Mac mini (32 GB):** **213 ms p50** (benchmark reference for faster Apple Silicon).
   - `parakeet-tdt-0.6b-v3` (`~1.2 GB` RAM) stays supported as a swappable low-RAM fallback.
   - `granite-speech-5.0-2b-mlx-4bit` hit a **6.95 GB Metal peak** on M2 Air (too heavy for laptops).
4. **Winning Live Repair Stack (persistent keep-alive HTTPS):**
   - **Primary:** `groq:qwen/qwen3.8-27b` (`~183–279 ms` p50, `reasoning_effort="none"`).
   - **Automatic fallback:** `gemini:gemini-3.5-flash-lite` (`~599–677 ms`, `thinkingLevel="minimal"`).
   - **Accuracy ceiling:** `cohere-transcribe-2.0-8bit` + `gemini-3.6-flash` (`21/21 = 100%`, `1,084 ms` repair). Note: Gemini 4 tiers (`hydrogen`/`carbon`/`argon`) reject `minimal` thinking (`low` only → 1.8–3.1s), making them too slow for live repair.
5. **Winning Async Shadow Teacher (0 ms live cost):**
   - `gemini-4-neon` (direct audio): **20/21 (95.2%)** without even seeing session context (`6.3s` async).
   - `gemini-3.8-flash` (direct audio): **19/21 (90.5%)** (`3.0s` async).

## Benchmark Tables

### A. Single-Model STT / Direct Audio (21 checkpoints)

| Model | Host | Score | p50 ms | p95 ms | RAM | Notes |
|---|---|---:|---:|---:|---:|---|
| `parakeet-tdt-0.6b-v3` (baseline) | M2 Air | 0/21 (0.0%) | 424 | 962 | ~1.2 GB | Swappable low-RAM fallback |
| `parakeet-tdt-0.6b-v2` | M2 Air | 3/21 (14.3%) | 354 | 807 | ~1.2 GB | Killed |
| `distil-whisper-large-v3` + prompt | M6 Mini | 3/21 (14.3%) | 322 | 737 | 1.44 GB | Killed |
| `Qwen3-ASR-1.7B-8bit` | M6 Mini | 7/21 (33.3%) | 520 | 1618 | 2.36 GB | `context` kwarg had no effect in `mlx-audio` |
| **`cohere-transcribe-2.0-8bit` (`clean`)** | **M2 Air** | 9/21 (42.9%) | **573** | **1584** | 2.46 GB (2.61 GB peak) | **Winner for standalone local Mac STT** |
| `cohere-transcribe-2.0-8bit` (`clean`) | M6 Mini | 9/21 (42.9%) | **213** | **519** | 2.46 GB | Faster Apple Silicon reference |
| `granite-speech-5.0-2b-mlx-4bit` + hw | M2 Air | 11/21 (52.4%) | 1307 | 3856 | 1.89 GB (**6.95 GB peak**) | Peak RAM too high for laptops |
| `granite-speech-5.0-2b-mlx-4bit` + hw | M6 Mini | 11/21 (52.4%) | 724 | 2191 | 1.89 GB | Native hotwords (up to 2,000 terms) |
| `whisper-large-v3-turbo` + prompt | M2 Air | 16/21 (76.2%) | 1061 | 1254 | 1.54 GB | Strong offline-only accuracy |
| `whisper-large-v3-turbo` + prompt | M6 Mini | 16/21 (76.2%) | 356 | 850 | 1.54 GB | Strong standalone local STT |
| `openai/gpt-4o-mini-transcribe` | Cloud | 15/21 (71.4%) | 665 | 1628 | 0 | Zero truncations |
| `openai/gpt-4o-transcribe` | Cloud | 18/21 (85.7%) | 800 | 1543 | 0 | **Truncated two 13–14s clips** (unsafe) |
| `elevenlabs/scribe_v1` | Cloud | 10/21 (47.6%) | 1052 | 1548 | 0 | No vocab biasing |
| `mistral/voxtral-mini-latest` | Cloud | 5/17 (29.4%) | 1462 | 2073 | 0 | Rate-limited, weaker on jargon |
| `gemini-3.5-flash-lite` (audio) | Cloud | 16/21 (76.2%) | 1310 | 2026 | 0 | Single-pass audio→clean |
| `gemini-3.8-flash` (audio) | Cloud | 19/21 (90.5%) | 2956 | 4127 | 0 | Strong async Shadow Teacher |
| **`gemini-4-neon` (audio)** | Cloud | **20/21 (95.2%)** | 6333 | 18698 | 0 | **Best async Shadow Teacher** |

### B. Live Repair LLMs (Tested on Parakeet v3 raw + Session Context)

| Model | Host | Score | p50 ms | p95 ms | RAM | Notes |
|---|---|---:|---:|---:|---:|---|
| `Qwen3-1.7B-4bit` | M2 Air | 1/21 (4.8%) | 1015 | 1528 | 1.55 GB | Hallucinated prompt examples; killed |
| `Qwen2.5-3B-Instruct-4bit` | M2 Air | 6/21 (28.6%) | 1449 | 2801 | 2.21 GB | Slow, truncates sentences; killed |
| `Qwen3-4B-4bit` | M6 Mini | 10/21 (47.6%) | 683 | 1826 | 2.83 GB | Safe, but much weaker than cloud |
| `Qwen3-8B-4bit` | M6 Mini | 11/21 (52.4%) | 1263 | 3322 | 4.96 GB | Too slow & still weaker than cloud |
| **`groq/qwen3.8-27b` (keep-alive)** | Cloud | **~80–95%** | **183–279** | 517 | 0 | **Fastest live repair** (paired with Gemini fallback) |
| **`gemini-3.5-flash-lite` (`minimal`)** | Cloud | **17/21 (81.0%)** | **641** | **812** | 0 | **Reliable fast fallback** |
| `claude-haiku-4.5` | Cloud | 17/21 (81.0%) | 952 | 1574 | 0 | Very clean, ~1.5× slower than Flash-Lite |
| `gemini-3.5-flash` (`minimal`) | Cloud | 19/21 (90.5%) | 1077 | 1765 | 0 | High text-repair accuracy |
| `openai/gpt-4.1-mini` | Cloud | 18/21 (85.7%) | 1308 | 2586 | 0 | Solid, slower |

*No text-only repair LLM on top of Parakeet v3 could recover `"we want temple"` → `"we own Temple"` or `"Would be really nude"` → `"What do we really need"` because Parakeet destroyed the acoustic signal.*

### C. End-to-End Live Combos (Local STT + Cloud Repair + Context)

| Pipeline | Score | STT p50 | Repair p50 | Total p50 | Laptop RAM |
|---|---:|---:|---:|---:|---:|
| **`cohere-transcribe-2.0` (M2 Air) + `groq:qwen3.8-27b`** | **~95%** | 573 ms | **~220 ms** | **~790 ms** | 2.46 GB |
| **`cohere-transcribe-2.0` (M2 Air) + `gemini-3.5-flash-lite`** | **20/21 (95.2%)** | 573 ms | 677 ms | **1250 ms** | 2.46 GB |
| `cohere-transcribe-2.0` (M2 Air) + `gemini-3.6-flash` | **21/21 (100.0%)** | 573 ms | 1084 ms | 1657 ms | 2.46 GB |
| `cohere-transcribe-2.0` (M2 Air) + `gemini-4-carbon` (`low`) | 21/21 (100.0%) | 573 ms | 1837 ms | 2410 ms | 2.46 GB |
| `cohere-transcribe-2.0` (M2 Air) + `gemini-4-hydrogen` (`low`) | 21/21 (100.0%) | 573 ms | 2273 ms | 2846 ms | 2.46 GB |
| `cohere-transcribe-2.0` (M2 Air) + `gemini-4-argon` (`low`) | 21/21 (100.0%) | 573 ms | 3087 ms | 3660 ms | 2.46 GB |
| `cohere-transcribe-2.0` (M6 Mini) + `gemini-3.5-flash-lite` | 20/21 (95.2%) | 213 ms | 677 ms | 890 ms | 0 MB |
| `cohere-transcribe-2.0` (M6 Mini) + `gemini-3.5-flash` | 21/21 (100.0%) | 213 ms | 1180 ms | 1393 ms | 0 MB |
