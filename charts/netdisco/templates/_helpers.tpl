{{/*
Expand the name of the chart.
*/}}
{{- define "netdisco.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "netdisco.fullname" -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "netdisco.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "netdisco.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{- define "netdisco.labels" -}}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
app.kubernetes.io/name: {{ include "netdisco.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "netdisco.selectorLabels" -}}
app.kubernetes.io/name: {{ include "netdisco.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/* Database host: bundled postgresql service or external */}}
{{- define "netdisco.dbHost" -}}
{{- if .Values.postgresql.enabled -}}
{{ include "netdisco.fullname" . }}-postgresql
{{- else -}}
{{ required "db.host is required when postgresql.enabled is false" .Values.db.host }}
{{- end }}
{{- end }}

{{/* True when Vault renders the full DB connection (host/port/name/user/pass) */}}
{{- define "netdisco.vaultFullCredentials" -}}
{{- and .Values.vault.enabled .Values.vault.fullCredentials }}
{{- end }}

{{/* Security context — drop runAsUser on OpenShift */}}
{{- define "netdisco.securityContext" -}}
runAsNonRoot: true
{{- if not .Values.openshift }}
runAsUser: {{ .Values.securityContext.runAsUser }}
runAsGroup: {{ .Values.securityContext.runAsGroup }}
fsGroup: {{ .Values.securityContext.fsGroup }}
{{- end }}
{{- end }}

{{/* True when any credential injection is active */}}
{{- define "netdisco.credentialsEnabled" -}}
{{- or .Values.vault.enabled .Values.eso.enabled }}
{{- end }}

{{/* Common env vars, called with (dict "root" $ "userEnv" <workload env list>).
     DB connection from Secret/values unless Vault injects it.
     In fullCredentials mode, NETDISCO_DB_* are omitted entirely; netdisco
     reads the connection from deployment.yml after the merge init container
     concatenates the Vault-rendered block. */}}
{{- define "netdisco.env" -}}
{{- $userNames := list }}
{{- range .userEnv }}{{ $userNames = append $userNames .name }}{{ end }}
{{- with .root }}
{{- /* OpenShift runs pods under an arbitrary UID without a passwd entry, so
       HOME is "/" and Net::OpenSSH (CLI arpnip/macsuck) cannot create its
       ctl_dir, nor ssh its ~/.ssh. Its strict_mode rejects group/world-writable
       dirs without the sticky bit (such as the tmp emptyDir), so HOME is the
       image's root-owned sticky /tmp. NETDISCO_HOME keeps netdisco's own home.
       A workload's own env entry wins. */}}
{{- if not (has "NETDISCO_HOME" $userNames) }}
- name: NETDISCO_HOME
  value: /home/netdisco
{{- end }}
{{- if not (has "HOME" $userNames) }}
- name: HOME
  value: /tmp
{{- end }}
- name: NETDISCO_DOMAIN
  value: {{ .Values.netdisco.domain | quote }}
{{- if not (eq (include "netdisco.vaultFullCredentials" .) "true") }}
- name: NETDISCO_DB_HOST
  value: {{ include "netdisco.dbHost" . | quote }}
- name: NETDISCO_DB_PORT
  value: {{ .Values.db.port | quote }}
- name: NETDISCO_DB_NAME
  value: {{ .Values.db.name | quote }}
- name: NETDISCO_DB_USER
  value: {{ .Values.db.user | quote }}
{{- if not .Values.vault.enabled }}
- name: NETDISCO_DB_PASS
  valueFrom:
    secretKeyRef:
      name: {{ if .Values.db.existingSecret }}{{ .Values.db.existingSecret }}{{ else }}{{ include "netdisco.fullname" . }}-db{{ end }}
      key: db-password
- name: PGPASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ if .Values.db.existingSecret }}{{ .Values.db.existingSecret }}{{ else }}{{ include "netdisco.fullname" . }}-db{{ end }}
      key: db-password
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{/* Vault Agent Injector pod annotations */}}
{{- define "netdisco.vaultAnnotations" -}}
{{- if .Values.vault.enabled }}
vault.hashicorp.com/agent-inject: "true"
vault.hashicorp.com/role: {{ .Values.vault.role | quote }}
vault.hashicorp.com/agent-init-first: "true"
{{- if .Values.vault.prePopulateOnly }}
vault.hashicorp.com/agent-pre-populate-only: "true"
{{- end }}
vault.hashicorp.com/agent-limits-cpu: "100m"
vault.hashicorp.com/agent-limits-mem: "128Mi"
vault.hashicorp.com/agent-requests-cpu: "10m"
vault.hashicorp.com/agent-requests-mem: "64Mi"
vault.hashicorp.com/agent-inject-secret-db-credentials: {{ .Values.vault.dbPath | quote }}
vault.hashicorp.com/agent-inject-template-db-credentials: |
  {{`{{- with secret `}}"{{ .Values.vault.dbPath }}"{{` -}}`}}
  database:
  {{- if .Values.vault.fullCredentials }}
    host: '{{`{{ .Data.data.`}}{{ .Values.vault.dbKeys.host }}{{` }}`}}'
    port: {{`{{ .Data.data.`}}{{ .Values.vault.dbKeys.port }}{{` }}`}}
    name: '{{`{{ .Data.data.`}}{{ .Values.vault.dbKeys.name }}{{` }}`}}'
    user: '{{`{{ .Data.data.`}}{{ .Values.vault.dbKeys.user }}{{` }}`}}'
    pass: '{{`{{ .Data.data.`}}{{ .Values.vault.dbKeys.password }}{{` }}`}}'
  {{- else }}
    pass: '{{`{{ .Data.data.`}}{{ .Values.vault.dbPasswordKey }}{{` }}`}}'
  {{- end }}
  {{`{{- end }}`}}
{{- end }}
{{- end }}

{{/* Init container that merges ConfigMap + injected credential files */}}
{{- define "netdisco.initContainer" -}}
{{- if include "netdisco.credentialsEnabled" . }}
- name: merge-config
  image: "{{ .Values.init.image.repository }}:{{ .Values.init.image.tag }}"
  imagePullPolicy: {{ .Values.image.pullPolicy }}
  command:
    - sh
    - -c
    - |
      cp /config-src/deployment.yml /merged/deployment.yml
      {{- if .Values.vault.enabled }}
      cat /vault/secrets/db-credentials >> /merged/deployment.yml
      {{- end }}
      {{- if .Values.eso.enabled }}
      cat /credentials/device_auth.yml >> /merged/deployment.yml
      {{- end }}
  volumeMounts:
    - name: config-src
      mountPath: /config-src
      readOnly: true
    - name: config
      mountPath: /merged
    {{- if .Values.eso.enabled }}
    - name: credentials
      mountPath: /credentials
      readOnly: true
    {{- end }}
  resources:
    {{- toYaml .Values.init.resources | nindent 4 }}
{{- end }}
{{- end }}

{{/* Volume mounts for app containers */}}
{{- define "netdisco.volumeMounts" -}}
- name: config
  mountPath: /home/netdisco/environments
  {{- if not (include "netdisco.credentialsEnabled" .) }}
  readOnly: true
  {{- end }}
- name: tmp
  mountPath: /home/netdisco/tmp
{{- if .Values.persistence.enabled }}
- name: nd-site-local
  mountPath: /home/netdisco/nd-site-local
{{- end }}
{{- end }}

{{/* Volumes */}}
{{- define "netdisco.volumes" -}}
{{- if include "netdisco.credentialsEnabled" . }}
- name: config-src
  configMap:
    name: {{ include "netdisco.fullname" . }}-config
- name: config
  emptyDir: {}
{{- else }}
- name: config
  configMap:
    name: {{ include "netdisco.fullname" . }}-config
{{- end }}
{{- if .Values.eso.enabled }}
- name: credentials
  secret:
    secretName: {{ include "netdisco.fullname" . }}-credentials
{{- end }}
{{- if .Values.persistence.enabled }}
- name: nd-site-local
  persistentVolumeClaim:
    claimName: {{ include "netdisco.fullname" . }}-nd-site-local
{{- end }}
- name: tmp
  emptyDir: {}
{{- end }}

{{/*
Deployment annotations for stakater Reloader: restart pods once ESO has
rewritten the credentials Secret, not just when the template changes.
*/}}
{{- define "netdisco.reloaderAnnotations" -}}
{{- if and .Values.eso.enabled .Values.eso.reloader.enabled -}}
annotations:
  secret.reloader.stakater.com/reload: {{ include "netdisco.fullname" . }}-credentials
{{- end }}
{{- end }}
