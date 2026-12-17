# XKS Platform Gateway Deployment Guide

Use this guide for the shared installation, DNS, and verification steps for the XKS platform
auth gateway on non-OpenShift Kubernetes.

> [!TIP]
> **Deploying on AKS with Microsoft Entra ID?** Start with
> [Deploy the gateway on AKS](xks-gateway-aks.md). It takes you from Entra application
> registration through browser sign-in using the validated configuration, and links back
> here only for the shared test app and troubleshooting.

AKS with managed Microsoft Entra ID is the only validated provider path — the procedure is
untested on any other xKS platform.

> [!NOTE]
> The commands in this guide install **RHAI 3.7 EA1** (`v3.7.0-ea1`) chart images, which
> may not be published yet — the chart in this repository is still version `3.6.0`. If
> `v3.7.0-ea1` is unavailable, install from a
> [source checkout](#installing-from-a-source-checkout-development) with a released
> operator image instead.

This guide deploys the
[platform auth gateway](../charts/rhai-on-xks-chart/README.md#platform-auth-gateway-optional),
which handles browser sign-in for user-facing surfaces. The KServe inference gateway is a
separate gateway, configured with `components.kserve.gateway.*` values (`gateway.*` holds
the shared TLS and hostname settings).

## Prerequisites

- **Kubernetes 1.27+** with cluster-admin privileges, and **RHAI 3.7 EA1 or later** chart
  and operator images — earlier versions lack the `GatewayConfig` OIDC fields and
  operator-side token forwarding.
- **Helm 4.x**, `kubectl`, and a
  [pull secret](../charts/rhai-on-xks-chart/README.md#pull-secrets) for
  `registry.redhat.io`, plus registry credentials for `helm registry login` in Step 2.
- **An OIDC provider** you can register a client in.
- **DNS**: a zone you control, or a provider-managed hostname option (AKS has one — see
  [Check the cluster and choose a hostname](xks-gateway-aks.md#1-check-the-cluster-and-choose-a-hostname)).
- Gateway API and Sail (Istio) are managed by the chart by default; LWS defaults to
  `Unmanaged` (needed for distributed inference), and the cert-manager subchart manages
  cert-manager. See
  [Managed Dependencies](../charts/rhai-on-xks-chart/README.md#managed-dependencies).
- If you manage Istio yourself, run `kubectl get istiorevision` before install — the
  serving revision should show `READY=True` and `STATUS=Healthy`. If that resource does
  not exist, check the control plane with `kubectl get istio`.

## Step 1 — Choose the gateway hostname

The gateway hostname is `<subdomain>.<domain>`:

- `domain` is your DNS zone (for example `example.com`); do not include `*.`
- `subdomain` is your prefix; when empty, the operator uses `rh-ai`

```bash
export GATEWAY_DOMAIN=example.com        # REPLACE: your DNS zone
export GATEWAY_SUBDOMAIN=rh-ai           # REPLACE: your prefix (empty defaults to rh-ai)
export GATEWAY_HOST="${GATEWAY_SUBDOMAIN:-rh-ai}.${GATEWAY_DOMAIN}"
```

Register a **confidential web client** with your OIDC provider and record its issuer URL
and client ID — the install command in Step 2 needs both. The registration must use the
redirect URI `https://${GATEWAY_HOST}/oauth2/callback`. The scheme, hostname, and path must
match exactly; if the hostname ever changes, the registration, the Helm values, and DNS
must all change together.

The same registration issues a **client secret**. Run this block in a local terminal
(macOS shown; on Linux use `wl-paste` or `xclip -o -selection clipboard` in place of
`pbpaste`) and follow its prompt — it reads the clipboard only after you have copied the
value, so copying the command cannot overwrite it:

```bash
printf 'Copy the client secret value in the portal, then press Enter: '
read -r CONFIRM
export CLIENT_SECRET_FILE=$(mktemp)
printf '%s' "$(pbpaste)" > "$CLIENT_SECRET_FILE"
[ -s "$CLIENT_SECRET_FILE" ] || echo "WARNING: clipboard was empty — copy the secret value and re-run this block"
echo "Captured $(wc -c < "$CLIENT_SECRET_FILE" | tr -d ' ') bytes in $CLIENT_SECRET_FILE"
```

The command substitution strips trailing newlines, so the file holds the value exactly as
`kubectl` later copies it into the Kubernetes Secret. Clear the clipboard afterwards if it
retains history. If you have no clipboard tool (for example over SSH), create the file
with your editor instead — owner-only permissions (`chmod 600`), no trailing newline — and
export its path as `CLIENT_SECRET_FILE`.

## Step 2 — Install the chart

Install the released chart from the Red Hat registry. The gateway hostname values from
Step 1 are filled in automatically; set the chart version, pull-secret path, cloud
provider, and your provider's issuer URL and client ID in the exports, then run:

> [!CAUTION]
> Fresh install only. The values block enables the platform auth gateway on top of the
> chart's defaults — KServe and its inference gateway, cert-manager, Gateway API, and
> Sail (Istio). Run it against an existing release and every omitted value falls back to
> the chart's default, not the previous release's: components the release enabled read as
> disabled (the pre-upgrade hook deletes their CRs), an omitted `xks-gateway` section
> disables the gateway and deletes the release-owned `GatewayConfig`, and the
> `allowedRoutes` line replaces the route policy the original install set. To upgrade, use
> the values from the original install plus this block's `xks-gateway` section — see the
> chart README's
> [platform auth gateway section](../charts/rhai-on-xks-chart/README.md#platform-auth-gateway-optional).

```bash
export RELEASE=my-cluster                 # Helm release name
export RELEASE_NAMESPACE=rhai-on-xks
export CHART_VERSION=v3.7.0-ea1           # REPLACE: your target version (3.7 EA1 or later)
export PULL_SECRET_FILE=/path/to/pull-secret.json   # REPLACE: path to your pull-secret file
export XKS_PROVIDER=                     # REPLACE: azure, aws, or coreweave
export OIDC_ISSUER_URL=https://issuer.example.com   # REPLACE: your provider's issuer URL
export OIDC_CLIENT_ID=my-gateway-client              # REPLACE: your provider client ID
export OIDC_SECRET_NAME=my-oidc-client    # Secret name, reused in Step 3

helm registry login registry.redhat.io    # your registry service account credentials
helm upgrade --install "$RELEASE" oci://registry.redhat.io/rhai/rhai-on-xks-chart \
  --version "$CHART_VERSION" \
  --namespace "$RELEASE_NAMESPACE" --create-namespace \
  --set-file "imagePullSecret.dockerConfigJson=${PULL_SECRET_FILE:?unset or escaped copy}" \
  -f - <<EOF
# Exactly one of azure / aws / coreweave must be enabled.
"${XKS_PROVIDER:?set XKS_PROVIDER to azure, aws, or coreweave}":
  enabled: true

# Required by the parent chart (inference gateway routes only).
components:
  kserve:
    gateway:
      allowedRoutes:
        namespaces:
          from: Same

xks-gateway:
  enabled: true
  gateway:
    domain: "${GATEWAY_DOMAIN:?unset or escaped copy (see Step 1)}"
    subdomain: "${GATEWAY_SUBDOMAIN:-rh-ai}"
    ingressMode: LoadBalancer
    # SelfSigned: generated certificate, browsers warn (evaluation).
    # Provided + secretName: CA-signed certificate (production).
    certificate:
      type: SelfSigned
    oidc:
      issuerURL: "${OIDC_ISSUER_URL:?unset or escaped copy}"
      clientID: "${OIDC_CLIENT_ID:?unset or escaped copy}"
      # Secret created in Step 3; never put the secret value here.
      clientSecretRef:
        name: "${OIDC_SECRET_NAME:?unset or escaped copy}"
        key: client-secret
EOF
```

Your provider guide may add OIDC settings to this block — on AKS,
[Install the chart and create the Secret](xks-gateway-aks.md#3-install-the-chart-and-create-the-secret)
has the complete command.

Do not add `--wait` — the gateway becomes ready minutes later, after the operators
reconcile, and Helm can be quiet for several minutes after printing the chart digest; do
not interrupt it. Watch progress with `kubectl get pods -A -w` in another terminal.
Released charts pin the operator image digest, so 3.7 EA1 or later includes the required
gateway changes.

## Step 3 — Create the OIDC client Secret

The chart creates the `rh-ai-gateway` namespace during installation. Once it exists, create
the Secret referenced by `clientSecretRef` — with the same `$OIDC_SECRET_NAME` — from the
client-secret file created in Step 1:

```bash
kubectl wait --for=jsonpath='{.status.phase}'=Active namespace/rh-ai-gateway --timeout=600s
kubectl -n rh-ai-gateway create secret generic "$OIDC_SECRET_NAME" \
  --from-file=client-secret="${CLIENT_SECRET_FILE:?unset or escaped copy (created in Step 1)}" \
  --dry-run=client -o yaml | kubectl apply -f -
```

Keep the secret value out of values blocks, Git, shell history, and chat. The chart-managed
`oidcClientSecret` value is for development and testing only (it is stored in the Helm
release Secret). Once the Kubernetes Secret is created, remove the temporary file:
`rm -- "$CLIENT_SECRET_FILE"`.

## Step 4 — Publish DNS

Wait for the LoadBalancer Service to get an external address:

```bash
kubectl -n rh-ai-gateway get service rh-ai-gateway-data-science-gateway-class -w
```

Press `Ctrl-C` once `EXTERNAL-IP` shows an address. With your own DNS zone, create a record
matching `$GATEWAY_HOST`: an `A` record for an IP address, or a `CNAME` for a hostname
(never a `CNAME` to an IP). On AKS, see
[Publish the Azure DNS label](xks-gateway-aks.md#4-publish-the-azure-dns-label) to have
Azure publish the hostname without a zone.

```bash
nslookup "$GATEWAY_HOST"
```

## Step 5 — Verify the deployment

Run these checks before signing in:

```bash
kubectl get gatewayconfig default-gateway -o jsonpath='{.status.domain}{"\n"}'   # $GATEWAY_HOST
kubectl -n rh-ai-gateway get gateway rh-ai-gateway                               # Programmed
kubectl -n rh-ai-gateway get service rh-ai-gateway-data-science-gateway-class    # external address
TLS_SECRET=$(kubectl -n rh-ai-gateway get gateway rh-ai-gateway \
  -o jsonpath='{.spec.listeners[?(@.name=="https")].tls.certificateRefs[0].name}')
kubectl -n rh-ai-gateway get secret "$TLS_SECRET"                                # HTTPS Secret exists
kubectl -n rh-ai-gateway rollout status deployment/kube-auth-proxy               # rollout complete
```

With `SelfSigned`, browsers warn until the certificate is accepted; use a trusted
certificate for production. Then sign in to a trusted routed application as an ordinary
non-admin user: your provider's sign-in page appears, the callback to `/oauth2/callback`
succeeds, and the application receives your identity. If you have no routed application
yet — or want to prove the forwarded token — use the echo test below on a **restricted
test cluster only**.

## Restricted test-cluster validation

The chart installs no user-facing application. To test the full login flow, deploy an echo
application that reflects request headers, then remove it. The echo image is pinned by
digest and pulled from Docker Hub, so the test cluster needs egress to reach it:

> [!WARNING]
> The echo application displays bearer tokens in the browser. Use it only on a disposable
> or restricted test cluster, and delete it when finished. If you followed a provider
> guide, complete its token checks before deleting the app.

```bash
GATEWAY_HOST="$(kubectl get gatewayconfig default-gateway -o jsonpath='{.status.domain}')"
: "${GATEWAY_HOST:?GatewayConfig.status.domain is empty; wait for reconciliation}"
TEST_LABEL="$(od -An -N16 -tx1 /dev/urandom | tr -d '[:space:]')"
: "${TEST_LABEL:?failed to generate test-instance label}"
# Abort if any whoami resource already exists: the HTTPRoute would forward signed-in
# users' bearer tokens to a workload this procedure did not create, and the cleanup
# step would delete it.
conflict=
for r in deployment/whoami service/whoami httproute/whoami; do
  if kubectl -n redhat-ods-applications get "$r" >/dev/null 2>&1; then
    echo "ERROR: refusing to create the echo app: $r already exists in redhat-ods-applications." >&2
    echo "       Delete or rename it, then re-run this block." >&2
    conflict=1
  fi
done
[ -z "${conflict:-}" ] && kubectl create -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: whoami
  namespace: redhat-ods-applications
spec:
  replicas: 1
  selector:
    matchLabels:
      app: whoami
      test-instance: "${TEST_LABEL}"
  template:
    metadata:
      labels:
        app: whoami
        test-instance: "${TEST_LABEL}"
    spec:
      containers:
        - name: whoami
          image: traefik/whoami:v1.10.3@sha256:43a68d10b9dfcfc3ffbfe4dd42100dc9aeaf29b3a5636c856337a5940f1b4f1c
          ports:
            - name: http
              containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: whoami
  namespace: redhat-ods-applications
spec:
  selector:
    app: whoami
    test-instance: "${TEST_LABEL}"
  ports:
    - name: http
      port: 80
      targetPort: http
      appProtocol: http
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: whoami
  namespace: redhat-ods-applications
spec:
  parentRefs:
    - name: rh-ai-gateway
      namespace: rh-ai-gateway
      sectionName: https
  hostnames:
    - ${GATEWAY_HOST}
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /whoami
      backendRefs:
        - name: whoami
          port: 80
EOF
```

Confirm the deployment is available and the route is accepted, then open
`https://$GATEWAY_HOST/whoami` in a browser as an ordinary, non-admin user:

```bash
kubectl -n redhat-ods-applications rollout status deployment/whoami
kubectl -n redhat-ods-applications describe httproute whoami | sed -n '/Conditions:/,/Events:/p'
```

Expected: route conditions `Accepted: True` and `ResolvedRefs: True`.

The response echoes headers including `Authorization: Bearer <token>`. Remove the echo
application when testing is finished:

```bash
kubectl -n redhat-ods-applications delete httproute/whoami service/whoami deployment/whoami
```

## Troubleshooting

| Symptom | Check first |
|---|---|
| Helm reports a schema error and the values contain literal `${…}` or stray `\` | The command was copied through a layer that escaped the `${…}` references (the shell un-escapes `\$` but keeps `\{` and `\?`), or the heredoc delimiter is not exactly unquoted `<<EOF`. Copy the command from the raw guide file — a text editor, or the code block's copy button on GitHub — not from a chat message or rendered preview, and run it in the shell where you set the variables. |
| `GatewayConfig` missing, `status.domain` empty, or configured OIDC fields disappear | Release values: `xks-gateway.enabled=true`, a non-empty `gateway.domain`, and a complete values set on upgrade. Then the operator and CRD version (3.7 EA1+) and the hook Job status in the release namespace. |
| `kube-auth-proxy` rollout stalls or restarts | Check the proxy logs — an incorrect issuer URL fails OIDC discovery there; the proxy args must reflect your configured OIDC settings. |
| Sign-in fails at the redirect or callback | The provider's registered redirect URI must exactly equal `https://<gateway-hostname>/oauth2/callback` — compare with `GatewayConfig.status.domain`. Provider error codes: see your provider guide. |
| Service `EXTERNAL-IP` stays `<pending>` | Service events (`kubectl -n rh-ai-gateway describe service rh-ai-gateway-data-science-gateway-class`), cloud quota, and cloud-controller permissions. |
| External HTTPS hangs after DNS resolves | Cloud LoadBalancer health probing can reject the gateway's HTTPS listener — see your provider guide (on AKS: the Azure LB probe and `filter_chain_not_found`). |
| `503` from the gateway | HTTPRoute conditions — `Accepted` and `ResolvedRefs` both `True` (`kubectl describe httproute -A`, see Conditions) — the parentRef targets `rh-ai-gateway`/`https`, backend endpoints, and `kube-auth-proxy` availability. |
| Application gets `401` or `403` on Kubernetes API calls | `401`: token audience — check that the proxy args carry your OIDC settings and the CRD is current. `403`: the user lacks Kubernetes (or cloud) RBAC. |

Provider-specific failures (identity-provider error codes, cloud LoadBalancer probing) are
covered in the provider guides — for AKS, see
[AKS troubleshooting](xks-gateway-aks.md#aks-troubleshooting).

## Lifecycle and cleanup

Setting `xks-gateway.enabled=false` on a later upgrade deletes the release-owned
`GatewayConfig` (the default `cleanupOnDisable` behavior) while Helm retains the CRD.
Deleting the CRD itself deletes **every** `GatewayConfig` in the cluster. See the
[xks-gateway README](../charts/dependencies/xks-gateway/README.md#crd-handling) and the
[uninstall section](../charts/rhai-on-xks-chart/README.md#uninstall) of the chart README.

## Installing from a source checkout (development)

For development or unreleased changes, install from a repository checkout instead — then
run the install command ([Step 2](#step-2--install-the-chart), or
[Step 3 of the AKS guide](xks-gateway-aks.md#3-install-the-chart-and-create-the-secret) on
AKS so the AKS OIDC settings are preserved) with `./charts/rhai-on-xks-chart` in place of
the OCI reference (and without `--version`):

```bash
git clone https://github.com/opendatahub-io/odh-gitops.git
cd odh-gitops
git checkout main         # or the branch or tag for your RHAI version (3.7 EA1 or later)
helm dependency build charts/rhai-on-xks-chart
```

A source checkout defaults `rhaiOperator.image` and your provider's
`<provider>.cloudManager.image` to `latest` tags that are not guaranteed to contain the
required fixes; point them at released operator images when installing from source.
