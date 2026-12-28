# Architecture — `vllm-aks-multi-model`

```mermaid
flowchart TB
    subgraph dev["Local Machine / CI"]
        CLI["kubectl / curl / scripts"]
        TF["Terraform CLI\n(local state + az login session)"]
    end

    subgraph azure["Azure (region with NCASv3_T4 quota)"]
        subgraph rg["Resource Group: rg-<cluster_name> (Terraform-managed)"]
            subgraph aks["AKS Cluster (sku_tier = Free, SystemAssigned identity)"]
                subgraph sys_np["System Node Pool (Standard_D2s_v3, count = 1)"]
                    COREDNS["CoreDNS"]
                    GPUCTL["GPU Operator Controller"]
                    NFD["NFD Master"]
                end

                subgraph gpu_np["GPU Node Pool (Standard_NC4as_T4_v3, Ubuntu 22.04 / containerd 1.7)\ngpu_driver = None · os_disk_size_gb = 128\nTaint: nvidia.com/gpu=present:NoSchedule · Label: workload=gpu"]
                    subgraph gpuop["Namespace: gpu-operator (Helm v26.3.2)"]
                        DRV["Driver DaemonSet"]
                        TK["Container Toolkit\nCONTAINERD_CONFIG=/etc/containerd/config.toml"]
                        DP["Device Plugin"]
                        DCGM["DCGM Exporter"]
                        GFD["GPU Feature Discovery"]
                    end

                    subgraph app["Namespace: default"]
                        SVC["Service: vllm (ClusterIP :8000)"]
                        POD["vLLM Pod (vllm/vllm-openai:v0.22.1)\nstrategy: Recreate · enableServiceLinks: false\nautomountServiceAccountToken: false · mem limit: 20Gi\n--attention-backend=TRITON_ATTN\noptional Secret: hf-token · optional PVC: hf-cache"]
                    end

                    GPU["NVIDIA Tesla T4\n15,360 MiB usable (SM 7.5)"]
                end
            end
        end

        MC["MC_rg-... (AKS-managed: VNet, NSG, LB, PIP, VMSS)\nNot in Terraform state — do not hand-edit"]
        HF[("Hugging Face Hub\n(Model Overlay Weights)")]
        NGC[("NVIDIA NGC\n(gpu-operator Helm chart)")]
    end

    TF -->|"aks.tf + gpu-operator.tf"| aks
    NGC -.->|"Helm chart"| gpuop
    DRV --> TK --> DP --> GPU
    POD -->|"nodeSelector + toleration + limit 1 GPU"| GPU
    POD -->|"Download weights on boot"| HF
    SVC --> POD
    CLI -->|"kubectl apply -k k8s/overlays/<profile>"| POD
    CLI -->|"port-forward svc/vllm 8000:8000"| SVC
    aks -.->|"auto-creates & reconciles"| MC
```

---

## Component Summary

| Layer | Component | Responsibility |
|---|---|---|
| **Provisioning** | Terraform (`>= 1.9, < 2.0`) | Resource group, AKS cluster, GPU node pool, GPU Operator release, optional cost budget |
| **Network** | AKS-managed VNet | Provisioned automatically in `MC_*` (not declared in Terraform) |
| **Orchestration** | AKS (`sku_tier = "Free"`) | Managed control plane (\$0/hr), system-assigned managed identity |
| **System Pool** | `Standard_D2s_v3` (count `1`) | CoreDNS, GPU Operator controller, NFD master (keeps overhead off the GPU node) |
| **GPU Pool** | `Standard_NC4as_T4_v3` (count `1`, `128Gi` OS disk) | Pinned to `Ubuntu2204` (`containerd 1.7`), `gpu_driver = "None"`, tainted for GPU workloads |
| **GPU Stack** | NVIDIA GPU Operator `v26.3.2` | Owns driver, container toolkit, device plugin, DCGM exporter, and GFD |
| **Serving Engine** | `vllm/vllm-openai:v0.22.1` | OpenAI-compatible HTTP API on `:8000`, PagedAttention + continuous batching |
| **Model Selection** | Kustomize `base/` + 6 `overlays/` | Swappable model profiles with `strategy: Recreate` and optional `hf-cache` PVC component |
| **Access** | ClusterIP + `kubectl port-forward` | Internal-only by default (no public LoadBalancer / Ingress exposure) |

---

## Request Lifecycle

1. Client sends `POST /v1/completions` or `POST /v1/chat/completions` to `svc/vllm:8000` (via `port-forward`).
2. vLLM tokenizes the prompt (using the model's chat template for `/v1/chat/completions`).
3. The scheduler inserts the request into a **continuous batch** (new requests join active decoding batches without waiting for the batch to drain).
4. Attention executes via **Triton (`TRITON_ATTN`)** over a **paged KV cache** (fixed-size blocks allocated on demand, avoiding per-sequence over-reservation and fragmentation).
5. Generated tokens are returned (or streamed) in OpenAI-compatible JSON format.

---

## Ownership Boundary (`MC_*` Resource Group)

AKS creates and reconciles a secondary `MC_<rg>_<cluster>_<region>` resource group containing the VNet, NSG, Load Balancer, Public IP, agentpool identity, and VM Scale Sets. Those resources are intentionally outside Terraform state. Do not hand-edit them — AKS reconciles manual changes away. For custom CIDRs, private clusters, or VNet peering, switch to a BYO VNet (`azurerm_virtual_network` + `vnet_subnet_id`).

---

## Design Tradeoffs

| Choice | Upside | Tradeoff |
|---|---|---|
| `gpu_driver = "None"` + `driver.enabled = true` | Driver lifecycle decoupled from AKS OS image; single versioned stack | Slower cold start (driver DaemonSet installs before GPU becomes schedulable) |
| `strategy: Recreate` on 1-GPU node | Guaranteed safe model switches without deadlock | Brief downtime during model swap (image already cached, weights download unless `hf-cache` enabled) |
| Local Terraform state default | Zero external backend setup (no HCP Terraform required) | Single-operator by default; migrate to commented `azurerm` backend for team use |
| `ClusterIP` + `port-forward` | Zero public attack surface and zero extra LB cost | Developer/local access only until Ingress + TLS + auth are added |
| Opt-in `hf-cache` PVC | Avoids re-downloading weights on restarts/switches | Adds persistent managed-disk billing when enabled |
| `--enforce-eager` + `--attention-backend=TRITON_ATTN` | Avoids CUDA graph VRAM overhead and T4 `sm_75` FlashInfer prefill crash | Slightly lower peak latency/throughput vs. graphed/Marlin paths |
