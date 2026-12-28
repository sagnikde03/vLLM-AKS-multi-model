# vLLM Multi-Model Serving on Azure AKS

![Terraform](https://img.shields.io/badge/Terraform-%3E%3D1.9-7B42BC?logo=terraform&logoColor=white)
![Azure AKS](https://img.shields.io/badge/Azure-AKS-0078D4?logo=microsoftazure&logoColor=white)
![NVIDIA GPU Operator](https://img.shields.io/badge/NVIDIA-GPU%20Operator%20v26.3.2-76B900?logo=nvidia&logoColor=white)
![vLLM](https://img.shields.io/badge/vLLM-v0.22.1-0A0A0A)
![Kustomize](https://img.shields.io/badge/Kustomize-Base%20%2B%20Overlays-326CE5?logo=kubernetes&logoColor=white)

Production-shaped infrastructure to serve **swappable open-weight LLMs** behind **vLLM**'s OpenAI-compatible API (`/v1/completions`, `/v1/chat/completions`) on an Azure AKS **NVIDIA Tesla T4 (`Standard_NC4as_T4_v3`)** node using **Terraform**, the **NVIDIA GPU Operator**, and **Kustomize overlays**.

---

## Architecture

```mermaid
flowchart TB
    subgraph local["Local / CI"]
        TF["Terraform CLI (local state)"]
        KC["kubectl / scripts / CI"]
    end

    subgraph azure["Azure Resource Group: rg-<cluster_name>"]
        subgraph aks["AKS Cluster (sku_tier: Free, SystemAssigned identity)"]
            SYS["System Pool (Standard_D2s_v3, count=1)\nCoreDNS · GPU Operator Controller · NFD Master"]
            subgraph gpu["GPU Pool (Standard_NC4as_T4_v3, Ubuntu 22.04 / containerd 1.7)\ngpu_driver=None · Taint: nvidia.com/gpu=present:NoSchedule"]
                OP["NVIDIA GPU Operator (v26.3.2)\nDriver · Toolkit · Device Plugin · DCGM · GFD"]
                SVC["Service: vllm (ClusterIP :8000)"]
                POD["vLLM Pod (vllm/vllm-openai:v0.22.1)\nstrategy: Recreate · TRITON_ATTN · mem limit: 20Gi\noptional Secret: hf-token · optional PVC: hf-cache"]
                T4["Tesla T4 (15,360 MiB VRAM, SM 7.5)"]
            end
        end
    end

    HF[("Hugging Face Hub")]

    TF --> SYS
    TF --> gpu
    TF --> OP
    OP --> T4
    POD -->|"limits: nvidia.com/gpu=1"| T4
    POD -->|"downloads weights"| HF
    SVC --> POD
    KC -->|"apply -k k8s/overlays/<profile>"| POD
    KC -->|"port-forward svc/vllm 8000:8000"| SVC
```

Full component breakdown, AKS-managed `MC_*` ownership boundary, request lifecycle, and design tradeoffs: **[docs/architecture.md](docs/architecture.md)**.

---

## Key Engineering Decisions

| Decision | Choice | Why |
|---|---|---|
| **GPU driver lifecycle** | `gpu_driver = "None"` + `driver.enabled = true` | Decouples driver upgrades/pinning from the AKS OS image; one Helm-versioned stack (driver, toolkit, device plugin, DCGM, GFD). |
| **containerd compatibility** | `os_sku = "Ubuntu2204"` + `CONTAINERD_CONFIG=/etc/containerd/config.toml` | Avoids the containerd 2.3 drop-in config version mismatch that leaves GPU nodes `NotReady` (`containerd://unknown`). |
| **T4 attention stability** | `--attention-backend=TRITON_ATTN` | Fixes a `vllm v0.22.1` + FlashInfer `BatchPrefillWithPagedKVCacheRun` crash observed on the 2nd prefill on `sm_75` ([details](docs/troubleshooting.md#10-flashinfer-batchprefillwithpagedkvcacherun-http-500-crash-on-t4-sm_75)). |
| **Safe 1-GPU switching** | `strategy: Recreate` + `deploy-model.sh --wait` | Prevents `RollingUpdate` deadlock waiting for a second GPU, and `verify.sh` waits for rollout completion so it never tests a terminating pod. |
| **Service env collision** | `enableServiceLinks: false` | Prevents Kubernetes from injecting `VLLM_PORT=tcp://<ip>:8000` (from Service `vllm`), which crashes vLLM on startup. |
| **Host OOM & API hygiene** | `limits.memory: 20Gi`, `automountServiceAccountToken: false` | Protects kubelet and GPU Operator DaemonSets on the 28 GiB host; removes unused Kubernetes API credentials from the pod. |
| **Optional weight caching** | Kustomize Component `k8s/components/hf-cache` | Opt-in `50Gi` `managed-csi` PVC for `HF_HOME` — avoids persistent disk billing when disabled, speeds up restarts/switches when enabled. |
| **State & drift safety** | Local TF state default + `ignore_changes = [node_count]` | Zero HCP Terraform prerequisite; CLI scale-to-zero (`scripts/gpu-nodes-scaling.sh`) won't be silently reverted by `terraform apply`. |
| **Subscription throttling** | `resource_provider_registrations = "none"` | Avoids Azure `409` throttling on fresh subscriptions; `preflight.sh --register-providers` registers the 4 required RPs with `--wait`. |

---

## Measured T4 Benchmark Comparison

All 5 ungated profiles were benchmarked with [`benchmarks/t4-vllm-benchmark.ipynb`](benchmarks/t4-vllm-benchmark.ipynb) on a **Tesla T4 (`15,360 MiB`, SM 7.5)** running **`vllm==0.22.1`** with `--quantization=awq --dtype=float16 --enforce-eager --attention-backend=TRITON_ATTN`. Full methodology and environment details: **[benchmarks/results/t4_benchmark_results.md](benchmarks/results/t4_benchmark_results.md)**.

| Profile | Model ID | Config (`len`/`seqs`/`util`) | Startup | Weights | KV Cache | KV Tokens | Max Conc. (@ `max-len`) | `/v1/completions` | `/v1/chat/completions` | Best For |
|---|---|---|---|---|---|---|---|---|---|---|
| `qwen2.5-7b-awq` | `Qwen/Qwen2.5-7B-Instruct-AWQ` | `4096/8/0.90` | 85s | `5.29 GiB` | `7.32 GiB` | `137,072` | **`33.46x`** | `21.1 tok/s` (`3026ms`) | `418ms` | Balanced default & max concurrency |
| `qwen2.5-coder-7b-awq` | `Qwen/Qwen2.5-Coder-7B-Instruct-AWQ` | `4096/8/0.90` | 85s | `5.29 GiB` | `7.32 GiB` | `137,072` | **`33.46x`** | `28.8 tok/s` (`2048ms`) | `455ms` | Code generation & high concurrency |
| `qwen3-4b-awq` | `Qwen/Qwen3-4B-AWQ` | `8192/16/0.90` | 100s | **`2.50 GiB`** | **`10.35 GiB`** | `75,328` | `9.20x` | `18.0 tok/s` (`3556ms`) | `477ms` | Long context (`8192` tokens) |
| `qwen3-8b-awq` | `Qwen/Qwen3-8B-AWQ` | `4096/8/0.92` | 100s | `5.71 GiB` | `7.30 GiB` | `53,168` | `12.98x` | `25.9 tok/s` (`2474ms`) | `423ms` | Reasoning (8B) |
| `mistral-7b-v0.3-awq` | `solidrust/Mistral-7B-Instruct-v0.3-AWQ` | `4096/8/0.90` | 105s | `3.89 GiB` | `8.78 GiB` | `71,936` | `17.56x` | **`29.3 tok/s`** (`2181ms`) | **`234ms`** | Lowest latency & fastest throughput |
| `llama3.1-8b-awq` | `hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4` | `4096/8/0.90` | — | — | — | — | — | — | — | Gated (`hf-token`) — pending run |

**Notable findings:**
- `qwen2.5-7b-awq` reproduced the reference AKS T4 baseline **to the decimal**: `7.32 GiB` KV cache, `137,072` tokens, `33.46x` max concurrency.
- **Largest KV cache != highest concurrency:** `qwen3-4b-awq` reserves `10.35 GiB` for KV cache yet holds `9.20x` concurrency at full `8192`-token context (vs. `33.46x` on Qwen2.5-7B at `4096`) due to larger per-token KV cache overhead and doubled context length.
- All 5 models logged that `vllm v0.22.1` can use `awq_marlin` on this hardware for potentially higher throughput — tracked in the roadmap below.

Full tuning guide, Qwen3 thinking-mode notes, `hf-cache` usage, and instructions for adding overlays: **[docs/models.md](docs/models.md)**.

---

## Verification Status

| Layer | Status | Notes |
|---|---|---|
| Shell scripts (`bash -n`, `shellcheck`) | **Verified** | Zero warnings across all 5 scripts |
| Kustomize overlays & invariants | **Verified** | `base`, all 6 overlays, and `hf-cache` component pass `scripts/validate.sh` |
| Terraform format & provider lock | **Verified** | `terraform fmt -check` passes; `.terraform.lock.hcl` generated locally |
| GitHub Actions CI | **Configured** | `.github/workflows/validate.yml` runs `scripts/validate.sh` on push/PR |
| Model serving (5 ungated profiles) | **Verified (Kaggle T4)** | 10/10 endpoint checks pass (`/v1/completions` + `/v1/chat/completions`) |
| Live Azure AKS deployment | **Pending** | Not yet provisioned on an Azure subscription (see Cost & Lifecycle below) |
| Gated `llama3.1-8b-awq` | **Pending** | Overlay & `hf-token` guard validated; requires HF license + token for live test |

---

## Cost & Lifecycle Model

Reference Linux on-demand pricing (per upstream `australiacentral` measurements; run `scripts/preflight.sh <region>` for live rates in your region):

| State | Est. USD/hr | What's Running | Notes |
|---|---|---|---|
| **Active** | ~\$0.81 | `Standard_NC4as_T4_v3` (~\$0.684) + `Standard_D2s_v3` (~\$0.125) + Free control plane (\$0) | Focused 2h session ≈ \$1.60; 24 idle hrs ≈ \$19 |
| **GPU scaled to 0** | ~\$0.125 | System node only (`scripts/gpu-nodes-scaling.sh in`) | Useful only for short breaks (< ~4 hrs) |
| **Destroyed** | **\$0.00** | Nothing (`terraform destroy`) | Recommended default after every session |

- **Spot GPUs** can cut GPU cost by ~70% (~\$0.198/hr), but draw from a separate `Total Regional Low-priority vCPUs` quota pool that frequently defaults to `3` (while `Standard_NC4as_T4_v3` requires `4`). Check both pools in `scripts/preflight.sh`.
- **Budget guardrail:** Set `budget_amount`, `budget_contact_emails`, and `budget_start_date` in `terraform.tfvars` to provision an `azurerm_consumption_budget_resource_group` alert (80% actual / 100% forecasted).

---

## Quick Start

### Offline validation (zero Azure cost)
```bash
bash scripts/validate.sh
bash scripts/deploy-model.sh list
bash scripts/deploy-model.sh qwen2.5-7b-awq --dry-run
```

### Live Azure AKS deployment
Full tool installation and prerequisites: **[docs/setup.md](docs/setup.md)**.

```bash
# 1. Pre-flight check & register required resource providers
az login
bash scripts/preflight.sh eastus --register-providers

# 2. Provision AKS + NVIDIA GPU Operator (~10-15 min)
cd terraform
cp terraform.tfvars.example terraform.tfvars   # set your approved region
terraform init && terraform apply
eval "$(terraform output -raw configure_kubectl)"
cd ..

# 3. Wait until Kubernetes advertises the GPU
kubectl describe node -l workload=gpu | grep nvidia.com/gpu   # expect: 1

# 4. Deploy, wait for rollout, and verify
bash scripts/deploy-model.sh qwen2.5-7b-awq --wait
bash scripts/verify.sh --expect-profile qwen2.5-7b-awq

# 5. Switch models cleanly (strategy: Recreate)
bash scripts/deploy-model.sh mistral-7b-v0.3-awq --wait
bash scripts/verify.sh --expect-profile mistral-7b-v0.3-awq

# 6. Tear down when finished
cd terraform && terraform destroy
```

---

## Repository Structure

```text
vllm-aks-multi-model/
├── .github/
│   ├── workflows/validate.yml      # CI: shellcheck, Kustomize invariants, terraform fmt/validate
│   └── pull_request_template.md    # PR verification checklist
├── terraform/
│   ├── versions.tf                 # Local state default (+ commented azurerm/HCP blocks)
│   ├── providers.tf                # azurerm (no bulk RP auto-reg), cert-based k8s & helm
│   ├── variables.tf                # Region, cluster, VM/disk sizes, optional budget alert
│   ├── terraform.tfvars.example    # Starter configuration template
│   ├── aks.tf                      # RG, AKS (Free tier), GPU pool (+ optional budget)
│   ├── gpu-operator.tf             # Helm release: nvidia/gpu-operator (driver.enabled=true)
│   └── outputs.tf                  # Cluster metadata, budget status, kubectl command
├── k8s/
│   ├── base/                       # Shared Deployment (Recreate, TRITON_ATTN, mem limit) + Service
│   ├── components/hf-cache/        # Opt-in Kustomize Component: 50Gi managed-csi PVC
│   ├── secrets/                    # hf-token.example.yaml (real tokens gitignored)
│   └── overlays/                   # 6 model-specific Kustomize overlays
├── scripts/
│   ├── validate.sh                 # Offline checks (scripts, Kustomize invariants, Terraform)
│   ├── preflight.sh                # CLIs, az login, quotas, SKU capacity, pricing, RP reg
│   ├── deploy-model.sh             # list / --dry-run / apply / --wait + gated secret guard
│   ├── verify.sh                   # Rollout wait, profile/GPU check, completions, chat, nvidia-smi
│   └── gpu-nodes-scaling.sh        # Scale GPU pool 0 <-> 1 (auto-reads TF outputs)
├── benchmarks/
│   ├── README.md                   # Reproducing T4 benchmarks on Colab/Kaggle
│   ├── t4-vllm-benchmark.ipynb     # Automated multi-model benchmark notebook
│   └── results/
│       └── t4_benchmark_results.md # Measured 5-model Tesla T4 results & takeaways
└── docs/
    ├── architecture.md             # Topology, ownership boundary, request flow, tradeoffs
    ├── models.md                   # Tuning guide, matrix, hf-cache & adding new overlays
    ├── setup.md                    # Prerequisites, end-to-end setup & teardown
    └── troubleshooting.md          # 11 documented AKS / T4 / vLLM failure modes & fixes
```

---

## Documentation

| Document | Contents |
|---|---|
| [docs/architecture.md](docs/architecture.md) | Cluster topology, `MC_*` ownership boundary, request path, design tradeoffs |
| [docs/models.md](docs/models.md) | T4 flags, measured comparison, Qwen3/Mistral notes, `hf-cache`, adding overlays |
| [docs/setup.md](docs/setup.md) | Tool installation, pre-flight, provisioning, gated secrets, teardown |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Root causes and fixes for 11 real AKS/T4/vLLM failure modes |
| [benchmarks/results/t4_benchmark_results.md](benchmarks/results/t4_benchmark_results.md) | Full measured 5-model Kaggle T4 benchmark report |

---

## Roadmap

- Execute end-to-end verification on a live AKS cluster and record AKS `nvidia-smi` / DCGM telemetry per overlay.
- Benchmark `--quantization=awq_marlin` vs. `--quantization=awq` on `vllm v0.22.1` + Tesla T4 (`sm_75`).
- Benchmark gated `llama3.1-8b-awq` with `HF_TOKEN`.
- Add concurrent load-testing metrics (TTFT, p95/p99 latency, aggregate throughput).
- Add optional external exposure (Ingress / Gateway API + TLS + authentication).

---

## Acknowledgments

Adapted from [`shiqs90/vllm-serving-aks`](https://github.com/shiqs90/vllm-serving-aks) ([video walkthrough](https://www.youtube.com/watch?v=EyXzfnAxCdA)), which established the core AKS + `gpu_driver = "None"` + `Ubuntu2204` / `containerd 1.7` + `enableServiceLinks: false` design and reference `qwen2.5-7b-awq` T4 baseline.
