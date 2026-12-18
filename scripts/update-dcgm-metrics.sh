#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: $0 nvcr.io/nvidia/k8s/dcgm-exporter:<tag>" >&2
    echo "   or: $0 nvcr.io/nvidia/k8s/dcgm-exporter@sha256:<64-hex-digest>" >&2
}

if [[ $# -ne 1 ]]; then
    usage
    exit 2
fi

exporter_image=$1
if [[ ! "$exporter_image" =~ ^nvcr\.io/nvidia/k8s/dcgm-exporter(:[A-Za-z0-9_.+-]+|@sha256:[a-f0-9]{64})$ ]]; then
    echo "ERROR: provide an exact DCGM Exporter image tag or sha256 digest" >&2
    usage
    exit 2
fi
if [[ "$exporter_image" == *:latest ]]; then
    echo "ERROR: the mutable latest tag is not supported; use the release's exact image" >&2
    exit 2
fi

container_runtime=${CONTAINER_RUNTIME:-}
if [[ -z "$container_runtime" ]]; then
    if command -v podman >/dev/null 2>&1; then
        container_runtime=podman
    elif command -v docker >/dev/null 2>&1; then
        container_runtime=docker
    else
        echo "ERROR: install Podman or Docker, or set CONTAINER_RUNTIME" >&2
        exit 1
    fi
fi
case "$container_runtime" in
    podman|docker)
        if ! command -v "$container_runtime" >/dev/null 2>&1; then
            echo "ERROR: container runtime '$container_runtime' was not found" >&2
            exit 1
        fi
        ;;
    *)
        echo "ERROR: CONTAINER_RUNTIME must be 'podman' or 'docker'" >&2
        exit 1
        ;;
esac
if ! command -v python3 >/dev/null 2>&1; then
    echo "ERROR: python3 is required" >&2
    exit 1
fi

run_runtime() {
    case "$container_runtime" in
        podman) podman "$@" ;;
        docker) docker "$@" ;;
    esac
}

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp_dir=$(mktemp -d)
container_id=
cleanup() {
    if [[ -n "$container_id" ]]; then
        run_runtime rm "$container_id" >/dev/null 2>&1 || true
    fi
    rm -rf "$tmp_dir"
}
trap cleanup EXIT

run_runtime pull "$exporter_image"
container_id=$(run_runtime create "$exporter_image")
run_runtime cp \
    "$container_id:/etc/dcgm-exporter/default-counters.csv" \
    "$tmp_dir/default-counters.csv"

python3 - "$exporter_image" "$tmp_dir/default-counters.csv" "$repo_root" <<'PY'
from pathlib import Path
import sys

image, source_name, repo_root = sys.argv[1:]
source = Path(source_name)
lines = [line.rstrip() for line in source.read_text(encoding="utf-8").splitlines()]

if not lines:
    raise SystemExit("ERROR: the image's default counters CSV is empty")

