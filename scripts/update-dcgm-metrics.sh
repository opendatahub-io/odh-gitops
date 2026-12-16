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
lines = source.read_text(encoding="utf-8").splitlines()

if not lines:
    raise SystemExit("ERROR: the image's default counters CSV is empty")

ecc_fields = {
    "DCGM_FI_DEV_ECC_SBE_VOL_TOTAL":
        "DCGM_FI_DEV_ECC_SBE_VOL_TOTAL, gauge, Volatile single-bit ECC errors.",
    "DCGM_FI_DEV_ECC_DBE_VOL_TOTAL":
        "DCGM_FI_DEV_ECC_DBE_VOL_TOTAL, gauge, Volatile double-bit ECC errors.",
}
active_fields = set()
for line in lines:
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        continue
    field, separator, _ = line.partition(",")
    if not separator:
        raise SystemExit(f"ERROR: unexpected active CSV row: {line}")
    active_fields.add(field.strip())

xid_fields = {"DCGM_FI_DEV_XID_ERRORS", "DCGM_FI_DEV_XID_ERROR"}
if not active_fields.intersection(xid_fields):
    raise SystemExit(
        "ERROR: the source CSV does not contain a supported XID field "
        "(DCGM_FI_DEV_XID_ERRORS or DCGM_FI_DEV_XID_ERROR); review the exporter change manually"
    )

updated = []
for line in lines:
    if line.startswith("# RHOAI DCGM Exporter source: "):
        continue
    stripped = line.strip()
    if stripped and not stripped.startswith("#"):
        field = line.partition(",")[0].strip()
        if field in ecc_fields:
            continue
    updated.append(line)

while updated and not updated[-1].strip():
    updated.pop()
updated.extend([
    "",
    "# RHOAI volatile ECC totals (gauges required by the current OpenTelemetry path)",
    ecc_fields["DCGM_FI_DEV_ECC_SBE_VOL_TOTAL"],
    ecc_fields["DCGM_FI_DEV_ECC_DBE_VOL_TOTAL"],
])
updated.insert(0, f"# RHOAI DCGM Exporter source: {image}")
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
manifest.extend(f"    {line}" for line in updated)
configmap.write_text("\n".join(manifest) + "\n", encoding="utf-8")

print(f"Updated {configmap.relative_to(root)}")
print(f"Updated {helm_csv.relative_to(root)}")
PY
