# Model Profiles & T4 Tuning Guide

All overlays under `k8s/overlays/` target an **NVIDIA Tesla T4 (`Standard_NC4as_T4_v3`)**:
- **Measured VRAM (upstream reference cluster):** `15360 MiB` (~15.0 GiB usable)
- **Compute capability:** `7.5` (Turing)
- **Driver (upstream reference run):** `580.126.20`

## Why Every T4 Overlay Uses These Flags

| Flag | Value | Why (Hardware Limit) |
|---|---|---|
| `--quantization` | `awq` | Marlin kernels require **SM 8.0+**; T4 (SM 7.5) uses the standard AWQ GEMM kernel path. |
| `--dtype` | `float16` | Turing has **no native `bfloat16`** hardware support. |
| `--enforce-eager` | set | Skips CUDA graph capture to preserve KV-cache VRAM on a 15 GiB card. |
| `--gpu-memory-utilization` | `0.90`–`0.92` | Reserves 8–10% for CUDA context, fragmentation, and non-vLLM overhead. |
| `--max-model-len` | `4096` (or `8192` for 4B) | KV cache scales linearly with max context length. |
| `--max-num-seqs` | `8` (or `16` for 4B) | Caps concurrent sequences sharing the KV cache. |

## Measured Baseline Math (`qwen2.5-7b-awq` on T4)

Recorded in the reference [`shiqs90/vllm-serving-aks`](https://github.com/shiqs90/vllm-serving-aks) run (`vllm/vllm-openai:v0.22.1`, `--gpu-memory-utilization=0.90`, `--max-model-len=4096`, `--max-num-seqs=8`):

```text
15.00 GiB  total card (15360 MiB via nvidia-smi)
├── 13.29 GiB  vLLM budget (15.00 × 0.90)
│   ├── 5.97 GiB  weights + runtime overhead
│   └── 7.32 GiB  KV cache (137,072 tokens -> 33.46x max concurrency @ 4096 tokens)
└──  1.71 GiB  untouched headroom
```

`--max-num-seqs=8` is intentionally conservative; you can raise it and benchmark under load once live.

## Tuned T4 Model Matrix

> [!NOTE]
> Only `qwen2.5-7b-awq` has published live T4 benchmark numbers (from `shiqs90/vllm-serving-aks`). All other profiles use valid Hugging Face AWQ checkpoints tuned for T4 VRAM limits — record actual `nvidia-smi` and KV-cache log lines from `bash scripts/verify.sh` after running each one live.

| Overlay Folder | Model ID | Access | Status | Notes |
|---|---|---|---|---|
| `qwen2.5-7b-awq` | `Qwen/Qwen2.5-7B-Instruct-AWQ` | Ungated | **Verified upstream on T4** | Default; ~7.32 GiB KV cache on T4 |
| `qwen2.5-coder-7b-awq` | `Qwen/Qwen2.5-Coder-7B-Instruct-AWQ` | Ungated | Configured — verify live | Strong for code completion & refactoring |
| `qwen3-4b-awq` | `Qwen/Qwen3-4B-AWQ` | Ungated | Configured — verify live | Lighter weights -> `max-model-len=8192`, `max-num-seqs=16`; supports thinking/non-thinking modes |
| `qwen3-8b-awq` | `Qwen/Qwen3-8B-AWQ` | Ungated | Configured — verify live | Tight fit (`util=0.92`, ~1.2 GiB headroom); lower to `2048` / `4` / `0.90` if OOM under load |
| `mistral-7b-v0.3-awq` | `solidrust/Mistral-7B-Instruct-v0.3-AWQ` | Ungated | Configured — verify live | Community AWQ; keep default `--tokenizer-mode=auto` |
| `llama3.1-8b-awq` | `hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4` | **Gated** | Configured — verify live | Accept Meta license on HF Hub + create `hf-token` secret; sets `vllm.aks/hf-gated: "true"` |

### Qwen3 Thinking Mode Tip

Qwen3 models default to thinking mode (`<think>...</think>`). If a client wants concise non-thinking responses in `/v1/chat/completions`, pass:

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
