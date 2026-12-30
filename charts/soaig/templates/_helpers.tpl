{{/* Prefix of the name of every object. 40 characters leave room for suffixes. */}}
{{- define "soaig.fullname" -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 40 | trimSuffix "-" -}}
{{- else if contains $name .Release.Name -}}
{{- .Release.Name | trunc 40 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 40 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{/* Usage of the next three: (dict "root" $ "component" "gateway") */}}
{{- define "soaig.selectorLabels" -}}
app.kubernetes.io/name: {{ .root.Chart.Name }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end -}}

{{- define "soaig.labels" -}}
{{ include "soaig.selectorLabels" . }}
app.kubernetes.io/version: {{ .root.Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .root.Chart.Name .root.Chart.Version | replace "+" "_" }}
{{- end -}}

{{- define "soaig.metadata" -}}
name: {{ include "soaig.fullname" .root }}-{{ .component }}
namespace: {{ .root.Release.Namespace }}
labels:
  {{- include "soaig.labels" . | nindent 2 }}
{{- end -}}

{{/* Usage: (dict "root" $ "image" .Values.gateway.image) */}}
{{- define "soaig.image" -}}
image: "{{ .image.repository }}:{{ default .root.Chart.AppVersion .image.tag }}"
imagePullPolicy: {{ .image.pullPolicy }}
{{- end -}}

{{- define "soaig.podSecurity" -}}
securityContext:
  runAsNonRoot: true
  runAsUser: 65532
  runAsGroup: 65532
  fsGroup: 65532
  seccompProfile: {type: RuntimeDefault}
{{- end -}}

