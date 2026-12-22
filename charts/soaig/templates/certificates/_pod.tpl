{{/*
The pod that issues the certificate of the control plane. It keeps the authority
in a secret, writes the certificate in another, and publishes in a ConfigMap what
gateways need to trust the control plane.
*/}}
{{- define "soaig.certificatesPod" -}}
{{- $host := include "soaig.controlPlaneHost" . -}}
metadata:
  labels:
    {{- include "soaig.labels" (dict "root" $ "component" "certificates") | nindent 4 }}
spec:
  serviceAccountName: {{ include "soaig.fullname" . }}-certificates
  restartPolicy: OnFailure
  enableServiceLinks: false
  {{- include "soaig.podSecurity" . | nindent 2 }}
  {{- with .Values.imagePullSecrets }}
  imagePullSecrets:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.controlPlane.nodeSelector }}
  nodeSelector:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.controlPlane.tolerations }}
  tolerations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  containers:
    - name: certificates
      {{- include "soaig.image" (dict "root" $ "image" .Values.gateway.image) | nindent 6 }}
      {{- include "soaig.containerSecurity" . | nindent 6 }}
      command:
        - soaigctl
        - kubernetes-certs
        - --name={{ include "soaig.fullname" . }}
        - --host={{ $host }}
        - --host={{ $host }}.{{ .Release.Namespace }}.svc
        - --host={{ $host }}.{{ .Release.Namespace }}.svc.{{ .Values.clusterDomain }}
        {{- if .Values.controlPlane.external.enabled }}
        {{- range .Values.controlPlane.external.hosts }}
        - --host={{ . }}
        {{- end }}
        {{- end }}
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: tmp
      emptyDir: {medium: Memory}
{{- end -}}
