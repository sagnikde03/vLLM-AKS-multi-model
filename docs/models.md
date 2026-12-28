# Model Profiles & T4 Tuning Guide

All overlays under `k8s/overlays/` target an **NVIDIA Tesla T4 (`Standard_NC4as_T4_v3`)**:
- **Measured VRAM:** `15360 MiB` (~15.0 GiB usable)
- **Compute capability:** `7.5` (Turing)

## Why Every T4 Overlay Uses These Flags

| Flag | Value | Why (Hardware Limit) |
|---|---|---|
| `--quantization` | `awq` | Standard AWQ GEMM path (matches upstream; note `awq_marlin` hint below). |
| `--dtype` | `float16` | Turing has **no native `bfloat16`** hardware support. |
| `--enforce-eager` | set | Skips CUDA graph capture to preserve KV-cache VRAM on a 15 GiB card. |
| `--attention-backend` | `TRITON_ATTN` | Bypasses the `vllm v0.22.1` FlashInfer `BatchPrefillWithPagedKVCacheRun` crash observed on the 2nd request on T4 (`sm_75`). |
| `--gpu-memory-utilization` | `0.90`–`0.92` | Reserves 8–10% for CUDA context, fragmentation, and non-vLLM overhead. |
| `--max-model-len` | `4096` (or `8192` for 4B) | KV cache scales linearly with max context length. |
| `--max-num-seqs` | `8` (or `16` for 4B) | Caps concurrent sequences sharing the KV cache. |

## Measured Baseline Math (`qwen2.5-7b-awq` on T4)