{{- define "soaig.containerSecurity" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities: {drop: [ALL]}
{{- end -}}

{{/* Placement of the pods. Spread over the nodes unless "affinity" is set. */}}
{{- define "soaig.scheduling" -}}
{{- $values := .values -}}
{{- with .root.Values.imagePullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $values.priorityClassName }}
priorityClassName: {{ . }}
{{- end }}
{{- with $values.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $values.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- if $values.affinity }}
affinity:
  {{- toYaml $values.affinity | nindent 2 }}
{{- else }}
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels:
        {{- include "soaig.selectorLabels" . | nindent 8 }}
{{- end }}
{{- end -}}

{{/* Variables of a "settings" map. */}}
{{- define "soaig.settings" -}}
{{- range $name, $value := . }}
- {name: {{ $name }}, value: {{ $value | quote }}}
{{- end }}
{{- end -}}

{{- define "soaig.controlPlaneHost" -}}
{{ include "soaig.fullname" . }}-control-plane
{{- end -}}

{{/* Not empty when the gateways open their HTTPS port. */}}
{{- define "soaig.https" -}}
{{- if or .Values.gateway.tls.existingSecret .Values.gateway.ingress.enabled }}yes{{ end -}}
{{- end -}}

{{- define "soaig.adminSecret" -}}
{{- default (printf "%s-admin" (include "soaig.fullname" .)) .Values.controlPlane.adminToken.existingSecret -}}
{{- end -}}

{{- define "soaig.databaseSecret" -}}
{{- $database := .Values.controlPlane.database -}}
{{- ternary (printf "%s-trial-database" (include "soaig.fullname" .)) $database.existingSecret $database.trial -}}
{{- end -}}

{{/*
Combinations that Kubernetes would accept and that cannot work. A gateway has one
source of configuration: this control plane, another one, or a file.
*/}}
{{- define "soaig.validate" -}}
{{- $remote := .Values.gateway.remoteControlPlane -}}
{{- $settings := .Values.controlPlane.settings -}}
{{- if .Values.controlPlane.enabled -}}
{{- $database := .Values.controlPlane.database -}}
{{- if not (or $database.existingSecret $database.trial) -}}
{{- fail "controlPlane.database.existingSecret is required: the name of a secret with the address of PostgreSQL. To try Soaig, controlPlane.database.trial=true installs one. Without database, set controlPlane.enabled=false and gateway.config" -}}
{{- end -}}
{{- if and $database.existingSecret $database.trial -}}
{{- fail "controlPlane.database.existingSecret and trial cannot be used together" -}}
{{- end -}}
{{- if or .Values.gateway.config $remote.address -}}
{{- fail "gateway.config and gateway.remoteControlPlane replace the control plane of this chart: set controlPlane.enabled=false to use one of them" -}}
{{- end -}}
{{- if and .Values.controlPlane.external.enabled (not .Values.controlPlane.external.hosts) -}}
{{- fail "controlPlane.external.hosts is required: the names that gateways outside the cluster use, for the certificate of the control plane" -}}
{{- end -}}
{{- if and .Values.controlPlane.podMonitor.enabled (not .Values.controlPlane.podMonitor.existingSecret) -}}
{{- fail "controlPlane.podMonitor.existingSecret is required: a secret with the token that Prometheus sends" -}}
{{- end -}}
{{- if $settings.SOAIG_OIDC_CLIENT_SECRET -}}
{{- fail "SOAIG_OIDC_CLIENT_SECRET does not belong in the values: put it in a secret, and its name in controlPlane.oidc.existingSecret" -}}
{{- end -}}
{{- if and .Values.controlPlane.oidc.existingSecret (not (and $settings.SOAIG_OIDC_ISSUER $settings.SOAIG_PUBLIC_URL)) -}}
{{- fail "controlPlane.oidc.existingSecret needs SOAIG_OIDC_ISSUER and SOAIG_PUBLIC_URL in controlPlane.settings" -}}
{{- end -}}
{{- if and $settings.SOAIG_OIDC_ISSUER (not .Values.controlPlane.oidc.existingSecret) -}}
{{- fail "SOAIG_OIDC_ISSUER needs controlPlane.oidc.existingSecret: the name of a secret with client-id and client-secret" -}}
{{- end -}}
{{- else if not .Values.gateway.enabled -}}
{{- fail "nothing to install: controlPlane.enabled and gateway.enabled are both false" -}}
{{- else if and .Values.gateway.config $remote.address -}}
{{- fail "gateway.config and gateway.remoteControlPlane.address cannot be used together" -}}
{{- else if not (or .Values.gateway.config $remote.address) -}}
{{- fail "without control plane, gateway.config or gateway.remoteControlPlane.address is required" -}}
{{- end -}}
{{- $identities := compact (list $remote.joinToken.existingSecret $remote.existingSecret $remote.existingConfigMap) -}}
{{- if and $remote.address (not $identities) -}}
{{- fail "gateway.remoteControlPlane.joinToken.existingSecret is required: the token with which the gateways join. A certificate in existingSecret replaces it or, in the same Kubernetes as the control plane, existingConfigMap" -}}
{{- end -}}
{{- if and $identities (not $remote.address) -}}
{{- fail "gateway.remoteControlPlane.address is required: the address of the control plane that the gateways join" -}}
{{- end -}}
{{- if gt (len $identities) 1 -}}
{{- fail "gateway.remoteControlPlane.joinToken.existingSecret, existingSecret and existingConfigMap cannot be used together" -}}
{{- end -}}
{{- if and $remote.existingConfigMap (not .Values.gateway.cluster) -}}
{{- fail "gateway.remoteControlPlane.existingConfigMap needs gateway.cluster: the cluster that accepts the service account of the gateways" -}}
{{- end -}}
{{- if and .Values.gateway.config .Values.gateway.cluster -}}
{{- fail "gateway.cluster needs a control plane, and gateway.config replaces it" -}}
{{- end -}}
{{- if and .Values.gateway.ingress.enabled (not (and .Values.controlPlane.enabled .Values.gateway.enabled)) -}}
{{- fail "gateway.ingress needs the control plane and the gateways of this chart" -}}
{{- end -}}
{{- if and .Values.gateway.ingress.gatewayClassName (not .Values.gateway.ingress.enabled) -}}
{{- fail "gateway.ingress.gatewayClassName needs gateway.ingress.enabled" -}}
{{- end -}}
{{- if and .Values.gateway.tls.additionalSecrets (not .Values.gateway.tls.existingSecret) -}}
{{- fail "gateway.tls.additionalSecrets needs a default certificate in gateway.tls.existingSecret" -}}
{{- end -}}
{{- end -}}
