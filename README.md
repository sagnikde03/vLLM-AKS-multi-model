# vLLM Multi-Model Serving on Azure AKS

Terraform + NVIDIA GPU Operator + Kustomize overlays to serve **swappable open-weight LLMs** through **vLLM**'s OpenAI-compatible API on an Azure AKS **NVIDIA T4 (`Standard_NC4as_T4_v3`)** node.

Modeled on [`shiqs90/vllm-serving-aks`](https://github.com/shiqs90/vllm-serving-aks) ([video walkthrough](https://www.youtube.com/watch?v=EyXzfnAxCdA)), adapted with:
- **Local Terraform state by default** (no HCP Terraform account required; commented migration blocks for `azurerm` and HCP included in [`terraform/versions.tf`](terraform/versions.tf))
- **Multi-model Kustomize overlays** (`k8s/overlays/*`) + opt-in **`hf-cache` PVC component** (`k8s/components/hf-cache`)
- **Gated model support** via an optional Kubernetes secret (`hf-token`) and structured `vllm.aks/hf-gated` annotation checked by `scripts/deploy-model.sh`
- **`strategy: Recreate` + rollout-aware verification** so switching models on a 1-GPU node never deadlocks or verifies the old pod
- **Offline validation suite & GitHub Actions CI** (`scripts/validate.sh`, `.github/workflows/validate.yml`)
- **Optional resource-group cost budget alert** in Terraform (`budget_amount`, `budget_contact_emails`, `budget_start_date`)

- **5/5 ungated models benchmarked on Tesla T4** ([results](benchmarks/results/t4_benchmark_results.md)) with a reproducible Colab/Kaggle notebook (`benchmarks/t4-vllm-benchmark.ipynb`)
- **Fixes a real `vllm v0.22.1` + T4 (`sm_75`) FlashInfer bug** via `--attention-backend=TRITON_ATTN` (see [docs/troubleshooting.md](docs/troubleshooting.md#10-flashinfer-batchprefillwithpagedkvcacherun-http-500-crash-on-t4-sm_75))

---

## Included Model Profiles

All profiles are tuned for **NVIDIA T4 (Turing SM 7.5, 15,360 MiB usable VRAM, `--dtype=float16`, `--quantization=awq`, `--enforce-eager`, `--attention-backend=TRITON_ATTN`)**:

| Profile | Hugging Face Model ID | Weights | KV Cache | Max Conc. (@ `max-len`) | Speed (Kaggle T4) | Status |
|---|---|---|---|---|---|---|
| `qwen2.5-7b-awq` | `Qwen/Qwen2.5-7B-Instruct-AWQ` | `5.29 GiB` | `7.32 GiB` | `33.46x` (@4096) | `21.1 tok/s` / `418ms` chat | Upstream AKS T4 + Kaggle T4 |
| `qwen2.5-coder-7b-awq` | `Qwen/Qwen2.5-Coder-7B-Instruct-AWQ` | `5.29 GiB` | `7.32 GiB` | `33.46x` (@4096) | `28.8 tok/s` / `455ms` chat | Kaggle T4 PASS (pending AKS) |
| `qwen3-4b-awq` | `Qwen/Qwen3-4B-AWQ` | `2.50 GiB` | `10.35 GiB` | `9.20x` (@8192) | `18.0 tok/s` / `477ms` chat | Kaggle T4 PASS (pending AKS) |
| `qwen3-8b-awq` | `Qwen/Qwen3-8B-AWQ` | `5.71 GiB` | `7.30 GiB` | `12.98x` (@4096) | `25.9 tok/s` / `423ms` chat | Kaggle T4 PASS (pending AKS) |
| `mistral-7b-v0.3-awq` | `solidrust/Mistral-7B-Instruct-v0.3-AWQ` | `3.89 GiB` | `8.78 GiB` | `17.56x` (@4096) | `29.3 tok/s` / `234ms` chat | Kaggle T4 PASS (pending AKS) |
| `llama3.1-8b-awq` | `hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4` | — | — | — (@4096) | — | **Gated** (`hf-token`) — pending |

Full comparison, KV-cache math, `awq_marlin` findings, Qwen3/Mistral notes, and guide for adding models: **[docs/models.md](docs/models.md)** and **[benchmarks/results/t4_benchmark_results.md](benchmarks/results/t4_benchmark_results.md)**.

---

## Project Layout

```text
vllm-aks-multi-model/
├── .github/workflows/
│   └── validate.yml             # CI: bash -n, Kustomize invariants, terraform fmt/validate
├── terraform/
│   ├── versions.tf              # Local state default (+ commented azurerm/HCP blocks)
│   ├── providers.tf             # azurerm (RP auto-reg disabled), kubernetes, helm
│   ├── variables.tf             # Region, cluster name, VM/disk sizes, optional budget
│   ├── terraform.tfvars.example # Starter config — copy to terraform.tfvars
│   ├── aks.tf                   # Resource group, AKS (Free tier), GPU pool (+ optional budget)
│   ├── gpu-operator.tf          # NVIDIA GPU Operator Helm chart (driver.enabled=true)
│   └── outputs.tf               # Cluster info, budget status, az aks get-credentials cmd
├── k8s/
│   ├── base/                    # Shared Deployment (Recreate, mem limit, enableServiceLinks: false) + Service
│   ├── components/hf-cache/     # Opt-in Kustomize Component: 50Gi managed-csi PVC for HF_HOME
│   ├── secrets/                 # hf-token.example.yaml (gitignored once copied)
│   └── overlays/                # One Kustomize overlay per model profile
├── scripts/
│   ├── validate.sh              # Offline checks (scripts, Kustomize invariants, Terraform)
│   ├── preflight.sh             # Tools, az login, quotas, SKU capacity, pricing, RP registration (--wait)
│   ├── deploy-model.sh          # List / dry-run / deploy / switch model overlay (--wait supported)
│   ├── verify.sh                # Rollout wait -> profile & GPU check -> completions + chat -> nvidia-smi
│   └── gpu-nodes-scaling.sh     # Scale GPU pool 0 <-> 1 (auto-reads RG/CLUSTER from TF state)
├── benchmarks/
│   ├── t4-vllm-benchmark.ipynb  # Colab/Kaggle T4 multi-model benchmark suite
│   └── results/
│       └── t4_benchmark_results.md # Measured 5-model T4 comparison table
└── docs/
    ├── architecture.md          # Cluster topology & key engineering decisions
    ├── models.md                # Model matrix, measured T4 baseline, hf-cache & adding overlays
    ├── setup.md                 # End-to-end setup, tool installation & teardown
    └── troubleshooting.md       # War stories & AKS/T4/vLLM failure modes
```

---

## Quick Start

1. **Validate locally (zero cost):**
   ```bash
   bash scripts/validate.sh
   ```
2. **Pre-flight & register providers** (see [docs/setup.md](docs/setup.md) to install `az`, `terraform`, `helm`):
   ```bash
   az login
   bash scripts/preflight.sh eastus --register-providers
   ```
3. **Provision AKS + GPU Operator (~10–15 min):**
   ```bash
   cd terraform
   cp terraform.tfvars.example terraform.tfvars   # set your approved region
   terraform init && terraform apply
   eval "$(terraform output -raw configure_kubectl)"
   cd ..
   ```
4. **Wait for GPU advertisement:**
   ```bash
   kubectl get nodes -o wide
   kubectl describe node -l workload=gpu | grep nvidia.com/gpu   # wait until: 1
   ```
5. **Deploy a model & verify:**
   ```bash
   bash scripts/deploy-model.sh list
   bash scripts/deploy-model.sh qwen2.5-7b-awq --wait
   bash scripts/verify.sh --expect-profile qwen2.5-7b-awq
   ```
6. **Switch to another model anytime:**
   ```bash
   bash scripts/deploy-model.sh qwen3-4b-awq --wait
   bash scripts/verify.sh --expect-profile qwen3-4b-awq
   ```
7. **Tear down when finished (always — GPU bills while active):**
   ```bash
   cd terraform && terraform destroy
   ```

---

## Key Gotchas Preserved from Reference Design

- **`gpu_driver = "None"` + `driver.enabled = true`** — GPU Operator owns the full NVIDIA stack (driver, container toolkit, device plugin, DCGM, GFD) decoupled from the AKS node image.
- **`os_sku = "Ubuntu2204"` + `CONTAINERD_CONFIG=/etc/containerd/config.toml`** — prevents the containerd 2.x drop-in config version mismatch that leaves GPU nodes `NotReady`.
- **`enableServiceLinks: false`** — stops Kubernetes from injecting `VLLM_PORT=tcp://<ip>:8000` (from the `vllm` Service), which crashes vLLM on boot.
- **`resource_provider_registrations = "none"`** — avoids 409 throttling during initial Terraform apply on fresh subscriptions.
- **`strategy: Recreate`** — ensures the old model pod releases `nvidia.com/gpu: 1` before the replacement pod schedules.
- **Full details & fixes:** [docs/troubleshooting.md](docs/troubleshooting.md).