ecc_fields = {
    "DCGM_FI_DEV_ECC_SBE_VOL_TOTAL":
        "DCGM_FI_DEV_ECC_SBE_VOL_TOTAL, gauge, Volatile single-bit ECC errors.",
    "DCGM_FI_DEV_ECC_DBE_VOL_TOTAL":
        "DCGM_FI_DEV_ECC_DBE_VOL_TOTAL, gauge, Volatile double-bit ECC errors.",
}
# DCGM Exporter 4.9 renamed several default field names and changed some
# units. Keep the legacy names and units consumed by current RHOAI rules while
# retaining every other active field from the supported exporter's defaults.
legacy_alias_rows = {
    "DCGM_FI_DEV_SM_CLOCK_HERTZ":
        "DCGM_FI_DEV_SM_CLOCK, gauge, SM clock frequency (in MHz).",
    "DCGM_FI_DEV_MEMORY_CLOCK_HERTZ":
        "DCGM_FI_DEV_MEM_CLOCK, gauge, Memory clock frequency (in MHz).",
    "DCGM_FI_DEV_MEMORY_TEMP_CELSIUS":
        "DCGM_FI_DEV_MEMORY_TEMP, gauge, Memory temperature (in C).",
    "DCGM_FI_DEV_GPU_TEMP_CELSIUS":
        "DCGM_FI_DEV_GPU_TEMP, gauge, GPU temperature (in C).",
    "DCGM_FI_DEV_BOARD_POWER_WATTS":
        "DCGM_FI_DEV_POWER_USAGE, gauge, Power draw (in W).",
    "DCGM_FI_DEV_GPU_ENERGY_JOULES_TOTAL":
        "DCGM_FI_DEV_TOTAL_ENERGY_CONSUMPTION, counter, Total energy consumption since boot (in mJ).",
    "DCGM_FI_DEV_PCIE_REPLAY_TOTAL":
        "DCGM_FI_DEV_PCIE_REPLAY_COUNTER, counter, Total number of PCIe retries.",
    "DCGM_FI_DEV_GPU_UTIL_RATIO":
        "DCGM_FI_DEV_GPU_UTIL, gauge, GPU utilization (in %).",
    "DCGM_FI_DEV_MEMORY_UTIL_RATIO":
        "DCGM_FI_DEV_MEM_COPY_UTIL, gauge, Memory utilization (in %).",
    "DCGM_FI_DEV_ENC_UTIL_RATIO":
        "DCGM_FI_DEV_ENC_UTIL, gauge, Encoder utilization (in %).",
    "DCGM_FI_DEV_DEC_UTIL_RATIO":
        "DCGM_FI_DEV_DEC_UTIL, gauge, Decoder utilization (in %).",
    "DCGM_FI_DEV_XID_ERROR":
        "DCGM_FI_DEV_XID_ERRORS, gauge, Last XID error encountered.",
    "DCGM_FI_DEV_FB_FREE_BYTES":
        "DCGM_FI_DEV_FB_FREE, gauge, Framebuffer memory free (in MiB).",
    "DCGM_FI_DEV_FB_USED_BYTES":
        "DCGM_FI_DEV_FB_USED, gauge, Framebuffer memory used (in MiB).",
    "DCGM_FI_DEV_FB_RESERVED_BYTES":
        "DCGM_FI_DEV_FB_RESERVED, gauge, Framebuffer memory reserved (in MiB).",
    "DCGM_FI_DEV_ROW_REMAP_UNCORRECTABLE_TOTAL":
        "DCGM_FI_DEV_UNCORRECTABLE_REMAPPED_ROWS, counter, Number of remapped rows for uncorrectable errors.",
    "DCGM_FI_DEV_ROW_REMAP_CORRECTABLE_TOTAL":
        "DCGM_FI_DEV_CORRECTABLE_REMAPPED_ROWS, counter, Number of remapped rows for correctable errors.",
    "DCGM_FI_DEV_ROW_REMAP_FAILED":
        "DCGM_FI_DEV_ROW_REMAP_FAILURE, gauge, Whether remapping of rows has failed.",
    "DCGM_FI_SYSTEM_DRIVER_VERSION":
        "DCGM_FI_DRIVER_VERSION, label, Driver Version",
    "DCGM_FI_PROF_GR_ENGINE_UTIL_RATIO":
        "DCGM_FI_PROF_GR_ENGINE_ACTIVE, gauge, Ratio of time the graphics engine is active.",
    "DCGM_FI_PROF_TENSOR_UTIL_RATIO":
        "DCGM_FI_PROF_PIPE_TENSOR_ACTIVE, gauge, Ratio of cycles the tensor (HMMA) pipe is active.",
    "DCGM_FI_PROF_DRAM_UTIL_RATIO":
        "DCGM_FI_PROF_DRAM_ACTIVE, gauge, Ratio of cycles the device memory interface is active sending or receiving data.",
}
active_fields = {}
for line in lines:
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        continue
    field, separator, _ = line.partition(",")
    if not separator:
        raise SystemExit(f"ERROR: unexpected active CSV row: {line}")
    active_fields[field.strip()] = line

replacement_rows = {}
removed_fields = set()
for source_field, compatibility_row in legacy_alias_rows.items():
    compatibility_field = compatibility_row.partition(",")[0].strip()
    if source_field in active_fields:
        replacement_rows[source_field] = compatibility_row
        if compatibility_field in active_fields:
            removed_fields.add(compatibility_field)
    elif compatibility_field in active_fields:
        replacement_rows[compatibility_field] = compatibility_row
    else:
        raise SystemExit(
            f"ERROR: the source CSV has neither {source_field} nor its "
            f"RHOAI compatibility alias {compatibility_field}; review the exporter change manually"
        )

updated = [
    f"# RHOAI DCGM Exporter source: {image}",
    "# Legacy aliases preserve the metric names and units used by current RHOAI recording rules.",
]
for line in lines:
    if line.startswith("# RHOAI DCGM Exporter source: "):
        continue
    stripped = line.strip()
    if stripped and not stripped.startswith("#"):
        field = line.partition(",")[0].strip()
        if field in ecc_fields:
            continue
        if field in removed_fields:
            continue
        if field in replacement_rows:
            updated.append(replacement_rows[field])
            continue
    updated.append(line)

output_fields = {
    line.partition(",")[0].strip()
    for line in updated
    if line.strip() and not line.lstrip().startswith("#") and "," in line
}
if "DCGM_FI_DEV_XID_ERRORS" not in output_fields:
    raise SystemExit("ERROR: the generated CSV does not expose DCGM_FI_DEV_XID_ERRORS")

while updated and not updated[-1].strip():
    updated.pop()
updated.extend([
    "",
    "# RHOAI volatile ECC totals (gauges required by the current OpenTelemetry path)",
    ecc_fields["DCGM_FI_DEV_ECC_SBE_VOL_TOTAL"],
    ecc_fields["DCGM_FI_DEV_ECC_DBE_VOL_TOTAL"],
])
csv_text = "\n".join(updated) + "\n"

root = Path(repo_root)
helm_csv = root / "charts/rhai-on-openshift-chart/files/dcgm-metrics.csv"
configmap = root / "components/operators/nvidia-gpu-operator/dcgm-metrics-configmap.yaml"
helm_csv.write_text(csv_text, encoding="utf-8")

manifest = [
    "apiVersion: v1",
    "kind: ConfigMap",
    "metadata:",
    "  name: rhoai-dcgm-metrics",
    "  namespace: nvidia-gpu-operator",
    "data:",
    "  dcgm-metrics.csv: |-",
]
manifest.extend(f"    {line}" if line else "" for line in updated)
configmap.write_text("\n".join(manifest) + "\n", encoding="utf-8")

print(f"Updated {configmap.relative_to(root)}")
print(f"Updated {helm_csv.relative_to(root)}")
PY