Recorded in both the reference [`shiqs90/vllm-serving-aks`](https://github.com/shiqs90/vllm-serving-aks) AKS run (`vllm/vllm-openai:v0.22.1`) and our independent **Kaggle Tesla T4** run (`vllm==0.22.1`):

```text
15.00 GiB  total card (15360 MiB via nvidia-smi)
├── 13.29 GiB  vLLM budget (15.00 × 0.90)
│   ├── 5.97 GiB  weights (5.29 GiB) + runtime overhead
│   └── 7.32 GiB  KV cache (137,072 tokens -> 33.46x max concurrency @ 4096 tokens)
└──  1.71 GiB  untouched headroom
```

> [!TIP]
> All 5 benchmarked models logged on `vllm v0.22.1` + T4 (`sm_75`): `Detected that the model can run with awq_marlin, however you specified quantization=awq explicitly, so forcing awq. Use quantization=awq_marlin for faster inference`. Keeping `--quantization=awq` is the safe, proven baseline; benchmark `awq_marlin` separately before switching defaults.

## Measured T4 Model Comparison (5/5 Ungated Passed)

Full environment details & takeaways: **[benchmarks/results/t4_benchmark_results.md](../benchmarks/results/t4_benchmark_results.md)**.
*(Note: Kaggle T4 verifies model loading, KV cache, and API endpoints on T4 — live AKS deployment still needs verification on an Azure cluster.)*

| Overlay Folder | Model ID | Config (`len`/`seqs`/`util`) | Weights | KV Cache | KV Tokens | Max Conc. | `/v1/completions` | `/v1/chat/completions` | Verification Status |
|---|---|---|---|---|---|---|---|---|---|
| `qwen2.5-7b-awq` | `Qwen/Qwen2.5-7B-Instruct-AWQ` | `4096/8/0.90` | `5.29 GiB` | `7.32 GiB` | `137,072` | `33.46x` | `21.1 tok/s` (`3026ms`) | PASS (`418ms`) | Verified upstream AKS T4 + Kaggle T4 |
| `qwen2.5-coder-7b-awq` | `Qwen/Qwen2.5-Coder-7B-Instruct-AWQ` | `4096/8/0.90` | `5.29 GiB` | `7.32 GiB` | `137,072` | `33.46x` | `28.8 tok/s` (`2048ms`) | PASS (`455ms`) | Verified on Kaggle T4 (pending AKS) |
| `qwen3-4b-awq` | `Qwen/Qwen3-4B-AWQ` | `8192/16/0.90` | `2.50 GiB` | `10.35 GiB` | `75,328` | `9.20x` | `18.0 tok/s` (`3556ms`) | PASS (`477ms`) | Verified on Kaggle T4 (pending AKS) |
| `qwen3-8b-awq` | `Qwen/Qwen3-8B-AWQ` | `4096/8/0.92` | `5.71 GiB` | `7.30 GiB` | `53,168` | `12.98x` | `25.9 tok/s` (`2474ms`) | PASS (`423ms`) | Verified on Kaggle T4 (pending AKS) |
| `mistral-7b-v0.3-awq` | `solidrust/Mistral-7B-Instruct-v0.3-AWQ` | `4096/8/0.90` | `3.89 GiB` | `8.78 GiB` | `71,936` | `17.56x` | `29.3 tok/s` (`2181ms`) | PASS (`234ms`) | Verified on Kaggle T4 (pending AKS) |
| `llama3.1-8b-awq` | `hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4` | `4096/8/0.90` | — | — | — | — | — | — | **Gated** — pending `HF_TOKEN` run |

### Choosing a Model Profile

- **Best concurrency & balanced general chat:** `qwen2.5-7b-awq` (`137,072` KV tokens, `33.46x` @ `4096`).
- **Best coding + high concurrency:** `qwen2.5-coder-7b-awq` (`137,072` KV tokens, `28.8 tok/s`).
- **Fastest throughput & lowest chat latency:** `mistral-7b-v0.3-awq` (`29.3 tok/s`, `234ms` chat, `8.78 GiB` KV cache).
- **Stronger reasoning (8B):** `qwen3-8b-awq` (`5.71 GiB` weights, `7.30 GiB` KV cache, `12.98x` @ `4096`).
- **Longest context (`8192`):** `qwen3-4b-awq` — note that Qwen3 uses more KV cache per token than Qwen2.5, so even with `10.35 GiB` of KV cache it fits **`9.20x`** concurrent requests at full `8192`-token context (`--max-num-seqs=16` is fine when prompts are shorter).

### Qwen3 Thinking Mode Tip

Qwen3 models default to thinking mode (`<think>...</think>`). For concise non-thinking replies in `/v1/chat/completions`, pass:

```json
"chat_template_kwargs": { "enable_thinking": false }
```

## Optional Persistent Weight Cache (`hf-cache`)

By default, weights download on every pod restart or model switch (zero persistent disk cost). To cache weights across restarts/switches, enable the opt-in Kustomize Component in an overlay's `kustomization.yaml`:

```yaml
components:
  - ../../components/hf-cache
```

This creates a `50Gi` `managed-csi` `ReadWriteOnce` PVC mounted at `/cache/huggingface` and sets `HF_HOME=/cache/huggingface`. Note that managed disks bill until deleted (or removed by `terraform destroy`).

## Adding Your Own Model Overlay

1. Create a new folder:
   ```bash
   mkdir -p k8s/overlays/my-model
   ```
2. Copy an existing `kustomization.yaml` (e.g. `k8s/overlays/qwen2.5-7b-awq/kustomization.yaml`) and update:
   - `value: my-model` on `/spec/template/metadata/annotations/vllm.aks~1model-profile`
   - `--model=<org/repo-name>`
   - Keep `--attention-backend=TRITON_ATTN`, `--dtype=float16`, `--enforce-eager`, and `--port=8000`
   - `--quantization=...` (omit for unquantized small FP16 models, or switch to `gptq` for GPTQ weights)
   - `--max-model-len` / `--max-num-seqs` to fit inside ~13.5 GiB (`weights + KV cache`)
   - If the model is gated on Hugging Face, also patch `/spec/template/metadata/annotations/vllm.aks~1hf-gated` to `"true"` so `scripts/deploy-model.sh` enforces the `hf-token` secret check.
3. Optional: add `--served-model-name=my-alias` if your client expects a fixed alias across model switches.
4. Validate locally (no cluster required):
   ```bash
   bash scripts/validate.sh
   bash scripts/deploy-model.sh my-model --dry-run
   ```
5. Deploy, wait for rollout, and verify:
   ```bash
   bash scripts/deploy-model.sh my-model --wait
   bash scripts/verify.sh --expect-profile my-model
   ```
