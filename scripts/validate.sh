#!/usr/bin/env bash
# Offline static validation suite — requires no Azure login or live cluster.
# Validates:
#   1. Shell script syntax (bash -n) and shellcheck if installed
#   2. Kustomize rendering for base, every overlay, and the hf-cache component
#   3. Mandatory T4 & Kubernetes safety invariants on every rendered overlay
#   4. Terraform fmt + validate (-backend=false) if terraform is installed
#
# Usage:
#   bash scripts/validate.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FAIL=0

echo "==> [1/4] Shell script syntax checks"
for script in "${REPO_ROOT}"/scripts/*.sh; do
  bash -n "$script"
  echo "  OK   bash -n $(basename "$script")"
done
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -x "${REPO_ROOT}"/scripts/*.sh; then
    echo "  OK   shellcheck"
  else
    echo "  FAIL shellcheck reported warnings/errors"
    FAIL=1
  fi
else
  echo "  SKIP shellcheck (not installed)"
fi

echo; echo "==> [2/4] Kustomize render & T4 invariant checks"
if ! command -v kubectl >/dev/null 2>&1; then
  echo "  FAIL kubectl is required for Kustomize validation"
  exit 1
fi

check_pattern() {
  local label="$1"
  local pattern="$2"
  local content="$3"
  if ! grep -Eq "$pattern" <<<"$content"; then
    echo "    FAIL missing invariant: ${label}"
    FAIL=1
  fi
}

BASE_RENDERED="$(kubectl kustomize "${REPO_ROOT}/k8s/base")"
echo "  OK   k8s/base"
check_pattern "base enableServiceLinks: false" '^[[:space:]]*enableServiceLinks:[[:space:]]*false$' "$BASE_RENDERED"

for dir in "${REPO_ROOT}"/k8s/overlays/*/; do
  [ -f "${dir}/kustomization.yaml" ] || continue
  name="$(basename "$dir")"
  rendered="$(kubectl kustomize "$dir")"
  echo "  OK   k8s/overlays/${name}"

  # Shared AKS/T4 safety invariants every overlay must preserve
  check_pattern "${name} model-profile annotation" "^[[:space:]]*vllm\\.aks/model-profile:[[:space:]]*${name}$" "$rendered"
  check_pattern "${name} --model=" '^[[:space:]]*-[[:space:]]*--model=.+' "$rendered"
  check_pattern "${name} --dtype=float16" '^[[:space:]]*-[[:space:]]*--dtype=float16$' "$rendered"
  check_pattern "${name} --enforce-eager" '^[[:space:]]*-[[:space:]]*--enforce-eager$' "$rendered"
  check_pattern "${name} --attention-backend=TRITON_ATTN" '^[[:space:]]*-[[:space:]]*--attention-backend=TRITON_ATTN$' "$rendered"
  check_pattern "${name} --port=8000" '^[[:space:]]*-[[:space:]]*--port=8000$' "$rendered"
  check_pattern "${name} strategy Recreate" '^[[:space:]]*type:[[:space:]]*Recreate$' "$rendered"
  check_pattern "${name} enableServiceLinks: false" '^[[:space:]]*enableServiceLinks:[[:space:]]*false$' "$rendered"
  check_pattern "${name} automountServiceAccountToken: false" '^[[:space:]]*automountServiceAccountToken:[[:space:]]*false$' "$rendered"
  check_pattern "${name} gpu limit 1" '^[[:space:]]*nvidia\.com/gpu:[[:space:]]*"1"$' "$rendered"
  check_pattern "${name} memory limit" '^[[:space:]]*memory:[[:space:]]*[0-9]+Gi$' "$rendered"
  check_pattern "${name} vllm.aks/hf-gated annotation" '^[[:space:]]*vllm\.aks/hf-gated:[[:space:]]*"?(true|false)"?$' "$rendered"

  if [ "$name" = "llama3.1-8b-awq" ]; then
    check_pattern "${name} hf-gated=true" '^[[:space:]]*vllm\.aks/hf-gated:[[:space:]]*"?true"?$' "$rendered"
  fi
done

echo; echo "==> [3/4] Optional hf-cache Kustomize Component check"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
cp -R "${REPO_ROOT}/k8s" "${TMP_DIR}/k8s"
mkdir -p "${TMP_DIR}/k8s/overlays/_validate-hf-cache"
cat >"${TMP_DIR}/k8s/overlays/_validate-hf-cache/kustomization.yaml" <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../qwen2.5-7b-awq
components:
  - ../../components/hf-cache
EOF
CACHE_RENDERED="$(kubectl kustomize "${TMP_DIR}/k8s/overlays/_validate-hf-cache")"
check_pattern "hf-cache PVC" '^[[:space:]]*kind:[[:space:]]*PersistentVolumeClaim$' "$CACHE_RENDERED"
check_pattern "hf-cache HF_HOME env" '^[[:space:]]*value:[[:space:]]*/cache/huggingface$' "$CACHE_RENDERED"
check_pattern "hf-cache preserves HF_TOKEN env" '^[[:space:]]*-[[:space:]]*name:[[:space:]]*HF_TOKEN$' "$CACHE_RENDERED"
check_pattern "hf-cache preserves HUGGING_FACE_HUB_TOKEN env" '^[[:space:]]*-[[:space:]]*name:[[:space:]]*HUGGING_FACE_HUB_TOKEN$' "$CACHE_RENDERED"
check_pattern "hf-cache volumeMount" '^[[:space:]]*-[[:space:]]*mountPath:[[:space:]]*/cache/huggingface$' "$CACHE_RENDERED"
check_pattern "hf-cache volume" '^[[:space:]]*claimName:[[:space:]]*vllm-hf-cache$' "$CACHE_RENDERED"
echo "  OK   k8s/components/hf-cache composed with qwen2.5-7b-awq"

echo; echo "==> [4/4] Terraform checks"
if command -v terraform >/dev/null 2>&1; then
  if terraform fmt -check -recursive "${REPO_ROOT}/terraform"; then
    echo "  OK   terraform fmt -check"
  else
    echo "  FAIL terraform fmt -check"
    FAIL=1
  fi
  if terraform -chdir="${REPO_ROOT}/terraform" init -backend=false -input=false >/dev/null \
    && terraform -chdir="${REPO_ROOT}/terraform" validate >/dev/null; then
    echo "  OK   terraform validate"
  else
    echo "  FAIL terraform validate"
    FAIL=1
  fi
else
  echo "  SKIP terraform (not installed)"
fi

echo
if [ "$FAIL" -ne 0 ]; then
  echo "Validation FAILED."
  exit 1
fi
echo "Validation PASSED."
