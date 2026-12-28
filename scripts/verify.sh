#!/usr/bin/env bash
# End-to-end verification for whichever vLLM model overlay is currently deployed.
# Waits for deployment rollout (avoiding Recreate race conditions against old pods),
# opens a port-forward, checks /v1/models, /v1/completions, /v1/chat/completions,
# GPU allocation, nvidia-smi, and KV-cache startup logs.
#
# Usage:
#   bash scripts/verify.sh [optional-model-id] [--expect-profile <profile>]
# Optional env:
#   PORT=8000                  (local port for port-forward)
#   NAMESPACE=<k8s-namespace>  (defaults to current kubectl context namespace)
#   EXPECT_PROFILE=<profile>   (alternative to --expect-profile)
set -uo pipefail

MODEL_OVERRIDE=""
EXPECT_PROFILE="${EXPECT_PROFILE:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --expect-profile)
      if [ "$#" -lt 2 ]; then
        echo "ERROR: --expect-profile requires a profile name."
        exit 1
      fi
      EXPECT_PROFILE="$2"
      shift 2
      ;;
    *)
      if [ -z "$MODEL_OVERRIDE" ]; then
        MODEL_OVERRIDE="$1"
      else
        echo "ERROR: Unexpected argument '${1}'."
        echo "Usage: $0 [optional-model-id] [--expect-profile <profile>]"
        exit 1
      fi
      shift
      ;;
  esac
done

for tool in kubectl curl jq; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "FAIL: required tool '${tool}' is not installed."
    exit 1
  fi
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

PORT="${PORT:-8000}"
PF_PID=""
PF_LOG=""
cleanup() {
  if [ -n "$PF_PID" ]; then
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true
  fi
  [ -n "$PF_LOG" ] && rm -f "$PF_LOG"
}
trap cleanup EXIT

run() { echo "\$ $*"; "$@"; }

echo "==> [0/5] Cluster context & active deployment"
run kubectl config current-context || exit 1
[ -n "${NAMESPACE:-}" ] && echo "    namespace: ${NAMESPACE}"

echo; echo "==> [1/5] Waiting for deployment/vllm rollout (up to 15 min on first boot)..."
echo "\$ $(kc_hint) rollout status deployment/vllm --timeout=900s"
kc rollout status deployment/vllm --timeout=900s || {
  echo "FAIL: deployment/vllm rollout did not complete."
  echo "Check: $(kc_hint) get pods -l app=vllm ; $(kc_hint) logs deploy/vllm"
  exit 1
}

POD_JSON="$(kc get pods -l app=vllm -o json)"
READY_POD="$(printf '%s' "$POD_JSON" | jq -r '
  [.items[] | select(
    .metadata.deletionTimestamp == null and
    .status.phase == "Running" and
    ([.status.conditions[]? | select(.type=="Ready" and .status=="True")] | length > 0)
  )] | .[0] // empty
')"
if [ -z "$READY_POD" ]; then
  echo "FAIL: no active non-terminating Ready pod found for app=vllm."
  exit 1
fi

POD_NAME="$(printf '%s' "$READY_POD" | jq -r '.metadata.name')"
POD_NODE="$(printf '%s' "$READY_POD" | jq -r '.spec.nodeName // "unknown"')"
POD_PROFILE="$(printf '%s' "$READY_POD" | jq -r '.metadata.annotations["vllm.aks/model-profile"] // "unknown"')"
GPU_LIMIT="$(printf '%s' "$READY_POD" | jq -r '.spec.containers[0].resources.limits["nvidia.com/gpu"] // "0"')"
echo "    pod: ${POD_NAME} | node: ${POD_NODE} | model-profile: ${POD_PROFILE} | gpu-limit: ${GPU_LIMIT}"

if [ "$GPU_LIMIT" != "1" ]; then
  echo "FAIL: expected nvidia.com/gpu limit '1' on ${POD_NAME}, got '${GPU_LIMIT}'."
  exit 1
fi
if [ -n "$EXPECT_PROFILE" ] && [ "$POD_PROFILE" != "$EXPECT_PROFILE" ]; then
  echo "FAIL: expected model-profile '${EXPECT_PROFILE}' but running pod has '${POD_PROFILE}'."
  exit 1
