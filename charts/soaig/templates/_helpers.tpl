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

{{- define "soaig.adminSecret" -}}
{{- default (printf "%s-admin" (include "soaig.fullname" .)) .Values.controlPlane.adminToken.existingSecret -}}
{{- end -}}

{{/* Combinations that Kubernetes would accept and that cannot work. */}}
{{- define "soaig.validate" -}}
{{- if .Values.controlPlane.enabled -}}
{{- if not .Values.controlPlane.database.existingSecret -}}
{{- fail "controlPlane.database.existingSecret is required: the name of a secret with the address of PostgreSQL. Without database, set controlPlane.enabled=false and gateway.config" -}}
{{- end -}}
{{- if .Values.gateway.config -}}
{{- fail "gateway.config is only for gateways without control plane: set controlPlane.enabled=false, or use the Admin API" -}}
{{- end -}}
{{- else if not .Values.gateway.config -}}
{{- fail "gateway.config is required when controlPlane.enabled is false" -}}
{{- end -}}
{{- if and .Values.gateway.tls.additionalSecrets (not .Values.gateway.tls.existingSecret) -}}
{{- fail "gateway.tls.additionalSecrets needs a default certificate in gateway.tls.existingSecret" -}}
{{- end -}}
{{- end -}}
