#!/usr/bin/env bash
# Deploy or switch the active vLLM model overlay on the AKS cluster.
# Uses `kubectl apply -k` against k8s/overlays/<profile>.
#
# Usage:
#   bash scripts/deploy-model.sh [list | <profile>] [--dry-run] [--wait]
# Optional env:
#   NAMESPACE=<k8s-namespace>   (defaults to current kubectl context namespace)
#
# Examples:
#   bash scripts/deploy-model.sh list
#   bash scripts/deploy-model.sh qwen2.5-7b-awq --wait
#   bash scripts/deploy-model.sh llama3.1-8b-awq --wait
#   bash scripts/deploy-model.sh qwen3-4b-awq --dry-run
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OVERLAYS_DIR="${REPO_ROOT}/k8s/overlays"

ACTION="${1:-list}"
if [ "$#" -gt 0 ]; then
  shift
fi

DRY_RUN=false
WAIT=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    --wait) WAIT=true ;;
    *)
      echo "ERROR: Unknown flag '${1}'."
      echo "Usage: $0 [list | <profile>] [--dry-run] [--wait]"
      exit 1
      ;;
  esac
  shift
done

kc() {
  if [ -n "${NAMESPACE:-}" ]; then
    kubectl -n "$NAMESPACE" "$@"
  else
    kubectl "$@"
  fi
}

kc_hint() {
  if [ -n "${NAMESPACE:-}" ]; then
    printf 'kubectl -n %s' "$NAMESPACE"
  else
    printf 'kubectl'
  fi
}

# Extract structured metadata from the rendered overlay manifest rather than grepping comments.
is_gated_manifest() {
  local rendered="$1"
  grep -Eq '^[[:space:]]*vllm\.aks/hf-gated:[[:space:]]*"?true"?[[:space:]]*$' <<<"$rendered"
}

extract_model_from_manifest() {
  local rendered="$1"
  grep -m1 -E '^[[:space:]]*-[[:space:]]*--model=' <<<"$rendered" \
    | sed -E 's/^[[:space:]]*-[[:space:]]*--model=//' \
    | tr -d '"' || echo "unknown"
}

list_profiles() {
  echo "Available model profiles (k8s/overlays/):"
  for dir in "${OVERLAYS_DIR}"/*/; do
    [ -f "${dir}/kustomization.yaml" ] || continue
    local name rendered model gated=""
    name="$(basename "$dir")"
    if rendered="$(kubectl kustomize "$dir" 2>/dev/null)"; then
      model="$(extract_model_from_manifest "$rendered")"
      if is_gated_manifest "$rendered"; then
        gated=" [GATED: requires hf-token secret]"
      fi
    else
      model="(kustomize render failed)"
    fi
    printf "  %-24s %s%s\n" "$name" "$model" "$gated"
  done
}

if ! command -v kubectl >/dev/null 2>&1; then
  echo "ERROR: kubectl is required."
  exit 1
fi

if [ "$ACTION" = "list" ]; then
  list_profiles
  exit 0
fi

OVERLAY_PATH="${OVERLAYS_DIR}/${ACTION}"
if [ ! -f "${OVERLAY_PATH}/kustomization.yaml" ]; then
  echo "ERROR: Unknown model profile '${ACTION}'."
  echo
  list_profiles
  exit 1
fi

RENDERED="$(kubectl kustomize "$OVERLAY_PATH")"

if [ "$DRY_RUN" = true ]; then
  echo "==> Rendering overlay '${ACTION}' (dry-run — nothing applied)"
  printf '%s\n' "$RENDERED"
  exit 0
fi

# Guard if deploying a gated model without the hf-token secret.
if is_gated_manifest "$RENDERED"; then
  if ! kc get secret hf-token >/dev/null 2>&1; then
    echo "ERROR: Profile '${ACTION}' requires a Hugging Face token for gated weight access."
    echo "Accept the model license on Hugging Face, then create the Kubernetes secret first:"
    echo "  export HF_TOKEN=hf_..."
    if [ -n "${NAMESPACE:-}" ]; then
      echo "  kubectl -n ${NAMESPACE} create secret generic hf-token --from-literal=token=\"\$HF_TOKEN\""
    else
      echo "  kubectl create secret generic hf-token --from-literal=token=\"\$HF_TOKEN\""
    fi
    echo "  unset HF_TOKEN"
    exit 1
  fi
fi

echo "==> Current cluster context: $(kubectl config current-context)"
[ -n "${NAMESPACE:-}" ] && echo "==> Target namespace: ${NAMESPACE}"
echo "==> Applying overlay '${ACTION}' (${OVERLAY_PATH})"
echo "    Note: Deployment uses strategy=Recreate so the single GPU is released cleanly."
kc apply -k "$OVERLAY_PATH"

if [ "$WAIT" = true ]; then
  echo
  echo "==> Waiting for rollout of deployment/vllm to complete (up to 15 min)..."
  kc rollout status deployment/vllm --timeout=900s
  ACTIVE_PROFILE="$(kc get pods -l app=vllm \
    --field-selector=status.phase=Running \
    -o jsonpath='{.items[0].metadata.annotations.vllm\.aks/model-profile}' 2>/dev/null || echo "unknown")"
  echo "==> Rollout complete. Active model-profile: ${ACTIVE_PROFILE}"
  if [ "$ACTIVE_PROFILE" != "$ACTION" ]; then
    echo "WARN: Expected model-profile '${ACTION}' but observed '${ACTIVE_PROFILE}'."
    exit 1
  fi
  echo "    Verify endpoint with: bash scripts/verify.sh --expect-profile ${ACTION}"
else
  echo
  echo "==> Rollout triggered (watch pods with: $(kc_hint) get pods -l app=vllm -w)"
  echo "    Wait & verify with: bash scripts/verify.sh --expect-profile ${ACTION}"
fi
