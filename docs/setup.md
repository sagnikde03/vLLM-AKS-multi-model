# Setup Guide — `vllm-aks-multi-model`

## 1. Local Tools

You need:
- `az` (Azure CLI)
- `terraform` (`>= 1.9, < 2.0`; upstream tested on `~> 1.15`)
- `kubectl`
- `helm` (`>= 3`)
- `jq` and `curl`
- *(optional)* `shellcheck` for stricter script linting

On macOS with Homebrew (install only what's missing):
```bash
brew install azure-cli helm jq
brew tap hashicorp/tap
brew install hashicorp/tap/terraform
```

Verify:
```bash
az version && terraform version && kubectl version --client && helm version && jq --version
```

## 2. Offline Validation & Git Initialization (Zero Azure Cost)

Initialize Git before creating any state files or secrets so `.gitignore` protects `*.tfstate`, `*.tfvars`, and `k8s/secrets/*.yaml`:
```bash
git init
bash scripts/validate.sh
```

## 3. Accounts, Logins & Azure Prerequisites

| Requirement | Needed For | How |
|---|---|---|
| **Azure login** | Terraform `azurerm` provider & `az` CLI | `az login` (local browser/device flow — never paste secrets into chat) |
| **GPU quota** | Creating `Standard_NC4as_T4_v3` node | Request `Standard NCASv3_T4 Family vCPUs >= 4` in your target region via Azure Portal → Quotas |
| **System node quota** | Creating `Standard_D2s_v3` node | Confirm `Standard DSv3 Family vCPUs >= 2` |
| **Resource providers** | Fresh subscriptions (avoids 409 throttle) | Run `bash scripts/preflight.sh <region> --register-providers` |
| **Hugging Face token** | **Only** gated models (e.g. `llama3.1-8b-awq`) | Create a read-only token on HF Hub, accept model license, then create K8s secret (step 6) |
| **HCP Terraform** | **Not required** | Default backend is local state (`terraform/versions.tf`) |

## 4. Pre-flight Check

```bash
az login
bash scripts/preflight.sh eastus --register-providers
```
Replace `eastus` with whichever region has your approved `NCASv3_T4` quota (e.g. `australiacentral`, `westus2`).
Confirm:
- `NCASv3_T4` free vCPUs `>= 4` and `DSv3` free vCPUs `>= 2`
- `restrictions=NONE` on `Standard_NC4as_T4_v3`
- All 4 resource providers report `Registered` (script uses `--wait`)
- Live retail pricing looks acceptable before provisioning

## 5. Provision AKS + NVIDIA GPU Operator

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set region, cluster_name, and optional monthly budget alert
terraform init      # generates .terraform.lock.hcl — commit it to Git!
terraform plan
terraform apply     # ~10-15 min
```

Configure `kubectl`:
```bash
eval "$(terraform output -raw configure_kubectl)"
cd ..
kubectl get nodes -o wide
```
Confirm:
- Both `system` and `gpu` nodes are `Ready`
- GPU node shows `Ubuntu 22.04` and `containerd://1.7.x` (not `containerd://unknown`)

Wait for the GPU Operator to advertise the card:
```bash
kubectl get pods -n gpu-operator
kubectl describe node -l workload=gpu | grep nvidia.com/gpu   # expect: 1
```

## 6. (Optional) Configure Hugging Face Token for Gated Models

Only needed for gated overlays such as `llama3.1-8b-awq`:
```bash
export HF_TOKEN="hf_your_read_only_token"
kubectl create secret generic hf-token --from-literal=token="$HF_TOKEN"
unset HF_TOKEN
```

## 7. (Optional) Enable Persistent Model Weight Caching

To avoid re-downloading weights on pod restarts or model switches, add the `hf-cache` component to your overlay's `kustomization.yaml`:
```yaml
components:
  - ../../components/hf-cache
```
This creates a `50Gi` `managed-csi` PVC (billed while provisioned).

## 8. Deploy, Switch & Verify Models

```bash
# List available model profiles
bash scripts/deploy-model.sh list

# Preview rendered YAML without applying
bash scripts/deploy-model.sh qwen2.5-7b-awq --dry-run

# Deploy default ungated model and wait for rollout
bash scripts/deploy-model.sh qwen2.5-7b-awq --wait

# Verify end-to-end (rollout, profile, completions, chat, nvidia-smi, KV cache)
bash scripts/verify.sh --expect-profile qwen2.5-7b-awq
```

Switch to a different model anytime:
```bash
bash scripts/deploy-model.sh qwen3-4b-awq --wait
bash scripts/verify.sh --expect-profile qwen3-4b-awq
```

## 9. Pause or Tear Down (Cost Control)

Because AKS `sku_tier = "Free"` has a `$0` control plane, **destroying everything (`$0/hr`)** is usually better than scaling the GPU node pool to zero (system node still bills):

```bash
# Short break (< ~4 hrs): release only the GPU node (ignored by TF lifecycle)
bash scripts/gpu-nodes-scaling.sh in

# Done for the day: destroy everything cleanly
cd terraform && terraform destroy
```

Confirm GPU quota is released:
```bash
az vm list-usage --location <your-region> \
  --query "[?contains(name.value,'NCASv3_T4')]" --output table
```
(Expect `CurrentValue` back to `0`.)
