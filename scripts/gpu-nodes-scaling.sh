#!/usr/bin/env bash
# Scale the AKS GPU node pool to 0 (in) or 1 (out) without destroying the cluster.
#
# Cost reminder (AKS sku_tier = Free):
#   scale to 0 -> system node still bills (~$0.125/hr, ~$3/day)
#   destroy    -> $0/hr (recommended whenever you're done for the day)
#
# terraform/aks.tf sets `lifecycle { ignore_changes = [node_count] }` on the GPU pool
# so scaling here won't be silently reverted by a later `terraform apply`.
#
# Usage:
#   bash scripts/gpu-nodes-scaling.sh {status|in|out}
#   RG=my-rg CLUSTER=my-aks bash scripts/gpu-nodes-scaling.sh in
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TF_DIR="${REPO_ROOT}/terraform"

# Resolve RG / CLUSTER from Terraform outputs when available and not overridden.
if [ -z "${RG:-}" ] && command -v terraform >/dev/null 2>&1 && [ -f "${TF_DIR}/terraform.tfstate" ]; then
  RG="$(terraform -chdir="$TF_DIR" output -raw resource_group 2>/dev/null || true)"
fi
if [ -z "${CLUSTER:-}" ] && command -v terraform >/dev/null 2>&1 && [ -f "${TF_DIR}/terraform.tfstate" ]; then
  CLUSTER="$(terraform -chdir="$TF_DIR" output -raw cluster_name 2>/dev/null || true)"
fi

RG="${RG:-rg-vllm-aks}"
CLUSTER="${CLUSTER:-vllm-aks}"
POOL="${POOL:-gpu}"
ACTION="${1:-status}"

run() { echo "\$ $*"; "$@"; }

show() {
  echo; echo "==> Current node pool state (${RG} / ${CLUSTER} / ${POOL})"
  run az aks nodepool show \
    --resource-group "$RG" --cluster-name "$CLUSTER" --name "$POOL" \
    --query '{name:name, count:count, state:provisioningState, vm:vmSize, os:osSku}' -o table
  run kubectl get nodes -l workload=gpu
}

case "$ACTION" in
  status) show ;;
  in|out)
    [ "$ACTION" = "in" ] && COUNT=0 || COUNT=1
    echo "==> Scaling node pool '${POOL}' in '${CLUSTER}' to ${COUNT}"
    run az aks nodepool scale \
      --resource-group "$RG" --cluster-name "$CLUSTER" --name "$POOL" \
      --node-count "$COUNT" --output none || exit 1
    show
    if [ "$COUNT" -eq 0 ]; then
      echo; echo "GPU node released. System node still bills until you run: cd terraform && terraform destroy"
    else
      echo; echo "GPU node scaling up. Allow ~5-8 min for driver + image pull + weights."
      echo "Verify with: bash scripts/verify.sh"
    fi
    ;;
  *)
    echo "Usage: $0 {status|in|out}"
    exit 1
    ;;
esac
