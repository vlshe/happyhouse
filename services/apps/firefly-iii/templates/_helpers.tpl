{{- define "firefly.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "firefly.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "firefly.env" -}}
- name: APP_KEY
  valueFrom:
    secretKeyRef:
      name: {{ .Values.managedSecret.name }}
      key: APP_KEY
- name: COOKIE_SECURE
  value: "true"
- name: APP_URL
  value: {{ printf "https://%s.%s" .Values.ingress.subdomain .Values.global.domain | quote }}
- name: APP_ENV
  value: production
- name: APP_DEBUG
  value: "false"
- name: APP_LOG_LEVEL
  value: error
- name: AUDIT_LOG_LEVEL
  value: emergency
- name: NGINX_ACCESS_LOG
  value: /dev/null
- name: TRUSTED_PROXIES
  value: "10.42.0.0/16,10.0.3.0/24"
- name: DB_CONNECTION
  value: pgsql
{{- range $env, $key := dict "DB_HOST" "host" "DB_PORT" "port" "DB_DATABASE" "database" "DB_USERNAME" "username" "DB_PASSWORD" "password" }}
- name: {{ $env }}
  valueFrom:
    secretKeyRef:
      name: {{ $.Values.database.existingSecret }}
      key: {{ $key }}
{{- end }}
{{- end -}}
