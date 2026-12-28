# Architecture — `vllm-aks-multi-model`

```mermaid
graph TB
    subgraph dev["Local Machine"]
        CLI["kubectl / curl / scripts"]
        TF["Terraform CLI\n(local state + az login session)"]
    end

    subgraph azure["Azure (target region with NCASv3_T4 quota)"]
        subgraph rg["Resource Group: rg-<cluster_name>"]
            subgraph aks["AKS Cluster (sku_tier = Free, SystemAssigned identity)"]
                subgraph sys_np["System Node Pool (Standard_D2s_v3, count 1)"]
                    COREDNS["CoreDNS"]
                    GPUCTL["GPU Operator Controller"]
                    NFD["NFD Master"]
                end

                subgraph gpu_np["GPU Node Pool (Standard_NC4as_T4_v3, Ubuntu 22.04 / containerd 1.7)\ngpu_driver = None | Taint: nvidia.com/gpu=present:NoSchedule"]
                    subgraph gpuop["Namespace: gpu-operator (Helm v26.3.2)"]
                        DRV["Driver DaemonSet"]
                        TK["Container Toolkit\nCONTAINERD_CONFIG=/etc/containerd/config.toml"]
                        DP["Device Plugin"]
                        DCGM["DCGM Exporter"]
                        GFD["GPU Feature Discovery"]
                    end

                    subgraph app["Namespace: default"]
                        SVC["Service: vllm (ClusterIP :8000)"]
                        POD["vLLM Pod (vllm/vllm-openai:v0.22.1)\nstrategy: Recreate | enableServiceLinks: false\nautomountServiceAccountToken: false | mem limit: 20Gi\noptional Secret: hf-token | optional PVC: hf-cache"]
                    end

                    GPU["NVIDIA T4 GPU\n15,360 MiB usable (SM 7.5)"]
                end
            end
        end

        MC["MC_rg-... (AKS-managed VNet, NSG, LB, VMSS)\nNot in Terraform state — do not hand-edit"]
        HF[("Hugging Face Hub\n(Model Overlay Weights)")]
    end

    TF -->|"aks.tf + gpu-operator.tf"| aks
    DRV --> TK --> DP --> GPU
    POD -->|"nodeSelector + toleration + limit 1 GPU"| GPU
    POD -->|"Download weights on boot"| HF
    SVC --> POD
    CLI -->|"kubectl apply -k k8s/overlays/<profile>"| POD
    CLI -->|"port-forward svc/vllm 8000:8000"| SVC
    aks -.->|"auto-creates"| MC
```

## Design Highlights

1. **Decoupled GPU driver stack:** `gpu_driver = "None"` on the AKS GPU node pool paired with `driver.enabled = true` on NVIDIA GPU Operator Helm chart `v26.3.2`.
2. **containerd compatibility pin:** GPU pool is pinned to `Ubuntu2204` (`containerd 1.7`) and sets `CONTAINERD_CONFIG=/etc/containerd/config.toml` so the toolkit avoids writing an incompatible drop-in config version on Ubuntu 24.04 (`containerd 2.3`).
3. **Safe single-GPU model switching:** The Deployment uses `strategy: Recreate` and an annotation (`vllm.aks/model-profile`) updated by each overlay so switching models always terminates the old pod and frees `nvidia.com/gpu: 1` before starting the new model.
4. **No secret friction for ungated models:** `HF_TOKEN` and `HUGGING_FACE_HUB_TOKEN` reference `secretKeyRef` `hf-token` with `optional: true`. Ungated models start cleanly with no secret created; gated models pick up the secret automatically once created.
5. **No `VLLM_PORT` collision:** `enableServiceLinks: false` prevents Kubernetes from injecting Docker-link env vars from the Service named `vllm`.
6. **Free control plane, destroy by default:** With `sku_tier = "Free"`, there is no expensive control plane to preserve when idle — `terraform destroy` drops cost to `$0/hr`.
