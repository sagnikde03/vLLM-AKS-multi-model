# Benchmarks

Reproducible Tesla T4 benchmark suite for validating model loading, VRAM footprint, KV-cache capacity, concurrency ceiling, and OpenAI-compatible endpoint responses without incurring Azure AKS costs.

## Contents

| Path | Description |
|---|---|
| [t4-vllm-benchmark.ipynb](t4-vllm-benchmark.ipynb) | Automated multi-model benchmark notebook for Google Colab / Kaggle T4 GPUs |
| [results/t4_benchmark_results.md](results/t4_benchmark_results.md) | Measured comparison table and findings for all 5 ungated profiles (2026-12-28) |

## Reproducing

1. Open `t4-vllm-benchmark.ipynb` on **Kaggle** (`Accelerator: GPU T4 x2`, **Internet: On**) or **Google Colab** (`Runtime -> T4 GPU`).
2. Leave `PROFILES_TO_RUN` as-is for the 5 ungated profiles (uncomment `llama3.1-8b-awq` only after accepting Meta's license on Hugging Face and adding secret `HF_TOKEN`).
3. Run all cells. The notebook automatically:
   - creates `/tmp/cuda-stubs/libcuda.so` if `/usr/local/cuda` is read-only or missing the linker stub,
   - sets `VLLM_USE_FLASHINFER_SAMPLER=0` and `--attention-backend=TRITON_ATTN`,
   - cleans Hugging Face cache directories between models to avoid disk exhaustion,
   - saves `t4_benchmark_results.md` and `t4_benchmark_results.json`.

> **Scope note:** These benchmarks verify vLLM engine behavior and model sizing on **Tesla T4 hardware**. AKS-specific layers (Terraform, GPU Operator, Kustomize switching, DCGM metrics) must still be verified on a live AKS cluster.
