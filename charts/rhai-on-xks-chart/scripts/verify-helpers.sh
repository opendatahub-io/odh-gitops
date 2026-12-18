#!/bin/bash
# Shared helpers for rhai-on-xks-chart verification scripts.
# Source this file from verify.sh and verify-upgrade.sh — do not execute directly.

# ─── Configuration ──────────────────────────────────────────────────────────

RELEASE_NAME="${RELEASE_NAME:-rhai-on-xks}"
NAMESPACE="${NAMESPACE:-rhai-on-xks}"
CLOUD_PROVIDER="${CLOUD_PROVIDER:-azure}"
TIMEOUT="${TIMEOUT:-600}"
CHART="${CHART:-./charts/rhai-on-xks-chart}"
VALUES_FILE="${VALUES_FILE:-}"
PULL_SECRET="${PULL_SECRET:-}"
# TODO: remove HELM_EXTRA_ARGS once workflows pass PULL_SECRET directly
HELM_EXTRA_ARGS="${HELM_EXTRA_ARGS:-}"
DELETE_TIMEOUT="${DELETE_TIMEOUT:-360s}"
CLEANUP_WAIT="${CLEANUP_WAIT:-90}"

if ! [[ "$TIMEOUT" =~ ^[0-9]+$ ]] || [[ "$TIMEOUT" -eq 0 ]]; then
  echo "ERROR: TIMEOUT must be a positive integer" >&2
  exit 1
fi
INTERVAL_INIT=2
INTERVAL_MAX=10

declare -A PROVIDER_CRDS=(
  [azure]="azurekubernetesengines.infrastructure.opendatahub.io"
  [coreweave]="coreweavekubernetesengines.infrastructure.opendatahub.io"
  [aws]="awskubernetesengines.infrastructure.opendatahub.io"
  [gcloud]="googlekubernetesengines.infrastructure.opendatahub.io"
)

declare -A PROVIDER_CR_DISPLAY=(
  [azure]="AzureKubernetesEngine"
  [coreweave]="CoreWeaveKubernetesEngine"
  [aws]="AWSKubernetesEngine"
  [gcloud]="GoogleKubernetesEngine"
)

declare -A PROVIDER_KE_KIND=(
  [azure]="azurekubernetesengine"
  [coreweave]="coreweavekubernetesengine"
  [aws]="awskubernetesengine"
  [gcloud]="googlekubernetesengine"
)

if [[ -z "${PROVIDER_CRDS[$CLOUD_PROVIDER]+_}" ]]; then
  echo "ERROR: unsupported CLOUD_PROVIDER '${CLOUD_PROVIDER}'. Valid values: ${!PROVIDER_CRDS[*]}" >&2
  exit 1
fi

KE_KIND="${PROVIDER_KE_KIND[$CLOUD_PROVIDER]}"
KE_NAME="default-${CLOUD_PROVIDER}kubernetesengine"
KE_CRD="${PROVIDER_CRDS[$CLOUD_PROVIDER]}"
CM_NS="rhai-cloudmanager-system"
PROV_PREFIX="${CLOUD_PROVIDER}.kubernetesEngine.spec.dependencies"

GATEWAY_CONFIG_CRD="gatewayconfigs.services.platform.opendatahub.io"
GATEWAY_CONFIG_NAME="default-gateway"
GATEWAY_NS="rh-ai-gateway"
GATEWAY_OIDC_SECRET_NAME="oidc-client-secret"
GATEWAY_DISCOVERY_BINDING="rhai-xks-e2e-service-account-issuer-discovery"

APPS_NS="redhat-ods-applications"
DASHBOARD_CRD="dashboards.components.platform.opendatahub.io"
DASHBOARD_CR_NAME="default-dashboard"
# Deployed by the RHAI operator's dashboard module, and by the dashboard-operator on xKS.
DASHBOARD_OPERATOR_DEPLOYMENT="dashboard-operator"
DASHBOARD_XKS_RESOURCE="rhaii-dashboard"
RHAII_DASHBOARD_IMAGE_ENV="RELATED_IMAGE_ODH_RHAII_DASHBOARD_IMAGE"

# ─── Colors ─────────────────────────────────────────────────────────────────

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# ─── Result tracking ───────────────────────────────────────────────────────

