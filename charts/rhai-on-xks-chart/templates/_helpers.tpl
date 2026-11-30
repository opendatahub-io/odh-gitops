{{/*
Expand the name of the chart.
*/}}
{{- define "rhai-on-xks-chart.name" -}}
{{- .Chart.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Internal infrastructure namespace used by ai-gateway-operator for maas-api and payload-processing.
Not user-configurable — defined here to avoid repetition across templates.
*/}}
{{- define "rhai-on-xks-chart.infrastructureNamespace" -}}
redhat-ai-gateway-infra
{{- end -}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "rhai-on-xks-chart.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "rhai-on-xks-chart.labels" -}}
helm.sh/chart: {{ include "rhai-on-xks-chart.chart" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- with .Values.labels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/*
Indent command content under a YAML block scalar without adding spaces to
blank lines.
*/}}
{{- define "rhai-on-xks-chart.indentBlock" -}}
{{- $indented := nindent 14 (trim .) -}}
{{- regexReplaceAll "\n[ \t]+\n" $indented "\n\n" -}}
{{- end -}}

{{/*
Check if imagePullSecret creation is enabled: inline content is provided
AND no pre-existing Secret is referenced. imagePullSecret.existingSecret
suppresses creation even when dockerConfigJson is also set, matching the
documented contract ("the chart creates no Secret or Namespace objects").
*/}}
{{- define "rhai-on-xks-chart.imagePullSecretEnabled" -}}
{{- if and .Values.imagePullSecret.dockerConfigJson (not .Values.imagePullSecret.existingSecret) -}}
true
{{- end -}}
{{- end -}}

{{/*
Check if ServiceAccount imagePullSecrets injection should run: either inline
content is provided (the chart creates the Secrets) or an existing Secret is
referenced by name (imagePullSecret.existingSecret, the caller manages the
Secret objects; the chart only needs the name for the ServiceAccount patches).
*/}}
{{- define "rhai-on-xks-chart.imagePullSecretSAInjection" -}}
{{- if or .Values.imagePullSecret.dockerConfigJson .Values.imagePullSecret.existingSecret -}}
true
{{- end -}}
{{- end -}}

{{/*
Return the imagePullSecret name.
*/}}
{{- define "rhai-on-xks-chart.imagePullSecretName" -}}
{{- .Values.imagePullSecret.name | default "rhai-pull-secret" -}}
{{- end -}}

{{/*
Render a dockerconfigjson Secret for a given namespace.
Pass a dict with "root" (top-level context), "namespace", and optional "name" (string) and "annotations" (dict).
*/}}
{{- define "rhai-on-xks-chart.imagePullSecretResource" -}}
apiVersion: v1
kind: Secret
metadata:
  name: {{ .name | default (include "rhai-on-xks-chart.imagePullSecretName" .root) }}
  namespace: {{ .namespace }}
  labels:
    {{- include "rhai-on-xks-chart.labels" .root | nindent 4 }}
  {{- with .annotations }}
  annotations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
type: kubernetes.io/dockerconfigjson
data:
  .dockerconfigjson: {{ .root.Values.imagePullSecret.dockerConfigJson | b64enc }}
{{- end -}}

{{/*
Render imagePullSecrets block for pod specs.
Always outputs the block so that pre-created secrets are picked up.
*/}}
{{- define "rhai-on-xks-chart.imagePullSecrets" -}}
imagePullSecrets:
  - name: {{ include "rhai-on-xks-chart.imagePullSecretName" . }}
{{- end -}}

{{/*
Add the allowedRoutes block for a Gateway listener (HTTP and HTTPS).
Accepts a dict with key "allowedRoutes" (the gateway.allowedRoutes value block).
Usage:
  {{- include "rhai-on-xks-chart.gatewayAllowedRoutes" (dict "allowedRoutes" .Values.components.kserve.gateway.allowedRoutes) | nindent 6 }}
*/}}
{{- define "rhai-on-xks-chart.gatewayAllowedRoutes" -}}
{{- $ns := .allowedRoutes.namespaces -}}
{{- if and (eq $ns.from "Selector") (not $ns.selector) -}}
{{- fail "allowedRoutes.namespaces.selector is required when from is set to Selector" -}}
{{- end -}}
allowedRoutes:
  namespaces:
    from: {{ $ns.from }}
{{- if and (eq $ns.from "Selector") $ns.selector }}
    selector:
      {{- toYaml $ns.selector | nindent 6 }}
{{- end }}
{{- end -}}

{{/*
Collect dependency namespaces from enabled providers.
Pass a dict with "root" (top-level context) and optional "managedOnly" (bool).
When managedOnly is true, only dependencies with managementPolicy: Managed are included.
RHCL's chart defaults match the Cloud Manager defaults and can be overridden.
Returns a JSON object with key "items" containing unique namespace strings.
Usage:
  (include "rhai-on-xks-chart.kubernetesEngineDependencyNamespaces" (dict "root" . "managedOnly" true) | fromJson).items
*/}}
{{- define "rhai-on-xks-chart.kubernetesEngineDependencyNamespaces" -}}
{{- $namespaces := list }}
{{- $managedOnly := .managedOnly | default false }}
{{- $provider := include "rhai-on-xks-chart.activeProvider" .root | fromYaml }}
{{- if and $provider (index $provider "keEnabled") }}
  {{- $provVals := index $.root.Values (index $provider "name") | default dict }}
  {{- range $depName, $dep := (dig "kubernetesEngine" "spec" "dependencies" (dict) $provVals) }}
    {{- if or (not $managedOnly) (eq (dig "managementPolicy" "" $dep) "Managed") }}
      {{- $config := dig "configuration" (dict) $dep }}
      {{- if eq $depName "rhcl" }}
        {{- $namespaces = append $namespaces $config.operatorNamespace }}
        {{- $namespaces = append $namespaces $config.operandNamespace }}
      {{- else }}
        {{- with (index $config "namespace") }}
          {{- $namespaces = append $namespaces . }}
        {{- end }}
      {{- end }}
    {{- end }}
  {{- end }}
{{- end }}
{{- dict "items" ($namespaces | uniq) | toJson }}
{{- end -}}

{{/*
Return "true" when MaaS (modelsAsAService) is enabled and Managed.
*/}}
{{- define "rhai-on-xks-chart.maasManaged" -}}
{{- if and .Values.components.aigateway.enabled (eq (dig "spec" "modelsAsAService" "managementState" "" .Values.components.aigateway) "Managed") -}}
true
{{- end -}}
{{- end -}}

{{/*
Return "true" when AI Grid is enabled and Managed.
*/}}
{{- define "rhai-on-xks-chart.aiGridManaged" -}}
{{- if and .Values.components.aigateway.enabled (eq (dig "spec" "aiGrid" "managementState" "" .Values.components.aigateway) "Managed") -}}
true
{{- end -}}
{{- end -}}

{{/*
Return the namespace used by the AI Grid operator.
*/}}
{{- define "rhai-on-xks-chart.aiGridNamespace" -}}
{{- $appNs := .Values.rhaiOperator.applicationsNamespace -}}
{{- if eq $appNs "redhat-ods-applications" -}}
redhat-ai-grid
{{- else if eq $appNs "opendatahub" -}}
odh-ai-grid
{{- else -}}
{{- printf "%s-ai-grid" $appNs | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{/*
Return the infrastructure namespace for MaaS workloads (e.g. payload-processing).
*/}}
{{- define "rhai-on-xks-chart.maasInfrastructureNamespace" -}}
redhat-ai-gateway-infra
{{- end -}}

{{/*
Return the KubernetesEngine CRD plural resource name for the active cloud provider.
*/}}
{{- define "rhai-on-xks-chart.keResourceName" -}}
{{- $provider := include "rhai-on-xks-chart.activeProvider" . | fromYaml }}
{{- if and $provider (index $provider "keEnabled") -}}
  {{- index $provider "keResource" -}}
{{- end }}
{{- end -}}

{{/*
Validate that exactly one cloud provider is enabled.
*/}}
{{- define "rhai-on-xks-chart.validateCloudProvider" -}}
{{- $registry := include "rhai-on-xks-chart.providerRegistry" . | fromYaml }}
{{- $enabledCount := 0 -}}
{{- $enabledNames := list -}}
{{- range $name := keys $registry | sortAlpha }}
  {{- $providerVals := index $.Values $name | default dict }}
  {{- if $providerVals.enabled }}
    {{- $enabledCount = add $enabledCount 1 }}
    {{- $enabledNames = append $enabledNames $name }}
  {{- end }}
{{- end }}
{{- if and .Values.enabled (eq (int $enabledCount) 0) -}}
{{- fail (printf "Exactly one cloud provider must be enabled: set %s" (join ".enabled=true, " (keys $registry | sortAlpha) | printf "%s.enabled=true")) -}}
{{- end -}}
{{- if and .Values.enabled (gt (int $enabledCount) 1) -}}
{{- fail (printf "Only one cloud provider can be enabled at a time: set either %s, not multiple" (join ".enabled=true, " $enabledNames | printf "%s.enabled=true")) -}}
{{- end -}}
{{- end -}}
