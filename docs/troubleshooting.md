# Troubleshooting & Operational Lessons

Key failure modes encountered on Azure AKS + NVIDIA T4 + vLLM (many documented in [`shiqs90/vllm-serving-aks`](https://github.com/shiqs90/vllm-serving-aks)) and how this repository prevents them.

---

## 1. `VLLM_PORT ... appears to be a URI` (`CrashLoopBackOff`)

- **Cause:** Kubernetes defaults `enableServiceLinks` to `true`, injecting legacy Docker-link env vars for every Service in the namespace. A Service named `vllm` injects `VLLM_PORT=tcp://10.0.x.x:8000`, which vLLM reads as its own listen port and crashes.
- **Fix in this repo:** `enableServiceLinks: false` in [vllm-deployment.yaml](../k8s/base/vllm-deployment.yaml) (enforced by `scripts/validate.sh`).
- **Quick check:** `kubectl exec deploy/vllm -- env | grep VLLM_`

## 2. GPU node stuck `NotReady` with `containerd://unknown`

- **Cause:** AKS's default Ubuntu 24.04 node image ships **containerd 2.3** (root config version 2). The NVIDIA GPU Operator toolkit writes a drop-in config with a higher version (`drop-in config version 4 higher than root config version 2`), so containerd refuses to start.
- **Fix in this repo (both layers):**
  1. `os_sku = "Ubuntu2204"` (containerd 1.7) in [aks.tf](../terraform/aks.tf)
  2. `CONTAINERD_CONFIG=/etc/containerd/config.toml` in [gpu-operator.tf](../terraform/gpu-operator.tf)
- **Quick check:** `kubectl get nodes -o wide` — confirm the GPU node reports `Ubuntu 22.04` and `containerd://1.7.x`.

## 3. Spot GPU blocked even after GPU quota is approved

- **Cause:** Spot/Low-priority VMs draw from a **separate quota pool** (`Total Regional Low-priority vCPUs`), which defaults to `3` on many subscriptions while `Standard_NC4as_T4_v3` needs `4`.
- **Fix:** Check both `NCASv3_T4` and `lowPriorityCores` with `bash scripts/preflight.sh <region>`. Request a low-priority vCPU quota increase before switching the pool to Spot.

## 4. `409` throttling on fresh subscription during `terraform apply`

- **Cause:** The `azurerm` provider tries to bulk-register dozens of resource providers by default.
- **Fix in this repo:** `resource_provider_registrations = "none"` in [providers.tf](../terraform/providers.tf) plus explicit registration via `bash scripts/preflight.sh <region> --register-providers` (using `--wait`).

## 5. Pod stuck `Pending` forever after switching models

- **Cause:** With the default `RollingUpdate` strategy on a 1-GPU node, the new pod waits for a second `nvidia.com/gpu: 1` that cannot exist while the old pod still holds it.
- **Fix in this repo:** `strategy: Recreate` in [vllm-deployment.yaml](../k8s/base/vllm-deployment.yaml) (enforced by `scripts/validate.sh`).

## 6. `verify.sh` appears to test the wrong model right after switching

- **Cause:** Waiting only on `kubectl wait pod -l app=vllm` can match the old pod before it finishes terminating.
- **Fix in this repo:** `scripts/verify.sh` waits on `kubectl rollout status deployment/vllm`, filters out terminating pods (`deletionTimestamp != null`), and supports `--expect-profile <profile>`. You can also pass `--wait` to `scripts/deploy-model.sh`.

## 7. `403 Forbidden` / gated repository error on model download

- **Cause:** Models like `llama3.1-8b-awq` require accepting the license on Hugging Face and authenticating with a read-only token.
- **Fix:** Accept the license on Hugging Face, create the `hf-token` Secret (never commit tokens), and deploy with `bash scripts/deploy-model.sh llama3.1-8b-awq --wait`. The overlay sets `vllm.aks/hf-gated: "true"` so `deploy-model.sh` blocks deployment until the secret exists.

## 8. Node `DiskPressure` / pod `Evicted` after cycling multiple models

- **Cause:** The `vllm/vllm-openai:v0.22.1` image (~11 GB compressed) plus multiple downloaded 4–7.5 GiB model weights can exhaust a small node OS disk.
- **Fix in this repo:** `gpu_os_disk_size_gb = 128` in [variables.tf](../terraform/variables.tf) and an opt-in `50Gi` PVC cache component at `k8s/components/hf-cache`.

## 9. `terraform apply` reverts CLI scale-to-zero

- **Cause:** Scaling via `az aks nodepool scale --node-count 0` creates drift against `node_count = 1`.
- **Fix in this repo:** `lifecycle { ignore_changes = [node_count] }` on `azurerm_kubernetes_cluster_node_pool.gpu` in [aks.tf](../terraform/aks.tf).

## 10. FlashInfer `BatchPrefillWithPagedKVCacheRun` HTTP 500 crash on T4 (`sm_75`)

- **Symptom:** The 1st inference request returns `200 OK`, and the 2nd request crashes `EngineCore` with HTTP 500 (`InternalServerError`). Traceback points to `flashinfer/prefill.py` -> `BatchPrefillWithPagedKVCacheRun`.
- **Cause:** Known `vllm v0.22.1` + FlashInfer prefill incompatibility on Turing (`sm_75`). Single-request smoke tests (like upstream's `verify.sh`) can miss it because it triggers on subsequent prefills.
- **Fix in this repo:** `--attention-backend=TRITON_ATTN` in [vllm-deployment.yaml](../k8s/base/vllm-deployment.yaml), all 6 overlays, and [t4-vllm-benchmark.ipynb](../benchmarks/t4-vllm-benchmark.ipynb) (enforced by `scripts/validate.sh`). Verified with 5/5 ungated models passing both `/v1/completions` and `/v1/chat/completions` on a Kaggle Tesla T4.

## 11. `/usr/bin/ld: cannot find -lcuda` in minimal/Kaggle environments

- **Cause:** FlashInfer JIT sampling compile tries to link `-lcuda` and fails when `/usr/local/cuda/lib64/stubs/libcuda.so` is absent (and `/usr/local/cuda` may be read-only).
- **Fix in benchmark notebook:** Symlink `libcuda.so.1` into writable `/tmp/cuda-stubs/libcuda.so`, prepend `/tmp/cuda-stubs` to `LIBRARY_PATH`, and set `VLLM_USE_FLASHINFER_SAMPLER=0`.