declare -a TEST_NAMES=()
declare -a TEST_RESULTS=()

record_result() {
  TEST_NAMES+=("$1")
  TEST_RESULTS+=("$2")
}

# ─── Helpers ────────────────────────────────────────────────────────────────

log()    { echo -e "${CYAN}[$(date +%H:%M:%S)]${NC} $*"; }
pass()   { echo -e "${GREEN}  ✓ $*${NC}"; }
fail()   { echo -e "${RED}  ✗ $*${NC}"; ASSERT_FAILED=1; }
warn()   { echo -e "${YELLOW}  ⚠ $*${NC}"; }
header() { echo -e "\n${BOLD}═══════════════════════════════════════════════════${NC}"; echo -e "${BOLD}  $*${NC}"; echo -e "${BOLD}═══════════════════════════════════════════════════${NC}"; }

debug_namespace() {
  local ns="$1"
  local filter="${2:-}"
  local filter_args=()
  if [ -n "${filter}" ]; then
    filter_args=(-l "${filter}")
  fi
  echo "  DEBUG: pods in '${ns}'${filter:+ (filter: ${filter})}:"
  kubectl get pods -n "${ns}" ${filter_args[@]+"${filter_args[@]}"} -o wide 2>/dev/null || true
  for pod in $(kubectl get pods -n "${ns}" ${filter_args[@]+"${filter_args[@]}"} -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    local phase
    phase=$(kubectl get pod "${pod}" -n "${ns}" -o jsonpath='{.status.phase}' 2>/dev/null)
    echo "  --- pod: ${pod} (${phase}) ---"
    if [ "${phase}" != "Running" ] && [ "${phase}" != "Succeeded" ]; then
      echo "  DEBUG: describe pod ${pod}:"
      kubectl describe pod "${pod}" -n "${ns}" 2>/dev/null || true
    else
      kubectl logs "${pod}" -n "${ns}" --tail=50 --all-containers 2>/dev/null || true
    fi
  done
}

wait_for() {
  local description="$1"
  shift
  local elapsed=0
  local interval=$INTERVAL_INIT
  while [ "$elapsed" -lt "$TIMEOUT" ]; do
    if "$@" >/dev/null 2>&1; then
      return 0
    fi
    echo "  Waiting for ${description}... (${elapsed}s/${TIMEOUT}s)"
    sleep "$interval"
    elapsed=$((elapsed + interval))
    interval=$((interval * 2))
    if [ "$interval" -gt "$INTERVAL_MAX" ]; then
      interval=$INTERVAL_MAX
    fi
  done
  return 1
}

wait_for_deployment() {
  local name="$1"
  local ns="$2"
  local expected_replicas="${3:-}"

  if ! wait_for "deployment ${name} in ${ns}" kubectl get deployment "${name}" -n "${ns}"; then
    fail "Deployment '${name}' not found in '${ns}'"
    return 1
  fi

  if ! kubectl rollout status deployment "${name}" -n "${ns}" --timeout="${TIMEOUT}s"; then
    fail "Deployment '${name}' in '${ns}' did not become ready within ${TIMEOUT}s"
    echo "  DEBUG: deployment '${name}' details:"
    kubectl describe deployment "${name}" -n "${ns}" 2>/dev/null || true
    kubectl get deployment "${name}" -n "${ns}" -o wide 2>/dev/null || true
    kubectl get pods -n "${ns}" 2>/dev/null || true
    echo "  DEBUG: recent warning events in '${ns}':"
    kubectl get events -n "${ns}" --field-selector=type=Warning --sort-by=.metadata.creationTimestamp 2>/dev/null | tail -n 50 || true
    return 1
  fi

  if [ -n "${expected_replicas}" ]; then
    actual=$(kubectl get deployment "${name}" -n "${ns}" -o jsonpath='{.status.availableReplicas}' 2>/dev/null || echo "0")
    if [ "${actual:-0}" -ne "${expected_replicas}" ]; then
      fail "Deployment '${name}' in '${ns}': expected ${expected_replicas} replicas, got ${actual:-0}"
      return 1
    fi
  fi

  pass "Deployment '${name}' in '${ns}' is ready"
  return 0
}

wait_for_all_deployments_in_namespace() {
  local ns="$1"
  local deployments
  if ! wait_for "deployments in ${ns}" bash -c "kubectl get deployments -n '${ns}' -o name 2>/dev/null | grep -q ."; then
    fail "No deployments found in namespace '${ns}'"
    return 1
  fi

  deployments=$(kubectl get deployments -n "${ns}" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
  if [ -z "${deployments}" ]; then
    fail "No deployments found in namespace '${ns}'"
    return 1
  fi

  while IFS= read -r deploy; do
    [ -z "${deploy}" ] && continue
    wait_for_deployment "${deploy}" "${ns}"
  done <<< "${deployments}"
}

wait_for_cr_ready() {
  local api_resource="$1"
  local name="$2"
  local description="${3:-${api_resource}/${name}}"

  if ! wait_for "${description} to exist" kubectl get "${api_resource}" "${name}"; then
    fail "${description} not found"
    return 1
  fi

  check_cr_conditions() {
    local conditions
    conditions=$(kubectl get "${api_resource}" "${name}" -o jsonpath='{range .status.conditions[?(@.type=="Ready")]}{.status}{end}' 2>/dev/null)
    [ "${conditions}" = "True" ]
  }

  if ! wait_for "${description} to be Ready" check_cr_conditions; then
    fail "${description} did not become Ready within ${TIMEOUT}s"
    kubectl get "${api_resource}" "${name}" -o yaml 2>/dev/null || true
    return 1
  fi

  pass "${description} is Ready"
  return 0
}

assert_cr_not_degraded() {
  local api_resource="$1"
  local name="$2"
  local description="${3:-${api_resource}/${name}}"

  if ! wait_for "${description} to exist" kubectl get "${api_resource}" "${name}"; then
    fail "${description} not found"
    return 1
  fi

  local errors
  if ! errors=$(kubectl get "${api_resource}" "${name}" \
    -o jsonpath='{range .status.conditions[?(@.type=="Degraded")]}{.status}{end}' 2>&1); then
    fail "${description} status query failed: ${errors}"
    return 1
  fi
  if [[ "$errors" == "True" ]]; then
    local msg
    msg=$(kubectl get "${api_resource}" "${name}" \
      -o jsonpath='{range .status.conditions[?(@.type=="Degraded")]}{.reason}: {.message}{end}' 2>/dev/null)
    fail "${description} is Degraded: ${msg}"
    return 1
  fi

  pass "${description} exists (not degraded)"
  return 0
}

# ─── Assertion helpers ──────────────────────────────────────────────────────

assert_exists() {
  local label="$1"
  shift
  if wait_for "${label} to exist" kubectl get "$@"; then
    pass "$label exists"
  else
    fail "$label should exist but not found"
  fi
}

assert_not_exists() {
  local label="$1"
  shift
  local kubectl_args=("$@")
  check_gone() {
    local output rc
    output=$(kubectl get "${kubectl_args[@]}" 2>&1)
    rc=$?
    if [[ $rc -ne 0 ]] && echo "$output" | grep -Eqi \
      "not found|no resources found|the server doesn't have a resource type|could not find the requested resource"; then
      return 0
    fi
    return 1
  }
  if wait_for "${label} to be gone" check_gone; then
    pass "$label gone"
  else
    fail "$label should be gone but still exists"
  fi
}

assert_has_finalizer() {
  local resource="$1"
  local finalizer="$2"
  check_finalizer() {
    kubectl get "$resource" -o jsonpath='{.metadata.finalizers[*]}' 2>/dev/null | tr ' ' '\n' | grep -qxF "$finalizer"
  }
  if wait_for "$resource to have finalizer $finalizer" check_finalizer; then
    pass "$resource has finalizer $finalizer"
  else
    local actual
    actual=$(kubectl get "$resource" -o jsonpath='{.metadata.finalizers}' 2>/dev/null)
    fail "$resource missing finalizer $finalizer (got: $actual)"
  fi
}

assert_deployment_gone() {
  local ns="$1"
  shift
  local selector_args=("$@")
  local label_desc=""
  if [[ ${#selector_args[@]} -gt 0 ]]; then label_desc=" (${selector_args[*]})"; fi
  check_gone() {
    local output
    output=$(kubectl get deployment -n "$ns" ${selector_args[@]+"${selector_args[@]}"} --no-headers 2>/dev/null) || return 0
    local count
    count=$(echo "$output" | grep -c . || true)
    [[ "$count" == "0" ]]
  }
  if wait_for "deployments gone in $ns${label_desc}" check_gone; then
    pass "no deployments in $ns${label_desc}"
  else
    fail "deployments still exist in $ns${label_desc}"
    kubectl get deployment -n "$ns" ${selector_args[@]+"${selector_args[@]}"} --no-headers 2>/dev/null | sed 's/^/    /'
  fi
}

assert_no_stuck_istiorevision() {
  local rev_output rev_rc
  rev_output=$(kubectl get istiorevision --no-headers 2>&1)
  rev_rc=$?
  if [[ $rev_rc -ne 0 ]]; then
    if echo "$rev_output" | grep -qi "not found\|no resources found\|the server doesn't have a resource type"; then
      pass "no IstioRevision CRD or resources (clean)"
      return
    fi
    fail "kubectl error checking IstioRevision: $rev_output"
    return
  fi
  local revisions
  revisions=$(echo "$rev_output" | grep -c . || true)
  if [[ "$revisions" == "0" ]]; then
    pass "no IstioRevision resources (clean)"
  else
    local stuck
    stuck=$(kubectl get istiorevision -o jsonpath='{range .items[*]}{.metadata.name}: {.metadata.finalizers}{"\n"}{end}' 2>/dev/null)
    if echo "$stuck" | grep -q "sailoperator.io"; then
      fail "IstioRevision stuck with finalizer:\n    $stuck"
    else
      pass "IstioRevision exists but no stuck finalizers"
    fi
  fi
}

# ─── Gateway helpers ────────────────────────────────────────────────────────

# Kind nodes report a "kind://" providerID.
is_kind_cluster() {
  local provider_id
  provider_id=$(kubectl get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null) || return 1
  [[ "$provider_id" == kind://* ]]
}

# Kind has no external IdP; kube-auth-proxy reads the in-cluster OIDC discovery endpoints anonymously.
# Managed clusters (AKS, EKS, CoreWeave) already publish them, so the binding is only created on Kind.
allow_service_account_issuer_discovery() {
  if ! is_kind_cluster; then
    log "Not a Kind cluster; leaving service-account issuer discovery RBAC unchanged"
    return 0
  fi
  log "Allowing anonymous reads of the Kubernetes service-account issuer discovery endpoints (Kind)"
  kubectl create clusterrolebinding "$GATEWAY_DISCOVERY_BINDING" \
    --clusterrole=system:service-account-issuer-discovery \
    --group=system:unauthenticated \
    --dry-run=client -o yaml | kubectl apply -f -
}

remove_service_account_issuer_discovery() {
  kubectl delete clusterrolebinding "$GATEWAY_DISCOVERY_BINDING" --ignore-not-found >/dev/null 2>&1 || true
}

operator_gateway_service_value() {
  kubectl get deployment rhai-operator -n redhat-ods-operator \
    -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="RHAI_DISABLE_GATEWAY_SERVICE")].value}' 2>/dev/null
}

assert_operator_gateway_service_state() {
  local expected="$1"
  local state="$2"
  local value
  if ! value=$(operator_gateway_service_value); then
    fail "Could not read RHAI_DISABLE_GATEWAY_SERVICE from deployment 'rhai-operator' in 'redhat-ods-operator'"
    return
  fi
  if [[ "$value" == "$expected" ]]; then
    pass "RHAI operator gateway service is ${state} (RHAI_DISABLE_GATEWAY_SERVICE=${expected})"
  else
    value="${value:-<unset>}"
    fail "Expected RHAI_DISABLE_GATEWAY_SERVICE=${expected}, got '${value}'"
  fi
}

assert_operator_gateway_service_enabled() {
  assert_operator_gateway_service_state "false" "enabled"
}

assert_operator_gateway_service_disabled() {
  assert_operator_gateway_service_state "true" "disabled"
}

assert_gateway_disabled() {
  # The CRD and namespace may be retained from an earlier enabled installation.
  assert_not_exists "GatewayConfig CR (unconfigured)" "gatewayconfig/${GATEWAY_CONFIG_NAME}"
  assert_operator_gateway_service_disabled
}

assert_gateway_disabled_after_upgrade() {
  # The gateway namespace may persist because it has resource-policy: keep.
  # A previously installed GatewayConfig CRD is retained.
  assert_not_exists "GatewayConfig CR" "gatewayconfig/${GATEWAY_CONFIG_NAME}"
  assert_operator_gateway_service_disabled
}

assert_gateway_configured_resources() {
  local expected_domain="${1:-e2e.example.com}"

  assert_exists "GatewayConfig CRD" "crd/${GATEWAY_CONFIG_CRD}"
  assert_exists "Gateway namespace" "namespace/${GATEWAY_NS}"
  assert_exists "GatewayConfig CR" "gatewayconfig/${GATEWAY_CONFIG_NAME}"

  local domain
  domain=$(kubectl get "gatewayconfig/${GATEWAY_CONFIG_NAME}" \
    -o jsonpath='{.spec.domain}' 2>/dev/null)
  if [[ "$domain" == "$expected_domain" ]]; then
    pass "GatewayConfig domain is '${expected_domain}'"
  else
    fail "GatewayConfig domain: expected '${expected_domain}', got '${domain}'"
  fi

  assert_exists "OIDC client secret" "secret/${GATEWAY_OIDC_SECRET_NAME}" -n "${GATEWAY_NS}"
  wait_for_cr_ready "${GATEWAY_CONFIG_CRD}" "${GATEWAY_CONFIG_NAME}" "GatewayConfig '${GATEWAY_CONFIG_NAME}'"
}

# ─── Dashboard helpers ──────────────────────────────────────────────────────

# Prints the release's effective components.dashboard.enabled ("true" or "false").
# Returns non-zero (message on stderr) if the values cannot be read or parsed, so an error is never read as "false".
release_dashboard_enabled() {
  local values enabled
  if ! values=$(helm get values "$RELEASE_NAME" -n "$NAMESPACE" --all -o json); then
    fail "Could not read the values of release '${RELEASE_NAME}' in '${NAMESPACE}'" >&2
    return 1
  fi
  if ! enabled=$(jq -er '.components.dashboard.enabled // false | tostring' <<< "$values"); then
    fail "Could not parse components.dashboard.enabled from release '${RELEASE_NAME}'" >&2
    return 1
  fi
  echo "$enabled"
}

assert_operator_dashboard_module_state() {
  local expected="$1"
  local value
  value=$(kubectl get deployment rhai-operator -n redhat-ods-operator \
    -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="RHAI_DISABLE_DASHBOARD_MODULE")].value}' 2>/dev/null)
  if [[ "$value" == "$expected" ]]; then
    pass "RHAI_DISABLE_DASHBOARD_MODULE=${expected} on the RHAI operator"
  else
    fail "Expected RHAI_DISABLE_DASHBOARD_MODULE=${expected}, got '${value:-<unset>}'"
  fi
}

# The dashboard operator receives this image from the RHAI operator. Confirm the
# E2E related-image override survives Helm rendering before testing its XKS bundle.
assert_operator_rhaii_dashboard_image() {
  local values expected actual
  if ! values=$(helm get values "$RELEASE_NAME" -n "$NAMESPACE" --all -o json); then
    fail "Could not read the values of release '${RELEASE_NAME}' in '${NAMESPACE}'"
    return
  fi
  if ! expected=$(jq -er --arg name "$RHAII_DASHBOARD_IMAGE_ENV" \
    '.rhaiOperator.relatedImages[] | select(.name == $name).value' <<< "$values"); then
    fail "Release does not define ${RHAII_DASHBOARD_IMAGE_ENV}"
    return
  fi
  actual=$(kubectl get deployment rhai-operator -n redhat-ods-operator \
    -o jsonpath="{.spec.template.spec.containers[0].env[?(@.name==\"${RHAII_DASHBOARD_IMAGE_ENV}\")].value}" 2>/dev/null)
  if [[ "$actual" == "$expected" ]]; then
    pass "RHAI operator received ${RHAII_DASHBOARD_IMAGE_ENV}"
  else
    fail "Expected ${RHAII_DASHBOARD_IMAGE_ENV}='${expected}', got '${actual:-<unset>}'"
  fi
}

assert_platform_module_state() {
  local module="$1"
  local expected="$2"
  local state
  state=$(kubectl get platforms.config.opendatahub.io default \
    -o jsonpath="{.spec.modules.${module}.managementState}" 2>/dev/null)
  if [[ "$state" == "$expected" ]]; then
    pass "Platform 'default' module ${module} is ${expected}"
  else
    fail "Platform 'default' module ${module}: expected ${expected}, got '${state:-<unset>}'"
  fi
}

assert_httproute_accepted() {
  local name="$1"
  local ns="$2"
  check_accepted() {
    local statuses
    statuses=$(kubectl get httproute "$name" -n "$ns" \
      -o jsonpath='{range .status.parents[*]}{range .conditions[?(@.type=="Accepted")]}{.status}{"\n"}{end}{end}' 2>/dev/null)
    [[ -n "$statuses" ]] && ! grep -qvx "True" <<< "$statuses"
  }
  if wait_for "HTTPRoute ${name} in ${ns} to be Accepted" check_accepted; then
    pass "HTTPRoute '${name}' in '${ns}' is Accepted"
  else
    fail "HTTPRoute '${name}' in '${ns}' was not Accepted within ${TIMEOUT}s"
    kubectl get httproute "$name" -n "$ns" -o yaml 2>/dev/null || true
  fi
}

# ─── Helm helpers ───────────────────────────────────────────────────────────

helm_deploy() {
  local chart_ref="$CHART"
  local version_args=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --chart) chart_ref="$2"; shift 2 ;;
      --version) version_args=(--version "$2"); shift 2 ;;
      *) break ;;
    esac
  done
  local extra_args=("$@")
  local values_args=()
  if [[ -n "$VALUES_FILE" ]]; then
    values_args+=(-f "$VALUES_FILE")
  fi
  local secret_args=()
  if [[ -n "$PULL_SECRET" ]]; then
    secret_args+=(--set-file "imagePullSecret.dockerConfigJson=${PULL_SECRET}")
  fi
  local helm_extra=()
  if [[ -n "$HELM_EXTRA_ARGS" ]]; then
    read -ra helm_extra <<< "$HELM_EXTRA_ARGS"
  fi
  log "helm upgrade --install $RELEASE_NAME ${version_args[*]:+(${version_args[*]})}"
  if ! helm upgrade --install "$RELEASE_NAME" "$chart_ref" \
    -n "$NAMESPACE" --create-namespace \
    --set "${CLOUD_PROVIDER}.enabled=true" \
    ${version_args[@]+"${version_args[@]}"} \
    ${values_args[@]+"${values_args[@]}"} \
    ${secret_args[@]+"${secret_args[@]}"} \
    ${helm_extra[@]+"${helm_extra[@]}"} \
    ${extra_args[@]+"${extra_args[@]}"} \
    --timeout 10m; then
    log "Helm deploy failed — dumping debug info..."
    local hook_jobs=(
      rhai-pre-upgrade-delete-crs
      rhai-pre-upgrade-migrate-certmanager
      rhai-pre-install-maas-ns
      rhai-post-install-crs
      rhai-post-create-gateway
      rhai-post-create-maas-gateway
      rhai-pre-delete-crs
      xks-gateway-config
      xks-gateway-config-apply
      xks-gateway-config-delete
    )
    for job in "${hook_jobs[@]}"; do
      if kubectl get "job/${job}" -n "$NAMESPACE" &>/dev/null; then
        echo "  === job: ${job} ==="
        kubectl describe "job/${job}" -n "$NAMESPACE" 2>/dev/null || true
        echo "  --- job logs (all containers): ${job} ---"
        kubectl logs "job/${job}" -n "$NAMESPACE" --all-containers --tail=100 2>/dev/null || true
        for pod in $(kubectl get pods -n "$NAMESPACE" -l "job-name=${job}" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
          local phase
          phase=$(kubectl get pod "${pod}" -n "$NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null)
          if [[ "$phase" != "Succeeded" ]]; then
            echo "  --- pod: ${pod} (${phase}) ---"
            kubectl describe pod "${pod}" -n "$NAMESPACE" 2>/dev/null || true
            echo "  --- previous logs: ${pod} ---"
            kubectl logs "${pod}" -n "$NAMESPACE" --all-containers --previous --tail=50 2>/dev/null || true
          fi
        done
      fi
    done
    return 1
  fi
}

wait_ke_ready() {
  log "Waiting for $KE_KIND/$KE_NAME to be Ready (timeout: ${TIMEOUT}s)..."
  wait_for_cr_ready "$KE_CRD" "$KE_NAME" "${PROVIDER_CR_DISPLAY[$CLOUD_PROVIDER]} '$KE_NAME'"
}

ensure_deployed() {
  local extra_args=("$@")
  local status
  status=$(helm status "$RELEASE_NAME" -n "$NAMESPACE" -o json 2>/dev/null \
    | jq -r '.info.status' 2>/dev/null || echo "not-installed")
  if [[ "$status" != "deployed" && "$status" != "not-installed" ]]; then
    log "Release in broken state '$status' — cleaning up..."
    helm uninstall "$RELEASE_NAME" -n "$NAMESPACE" --timeout 120s 2>/dev/null || true
    kubectl wait --for=delete "$KE_KIND/$KE_NAME" --timeout=60s 2>/dev/null || true
  fi
  if [[ "$status" == "deployed" && ${#extra_args[@]} -eq 0 ]]; then
    log "Release already deployed, verifying KE ready..."
    wait_ke_ready
    return $?
  fi
  helm_deploy ${extra_args[@]+"${extra_args[@]}"} || return 1
  wait_ke_ready
}

wait_reconciliation() {
  local seconds="${1:-$CLEANUP_WAIT}"
  log "Waiting ${seconds}s for reconciliation..."
  sleep "$seconds"
}

# ─── Test runner ────────────────────────────────────────────────────────────

ASSERT_FAILED=0

run_test() {
  local test_num="$1"
  local test_name="$2"
  local test_fn="$3"

  header "Test $test_num: $test_name"
  ASSERT_FAILED=0

  local test_exit=0
  $test_fn || test_exit=$?
  if [[ "$test_exit" -ne 0 ]]; then
    ASSERT_FAILED=1
  fi

  if [[ "$ASSERT_FAILED" -eq 0 ]]; then
    log "Result: ${GREEN}PASS${NC}"
    record_result "$test_num: $test_name" "PASS"
  else
    log "Result: ${RED}FAIL${NC}"
    record_result "$test_num: $test_name" "FAIL"
  fi
}

# ─── Summary printer ──────────────────────────────────────────────────────

print_summary() {
  header "Results Summary"
  printf "  %-55s %s\n" "TEST" "RESULT"
  printf "  %-55s %s\n" "───────────────────────────────────────────────────────" "──────"
  local all_passed=true
  for i in "${!TEST_NAMES[@]}"; do
    local result="${TEST_RESULTS[$i]}"
    local color
    if [[ "$result" == "PASS" ]]; then
      color="$GREEN"
    else
      color="$RED"
      all_passed=false
    fi
    printf "  %-55s %b%s%b\n" "${TEST_NAMES[$i]}" "$color" "$result" "$NC"
  done

  echo ""
  if [[ "$all_passed" == "true" ]]; then
    echo -e "${GREEN}All tests passed.${NC}"
    return 0
  else
    echo -e "${RED}Some tests failed.${NC}"
    return 1
  fi
}

# ─── Prerequisite checks ──────────────────────────────────────────────────

check_prerequisites() {
  if ! command -v helm &>/dev/null; then echo "ERROR: helm not found" >&2; exit 1; fi
  if ! command -v kubectl &>/dev/null; then echo "ERROR: kubectl not found" >&2; exit 1; fi
  if ! command -v jq &>/dev/null; then echo "ERROR: jq not found" >&2; exit 1; fi
  if [[ -n "$CHART" && ! -d "$CHART" ]]; then echo "ERROR: Chart not found at: $CHART" >&2; exit 1; fi
  if [[ -n "$VALUES_FILE" && ! -f "$VALUES_FILE" ]]; then echo "ERROR: Values file not found at: $VALUES_FILE" >&2; exit 1; fi
  if [[ -n "$PULL_SECRET" && ! -f "$PULL_SECRET" ]]; then echo "ERROR: Pull secret not found at: $PULL_SECRET" >&2; exit 1; fi
}
