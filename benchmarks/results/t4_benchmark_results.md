# Kaggle Tesla T4 Multi-Model Benchmark Results

Measured with [t4-vllm-benchmark.ipynb](../t4-vllm-benchmark.ipynb) on **2026-12-28**.

## Environment

| Setting | Value |
|---|---|
| Platform | Kaggle Notebook (free tier, 1 GPU used) — **not AKS** |
| GPU | NVIDIA Tesla T4 (`compute_cap 7.5`, `15360 MiB` usable VRAM) |
| vLLM | `0.22.1` |
| Shared flags | `--quantization=awq --dtype=float16 --enforce-eager --attention-backend=TRITON_ATTN` |
| Kaggle env workaround | `VLLM_USE_FLASHINFER_SAMPLER=0` + `/tmp/cuda-stubs/libcuda.so` |
| `/v1/completions` test | Warmup + 1 measured request (`max_tokens=64`, `temperature=0`) |
| `/v1/chat/completions` test | 1 request (`max_tokens=64`, `temperature=0`; Qwen3 uses `enable_thinking: false`) |

## Measured Comparison Table (5/5 Ungated Models Passed)

| Profile | Model ID | Config (`len`/`seqs`/`util`) | Startup | Weights | Loaded VRAM | KV Cache | KV Tokens | Max Conc. (@ `max-model-len`) | `/v1/completions` | `/v1/chat/completions` | Notes |
|---|---|---|---|---|---|---|---|---|---|---|---|
| `qwen2.5-7b-awq` | `Qwen/Qwen2.5-7B-Instruct-AWQ` | `4096/8/0.90` | 85s | `5.29 GiB` | `13187 / 15360 MiB` | `7.32 GiB` | `137,072` | `33.46x` | PASS (`3026ms`, `21.1 tok/s`) | PASS (`418ms`) | `awq_marlin` hint |
| `qwen2.5-coder-7b-awq` | `Qwen/Qwen2.5-Coder-7B-Instruct-AWQ` | `4096/8/0.90` | 85s | `5.29 GiB` | `13187 / 15360 MiB` | `7.32 GiB` | `137,072` | `33.46x` | PASS (`2048ms`, `28.8 tok/s`) | PASS (`455ms`) | `awq_marlin` hint |
| `qwen3-4b-awq` | `Qwen/Qwen3-4B-AWQ` | `8192/16/0.90` | 100s | `2.50 GiB` | `13521 / 15360 MiB` | `10.35 GiB` | `75,328` | `9.20x` | PASS (`3556ms`, `18.0 tok/s`) | PASS (`477ms`) | `awq_marlin` hint |
| `qwen3-8b-awq` | `Qwen/Qwen3-8B-AWQ` | `4096/8/0.92` | 100s | `5.71 GiB` | `13547 / 15360 MiB` | `7.30 GiB` | `53,168` | `12.98x` | PASS (`2474ms`, `25.9 tok/s`) | PASS (`423ms`) | `awq_marlin` hint |
| `mistral-7b-v0.3-awq` | `solidrust/Mistral-7B-Instruct-v0.3-AWQ` | `4096/8/0.90` | 105s | `3.89 GiB` | `13205 / 15360 MiB` | `8.78 GiB` | `71,936` | `17.56x` | PASS (`2181ms`, `29.3 tok/s`) | PASS (`234ms`) | `awq_marlin` hint |
| `llama3.1-8b-awq` | `hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4` | `4096/8/0.90` | — | — | — | — | — | — | Not run | Not run | Gated — needs `HF_TOKEN` |

## Key Engineering Findings

1. **FlashInfer crashed on the 2nd prefill on T4 (`sm_75`).** With the default `FLASHINFER` attention backend, the 1st request returned `200 OK`, and the 2nd request crashed `EngineCore` inside `flashinfer/prefill.py` (`BatchPrefillWithPagedKVCacheRun`). Adding `--attention-backend=TRITON_ATTN` eliminated the crash across **all 5 models** (10/10 endpoint checks passed).
2. **Exact match with upstream AKS baseline.** `qwen2.5-7b-awq` reproduced `shiqs90/vllm-serving-aks`'s AKS T4 numbers to the decimal: `7.32 GiB` KV cache, `137,072` tokens, `33.46x` max concurrency.
3. **Largest KV cache != highest concurrency.** `qwen3-4b-awq` has the smallest weights (`2.50 GiB`) and largest KV cache (`10.35 GiB`), yet holds only `75,328` KV tokens (`9.20x` @ `8192` tokens) — less than Qwen2.5-7B (`137,072` tokens, `33.46x` @ `4096` tokens) because Qwen3 uses more KV cache per token than Qwen2.5 and doubles `max-model-len`. At full `8192`-token contexts, `--max-num-seqs=16` exceeds `9.20x` capacity.
4. **Fastest throughput & chat latency:** `mistral-7b-v0.3-awq` achieved `29.3 tok/s` completions and `234ms` chat latency with `8.78 GiB` KV cache (`3.89 GiB` weights).
5. **Best high-concurrency / balanced 7B:** `qwen2.5-7b-awq` and `qwen2.5-coder-7b-awq` both fit `137,072` KV tokens (`33.46x` @ `4096`).
6. **`qwen3-8b-awq` fits comfortably:** Weights took `5.71 GiB` (leaving `7.30 GiB` KV cache, `12.98x` @ `4096`, `25.9 tok/s`).
7. **Potential speedup to test next:** All 5 models logged `Detected that the model can run with awq_marlin, however you specified quantization=awq explicitly... Use quantization=awq_marlin for faster inference` on `vllm v0.22.1`.
