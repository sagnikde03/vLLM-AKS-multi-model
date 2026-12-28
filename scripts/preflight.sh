#!/usr/bin/env bash
# Pre-flight checks before running `terraform apply`:
#   1. Verify required local CLIs are installed
#   2. Verify `az login` session is active
#   3. Inspect GPU, low-priority (Spot), total cores, and DSv3 quotas in target region
#   4. Verify GPU VM SKU has no regional restrictions
#   5. Query live Azure retail pricing for GPU + system nodes
#   6. Optionally register the 4 required Azure resource providers (--register-providers)
#
# Usage:
#   bash scripts/preflight.sh [location] [--register-providers]
# Optional env:
#   GPU_VM_SIZE=Standard_NC4as_T4_v3
#   SYSTEM_VM_SIZE=Standard_D2s_v3
# Example:
#   bash scripts/preflight.sh eastus --register-providers
set -uo pipefail

LOCATION="eastus"
REGISTER=false
for arg in "$@"; do
  if [ "$arg" = "--register-providers" ]; then
    REGISTER=true
  else
    LOCATION="$arg"
  fi
done

GPU_VM_SIZE="${GPU_VM_SIZE:-Standard_NC4as_T4_v3}"
SYSTEM_VM_SIZE="${SYSTEM_VM_SIZE:-Standard_D2s_v3}"

echo "==> [1/5] Local CLI tools"
MISSING=0
for tool in az terraform kubectl helm jq curl; do
  if command -v "$tool" >/dev/null 2>&1; then
    echo "  OK      $tool ($(command -v "$tool"))"
  else
    echo "  MISSING $tool"
    MISSING=1
  fi
done
if [ "$MISSING" -eq 1 ]; then
  echo "  Install missing tools before deploying (macOS: brew install azure-cli helm && brew tap hashicorp/tap && brew install hashicorp/tap/terraform)."
fi

if ! command -v az >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
  echo; echo "Azure CLI or jq not found — stopping before Azure checks."
  exit 1
fi

echo; echo "==> [2/5] Azure login session"
if ! az account show --query '{name:name, id:id, tenantId:tenantId}' -o table; then
  echo "FAIL: Not logged in. Run: az login"
  exit 1
fi

echo; echo "==> [3/5] Quota check in '${LOCATION}'"
USAGE_JSON="$(az vm list-usage --location "$LOCATION" -o json)" || {
  echo "FAIL: could not query VM usage quotas for '${LOCATION}'."
  exit 1
}
printf '%s' "$USAGE_JSON" \
  | jq -r '.[] | select(.limit > 0 and (.name.value | test("NCASv3_T4|lowPriorityCores|^cores$|standardDSv3Family"))) | "\(.currentValue)/\(.limit)\t\(.localName)"' \
  | sort -t$'\t' -k2

GPU_FREE="$(printf '%s' "$USAGE_JSON" | jq -r '[.[] | select(.name.value | test("NCASv3_T4")) | (.limit - .currentValue)][0] // 0')"
DSV3_FREE="$(printf '%s' "$USAGE_JSON" | jq -r '[.[] | select(.name.value == "standardDSv3Family") | (.limit - .currentValue)][0] // 0')"
echo "  Free vCPUs -> NCASv3_T4: ${GPU_FREE} (need >= 4 for ${GPU_VM_SIZE}), DSv3: ${DSV3_FREE} (need >= 2 for ${SYSTEM_VM_SIZE})"
echo "  Note: Spot requires Total Regional Low-priority vCPUs >= 4 (separate quota pool)."
QUOTA_WARN=0
if [ "$GPU_VM_SIZE" = "Standard_NC4as_T4_v3" ] && [ "$GPU_FREE" -lt 4 ]; then
  echo "  WARN: Insufficient NCASv3_T4 quota for 1x Standard_NC4as_T4_v3 in '${LOCATION}'."
  QUOTA_WARN=1
fi
if [ "$SYSTEM_VM_SIZE" = "Standard_D2s_v3" ] && [ "$DSV3_FREE" -lt 2 ]; then
  echo "  WARN: Insufficient DSv3 quota for 1x Standard_D2s_v3 in '${LOCATION}'."
  QUOTA_WARN=1
fi

echo; echo "==> [4/5] SKU capacity / restrictions for ${GPU_VM_SIZE} in '${LOCATION}'"
SKU_JSON="$(az vm list-skus --location "$LOCATION" --size "$GPU_VM_SIZE" -o json)" || {
  echo "FAIL: could not query SKU info for '${GPU_VM_SIZE}' in '${LOCATION}'."
  exit 1
}
SKU_LINE="$(printf '%s' "$SKU_JSON" \
  | jq -r '.[] | "\(.name)\tzones=\(.locationInfo[0].zones // [] | join(",") | if . == "" then "none" else . end)\trestrictions=\(if (.restrictions|length)==0 then "NONE" else ([.restrictions[].reasonCode]|join(",")) end)"')"
if [ -n "$SKU_LINE" ]; then
  echo "  ${SKU_LINE}"
else
  echo "  WARN: SKU ${GPU_VM_SIZE} not returned for location '${LOCATION}'."
fi

echo; echo "==> [5/5] Live Azure retail pricing (Linux Consumption, USD/hr)"
for sku in "$GPU_VM_SIZE" "$SYSTEM_VM_SIZE"; do
  echo "  --- ${sku} ---"
  if PRICE_JSON="$(curl -sf "https://prices.azure.com/api/retail/prices?\$filter=armRegionName%20eq%20'${LOCATION}'%20and%20armSkuName%20eq%20'${sku}'%20and%20priceType%20eq%20'Consumption'")"; then
    printf '%s' "$PRICE_JSON" \
      | jq -r '.Items[] | select(.productName | test("Windows") | not) | "  $\(.retailPrice)\t\(.productName)\t\(.meterName)"' \
      | sort -n | head -6
  else
    echo "  WARN: could not fetch retail pricing from prices.azure.com."
  fi
done

if [ "$REGISTER" = true ]; then
  echo; echo "==> Registering required Azure resource providers (waiting for completion)"
  for ns in Microsoft.ContainerService Microsoft.Compute Microsoft.Network Microsoft.OperationalInsights; do
    echo "  Registering $ns..."
    az provider register --namespace "$ns" --wait >/dev/null || echo "  WARN: registration check timed out for $ns"
    printf "  %-32s %s\n" "$ns" "$(az provider show --namespace "$ns" --query registrationState -o tsv)"
  done
else
  echo; echo "Tip: pass --register-providers once on a fresh subscription to register:"
  echo "  Microsoft.ContainerService, Microsoft.Compute, Microsoft.Network, Microsoft.OperationalInsights"
fi

echo
if [ "$QUOTA_WARN" -eq 1 ]; then
  echo "Pre-flight check finished with quota WARNING(S) above."
  exit 2
fi
echo "Pre-flight check complete."
