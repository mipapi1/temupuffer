{{/* Image reference by digest: <registry>/<repository>@sha256:... */}}
{{- define "temupuffer.image" -}}
{{ required "images.registry is required" .root.Values.images.registry }}/{{ .image.repository }}@{{ .image.digest }}
{{- end }}

{{/* Run only on the workload pool. */}}
{{- define "temupuffer.placement" -}}
nodeSelector:
  {{- toYaml .Values.nodePool.label | nindent 2 }}
tolerations:
  - {key: {{ .Values.nodePool.taint.key }}, operator: Equal, value: {{ .Values.nodePool.taint.value }}, effect: NoSchedule}
{{- end }}

{{/* Restricted pod security, as the namespace requires. */}}
{{- define "temupuffer.containerSecurity" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities: {drop: ["ALL"]}
{{- end }}
