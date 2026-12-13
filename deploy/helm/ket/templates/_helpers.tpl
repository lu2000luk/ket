{{- define "ket.name" -}}{{ .Chart.Name }}{{- end -}}

{{- define "ket.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}{{ .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else -}}{{ printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" }}{{- end -}}
{{- end -}}

{{- define "ket.labels" -}}
app.kubernetes.io/name: {{ include "ket.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- define "ket.selector" -}}
app.kubernetes.io/name: {{ include "ket.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "ket.image" -}}
{{ .Values.image.repository }}:{{ .Values.image.tag | default .Chart.AppVersion }}
{{- end -}}

{{- define "ket.docsImage" -}}
{{ .Values.docs.image.repository | default (printf "%s-docs" .Values.image.repository) }}:{{ .Values.docs.image.tag | default .Values.image.tag | default .Chart.AppVersion }}
{{- end -}}

{{- define "ket.docs" -}}{{ include "ket.fullname" . }}-docs{{- end -}}

{{- define "ket.serviceAccount" -}}
{{- if .Values.serviceAccount.create -}}{{ default (include "ket.fullname" .) .Values.serviceAccount.name }}
{{- else -}}{{ default "default" .Values.serviceAccount.name }}{{- end -}}
{{- end -}}

{{- define "ket.headless" -}}{{ include "ket.fullname" . }}-headless{{- end -}}

{{/* The groups this release runs: [name, values] pairs; `all` replaces the four role groups. */}}
{{- define "ket.groups" -}}
{{- if .Values.roles.all.enabled -}}all
{{- else -}}
{{- $out := list -}}
{{- range $g := list "edge" "api" "scripts" "jobs" -}}
{{- if (index $.Values.roles $g).enabled -}}{{- $out = append $out $g -}}{{- end -}}
{{- end -}}
{{- join "," $out -}}
{{- end -}}
{{- end -}}

{{/* Env shared by every Ket container (pods and the migration Job). */}}
{{- define "ket.env" -}}
- name: KET_PUBLIC_URL
  value: {{ required "publicUrl is required" .Values.publicUrl | quote }}
{{- with .Values.edgePublicUrl }}
- name: KET_EDGE_PUBLIC_URL
  value: {{ . | quote }}
{{- end }}
- name: KET_SECRET_KEY_BASE
  valueFrom: { secretKeyRef: { name: {{ .Values.secrets.existingSecret }}, key: KET_SECRET_KEY_BASE } }
- name: KET_ENCRYPTION_KEYS
  valueFrom: { secretKeyRef: { name: {{ .Values.secrets.existingSecret }}, key: KET_ENCRYPTION_KEYS, optional: true } }
- name: KET_APP_DB_URL
{{- if .Values.appDb.url }}
  value: {{ .Values.appDb.url | quote }}
{{- else }}
  valueFrom: { secretKeyRef: { name: {{ .Values.appDb.existingSecret | default .Values.secrets.existingSecret }}, key: {{ .Values.appDb.existingSecretKey }} } }
{{- end }}
- name: KET_CH_URL
  value: {{ required "clickhouse.url is required" .Values.clickhouse.url | quote }}
- name: KET_CH_USER
  valueFrom: { secretKeyRef: { name: {{ .Values.clickhouse.existingSecret | default .Values.secrets.existingSecret }}, key: KET_CH_USER, optional: true } }
- name: KET_CH_PASSWORD
  valueFrom: { secretKeyRef: { name: {{ .Values.clickhouse.existingSecret | default .Values.secrets.existingSecret }}, key: KET_CH_PASSWORD, optional: true } }
{{- with .Values.clickhouse.cluster }}
- name: KET_CH_CLUSTER
  value: {{ . | quote }}
{{- end }}
{{- with .Values.storage.url }}
- name: KET_STORAGE_URL
  value: {{ . | quote }}
{{- end }}
{{- with .Values.valkey.url }}
- name: KET_VALKEY_URL
  value: {{ . | quote }}
{{- end }}
- name: KET_DATA_DIR
  value: /var/lib/ket
- name: KET_HTTP_PORT
  value: "8080"
- name: KET_ADMIN_PORT
  value: "9090"
- name: KET_WORKERD_MODE
  value: nocgroup
- name: KET_WORKERD_PROCS
  value: {{ .Values.roles.scripts.workerd.processes | quote }}
- name: KET_DRAIN_DELAY_MS
  value: {{ .Values.upgrade.drainDelayMs | quote }}
{{- if .Values.docs.enabled }}
- name: KET_DOCS_UPSTREAM
  value: http://{{ include "ket.docs" . }}:3000
{{- end }}
{{- range $k, $v := .Values.env }}
- name: {{ $k }}
  value: {{ $v | quote }}
{{- end }}
{{- end -}}
