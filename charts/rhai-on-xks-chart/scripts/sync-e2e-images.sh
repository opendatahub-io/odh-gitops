#!/usr/bin/env bash
# Sync ODH image pins for chart-managed components from the operator manifest config.
set -euo pipefail
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
yq="${script_dir}/../../../bin/yq"
manifest_config="${1:?Usage: $0 <manifests-config.yaml> [values-e2e.yaml]}"
values_file="${2:-${script_dir}/../test/values-e2e.yaml}"
images_file=$(mktemp)
trap 'rm -f "$images_file"' EXIT

# RHAI-227 has onboarded this image for ODH, but it is not yet present in the
# operator manifest configuration used to generate release related images.
# Keep this ODH-only E2E pin here so update-bundle.sh preserves it. Do not use
# it as a substitute for the outstanding RHOAI image onboarding.
rhaii_dashboard_e2e_image="quay.io/opendatahub/odh-rhaii-dashboard@sha256:357ecfe3d8d46231263615df912200f0026bbd5b1f83eafceb98c49e2a3a374c"

# KServe/AIGateway controller images carry a component key. Ancillary services
# resolved from the CSV need explicit names; exclude model runtimes and other modules.
RHAII_DASHBOARD_E2E_IMAGE="$rhaii_dashboard_e2e_image" "$yq" '.imageOverrides | to_entries | map(select(
  .value.component == "kserve-module-operator" or .value.component == "aigateway" or
  .key == "RELATED_IMAGE_ODH_MODEL_SERVING_API_IMAGE" or
  (.key | test("^RELATED_IMAGE_ODH_(AI_GATEWAY_(CONTROLLER|PAYLOAD_PROCESSING)|MAAS_(API|CONTROLLER|DISCOVERY)|LLM_D_(ASYNC|BATCH_GATEWAY_(APISERVER|GC|OPERATOR|PROCESSOR)))_IMAGE$"))
)) | map({"name": .key, "value": (.value.odh.base + "@" + .value.odh.digest)}) + [{"name": "RELATED_IMAGE_ODH_RHAII_DASHBOARD_IMAGE", "value": strenv(RHAII_DASHBOARD_E2E_IMAGE)}]' "$manifest_config" > "$images_file"
if ! "$yq" -e 'length > 0 and (map(select(.value | test("^[^@[:space:]]+@sha256:[a-f0-9]{64}$") | not)) | length == 0)' "$images_file" >/dev/null; then
  echo "ERROR: Chart-managed ODH images must have a base and sha256 digest in $manifest_config" >&2
  exit 1
fi
IMAGES_FILE="$images_file" "$yq" -i '.rhaiOperator.relatedImages = load(strenv(IMAGES_FILE))' "$values_file"