fi

echo; echo "==> [2/5] Opening port-forward localhost:${PORT} -> svc/vllm:8000"
if curl -sf "http://localhost:${PORT}/v1/models" >/dev/null 2>&1; then
  echo "FAIL: localhost:${PORT} is already serving /v1/models. Stop the existing process or set PORT=<other>."
  exit 1
fi

PF_LOG="$(mktemp -t vllm-pf.XXXXXX)"
kc port-forward "svc/vllm" "${PORT}:8000" >"$PF_LOG" 2>&1 &
PF_PID=$!
for i in $(seq 1 20); do
  if ! kill -0 "$PF_PID" 2>/dev/null; then
    echo "FAIL: port-forward exited early:"
    cat "$PF_LOG"
    exit 1
  fi
  if curl -sf "http://localhost:${PORT}/v1/models" >/dev/null 2>&1; then
    break
  fi
  sleep 1
  if [ "$i" = "20" ]; then
    echo "FAIL: port-forward never answered:"
    cat "$PF_LOG"
    exit 1
  fi
done

MODELS_JSON="$(curl -sf "http://localhost:${PORT}/v1/models")"
echo "$MODELS_JSON" | jq .

MODEL="$MODEL_OVERRIDE"
if [ -z "$MODEL" ]; then
  MODEL="$(printf '%s' "$MODELS_JSON" | jq -r '.data[0].id // empty')"
fi
if [ -z "$MODEL" ]; then
  echo "FAIL: could not detect served model from /v1/models."
  exit 1
fi
echo "    Testing model: ${MODEL}"

echo; echo "==> [3/5] POST /v1/completions"
COMP_PAYLOAD="$(jq -n --arg model "$MODEL" '{model: $model, prompt: "Hello, my name is", max_tokens: 32, temperature: 0}')"
RESP="$(curl -sf "http://localhost:${PORT}/v1/completions" -H "Content-Type: application/json" -d "$COMP_PAYLOAD")" || {
  echo "FAIL: HTTP request to /v1/completions failed."
  exit 1
}
echo "$RESP" | jq .
COMP_TEXT="$(printf '%s' "$RESP" | jq -r '.choices[0].text // empty')"
if [ -n "$COMP_TEXT" ]; then
  echo "PASS: /v1/completions returned generated tokens."
else
  echo "FAIL: no generated text in .choices[0].text."
  exit 1
fi

echo; echo "==> [4/5] POST /v1/chat/completions"
CHAT_PAYLOAD="$(jq -n --arg model "$MODEL" '{model: $model, messages: [{role: "user", content: "Reply with one sentence confirming you are online."}], max_tokens: 64, temperature: 0}')"
CHAT_RESP="$(curl -s "http://localhost:${PORT}/v1/chat/completions" -H "Content-Type: application/json" -d "$CHAT_PAYLOAD")"
echo "$CHAT_RESP" | (jq . 2>/dev/null || cat)
CHAT_TEXT="$(printf '%s' "$CHAT_RESP" | jq -r '.choices[0].message.content // empty' 2>/dev/null || true)"
if [ -n "$CHAT_TEXT" ]; then
  echo "PASS: /v1/chat/completions returned assistant content."
else
  echo "WARN: /v1/chat/completions did not return .choices[0].message.content (check model chat template or thinking tokens)."
fi

echo; echo "==> [5/5] GPU memory (nvidia-smi) & KV-cache logs"
echo "\$ $(kc_hint) exec ${POD_NAME} -- nvidia-smi"
kc exec "$POD_NAME" -- nvidia-smi || {
  echo "FAIL: nvidia-smi failed inside ${POD_NAME}."
  exit 1
}
echo
echo "\$ $(kc_hint) logs ${POD_NAME} | grep -iE 'Available KV cache memory|GPU KV cache size|Maximum concurrency'"
kc logs "$POD_NAME" 2>&1 | grep -iE "Available KV cache memory|GPU KV cache size|Maximum concurrency" | tail -3 || true

echo; echo "Verification complete for '${MODEL}' (profile: ${POD_PROFILE})."
echo "Remember to tear down when done: cd terraform && terraform destroy"
