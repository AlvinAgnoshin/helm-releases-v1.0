{{/*
Generate the Multus network annotation value.
Usage: {{ include "nats.multusAnnotation" . }}
*/}}
{{- define "nats.multusAnnotation" -}}
{{- if .Values.macvlan.enabled -}}
{{ .Values.macvlan.networkName }}
{{- end -}}
{{- end -}}
