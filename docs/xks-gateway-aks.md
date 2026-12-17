# Deploy the Gateway on AKS (Microsoft Entra ID)

This guide takes a cluster administrator from an AKS cluster to a working platform gateway
login with Microsoft Entra ID, using the validated configuration. The
[shared deployment guide](xks-gateway-deployment.md) covers the cloud-agnostic procedure
and is referenced here only for the test app and shared troubleshooting.

**Tested configuration** (November 2026): AKS in Azure public cloud with managed Entra,
public internet-facing LoadBalancer, `SelfSigned` TLS, Azure DNS label hostname
(`<label>.<location>.cloudapp.azure.com`), the then-latest AKS GA release, and RHAI 3.7 EA1
chart and operator images. Not covered: private clusters, internal LoadBalancers,
`Provided` certificates, and the `offline_access` scope variant (see
[Scope variants](#scope-variants)).

> [!NOTE]
> The commands in this guide install **RHAI 3.7 EA1** (`v3.7.0-ea1`) chart images, which
> may not be published yet. If `v3.7.0-ea1` is unavailable, install from a
> [source checkout](xks-gateway-deployment.md#installing-from-a-source-checkout-development)
> with a released operator image instead.

## 1. Check the cluster and choose a hostname

You need the `az` CLI, `kubectl`, and Helm 4.x; rights to register an Entra application in
the cluster's tenant plus a tenant administrator for consent; a
[pull secret](xks-gateway-deployment.md#prerequisites) for `registry.redhat.io`; and
Kubernetes or Azure RBAC for the users who will sign in.

```bash
export CLUSTER_NAME=my-cluster             # REPLACE
export RESOURCE_GROUP=my-cluster-rg        # REPLACE
az aks get-credentials --resource-group "$RESOURCE_GROUP" --name "$CLUSTER_NAME" \
  --overwrite-existing
kubectl auth whoami    # confirm kubectl targets this cluster as you
AKS_USER_CONTEXT="$(kubectl config current-context)"   # non-admin context, reused in Step 5
az aks show --resource-group "$RESOURCE_GROUP" --name "$CLUSTER_NAME" \
  --query 'aadProfile.{managed:managed,tenantId:tenantId,serverAppId:serverAppId}' -o json
```

Installing the chart requires cluster-admin privileges. If your cluster uses Azure RBAC
and your identity lacks them, fetch admin credentials with `--admin` on
`az aks get-credentials`, and switch back afterwards with
`kubectl config use-context "$AKS_USER_CONTEXT"`. Step 5's token check pins the user
context — an admin client certificate can authenticate in place of the token.

Expect `"managed": true` (`serverAppId: null` is normal) and export the tenant ID from the
output:

```bash
export TENANT_ID=00000000-0000-0000-0000-000000000000   # REPLACE: tenantId from above
```

Choose the gateway hostname. The tested path uses an Azure-managed hostname — no DNS zone
required: `<label>.<location>.cloudapp.azure.com`, where the label is yours and Azure
publishes it in Step 4.

```bash
LOCATION=$(az aks show --resource-group "$RESOURCE_GROUP" --name "$CLUSTER_NAME" \
  --query location -o tsv)
export GATEWAY_DOMAIN="${LOCATION}.cloudapp.azure.com"
export GATEWAY_SUBDOMAIN=my-cluster-gateway       # REPLACE: your DNS label
export GATEWAY_HOST="${GATEWAY_SUBDOMAIN}.${GATEWAY_DOMAIN}"
```

To use your own domain instead, set `GATEWAY_DOMAIN` to your zone and
`GATEWAY_SUBDOMAIN` to your prefix, and create the record yourself as described in
[Step 4 of the shared guide](xks-gateway-deployment.md#step-4--publish-dns).

## 2. Register and authorize the Entra application

### Register the application

In the [Microsoft Entra admin center](https://entra.microsoft.com), in the same tenant as
the cluster:

1. **Entra ID → App registrations → New registration**; name it (for example
   `rhai-platform-gateway`); supported account type **Accounts in this organizational
   directory only**. Record the **Application (client) ID**:

   ```bash
   export GATEWAY_APP_CLIENT_ID=00000000-0000-0000-0000-000000000000   # REPLACE
   ```

2. **Authentication → Add a platform → Web**, and add the exact callback URI:

   ```bash
   echo "https://${GATEWAY_HOST}/oauth2/callback"
   ```

   This is a server-side confidential web client — do not configure it as a SPA. The
   scheme, hostname, and path must match exactly.

### Create a client secret

**Certificates & secrets → Client secrets → New client secret**; copy the **Value**
immediately — it is not shown again, and it is the Value, not the Secret ID. Then run
this block in a local terminal (macOS shown; on Linux use `wl-paste` or `xclip -o
-selection clipboard` in place of `pbpaste`) and follow its prompt — it reads the
clipboard only after you have copied the Value, so copying the command cannot overwrite
it:

```bash
printf 'Copy the client secret Value in the portal, then press Enter: '
read -r CONFIRM
export CLIENT_SECRET_FILE=$(mktemp)
printf '%s' "$(pbpaste)" > "$CLIENT_SECRET_FILE"
[ -s "$CLIENT_SECRET_FILE" ] || echo "WARNING: clipboard was empty — copy the Value and re-run this block"
echo "Captured $(wc -c < "$CLIENT_SECRET_FILE" | tr -d ' ') bytes in $CLIENT_SECRET_FILE"
```

The command substitution strips trailing newlines, so the file holds the value exactly as
`kubectl` later copies it into the Kubernetes Secret. Clear the clipboard afterwards if it
retains history. If you have no clipboard tool (for example over SSH), create the file
with your editor instead — owner-only permissions (`chmod 600`), no trailing newline — and
export its path as `CLIENT_SECRET_FILE`.

### Grant the AKS API permission and admin consent

In the **gateway application** (not the AKS resource application):

1. **API permissions → Add a permission → APIs my organization uses** → locate **Azure
   Kubernetes Service AAD Server** (the public-cloud AKS server application ID is
   `6dae42f8-4368-4678-94ff-3960e28e3630`).
2. **Delegated permissions → user.read → Add permissions** — on **AKS AAD Server**, not
   Microsoft Graph's `User.Read`, and not an Application permission.
3. A tenant administrator must **Grant admin consent for \<tenant\>**; the row must show
   **Granted for \<tenant\>** before an ordinary user can sign in.

Microsoft Graph's `User.Read` is added to every new registration by default. This setup
never requests Graph scopes, so it is unused — leave it, or remove it for least privilege.

### Check the email claim

With `skipClaimsFromProfileURL: true` (set during installation), sign-in requires a
nonempty `email` claim in the ID token. Both scope variants include the required `email`
scope — without it, sign-in fails with `id_token nor the profileURL set an email` — but
users without a mailbox may still lack the claim. If so, add an optional `email` claim in
the app's **Token configuration**. See [AKS troubleshooting](#aks-troubleshooting).

## 3. Install the chart and create the Secret

Run this in the same shell where you set the variables above. Managed AKS expects an
**access token for the AKS AAD Server application** — not the gateway's ID token — so the
values below request one (via the scope) and forward it to routed services.

> [!WARNING]
> With these settings, requests to services routed through the gateway carry the user's
> AKS API bearer token in `Authorization`, `x-auth-request-access-token`, and
> `x-forwarded-access-token`. Route only trusted services, and do not log these headers.

> [!CAUTION]
> Fresh install only. Run it against an existing release and every omitted value falls
> back to the chart's default, not the previous release's: components the release enabled
> read as disabled (the pre-upgrade hook deletes their CRs), and the `allowedRoutes` line
> replaces the inference gateway's route policy. To upgrade, use the original install
> values plus this block — see the
> [upgrade note](xks-gateway-deployment.md#step-2--install-the-chart) in the shared guide.

```bash
RELEASE=rhai-on-aks                       # Helm release name
RELEASE_NAMESPACE=rhai-on-xks
CHART_VERSION=v3.7.0-ea1                  # REPLACE: your target version (3.7 EA1 or later)
PULL_SECRET_FILE=/path/to/pull-secret.json   # REPLACE: path to your pull-secret file
OIDC_SECRET_NAME=entra-oidc-client

helm registry login registry.redhat.io    # your registry service account credentials
helm upgrade --install "$RELEASE" oci://registry.redhat.io/rhai/rhai-on-xks-chart \
  --version "$CHART_VERSION" \
  --namespace "$RELEASE_NAMESPACE" --create-namespace \
  --set-file "imagePullSecret.dockerConfigJson=${PULL_SECRET_FILE:?unset or escaped copy}" \
  -f - <<EOF
azure:
  enabled: true
components:
  kserve:
    gateway:
      allowedRoutes:
        namespaces:
          from: Same
xks-gateway:
  enabled: true
  gateway:
    domain: "${GATEWAY_DOMAIN:?unset or escaped copy (see step 1)}"
    subdomain: "${GATEWAY_SUBDOMAIN:?unset or escaped copy (see step 1)}"
    ingressMode: LoadBalancer
    certificate:
      type: SelfSigned
    oidc:
      issuerURL: "https://login.microsoftonline.com/${TENANT_ID:?unset or escaped copy (see step 1)}/v2.0"
      clientID: "${GATEWAY_APP_CLIENT_ID:?unset or escaped copy (see step 2)}"
      clientSecretRef:
        name: "${OIDC_SECRET_NAME:?unset or escaped copy}"
        key: client-secret
      # Tested scope - see "Scope variants" below.
      scope: "openid profile email 6dae42f8-4368-4678-94ff-3960e28e3630/.default"
      # Forward the AKS-audience access token; skip the Graph userinfo request
      # (it rejects AKS-audience tokens).
      passAccessToken: true
      skipClaimsFromProfileURL: true
EOF
```

Do not add `--wait` — the gateway becomes ready minutes later, after the operators
reconcile, and Helm can be quiet for several minutes after printing the chart digest; do
not interrupt it. Watch progress with `kubectl get pods -A -w` in another terminal.

To upgrade an existing release, use its original install values plus this block: omitted
values fall back to the chart's defaults, and the `allowedRoutes` line replaces the
inference gateway's route policy; see the
[upgrade note](xks-gateway-deployment.md#step-2--install-the-chart) in the shared guide.

Then create the referenced Secret:

```bash
kubectl wait --for=jsonpath='{.status.phase}'=Active namespace/rh-ai-gateway --timeout=600s
kubectl -n rh-ai-gateway create secret generic "$OIDC_SECRET_NAME" \
  --from-file=client-secret="${CLIENT_SECRET_FILE:?unset or escaped copy (see step 2)}" \
  --dry-run=client -o yaml | kubectl apply -f -
```

Once the Kubernetes Secret is created, remove the temporary file:
`rm -- "$CLIENT_SECRET_FILE"`.

### Scope variants

- **Tested for browser login (used above):**
  `openid profile email 6dae42f8-4368-4678-94ff-3960e28e3630/.default`.
  Without `offline_access`, Entra issues no refresh token, so users sign in again when the
  access token expires.
- **For silent refresh (not validated in this guide):**
  `openid offline_access email 6dae42f8-4368-4678-94ff-3960e28e3630/.default`.
  Validate this variant with your Entra administrator before relying on it.

The chart sets `gateway.cookie.refresh: "1h"` by default, so `kube-auth-proxy` periodically
refreshes the session. A refresh needs a refresh token, which the Entra v2.0 endpoint issues
only when `offline_access` is requested — hence the silent-refresh variant above.

## 4. Publish the Azure DNS label

Wait for the LoadBalancer Service to get an external address, then apply the DNS label that
makes Azure publish `$GATEWAY_HOST` — no DNS zone required:

```bash
kubectl -n rh-ai-gateway get service rh-ai-gateway-data-science-gateway-class -w
# Ctrl-C once EXTERNAL-IP shows an address
kubectl -n rh-ai-gateway annotate service rh-ai-gateway-data-science-gateway-class \
  "service.beta.kubernetes.io/azure-dns-label-name=${GATEWAY_SUBDOMAIN}" --overwrite
nslookup "$GATEWAY_HOST"
```

The label must equal `GATEWAY_SUBDOMAIN` so the published hostname matches the Helm values
and the Entra redirect URI. If you used your own domain, create the record instead (see
[Step 4 of the shared guide](xks-gateway-deployment.md#step-4--publish-dns)).

## 5. Verify sign-in and the forwarded token

Check that the gateway is healthy — each command's expected result is in the comment:

```bash
kubectl get gatewayconfig default-gateway -o jsonpath='{.status.domain}{"\n"}'   # $GATEWAY_HOST
kubectl -n rh-ai-gateway get gateway rh-ai-gateway                               # Programmed
kubectl -n rh-ai-gateway get service rh-ai-gateway-data-science-gateway-class    # external address
# TLS Secret name:
kubectl -n rh-ai-gateway get gateway rh-ai-gateway \
  -o jsonpath='{.spec.listeners[?(@.name=="https")].tls.certificateRefs[0].name}{"\n"}'
kubectl -n rh-ai-gateway rollout status deployment/kube-auth-proxy               # rollout complete
```

Then sign in through a trusted application routed via the gateway, as an ordinary non-admin
user: the Entra sign-in completes without an admin-approval prompt, the callback to
`/oauth2/callback` succeeds, and the application receives your identity.

> [!WARNING]
> The echo application displays bearer tokens in the browser. Use it only on a disposable
> or restricted test cluster, and delete it when finished.

The chart installs no user-facing application. [Deploy the shared echo app and open
`/whoami`](xks-gateway-deployment.md#restricted-test-cluster-validation), then return here
**before** deleting it. On the page, copy the token from `Authorization: Bearer …` — the
whole line or just the token — and run the checks below in the same trusted local shell;
the block waits for you to copy the token before it reads the clipboard. Do not paste the
JWT into a terminal prompt; long tokens can exceed its input buffer:

```bash
printf 'Copy the token from the /whoami page, then press Enter: '
read -r CONFIRM
TOK=$(pbpaste)   # Linux: wl-paste, or xclip -o -selection clipboard
TOK="${TOK#Authorization: Bearer }"
echo "Captured ${#TOK} characters."
python3 -c 'import sys,json,base64; p=sys.argv[1].split(".")[1]; p+="="*(-len(p)%4); print(json.loads(base64.urlsafe_b64decode(p))["aud"])' "$TOK"
```

Expect the AKS server application ID, `6dae42f8-4368-4678-94ff-3960e28e3630`. Then prove
AKS accepts the token:

```bash
SERVER="https://$(az aks show --resource-group "$RESOURCE_GROUP" --name "$CLUSTER_NAME" \
  --query fqdn -o tsv)"
kubectl auth whoami --context="${AKS_USER_CONTEXT:?unset or escaped copy (see step 1)}" \
  --token="${TOK:?unset or empty (copy the token above)}" --server="$SERVER"
unset TOK
```

`kubectl auth whoami` proves token authentication, not Dashboard authorization, which
depends on the user's RBAC. A token passed with `--token` can appear in local process
listings; use a trusted local shell. Remove the echo application when testing is finished:

```bash
kubectl -n redhat-ods-applications delete httproute/whoami service/whoami deployment/whoami
```

## AKS troubleshooting

Missing `GatewayConfig`/domain, a pending `EXTERNAL-IP`, and `503` errors are covered in
the [shared troubleshooting table](xks-gateway-deployment.md#troubleshooting).

| Symptom | Check first |
|---|---|
| Helm reports a schema error and the values contain literal `${…}` or stray `\` | The command was copied through a layer that escaped the `${…}` references (the shell un-escapes `\$` but keeps `\{` and `\?`), or the heredoc delimiter is not exactly unquoted `<<EOF`. Copy the command from the raw guide file — a text editor, or the code block's copy button on GitHub — not from a chat message or rendered preview, and run it in the shell where you set the variables. |
| Retry or uninstall fails after an interrupted install | Inspect the release with `helm list -n "$RELEASE_NAMESPACE" -a` and the failed Job's logs. If the pre-delete hook itself fails (`the server doesn't have a resource type`), uninstall with `--no-hooks`, then clean up leftover CRs — see [chart uninstall and cleanup](../charts/rhai-on-xks-chart/README.md#uninstall). |
| Sign-in fails with `AADSTS50011` (redirect URI mismatch) | The app's Web redirect URI must exactly equal `https://${GATEWAY_HOST}/oauth2/callback` — compare with `GatewayConfig.status.domain`. |
| "Need admin approval", or sign-in rejects the credential | Delegated `user.read` on **AKS AAD Server** with **Granted for \<tenant\>** consent; an expired client secret (rotate and update the Secret, then restart the proxy — it reads the client secret at startup: `kubectl -n rh-ai-gateway rollout restart deployment/kube-auth-proxy` and `kubectl -n rh-ai-gateway rollout status deployment/kube-auth-proxy`; do not re-register). If you cannot locate the AKS AAD Server app, cross-check it with `az ad sp list --display-name "Azure Kubernetes Service AAD Server" --query "[].{appId:appId}" -o tsv`. |
| Callback fails; `email` claim missing, or Graph userinfo `401` in `kube-auth-proxy` logs | The ID token must contain a nonempty `email` (profile lookup is disabled — add an optional `email` claim); `skipClaimsFromProfileURL: true` must reach the proxy args. |
| `AADSTS70011` / "invalid scope", or application `401` on Kubernetes API calls | Entra's acceptance of the [scope variant](#scope-variants) in your tenant — requesting `profile`/`email` together with a resource `/.default` scope can change consent behavior in some tenants. The three AKS settings must reach the proxy args and the CRD must be current. |
| External HTTPS hangs; backends report `filter_chain_not_found` | Azure's LoadBalancer health probe hits HTTPS/443 without SNI and Istio rejects it. The 3.7 EA1+ operator sets a TCP probe on the service. On a **disposable test cluster only**, `kubectl -n rh-ai-gateway annotate service rh-ai-gateway-data-science-gateway-class service.beta.kubernetes.io/port_443_health-probe_protocol=Tcp --overwrite` is a temporary diagnostic; do not rely on it in production. |
